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
}
