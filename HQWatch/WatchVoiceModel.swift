// [voice-surfaces] HQ on Apple Watch: talk to the bots chosen for the Watch. The Watch never reaches Hermes; the
// iPhone runs every turn (App/Watch/WatchRelay.swift) and answers with the reply's words and speech
// (WatchShared/WatchVoiceProtocol.swift). watchOS has no on-wrist speech-to-text API for apps, so the Watch always
// sends its audio: AAC, 16 kHz mono.

import AVFoundation
import Foundation
import Observation
import WatchConnectivity
import WatchKit

@MainActor @Observable
final class WatchVoiceModel: NSObject {
    enum Phase: Equatable {
        case idle
        case listening
        case sending
        case thinking
        case speaking
        case failed(String)
    }

    private(set) var agents: [WatchAgent] = []
    private(set) var signedIn = false
    private(set) var phase: Phase = .idle
    /// What the iPhone heard, then the reply's words.
    private(set) var heard = ""
    private(set) var reply = ""
    var selected: String? {
        didSet { UserDefaults.standard.set(selected, forKey: Self.selectedKey) }
    }

    static let selectedKey = "hq.watch.selected"
    /// The longest take: past it the take is sent as it is.
    static let maxTake: TimeInterval = 60

    private var turn: String?
    private var recorder: AVAudioRecorder?
    private var takeTimer: Task<Void, Never>?
    private var player: AVAudioPlayer?
    private var playback = WatchPlaybackQueue()
    private var replyEnded = false

    override init() {
        selected = UserDefaults.standard.string(forKey: Self.selectedKey)
        super.init()
    }

    func activate() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        session.activate()
    }

    var selectedAgent: WatchAgent? { agents.first { $0.profile == selected } ?? agents.first }

    // MARK: The button

    /// The one button: listen, send, or stop what is happening.
    func tapped(_ agent: WatchAgent) {
        switch phase {
        case .idle, .failed: startListening(agent)
        case .listening: finishListening()
        case .sending, .thinking, .speaking: stop()
        }
    }

    private func startListening(_ agent: WatchAgent) {
        selected = agent.profile
        heard = ""
        reply = ""
        let id = UUID().uuidString
        let file = Self.takeURL(id)
        do {
            let audio = AVAudioSession.sharedInstance()
            try audio.setCategory(.playAndRecord, mode: .default, options: [.duckOthers])
            try audio.setActive(true)
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: WatchAudioFormat.recordSampleRate,
                AVNumberOfChannelsKey: 1,
                AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue,
            ]
            let recorder = try AVAudioRecorder(url: file, settings: settings)
            guard recorder.record() else { throw WatchVoiceError.couldNotRecord }
            self.recorder = recorder
            turn = id
            phase = .listening
            WKInterfaceDevice.current().play(.start)
            takeTimer = Task { [weak self] in
                try? await Task.sleep(for: .seconds(Self.maxTake))
                guard !Task.isCancelled, self?.phase == .listening else { return }
                self?.finishListening()
            }
        } catch {
            fail("Couldn’t start the microphone.")
        }
    }

    private func finishListening() {
        takeTimer?.cancel()
        guard let recorder, let turn, let profile = selectedAgent?.profile else { return }
        recorder.stop()
        self.recorder = nil
        let file = recorder.url
        guard let take = try? Data(contentsOf: file), !take.isEmpty else { fail("Nothing was recorded."); return }
        try? FileManager.default.removeItem(at: file)
        WKInterfaceDevice.current().play(.click)
        phase = .sending
        guard send(.startTurn(turn: turn, profile: profile, transcript: nil)) else { return }
        let chunks = WatchVoiceCoding.chunks(take)
        for (index, chunk) in chunks.enumerated() {
            guard send(.audio(turn: turn, index: index, data: chunk, last: index == chunks.count - 1)) else { return }
        }
        phase = .thinking
    }

    /// Stops the turn here and on the iPhone (the bot's reply still lands in its chat).
    func stop() {
        takeTimer?.cancel()
        recorder?.stop()
        if let url = recorder?.url { try? FileManager.default.removeItem(at: url) }
        recorder = nil
        player?.stop()
        player = nil
        playback = WatchPlaybackQueue()
        if let turn { _ = send(.interrupt(turn: turn)) }
        turn = nil
        phase = .idle
        releaseAudio()
    }

    private func fail(_ message: String) {
        takeTimer?.cancel()
        recorder?.stop()
        recorder = nil
        player?.stop()
        player = nil
        turn = nil
        phase = .failed(message)
        WKInterfaceDevice.current().play(.failure)
        releaseAudio()
    }

    private func releaseAudio() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    @discardableResult private func send(_ message: WatchVoiceMessage) -> Bool {
        let session = WCSession.default
        guard session.activationState == .activated, session.isReachable else {
            fail("Can’t reach your iPhone. Keep it nearby with HQ signed in.")
            return false
        }
        guard let data = try? message.encoded() else { fail("Couldn’t send that."); return false }
        session.sendMessageData(data, replyHandler: nil) { [weak self] _ in
            Task { @MainActor in self?.fail("Can’t reach your iPhone. Keep it nearby with HQ signed in.") }
        }
        return true
    }

    private static func takeURL(_ id: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("take-\(id).m4a")
    }

    // MARK: From the iPhone

    fileprivate func received(_ message: WatchVoiceMessage) {
        guard message.turn == turn else { return }
        switch message {
        case .heard(_, let text):
            heard = text
        case .replyText(_, let text):
            if reply.isEmpty, !text.isEmpty { WKInterfaceDevice.current().play(.notification) }
            reply = text
            if phase == .thinking || phase == .sending { phase = .speaking }
        case .replyAudio(_, let clip, let part, let data, let mime, let endOfClip, let endOfReply):
            playback.add(clip: clip, part: part, data: data, mime: mime, endOfClip: endOfClip, endOfReply: endOfReply)
            playNextIfIdle()
        case .turnDone:
            replyEnded = true
            playback.replyEnded()
            if player == nil, !playback.hasMore { finishTurn() }
        case .error(_, let text):
            fail(text)
        case .startTurn, .audio, .interrupt:
            break
        }
    }

    fileprivate func agentsArrived(_ list: WatchAgentList) {
        agents = list.agents
        signedIn = list.signedIn
        if let selected, !agents.contains(where: { $0.profile == selected }) { self.selected = agents.first?.profile }
        if selected == nil { selected = agents.first?.profile }
    }

    private func playNextIfIdle() {
        guard player == nil, let clip = playback.next() else { return }
        do {
            let player = try AVAudioPlayer(data: clip.data)
            player.delegate = self
            self.player = player
            phase = .speaking
            player.play()
        } catch {
            // A clip that can't play is skipped; the words are on screen.
            playNextIfIdle()
        }
    }

    fileprivate func clipFinished() {
        player = nil
        if playback.hasMore || !replyEnded {
            playNextIfIdle()
        } else {
            finishTurn()
        }
    }

    private func finishTurn() {
        turn = nil
        replyEnded = false
        phase = .idle
        releaseAudio()
    }
}

nonisolated enum WatchVoiceError: Error { case couldNotRecord }

/// The reply's speech, clip by clip, in order, whatever order the parts arrive in.
nonisolated struct WatchPlaybackQueue {
    struct Clip { let data: Data; let mime: String }
    private var assembling: [Int: WatchAudioAssembly] = [:]
    private var mimes: [Int: String] = [:]
    private var nextClip = 0
    private var lastClip: Int?

    mutating func add(clip: Int, part: Int, data: Data, mime: String, endOfClip: Bool, endOfReply: Bool) {
        guard clip >= nextClip else { return }
        _ = assembling[clip, default: WatchAudioAssembly()].add(index: part, data: data, last: endOfClip)
        mimes[clip] = mime
        if endOfReply { lastClip = clip }
    }

    mutating func replyEnded() {
        if lastClip == nil { lastClip = (assembling.keys.max() ?? (nextClip - 1)) }
    }

    /// The next clip, once it has all arrived.
    mutating func next() -> Clip? {
        guard let assembly = assembling[nextClip], let data = assembly.data else { return nil }
        let clip = Clip(data: data, mime: mimes[nextClip] ?? "")
        assembling[nextClip] = nil
        nextClip += 1
        return clip
    }

    var hasMore: Bool {
        guard let lastClip else { return true }
        return nextClip <= lastClip
    }
}

extension WatchVoiceModel: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: (any Error)?) {
        let context = session.receivedApplicationContext
        Task { @MainActor in
            if let list = WatchAgentList(context: context) { self.agentsArrived(list) }
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        guard let list = WatchAgentList(context: applicationContext) else { return }
        Task { @MainActor in self.agentsArrived(list) }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessageData messageData: Data) {
        guard let message = try? WatchVoiceMessage.decoded(messageData) else { return }
        Task { @MainActor in self.received(message) }
    }
}

extension WatchVoiceModel: AVAudioPlayerDelegate {
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.clipFinished() }
    }
}
