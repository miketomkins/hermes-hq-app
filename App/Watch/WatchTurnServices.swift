// [voice-surfaces] The gateway calls behind a Watch turn, on the Ask Bot shortcut's road (`ShareSender`, `AskRoster`):
// its own connection from the Keychain's sign-in, so a turn works while the app is in the background with no window
// and no app model. The message goes to the bot's Bot Chat, so the app shows it and the reply like any other.

import Foundation

nonisolated struct LiveWatchTurnServices: WatchTurnServices {
    /// How long a turn waits for the bot's reply before saying it is still working.
    static let replyWait: Double = 90
    /// The Watch records AAC in an MPEG-4 file.
    static let audioMime = "audio/mp4"

    func transcribe(_ audio: Data, profile: String) async throws -> String {
        let dataURL = "data:\(Self.audioMime);base64," + audio.base64EncodedString()
        let body = try JSONSerialization.data(withJSONObject: ["data_url": dataURL, "mime_type": Self.audioMime], options: .withoutEscapingSlashes)
        let answer = try await rest("/api/audio/transcribe", body: body, profile: profile, timeout: VoiceWire.transcribeTimeout,
                                    doing: "hear what you said")
        return (answer["transcript"]?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func ask(_ text: String, profile: String) async throws -> WatchTurnReply {
        let name = AskRoster.read()?.bots.first { $0.profile == profile }?.name ?? profile
        do {
            let (_, result) = try await AskBotIntent.send(profile: profile, name: name, message: text, wait: true, replyWait: Self.replyWait)
            switch result.reply {
            case .text(let said)?: return .text(said)
            case .asking?: return .asking
            case .failed(let said)?: return .failed(said)
            case .stillWorking?, nil: return .stillWorking
            }
        } catch let error as AskBotError {
            throw WatchTurnFailure(message: error.errorDescription ?? WatchRelayWords.failed(name))
        }
    }

    func speak(_ text: String, profile: String) async throws -> (data: Data, mime: String) {
        let body = try JSONSerialization.data(withJSONObject: ["text": text])
        let answer = try await rest("/api/audio/speak", body: body, profile: profile, timeout: VoiceWire.speakTimeout, doing: "speak the reply")
        guard let url = answer["data_url"]?.string, let decoded = VoiceWire.decodeDataURL(url) else {
            throw WatchTurnFailure(message: "Your gateway sent no audio.")
        }
        let mime = answer["mime_type"]?.string ?? decoded.mime
        guard VoiceWire.canPlay(mime) else { throw WatchTurnFailure(message: VoiceWire.unplayable(mime)) }
        return (decoded.data, mime)
    }

    private func rest(_ path: String, body: Data, profile: String, timeout: TimeInterval, doing what: String) async throws -> JSONValue {
        let answer: ShareRESTAnswer
        do {
            answer = try await ShareSender().rest("POST", path, query: VoiceWire.profileQuery(profile), json: body, roster: AskRoster.read(),
                                                  timeout: timeout)
        } catch let failure as ShareFailure {
            throw WatchTurnFailure(message: AskBotError.words(failure, bot: "").errorDescription ?? failure.message)
        }
        guard let parsed = try? JSONValue.parse(answer.data), parsed.object != nil else {
            throw WatchTurnFailure(message: answer.ok ? "Your gateway’s answer wasn’t understood." : "Couldn’t \(what) (HTTP \(answer.status)).")
        }
        if !answer.ok || parsed["ok"]?.bool == false {
            let said = parsed["detail"]?.string ?? parsed["error"]?.string
            throw WatchTurnFailure(message: said ?? "Couldn’t \(what) (HTTP \(answer.status)).")
        }
        return parsed
    }
}
