// [voice-surfaces] The iPhone's side of HQ on Apple Watch. The Watch never talks to Hermes itself (watchOS has no
// general WebSockets, TN3135, and no Tailscale): it talks to this iPhone over WatchConnectivity.
//
// - The bots chosen for the Watch (Bot Info › Show on Apple Watch, in Voice Bots' order) go to it as the application
//   context whenever the roster changes (`rosterChanged`), and an empty list on sign-out.
// - Each spoken turn the Watch starts runs here (`WatchTurnRelay`, on Ask Bot's road), under a background task, so it
//   carries on with the iPhone locked in a pocket. A turn that outlasts the bot's reply wait ends on the Watch with
//   "still working"; the reply lands in the Bot Chat, with the usual reply notification.
//
// Nothing here logs a bot's name or anything said: `AppLog.note("watch", …)` breadcrumbs only.

import UIKit
import WatchConnectivity

@MainActor final class WatchRelay: NSObject {
    static let shared = WatchRelay()

    /// HQ is installed on a paired Apple Watch (Bot Info shows "Show on Apple Watch" then).
    private(set) var watchAppInstalled = false
    static let didChange = Notification.Name("hq.watch.changed")

    private var session: WCSession? { WCSession.isSupported() ? WCSession.default : nil }
    private var lastList: WatchAgentList?
    private let background = BackgroundTaskHolder()
    private var holding = false
    private lazy var relay: WatchTurnRelay = {
        let relay = WatchTurnRelay(services: LiveWatchTurnServices()) { [weak self] message in self?.deliver(message) }
        relay.name = { profile in AskRoster.read()?.bots.first { $0.profile == profile }?.name ?? profile }
        relay.onBusyChange = { [weak self] busy in self?.holdBackground(busy) }
        return relay
    }()

    /// Called once at launch, before a Watch's message can land (a turn can launch the app in the background).
    func activate() {
        guard let session, session.delegate == nil else { return }
        session.delegate = self
        session.activate()
    }

    // MARK: The Watch's bots

    /// The roster changed: the Watch's list follows when it differs from what was sent.
    func rosterChanged(_ store: BotStore?, signedIn: Bool) {
        let list = Self.list(store, signedIn: signedIn)
        guard list != lastList else { return }
        lastList = list
        push(list)
    }

    /// Sign-out or a gateway switch: the Watch offers nobody, and a turn under way stops.
    func signedOut() {
        relay.cancelAll()
        lastList = .empty
        push(.empty)
    }

    static func list(_ store: BotStore?, signedIn: Bool) -> WatchAgentList {
        guard signedIn, let store else { return .empty }
        let agents = store.voiceProfiles(on: .watch).map { WatchAgent(profile: $0.name, name: store.bot(named: $0.name)?.name ?? $0.name) }
        return WatchAgentList(agents: agents, signedIn: true)
    }

    private func push(_ list: WatchAgentList) {
        guard let session, session.activationState == .activated, session.isPaired, session.isWatchAppInstalled else { return }
        do {
            try session.updateApplicationContext(list.context)
            AppLog.note("watch", "sent \(list.agents.count) bots")
        } catch {
            AppLog.note("watch", "couldn’t send the bots: \((error as NSError).code)")
        }
    }

    // MARK: Turns

    fileprivate func received(_ data: Data) {
        guard let message = try? WatchVoiceMessage.decoded(data) else {
            AppLog.note("watch", "a message that isn’t one")
            return
        }
        if case .startTurn(let turn, _, _) = message, AskRoster.read() == nil {
            deliver(.error(turn: turn, message: WatchRelayWords.notSignedIn))
            return
        }
        relay.receive(message)
    }

    private func deliver(_ message: WatchVoiceMessage) {
        guard let session, session.activationState == .activated, let data = try? message.encoded() else { return }
        guard session.isReachable else {
            // The Watch app left the screen: nothing more of this turn is wanted.
            AppLog.note("watch", "the Watch went away mid-turn")
            relay.receive(.interrupt(turn: message.turn))
            return
        }
        session.sendMessageData(data, replyHandler: nil) { error in
            AppLog.note("watch", "send failed: \((error as NSError).code)")
        }
    }

    private func holdBackground(_ busy: Bool) {
        if busy, !holding {
            holding = background.begin(name: "HQ Watch turn") { [weak self] in
                // Out of time: the turn's reply still lands in the chat (and its notification).
                Task { @MainActor in
                    self?.holding = false
                    self?.relay.cancelAll()
                }
            }
        } else if !busy, holding {
            holding = false
            background.end()
        }
    }

    fileprivate func stateChanged(installed: Bool) {
        let changed = installed != watchAppInstalled
        watchAppInstalled = installed
        if installed, let lastList { push(lastList) }
        if changed { NotificationCenter.default.post(name: Self.didChange, object: nil) }
    }
}

extension WatchRelay: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: (any Error)?) {
        let installed = activationState == .activated && session.isPaired && session.isWatchAppInstalled
        Task { @MainActor in self.stateChanged(installed: installed) }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        // A different Watch was paired: start again with it.
        session.activate()
    }

    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        let installed = session.isPaired && session.isWatchAppInstalled
        Task { @MainActor in self.stateChanged(installed: installed) }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessageData messageData: Data) {
        Task { @MainActor in self.received(messageData) }
    }
}
