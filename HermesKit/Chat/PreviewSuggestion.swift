import Foundation
import CryptoKit

/// The composer only offers links a completed tool produced. Detection never contacts a server or opens a file.
nonisolated enum PreviewSuggestion: Equatable, Hashable, Sendable {
    case web(String)
    case html(String)

    static let limit = 4

    var target: String {
        switch self {
        case .web(let url), .html(let url): return url
        }
    }

    var label: String {
        switch self {
        case .web(let url): return url.hasPrefix("http://") ? String(url.dropFirst(7)) : url
        case .html(let path): return ChangedFiles.basename(path)
        }
    }

    /// Keep ports, percent escapes, the whole query and the fragment. A dev server's variants often differ only there.
    private static func parse(_ raw: String) -> Self? {
        guard raw.utf8.count <= 4096 else { return nil }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains("\\"), !text.contains("…"),
              text.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        var path = text
        if text.contains("://") {
            guard var url = URLComponents(string: text), url.user == nil, url.password == nil else { return nil }
            switch url.scheme?.lowercased() {
            case "http", "https":
                guard let host = url.host?.lowercased(), !host.contains("%"), LinkTargets.isLoopback(host: host),
                      (1...65535).contains(url.port ?? 80), !text.contains(where: \.isWhitespace),
                      !isBrowserControl(url.path) else { return nil }
                url.host = host
                url.scheme = url.scheme?.lowercased()
                if url.path.isEmpty { url.path = "/" }
                guard let address = url.url?.absoluteString else { return nil }
                return .web(address)
            case "file":
                guard let url = url.url, let local = LinkTargets.filePath(url) else { return nil }
                path = local
            default: return nil
            }
        }
        guard !path.hasPrefix("//"), !path.contains(":"), !path.contains("\\"),
              ["html", "htm"].contains((path as NSString).pathExtension.lowercased()) else { return nil }
        return .html(path)
    }

    /// A browser's DevTools endpoints (`/json/new?…`, `/json/list`, `/devtools/…`) control the browser; they aren't
    /// pages. Scripts and docs that drive a local browser print them, and offering one reads as if the bot opened it.
    private static func isBrowserControl(_ path: String) -> Bool {
        let path = path.lowercased()
        return path == "/json" || path.hasPrefix("/json/") || path.hasPrefix("/devtools/")
    }

    /// Resolve relative filenames in the chat's folder, never in HQ's own process working directory.
    private func resolved(in folder: String?) -> Self? {
        guard case .html(let path) = self else { return self }
        let absolute = ChangedFiles.resolve(path, in: folder)
        guard absolute.hasPrefix("/") || absolute.hasPrefix("~/"), FileLinks.path(inCode: absolute) != nil else { return nil }
        return .html(absolute)
    }

    private static let links = try! NSRegularExpression(pattern: #"(?i)\b(?:https?|file)://[^\s<>"'`\x00-\x1f]+"#)
    private static let ignored: Set<String> = [
        "read_file", "list_files", "search_files", "web_search", "web_extract", "session_search", "session_search_recall",
        "drive_preview", "annotate_preview", "gui_tour", "browser_vault"
    ]

    static func discover(tool: String, args: [String: JSONValue], result: [String: JSONValue],
                         output: String?, summary: String?, diff: String?) -> [Self] {
        guard !ignored.contains(tool), tool != "desktop_preview" || args["action"]?.string == "open" else { return [] }
        var found = [Self]()
        func add(_ raw: String?) {
            guard let raw, let candidate = parse(raw), !found.contains(candidate) else { return }
            found.append(candidate)
            if found.count > limit { found.removeFirst() }
        }
        // Successful writes and navigation can report just "ok", leaving the destination on the original call.
        // For other tools only inspect their result, never a command or arbitrary argument.
        let namedTarget = ChangedFiles.isEditTool(tool) || tool == "desktop_preview" || tool == "browser_navigate"
        for object in namedTarget ? [args, result] : [result] {
            for key in ["url", "preview", "target", "path", "file_path", "file", "filepath", "target_file"] {
                add(object[key]?.string)
            }
        }
        if found.isEmpty, ChangedFiles.isEditTool(tool), let diff {
            add(ChangedFiles.path(args: [:], diff: diff))
        }
        // The common dev-server case is a line of terminal output, sometimes with ANSI styling or Markdown punctuation.
        if ["terminal", "execute_code", "process", "process_manage"].contains(tool) {
            for case let raw? in [output, summary] where raw.utf8.count <= 8192 {
                let text = raw.contains("\u{1B}") ? BackgroundProcess.cleanOutput(raw) : raw
                if text.contains("://") {
                    for match in links.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                        guard let range = Range(match.range, in: text) else { continue }
                        var address = text[range]
                        while let last = address.last, ".,;)}>".contains(last) { address.removeLast() }
                        add(String(address))
                    }
                }
                if text.localizedCaseInsensitiveContains(".htm") {
                    for file in FileLinks.bare(in: text) { add(file.path) }
                }
            }
        }
        return found
    }

    /// Most recent first. A short recent window keeps both a cache replacement and a long live turn bounded.
    /// `webPages` is false where a page on the bot's computer can't be opened (iPhone and iPad): every web suggestion
    /// is a loopback address, so there it would only lead to the "can't be shown" notice.
    static func recent(in messages: [ChatMessage], folder: String?, webPages: Bool = true,
                       detail: (String, String) -> ToolDetail?) -> [Self] {
        var items = [Self]()
        for message in messages.suffix(64).reversed() where message.role == .assistant {
            for case .tool(let call) in message.parts.reversed() where call.state == .done && call.outputRisk == nil {
                guard let output = detail(message.id, call.id), !output.failed else { continue }
                for hint in output.previewSuggestions.reversed() {
                    if case .web = hint, !webPages { continue }
                    guard let item = hint.resolved(in: folder), !items.contains(item) else { continue }
                    items.append(item)
                    if items.count == limit { return items }
                }
            }
        }
        return items
    }
}

/// Hiding a link leaves tabs and servers untouched. Only opaque fingerprints of the chat and exact target are saved.
struct PreviewSuggestionDismissals {
    private let defaults: UserDefaults
    private let key = "chat.previewSuggestions.dismissed.v1"

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    private func id(_ item: PreviewSuggestion, in scope: String) -> String {
        Data(SHA256.hash(data: Data("\(scope)\u{0}\(item.target)".utf8))).base64EncodedString()
    }

    func dismiss(_ item: PreviewSuggestion, in scope: String) {
        var ids = defaults.stringArray(forKey: key) ?? []
        let fingerprint = id(item, in: scope)
        guard !ids.contains(fingerprint) else { return }
        ids.append(fingerprint)
        defaults.set(Array(ids.suffix(256)), forKey: key)
    }

    func visible(_ items: [PreviewSuggestion], in scope: String) -> [PreviewSuggestion] {
        guard let ids = defaults.stringArray(forKey: key), !ids.isEmpty else { return items }
        return items.filter { !ids.contains(id($0, in: scope)) }
    }
}
