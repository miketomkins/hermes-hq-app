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
