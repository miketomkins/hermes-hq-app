import Foundation
import Testing
@testable import HermesHQNative

/// HQ on Apple Watch: the messages (WatchShared/WatchVoiceProtocol.swift) and the iPhone's turn relay
/// (HermesKit/Watch/WatchTurnRelay.swift), with fake gateway services.
@Suite struct WatchVoiceProtocolTests {
    @Test func messagesRoundTrip() throws {
        let audio = Data((0..<300).map { UInt8($0 % 251) })
        let messages: [WatchVoiceMessage] = [
            .startTurn(turn: "t1", profile: "ivy", transcript: nil),
            .startTurn(turn: "t1", profile: "ivy", transcript: "What’s on today?"),
            .audio(turn: "t1", index: 2, data: audio, last: true),
            .interrupt(turn: "t1"),
            .heard(turn: "t1", text: "hello"),
            .replyText(turn: "t1", text: "Hi there."),
            .replyAudio(turn: "t1", clip: 1, part: 0, data: audio, mime: "audio/mpeg", endOfClip: true, endOfReply: false),
            .turnDone(turn: "t1"),
            .error(turn: "t1", message: "Nope."),
        ]
        for message in messages {
            #expect(try WatchVoiceMessage.decoded(message.encoded()) == message)
            #expect(message.turn == "t1")
        }
        // Binary property lists carry audio as bytes, not base64.
        #expect(try WatchVoiceMessage.audio(turn: "t", index: 0, data: Data(count: 40_000), last: true).encoded().count < 41_000)
        #expect(throws: (any Error).self) { try WatchVoiceMessage.decoded(Data("nonsense".utf8)) }
    }

    @Test func agentListRidesInTheContext() {
        let list = WatchAgentList(agents: [WatchAgent(profile: "ivy", name: "Ivy"), WatchAgent(profile: "wren", name: "Wren")], signedIn: true)
        #expect(WatchAgentList(context: list.context) == list)
        #expect(WatchAgentList(context: [:]) == nil)
        #expect(WatchAgentList(context: [WatchAgentList.contextKey: Data("x".utf8)]) == nil)
    }

    @Test func chunksAndAssembly() {
        let data = Data((0..<1000).map { UInt8($0 % 256) })
        let chunks = WatchVoiceCoding.chunks(data, size: 300)
        #expect(chunks.map(\.count) == [300, 300, 300, 100])
        #expect(WatchVoiceCoding.chunks(Data()) == [Data()])
        var assembly = WatchAudioAssembly()
        // Out of order, the last first.
        let step1 = assembly.add(index: 3, data: chunks[3], last: true)
        #expect(!step1)
        let step2 = assembly.add(index: 1, data: chunks[1], last: false)
        #expect(!step2)
        let step3 = assembly.add(index: 0, data: chunks[0], last: false)
        #expect(!step3)
        #expect(assembly.data == nil)
        let step4 = assembly.add(index: 2, data: chunks[2], last: false)
        #expect(step4)
        #expect(assembly.data == data)
        #expect(!WatchAudioAssembly().isComplete)
        var bad = WatchAudioAssembly()
        let negative = bad.add(index: -1, data: Data([1]), last: true)
        let huge = bad.add(index: 99_999, data: Data([1]), last: true)
        #expect(!negative && !huge)
    }

    @Test func replyIsCutIntoClips() {
        #expect(WatchRelayPlan.clips("") == [])
        #expect(WatchRelayPlan.clips("Sure. The meeting moved to three o’clock, in the small room upstairs.").count == 1)
        let long = (1...30).map { "This is sentence number \($0) of a long reply that goes on." }.joined(separator: " ")
        let clips = WatchRelayPlan.clips(long)
        #expect(clips.count > 2)
        #expect(clips.count <= WatchRelayPlan.maxClips)
        #expect(clips[0].hasPrefix("This is sentence number 1 "))
        #expect(clips.dropFirst(2).allSatisfy { $0.count <= WatchRelayPlan.clipLength })
        // Markdown is cleaned for speech.
        #expect(!WatchRelayPlan.clips("**Bold** words here, and `code`.").joined().contains("**"))
    }
}

nonisolated final class FakeWatchServices: WatchTurnServices, @unchecked Sendable {
    private let lock = NSLock()
    var heard = "Turn on the porch light"
    var reply: WatchTurnReply = .text("Done. The porch light is on.")
    var speakFails = false
    var askDelay: Duration = .zero
    private(set) var asked: [(String, String)] = []
    private(set) var spoken: [String] = []
    private(set) var transcribed: [Int] = []

    func transcribe(_ audio: Data, profile: String) async throws -> String {
        lock.withLock { transcribed.append(audio.count) }
        return lock.withLock { heard }
    }

    func ask(_ text: String, profile: String) async throws -> WatchTurnReply {
        lock.withLock { asked.append((text, profile)) }
        if askDelay != .zero { try await Task.sleep(for: askDelay) }
        return lock.withLock { reply }
    }

    func speak(_ text: String, profile: String) async throws -> (data: Data, mime: String) {
        if lock.withLock({ speakFails }) { throw WatchTurnFailure(message: "no voice") }
        lock.withLock { spoken.append(text) }
        return (Data(repeating: 7, count: 100_000), "audio/mpeg")
    }
}

@MainActor @Suite(.serialized) struct WatchTurnRelayTests {
    private func relay(_ services: FakeWatchServices) -> (WatchTurnRelay, () -> [WatchVoiceMessage]) {
        var sent: [WatchVoiceMessage] = []
        let relay = WatchTurnRelay(services: services) { sent.append($0) }
        relay.name = { $0.capitalized }
        return (relay, { sent })
    }

    private func settle(_ relay: WatchTurnRelay) async {
        for _ in 0..<200 where relay.isBusy { try? await Task.sleep(for: .milliseconds(10)) }
    }

    @Test func audioTurnIsHeardAskedAndSpoken() async {
        let services = FakeWatchServices()
        let (relay, sent) = relay(services)
        var busy: [Bool] = []
        relay.onBusyChange = { busy.append($0) }
        relay.receive(.startTurn(turn: "t", profile: "ivy", transcript: nil))
        relay.receive(.audio(turn: "t", index: 1, data: Data(count: 10), last: true))
        #expect(services.transcribed.isEmpty)       // waits for every chunk
        relay.receive(.audio(turn: "t", index: 0, data: Data(count: 20), last: false))
        await settle(relay)
        #expect(services.transcribed == [30])
        #expect(services.asked.map(\.0) == ["Turn on the porch light"])
        #expect(services.asked.map(\.1) == ["ivy"])
        let messages = sent()
        #expect(messages.first == .heard(turn: "t", text: "Turn on the porch light"))
        #expect(messages.dropFirst().first == .replyText(turn: "t", text: "Done. The porch light is on."))
        #expect(messages.last == .turnDone(turn: "t"))
        // 100 000 bytes of speech go in three parts, the last marked.
        let audio = messages.compactMap { message -> (Int, Bool, Bool)? in
            if case .replyAudio(_, _, let part, _, _, let endOfClip, let endOfReply) = message { return (part, endOfClip, endOfReply) }
            return nil
        }
        #expect(audio.map(\.0) == [0, 1, 2])
        #expect(audio.map(\.1) == [false, false, true])
        #expect(audio.map(\.2) == [false, false, true])
        #expect(busy == [true, false])
    }

    @Test func wordsFromTheWatchSkipHearing() async {
        let services = FakeWatchServices()
        let (relay, sent) = relay(services)
        relay.receive(.startTurn(turn: "t", profile: "wren", transcript: "  Hello  "))
        await settle(relay)
        #expect(services.transcribed.isEmpty)
        #expect(services.asked.map(\.0) == ["Hello"])
        #expect(!sent().contains { if case .heard = $0 { true } else { false } })
        #expect(sent().last == .turnDone(turn: "t"))
    }

    @Test func nothingHeardIsSaid() async {
        let services = FakeWatchServices()
        services.heard = "  "
        let (relay, sent) = relay(services)
        relay.receive(.startTurn(turn: "t", profile: "ivy", transcript: nil))
        relay.receive(.audio(turn: "t", index: 0, data: Data(count: 5), last: true))
        await settle(relay)
        #expect(services.asked.isEmpty)
        #expect(sent() == [.error(turn: "t", message: WatchRelayWords.nothingHeard)])
    }

    @Test func replyEndingsInWords() async {
        for (reply, words) in [(WatchTurnReply.stillWorking, WatchRelayWords.stillWorking("Ivy")),
                               (.asking, WatchRelayWords.asking("Ivy")),
                               (.failed(""), WatchRelayWords.failed("Ivy")),
                               (.failed("The model is offline."), "The model is offline.")] {
            let services = FakeWatchServices()
            services.reply = reply
            let (relay, sent) = relay(services)
            relay.receive(.startTurn(turn: "t", profile: "ivy", transcript: "hi"))
            await settle(relay)
            #expect(sent() == [.error(turn: "t", message: words)])
        }
    }

    @Test func speechThatFailsStillEndsTheTurn() async {
        let services = FakeWatchServices()
        services.speakFails = true
        let (relay, sent) = relay(services)
        relay.receive(.startTurn(turn: "t", profile: "ivy", transcript: "hi"))
        await settle(relay)
        #expect(sent() == [.replyText(turn: "t", text: "Done. The porch light is on."), .turnDone(turn: "t")])
    }

    @Test func interruptAndANewTurnStopTheOld() async {
        let services = FakeWatchServices()
        services.askDelay = .milliseconds(150)
        let (relay, sent) = relay(services)
        relay.receive(.startTurn(turn: "a", profile: "ivy", transcript: "first"))
        relay.receive(.startTurn(turn: "b", profile: "juno", transcript: "second"))
        await settle(relay)
        #expect(!sent().contains { $0.turn == "a" })
        #expect(sent().last == .turnDone(turn: "b"))
        relay.receive(.startTurn(turn: "c", profile: "ivy", transcript: "third"))
        relay.receive(.interrupt(turn: "c"))
        #expect(!relay.isBusy)
        try? await Task.sleep(for: .milliseconds(250))
        #expect(!sent().contains { $0.turn == "c" })
        // Audio for a turn that never started is ignored.
        relay.receive(.audio(turn: "zzz", index: 0, data: Data(count: 1), last: true))
        #expect(!relay.isBusy)
    }
}

@Suite struct VoicePhoneBotsTests {
    private func record(_ profile: String) -> VoiceBotRecord {
        let account = VoiceBotCatalog.account(url: "https://example.com", username: "me")
        let key = VoiceBotCatalog.key(profile: profile)
        return VoiceBotRecord(id: VoiceBotCatalog.id(account: account, key: key), name: profile.capitalized, key: key, account: account)
    }

    @Test func talkToBotOffersTheVoiceBotsInOrder() {
        let records = ["otto", "herald", "ivy", "wren"].map(record)
        #expect(VoicePhoneBots.ordered(records, phone: nil).map(\.name) == ["Otto", "Herald", "Ivy", "Wren"])
        #expect(VoicePhoneBots.ordered(records, phone: ["wren", "ivy", "juno"]).map(\.name) == ["Wren", "Ivy"])
        #expect(VoicePhoneBots.ordered(records, phone: []).isEmpty)
    }

    @Test func storedListWritesOnlyChanges() throws {
        let defaults = try #require(UserDefaults(suiteName: "voice-phone-bots-\(UUID().uuidString)"))
        #expect(VoicePhoneBots.profiles(defaults) == nil)
        #expect(VoicePhoneBots.store(["ivy", "wren"], defaults))
        #expect(!VoicePhoneBots.store(["ivy", "wren"], defaults))
        #expect(VoicePhoneBots.profiles(defaults) == ["ivy", "wren"])
        VoicePhoneBots.clear(defaults)
        #expect(VoicePhoneBots.profiles(defaults) == nil)
    }
}
