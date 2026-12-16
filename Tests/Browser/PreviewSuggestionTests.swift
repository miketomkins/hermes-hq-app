import Foundation
import Testing
import UIKit
@testable import HermesHQNative

@MainActor
struct PreviewSuggestionTests {
    private func detail(_ name: String = "terminal", args: [String: JSONValue] = [:], result: JSONValue?,
                        error: Bool = false, diff: String? = nil) -> ToolDetail {
        ToolPresentation.detail(args: args, argsText: nil, result: result, isError: error, inlineDiff: diff,
                                payloadRef: nil, toolName: name)
    }

    @Test func addressesPreservePortsPathsQueriesAndFragments() {
        let output = """
        Local: http://localhost:8080/?theme=light#top
        [switch](http://localhost:8080/?theme=dark#top)
        http://localhost:8080/?theme=dark#end
        http://localhost:8081/?theme=dark#end
        """
        let links = detail(result: ["stdout": .string(output), "exit_code": 0]).previewSuggestions
        #expect(links.map(\.target) == [
            "http://localhost:8080/?theme=light#top", "http://localhost:8080/?theme=dark#top",
            "http://localhost:8080/?theme=dark#end", "http://localhost:8081/?theme=dark#end",
        ])
        let explicit = detail("desktop_preview", args: ["action": "open", "url": "http://localhost:8080"],
                              result: ["success": true, "url": "http://LOCALHOST:8080/"])
        #expect(explicit.previewSuggestions == [.web("http://localhost:8080/")])
        #expect(explicit.slimmedForCache(keepDiff: false).previewSuggestions.isEmpty)
        let structured = detail("dev_server", result: .string(#"{"url":"https://[::1]:4000/a%20b?x=a%2Bb#c"}"#))
        #expect(structured.previewSuggestions == [.web("https://[::1]:4000/a%20b?x=a%2Bb#c")])
    }

    @Test func jsonEscapesAndTerminalFormattingKeepExactTargets() {
        let escaped = detail("dev_server", result: .string(#"{"success":true,"url":"http:\/\/127.0.0.1:4242\/?mode=a%2Fb\u0026theme=dark#x"}"#))
        #expect(escaped.previewSuggestions == [.web("http://127.0.0.1:4242/?mode=a%2Fb&theme=dark#x")])
        let output = """
        Local: \u{001B}[36mhttp://localhost:5173/index.html?x=a%23b#first\u{001B}[0m
        Saved /tmp/results.HTML and file:///tmp/my%20report.htm.
        """
        #expect(detail(result: ["stdout": .string(output)]).previewSuggestions == [
            .web("http://localhost:5173/index.html?x=a%23b#first"), .html("/tmp/my report.htm"), .html("/tmp/results.HTML"),
        ])
    }

    @Test func excludeIncompleteFailedUnrelatedOrUnsafeLinks() {
        let result: JSONValue = ["url": "http://localhost:8000/", "success": true]
        for tool in ["read_file", "list_files", "search_files", "drive_preview", "annotate_preview"] {
            #expect(detail(tool, result: result).previewSuggestions.isEmpty)
        }
        #expect(detail("desktop_preview", args: ["action": "close"], result: result).previewSuggestions.isEmpty)
        #expect(detail("write_file", args: ["path": "/tmp/index.html"], result: nil).previewSuggestions.isEmpty)
        #expect(detail("write_file", args: ["path": "/tmp/index.html"], result: false).previewSuggestions.isEmpty)
        #expect(detail("upload", args: ["path": "/tmp/index.html"], result: true).previewSuggestions.isEmpty)
        #expect(detail(result: result, error: true).previewSuggestions.isEmpty)
        #expect(detail(result: ["stdout": "http://127.0.0.1:4321", "exit_code": 1]).previewSuggestions.isEmpty)
        #expect(detail(result: ["url": "http://localhost:4000", "success": false]).previewSuggestions.isEmpty)
        #expect(detail(args: ["command": "echo http://localhost:4000"], result: ["success": true]).previewSuggestions.isEmpty)
        for invalid in ["javascript:bad()", "data:text/html,hi", "http://localhost.example.com/",
                        "http://user@localhost:4321/", "http://localhost:70000/", "http://localhost:0/",
                        "file://example.com/a.htm", "https://example.com/a.html", "//example.com/index.html"] {
            #expect(detail(result: ["url": .string(invalid)]).previewSuggestions.isEmpty)
        }
    }

    /// A browser's DevTools endpoints are controls, not pages. Docs or scripts that print one (`curl -X PUT
    /// "http://127.0.0.1:9222/json/new?https://…"`) must not turn into a chip that says the bot opened it.
    @Test func browserControlEndpointsAreNotPages() {
        let output = """
        curl -s -X PUT "http://127.0.0.1:9222/json/new?https://example.com/page"
        curl -s http://localhost:9222/json/activate/ABC123
        curl -s http://127.0.0.1:9222/json/list
        curl -s http://[::1]:9222/json
        ws://127.0.0.1:9222/devtools/browser/abc-123
        http://127.0.0.1:9222/devtools/inspector.html?ws=127.0.0.1:9222/devtools/page/abc
        Local: http://localhost:5173/
        """
        for tool in ["terminal", "execute_code"] {
            #expect(detail(tool, result: ["stdout": .string(output), "exit_code": 0]).previewSuggestions
                    == [.web("http://localhost:5173/")])
        }
        #expect(detail("dev_server", result: ["url": "http://127.0.0.1:9222/json/version"]).previewSuggestions.isEmpty)
        // Only the endpoint paths are controls: the port and look-alike paths stay previewable.
        let pages = "http://127.0.0.1:9222/ http://localhost:3000/json-viewer/ http://localhost:3000/api/json/x"
        #expect(detail(result: ["stdout": .string(pages)]).previewSuggestions.map(\.target) == [
            "http://127.0.0.1:9222/", "http://localhost:3000/json-viewer/", "http://localhost:3000/api/json/x",
        ])
    }

    @Test func htmlFilesResolveInsideChatFolder() {
        let fromWrite = detail("write_file", args: ["path": "./dist/My Page.html"], result: ["success": true])
        let fromPatch = detail("patch", result: ["success": true], diff: "--- a/start.htm\n+++ b/start.htm\n+hello")
        let fromURI = detail(result: ["preview": "file:///tmp/my%20page.htm"])
        let results = ["1": fromWrite, "2": fromPatch, "3": fromURI]
        let message = row(["1", "2", "3"])
        let links = PreviewSuggestion.recent(in: [message], folder: "/Users/me/project") { _, call in results[call] }
        #expect(links == [.html("/tmp/my page.htm"), .html("/Users/me/project/start.htm"),
                          .html("/Users/me/project/dist/My Page.html")])
        #expect(PreviewSuggestion.recent(in: [message], folder: nil) { _, call in results[call] } == [.html("/tmp/my page.htm")])
    }

    /// A phone can't open a page on the bot's computer (`PreviewTarget` makes every loopback address unreachable
    /// there), so it offers no web chips at all. Files still come through.
    @Test func devicesThatCantReachLoopbackOfferNoWebPages() {
        let results = [
            "1": detail(result: ["stdout": "Local: http://localhost:5173/", "exit_code": 0]),
            "2": detail(result: ["preview": "file:///tmp/report.html"]),
        ]
        let message = row(["1", "2"])
        let everywhere = PreviewSuggestion.recent(in: [message], folder: nil) { _, call in results[call] }
        #expect(everywhere == [.html("/tmp/report.html"), .web("http://localhost:5173/")])
        let phone = PreviewSuggestion.recent(in: [message], folder: nil, webPages: false) { _, call in results[call] }
        #expect(phone == [.html("/tmp/report.html")])
    }

    private func row(_ calls: [String], role: ChatMessage.Role = .assistant) -> ChatMessage {
        ChatMessage(id: "sample", role: role, parts: calls.map { id in
            .tool(ToolCall(id: id, name: "terminal", title: "Test", argsText: nil, summary: nil,
                           state: .done, durationSeconds: nil))
        })
    }

    @Test func recentDeduplicatesAndDropsRiskyOrRewoundOutput() {
        let message = row(["1", "2", "3", "4", "5", "2"])
        func links(_ messages: [ChatMessage]) -> [String] {
            PreviewSuggestion.recent(in: messages, folder: nil) { _, call in
                detail(result: ["url": .string("http://localhost:3000/#\(call)")])
            }.map(\.target)
        }
        #expect(links([message]) == ["2", "5", "4", "3"].map { "http://localhost:3000/#\($0)" })
        var flagged = row(["2"])
        if case .tool(var call) = flagged.parts[0] {
            call.outputRisk = ToolOutputRisk(risk: "high", findings: [], redacted: true)
            flagged.parts = [.tool(call)]
        }
        #expect(links([flagged, row(["3"], role: .user)]).isEmpty)
        #expect(links([]).isEmpty)
    }

    @Test func dismissIsScopedToOneChatAndExactAddress() throws {
        let suite = "preview-suggestions-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let items: [PreviewSuggestion] = [.web("http://localhost:4000/#first"), .web("http://localhost:4000/#second")]
        PreviewSuggestionDismissals(defaults: defaults).dismiss(items[0], in: "test|otto|chat-a")
        let restored = PreviewSuggestionDismissals(defaults: defaults)
        #expect(restored.visible(items, in: "test|otto|chat-a") == [items[1]])
        #expect(restored.visible(items, in: "test|otto|chat-b") == items)
        #expect(restored.visible(items, in: "test|ivy|chat-a") == items)
        #expect(!String(describing: defaults.persistentDomain(forName: suite)).contains("localhost"))
    }

    @Test func composerButtonsOnlyActOnTheChosenLink() throws {
        let bar = PreviewSuggestionBar()
        var opened: String?
        var dismissed: PreviewSuggestion?
        bar.onOpen = { opened = $0 }
        bar.onDismiss = { dismissed = $0 }
        let links: [PreviewSuggestion] = [.html("/tmp/sample.html"), .web("http://localhost:3000/?page=2#more")]
        bar.show(links)
        #expect(opened == nil && dismissed == nil)
        func button(_ root: UIView, _ id: String) -> UIButton? {
            if let found = root as? UIButton, found.accessibilityIdentifier == id { return found }
            for child in root.subviews { if let found = button(child, id) { return found } }
            return nil
        }
        let open = try #require(button(bar, "composer.preview.open.1"))
        let dismiss = try #require(button(bar, "composer.preview.dismiss.0"))
        open.sendActions(for: .primaryActionTriggered)
        #expect(opened == links[1].target && dismissed == nil)
        dismiss.sendActions(for: .primaryActionTriggered)
        #expect(dismissed == links[0])
    }
}
