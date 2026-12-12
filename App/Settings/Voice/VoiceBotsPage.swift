// [voice-surfaces] Settings › Voice › Voice Bots: the bots the voice surfaces offer (Talk to Bot and the voice screen on
// this iPhone, the Apple Watch), in their order, each with a drag handle (the list is always editing, as Settings ›
// Appearance › Tabs). The order is kept on the gateway in each bot's `ui_meta['hq-voice']` (HermesKit/Model/
// VoiceSurfaces.swift), so every device signed in to it shows the same order. Which bots show is each bot's own Bot Info.

import SwiftUI

@MainActor @Observable
final class VoiceBotsModel {
    nonisolated struct Row: Identifiable, Equatable {
        let id: String          // the profile
        let name: String
        let onPhone: Bool
        let onWatch: Bool
    }

    private(set) var rows: [Row] = []
    private(set) var saving = false
    @ObservationIgnored private let store: BotStore?
    @ObservationIgnored weak var presenter: UIViewController?

    init(store: BotStore?) {
        self.store = store
        reload()
    }

    /// The rows the store holds now: every bot on either surface, in voice order.
    func reload() {
        guard let store else { rows = []; return }
        rows = Self.rows(store.profiles, names: { store.bot(named: $0)?.name })
    }

    nonisolated static func rows(_ profiles: [RosterProfile], names: (String) -> String?) -> [Row] {
        profiles.filter { !$0.voiceSurfaces.surfaces.isEmpty }
            .sorted(by: VoiceRoster.precedes)
            .map { Row(id: $0.name, name: names($0.name) ?? $0.displayName ?? $0.name,
                       onPhone: $0.voiceSurfaces.shows(on: .phone), onWatch: $0.voiceSurfaces.shows(on: .watch)) }
    }

    nonisolated static func caption(_ row: Row) -> String {
        switch (row.onPhone, row.onWatch) {
        case (true, true): "iPhone and Apple Watch"
        case (false, true): "Apple Watch only"
        default: "iPhone"
        }
    }

    func move(from: IndexSet, to: Int) {
        guard let store else { return }
        var next = rows
        next.move(fromOffsets: from, toOffset: to)
        guard next != rows else { return }
        rows = next
        Haptics.play(.selection)
        save(next.map(\.id))
    }

    private func save(_ names: [String]) {
        guard let store else { return }
        saving = true
        Task { [weak self] in
            do {
                try await store.saveVoiceOrder(names)
            } catch {
                FailureAlert.present(error, fallbackTitle: "Couldn’t Save the Order", from: self?.presenter) { [weak self] in
                    self?.save(names)
                }
            }
            self?.saving = false
            self?.reload()
        }
    }
}

struct VoiceBotsPage: View {
    @State var model: VoiceBotsModel

    var body: some View {
        List { Group {
            if model.rows.isEmpty {
                Section {
                } footer: { HQSectionFooter {
                    Text("No bots are in Voice. Turn on Show in Voice in a bot’s Bot Info.")
                } }
            } else {
                Section {
                    ForEach(model.rows) { row in
                        VStack(alignment: .leading, spacing: dp(2)) {
                            Text(row.name).foregroundStyle(Color.hqLabel)
                            Text(VoiceBotsModel.caption(row)).font(Font.hqDetail).foregroundStyle(Color.hqDetail)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("voice-bots.row.\(row.id)")
                    }
                    .onMove { from, to in model.move(from: from, to: to) }
                    .moveDisabled(model.saving)
                } footer: { HQSectionFooter {
                    Text("Drag to change the order. Turn a bot on or off in its Bot Info.")
                } }
            }
        }.hqMacSettingsRowInsets() }
        .settingsList().hqMacSettingsRows()
        .environment(\.editMode, .constant(.active))
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in model.reload() }
        .accessibilityIdentifier("voice-bots")
    }
}

@MainActor enum VoiceBotsScreens {
    static func open(router: SettingsRouter) {
        let model = VoiceBotsModel(store: (router.services as? AppModel)?.botStore)
        let page = SettingsPageController(title: "Voice Bots", VoiceBotsPage(model: model))
        model.presenter = page
        router.push(page)
    }
}
