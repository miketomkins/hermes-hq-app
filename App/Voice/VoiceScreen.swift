// [voice-surfaces] The voice screen: the bots chosen for voice (Bot Info › Show in Voice, in Voice Bots' order) as large
// tiles; a tap starts Talk with that bot, the same road as its Talk tile and the Talk to Bot shortcut
// (`NewChatRouter.talk`). Opened by the Open Voice action (Shortcuts, the Action Button) and `<scheme>://voice`.

import AppIntents
import SwiftUI
import UIKit

@MainActor enum VoiceScreenRouter {
    /// The screen's sheet while it is up.
    private static weak var sheet: UINavigationController?

    /// The screen as a sheet over the app, once its tabs are up (a shortcut may have launched it).
    static func present(from: String) async {
        AppLog.note("voice-screen", "open from \(from)")
        guard let root = await NewChatRouter.tabs() else {
            AppLog.note("voice-screen", "open: no tabs (signed out?)")
            return
        }
        MainTabController.launchRestorePending = false
        root.launchChatWatch = nil
        if let sheet, sheet.presentingViewController != nil, !sheet.isBeingDismissed { return }
        guard await root.clearForRoute() else { return }
        let page = UIHostingController(rootView: HQScaledRoot(VoiceScreenView(model: VoiceScreenModel(services: root.services))))
        let navigation = ChatSheet.wrap(page, title: "Voice", detents: [.medium(), .large()])
        navigation.sheetPresentationController?.selectedDetentIdentifier = .large
        navigation.view.accessibilityIdentifier = "voice-screen.sheet"
        sheet = navigation
        root.present(navigation, animated: true)
    }

    /// A tile's tap: the sheet goes, then Talk starts in the bot's chat.
    static func talk(_ profile: String) {
        Haptics.play(.selection)
        let start = { Task { await NewChatRouter.talk(profile) } }
        if let sheet, sheet.presentingViewController != nil {
            sheet.dismiss(animated: true) { _ = start() }
        } else {
            _ = start()
        }
    }

    /// `<scheme>://voice`. False: not this link.
    static func handle(_ url: URL) -> Bool {
        guard case .other(kind: "voice", _, _)? = DeepLink.parse(url, scheme: AppIdentity.current.urlScheme) else { return false }
        Task { await present(from: "link") }
        return true
    }
}

@MainActor @Observable
final class VoiceScreenModel {
    @ObservationIgnored let services: any AppServices

    init(services: any AppServices) { self.services = services }

    /// The voice bots in order, as the roster has them now. Read each time the view draws: the roster is observed.
    var bots: [Bot] {
        let all = services.bots
        guard let store = (services as? AppModel)?.botStore else { return all.filter { !$0.hidden } }
        return store.voiceProfiles(on: .phone).compactMap { row in all.first { $0.id == row.name } }
    }

    var reachable: Bool { (services as? AppModel)?.connection == .ready }
}

struct VoiceScreenView: View {
    @State var model: VoiceScreenModel
    @ScaledMetric(relativeTo: .title2) private var face: CGFloat = dp(72)

    var body: some View {
        let bots = model.bots
        ScrollView {
            if bots.isEmpty {
                ContentUnavailableView("No Bots in Voice", systemImage: "waveform",
                                       description: Text("Turn on Show in Voice in a bot’s Bot Info."))
                    .padding(.top, dp(40))
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: dp(150)), spacing: dp(12))], spacing: dp(12)) {
                    ForEach(bots, id: \.id) { bot in
                        Button { VoiceScreenRouter.talk(bot.id) } label: {
                            VStack(spacing: dp(10)) {
                                BotAvatar(bot: bot, size: face, tile: true, presence: false)
                                Text(bot.name).font(Font.hq(.headline)).foregroundStyle(Color.hqLabel).lineLimit(2)
                                    .multilineTextAlignment(.center)
                                Label("Talk", systemImage: "waveform").font(Font.hq(.subheadline)).foregroundStyle(Color.hqLabel2)
                            }
                            .frame(maxWidth: .infinity, minHeight: dp(170))
                            .padding(dp(12))
                            .contentShape(RoundedRectangle(cornerRadius: dp(24)))
                        }
                        .buttonStyle(.plain)
                        .hqGlassEffect(in: RoundedRectangle(cornerRadius: dp(24)))
                        .disabled(!model.reachable)
                        .accessibilityLabel("Talk to \(bot.name)")
                        .accessibilityIdentifier("voice-screen.bot.\(bot.id)")
                    }
                }
                .padding(dp(16))
            }
        }
        .overlay(alignment: .bottom) {
            if !model.reachable, !bots.isEmpty {
                Text(TalkWiring.unreachable).font(Font.hqDetail).foregroundStyle(Color.hqDetail).padding(dp(16))
            }
        }
    }
}

// A plain `struct` for the reason given at `RecordVoiceNoteIntent`.
struct OpenVoiceIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Voice"
    static let description: IntentDescription? = IntentDescription("Show your voice bots as large tiles. Tap one to start talking.",
                                                                   categoryName: "Chat")
    static let supportedModes: IntentModes = .foreground(.immediate)

    @MainActor func perform() async throws -> some IntentResult {
        Task { @MainActor in await VoiceScreenRouter.present(from: "intent") }
        return .result()
    }
}
