// Which bots show on the voice surfaces: the iPhone's voice entry ("Talk to <bot>") and the Apple Watch. Kept on the
// gateway in each bot's `ui_meta['hq-voice']`, so the choice follows the person to every device signed in to that
// gateway and needs no change to Hermes. Written with compare-and-swap, like the head (BotStore+VoiceSurfaces.swift).
//
// Record: `{"surfaces": ["phone", "watch"], "order": 2}`. Unknown keys are kept on write; unknown surface names are
// ignored on read. A bot with no record shows on the phone and not on the Watch, so the Watch starts empty rather
// than cluttered.

import Foundation

/// A place a bot can be offered for voice.
nonisolated enum VoiceSurface: String, CaseIterable, Sendable, Codable {
    case phone
    case watch
}

nonisolated struct VoiceSurfaces: Sendable, Hashable {
    static let key = "hq-voice"
    /// Orders outside 0...maxOrder are clamped (a hand-edited profile.yaml can hold anything).
    static let maxOrder = 10_000

    var surfaces: Set<VoiceSurface>
    /// Position on the voice surfaces; nil sorts after every ordered bot.
    var order: Int?
    /// The rest of the stored record, written back untouched.
    var extra: [String: JSONValue]
    /// No record on the gateway: the defaults apply.
    var isDefault: Bool

    static let defaults = VoiceSurfaces(surfaces: [.phone], order: nil, extra: [:], isDefault: true)

    init(surfaces: Set<VoiceSurface>, order: Int?, extra: [String: JSONValue] = [:], isDefault: Bool = false) {
        self.surfaces = surfaces
        self.order = order.map { min(max($0, 0), Self.maxOrder) }
        self.extra = extra
        self.isDefault = isDefault
    }

    /// Reads a stored record; nil, `null` or anything that is not an object means "no record".
    init(json: JSONValue?) {
        guard let object = json?.object else { self = .defaults; return }
        var extra = object
        extra["surfaces"] = nil
        extra["order"] = nil
        let surfaces: Set<VoiceSurface>
        if let list = object["surfaces"]?.array {
            surfaces = Set(list.compactMap { $0.string.flatMap(VoiceSurface.init(rawValue:)) })
        } else {
            surfaces = Self.defaults.surfaces
        }
        self.init(surfaces: surfaces, order: object["order"]?.int, extra: extra)
    }

    /// The record as it is written: surfaces in a fixed order so the same choice always gives the same bytes.
    var json: JSONValue {
        var object = extra
        object["surfaces"] = .array(VoiceSurface.allCases.filter(surfaces.contains).map { .string($0.rawValue) })
        object["order"] = order.map { .number(Double($0)) } ?? .null
        return .object(object)
    }

    func shows(on surface: VoiceSurface) -> Bool { surfaces.contains(surface) }

    func setting(_ surface: VoiceSurface, shown: Bool) -> VoiceSurfaces {
        var next = self
        if shown { next.surfaces.insert(surface) } else { next.surfaces.remove(surface) }
        next.isDefault = false
        return next
    }

    func ordered(_ order: Int?) -> VoiceSurfaces {
        var next = VoiceSurfaces(surfaces: surfaces, order: order, extra: extra)
        next.isDefault = false
        return next
    }
}

nonisolated extension RosterProfile {
    /// This bot's voice-surface choice (the defaults when the gateway holds none).
    var voiceSurfaces: VoiceSurfaces { VoiceSurfaces(json: uiMeta[VoiceSurfaces.key]) }
}

nonisolated enum VoiceRoster {
    /// The bots offered on `surface`: ordered ones first by order, then the primary bot, then by name.
    static func profiles(_ rows: [RosterProfile], on surface: VoiceSurface) -> [RosterProfile] {
        rows.filter { $0.voiceSurfaces.shows(on: surface) }.sorted(by: precedes)
    }

    static func precedes(_ a: RosterProfile, _ b: RosterProfile) -> Bool {
        switch (a.voiceSurfaces.order, b.voiceSurfaces.order) {
        case let (x?, y?) where x != y: return x < y
        case (.some, nil): return true
        case (nil, .some): return false
        default: break
        }
        if a.isDefault != b.isDefault { return a.isDefault }
        return a.name.localizedStandardCompare(b.name) == .orderedAscending
    }

    /// Orders 0, 1, 2… for `names` in the order given (the edit sheet's drag result); names not listed keep theirs.
    static func reordered(_ rows: [RosterProfile], names: [String]) -> [String: VoiceSurfaces] {
        var result: [String: VoiceSurfaces] = [:]
        for (index, name) in names.enumerated() {
            guard let row = rows.first(where: { $0.name == name }) else { continue }
            let current = row.voiceSurfaces
            if current.order != index || current.isDefault { result[name] = current.ordered(index) }
        }
        return result
    }
}

/// What a `profiles.configure` answer means for an `hq-voice` write.
nonisolated enum VoiceSurfacesWriteOutcome: Sendable, Equatable {
    case saved(revision: Int)
    /// Someone else wrote first; `actual` is the gateway's revision now.
    case conflict(actual: Int)
    /// The gateway can't store `ui_meta` (an older Hermes).
    case unsupported
    case notSaved

    static func read(_ result: JSONValue, sentRevision: Int) -> VoiceSurfacesWriteOutcome {
        guard let applied = result["applied"]?.object else { return .unsupported }
        if let conflict = applied["ui_meta_conflicts"]?[VoiceSurfaces.key] {
            let actual = conflict["actual"]?.int ?? sentRevision + 1
            return .conflict(actual: actual >= 0 ? actual : sentRevision + 1)
        }
        guard applied["ui_meta"] != nil else { return .unsupported }
        guard applied["ui_meta"] == .bool(true) else { return .notSaved }
        let next = applied["ui_meta_revisions"]?[VoiceSurfaces.key]?.int ?? 0
        return .saved(revision: next > sentRevision ? next : sentRevision + 1)
    }
}
