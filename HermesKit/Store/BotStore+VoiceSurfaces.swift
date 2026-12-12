// Saving a bot's voice-surface choice (`ui_meta['hq-voice']`, HermesKit/Model/VoiceSurfaces.swift). Same shape as
// `saveHead`: one write per bot at a time through the editing queue, compare-and-swap on the key's revision, and the
// row patched locally once the gateway has saved it.

import Foundation

nonisolated enum VoiceSurfacesSaveError: Error, Equatable, LocalizedError {
    case conflict(actual: Int)
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .conflict: "This bot was changed somewhere else. Try again."
        case .failed(let reason): reason
        }
    }
}

extension BotStore {
    /// Writes `choice` for `name` against `revision` (the row's `ui_meta_revisions['hq-voice']`); returns the new
    /// revision. On a conflict the caller re-reads the roster and asks again.
    func saveVoiceSurfaces(name: String, choice: VoiceSurfaces, revision: Int) async throws -> Int {
        if readOnlyGateway { throw VoiceSurfacesSaveError.failed(BotWriteError.readOnlyReason) }
        return try await editing.serial(name) { [weak self] in
            guard let self else { throw CancellationError() }
            let result: JSONValue
            do {
                result = try await self.client.call("profiles.configure", [
                    "name": .string(name),
                    "ui_meta": [VoiceSurfaces.key: choice.json],
                    "ui_meta_expected_revisions": [VoiceSurfaces.key: .number(Double(revision))],
                ], timeout: .seconds(30))
            } catch {
                AppLog.note("bots", "save voice surfaces \(name): failed")
                throw VoiceSurfacesSaveError.failed(BotWriteOutcome.reason(error))
            }
            switch VoiceSurfacesWriteOutcome.read(result, sentRevision: revision) {
            case .saved(let saved):
                AppLog.trace("bots", "save voice surfaces \(name): revision \(revision) -> \(saved)")
                self.patchRow(name) { row in
                    var meta = row["ui_meta"]?.object ?? [:]
                    meta[VoiceSurfaces.key] = choice.json
                    row["ui_meta"] = .object(meta)
                    var revisions = row["ui_meta_revisions"]?.object ?? [:]
                    revisions[VoiceSurfaces.key] = .number(Double(saved))
                    row["ui_meta_revisions"] = .object(revisions)
                }
                self.rebuild(force: true)
                return saved
            case .conflict(let actual):
                throw VoiceSurfacesSaveError.conflict(actual: actual)
            case .unsupported:
                throw VoiceSurfacesSaveError.failed(BotWriteError.unsupportedReason)
            case .notSaved:
                throw VoiceSurfacesSaveError.failed(BotWriteError.notSavedReason)
            }
        }
    }

    /// The bots offered on a voice surface, from the rows the store holds now.
    func voiceProfiles(on surface: VoiceSurface) -> [RosterProfile] {
        VoiceRoster.profiles(profiles, on: surface)
    }

    /// Bot Info's "Show in Voice" / "Show on Apple Watch".
    func setVoiceSurface(_ surface: VoiceSurface, shown: Bool, for name: String) async throws {
        try await writeVoiceSurfaces(name) { $0.setting(surface, shown: shown) }
    }

    /// Settings › Voice › Voice Bots after a drag: `names` top first. Only the bots whose place changed are written,
    /// one at a time; the first that can't be saved stops the rest.
    func saveVoiceOrder(_ names: [String]) async throws {
        let changed = VoiceRoster.reordered(profiles, names: names)
        for (index, name) in names.enumerated() where changed[name] != nil {
            try await writeVoiceSurfaces(name) { $0.ordered(index) }
        }
    }

    /// One change applied to the bot's record as the gateway has it. Someone else wrote first: the roster is read again
    /// and the change is applied to what it holds now, once. A second conflict is the caller's to show.
    private func writeVoiceSurfaces(_ name: String, change: (VoiceSurfaces) -> VoiceSurfaces) async throws {
        for attempt in 0..<2 {
            guard let row = profile(named: name) else { throw VoiceSurfacesSaveError.failed(BotWriteError.notSavedReason) }
            let current = row.voiceSurfaces
            let next = change(current)
            if next == current { return }
            do {
                _ = try await saveVoiceSurfaces(name: name, choice: next, revision: row.uiMetaRevision(VoiceSurfaces.key))
                return
            } catch VoiceSurfacesSaveError.conflict where attempt == 0 {
                AppLog.note("bots", "save voice surfaces: conflict, reading the roster again")
                await refresh()
            }
        }
    }
}
