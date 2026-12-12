// [voice-surfaces] The roster's voice choices, carried to where the voice surfaces read them: Talk to Bot's picker and
// the voice screen (`VoicePhoneBots`), and the Apple Watch (`WatchRelay`).

import Foundation

extension AppModel {
    /// The roster changed (every rebuild; both writers skip a list that didn't change).
    func voiceSurfacesChanged() {
        guard let store = botStore else { return }
        // Bots painted from the disk cache count; an empty list counts once the gateway has answered.
        guard botsLoaded || !bots.isEmpty else { return }
        VoicePhoneBots.store(store.voiceProfiles(on: .phone).map(\.name))
        WatchRelay.shared.rosterChanged(store, signedIn: account != nil)
    }

    /// Sign-out, a gateway switch, a launch with nobody signed in.
    func voiceSurfacesLeaving() {
        VoicePhoneBots.clear()
        WatchRelay.shared.signedOut()
    }
}
