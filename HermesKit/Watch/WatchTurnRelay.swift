// [voice-surfaces] One spoken turn from the Apple Watch, run on the iPhone (App/Watch/WatchRelay.swift owns the
// WatchConnectivity session). The Watch sends the words it heard, or its audio; this hears the audio with the gateway's
// speech to text, sends the words to the bot's Bot Chat (where they show like any other message), waits for the reply,
// and sends back its words and its speech, a sentence or a few at a time. The services are injected: the app's go
// through the same road as the Ask Bot shortcut (it works with the app in the background, with no window).

import Foundation

/// How a turn's reply ended (Ask Bot's `ShareReply`, without the Share types).
nonisolated enum WatchTurnReply: Equatable, Sendable {
    case text(String)
    case stillWorking
    case asking
    case failed(String)
}

/// A step failed; `message` is a sentence for the Watch's screen.
nonisolated struct WatchTurnFailure: Error, Equatable, Sendable {
    let message: String
}

nonisolated protocol WatchTurnServices: Sendable {
    /// Speech to text on the gateway, for `profile`'s voice settings. Empty words are an answer.
    func transcribe(_ audio: Data, profile: String) async throws -> String
    /// The words sent to `profile`'s Bot Chat, and the reply.
    func ask(_ text: String, profile: String) async throws -> WatchTurnReply
    /// One clip of speech in `profile`'s voice.
    func speak(_ text: String, profile: String) async throws -> (data: Data, mime: String)
}

@MainActor final class WatchTurnRelay {
    private let services: any WatchTurnServices
    private let send: (WatchVoiceMessage) -> Void
    /// A bot's name by profile, for the sentences the Watch shows.
    var name: (String) -> String = { $0 }
    /// True while a turn runs (the app holds a background task then).
    var onBusyChange: ((Bool) -> Void)?

    private struct Turn {
        var profile: String
        var audio = WatchAudioAssembly()
        var task: Task<Void, Never>?
    }
    private var turns: [String: Turn] = [:] {
        didSet { if turns.isEmpty != oldValue.isEmpty { onBusyChange?(!turns.isEmpty) } }
    }

    init(services: any WatchTurnServices, send: @escaping (WatchVoiceMessage) -> Void) {
        self.services = services
        self.send = send
    }

    var isBusy: Bool { !turns.isEmpty }

    func receive(_ message: WatchVoiceMessage) {
        switch message {
        case .startTurn(let turn, let profile, let transcript):
            // One turn at a time: a new one ends the one before.
            for other in turns.keys where other != turn { cancel(other) }
            guard turns[turn] == nil else { return }
            turns[turn] = Turn(profile: profile)
            let words = transcript?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !words.isEmpty { begin(turn, profile: profile, words: words, audio: nil) }
        case .audio(let turn, let index, let data, let last):
            guard var current = turns[turn], current.task == nil else { return }
            let complete = current.audio.add(index: index, data: data, last: last)
            turns[turn] = current
            if complete, let take = current.audio.data { begin(turn, profile: current.profile, words: nil, audio: take) }
        case .interrupt(let turn):
            cancel(turn)
        case .heard, .replyText, .replyAudio, .turnDone, .error:
            break
        }
    }

    /// Everything stops (sign-out, the Watch went away).
    func cancelAll() {
        for turn in turns.keys { cancel(turn) }
    }

    private func cancel(_ turn: String) {
        turns[turn]?.task?.cancel()
        turns[turn] = nil
    }

    private func begin(_ turn: String, profile: String, words: String?, audio: Data?) {
        let services = self.services
        let bot = name(profile)
        let task = Task { [weak self] in
            let outgoing: (WatchVoiceMessage) -> Bool = { message in
                guard let self, !Task.isCancelled, self.turns[turn] != nil else { return false }
                self.send(message)
                return true
            }
            await Self.run(turn: turn, profile: profile, bot: bot, words: words, audio: audio, services: services, send: outgoing)
            self?.turns[turn] = nil
        }
        turns[turn]?.task = task
    }

    /// The turn, start to end. Every path ends with `turnDone` or `error` unless the turn was stopped.
    private static func run(turn: String, profile: String, bot: String, words: String?, audio: Data?,
                            services: any WatchTurnServices, send: (WatchVoiceMessage) -> Bool) async {
        do {
            var text = words ?? ""
            if text.isEmpty, let audio {
                text = try await services.transcribe(audio, profile: profile).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { _ = send(.error(turn: turn, message: WatchRelayWords.nothingHeard)); return }
                guard send(.heard(turn: turn, text: text)) else { return }
            }
            guard !text.isEmpty else { _ = send(.error(turn: turn, message: WatchRelayWords.nothingHeard)); return }
            let reply = try await services.ask(text, profile: profile)
            guard !Task.isCancelled else { return }
            switch reply {
            case .text(let said):
                guard send(.replyText(turn: turn, text: said)) else { return }
                let clips = WatchRelayPlan.clips(said)
                speaking: for (clipIndex, clip) in clips.enumerated() {
                    let speech: (data: Data, mime: String)
                    do {
                        speech = try await services.speak(clip, profile: profile)
                    } catch {
                        // The words are on the Watch already: the turn ends without the rest of its speech.
                        AppLog.note("watch", "speak failed at clip \(clipIndex + 1) of \(clips.count)")
                        break speaking
                    }
                    let parts = WatchVoiceCoding.chunks(speech.data)
                    for (partIndex, part) in parts.enumerated() {
                        let endOfClip = partIndex == parts.count - 1
                        let message = WatchVoiceMessage.replyAudio(turn: turn, clip: clipIndex, part: partIndex, data: part, mime: speech.mime,
                                                                   endOfClip: endOfClip, endOfReply: endOfClip && clipIndex == clips.count - 1)
                        guard send(message) else { return }
                    }
                }
                _ = send(.turnDone(turn: turn))
            case .stillWorking:
                _ = send(.error(turn: turn, message: WatchRelayWords.stillWorking(bot)))
            case .asking:
                _ = send(.error(turn: turn, message: WatchRelayWords.asking(bot)))
            case .failed(let said):
                _ = send(.error(turn: turn, message: said.isEmpty ? WatchRelayWords.failed(bot) : said))
            }
        } catch let failure as WatchTurnFailure {
            _ = send(.error(turn: turn, message: failure.message))
        } catch is CancellationError {
            return
        } catch {
            _ = send(.error(turn: turn, message: (error as? LocalizedError)?.errorDescription ?? WatchRelayWords.failed(bot)))
        }
    }
}

/// How a reply is cut for speech.
nonisolated enum WatchRelayPlan {
    /// The first clip is one sentence, so speech starts soon; later clips gather sentences up to about this length.
    static let clipLength = 240
    /// The most clips one reply is spoken in; the rest is left to read.
    static let maxClips = 12

    static func clips(_ reply: String) -> [String] {
        let spoken = SpeechText.sanitizeForSpeech(reply)
        let sentences = SpeechText.cutSentences(spoken, flush: true).sentences
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        var clips: [String] = []
        for sentence in sentences {
            if clips.count > 1, let last = clips.last, last.count + sentence.count + 1 <= clipLength {
                clips[clips.count - 1] = last + " " + sentence
            } else if clips.count == 1, clips[0].count < 40, clips[0].count + sentence.count + 1 <= clipLength {
                clips[0] += " " + sentence     // a very short first sentence ("Sure.") takes the next with it
            } else {
                clips.append(sentence)
            }
        }
        return Array(clips.prefix(maxClips))
    }
}

/// Every sentence the relay puts on the Watch's screen.
nonisolated enum WatchRelayWords {
    static let nothingHeard = "Didn’t catch that. Try again."
    static let notSignedIn = "Open HQ on your iPhone and sign in."
    static func stillWorking(_ bot: String) -> String { "\(bot) is still working on it. The reply will be in the chat." }
    static func asking(_ bot: String) -> String { "\(bot) is asking you something. Answer in HQ on your iPhone." }
    static func failed(_ bot: String) -> String { "\(bot) couldn’t finish replying. Check the chat in HQ." }
}
