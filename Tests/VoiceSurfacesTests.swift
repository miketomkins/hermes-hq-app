import Foundation
import Testing
@testable import HermesHQNative

/// Which bots show on the voice surfaces (`ui_meta['hq-voice']`, HermesKit/Model/VoiceSurfaces.swift).
@Suite struct VoiceSurfacesTests {
    private func row(_ name: String, voice: JSONValue = .null, isDefault: Bool = false) -> RosterProfile {
        var object: [String: JSONValue] = ["name": .string(name), "is_default": .bool(isDefault)]
        if !voice.isNull { object["ui_meta"] = .object([VoiceSurfaces.key: voice]) }
        return RosterProfile(json: .object(object))!
    }

    private func surfaces(_ record: JSONValue) -> VoiceSurfaces { VoiceSurfaces(json: record) }

    @Test func noRecordShowsOnPhoneOnly() {
        let choice = row("ivy").voiceSurfaces
        #expect(choice.isDefault)
        #expect(choice.shows(on: .phone))
        #expect(!choice.shows(on: .watch))
        #expect(surfaces(.null) == .defaults)
        #expect(surfaces(.string("watch")) == .defaults)
    }

    @Test func readsRecord() {
        let choice = row("ivy", voice: ["surfaces": ["watch", "toaster"], "order": 3]).voiceSurfaces
        #expect(!choice.isDefault)
        #expect(choice.surfaces == [.watch])
        #expect(choice.order == 3)
        #expect(row("wren", voice: ["surfaces": []]).voiceSurfaces.surfaces.isEmpty)
        #expect(row("otto", voice: ["order": 1]).voiceSurfaces.surfaces == [.phone])
    }

    @Test func clampsOrder() {
        #expect(row("ivy", voice: ["order": -4]).voiceSurfaces.order == 0)
        #expect(row("ivy", voice: ["order": 99_999_999]).voiceSurfaces.order == VoiceSurfaces.maxOrder)
        #expect(row("ivy", voice: ["order": "soon"]).voiceSurfaces.order == nil)
    }

    @Test func writesStableBytesAndKeepsUnknownKeys() {
        let choice = surfaces(["surfaces": ["watch", "phone"], "order": 2, "voice": "calm"])
        let json = choice.json
        #expect(json["surfaces"] == .array([.string("phone"), .string("watch")]))
        #expect(json["order"] == .number(2))
        #expect(json["voice"] == .string("calm"))
        #expect(surfaces(json) == choice)
        #expect(VoiceSurfaces.defaults.json["order"] == JSONValue.null)
    }

    @Test func togglesAndOrders() {
        let watch = VoiceSurfaces.defaults.setting(.watch, shown: true)
        #expect(watch.surfaces == [.phone, .watch])
        #expect(!watch.isDefault)
        #expect(watch.setting(.phone, shown: false).surfaces == [.watch])
        #expect(VoiceSurfaces.defaults.ordered(5).order == 5)
    }

    @Test func filtersAndSorts() {
        let rows = [
            row("wren", voice: ["surfaces": ["phone", "watch"]]),
            row("ivy", voice: ["surfaces": ["phone", "watch"], "order": 1]),
            row("default", isDefault: true),
            row("juno", voice: ["surfaces": ["watch"], "order": 0]),
            row("otto", voice: ["surfaces": []]),
            row("herald"),
        ]
        #expect(VoiceRoster.profiles(rows, on: .phone).map(\.name) == ["ivy", "default", "herald", "wren"])
        #expect(VoiceRoster.profiles(rows, on: .watch).map(\.name) == ["juno", "ivy", "wren"])
    }

    @Test func reorderWritesOnlyWhatChanged() {
        let rows = [row("ivy", voice: ["surfaces": ["watch"], "order": 0]), row("wren"), row("juno", voice: ["surfaces": ["phone"], "order": 2])]
        let writes = VoiceRoster.reordered(rows, names: ["ivy", "juno", "wren", "nobody"])
        #expect(writes.keys.sorted() == ["juno", "wren"])
        #expect(writes["juno"]?.order == 1)
        #expect(writes["juno"]?.surfaces == [.phone])
        #expect(writes["wren"]?.order == 2)
        #expect(writes["wren"]?.surfaces == [.phone])
    }

    @Test func readsWriteAnswers() {
        #expect(VoiceSurfacesWriteOutcome.read(["applied": ["ui_meta": true, "ui_meta_revisions": ["hq-voice": 4]]], sentRevision: 3) == .saved(revision: 4))
        #expect(VoiceSurfacesWriteOutcome.read(["applied": ["ui_meta": true]], sentRevision: 3) == .saved(revision: 4))
        #expect(VoiceSurfacesWriteOutcome.read(["applied": ["ui_meta_conflicts": ["hq-voice": ["actual": 7]]]], sentRevision: 3) == .conflict(actual: 7))
        #expect(VoiceSurfacesWriteOutcome.read(["applied": ["ui_meta": false]], sentRevision: 0) == .notSaved)
        #expect(VoiceSurfacesWriteOutcome.read(["applied": [:]], sentRevision: 0) == .unsupported)
        #expect(VoiceSurfacesWriteOutcome.read(["ok": true], sentRevision: 0) == .unsupported)
    }
}

/// Bot Info's switches and Voice Bots' drag, against a gateway with Hermes' compare-and-swap.
@MainActor @Suite(.serialized) struct VoiceSurfacesStoreTests {
    private func makeStore(_ gateway: MetaGateway) async -> BotStore {
        let store = BotStore(client: gateway.client, account: .botsTestAccount, cacheDirectory: BotsTest.tempDirectory(), timing: .fast)
        await BotsTest.waitUntil { store.phase == .full }
        return store
    }

    private func voice(_ gateway: MetaGateway, _ name: String) -> JSONValue? {
        gateway.withLock { gateway.meta[name]?[VoiceSurfaces.key] }
    }

    @Test func switchWritesTheRecordAgainstItsRevision() async throws {
        let gateway = MetaGateway(["ivy": [:], "wren": [:]])
        let store = await makeStore(gateway)
        try await store.setVoiceSurface(.watch, shown: true, for: "ivy")
        let call = try #require(gateway.client.calls("profiles.configure").last)
        #expect(call.params["ui_meta_expected_revisions"] == [VoiceSurfaces.key: 0])
        #expect(voice(gateway, "ivy")?["surfaces"] == .array([.string("phone"), .string("watch")]))
        #expect(store.profile(named: "ivy")?.voiceSurfaces.surfaces == [.phone, .watch])
        #expect(store.voiceProfiles(on: .watch).map(\.name) == ["ivy"])
        // The same choice again writes nothing.
        let before = gateway.client.calls("profiles.configure").count
        try await store.setVoiceSurface(.watch, shown: true, for: "ivy")
        #expect(gateway.client.calls("profiles.configure").count == before)
    }

    @Test func aConflictReadsTheRosterAgainAndKeepsTheOtherWrite() async throws {
        let gateway = MetaGateway(["ivy": [:]])
        let store = await makeStore(gateway)
        // Another device put Ivy on the Watch, with an order, after this phone read the roster.
        gateway.withLock {
            gateway.meta["ivy"]?[VoiceSurfaces.key] = ["surfaces": ["phone", "watch"], "order": 4]
            gateway.revisions["ivy"]?[VoiceSurfaces.key] = 2
        }
        try await store.setVoiceSurface(.phone, shown: false, for: "ivy")
        let calls = gateway.client.calls("profiles.configure")
        #expect(calls.count == 2)
        #expect(calls.last?.params["ui_meta_expected_revisions"] == [VoiceSurfaces.key: 2])
        #expect(voice(gateway, "ivy")?["surfaces"] == .array([.string("watch")]))
        #expect(voice(gateway, "ivy")?["order"] == .number(4))
    }

    @Test func aSecondConflictIsThrown() async throws {
        let gateway = MetaGateway(["ivy": [:]])
        let store = await makeStore(gateway)
        let conflict: @Sendable () throws -> JSONValue = {
            ["ok": false, "applied": ["ui_meta": false, "ui_meta_conflicts": [VoiceSurfaces.key: ["actual": 9]]]]
        }
        gateway.withLock { gateway.scripted = [conflict, conflict] }
        await #expect(throws: VoiceSurfacesSaveError.conflict(actual: 9)) {
            try await store.setVoiceSurface(.watch, shown: true, for: "ivy")
        }
        #expect(gateway.client.calls("profiles.configure").count == 2)
        #expect(VoiceSurfacesSaveError.conflict(actual: 9).errorDescription == "This bot was changed somewhere else. Try again.")
    }

    @Test func readOnlyGatewayWritesNothing() async throws {
        let gateway = MetaGateway(["ivy": [:]])
        let store = await makeStore(gateway)
        store.readOnlyGateway = true
        await #expect(throws: VoiceSurfacesSaveError.self) { try await store.setVoiceSurface(.watch, shown: true, for: "ivy") }
        #expect(gateway.client.calls("profiles.configure").isEmpty)
    }

    @Test func orderWritesOnlyTheBotsThatMoved() async throws {
        let gateway = MetaGateway(["ivy": [:], "juno": [:], "wren": [:]])
        gateway.withLock {
            gateway.meta["ivy"]?[VoiceSurfaces.key] = ["surfaces": ["phone"], "order": 0]
            gateway.revisions["ivy"]?[VoiceSurfaces.key] = 1
        }
        let store = await makeStore(gateway)
        try await store.saveVoiceOrder(["ivy", "wren", "juno"])
        let written = gateway.client.calls("profiles.configure").compactMap { $0.params["name"]?.string }
        #expect(written == ["wren", "juno"])
        #expect(voice(gateway, "wren")?["order"] == .number(1))
        #expect(voice(gateway, "juno")?["order"] == .number(2))
        #expect(store.voiceProfiles(on: .phone).map(\.name) == ["ivy", "wren", "juno"])
    }

    @Test func voiceBotsRowsAndCaptions() {
        let rows = [
            RosterProfile(json: ["name": "wren"])!,
            RosterProfile(json: ["name": "ivy", "ui_meta": [VoiceSurfaces.key: ["surfaces": ["watch"], "order": 0]]])!,
            RosterProfile(json: ["name": "otto", "ui_meta": [VoiceSurfaces.key: ["surfaces": []]]])!,
            RosterProfile(json: ["name": "juno", "ui_meta": [VoiceSurfaces.key: ["surfaces": ["phone", "watch"], "order": 1]]])!,
        ]
        let shown = VoiceBotsModel.rows(rows) { $0.capitalized }
        #expect(shown.map(\.id) == ["ivy", "juno", "wren"])
        #expect(shown.map(\.name) == ["Ivy", "Juno", "Wren"])
        #expect(shown.map(VoiceBotsModel.caption) == ["Apple Watch only", "iPhone and Apple Watch", "iPhone"])
    }
}
