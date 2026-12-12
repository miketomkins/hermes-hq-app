// [voice-surfaces] The bots chosen for voice on this iPhone (Bot Info › Show in Voice, in Settings › Voice › Voice Bots'
// order), kept where the system's pickers can read them off the main thread: Talk to Bot offers these first-hand, and
// the voice screen draws them. Written by the app whenever the roster changes; nil until it has been written once, which
// reads as "every bot", so a phone that has never seen a voice choice offers what it offered before.

import Foundation

nonisolated enum VoicePhoneBots {
    static let key = "hqn.voice.phoneBots"

    /// Profiles, first first; nil when never written (or cleared at sign-out).
    static func profiles(_ defaults: UserDefaults = .standard) -> [String]? {
        defaults.stringArray(forKey: key)
    }

    /// Writes only when the list differs. Returns whether it wrote.
    @discardableResult static func store(_ profiles: [String], _ defaults: UserDefaults = .standard) -> Bool {
        let capped = Array(profiles.prefix(VoiceBotCatalog.maxBots))
        if defaults.stringArray(forKey: key) == capped { return false }
        defaults.set(capped, forKey: key)
        return true
    }

    static func clear(_ defaults: UserDefaults = .standard) { defaults.removeObject(forKey: key) }

    /// The catalog's bots as Talk to Bot offers them: the voice bots in their order. With no list written, every bot
    /// in the catalog's order. A voice bot the catalog doesn't hold (yet) is left out.
    static func ordered(_ records: [VoiceBotRecord], phone: [String]?) -> [VoiceBotRecord] {
        guard let phone else { return records }
        let byProfile = Dictionary(records.compactMap { record in VoiceBotCatalog.profile(key: record.key).map { ($0, record) } },
                                   uniquingKeysWith: { first, _ in first })
        return phone.compactMap { byProfile[$0] }
    }
}
