// [voice-surfaces] What HQ on Apple Watch and HQ on the iPhone say to each other over WatchConnectivity. Compiled into
// both apps (project.yml), so it stays Foundation-only and `nonisolated`.
//
// The Watch never reaches Hermes (watchOS has no general WebSockets, TN3135, and no Tailscale). The iPhone pushes the
// bots chosen for the Watch with `updateApplicationContext` (`WatchAgentList`), and runs each spoken turn the Watch
// starts with `sendMessageData` (`WatchVoiceMessage`), answering on the same road. Audio goes in chunks small enough
// for one message each.

import Foundation

/// One bot the Watch offers.
nonisolated struct WatchAgent: Codable, Equatable, Hashable, Sendable, Identifiable {
    /// The Hermes profile (the bot's id).
    var profile: String
    var name: String
    var id: String { profile }
}

/// The application context: the bots for the Watch, in order. `signedIn` false: the iPhone has nobody signed in.
nonisolated struct WatchAgentList: Codable, Equatable, Sendable {
    static let contextKey = "hq.watch.agents"
    var agents: [WatchAgent]
    var signedIn: Bool

    static let empty = WatchAgentList(agents: [], signedIn: false)

    var context: [String: Any] {
        guard let data = try? WatchVoiceCoding.encode(self) else { return [:] }
        return [Self.contextKey: data]
    }

    init(agents: [WatchAgent], signedIn: Bool) {
        self.agents = agents
        self.signedIn = signedIn
    }

    init?(context: [String: Any]) {
        guard let data = context[Self.contextKey] as? Data, let list = try? WatchVoiceCoding.decode(WatchAgentList.self, from: data) else {
            return nil
        }
        self = list
    }
}

/// How a turn's audio is written.
nonisolated enum WatchAudioFormat: String, Codable, Sendable {
    /// AAC in an MPEG-4 container (`.m4a`): what the Watch records, 16 kHz mono.
    case m4a
    /// Whatever the gateway's text to speech made, by its MIME type (`mime`).
    case clip

    static let recordSampleRate: Double = 16_000
}

nonisolated enum WatchVoiceMessage: Codable, Equatable, Sendable {
    // Watch → iPhone
    /// A turn begins. `transcript` when the Watch heard the words itself; otherwise its audio follows in `audio`
    /// chunks, the last one marked.
    case startTurn(turn: String, profile: String, transcript: String?)
    case audio(turn: String, index: Int, data: Data, last: Bool)
    /// Stop the turn: no more of its reply is wanted.
    case interrupt(turn: String)

    // iPhone → Watch
    /// The words the iPhone heard in the Watch's audio.
    case heard(turn: String, text: String)
    /// More of the reply's words (`text` is the reply so far).
    case replyText(turn: String, text: String)
    /// Part of the reply's speech. The reply is spoken as clips of a sentence or a few, in order (`clip` from 0); a
    /// clip larger than one message comes in parts (`part` from 0, `endOfClip` on its last). `endOfReply` marks the
    /// reply's final clip.
    case replyAudio(turn: String, clip: Int, part: Int, data: Data, mime: String, endOfClip: Bool, endOfReply: Bool)
    case turnDone(turn: String)
    /// The turn ended without a reply; `message` is a sentence for the Watch's screen.
    case error(turn: String, message: String)

    var turn: String {
        switch self {
        case .startTurn(let turn, _, _), .audio(let turn, _, _, _), .interrupt(let turn), .heard(let turn, _),
             .replyText(let turn, _), .replyAudio(let turn, _, _, _, _, _, _), .turnDone(let turn), .error(let turn, _):
            turn
        }
    }

    func encoded() throws -> Data { try WatchVoiceCoding.encode(self) }

    static func decoded(_ data: Data) throws -> WatchVoiceMessage { try WatchVoiceCoding.decode(WatchVoiceMessage.self, from: data) }
}

nonisolated enum WatchVoiceCoding {
    /// Binary property lists carry `Data` as bytes (JSON would grow audio by a third).
    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(value)
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try PropertyListDecoder().decode(type, from: data)
    }

    /// The most audio one message carries. WatchConnectivity refuses large messages; this leaves room for the envelope.
    static let chunkBytes = 48 * 1024

    /// `data` cut into chunks of at most `size` bytes (one empty chunk for empty data, so a last marker always goes).
    static func chunks(_ data: Data, size: Int = chunkBytes) -> [Data] {
        guard !data.isEmpty, size > 0 else { return [Data()] }
        return stride(from: 0, to: data.count, by: size).map { start in
            data.subdata(in: data.startIndex.advanced(by: start)..<data.startIndex.advanced(by: min(start + size, data.count)))
        }
    }
}

/// Puts a turn's audio chunks back together, whatever order they arrive in. Pure: the iPhone keeps one per turn.
nonisolated struct WatchAudioAssembly: Sendable, Equatable {
    private(set) var parts: [Int: Data] = [:]
    private(set) var lastIndex: Int?

    /// Takes a chunk; true once every chunk up to the last has arrived.
    mutating func add(index: Int, data: Data, last: Bool) -> Bool {
        guard index >= 0, index < 4096 else { return isComplete }
        parts[index] = data
        if last { lastIndex = index }
        return isComplete
    }

    var isComplete: Bool {
        guard let lastIndex else { return false }
        return (0...lastIndex).allSatisfy { parts[$0] != nil }
    }

    /// The whole take, once complete.
    var data: Data? {
        guard isComplete, let lastIndex else { return nil }
        return (0...lastIndex).reduce(into: Data()) { $0.append(parts[$1]!) }
    }
}
