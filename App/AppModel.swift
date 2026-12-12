// The app-wide model (contract `AppServices`): the signed-in account's client, the Bots and Sessions stores, and the
// chats the screens open. It also wires the hooks the modules leave to integration (docs/m1-module-reports.md):
// focus and unread bookkeeping around an open chat, "Working…" from the chat engine, connection changes for the
// lists, and the app lifecycle for the socket and the stores.

import Synchronization
import UIKit

final class AppModel: AppServices {
    let signIn: SignInService
    /// Testing switch for the owner's real gateway (spec 02 §12.5): refuse every write. Off in M1 builds; both stores
    /// read it from here.
    let readOnlyGateway: Bool

    private(set) var account: GatewayAccount? {
        didSet {
            DefaultProjectFolder.activeAccount = account?.id   // [settings]
            HostWord.gatewayName = account.map { UpdateHermesScreen.name(url: $0.baseURL, label: $0.label) }   // [update-flow]
            // [openclaw-themes] The themes follow the account's side. A switch clears the account and sets the next in
            // one go, so no account is acted on a turn later: OpenClaw to OpenClaw doesn't flash Hermes's theme.
            // [all-gateways] In a mixed Hermes + OpenClaw fleet with All Gateways Together on, keep the current theme
            // side stable instead of flashing the whole window on every cross-gateway bot click.
            if account != nil {
                syncThemeSide()
            } else {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.account == nil else { return }
                    Theme.shared.follow(openClaw: false)
                }
            }
        }
    }
    private(set) var client: (any GatewayClient)?
    private(set) var botStore: BotStore?
    private(set) var sessionStore: SessionStore?
    /// Re-registers push when Outside Chats turns on or off (AppModel+Notifications.swift).
    var outsideChatsObserver: NSObjectProtocol?
    private var warmer: ChatWarmer?
    /// [activity] Subagents, tasks and goals of the account's chats (docs/spec/1x-activity.md §3.2).
    private(set) var activityStore: ActivityStore?
    /// [activity] Profiles whose chat runs a turn (a bot says Working… for a turn or a live child, §8.4).
    private var turnWorking = TurnWorking()
    private(set) var connection: ConnectionState = .connecting
    /// Increments whenever the gateway connection leaves `.ready`, so restart watchers never miss a fast reconnect.
    private(set) var connectionDropGeneration: UInt64 = 0
    /// [questions] The account's open approvals, questions and password prompts (spec 1x §3.2); nil under the
    /// `HQNNoServerRequests` kill switch (M1 behaviour).
    private(set) var serverRequests: ServerRequestCenter?
    /// [preview-tab] Bots' Browser tabs (App/Browser/PreviewTab.swift).
    private(set) var previewTabs: PreviewTabCenter?
    /// [questions] The account's kept password sheets (typed text survives a tuck and leaving the chat, spec 1x §4.5).
    private(set) var promptSheets: PromptSheetStore?
    /// [browser] The account's browser plugin (Watch Browser, App/Browser/AppModel+Browser.swift).
    private(set) var browser: BrowserService?
    /// [presence] The account's bots' browser and screen use outside the viewer: the Bots rows' line and the notice
    /// with Watch (docs/spec/3x-presence.md §3.3, App/Presence/AppModel+Presence.swift).
    private(set) var presence: PresenceCenter?
    /// [screen] The account's Bot Screen service (App/Screen/AppModel+Screen.swift).
    private(set) var screen: ScreenService?
    /// [screen] The chats this run has live (the latest-screenshots view asks whose a live tool event is).
    var screenLiveChats: [LiveChatSession] { [focusedChat].compactMap { $0 } + awayChats }
    /// [screen] Runtime session → bot for every chat this run opened (the web's session owner): a bot that keeps
    /// working after its chat was left still says what it is doing on its latest-screenshots page.
    private var screenSessionOwners: [String: String] = [:]
    /// [screen] Before sign-out or a gateway switch ends the client: an open Screen in control hands back and waits
    /// (at most two seconds) for the gateway's answer. Nothing to do, and no wait, when no Screen is open.
    func screenLeaving() async { await screen?.handBackBeforeLeaving() }
    func screenOwnsSession(_ runtime: String, profile: String) -> Bool {   // [screen]
        screenSessionOwners[runtime] == profile || runningChats[runtime]?.profile == profile
            || screenLiveChats.contains { $0.profile == profile && $0.runtimeSessionId == runtime }
    }

    var onBotsChange: (() -> Void)?
    var onSessionsChange: (() -> Void)?
    var onConnectionChange: (() -> Void)?
    /// The gateway ended the session (refused after renewal, revoked): show sign-in, prefilled, saying why.
    var onSessionEnded: ((SignInService.Prefill) -> Void)?
    /// The user signed out: decide again what to show (the next saved account, or sign-in).
    var onSignedOut: (() -> Void)?

    private var statesTask: Task<Void, Never>?
    private var eventsTask: Task<Void, Never>?
    private var visibilityObserver: NSObjectProtocol?
    /// [battery] Mac Catalyst occluded/hidden/away state tracked to pause polling & warming without closing the main socket.
    private var macOccluded = false
    /// [battery] Fingerprint of bot identity fields so status/loadState flips don't trigger redundant Share/Intents/Sweep work.
    private var lastBotExportKey: String = ""
    private var lastSessionIntentsKey: String = ""
    private var didMarkSessionsFresh = false

    private func scheduleFreshListMark() {
        // Let the list enqueue its diff before sampling the visible controller on the following turn.
        DispatchQueue.main.async { [weak self] in
            guard let self, let tabs = MainTabController.current, (tabs.services as? AppModel) === self else { return }
            tabs.noteVisibleLaunchList()
        }
    }

    private var holdingIntentCatalog = false

    /// Only speculative catalog rebuilding waits for the first presentation. Intent routing, account
    /// isolation and explicit catalog requests remain synchronous, including during external launches.
    func releaseIntentCatalog() {
        guard holdingIntentCatalog else { return }
        holdingIntentCatalog = false
        intentsListsChanged()
    }
    private var chromeBroadcastScheduled = false
    private var chromeBroadcastNeedsProjects = false
    private var chromeBroadcastNeedsIntents = false
    private var chromeBroadcastNeedsThreads = false
    private var lastBotIdsKey: [String] = []
    /// The chat on screen (between its `start()` and `stopObserving()`).
    weak var focusedChat: LiveChatSession?
    /// [viewing] Says which chat is in front of the person to the add-on (App/Notifications/ViewingBeat.swift).
    lazy var viewingBeat: ViewingBeat = {
        let beat = ViewingBeat()
        beat.chat = { [weak self] in
            guard let chat = self?.focusedChat, chat.observing, !chat.covered, let id = chat.readSessionId else { return nil }
            return ViewingRules.Chat(session: id, profile: chat.profile)
        }
        return beat
    }()
    /// [offline] §6.10: the bot whose chat is on screen (the Capabilities warm-up reads for it).
    var focusedProfile: String? { focusedChat?.profile }
    /// Verify round 3: chats left with messages still queued behind a reply, held while they send them off screen
    /// (`LiveChatSession.drainingAway`); opening one of them again returns it instead of a new chat.
    private var awayChats: [LiveChatSession] = []
    /// Chats this run has opened whose turn may still run off screen, by runtime id: their "Working…" ends when the
    /// gateway says the turn completed, even after the screen went away.
    var runningChats: [String: (profile: String, storedId: String?)] = [:]
    /// Attaches turns left running off screen to a new socket (`reattachUnheardTurns`).
    private var unheardTurnsTask: Task<Void, Never>?
    /// Stored ids of sessions with a running turn (the Sessions rows' "Working…").
    private var runningSessions: Set<String> = []
    /// [threads] The chats started from inside a bot's chat, which that chat draws in place (ThreadStore.swift).
    private(set) lazy var threadStore = ThreadStore(model: self)
    /// [threads] The Mac's pane shows a thread beside its bot chat: which thread, and the bot chat that stays on screen
    /// with it (two chats in front of the person; the thread's is the focused one).
    var threadPanel: (key: String, parent: WeakBox<LiveChatSession>, pane: WeakBox<UIViewController>)?
    /// The bot chat on screen beside its thread, for the turn `runtime` belongs to.
    private func isBesideThread(_ runtime: String) -> Bool {
        guard let parent = threadPanel?.parent.value, parent.observing else { return false }
        return parent.runtimeSessionId == runtime
    }
    /// [threads] A turn runs in this chat, as far as this device knows (a thread listed from another device says so).
    func isSessionWorking(_ storedId: String) -> Bool {
        runningSessions.contains(storedId) || sessionStore?.sessions.first(where: { $0.id == storedId })?.isRunning == true
    }
    /// [working-ledger] The chats the gateway itself says run a turn (any process, any device), read while the Sessions
    /// list is on screen: they say Working… there too (WorkingLedgerWatch).
    private var workingLedger: WorkingLedgerWatch?
    /// [live-status] The gateway's own word on which chats work and which wait on a person (chats not open here too).
    private var liveStatus: LiveStatusWatch?
    /// [questions] The requests this device holds, by the runtime id they wait in.
    private var waitingRuntimes: [String: (profile: String, storedId: String?, kind: NeedsInput, detail: String?)] = [:]
    /// [working-ledger] The app is in front (the ledger is read only then).
    private var ledgerAppActive = true
    /// [toolnow] Each heard chat's newest step (LiveSteps): the Bots and Sessions rows name it instead of "Working…".
    private var liveSteps = LiveSteps()
    /// [toolnow] One hand-over to the lists per quarter second: a burst of quick steps rebuilds them once.
    private var stepsPush: Task<Void, Never>?
    /// [sessions-m9] Stored ids of the chats where an approval, a question or a password prompt waits (3x-sessions §3.3).
    private var needsInputSessions: Set<String> = []
    /// The Bots list (or the Mac sidebar holding the bots) is showing: `BotStore` uses its on-screen cadence and
    /// `LiveStatusWatch` checks at the visible-list pace while it is.
    private var botsListShown = true
    /// The Sessions tab is the one showing (its list refreshes on the on-screen cadence only then, spec 03 §7.7).
    private var sessionsListShown = false
    /// [bot-chat-sessions] The Mac's strip under a chat's bar and its Chats tab, while they are drawn: a list of chats
    /// is on screen beside the chat, so the chats are read at the on-screen pace (10 s after a change), not the 150 s
    /// of a chat with no list in sight. A strip said to hold what is live would otherwise show a reply minutes late.
    private var chatListsOnShow: Set<ObjectIdentifier> = []
    func setChatList(_ owner: AnyObject, shown: Bool) {
        let id = ObjectIdentifier(owner)
        guard chatListsOnShow.contains(id) != shown else { return }
        if shown { chatListsOnShow.insert(id) } else { chatListsOnShow.remove(id) }
        updateListVisibility()
    }
    /// [m9/ipad] Two panes: the lists stay on screen beside the chat on show.
    private var listsBesideChat = false
    /// [notifications] When this account's socket was first ready (permission is never asked during the replay right after).
    var notificationsReadySince: Date?
    /// [notifications] A tapped alert's chat whose tabs weren't on screen within ~6 s (a slow first launch with nothing
    /// cached): it opens when they show (`openChatAwaitingTabs`), instead of being dropped.
    var chatAwaitingTabs: (stored: String, profile: String?, at: Date)?
    /// [tasks] The same for a tapped task's alert.
    var taskAwaitingTabs: (id: String, at: Date)?
    private var signingOut = false
    // [m2/pages] PagesServices (App/Pages/PagesServices.swift): the pages' stores let go before their caches are deleted.
    var onSignOutPages: (() -> Void)?
    /// [restore] The launch's reopened chat waits on the roster or the Sessions list (MainTabController+LaunchChat.swift).
    var onLaunchListsChange: (() -> Void)?
    var launchNeedsSessions = false
    /// [restore] Fired on roster, sessions, connection, or prepared-chat progress while the launch cover waits.
    var onLaunchReadinessChange: (() -> Void)?
    /// [restore] A remembered chat pre-opened behind the launch screen so its fresh messages are ready on frame 0.
    var preparedLaunchChat: (chat: RememberedChat, session: LiveChatSession)?
    /// [restore] `display.resume_last_session` was asked for this sign-in.
    var resumePreferenceRead = false
    /// Settings stream (1x-settings): saved gateways, news check, capabilities, version (App/Settings/AppModel+Settings.swift).
    lazy var settingsHub = SettingsHub(signIn: signIn)
    /// [all-gateways] Secondary gateway pool kept live when All Gateways Together is on.
    private(set) lazy var gatewayPool = MultiGatewayPool(signIn: signIn, cacheDirectory: Self.ensureListsCacheDirectory(), readOnlyGateway: readOnlyGateway)
    /// [groups] Group chats: the account's rooms, their mirror and their rounds (App/Groups/AppModel+Groups.swift).
    let groupsHub = GroupsHub()
    /// [sync] What follows the owner from device to device: pins, orders, settings (App/Sync/SyncHub.swift).
    let syncHub = SyncHub()
    /// [offline] The launch screen's signal, the reconnect notice and the two alerts (App/Offline/OfflineHub.swift).
    let offlineHub = OfflineHub()

    init(signIn: SignInService = SignInService(), readOnlyGateway: Bool = false) {
        self.signIn = signIn
        self.readOnlyGateway = readOnlyGateway
        offlineHub.model = self                       // [offline]
        // [live words] The bots' names are words every memo, Dictate and Talk take can write as spelled.
        LiveWordsVocabulary.botNames = { [weak self] in self?.bots.map(\.name) ?? [] }
        #if targetEnvironment(macCatalyst)
        macOccluded = AppVisibility.shared.isOccludedOrAway
        visibilityObserver = NotificationCenter.default.addObserver(forName: AppVisibility.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.macVisibilityChanged() }
        }
        #endif
        powerObserver = NotificationCenter.default.addObserver(forName: PowerState.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                let saving = PowerState.shared.saving
                self?.client?.setPowerSaving(saving)
                self?.gatewayPool.setPowerSaving(saving)
            }
        }
        allGatewaysObserver = NotificationCenter.default.addObserver(forName: AllGatewaysMode.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reconcileGatewayPool()
            }
        }
    }

    private var powerObserver: NSObjectProtocol?
    private var allGatewaysObserver: NSObjectProtocol?

    isolated deinit {
        if let visibilityObserver { NotificationCenter.default.removeObserver(visibilityObserver) }
        if let powerObserver { NotificationCenter.default.removeObserver(powerObserver) }
        if let allGatewaysObserver { NotificationCenter.default.removeObserver(allGatewaysObserver) }
    }

    /// [all-gateways] Syncs secondary gateway sockets, theme side, and app badge with saved accounts and `AllGatewaysMode`.
    func reconcileGatewayPool() {
        gatewayPool.reconcile(primaryId: account?.id, enabled: AllGatewaysMode.isOn)
        syncThemeSide()
        refreshBadge()
    }

    private func syncThemeSide() {
        guard let account else { return }
        let flags = signIn.store.accounts.map(\.isOpenClaw)
        if let openClaw = AllGatewaysThemePolicy.targetOpenClawSide(
            focusedIsOpenClaw: account.isOpenClaw,
            allGatewaysActive: isAllGatewaysActive,
            savedOpenClawFlags: flags
        ) {
            Theme.shared.follow(openClaw: openClaw)
        }
    }

    #if targetEnvironment(macCatalyst)
    /// [battery] Mac Catalyst never fires `sceneDidEnterBackground` when windows are covered, minimized, hidden (⌘H),
    /// on another Space, or behind a locked/sleeping display. Pause all stores, warmers, and secondary watchers here
    /// while keeping the single main WebSocket alive (at a relaxed 45 s heartbeat) so macOS notifications still arrive.
    private func macVisibilityChanged() {
        let occluded = AppVisibility.shared.isOccludedOrAway
        let away = AppVisibility.shared.isUserAway
        if occluded != macOccluded {
            macOccluded = occluded
            client?.setMacOccluded(occluded)
            gatewayPool.setMacOccluded(occluded)
            if occluded {
                botStore?.appDidEnterBackground()
                sessionStore?.appDidEnterBackground()
                warmer?.appActive = false
                activityStore?.setAppActive(false)
                settingsHub.appActive(false)
                ledgerAppActive = false
                liveStatus?.setWanted(false)
                updateListVisibility()
                viewingBeat.poke()
                groupsHub.appActive(false)
            } else {
                botStore?.appDidBecomeActive()
                sessionStore?.appDidBecomeActive()
                warmer?.appActive = true
                activityStore?.setAppActive(true)
                settingsHub.appActive(true)
                ledgerAppActive = true
                liveStatus?.setWanted(true)
                updateListVisibility()
                viewingBeat.poke()
                groupsHub.appActive(true)
            }
        }
        if away {
            if let account { AttachmentCenter.existing(account.id)?.flush() }
            QueueStash.shared.flush()
            LostSends.shared.flush()
            DispatchQueue.global(qos: .utility).async {
                TranscriptCache.shared.flush()
                RosterDiskWriter.shared.flush()
            }
        }
    }
    #endif

    /// Where both list stores keep their per-account files (`<kind>-<account key>.json`).
    static var listsCacheDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appending(path: "lists", directoryHint: .isDirectory)
    }

    /// Ensures `Application Support/lists/` is created with device-unlocked protection and excluded from iCloud/device backups.
    static func ensureListsCacheDirectory(_ url: URL = listsCacheDirectory) -> URL {
        var dir = url
        try? FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        )
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
        return dir
    }

    // MARK: - AppServices

    var bots: [Bot] { botStore?.bots ?? [] }
    var sessions: [SessionSummary] { sessionStore?.sessions ?? [] }
    var sessionsOutsideKeptProjects: [SessionSummary] { sessionStore?.sessionsOutsideKeptProjects() ?? [] }

    /// [project-keep] The lists beside a chat: `sessions` less a kept project's chats, the chat on screen kept.
    func sessionsOutsideKeptProjects(keeping id: String?) -> [SessionSummary] {
        sessionStore?.sessionsOutsideKeptProjects(keeping: id) ?? []
    }

    func refreshBots() {
        guard let botStore else { return }
        Task { await botStore.refresh() }
    }

    func refreshSessions() {
        guard let sessionStore else { return }
        Task { await sessionStore.refresh() }
    }

    func chat(for bot: Bot) -> ChatSessionModel {
        guard let client, let account, let botStore else { return UnavailableChat(title: bot.name, profile: bot.id, head: bot.head) }
        // Verify round 3: the bot's chat still sending its queue off screen opens as itself (its queue, its reply).
        if let away = awayChats.first(where: { $0.menus.isBotChat && $0.profile == bot.id
            && (bot.canonicalSessionId == nil || $0.storedSessionId == bot.canonicalSessionId) }) { return away }
        botStore.noteChatOpening(true)
        botStore.noteBotOpening(bot.id, true)      // [botslist] its row says "Waking up…" once this has taken a second
        let chat = LiveChatSession(client: client, account: account, profile: bot.id, storedSessionId: bot.canonicalSessionId,
                                   title: bot.name, head: bot.head, cache: .shared,
                                   resolveSessionId: { [weak botStore] in
                                       guard let botStore else { throw CancellationError() }
                                       return try await botStore.chatSessionId(for: bot)
                                   },
                                   lastActive: bot.lastActive)
        chat.botName = bot.name
        chat.modelName = botStore.profile(named: bot.id)?.model
        chat.menus.isBotChat = true             // MENUS (spec 1x §4.1): a bot's own chat offers no Rename
        wireThreads(on: chat)                   // [threads] §9
        chat.activityLink.store = activityStore       // [activity]
        wire(chat)
        chat.keepQueue()                        // verify round 3: a queue left in this chat comes back
        chat.adoptEarlierDraft()                // the row's "Draft:" words are the ones the field opens with
        chat.readAhead()                        // [smooth-open]
        return chat
    }

    /// Thread creation is explicit. Busy sends, including reconnect retries, stay in the chat the user chose.
    private func wireThreads(on chat: LiveChatSession) {
        chat.allowsManualThreads = true
    }

    func chat(for session: SessionSummary) -> ChatSessionModel {
        let owner = botStore?.bot(named: session.profile)
        guard let client, let account else { return UnavailableChat(title: session.title, profile: session.profile, head: owner?.head) }
        // [openclaw-main] OpenClaw's Main chat is the agent's own chat: it opens the way a Bot Chat does (the agent's
        // name as the title, Bot Info on a tap, no Rename), through the same path the Bots tab used.
        if account.isOpenClaw, session.isMainChat, let owner,
           owner.canonicalSessionId == nil || owner.canonicalSessionId == session.id {
            sessionStore?.markOpened(session)
            return chat(for: owner)
        }
        if let away = awayChats.first(where: {
            $0.storedSessionId == session.id && SessionStripRules.sameBot($0.profile, session.profile)
        }) {
            if let source = session.source { away.sessionSource = source }
            away.openedAsRunningInbox = session.source == CronInboxAPI.sessionSource && session.isRunning
            sessionStore?.markOpened(session)
            return away
        }
        botStore?.noteChatOpening(true)
        let chat = LiveChatSession(client: client, account: account, profile: session.profile, storedSessionId: session.id,
                                   title: session.title, head: owner?.head, cache: .shared, resolveSessionId: nil,
                                   lastActive: session.lastActive)
        chat.botName = owner?.name ?? sessionStore?.ownerName(for: session) ?? session.title
        chat.sessionSource = session.source
        chat.openedAsRunningInbox = session.source == CronInboxAPI.sessionSource && session.isRunning
        chat.modelName = botStore?.profile(named: session.profile)?.model
        if let cwd = session.cwd?.trimmingCharacters(in: .whitespacesAndNewlines), !cwd.isEmpty {
            chat.menus.cwd = cwd
        }
        if account.isOpenClaw, !session.isMainChat {
            // [openclaw-from] A side chat says so under its title, and where it came from when known.
            let agent = chat.botName.trimmingCharacters(in: .whitespaces)
            let from = session.openClawParentTitle.map { "↳ \($0)" } ?? "Side chat"
            chat.headerSubtitle = agent.isEmpty ? from : "\(from) · \(agent)"
            chat.openClawParentId = session.openClawParentId
            chat.openClawParentTitle = session.openClawParentTitle
        }
        if threadStore.isThreadSession(storedId: session.id, profile: session.profile) {
            chat.menus.isThread = true
        } else {
            wireThreads(on: chat)
        }
        chat.activityLink.store = activityStore       // [activity]
        sessionStore?.markOpened(session)
        wire(chat)
        chat.keepQueue()                        // verify round 3
        chat.readAhead()                        // [smooth-open]
        return chat
    }

    /// A new chat with a bot (Bots row › New Chat, Bot Info › New Chat): not its Bot Chat but a fresh session in its
    /// profile, made on the gateway (`session.create`) as the chat opens; it lists in Sessions once it has a message.
    /// `folder`: a project's root (Sessions › a project's New Chat); the chat starts there instead of the default folder.
    func newChat(for bot: Bot, folder: String? = nil) -> ChatSessionModel {
        freshChat(for: bot, folder: folder, shownTitle: "New Chat", extra: [:], created: nil)
    }

    /// [start-page] The Mac's start page: a new chat with the bot that is made on the gateway by its first message, not
    /// by being on show (`LiveChatSession.opensOnFirstSend`, as a task's), so a launch leaves no empty chat behind.
    /// Nil when no live chat can be made (signed out).
    func startChat(for bot: Bot) -> ChatSessionModel? {
        guard let live = newChat(for: bot, folder: nil) as? LiveChatSession else { return nil }
        live.opensOnFirstSend = true
        botStore?.noteChatOpening(false)
        return live
    }

    /// [project-new-chat-model] A project's New Chat: `start` is what its settings add to `session.create` (`model` and
    /// `provider`, `reasoning_effort`); empty, the call is the one above exactly.
    func newChat(for bot: Bot, folder: String?, start: [String: JSONValue]) -> ChatSessionModel {
        freshChat(for: bot, folder: folder, shownTitle: "New Chat", extra: start, created: nil)
    }

    /// [tile-chats] A tile's own chat (New Tile, Change…, a tile's button with no chat yet): born hidden, as a task's
    /// is, so no list on any device nor the desktop app's sidebar shows it; the tile opens it (owner 2026-11-21).
    func tileChat(for bot: Bot) -> ChatSessionModel {
        freshChat(for: bot, folder: nil, shownTitle: "New Chat", extra: ["hidden": true], created: nil)
    }

    /// [tasks] A task's own chat: born hidden (never in Sessions, nor the desktop app's sidebar) under `sessionTitle`,
    /// headed `shownTitle` here; `created` gets the stored id once the gateway made it, so the task can keep it.
    func taskChat(for bot: Bot, sessionTitle: String, shownTitle: String,
                  created: @escaping @MainActor (String) -> Void) -> ChatSessionModel {
        let chat = freshChat(for: bot, folder: nil, shownTitle: shownTitle,
                             extra: ["title": .string(sessionTitle), "hidden": true], created: created)
        // [tasks] Opening the task's page makes no chat: the first message (or starting to write) does.
        if let live = chat as? LiveChatSession {
            live.opensOnFirstSend = true
            botStore?.noteChatOpening(false)
        }
        return chat
    }

    func freshChat(for bot: Bot, folder: String?, shownTitle: String, extra: [String: JSONValue],
                           allowsThreads: Bool = true, threadSeed: [ThreadSeed.Row] = [],
                           created: (@MainActor (String) -> Void)?) -> ChatSessionModel {
        guard let client, let account, let botStore else { return UnavailableChat(title: shownTitle, profile: bot.id, head: bot.head) }
        botStore.noteChatOpening(true)
        let profile = bot.id
        let params = extra.merging(["profile": .string(profile), "follow_profile_config": true,
                                    "idempotency_key": .string(UUID().uuidString)]) { _, base in base }
        let chat = LiveChatSession(client: client, account: account, profile: profile, storedSessionId: nil, title: shownTitle,
                                   head: bot.head, cache: .shared,
                                   resolveSessionId: { [weak client] in
                                       guard let client else { throw CancellationError() }
                                       let made = try await SessionCreate.call(client, profile: profile, params,
                                                                               folder: folder, timeout: .seconds(30), threadSeed: threadSeed)
                                       guard let stored = RosterText.trimmed(made["stored_session_id"]) ?? RosterText.trimmed(made["session_id"])
                                       else { throw RPCError(code: 4007, message: "The gateway didn’t start a new chat.", data: nil) }
                                       if let created { await MainActor.run { created(stored) } }
                                       return stored
                                   }, startsNew: true)
        chat.pendingThreadSeed = threadSeed
        chat.botName = bot.name
        chat.modelName = extra["model"]?.string ?? botStore.profile(named: profile)?.model   // [project-new-chat-model] the project's own
        if let folder = folder?.trimmingCharacters(in: .whitespacesAndNewlines), !folder.isEmpty {
            chat.menus.cwd = folder   // [new-chat-project] known on frame 0 before session.create / session.resume answers
        }
        chat.listsWhenStarted = extra["hidden"]?.bool != true   // [#440] a task's or a tile's chat stays off the lists
        if chat.listsWhenStarted {
            // #613: stable unsent draft scope per bot (and optional project folder) so switching away before sending
            // keeps the composer draft when returning to a new session with this bot.
            let cleanFolder = folder?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            chat.pendingScope = cleanFolder.isEmpty ? "new" : "new|\(cleanFolder)"
            if account.isOpenClaw, let group = RosterText.trimmed(extra["category"]) {
                chat.pendingScope = "new|group|\(group.utf8.count)|\(group)|\(cleanFolder)"
            }
        }
        if allowsThreads, chat.listsWhenStarted { wireThreads(on: chat) }
        chat.activityLink.store = activityStore       // [activity]
        wire(chat)
        chat.keepQueue()
        return chat
    }

    func markRead(_ bot: Bot) {
        botStore?.markRead(bot)
    }

    private var rosterWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    /// Background discovery shares the same readiness notification as launch, with a bounded fallback.
    func waitForDiscoveryRoster() async {
        guard !Task.isCancelled, !botsLoaded || bots.isEmpty else { return }
        let id = UUID()
        let timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            self?.rosterWaiters.removeValue(forKey: id)?.resume()
        }
        defer { timeout.cancel() }
        await withTaskCancellationHandler {
            await withCheckedContinuation { rosterWaiters[id] = $0 }
        } onCancel: {
            Task { @MainActor [weak self] in self?.rosterWaiters.removeValue(forKey: id)?.resume() }
        }
    }

    private func resumeRosterWaiters(teardown: Bool = false) {
        guard !rosterWaiters.isEmpty, teardown || (botsLoaded && !bots.isEmpty) else { return }
        let waiting = rosterWaiters
        rosterWaiters.removeAll()
        for waiter in waiting.values { waiter.resume() }
    }

    var botsLoaded: Bool {
        guard let botStore else { return false }
        if case .failed = botStore.loadState { return true }
        return botStore.phase >= .slim
    }

    func setBotsListShown(_ shown: Bool) {
        guard botsListShown != shown else { return }
        botsListShown = shown
        updateListVisibility()
    }

    func setSessionsListShown(_ shown: Bool) {
        guard sessionsListShown != shown else { return }
        sessionsListShown = shown
        updateListVisibility()
    }

    func setListsBesideChat(_ beside: Bool) {
        guard listsBesideChat != beside else { return }
        listsBesideChat = beside
        updateListVisibility()
    }

    /// Keeps `BotStore`, `SessionStore`, `WorkingLedgerWatch` and `LiveStatusWatch` aligned on which list is visible:
    /// on a phone a pushed chat covers the lists; in two panes the shown list stays visible beside it.
    private func updateListVisibility() {
        let chatCovering = focusedChat != nil && !listsBesideChat
        let botsSeen = botsListShown && !chatCovering
        let sessionsSeen = (sessionsListShown && !chatCovering) || !chatListsOnShow.isEmpty
        botStore?.setListVisible(botsSeen)
        botStore?.setChatFocused(focusedChat != nil && !botsSeen)
        sessionStore?.setListVisible(sessionsSeen)
        sessionStore?.setChatFocused(focusedChat != nil && !sessionsSeen)
        workingLedger?.setWanted(ledgerAppActive && sessionsSeen)
        liveStatus?.setListVisible(sessionsSeen || botsSeen)
        gatewayPool.setListVisible(botsSeen)
    }

    /// The Sessions rows' Working…: turns this app heard, chats holding a live child (§8.4), and what the gateway says
    /// (its turns, and [roster-working] chats whose background command or helper still runs after the turn ended).
    private func pushRunning() {
        sessionStore?.setRunning(runningSessions.union(activityStore?.liveWorkStoredIds ?? [])
            .union(workingLedger?.storedIds ?? []).union(workingLedger?.backgroundIds ?? [])   // [roster-working]
            .union(liveStatus?.working ?? []))
    }

    /// [live-status] The gateway's word changed: the Sessions rows and the bots follow.
    private func liveStatusChanged() {
        pushRunning()
        pushWaiting()
        let waiting = liveStatus?.waiting ?? []
        botStore?.setLiveStatus(working: liveStatus?.working ?? [], waiting: waiting)
        pushSteps()
        // Issue #530: if the open chat transitioned to waiting (e.g. queue-only approval), pull pending approvals live.
        if let chat = focusedChat, let stored = chat.storedSessionId, waiting.contains(stored) {
            chat.promptsCameOnScreen()
        }
    }

    func prefetchChat(for bot: Bot) {
        warmer?.prefetch(bot)
    }

    enum SignOutDecision: Equatable, Sendable {
        case fullSignOut(account: GatewayAccount?)
        case purgeOnly(previousAccount: GatewayAccount)
    }

    nonisolated static func signOutDecision(asked: GatewayAccount?, current: GatewayAccount?) -> SignOutDecision {
        guard let current else { return .fullSignOut(account: asked) }
        guard let asked else { return .fullSignOut(account: current) }
        if current.id == asked.id { return .fullSignOut(account: current) }
        return .purgeOnly(previousAccount: asked)
    }

    /// Sign Out (Account screen, spec 01 §17): stop the stores, end the client and its session (a password session is
    /// also ended on the gateway in the background), forget this account's local caches, then decide what to show.
    func signOut() {
        // [notifications] This device leaves the gateway's push list first (<= 4 s), while the client can still ask.
        guard !signingOut else { return }
        signingOut = true
        // The account being left, as it is now: if the gateway ends its session during the waits below (the app off
        // screen), it is torn down early and `account` reads nil, but its chats, drafts and memos still go.
        let asked = (account: account, bots: botStore, sessions: sessionStore)
        Task { @MainActor in
            defer { signingOut = false }
            await screenLeaving()                 // [screen] control is handed back while the client can still ask
            await notificationsLeaving(signingOut: true)
            switch Self.signOutDecision(asked: asked.account, current: account) {
            case .fullSignOut(let resolved):
                let bots = account == nil ? asked.bots : botStore
                let sessions = account == nil ? asked.sessions : sessionStore
                finishSignOut(leaving: resolved, bots: bots, sessions: sessions)
            case .purgeOnly(let previousAccount):
                // Another account became active while awaiting network teardown: never destroy local caches of an
                // account that is still signed in in Keychain. Remove the leaving account first (it is no longer
                // current) and only purge its caches once it is gone from Keychain.
                if signIn.store.stored(previousAccount) != nil {
                    guard (try? await signIn.remove(previousAccount)) != nil else { return }
                    settingsHub.accountsChanged()
                }
                guard signIn.store.stored(previousAccount) == nil else { return }
                let staleBots = asked.bots === botStore ? nil : asked.bots
                let staleSessions = asked.sessions === sessionStore ? nil : asked.sessions
                purgeAccountCaches(leaving: previousAccount, bots: staleBots, sessions: staleSessions)
            }
        }
    }

    private func finishSignOut(leaving: GatewayAccount?, bots: BotStore?, sessions: SessionStore?) {
        if leaving?.kind == .nous, leaving?.usesOwnLogin != true { NousSheetLogin.signedOut() }   // [nous-different-account] the next sheet asks who you are
        gatewayPool.tearDownAll()                     // [all-gateways] close secondary sockets on sign-out
        tearDown(shutdownClient: false)           // SignInService ends the client and still logs out with its cookies
        signIn.signOut()
        shareLeaving()                                // [share] the sheet offers nobody once signed out
        settingsHub.accountsChanged()                 // settings stream
        BotsFilterMemory.reset()                      // [botslist] the next sign-in starts unfiltered
        // [m2/pages] Jobs, Kanban and Artifacts caches go with the account (docs/spec/1x-pages.md §2.1, §2.5).
        onSignOutPages?()
        purgeAccountCaches(leaving: leaving, bots: bots, sessions: sessions)
        intentsSignedOut()                            // [intents]
        chatAwaitingTabs = nil                        // [notifications] a tapped alert's chat never opens under the next account
        taskAwaitingTabs = nil
        if signIn.store.accounts.isEmpty {
            offlineHub.signedOutOfLast()              // [offline] §3.5: nothing left to name
            PromptLibrary.shared.removeAll()          // ⋯ › Prompts: shared by every account, so kept until the last goes
        }
        onSignedOut?()
    }

    private func purgeAccountCaches(leaving: GatewayAccount?, bots: BotStore?, sessions: SessionStore?) {
        if let leaving { ServerIssues.shared.signOut(account: leaving.id) }   // [capabilities] 3x §8.1
        if let leaving { AddOnReminder.shared.signOut(account: leaving.id) }   // [addon-reminder]
        if let leaving { PluginUpdateReminder.shared.signOut(account: leaving.id) }   // [plugin-updates]
        bots?.removeCachedData()
        sessions?.removeCachedData()
        if let leaving { SyncHub.forgetLists(accountId: leaving.id) }   // [sync] 13-1: with the lists' state it was about
        if let leaving {
            GroupStore.removeFiles(directory: Self.listsCacheDirectory, account: leaving)   // [groups] rooms, marks, pins
            TranscriptCache.shared.purge(account: leaving.id)
            QueueStash.shared.purge(accountId: leaving.id)            // verify round 3: messages kept queued
            LostSends.shared.purge(accountId: leaving.id)             // [sessions-m9] the rows' "Not Delivered:" words
            SideResultStash.shared.purge(accountId: leaving.id)       // /btw and /bg results kept for the launch
            AttachmentCenter.signedOut(accountId: leaving.id)       // [attachments] drafts, phone copies, media cache
            MemoDisk.flush(); MemoPaths.purge(accountId: leaving.id)   // VOICE: recordings, drafts, played memos
            // MENUS (spec 1x §2.3): favourites, recents and presets go with the account's other caches.
            ModelPrefs.forget(accountId: leaving.id)
            CommandFavorites.forget(accountId: leaving.id)            // starred commands
            ManualChatTitles.forget(accountId: leaving.id)
            ModelCatalogCache.shared.forget(account: leaving.id)
            CommandsCatalogCache.shared.forget(account: leaving.id)
            LaunchChatMemory.shared.forget(account: leaving.id)   // [restore] the chat left on show, the preference
            // [13-19] What Remove Gateway deletes and this didn't: the plugin list, the warm Capabilities copy, the
            // bots' photos (also when no Bots store was made).
            PluginListCache.shared.forget(account: leaving)
            CapabilitiesWarmCache.shared.forget(account: leaving.id)
            BrowserLastPages.shared.purge(account: leaving.id)          // [last-page] the bots' last browser pages
            BotPhotoStore.purge(cacheDirectory: Self.listsCacheDirectory, account: leaving)
        }
        if let leaving {
            PagesCache.purge(account: leaving)
            PagesTabs.forgetDefaults(leaving)
            LogUploader.shared.forget(account: leaving.id)
            GatewayLaunchPrefs.forget(accountId: leaving.id)
            CloudDesktopWeb.purgeDataStore(for: leaving.baseURL)
            SoulDraftStore.standard.removeAll(account: leaving.id)   // [13-12] unsaved SOUL.md text, beside the page caches
            KeychainToolRuleVault(account: leaving.id).removeAll()   // [13-13] half-saved connectors' copies (may hold headers)
            PhoneCallController.signOut(accountID: leaving.id)       // samplehost key, call transcripts, and active pollers
            OnePasswordAllowModel.reset(accountId: leaving.id)
            LinkWalletModel.reset(accountId: leaving.id)
            ChatExecApprovals.forget(accountId: leaving.id)
        }
    }

    // MARK: - Account lifecycle

    /// Signed in (launch restore or a fresh sign-in): the client, the stores (painted from their caches at once), and
    /// the connection watch. When `promoted` is supplied (fast cross-gateway focus in All Gateways mode), reuses the
    /// already-open client, bot store, and live status watch without dropping its socket.
    func activate(_ account: GatewayAccount, promoted: GatewayRuntimeTransfer? = nil, snapshot: LaunchStoreSnapshot? = nil) {
        if promoted == nil, self.account?.id == account.id, let existing = client, signIn.isActiveClient(existing, for: account) { return }
        if promoted == nil { tearDown(shutdownClient: true) }
        self.account = account
        launchNeedsSessions = account.isOpenClaw
        holdingIntentCatalog = snapshot != nil && MainTabController.launchRestorePending
        OnePasswordAllowModel.setActiveAccount(account.id)
        LinkWalletModel.setActiveAccount(account.id)
        TranscriptCache.shared.reopen(account: account.id)   // [13-7] a sign-out's purge stopped its saves
        MemoAccountStores.shared.activate(accountId: account.id)   // VOICE
        let client = promoted?.client ?? signIn.client(for: account)
        self.client = client
        // [offline] (review) A read-only gateway session writes nothing at all, the app's own performance log included.
        // Both read-only switches are DEBUG launch arguments today (`-HQDebugReadOnly`, the pages' `-HQPagesReadOnly`).
        var readOnly = readOnlyGateway
        #if DEBUG
        readOnly = readOnly || UserDefaults.standard.bool(forKey: "HQPagesReadOnly")
        #endif
        if readOnly || !client.capabilities.contains(.diagnosticsUpload) {
            LogUploader.shared.setSender(nil, account: account.id)
        } else {
            LogUploader.shared.setSender({ body in
                _ = try await client.rest("POST", LogUploader.route, query: [], body: body, timeout: 20)
            }, account: account.id)   // [13-9] lines logged on this gateway go to this gateway only
        }
        connection = client.connectionState
        if client.capabilities.contains(.watchBrowser), let pluginSockets = client as? any GatewayPluginSockets {
            browser = BrowserService(rest: client, sockets: pluginSockets)   // [browser]
            browser?.hostedGateway = CloudGatewayFlow.isCloud(account.baseURL)   // [cloud-hosted]
            browser?.accountId = account.id                                  // [last-page]
            registerBrowserMenu()                                     // [browser]
            startPresence()                                           // [presence]
        } else {
            browser = nil
        }
        if client.capabilities.contains(.botScreen) {
            screen = ScreenService(client: client)                    // [screen]
            registerScreenMenu()                                      // [screen]
        } else {
            screen = nil
        }
        if client.capabilities.contains(.terminal) {
            registerTerminal()                                        // [terminal]
        }
        // [questions] Before any chat: it subscribes to the events every request arrives on.
        if ServerRequestsSwitch.enabled {
            let center = ServerRequestCenter(client: client)
            let sheets = PromptSheetStore()
            center.onNeedsInput = { [weak self] runtime, profile, storedId, kind, detail in
                self?.needsInputChanged(runtime, profile, storedId, kind, detail)
            }
            center.onRemoved = { [weak sheets] ids in
                sheets?.drop(ids)
                NotificationHub.shared.withdrawLocal(requests: ids)   // [notifications] UX study #257
            }
            serverRequests = center
            promptSheets = sheets
        }
        if client.capabilities.contains(.previewTabs) {
            // [preview-tab] The collaborative In-App Browser beside a chat: opens via toolbar / ⌥⌘B / `desktop_preview`,
            // answers `preview.read`, and executes `preview.act` (`drive_preview` / `annotate_preview` / `vault`).
            let previewTabs = PreviewTabCenter(client: client, accountId: account.id)
            previewTabs.isLocalGateway = account.baseURL.host.map(PreviewTarget.isLoopback) ?? false
            previewTabs.openWatchBrowser = { [weak self] screen in
                guard let self else { return }
                self.openBrowser(self.browserScope(for: screen.session), from: screen)
            }
            previewTabs.hasLiveWatchBrowser = { [weak self] screen in
                guard let self, let browser = self.browser else { return false }
                return self.browserScope(for: screen.session).viewerRow(in: browser.activity.rows) != nil
            }
            previewTabs.openPasswordsSettings = { [weak self] presenter in
                guard let self else { return }
                #if targetEnvironment(macCatalyst)
                if MacSettingsWindow.open(section: .passwords) { return }
                #endif
                SettingsScreens.presentSettings(from: presenter, services: self) { nav in
                    if let root = nav.viewControllers.first as? SettingsRootController {
                        SettingsNavigator.openRoot("vault", router: root.router)
                    }
                }
            }
            self.previewTabs = previewTabs
            serverRequests?.previewReader = { [weak previewTabs] session, params in
                await previewTabs?.read(session: session, params: params)
            }
            serverRequests?.previewActor = { [weak previewTabs] session, params in
                await previewTabs?.act(session: session, params: params)
            }
        } else {
            self.previewTabs = nil
        }
        // [attachments] drafts restored and their uploads resumed, chat on screen or not (docs/spec/1x-attachments.md §6.3)
        let attachments = AttachmentCenter.center(for: account, client: client)

        let directory = Self.ensureListsCacheDirectory()
        let seed = snapshot.flatMap { $0.matches(account, directory) ? $0 : nil }
        let accountId = account.id
        func configureBots(_ bots: BotStore) {
            bots.readOnlyGateway = readOnlyGateway
            bots.reconcilesPinned = true                // [botslist] desktop pins and unpins get their agreeing section (L147)
            // Verify round 3: a bot's chat with words typed and not sent says "Draft: <words>" on its row (spec 02 §6.4).
            bots.draftWords = { [weak attachments] profile, chatId in
                guard let attachments else { return nil }
                let typed = attachments.draft("\(accountId)|\(profile)|\(chatId ?? "")").text
                return typed.isEmpty && chatId != nil ? attachments.draft("\(accountId)|\(profile)|").text : typed
            }
            // [botslist] A send in the Bot Chat that may never have arrived leads the bot's row: "Not Delivered: <words>".
            bots.lostWords = { profile, chatIds in
                chatIds.lazy.compactMap { LostSends.shared.first(accountId: accountId, profile: profile, chatId: $0)?.text }.first
            }
        }
        let bots = promoted?.botStore ?? BotStore(client: client, account: account, cacheDirectory: directory,
            autoStart: false, snapshot: seed, configure: configureBots, label: { ModelNames.displayModelName($0) })
        if promoted != nil {
            configureBots(bots)
            bots.refreshDrafts()
        }
        attachments.onDraftChange = { [weak self] in
            guard let self, self.focusedChat == nil else { return }
            self.botStore?.refreshDrafts()
            self.sessionStore?.refreshPending()       // [sessions-m9] the Sessions row's "Draft:" line
        }
        bots.onSlimReady = { [weak self] in
            StartupTimings.shared.markOnce("launch.botsFresh")
            if self?.launchNeedsSessions == false { self?.scheduleFreshListMark() }
            self?.resumeRosterWaiters()
            self?.onLaunchListsChange?()
            self?.onLaunchReadinessChange?()
        }
        bots.onChange = { [weak self] in self?.botsChanged() }
        let sessions = SessionStore(client: client, account: account, cacheDirectory: directory,
            autoStart: false, snapshot: seed, configure: { [bots, attachments] sessions in
            sessions.readOnlyGateway = self.readOnlyGateway
            // [own-folder] A bot's own chat, whose folder New Chat leaves out of its projects.
            sessions.botChatId = { [weak bots] profile in bots?.profile(named: profile)?.canonicalSession?.openId }
            // [sessions-m9] A row's pending line (3x-sessions §9.4): a send that may never have arrived wins over words
            // waiting in the field. The reconnect probe's counters go to `probe.txt` for the UI tests (§11.2).
            sessions.pendingLine = { [weak attachments] profile, storedId in
                let lost = LostSends.shared.first(accountId: accountId, profile: profile, chatId: storedId)?.text
                return SessionPending.pending(lost: lost, draft: attachments?.draft("\(accountId)|\(profile)|\(storedId)").text)
            }
        }, label: { ModelNames.displayModelName($0) })
        LostSends.shared.onChange = { [weak self] in
            self?.sessionStore?.refreshPending()
            self?.botStore?.refreshDrafts()           // [botslist] the Bots row's "Not Delivered:" line follows too
        }
        sessions.onDeleted = { profile, storedId in
            LostSends.shared.clear(accountId: accountId, profile: profile, chatId: storedId)
            TranscriptCache.shared.removeEverywhere(account: accountId, storedId: storedId)      // [load-cache] its saved tail too
        }
        bots.onDeleted = { name in TranscriptCache.shared.removeProfile(account: accountId, profile: name) }
        #if DEBUG
        sessions.onProbeStats = { DebugHooks.recordText($0.text, as: "probe.txt") }
        if DebugHooks.resetSessionsView {          // UI tests: Filter and Sort from its defaults, no lost send or draft kept
            UserDefaults.standard.removeObject(forKey: NewChatLast.botKey)       // the New Chat sheet remembers nothing
            UserDefaults.standard.removeObject(forKey: NewChatLast.projectsKey)
            UserDefaults.standard.removeObject(forKey: NewChatLast.recentsKey)
            sessions.setView { $0 = SessionsViewPrefs() }
            sessions.showBackgroundRuns = false
            sessions.showOutsideChats = false
            sessions.resetGroupFolds()
            sessions.resetOrders()                 // [manual-order]
            sessions.resetProjectBotChoices()      // [project-default-bot]
            sessions.resetProjectSettings()        // [project-settings]
            LostSends.shared.purge(accountId: accountId)
            attachments.debugReset()
        }
        if DebugHooks.resetUnread {                // [sessions-layout] chats' and bots' unread marks from scratch
            sessions.resetUnreadForTests()
            bots.resetUnreadForTests()
        }
        if DebugHooks.outsideChats { sessions.showOutsideChats = true }
        if let group = DebugHooks.sessionsGroupBy { sessions.setView { $0.groupBy = group } }
        if let project = DebugHooks.sessionsProject { sessions.setView { $0.projectFilter = [project] } }
        if let on = DebugHooks.sessionsPreview { sessions.setView { $0.recentPreview = on } }
        for key in DebugHooks.sessionsOpen { sessions.setGroupCollapsed(SessionListPipeline.projectPrefix + key, false) }
        for id in DebugHooks.sessionsFold { sessions.setGroupCollapsed(id, true) }
        if !DebugHooks.sessionsRunning.isEmpty {
            runningSessions.formUnion(DebugHooks.sessionsRunning)
            sessions.setRunning(runningSessions)
        }
        #endif
        // [/sessions-m9]
        sessions.onChange = { [weak self] in
            guard let self else { return }
            if !self.didMarkSessionsFresh, self.launchSessionsFresh {
                self.didMarkSessionsFresh = true
                StartupTimings.shared.markOnce("launch.sessionsFresh")
                if self.launchNeedsSessions { self.scheduleFreshListMark() }
            }
            self.onSessionsChange?()
            for entry in self.openChatScreens {
                if let screen = entry.screen.value {
                    self.updatePRTitle(screen)
                    self.updateProjectBadge(screen)
                }
            }
            self.onLaunchListsChange?()              // [restore]
            self.onLaunchReadinessChange?()          // [restore]
            self.scheduleChromeBroadcast(projects: true, intents: true, threads: true)
        }
        botStore = bots
        sessionStore = sessions
        BotFaces.shared.use(bots.photos)       // [photoheads] every face draws this account's photos from here on
        BotMoods.shared.primaryAccountId = account.id   // [all-gateways] scope primary moods against secondary gateways
        BotPhotoPicker.removeLeftoversAtLaunch()       // [photoheads] files a pick left when the app was last closed
        // [activity] One store for the account: it hears every event once, for chats on screen or not.
        let activity = ActivityStore(client: client)
        activity.onLiveWorkChange = { [weak self] profile in self?.refreshWorking(profile) }
        activity.onLiveSummaryChange = { [weak self] in self?.pushSteps() }
        activity.start()
        activity.setAppActive(!macOccluded)
        activityStore = activity
        if client.capabilities.contains(.pushRelay) {
            let ledger = WorkingLedgerWatch(client: client)       // [working-ledger]
            ledger.onChange = { [weak self] in self?.pushRunning(); self?.pushSteps() }
            ledger.profiles = { [weak self] in self?.bots.map(\.id) ?? [] }   // [roster-working]
            workingLedger = ledger
        } else {
            workingLedger = nil
        }
        let live = promoted?.liveStatus ?? LiveStatusWatch(client: client)            // [live-status]
        live.onChange = { [weak self] in self?.liveStatusChanged() }
        liveStatus = live
        ledgerAppActive = !macOccluded
        updateListVisibility()
        live.setWanted(ledgerAppActive)
        let warmer = ChatWarmer(client: client, account: account)
        warmer.appActive = !macOccluded
        warmer.isOpen = { [weak self] profile in self?.focusedChat?.profile == profile }
        // [offline] §6.10: the web's order — the chat the next launch reopens first, then bots, then 15 Sessions rows.
        warmer.lastChat = { LaunchChatMemory.shared.recall(account: account.id).map { WarmOrder.LastChat(profile: $0.profile, storedId: $0.botChat ? nil : $0.storedId) } }
        warmer.sessionRows = { [weak self] in self?.sessionStore?.sessions ?? [] }
        self.warmer = warmer
        #if DEBUG
        // Probes of a first open with nothing saved (`-HQDebugNoWarmer YES`): no chat tails are saved ahead of a tap.
        if UserDefaults.standard.bool(forKey: "HQDebugNoWarmer") { self.warmer = nil }
        #endif
        sessions.profileDisplayNames = Self.displayNames(bots.bots)
        sessions.projectBots = Self.projectBots(bots.bots)
        updateListVisibility()
        if promoted == nil { bots.start() } else { bots.appDidBecomeActive() }
        sessions.start()
        if PowerState.shared.saving {
            client.setPowerSaving(true)
        }
        if macOccluded {
            client.setMacOccluded(true)
            bots.appDidEnterBackground()
            sessions.appDidEnterBackground()
        }

        let states = client.connectionStates()
        statesTask = Task { [weak self] in
            for await state in states {
                guard let self else { return }
                self.connectionChanged(state)
            }
        }
        let events = client.events(where: Self.makeGatewayEventFilter())
        eventsTask = Task { [weak self] in
            for await event in events {
                guard let self else { return }
                self.gatewayEvent(event)
            }
        }
        settingsDidActivate(account, client: client)  // settings stream
        notificationsDidActivate(account, client: client)   // [notifications]
        shareActivated(account)                       // [share] roster for the sheet; a share made while away opens its chat
        intentsDidActivate(account, refreshCatalog: !holdingIntentCatalog)   // [intents]
        _ = PhoneCallController.shared(for: account.id)   // [phone-calls] calls left unfinished are checked again
        if client.capabilities.contains(.groupRooms) {
            groupsHub.activated(self, account: account, client: client, bots: bots)   // [groups]
        } else {
            groupsHub.tearDown()
        }
        if client.capabilities.contains(.uiPreferencesSync) {
            syncHub.activated(account: account, client: client, bots: bots, sessions: sessions, preloaded: seed?.sync)   // [sync]
        } else {
            syncHub.tearDown()
        }
        offlineHub.activated(account, label: signIn.store.stored(account)?.label)   // [offline]
        gatewayPool.clearAuthPark(accountId: account.id)
        reconcileGatewayPool()                                                      // [all-gateways]
    }

    /// Settings stream (1x-settings §4.4): a gateway switch or Add Gateway… — the old gateway's stores and client go, the
    /// new one's lists paint from their disk caches at once.
    func activateSwitched(_ account: GatewayAccount) {
        shareLeaving()                                // [share] the old gateway's roster goes at once
        tearDown(shutdownClient: true)
        activate(account)
    }

    /// [all-gateways] Fast cross-gateway focus: demotes the outgoing primary's live client + bot store into
    /// `gatewayPool` (keeping its socket open) and promotes `transfer` (if warm) into the primary slot.
    func activatePromoted(_ account: GatewayAccount, transfer: GatewayRuntimeTransfer?) {
        shareLeaving()
        var outgoing: GatewayRuntimeTransfer?
        if let prevAccount = self.account, prevAccount.id != account.id,
           let prevClient = self.client, !prevClient.isShutDown,
           let prevBots = self.botStore {
            outgoing = GatewayRuntimeTransfer(account: prevAccount, client: prevClient, botStore: prevBots, liveStatus: self.liveStatus)
        }
        tearDown(shutdownClient: false, keepingPool: outgoing != nil)
        if let outgoing {
            gatewayPool.adoptDemotedPrimary(outgoing)
        }
        activate(account, promoted: transfer)
    }

    /// Stops the stores and the watches; the client too unless sign-out or pool demotion keeps it.
    private func tearDown(shutdownClient: Bool, keepingPool: Bool = false) {
        resumeRosterWaiters(teardown: true)
        botStore?.onSlimReady = nil
        groupsHub.tearDown()             // [groups] running rounds end here; nothing is interrupted on the gateway
        syncHub.tearDown()               // [sync]
        LiveActivityCenter.shared.accountLeft()       // [live] nothing of this account stays on the Lock Screen
        offlineHub.tornDown()                         // [offline] the reconnect notice and a waiting alert go with the account
        LogUploader.shared.setSender(nil)
        statesTask?.cancel(); statesTask = nil
        eventsTask?.cancel(); eventsTask = nil
        if let outsideChatsObserver {
            NotificationCenter.default.removeObserver(outsideChatsObserver)
            self.outsideChatsObserver = nil
        }
        botStore?.onChange = nil
        sessionStore?.onChange = nil
        if !keepingPool { botStore?.stop() }
        sessionStore?.stop()
        if !keepingPool {
            BotFaces.shared.use(nil)       // [photoheads] nothing of this account's pictures is drawn after it
            BotMoods.shared.primaryAccountId = nil
            BotMoods.shared.reset()        // [moods]
        } else if let leavingId = account?.id {
            BotMoods.shared.primaryAccountId = nil
            BotMoods.shared.reset(accountId: leavingId)
        }
        liveSteps.reset()              // [toolnow]
        stepsPush?.cancel(); stepsPush = nil
        botStore = nil
        sessionStore = nil
        warmer?.stop()
        warmer = nil
        activityStore?.shutdown()        // [activity]
        presence?.shutdown()             // [presence] its timers, its notice and every row line go with the account
        presence = nil
        browser?.shutdown()              // [browser] its sockets close; a viewer still open shows its last page
        browser = nil
        screen?.shutdown()               // [screen] an open Screen leaves by its rules (hand back, release)
        screen = nil
        activityStore = nil
        workingLedger?.stop()            // [working-ledger]
        workingLedger = nil
        if !keepingPool { liveStatus?.stop() }            // [live-status]
        liveStatus?.onChange = nil
        liveStatus = nil
        waitingRuntimes = [:]
        turnWorking = TurnWorking()
        needsInputSessions = []          // [sessions-m9]
        HistoryFlights.shared.removeAll()
        previewTabs?.shutdown()      // [preview-tab]
        previewTabs = nil
        serverRequests?.shutdown()   // [questions] drafts and kept sheets go too (rule 9)
        serverRequests = nil
        promptSheets?.removeAll()
        promptSheets = nil
        OnePasswordAllowModel.reset()
        LinkWalletModel.reset()
        // VOICE: a take in progress is dropped; playback stops; the memo stores belong to the next account.
        MemoController.shared.reset()
        MemoPlayer.shared.stop()
        TalkWiring.accountGone()                // [talk] no conversation, notice or speech outlives its account
        threadStore.reset()                     // [threads]
        MemoUploader.resetCaches()
        MemoAccountStores.shared.deactivate(purge: false)
        if shutdownClient { client?.shutdown() }
        // Verify round 3: chats sending their queue off screen stop (what is left waits in the account's stash).
        awayChats.forEach { $0.abandonAwayDrain() }
        awayChats = []
        lastBotExportKey = ""
        lastSessionIntentsKey = ""
        holdingIntentCatalog = false
        lastBotIdsKey = []
        client = nil
        account = nil
        focusedChat = nil
        screenSessionOwners = [:]        // [screen]
        runningChats = [:]
        unheardTurnsTask?.cancel(); unheardTurnsTask = nil
        runningSessions = []
        connection = .connecting
        notificationsReadySince = nil
        onLaunchListsChange = nil                     // [restore]
        discardPreparedLaunchChat()                   // [restore]
        resumePreferenceRead = false
    }

    /// `returned` (docs/spec/3x-offline.md §6.8): the app was away (the first activation, or one after the background).
    /// False for a moment inside the app (Notification Center, Control Center, a permission alert, Face ID): nobody was
    /// away, the socket and the timers ran, so no list is read again; what the person may have done in that moment
    /// (alerts cleared or acted on, a question answered from an alert) is still reconciled.
    /// [connect-fast] Coming forward from the background: the socket dials back now (the return's other refreshes
    /// wait for `appDidBecomeActive`). The offline notice drops "paused" first, as `offlineHub.becameActive` does.
    func appWillEnterForeground() {
        offlineHub.willEnterForeground()
        client?.appDidBecomeActive()
    }

    func appDidBecomeActive(returned: Bool = true) {
        if returned {
            offlineHub.becameActive()                 // [offline] before the socket's own return, so a paused reconnect stays quiet
            client?.appDidBecomeActive()
            botStore?.appDidBecomeActive()
            sessionStore?.appDidBecomeActive()
            warmer?.appActive = true
            activityStore?.setAppActive(true)        // [activity]
            settingsHub.appActive(true)               // settings stream
            ledgerAppActive = true                    // [working-ledger]
            liveStatus?.setWanted(true)               // [live-status]
            gatewayPool.setAppActive(true)            // [all-gateways]
            updateListVisibility()
        }
        focusedChat?.promptsCameOnScreen()   // [questions] answered elsewhere while away? (spec 1x §3.5)
        if returned { groupsHub.appActive(true) }     // [groups] late replies are collected
        if returned { syncHub.appDidBecomeActive() }  // [ui-prefs-sync] pull Desktop / Webapp model prefs changes
        // [notifications] Back on screen the lists are the badge's truth again; saved answers go; a failed registration retries.
        NotificationHub.shared.becameActive()
        notificationsReadOnReturn()                   // [784] the chat on screen is read again: its alerts go
        refreshBadge()
        Task { @MainActor in await PushRegistrar.shared.flush() }
        viewingBeat.poke()                            // [viewing] in front again
        if PushRegistrar.shared.retry { PushRegistrar.shared.sync() }
        notificationsSettleOwedRemovals()             // [notifications] audit 14-1: another gateway's owed removal
        DeviceAccessCenter.shared.appActive()        // [device-access] what bots asked while the wake-up didn't come
        openSharedChatIfAny()                         // [share] the chat a share just went to
        IntentsRuntime.shared.kick()                  // [intents] a shortcut's request waits for the app to be on screen
    }

    func appDidEnterBackground() {
        releaseIntentCatalog()
        PluginUpdateReminder.shared.flushPending()
        // [diagnostics] §14: only claim a background task when performance logging is enabled and actually has bytes
        // waiting to upload — avoids holding the app awake for up to 20 s on every switch away when nothing is queued.
        if LogUploader.isEnabled && LogUploader.shared.pendingBytes > 0 {
            let upload = BackgroundTime.begin("Hermes HQ performance log")
            LogUploader.shared.kick("background", force: true) { Task { @MainActor in upload.end() } }
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { upload.end() }
        }
        client?.appDidEnterBackground()
        botStore?.appDidEnterBackground()
        sessionStore?.appDidEnterBackground()
        warmer?.appActive = false
        activityStore?.setAppActive(false)       // [activity]
        settingsHub.appActive(false)                  // settings stream
        ledgerAppActive = false                       // [working-ledger]
        viewingBeat.poke()                            // [viewing] no longer in front: taken back
        liveStatus?.setWanted(false)                  // [live-status]
        gatewayPool.setAppActive(false)               // [all-gateways]
        updateListVisibility()
        groupsHub.appActive(false)                    // [groups] the rooms reach the disk and the mirror
        syncHub.wentBackground()                      // [sync] a change made here reaches the gateway
        HistoryFlights.shared.removeAll()
        // Debounced transcript writes reach the disk before the app may be killed (a relaunch paints from them).
        // [diagnostics] §14: `BackgroundTime` always ends, by its owner or when iOS takes the time back.
        let task = BackgroundTime.begin("Hermes HQ cache flush")
        if let account { AttachmentCenter.existing(account.id)?.flush() }   // [attachments] drafts reach the disk
        QueueStash.shared.flush()                                          // verify round 3: queued messages too
        LostSends.shared.flush()                                           // [sessions-m9]
        DispatchQueue.global(qos: .utility).async {
            TranscriptCache.shared.flush()
            RosterDiskWriter.shared.flush()
            DispatchQueue.main.async { task.end() }
        }
    }

    // MARK: - Store and connection changes

    /// Coalesces cross-app broadcasts (SessionStrip, NotificationDirectory, ThreadStore, ProjectMuteCenter, App Intents)
    /// to once per run-loop turn so a Send or 250 ms step tick never runs the whole chain 2–3× synchronously.
    private func scheduleChromeBroadcast(projects: Bool = false, intents: Bool = false, threads: Bool = false) {
        if projects { chromeBroadcastNeedsProjects = true }
        if intents { chromeBroadcastNeedsIntents = true }
        if threads { chromeBroadcastNeedsThreads = true }
        guard !chromeBroadcastScheduled else { return }
        chromeBroadcastScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.chromeBroadcastScheduled = false
            let runProjects = self.chromeBroadcastNeedsProjects
            let runIntents = self.chromeBroadcastNeedsIntents
            let runThreads = self.chromeBroadcastNeedsThreads
            self.chromeBroadcastNeedsProjects = false
            self.chromeBroadcastNeedsIntents = false
            self.chromeBroadcastNeedsThreads = false
            NotificationCenter.default.post(name: SessionStrip.listChanged, object: nil)   // [session-strip]
            if runThreads { self.threadStore.sessionsChanged() }       // [threads]
            self.refreshNotificationDirectory()                        // [notifications]
            if runProjects, let sessions = self.sessionStore {
                ProjectMuteCenter.shared.update(sessions.projectMuteLevels)   // [project-mute]
            }
            if runIntents, !self.holdingIntentCatalog, let sessions = self.sessionStore {
                let key = (self.account?.id ?? "") + "|" + sessions.projectEntries().map(\.key).joined(separator: "\u{1e}")
                if key != self.lastSessionIntentsKey {
                    self.lastSessionIntentsKey = key
                    self.intentsListsChanged()               // [intents]
                }
            }
        }
    }

    private func botsChanged() {
        resumeRosterWaiters()
        let currentBots = bots
        sessionStore?.profileDisplayNames = Self.displayNames(currentBots)
        sessionStore?.projectBots = Self.projectBots(currentBots)
        warmer?.rosterChanged(currentBots)
        refreshOpenChatIdentities()
        presence?.botsChanged()                       // [presence] a bot came, went or was renamed: its browser line follows
        groupsHub.rosterChanged()                     // [groups] membership and the mirror ride on the roster
        voiceSurfacesChanged()                        // [voice-surfaces] Talk to Bot's bots and the Apple Watch's follow
        syncHub.rosterChanged()                       // [sync] another device's pins, orders and settings ride on it too
        onBotsChange?()
        onLaunchListsChange?()                        // [restore]
        onLaunchReadinessChange?()                    // [restore]
        scheduleChromeBroadcast()
        // [battery] Deduplicate expensive Share/Intents/Sweep side effects when only bot status/loadState changed.
        let exportKey = (account?.id ?? "") + "|" + currentBots.map {
            "\($0.id)\u{1f}\($0.name)\u{1f}\($0.head ?? "")\u{1f}\($0.hidden ? 1 : 0)\u{1f}\($0.canonicalSessionId ?? "")"
        }.joined(separator: "\u{1e}")
        if exportKey != lastBotExportKey {
            lastBotExportKey = exportKey
            shareRosterChanged()                      // [share]
            if !holdingIntentCatalog { intentsListsChanged() }   // [intents]
        }
        let idsKey = currentBots.map(\.id)
        if idsKey != lastBotIdsKey {
            lastBotIdsKey = idsKey
            ServerIssueSweep.shared.rosterChanged()
            ComposioReconciler.shared.rosterChanged()
        }
        offlineHub.rosterChanged()                    // [offline] §3.2 the launch screen leaves once a list has content; §6.10 warm-ups
        #if !targetEnvironment(macCatalyst)
        LiveActivityCenter.shared.botsChanged(currentBots)   // [live] a turn that ended ends its Lock Screen progress
        liveSideChatsChanged()                        // [live-chats] a side chat's bot name follows a rename
        #endif
    }

    /// Chat screens made here, with their header head (weak: a screen that went away drops out).
    private var openChatScreens: [(screen: WeakBox<ChatViewController>, head: WeakBox<HeadView>)] = []

    /// Verify round 2 (1x-settings §7.5): every place that draws a bot redraws when it is edited — an open chat's
    /// header (name and head), its subtitle, and its field's "Message <name>" included, not only after a reopen.
    private func refreshOpenChatIdentities() {
        openChatScreens.removeAll { $0.screen.value == nil }
        guard let botStore else { return }
        for entry in openChatScreens {
            guard let screen = entry.screen.value, let live = screen.session as? LiveChatSession,
                  let bot = botStore.bot(named: live.profile) else { continue }
            var changed = false
            if live.menus.isBotChat, live.title != bot.name { live.title = bot.name; changed = true }
            if live.botName != bot.name { live.botName = bot.name; changed = true }
            if live.head != bot.head {
                live.head = bot.head
                entry.head.value?.configure(raw: bot.head, profile: bot.id, follows: true)
                changed = true
            }
            if changed { screen.botIdentityChanged() }
        }
    }

    private func updatePRTitle(_ screen: ChatViewController) {
        guard let live = screen.session as? LiveChatSession, let id = live.storedSessionId,
              let store = sessionStore, store.isCodingSession(profile: live.profile, id: id, fallbackCwd: live.menus.cwd) else {
            screen.sessionPR = nil
            return
        }
        let status = store.pullRequest(profile: live.profile, id: id)
        screen.sessionPR = status?.drawsMark == true ? status : nil
    }

    /// [new-chat-project] Resolves the open chat's project (name and look) for the header subtitle.
    private func updateProjectBadge(_ screen: ChatViewController) {
        guard let live = screen.session as? LiveChatSession,
              !live.menus.isBotChat, !live.menus.isThread,
              let store = sessionStore else {
            screen.sessionProject = nil
            return
        }
        let cwd = live.menus.cwd ?? live.storedSessionId.flatMap {
            store.listedRow(id: $0, profile: live.profile)?.cwd
                ?? store.archivedRow(id: $0, profile: live.profile)?.cwd
        }
        let key = store.projectKeyFor(cwd: cwd, profile: live.profile)
        guard key != SessionProjects.homeKey else {
            screen.sessionProject = nil
            return
        }
        let label = store.projectHolders(key: key).first?.project.label
            ?? store.projectEntries().first(where: { $0.key == key })?.label
            ?? (key as NSString).lastPathComponent
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            screen.sessionProject = nil
            return
        }
        let look = store.projectLook(key)
        screen.sessionProject = ChatProjectBadge(name: trimmed, emoji: look.emoji,
                                                 color: look.color.map { SessionsOrganizer.uiColor($0) })
    }

    private static func displayNames(_ bots: [Bot]) -> [String: String] {
        Dictionary(bots.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
    }

    /// [projects-all-bots] The bots whose projects the Sessions list reads: every shown bot on the gateway.
    private static func projectBots(_ bots: [Bot]) -> [String] { bots.filter { !$0.hidden }.map(\.id) }

    private func connectionChanged(_ state: ConnectionState) {
        guard state != connection else { return }
        AppLog.note("net", "connection \(state)")
        if state == .ready {
            // [perf] The log waits 15 s: the lists' refresh after a return goes first (the background kick sent the rest).
            liveStatus?.reconnected()
            LogUploader.shared.hold(until: Date().addingTimeInterval(15))
            DispatchQueue.main.asyncAfter(deadline: .now() + 16) { LogUploader.shared.kick("ready") }   // just after the hold
            if notificationsReadySince == nil { notificationsReadySince = Date() }   // [notifications]
            readResumePreference()                    // [restore]
            reattachUnheardTurns()
        }
        // [presence] The link is back: plugin sockets waiting out a back-off dial now (spec 3x-presence §11).
        if BrowserLinkRule.restored(from: connection, to: state) { browser?.linkRestored() }
        if state != .ready { connectionDropGeneration &+= 1 }
        connection = state
        groupsHub.connectionChanged(state)            // [groups]
        offlineHub.connectionChanged(state, failure: client?.lastFailure)   // [offline] §5.1, before the headers read it
        onConnectionChange?()
        onLaunchReadinessChange?()                    // [restore]
        settingsHub.notify()                          // settings stream: titles say "Offline · <gateway>"
        ServerIssueSweep.shared.connectionChanged()   // [battery] reactive sweep without 2 s polling timer
        ComposioReconciler.shared.connectionChanged() // [battery] reactive reconcile without 2 s polling timer
        if case .signedOut = state, let account {
            // The saved session was refused for good: back to sign-in with the address (and username) filled in. The
            // Keychain entry stays; a new sign-in replaces its session.
            let prefill = SignInService.Prefill(address: account.baseURL.absoluteString,
                                                username: account.kind == .password ? account.username : nil,
                                                engine: account.engine)
            // [offline] §5.2: with the app on screen the user is told first (drafts are kept) and chooses when.
            if offlineHub.holdSessionEnd(prefill) { return }
            tearDown(shutdownClient: true)
            onSessionEnded?(prefill)
        }
    }

    /// [offline] §5.2: "Sign in again" from the notice. What is typed and queued reaches the disk first, then the
    /// prefilled sign-in form shows as before.
    func endSession(_ prefill: SignInService.Prefill) {
        if let account { AttachmentCenter.existing(account.id)?.flush() }
        QueueStash.shared.flush()
        TranscriptCache.shared.flush()
        tearDown(shutdownClient: true)
        onSessionEnded?(prefill)
    }

    /// Turns that keep running after their chat left the screen: their "Working…" ends with the turn.
    private nonisolated enum DeltaPhase: Equatable {
        case thinking
        case replying(sawNonBlank: Bool)
    }

    /// Filters intermediate streaming deltas off `@MainActor`: forwards the first thinking delta and first blank/non-blank
    /// message delta per phase so BotMoods and LiveSteps see every phase edge without waking MainActor on every token.
    nonisolated static func makeGatewayEventFilter() -> @Sendable (GatewayEvent) -> Bool {
        let nonDeltaTypes: Set<String> = [
            LocalEvent.messageTooLarge, "notification.show", "notification.clear", "terminal.close",
            "tool.start", "tool.generating", "tool.complete",
            "message.start", "reasoning.available", "message.complete", "error", "session.interrupt",
            "sessions.changed", "session.info",
        ]
        let phases = Mutex<[String: DeltaPhase]>([:])
        return { event in
            let type = event.type
            if type == "gateway.ready" {
                phases.withLock { $0.removeAll() }
                return false
            }
            let sid = event.sessionId
            if type == "thinking.delta" || type == "reasoning.delta" {
                return phases.withLock { map in
                    if map.count > 256 { map.removeAll() }
                    if map[sid] == .thinking { return false }
                    map[sid] = .thinking
                    return true
                }
            }
            if type == "message.delta" {
                let nonBlank = !LiveChatText.isBlank(event.payload["text"])
                return phases.withLock { map in
                    if map.count > 256 { map.removeAll() }
                    if case .replying(let sawNonBlank) = map[sid] {
                        guard nonBlank && !sawNonBlank else { return false }
                    }
                    map[sid] = .replying(sawNonBlank: nonBlank)
                    return true
                }
            }
            guard nonDeltaTypes.contains(type) else { return false }
            if !sid.isEmpty {
                phases.withLock { _ = $0.removeValue(forKey: sid) }
            }
            return true
        }
    }

    private func gatewayEvent(_ event: GatewayEvent) {
        // [offline] §5.3: a message over 64 MB was skipped; said once per streak (the connection sends one event).
        if event.type == LocalEvent.messageTooLarge { offlineHub.messageTooLarge(); return }
        notificationsGatewayEvent(event)              // [settings] credits and background-process alerts
        presence?.handle(event)                       // [presence] screen tools: the row's line and the notice
        BotMoods.shared.handle(event, profile: presenceOwner(ofRuntime: event.sessionId))   // [moods] what its face acts out
        if liveSteps.handle(event, roster: DeliveryRoster.seats) { scheduleStepsPush() }       // [toolnow] the rows' step
        if event.type == "sessions.changed" {
            liveStatus?.sessionsChanged()
            workingLedger?.poke()
        }
        // Settings stream (1x-settings §3.7): a reply finished → the completion cue (web: every message.complete).
        if event.type == "message.complete" { CompletionCue.turnEnded(sessionKey: event.sessionId) }
        // [notifications] A turn of a chat this run opened ended: an alert (or the peek) unless it is the one on screen;
        // the one on screen may be the moment to ask for permission.
        if event.type == "message.complete" || event.type == "error" {
            noteTurnOutcome(event)                    // [botslist] a standing problem is the row's orange status (L185)
            if let chat = focusedChat, chat.runtimeSessionId == event.sessionId {
                askNotificationsOnce(after: event)
            } else if isBesideThread(event.sessionId) {
                // [threads] The bot chat is on screen beside its thread (the Mac's pane): no alert for what is in view.
            } else if let tracked = runningChats[event.sessionId],
                      // [threads] A thread's reply lands in the bot chat on screen: read there, no alert.
                      !threadStore.isDrawn(storedId: tracked.storedId, profile: tracked.profile, in: focusedChat) {
                notificationsTurnEnded(event, profile: tracked.profile, storedId: tracked.storedId)
            }
        }
        guard let tracked = runningChats[event.sessionId] else { return }
        if let chat = focusedChat, chat.runtimeSessionId == event.sessionId { return }   // the open chat reports itself
        if isBesideThread(event.sessionId) { return }                                    // [threads] so does the one beside its thread
        let ended: Bool
        switch event.type {
        case "message.complete", "error": ended = true
        case "session.info": ended = event.payload["running"]?.bool == false
        default: ended = false
        }
        guard ended else { return }
        let rawReply = event.type == "message.complete" ? event.payload["text"]?.string : nil
        // #612: tool-only or [SILENT] turns wrote nothing to the user; do not force an unread dot from empty text.
        let trimmedReply = rawReply?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let reply: String? = (trimmedReply.isEmpty || trimmedReply.caseInsensitiveCompare("[SILENT]") == .orderedSame) ? nil : rawReply
        offScreenTurnEnded(event.sessionId, tracked, reply: reply)
    }

    private func offScreenTurnEnded(_ runtime: String, _ tracked: (profile: String, storedId: String?), reply: String?) {
        runningChats[runtime] = nil
        if liveSteps.clear(runtime) { scheduleStepsPush() }   // [toolnow]
        if let id = tracked.storedId { workingLedger?.turnEnded(id); liveStatus?.turnEnded(id) }   // [working-ledger] a read in the air can't bring it back
        setWorking(profile: tracked.profile, storedId: tracked.storedId, false)
        // The reply landed while its chat was off screen: the row says so now (and gets its dot).
        // [botsaid] Only the reply's words are known here, not whether it was written to another bot: the row reads the chat.
        if let reply { botStore?.noteChatActivity(profile: tracked.profile, sessionId: tracked.storedId, preview: reply, at: Date(), unseen: true, said: false) }
        if let reply, let id = tracked.storedId { sessionStore?.noteLatest(profile: tracked.profile, sessionId: id, text: reply, role: "assistant") }
    }

    /// Turns running off screen that no chat on this socket hears: when a socket drops, the gateway parks each session's
    /// events until a client binds it again, and only a chat on screen (or sending its queue) binds its session. So a
    /// turn that ended after a reconnect sent its end nowhere, and its bot said "Working…" until the app was relaunched
    /// (Otto, 2026-10-20). When the link is back, each one is attached to the new socket again (`session.activate` adds
    /// this socket beside any other viewer, the desktop keeps its own), once the connection's replay of it is over: its
    /// end then arrives like any other, reply and dot included. A turn the gateway no longer runs ended in the gap.
    private var unheardTurns: [String: (profile: String, storedId: String?)] {
        let heard = Set(screenLiveChats.compactMap(\.runtimeSessionId))
        return runningChats.filter { !heard.contains($0.key) }
    }

    /// How long a reattach that got no answer waits before asking again (tests shorten it).
    static var unheardTurnsRetryDelay: Duration = .seconds(10)

    private func reattachUnheardTurns() {
        unheardTurnsTask?.cancel()
        unheardTurnsTask = nil
        guard let client, !unheardTurns.isEmpty else { return }
        unheardTurnsTask = Task { [weak self] in
            var ended = false
            // A new reattach or sign-out cancels the lot.
            await UnheardTurns.reattachAll(client: client, retryDelay: Self.unheardTurnsRetryDelay,
                                           unheard: { self?.unheardTurns.mapValues(\.profile) ?? [:] },
                                           linkUp: { self?.connection == .ready }) { runtime, outcome in
                guard let self else { return }
                switch outcome {
                case .running(let moved?):
                    // Re-bound under a new runtime id: its frames come by that one now.
                    if let entry = self.runningChats.removeValue(forKey: runtime) { self.runningChats[moved] = entry }
                case .ended:
                    guard let tracked = self.runningChats[runtime] else { return }
                    AppLog.note("chat", "an off-screen turn ended while the link was down; its Working… ends")
                    self.offScreenTurnEnded(runtime, tracked, reply: nil)
                    ended = true
                case .running(nil), .failed, .skipped: break
                }
            } roundOver: {
                // After each round, not once after the retries: a turn that ended now shows its last line now, and a
                // later cancel cannot drop the refresh.
                if ended { self?.refreshBots(); ended = false }   // the row's last line comes from the roster
            }
            guard let self, !Task.isCancelled else { return }
            self.unheardTurnsTask = nil
        }
    }

    /// [botslist] A turn in a bot's own chat ended: an error that is a standing problem (provider sign-in, quota, no
    /// provider, blocked) becomes its row's status; a reply clears it (docs/spec/3x-botslist.md §9). The bot is the
    /// chat's owner by runtime id (the chat on screen, or one whose turn runs off screen), never the event's own word.
    private func noteTurnOutcome(_ event: GatewayEvent) {
        let profile: String
        if let chat = focusedChat, chat.runtimeSessionId == event.sessionId { profile = chat.profile }
        else if let tracked = runningChats[event.sessionId] { profile = tracked.profile }
        else { return }
        let payload = event.payload
        if event.type == "error" || payload["status"]?.string == "error" || payload["error"].isTruthy {
            let message = payload["message"]?.nonEmptyString ?? payload["error"]?.nonEmptyString ?? payload["text"]?.string
            botStore?.noteTurnFailed(profile: profile, message: message, reason: payload["data"]?["reason"]?.string ?? payload["reason"]?.string)
        } else if payload["partial"]?.bool != true {
            botStore?.noteTurnSucceeded(profile: profile)
        }
    }

    // MARK: - [presence] What App/Presence/AppModel+Presence.swift reads (spec 3x-presence §3.1)

    /// The bot whose chat a gateway event belongs to, by runtime id: the chat bound this run, a chat whose turn runs off
    /// screen, or the one on screen. Never the event's own `profile`. nil when nobody owns it or the bot is not in the roster.
    func presenceOwner(ofRuntime runtimeId: String) -> String? {
        guard !runtimeId.isEmpty else { return nil }
        let profile = activityStore?.owner(ofRuntime: runtimeId)?.profile
            ?? runningChats[runtimeId]?.profile
            ?? (focusedChat?.runtimeSessionId == runtimeId ? focusedChat?.profile : nil)
        guard let profile, !profile.isEmpty, botStore?.bot(named: profile) != nil else { return nil }
        return profile
    }

    /// The bot of the chat on screen.
    var presenceVisibleChatProfile: String? { focusedChat?.profile }

    func presenceSet(_ center: PresenceCenter?) { presence = center }

    /// [questions] A chat waits for an answer, or stopped waiting (spec 1x §3.6): its Sessions row says so, and its bot's
    /// row when it is the bot's own chat. Kept by runtime id: a bot's wait ends when the chat that asked stops waiting,
    /// whatever id it went by when it began (a chat that got its stored id while waiting used to leave its bot
    /// "waiting" for good, or never mark its Sessions row).
    private func pushWaiting() {
        var details: [String: String] = [:]
        for wait in waitingRuntimes.values {
            guard let id = wait.storedId, let detail = wait.detail else { continue }
            details[SessionStore.writeKey(id: id, profile: wait.profile)] = detail
        }
        sessionStore?.setNeedsInput(needsInputSessions.union(liveStatus?.waiting ?? []), details: details)
    }

    private func needsInputChanged(_ runtime: String, _ profile: String, _ storedId: String?, _ kind: NeedsInput?, _ detail: String?) {
        if let kind { waitingRuntimes[runtime] = (profile, storedId, kind, detail) } else { waitingRuntimes[runtime] = nil }
        // [sessions-m9] Any chat that waits says so on its Sessions row and counts under Status › Needs Input.
        needsInputSessions = Set(waitingRuntimes.values.compactMap(\.storedId))
        pushWaiting()
        let mine = waitingRuntimes.values.filter { $0.profile == profile }
        BotMoods.shared.setAsking(profile, !mine.isEmpty)   // [moods] its face looks at you and hops
        guard let botStore, botStore.bot(named: profile) != nil else { return }
        // Its own Bot Chat: one of the ids the roster gives it, one not stored yet, or (a bot with no Bot Chat yet) any.
        let own = botStore.ownChatIds(profile) ?? [""]
        let kinds = mine.filter { own.count <= 1 || own.contains($0.storedId ?? "") }.map(\.kind)
        botStore.setNeedsInput(profile, kinds.contains(.approval) ? .approval : kinds.first)
    }

    private func setWorking(profile: String, storedId: String?, _ running: Bool) {
        turnWorking.set(profile: profile, storedId: storedId, running: running)
        if let storedId {
            if running { runningSessions.insert(storedId) } else { runningSessions.remove(storedId) }
        }
        // [moods] A turn began: its face thinks till its events say more; none runs: a step it was on ends.
        if running { BotMoods.shared.started(profile) } else if turnWorking.isIdle(profile) { BotMoods.shared.settle(profile) }
        refreshWorking(profile)
    }

    /// [toolnow] The steps go to the lists on the next quarter second (LiveSteps): each by its chat's bot and stored id.
    private func scheduleStepsPush() {
        guard stepsPush == nil else { return }
        stepsPush = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self, !Task.isCancelled else { return }
            self.stepsPush = nil
            self.pushSteps()
        }
    }

    private func pushSteps() {
        var byBot: [String: [String: String]] = [:]   // profile → stored id ("" not stored yet) → words
        var bySession: [String: String] = [:]
        // Background helpers / commands name themselves instead of bare "Working…" when no parent turn runs.
        let activeTurns = runningSessions
            .union(workingLedger?.storedIds ?? [])
            .union(liveStatus?.working ?? [])
        if let ledgerWork = workingLedger?.rosterWork {
            for (storedId, work) in ledgerWork where !activeTurns.contains(storedId) {
                guard let phrase = SubagentRules.liveWorkPhrase(runningHelpers: work.subagents, backgroundTasks: work.background) else { continue }
                bySession[storedId] = phrase
            }
        }
        if let entries = activityStore?.liveWorkSteps() {
            for entry in entries {
                let key = entry.storedId ?? ""
                let parentRunning = turnWorking.busy(entry.profile).contains(key)
                    || (entry.storedId.map { activeTurns.contains($0) } ?? false)
                guard !parentRunning else { continue }
                byBot[entry.profile, default: [:]][key] = entry.phrase
                if let id = entry.storedId { bySession[id] = entry.phrase }
            }
        }
        for (runtime, words) in liveSteps.byRuntime {
            let owner: (profile: String, storedId: String?)
            if let tracked = runningChats[runtime] { owner = tracked }
            else if let chat = screenLiveChats.first(where: { $0.runtimeSessionId == runtime }) { owner = (chat.profile, chat.storedSessionId) }
            else { continue }
            byBot[owner.profile, default: [:]][owner.storedId ?? ""] = words
            if let id = owner.storedId { bySession[id] = words }
        }
        botStore?.setSteps(byBot)
        sessionStore?.setSteps(bySession)
        #if !targetEnvironment(macCatalyst)
        liveSideChatsChanged()
        #endif
    }

    /// [live-chats] The bots' other chats running a turn go to the Lock Screen's rules too, each with its bot's name,
    /// its title and its link (LiveActivityCenter.sideChatsChanged).
    private func liveSideChatsChanged() {
        guard let botStore else { return }
        let names = Dictionary(bots.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let chats = botStore.busySideChats().compactMap { busy -> LiveBot? in
            guard let name = names[busy.profile] else { return nil }
            // The Sessions list's title, or (a chat made a moment ago isn't listed yet) the open chat's own.
            let listed = sessionStore?.row(for: busy.storedId)?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            let open = screenLiveChats.first { $0.storedSessionId == busy.storedId }?.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = listed?.isEmpty == false ? listed : open
            return LiveBot(id: LiveBot.sideId(profile: busy.profile, session: busy.storedId), name: name, isWorking: true,
                           link: LiveActivityCenter.sessionLink(busy.storedId), step: busy.step, session: busy.storedId,
                           profile: busy.profile, chat: title?.isEmpty == false ? title : nil)
        }
        LiveActivityCenter.shared.sideChatsChanged(chats)
    }

    /// [activity] A chat's live children came or went: its Sessions row says Working… meanwhile (§8.4), and so does
    /// the bot when that chat is its own Bot Chat (BotStore.setWorkingChats).
    private func refreshWorking(_ profile: String) {
        let busy = turnWorking.busy(profile).union(activityStore?.liveWorkStoredIds(profile: profile) ?? [])
        botStore?.setWorkingChats(profile, busy)
        pushRunning()
        pushSteps()
    }

    // MARK: - Chat hooks

    func wire(_ chat: LiveChatSession) {
        chat.statusGraceDelay = StatusGrace.standard   // [transcript] §6.4: waiting words show after a second
        #if DEBUG
        // [transcript] UI tests: `-HQNResumeTimeout 6` so two timed-out resumes do not take four minutes.
        let seconds = UserDefaults.standard.double(forKey: "HQNResumeTimeout")
        if seconds > 0 { chat.resumeTimeout = .milliseconds(Int(seconds * 1000)) }
        #endif
        chat.lostSends = LostSends.shared               // [sessions-m9] a send that may not have arrived names itself on its row
        chat.notesTypedSend = { [weak chat] typed in   // [phone-calls] item 13a: the agent learns it can propose a call
            guard let chat else { return nil }
            return PhoneChatNote.note(for: typed, ready: PhoneCallController.shared(for: chat.client.account.id).ready)
        }
        chat.onObservingChange = { [weak self, weak chat] observing in
            guard let self, let chat else { return }
            if observing { self.chatCameOnScreen(chat) } else { self.chatLeft(chat) }
        }
        chat.onCoveredChange = { [weak self, weak chat] covered in   // [784]
            guard let self, let chat, self.focusedChat === chat else { return }
            self.notificationsCovered(chat, covered: covered)
        }
        chat.onOpenSettled = { [weak self, weak chat] fresh in
            guard let self, let chat else { return }
            self.chatOpened(chat, fresh: fresh)
        }
        chat.onRunningChange = { [weak self, weak chat] running in
            guard let self, let chat else { return }
            if let rid = chat.runtimeSessionId {
                if running { self.runningChats[rid] = (chat.profile, chat.storedSessionId) } else { self.runningChats[rid] = nil }
            } else if !running, let stored = chat.storedSessionId {
                // Reclaimed mid-turn: the runtime id went before the turn said it ended, so the entry goes by its chat.
                for (key, value) in self.runningChats where value.profile == chat.profile && value.storedId == stored {
                    self.runningChats[key] = nil
                }
            }
            // [working-ledger] Its turn ended: the gateway's last word (read before the end) no longer counts.
            if !running, !chat.externalWorking, let id = chat.storedSessionId {
                self.workingLedger?.turnEnded(id)
                self.liveStatus?.turnEnded(id)            // [live-status]
            }
            if running { self.listStartedChat(chat) }       // [#440] before Working…, which names its row
            self.setWorking(profile: chat.profile, storedId: chat.storedSessionId, running || chat.externalWorking)
            if !running { self.turnSeenEnding(chat) }       // [read-sync]
            if !running, !chat.externalWorking, self.isChatInView(chat) { self.syncChatPreview(chat) }
            if !running, chat.startsNew, let id = chat.storedSessionId {   // [#440]
                self.sessionStore?.startedChatSettled(id: id, profile: chat.profile)
            }
        }
        // [external-turn] Another Hermes process's turn in the open chat: its bot and Sessions rows say Working… too.
        chat.onExternalWorkChange = { [weak self, weak chat] working in
            guard let self, let chat else { return }
            // [working-ledger] It ended (not just the screen leaving it, after which the gateway's word keeps the row on).
            if !working, !chat.reportsRunning, chat.observing, let id = chat.storedSessionId { self.workingLedger?.turnEnded(id) }
            self.setWorking(profile: chat.profile, storedId: chat.storedSessionId, working || chat.reportsRunning)
            if !working, !chat.reportsRunning, self.isChatInView(chat) { self.syncChatPreview(chat) }
        }
        // A turn sent before the chat's stored id came back: it counts under the id now, so its end clears Working…
        // (TurnWorking.resolved), and its off-screen end names the id too.
        chat.onStoredIdResolved = { [weak self, weak chat] id in
            guard let self, let chat else { return }
            // [read-sync] A chat started here is read on the gateway from the start, so every device's dot agrees.
            if chat.startsNew { self.sessionStore?.trackStartedChat(id: id, profile: chat.profile) }
            if chat.reportsRunning { self.listStartedChat(chat) }   // [#440] its first message went out before the id came
            guard chat.reportsRunning || chat.externalWorking else { return }
            if let rid = chat.runtimeSessionId, let tracked = self.runningChats[rid], tracked.storedId == nil {
                self.runningChats[rid] = (tracked.profile, id)
            }
            guard self.turnWorking.resolved(profile: chat.profile, storedId: id) else { return }
            AppLog.note("chat", "stored id came mid-turn (profile \(chat.profile)): its Working… moves to \(AppLog.tag(id))")
            self.runningSessions.insert(id)
            self.refreshWorking(chat.profile)
        }
        // A running turn's chat bound (or re-bound) its runtime id after it said so: its end, heard off screen, comes
        // by the new id. Without this a send before the resume answered, or a re-resume mid-turn, kept Working… on.
        chat.onRuntimeBound = { [weak self, weak chat] old, new in
            guard let self, let chat, chat.reportsRunning else { return }
            if let old, old != new { self.runningChats[old] = nil }
            self.runningChats[new] = (chat.profile, chat.storedSessionId)
        }
        chat.onRosterStale = { [weak self] in self?.refreshBots() }
        if let serverRequests { chat.attachPrompts(serverRequests) }   // [questions]
        // MENUS (spec 1x §4.5): a rename shows on the Sessions row at once (and rolls back with it).
        chat.menus.onTitleApplied = { [weak self, weak chat] title in
            guard let self, let id = chat?.storedSessionId else { return }
            self.sessionStore?.applyTitle(id: id, title: title)
        }
        chat.onDrainingAwayChange = { [weak self, weak chat] away in
            guard let self, let chat else { return }
            self.awayChats.removeAll { $0 === chat }
            if away { self.awayChats.append(chat) }
        }
        chat.onSeenAfterLeaving = { [weak self, weak chat] seen in
            guard let self, let chat, let id = chat.storedSessionId else { return }
            self.botStore?.noteSeenAfterLeaving(profile: chat.profile, sessionId: id, seenThrough: seen)
            self.syncChatPreview(chat)
            // [read-sync] The reply watched to its end, then Back before its stored row was read (a tester 2026-11-19:
            // "I open the chat and leave it. The unread indicator remains"): leaving wrote nothing, because what had
            // been read then ended before the reply, so the gateway's mark stayed at the open and the next list page
            // called the chat unread. The turn's end is read on the gateway too now, as the bot's own chat already was.
            if self.ledgerAppActive {
                self.sessionStore?.shareRead(id: id, profile: chat.profile, through: seen.timeIntervalSince1970)
            }
        }
        chat.onMessagesSynced = { [weak self, weak chat] in
            guard let self, let chat, self.isChatInView(chat) else { return }
            self.syncChatPreview(chat)
        }
    }

    /// [#440] A New Chat's first message went out: its row is on the lists at once (Sessions, and the chats under its bot
    /// on the Bots page and the Mac's sidebar), named by that message until the gateway names it. Before this it waited
    /// for the next list read: up to 150 s with the Bots page beside the chat, 45 s back on the phone's Bots page.
    private func listStartedChat(_ chat: LiveChatSession) {
        guard chat.startsNew, chat.listsWhenStarted, let id = chat.storedSessionId else { return }
        let first = chat.messages.first { $0.role == .user && !$0.plainText.isEmpty }?.plainText
        let named = ShortTitle.genericTitles.contains(ShortTitle.normalized(chat.title)) ? nil : chat.title
        sessionStore?.listStartedChat(id: id, profile: chat.profile, title: named, firstMessage: first, cwd: chat.menus.cwd)
    }

    /// [read-sync] A turn ended in the chat in front of the person, with the app in front: its reply is read, and the
    /// gateway's read watermark says so, so their other device doesn't show a dot for it. A bot's own chat goes
    /// through its bot (`BotStore.noteReadOnScreen`), any other through its Sessions row.
    /// Two seconds after the end, so the reply's own row (stored as the turn closes) is behind the watermark the
    /// gateway stamps with its clock; a new turn begun meanwhile waits for its own end.
    private func turnSeenEnding(_ chat: LiveChatSession) {
        guard ledgerAppActive, focusedChat === chat, chat.observing else { return }
        Task { [weak self, weak chat] in
            try? await Task.sleep(for: Self.turnSeenDelay)
            guard let self, let chat, self.ledgerAppActive, self.focusedChat === chat, chat.observing, !chat.isRunning,
                  let id = chat.storedSessionId else { return }
            self.botStore?.noteReadOnScreen(profile: chat.profile, sessionId: id)
            self.sessionStore?.shareRead(id: id, profile: chat.profile, through: Date().timeIntervalSince1970)
        }
    }

    static var turnSeenDelay: Duration = .seconds(2)

    private func chatCameOnScreen(_ chat: LiveChatSession) {
        // iPad / Mac: a chat can come on screen before the one it replaces says it left. The bot list stops counting
        // that one as watched now (until this one's open settles and claims it), or a roster read meanwhile quietly
        // acknowledged its new replies. Sync its preview before `focusedChat` moves so direct chat-to-chat switches
        // update the row immediately.
        if let previous = focusedChat, previous !== chat {
            syncChatPreview(previous)
            botStore?.setFocusedChat(profile: nil, sessionId: nil, seenThrough: previous.seenThrough)
            if let seen = previous.seenThrough, let id = previous.storedSessionId, ledgerAppActive {   // [read-sync]
                sessionStore?.shareRead(id: id, profile: previous.profile, through: seen.timeIntervalSince1970)
            }
        }
        focusedChat = chat
        notificationsFocus(runtime: chat.runtimeSessionId, stored: chat.storedSessionId ?? chat.resolvedStoredId)   // [notifications]
        updateListVisibility()
        if let id = chat.storedSessionId { sessionStore?.setFocusedSession(id, onScreen: true) }
        else { sessionStore?.setSessionOnScreen(nil) }
    }

    /// The open applied fresh history: the chat is focused for the roster (its activity is seen, not unread) and,
    /// for a bot's chat, the bot is read.
    private func chatOpened(_ chat: LiveChatSession, fresh: Bool) {
        intentsVisited(chat)                          // [intents]
        PhoneChatDelivery.chatReady(chat)             // [phone-calls] a call result waiting for this chat goes in
        botStore?.noteChatOpening(false)
        if chat.menus.isBotChat { botStore?.noteBotOpening(chat.profile, false) }   // [botslist]
        if let runtime = chat.runtimeSessionId { screenSessionOwners[runtime] = chat.profile }   // [screen]
        if focusedChat === chat { notificationsFocus(runtime: chat.runtimeSessionId, stored: chat.storedSessionId ?? chat.resolvedStoredId) }
        if focusedChat === chat { sessionStore?.setSessionOnScreen(chat.storedSessionId) }   // [read-sync] its id may be new
        guard fresh, focusedChat === chat, let id = chat.storedSessionId else { return }
        sessionStore?.setFocusedSession(id)
        if ledgerAppActive { sessionStore?.readOpened(id: id, profile: chat.profile) }   // [read-sync] every way in, not a row's tap alone
        botStore?.setFocusedChat(profile: chat.profile, sessionId: id)
        if let bot = botStore?.bot(named: chat.profile), bot.canonicalSessionId == nil || bot.canonicalSessionId == id {
            botStore?.markRead(bot)
        }
        syncChatPreview(chat)
        if preparedLaunchChat?.session === chat { onLaunchReadinessChange?() }
    }

    private func chatLeft(_ chat: LiveChatSession) {
        botStore?.noteChatOpening(false)
        if chat.menus.isBotChat { botStore?.noteBotOpening(chat.profile, false) }   // [botslist] leaving ends the wait
        botStore?.refreshDrafts()            // verify round 3: the row's "Draft:" line follows what was typed
        sessionStore?.refreshPending()       // [sessions-m9] and the Sessions row's
        syncChatPreview(chat)
        if focusedChat === chat || focusedChat == nil {
            let seen = chat.seenThrough
            botStore?.setFocusedChat(profile: nil, sessionId: nil, seenThrough: seen)
            focusedChat = nil
            // [read-sync] What the chat showed is read on the gateway too (a bot's own chat: `BotStore.noteLeft` above).
            sessionStore?.setSessionOnScreen(nil)
            if let seen, let id = chat.storedSessionId, ledgerAppActive {
                sessionStore?.shareRead(id: id, profile: chat.profile, through: seen.timeIntervalSince1970)
            }
            notificationsFocus(runtime: nil, stored: nil)   // [notifications]
        }
        // A turn still running is tracked under the id it runs by now, whatever id it started under.
        if chat.reportsRunning, let rid = chat.runtimeSessionId {
            for (key, value) in runningChats where key != rid && value.profile == chat.profile && value.storedId == chat.storedSessionId {
                runningChats[key] = nil
            }
            runningChats[rid] = (chat.profile, chat.storedSessionId)
        }
        updateListVisibility()
        // [threads] A thread shown beside its bot chat closed: the bot chat is the one in front again.
        if focusedChat == nil, let parent = threadPanel?.parent.value, parent !== chat, parent.observing {
            threadPanel = nil
            chatCameOnScreen(parent)
        }
    }

    /// True while `chat` is currently visible to the user (not draining its queue off screen).
    private func isChatInView(_ chat: LiveChatSession) -> Bool {
        chat.observing || focusedChat === chat || (chat.runtimeSessionId.map(isBesideThread) ?? false)
    }

    /// Keeps the Bots and Sessions list previews in sync with what `chat` actually shows (on open, turn end, tail
    /// refresh, chat switch and leave) instead of waiting for the next roster or sidebar poll.
    private func syncChatPreview(_ chat: LiveChatSession) {
        guard !chat.isRunning, let id = chat.storedSessionId else { return }
        guard let lastMessage = chat.messages.last(where: { ($0.role == .assistant || $0.role == .user) && !$0.plainText.isEmpty }) else { return }
        let at = chat.seenThrough ?? lastMessage.timestamp ?? Date()
        let isBotChat = chat.menus.isBotChat || (botStore?.ownChatIds(chat.profile)?.contains(id) == true)
        if isBotChat {
            // [botsaid] The Bots row shows the bot's newest words to you, as the chat draws them: not yours, a
            // run's report, another bot's, nor a reply it wrote to another bot (BotSaidShown.swift).
            let seats = DeliveryRoster.seats
            let own = seats.first { $0.profile == chat.profile }
                ?? DeliveryMessages.Seat(profile: chat.profile, name: chat.title, head: chat.head)
            let said = BotSaidRules.shown(Array(chat.messages.suffix(BotSaidRules.deepTail)), own: own, seats: seats)
            if said.text != nil || chat.seenThrough != nil {
                botStore?.noteChatActivity(profile: chat.profile, sessionId: id, preview: said.text, at: at, unseen: false,
                                           serverTime: chat.seenThrough != nil)
            }
        }
        if let last = Self.latestSessionPreview(in: chat.messages) {
            sessionStore?.noteLatest(profile: chat.profile, sessionId: id, text: last.text, role: last.role)
        }
    }

    /// The newest human message in `messages` for a Sessions row preview, matching `SessionLatestRules.latestMessage`.
    static func latestSessionPreview(in messages: [ChatMessage]) -> (text: String, role: String)? {
        for message in messages.reversed() where message.role == .assistant || message.role == .user {
            var raw = message.plainText
            if message.role == .user {
                if TimelineNotes.isTaskSnapshot(raw) || VoiceChatRecord.isRecord(raw) { continue }
                if let restated = TimelineNotes.restatedRequest(raw) { raw = restated.before }
                if raw.contains("(Task id "), let asked = TodoWords.askShown(raw) { raw = asked }
            }
            let text = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if text.isEmpty || (message.role == .assistant && Hydration.isSilentWords(text)) { continue }
            return (text.count > 200 ? String(text.prefix(200)) : text, message.role.rawValue)
        }
        return nil
    }

    // MARK: - Chat screen

    /// The chat screen for a model: in a bot's own chat, the bot's head left of the name in the title (dropped at the
    /// largest text sizes, spec 06 §10; a session's title has no face), ⋯ with Info and Share, and the title opening the
    /// same Info sheet (spec 06 §4.1).
    func makeChatScreen(_ model: any ChatSessionModel) -> UIViewController {
        AppLog.note("screen", "open chat (\(model.messages.count) messages)")
        let screen = ChatViewController(session: model)
        updatePRTitle(screen)
        updateProjectBadge(screen)
        screen.onWorkingDirectoryChanged = { [weak self, weak screen] in
            guard let self, let screen else { return }
            self.updatePRTitle(screen)
            self.updateProjectBadge(screen)
        }
        screen.promptSheets = promptSheets   // [questions]
        let head = HeadView(side: 34)
        head.configure(raw: model.head, profile: model.profile, follows: true)   // [moods] the face acts out its turn
        // [session-title-clean] Owner 2026-11-16: "on a session, it's just overkill … it needs to be clean." Only a
        // bot's own chat shows the bot's face in the bar; a session's title is its words (and the bot's name) alone.
        // [threads] A thread is still that bot's chat: its face stays beside the thread's own title.
        let thread = (model as? LiveChatSession)?.menus.isThread == true
        if (model as? ChatSessionActions)?.isBotChat == true || thread { screen.titleAccessoryView = head }
        // [threads] Bot chats and regular sessions draw their threads in place and route busy sends into threads.
        if let live = model as? LiveChatSession, live.supportsThreads { screen.threadsHost = BotChatThreads(model: self, chat: live) }
        screen.onSignInAgain = { [weak self] in self?.offlineHub.signInAgain() }   // UX study #121
        openChatScreens.removeAll { $0.screen.value == nil }
        openChatScreens.append((WeakBox(screen), WeakBox(head)))
        screen.makeInfoContent = { [weak self, weak model] in   // [mac-layout] the same rows, in the Mac's inspector
            guard let self, let model else { return nil }
            return ChatInfoSheet.makeContent(model: model, account: self.account,
                                             modelName: self.botStore?.profile(named: model.profile)?.model,
                                             store: self.sessionStore,
                                             profileName: { [weak self] id in
                                                 self?.botStore?.bot(named: id)?.name ?? SessionsViewController.readableProfileName(id)
                                             })
        }
        let info = { [weak self, weak screen, weak model] in
            guard let self, let screen, let model else { return }
            // [sessions-m9] Session Info: the stored row comes from the Sessions store; Profile reads as the bot's name.
            PanePopover.hangNext(on: screen.navigationItem.titleView, arrow: .up, from: screen, size: CGSize(width: dp(340), height: dp(680)), bar: false)   // [ipad-polish] under the title in two panes
            screen.present(ChatInfoSheet.make(model: model, account: self.account,
                                              modelName: self.botStore?.profile(named: model.profile)?.model,
                                              store: self.sessionStore,
                                              profileName: { [weak self] id in
                                                  self?.botStore?.bot(named: id)?.name ?? SessionsViewController.readableProfileName(id)
                                              }), animated: true)
        }
        // Settings stream (1x-settings §8): in a bot's own chat the header opens Bot Info (name, head, sections, pin), as
        // the web's bot title view does; ⋯ › Info keeps the chat's own info (session id, model). Other chats: Info.
        screen.onTitleTap = { [weak self, weak screen, weak model] in
            guard let self, let screen, let model else { return }
            if (model as? LiveChatSession)?.menus.isBotChat == true, self.botEditing != nil,
               let bot = self.botStore?.bot(named: model.profile) {
                BotInfoSheet.present(bot: bot, from: screen, services: self)
            } else {
                info()
            }
        }
        // MENUS (spec 1x §4): the ⋯ menu (Share, Info, Model ▸, Rename…), ☰, the dispatcher's hooks, hold menus.
        let menus = ChatMenus.install(on: screen, account: account, info: info)
        menus.host = self                           // MENUS: Pin, unread, Archive, Delete, Branch (AppModel+ChatMenus.swift)
        // [activity] DEBUG: ⋯ › Tool Calls (UI tests, screenshots); Settings › Chat › Tool Calls is the real way in.
        menus.slotItems[.more] = { [weak screen] in screen.map { Self.debugActivityItems($0) } ?? [] }
        if account?.isOpenClaw != true {
            installBrowser(on: screen, menus: menus)   // [browser] the shelf's browser card and ⋯ › Watch Browser
            installScreen(on: screen, menus: menus)
        }
        if let live = model as? LiveChatSession {
            // A refused send hands its words back (04 §2.4.1): into the field when it is empty, never lost. Its reason is
            // already on the error card in the transcript; only a send Stop withdrew (no card) says so in a notice.
            live.onDraftReturned = { [weak screen, weak live] text, reason in
                guard let screen else { return }
                // [transcript] §6.3: typing done meanwhile is never overwritten; the returned words go before it.
                // [cards] Nothing comes back for a card's answer (empty words, or its wire words after a Stop): the card
                // is live again, and the field is left as it is.
                let typed = screen.composer.text
                if !text.isEmpty, !CardWire.isAnswer(text) {
                    if typed.isEmpty { screen.composer.text = text }
                    else if typed != text, !typed.hasPrefix(text + "\n") { screen.composer.text = text + "\n" + typed }
                }
                // A refused send says why in the "Couldn’t Send" card; only a send Stop withdrew, or a card's refused
                // answer (no card), says so in a notice.
                if live?.sendFailure == nil { screen.showNotice(reason) }
            }
            live.onNotice = { [weak screen] text in screen?.showNotice(text) }
        }
        SessionStrip.offer(to: screen, model: model, app: self)   // [session-strip] the bot's other chats under the bar
        return screen
    }
}

extension AppModel {
    /// [activity] Until the Settings tab links Chat › Tool Calls, DEBUG builds open it from the chat's ⋯
    /// (docs/spec/1x-activity.md §13).
    static func debugActivityItems(_ screen: ChatViewController) -> [UIMenuElement] {
        #if DEBUG
        return [UIAction(title: "Tool Calls", image: UIImage(systemName: "wrench.and.screwdriver")) { [weak screen] _ in
            guard let screen else { return }
            let page = ToolCallSettings.makeScreen(inSheet: true)   // [mac] Stress test 2026-10-28 round 9: a sheet's rows
            let sheet = ChatSheet.wrap(page, title: "Tool Calls")
            #if targetEnvironment(macCatalyst)
            MacSheetFit.cap(sheet, at: 600)   // [mac-audit K] a medium sheet, not 920 pt of choices
            #endif
            screen.present(sheet, animated: true)
        }]
        #else
        return []
        #endif
    }
}

/// What a chat screen shows if it is asked for while no account is signed in (a tap racing a sign-out).
final class UnavailableChat: ChatSessionModel {
    let title: String
    let profile: String
    let head: JSONValue?
    let messages: [ChatMessage] = []
    let isRunning = false
    let hasOlder = false
    let isLoadingOlder = false
    let connection: ConnectionState = .signedOut(reason: "signed-out")
    let statusText: String? = nil
    var onChange: ((ChatChange) -> Void)?

    init(title: String, profile: String, head: JSONValue?) {
        self.title = title; self.profile = profile; self.head = head
    }

    func start() {}
    func stopObserving() {}
    func loadOlder() {}
    func send(_ text: String) {}
    func stop() {}
}

/// A weak reference in a collection.
struct WeakBox<T: AnyObject> {
    weak var value: T?
    init(_ value: T) { self.value = value }
}
