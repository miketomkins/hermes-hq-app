import UIKit
import SwiftUI

/// The chat screen. An inverted table (row 0 = newest, at the bottom) with exact precomputed heights, a glass composer
/// pinned to the keyboard layout guide, and a jump-to-latest button (docs/ARCHITECTURE.md "Feel rules", spec 06).
///
/// Before the push, install cached or inexpensive rows and stable estimates for cold heavy content.
/// The viewport queue corrects estimates around the reader; the utility fill handles hidden history.
final class ChatViewController: UIViewController, UITableViewDataSource, UITableViewDelegate,
    UITableViewDataSourcePrefetching, ChatCellDelegate {

    /// Root canvas view that reports window attachment synchronously so `keyboardLayoutGuide` constraints only engage
    /// while the chat is inside a live window (off-window `keyboardLayoutGuide.layoutFrame` is `.zero`, which pins the
    /// composer to the top of the screen during pre-appearance layout).
    private final class CanvasView: UIView {
        var onWindowChange: (() -> Void)?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            onWindowChange?()
        }
    }

    var sessionPR: SessionPRStatus? {
        didSet { if isViewLoaded, sessionPR != oldValue { updateSessionTitle() } }
    }
    /// [new-chat-project] The project this chat belongs to (nil outside a project). Shown in the header subtitle in
    /// place of the bot's name (which already appears in the composer's "Message <bot>").
    var sessionProject: ChatProjectBadge? {
        didSet {
            guard isViewLoaded, sessionProject != oldValue else { return }
            updateSessionTitle()
            refreshChatStarters()
            #if targetEnvironment(macCatalyst)
            (topAccessory as? SessionStripController)?.projectPaneChanged()
            #endif
        }
    }
    /// Called when this chat's working directory becomes known or changes, so the host can refresh project & PR chrome.
    var onWorkingDirectoryChanged: (() -> Void)?
    let session: any ChatSessionModel

    /// [start-page] The Mac's start page (owner 2026-12-09: "loads on a page where a user can just start a task"): a new
    /// chat not made on the gateway yet, its message box in the middle of the pane under the bot's face and name until
    /// the first message, then at the foot as in any chat. Set before the view loads.
    var startPage = false
    /// [start-page] The bots the face and name change the start page to (nil: no menu).
    var startBotMenu: (() -> UIMenu?)? { didSet { if isViewLoaded { placeholder.botMenu = startPage ? startBotMenu : nil } } }
    /// [start-page] The message box's own distance from the view's foot with the keys down (`restingBottomConstraints`).
    private var composerRest: NSLayoutConstraint?
    /// [start-page] The message box is in the middle of the pane (the chat is still empty).
    private(set) var startLifted = false
    #if targetEnvironment(macCatalyst)
    private var startCards: MacChatStarters?
    #endif
    /// [start-page] True until the start page has its first row: the pane still counts as a place to begin, not a chat.
    var isUntouchedStartPage: Bool { startPage && rows.isEmpty && session.messages.isEmpty }

    /// A view drawn left of the name in the title (the bot's head, added at integration). 34 pt.
    var titleAccessoryView: UIView? { didSet { titleView.accessory = titleHidesFace ? nil : titleAccessoryView; sizeTitle(); noteTitleHead() } }
    /// [tasks-first] The bar's title stands without the bot's face (a task's view: the title is the task's list).
    var titleHidesFace = false {
        didSet {
            guard titleHidesFace != oldValue else { return }
            titleView.accessory = titleHidesFace ? nil : titleAccessoryView
            sizeTitle()
        }
    }

    /// DEBUG: the header head's shape (a dot-matrix head's outline) and eyes as the title's accessibility value (UI tests
    /// check it follows an edit).
    private func noteTitleHead() {
        #if DEBUG
        if let view = titleAccessoryView as? HeadView {
            let head = view.head
            titleView.accessibilityValue = "\(head.theme == .matrix ? head.silhouette.rawValue : head.form.rawValue)/\(head.look.rawValue)"
        }
        #endif
    }
    /// Tapping the title (Bot Info, later).
    var onTitleTap: (() -> Void)? { didSet { titleView.onTap = onTitleTap } }
    /// [tasks-first] A menu the bar's title opens in place of its tap (a task's view: the list it is in, to move it).
    var titleMenu: UIMenu? { didSet { syncTitleMenu(); syncCrumb(); sizeTitle() } }
    /// UX study #121: the "Signed Out" status pill signs in again (OfflineHub.signInAgain).
    var onSignInAgain: (() -> Void)? { didSet { statusPill.onSignIn = onSignInAgain } }
    /// The ⋯ menu; the button shows only when a menu is set.
    var moreMenu: UIMenu? { didSet { updateMoreButton() } }
    /// MENUS (spec 1x): the ⋯ menu's provider, the commands and Models sheets, hold menus (App/Chat/Menus/ChatMenus.swift).
    var menus: ChatMenus?
    /// [updates] The open sheet of a group's line and that line (ChatViewController+Updates.swift): kept current as
    /// the chat moves on.
    weak var updatesSheet: UpdatesSheetViewController?
    var updatesLine: (id: String, messageId: String)?
    /// [updates] Find's current match is a reply folded into this line: the line's sheet opens at it.
    var updatesFound: (line: String, member: String)?
    /// [updates] An open sheet is brought up to date at most this often (a reply being written changes the chat's
    /// rows many times a second).
    var updatesRefreshQueued = false
    /// [mac-layout] The Chat Info rows for the Mac's inspector (set where the Info sheet is made).
    var makeInfoContent: (() -> UIViewController?)?
    /// [preview-tab] Toggles the collaborative In-App Browser beside/over this chat.
    var onToggleInAppBrowser: (() -> Void)? { didSet { updateMoreButton() } }
    /// [preview-tab] Whether this chat's collaborative In-App Browser is currently visible (for toolbar active tint).
    var isInAppBrowserOpen: (() -> Bool)?
    /// [preview-links] Installed only for chats that have a viewer. A link is opened exclusively by the user.
    var onOpenPreviewSuggestion: ((String) -> Void)? {
        didSet { if isViewLoaded { updatePreviewSuggestions() } }
    }
    private var previewBar: PreviewSuggestionBar?
    private let previewDismissals = PreviewSuggestionDismissals()
    private var previewScope: String?
    private var previewFolder: String?
    private var previewCandidates: [PreviewSuggestion] = []
    var onNewBrowserTab: (() -> Void)?
    var onWatchAgentBrowser: (() -> Void)?

    func refreshInAppBrowserButton() {
        #if targetEnvironment(macCatalyst)
        guard let item = navigationItem.rightBarButtonItems?.first(where: { $0.accessibilityIdentifier == "chat.in-app-browser" }) else { return }
        let open = isInAppBrowserOpen?() == true
        // [mac-polish-1209] Closed, it keeps the header glyphs' quiet ink (nil put back the bar's full white/black).
        item.tintColor = open ? ChatPalette.tint : Self.headerInk
        #endif
    }
    /// MENUS: Find in chat, made on first use (App/Chat/Find/ChatFindController.swift).
    private(set) var findController: ChatFindController?
    /// MENUS: the find bar's room under the status line (0 while it is closed).
    private var findInset: CGFloat = 0
    /// MENUS: a find match to bring into view once its row reaches the table.
    private var pendingFindRow: String?
    /// MENUS: Edit's send — the composer's next send goes here instead (true = handled).
    var sendOverride: ((String) -> Bool)?
    /// Swipe to Reply: the quoted lines that lead the next send (its banner sits over the composer); nil when not replying.
    var replyQuote: String?
    /// [keys-return] When a pop-up about to open put the keys down for it (`stowKeys`); its closing brings them back.
    var keysOwedAt: CFTimeInterval?

    let tableView = ChatTableView(frame: .zero, style: .plain)
    let composer = ComposerView()
    /// [mac] Interruptible spring animator and 120 Hz layer sync for smooth composer expand/collapse.
    private var composerExpandAnimator: UIViewPropertyAnimator?
    private var composerMaskLink: CADisplayLink?
    private var lastLayoutHeight: CGFloat = 0
    /// [attachments] The + menu, the tray and the chat's draft (docs/spec/1x-attachments.md §4, §6); nil when the
    /// session can't send attachments.
    private(set) var attachments: ChatAttachmentsController?
    /// [composer-drawers] The slash / @ drawer above the composer (docs/spec/3x-composer.md §9, §10); nil when this chat
    /// can't complete (not a live chat).
    private(set) var drawer: ComposerDrawerController?
    private let jumpButton = JumpButton()
    private lazy var jumpWidth = jumpButton.widthAnchor.constraint(equalToConstant: ChatMetrics.jumpSize)
    /// Horizontal offset of `jumpButton` from `columnGuide.centerXAnchor`: 0 when centred alone, or shifted right of
    /// a centred floating bubble (`placeJumpButton`).
    private lazy var jumpCenterX = jumpButton.centerXAnchor.constraint(equalTo: columnGuide.centerXAnchor)
    private var jumpBottom: NSLayoutConstraint?
    private lazy var statusPillTop = statusPill.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor,
                                                                     constant: ChatMetrics.statusPillTop)
    private lazy var jumpHeight = jumpButton.heightAnchor.constraint(equalToConstant: ChatMetrics.jumpSize)
    #if DEBUG
    private var jumpBegan: CFTimeInterval?
    #endif
    private let queueCard = ChatQueueCard()
    /// The queue card's gap above the composer (0 while it is empty) and its collapsed height.
    private var queueGap: NSLayoutConstraint!
    private var queueCollapsed: NSLayoutConstraint!
    /// [openclaw-look] Task progress (an OpenClaw gateway's chats only): docked between the queue card and the message
    /// box. `queueGap` ties the queue card to its top; `progressGap` ties it to the box (or, with a question up, the
    /// dock: `promptQueueGap`). `syncDockGaps` keeps the three constants.
    private let progressCard = ChatProgressCard()
    private var progressStore: ChatProgressStore?
    private var progressIsHeld = false
    var taskProgressStore: ChatProgressStore? {
        startProgressStoreIfNeeded()
        return progressStore
    }
    private var progressGap: NSLayoutConstraint!
    private var progressCollapsed: NSLayoutConstraint!
    /// [openclaw-look] The live approval, docked over the queue card on an OpenClaw gateway (App/Questions/ApprovalDockCard.swift).
    private let approvalCard = ApprovalDockCard()
    private var approvalGap: NSLayoutConstraint!
    private var approvalCollapsed: NSLayoutConstraint!
    // VOICE (spec 1x-voice): voice memos on this screen — the mic, recorder, draft chip, notice card and tips.
    private(set) lazy var voice = ChatVoiceHost(screen: self)
    /// VOICE: the memo notice card's gap above the queue card and its collapsed height.
    private var noticeGap: NSLayoutConstraint!
    private var noticeCollapsed: NSLayoutConstraint!
    // [transcript] The chat's problem card and the "Couldn’t Send" card (§6.2, §6.3), one column between the queue
    // card and the memo notice. DECISION: they sit directly on the composer's stack (under the memo notice and the
    // activity shelf, which are anchored above them), so the card about the field is the one nearest the field.
    private let earlierPill = ChatEarlierPill()   // §4.2: "Show earlier messages", its spinner, its failure
    private var wasLinkReady = false
    /// The model state and link the composer's model bubble last read (`updateChrome`).
    private var chipModelState: ChatModelState?
    private var chipLinkReady: Bool?
    private let composerNotices = UIStackView()
    /// [first-run] Whoever leads the first run's last beat in this chat (App/Onboarding/Arrival/ArrivalFirstWords.swift).
    var firstWords: ArrivalFirstWords?
    private let problemCard = ChatNoticeCard(identifier: "chat.problem")
    private let sendFailureCard = ChatNoticeCard(identifier: "chat.sendFailure")
    private let ownerWaitCard = ChatNoticeCard(identifier: "chat.ownerWait")   // [owner-wait]
    private var composerNoticesGap: NSLayoutConstraint!
    private var composerNoticesCollapsed: NSLayoutConstraint!
    private let titleView = ChatTitleView()
    /// [Mac AAA 2026-11-16] The window width the title was last measured at.
    private var titleWindowWidth: CGFloat = 0
    private let statusPill = ChatStatusPill()
    /// [activity] The shelf, tool-call styles, the fold, In Header and step sheets (App/Chat/Activity/).
    private var _activity: ChatActivityController?
    var activity: ChatActivityController {
        if let _activity { return _activity }
        let controller = ChatActivityController(chat: self)
        _activity = controller
        return controller
    }
    private let noticeToast = ChatNoticeToast()
    /// [mac] Stress test 2026-10-28 #79: the notice's top: under the status pill, or under the find bar while it shows.
    private var noticeToastTop: NSLayoutConstraint?
    /// What the transcript shows while it has no rows: a skeleton while the open runs (spec 06 §4.2), the reason and
    /// Retry when it failed (spec 03 §4.7), or the bot's intro for an empty chat.
    private let placeholder = ChatPlaceholderView()
    /// Whether the empty chat's inline Name Chat field is open (used by Escape handling in `KeyCommands`).
    var isNamingChat: Bool { !placeholder.isHidden && placeholder.isNamingChat }
    func cancelNamingChat() { placeholder.cancelNamingChat() }
    /// [tasks] A page's own content above the first message (`setLead`): the table's footer, at the top of an inverted
    /// table, holding the lead upright.
    private let leadBox = UIView()
    private let leadUpright = UIView()
    private(set) var lead: UIViewController?
    /// [tasks] What stands at the lead box's foot, right above the first message ("Chat with Hermes").
    private(set) var leadFoot: UIViewController?
    /// [tasks] The lead's own height (the page measures it); the box fills the room a short chat leaves.
    var leadHeight: CGFloat = 0 { didSet { if abs(leadHeight - oldValue) > 0.5 { layoutLead() } } }
    private var leadSizeWatch: NSKeyValueObservation?
    private var leadLayoutQueued = false
    /// [tasks] The page opens on the task (the lead's top) and holds it until you scroll, send, jump, find, or write
    /// in the lead; the chat's newest end is a jump or a send away.
    private var leadPinEnded = false
    /// [tasks] The page holds the task's top (the Talk tip waits: its coming moved the newest end, which brought the
    /// jump button, which sent the tip away, round and round under your finger, 2026-11-05). Nor while the task's chat
    /// is empty: the tip lay over where the chat starts.
    var holdsLeadTop: Bool { suppressesTalkTip || ArrivalFirstWords.leads(self) || (lead != nil && (!leadPinEnded || rows.isEmpty)) }   // [first-run] no tip over the first words
    /// [tasks] Opens at the newest end, not the task's top: a reply's alert brought you for the reply.
    func opensAtNewest() { leadPinEnded = true }
    /// [tasks] A page's own panel pinned under the bar, outside the transcript (`setTopAccessory`, Pinned Task step 3).
    private(set) var topAccessory: UIViewController?
    private var topAccessoryHeight: NSLayoutConstraint?
    /// Its top, right under the bar: the safe area's top less what the panel itself added to it.
    private var topAccessoryTop: NSLayoutConstraint?
    /// [tasks] You took up the conversation: dragged the transcript, wrote in the composer, sent, or opened Find. The
    /// page with a pinned panel rolls it up to its bar.
    var onEngage: ((ChatEngagement) -> Void)?
    enum ChatEngagement { case drag, send, find }
    /// [tasks] No Talk tip on this page (a task's: the tip lay over its chat's first lines under the pinned task).
    var suppressesTalkTip = false
    /// [tasks] The page's panel covers the whole transcript (a task's whole view, owner 2026-11-08: "I like A"): the
    /// chat's own floating pieces (status line, ↓, earlier pill) stay away until the transcript shows again.
    /// [tasks] What the bar's title says instead of the chat's name, with no second line under it: the task's view
    /// names the task's list there ([tasks-first]; its bot until 2026-11-12), the task's own title standing large right
    /// under it (owner 2026-11-08: the name had been said twice). nil: the chat's name.
    var titleOverride: String? {
        didSet {
            guard titleOverride != oldValue, isViewLoaded else { return }
            applyState()
        }
    }
    /// [goals set-up] The name the bar shows in place of the chat's own, with its bot still named under it: a goal's
    /// chat follows the goal's current name (a plan or Edit Goal renames it). `titleOverride` still comes first.
    var shownName: String? {
        didSet {
            guard shownName != oldValue, isViewLoaded else { return }
            applyState()
        }
    }
    private var shownTitle: String { titleOverride ?? shownName ?? session.title }

    var transcriptCovered = false {
        didSet {
            guard transcriptCovered != oldValue, isViewLoaded else { return }
            // Each pill keeps its own alpha (an empty status line is clear, not a blank capsule): hide, don't fade.
            statusPill.isHidden = transcriptCovered
            if transcriptCovered { earlierPill.set(.hidden) }
            updateJumpButton()
            activity.coverChanged()   // [tasks-first] the shelf stands on the cover's own message box
        }
    }
    /// OpenClaw-native workspace chrome items preserved across `ChatViewController` nav bar rebuilds.
    var openClawLeadingItem: UIBarButtonItem?
    var openClawTrailingItem: UIBarButtonItem?
    /// [tasks-first] The room the activity shelf takes over the box it stands on (0 with no chips): a task's or goal's
    /// view leaves that much at its foot so its last lines scroll clear of the chips.
    var onShelfRoom: ((CGFloat) -> Void)? { didSet { onShelfRoom?(activity.lastShelfRoom) } }   // chips already up count
    /// [tasks-first] A live approval, clarify, or vault prompt is waiting in this chat: a covering task brief rolls up
    /// so timed confirmations are never trapped out of sight.
    var onLivePromptWaiting: (() -> Void)?
    /// [tasks-first] The browser chip changed (e.g. `browser_ask_user` started or cleared).
    var onBrowserChipChanged: (() -> Void)? { didSet { onBrowserChipChanged?() } }
    /// [tasks-first] While `transcriptCovered`: the height of the cover's own message box at the composer's foot
    /// (`TaskMessageLine`), which the shelf stands on in place of the hidden composer; 0 when it shows none.
    var coverFootHeight: CGFloat = 0 {
        didSet {
            guard abs(coverFootHeight - oldValue) > 0.25, isViewLoaded else { return }
            activity.coverChanged()
        }
    }
    /// The bar (and the status line under it while one shows), as one element of the top scroll edge, from the push's
    /// first frame.
    private let topEdgeElement = UIView()
    /// The top edge element's bottom, measured from the status line's foot: further down while a status shows, so the
    /// soft edge covers the whole capsule (verify round 1: it ended mid-capsule and text ran sharp under "Waiting for
    /// your reply").
    private var topEdgeBottom: NSLayoutConstraint!
    /// [edge-fade-height] 24 in the iOS look on the iPhone (the fade there is the stand-in, at full strength until its
    /// last 26 pt); 30 under the system's edge (Desktop Look, Mac).
    @MainActor static var topEdgeBelowShownStatus: CGFloat { topEdgeBelowShownStatus(hardTop: Theme.isDesktop) }
    /// [openclaw-look] `hardTop`: the Desktop Look's hard band is drawn (not in the OpenClaw Look's chat, `ocLookChat`).
    @MainActor static func topEdgeBelowShownStatus(hardTop: Bool) -> CGFloat { DeviceWord.isMac || hardTop ? dp(30) : 24 }
    /// [edge-fade-height] Owner 2026-11-17: "Our fade … from the top of the screen goes down too far" (Grok's is
    /// shorter). With no status showing the element ran on past the empty status row and 10 pt more, 28 pt under the
    /// bar, and the blur frosted the first message well below the pills. It ends at the bar's foot now.
    /// The Desktop Look's hard band keeps its old foot, 10 pt under the (empty) status row.
    /// The Mac keeps it too (its chat bar draws its own band, `updateTopBand`).
    @MainActor static var topEdgeBelowStatus: CGFloat { topEdgeBelowStatus(hardTop: Theme.isDesktop) }
    @MainActor static func topEdgeBelowStatus(hardTop: Bool) -> CGFloat {
        // [refine 2026-12-08] The Mac's iOS look uses a frosted sheet ending cleanly at the bar's foot (no 10 pt
        // overhang below the bar).
        if hardTop { return 10 }
        let tail: CGFloat = DeviceWord.isMac ? 0 : topEdgeTail
        return -(ChatMetrics.statusLineHeight + ChatMetrics.statusPillTop) + tail
    }
    /// The chat is on an OpenClaw gateway.
    private var isOpenClawChat: Bool { (session as? LiveChatSession)?.client.account.isOpenClaw == true }
    /// [openclaw-look] Owner's Main chat mockup (chat.html, "Kept from HQ"): "The top of the chat fades softly under
    /// the bar. No hard band." In the OpenClaw Look the iPhone's chat top is the iOS look's soft edge (`edgeStandIn`
    /// kept, the system's edge off), not the Desktop Look's frosted band cut off on a hairline; its buttons stand on
    /// discs (`applyChatLook`). Every other chat in the Desktop Look keeps the hard band; the Mac is untouched.
    var ocLookChat: Bool { !DeviceWord.isMac && Theme.isDesktop && isOpenClawChat }
    /// [openclaw-look] How far under the bar's foot the OpenClaw chat's page-coloured top fades out: the soft fade the
    /// Main chat mockup asks for in place of the Desktop Look's hard band: chat.html's iPhone transcript mask,
    /// `.tr{-webkit-mask-image:linear-gradient(#0000 0,#000 46px)}`, a 46 pt run from clear to whole.
    static let ocTopEdgeTail: CGFloat = 46
    /// How far past the bar's foot the fade runs out (the system's ran ~30 pt).
    static let topEdgeTail: CGFloat = MacIdiom.pt(10)
    /// The chat has finished its first appearance (the stand-in's hand-over to the system's edge is due from then on).
    private var chatAppeared = false
    /// A push waiting for this chat's first rows (`push(_:on:limit:done:)`).
    private var readyWaiter: (() -> Void)?
    /// The skeleton is fading out as the first rows fade in.
    private var placeholderHiding = false
    /// The soft top edge during the push (UIKit draws its own only once the push is over).
    private let edgeStandIn = ChatEdgeStandIn()
    /// [Mac AAA rest 2026-11-17] Where the stand-in ends: the top edge element's foot (the iOS look's fade), or in the
    /// Desktop Look the bar's foot, where the system's hard edge it lies over is cut.
    private lazy var standInToElement = edgeStandIn.bottomAnchor.constraint(equalTo: topEdgeElement.bottomAnchor)
    private lazy var standInToBar = edgeStandIn.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor)
    /// A still (non-scrolling) scroll view holding the inverted table. The bar's scroll edge effect needs a
    /// scroll view whose top is the screen's top; the flipped table's own top is the screen's bottom.
    private let edgeHost = UIScrollView()
    /// [portal] The stage under the message box on the iPhone and iPad (`PortalDockBand`); hidden in every other state.
    private let portalDock = PortalDockBand()
    private var portalDockTop: NSLayoutConstraint?
    /// [portal] Extra visual-bottom inset anchoring short Portal chats to the top of the stage (`PortalTranscript.topAnchorSlack`).
    private var portalTopSlack: CGFloat = 0
    /// [status-bar-top] Takes the status bar's tap (the flipped table can't) and goes to the oldest message loaded.
    private let topCatcher = StatusBarTopCatcher()
    /// [status-bar-top] A tap's climb to the top: the old end's rows come into the table only as the reader nears them,
    /// so one stop at the top of the rows on show fell well short. It goes on until every message loaded when the bar
    /// was tapped is on show (an older page arriving meanwhile ends it there, as in Messages). Nil: no climb. `hops`
    /// counts its tenth-of-a-second steps.
    private var topClimb: (messages: Int, hops: Int)?
    /// [backdrop] Theme › Chat Background: the person's own picture behind everything, bars and message bar included.
    private let backdrop = BackdropView(place: .chats)
    // [refine 2026-12-08] Owner: "we have AI-slopped the UI on the mac app ... full width backgrounds behind bubbles
    // that pop up that shouldn't have any background at all much less take up the full width of the chat". Two Mac
    // layers lived here and are gone. `noticeBacking`: a page-colour band across the whole chat behind the status
    // capsule, the notice, the Earlier pill and the Find bar; each of those keeps only the backing in its own shape.
    // `barBlur`: a second frosted band under the Desktop Look's bar, which is frosted already (`applyChatLook`,
    // `ThemeChrome.solidBar(frosted:)`): that one band is the owner's 2026-11-15 "translucent bar across the top of
    // chats", cut off on a straight line at the bar's foot.

    // MARK: Rows

    /// Built rows and how many the table shows (see `ChatRowModel`).
    private(set) var model = ChatRowModel()
    /// The table's rows (newest first) and their layouts.
    private(set) var rows: [ChatRow] = [] { didSet { rowIndexesDirty = true } }
    private var rowIndexesDirty = true
    private var cachedApprovalIndex: Int?
    private var cachedWaitingAskIndex: Int?
    private static let approvalRowId = "\(PromptRows.tailMessageId)|approval"
    /// Cached immutable inline diffs for completed edit tools so `input()` doesn't re-parse history every delta.
    private var cachedEditDiffs: [String: String] = [:]
    private var layouts: [RowLayout] = []
    private(set) var expanded: Set<String> = []
    private var style: ChatStyle
    private var layoutWidth: CGFloat
    private let details: ChatSessionDetails?
    /// The cache scope ("<account>|<profile>|<stored id>").
    let scope: String
    /// This chat's tag in the detailed log: its stored id's, the same tag the chat engine's lines carry.
    var logTag: String { AppLog.tag(scope: scope) }

    private let layoutQueue = DispatchQueue(label: "hq.chat.layout", qos: .userInitiated)
    /// The background fill and chunk builds: one serial utility queue, so they never compete with the main thread
    /// and the render server for every core.
    private let fillQueue = DispatchQueue(label: "hq.chat.fill", qos: .utility)
    private let warmQueue = DispatchQueue(label: "hq.chat.warm", qos: .userInitiated)
    private var layoutInFlight = false
    private var fillInFlight = false
    private var fillToken = UncheckedSendable(DispatchWorkItem(block: {}))
    private var fillGeneration = 0 {
        didSet {
            fillToken.value.cancel()
            fillToken = UncheckedSendable(DispatchWorkItem(block: {}))
        }
    }
    private var fillDoneLogged = false
    /// Messages whose rows are built synchronously when the chat opens (the rest follow in the background).
    static let syncBuildMessages = 64
    static let chunkMessages = 120
    static let fillBatch = 64

    nonisolated static func openingMessageCount(_ messages: [ChatMessage], height: CGFloat) -> Int {
        let count = min(messages.count, min(64, max(24, Int(height / 24) + 4)))
        var cost = 0, included = 0
        for message in messages.suffix(count).reversed() {
            for part in message.parts {
                switch part {
                case .text(let text), .reasoning(let text): cost += text.utf8.count
                case .tool: cost += 240
                }
            }
            included += 1
            if cost > 48_000 { break }
        }
        return included
    }
    /// Above this many rows in the table, updates the reader can't see apply at most five times a second.
    static let heavyTableRows = 1_500

    // MARK: Pending changes (one apply per delivery)

    private var pendingReset = false
    /// A send installs its row immediately; an expensive bubble may start with an estimated height.
    private var syncApply = false
    private var pendingTouched: [String] = []
    /// [drafts] The draft answers the rows were last built with (ChatViewController+Drafts.swift).
    var draftAnswersShown: [String: DraftCards.Answer] = [:]
    /// [shopping] The shopping answers the rows were last built with (App/Shopping/ChatViewController+Shopping.swift).
    var shoppingAnswersShown = ShoppingCards.Answers()
    /// [travel] The travel answers the rows were last built with (App/Travel/ChatViewController+Travel.swift).
    var travelAnswersShown = TravelCards.Answers()
    /// [asks] The ask answers (keyed by rowId + delivery state) the rows were last built with (App/Asks/ChatViewController+Asks.swift).
    var askAnswersShown: [String: AskCards.RowAnswer] = [:]
    /// [alerts] The alert card replies (keyed by rowId + delivery state) the rows were last built with (App/Alerts/ChatViewController+Alerts.swift).
    var alertRepliesShown: [String: MessageAlertCards.RowReply] = [:]
    /// [proactive-deck] The deck started/hidden states the rows were last built with.
    var proactiveDecksShown = ProactiveDeckRowsInput()
    /// [questions] The later answers to skipped questions the rows were last built with (ChatViewController+Prompts).
    var clarifyLateShown: [String: ClarifyLate.Found] = [:]
    /// [perf] Incrementally maintained bitset of special card/tool/system features present in `session.messages`.
    /// Eliminates 15+ full-history O(N) scans per Send and 30 Hz streaming frame in chats that don't contain those cards.
    private struct MessageFeatures: OptionSet {
        let rawValue: UInt16
        static let drafts         = MessageFeatures(rawValue: 1 << 0)
        static let shopping       = MessageFeatures(rawValue: 1 << 1)
        static let travel         = MessageFeatures(rawValue: 1 << 2)
        static let asks           = MessageFeatures(rawValue: 1 << 3)
        static let alerts         = MessageFeatures(rawValue: 1 << 4)
        static let proactiveDecks = MessageFeatures(rawValue: 1 << 5)
        static let clarifyLate    = MessageFeatures(rawValue: 1 << 6)
        static let editTools      = MessageFeatures(rawValue: 1 << 7)
        static let systemMessages = MessageFeatures(rawValue: 1 << 8)
    }
    private var messageFeaturesValid = false
    private var presentFeatures: MessageFeatures = []
    private var featureMessageCount = 0
    private var featureLastMessageId: String?
    private var featureLastStreaming = false
    private var featureLastPartsCount = 0
    private var pendingCardRebuilds = false
    /// Cached output of the 5 display-time resolve passes (`DeliveryMessages`..`TurnErrors`) for the streaming prefix.
    private var resolvedCache: (count: Int, lastId: String?, rosterCount: Int, found: Bool, messages: [ChatMessage])?
    private var pendingNewest = false
    private var pendingActivityChange = false
    private var flushScheduled = false
    private var lastApplyTime: CFTimeInterval = 0
    private var throttledApply: Timer?
    private var trimTimer: Timer?
    private var revealing = false
    /// False while covered by another screen or switched away to another tab; defers streaming table layouts until return.
    private var viewOnScreen = true
    private var deferredApplyWhileHidden = false

    // MARK: Scrolling state

    /// Pinned to the newest end: growth and new rows keep the end in view.
    private var following = true {
        didSet {
            if following { holdingAnchor = false }
            if following != oldValue { updateBottomEdge() }
        }
    }
    /// The reply being read from its top (spec 06 §5.3): following stops when its top reaches the bar.
    private var anchorMessageId: String? {
        didSet {
            if anchorMessageId == nil { holdingAnchor = false }
        }
    }
    /// True only while `holdReplyTopIfNeeded` has actively pinned `anchorMessageId`'s top at the bar and the reader
    /// has neither scrolled away nor returned to the bottom.
    private var holdingAnchor = false
    /// True while `updateInsets` updates `contentInset` and `contentOffset` together, so a synchronous
    /// `scrollViewDidScroll` fired by `contentInset` cannot read a half-updated state as a user scroll.
    private var updatingInsets = false
    /// A send waits for its reply: the first non-user message after the user message sent at or after
    /// `awaitFromIndex` becomes the anchor (spec 06 §5.3), whatever the running state in between.
    private var awaitingReply = false
    private var awaitFromIndex = 0
    private var lastSendTime: CFTimeInterval = 0
    /// A row to hold in place through the next update (a tapped tool row that opens).
    private var holdRowId: String?
    #if targetEnvironment(macCatalyst)
    /// [tab-memory] Owner 2026-11-28 ("Yeah do it", to tabs that remember what you left in them): where each chat was
    /// read, for this run of the app. A chat left scrolled up keeps the row in the middle of the screen and how far
    /// the screen sat from it; opened again (its top tab, a sidebar row), it comes back to that row. Left at the
    /// newest end, nothing is kept and it opens there as always.
    private static var readingSpots: [String: (row: String, offset: CGFloat)] = [:]
    /// The spot this chat goes back to as soon as its row is built (a few seconds at most).
    private var pendingReadingSpot: (row: String, offset: CGFloat)?
    private var readingSpotUntil: CFTimeInterval = 0
    private var readingSpotRevealAsked = false
    private var readingSpotHeld = false   // reached once: held there while the rows below it finish measuring
    #endif
    private var unseen = 0
    private var glideLink: CADisplayLink?
    private var a11yToken: NSObjectProtocol?   // [a11y]
    /// [goals step 3] A goal's card came in (its offer read after the reply named it): the rows are built again.
    private var goalOffersWatch: NSObjectProtocol?
    /// [chat-mark-done] A task a close card names changed (done, kept, gone, read): the rows are built again.
    private var taskCloseWatch: NSObjectProtocol?
    /// [proactive-deck] The app came to the front again: the deck on screen reads its states once.
    private var deckFrontWatch: NSObjectProtocol?
    private var deckWasFrontmost = true
    /// [goals step 3] This chat is that goal's own chat (Change It puts the cursor here).
    var goalChatID: String?
    private var introWatch: NSObjectProtocol?   // [settings] Intro Splash
    private var composerStyleWatch: NSObjectProtocol?   // [compact-composer] Message Bar style
    private var glideStart: (clock: GlideClock, offset: CGFloat) = (GlideClock(), 0)
    private var lastMomentum: CFTimeInterval = 0
    private(set) var didAppear = false
    /// A chat just started (New Chat, Compose, Command-N): the keys come up with the push, ready for its first message.
    var focusesOnAppear = false
    /// [activity] On screen and not being pushed or popped: the shelf animates its changes (the newest row riding it,
    /// 1x-activity §7.3). During the push they land at once, before the chat is judged (verify round 2: the shelf's
    /// reads answered as the push ended and the transcript glided 150 pt up after it).
    var shelfMayAnimate: Bool { didAppear && transitionCoordinator == nil }
    private var firstContentLogged = false
    /// Observing the session (between `start()` and `stopObserving()`).
    private var attached = false
    /// [questions] The approval card, question dock and password sheets (App/Questions/ChatPromptsController.swift).
    var promptsUI: ChatPromptsController?
    /// [questions] The account's kept password sheets (AppModel.makeChatScreen); nil = this screen keeps its own.
    var promptSheets: PromptSheetStore?
    /// [groups] A room's chrome: reply chip, paused capsule, Stop in the composer, mentions, the hold menu (App/Groups/GroupRoomChrome.swift).
    private(set) var roomChrome: GroupRoomChrome?
    private var promptDock: UIView?
    /// [ipad-polish] When this screen last started a move between the panes (`landedInOtherPane`).
    private var paneMoveTime: CFTimeInterval = 0
    /// [ipad-polish] The pane this screen left tells it "you went away" only when that pane next lays out, which can be
    /// after the screen has already shown in the other pane and `movingBetweenPanes` is cleared. Taken as a real
    /// close, that late word stopped the chat listening: a reply streaming while an iPad's window crossed between
    /// two panes and one (a rotation on a small iPad, Split View, Stage Manager) froze where it was until the chat
    /// was opened again. A screen that is in a stack and in the window just after a move has not gone anywhere.
    private var landedInOtherPane: Bool {
        CACurrentMediaTime() - paneMoveTime < 2 && parent != nil && viewIfLoaded?.window != nil
    }
    /// [m9/ipad] Set while this screen moves between the list stack and the right pane (a window crossing 768 pt):
    /// it stays attached to its session; nothing about the chat ends. Cleared once it shows in the other pane.
    var movingBetweenPanes = false {
        didSet {
            guard movingBetweenPanes else { return }
            paneMoveTime = CACurrentMediaTime()
            // The appearance callbacks of the move arrive later; if none does (the stack is off screen), clear anyway.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self, self.movingBetweenPanes else { return }
                self.movingBetweenPanes = false
                // Dropped without a pop meanwhile (the tabs rebuilt for another gateway, sign-out): it ends here.
                if self.parent == nil { self.detach() } else if self.isViewLoaded { self.attach() }
            }
        }
    }
    /// [m9/ipad] The readable column (ReadableColumn): the pane's width up to 760 pt, centred.
    let columnGuide = UILayoutGuide()
    /// [m9/ipad] A question or approval is waiting in the dock (Escape never answers or dismisses it).
    var questionWaiting: Bool { promptDock != nil || minimizedQuestion != nil }
    private var promptQueueGap: NSLayoutConstraint?
    /// [questions] While a dock shows, the stack above it (queue card, memo notice, activity shelf) stops under the status
    /// line and the dock gives up the height (owner 2026-11-01: a long question pushed "Using its browser" up under
    /// "Waiting for your reply").
    private var promptStackTop: NSLayoutConstraint?
    private weak var promptChip: UIView?
    private var promptChipCenterX: NSLayoutConstraint?
    private var promptGapPending = false
    /// Message id for which the user already sent or dismissed the inline verification-code AutoFill bar.
    private var dismissedCodeMessageId: String?
    private struct VerificationKey: Equatable {
        let id: String
        let revision: Int
        let streaming: Bool
    }
    private var verificationKey: VerificationKey?
    private var verifiedPromptId: String?
    private var verificationCheck: Task<Void, Never>?
    private var verificationGeneration = 0

    // MARK: Init

    init(session: any ChatSessionModel) {
        self.session = session
        details = session as? ChatSessionDetails
        scope = details?.layoutScope ?? "\(session.profile)|\(session.title)"
        let category = UIApplication.shared.preferredContentSizeCategory
        style = ChatStyleCache.shared.style(for: category)
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        // [m9/ipad] In a pane or a resized window the first screen is laid out for the pane, not the device's screen.
        let screen = Self.openingSize ?? scene?.screen.bounds.size ?? CGSize(width: dp(402), height: dp(874))
        layoutWidth = ReadableColumn.fit(pane: screen.width).width   // [m9/ipad] at most the readable column
        TextLayout.screenHeight = screen.height
        super.init(nibName: nil, bundle: nil)
        ChatCaches.installObservers()
        hidesBottomBarWhenPushed = true
        navigationItem.largeTitleDisplayMode = .never
        ChatPerf.mark("chat.init.start")
        model.rebuildAll(input(), syncMessages: Self.openingMessageCount(session.messages, height: screen.height), oldestShown: nil)
        ChatPerf.mark("chat.init.rowsBuilt \(model.allRows.count) of \(session.messages.count) messages")
        layoutInitialScreen(height: screen.height)
        ChatPerf.mark("chat.init.end rows=\(rows.count)/\(model.allRows.count)")
        AppLog.trace("chatui", "open \(logTag): \(rows.count) rows shown first")
        #if DEBUG
        rowsAtInit = rows.count
        #endif
    }

    #if DEBUG
    /// UI tests read how soon the chat showed content: `first-content-ms=<ms from init to the first cell>;rows-at-init=<n>`
    /// on the table's accessibility value (rows at init > 0: painted from the cache before the push).
    private let createdAt = CACurrentMediaTime()
    private var rowsAtInit = 0
    private var firstCellNoted = false

    private func noteFirstCell() {
        guard !firstCellNoted else { return }
        firstCellNoted = true
        let ms = (CACurrentMediaTime() - createdAt) * 1000
        tableView.accessibilityValue = String(format: "first-content-ms=%.0f;rows-at-init=%d", ms, rowsAtInit)
    }
    #endif

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    isolated deinit {
        if let deliveryObserver { DeliveryRoster.stopObserving(deliveryObserver) }   // [groups]
        if let themeWatch { NotificationCenter.default.removeObserver(themeWatch) }   // [desktoplook]
        if let backdropWatch { NotificationCenter.default.removeObserver(backdropWatch) }   // [backdrop]
        if let muteWatch { BotMuteCenter.shared.stopObserving(muteWatch) }   // UX study #248
        if let a11yToken { NotificationCenter.default.removeObserver(a11yToken) }   // [a11y]
        if let goalOffersWatch { NotificationCenter.default.removeObserver(goalOffersWatch) }   // [goals step 3]
        if let taskCloseWatch { NotificationCenter.default.removeObserver(taskCloseWatch) }   // [chat-mark-done]
        if let deckFrontWatch { NotificationCenter.default.removeObserver(deckFrontWatch) }   // [proactive-deck]
        if let introWatch { NotificationCenter.default.removeObserver(introWatch) }   // [settings]
        if let composerStyleWatch { NotificationCenter.default.removeObserver(composerStyleWatch) }   // [compact-composer]
        filesWatch.forEach { NotificationCenter.default.removeObserver($0) }   // [settings]
        if attached {
            session.onChange = nil
            (session as? ChatQueueing)?.endQueuedEdit()   // [composer] a held queued row goes on with the queue
            session.stopObserving()
        }
        throttledApply?.invalidate()
        trimTimer?.invalidate()
        reconnectWordsTimer?.invalidate()   // [connect-fast]
        composerMaskLink?.invalidate()
        composerExpandAnimator?.stopAnimation(true)
        promptsUI?.uninstall()   // [questions] its timers stop; a sheet it shows is tucked, kept by the account
        _activity?.uninstall()   // [activity] drops its notification observer, clock subscription, and poll tasks
    }

    #if !targetEnvironment(macCatalyst)
    private static var keyboardGuideWarmed = false
    #endif

    /// Pays UIKit's first-use keyboard layout guide initialization cost (~100 ms) once per process in an invisible
    /// probe view of `window`, so the first `ChatViewController` to enter the window immediately gets a settled guide.
    static func warmKeyboardGuide(in window: UIWindow) {
        #if !targetEnvironment(macCatalyst)
        guard !keyboardGuideWarmed else { return }
        keyboardGuideWarmed = true
        let started = CACurrentMediaTime()
        let probe = UIView(frame: window.bounds)
        probe.isHidden = true
        probe.isUserInteractionEnabled = false
        window.addSubview(probe)
        let pin = UIView()
        pin.translatesAutoresizingMaskIntoConstraints = false
        probe.addSubview(pin)
        NSLayoutConstraint.activate([
            pin.bottomAnchor.constraint(equalTo: probe.keyboardLayoutGuide.topAnchor),
            pin.leadingAnchor.constraint(equalTo: probe.leadingAnchor),
            pin.widthAnchor.constraint(equalToConstant: 1),
            pin.heightAnchor.constraint(equalToConstant: 1),
        ])
        probe.layoutIfNeeded()
        DispatchQueue.main.async { probe.removeFromSuperview() }
        #if DEBUG
        print(String(format: "[ChatPerf] warmKeyboardGuide %.1f ms", (CACurrentMediaTime() - started) * 1000))
        #endif
        #endif
    }

    /// Pays the first-use costs (fonts, TextKit, the markdown parser, a text view, glass) ahead of the first chat
    /// open. Call once after launch, when the first screen is up. The text work runs in the background; the
    /// main-thread part (mostly the first keyboard layout guide, ~100 ms) waits until the app is idle: its timer runs
    /// in the default run loop mode, which doesn't run while a finger scrolls.
    static func prewarm() {
        ChatCaches.installObservers()
        let category = UIApplication.shared.preferredContentSizeCategory
        DispatchQueue.global(qos: .utility).async {
            let style = ChatStyleCache.shared.style(for: category)
            let sample = "**Hi** _there_ `code` https://example.com\n\n- one\n- two\n\n```swift\nlet x = 1\n```\n\n| a | b |\n|---|---|\n| 1 | 2 |"
            for theme in [MarkdownTheme.bot, .me] {
                for block in MarkdownRenderer.render(sample, style: style, theme: theme).blocks {
                    switch block {
                    case .text(let t), .quote(let t, _), .code(_, _, let t, _): _ = TextKitLayout(t, width: dp(300))
                    case .table(let t): t.header.forEach { _ = TextKitLayout($0, width: nil) }
                    case .mermaid: break
                    case .spacer, .media, .linkChip, .pageCard, .videoCard, .phoneProposal: break
                    }
                }
            }
            _ = ChatRunSummary.summarize([ToolCall(id: "w", name: "terminal", title: "terminal", argsText: #"{"command":"ls"}"#,
                                                   summary: nil, state: .done, durationSeconds: nil)], live: false)
            _ = ChatRowBuilder.clock(Date())
        }
        idle(after: 0.6) {
            #if !targetEnvironment(macCatalyst)
            if let window = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first {
                Self.warmKeyboardGuide(in: window)
            }
            #endif
            idle(after: 0.05) {
                let composer = ComposerView(frame: CGRect(x: 0, y: 0, width: dp(390), height: dp(40)))
                composer.text = "warm"
                composer.layoutIfNeeded()
                composer.text = ""
                let title = ChatTitleView()
                title.title = "Hermes"
                title.layoutIfNeeded()
                _ = JumpButton()
            }
        }
    }

    /// Runs `work` after `delay` once the main run loop is in its default mode (not while a finger scrolls).
    private static func idle(after delay: TimeInterval, _ work: @escaping @MainActor () -> Void) {
        let timer = Timer(timeInterval: delay, repeats: false) { _ in MainActor.assumeIsolated { work() } }
        RunLoop.main.add(timer, forMode: .default)
    }

    var botName: String { details?.botName ?? session.title }

    /// [groups] The transcript on screen has a delivery (a roster change re-resolves its sender), and the watch for one.
    private var showsDeliveries = false
    private var deliveryObserver: UUID?

    /// Background reports made readable, by note id (`input()` runs on every streamed flush).
    private var backgroundResultCache: [String: String] = [:]
    /// /btw answers already opened as they landed (once: one closed stays closed).
    private var openedAsides: Set<String> = []
    /// [threads] A bot's own chat draws its threads in place and offers the thread button (ChatViewController+Threads.swift).
    var threadsHost: ChatThreadsHost? { didSet { threadsHostChanged() } }
    /// [threads] Where each thread was last drawn, by its key.
    var threadsDrawn: [String: ThreadPlacement] = [:]
    var threadLayout: (rows: [String: [ThreadRowInput]], placements: [String: ThreadPlacement])?
    private struct StreamStructure: Equatable {
        var count: Int
        var id: String
        var row: Int?
        var timestamp: Date?
        var running: Bool
        var tools: [ToolCall]
        var active: [SubagentProgress]
        var retained: [SubagentProgress]
        var reports: [String: String]
        var hidden: Set<String>
        var hiddenRows: Set<Int>
        var threaded: Set<String>
    }
    private var structure: (key: StreamStructure, helpers: HelperStatusRows.Plan, voice: Set<Int>)?
    /// [threads] Reply in Thread: the message the next send starts a thread under (its banner sits over the field).
    var threadAnchorId: String?
    /// [threads] A thread starts at the newest end: the reader goes there and stays, as after a send.
    func followNewestEnd() {
        if !isAtBottom { scrollToBottom(animated: true) }
        following = true
    }

    /// Scans one message into `presentFeatures` (O(parts) per message).
    private static func scanFeatures(of m: ChatMessage, into features: inout MessageFeatures) {
        switch m.role {
        case .system:
            features.insert(.systemMessages)
            if m.pluginCard != nil { features.insert(.alerts) }
        case .assistant:
            for part in m.parts {
                guard case .tool(let call) = part else { continue }
                let name = call.name
                if name == DraftCards.tool { features.insert(.drafts) }
                if ShoppingCards.tools.contains(name) { features.insert(.shopping) }
                if TravelCards.tools.contains(name) { features.insert(.travel) }
                if name == AskCards.tool { features.insert(.asks) }
                if MessageAlertCards.tools.contains(name) { features.insert(.alerts) }
                if name == ProactiveDeckCards.tool { features.insert(.proactiveDecks) }
                if name == "clarify" { features.insert(.clarifyLate) }
                if call.state == .done && ChangedFiles.isEditTool(name) { features.insert(.editTools) }
            }
            if !m.isStreaming && !features.contains(.alerts) && !MessageAlertCards.alerts(in: m).isEmpty {
                features.insert(.alerts)
            }
        case .user:
            break
        }
    }

    private func ensureMessageFeatures(for messages: [ChatMessage]) {
        let last = messages.last
        if messageFeaturesValid,
           messages.count == featureMessageCount,
           last?.id == featureLastMessageId,
           (last?.isStreaming ?? false) == featureLastStreaming,
           (last?.parts.count ?? 0) == featureLastPartsCount {
            return
        }
        var next: MessageFeatures = []
        for m in messages { Self.scanFeatures(of: m, into: &next) }
        presentFeatures = next
        featureMessageCount = messages.count
        featureLastMessageId = last?.id
        featureLastStreaming = last?.isStreaming ?? false
        featureLastPartsCount = last?.parts.count ?? 0
        messageFeaturesValid = true
    }

    private func absorbTouchedFeatures(ids: [String]) {
        guard messageFeaturesValid else { return }
        let messages = session.messages
        for id in ids {
            if let m = messages.last(where: { $0.id == id }) {
                Self.scanFeatures(of: m, into: &presentFeatures)
            }
        }
        let last = messages.last
        featureMessageCount = messages.count
        featureLastMessageId = last?.id
        featureLastStreaming = last?.isStreaming ?? false
        featureLastPartsCount = last?.parts.count ?? 0
    }

    private func collectPendingCardRebuilds() -> [String] {
        ensureMessageFeatures(for: session.messages)
        var out: [String] = []
        if presentFeatures.contains(.drafts) { out += draftMessagesToRebuild() } else if !draftAnswersShown.isEmpty { draftAnswersShown = [:] }
        if presentFeatures.contains(.clarifyLate) { out += clarifyLateMessagesToRebuild() } else if !clarifyLateShown.isEmpty { clarifyLateShown = [:] }
        if presentFeatures.contains(.shopping) { out += shoppingMessagesToRebuild() } else if shoppingAnswersShown != ShoppingCards.Answers() { shoppingAnswersShown = ShoppingCards.Answers() }
        if presentFeatures.contains(.travel) { out += travelMessagesToRebuild() } else if travelAnswersShown != TravelCards.Answers() { travelAnswersShown = TravelCards.Answers() }
        if presentFeatures.contains(.asks) { out += askMessagesToRebuild() } else if !askAnswersShown.isEmpty { askAnswersShown = [:] }
        if presentFeatures.contains(.alerts) { out += alertMessagesToRebuild() } else if !alertRepliesShown.isEmpty { alertRepliesShown = [:] }
        if presentFeatures.contains(.proactiveDecks) { out += proactiveDeckMessagesToRebuild() } else if proactiveDecksShown != ProactiveDeckRowsInput() { proactiveDecksShown = ProactiveDeckRowsInput() }
        return out
    }

    private var retiredRestore = false
    private var chatUnavailable: Bool { retiredRestore || (session as? LiveChatSession)?.chatGone == true }
    private static let goneReason = "This chat is no longer on your gateway."

    /// Lock before starting the pop: queued actions may outlive the transition.
    func retireRestoredChat() {
        retiredRestore = true
        (session as? LiveChatSession)?.chatGone = true
        composer.viewOnlyReason = Self.goneReason
    }

    func input() -> ChatRowBuilder.Input {
        // [groups] A delivery from another bot draws as that bot's incoming bubble (docs/spec/3x-groups.md §7.12).
        var messages = session.messages
        ensureMessageFeatures(for: messages)
        #if DEBUG
        messages = HostileContent.lengthen(messages)   // [Mac glass 2026-11-17] -HQDebugHostile: long own messages
        #endif
        if !(session is ChatRoomSurface) {
            let roster = DeliveryRoster.seats
            if resolvedCache?.count == messages.count,
               resolvedCache?.rosterCount == roster.count,
               let last = messages.last,
               last.id == resolvedCache?.lastId,
               last.role == .assistant,
               last.isStreaming,
               last.error == nil,
               last.sender == nil {
                // [perf] Streaming update to the active assistant message: none of DeliveryMessages, BotDMs,
                // CronDeliveries, TimelineNotes or TurnErrors modify a live streaming assistant bubble or earlier rows.
                // Mutate the cache directly; a local copy forces a transcript-wide
                // copy-on-write on every delta even when no fill holds a snapshot.
                resolvedCache?.messages[messages.count - 1] = last
                if let cached = resolvedCache {
                    messages = cached.messages
                    showsDeliveries = cached.found
                }
            } else {
                let resolved = DeliveryMessages.resolve(messages, roster: roster)
                messages = resolved.messages
                showsDeliveries = resolved.found
                // [transcript] Cron deliveries speak as the job's bot, timeline notes read in words, one card per failed
                // turn (docs/spec/3x-transcript.md §2.1, §2.2, §2.20). Display-time only: positions are kept.
                let own = roster.first { $0.profile == session.profile }
                    ?? DeliveryMessages.Seat(profile: session.profile, name: botName, head: session.head)
                // [botdm] A message this bot sent another comes back as that bot's reply, not a background process note.
                let dms = BotDMs.resolve(messages, roster: roster)
                let cron = CronDeliveries.resolve(dms.messages, roster: roster, own: own)
                messages = TurnErrors.withoutDuplicateTurnErrors(TimelineNotes.resolve(cron.messages))
                showsDeliveries = showsDeliveries || cron.found || dms.found
                resolvedCache = (messages.count, messages.last?.id, roster.count, showsDeliveries, messages)
            }
        }
        // A /btw answer is what was asked for: its row opens as it lands (SideTasks.swift).
        if presentFeatures.contains(.systemMessages) {
            for m in messages where m.role == .system && SideTaskRow.opensByItself(m) && openedAsides.insert(m.id).inserted {
                expanded.insert("\(m.id)|bg")
            }
        }
        // [owner-wait] A send waiting for another Hermes run hasn't reached the model: no "Waiting for <model>" row.
        let ownerWaiting = (session as? ChatComposerNotices)?.ownerWaitKind != nil
        // [external-turn] Another Hermes process's turn draws as one of ours: the waiting capsule, live steps, no
        // action row under a reply that isn't finished (docs/spec/03-chat-history.md §4.8).
        let externalWorking = (session as? ChatExternalWork)?.externalWorking == true
        // [v0.23.6] Running Cron Inbox runs stay view-only while active, then unlock in place once finished.
        if chatUnavailable {
            composer.viewOnlyReason = Self.goneReason
        } else if let live = session as? LiveChatSession, live.sessionSource == CronInboxAPI.sessionSource {
            let stillActive = session.isRunning || externalWorking
            if live.openedAsRunningInbox && !stillActive && !messages.isEmpty {
                live.openedAsRunningInbox = false
            }
            composer.viewOnlyReason = CronInboxAPI.viewOnlyReason(source: live.sessionSource, isRunning: live.openedAsRunningInbox || stillActive)
        } else if composer.viewOnlyReason != nil {
            composer.viewOnlyReason = nil
        }
        var input = ChatRowBuilder.Input(messages: messages, isRunning: (session.isRunning || externalWorking) && !ownerWaiting,
                                         botName: botName, expanded: expanded,
                                         now: Date(), scope: scope, modelName: details?.modelName,
                                         prompts: promptsUI?.rowsInput)   // [questions]
        input.inlineFollowUps = (session as? LiveChatSession)?.inlineFollowUps ?? []
        input.media = (session as? ChatAttachmentSending)?.mediaSnapshot ?? .empty             // [attachments]
        input.openClaw = (session as? LiveChatSession)?.client.account.isOpenClaw == true      // [openclaw-chat] work line counts
        #if DEBUG
        if let demo = ChatDemo.pageContext { input.media.context = demo }   // -HQDemoPage: page cards read this Mac's disk
        input.media.attachments.merge(ChatDemo.photoAttachments) { mine, _ in mine }   // -HQDemoPhotos: your photos
        #endif
        input.ownFace = ChatSender(key: session.profile, name: input.speakerName, head: session.head,
                                   profile: session.profile, colorHex: nil)
        // [transcript] §6.6: the newest reply's turn duration (the action row sits under that reply only).
        if let marks = session as? ChatTurnMarks, let at = ActivityRows.latestReplyIndex(messages), messages[at].role == .assistant,
           let seconds = marks.turnSeconds(messages[at].id) {
            input.turnSeconds = [messages[at].id: seconds]
        }
        input.activity = activity.rowsInput()                                                  // [activity]
        input.bots = DeliveryRoster.seats                                                      // [botdm]
        if presentFeatures.contains(.drafts) {
            input.drafts = DraftEdits.shared.rowsInput(messages, queued: draftQueuedTexts, scope: scope)                  // [drafts]
        }
        if presentFeatures.contains(.shopping) {
            input.shopping = ShoppingCards.answers(messages, queued: shoppingQueuedTexts)                                 // [shopping]
        }
        if presentFeatures.contains(.travel) {
            input.travel = TravelCards.answers(messages, queued: travelQueuedTexts)                                       // [travel]
        }
        if presentFeatures.contains(.asks) {
            input.asks = AskAnswering.shared.rowsInput(messages, queued: askQueuedTexts, scope: scope)                    // [asks]
        }
        if presentFeatures.contains(.alerts) {
            input.alerts = AlertReplying.shared.rowsInput(messages, queued: alertQueuedTexts, scope: scope)               // [alerts]
        }
        if presentFeatures.contains(.proactiveDecks) {
            input.proactiveDecks = ProactiveDeckStore.shared.rowsInput(messages, queued: proactiveDeckQueuedTexts, scope: proactiveDeckScope)   // [proactive-deck]
        }
        if presentFeatures.contains(.clarifyLate) {
            input.clarifyLate = ClarifyLate.answers(messages, queued: clarifyLateQueuedTexts)                             // [questions]
        }
        input.externalWorking = externalWorking && !ownerWaiting                                // [external-turn]
        if presentFeatures.contains(.systemMessages), let source = session as? ChatBackgroundResultSource {
            for m in messages where m.role == .system {
                if let shown = backgroundResultCache[m.id] { input.backgroundResults[m.id] = shown; continue }
                guard let report = source.backgroundResult(m.id), !ChatText.trimmed(report).isEmpty else { continue }
                let shown = BackgroundResults.readable(report)
                backgroundResultCache[m.id] = shown
                input.backgroundResults[m.id] = shown
            }
        }
        if presentFeatures.contains(.systemMessages), let slashSource = session as? ChatSlashMetaSource {
            for m in messages where SlashOutputRow.isSlashRow(m) && slashSource.isExtensionSlash(m.id) {
                input.extensionSlashIds.insert(m.id)
            }
        }
        if let room = session as? ChatRoomSurface {                                            // [groups]
            input.room = RoomRowsInput(typing: room.typing, undelivered: room.undelivered, retrying: room.retrying)
        }
        // [transcript] An edit call's diff, for the files card and its inline preview (§12, n20 F10); not kept on the
        // message itself, so it's read fresh off the session each build (as the step sheet's own Changes panel does).
        if presentFeatures.contains(.editTools), let tools = session as? ChatToolDetails {
            for m in messages where m.role == .assistant {
                for part in m.parts {
                    guard case .tool(let call) = part, call.state == .done, ChangedFiles.isEditTool(call.name) else { continue }
                    if let cached = cachedEditDiffs[call.id] {
                        input.diffs[call.id] = cached
                    } else if let diff = tools.toolDetail(messageId: m.id, toolId: call.id)?.inlineDiff, !diff.isEmpty {
                        cachedEditDiffs[call.id] = diff
                        input.diffs[call.id] = diff
                    }
                }
            }
        }
        if let voiceTurns = session as? ChatVoiceTurns {                                        // [voice record]
            input.voiceFoldedIds = voiceTurns.voiceFoldedMessageIds
            input.voiceFoldedRowIds = voiceTurns.voiceFoldedRowIds
            input.answeringVoiceRecord = voiceTurns.isAnsweringVoiceRecord
        }
        addThreads(to: &input)   // [threads]
        if input.room == nil, let last = messages.last, last.role == .assistant, last.isStreaming,
           last.sender == nil, last.job == nil, last.error == nil, last.reactions.isEmpty {
            let threaded = Set(input.threads.compactMap { $0.value.isEmpty ? nil : $0.key })
            let tools = last.parts.compactMap { part -> ToolCall? in
                if case .tool(let tool) = part { return tool }
                return nil
            }
            let key = StreamStructure(count: messages.count, id: last.id, row: last.rowId, timestamp: last.timestamp,
                running: input.isRunning, tools: tools, active: input.activity.subagents, retained: input.activity.retainedSubagents,
                reports: input.backgroundResults, hidden: input.voiceFoldedIds, hiddenRows: input.voiceFoldedRowIds, threaded: threaded)
            if structure?.key != key {
                let voice = VoiceChatRecord.foldedIndices(in: messages, hiddenIds: key.hidden, hiddenRowIds: key.hiddenRows,
                                                          excludedIds: threaded)
                structure = (key, HelperStatusRows.Plan(input), voice)
            }
            input.streamingHelpers = structure?.helpers
            input.streamingVoiceFold = structure?.voice
        } else { structure = nil }
        return input
    }

    /// A cold first row is subject to the same hard limit as the rest of the viewport.
    /// Estimates live only in this controller, never in the shared layout cache.
    private func layoutInitialScreen(height: CGFloat, whole: Bool = false) {
        let all = model.allRows
        var made: [RowLayout] = []
        var total: CGFloat = 0
        var cost = 0
        let start = CACurrentMediaTime()
        let floor = whole ? model.shownCount : 0
        pendingLayouts = []
        while made.count < all.count {
            let overscan = pendingLayouts.isEmpty && (total < height * 1.5 || made.count < 12)
            if made.count >= floor && (made.count >= 64 || (total >= height && !overscan)) { break }
            let row = all[made.count]
            let layout: RowLayout
            if let hit = TextLayout.cached(row, width: layoutWidth, style: style) {
                layout = hit
            } else {
                let next = cost + Self.measureCost(row)
                if next <= Self.initialMeasureBudget && Self.lightweight(row) && CACurrentMediaTime() - start < 0.006 {
                    cost = next
                    layout = TextLayout.layout(row, width: layoutWidth, style: style, keep: true)
                } else {
                    pendingLayouts.insert(made.count)
                    layout = Self.estimate(row)
                }
            }
            made.append(layout)
            total += layout.height
        }
        if made.count < model.shownCount {
            model.hide(keeping: made.count)
            model.invalidateHiddenMeasurements()
        }
        model.reveal(made.count - model.shownCount)
        rows = Array(model.shown)
        model.markShownSnapshot()
        layouts = made
        warm(rows: Array(made.indices.prefix(64)))
    }

    static let initialMeasureBudget = 4_800

    private static func lightweight(_ row: ChatRow) -> Bool {
        guard measureCost(row) < 1_200 else { return false }
        switch row.kind {
        case .bubble(let b):
            return b.media.isEmpty && b.files.isEmpty && (!b.markdown ||
                (!b.text.contains("```") && !b.text.contains("~~~") && !b.text.contains("|")))
        case .day, .caption, .stoppedEarly, .waiting, .actions, .sendState: return true
        default: return false
        }
    }

    private static func estimate(_ row: ChatRow) -> RowLayout {
        let height: CGFloat = row.isBubble ? (measureCost(row) >= 1200 ? 180 : 72) : 48
        return RowLayout(height: row.gapAbove + height, content: .pending)
    }

    private var pendingLayouts = IndexSet()
    private var repairingLayouts = false

    /// Nearest outstanding indices, without walking the gap left by previous batches.
    nonisolated static func layoutBatch(_ pending: IndexSet, around center: Int, limit: Int) -> [Int] {
        var left = pending.integerLessThan(center)
        var right = pending.integerGreaterThanOrEqualTo(center)
        var batch: [Int] = []
        while batch.count < limit {
            if let i = left, center - i <= (right.map { $0 - center } ?? Int.max) {
                batch.append(i)
                left = pending.integerLessThan(i)
            } else if let i = right {
                batch.append(i)
                right = pending.integerGreaterThan(i)
            } else { break }
        }
        return batch
    }

    /// Old geometry remains readable during a resize. Sample the current reading position
    /// for every batch, not the position when the user started dragging the window.
    private func repairLayouts() {
        guard isViewLoaded, viewOnScreen, !repairingLayouts, !pendingLayouts.isEmpty else { return }
        let center = following ? 0 : (readingPlace()?.index ?? tableView.indexPathsForVisibleRows?.max()?.row ?? 0)
        let saving = PowerState.shared.isWarmOrSaving
        let indices = Self.layoutBatch(pendingLayouts, around: center, limit: saving ? 12 : 96)
        let width = layoutWidth, style = style, generation = fillGeneration
        let work = UncheckedSendable(indices.map { ($0, rows[$0]) })
        repairingLayouts = true
        layoutQueue.async { [weak self] in
            var ready: [(Int, RowLayout)] = []
            let start = CACurrentMediaTime()
            for (i, row) in work.value {
                ready.append((i, TextLayout.layout(row, width: width, style: style, keep: abs(i - center) < 16)))
                if CACurrentMediaTime() - start >= 0.008 { break }
            }
            let result = ready
            DispatchQueue.main.async {
                guard let self else { return }
                defer {
                    // Yield between batches, especially during an extended resize. A live delta
                    // can use the layout queue before another history batch is submitted.
                    if self.pendingLayouts.isEmpty { self.repairingLayouts = false }
                    else {
                        DispatchQueue.main.asyncAfter(deadline: .now() + (saving ? 0.04 : 0.008)) { [weak self] in
                            self?.repairingLayouts = false
                            self?.repairLayouts()
                        }
                    }
                }
                guard self.viewOnScreen, generation == self.fillGeneration, width == self.layoutWidth else { return }
                let valid = result.filter { i, layout in
                    self.pendingLayouts.contains(i) && self.rows.indices.contains(i) &&
                        layout.key == TextLayoutKey(row: self.rows[i], width: width, category: self.style.category)
                }
                guard !valid.isEmpty else { return }
                let place = self.readingPlace()
                let anchor = self.captureAnchor()
                let changedHeight = valid.contains { abs(self.layouts[$0.0].height - $0.1.height) > 0.01 }
                UIView.performWithoutAnimation {
                    let commit = {
                        for (i, layout) in valid {
                            self.layouts[i] = layout
                            self.pendingLayouts.remove(i)
                        }
                    }
                    if changedHeight { self.tableView.performBatchUpdates(commit) } else { commit() }
                    self.reconfigure(valid.map { $0.0 })
                    if !self.firstContentLogged { self.view.setNeedsLayout() }
                    let reflowed = place.map { p in valid.contains { $0.0 == p.index } } ?? false
                    if changedHeight || reflowed {
                        if place.map(self.restore) != true && changedHeight { self.restore(anchor) }
                        if ThemeTable.portalDesktop || self.portalTopSlack > 0 { self.updateInsets() }
                        self.landOnReplyIfAsked()
                    }
                }
                if let id = self.pendingFindRow, valid.contains(where: { self.rows[$0.0].id == id }) {
                    self.scrollToPendingFind()
                }
                self.revealIfNeeded()
            }
        }
    }

    // MARK: View

    override func loadView() {
        let canvas = CanvasView()
        canvas.onWindowChange = { [weak self] in self?.syncKeyboardGuideConstraints() }
        view = canvas
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        isLoadingView = true
        defer { isLoadingView = false }
        let span = MainTrail.begin("chat.load")           // [diagnostics] build 292
        defer { MainTrail.end(span) }
        ChatPerf.mark("chat.viewDidLoad")
        claimLandsNext()   // [notify] the chat a tapped alert named
        applyChatColour()   // [bot-colour] before the first row is drawn
        watchChatColour()
        view.backgroundColor = HQPalette.panePage
        backdrop.frame = view.bounds
        backdrop.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.insertSubview(backdrop, at: 0)
        PortalGrainView.install(.stage, in: view, above: backdrop)   // [portal] the desktop stage's grain, under the messages
        if !DeviceWord.isMac {
            // [status-bar-top] Under everything (the backdrop covers it, so it never takes a touch), along the top.
            topCatcher.frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: 1)
            topCatcher.autoresizingMask = [.flexibleWidth, .flexibleBottomMargin]
            topCatcher.onTap = { [weak self] in self?.statusBarTapped() }
            topCatcher.isFrontmost = { [weak self] in self?.isFrontmostForStatusBar ?? false }
            view.insertSubview(topCatcher, at: 0)
        }

        tableView.transform = CGAffineTransform(scaleX: 1, y: -1)
        #if targetEnvironment(macCatalyst)
        // [mac-feel D30] The table's own Page Up / Page Down / Home / End (once a click has given it the keys) run the
        // wrong way round on an upside-down table: Page Down showed older messages. `keyScroll` does them instead.
        tableView.allowsKeyboardScrolling = false
        #endif
        tableView.accessibilityIdentifier = "chat.table"
        tableView.backgroundColor = .clear
        tableView.separatorStyle = .none
        tableView.estimatedRowHeight = 0
        tableView.estimatedSectionHeaderHeight = 0
        tableView.estimatedSectionFooterHeight = 0
        tableView.sectionHeaderTopPadding = 0
        tableView.contentInsetAdjustmentBehavior = .never
        tableView.keyboardDismissMode = .interactive
        tableView.showsVerticalScrollIndicator = false
        tableView.showsHorizontalScrollIndicator = false
        // The scroll bar's insets are the chat's own (`updateInsets`): the system's extra kept it ~120 pt short of
        // the newest end (owner 2026-11-01).
        tableView.automaticallyAdjustsScrollIndicatorInsets = false
        tableView.allowsSelection = false
        tableView.delaysContentTouches = false
        // A status-bar tap would scroll the flipped table to its own top: the newest end. Off; `topCatcher` takes the
        // tap and goes to the oldest message instead.
        tableView.scrollsToTop = false
        tableView.dataSource = self
        tableView.delegate = self
        tableView.prefetchDataSource = self
        tableView.register(ChatBubbleCell.self, forCellReuseIdentifier: ChatBubbleCell.reuse)
        tableView.register(PhoneResultCell.self, forCellReuseIdentifier: PhoneResultCell.reuse)
        tableView.register(ModelFallbackCell.self, forCellReuseIdentifier: ModelFallbackCell.reuse)
        tableView.register(ChatToolCell.self, forCellReuseIdentifier: ChatToolCell.reuse)
        tableView.register(ChatLineCell.self, forCellReuseIdentifier: ChatLineCell.reuse)
        tableView.register(ChatErrorCell.self, forCellReuseIdentifier: ChatErrorCell.reuse)
        tableView.register(ChatWaitingCell.self, forCellReuseIdentifier: ChatWaitingCell.reuse)
        tableView.register(ChatActionsCell.self, forCellReuseIdentifier: ChatActionsCell.reuse)
        tableView.register(ChatPromptCell.self, forCellReuseIdentifier: ChatPromptCell.reuse)   // [questions]
        tableView.register(ChatReactionsCell.self, forCellReuseIdentifier: ChatReactionsCell.reuse)
        tableView.register(ChatThreadCell.self, forCellReuseIdentifier: ChatThreadCell.reuse)   // [threads]
        // [activity] Here, not only in `activity.install`: the rows (a subagent card among them) exist from init, and
        // a layout before the install asked for a cell nobody had registered (build 294 crash, chat opened from a
        // notification).
        ActivityCells.register(in: tableView)
        // The table is flipped, so its own top edge effect sits at the screen's bottom: that one is the composer's
        // fade (sized by the visual-bottom inset). The bar's fade comes from `edgeHost`, an unflipped still scroll
        // view around the table (spec 06 §4.1, §4.3: the system scroll edge effect at both ends).
        tableView.topEdgeEffect.isHidden = true
        tableView.bottomEdgeEffect.isHidden = true
        edgeHost.isScrollEnabled = false
        edgeHost.contentInsetAdjustmentBehavior = .never
        edgeHost.showsVerticalScrollIndicator = false
        edgeHost.scrollsToTop = false
        // On Mac, history scrolls behind the input to the pane edge. On mobile the edge effect follows the keyboard.
        edgeHost.clipsToBounds = DeviceWord.isMac
        // [chat-soft-edge] Owner 2026-11-05: chats keep the soft fade whatever Theme › Themes › Top Edge says. The bar
        // here is three glass pills over the transcript; a frosted band behind them took an eighth of the screen from
        // the conversation (as Messages, WhatsApp and Telegram, which fade instead). Tabs still follow the setting.
        edgeHost.topEdgeEffect.style = .soft
        edgeHost.bottomEdgeEffect.style = .soft
        if DeviceWord.isMac { edgeHost.bottomEdgeEffect.isHidden = true }   // [Mac AAA 2026-11-17] `updateBottomEdge`
        // [desktop-glass-sweep] The chat keeps its soft edges in the Desktop Look too (owner 2026-10-18: the top and
        // bottom of chats see-through "like it used to be", as the look's bar has been since 2026-10-13).
        DesktopEdges.leaveAlone(edgeHost)
        if DeviceWord.isMac {
            // [battery] Hardware scissor-clipping container (`clipsToBounds = true`) instead of `edgeHost.layer.mask`,
            // avoiding a full-window GPU offscreen render pass on every frame.
            transcriptClipView.clipsToBounds = true
            transcriptClipView.backgroundColor = .clear
            edgeHost.addSubview(transcriptClipView)
            transcriptClipView.addSubview(tableView)
            // [refine 2026-12-08] Owner: "things we don't need and should get rid of (like the shadow that fades away
            // at the top of the chat". The two page-colour gradients over the rows (22 pt under the bar, 30 pt above
            // the box) are gone: the rows are cut cleanly at the bar's foot and end behind the message box.
        } else {
            edgeHost.addSubview(tableView)
        }
        view.addSubview(edgeHost)
        if DeviceWord.isMac {
            // [Mac AAA 2026-11-17] The owner: white title, "Working…", face and buttons on a pale bar, with one of his
            // blue messages under it. The bar read the transcript (its content scroll view, the edge's element) and,
            // judging what lay under it dark, drew everything on it light-on-dark while its band stayed light. On the
            // Mac the chat draws and decides its own band (`updateTopBand`, `applyChatLook`), so the bar is given a still,
            // empty scroll view to watch: nothing the transcript shows can reach it. (The list places' "still" too.)
            let still = UIScrollView()
            still.isScrollEnabled = false
            still.isUserInteractionEnabled = false
            still.scrollsToTop = false
            still.isHidden = true
            view.addSubview(still)
            setContentScrollView(still, for: .top)
            edgeHost.topEdgeEffect.isHidden = true   // and no system edge over the rows at the top (`applyChatLook`)
        } else {
            setContentScrollView(edgeHost, for: .top)
        }
        #if targetEnvironment(macCatalyst)
        noticeToast.onShowingChange = { [weak self] in self?.view.setNeedsLayout() }
        #else
        // Sand `--sand-ts-peek`: leftward horizontal drag peeks the quiet right-edge timestamp rail on visible bubbles.
        timestampPeekPan.addTarget(self, action: #selector(handleTimestampPeek(_:)))
        timestampPeekPan.delegate = timestampPeekGate
        timestampPeekGate.host = self
        tableView.addGestureRecognizer(timestampPeekPan)
        #endif
        // The top edge's own element: the bar region down to 10 pt under the status line. With it the soft edge is
        // drawn by the still host from the first frame (it doesn't wait for the bar to adopt the scroll view at the
        // end of the push), and it reaches past the status capsule so no transcript text runs sharp beside it.
        topEdgeElement.isUserInteractionEnabled = false
        topEdgeElement.backgroundColor = .clear
        view.addSubview(topEdgeElement)
        edgeStandIn.isHidden = DeviceWord.isMac   // the Mac's iOS look shows it from `applyChatLook`
        edgeStandIn.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(edgeStandIn)
        if !DeviceWord.isMac {   // [Mac AAA 2026-11-17] the Mac's top reads nothing from the rows (above)
            let topEdge = UIScrollEdgeElementContainerInteraction()
            topEdge.scrollView = edgeHost
            topEdge.edge = .top
            topEdgeElement.addInteraction(topEdge)
        }
        placeholder.isHidden = true
        placeholder.onRetry = { [weak self] in self?.retryOpen() }
        if supportsChatStarters {
            composer.onStarterAvailabilityChange = { [weak self] in self?.refreshChatStarters() }
            placeholder.onStarter = { [weak self] starter in
                // Recheck at tap time. A draft or a turn can arrive while the button is down.
                guard let self, self.offersChatStarters, !self.placeholder.isHidden, !self.placeholder.isNamingChat,
                      case .empty(_, _, _, let intro) = self.placeholder.mode, intro.starters.contains(starter) else { return }
                Haptics.play(.selection)
                self.composer.insertPrompt(starter.draft)
            }
        }
        if startPage { placeholder.botMenu = startBotMenu }   // [start-page]
        // [talk] the intro's capsules (§5.6); Talk with the composer's light tap
        placeholder.onTalk = { [weak self] in Haptics.play(.light); self?.beginTalk() }
        placeholder.onInfo = { [weak self] in self?.voice.talkShowBotInfo() }   // [talk]
        placeholder.onName = { [weak self] in
            guard let self else { return }
            AppLog.trace("chatui", "intro Name Chat tapped \(self.logTag)")
        }
        placeholder.onCommitName = { [weak self] typed in
            guard let self else { return }
            AppLog.trace("chatui", "intro Name Chat saved \(self.logTag)")
            self.menus?.renameChat(to: typed)
        }
        view.addSubview(placeholder)

        // The model panel, left open from before the message, closes on its send (tester, 2026-11-06).
        composer.onSend = { [weak self] text in
            // submit() clears before calling us. Preserve a draft if a shortcut or
            // already queued tap races definitive deletion.
            if let self, self.chatUnavailable {
                if self.composer.text.isEmpty { self.composer.text = text }
                return
            }
            self?.menus?.closeModelPanel()
            self?.send(text)
        }
        composer.onStop = { [weak self] in
            guard let self, !self.chatUnavailable else { return }
            AppLog.trace("composer", "stop tapped \((self.logTag))")
            if let roomChrome = self.roomChrome { roomChrome.stop(); return }   // [groups] Stop All, with its alert
            self.session.stop()
        }
        composer.shouldBeginEditing = { [weak self] in self?.composerMayFocus() ?? true }
        composer.onBeginEditing = { [weak self] in self?.composerDidBeginEditing() }
        composer.macAvailableHeight = { [weak self] in
            guard let self else { return 500 }
            return max(dp(260), self.view.bounds.height - ChatMetrics.composerBottomDown - self.topInset)
        }
        composer.onHeightChange = { [weak self] in
            self?.composerHeightChanged()
        }
        view.addSubview(composer)
        attachments = ChatAttachmentsController.make(for: self)                                  // [attachments]
        sendHasAttachments = { [weak self] in self?.attachments?.hasAttachments == true }       // MENUS × [attachments]
        // On iPhone and iPad the composer owns the system scroll edge.
        if !DeviceWord.isMac {
            // [portal] Under the desktop's card the stage takes that edge's place (`PortalDockBand`), from a fade
            // above the box to the screen's foot.
            portalDock.translatesAutoresizingMaskIntoConstraints = false
            portalDock.isHidden = !ComposerView.portalCard
            view.insertSubview(portalDock, aboveSubview: edgeHost)
            let dockTop = portalDock.topAnchor.constraint(equalTo: composer.topAnchor, constant: -(PortalDockBand.fade + PortalDockBand.boxRise))
            portalDockTop = dockTop
            NSLayoutConstraint.activate([
                portalDock.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                portalDock.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                dockTop,
                portalDock.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            ])
            let composerEdge = UIScrollEdgeElementContainerInteraction()
            composerEdge.scrollView = edgeHost
            composerEdge.edge = .bottom
            composer.addInteraction(composerEdge)
        }

        queueCard.isHidden = true
        queueCard.canSendNow = { [weak self] item in
            guard self?.chatUnavailable == false, let q = self?.session as? ChatQueueing, !q.serverQueueHeld else { return false }
            return !q.isReplyRunning || q.canSteer(item.id)
        }
        queueCard.canDelete = { [weak self] item in (self?.session as? ChatQueueing)?.canDiscardQueued(item.id) == true }
        // A send from the card closes the model panel as the composer's Send does (the card sits above the panel).
        queueCard.onSendNow = { [weak self] id in
            guard self?.chatUnavailable == false, let q = self?.session as? ChatQueueing, !q.serverQueueHeld else { return }
            if q.isReplyRunning {
                // Busy: only a steerable row, once (a second tap while the first is out must not become Stop and Send).
                guard q.canSteer(id) else { return }
                self?.menus?.closeModelPanel()
                Task { @MainActor [weak self] in
                    guard self?.chatUnavailable == false else { return }
                    _ = await q.steerQueued(id)
                }
            } else {
                self?.menus?.closeModelPanel()
                q.sendQueuedNow(id)
            }
        }
        queueCard.canSendInThread = { [weak self] _ in self?.chatUnavailable == false && self?.threadsHost != nil }
        queueCard.onSendInThread = { [weak self] id in
            Task { @MainActor [weak self] in
                guard self?.chatUnavailable == false else { return }
                await self?.sendQueuedInThread(id)
            }
        }
        queueCard.onStopAndSend = { [weak self] id in
            guard self?.chatUnavailable == false else { return }
            self?.menus?.closeModelPanel()
            (self?.session as? ChatQueueing)?.sendQueuedNow(id)
        }
        // Delete throws the row away (its photos, files and memo with it); Edit changes its words in place (spec §15.5).
        queueCard.onDelete = { [weak self] id in self?.deleteQueued(id) }
        queueCard.canEdit = { [weak self] item in (self?.session as? ChatQueueing)?.canEditQueued(item.id) ?? false }
        queueCard.onEdit = { [weak self] id in self?.beginQueueEdit(id) }
        composer.onHardwareReturnEmpty = { [weak self] in self?.hardwareReturnInEmptyField() }
        // [m9/composer] Resume on a paused queue (docs/spec/3x-composer.md §16).
        queueCard.onResume = { [weak self] in (self?.session as? ChatQueueResuming)?.resumeQueue() }
        // Show N More / Show Less: the card grows or shrinks in place; the dock above it and the insets follow.
        queueCard.onResize = { [weak self] in
            guard let self else { return }
            let apply = { self.view.layoutIfNeeded() }
            if self.view.window != nil && !HQMotion.reduced {
                UIView.animate(withDuration: HQMotion.pane, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction], animations: apply) { _ in self.updateInsets() }   // motion-ok: off under Reduce Motion
            } else {
                apply(); self.updateInsets()
            }
        }
        view.addSubview(queueCard)
        installProgressCard()           // [openclaw-look]
        installApprovalCard()           // [openclaw-look]
        installComposerNotices()        // [transcript]
        let memoNotice = voice.notice   // VOICE
        view.addSubview(memoNotice)
        jumpButton.onTap = { [weak self] in
            guard let self else { return }
            switch self.jumpButton.mode {
            case .approval: self.jumpToApproval()
            case .ask: self.jumpToWaitingAsk()
            case .latest: self.jumpToLatest()
            }
        }
        jumpButton.onSizeChange = { [weak self] in
            guard let self else { return }
            self.jumpWidth.constant = self.jumpButton.preferredWidth
            self.jumpHeight.constant = self.jumpButton.preferredHeight
            self.placeJumpButton()
            self.view.setNeedsLayout()
        }
        jumpButton.onShownChange = { [weak self] _, animated in
            guard let self else { return }
            let apply = {
                if self.placeJumpButton() {
                    self.view.layoutIfNeeded()
                    self.activity.shelf.layoutIfNeeded()
                }
            }
            if animated && self.view.window != nil && !HQMotion.reduced {
                UIView.animate(withDuration: HQMotion.fade, delay: 0, options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction], animations: apply)
            } else {
                apply()
            }
        }
        view.addSubview(jumpButton)
        view.addSubview(statusPill)
        // [Mac AAA 2026-11-17] Whoever changes the status words, a notice under them steps down (or up into their
        // place) with them: the two are never drawn over each other.
        statusPill.onChange = { [weak self] in self?.updateNoticeTop() }
        installEarlierPill()            // [transcript] under the toast
        view.addSubview(noticeToast)

        edgeHost.translatesAutoresizingMaskIntoConstraints = false
        composer.translatesAutoresizingMaskIntoConstraints = false
        jumpButton.translatesAutoresizingMaskIntoConstraints = false
        queueCard.translatesAutoresizingMaskIntoConstraints = false
        // [openclaw-look] The queue card sits on Task progress, which sits on the box. With no progress card (every
        // Hermes chat) that card is 0 pt tall and the queue card rests on the box as before.
        progressCard.translatesAutoresizingMaskIntoConstraints = false
        queueGap = queueCard.bottomAnchor.constraint(equalTo: progressCard.topAnchor, constant: 0)
        queueCollapsed = queueCard.heightAnchor.constraint(equalToConstant: 0)
        progressGap = progressCard.bottomAnchor.constraint(equalTo: composer.topAnchor, constant: 0)
        progressCollapsed = progressCard.heightAnchor.constraint(equalToConstant: 0)
        memoNotice.translatesAutoresizingMaskIntoConstraints = false   // VOICE
        // [openclaw-look] The live approval sits on the queue card; with none waiting (every Hermes chat) it is 0 pt
        // tall and the notices rest on the queue card as before.
        approvalCard.translatesAutoresizingMaskIntoConstraints = false
        approvalGap = approvalCard.bottomAnchor.constraint(equalTo: queueCard.topAnchor, constant: 0)
        approvalCollapsed = approvalCard.heightAnchor.constraint(equalToConstant: 0)
        composerNoticesGap = composerNotices.bottomAnchor.constraint(equalTo: approvalCard.topAnchor, constant: 0)   // [transcript]
        composerNoticesCollapsed = composerNotices.heightAnchor.constraint(equalToConstant: 0)
        noticeGap = memoNotice.bottomAnchor.constraint(equalTo: composerNotices.topAnchor, constant: 0)
        noticeCollapsed = memoNotice.heightAnchor.constraint(equalToConstant: 0)
        statusPill.translatesAutoresizingMaskIntoConstraints = false
        noticeToast.translatesAutoresizingMaskIntoConstraints = false
        topEdgeElement.translatesAutoresizingMaskIntoConstraints = false
        // Glass bottom: 29 pt above the screen bottom with the keyboard down, 8 pt above the keys with it up.
        // Off-window (and on Mac), pin the composer and edge host to the view's bottom so `keyboardLayoutGuide` is
        // never touched while its `layoutFrame` is `.zero`. Once the view joins a window (`syncKeyboardGuideConstraints`),
        // these swap cleanly to `keyboardLayoutGuide.topAnchor`.
        let followResting = composer.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -ChatMetrics.composerBottomDown)
        followResting.priority = .defaultHigh
        composerRest = followResting
        restingBottomConstraints = [
            edgeHost.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            followResting,
        ]
        // VOICE: above the memo notice card (which sits on the queue card; collapsed it is the queue card's top).
        // [activity] The shelf moves it above the shelf when a card is open (ChatActivityController adjusts the constant).
        topEdgeBottom = topEdgeElement.bottomAnchor.constraint(equalTo: statusPill.bottomAnchor, constant: Self.topEdgeBelowStatus)
        let jumpAboveQueue = jumpButton.bottomAnchor.constraint(equalTo: memoNotice.topAnchor, constant: -ChatMetrics.jumpAboveComposer)
        // [questions] gives way to the top limit below. Under the docked views' own resistance to being squashed (750):
        // at a tie a tall shelf + queue card + keyboard let the button's top limit squash the composer and the queue
        // card instead (verify round 1: the field dropped half under the keys while Stop stayed put).
        jumpAboveQueue.priority = UILayoutPriority(UILayoutPriority.defaultHigh.rawValue - 10)
        jumpBottom = jumpAboveQueue
        for docked in [composer, queueCard, progressCard, approvalCard, memoNotice, composerNotices] as [UIView] {
            docked.setContentCompressionResistancePriority(UILayoutPriority(UILayoutPriority.defaultHigh.rawValue + 10), for: .vertical)
        }
        [queueCard, memoNotice, composerNotices].forEach(ThemeChrome.followCorners)   // [desktop-corners]
        // Verify round 2: the cards docked above the composer (queue card, memo notice, the activity shelf) share the
        // row's side edges (26 pt resting, 8 pt over the keys or beside the question dock), as one column.
        dockSides = [queueCard.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: ChatMetrics.composerSideDown),
                     view.safeAreaLayoutGuide.trailingAnchor.constraint(equalTo: queueCard.trailingAnchor, constant: ChatMetrics.composerSideDown),
                     progressCard.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: ChatMetrics.composerSideDown),
                     view.safeAreaLayoutGuide.trailingAnchor.constraint(equalTo: progressCard.trailingAnchor, constant: ChatMetrics.composerSideDown),
                     approvalCard.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: ChatMetrics.composerSideDown),
                     view.safeAreaLayoutGuide.trailingAnchor.constraint(equalTo: approvalCard.trailingAnchor, constant: ChatMetrics.composerSideDown),
                     memoNotice.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: ChatMetrics.composerSideDown),
                     view.safeAreaLayoutGuide.trailingAnchor.constraint(equalTo: memoNotice.trailingAnchor, constant: ChatMetrics.composerSideDown),
                     composerNotices.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: ChatMetrics.composerSideDown),
                     view.safeAreaLayoutGuide.trailingAnchor.constraint(equalTo: composerNotices.trailingAnchor, constant: ChatMetrics.composerSideDown)]
        NSLayoutConstraint.activate(dockSides)
        // [m9/ipad] The readable column: the pane's width up to 760 pt, centred. The jump button, the question dock
        // and the Find bar keep to it (on a phone it is the whole view).
        view.addLayoutGuide(columnGuide)
        let columnFill = columnGuide.widthAnchor.constraint(equalTo: view.safeAreaLayoutGuide.widthAnchor)   // [duo] clear of the side column
        columnFill.priority = UILayoutPriority(999)
        NSLayoutConstraint.activate([columnGuide.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor), columnFill,
                                     columnGuide.widthAnchor.constraint(lessThanOrEqualToConstant: ReadableColumn.maxWidth),
                                     columnGuide.topAnchor.constraint(equalTo: view.topAnchor)])
        NSLayoutConstraint.activate([
            edgeHost.topAnchor.constraint(equalTo: view.topAnchor),
            edgeHost.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            edgeHost.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            composer.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            composer.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            composer.bottomAnchor.constraint(lessThanOrEqualTo: view.bottomAnchor, constant: -ChatMetrics.composerBottomDown),
            jumpWidth,
            jumpHeight,
            // Centred in the readable column when alone; shifts to the right of centred floating bubbles (`placeJumpButton`).
            jumpCenterX,
            queueGap, queueCollapsed,
            progressGap, progressCollapsed,   // [openclaw-look]
            approvalGap, approvalCollapsed,   // [openclaw-look]
            // VOICE: the memo notice card sits on top of the dock; the jump button above it.
            noticeGap, noticeCollapsed,
            composerNoticesGap, composerNoticesCollapsed,
            jumpAboveQueue,
            // [questions] A tall question dock (AX sizes, many choices) can't push it up over the bar and status line.
            jumpButton.topAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.topAnchor,
                                            constant: ChatMetrics.statusLineHeight + dp(8)),
            statusPill.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            statusPillTop,
            statusPill.heightAnchor.constraint(equalToConstant: ChatMetrics.statusLineHeight),
            noticeToast.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            noticeTop(under: statusPill),
            noticeToast.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -dp(48)),
            topEdgeElement.topAnchor.constraint(equalTo: view.topAnchor),
            topEdgeElement.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            topEdgeElement.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            topEdgeBottom,
            edgeStandIn.topAnchor.constraint(equalTo: view.topAnchor),
            edgeStandIn.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            edgeStandIn.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            standInToElement,
        ] + restingBottomConstraints)

        applyChatLook()

        titleView.title = shownTitle
        let owner = botName.trimmingCharacters(in: .whitespaces)
        titleView.subtitle = titleOverride != nil || owner.isEmpty || owner == shownTitle.trimmingCharacters(in: .whitespaces) ? nil : owner
        if titleOverride == nil, let line = (session as? LiveChatSession)?.headerSubtitle { titleView.subtitle = line }   // [openclaw-from]
        if let crumb = phoneCrumb() {   // [openclaw-chat] "otto" over "• Main"
            titleView.title = crumb.bot
            titleView.subtitle = crumb.chat
            titleView.subtitleDot = crumb.dotColor
            titleView.crumbPair = true
        }
        titleView.onTap = onTitleTap
        syncTitleMenu()
        syncCrumb()   // [openclaw-chat]
        titleView.onSizeChange = { [weak self] in self?.sizeTitle() }
        sizeTitle()
        updateMoreButton()

        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (vc: ChatViewController, _) in
            vc.style = ChatStyleCache.shared.style(for: vc.traitCollection.preferredContentSizeCategory)
            vc.relayoutEverything(reason: "text size changed")
            vc.titleView.setNeedsLayout()
            vc.sizeTitle()
        }
        // UX study #248: muting the bot (here, in Bot Info, on the Bots list) or its mute running out: the title's bell.
        muteWatch = BotMuteCenter.shared.observe { [weak self] in self?.updateTitleMute() }
        updateTitleMute()
        // [desktoplook] A theme change that moves text (the look, UI Scale, the typeface, High Contrast's reply
        // boxes) lays the chat out again, as a Dynamic Type change does. A skin change is colours only: a redraw.
        themeWatch = NotificationCenter.default.addObserver(forName: Theme.didChange, object: nil, queue: .main) { [weak self] note in
            let layout = (note.userInfo?["layout"] as? Bool) ?? true
            MainActor.assumeIsolated {
                guard let self else { return }
                self.applyChatColour()   // [bot-colour] Chat Bubbles › Colour moved to or from Bot's Face
                self.applyChatLook()
                if layout {
                    self.style = ChatStyleCache.shared.style(for: self.traitCollection.preferredContentSizeCategory)
                    self.relayoutEverything(reason: "theme changed")
                    self.titleView.themeChanged()   // Mac polish #80
                    if self.barButtonsChrome != ChatTitleView.macChrome { self.updateMoreButton() }   // [Mac AAA 2026-11-16]
                    self.statusPill.themeChanged()   // [ui-sizing] its words kept the old UI Scale
                    self.sizeTitle()
                } else {
                    self.tableView.reloadData()
                }
            }
        }
        // [backdrop] A chat background set or removed: the lines on the page put on or take off their glass pills.
        backdropWatch = NotificationCenter.default.addObserver(forName: Backdrop.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.tableView.reloadData()
                self?.placeholder.setNeedsLayout()
            }
        }
        watchFileBrowser()   // [settings] the Files bar button follows the switch and the chat's folder
        // [settings] Intro Splash switched while this chat is open: the empty chat follows at once.
        introWatch = NotificationCenter.default.addObserver(forName: IntroSplash.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updatePlaceholder(animated: false) }
        }
        // [compact-composer] Message Bar switched between Compact and Classic while a chat is open.
        composerStyleWatch = NotificationCenter.default.addObserver(forName: ComposerStyle.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshModelChrome() }
        }
        // [goals step 3] A goal's card is drawn from the offer the store has read; one named before then comes in now.
        goalOffersWatch = NotificationCenter.default.addObserver(forName: TodoOfferStates.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.namesGoalOffer else { return }
                self.activityRebuildAll()
            }
        }
        // [chat-mark-done] A close card shows the task as it is now: a change to it (here, on its page, another device)
        // or the list's first read rebuilds the rows.
        taskCloseWatch = NotificationCenter.default.addObserver(forName: TodoTaskStates.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.namesTaskClose else { return }
                self.activityRebuildAll()
            }
        }
        // [proactive-deck] Back in front with the link up: what another device did to the deck (and a Hide made with no
        // signal) is caught up. With the link down, its return below does it instead.
        deckFrontWatch = NotificationCenter.default.addObserver(forName: AppVisibility.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let front = AppVisibility.shared.isFrontmost
                defer { self.deckWasFrontmost = front }
                guard front, !self.deckWasFrontmost, self.wasLinkReady else { return }
                self.syncProactiveDeckOnScreen()
            }
        }
        // [a11y] Bold Text flipped while the chat is open: the drawn text is re-measured with the other weights.
        a11yToken = NotificationCenter.default.addObserver(forName: HQAccessibility.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // Either the app's own step (the DEBUG switch, or a system that leaves drawn text alone) or the
                // system's heavier fonts changed: both change every measured width.
                let next = ChatStyleCache.shared.style(for: self.traitCollection.preferredContentSizeCategory)
                guard next.bold != self.style.bold || next.body != self.style.body else { return }
                ChatCaches.clearAll()
                self.style = next
                self.relayoutEverything(reason: "bold text changed")
            }
        }

        // [activity] The shelf (subagents, goal, previous tasks) above the queue card and the memo notice. Before the
        // prompts: a tucked prompt's chip sits over the shelf.
        activity.install(queueCard: queueCard, statusAnchor: view.safeAreaLayoutGuide.topAnchor,
                         shelfBase: voice.notice)
        // [questions] Approvals, questions and password prompts (spec 1x §4).
        if let prompting = session as? ChatPrompting {
            let ui = ChatPromptsController(chat: self, prompting: prompting, sheets: promptSheets)
            promptsUI = ui
            ui.install()
        }
        // [groups] After the prompts: its dock gives way to the question dock.
        if let room = session as? ChatRoomSurface {
            let chrome = GroupRoomChrome(chat: self, room: room)
            roomChrome = chrome
            chrome.install(jumpButton: jumpButton)
        }
        voice.onNoticeChange = { [weak self] shown in self?.setMemoNotice(shown: shown) }   // VOICE
        voice.install()
        installDrawer()   // [composer-drawers]
        applyState()
        updatePreviewSuggestions()
        tableView.reloadData()
        if lead != nil { installLead() }   // [tasks]
        attach()
        repairLayouts()
        updatePlaceholder(animated: false)
        syncKeyboardGuideConstraints()
        ChatPerf.mark("chat.viewDidLoad.end")
    }

    // MARK: Opening (push hold, skeleton, failure)

    private var openPhase: ChatOpenPhase { (session as? ChatOpenStatus)?.openPhase ?? .open }

    /// Normal taps navigate immediately with cached rows or a skeleton. Callers can opt into a bounded
    /// wait for first rows by supplying a positive limit. The completion runs once for either path.
    static func push(_ screen: UIViewController, on navigation: UINavigationController, limit: TimeInterval = 0,
                     done: @escaping () -> Void) {
        // [m9/ipad] Next / Previous Chat in the phone layout: the new chat takes the place of the one on show in one
        // step (the list never flashes between them).
        dropHeldPush()   // [mac-feel] a chat still held for its rows gives way to this newer pick
        let replace = replacesTopOnNextPush
        replacesTopOnNextPush = false
        let place: (UINavigationController, UIViewController) -> Void = { navigation, screen in
            if replace, let list = navigation.viewControllers.first, navigation.viewControllers.count > 1 {
                navigation.setViewControllers([list, screen], animated: false)
            } else {
                navigation.pushViewController(screen, animated: true)
            }
        }
        guard limit > 0, let chat = screen as? ChatViewController, chat.rows.isEmpty, chat.openPhase == .opening else {
            place(navigation, screen)
            done()
            return
        }
        // Held strongly until it fires (≤ `limit`): nothing else holds the screen before the push.
        let go: () -> Void = { [chat, weak navigation] in
            guard chat.readyWaiter != nil else { return }
            chat.readyWaiter = nil
            if held?.chat === chat { held = nil }
            ChatPerf.mark("chat.push rows=\(chat.rows.count)")
            if let navigation { place(navigation, chat) }
            done()
        }
        chat.readyWaiter = go
        #if targetEnvironment(macCatalyst)
        held = (chat, done)
        #endif
        chat.loadViewIfNeeded()
        if !chat.rows.isEmpty || chat.openPhase != .opening { go(); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + limit) { go() }
    }

    /// [mac-feel] The chat whose push is being held for its first rows, and its `done` (Mac only; nil elsewhere).
    private static var held: (chat: ChatViewController, done: () -> Void)?

    /// A newer click wins if a caller requested a bounded wait for a previous chat. Release the old
    /// completion so the original list can accept clicks again.
    static func dropHeldPush() {
        guard let (chat, done) = held else { return }
        held = nil
        guard chat.readyWaiter != nil else { return }
        chat.readyWaiter = nil
        AppLog.trace("nav", "held chat push dropped for a newer pick")
        done()
    }

    /// Nothing shows yet, but rows are on their way: the open runs, or messages are in and their rows are still being
    /// built or measured (they reach the table on the next apply).
    private var awaitingRows: Bool {
        guard rows.isEmpty else { return false }
        if openPhase == .opening { return true }
        if session.messages.isEmpty { return false }
        return flushScheduled || layoutInFlight || pendingReset || !pendingTouched.isEmpty || !model.allRows.isEmpty
    }

    /// A held push goes now (the first rows are in, or the open ended with nothing to show).
    private func pushIfWaiting() {
        guard readyWaiter != nil, !awaitingRows else { return }
        readyWaiter?()
    }

    private func retryOpen() {
        session.start()
        updatePlaceholder(animated: true)
    }

    private var supportsChatStarters: Bool {
        DeviceWord.isMac || (UIDevice.current.userInterfaceIdiom == .phone && !startPage)
    }

    private func refreshChatStarters() {
        if supportsChatStarters, case .empty = placeholder.mode { updatePlaceholder(animated: false) }
    }

    private var offersChatStarters: Bool {
        guard supportsChatStarters, IntroSplash.isOn,
              !ArrivalFirstWords.leads(self), lead == nil, roomChrome == nil, titleOverride == nil,
              case .ready = session.connection, !session.isRunning, session.messages.isEmpty, !session.hasOlder,
              promptDock == nil, (session as? ChatPrompting)?.prompts.isEmpty != false else { return false }
        if let queue = session as? ChatQueueing, !queue.queuedMessages.isEmpty || !queue.serverQueuedMessages.isEmpty { return false }
        return !composer.isHidden && composer.canInsertStarter
    }

    /// The empty chat's intro: Talk and Bot Info (§5.6), and Name Chat while the chat is still unnamed.
    private func emptyIntro() -> ChatPlaceholderView.Intro {
        var intro = voice.talkIntro()
        intro.name = menus?.canName ?? false
        if supportsChatStarters {
            intro.hasDraft = !composer.text.isEmpty || composer.attachmentCount > 0
        }
        if offersChatStarters {
            intro.starters = ChatStarter.suggestions(bot: botName, role: intro.role, about: intro.about, inProject: showsProjectSubtitle)
        }
        // [start-page] Only who it is: the box under it is the way to start, and Talk is the box's own button.
        if startPage, DeviceWord.isMac {
            intro.start = true
            intro.talk = false
            intro.info = false
            intro.name = false
        }
        return intro
    }

    /// Shows the placeholder that fits (none once there are rows). When the first rows replace a skeleton on screen,
    /// the skeleton fades out as the rows fade in (one 0.2 s cross-fade, no slide).
    private func updatePlaceholder(animated: Bool) {
        guard isViewLoaded else { return }
        let mode: ChatPlaceholderView.Mode?
        if !rows.isEmpty || lead != nil {   // [tasks] the lead is the empty chat's content
            mode = nil
        } else if awaitingRows {
            mode = .loading
        } else if model.builtFrom > 0 || model.hiddenOlder > 0 {
            // [right-open] Messages exist whose rows aren't in the table yet (built or revealed a moment later): never
            // the empty chat's "No messages yet" over a chat that has messages.
            mode = nil
        } else if !session.messages.isEmpty,
                  let voiceTurns = session as? ChatVoiceTurns,
                  !voiceTurns.voiceFoldedMessageIds.isEmpty {
            // [voice record] An active live voice call in a brand-new chat folds delegated turns until the Voice Chat
            // card arrives: never flash the empty-chat intro splash over an ongoing call.
            mode = nil
        } else {
            switch openPhase {
            case .opening: mode = .loading
            case .failed(let reason): mode = .failed(reason)
            case .open:
                // [settings] Intro Splash off: the empty chat is blank above the message bar.
                mode = roomChrome != nil ? nil
                    : IntroSplash.isOn ? .empty(name: botName, head: session.head, profile: session.profile, intro: emptyIntro())   // [talk] [groups]
                    : .blank
            }
        }
        roomChrome?.setEmpty(rows.isEmpty)   // [groups] an empty room draws its own centre
        if startPage {
            var lifted = false
            if let mode { switch mode { case .empty, .blank: lifted = true; default: break } }
            setStartLift(lifted, animated: animated)
        }
        guard mode != placeholder.mode else { return }
        #if targetEnvironment(macCatalyst)
        if startPage {
            startCards?.removeFromSuperview()
            startCards = nil
            if case .empty(_, _, _, let intro) = mode, !intro.starters.isEmpty {
                let cards = MacChatStarters(intro.starters)
                cards.onPick = placeholder.onStarter
                view.insertSubview(cards, aboveSubview: composer)
                startCards = cards
                view.setNeedsLayout()
            }
        }
        #endif
        let wasSkeleton = placeholder.mode == .loading && !placeholder.isHidden
        let fade = animated && view.window != nil && !HQMotion.reduced && UIView.areAnimationsEnabled
        if let mode {
            placeholderHiding = false
            let wasShowing = !placeholder.isHidden && placeholder.mode != nil
            placeholder.mode = mode
            placeholder.layer.removeAllAnimations()
            tableView.alpha = 1
            if !wasShowing {
                placeholder.alpha = fade ? 0 : 1
                placeholder.isHidden = false
                updatePlaceholderFrame()   // [perf] its frame isn't kept while hidden
                if fade { UIView.animate(withDuration: HQMotion.fade) { self.placeholder.alpha = 1 } }   // motion-ok: opacity only
            } else {
                placeholder.alpha = 1
            }
            return
        }
        guard !placeholder.isHidden else { return }
        if fade && wasSkeleton {
            guard !placeholderHiding else { return }          // a second call while it fades does nothing
            placeholderHiding = true
            // Not from the current state: the rows' 0 → 1 must start at 0 (the presentation layer still says 1).
            tableView.alpha = 0
            UIView.animate(withDuration: HQMotion.fade, delay: 0, options: [.allowUserInteraction, .curveEaseOut]) {   // motion-ok: opacity only
                self.placeholder.alpha = 0
                self.tableView.alpha = 1
            } completion: { _ in
                self.placeholderHiding = false
                guard !self.rows.isEmpty else { return }
                self.placeholder.isHidden = true
                self.placeholder.mode = nil
                self.placeholder.alpha = 1
            }
        } else {
            placeholder.isHidden = true
            placeholder.mode = nil
            tableView.alpha = 1
        }
    }

    /// [start-page] Lifts the message box to the middle of the pane, or lets it down to the foot (the first message).
    private func setStartLift(_ lifted: Bool, animated: Bool) {
        guard startPage, DeviceWord.isMac, lifted != startLifted else { return }
        startLifted = lifted
        // The first message: the pane is a chat now (the inspector may follow it, the lists mark it).
        if !lifted {
            DispatchQueue.main.async {
                MainTabController.current?.paneSelectionChanged()
                #if targetEnvironment(macCatalyst)
                MainTabController.current?.split?.macWorkspaceBar.sync()   // its tab joins the strip
                #endif
            }
        }
        guard animated, view.window != nil, !HQMotion.reduced, UIView.areAnimationsEnabled else { return placeStartLift() }
        view.layoutIfNeeded()
        UIView.animate(withDuration: 0.34, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState, .allowUserInteraction]) {   // motion-ok: the box settles to its place once
            self.placeStartLift()
            self.view.layoutIfNeeded()
        }
    }

    /// [start-page] The box's foot: a little above the pane's middle while lifted (the intro rests on it), else the
    /// chat's own gap. A pane too short for both keeps the box at the foot.
    private func placeStartLift() {
        guard let composerRest else { return }
        let room = view.bounds.height
        // The face, the name and the box read as one group a little above the pane's middle.
        var down = startLifted && room > 480 ? max(ChatMetrics.composerBottomDown, (room * 0.52).rounded() - dp(84)) : ChatMetrics.composerBottomDown
        if startLifted, room > 480, PortalComposer.drawsCard(ThemeTable.current.state) {
            // [portal] The desktop centres its card 15 px above the stage's middle (app/chat/stage.css:61-66).
            let rise = ChatMetrics.portalPoints(PortalComposer.landingRise - PortalComposer.cardHeight / 2)
            down = max(ChatMetrics.composerBottomDown, (room / 2).rounded() + rise + composer.boxRise)
        }
        if composerRest.constant != -down { composerRest.constant = -down }
    }

    /// The queue card's and the memo notice's side constraints (constant = the dock's side inset).
    private var dockSides: [NSLayoutConstraint] = []
    /// [desktop-composer] The composer's gap above the keys: the bar's own (a switch of Text Box changes it).
    private var keysGaps: [NSLayoutConstraint] = []
    /// True while `viewDidLoad()` is building subviews and initial state (suppresses premature `view.layoutIfNeeded()`).
    private var isLoadingView = false
    /// Bottom constraints used while off-window (and on Mac) so `keyboardLayoutGuide` is never queried at `.zero`.
    private var restingBottomConstraints: [NSLayoutConstraint] = []
    /// Bottom constraints bound to `view.keyboardLayoutGuide`, activated only while `view.window != nil` on iOS/iPadOS.
    private var keyboardBottomConstraints: [NSLayoutConstraint] = []
    private var keyboardBottomActive = false
    /// Window-aware bottom constraints for an active `promptDock`.
    private var promptDockRestingBottom: [NSLayoutConstraint] = []
    private var promptDockKeyboardBottom: [NSLayoutConstraint] = []
    private var promptDockKeysGap: CGFloat = 4

    /// Swaps between resting `view.bottomAnchor` constraints (off-window / Mac) and `view.keyboardLayoutGuide`
    /// constraints (in-window on iOS/iPadOS) so pre-appearance layout never pins the composer or dock to `y = 0`.
    private func syncKeyboardGuideConstraints() {
        guard isViewLoaded else { return }
        if !DeviceWord.isMac, let window = view.window {
            Self.warmKeyboardGuide(in: window)
            if keyboardBottomConstraints.isEmpty {
                let guide = view.keyboardLayoutGuide
                guide.usesBottomSafeArea = false
                let gap = -ChatMetrics.composerBottomUp
                let followKeys = composer.bottomAnchor.constraint(equalTo: guide.topAnchor, constant: gap)
                followKeys.priority = .defaultHigh
                let aboveKeys = composer.bottomAnchor.constraint(lessThanOrEqualTo: guide.topAnchor, constant: gap)
                keysGaps = [followKeys, aboveKeys]
                keyboardBottomConstraints = [
                    edgeHost.bottomAnchor.constraint(equalTo: guide.topAnchor),
                    aboveKeys,
                    followKeys,
                ]
            }
            if !keyboardBottomActive {
                NSLayoutConstraint.deactivate(restingBottomConstraints)
                NSLayoutConstraint.activate(keyboardBottomConstraints)
                keyboardBottomActive = true
            }
        } else if keyboardBottomActive {
            NSLayoutConstraint.deactivate(keyboardBottomConstraints)
            NSLayoutConstraint.activate(restingBottomConstraints)
            keyboardBottomActive = false
        }
        syncPromptDockKeyboardConstraints()
    }

    private func syncPromptDockKeyboardConstraints() {
        guard let dock = promptDock, dock.superview === view else { return }
        if !DeviceWord.isMac, view.window != nil {
            if promptDockKeyboardBottom.isEmpty {
                let guide = view.keyboardLayoutGuide
                let follow = dock.bottomAnchor.constraint(equalTo: guide.topAnchor, constant: -promptDockKeysGap)
                follow.priority = .defaultHigh
                promptDockKeyboardBottom = [
                    dock.bottomAnchor.constraint(lessThanOrEqualTo: guide.topAnchor, constant: -promptDockKeysGap),
                    follow,
                ]
            }
            NSLayoutConstraint.deactivate(promptDockRestingBottom)
            NSLayoutConstraint.activate(promptDockKeyboardBottom)
        } else {
            NSLayoutConstraint.deactivate(promptDockKeyboardBottom)
            NSLayoutConstraint.activate(promptDockRestingBottom)
        }
    }

    /// Synchronously finishes initial rows, top strip, composer geometry, table insets, and bottom scroll position
    /// while hidden behind the launch cover, so frame 0 renders already in its exact final state.
    func settleForInitialDisplay() {
        loadViewIfNeeded()
        UIView.performWithoutAnimation {
            syncKeyboardGuideConstraints()
            if let make = makeTopStrip {
                makeTopStrip = nil
                if topAccessory == nil, let strip = make() { setTopAccessory(strip) }
            }
            (session as? LiveChatSession)?.flushChanges()
            if flushScheduled {
                syncApply = true
                flush()
                syncApply = false
            } else {
                let pendingDiff = ChatRowDiff.make(old: rows, new: model.shown, unchangedSuffix: model.unchangedSuffix)
                if !pendingDiff.isEmpty {
                    syncApply = true
                    requestApply(urgent: true)
                    syncApply = false
                }
            }
            if tableView.numberOfRows(inSection: 0) != rows.count {
                tableView.reloadData()
            }
            composer.setNeedsLayout()
            composer.layoutIfNeeded()
            view.setNeedsLayout()
            view.layoutIfNeeded()
            updateInsets()
            tableView.layoutIfNeeded()
            if following && !rows.isEmpty && !tableView.isTracking && !tableView.isDecelerating {
                let minY = -tableView.contentInset.top
                if abs(tableView.contentOffset.y - minY) > 0.5 {
                    tableView.setContentOffset(CGPoint(x: 0, y: minY), animated: false)
                    tableView.layoutIfNeeded()
                }
            }
        }
    }

    /// [composer-drawers] The drawer sits 8 pt above the composer, on the docked cards' side edges, over the transcript
    /// (the composer's frame never changes for it). Its top keeps the status line and 44 pt of transcript in view; both
    /// its limits are weak so that it is the drawer, never the composer, that gives way.
    private func installDrawer() {
        guard let live = session as? LiveChatSession else { return }
        let host = ComposerDrawerHost(
            loadCatalog: { [weak live] in
                guard let live else { throw CancellationError() }
                return try await live.loadCommandsCatalog()
            },
            loadFreshCatalog: { [weak live] in
                guard let live else { throw CancellationError() }
                return try await live.loadCommandsCatalog(fresh: true)
            },
            latestCatalog: { [weak live] in live?.latestCommandsCatalog },
            isBotChat: { [weak live] in live?.isBotChat ?? false },
            ownProfile: { [weak live] in live?.profile ?? "" },
            bots: { (TalkWiring.model?.bots ?? []).filter { !$0.hidden }.map { (ComposerDrawerModel.BotEntry(profile: $0.id, name: $0.name), $0.head) } },
            recentChats: { [weak live] in
                guard let live else { return [] }
                let own = live.profile.isEmpty ? "default" : live.profile
                return (TalkWiring.model?.sessions ?? [])
                    .filter { ($0.profile.isEmpty ? "default" : $0.profile) == own && !$0.archived && $0.id != live.storedSessionId }
                    .sorted { ($0.lastActive ?? .distantPast) > ($1.lastActive ?? .distantPast) }
                    .map { ComposerDrawerModel.RecentChat(id: $0.id, title: $0.title) }
            },
            sendCommand: { [weak self] command in
                guard let self else { return }
                if self.sendHasAttachments() {
                    self.composer.text = ""
                    self.runCommand(command)
                } else {
                    self.composer.text = command
                    self.composer.submit()
                }
            },
            openModels: { [weak self] in self?.menus?.presentModelSheet(query: nil) },
            openChat: { [weak self] id in
                guard let self, let summary = TalkWiring.model?.sessions.first(where: { $0.id == id }) else { return }
                TalkWiring.model?.openChat(summary, replacing: self)
            },
            enabled: { [weak self] in self?.roomChrome == nil },
            favoriteCommands: { [weak live] in live.map { CommandFavorites(accountId: $0.account.id).commands } ?? [] },
            toggleFavoriteCommand: { [weak live] command in
                guard let live else { return }
                CommandFavorites(accountId: live.account.id).toggle(command)
            })
        let drawer = ComposerDrawerController(composer: composer, completing: live, host: host)
        self.drawer = drawer
        let panel = drawer.panel
        panel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(panel)
        let sides = [panel.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: dockSideInset),
                     view.safeAreaLayoutGuide.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: dockSideInset)]
        dockSides += sides
        let top = panel.topAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.topAnchor,
                                             constant: ChatMetrics.statusLineHeight + dp(44))
        top.priority = UILayoutPriority(240)   // over the drawer's own height (200), under anything that places the composer
        NSLayoutConstraint.activate(sides + [panel.bottomAnchor.constraint(equalTo: composer.topAnchor, constant: -8 - composer.boxRise), top])   // [Mac full pass 2026-11-14] 8 pt clear of the Mac's box (it was 5)
        drawer.watchTaps(on: tableView)
    }

    /// The side inset of what sits at the bottom: the composer row's (it follows the keyboard), or the question dock's.
    var dockSideInset: CGFloat {
        guard let promptDock else { return composer.currentSideInset - composer.boxOutset }   // [desktoplook2] the box's edges
        return promptDock is ComposerRowDock ? ChatMetrics.composerSideDown + composer.columnMargin : 8 + composer.columnMargin   // [talk]
    }

    /// [macpass-chat] Sides (leading: guide → view, trailing: view → guide, as `installDrawer`'s) that follow
    /// `dockSideInset` with the / drawer's: a room's @ list.
    func followsDockSides(_ sides: [NSLayoutConstraint]) {
        sides.forEach { $0.constant = dockSideInset }
        dockSides += sides
    }

    /// The docked cards follow the row's side inset in the same pass (inside the keyboard's animation).
    private func followDockSide() {
        let side = dockSideInset
        guard let first = dockSides.first, abs(first.constant - side) > 0.25 else { return }
        dockSides.forEach { $0.constant = side }
        activity.setSideInset(side)
    }

    private let transcriptClipView = UIView()
    #if !targetEnvironment(macCatalyst)
    private let timestampPeekPan = UIPanGestureRecognizer()
    private let timestampPeekGate = TimestampPeekGate()
    #endif

    /// [Mac AAA 2026-11-17] How far the bar's title (the name, and "Working…" under it) reaches below the bar's foot:
    /// at a large UI Scale it outgrew the bar, and the status capsule, placed from the bar's foot, ran through its
    /// second line (the owner's photo). The capsule and the transcript's top start under the title then.
    private var macTitleOverhang: CGFloat = 0

    private func followTitleOverhang() {
        guard DeviceWord.isMac else { return }
        var reach: CGFloat = 0
        if titleInBar, titleView.window != nil, !titleView.isHidden {
            let bottom = titleView.convert(titleView.bounds, to: view).maxY
            let barBottom = view.safeAreaInsets.top - additionalSafeAreaInsets.top
            reach = max(0, (bottom - barBottom).rounded(.up))
        }
        guard abs(reach - macTitleOverhang) > 0.5 else { return }
        macTitleOverhang = reach
        statusPillTop.constant = ChatMetrics.statusPillTop + reach
        updateInsets()
    }

    private var macBoxRise: CGFloat { DeviceWord.isMac ? composer.boxRise : 0 }

    /// [Mac AAA 2026-11-17] How far the arrow's drawn circle sits inside its 44 pt tap area (the Desktop Look's 36 pt
    /// circle): the arrow's visible gap to the box is the activity pill's.
    var jumpCircleInset: CGFloat {
        jumpButton.desktop && !jumpButton.mode.isCapsule ? (ChatMetrics.jumpSize - JumpButton.desktopDiameter) / 2 : 0
    }

    /// Clip only the scrolling rows. The header, composer and floating controls keep their own backgrounds.
    private func updateMacTranscriptClip() {
        let bounds = edgeHost.bounds
        // [refine 2026-12-08] Owner: "the top bar should be somewhat see through like it is on iOS". The rows are no
        // longer cut at the bar's foot in the iOS look: they run on under the bar, seen through the iPhone's soft
        // edge (`edgeStandIn`, a blur that thins out to nothing at the bar's foot). The Desktop Look's bar is frosted
        // and was never cut.
        let headerBottom: CGFloat? = nil
        let overlayTop = macTranscriptOverlayBoundary()
        let frame: CGRect
        if headerBottom != nil || overlayTop != nil {
            let top = max(bounds.minY, headerBottom ?? bounds.minY)
            let bottom = min(bounds.maxY, overlayTop ?? bounds.maxY)
            frame = CGRect(x: bounds.minX, y: top, width: bounds.width, height: max(0, bottom - top))
        } else {
            frame = bounds
        }
        if transcriptClipView.frame != frame {
            if UIView.inheritedAnimationDuration > 0 {
                transcriptClipView.frame = frame
            } else {
                UIView.performWithoutAnimation { transcriptClipView.frame = frame }
            }
        }
    }

    /// [mac] Animates composer height changes: 1:1 immediate during top-edge drag, silky interruptible spring with
    /// 120 Hz presentation-synced masks & shadow during expand/collapse, and quick fade curve during normal line growth.
    private func composerHeightChanged() {
        guard view.window != nil else { return }
        if composer.attachmentHandoffInProgress { return }
        switch composer.heightChangeStyle {
        case .interactive:
            stopComposerExpandAnimation(finish: false)
            UIView.performWithoutAnimation { self.view.layoutIfNeeded() }
        case .expandToggle:
            stopComposerExpandAnimation(finish: false)
            if HQMotion.reduced {
                UIView.performWithoutAnimation { self.view.layoutIfNeeded() }
                composer.finishHeightAnimation()
                return
            }
            composer.beginHeightAnimation()
            let timing = UISpringTimingParameters(dampingRatio: 0.92, initialVelocity: .zero)
            let animator = UIViewPropertyAnimator(duration: 0.42, timingParameters: timing)   // motion-ok: Reduce Motion returned above
            animator.isUserInteractionEnabled = true
            animator.addAnimations { [weak self] in
                self?.view.layoutIfNeeded()
            }
            animator.addCompletion { [weak self] _ in
                guard let self else { return }
                if self.composerExpandAnimator === animator {
                    self.composerExpandAnimator = nil
                    self.stopComposerMaskLink()
                    self.composer.finishHeightAnimation()
                }
            }
            composerExpandAnimator = animator
            startComposerMaskLink()
            animator.startAnimation()
        case .line:
            // [a11y] The composer growing a line moves the transcript: at once under Reduce Motion.
            HQMotion.animate(HQMotion.fade, changes: { self.view.layoutIfNeeded() })
        }
    }

    private func startComposerMaskLink() {
        guard composerMaskLink == nil else { return }
        let proxy = HQDisplayLinkProxy(owner: self) { vc, link in vc.composerMaskStep(link) }
        let link = CADisplayLink(target: proxy, selector: #selector(HQDisplayLinkProxy.tick(_:)))   // motion-ok: only started when !HQMotion.reduced
        link.preferredFrameRateRange = HQMotion.interactiveFrameRate
        link.add(to: .main, forMode: .common)
        composerMaskLink = link
    }

    private func stopComposerMaskLink() {
        composerMaskLink?.invalidate()
        composerMaskLink = nil
    }

    private func stopComposerExpandAnimation(finish: Bool) {
        if let running = composerExpandAnimator {
            composerExpandAnimator = nil
            running.stopAnimation(true)
        }
        stopComposerMaskLink()
        if finish { composer.finishHeightAnimation() }
    }

    @objc private func composerMaskStep(_ link: CADisplayLink) {
        guard composerExpandAnimator != nil else {
            stopComposerMaskLink()
            return
        }
        composer.syncLiveAnimationLayers()
    }

    /// Where the rows end at the foot of the pane, and the few panels that still need clearance above them.
    /// [refine 2026-12-08] Two changes, both the owner's "full width backgrounds ... that shouldn't have any background
    /// at all" and his picture of words showing in the gap under the message box.
    /// The rows end BEHIND the message box (`ComposerView.macBoxClipLine`, just inside its bottom edge where the box
    /// is still its full width), so nothing shows between the box and the window's bottom. It is a clip, not a cover:
    /// no colour is drawn, and the cut is hidden by the box itself; a frosted box, which shows the rows through it,
    /// has them run to its bottom edge instead. (The 30 pt page-colour fade used to smudge it.)
    /// And the rows are no longer cut off across the whole chat above the attachment tray, the reply / edit banner,
    /// the queue card or the notice cards: those are opaque in their own shape (the tiles, the banner's one surface,
    /// `ChatQueueCard.backing`), so the rows pass under them as they do under the activity pill ([no-pill-band]).
    private func macTranscriptOverlayBoundary() -> CGFloat? {
        var top: CGFloat?
        func lower(_ y: CGFloat) { top = min(top ?? y, y) }
        let clear = ChatMetrics.macFloatGap
        func lift(_ float: UIView) {
            guard !float.isHidden, float.alpha > 0.01, float.frame.height > 1, float.superview === view else { return }
            lower(float.frame.minY - clear)
        }
        if let dock = promptDock {
            lift(dock)
        } else if let line = composer.macBoxClipLine, composer.window != nil, !composer.isHidden, composer.alpha > 0.01 {
            lower(composer.convert(CGPoint(x: 0, y: line), to: view).y)
        }
        // [refine 2026-12-08] The problem, send-failure and waiting cards and the voice memo notice no longer cut the
        // rows off across the whole chat either: each has the page's colour under its glass in its own shape now
        // (`ChatNoticeCard.backing`, `MemoNoticeCard.backing`), and the OpenClaw approval card has its own paper. The
        // first run's guest card (pings, starters) has no surface of its own, so it alone keeps the clearance.
        if guestCard != nil || minimizedQuestion != nil { lift(composerNotices) }
        // [Mac AAA 2026-11-17] And the "/" and @ list: the words showed in its 8 pt gap above the box, and through its veil
        // the owner's green message tinted the list green.
        if let panel = drawer?.panel { lift(panel) }
        #if targetEnvironment(macCatalyst)
        // [Mac AAA 2026-11-17] A pick panel over the box (Models, Commands): gone by its foot, so the gap under it is clean.
        if let panel = MacPickPanel.over(composer) { lower(view.convert(panel, from: nil).maxY) }
        #endif
        // [no-pill-band] Owner 2026-11-18 ("The pill above the text input has a full width background behind it…
        // Remove that"): fading the whole width out above the activity pill (17 Nov's "Fade before the pill") left an
        // empty band across the chat. The pill and its card float over the rows again, as the arrow does; their
        // page-coloured backing (`ActivityShelfView.backing`) keeps the words under them out of the glass.
        return top.map { view.convert(CGPoint(x: 0, y: $0), to: edgeHost).y }
    }

    #if targetEnvironment(macCatalyst)
    /// [Mac AAA 2026-11-17] Everything on the chat's top bar (the bar itself with its buttons, the title and face, the
    /// "Working…" line) and the status line and notice under it are drawn in the WINDOW's light or dark, the app's
    /// theme: whatever the system decides about what lies under the bar, nothing on it turns white in the light look
    /// or dark in the dark one. Each layout pass, so a change of the theme or the system's appearance follows at once.
    private func pinBarStyle() {
        guard let window = view.window else { return }
        let style = window.traitCollection.userInterfaceStyle
        let pinned: [UIView] = [titleView, statusPill, noticeToast]
        // Owner 2026-11-17, a fourth photo of the foot of the chat gone black, under a green voice memo this time: "Any
        // color behind the text input makes the whole thing go black." The message box is no longer the transcript's
        // edge element (viewDidLoad), which was what the system redrew; the box and everything that floats at it are
        // pinned to the window's light or dark as well, so nothing else can redraw them for what lies under them.
        for item in pinned where item.overrideUserInterfaceStyle != style { item.overrideUserInterfaceStyle = style }
        if let bar = navigationController?.navigationBar, navigationController?.topViewController === self {
            bar.hqPinOwnStyle()
        }
        // These follow the chat's own view (the window's style, or a style the chat page itself was given on purpose).
        let own = view.traitCollection.userInterfaceStyle
        for item in [composer, queueCard, progressCard, approvalCard, jumpButton, activity.shelf] as [UIView] where item.overrideUserInterfaceStyle != own {
            item.overrideUserInterfaceStyle = own
        }
    }
    #endif

    #if targetEnvironment(macCatalyst)
    /// [Mac AAA 2026-11-16] A chat at the window's edge (in the right pane beside an open task) inherits the window's
    /// 10 pt side safe area on that side only, so its message box and rows sat 12 pt from one edge and 22 from the
    /// other. UIKit won't take an inherited inset away (a negative additional inset is ignored), so the other side gets
    /// the same: the column is centred in the pane again.
    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        let left = view.safeAreaInsets.left - additionalSafeAreaInsets.left
        let right = view.safeAreaInsets.right - additionalSafeAreaInsets.right
        let side = max(left, right)
        let want = (left: side - left, right: side - right)
        guard abs(additionalSafeAreaInsets.left - want.left) > 0.5 || abs(additionalSafeAreaInsets.right - want.right) > 0.5 else { return }
        additionalSafeAreaInsets.left = want.left
        additionalSafeAreaInsets.right = want.right
    }
    #endif

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        composer.followPosition()
        SelectionQuoteBar.current?.refit(in: self)
        followDockSide()
        if DeviceWord.isMac {
            if abs(view.bounds.height - lastLayoutHeight) > 0.5 {
                lastLayoutHeight = view.bounds.height
                composer.refitMacExpandedIfNeeded()
            }
            followTitleOverhang()   // [Mac AAA 2026-11-17]
            updateMacTranscriptClip()
            syncDockGaps()   // [openclaw-look] the box's rise changed: the cards above it follow
        }
        if progressStore != nil, progressIsHeld != progressHeld { DispatchQueue.main.async { [weak self] in self?.syncProgressHeld() } }
        if edgeHost.contentSize != edgeHost.bounds.size { edgeHost.contentSize = edgeHost.bounds.size }
        #if targetEnvironment(macCatalyst)
        keepHeaderTips()   // [Mac UI check 2026-11-13] V24
        pinBarStyle()      // [Mac AAA 2026-11-17]
        if pendingReadingSpot != nil { goToReadingSpot() }   // [tab-memory] held on its row while rows settle
        // [Mac AAA 2026-11-16] The title's room follows the window (`ChatTitleView.maxWidth`): measured before the chat
        // was in a window it kept the phone's width, and a resize never measured it again.
        if let width = view.window?.bounds.width, width != titleWindowWidth {
            titleWindowWidth = width
            sizeTitle()
        }
        #endif
        // The table always covers the whole view: an inverted table pins its content to its frame's bottom, so a
        // frame that shrank with the keyboard would carry everything up with it. The keyboard only changes the
        // visual-bottom inset (`updateInsets`). Bounds and centre, never `frame`, on a transformed view.
        // [duo] Inside the side safe area: the iPhone Duo's open screen puts the status bar and the bar buttons in a
        // column down one edge (iOS 27.2 SDK), and its ⋯ sat on the first bubble. The composer, the docks and the
        // column guide keep to the same safe area. Zero on every other iPhone, iPad and Mac.
        let safe = view.safeAreaInsets
        let tableHost: UIView = DeviceWord.isMac ? transcriptClipView : edgeHost
        let target = view.convert(view.bounds.inset(by: UIEdgeInsets(top: 0, left: safe.left, bottom: 0, right: safe.right)), to: tableHost)
        // In an inverted table a taller viewport otherwise moves the reading line before
        // the first width-correction batch even starts. Keep the old visual top through rotation.
        let beforeResize = tableView.bounds.height != target.height ? readingPlace() : nil
        if tableView.bounds.size != target.size {
            tableView.bounds = CGRect(origin: tableView.bounds.origin, size: target.size)
        }
        let center = CGPoint(x: target.midX, y: target.midY)
        if tableView.center != center { tableView.center = center }
        // [m9/ipad] Rows are laid out for the readable column (the pane's width up to 760 pt), centred in the pane.
        let column = ReadableColumn.fit(pane: tableView.bounds.width)
        // [start-page] In the middle of the pane the box is a narrower one (at most 680 pt), as a search field is.
        var boxMargin = startLifted
            ? max(column.margin, ((tableView.bounds.width - 680) / 2).rounded() - ChatMetrics.composerSideDown) : column.margin
        if DeviceWord.isMac, PortalComposer.drawsCard(ThemeTable.current.state) {
            // [portal] The desktop's card: its conversation column (960) inside a 16 pt gutter, and its landing
            // column (640) on the start page (`PortalComposer.cardWidth`). The box reaches `boxOutset` past the row.
            let pane = tableView.bounds.width, screen = ChatMetrics.portalScreen
            let card = PortalComposer.cardWidth(pane: pane * screen, landing: startLifted) / screen
            boxMargin = max(0, ((pane - card) / 2).rounded() + composer.boxOutset - ChatMetrics.composerSideDown)
        }
        if composer.columnMargin != boxMargin {
            composer.columnMargin = boxMargin
            // The composer and the cards on its edges (the Talk tip, the docks) take the new column in this same pass:
            // they were placed above with the old margin, and nothing laid the screen out again, so after Hide Sidebar
            // the Talk tip stuck out past the composer on both sides (stress test 2026-10-31).
            composer.followPosition()
            followDockSide()
        }
        #if targetEnvironment(macCatalyst)
        if let startCards {
            let box = composer.frame.insetBy(dx: composer.currentSideInset - composer.boxOutset, dy: 0)
            startCards.place(below: box, in: view.safeAreaLayoutGuide.layoutFrame)
        }
        #endif
        if abs(column.width - layoutWidth) > 0.5 && tableView.bounds.width > 0, let shown = presentedViewController,
           shown.isBeingPresented || shown.isBeingDismissed {
            // Owner 2026-11-01: a photo's zoom in and out lays the chat out at another width for a moment (402 → 440 →
            // 402 on an iPhone 17 Pro); the full relayout that took put the chat back at its newest end, so closing a
            // photo from higher up lost the place. The width is judged again once the pop-up has come or gone.
            if !widthCheckQueued, let coordinator = shown.transitionCoordinator {
                widthCheckQueued = true
                coordinator.animate(alongsideTransition: nil) { [weak self] _ in
                    self?.widthCheckQueued = false
                    self?.view.setNeedsLayout()
                }
            }
        } else if abs(column.width - layoutWidth) > 0.5 && tableView.bounds.width > 0 && !holdsWidthRelayout() {
            // [diagnostics] log study 2026-10-28: the Mac did 34 of these on opening a chat; the widths say why.
            let was = layoutWidth
            layoutWidth = column.width
            relayoutEverything(reason: "column width changed \(Int(was.rounded())) → \(Int(column.width.rounded()))"
                               + (view.window == nil ? ", off screen" : ""), widthOnly: true)
        }
        // Apply any composer/keyboard inset change before `activity.layoutChanged()` adjusts the shelf cap:
        // `activity.layoutChanged()` sets `shelfChanging = true` while re-entering layout, which must only hold rows
        // still for the shelf's own change and never swallow a keyboard rise.
        updateInsets()
        activity.layoutChanged()         // [activity] an opened card's cap follows the keyboard in this same pass
        updateInsets()
        if let beforeResize { _ = restore(beforeResize) }
        repairLayouts()   // first pass now knows the actual column width
        updateBottomEdge()
        if promptDock != nil { updateJumpButton() }   // [questions] a dock that grew may leave it no room
        voice.layout()   // VOICE: the recorder's circle rides the keyboard
        TalkAwayPill.anchorChanged()   // [talk] the pill rides whatever sits above the composer
        placeJumpButton()
        // [perf] A hidden placeholder isn't resized: each size change re-runs its stack's fitting pass, and the keyboard
        // moves the dock on every frame of a swipe-down. It takes the current frame as it un-hides.
        if !placeholder.isHidden { updatePlaceholderFrame() }
        roomChrome?.layoutEmpty(in: transcriptRoom)   // [groups] the empty room keeps to the same room, above the keys
        if lead != nil { layoutLead() }   // [tasks]
        if !firstContentLogged && tableView.visibleCells.contains(where: { !$0.contentView.isHidden }) {
            firstContentLogged = true
            ChatPerf.firstContentLaidOut()
        }
    }

    /// The placeholder fills the transcript's room: under the status line, above the composer (and queue card).
    private func updatePlaceholderFrame() {
        let placeholderFrame = transcriptRoom
        if placeholder.frame != placeholderFrame { placeholder.frame = placeholderFrame }
    }

    private var transcriptRoom: CGRect {
        let dockTop = transcriptBottom   // [questions] composer or dock, queue card, prompt chip; VOICE memo notice; [activity] shelf
        let top = view.safeAreaInsets.top + macTitleOverhang + ChatMetrics.statusLineHeight - dp(4) + ChatMetrics.transcriptTopGap
        return CGRect(x: 0, y: top, width: view.bounds.width, height: max(0, dockTop - ChatMetrics.composerContentGap - top))
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        syncKeyboardGuideConstraints()
        if let make = makeTopStrip {   // [session-strip]
            makeTopStrip = nil
            if topAccessory == nil, let strip = make() { setTopAccessory(strip) }
        }
        #if !targetEnvironment(macCatalyst)
        if let make = makeBotChatsDrawer {
            makeBotChatsDrawer = nil
            botChatsDrawer = make()
        }
        #endif
        ChatPerf.mark("chat.viewWillAppear")
        claimLandsNext()   // [notify] a kept screen, shown again for a tapped alert
        applyChatColour()   // [bot-colour] the face may have changed while this chat was covered
        viewOnScreen = true
        repairLayouts()
        (session as? LiveChatSession)?.covered = false   // [784] uncovered: read again
        if attached { activity.setAttached(true) }     // [activity] uncovered by a pop: this chat's polls run again
        if deferredApplyWhileHidden {
            deferredApplyWhileHidden = false
            if pendingReset {
                applyState()
                findController?.messagesChanged()
                refreshUpdatesSheet()
            }
            if pendingReset || !pendingTouched.isEmpty || pendingNewest { flush(force: true) }
            else { requestApply(urgent: true) }
        }
        updateVerificationCodeBanner()
        startFill()
        if isMovingToParent { fadeBottomBarWithTabBar(appearing: true) }
    }

    override func viewWillDisappear(_ animated: Bool) {
        #if targetEnvironment(macCatalyst)
        // [Mac AAA 2026-11-17] Keep the navigation bar pinned cleanly to its holder's appearance.
        navigationController?.navigationBar.hqPinOwnStyle()
        #endif
        super.viewWillDisappear(animated)
        TalkAwayPill.setHorizontalOffset(0, animated: false)
        #if !targetEnvironment(macCatalyst)
        botChatsDrawer?.dismissImmediately()
        #endif
        if isMovingFromParent { fadeBottomBarWithTabBar(appearing: false) }
        #if targetEnvironment(macCatalyst)
        keepReadingSpot()   // [tab-memory]
        #endif
        // [macpass-chat] The bar hands its button views on to the page pushed over the chat (a table's pane): the names
        // and tips set on them here (`applyHeaderTips`) stayed, so the table's Copy as Text was read and tipped as "Read
        // Replies Aloud is on", its Share as "Chat Actions". They go with the chat; `keepHeaderTips` puts them back.
        #if targetEnvironment(macCatalyst)
        headerButtons()?.forEach { $0.toolTip = nil; $0.accessibilityLabel = nil }
        #endif
    }

    /// [swipe-back] The tab bar fades in place (iOS 26's floating bar, and the Desktop Look's own) while this page and
    /// its composer slide: left alone, the two bars sat on top of each other for the whole swipe. The chat's bottom
    /// bar fades the other way, so only one bottom bar shows at a time. Only when the page on the other side has a
    /// tab bar.
    private func fadeBottomBarWithTabBar(appearing: Bool) {
        guard !movingBetweenPanes, let coordinator = transitionCoordinator, coordinator.isAnimated, tabBarController != nil,
              let stack = navigationController?.viewControllers else { return }
        let others = appearing ? Array(stack.dropLast()) : stack.filter { $0 !== self }
        guard !others.contains(where: \.hidesBottomBarWhenPushed) else { return }
        let bar = ([composer, composerNotices, queueCard, progressCard, approvalCard, voice.notice, promptDock, drawer?.panel] as [UIView?])
            .compactMap { $0 }.filter { !$0.isHidden && $0.alpha > 0.01 }
        let alphas = bar.map(\.alpha)
        let restore = { zip(bar, alphas).forEach { view, alpha in view.alpha = alpha } }
        if appearing {
            // A push: the tab bar fades out with the old page, the chat's bar comes in over the push's second part.
            bar.forEach { $0.alpha = 0 }
            coordinator.animate(alongsideTransition: { _ in
                UIView.animateKeyframes(withDuration: 0, delay: 0, animations: {   // motion-ok: opacity only, on the push's own clock
                    UIView.addKeyframe(withRelativeStartTime: 0.25, relativeDuration: 0.75, animations: restore)
                })
            }, completion: { _ in restore() })
        } else if coordinator.isInteractive, HeldSwipeTabBar.applies {
            // A swipe back held by the finger: the tab bar stays hidden until the finger lets go (`HeldSwipeTabBar`:
            // iOS showed its buttons with no glass behind them for as long as the page was held), so the chat's bar
            // rides with its page until then, and the two change places as the slide finishes. A swipe let go early
            // leaves the chat's bar as it was.
            coordinator.notifyWhenInteractionChanges { context in
                guard !context.isCancelled else { return }
                HQMotion.animate(HQMotion.quick, changes: { bar.forEach { $0.alpha = 0 } })
            }
            coordinator.animate(alongsideTransition: nil, completion: { _ in restore() })
        } else {
            // A pop by the Back button (or under the Desktop Look's own bar): the tab bar shows from the start, so the
            // chat's bar goes on the clock. A cancelled swipe drops the tab bar at its end: the chat's bar comes back
            // after it.
            HQMotion.animate(HQMotion.quick, changes: { bar.forEach { $0.alpha = 0 } })
            coordinator.animate(alongsideTransition: nil, completion: { context in
                if context.isCancelled { HQMotion.animate(HQMotion.fade, changes: restore) } else { restore() }
            })
        }
    }

    override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        #if targetEnvironment(macCatalyst)
        // [mac-audit #4] A width change it missed off screen: laid out once, now, before it shows.
        if widthHeldOffScreen {
            widthHeldOffScreen = false
            view.setNeedsLayout()
        }
        askForReadingSpot()   // [tab-memory]
        #endif
        if focusesOnAppear {
            focusesOnAppear = false
            focusComposer()
        }
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        if !firstContentLogged { ChatPerf.mark("chat.viewWillLayoutSubviews") }
        if startPage { placeStartLift() }   // [start-page] the lifted box follows the pane's height
    }

    /// [keys-return] Every pop-up the chat opens passes here: one opened over the keys gets them back when it closes.
    override func present(_ controller: UIViewController, animated: Bool, completion: (() -> Void)? = nil) {
        noteKeys(for: controller)
        super.present(controller, animated: animated, completion: completion)
    }

    /// [proactive-deck] Only the chat being looked at reads the deck's states (`viewDidAppear` does the first read).
    private func syncProactiveDeckOnScreen() {
        guard chatAppeared, viewOnScreen, view.window != nil else { return }
        syncProactiveDeckIfConnected()
    }

    private var didRecordUsableComposer = false

    private func noteFirstUsableComposer() {
        guard !didRecordUsableComposer, chatAppeared, composer.isEnabled, !composer.isHidden,
              composer.window != nil, promptDock == nil else { return }
        didRecordUsableComposer = true
        StartupTimings.shared.markOnce("chat.firstUsableComposer")
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        #if DEBUG
        activity.motionProbe?.auditDidAppear()   // Observation-only fresh measurement baseline.
        #endif
        ChatPerf.mark("chat.viewDidAppear")
        chatAppeared = true
        noteFirstUsableComposer()
        if isUntouchedStartPage, DeviceWord.isMac { focusComposer() }   // [start-page] ready for a message as it shows
        syncProactiveDeckIfConnected()   // [proactive-deck] announce card support + sync hidden/started states
        DroppedFilesHandOff.claim(self)   // [spring-drop] files let go on this chat's row in a list
        edgeStandIn.handOver()
        // [desktoplook4] Panels that joined the window during the push sat under its dimming wrapper then: flatten
        // whatever is still glass now that it's done.
        if Theme.isDesktop || Theme.solidChrome { ThemeChrome.restyleGlass(in: view) }   // [paper-solid]
        if movingBetweenPanes { movingBetweenPanes = false; attach(); reclaimTitle() }   // [m9/ipad] landed in the other pane
        #if targetEnvironment(macCatalyst)
        tipHeader()   // [Mac UI check 2026-11-13] V24: the bar's buttons exist now
        #endif
        promptsUI?.chatAppeared()   // [questions] a waiting password sheet shows now (Q14)
        #if DEBUG
        LinkDebugHook.runIfAsked(from: self)   // [transcript] -HQNDebugOpenLink
        #endif
        if !didAppear {
            didAppear = true
            AppLog.trace("chatui", "appear \(logTag): \(rows.count) rows")
            // Older rows are measured and shown only now, after the push: the rows built in init already cover
            // several screens, and the push is the moment the chat is judged.
            startFill()
            revealIfNeeded()
            landOnReplyIfAsked()   // [notify]
            #if targetEnvironment(macCatalyst)
            if pendingReadingSpot != nil { goToReadingSpot() }   // [tab-memory] after the older rows were measured
            #endif
        }
        voice.screenAppeared()   // VOICE
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if movingBetweenPanes || landedInOtherPane { return }   // [m9/ipad] the same screen is going to the other pane: nothing ends
        (session as? LiveChatSession)?.liveAttachmentCenter?.store.flushSoon()
        voice.screenLeft()   // VOICE: a take left behind becomes a draft chip here
        // [tasks] A chat inside a sheet (a task's own chat) leaves with the sheet: its navigation is the one going down.
        if isMovingFromParent || isBeingDismissed || navigationController == nil || navigationController?.isBeingDismissed == true {
            detach()
            MainTrail.set("chatRows", nil)                // [diagnostics] build 292
        } else {
            // Covered by a pushed view or switched to another tab: stop live display links and pause activity polls
            // until `viewWillAppear` brings this chat back on screen.
            viewOnScreen = false
            verificationCheck?.cancel()
            verificationKey = nil
            fillGeneration &+= 1
            if throttledApply != nil || layoutInFlight { deferredApplyWhileHidden = true }
            (session as? LiveChatSession)?.covered = true   // [784] not being read while covered
            endLift()
            stopGlide()
            stopStreamGlide()
            stopComposerExpandAnimation(finish: true)
            throttledApply?.invalidate()
            throttledApply = nil
            activity.setAttached(false)
        }
    }

    /// Removed from the navigation stack by any route (a pop, popToRoot from a screen above, setViewControllers, a
    /// root swap): a chat that isn't on top gets no appearance callbacks then.
    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        if movingBetweenPanes { return }   // [m9/ipad] moved between the list stack and the right pane: stays attached
        if parent == nil { if !landedInOtherPane { detach() } } else if isViewLoaded { attach() }
    }

    /// [m9/ipad] Set by Next / Previous Chat just before the list opens the next chat (`push` reads and clears it).
    static var replacesTopOnNextPush = false

    /// [m9/ipad] Built for a row whose chat is already on show and never shown: ends what loading it started.
    func discardUnshown() {
        readyWaiter = nil
        detach()
    }

    private func attach() {
        guard !attached else { return }
        attached = true
        session.onChange = { [weak self] change in self?.handle(change) }
        if deliveryObserver == nil {   // [groups] the roster arrived or changed: the senders' names and faces follow
            deliveryObserver = DeliveryRoster.observe { [weak self] in
                guard let self, self.showsDeliveries else { return }
                self.activityRebuildAll()
            }
        }
        session.start()
        activity.setAttached(true)       // [activity] the chat's polls run while it shows
    }

    private func detach() {
        guard attached else { return }
        attached = false
        fillGeneration &+= 1
        viewOnScreen = false
        verificationCheck?.cancel()
        verificationKey = nil
        session.onChange = nil
        if let deliveryObserver { DeliveryRoster.stopObserving(deliveryObserver); self.deliveryObserver = nil }   // [groups]
        if let live = session as? LiveChatSession {   // [diagnostics] read by a reopen that finds a reply missed here
            LeftChatProbe.of(live).screenNote = "following \(following), \(unseen) unseen, \(rows.count) rows"
        }
        if unseen > 0 { AppLog.note("chat", "left with \(unseen) new message(s) below the screen") }   // [diagnostics]
        AppLog.trace("chatui", "close \(logTag): \(rows.count) rows, \(unseen) unseen, following=\(following)")
        // [composer] Leaving the chat ends a strip: a queued message's edit is Cancel (spec §15.5); any other strip closes
        // (an ask's card would stay held otherwise) and what you typed in it stays in the field; [drafts] a draft's or
        // an ask reply's edit keeps its words on the card (`onLeave`).
        endEditStrip(leaving: true)
        session.stopObserving()
        activity.setAttached(false)      // [activity]
        TileMaker.screenClosed(session)  // [dashboard] a New Tile still being made keeps watching
        endLift()
        stopGlide()
        stopStreamGlide()
        stopComposerExpandAnimation(finish: true)
        #if !targetEnvironment(macCatalyst)
        botChatsDrawer?.dismissImmediately()
        #endif
        throttledApply?.invalidate()
        throttledApply = nil
        trimTimer?.invalidate()
        trimTimer = nil
    }

    /// The bar only re-reads a title view's size when the view is installed again. That must never happen from
    /// inside the bar's own layout or constraint pass: a text-size change reaches the title view while
    /// `_UINavigationBarTitleControl` is updating its constraints, and pulling the view out of the bar at that moment
    /// makes UIKit activate a constraint against a view that is no longer in the bar (NSGenericException, the
    /// Large <-> Extra Large crash). This also happens when a modal `UINavigationController` (such as a goal or task
    /// sheet) or a cold-launch stack enters a window whose Dynamic Type category differs from off-window defaults:
    /// the bar enters the window and lays out `_UINavigationBarTitleControl` while `viewIfLoaded?.window` is still
    /// `nil`. So only size synchronously before the title view belongs to any bar or navigation controller; once in
    /// one, reinstall on the next turn of the main run loop, once, however many callers asked.
    private func sizeTitle() {
        let size = titleView.intrinsicContentSize
        guard titleInBar else {
            titleView.frame.size = size
            putTitleInBar()
            installedTitleSize = size
            return
        }
        guard size != installedTitleSize else { return }
        if titleView.superview == nil, titleView.window == nil, navigationController == nil {
            installedTitleSize = size
            titleView.frame.size = size
            return
        }
        guard !titleReinstallQueued else { return }
        titleReinstallQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.titleReinstallQueued = false
            guard self.titleInBar else { return }
            let size = self.titleView.intrinsicContentSize
            guard size != self.installedTitleSize else { return }
            self.installedTitleSize = size
            self.titleView.frame.size = size
            self.takeTitleDown()
            self.putTitleInBar()
            self.titleReinstalls += 1
        }
    }
    /// [m9/ipad] Moved between panes, the bar the chat left can take the title view down after the new bar put it up
    /// (stress test 2026-10-28, Mac: one pane and back to two, and the chat's bar had no title). Once both bars have
    /// laid out, a title view out of the window goes back in.
    private func reclaimTitle() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.view.window != nil, self.titleInBar, self.titleView.window == nil else { return }
            AppLog.note("screen", "chat title put back after a move between panes")
            self.takeTitleDown()
            self.putTitleInBar()
        }
    }
    /// The face, the name and its status line sit in the middle of the bar, on the Mac as on the iPhone. (The Mac led
    /// the bar with them from the layout study of 2026-11-03 until the owner saw it in Mac 915, 2026-11-09: "This
    /// looks odd left aligned. It's centered on iOS".)
    private var titleInBar: Bool { navigationItem.titleView === titleView }
    private func putTitleInBar() { navigationItem.titleView = titleView }
    private func takeTitleDown() { navigationItem.titleView = nil }
    private var installedTitleSize: CGSize = .zero
    private var titleReinstallQueued = false
    /// How many times a changed title size was installed again (tests read it).
    private(set) var titleReinstalls = 0

    #if targetEnvironment(macCatalyst)
    /// [mac-layout] ◨ at the bar's trailing end: the inspector shown or hidden (⌘I).
    private func makeInspectorButton() -> UIBarButtonItem {
        let item = UIBarButtonItem(image: Self.headerImage("sidebar.trailing"), primaryAction: UIAction { [weak self] _ in
            guard let self else { return }
            if let inspector = MacInspector.beside(self) { inspector.toggle() } else { self.menus?.perform(.info) }
        })
        item.accessibilityLabel = "Inspector"
        item.accessibilityIdentifier = "chat.inspector"
        return item
    }

    /// [browser-dock] Globe button beside the inspector: toggles the unified Browser pane beside chat (⌥⌘B).
    private func makeInAppBrowserButton() -> UIBarButtonItem {
        let item = UIBarButtonItem(image: Self.headerImage("globe"), primaryAction: UIAction { [weak self] _ in
            self?.onToggleInAppBrowser?()
        })
        item.accessibilityLabel = "Browser"
        item.accessibilityIdentifier = "chat.in-app-browser"
        if isInAppBrowserOpen?() == true { item.tintColor = ChatPalette.tint }
        return item
    }
    #endif

    /// The bar's ⋯, where Share and Delete Chat were picked: their sheet and question point at it. [mac] Mac polish #82:
    /// the Mac's bar puts the Inspector button first, so `rightBarButtonItem` was that, not the ⋯.
    var moreBarItem: UIBarButtonItem? {
        navigationItem.rightBarButtonItems?.first { $0.accessibilityIdentifier == "chat.more" } ?? navigationItem.rightBarButtonItem
    }

    /// [Mac AAA 2026-11-16] A bar button's symbol. On the Mac it follows UI Scale (View › Make Text Bigger) like the
    /// title beside it; at 100 % (and on the iPhone) it is the bar's own size, untouched.
    static func barImage(_ name: String) -> UIImage? {
        let chrome = ChatTitleView.macChrome
        guard chrome != 1 else { return UIImage(systemName: name) }
        return UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: (17 * chrome).rounded()))
    }
    /// [chat-header-flat] The chat header's trailing glyphs. On the Mac they are plain bar glyphs (no capsule: owner
    /// 2026-12-07, "need to not have that weird background … should be more flat"), a size under the bar's own so they
    /// read lighter than the bot's name; they still follow UI Scale. The iPhone keeps `barImage`.
    /// [mac-polish-1209] `15 * max(1, macChrome)` threw away the Mac idiom's 0.77, so at 100 % the ⋯ and ◨ drew a
    /// size over the bar's other glyphs (about 23 × 18 px, louder than the bot's name). They take the one chrome glyph
    /// size (`MacGlyph.bar`, a whole 14 pt at 100 %, following UI Scale) at the medium scale, in both looks.
    static func headerImage(_ name: String) -> UIImage? {
        #if targetEnvironment(macCatalyst)
        let config = MacGlyph.bar(weight: .regular).applying(UIImage.SymbolConfiguration(scale: .medium))
        return UIImage(systemName: name, withConfiguration: config)
        #else
        return barImage(name)
        #endif
    }
    #if targetEnvironment(macCatalyst)
    /// [mac-polish-1209] The chat header's glyph ink on the Mac, both looks: the theme's secondary label.
    static var headerInk: UIColor { HQPalette.label2 }
    #endif
    /// The UI Scale the bar's buttons were made at (`themeWatch` makes them again when it changes).
    private var barButtonsChrome: CGFloat = 1

    private func updateMoreButton() {
        guard isViewLoaded else { return }
        barButtonsChrome = ChatTitleView.macChrome
        titleView.crumbMenu = moreMenu   // [openclaw-chat] the Mac's breadcrumb hangs the chat's menu from the chat's name
        let ocTrailing = openClawTrailingItem.map { [$0] } ?? []
        if let ocLeading = openClawLeadingItem {
            navigationItem.leftBarButtonItem = ocLeading
        }
        if let moreMenu {
            let item = UIBarButtonItem(image: Self.headerImage("ellipsis"), menu: moreMenu)
            item.accessibilityLabel = session is ChatRoomSurface ? "Group chat actions" : "Chat Actions"   // [groups]
            item.accessibilityIdentifier = "chat.more"
            // [settings] File Browser on, and this chat has a folder: Files sits beside the ⋯ (3x-settings §12).
            let items = showsFilesButton ? [item, makeFilesButton()] : [item]
            filesButtonShown = showsFilesButton
            #if targetEnvironment(macCatalyst)
            readAloudButtonShown = showsReadAloudButton
            let browserItem = onToggleInAppBrowser != nil ? [makeInAppBrowserButton()] : []
            let readAloudItem = readAloudButtonShown ? [makeReadAloudButton()] : []
            let headerItems = [makeInspectorButton()] + browserItem + items + readAloudItem
            // [mac-polish-1209] The header's own glyphs read in the secondary ink in both looks (the iOS look drew
            // them in full white, louder than the bot's name; only the Desktop Look's bar tint quietened them). Set
            // before they join the bar, so the Desktop Look's resize leaves them at `headerImage`'s size. An item
            // with its own tint (the open Browser's accent) keeps it. Still flat glyphs, no plate.
            for headerItem in headerItems where headerItem.tintColor == nil { headerItem.tintColor = Self.headerInk }
            navigationItem.rightBarButtonItems = [headerItems[0]] + browserItem + items + ocTrailing + readAloudItem
            tipHeader()
            #else
            navigationItem.rightBarButtonItems = items + ocTrailing
            #endif
        } else {
            navigationItem.rightBarButtonItems = ocTrailing.isEmpty ? nil : ocTrailing
            filesButtonShown = false
            #if targetEnvironment(macCatalyst)
            readAloudButtonShown = false
            #endif
        }
    }

    /// Places `jumpButton` horizontally centred above the composer/dock when nothing occupies the centre space, or
    /// paired beside the lowest centred bubble that fits on one line — matching its visible height and centring the
    /// `[ bubble ] + gap + [ jump ]` pair as one combined entity while `jumpButton.isShown` is true (leaving the bubble
    /// dead-centred when the jump button is hidden). Steps above all bubbles centred if the pair doesn't fit.
    @discardableResult
    func placeJumpButton() -> Bool {
        guard isViewLoaded, let jumpBottom else { return false }
        let safe = view.bounds.inset(by: view.safeAreaInsets)
        let column = columnGuide.layoutFrame.width > 1 ? columnGuide.layoutFrame : safe
        guard column.width > 1 else { return false }
        let centerX = column.midX
        let minLeadingX: CGFloat
        let maxTrailingX: CGFloat
        if DeviceWord.isMac, let box = composer.macBoxFrame {
            let boxInView = composer.convert(box, to: view)
            minLeadingX = boxInView.minX
            maxTrailingX = boxInView.maxX
        } else {
            minLeadingX = column.minX + ChatMetrics.jumpTrailing
            maxTrailingX = column.maxX - ChatMetrics.jumpTrailing
        }
        let memoTop = voice.notice.frame.minY > 0 ? voice.notice.frame.minY : bottomChromeTop
        let circleInset = jumpCircleInset
        let jumpW = jumpButton.preferredWidth
        let jumpH = jumpButton.preferredHeight

        var floorAboveNotice: CGFloat = 0
        var bubbles: [JumpButtonLayout.Bubble] = []

        if let roomTop = roomChrome?.fullWidthDockTop(in: view), memoTop > 0 {
            floorAboveNotice = max(floorAboveNotice, max(0, memoTop - roomTop))
        }
        if let paused = roomChrome?.pausedCapsuleFrame(in: view), memoTop > 0 {
            bubbles.append(JumpButtonLayout.Bubble(
                id: .roomPaused,
                naturalCenterX: paused.midX,
                width: paused.width,
                bottomAboveNotice: max(0, memoTop - paused.maxY),
                height: paused.height,
                visualHeight: paused.height,
                topAboveNotice: max(0, memoTop - paused.minY)
            ))
        }
        if let cont = roomChrome?.continueCapsuleFrame(in: view), memoTop > 0 {
            bubbles.append(JumpButtonLayout.Bubble(
                id: .roomContinue,
                naturalCenterX: cont.midX,
                width: cont.width,
                bottomAboveNotice: max(0, memoTop - cont.maxY),
                height: cont.height,
                visualHeight: cont.height,
                topAboveNotice: max(0, memoTop - cont.minY)
            ))
        }

        let shelfH = activity.shelfHeightValue
        let shelfGap = activity.currentShelfGap
        if activity.shelf.hasActivity, shelfH > 0.5 {
            if activity.shelf.expanded || activity.shelf.showsCallNotice {
                floorAboveNotice = max(floorAboveNotice, shelfGap + shelfH)
            } else {
                let shelfW = activity.currentShelfWidth
                let pillW = activity.shelf.collapsedWidth(for: shelfW)
                let shelfCenterX = activity.shelf.frame.width > 1 ? activity.shelf.frame.midX : centerX
                let pillVisualH = max(dp(32), shelfH - 2 * ActivityShelfView.pillMargin)
                let topOffset = shelfGap + shelfH - (DeviceWord.isMac ? ActivityShelfView.pillMargin : 0)
                bubbles.append(JumpButtonLayout.Bubble(
                    id: .activityShelf,
                    naturalCenterX: shelfCenterX,
                    width: pillW,
                    bottomAboveNotice: shelfGap,
                    height: shelfH,
                    visualHeight: pillVisualH,
                    topAboveNotice: topOffset
                ))
            }
        }

        if let chip = promptChip, !chip.isHidden, chip.alpha > 0.01 {
            let chipW: CGFloat
            let chipH: CGFloat
            let bottomOffset: CGFloat
            if chip.frame.width > 1, chip.frame.height > 1 {
                chipW = chip.frame.width
                chipH = chip.frame.height
                bottomOffset = memoTop > 0 ? max(0, memoTop - chip.frame.maxY) : (shelfH > 0.5 ? shelfGap + shelfH + (dp(8) - ActivityShelfView.gap) : dp(8))
            } else {
                let fit = chip.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
                chipW = min(dp(256), min(max(0, view.bounds.width - dp(32)), ceil(fit.width)))
                chipH = max(dp(34), ceil(fit.height))
                bottomOffset = shelfH > 0.5 ? shelfGap + shelfH + (dp(8) - ActivityShelfView.gap) : dp(8)
            }
            bubbles.append(JumpButtonLayout.Bubble(
                id: .promptChip,
                naturalCenterX: view.bounds.midX,
                width: chipW,
                bottomAboveNotice: bottomOffset,
                height: chipH,
                visualHeight: chipH,
                topAboveNotice: bottomOffset + chipH
            ))
        }

        if let strip = voice.readAloudStripFrame, memoTop > 0 {
            bubbles.append(JumpButtonLayout.Bubble(
                id: .readAloudStrip,
                naturalCenterX: strip.midX,
                width: strip.width,
                bottomAboveNotice: max(0, memoTop - strip.maxY),
                height: strip.height,
                visualHeight: strip.height,
                topAboveNotice: max(0, memoTop - strip.minY)
            ))
        }

        if TalkAwayPill.isShowing, view.window != nil, memoTop > 0 {
            let pillInWindow = TalkAwayPill.naturalFrameInWindow
            if !pillInWindow.isNull {
                let pill = view.convert(pillInWindow, from: nil)
                if pill.maxX > centerX - jumpW / 2 - dp(8), pill.minX < centerX + jumpW / 2 + dp(8), pill.maxY <= memoTop + 2 {
                    bubbles.append(JumpButtonLayout.Bubble(
                        id: .talkAwayPill,
                        naturalCenterX: pill.midX,
                        width: pill.width,
                        bottomAboveNotice: max(0, memoTop - pill.maxY),
                        height: pill.height,
                        visualHeight: pill.height,
                        topAboveNotice: max(0, memoTop - pill.minY)
                    ))
                }
            }
        }

        if let caption = voice.talkCaptionFrame, memoTop > 0, bubbles.isEmpty {
            floorAboveNotice = max(floorAboveNotice, max(0, memoTop - caption.minY))
        }

        let soloGap: CGFloat = DeviceWord.isMac ? ChatMetrics.macFloatGap - circleInset : ChatMetrics.jumpAboveComposer
        let aboveBubbleGap: CGFloat = DeviceWord.isMac ? ChatMetrics.macFloatGap - circleInset : dp(8)
        let minBottomMargin: CGFloat = DeviceWord.isMac ? 2 : 4

        let result = JumpButtonLayout.solve(
            columnCenterX: centerX,
            minLeadingX: minLeadingX,
            maxTrailingX: maxTrailingX,
            jumpWidth: jumpW,
            jumpHeight: jumpH,
            defaultCircleInset: circleInset,
            isCapsule: jumpButton.mode.isCapsule,
            jumpShown: jumpButton.isShown,
            soloBottomGap: soloGap,
            aboveBubbleGap: aboveBubbleGap,
            minBottomMargin: minBottomMargin,
            floorAboveNotice: floorAboveNotice,
            bubbles: bubbles
        )

        var changed = false
        if jumpButton.matchedVisualHeight != result.matchedVisualHeight {
            jumpButton.matchedVisualHeight = result.matchedVisualHeight
            changed = true
        }
        if abs(jumpCenterX.constant - result.centerXOffset) > 0.5 {
            jumpCenterX.constant = result.centerXOffset
            changed = true
        }
        let bottomConstant = -result.bottomAboveNotice
        if abs(jumpBottom.constant - bottomConstant) > 0.5 {
            jumpBottom.constant = bottomConstant
            changed = true
        }

        let shelfShift: CGFloat = result.pairedBubbleID == .activityShelf ? result.pairedBubbleShiftX : 0
        if abs(activity.shelf.pillCenterOffset - shelfShift) > 0.25 {
            activity.shelf.pillCenterOffset = shelfShift
            changed = true
        }
        let chipShift: CGFloat = result.pairedBubbleID == .promptChip ? result.pairedBubbleShiftX : 0
        if let promptChipCenterX, abs(promptChipCenterX.constant - chipShift) > 0.25 {
            promptChipCenterX.constant = chipShift
            changed = true
        }
        let readAloudShift: CGFloat = result.pairedBubbleID == .readAloudStrip ? result.pairedBubbleShiftX : 0
        voice.setReadAloudCenterOffset(readAloudShift)
        let pausedShift: CGFloat = result.pairedBubbleID == .roomPaused ? result.pairedBubbleShiftX : 0
        let continueShift: CGFloat = result.pairedBubbleID == .roomContinue ? result.pairedBubbleShiftX : 0
        roomChrome?.setCapsuleOffsets(paused: pausedShift, continue: continueShift)
        let talkPillShift: CGFloat = result.pairedBubbleID == .talkAwayPill ? result.pairedBubbleShiftX : 0
        if TalkAwayPill.isShowing {
            TalkAwayPill.setHorizontalOffset(talkPillShift, animated: UIView.inheritedAnimationDuration > 0)
        }

        return changed
    }

    #if targetEnvironment(macCatalyst)
    // MARK: [Mac UI check 2026-11-13] Tool tips in the header (V24)

    /// The header's title, speaker, ⋯, Files and inspector buttons say what they do when the pointer rests on them, as
    /// the sidebar's do. A bar button item has no tool tip of its own and its view carries no name for the window's
    /// tip (`MacToolTips`), so once the bar has laid its buttons out each takes its item's name: the bar's trailing
    /// buttons, from the edge in, are the trailing items in order.
    private func tipHeader(tries: Int = 6) {
        titleView.tip = titleMenu != nil ? nil
            : session is ChatRoomSurface ? "Group Info"
            : (session as? LiveChatSession)?.isBotChat == true ? "Bot Info" : "Chat Info"
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard self.applyHeaderTips() else {
                // The bar may not have laid the new buttons out yet (the speaker joining left all three without a
                // tip): look again shortly, a few times, then leave a bar laid out some other way as it was.
                if tries > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.tipHeader(tries: tries - 1) } }
                return
            }
        }
    }

    /// The bar's trailing buttons, from the edge in (the bar's own private button views).
    private func headerButtons() -> [UIControl]? {
        guard let bar = navigationController?.navigationBar, bar.window != nil else { return nil }
        var buttons: [UIControl] = []
        func walk(_ view: UIView) {
            for sub in view.subviews where !sub.isHidden {
                if let control = sub as? UIControl, NSStringFromClass(type(of: control)) == "_UIButtonBarButton" {
                    buttons.append(control)
                } else {
                    walk(sub)
                }
            }
        }
        walk(bar)
        let middle = titleView.window != nil ? titleView.convert(titleView.bounds, to: bar).maxX : bar.bounds.midX
        return buttons.map { ($0, $0.convert($0.bounds, to: bar).midX) }.filter { $0.1 > middle }
            .sorted { $0.1 > $1.1 }.map(\.0)
    }

    /// Gives each trailing button its item's name; false when the buttons don't match the items (yet).
    @discardableResult
    private func applyHeaderTips() -> Bool {
        guard let items = navigationItem.rightBarButtonItems, !items.isEmpty, let trailing = headerButtons(),
              trailing.count == items.count else { return false }
        for (button, item) in zip(trailing, items) {
            guard let name = item.accessibilityLabel, !name.isEmpty else { continue }
            if button.toolTip != name { button.toolTip = name }
            if button.accessibilityLabel != name { button.accessibilityLabel = name }
        }
        return true
    }

    /// [Mac UI check 2026-11-13] V24, round 3: the bar makes its button views again when the window or the panes change
    /// (one pane and back to two: the base tour's Kanban detour), with no new items, so `updateMoreButton` never ran and
    /// the new views had no tip. Each layout pass checks the views cheaply and names any that lost their tip.
    private var headerRetipQueued = false
    private func keepHeaderTips() {
        guard !headerRetipQueued, navigationItem.rightBarButtonItems?.isEmpty == false else { return }
        headerRetipQueued = true
        // After this pass, once the bar has laid its own buttons out.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.headerRetipQueued = false
            guard let buttons = self.headerButtons(), buttons.contains(where: { ($0.toolTip ?? "").isEmpty }) else { return }
            self.tipHeader(tries: 4)
        }
    }

    // MARK: [mac-audit] Read Replies Aloud in the bar

    // Owner 2026-11-02 (Mac audit #26): once its notice had gone, nothing said Read Replies Aloud was on, and a reply
    // could start speaking out of nowhere. While it is on, a quiet speaker sits beside the ⋯ (with Files, the bar's
    // other "this is on" glyph); its menu says what it is and turns it off. The iPhone has its voice dock for this.

    private var showsReadAloudButton: Bool {
        moreMenu != nil && menus?.slotItems[.readAloud] != nil && TalkController.readsRepliesAloud
    }

    private func makeReadAloudButton() -> UIBarButtonItem {
        let off = UIAction(title: "Stop Reading Replies Aloud", image: UIImage(systemName: "speaker.slash")) { [weak self] _ in
            Haptics.play(.selection)
            TalkController.readsRepliesAloud = false
            self?.showNotice("Read Replies Aloud is off")
        }
        off.accessibilityIdentifier = "chat.readAloud.off"
        let item = UIBarButtonItem(image: Self.headerImage("speaker.wave.2"),
                                   menu: UIMenu(title: "Replies are read aloud", children: [off]))
        item.accessibilityLabel = "Read Replies Aloud is on"
        item.accessibilityIdentifier = "chat.readAloud"
        return item
    }

    /// The switch changed, or this chat's Read Aloud came in: the bar is touched only when the speaker comes or goes.
    func updateReadAloudButton() {
        guard isViewLoaded, showsReadAloudButton != readAloudButtonShown else { return }
        updateMoreButton()
    }
    #endif

    // MARK: [settings] File Browser (docs/spec/3x-settings.md §12)

    private var filesButtonShown = false
    #if targetEnvironment(macCatalyst)
    private var readAloudButtonShown = false
    #endif
    private var filesWatch: [NSObjectProtocol] = []

    /// The switch is on, the chat has a ⋯ with Files in it, and it has a folder to list. Never a dead button.
    private var showsFilesButton: Bool {
        guard moreMenu != nil, menus != nil, !(session is ChatRoomSurface),
              (session as? LiveChatSession)?.client.account.isOpenClaw != true,
              let actions = session as? ChatSessionMoreActions else { return false }
        return FileBrowserPref.showsButton(on: FileBrowserPref.isOn, directory: actions.workingDirectory)
    }

    private func makeFilesButton() -> UIBarButtonItem {
        let item = UIBarButtonItem(image: Self.headerImage("folder"), primaryAction: UIAction { [weak self] _ in
            Haptics.play(.selection)
            self?.menus?.performListAction(.files)
        })
        item.accessibilityLabel = "Files"
        item.accessibilityIdentifier = "chat.files"
        return item
    }

    /// The switch or the chat's folder changed. The bar is touched only when the button comes or goes: handing the
    /// bar new items would close an open ⋯ menu.
    private func updateFilesButton() {
        guard isViewLoaded, showsFilesButton != filesButtonShown else { return }
        updateMoreButton()
    }

    private func watchFileBrowser() {
        guard filesWatch.isEmpty else { return }
        let center = NotificationCenter.default
        filesWatch = [
            center.addObserver(forName: FileBrowserPref.didChange, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateFilesButton() }
            },
            // Any chat's folder: the checks below are cheap and touch the bar only when this chat's answer changed.
            center.addObserver(forName: LiveChatSession.workingDirectoryChanged, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.updateFilesButton()
                    self.onWorkingDirectoryChanged?()
                }
            },
        ]
        #if targetEnvironment(macCatalyst)
        filesWatch.append(center.addObserver(forName: TalkController.readRepliesAloudChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateReadAloudButton() }
        })
        #endif
    }

    /// [talk] An item that keeps the ⋯ menu open changed what the menu shows (Read Replies Aloud's checkmark): the open
    /// menu's rows are redrawn in place. Handing the bar a new item would close the menu. The bar's own control holds
    /// the menu's interaction; with no ⋯ menu open nothing happens (docs/spec/3x-talk.md §7.3).
    func refreshVisibleMoreMenu() {
        guard let bar = navigationController?.navigationBar, let menus else { return }
        func controls(in view: UIView) -> [UIControl] {
            view.subviews.flatMap { child in ((child as? UIControl).map { [$0] } ?? []) + controls(in: child) }
        }
        for control in controls(in: bar) {
            control.contextMenuInteraction?.updateVisibleMenu { [weak menus] current in
                guard current.identifier == ChatMenus.moreMenuIdentifier, let menus else { return current }
                return current.replacingChildren(menus.moreMenuElements())
            }
        }
    }

    /// ⋯ › Share Transcript: the system share sheet with the chat as text.
    func shareTranscript(_ text: String) {
        guard !text.isEmpty else { showNotice("Nothing to share yet."); return }
        let share = UIActivityViewController(activityItems: [text], applicationActivities: nil)
        share.popoverPresentationController?.sourceItem = moreBarItem
        present(share, animated: true)
    }

    /// Empty Return follows the first visible row's Send Now action. Only an explicit Stop and Send can interrupt.
    private func hardwareReturnInEmptyField() {
        guard let queue = session as? ChatQueueing, queue.queueEditingId == nil else { return }
        let server = queue.serverQueuedMessages
        let local = queue.queueCardMessages
        guard let head = server.first ?? local.first, !queue.isQueuedSending(head.id) else { return }
        let rule = EmptyReturn.decide(running: queue.isReplyRunning, waiting: server.count + local.count,
                                      paused: queue.isQueueParked || queue.serverQueueHeld, canAct: !questionWaiting)
        AppLog.note("keys", "return in the empty field: \(rule)")
        switch rule {
        case .nothing: return
        case .sendNext:
            if server.isEmpty, queue.queuedMessages.first?.id == head.id { (session as? ChatQueueResuming)?.sendNextQueued() }
        case .sendNowHead: queueCard.onSendNow?(head.id)
        }
    }

    // MARK: Task progress [openclaw-look]

    /// The gaps of the column docked on the message box, bottom up: the box (or the question dock), Task progress, the
    /// queue card. Each card that shows stands 8 pt above what is under it; a card that is away takes no room. On the
    /// Mac the lowest gap also clears the box's rise.
    private func syncDockGaps() {
        guard queueGap != nil, progressGap != nil, approvalGap != nil else { return }
        let queueShown = !queueCollapsed.isActive, progressShown = !progressCollapsed.isActive
        let approvalShown = !approvalCollapsed.isActive   // the live approval, on top of the column
        let step: CGFloat = DeviceWord.isMac ? -8 : dp(-8)
        let onBox = queueShown || progressShown || approvalShown ? step : 0
        let between = queueShown && progressShown ? step : 0
        let underApproval = approvalShown && (queueShown || progressShown) ? step : 0
        let lowest = onBox - macBoxRise
        if abs(progressGap.constant - lowest) > 0.25 { progressGap.constant = lowest }
        if abs(queueGap.constant - between) > 0.25 { queueGap.constant = between }
        if abs(approvalGap.constant - underApproval) > 0.25 { approvalGap.constant = underApproval }
        if let gap = promptQueueGap, abs(gap.constant - onBox) > 0.25 { gap.constant = onBox }
    }

    /// Something else is up over the message box (a question or an approval in the dock, the reply or edit banner, a
    /// memo recording):
    /// leave the space above the composer to that interaction until it finishes.
    private var progressHeld: Bool {
        promptDock != nil || composer.editBanner != nil || composer.replyBanner != nil || composer.recorderContent != nil || approvalCard.hasContent
    }

    private func syncProgressHeld() {
        guard progressIsHeld != progressHeld else { return }
        updateProgressCard()
    }

    // MARK: The live approval [openclaw-look]

    /// A live approval docks above the message box instead of sitting in the transcript: on an OpenClaw gateway only
    /// (owner 2026-12-08). A Hermes gateway's chat keeps its card in the chat.
    var docksLiveApprovals: Bool {
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "HQDebugDockApprovals") { return true }   // the demo chat, for a look at the card
        #endif
        return (session as? LiveChatSession)?.client.account.isOpenClaw == true
    }

    private func installApprovalCard() {
        approvalCard.isHidden = true
        approvalCard.onButton = { [weak self] id, button in self?.promptsUI?.cardTapped(id, button) }
        approvalCard.onShowAll = { [weak self] id in self?.promptsUI?.showAll(id) }
        approvalCard.expiryLabel = { [weak self] seen in self?.promptsUI?.expiryLabel(firstSeen: seen) ?? "" }
        approvalCard.onResize = { [weak self] in
            guard let self else { return }
            self.view.layoutIfNeeded()
            self.updateInsets()
        }
        view.addSubview(approvalCard)
    }

    /// The approval takes priority over the progress pill. Once answered, it stays in the transcript.
    func setLiveApproval(_ row: ApprovalCardRow?) {
        guard isViewLoaded, approvalCollapsed != nil else { return }
        let changed = approvalCard.update(row)
        let show = approvalCard.hasContent
        guard changed || show == approvalCard.isHidden else { return }
        let animate = view.window != nil && !HQMotion.reduced && UIView.areAnimationsEnabled
        let wasShown = !approvalCollapsed.isActive
        if show && approvalCard.isHidden { approvalCard.alpha = 0; approvalCard.isHidden = false }
        approvalCollapsed.isActive = !show
        if show != wasShown { applyState() }   // the header's "Waiting for your approval" goes while the card shows
        syncDockGaps()
        syncProgressHeld()
        let changes = {
            self.approvalCard.alpha = show ? 1 : 0
            if self.isLoadingView {
                self.view.setNeedsLayout()
            } else {
                self.view.layoutIfNeeded()
            }
        }
        // Only while it is still meant to be away (as the queue card: shown again during the fade-out, it stays).
        let done: (Bool) -> Void = { _ in
            if !show, self.approvalCollapsed.isActive { self.approvalCard.isHidden = true }
            self.updateInsets()
        }
        if animate {
            UIView.animate(withDuration: HQMotion.pane, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction], animations: changes, completion: done)   // motion-ok: `animate` is false under Reduce Motion
        } else {
            changes(); done(true)
        }
        if show, changed { UIAccessibility.post(notification: .layoutChanged, argument: approvalCard) }
    }

    private func installProgressCard() {
        progressCard.isHidden = true
        progressCard.onOpen = { [weak self] in
            guard let self, let store = self.progressStore,
                  store.shownCard != nil, self.presentedViewController == nil else { return }
            Haptics.play(.selection)
            self.present(ChatProgressDetails.make(store: store), animated: true)
        }
        view.addSubview(progressCard)
    }

    /// Starts reading the chat's progress card once the chat has its session key. Only an OpenClaw gateway keeps one:
    /// a Hermes chat never makes the store, so its card stays away.
    private func startProgressStoreIfNeeded() {
        guard let live = session as? LiveChatSession else { return }
        var wanted = live.client.account.isOpenClaw
        #if DEBUG
        if ChatProgressStore.debugOn { wanted = true }
        #endif
        guard wanted else { return }
        let key = live.storedSessionId ?? live.runtimeSessionId
        guard progressStore?.sessionKey != key else { return }
        progressStore?.stop()
        progressStore = nil
        guard let key, !key.isEmpty else { return }
        let store = ChatProgressStore(client: live.client, sessionKey: key, agentId: live.profileParam)
        store.onChange = { [weak self] in self?.updateProgressCard() }
        progressStore = store
        store.start()
    }

    private func updateProgressCard() {
        guard isViewLoaded, progressCollapsed != nil else { return }
        let store = taskProgressStore
        progressIsHeld = progressHeld
        let visible = DeviceWord.isMac || progressIsHeld ? nil : store?.shownCard
        guard progressCard.update(visible) else { return }
        let show = visible != nil
        let animate = view.window != nil && !HQMotion.reduced && UIView.areAnimationsEnabled
        if show && progressCard.isHidden { progressCard.alpha = 0; progressCard.isHidden = false }
        progressCollapsed.isActive = !show
        syncDockGaps()
        let changes = {
            self.progressCard.alpha = show ? 1 : 0
            if self.isLoadingView {
                self.view.setNeedsLayout()
            } else {
                self.view.layoutIfNeeded()
            }
        }
        // Only while it is still meant to be away (as the queue card: shown again during the fade-out, it stays).
        let done: (Bool) -> Void = { _ in
            if !show, self.progressCollapsed.isActive { self.progressCard.isHidden = true }
            self.updateInsets()
        }
        if animate {
            UIView.animate(withDuration: HQMotion.pane, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction], animations: changes, completion: done)   // motion-ok: `animate` is false under Reduce Motion
        } else {
            changes(); done(true)
        }
    }

    private func updateQueueCard() {
        guard let queue = session as? ChatQueueing, isViewLoaded else { return }
        let server = queue.serverQueuedMessages
        let local = queue.queueCardMessages
        let show = !local.isEmpty || !server.isEmpty
        let sending = Set((server + local).lazy.map(\.id).filter { queue.isQueuedSending($0) })
        let changed = queueCard.update(local, parked: queue.isQueueParked, running: queue.isReplyRunning, sending: sending,
                                       editing: queue.queueEditingId, server: server, serverHeld: queue.serverQueueHeld)
        guard changed || show == queueCard.isHidden else { return }
        let animate = view.window != nil && !HQMotion.reduced && UIView.areAnimationsEnabled
        if show && queueCard.isHidden { queueCard.alpha = 0; queueCard.isHidden = false }
        queueCollapsed.isActive = !show
        syncDockGaps()   // [questions] the queue card sits 8 pt above the dock too (Q13)
        let changes = {
            self.queueCard.alpha = show ? 1 : 0
            if self.isLoadingView {
                self.view.setNeedsLayout()
            } else {
                self.view.layoutIfNeeded()
            }
        }
        // Only while it is still meant to be away: a queued message shown during the fade-out (a chat opening as a
        // reply starts, then a send) was hidden again by this completion, its card gone with a message waiting.
        let done: (Bool) -> Void = { _ in if !show, self.queueCollapsed.isActive { self.queueCard.isHidden = true; self.updateInsets() } }
        if animate {
            UIView.animate(withDuration: HQMotion.pane, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction], animations: changes, completion: done)   // motion-ok: `animate` is false under Reduce Motion
        } else {
            changes(); done(true)
        }
    }

    /// [edge-fade-height] How far down the top soft edge reaches: the bar's foot, or past the status capsule while one shows.
    private func updateTopEdgeReach() {
        // [refine 2026-12-08] On the Mac the status capsule is its own opaque plate, so the edge never runs on past
        // it: it ends at the bar's foot whether a status shows or not.
        let macSoft = DeviceWord.isMac && !Theme.isDesktop
        let hardTop = Theme.isDesktop && !ocLookChat   // [openclaw-look] the OpenClaw chat keeps the soft fade
        var edge = statusPill.text == nil || macSoft ? Self.topEdgeBelowStatus(hardTop: hardTop) : Self.topEdgeBelowShownStatus(hardTop: hardTop)
        // [openclaw-look] The OpenClaw chat's page-coloured top runs out over `ocTopEdgeTail` under the bar's foot
        // (`ChatEdgeStandIn.pageBarTail`), or under the status capsule while one shows.
        if ocLookChat {
            edge += Self.ocTopEdgeTail - (statusPill.text == nil ? Self.topEdgeTail : Self.topEdgeBelowShownStatus(hardTop: false))
        }
        #if !targetEnvironment(macCatalyst)
        edgeStandIn.pageBarTail = ocLookChat ? Self.ocTopEdgeTail : 0
        #endif
        if let topEdgeBottom, topEdgeBottom.constant != edge { topEdgeBottom.constant = edge }
    }

    /// The system's soft edge reaches about 40 pt above the composer, so the newest bubble, resting 8 pt above it, sat
    /// in the blur at rest in every chat (verification round 2). Nothing is under the composer while the list follows
    /// its newest end (a streaming reply's glide included, so the edge doesn't blink with each delta), so the edge
    /// shows only once the reader has moved away or a held reply runs on under it.
    /// [desktop-frost] The chat's look-dependent chrome. The chat keeps the system's soft edges in both looks (main,
    /// 2026-10-18); in the Desktop Look its bar stays clear over them (the look's other bars are frosted, ThemeChrome;
    /// on the Mac the chat's is frosted too, mac-audit #5)
    /// and the jump is a flat round button (the glass circle off the look, same place).
    #if targetEnvironment(macCatalyst)
    /// The Desktop Look's chat bar on the Mac: the look's frost, [portal] and in Portal the stage's own fill down to a
    /// hairline, not the look's lighter band (`DesktopFrost.portalChatBar`).
    private func macDesktopBar() -> UINavigationBarAppearance {
        let bar = ThemeChrome.solidBar(frosted: true)
        if ThemeTable.portalDesktop { DesktopFrost.portalChatBar(bar) }
        return bar
    }
    #endif

    private func applyChatLook() {
        let desktop = Theme.isDesktop
        keysGaps.forEach { $0.constant = -ChatMetrics.composerBottomUp }
        jumpButton.applyLook()
        jumpWidth.constant = jumpButton.preferredWidth
        jumpHeight.constant = jumpButton.preferredHeight
        placeJumpButton()
        statusPillTop.constant = ChatMetrics.statusPillTop + macTitleOverhang
        updateTopEdgeReach()
        var clear: UINavigationBarAppearance? = desktop ? ThemeChrome.solidBar() : nil
        #if !targetEnvironment(macCatalyst)
        updateMobileTopEdgeLook()
        // [openclaw-look] The OpenClaw chat's ‹ and ⋯ on round discs in the bar's ink (chat.html's `.navbtn`), drawn
        // only while the look is on (`OCLookBar.active`); its bar stays clear over the soft fade.
        let round = isOpenClawChat
        if OCLookBar.isRound(navigationItem) != round {
            OCLookBar.setRound(navigationItem, round)
            navigationController?.navigationBar.setNeedsLayout()
        }
        if let clear, ocLookChat { clear.titleTextAttributes[.foregroundColor] = OCLookBar.ink }
        #endif
        #if targetEnvironment(macCatalyst)
        // [mac-audit #5] Owner 2026-11-02: in the Desktop Look the chat's bar showed the list pane's band (and a
        // hairline) only until the sidebar folded or the window was resized, then went flat until the chat was opened
        // again. The band was the system's top edge effect over the still edge host, which the Mac fades out for good
        // after the host's first size change (nothing scrolls it, so nothing brings it back). The chat takes the list
        // pane's own bar instead (the look's frost, no hairline, `ListBarAppearance`), and that edge stays off.
        edgeHost.topEdgeEffect.isHidden = true   // [Mac AAA 2026-11-17] in both looks (see `viewDidLoad`'s still view)
        // [refine 2026-12-09] Match iOS's hard-line frosted backdrop (`hard = true`, `showsHairline = true`, unmasked
        // `.systemThinMaterial` `nativeSheet`) so scrolling messages blur cleanly behind the bar with a crisp bottom
        // edge. The Desktop Look's frosted nav bar needs none.
        edgeStandIn.hard = true
        edgeStandIn.showsHairline = true
        edgeStandIn.keeps = true
        edgeStandIn.isHidden = desktop
        view.setNeedsLayout()   // The transcript clip follows the header appearance.
        if desktop {
            clear = macDesktopBar()
            // [mac-ui-audit] When the session strip sits directly under the bar in Hermes Look, the strip draws the
            // one horizontal rule at its foot (aligned with the inspector's rule); hide the bar's own rule so two
            // parallel lines don't stack.
            if visibleSessionStripHeight > 0 { clear?.shadowColor = .clear }
        }
        // [mac] Stress test 2026-10-28 #57 (round 2): in the iOS look the chat pane's bar drew a hairline under it and
        // the list pane's bar beside it none. The system's own bar, without its line, so the two pane headers match.
        if !desktop {
            // [Mac AAA 2026-11-16] Chosen by the chat (`updateTopBand`), not left to the system's guess: the system's
            // own background showed its frosted band (ending in a line at the bar's foot) in some short chats with
            // nothing under the bar and not in others, as it judged the flipped list's edge.
            topBandCleared = false
            updateTopBand()
            return
        }
        #endif
        navigationItem.standardAppearance = clear
        navigationItem.scrollEdgeAppearance = clear
        navigationItem.compactAppearance = clear
        navigationItem.compactScrollEdgeAppearance = clear
        updatePortalDockFade()
        if viewIfLoaded?.window != nil { updateInsets() }
    }

    #if !targetEnvironment(macCatalyst)
    /// [desktop-hard-edge] Owner 2026-11-15: the Desktop Look's chat top on the iPhone as on the Mac (Mac 1009,
    /// its frosted bar): the hard edge, a frosted band cut off on a straight line, instead of the soft fade. The Native look
    /// keeps the soft fade ([chat-soft-edge]), except when a bot chat's extra-chats strip is active at the top — then
    /// the top banner becomes the same solid translucent sheet so the extra chats live cleanly inside it.
    /// [openclaw-look] Never in the OpenClaw Look's chat, strip or not: its page-coloured top (`pageBarTail`) runs
    /// whole down past the strip to the status row and fades out under it, so the chats strip stands on the page as
    /// the bar does (the frosted `barSurface` band with its hairline was the band chat.html asks to lose).
    private var usesHardTopBanner: Bool {
        guard !ocLookChat else { return false }
        return Theme.isDesktop || (topAccessory as? SessionStripController)?.hasBanner == true
    }

    private func updateMobileTopEdgeLook() {
        let desktop = Theme.isDesktop && !ocLookChat
        let hardTop = usesHardTopBanner
        portalDock.isHidden = !ComposerView.portalCard   // [portal]
        updateBottomEdge()
        let edgeStyle: UIScrollEdgeEffect.Style = desktop ? .hard : .soft
        if edgeHost.topEdgeEffect.style != edgeStyle { edgeHost.topEdgeEffect.style = edgeStyle }
        edgeStandIn.hard = hardTop
        edgeStandIn.showsHairline = hardTop
        // [edge-fade-height] The iOS look's top fade is the stand-in, which ends where the top edge element does; the
        // system's soft edge ran ~30 pt further down (owner 2026-11-17, "goes down too far").
        // [Mac AAA rest 2026-11-17] In Desktop Look it stays over the system's hard edge (`DesktopFrost.barTintAlpha`);
        // in Native mode with the extra-chats banner, `edgeStandIn` is the sole frosted sheet (`edgeHost.topEdgeEffect`
        // stays hidden so there is no double-blur seam or 10 pt overhang below the hairline).
        edgeStandIn.keeps = true
        if standInToBar.isActive != hardTop {
            NSLayoutConstraint.deactivate([hardTop ? standInToElement : standInToBar])
            NSLayoutConstraint.activate([hardTop ? standInToBar : standInToElement])
        }
        if edgeHost.topEdgeEffect.isHidden != !desktop { edgeHost.topEdgeEffect.isHidden = !desktop }
        if desktop, chatAppeared { edgeStandIn.handOver() }
    }
    #endif

    #if targetEnvironment(macCatalyst)
    /// [soft-chat-bar] The iOS look's chat bar on the Mac is clear: no frost, no line. Until 2026-11-28 it took a light
    /// frost ending in the panes' line whenever a message ran under it ([Mac AAA 2026-11-16]), which is nearly always,
    /// so the chat's header read as a grey slab beside the list pane's plain one (the owner: "looks a little out of
    /// place"). Since 2026-12-08 the rows run on under it, seen through the soft edge (`edgeStandIn`), and the other-chats strip
    /// under it stays clear down to its own bottom rule. False: not set yet.
    private var topBandCleared = false
    private static let barClear: UINavigationBarAppearance = {
        let clear = UINavigationBarAppearance()
        clear.configureWithTransparentBackground()
        clear.shadowColor = .clear
        return clear
    }()

    private func updateTopBand() {
        guard isViewLoaded, !Theme.isDesktop, !topBandCleared else { return }
        topBandCleared = true
        let look = Self.barClear
        navigationItem.standardAppearance = look
        navigationItem.scrollEdgeAppearance = look
        navigationItem.compactAppearance = look
        navigationItem.compactScrollEdgeAppearance = look
    }
    #endif

    private func updateBottomEdge() {
        guard isViewLoaded else { return }
        #if targetEnvironment(macCatalyst)
        updateTopBand()
        #endif
        let under = tableView.contentOffset.y - minOffset - ChatMetrics.composerContentGap > 0.5
        // The Mac field floats over the rows and supplies its own surface.
        // [portal] Nor under the desktop's card, which stands on the stage itself (`portalDock`).
        let hide = (following && glideLink == nil) || !under || DeviceWord.isMac || ComposerView.portalCard
        guard edgeHost.bottomEdgeEffect.isHidden != hide else { return }
        if Self.traceScroll { print("[Scroll] bottom edge \(hide ? "hidden" : "shown")") }
        if view.window != nil && !HQMotion.reduced && UIView.areAnimationsEnabled {
            UIView.animate(withDuration: HQMotion.fade, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                self.edgeHost.bottomEdgeEffect.isHidden = hide
            }
        } else {
            edgeHost.bottomEdgeEffect.isHidden = hide
        }
    }

    /// Distance from the newest end within which opening the keyboard for the composer snaps cleanly to the bottom
    /// (for example when only the 44 pt actions row or minor interactive-dismiss drift sits below the fold).
    private static let composerKeyboardBottomSnap: CGFloat = MacIdiom.pt(80)

    /// True when the keyboard belongs to the chat's bottom input (composer, verification-code banner, or question dock),
    /// not to Find, an activity card's Steer field, or a lead editor.
    private var composerOwnsKeyboard: Bool {
        if composer.textView.isFirstResponder { return true }
        if let banner = composer.editBanner, Self.firstResponder(in: banner) != nil { return true }
        if let dock = promptDock, Self.firstResponder(in: dock) != nil { return true }
        return false
    }

    /// Returns the transcript to following the newest end and clears any held reply anchor or unseen count.
    private func resumeFollowing() {
        if streamTarget != nil { stopStreamGlide() }
        following = true
        holdingAnchor = false
        anchorMessageId = nil
        unseen = 0
        jumpButton.setCount(0)
    }

    private func updateInsets() {
        let bottomChromeReady = promptDock.map { $0.bounds.height > 0 } ?? (composer.bounds.height > 0)
        guard view.bounds.height > 0, bottomChromeReady else { return }
        let dockTop = transcriptBottom   // [questions] composer or dock, queue card, prompt chip; VOICE memo notice; [activity] shelf
        let dockBottom = max(0, view.bounds.maxY - dockTop) + ChatMetrics.composerContentGap
        // [Mac AAA 2026-11-17] The Find bar standing in the empty status line's place (`findGap`) takes that much less.
        let findRoom = findInset > 0 && findGap < 0 ? max(0, findInset + findGap) : findInset
        let top = max(view.safeAreaInsets.top + macTitleOverhang + ChatMetrics.statusLineHeight - dp(4) + ChatMetrics.transcriptTopGap + findRoom,
                      earlierRoom)
        let viewport = max(0, tableView.bounds.height - dockBottom - top)
        let slack = PortalTranscript.topAnchorSlack(portal: ThemeTable.portalDesktop, hasLead: lead != nil, hasRows: !rows.isEmpty,
                                                    contentHeight: tableView.contentSize.height, viewportHeight: viewport)
        let bottom = dockBottom + slack
        portalTopSlack = slack
        let old = tableView.contentInset
        // The scroll bar runs the whole height the rows can show in: down behind the composer to the screen's bottom
        // edge (above the home indicator), or to the keys when they're up. Owner 2026-11-01: ended at the composer's
        // top, it never reached the bottom with the chat at its newest end.
        let keysTop: CGFloat
        if !DeviceWord.isMac && view.window != nil && keyboardBottomActive {
            let kf = view.keyboardLayoutGuide.layoutFrame
            keysTop = kf.width > 0 ? kf.minY : view.bounds.maxY
        } else {
            keysTop = view.bounds.maxY
        }
        let barBottom = max(view.safeAreaInsets.bottom, view.bounds.maxY - keysTop)
        let bar = UIEdgeInsets(top: barBottom, left: 0, bottom: top - dp(12), right: 0)
        if tableView.verticalScrollIndicatorInsets != bar { tableView.verticalScrollIndicatorInsets = bar }
        guard abs(old.top - bottom) > 0.25 || abs(topInset - top) > 0.25 else { return }
        #if DEBUG
        activity.motionProbe?.note(String(format: "insets %.1f -> %.1f dockTop=%.1f composer=%.1f dock=%.1f queue=%@ anim=%.2f following=%d anchor=%d hold=%d glide=%d stream=%d lift=%d",
                                          old.top, bottom, dockTop, composer.frame.minY, promptDock?.frame.minY ?? -1,
                                          queueCard.isHidden ? "-" : String(format: "%.1f", queueCard.frame.minY),
                                          UIView.inheritedAnimationDuration, following ? 1 : 0, anchorMessageId != nil ? 1 : 0,
                                          holdingAnchor ? 1 : 0, glideLink != nil ? 1 : 0, streamLink != nil ? 1 : 0, lift != nil ? 1 : 0))
        #endif
        let offset = tableView.contentOffset.y
        let oldDistanceFromBottom = offset + old.top
        topInset = top
        let wasUpdatingInsets = updatingInsets
        updatingInsets = true
        defer {
            updatingInsets = wasUpdatingInsets
            updateJumpButton()
        }
        tableView.contentInset = UIEdgeInsets(top: bottom, left: 0, bottom: top + glideHeadroom, right: 0)
        defer { landOnReplyIfAsked() }   // [notify] the bar changed height (a task rolled up): the reply's top again
        // [tasks] The keys came for a field in the lead (it shows), or the page holds the lead's top.
        defer { if lead != nil { if leadPinEnded { revealLeadField(animated: false) } else { layoutLead() } } }
        // The jump glide reads the live end every frame; during an interactive keyboard dismissal the finger owns
        // the offset (the content stays under it); a held reply stays where it is (spec 06 §4.3, §5.3).
        if glideLink != nil || tableView.isTracking || lift?.drivesOffset == true { return }
        let bottomGrowing = bottom > old.top + 0.5
        if bottomGrowing && composerOwnsKeyboard {
            endLanding()
            leadPinEnded = true
            if !following, !holdingAnchor, !activity.shelfChanging, oldDistanceFromBottom <= Self.composerKeyboardBottomSnap {
                resumeFollowing()
            }
        }
        if holdingAnchor && !following {
            // If shrinking the bottom inset (e.g. closing the keyboard) brought the held offset back to the newest
            // end, the whole reply now fits on screen: resume following so a later keyboard open moves the chat up.
            if (streamTarget ?? offset) <= -bottom + dp(2) {
                tableView.contentOffset.y = -bottom
                stopStreamGlide()
                resumeFollowing()
            }
            return
        }
        if activity.shelfChanging && !following { return }      // [activity] a chip came or went: rows on screen stay put
        if Self.traceScroll {
            print(String(format: "[Scroll] insets bottom %.1f -> %.1f top %.1f -> %.1f following=%d glide=%d", old.top, bottom, old.bottom, top,
                         following ? 1 : 0, streamLink != nil ? 1 : 0))
        }
        if tableView.isDecelerating && (following || bottomGrowing) {
            UIView.performWithoutAnimation { tableView.setContentOffset(tableView.contentOffset, animated: false) }
        }
        if following {
            if streamLink != nil, streamTarget == nil, UIView.inheritedAnimationDuration == 0 {
                // Verify round 2: a dock that changed size at once (the recorder closing, a card leaving) under a glide
                // toward the newest end: the glide carries on from the new end. Stopping it here snapped the rows to the
                // end for a frame and the next update started a new glide from below (the memo bubble's restarts). An
                // animated change (the shelf's spring, the keyboard) still carries the rows in its own animation.
                ensureHeadroom(for: -bottom + streamRemaining)
                tableView.contentOffset.y = -bottom + streamRemaining
            } else {
                tableView.contentOffset.y = -bottom
                stopStreamGlide()
            }
        } else {
            // Keep what sits just above the composer where it is, clamped to valid scroll bounds.
            let maxOffset = max(-bottom, tableView.contentSize.height + top - tableView.bounds.height)
            let target = min(maxOffset, max(-bottom, offset - (bottom - old.top)))
            if bottom < old.top - 0.5, target <= -bottom + dp(2) {
                if tableView.isDecelerating {
                    UIView.performWithoutAnimation { tableView.setContentOffset(tableView.contentOffset, animated: false) }
                }
                tableView.contentOffset.y = -bottom
                resumeFollowing()
            } else {
                tableView.contentOffset.y = target
            }
        }
    }

    // MARK: Data source

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { rows.count }

    func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
        #if DEBUG
        if Self.traceApply { heightQueries += 1 }
        #endif
        return indexPath.row < layouts.count ? layouts[indexPath.row].height : 0
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        #if DEBUG
        if layouts[indexPath.row].key != nil { noteFirstCell() }
        #endif
        let row = rows[indexPath.row]
        var reuse: String
        switch row.kind {
        case .bubble: reuse = ChatBubbleCell.reuse
        case .phoneResult: reuse = PhoneResultCell.reuse
        case .modelFallback: reuse = ModelFallbackCell.reuse
        case .toolRun, .thought, .backgroundResult: reuse = ChatToolCell.reuse
        case .day, .notice, .caption, .stoppedEarly, .sendState, .slashOutput, .contextLine: reuse = ChatLineCell.reuse
        case .error: reuse = ChatErrorCell.reuse
        case .waiting: reuse = ChatWaitingCell.reuse
        case .actions: reuse = ChatActionsCell.reuse
        case .prompt: reuse = ChatPromptCell.reuse   // [questions]
        case .reactions: reuse = ChatReactionsCell.reuse
        case .thread: reuse = ChatThreadCell.reuse   // [threads]
        case .activity: reuse = ""          // [activity] set below
        }
        if case .activity(let kind) = row.kind { reuse = ActivityCells.reuse(for: kind) }    // [activity]
        let cell = tableView.dequeueReusableCell(withIdentifier: reuse, for: indexPath)
        if cell.alpha < 1 { cell.alpha = 1 }
        let pending = layouts[indexPath.row].key == nil
        cell.contentView.isHidden = pending
        cell.accessibilityElementsHidden = pending
        cell.isUserInteractionEnabled = !pending
        if pending {
            (cell as? ChatBaseCell)?.rowId = row.id
            return cell
        }
        if let chat = cell as? ChatBaseCell {
            chat.delegate = self
            chat.configure(row, layout: layouts[indexPath.row])
        }
        if let bubble = cell as? ChatBubbleCell { bubble.setFind(findController?.highlight(forRow: row.id)) }   // MENUS: Find
        if let chat = cell as? ChatBaseCell { chat.setSpoken(isSpoken(row)) }   // [talk] the reply being read aloud
        return cell
    }

    func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) {
        // A cell hidden as its row was deleted (`apply`) that the table prepared ahead for another row shows again.
        if cell.alpha < 1 { cell.alpha = 1 }
        // A reply taller than the screen draws only the text near it (positioned now, before the first draw).
        if indexPath.row < layouts.count, layouts[indexPath.row].height > tableView.bounds.height {
            (cell as? ChatBaseCell)?.updateWindowRect(in: tableView)
        }
    }

    // [talk] The reply being read aloud is marked in the list (docs/spec/3x-talk.md §7.5): its bubbles carry the bar,
    // its action row shows Stop.
    private func isSpoken(_ row: ChatRow) -> Bool {
        guard case .bubble(let bubble) = row.kind, !bubble.mine else { return false }
        return voice.talkSpokenMessageId == row.messageId
    }

    func talkRefreshSpokenCells() {
        guard isViewLoaded else { return }
        for indexPath in tableView.indexPathsForVisibleRows ?? [] where indexPath.row < rows.count {
            guard let cell = tableView.cellForRow(at: indexPath) as? ChatBaseCell else { continue }
            cell.setSpoken(isSpoken(rows[indexPath.row]))
            (cell as? ChatActionsCell)?.refreshReadAloud()
        }
    }

    /// Lays out upcoming rows' text off the main thread so their cells draw without measuring.
    func tableView(_ tableView: UITableView, prefetchRowsAt indexPaths: [IndexPath]) {
        warm(rows: indexPaths.map(\.row))
    }

    /// Text layouts requested ahead of display (main thread only), so a row is queued once.
    private struct WarmKey: Hashable, Sendable {
        let piece: TextKitPool.Key
        let row: TextLayoutKey?
    }
    private var warmRequested = Set<WarmKey>()
    private var lastWarmRange: ClosedRange<Int>?
    private var lastWarmOffset: CGFloat = 0

    private func warm(rows indices: [Int]) {
        var items: [(WarmKey, NSAttributedString)] = []
        for i in indices where i >= 0 && i < layouts.count {
            guard case .bubble(let b) = layouts[i].content else { continue }
            for block in b.blocks {
                for piece in block.pieces.prefix(4) {
                    let width = piece.wrap ?? block.layoutWidth
                    let key = WarmKey(piece: TextKitPool.Key(id: ObjectIdentifier(piece.text), width: width), row: layouts[i].key)
                    guard TextKitPool.pooled(piece.text, width: width) == nil, warmRequested.insert(key).inserted else { continue }
                    items.append((key, piece.text))
                }
            }
        }
        guard !items.isEmpty else { return }
        let box = UncheckedSendable(items), token = fillToken
        warmQueue.async { [weak self] in
            for (key, text) in box.value {
                if token.value.isCancelled { break }
                _ = TextKitPool.layout(text, width: key.piece.width)
            }
            DispatchQueue.main.async {
                self?.warmRequested.subtract(box.value.map { $0.0 })
                self?.lastWarmRange = nil
            }
        }
    }

    /// Our own look-ahead (the table's prefetch is tuned for finger speeds): the rows within 1.5 screens beyond the
    /// visible ones, in the direction of travel.
    private func warmAhead(towardOlder: Bool) {
        guard let visible = tableView.indexPathsForVisibleRows, let lo = visible.map(\.row).min(),
              let hi = visible.map(\.row).max() else { return }
        let range = lo...hi
        guard range != lastWarmRange else { return }
        lastWarmRange = range
        let budget = tableView.bounds.height * 1.5
        var indices: [Int] = []
        var total: CGFloat = 0
        var i = towardOlder ? hi + 1 : lo - 1
        while i >= 0 && i < layouts.count && total < budget {
            indices.append(i)
            total += layouts[i].height
            i += towardOlder ? 1 : -1
        }
        warm(rows: indices)
    }

    // MARK: Changes from the session

    #if DEBUG
    private static let traceRows = ProcessInfo.processInfo.arguments.contains("-HQDemoTraceRows")
    #else
    private static let traceRows = false
    #endif

    /// Notes what changed; the rows are rebuilt and applied once per delivery (a frame's `.appended`, `.updated`
    /// and `.state` arrive together), on the next turn of the main queue.
    private func handle(_ change: ChatChange) {
        if Self.traceRows { print("[Rows] change \(change)") }
        if didAppear && !viewOnScreen && !syncApply {
            if case .appended(let ids) = change { noteAppended(ids) }
            if case .prependedOlder(let count) = change { awaitFromIndex += count }
            voice.talkSessionChanged()
            structure = nil
            threadLayout = nil
            messageFeaturesValid = false
            resolvedCache = nil
            pendingActivityChange = true
            pendingCardRebuilds = true
            pendingReset = true
            deferredApplyWhileHidden = true
            return
        }
        // A streaming assistant cannot change the ownership of prior helper calls or voice records.
        // New tool fields, activity and fold metadata are also checked against the structural key in input().
        switch change {
        case .state: break
        case .updated(let ids) where ids.count == 1 && ids.first == session.messages.last?.id
            && session.messages.last?.role == .assistant && session.messages.last?.isStreaming == true
            && structure?.key.row == session.messages.last?.rowId:
            break
        default:
            structure = nil
            threadLayout = nil
        }
        switch change {
        case .reset, .removed:
            pendingReset = true
            verificationCheck?.cancel()
            verificationKey = nil
            verifiedPromptId = nil
            messageFeaturesValid = false
            resolvedCache = nil
            if awaitingReply, let u = session.messages.lastIndex(where: { $0.role == .user }) { awaitFromIndex = u }
        case .updated(let ids):
            pendingTouched += ids
            absorbTouchedFeatures(ids: ids)
            if let cached = resolvedCache,
               !(ids.count == 1 && ids[0] == cached.lastId && session.messages.last?.role == .assistant
                 && session.messages.last?.isStreaming == true && session.messages.last?.error == nil && session.messages.last?.sender == nil) {
                resolvedCache = nil
            }
        case .appended(let ids):
            noteAppended(ids)
            pendingTouched += ids
            absorbTouchedFeatures(ids: ids)
            resolvedCache = nil
        case .prependedOlder(let count):
            ChatPerf.mark("chat.prependedOlder \(count)")
            awaitFromIndex += count
            messageFeaturesValid = false
            resolvedCache = nil
            // Indices shift now; pending touches resolve by id at the flush.
            model.rebuildOldest(input(), added: count)
        case .state:
            applyState()
            // The waiting capsule depends on isRunning.
            pendingNewest = true
        }
        // [perf] Coalesce card-answer scans to once per flush instead of running 7 full-history scans on both `.appended` and `.state`.
        switch change {
        case .appended, .state, .removed, .reset:
            pendingCardRebuilds = true
        default: break
        }
        // [threads] A thread folds once the main reply under it is finished, and moves when its message is replaced.
        if case .reset = change {
            _ = threadMessagesToRebuild()
        } else if threadsHost != nil {
            pendingTouched += threadMessagesToRebuild()
        }
        pendingActivityChange = true
        refreshUpdatesSheet()            // [updates] an open group's sheet
        voice.talkSessionChanged()       // [talk] Read Replies Aloud reads a reply that completes on screen
        // MENUS: Find follows the transcript, and its Search Earlier row the paging state.
        if case .state = change { findController?.sessionStateChanged() } else { findController?.messagesChanged() }
        scheduleFlush()
    }

    private func noteAppended(_ ids: [String]) {
        let foldedIds = (session as? ChatVoiceTurns)?.voiceFoldedMessageIds ?? []
        let visibleIds = foldedIds.isEmpty ? ids : ids.filter { !foldedIds.contains($0) }
        guard !visibleIds.isEmpty else { return }
        let messages = session.messages
        followSpokenSend(visibleIds, in: messages)
        for id in visibleIds {
            guard awaitingReply, let index = messages.lastIndex(where: { $0.id == id }), messages[index].role != .user else { continue }
            var user = index - 1
            while user >= 0 && messages[user].role != .user { user -= 1 }
            if user >= awaitFromIndex {
                anchorMessageId = id
                awaitingReply = false
            }
        }
        if !following { unseen += visibleIds.count; jumpButton.setCount(unseen) }
    }

    /// [talk] A spoken request goes from the conversation straight to the session, past `sendComposer`: its bubble
    /// arrived below the screen when a long reply had stopped the following (owner, build 409: "it isn't scrolling down
    /// to show all of what i said"; the tool rows of its turn then ran off screen too). Our own new bubble during a
    /// conversation is taken as the send it is: to the end, following, the reply anchored under it.
    private func followSpokenSend(_ ids: [String], in messages: [ChatMessage]) {
        guard !awaitingReply, (session as? ChatVoiceTurns)?.voiceHold == true,
              let index = messages.lastIndex(where: { ids.contains($0.id) && $0.role == .user && $0.isPending }) else { return }
        awaitingReply = true
        endLanding()   // [notify]
        awaitFromIndex = index
        lastSendTime = CACurrentMediaTime()
        if !isAtBottom { scrollToBottom(animated: true) }
        following = true
        AppLog.trace("scroll", "spoken send \(logTag): to the end, following")
    }

    private func scheduleFlush() {
        guard !flushScheduled else { return }
        flushScheduled = true
        DispatchQueue.main.async { [weak self] in self?.flush() }
    }

    private func flush(force: Bool = false) {
        guard flushScheduled || force || syncApply else { return }
        flushScheduled = false
        if didAppear && !viewOnScreen && !syncApply {
            pendingReset = true
            pendingTouched.removeAll()
            deferredApplyWhileHidden = true
            return
        }
        if !force, !syncApply, session.isRunning, !pendingReset,
           let last = session.messages.last, last.role == .assistant, last.isStreaming,
           pendingTouched.allSatisfy({ $0 == last.id }) {
            let cost = last.parts.reduce(0) { amount, part in
                if case .text(let text) = part { return amount + text.utf8.count }
                return amount
            }
            let interval = Self.streamApplyInterval(cost: cost, warmOrSaving: PowerState.shared.isWarmOrSaving)
            let delay = lastApplyTime + interval - CACurrentMediaTime()
            if delay > 0 || layoutInFlight {
                if pendingTouched.count > 1 { pendingTouched = [last.id] }
                if !layoutInFlight { scheduleThrottledApply(after: delay) }
                return
            }
        }
        let span = MainTrail.begin(pendingReset ? "chat.flush.reset" : "chat.flush")   // [diagnostics] build 292
        defer { MainTrail.end(span) }
        let reset = pendingReset
        if reset || !pendingTouched.isEmpty { updatePreviewSuggestions() }
        if pendingActivityChange {
            pendingActivityChange = false
            activity.sessionChanged()
        }
        if pendingCardRebuilds {
            pendingCardRebuilds = false
            let cardTouched = collectPendingCardRebuilds()
            if !reset { pendingTouched += cardTouched }
        }
        #if DEBUG
        let started = CACurrentMediaTime()
        defer {
            if Self.traceApply {
                print(String(format: "[Apply] flush %.2f ms (rebuild + apply)%@", (CACurrentMediaTime() - started) * 1000, reset ? " reset" : ""))
            }
            activity.motionProbe?.note(String(format: "flush %.1f ms%@", (CACurrentMediaTime() - started) * 1000, reset ? " reset" : ""))
        }
        #endif
        // Verify round 2 (a trap seen under load): messages that shrank without a reset leave the model built from the
        // old, longer list; rebuilding only the newest rows then read past the end. A full rebuild instead.
        if !pendingReset && model.isStale(forMessageCount: session.messages.count) { pendingReset = true }
        if pendingReset {
            // Only the shown region has to be rebuilt now (the table is a few screens); the fill rebuilds the rest
            // off the main thread.
            let initialCount = Self.openingMessageCount(session.messages, height: viewIfLoaded?.bounds.height ?? TextLayout.screenHeight)
            model.rebuildAll(input(), syncMessages: rows.isEmpty ? initialCount : 8, oldestShown: rows.last?.messageId)
            if rows.isEmpty { model.reveal(min(40, max(12, initialCount))) }
            fillGeneration += 1
        } else if !pendingTouched.isEmpty {
            model.rebuildNewest(input(), touching: pendingTouched)
        } else if pendingNewest {
            model.rebuildNewest(input(), fromMessage: max(0, session.messages.count - 1))
        }
        pendingReset = false
        pendingTouched = []
        pendingNewest = false
        if Self.traceRows {
            print("[Rows] all=\(model.allRows.prefix(6).map(\.id)) shown=\(model.shownCount) hidden=\(model.hiddenOlder) built=\(model.builtFrom)")
        }
        requestApply(urgent: force || !session.isRunning || syncApply)
        if reset { fillDoneLogged = false }
        startFill()
        // After every delivery (rows, or the open's end): the placeholder that fits, the empty-chat project subtitle, and a held push.
        updatePlaceholder(animated: true)
        updateSessionTitle()
        updateVerificationCodeBanner()
        pushIfWaiting()
    }

    /// The bot was renamed or got a new head while this chat is open (Edit Bot / Edit Head, here or elsewhere): the
    /// title, its subtitle, the field's "Message <name>" and the empty chat's intro follow now (1x-settings §7.5; the
    /// head itself is the title accessory, redrawn by its owner). Verify round 2: they waited for the chat to reopen.
    func botIdentityChanged() {
        resolvedCache = nil
        guard isViewLoaded else { return }
        noteTitleHead()
        applyState()
        updatePlaceholder(animated: false)
    }

    // [connect-fast] "Reconnecting…" waits 2 s, as the headers' subtitle does: a quick reconnect shows nothing.
    private var reconnectWords = ReconnectWordsGate()
    private var reconnectWordsTimer: Timer?

    /// Whether the chat's "Reconnecting…" may show now; while it is held, a timer reads the state again when it ends.
    private func reconnectWordsShown() -> Bool {
        let reconnecting: Bool
        if case .reconnecting = session.connection { reconnecting = true } else { reconnecting = session.statusText == HeaderLink.reconnecting }
        let (show, recheck) = reconnectWords.note(reconnecting: reconnecting)
        if let recheck {
            if reconnectWordsTimer == nil {
                let timer = Timer(timeInterval: recheck + 0.05, repeats: false) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.reconnectWordsTimer = nil
                        self.applyState()
                    }
                }
                RunLoop.main.add(timer, forMode: .common)
                reconnectWordsTimer = timer
            }
        } else {
            reconnectWordsTimer?.invalidate()
            reconnectWordsTimer = nil
        }
        return show
    }

    private func applyState() {
        if chatUnavailable { composer.viewOnlyReason = Self.goneReason }
        let wasRunning = composer.isRunning && roomChrome == nil
        // An ordinary send can wait while a prompt is open or Hermes has paused the queue. Steer cannot.
        composer.offersAuto = session is LiveChatSession && !isOpenClawChat
        composer.offersSteerQueue = !(session is ChatRoomSurface) && ((session as? ChatPrompting)?.prompts.isEmpty ?? true)
            && (session as? ChatQueueing)?.serverQueueHeld != true
        // [groups] A room's round shows the same Stop square as a bot chat (it stops the room; owner 2026-11-06).
        composer.isRunning = session.isRunning || (session as? ChatRoomSurface)?.roomRunning == true
        updateBusyThreadBanner()                                                                 // [threads] §9
        updateVerificationCodeBanner()
        // A bot answers a page's button by rewriting the page: its open sheet reloads, its card is pictured again.
        if wasRunning, !session.isRunning, let context = mediaContext { PageSnapshots.noteTurnEnded(context) }
        if wasRunning, !session.isRunning { TileMaker.turnEnded(session) }   // [dashboard] a New Tile asked in this chat
        let reconnectShown = reconnectWordsShown()   // [connect-fast]
        // [connect-fast] The first 2 s of a reconnect read as connecting (a send waits for the socket).
        var link = session.connection
        if case .reconnecting = link, !reconnectShown { link = .connecting }
        switch link {
        case .offline, .reconnecting:
            composer.allowsDeferredSend = (session as? LiveChatSession)?.canQueueWhileDisconnected == true
        case .connecting, .ready, .signedOut:
            composer.allowsDeferredSend = false
        }
        // Text and attachments can queue while the gateway is away. Voice and live controls still need the link.
        switch link {
        case .reconnecting:
            composer.isEnabled = false
            composer.placeholder = "Reconnecting…"
        case .offline:
            composer.isEnabled = false
            composer.placeholder = "Offline"
        case .signedOut:
            composer.isEnabled = false
            composer.placeholder = "Signed Out"
        case .connecting, .ready:
            composer.isEnabled = true
            let name = botName.trimmingCharacters(in: .whitespaces)
            composer.placeholder = name.isEmpty ? "Message" : "Message \(name)"
            if let room = session as? ChatRoomSurface {   // [groups]
                composer.placeholder = room.replyTarget != nil ? "Reply in thread…" : "Message \(room.roomName)"
            }
        }
        noteFirstUsableComposer()
        var statusText = session.statusText == HeaderLink.reconnecting && !reconnectShown ? nil : session.statusText   // [connect-fast]
        // [toolnow] At the Bottom: what the bot is doing shows once, under the typing dots, not in the pill as well.
        if ToolCallSettings.style == .bottom, (session as? LiveChatSession)?.statusIsWork() == true { statusText = nil }
        // [openclaw-look] The docked approval card says it already: no "Waiting for your approval" over the top bubble.
        if docksLiveApprovals, !approvalCard.isHidden, approvalCard.hasContent, statusText == NeedsInput.approval.statusText {
            statusText = nil
        }
        statusPill.set(statusText)
        placeholder.topClearance = statusText == nil ? 0 : ChatMetrics.introBelowStatus
        updateNoticeTop()
        updateTopEdgeReach()
        // MENUS (spec 1x §7.1): ☰ is off only while signed out (offline it still opens: cached list or the error).
        if case .signedOut = session.connection { composer.commandsEnabled = false } else { composer.commandsEnabled = true }
        // [composer-expand] The bar is always two rows (owner 2026-11-01), so its model bubble reads the chat's model when
        // that changes, not only on focus as when the bubble came with the keyboard.
        if let live = session as? LiveChatSession {
            var ready = false
            if case .ready = session.connection { ready = true }
            if live.modelState != chipModelState || ready != chipLinkReady {
                chipModelState = live.modelState
                chipLinkReady = ready
                composer.refreshModelChip()
            }
        }
        updateQueueCard()
        updateProgressCard()             // [openclaw-look] Task progress (an OpenClaw gateway's chats)
        updateComposerNotices()          // [transcript] the chat's problem card, "Couldn’t Send"
        if onOpenPreviewSuggestion != nil, previewFolder != (session as? ChatSessionMoreActions)?.workingDirectory {
            updatePreviewSuggestions()
        }
        firstWords?.changed()            // [first-run] the first run's last beat follows the chat it is in
        // [transcript] §4.2: the link came back: a failed read of earlier messages tries once by itself.
        var linkReady = false
        if case .ready = session.connection { linkReady = true }
        if linkReady, !wasLinkReady {
            (session as? ChatOlderPaging)?.retryOlder()
            // [attachments] §7.4: failed photos on screen retry too (off-screen ones retry when they scroll back).
            for case let cell as ChatBubbleCell in tableView.visibleCells { cell.retryFailedMedia() }
            syncProactiveDeckOnScreen()   // [proactive-deck] states and waiting actions, once per return
        }
        wasLinkReady = linkReady
        loadOlderIfNear()
        activity.stateChanged()          // [activity] In Header's tap, Previous tasks once idle
        roomChrome?.stateChanged()
        updateSessionTitle()
        if wasRunning && !session.isRunning { runningEndedAt = CACurrentMediaTime() }
    }

    /// [new-chat-project] A project chat shows its project mark and name in the header subtitle in place of the
    /// redundant bot name (which already appears in the composer's "Message <bot>"), both before and after messages
    /// exist.
    private var showsProjectSubtitle: Bool {
        sessionProject != nil
            && titleOverride == nil
            && !(session is ChatRoomSurface)
            && (session as? ChatSessionActions)?.isBotChat != true
            && (session as? LiveChatSession)?.menus.isThread != true
    }

    /// [compact-composer] Keeps the top pill's model logo & menu and Mac title bar in sync.
    func refreshModelChrome() {
        updateSessionTitle()
        syncTitleMenu()
    }

    private var headerModelMenuInstalledInfoTitle: String?

    /// [compact-composer] On iOS/iPad in Compact mode, tapping the full-capsule header pill opens a native glass menu
    /// (Favorite Models with provider logos, Model & Thinking…, and Bot/Chat Info). Task/goal pages, group rooms,
    /// explicit `titleMenu`s, Mac, and Classic mode keep their existing tap/menu behavior.
    private func syncTitleMenu() {
        let useModelMenu = !DeviceWord.isMac
            && ComposerStyle.isCompact
            && titleOverride == nil
            && titleMenu == nil
            && menus?.isTaskChat != true
            && !(session is ChatRoomSurface)
            && menus?.switcher != nil
        guard useModelMenu, let menus else {
            headerModelMenuInstalledInfoTitle = nil
            titleView.showsMenuChevron = true
            titleView.menu = titleMenu
            return
        }
        let infoTitle = (session as? ChatSessionActions)?.isBotChat == true ? "Bot Info" : "Chat Info"
        titleView.showsMenuChevron = false
        if headerModelMenuInstalledInfoTitle != infoTitle || titleView.menu == nil {
            headerModelMenuInstalledInfoTitle = infoTitle
            titleView.menu = menus.makeTitleMenu(infoTitle: infoTitle, onInfo: { [weak self] in
                self?.onTitleTap?()
            })
        }
    }

    private func updateSessionTitle() {
        // A session that isn't the bot's own chat names its bot under the title (spec 06 §4.1), except a project chat
        // shows its project there instead (the bot is already named in the composer and intro).
        let projectSubtitle = showsProjectSubtitle ? sessionProject : nil
        let owner = botName.trimmingCharacters(in: .whitespaces)
        var subtitle = projectSubtitle != nil ? nil
            : (owner.isEmpty || owner == shownTitle.trimmingCharacters(in: .whitespaces) ? nil : owner)
        if let room = session as? ChatRoomSurface { subtitle = room.roomStatusLine }   // [groups] who is replying, else the members
        if projectSubtitle == nil, let line = (session as? LiveChatSession)?.headerSubtitle { subtitle = line }   // [openclaw-from]
        var modelBadge: ChatModelBadge?
        #if targetEnvironment(macCatalyst)
        // [mac-layout] The Mac's bar says what the bot is up to under its name: Working… while a turn runs, otherwise
        // the model (with its proper provider logo) after any bot/project subtitle.
        if !(session is ChatRoomSurface), titleOverride == nil {
            if session.isRunning {
                var parts = [subtitle].compactMap { $0 }
                parts.append("Working…")
                subtitle = parts.joined(separator: " · ")
            } else if let state = (session as? ChatModelControlling)?.modelState, !state.model.isEmpty {
                let shortName = ModelNames.headerBadgeName(state.model, provider: state.provider)
                modelBadge = ChatModelBadge(providerSlug: state.provider, modelId: state.model, name: shortName)
            }
        }
        #else
        // [compact-composer] In Compact mode the full-capsule header pill shows the proper provider logo and an
        // ultra-compact model badge (no effort text, no verbose/noisy suffixes) right under the bot/chat name.
        if ComposerStyle.isCompact, titleOverride == nil, menus?.isTaskChat != true, !(session is ChatRoomSurface),
           let state = (session as? ChatModelControlling)?.modelState, !state.model.isEmpty {
            let shortName = ModelNames.headerBadgeName(state.model, provider: state.provider)
            modelBadge = ChatModelBadge(providerSlug: state.provider, modelId: state.model, name: shortName)
        }
        #endif
        if titleOverride != nil {
            subtitle = nil   // [tasks-first] the page's own words stand alone (a task's list)
            modelBadge = nil
        }
        syncCrumb()   // [openclaw-chat]
        // [openclaw-chat] The iPhone's and iPad's side of the Mac's breadcrumb (the Main chat mock-up, both looks): the
        // bot's name over the chat's, "otto" over "• Main", or a side chat's own title. The model leaves the bar, as the
        // mock-up draws it (no model on the iPhone): tapping the title opens the menu whose model card says and changes
        // it. The Compact bar shows no model chip; the Classic bar's chip shows only while the box is open.
        var title = shownTitle
        var projectShown = projectSubtitle
        var dot: UIColor?
        if let crumb = phoneCrumb() {
            title = crumb.bot
            subtitle = crumb.chat
            projectShown = nil
            modelBadge = nil
            dot = crumb.dotColor
        }
        titleView.pullRequest = titleOverride == nil ? sessionPR : nil
        if titleView.title != title || titleView.subtitle != subtitle || titleView.subtitleProject != projectShown
            || titleView.subtitleModel != modelBadge || titleView.subtitleDot != dot
            || titleView.crumbPair != (phoneCrumb() != nil) {
            let renamed = titleView.title != title
            titleView.title = title
            titleView.subtitleProject = projectShown
            titleView.subtitleDot = dot
            titleView.crumbPair = phoneCrumb() != nil
            titleView.subtitle = subtitle
            titleView.subtitleModel = modelBadge
            sizeTitle()
            if renamed { updatePlaceholder(animated: false) }   // a named chat drops the intro's Name Chat
        }
        syncTitleMenu()
    }

    /// [openclaw-chat] The Mac's breadcrumb on an OpenClaw gateway ("otto / Main", App/Chat/ChatCrumb.swift): the bot,
    /// then Main or the side chat's own title, the dot green while a turn runs, and who is in the chat while helpers
    /// work. A Hermes gateway's chat, a group room, a task's page and a title with words or a menu of its own keep the
    /// title as it was (nil), as do the iPhone and iPad.
    private func openClawCrumb() -> ChatCrumb? {
        guard let live = session as? LiveChatSession, live.client.account.isOpenClaw, titleOverride == nil, titleMenu == nil,
              menus?.isTaskChat != true, !(session is ChatRoomSurface) else { return nil }
        let main = live.isBotChat
        let bot = live.botName.trimmingCharacters(in: .whitespaces)
        let chat = main ? ChatCrumb.mainName : shownTitle.trimmingCharacters(in: .whitespaces)
        guard !bot.isEmpty, !chat.isEmpty, main || bot != chat else { return nil }
        return ChatCrumb(bot: bot, chat: chat, isMain: main, working: session.isRunning,
                         helpers: (session as? ChatActivityProviding)?.activity.liveSubagents.count ?? 0)
    }

    /// [openclaw-chat] The breadcrumb's words for the iPhone's and iPad's two-line title; nil on the Mac (its bar draws
    /// the breadcrumb itself) and wherever the Mac keeps the title as it was.
    private func phoneCrumb() -> ChatCrumb? {
        #if targetEnvironment(macCatalyst)
        return nil
        #else
        return openClawCrumb()
        #endif
    }

    private func syncCrumb() {
        #if targetEnvironment(macCatalyst)
        let crumb = openClawCrumb()
        if let crumb, crumb.helpers > 0, titleView.crumbFace == nil {
            let face = HeadView(side: dp(18))
            face.configure(raw: session.head, profile: session.profile)
            titleView.crumbFace = face
        }
        titleView.crumb = crumb
        #endif
    }

    /// UX study #248: a bell.slash after the name while this chat's bot is muted (a group room has its own mute).
    private func updateTitleMute() {
        let muted = !(session is ChatRoomSurface) && BotMuteCenter.shared.isMuted(session.profile)
        guard titleView.muted != muted else { return }
        titleView.muted = muted
        sizeTitle()
    }

    // MARK: Applying rows to the table

    /// Brings the table up to the model's shown rows. Layouts missing from the cache are measured off the main
    /// thread first (or right here when they are small), then applied in one batch with no animation.
    /// `urgent`: the reader is waiting for it (a reveal, a toggle); otherwise a big table deep in history takes
    /// newest-end updates at most five times a second (the held position doesn't move either way).
    /// Adaptive streaming layout interval based on the pending row's UTF-8 byte cost and device thermal/power state
    /// to avoid quadratic Markdown+TextKit re-parsing on long streaming replies.
    nonisolated static func streamApplyInterval(cost: Int, warmOrSaving: Bool) -> TimeInterval {
        if warmOrSaving { return cost > 5_000 ? 0.2 : 0.14 }
        if cost > 5_000 { return 0.15 }
        if cost > 1_500 { return 0.09 }
        return 0.05
    }

    private func scheduleThrottledApply(after wait: TimeInterval) {
        guard throttledApply == nil else { return }
        let timer = Timer(timeInterval: wait, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.throttledApply = nil
                guard self.viewOnScreen else { self.deferredApplyWhileHidden = true; return }
                if self.pendingReset || !self.pendingTouched.isEmpty || self.pendingNewest { self.flush(force: true) }
                else { self.requestApply(urgent: true) }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        throttledApply = timer
    }

    static func streamEdge(from old: ChatRow?, to row: ChatRow, visible: Bool) -> Bool {
        guard visible, case .bubble(let b) = row.kind, !b.mine else { return false }
        if let old, old.id == row.id, case .bubble(let before) = old.kind {
            if before.streaming && !b.streaming { return true }
            if !before.text.isEmpty { return false }
        }
        return b.streaming && !b.text.isEmpty
    }

    private func requestApply(urgent: Bool = false) {
        guard isViewLoaded else {
            layoutInitialScreen(height: TextLayout.screenHeight)
            return
        }
        if !viewOnScreen && didAppear && !syncApply {
            deferredApplyWhileHidden = true
            return
        }
        if layoutInFlight { return }   // the measure in flight applies when it lands
        let target = model.shown
        // Keep the deep-history throttle ahead of the O(shown) diff. A visible row
        // matching the live tail is the only exception when not following.
        let visiblePaths = tableView.indexPathsForVisibleRows ?? []
        if !urgent && !following && rows.count > Self.heavyTableRows {
            let wait = lastApplyTime + 0.2 - CACurrentMediaTime()
            if wait > 0 && !visiblePaths.contains(where: { path in
                rows.indices.contains(path.row) && target.prefix(8).contains { $0.id == rows[path.row].id }
            }) {
                scheduleThrottledApply(after: wait)
                return
            }
        }
        let d = ChatRowDiff.make(old: rows, new: target, unchangedSuffix: model.unchangedSuffix)
        guard !d.isEmpty else { model.markShownSnapshot(); return }
        let edge = viewOnScreen && (d.inserts + d.changed).contains { i in
            guard case .bubble(let b) = target[i].kind, !b.mine else { return false }
            let old = i < d.front ? i : rows.count - (target.count - i)
            let index = rows.indices.contains(old) && rows[old].id == target[i].id ? old :
                visiblePaths.first(where: { rows.indices.contains($0.row) && rows[$0.row].id == target[i].id })?.row
            let visible = index.map { visiblePaths.contains(IndexPath(row: $0, section: 0)) }
                ?? (following && i <= (visiblePaths.max()?.row ?? 0) + 1)
            return Self.streamEdge(from: index.map { rows[$0] }, to: target[i], visible: visible)
        }
        if !urgent && !edge && !following && rows.count > Self.heavyTableRows {
            let wait = lastApplyTime + 0.2 - CACurrentMediaTime()
            if wait > 0 {
                scheduleThrottledApply(after: wait)
                return
            }
        }
        throttledApply?.invalidate()
        throttledApply = nil
        // [perf] The rows this round shows, kept as they are now: a measure off-main applies exactly what it measured
        // when it lands, even if the reply has moved on since (it would otherwise start over on every delta).
        var missing: [ChatRow] = []
        var cost = 0
        for i in d.inserts + d.changed {
            let row = target[i]
            if TextLayout.cached(row, width: layoutWidth, style: style) == nil {
                missing.append(row)
                cost += Self.measureCost(row)
            }
        }
        if !urgent && !edge && !syncApply && session.isRunning && !missing.isEmpty {
            let interval = Self.streamApplyInterval(cost: cost, warmOrSaving: PowerState.shared.isWarmOrSaving)
            let wait = lastApplyTime + interval - CACurrentMediaTime()
            if wait > 0 {
                scheduleThrottledApply(after: wait)
                return
            }
        }
        // From here on every path submits this snapshot. Later deltas track their
        // own dirty prefix relative to it, including while the measure is in flight.
        let previousSuffix = model.unchangedSuffix
        model.markShownSnapshot()
        if missing.isEmpty || (cost < 1200 && missing.count <= 4 && missing.allSatisfy({ Self.lightweight($0) })) {
            for row in missing { _ = TextLayout.layout(row, width: layoutWidth, style: style, keep: true) }
            apply(d, shown: target)
            return
        }
        // A reset or synchronous send must not wait for every cold row. Install estimates
        // and let the viewport queue correct them in order of proximity to the reader.
        if missing.count > 4 || syncApply || rows.isEmpty {
            apply(d, shown: target)
            return
        }
        layoutInFlight = true
        let width = layoutWidth, style = style, box = UncheckedSendable(missing)
        // Don't retain an ArraySlice of the transcript: it would force a copy on
        // every overlapping delta. No other row apply runs while layoutInFlight.
        let end = max(target.count - d.back, (d.changed.max() ?? -1) + 1)
        let measured = UncheckedSendable(Array(target.prefix(end)))
        let generation = fillGeneration
        layoutQueue.async { [weak self] in
            for row in box.value { _ = TextLayout.layout(row, width: width, style: style, keep: true) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.layoutInFlight = false
                // One visible step per measure: what was measured goes on screen, then the follow-up catches up
                // with the model (and measures again if the reply grew meanwhile). After a reset or relayout the
                // snapshot is stale: skip it.
                if generation == self.fillGeneration {
                    self.apply(d, shown: measured.value[...])
                } else {
                    self.model.invalidateSnapshot(keepingAtMost: previousSuffix)
                }
                if self.pendingReset || !self.pendingTouched.isEmpty || self.pendingNewest {
                    self.scheduleFlush()
                } else {
                    self.requestApply(urgent: !self.session.isRunning)
                }
                if self.rows.isEmpty { self.updatePlaceholder(animated: true); self.pushIfWaiting() }
            }
        }
    }

    /// What measuring a row costs, roughly in characters: a tool row's wording reads its arguments (bounded).
    private static func measureCost(_ row: ChatRow) -> Int {
        switch row.kind {
        case .bubble(let b): return b.text.utf8.count
        case .toolRun(let t): return 80 + t.tools.reduce(0) { $0 + min($1.argsText?.utf8.count ?? 0, ChatRunSummary.argsParseLimit) }
        case .thought(let t): return 80 + (t.expanded ? t.text.utf8.count : 0)
        case .backgroundResult(let b): return 80 + (b.expanded ? b.result.utf8.count : 0)
        default: return 80
        }
    }

    private func layoutFor(_ index: Int, in shown: ArraySlice<ChatRow>) -> RowLayout {
        let row = shown[index]
        // Even a measured snapshot can have been evicted by a trim or a newer stream slot.
        if let hit = TextLayout.cached(row, width: layoutWidth, style: style) {
            pendingLayouts.remove(index)
            return hit
        }
        pendingLayouts.insert(index)
        return Self.estimate(row)
    }

    /// Updates the cells of rows that changed in place. `reconfigureRows` also reaches cells the table prepared
    /// ahead of display (cell prefetching), which aren't among the visible rows and would keep stale content.
    private func reconfigure(_ changed: [Int]) {
        guard !changed.isEmpty else { return }
        tableView.reconfigureRows(at: changed.map { IndexPath(row: $0, section: 0) })
    }

    #if DEBUG
    private static let traceApply = ProcessInfo.processInfo.arguments.contains("-HQDemoTraceApply")
    private var heightQueries = 0
    #endif

    /// `shown`: the rows `d` was made against (`model.shown` then); every row and layout here comes from it.
    private func apply(_ d: ChatRowDiff, shown: ArraySlice<ChatRow>) {
        if d.isEmpty { return }
        defer { repairLayouts() }
        let span = MainTrail.begin("chat.apply")          // [diagnostics] build 292
        defer {
            MainTrail.end(span)
            MainTrail.set("chatRows", "\(rows.count)", aged: false)
        }
        lastApplyTime = CACurrentMediaTime()
        #if DEBUG
        let started = lastApplyTime
        heightQueries = 0
        defer {
            if Self.traceApply {
                print(String(format: "[Apply] %.2f ms table=%d ins=%d del=%d chg=%d heights=%d", (CACurrentMediaTime() - started) * 1000,
                             rows.count, d.inserts.count, d.deletes.count, d.changed.count, heightQueries))
            }
        }
        #endif
        let oldCount = rows.count
        // An async snapshot contains only the prefix referenced by this diff.
        let targetCount = oldCount + d.inserts.count - d.deletes.count
        // UIKit validates index paths against its own last snapshot, not the data source. After a
        // reconnect those differed in build 1169 (38 vs 13). No indexed update is safe in that case.
        let tableCount = tableView.numberOfSections == 1 ? tableView.numberOfRows(inSection: 0) : nil
        let staleTable = tableCount != oldCount

        let reading = staleTable ? nil : readingPlace()
        // Rows that changed in place and kept their heights need no table update at all: only their cells.
        if !staleTable && d.inserts.isEmpty && d.deletes.isEmpty && oldCount == targetCount && d.front + d.back >= oldCount {
            var fresh: [(Int, RowLayout)] = []
            var keepsHeights = true
            for i in d.changed {
                let l = layoutFor(i, in: shown)
                fresh.append((i, l))
                if abs(l.height - layouts[i].height) > 0.01 { keepsHeights = false }
            }
            if keepsHeights {
                for (i, l) in fresh { rows[i] = shown[i]; layouts[i] = l }
                UIView.performWithoutAnimation {
                    reconfigure(d.changed)
                    if let reading, d.changed.contains(reading.index) { _ = restore(reading) }
                }
                if Self.traceRows { print("[Rows] reconfigure chg=\(d.changed)") }
                AppLog.trace("chatui", "apply \(logTag): 0 inserted, 0 removed, \(d.changed.count) updated, cells only (heights unchanged)")
                return
            }
        }

        activity.willApply()             // [activity] the fold's slide: where rows were
        // On a stale table its indices can't identify a message. Use the visible cell itself to keep the
        // reader's place across the reload; at the live end just stay pinned.
        let anchor: Anchor
        if !staleTable {
            anchor = captureAnchor()
        } else if !following, let top = tableView.indexPathsForVisibleRows?.max(by: { $0.row < $1.row }),
                  let cell = tableView.cellForRow(at: top) as? ChatBaseCell {
            anchor = .row(id: cell.rowId, index: top.row, top: tableView.rectForRow(at: top).maxY - tableView.contentOffset.y)
        } else {
            anchor = .bottom(refs: [])
        }
        // A lift that still carries the rows above (its offset share) hands what is left of it to the stream glide;
        // its stand-in keeps flying to wherever the bubble now rests.
        let liftCarry = lift?.drivesOffset == true ? max(0, tableView.contentOffset.y - minOffset) : 0
        if liftCarry > 0 || lift?.drivesOffset == true { lift?.drivesOffset = false }
        let glideCarry = streamLink != nil && streamTarget == nil ? max(0, tableView.contentOffset.y - minOffset) : liftCarry
        let holdGliding = streamLink != nil && streamTarget != nil
        let offsetBefore = tableView.contentOffset.y

        // New rows and layouts: replace the window, update changed rows in place.
        let windowNew = d.front..<(targetCount - d.back)
        let windowOld = d.front..<(oldCount - d.back)
        var windowLayouts: [RowLayout] = []
        windowLayouts.reserveCapacity(windowNew.count)
        var oldIndexById: [String: Int] = [:]
        for i in windowOld { oldIndexById[rows[i].id] = i }
        let changedSet = Set(d.changed)
        let pendingWindow = pendingLayouts.intersection(IndexSet(integersIn: windowOld))
        ChatRowDiff.splicePending(&pendingLayouts, replacing: windowOld, withCount: windowNew.count)
        for i in windowNew {
            if let oi = oldIndexById[shown[i].id], !changedSet.contains(i) {
                windowLayouts.append(layouts[oi])
                if pendingWindow.contains(oi) { pendingLayouts.insert(i) }
            } else {
                windowLayouts.append(layoutFor(i, in: shown))
            }
        }
        // The rows this update deletes, by id, read while `rows` still matches the table (see the batch below).
        let deletedIds = Set(d.deletes.compactMap { $0 < rows.count ? rows[$0].id : nil })
        var outside: [(new: Int, old: Int, layout: RowLayout)] = []
        for i in d.changed where !windowNew.contains(i) {
            outside.append((i, i < d.front ? i : oldCount - (targetCount - i), layoutFor(i, in: shown)))
        }
        // Build 559 crash ("I unlocked my phone"): `rows` changes inside the batch, not before it. A table that takes a
        // text-size or Bold Text change in the batch (none laid out since: a background launch, the phone just unlocked)
        // drops its row counts and reads them again at the start; with `rows` already changed it read the new count as
        // the old one, and UIKit threw "Invalid batch updates detected".
        let commitRows = {
            for o in outside { self.rows[o.old] = shown[o.new]; self.layouts[o.old] = o.layout }
            self.rows.replaceSubrange(windowOld, with: shown[windowNew])
            self.layouts.replaceSubrange(windowOld, with: windowLayouts)
        }

        let bigChange = d.inserts.count + d.deletes.count > 400 && !d.deletes.isEmpty
        let reloadReason: String?
        if staleTable { reloadReason = "row counts differ: table \(tableCount ?? 0), transcript \(oldCount)" }
        else if bigChange { reloadReason = "big change" }
        else if oldCount == 0 { reloadReason = "table was empty" }
        else if tableView.window == nil { reloadReason = "off screen" }
        else { reloadReason = nil }
        var growth: CGFloat = 0
        var arrived: [Int] = []
        UIView.performWithoutAnimation {
            if reloadReason != nil {
                commitRows()
                tableView.reloadData()
                // Commit the reload now: a batch update queued on top of an uncommitted reload leaves ghost cells.
                tableView.layoutIfNeeded()
            } else {
                tableView.performBatchUpdates {
                    commitRows()
                    if !d.deletes.isEmpty { tableView.deleteRows(at: d.deletes.map { IndexPath(row: $0, section: 0) }, with: .none) }
                    if !d.inserts.isEmpty { tableView.insertRows(at: d.inserts.map { IndexPath(row: $0, section: 0) }, with: .none) }
                }
                // Verify round 2: a deleted row's cell stays in the table until the update's completion, a frame later,
                // where it was: the "Waiting for …" line drew over the question note that replaced it. It goes now.
                // Found among the table's subviews after the batch: asking the table for cells between a `rows`
                // change and the batch could make it lay out against rows it hasn't been told about yet.
                if !deletedIds.isEmpty {
                    let showing = Set(tableView.visibleCells.map(ObjectIdentifier.init))
                    for case let cell as ChatBaseCell in tableView.subviews
                    where cell.alpha > 0 && deletedIds.contains(cell.rowId) && !showing.contains(ObjectIdentifier(cell))
                        && tableView.indexPath(for: cell) == nil {
                        cell.alpha = 0
                    }
                }
                // Rows that changed in place (new indices): update their cells; the batch already re-read the heights.
                reconfigure(d.changed)
                arrived = d.inserts
            }
            if let reading, reading.text != nil, !holdingAnchor, restore(reading) {
                growth = 0
            } else {
                growth = restore(anchor, carry: glideCarry)
            }
            if ThemeTable.portalDesktop || portalTopSlack > 0 { updateInsets() }
            landOnReplyIfAsked()   // [notify] a reply's alert: its top, as the rows come
        }
        AppLog.trace("chatui", "apply \(logTag): \(d.inserts.count) inserted, \(d.deletes.count) removed, \(d.changed.count) updated, "
                     + (reloadReason.map { "full reload (\($0)), not animated" } ?? "batch update, not animated"))
        if promptGapPending { promptGapPending = false; closePromptGap(growth) }   // [questions]
        if !arrived.isEmpty { tableView.layoutIfNeeded(); slideIn(arrived) }
        let slid = activity.didApply()   // [activity] rows that moved slide home; revealed steps fade in
        if Self.traceRows {
            print("[Rows] apply del=\(d.deletes.count) ins=\(d.inserts.count) chg=\(d.changed) f=\(d.front) b=\(d.back) table=\(tableView.numberOfRows(inSection: 0)) rows=\(rows.count) growth=\(growth)")
            for ip in tableView.indexPathsForVisibleRows ?? [] {
                let cellId = (tableView.cellForRow(at: ip) as? ChatBaseCell)?.rowId ?? "?"
                if cellId != rows[ip.row].id { print("[Rows] MISMATCH at \(ip.row): cell \(cellId) vs row \(rows[ip.row].id)") }
            }
        }
        // While a reply is live, new lines glide up instead of jumping (spec 06 §5.4). Growth is measured at the
        // newest end only (where a row on screen moved to), so rows added at the far end never glide.
        if slid && glideCarry < 0.5 {
            // [activity] The fold's slide moves the rows (the reply's action row with them): no glide on top of it.
        } else if case .bottom = anchor, following, glideLink == nil {
            if pendingLift != nil, beginLift(growth: max(0, growth) + glideCarry) {
                // The send lift carries the rows above and the new bubble (spec 06 §5.2: no stream glide during it).
            } else if portalTopSlack == 0, growth > 0.5 && isLiveForGlide {
                startStreamGlide(carry: glideCarry, growth: growth)
            } else if glideCarry > 0 {
                startStreamGlide(carry: glideCarry, growth: 0)
            }
        } else if holdGliding, case .row = anchor, streamLink != nil, let target = streamTarget {
            // More of the reply landed while it glides to its hold: the hold (its top at the bar) moved with it.
            streamTarget = target + (tableView.contentOffset.y - offsetBefore)
        } else if streamLink != nil, streamTarget == nil {
            stopStreamGlide()
        }
        updateJumpButton()
        loadOlderIfNear()
        revealIfNeeded()
        if following { scheduleTrim() }
        updatePlaceholder(animated: true)
        pushIfWaiting()
        if pendingFindRow != nil { scrollToPendingFind() }   // MENUS: a find match that just reached the table
        #if targetEnvironment(macCatalyst)
        if pendingReadingSpot != nil { goToReadingSpot() }   // [tab-memory] its row just reached the table
        #endif
    }

    // MARK: Stream glide

    private var streamLink: CADisplayLink?
    /// Where the glide ends: nil = the live end; set = the held reply's position (its top 4 pt under the bar), so the
    /// step that engages the hold glides there instead of jumping (verification round 2: up to 264 pt in one frame).
    private var streamTarget: CGFloat?
    private var streamFrom: CGFloat = 0
    private var streamClock = GlideClock()
    private var streamDuration: CFTimeInterval = 0.2
    private var streamCurve = UnitBezier(0.22, 0.8, 0.25, 1)
    private var runningEndedAt: CFTimeInterval = 0
    /// Reply, thought and tool lines that have had their entrance (`useEnterAnimation`'s played keys).
    private var entered = Set<String>()

    /// The desktop's entrance (V:lib/use-enter-animation.ts): a reply, a thought or a tool line that arrives while the
    /// turn runs rises 0.375 rem into place over 180 ms on cubic-bezier(0.16, 1, 0.3, 1). A move only, never a fade or
    /// a height, once per line (a reply's later paragraphs don't replay it); none under Reduce Motion.
    private func slideIn(_ inserts: [Int]) {
        guard session.isRunning, !HQMotion.reduced else { return }
        for i in inserts where i < rows.count {
            let row = rows[i]
            let key: String
            switch row.kind {
            case .bubble(let b) where !b.mine: key = "reply:" + row.messageId
            case .toolRun, .thought, .activity: key = row.id
            default: continue
            }
            guard !entered.contains(key), let cell = tableView.cellForRow(at: IndexPath(row: i, section: 0)) else { continue }
            entered.insert(key)
            let rise = CABasicAnimation(keyPath: "transform.translation.y")   // HQMotion.reduced checked above
            rise.fromValue = -6                                             // the table is flipped: below on screen
            rise.toValue = 0
            rise.duration = 0.18
            rise.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 1, 0.3, 1)
            rise.fillMode = .backwards
            cell.layer.add(rise, forKey: "enter")
        }
    }

    /// A live turn, a send in the last 2 s, or within 1.5 s after a turn ended (late layout).
    private var isLiveForGlide: Bool {
        let now = CACurrentMediaTime()
        return session.isRunning || now - lastSendTime < 2 || now - runningEndedAt < 1.5
    }

    /// Growth ≤ 44 pt glides over 200 ms, ≤ 110 over 320, ≤ 280 over 420; more is instant. A growth that lands
    /// mid-glide carries on from where the text is.
    private func startStreamGlide(carry: CGFloat, growth: CGFloat) {
        let total = carry + growth
        guard total > 0.5, total <= 280, !HQMotion.reduced, !PowerState.shared.saving, viewOnScreen, !AppVisibility.shared.isOccludedOrAway else { stopStreamGlide(); return }
        streamTarget = nil
        if growth > 0.5 {
            streamDuration = total <= 44 ? 0.2 : total <= 110 ? 0.32 : 0.42
            streamCurve = total <= 44 ? UnitBezier(0.22, 0.8, 0.25, 1) : UnitBezier(0.3, 0.1, 0.2, 1)
            streamClock.start()
            streamFrom = total
        }
        ensureHeadroom(for: minOffset + total)
        tableView.contentOffset.y = minOffset + total
        if streamLink == nil {
            let proxy = HQDisplayLinkProxy(owner: self) { vc, link in vc.streamStep(link) }
            let link = CADisplayLink(target: proxy, selector: #selector(HQDisplayLinkProxy.tick(_:)))   // motion-ok: the glide is refused under Reduce Motion in the guard above
            link.preferredFrameRateRange = HQMotion.interactiveFrameRate
            link.add(to: .main, forMode: .common)
            streamLink = link
        }
    }

    /// How far the stream glide still has to go now.
    private var streamRemaining: CGFloat {
        let t = min(1, streamClock.peek() / streamDuration)
        return streamFrom * (1 - CGFloat(streamCurve.solve(t)))
    }

    @objc private func streamStep(_ link: CADisplayLink) {
        if AppVisibility.shared.isOccludedOrAway {
            tableView.contentOffset.y = streamTarget ?? minOffset
            stopStreamGlide()
            return
        }
        let t = min(1, streamClock.tick(link.targetTimestamp) / streamDuration)
        let remaining = streamFrom * (1 - CGFloat(streamCurve.solve(t)))
        tableView.contentOffset.y = (streamTarget ?? minOffset) + remaining
        if Self.traceScroll {
            print(String(format: "[Scroll] glide %@ offset=%.1f remaining=%.1f t=%.2f", streamTarget == nil ? "end" : "hold",
                         tableView.contentOffset.y, remaining, t))
        }
        if t >= 1 { stopStreamGlide() }
    }

    /// The growth step that engages the hold glides from where the text was to the hold, with the stream glide's
    /// timing for that distance (spec 06 §5.4: growth up to 280 pt glides).
    private func startHoldGlide(from start: CGFloat, to hold: CGFloat) {
        let distance = start - hold
        guard distance > 0.5, distance <= 280, !HQMotion.reduced, !PowerState.shared.saving, viewOnScreen, !AppVisibility.shared.isOccludedOrAway else {
            stopStreamGlide()
            tableView.contentOffset.y = hold
            return
        }
        streamDuration = distance <= 44 ? 0.2 : distance <= 110 ? 0.32 : 0.42
        streamCurve = distance <= 44 ? UnitBezier(0.22, 0.8, 0.25, 1) : UnitBezier(0.3, 0.1, 0.2, 1)
        streamClock.start()
        streamFrom = distance
        streamTarget = hold
        ensureHeadroom(for: start)
        tableView.contentOffset.y = start
        if streamLink == nil {
            let proxy = HQDisplayLinkProxy(owner: self) { vc, link in vc.streamStep(link) }
            let link = CADisplayLink(target: proxy, selector: #selector(HQDisplayLinkProxy.tick(_:)))   // motion-ok: the glide is refused under Reduce Motion in the guard above
            link.preferredFrameRateRange = HQMotion.interactiveFrameRate
            link.add(to: .main, forMode: .common)
            streamLink = link
        }
    }

    private func stopStreamGlide() {
        streamLink?.invalidate()
        streamLink = nil
        streamTarget = nil
        releaseHeadroom()
    }

    // MARK: Send lift (spec 06 §5.2)

    /// A send waiting for its bubble's first apply: the message and where the draft's text was drawn (view coordinates).
    private var pendingLift: (messageId: String, source: CGRect, at: CFTimeInterval)?

    /// The bubble rises from the composer: its text starts on the draft's (last line on the draft's last line, first
    /// character on the draft's), solid, while the bubble opens out around it; the rows above rise with it. A stand-in
    /// flies above the composer (the field's glass would blur the real row) and hands over to the row at the end.
    private struct Lift {
        var rowId: String
        var rowIndex: Int
        var layoutKey: TextLayoutKey?
        var standIn: ChatBubbleCell
        /// The start minus the real row's live place when the lift began (screen points, the rows' rise included): the
        /// stand-in sits at the row's live place plus this × (1 − progress), so it lands exactly on the row wherever the
        /// row ends up (a reply that lands mid-lift hands the rows' rise to the stream glide).
        var delta: CGPoint
        /// The rows' rise (content offset still owed) while the lift drives the offset.
        var growth: CGFloat
        var drivesOffset = true
        /// The tight shape around the text, inside the bubble (pad 6), opening to 24 pt beyond it.
        var startInsets: UIEdgeInsets
        var clock = LiftClock()
    }
    private var lift: Lift?
    private var liftLink: CADisplayLink?
    private var drivingLiftOffset = false
    static let liftDuration: CFTimeInterval = DeviceWord.isMac ? 0.24 : 0.34
    private static let liftCurve = DeviceWord.isMac ? UnitBezier(0.16, 1, 0.3, 1) : UnitBezier(0.22, 0.8, 0.25, 1)

    /// Starting offset from the lifting row's live top to its stand-in at progress 0. Clamping y ≥ 0 ensures a
    /// multiline send (after the composer shrinks) or a back-to-back send with carry-over growth never lifts through
    /// or touches the bubble directly above it.
    static func liftStartDelta(source: CGRect, rest: CGRect, text: CGRect, growth: CGFloat) -> CGPoint {
        CGPoint(x: source.minX - (rest.minX + text.minX),
                y: max(0, source.maxY - (rest.minY + text.maxY) - growth))
    }

    /// Starts the lift for the pending send if its bubble is in the table (called right after the apply that added
    /// it, with the content offset at the end). `growth`: how far the rows above moved up.
    private func beginLift(growth: CGFloat) -> Bool {
        guard let pending = pendingLift else { return false }
        if CACurrentMediaTime() - pending.at > 0.5 { pendingLift = nil; return false }
        guard let index = rows.lastIndex(where: { row in
            guard row.messageId == pending.messageId, case .bubble = row.kind else { return false }
            return true
        }) else { return false }        // not in this apply: wait for the one that brings it
        pendingLift = nil
        endLift()
        guard index < layouts.count, case .bubble(let b) = layouts[index].content else { return false }
        // [attachments] A bubble with photos or files lifts out of the tray and the text box together, and not at all
        // when it is taller than 60 % of the screen (docs/spec/1x-attachments.md §6.4 step 2).
        // [voice] A voice memo lifts out of the live-words + recorder box (or draft chip) as one fluid bubble.
        let hasMedia = !b.mediaGroups.isEmpty || !b.fileRows.isEmpty
        let isMemo = b.memo != nil
        let target: CGRect? = if isMemo {
            MemoBubbleLayout.liftBox(b)
        } else if hasMedia {
            AttachmentBubbleLayout.liftBox(b, text: ChatBubbleCell.textBox(b))
        } else {
            ChatBubbleCell.textBox(b)
        }
        guard let text = target, view.window != nil, !HQMotion.reduced,
              !(hasMedia && layouts[index].height > view.bounds.height * 0.6),
              layouts[index].height < (composer.frame.minY - view.safeAreaInsets.top) * 0.7 else { return false }
        let indexPath = IndexPath(row: index, section: 0)
        var foundCell = tableView.cellForRow(at: indexPath) as? ChatBubbleCell
        if foundCell == nil {
            tableView.layoutIfNeeded()
            foundCell = tableView.cellForRow(at: indexPath) as? ChatBubbleCell
        }
        guard let cell = foundCell else { return false }
        let rest = cell.contentView.convert(cell.contentView.bounds, to: view)
        let source = pending.source
        // `rest` is the row at the end (offset at its minimum); the lift starts with the rows `growth` lower.
        let delta = Self.liftStartDelta(source: source, rest: rest, text: text, growth: growth)
        let pad: CGFloat = dp(6)
        var inBubble = text.offsetBy(dx: -b.frame.minX, dy: -b.frame.minY)
        if hasMedia || isMemo {
            // [attachments] / [voice] The bubble opens out from the composer's box size as it rises.
            let w = min(inBubble.width, source.width), h = min(inBubble.height, source.height)
            inBubble = CGRect(x: inBubble.minX, y: isMemo ? inBubble.minY : inBubble.maxY - h, width: w, height: h)
        }
        let startInsets = UIEdgeInsets(top: max(0, inBubble.minY - pad), left: max(0, inBubble.minX - pad),
                                       bottom: max(0, b.frame.height - inBubble.maxY - pad),
                                       right: max(0, b.frame.width - inBubble.maxX - pad))
        let standIn = ChatBubbleCell.liftStandIn(rows[index], layout: layouts[index], width: rest.width, host: view, above: composer)
        cell.contentView.isHidden = true
        stopStreamGlide()
        lift = Lift(rowId: rows[index].id, rowIndex: index, layoutKey: layouts[index].key, standIn: standIn, delta: delta, growth: growth, startInsets: startInsets)
        ensureHeadroom(for: minOffset + growth)
        renderLift(progress: 0)
        let proxy = HQDisplayLinkProxy(owner: self) { vc, link in vc.liftStep(link) }
        let link = CADisplayLink(target: proxy, selector: #selector(HQDisplayLinkProxy.tick(_:)))   // motion-ok: the lift is refused under Reduce Motion in the guard above
        link.preferredFrameRateRange = HQMotion.interactiveFrameRate
        link.add(to: .main, forMode: .common)
        liftLink = link
        updateJumpButton()
        if Self.traceScroll {
            print(String(format: "[Lift] begin row=%@ delta=(%.1f, %.1f) growth=%.1f", rows[index].id, delta.x, delta.y, growth))
        }
        return true
    }

    /// One frame of the lift at eased progress `e` (0 → 1).
    private func renderLift(progress e: CGFloat) {
        guard let l = lift else { return }
        let r = 1 - e
        if l.drivesOffset {
            drivingLiftOffset = true
            tableView.contentOffset.y = minOffset + l.growth * r
            drivingLiftOffset = false
        }
        let index: Int
        if l.rowIndex < rows.count && rows[l.rowIndex].id == l.rowId {
            index = l.rowIndex
        } else if let found = rows.firstIndex(where: { $0.id == l.rowId }) {
            lift?.rowIndex = found
            index = found
        } else {
            endLift()
            return
        }
        guard let cell = tableView.cellForRow(at: IndexPath(row: index, section: 0)) else {
            endLift()
            return
        }
        if !cell.contentView.isHidden { cell.contentView.isHidden = true }   // reconfigured or a new cell
        // The real row's live place (it moves with the offset), plus the share of the flight still to go.
        let live = cell.contentView.convert(cell.contentView.bounds, to: view)
        l.standIn.frame = CGRect(x: live.minX + l.delta.x * r, y: live.minY + l.delta.y * r, width: live.width, height: live.height)
        if index < layouts.count, layouts[index].key != l.layoutKey {
            lift?.layoutKey = layouts[index].key
            l.standIn.contentView.frame = l.standIn.bounds
            l.standIn.configure(rows[index], layout: layouts[index])
        }
        let s = l.startInsets
        let open: CGFloat = -dp(24)
        l.standIn.setReveal(UIEdgeInsets(top: s.top + (open - s.top) * e, left: s.left + (open - s.left) * e,
                                         bottom: s.bottom + (open - s.bottom) * e, right: s.right + (open - s.right) * e))
    }

    @objc private func liftStep(_ link: CADisplayLink) {
        if AppVisibility.shared.isOccludedOrAway {
            endLift()
            return
        }
        guard var l = lift else { link.invalidate(); liftLink = nil; return }
        let t = l.clock.progress(timestamp: link.timestamp, targetTimestamp: link.targetTimestamp, duration: Self.liftDuration)
        lift = l
        renderLift(progress: CGFloat(Self.liftCurve.solve(t)))
        if Self.traceScroll {
            print(String(format: "[Lift] t=%.2f offset=%.1f min=%.1f standIn=%.1f", t, tableView.contentOffset.y, minOffset,
                         lift?.standIn.frame.minY ?? -1))
        }
        if t >= 1 { endLift() }
    }

    /// Ends the lift where it is headed: the row shows again, the stand-in goes.
    private func endLift() {
        liftLink?.invalidate()
        liftLink = nil
        guard let l = lift else { return }
        lift = nil
        l.standIn.removeFromSuperview()
        for cell in tableView.visibleCells where cell.contentView.isHidden { cell.contentView.isHidden = false }
        if let index = rows.firstIndex(where: { $0.id == l.rowId }),
           let cell = tableView.cellForRow(at: IndexPath(row: index, section: 0)) { cell.contentView.isHidden = false }
        if l.drivesOffset, following, glideLink == nil, streamLink == nil { tableView.contentOffset.y = minOffset }
        releaseHeadroom()
        updateBottomEdge()
        updateJumpButton()
    }

    // MARK: Holding the view still

    private struct RowRef {
        let id: String
        let index: Int
        /// The row's visual top in content coordinates (rect.maxY: the table is flipped).
        let maxY: CGFloat
    }

    private enum Anchor {
        /// Following the newest end. `refs`: rows on screen, to measure how far content moved at the newest end.
        case bottom(refs: [RowRef])
        /// Hold this row's visual top where it is (`top` = its maxY minus the offset). `fallbacks`: the rows under it on
        /// screen, held instead when an update replaced it (a Tool Calls style switch rebuilds a step block under new ids).
        case row(id: String, index: Int, top: CGFloat, fallbacks: [(id: String, index: Int, top: CGFloat)] = [])
    }

    private var minOffset: CGFloat { -tableView.contentInset.top }

    /// The transcript's top inset (the bar and the status line; the flipped table's `contentInset.bottom` less
    /// `glideHeadroom`).
    private var topInset: CGFloat = 0
    /// Room past the oldest row while a glide or the send lift holds the rows above their resting place. Verify round 2:
    /// in a chat shorter than the screen that offset lay past the end of the content, and UIKit pulled it back whenever
    /// it laid the table out — the rows showed at their final place for a frame and the motion started again from
    /// below (the memo bubble's restarts, the one-frame flash on a send or a reply's arrival).
    private var glideHeadroom: CGFloat = 0
    /// A width change seen while a pop-up came or went waits for its end (`viewDidLayoutSubviews`).
    private var widthCheckQueued = false
    #if targetEnvironment(macCatalyst)
    /// [mac-audit #4] A width change held back: off screen, or inside a live resize (`holdsWidthRelayout`).
    private var widthSettle: DispatchWorkItem?
    private var lastWidthChange: CFTimeInterval = 0
    private var widthSettled = false
    private var widthHeldOffScreen = false
    #endif

    /// [mac-audit #4] Owner 2026-11-02: dragging the Mac window's edge stalled it 0.3–0.9 s, each step of the live
    /// resize a full relayout (106 of them on Mac 650–667, `main.hang … window.resize×7`), and chats not in the window
    /// did the same. A chat off screen only notes the change and lays out once it is shown again; one on screen lays
    /// out at once for a single change (the sidebar folding, a chat opening) but holds back while the window is being
    /// resized, or while changes keep coming within 0.3 s, until the width has rested 150 ms. Meanwhile the rows keep
    /// their old width (centred in the pane as before) and only the composer follows the edge.
    private func holdsWidthRelayout() -> Bool {
        #if targetEnvironment(macCatalyst)
        guard let window = view.window else {
            widthHeldOffScreen = true
            return true
        }
        let now = CACurrentMediaTime()
        let resizing = window.windowScene?.effectiveGeometry.isInteractivelyResizing == true
        let soon = now - lastWidthChange < 0.3
        lastWidthChange = now
        if !widthSettled && (resizing || soon) {
            widthSettle?.cancel()
            let settle = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.widthSettle = nil
                self.widthSettled = true
                self.view.setNeedsLayout()
                self.view.layoutIfNeeded()
                self.widthSettled = false
            }
            widthSettle = settle
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: settle)
            return true
        }
        widthSettle?.cancel()
        widthSettle = nil
        return false
        #else
        return false
        #endif
    }

    /// Makes `offset` reachable for the motion about to start (a no-op when the chat is taller than the screen).
    private func ensureHeadroom(for offset: CGFloat) {
        let maxOffset = tableView.contentSize.height + topInset - tableView.bounds.height
        let need = ceil(max(0, offset - maxOffset)) + 1
        guard offset > maxOffset, need > glideHeadroom else { return }
        glideHeadroom = need
        tableView.contentInset.bottom = topInset + glideHeadroom
    }

    /// The motion is over: the extra room goes, once nothing sits in it.
    private func releaseHeadroom() {
        guard glideHeadroom > 0, streamLink == nil, liftLink == nil, glideLink == nil else { return }
        let maxOffset = max(minOffset, tableView.contentSize.height + topInset - tableView.bounds.height)
        guard tableView.contentOffset.y <= maxOffset + 0.5 else { return }
        glideHeadroom = 0
        tableView.contentInset.bottom = topInset
    }

    private var isAtBottom: Bool { tableView.contentOffset.y <= minOffset + 2 }

    private func visibleRefs() -> [RowRef] {
        guard let visible = tableView.indexPathsForVisibleRows else { return [] }
        return visible.sorted { $0.row > $1.row }.prefix(6).compactMap { ip in
            ip.row < rows.count ? RowRef(id: rows[ip.row].id, index: ip.row, maxY: tableView.rectForRow(at: ip).maxY) : nil
        }
    }

    private func captureAnchor() -> Anchor {
        if let hold = holdRowId, let index = rows.firstIndex(where: { $0.id == hold }) {
            holdRowId = nil
            let rect = tableView.rectForRow(at: IndexPath(row: index, section: 0))
            return .row(id: hold, index: index, top: rect.maxY - tableView.contentOffset.y)
        }
        if following || rows.isEmpty { return .bottom(refs: visibleRefs()) }
        // The row at the visual top of the screen (the highest index on screen), and the rows under it as fallbacks.
        var visible = tableView.indexPathsForVisibleRows ?? []
        if visible.isEmpty {
            tableView.layoutIfNeeded()
            visible = tableView.indexPathsForVisibleRows ?? []
        }
        guard let top = visible.max(by: { $0.row < $1.row }) else {
            return .bottom(refs: [])
        }
        let rect = tableView.rectForRow(at: top)
        let fallbacks = visible.filter { $0.row != top.row && $0.row < rows.count }.sorted { $0.row > $1.row }.prefix(8).map { ip in
            (id: rows[ip.row].id, index: ip.row, top: tableView.rectForRow(at: ip).maxY - tableView.contentOffset.y)
        }
        return .row(id: rows[top.row].id, index: top.row, top: rect.maxY - tableView.contentOffset.y, fallbacks: Array(fallbacks))
    }

    /// Puts the view back where the anchor says. For `.bottom`, returns how far the content on screen moved up
    /// (growth at the newest end).
    /// `carry`: how far a stream glide still had to go when the update landed (where the text was, above the end).
    @discardableResult
    private func restore(_ anchor: Anchor, carry: CGFloat = 0) -> CGFloat {
        switch anchor {
        case .bottom(let refs):
            var growth: CGFloat = 0
            for ref in refs {
                if let index = findRow(ref.id, near: ref.index) {
                    growth = tableView.rectForRow(at: IndexPath(row: index, section: 0)).maxY - ref.maxY
                    break
                }
            }
            if Self.traceScroll {
                print(String(format: "[Scroll] restore(.bottom) growth=%.1f glide=%d offset=%.1f min=%.1f", growth,
                             glideLink != nil ? 1 : 0, tableView.contentOffset.y, minOffset))
            }
            if glideLink != nil {
                // The jump glide owns the offset and lands on the live end by itself. Keep what's on screen still
                // (move by the growth) and let the glide carry on from there.
                if abs(growth) > 0.01 {
                    tableView.contentOffset.y += growth
                    glideStart = (GlideClock.started(), tableView.contentOffset.y)
                }
                AppLog.trace("scroll", "restore \(logTag): jump glide in flight, growth=\(Int(growth))")
            } else if following {
                tableView.contentOffset.y = minOffset
                AppLog.trace("scroll", "restore \(logTag): stayed pinned to bottom, growth=\(Int(growth))")
                // Where the text was before this update: the hold, if it engages, glides from there.
                holdReplyTopIfNeeded(glideFrom: isLiveForGlide ? minOffset + carry + max(0, growth) : nil)
            }
            return growth
        case .row(let id, let guess, let held, let fallbacks):
            // The first of the rows on screen that the update kept (verify round 2: a style switch replaced the top
            // row's step block, the hold fell through, and the row being read moved by the block's change in height).
            var found: (index: Int, top: CGFloat)?
            for ref in [(id: id, index: guess, top: held)] + fallbacks {
                if let index = findRow(ref.id, near: ref.index) { found = (index, ref.top); break }
            }
            guard let (index, top) = found else {
                AppLog.trace("scroll", "restore \(logTag): held row gone, \(following ? "back to bottom" : "left where it was")")
                if following && glideLink == nil { tableView.contentOffset.y = minOffset }
                else if !following && isAtBottom { resumeFollowing() }
                return 0
            }
            let rect = tableView.rectForRow(at: IndexPath(row: index, section: 0))
            let maxOffset = max(minOffset, tableView.contentSize.height + topInset - tableView.bounds.height)
            tableView.contentOffset.y = min(maxOffset, max(minOffset, rect.maxY - top))
            if following && !isAtBottom { following = false }
            else if !following && isAtBottom { resumeFollowing() }
            AppLog.trace("scroll", "restore \(logTag): kept the reader's place at row \(index)")
            return 0
        }
    }

    private func findRow(_ id: String, near guess: Int) -> Int? {
        if rows.isEmpty { return nil }
        let g = min(max(0, guess), rows.count - 1)
        for delta in 0..<rows.count {
            let a = g + delta, b = g - delta
            if a < rows.count, rows[a].id == id { return a }
            if b >= 0, rows[b].id == id { return b }
            if a >= rows.count && b < 0 { break }
        }
        return nil
    }

    // MARK: [notify] Landing on the reply an alert was for

    /// Owner 2026-11-19, a task's reply alert: "I could not read the chat. It wasn't showing me what I was needing to
    /// see." Every chat opened at its newest end, so a reply taller than the screen showed its last lines. A chat
    /// opened for a reply (an alert, the peek, a task's "New reply") lands with the newest reply's top 4 pt under the
    /// bar when the reply is taller than the room, else at the end (spec 3x-transcript §4.1, "reply read from its
    /// top"; spec 06 §5.3's hold, on arrival). It is applied again while the open's reads change the rows or the bar
    /// changes height (the cache, the first page, the tail read, a task rolling up to its bar), until you scroll, send
    /// or jump, or `landingSeconds` pass.
    private var landingUntil: CFTimeInterval = 0
    private static let landingSeconds: CFTimeInterval = 12
    /// A tapped alert's chat, for whichever screen opens it next (Bots, Sessions, a task's page).
    static var landsNext: (stored: String, at: CFTimeInterval)?

    /// Opens on the newest reply's top (not the task's top, nor the reply's end).
    func opensAtReply() {
        leadPinEnded = true
        landingUntil = CACurrentMediaTime() + Self.landingSeconds
    }

    /// Already on show: to the newest reply's top now, and again as the rows change.
    func landOnNewestReply() {
        opensAtReply()
        landOnReplyIfAsked()
    }

    private func endLanding() { landingUntil = 0 }

    /// The screen for the chat a tapped alert named takes the landing (`landsNext`).
    private func claimLandsNext() {
        guard let next = Self.landsNext else { return }
        guard CACurrentMediaTime() - next.at < Self.landingSeconds else { Self.landsNext = nil; return }
        guard let live = session as? LiveChatSession, live.storedSessionId == next.stored || live.resolvedStoredId == next.stored else { return }
        Self.landsNext = nil
        opensAtReply()
    }

    /// The first message of the bot's newest run (everything after your last message); nil while yours is the newest.
    private func newestReplyStart() -> String? {
        let messages = session.messages
        guard let last = messages.indices.last, messages[last].role != .user else { return nil }
        var start = last
        while start > 0, messages[start - 1].role != .user { start -= 1 }
        // No message of yours above it (a job's chat): the newest reply alone.
        if start == 0, messages[0].role != .user { return messages.last(where: { $0.role == .assistant })?.id ?? messages[last].id }
        return messages[start].id
    }

    #if targetEnvironment(macCatalyst)
    // MARK: [tab-memory] Where the chat was read

    private func keepReadingSpot() {
        guard isViewLoaded, didAppear, let key = paneMemoryKey else { return }
        if pendingReadingSpot != nil, !readingSpotHeld { return }   // left before it got back there: the spot it had stays
        pendingReadingSpot = nil
        guard !rows.isEmpty, !isAtBottom,
              let visible = tableView.indexPathsForVisibleRows?.filter({ $0.row < rows.count }).sorted(by: { $0.row < $1.row }),
              !visible.isEmpty else {
            Self.readingSpots[key] = nil
            return
        }
        let middle = visible[visible.count / 2]
        Self.readingSpots[key] = (rows[middle.row].id, tableView.contentOffset.y - tableView.rectForRow(at: middle).minY)
        AppLog.trace("scroll", "tab memory: \(logTag) left scrolled up, its place kept")
    }

    private func askForReadingSpot() {
        guard pendingReadingSpot == nil, let key = paneMemoryKey, let spot = Self.readingSpots[key] else { return }
        pendingReadingSpot = spot
        readingSpotUntil = CACurrentMediaTime() + 3
        readingSpotRevealAsked = false
        readingSpotHeld = false
        tableView.layoutIfNeeded()
        goToReadingSpot()
    }

    private func goToReadingSpot() {
        guard let spot = pendingReadingSpot else { return }
        guard CACurrentMediaTime() < readingSpotUntil else { pendingReadingSpot = nil; return }
        guard isViewLoaded, !rows.isEmpty else { return }
        if tableView.isTracking || tableView.isDragging || tableView.isDecelerating {
            if readingSpotHeld { pendingReadingSpot = nil }   // you scrolled: yours from here
            return
        }
        guard let index = rows.firstIndex(where: { $0.id == spot.row }) else {
            // Built but not shown yet (far up a long chat): shown first, as Find does; gone from the chat: forgotten.
            if let all = model.allRows.firstIndex(where: { $0.id == spot.row }) {
                if !readingSpotRevealAsked {
                    readingSpotRevealAsked = true
                    model.reveal(all - model.shownCount + 20)
                    requestApply(urgent: true)
                }
            } else {
                pendingReadingSpot = nil
            }
            return
        }
        // The rows below it are still being measured as it appears (`startFill`): each pass moves it, so it is held
        // on its row a moment longer, then let go. Seen 2026-11-28: let go at once, it came back ~80 pt low.
        if !readingSpotHeld {
            readingSpotHeld = true
            readingSpotUntil = CACurrentMediaTime() + 0.7
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.72) { [weak self] in self?.pendingReadingSpot = nil }
            AppLog.trace("scroll", "tab memory: \(logTag) back where it was read")
        }
        leadPinEnded = true
        stopGlide()
        stopStreamGlide()
        following = false
        anchorMessageId = nil
        let maxOffset = max(minOffset, tableView.contentSize.height + topInset - tableView.bounds.height)
        let target = min(maxOffset, max(minOffset, tableView.rectForRow(at: IndexPath(row: index, section: 0)).minY + spot.offset))
        guard abs(tableView.contentOffset.y - target) > 0.5 else { return }
        tableView.contentOffset.y = target
        updateJumpButton()
        updateBottomEdge()
        revealIfNeeded()
    }
    #endif

    private func landOnReplyIfAsked() {
        guard landingUntil > 0 else { return }
        guard CACurrentMediaTime() < landingUntil else { endLanding(); return }
        guard isViewLoaded, !rows.isEmpty, glideLink == nil, lift == nil, !tableView.isTracking, !tableView.isDecelerating,
              let id = newestReplyStart(), rows.contains(where: { $0.messageId == id }) else { return }
        anchorMessageId = id
        // A reply still streaming: the hold takes it from here, as for a reply you watch arrive.
        if streamLink != nil { if following { holdReplyTopIfNeeded() }; return }
        following = true
        tableView.contentOffset.y = minOffset
        holdReplyTopIfNeeded()
    }

    /// While following a new reply: once its top would pass under the bar, stop following and keep the top in
    /// place, 4 pt below the bar (spec 06 §5.3).
    private func holdReplyTopIfNeeded(glideFrom start: CGFloat? = nil) {
        guard following, glideLink == nil, let anchorId = anchorMessageId else { return }
        var top: Int?
        for i in 0..<min(rows.count, 400) where rows[i].messageId == anchorId { top = i }
        guard let top else { return }
        let replyTop = tableView.rectForRow(at: IndexPath(row: top, section: 0)).maxY
        let visibleTop = tableView.contentOffset.y + tableView.bounds.height - topInset
        if replyTop + dp(4) > visibleTop {
            following = false
            holdingAnchor = true
            stopStreamGlide()
            let hold = replyTop + dp(4) - tableView.bounds.height + topInset
            if Self.traceScroll { print(String(format: "[Scroll] hold engages: from %.1f to %.1f", start ?? -1, hold)) }
            AppLog.trace("scroll", "hold engages \(logTag): reply passed the bar, following stopped")
            if let start, start > hold + 0.5 {
                startHoldGlide(from: start, to: hold)
            } else {
                tableView.contentOffset.y = hold
            }
        }
    }

    // MARK: Background fill of older rows

    /// Measures hidden rows (in order from the shown boundary), then builds older messages in chunks, one serial
    /// utility job at a time. Nothing here touches the table: rows are shown by `revealIfNeeded` as the reader nears
    /// them, so the fill never lands on the main thread in big applies.
    private func startFill() {
        guard didAppear, isViewLoaded, viewOnScreen, !fillInFlight else { return }
        // Keep enough measured rows for a fast scroll. Paging and Find can reveal farther on demand.
        if model.measuredHidden >= Self.fillBatch * 2 && pendingFindRow == nil { return }
        if let batch = model.nextToMeasure(max: Self.fillBatch), let firstId = batch.first?.id {
            fillInFlight = true
            fillDoneLogged = false
            let box = UncheckedSendable(Array(batch))
            let width = layoutWidth, style = style, generation = fillGeneration, token = fillToken
            fillQueue.async { [weak self] in
                for row in box.value {
                    if token.value.isCancelled { break }
                    _ = TextLayout.layout(row, width: width, style: style)
                }
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.fillInFlight = false
                    if generation == self.fillGeneration { self.model.markMeasured(box.value.count, firstId: firstId) }
                    self.revealIfNeeded()
                    self.startFill()
                }
            }
            return
        }
        if let range = model.nextChunk(size: Self.chunkMessages) {
            buildChunk(range)
            return
        }
        if !fillDoneLogged {
            fillDoneLogged = true
            ChatPerf.mark("chat.fill.done rows=\(rows.count) built=\(model.allRows.count)")
        }
    }

    /// Builds and measures older messages off the main thread; their rows join the hidden old end.
    private func buildChunk(_ range: Range<Int>) {
        ChatPerf.mark("chat.buildChunk \(range)")
        fillInFlight = true
        fillDoneLogged = false
        let snapshot = input()
        let generation = model.generation, fill = fillGeneration, token = fillToken
        let width = layoutWidth, style = style
        fillQueue.async { [weak self] in
            let built = token.value.isCancelled ? [] : ChatRowBuilder.build(snapshot, range: range)
            for row in built {
                if token.value.isCancelled { break }
                _ = TextLayout.layout(row, width: width, style: style)
            }
            let box = UncheckedSendable(built)
            DispatchQueue.main.async {
                guard let self else { return }
                self.fillInFlight = false
                if fill == self.fillGeneration {
                    self.model.appendBuilt(box.value, range: range, generation: generation, measured: true)
                }
                self.revealIfNeeded()
                self.startFill()
            }
        }
    }

    /// Near the oldest shown row (within 2 screens): show more rows at the old end. Measured rows show at once; with
    /// none measured yet, the reader at the very end gets rows measured off the main thread first.
    private func revealIfNeeded() {
        guard didAppear, isViewLoaded, viewOnScreen, !revealing, !layoutInFlight, model.hiddenOlder > 0 else { return }
        let h = max(1, tableView.bounds.height)
        let remaining = tableView.contentSize.height + topInset - (tableView.contentOffset.y + h)
        guard remaining < h * 2 else { return }
        let average = rows.isEmpty ? 60 : max(16, tableView.contentSize.height / CGFloat(rows.count))
        var count = max(40, Int(h * 4 / average), rows.count / 2)
        if model.measuredHidden > 0 {
            count = min(count, model.measuredHidden)
        } else if remaining > h / 2 {
            return   // the fill measures them first
        }
        revealing = true
        model.reveal(count)
        requestApply(urgent: true)
        revealing = false
        startFill()
    }

    /// Back at the newest end: hide the old rows beyond six screens again, so the table stays small while replies
    /// stream. Runs when scrolling settles (its timer doesn't fire while a finger is down).
    private func scheduleTrim() {
        guard rows.count > 160 else { return }
        trimTimer?.invalidate()
        let timer = Timer(timeInterval: 0.35, repeats: false) { [weak self] _ in MainActor.assumeIsolated { self?.trimIfFar() } }
        RunLoop.main.add(timer, forMode: .default)
        trimTimer = timer
    }

    private func trimIfFar() {
        trimTimer = nil
        guard isViewLoaded, !layoutInFlight, glideLink == nil, !tableView.isTracking, !tableView.isDecelerating else { return }
        let h = max(1, tableView.bounds.height)
        let fromEnd = tableView.contentOffset.y - minOffset + h      // content from the newest end to the screen's top
        guard fromEnd < h * 2 else { return }
        var y: CGFloat = 0, keep = 0
        while keep < layouts.count && (y < fromEnd + h * 6 || keep < 40) {
            y += layouts[keep].height
            keep += 1
        }
        guard rows.count > keep + max(100, keep / 2) else { return }
        ChatPerf.mark("chat.trim \(rows.count) → \(keep)")
        model.hide(keeping: keep)
        requestApply(urgent: true)
    }

    /// Width or text size changed: measure the newest screen again synchronously and refill the rest.
    private var themeWatch: NSObjectProtocol?      // [desktoplook]
    private var backdropWatch: NSObjectProtocol?   // [backdrop]
    private var muteWatch: UUID?                   // UX study #248: the title's muted bell

    #if DEBUG
    /// [mac-audit B] Full relayouts so far, for `-HQDebugMacShotsResize`.
    static var debugRelayouts = 0
    func debugRelayout() { relayoutEverything(reason: "debug") }
    #endif

    private func relayoutEverything(reason: String, widthOnly: Bool = false) {
        #if DEBUG
        Self.debugRelayouts += 1
        #endif
        let span = MainTrail.begin("chat.relayout")       // [diagnostics] build 292
        defer { MainTrail.end(span) }
        let place = readingPlace()   // [mac-feel] before anything moves
        endLift()
        fillGeneration += 1
        let height = view.bounds.height > 0 ? view.bounds.height : 874
        TextLayout.screenHeight = view.window?.bounds.height ?? TextLayout.screenHeight   // [m9/ipad] the window's, not the screen's
        if widthOnly {
            // Width doesn't change row identities. Keep the existing table and its exact
            // heights as estimates instead of rebuilding down to a distant reading place.
            model.invalidateHiddenMeasurements()
            pendingLayouts = IndexSet(rows.indices)
            repairLayouts()
            startFill()
            return
        }
        model.rebuildAll(input(), syncMessages: Self.openingMessageCount(session.messages, height: height), oldestShown: place?.messageId)
        layoutInitialScreen(height: height, whole: place != nil)
        UIView.performWithoutAnimation { tableView.reloadData(); tableView.layoutIfNeeded() }
        repairLayouts()
        let kept = place.map(restore) ?? false
        if !kept {
            following = true
            tableView.contentOffset.y = minOffset
        }
        fillDoneLogged = false
        AppLog.trace("chatui", "apply \(logTag): full reload (\(reason)), not animated, \(rows.count) rows\(kept ? ", reading place kept" : "")")
        startFill()
    }

    /// [mac-feel] Where the reader is, for a relayout to put back: the row under the top of the room (just below the
    /// bar) and how far up that row the line is (0 its bottom edge, 1 its top).
    private struct ReadingPlace {
        let rowId: String
        let messageId: String
        let index: Int
        let fraction: CGFloat
        let text: ReadingLine?
    }

    /// Use the measured line map, not TextKit's opportunistic draw pool. A table's
    /// padding belongs to its row, and a code header belongs to the block itself.
    struct ReadingLine {
        let block: Int
        enum Point {
            case line(piece: Int, character: Int)
            case tableRow(Int)
            case blockTop
        }
        let point: Point
        let offset: CGFloat

        static func capture(_ layout: RowLayout, y: CGFloat) -> ReadingLine? {
            guard case .bubble(let bubble) = layout.content else { return nil }
            for (i, block) in bubble.blocks.enumerated() {
                let inside = y - bubble.frame.minY - block.frame.minY
                guard inside >= 0, inside < block.frame.height else { continue }
                let local = inside - block.textFrame.minY
                if local >= 0, local < block.textFrame.height {
                    for (j, piece) in block.pieces.enumerated() where piece.frame.minY <= local && local < piece.frame.maxY {
                        let dy = local - piece.frame.minY
                        if let line = piece.lines.last(where: { $0.y <= dy }) ?? piece.lines.first {
                            return ReadingLine(block: i, point: .line(piece: j, character: line.character), offset: dy - line.y)
                        }
                    }
                    if let grid = block.grid, let row = grid.rows.lastIndex(where: { $0 <= local }) {
                        return ReadingLine(block: i, point: .tableRow(row), offset: local - grid.rows[row])
                    }
                }
                return ReadingLine(block: i, point: .blockTop, offset: inside)
            }
            return nil
        }

        func position(in layout: RowLayout) -> CGFloat? {
            guard case .bubble(let bubble) = layout.content, bubble.blocks.indices.contains(block) else { return nil }
            let placed = bubble.blocks[block]
            let top = bubble.frame.minY + placed.frame.minY
            switch point {
            case .blockTop: return top + min(offset, placed.frame.height)
            case .tableRow(let row):
                guard let grid = placed.grid, grid.rows.indices.contains(row) else { return nil }
                return top + placed.textFrame.minY + grid.rows[row] + offset
            case .line(let piece, let character):
                guard placed.pieces.indices.contains(piece) else { return nil }
                let part = placed.pieces[piece]
                guard let line = part.lines.last(where: { $0.character <= character }) else { return nil }
                return top + placed.textFrame.minY + min(placed.textFrame.height, part.frame.minY + line.y + offset)
            }
        }
    }

    /// Both iPad and Mac can be deep in history. Capturing the anchor must never scan the prefix.
    private func readingPlace() -> ReadingPlace? {
        guard !following, !isAtBottom, isViewLoaded, tableView.window != nil, tableView.bounds.height > 0, !rows.isEmpty else { return nil }
        // The table is inverted: its far end is the top of the screen.
        let line = tableView.contentOffset.y + tableView.bounds.height - topInset
        let under = tableView.indexPathForRow(at: CGPoint(x: tableView.bounds.midX, y: line - 1))
        guard let path = under ?? tableView.indexPathsForVisibleRows?.max(), path.row < rows.count else { return nil }
        let rect = tableView.rectForRow(at: path)
        let fraction = rect.height > 0 ? min(1, max(0, (line - rect.minY) / rect.height)) : 1
        let text = ReadingLine.capture(layouts[path.row], y: rect.maxY - line)
        return ReadingPlace(rowId: rows[path.row].id, messageId: rows[path.row].messageId,
                            index: path.row, fraction: fraction, text: text)
    }

    /// Puts the same line of the same row back under the top of the room. False when the row is gone or the place
    /// comes out at the newest end: the caller follows the newest message.
    private func restore(_ place: ReadingPlace) -> Bool {
        guard let index = findRow(place.rowId, near: place.index) else { return false }
        let rect = tableView.rectForRow(at: IndexPath(row: index, section: 0))
        let line = place.text?.position(in: layouts[index]).map { rect.maxY - $0 } ?? (rect.minY + place.fraction * rect.height)
        let target = line - tableView.bounds.height + topInset
        let maxOffset = max(minOffset, tableView.contentSize.height + topInset - tableView.bounds.height)
        guard target > minOffset + 2 else { return false }
        following = false
        tableView.contentOffset.y = min(maxOffset, target)
        updateJumpButton()
        updateBottomEdge()
        return true
    }

    // MARK: Scrolling

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        if drivingLiftOffset { return }
        SelectionQuoteBar.current?.refit(in: self)
        if scrollView.isDecelerating { lastMomentum = CACurrentMediaTime() }
        let y = scrollView.contentOffset.y
        if abs(y - lastWarmOffset) > 1 {
            warmAhead(towardOlder: y > lastWarmOffset)
            lastWarmOffset = y
        }
        if !updatingInsets, scrollView.isTracking || scrollView.isDragging || scrollView.isDecelerating {
            if scrollView.isTracking { leadPinEnded = true; endLanding() }   // [tasks] your scroll wins
            let atBottom = isAtBottom
            if atBottom != following {
                if atBottom {
                    resumeFollowing()
                } else {
                    following = false
                    anchorMessageId = nil
                }
            }
        }
        updateJumpButton()
        updateBottomEdge()
        if glideHeadroom > 0 { releaseHeadroom() }
        loadOlderIfNear()
        revealIfNeeded()
        let tall = tableView.bounds.height
        for cell in tableView.visibleCells where cell.bounds.height > tall {
            (cell as? ChatBaseCell)?.updateWindowRect(in: tableView)
        }
        activity.viewportChanged()
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        if !following && isAtBottom { resumeFollowing() }
        scheduleTrim()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate {
            if !following && isAtBottom { resumeFollowing() }
            scheduleTrim()
        }
    }

    /// Within six screens of the oldest loaded row (counting built rows not shown yet at their average height), with
    /// every message built: page older history in. Waiting until every built row was shown and the reader was 1.5
    /// screens from the end left ~0.13 s of runway at 10,000 pt/s, and a fast flick ran into the end of the loaded
    /// rows at a page boundary (verification round 2). Also checked after updates, since a reader parked at the end
    /// produces no scroll events.
    private func loadOlderIfNear() {
        let table = tableView
        let h = max(1, table.bounds.height)
        let remaining = table.contentSize.height + topInset - (table.contentOffset.y + h)
        let average = rows.isEmpty ? 60 : max(16, table.contentSize.height / CGFloat(rows.count))
        let ahead = remaining + CGFloat(model.hiddenOlder) * average
        if ahead < h * 6 && model.builtFrom == 0 && session.hasOlder && !session.isLoadingOlder {
            ChatPerf.mark(String(format: "chat.loadOlder ahead %.1f screens (shown rows %.1f)", ahead / h, remaining / h))
            session.loadOlder()
        }
        updateEarlierPill(remaining: remaining)
    }

    // MARK: [transcript] Earlier messages (docs/spec/3x-transcript.md §4.2)

    private func installEarlierPill() {
        earlierPill.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(earlierPill)
        // [Mac AAA 2026-11-17] As the Find bar and the notice: in the empty status line's place (`earlierGap`). The
        // iPhone and iPad too since owner 2026-11-22 (it sat a whole empty status line under the title there).
        let earlierTop = earlierPill.topAnchor.constraint(equalTo: statusPill.bottomAnchor, constant: earlierGap)
        earlierPillTop = earlierTop
        NSLayoutConstraint.activate([
            earlierPill.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            earlierTop,
            earlierPill.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -dp(48)),
            earlierPill.widthAnchor.constraint(lessThanOrEqualToConstant: ReadableColumn.maxWidth - dp(48)),
        ])
        earlierPill.onLoad = { [weak self] in
            guard let self else { return }
            if let paging = self.session as? ChatOlderPaging, paging.olderFailed { paging.retryOlder() } else { self.session.loadOlder() }
            self.loadOlderIfNear()
        }
    }

    /// Shown only while the reader is at the top of what is loaded (every built row on show) and there is more before it.
    private func updateEarlierPill(remaining: CGFloat) {
        let atTop = remaining < 120 && model.builtFrom == 0 && model.hiddenOlder == 0 && !rows.isEmpty
        let failed = (session as? ChatOlderPaging)?.olderFailed == true
        let state: ChatEarlierPill.State
        // While finding, the find bar's own Search Earlier Messages row pages earlier messages in instead.
        if !atTop || !session.hasOlder || findInset > 0 || transcriptCovered { state = .hidden }
        else if session.isLoadingOlder { state = .loading }
        else if failed { state = .failed }
        else { state = .idle }
        let offline: Bool = if case .offline = session.connection { true } else { false }
        let before = earlierPill.state
        earlierPill.set(state, offline: offline)
        // The room kept under the pill (`earlierRoom`) follows whether there is more before, and the failure's height.
        if earlierPill.state != before { updateInsets() }
    }

    /// Owner 2026-11-22: the pill stood over the top of what is loaded ("Today 7:13 AM"). While there are earlier
    /// messages to show, the transcript's top rests under the pill's foot (the y it must reach, from the view's top), so
    /// arriving at the top shows the pill above the first row, never on it. Not on the Mac: its pill is the status
    /// capsule's 34 pt sibling and the transcript already starts under it.
    private var earlierRoom: CGFloat {
        guard !DeviceWord.isMac, isViewLoaded, session.hasOlder, findInset == 0, !transcriptCovered else { return 0 }
        let words = statusPill.text == nil ? 0 : ChatMetrics.statusLineHeight + ChatMetrics.underBarGap
        let pillTop = view.safeAreaInsets.top + ChatMetrics.statusPillTop + words
        return pillTop + max(48, earlierPill.bounds.height) + dp(8)
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        if scrollView === tableView, !rows.isEmpty { onEngage?(.drag) }   // [tasks] the pinned panel rolls up
        topClimb = nil   // [status-bar-top] your scroll wins
        endLift()
        stopGlide()
        stopStreamGlide()
        if !following { anchorMessageId = nil }
        trimTimer?.invalidate()
        trimTimer = nil
    }

    /// [macpass-chat r5] The model panel opens under the composer, so the jump arrow (added after the composer) drew on
    /// top of the panel's corner, over its YOLO switch. The arrow goes under the panel; it never overlaps the composer.
    func tuckJumpButton(under panel: UIView) {
        guard panel.superview === view else { return }
        view.insertSubview(jumpButton, belowSubview: panel)
    }

    private func updatePortalDockFade() {
        #if !targetEnvironment(macCatalyst)
        guard !portalDock.isHidden else { return }
        let wantScrolled = jumpButton.isShown
        let target = -((wantScrolled ? PortalDockBand.scrolledFade : PortalDockBand.fade) + PortalDockBand.boxRise)
        if portalDock.scrolled != wantScrolled { portalDock.scrolled = wantScrolled }
        if portalDockTop?.constant != target { portalDockTop?.constant = target }
        #endif
    }

    private func updateJumpButton() {
        defer {
            voice.talkTipCheck()   // [talk] the Talk tip steps aside for the jump button
            updatePortalDockFade()
        }
        if streamLink != nil || lift != nil { jumpButton.setShown(false); return }
        if promptDockCrowdsJump { jumpButton.setShown(false); return }   // [questions]
        if transcriptCovered { jumpButton.setShown(false); return }   // [tasks] the task covers the chat
        if lead != nil, rows.isEmpty { jumpButton.setShown(false); return }   // [tasks] a task's page, no chat yet: nothing newer
        #if DEBUG
        // [desktop-frost] Screenshots of the approval state: `-HQDebugJumpApproval YES` shows it as if one waited.
        if UserDefaults.standard.bool(forKey: "HQDebugJumpApproval") { jumpButton.setApproval(true); jumpButton.setShown(true); return }
        #endif
        let approvalOut = approvalOutOfSight
        if approvalOut {
            jumpButton.setMode(.approval)
            jumpButton.setShown(true)
            return
        }
        // DECISION (L422): with the approval's buttons in sight the plain jump arrow would sit over Run; the card is the
        // newest thing in the chat, so there is nothing below it to jump to.
        if approvalIndex != nil, promptDock == nil {
            jumpButton.setMode(.latest)
            jumpButton.setShown(false)
            return
        }
        // [asks] Priority 2: a waiting ask card scrolled out of view surfaces a "Question waiting" jump capsule.
        if let askDirection = waitingAskOutOfSight {
            jumpButton.setMode(.ask(up: askDirection))
            jumpButton.setShown(true)
            return
        }
        jumpButton.setMode(.latest)
        let away = tableView.contentOffset.y - minOffset > 120
        jumpButton.setShown(away || (!following && glideLink == nil && tableView.contentOffset.y - minOffset > 2))
    }

    // MARK: Jump to waiting ask ([asks])

    /// Recomputes cached prompt row indices in a single pass whenever `rows` changes, turning 3× O(N) scans per
    /// `scrollViewDidScroll` frame into O(1) reads.
    private func syncPromptRowIndexes() {
        guard rowIndexesDirty else { return }
        rowIndexesDirty = false
        var approval: Int?
        var waitingAsk: Int?
        for (i, row) in rows.enumerated() {
            if approval == nil && row.id == Self.approvalRowId {
                approval = i
            }
            if waitingAsk == nil, case .prompt(let p) = row.kind, case .ask(let card) = p.kind, card.waiting {
                waitingAsk = i
            }
            if approval != nil && waitingAsk != nil { break }
        }
        cachedApprovalIndex = approval
        cachedWaitingAskIndex = waitingAsk
    }

    /// Index of the newest active waiting ask row (lowest index in the inverted table).
    private var waitingAskIndex: Int? {
        syncPromptRowIndexes()
        return cachedWaitingAskIndex
    }

    /// Returns `true` if the waiting ask is scrolled above the viewport, `false` if below, or `nil` if wholly visible
    /// (or no waiting ask exists).
    private var waitingAskOutOfSight: Bool? {
        guard let index = waitingAskIndex, promptDock == nil else { return nil }
        let path = IndexPath(row: index, section: 0)
        if let cell = tableView.cellForRow(at: path) {
            let rect = view.convert(cell.bounds, from: cell)
            let visibleTop = view.safeAreaInsets.top
            let visibleBottom = composer.frame.minY
            // Consider visible if at least part of the card's action area is inside the safe viewport.
            if rect.maxY > visibleTop + dp(44) && rect.minY < visibleBottom - dp(44) { return nil }
            return rect.midY < visibleTop
        }
        let visibleRows = tableView.indexPathsForVisibleRows?.map(\.row) ?? []
        guard let minVisible = visibleRows.min(), let maxVisible = visibleRows.max() else { return nil }
        // Inverted table: higher row index = older = higher up on screen.
        if index > maxVisible { return true }
        if index < minVisible { return false }
        return nil
    }

    func jumpToWaitingAsk() {
        guard let index = waitingAskIndex else { return }
        leadPinEnded = true
        Haptics.play(.selection)
        endLift(); stopGlide(); stopStreamGlide()
        anchorMessageId = nil
        tableView.setContentOffset(tableView.contentOffset, animated: false)
        let path = IndexPath(row: index, section: 0)
        following = index == 0
        tableView.scrollToRow(at: path, at: .middle, animated: !HQMotion.reduced)
        DispatchQueue.main.asyncAfter(deadline: .now() + (HQMotion.reduced ? 0.05 : 0.35)) { [weak self] in
            self?.updateJumpButton()
        }
    }

    // MARK: Jump to approval (L422)

    private var approvalIndex: Int? {
        syncPromptRowIndexes()
        return cachedApprovalIndex
    }

    /// The approval's Run / Reject row, in this view's coordinates; nil when its cell is not on screen.
    private func approvalActionsRect() -> CGRect? {
        guard let index = approvalIndex, let cell = tableView.cellForRow(at: IndexPath(row: index, section: 0)) as? ChatPromptCell else { return nil }
        return cell.actionsRect(in: view)
    }

    /// An approval waits and its buttons are not wholly between the bar and the composer.
    private var approvalOutOfSight: Bool {
        guard approvalIndex != nil, promptDock == nil else { return false }
        guard let rect = approvalActionsRect() else { return true }
        return !(rect.minY >= view.safeAreaInsets.top && rect.maxY <= composer.frame.minY)
    }

    /// Lands the Run / Reject row 16 pt above the composer (the web's `approvalScrollDelta`).
    func jumpToApproval() {
        guard let index = approvalIndex else { return }
        leadPinEnded = true   // [tasks]
        Haptics.play(.selection)
        endLift(); stopGlide(); stopStreamGlide()
        anchorMessageId = nil
        tableView.setContentOffset(tableView.contentOffset, animated: false)
        if approvalActionsRect() == nil {
            tableView.scrollToRow(at: IndexPath(row: index, section: 0), at: .top, animated: false)
            tableView.layoutIfNeeded()
        }
        guard let rect = approvalActionsRect() else { return }
        let delta = rect.maxY - (composer.frame.minY - dp(16))
        let target = max(minOffset, tableView.contentOffset.y - delta)
        following = target <= minOffset + 2
        if HQMotion.reduced {
            tableView.contentOffset.y = target
            updateJumpButton()
        } else {
            UIView.animate(withDuration: HQMotion.move, delay: 0, options: [.curveEaseInOut, .allowUserInteraction]) {
                self.tableView.contentOffset.y = target
            } completion: { _ in self.updateJumpButton() }
        }
    }

    /// One tap: stop any coast, cut to 1.5 screens from the end if farther, then glide there over 320 ms, reading the
    /// live end every frame (spec 06 §4.4).
    func jumpToLatest() {
        AppLog.trace("scroll", "jumped to bottom \(logTag): was \(unseen) unseen")
        leadPinEnded = true   // [tasks] the newest end wins
        endLanding()
        topClimb = nil   // [status-bar-top]
        endLift()
        anchorMessageId = nil
        unseen = 0
        jumpButton.setCount(0)
        tableView.setContentOffset(tableView.contentOffset, animated: false)
        stopStreamGlide()
        #if DEBUG
        let began = CACurrentMediaTime()   // [a11y] UI test E1 reads how long the jump took to be at the end
        HQA11yAudit.jumpSettleMs = nil
        #endif
        if HQMotion.reduced {
            tableView.contentOffset.y = minOffset
            following = true
            updateJumpButton()
            scheduleTrim()
            #if DEBUG
            HQA11yAudit.jumpSettleMs = (CACurrentMediaTime() - began) * 1000
            #endif
            return
        }
        #if DEBUG
        jumpBegan = began
        #endif
        let cut = tableView.bounds.height * 1.5
        if tableView.contentOffset.y - minOffset > cut { tableView.contentOffset.y = minOffset + cut }
        glideStart = (GlideClock.started(), tableView.contentOffset.y)
        glideLink?.invalidate()
        let proxy = HQDisplayLinkProxy(owner: self) { vc, link in vc.glideStep(link) }
        let link = CADisplayLink(target: proxy, selector: #selector(HQDisplayLinkProxy.tick(_:)))   // motion-ok: Reduce Motion returned above (at the end at once)
        link.preferredFrameRateRange = HQMotion.interactiveFrameRate
        link.add(to: .main, forMode: .common)
        glideLink = link
        following = true
        jumpButton.setShown(false)
    }

    // MARK: Keys that scroll (Mac feel list, section D #30)

    enum KeyScroll { case pageUp, pageDown, home, end }

    /// [mac-feel D30] Page Up and Page Down move the transcript a screen (less a line or two, so the eye keeps its
    /// place), Home goes to the oldest message loaded and End to the newest, as in Messages and every Mac window that
    /// scrolls. The keys did nothing: a chat could only be scrolled with the pointer. [status-bar-top] A tap on the
    /// iPhone's and iPad's status bar is Home.
    func keyScroll(_ key: KeyScroll, from source: String = "keys") {
        guard isViewLoaded else { return }
        if source == "keys" { topClimb = nil }
        let low = minOffset
        let high = max(low, tableView.contentSize.height + tableView.contentInset.bottom - tableView.bounds.height)
        let page = max(88, transcriptBottom - topInset - dp(44))
        let now = tableView.contentOffset.y
        // Upside down: a larger offset shows older messages.
        let target: CGFloat = switch key {
        case .pageUp: min(high, now + page)
        case .pageDown: max(low, now - page)
        case .home: high
        case .end: low
        }
        AppLog.note(source == "keys" ? "keys" : "chat", "scroll \(key) (\(source))")
        if target <= low + 2 {
            if !isAtBottom || !following { jumpToLatest() }   // the newest end: the jump's own glide, following again
            return
        }
        guard abs(target - now) > 0.5 else { return }
        leadPinEnded = true   // [tasks] your scroll wins
        endLift(); stopGlide(); stopStreamGlide()
        anchorMessageId = nil
        following = false
        tableView.setContentOffset(tableView.contentOffset, animated: false)   // a coast stops here
        // Home from far down a long chat: cut to a screen and a half short of the top, then move the rest (the jump
        // to the newest end does the same), not every row in between drawn in one blur.
        let cut = tableView.bounds.height * 1.5
        if target - tableView.contentOffset.y > cut { tableView.contentOffset.y = target - cut }
        if HQMotion.reduced {
            tableView.contentOffset.y = target
            updateJumpButton()
            scheduleTrim()
        } else {
            tableView.setContentOffset(CGPoint(x: 0, y: target), animated: true)
        }
    }

    /// The end of a key's scroll (the table's own animation): what the end of a coast does.
    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        updateJumpButton()
        scheduleTrim()
    }

    // MARK: [status-bar-top] A tap on the status bar goes to the top of the chat

    /// Nothing is presented over the chat (it may itself be inside a presented page).
    private var isFrontmostForStatusBar: Bool {
        guard let window = viewIfLoaded?.window, var top = window.rootViewController else { return false }
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        return view.isDescendant(of: top.view)
    }

    private func statusBarTapped() {
        guard isViewLoaded, !rows.isEmpty else { return }
        let first = topClimb == nil
        topClimb = (session.messages.count, 0)
        keyScroll(.home, from: "status bar")
        if first { climbSoon(last: tableView.contentOffset.y) }
    }

    /// The climb, every tenth of a second until it ends: once the table has stopped moving (its scroll animation done,
    /// or cut short by an update showing more rows, which ends it without a callback), on to the new top while rows are
    /// still coming in above. Ends at the top with nothing left to show, on a new message, or after about eight seconds.
    private func climbStep(last: CGFloat) {
        guard var climb = topClimb, isViewLoaded, tableView.window != nil else { topClimb = nil; return }
        climb.hops += 1
        topClimb = climb
        guard climb.hops < 80, session.messages.count == climb.messages else { topClimb = nil; return }
        let now = tableView.contentOffset.y
        if abs(now - last) > 0.5 { return climbSoon(last: now) }   // still moving
        // Rows still to come above: hidden, unbuilt, or shown but not yet in the table (a measure in flight).
        let more = model.hiddenOlder > 0 || model.builtFrom > 0 || rows.count < model.shownCount || layoutInFlight
        let high = max(minOffset, tableView.contentSize.height + tableView.contentInset.bottom - tableView.bounds.height)
        if high - now > 2 {
            keyScroll(.home, from: "status bar")
        } else if more {
            revealIfNeeded()   // at the top of what's in the table: the rows above are on their way
        } else {
            topClimb = nil
            return
        }
        climbSoon(last: now)
    }

    private func climbSoon(last: CGFloat) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.climbStep(last: last) }
    }

    #if DEBUG
    private static let traceScroll = ProcessInfo.processInfo.arguments.contains("-HQDemoTraceScroll")
    #else
    private static let traceScroll = false
    #endif

    /// The visual position of a row on screen (its top, from the screen's top), for traces.
    private func screenTop(ofRow id: String) -> CGFloat? {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return nil }
        let rect = tableView.rectForRow(at: IndexPath(row: index, section: 0))
        return tableView.bounds.height - (rect.maxY - tableView.contentOffset.y)
    }

    @objc private func glideStep(_ link: CADisplayLink) {
        if AppVisibility.shared.isOccludedOrAway {
            tableView.contentOffset.y = minOffset
            stopGlide()
            following = true
            holdReplyTopIfNeeded()
            updateJumpButton()
            scheduleTrim()
            return
        }
        let t = min(1, glideStart.clock.tick(link.targetTimestamp) / 0.32)
        let eased = 1 - pow(1 - t, 3)
        tableView.contentOffset.y = glideStart.offset + (minOffset - glideStart.offset) * eased
        if Self.traceScroll {
            print(String(format: "[Scroll] glide t=%.2f offset=%.1f min=%.1f", t, tableView.contentOffset.y, minOffset))
        }
        if t >= 1 {
            stopGlide()
            following = true
            #if DEBUG
            if let began = jumpBegan { HQA11yAudit.jumpSettleMs = (CACurrentMediaTime() - began) * 1000; jumpBegan = nil }
            #endif
            holdReplyTopIfNeeded()
            updateJumpButton()
            scheduleTrim()
        }
    }

    private func stopGlide() {
        glideLink?.invalidate()
        glideLink = nil
        releaseHeadroom()
    }

    func scrollToBottom(animated: Bool) {
        leadPinEnded = true   // [tasks] a send or the jump: the newest end wins
        endLanding()
        if animated && !isAtBottom {
            jumpToLatest()
        } else if glideLink == nil {
            resumeFollowing()
            tableView.contentOffset.y = minOffset
            updateJumpButton()
            scheduleTrim()
        } else {
            following = true
        }
    }

    // MARK: Composer

    /// MENUS × attachments (spec 1x §8.1: "Not when the send carries attachments"): a send with files in the tray is a
    /// message even when its caption starts with "/". The attachments stream answers this (integration:
    /// `{ [weak self] in self?.attachments?.hasAttachments == true }`).
    var sendHasAttachments: () -> Bool = { false }

    /// MENUS (spec 1x §7.4, §8.1): a slash command through the dispatcher at once (never queued), with no bubble; a
    /// reader scrolled up is taken to the end first, so the output row is seen landing. False when this chat has no
    /// dispatcher.
    @discardableResult
    func runCommand(_ text: String) -> Bool {
        guard let runner = session as? ChatSlashRunning else { return false }
        AppLog.trace("composer", "slash command run \(logTag)")
        if !isAtBottom { scrollToBottom(animated: true) }
        runner.runSlash(text)
        return true
    }

    /// For logs only: "2 image, 1 file" — never the names.
    private static func attachmentKindsSummary(_ attachments: [DraftAttachment]) -> String {
        guard !attachments.isEmpty else { return "none" }
        var counts: [DraftAttachment.Kind: Int] = [:]
        for a in attachments { counts[a.kind, default: 0] += 1 }
        return counts.map { "\($0.value) \($0.key.rawValue)" }.sorted().joined(separator: ", ")
    }

    /// [tasks] A card's own message (Ask Hermes to Help): goes out as a typed one would, with `display` in your bubble.
    /// `engage: false` ([tasks] an answer tapped on the task's view): the words go out, and the task's view stays.
    /// `holding:` the tapped card's row ([rich-cards] every card family): a card acted on above the fold stays where
    /// you are reading; at the newest end the chat follows the reply as a typed send does.
    /// False when the chat refused the words (a view-only chat, a room with nobody to take them); true once they are
    /// sent or queued.
    @discardableResult
    func sendFromCard(_ text: String, display: String, engage: Bool = true, holding rowId: String? = nil) -> Bool {
        if chatUnavailable || composer.viewOnlyReason != nil { return false }
        if let roomChrome, roomChrome.refuses(text) { return false }
        let shouldScroll = !Self.cardSendHolds(rowId: rowId, atBottom: isAtBottom)
        if !shouldScroll, let rowId { holdRowIfNeeded(rowId) }
        leadPinEnded = true   // [tasks] a send: the newest end wins over the task's details
        endLanding()
        if engage { onEngage?(.send) }
        anchorMessageId = nil
        awaitingReply = true
        awaitFromIndex = session.messages.count
        lastSendTime = CACurrentMediaTime()
        if shouldScroll {
            if !isAtBottom { scrollToBottom(animated: true) }
            following = true
        }
        let before = session.messages.last?.id
        if composer.sendsToQueue { (session as? ChatSendQueueing)?.queuesNextSend = true }
        if let live = session as? LiveChatSession { live.send(text, display: display) } else { session.send(text) }
        guard let sent = session.messages.last, sent.id != before, sent.role == .user else { return true }
        (session as? ChatChangeFlushing)?.flushChanges()
        if flushScheduled {
            syncApply = true
            flush()
            syncApply = false
        }
        let id = sent.id
        DispatchQueue.main.asyncAfter(deadline: .now() + ChatRowBuilder.sendingDelay + 0.05) { [weak self] in
            guard let self, self.session.messages.last(where: { $0.id == id })?.isPending == true else { return }
            self.rebuildMessage(id)
        }
        return true
    }

    private func send(_ text: String) {
        if chatUnavailable || composer.viewOnlyReason != nil { return }
        // [groups] A room refuses slash commands and a send with no member to take it (the words go back to the field).
        if let roomChrome, roomChrome.refuses(text) { return }
        // MENUS: Edit's resend (the message is sent again as typed, truncating the chat before it).
        if let sendOverride, sendOverride(text) { return }
        // [talk] A bare stop phrase typed while a conversation is live ends it and is not sent (docs/spec/3x-talk.md §6.7).
        if voice.talkTypedSend(text, hasAttachments: sendHasAttachments()) { return }
        // MENUS (spec 1x §8.1): a typed slash command runs through the dispatcher instead of going out as a message.
        if SlashCommand.matches(text), !sendHasAttachments(), runCommand(text) { return }
        // [threads] Reply in Thread: the words start a thread under the message it was chosen on.
        if !sendHasAttachments(), sendAsThreadReply(text) { return }
        let text = takeReplyQuote(into: text)
        leadPinEnded = true   // [tasks] a send: the newest end wins over the task's details
        endLanding()
        onEngage?(.send)
        anchorMessageId = nil
        awaitingReply = true
        awaitFromIndex = session.messages.count
        lastSendTime = CACurrentMediaTime()
        let atEnd = isAtBottom
        if !atEnd { scrollToBottom(animated: true) }
        following = true
        let source = composer.liftSource.map { view.convert($0, from: nil) }
        let before = session.messages.last?.id
        // Pass the exact one-off choice through opening/reconnect. Attachment and non-Hermes
        // senders keep their existing queue flag.
        if let attachments, attachments.hasAttachments, let sender = session as? ChatAttachmentSending {
            if composer.sendsToQueue { (session as? ChatSendQueueing)?.queuesNextSend = true }
            let taken = attachments.takeForSend()                                                  // [attachments]
            AppLog.trace("composer", "send tapped \(logTag): \(taken.count) attachment(s) (\(Self.attachmentKindsSummary(taken)))")
            sender.send(text, attachments: taken)
        } else {
            AppLog.trace("composer", "send tapped \(logTag): no attachments")
            if let live = session as? LiveChatSession {
                live.send(text, mode: composer.sendMode)
            } else {
                if composer.sendsToQueue { (session as? ChatSendQueueing)?.queuesNextSend = true }
                session.send(text)
            }
        }
        guard let sent = session.messages.last, sent.id != before, sent.role == .user else { return }
        considerAutoTip(for: sent.id)
        // The bubble lifts out of the draft (spec 06 §5.2), from a reader already at the end (a send from higher up
        // glides down to it instead).
        if atEnd, let source { pendingLift = (sent.id, source, CACurrentMediaTime()) }
        // Its row reaches the table now, in the frame the field clears: no frame shows neither (verification round 3:
        // two main-queue hops left ~65 ms with the text nowhere and Stop showing first).
        (session as? ChatChangeFlushing)?.flushChanges()
        if flushScheduled {
            syncApply = true
            flush()
            syncApply = false
        }
        // "Sending…" under it once it has waited 2 s (spec 06 §5.6.4).
        let id = sent.id
        DispatchQueue.main.asyncAfter(deadline: .now() + ChatRowBuilder.sendingDelay + 0.05) { [weak self] in
            guard let self, self.session.messages.last(where: { $0.id == id })?.isPending == true else { return }
            self.rebuildMessage(id)
        }
    }

    /// Swipe to Reply: the words a send carries, under the reply's quote (Hermes has no reply-to of its own); the quote
    /// and its banner are spent. The words alone when not replying.
    private func takeReplyQuote(into text: String) -> String {
        guard let quote = replyQuote else { return text }
        replyQuote = nil
        composer.replyBanner = nil
        return text.isEmpty ? quote : quote + "\n\n" + text
    }

    /// Coast catch: a tap on the composer within 120 ms of a momentum scroll stops the coast and doesn't focus it.
    private func composerMayFocus() -> Bool {
        if tableView.isDecelerating || CACurrentMediaTime() - lastMomentum < 0.12 {
            tableView.setContentOffset(tableView.contentOffset, animated: false)
            #if targetEnvironment(macCatalyst)
            // [mac-feel D31] A click is not a finger catching the list: on the Mac the coast stops and the click still
            // puts the caret in the field. It was swallowed, so a click made while the transcript was still gliding
            // after a trackpad flick did nothing and had to be made again.
            return true
            #else
            return false
            #endif
        }
        return true
    }

    /// The composer field took focus: end any notification landing hold and clear stale state if already at the bottom
    /// so the rising keyboard carries the newest message up cleanly.
    private func composerDidBeginEditing() {
        endLanding()
        leadPinEnded = true
        if tableView.isDecelerating {
            tableView.setContentOffset(tableView.contentOffset, animated: false)
        }
        if !following && isAtBottom {
            resumeFollowing()
        }
    }

    /// For logs only: a quoted title or file name inside a UI string is not the app's own words.
    private static func logSafe(_ text: String) -> String {
        text.replacingOccurrences(of: "“[^”]*”|\"[^\"]*\"", with: "“…”", options: .regularExpression)
    }

    /// Typed follow-ups and voice memos both start a correction synchronously. Wait for that specific
    /// send to finish so a failed send, a queued draft or an important notice always takes precedence.
    private func considerAutoTip(for id: String) {
        guard composer.offersAuto, composer.pickedSendMode == nil, let live = session as? LiveChatSession,
              live.turn.correctionIds.contains(id), let delivery = live.typedSteerChain,
              SendWhileBusy.canInviteToAuto() else { return }
        Task { [weak self, weak live] in
            await delivery.value
            guard let self, let live, live.turn.correctionIds.contains(id), let index = live.indexById[id],
                  !live.messages[index].isPending, live.messages[index].error == nil,
                  self.viewOnScreen, self.viewIfLoaded?.window?.windowScene?.activationState == .foregroundActive,
                  self.presentedViewController == nil, !self.chatUnavailable, !self.progressHeld, !self.noticeToast.isShowing,
                  SendWhileBusy.canInviteToAuto() else { return }
            UserDefaults.standard.set(true, forKey: SendWhileBusy.autoTipSeenKey)
            self.noticeToast.show("Keep chatting while Hermes works.", duration: 8, spinner: false,
                                  action: ("Turn On Auto", { [weak self] in self?.enableAutoFromTip() }),
                                  lines: 0, dismissOnTap: true)
        }
    }

    private func enableAutoFromTip() {
        // A choice may have arrived from Settings or another device while the invitation was visible.
        guard SendWhileBusy.canEnableAutoFromTip() else { return }
        SendWhileBusy.chosen = .auto
        noticeToast.show("Auto is on for future messages.", duration: 8, spinner: false, action: ("Undo", {
            guard UserDefaults.standard.string(forKey: SendWhileBusy.key) == SendWhileBusy.auto.rawValue else { return }
            UserDefaults.standard.removeObject(forKey: SendWhileBusy.key)
        }), lines: 0, dismissOnTap: true)
    }

    /// A one-line notice under the title for 3 s (Stop that came too late, a refused send's reason). [questions] With an
    /// action ("Reconnect"), 5 s and tappable.
    func showNotice(_ text: String, action: (title: String, handler: () -> Void)? = nil, duration: TimeInterval? = nil) {
        guard isViewLoaded else { return }
        AppLog.trace("chatui", "notice shown \(logTag): \(Self.logSafe(text))")
        if let duration {   // [talk] the iPhone-voice notice stays 8 s
            noticeToast.show(text, duration: duration, spinner: false, action: action)
        } else {
            noticeToast.show(text, action: action)
        }
    }

    // settings stream: a longer notice (New Bot without a model provider) wraps fully and stays until it is tapped.
    func showLongNotice(_ text: String) {
        guard isViewLoaded else { return }
        AppLog.trace("chatui", "notice shown \(logTag): \(Self.logSafe(text))")
        noticeToast.show(text, lines: 0, seconds: nil)
    }

    /// MENUS (spec 1x §5.3): a notice that stays (`duration` nil) until replaced, with a spinner ("Switching to …").
    func showNotice(_ text: String, duration: TimeInterval?, spinner: Bool) {
        guard isViewLoaded else { return }
        AppLog.trace("chatui", "notice shown \(logTag): \(Self.logSafe(text))")
        noticeToast.show(text, duration: duration, spinner: spinner)
    }

    func hideNotice() { noticeToast.hide() }

    func focusComposer() {
        // VOICE: a held memo sent with the keyboard down keeps it down for 1.5 s (only programmatic focus waits).
        guard CACurrentMediaTime() >= composer.focusSuppressedUntil else { return }
        composer.textView.becomeFirstResponder()
    }

    // MARK: VOICE (spec 1x-voice; App/Chat/Voice/)

    /// Sends a voice memo (with words typed beside it) as this chat's next message: the screen follows it like a send.
    func sendMemo(_ memo: MemoFile, text: String, liftSource: CGRect? = nil) {
        guard let memos = session as? ChatVoiceMemos else { return }
        if let roomChrome, roomChrome.refusesMemo(memo, typed: text) { return }   // [groups] no one to send to
        menus?.closeModelPanel()
        voice.memoSending()
        if sendAsThreadReply(memo: memo, text: text) { return }   // [threads] Reply in Thread with a voice memo
        // A memo recorded under "Replying to …" goes out under the quote too (after the memo, which opens the message).
        let text = takeReplyQuote(into: text)
        endLanding()   // [notify]
        anchorMessageId = nil
        awaitingReply = true
        awaitFromIndex = session.messages.count
        lastSendTime = CACurrentMediaTime()
        let atEnd = isAtBottom
        if !atEnd { scrollToBottom(animated: true) }
        following = true
        let source = liftSource.map { view.convert($0, from: nil) }
        let before = session.messages.last?.id
        // Preserve the one-message override, including the difference between Auto and Steer.
        let taken = attachments?.takeForSend() ?? []   // #521: photos/files attached before or during memo review go with it
        memos.sendMemo(memo, text: text, attachments: taken, mode: composer.sendMode)
        if let sent = session.messages.last, sent.id != before, sent.role == .user, atEnd, let source {
            pendingLift = (sent.id, source, CACurrentMediaTime())
        }
        (session as? ChatChangeFlushing)?.flushChanges()
        if flushScheduled {
            syncApply = true
            flush()
            syncApply = false
        }
        guard let sent = session.messages.last, sent.id != before, sent.role == .user else { return }
        considerAutoTip(for: sent.id)
        let id = sent.id
        DispatchQueue.main.asyncAfter(deadline: .now() + ChatRowBuilder.sendingDelay + 0.05) { [weak self] in
            guard let self, self.session.messages.last(where: { $0.id == id })?.isPending == true else { return }
            self.rebuildMessage(id)
        }
    }

    /// The seam for memo entry points beyond the mic (+ menu, Bots, Action Button, Siri): the locked recorder here.
    func beginMemo(handsFree: Bool) { voice.beginMemo(handsFree: handsFree) }

    /// [talk] Every way into a live voice conversation ends here (docs/spec/3x-talk.md §5): the intro once, then Talk.
    func beginTalk() { voice.beginTalk() }

    /// Rebuilds the messages `match` picks (a memo's load state changed).
    func voiceRebuildMessages(where match: (ChatMessage) -> Bool) {
        let messages = session.messages
        let tail = messages.indices.suffix(600)
        let hits = tail.filter { match(messages[$0]) }
        guard !hits.isEmpty else { return }
        for index in hits { model.rebuildMessages(input(), index...index) }
        requestApply(urgent: true)
    }

    /// The jump-to-latest button is showing (tips wait for it to go).
    var isJumpButtonShown: Bool { jumpButton.isShown }

    /// Shows or hides the memo notice card above the queue card, moving the dock and the transcript's bottom with it.
    private func setMemoNotice(shown: Bool) {
        let card = voice.notice
        let animate = view.window != nil && !HQMotion.reduced
        if shown && card.isHidden { card.alpha = 0; card.isHidden = false }
        noticeCollapsed.isActive = !shown
        noticeGap.constant = shown ? dp(-8) : 0
        let changes = {
            card.alpha = shown ? 1 : 0
            self.view.layoutIfNeeded()
        }
        let done: (Bool) -> Void = { _ in if !shown, self.noticeCollapsed.isActive { card.isHidden = true; self.updateInsets() } }   // as the queue card's
        if animate {
            UIView.animate(withDuration: HQMotion.pane, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction], animations: changes, completion: done)   // motion-ok: `animate` is false under Reduce Motion
        } else {
            changes(); done(true)
        }
    }

    /// [transcript] Control-Return (L366): the hold menu of the newest message on screen, as a list. DECISION: the web
    /// opens the focused bubble's menu; bubbles take no keyboard focus here, so the newest one on screen stands in.
    @discardableResult
    func openMessageActionsForNewest() -> Bool {
        let cells = (tableView.indexPathsForVisibleRows ?? []).sorted { $0.row < $1.row }   // inverted: row 0 is newest
            .compactMap { tableView.cellForRow(at: $0) as? ChatBubbleCell }
        return cells.first?.openMessageActions() ?? false
    }

    // MARK: [transcript] The cards above the composer (docs/spec/3x-transcript.md §6.2, §6.3)

    private func updatePreviewSuggestions() {
        guard onOpenPreviewSuggestion != nil, !isOpenClawChat, let source = session as? ChatToolDetails else {
            previewCandidates = []
            if previewBar != nil { showPreviewSuggestions([]) }
            return
        }
        let owner = details?.layoutScope ?? scope
        previewFolder = (session as? ChatSessionMoreActions)?.workingDirectory
        let items = PreviewSuggestion.recent(in: session.messages, folder: previewFolder, webPages: DeviceWord.isMac,
                                             detail: source.toolDetail)
        guard items != previewCandidates || previewScope != owner else { return }
        previewCandidates = items
        previewScope = owner
        if !items.isEmpty || previewBar != nil { showPreviewSuggestions(previewDismissals.visible(items, in: owner)) }
    }

    private func showPreviewSuggestions(_ items: [PreviewSuggestion]) {
        guard !items.isEmpty else {
            guard let bar = previewBar else { return }
            bar.removeFromSuperview()
            previewBar = nil
            layoutComposerNotices()
            return
        }
        let bar = previewBar ?? PreviewSuggestionBar()
        bar.onOpen = { [weak self] target in self?.onOpenPreviewSuggestion?(target) }
        bar.onDismiss = { [weak self] item in
            guard let self, let owner = self.previewScope else { return }
            self.previewDismissals.dismiss(item, in: owner)
            self.showPreviewSuggestions(self.previewDismissals.visible(self.previewCandidates, in: owner))
        }
        bar.show(items)
        if previewBar == nil {
            previewBar = bar
            composerNotices.addArrangedSubview(bar)
        }
        layoutComposerNotices()
    }

    private func installComposerNotices() {
        composerNotices.axis = .vertical
        composerNotices.spacing = dp(8)
        composerNotices.isHidden = true
        composerNotices.translatesAutoresizingMaskIntoConstraints = false
        problemCard.isHidden = true
        sendFailureCard.isHidden = true
        ownerWaitCard.isHidden = true
        composerNotices.addArrangedSubview(problemCard)
        composerNotices.addArrangedSubview(sendFailureCard)
        composerNotices.addArrangedSubview(ownerWaitCard)
        ownerWaitCard.onClose = { [weak self] in (self?.session as? ChatComposerNotices)?.dismissOwnerWait() }
        ownerWaitCard.onPrimary = { [weak self] in
            Haptics.play(.rigid)   // Cancel Message stops the waiting turn, as Stop
            (self?.session as? ChatComposerNotices)?.cancelOwnerWait()
        }
        view.addSubview(composerNotices)
        problemCard.onClose = { [weak self] in (self?.session as? ChatComposerNotices)?.dismissSessionProblem() }
        problemCard.onPrimary = { [weak self] in
            guard let self, let source = self.session as? ChatComposerNotices, let problem = source.sessionProblem else { return }
            switch problem.primary {
            case .chooseModel: self.presentModelSheet()
            case .tryAgain: source.retryAfterProblem()
            case .newChat:
                // [locked-chat] The gateway won't open this chat: the same bot's new chat opens in its place, with the
                // words that couldn't go here in its field.
                guard let live = self.session as? LiveChatSession, let open = live.slashHooks.newChat else { return }
                if !open(self.composer.text) { HQAnnounce.say("Couldn’t open a new chat.", priority: .high, coalesce: true) }
            }
        }
        sendFailureCard.onClose = { [weak self] in (self?.session as? ChatComposerNotices)?.dismissSendFailure() }
        // Try Again sends what is in the field now (the returned words, and anything typed since).
        // With nothing left in the field there is nothing to send again: the card goes.
        sendFailureCard.onPrimary = { [weak self] in
            guard let self else { return }
            let empty = self.composer.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !self.sendHasAttachments()
            if empty { (self.session as? ChatComposerNotices)?.dismissSendFailure() } else { self.composer.submit() }
        }
    }

    /// [first-run] One more card above the composer, under the chat's own three: the first run's pings card, then its
    /// starters (ArrivalFirstWords puts them here and takes them away). nil everywhere else.
    private(set) var guestCard: UIView?

    func setGuestCard(_ card: UIView?) {
        guard card !== guestCard else { return }
        guestCard?.removeFromSuperview()
        guestCard = card
        if let card { composerNotices.addArrangedSubview(card) }
        layoutComposerNotices()
    }

    private func updateComposerNotices() {
        let source = session as? ChatComposerNotices
        let problem = source?.sessionProblem.map(ChatNoticeCard.Content.init)
        let failure = source?.sendFailure.map(ChatNoticeCard.Content.init)
        let wait = source?.ownerWaitNotice.map(ChatNoticeCard.Content.init)
        guard problem != problemCard.shownContent || failure != sendFailureCard.shownContent
                || wait != ownerWaitCard.shownContent else { return }
        if let wait, wait != ownerWaitCard.shownContent {
            HQAnnounce.say("\(wait.title). \(wait.body)", priority: .high, coalesce: true)
            AppLog.trace("chatui", "owner-wait card shown \(logTag)")
        } else if wait == nil, ownerWaitCard.shownContent != nil {
            AppLog.trace("chatui", "owner-wait card cleared \(logTag)")
        }
        if let problem, problem != problemCard.shownContent {
            HQAnnounce.say("\(problem.title). \(problem.body)", priority: .high, coalesce: true)
            AppLog.note("chatui", "problem card shown \(logTag): \(problem.title)")
        } else if problem == nil, problemCard.shownContent != nil {
            AppLog.trace("chatui", "problem card cleared \(logTag)")
        }
        if let failure, failure != sendFailureCard.shownContent {
            Haptics.play(.error)
            HQAnnounce.say("\(failure.title). \(failure.body)", priority: .high, coalesce: true)
            AppLog.note("chatui", "send failure card shown \(logTag): \(failure.title)")
        } else if failure == nil, sendFailureCard.shownContent != nil {
            AppLog.trace("chatui", "send failure card cleared \(logTag)")
        }
        if let problem { problemCard.show(problem) }
        if let failure { sendFailureCard.show(failure) }
        if let wait { ownerWaitCard.show(wait) }
        problemCard.shownContent = problem
        sendFailureCard.shownContent = failure
        ownerWaitCard.shownContent = wait
        problemCard.isHidden = problem == nil
        sendFailureCard.isHidden = failure == nil
        ownerWaitCard.isHidden = wait == nil
        layoutComposerNotices()
    }

    /// A minimized question stays available above the input without taking over the message field.
    private var minimizedQuestion: QuestionResumeView? { docks[.question] as? QuestionResumeView }

    /// The stack above the composer comes or goes with its notices, first-run card and minimized question.
    private func layoutComposerNotices() {
        let shown = composerNotices.arrangedSubviews.contains { !$0.isHidden }
        let animate = view.window != nil && !HQMotion.reduced && UIView.areAnimationsEnabled
        if shown && composerNotices.isHidden { composerNotices.alpha = 0; composerNotices.isHidden = false }
        composerNoticesCollapsed.isActive = !shown
        composerNoticesGap.constant = shown ? dp(-8) : 0
        let changes = {
            self.composerNotices.alpha = shown ? 1 : 0
            if self.isLoadingView {
                self.view.setNeedsLayout()
            } else {
                self.view.layoutIfNeeded()
                self.updateInsets()
            }
        }
        let done: (Bool) -> Void = { _ in
            if !shown, self.composerNoticesCollapsed.isActive { self.composerNotices.isHidden = true }
            self.updateInsets()
        }
        if animate {
            UIView.animate(withDuration: HQMotion.pane, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction], animations: changes, completion: done)   // motion-ok: `animate` is false under Reduce Motion
        } else {
            changes(); done(true)
        }
    }

    // MARK: Cells

    func chatCellToggle(rowId: String) {
        guard let row = rows.first(where: { $0.id == rowId }) else { return }
        if case .backgroundResult(let line) = row.kind, let requestID = line.helperRequestID {
            activity.presentHelpers(requestID: requestID)
            return
        }
        // A run of one opens its step sheet directly (spec 03 §8.4).
        if case .toolRun(let run) = row.kind, run.tools.count == 1, run.line?.thought == nil {
            chatCellOpenStep(rowId: rowId, index: 0)
            return
        }
        // [updates] A group's line opens its sheet (ChatViewController+Updates.swift); the chat stays as it is.
        // [threads] A folded thread's line opens the thread, not an updates sheet.
        if let thread = ThreadRows.key(inRowId: rowId) {
            openThread(key: thread)
            return
        }
        if case .backgroundResult(let line) = row.kind, (line.group?.count ?? 1) > 1 {
            presentUpdates(line: row)
            return
        }
        if expanded.contains(rowId) { expanded.remove(rowId) } else { expanded.insert(rowId) }
        // The newest row, opened while the chat sits at its end (the files card's "Show All N Files" is usually
        // there): the end stays put and the row grows up into view. Held by its top it grew down, under the composer.
        if !(following && rows.first?.id == rowId) { holdRowId = rowId }
        rebuildMessage(row.messageId)
    }

    func chatCellToggleFiles(rowId: String) {
        guard let row = rows.first(where: { $0.id == rowId }) else { return }
        let key = ChatRow.filesOpenKey(rowId)
        if expanded.contains(key) { expanded.remove(key) } else { expanded.insert(key) }
        // As "Show All N Files": the newest row opened at the chat's end grows up into view; elsewhere it holds its top.
        if !(following && rows.first?.id == rowId) { holdRowId = rowId }
        rebuildMessage(row.messageId)
    }

    func chatCellToggleCode(rowId: String, block: Int) {
        guard let row = rows.first(where: { $0.id == rowId }) else { return }
        let key = "\(rowId)#c\(block)"
        if expanded.contains(key) { expanded.remove(key) } else { expanded.insert(key) }
        holdRowId = rowId
        rebuildMessage(row.messageId)
    }

    /// [asks] Toggle an independent expansion key (`rowId|quote`, `rowId|reply`) while holding scroll position.
    func toggleExpandedKey(_ key: String, forRowId rowId: String) {
        guard let row = rows.first(where: { $0.id == rowId }) else { return }
        if expanded.contains(key) { expanded.remove(key) } else { expanded.insert(key) }
        if !(following && rows.first?.id == rowId) { holdRowId = rowId }
        rebuildMessage(row.messageId)
    }

    /// [rich-cards] A card's send holds the reader's place when it names its row and the chat is not at the newest end.
    nonisolated static func cardSendHolds(rowId: String?, atBottom: Bool) -> Bool {
        rowId != nil && !atBottom
    }

    /// [asks] Hold `rowId` steady across a height change when not pinned at the newest end.
    func holdRowIfNeeded(_ rowId: String) {
        if !(following && rows.first?.id == rowId) { holdRowId = rowId }
    }

    /// Rebuilds one message's rows in place (an expansion changed), however deep in history it is.
    func rebuildMessage(_ messageId: String) {
        let messages = session.messages
        if messageId == ChatRowBuilder.inlineTailMessageId {
            model.rebuildNewest(input(), fromMessage: max(0, messages.count - 1))
        } else {
            guard let index = messages.lastIndex(where: { $0.id == messageId }) else { return }
            model.rebuildMessages(input(), index...index)
        }
        requestApply(urgent: true)
    }

    func chatCellOpenStep(rowId: String, index: Int) {
        guard let row = rows.first(where: { $0.id == rowId }) else { return }
        let tools: [ToolCall]
        switch row.kind {
        case .toolRun(let run): tools = run.tools
        default: return
        }
        guard index < tools.count else { return }
        activity.presentStep(messageId: row.messageId, call: tools[index])     // [activity] the complete step sheet (§12)
    }

    // MARK: [activity] Hooks for ChatActivityController

    /// Rebuilds these messages' rows (live subagents moved a delegate card, a fold, Show Steps).
    func activityRebuild(messageIds: [String]) {
        let messages = session.messages
        let indices = messageIds.compactMap { id in messages.lastIndex { $0.id == id } }
        guard !indices.isEmpty else { return }
        // [perf] Each run of adjacent messages on its own, not one span from the oldest to the newest: the replies between
        // two cards haven't changed.
        let rowsInput = input()
        for run in ChatRowModel.runs(of: indices) { model.rebuildMessages(rowsInput, run) }
        requestApply(urgent: true)
    }

    /// [goals step 3] A reply here called `goals_offer` (its card waits on the store's read).
    var namesGoalOffer: Bool {
        session.messages.contains { m in
            m.role == .assistant && m.parts.contains { if case .tool(let call) = $0, call.name == "goals_offer" { return true } else { return false } }
        }
    }

    /// [chat-mark-done] A reply here offered to close a task, or closed one as asked (its card reads the Tasks store).
    var namesTaskClose: Bool {
        session.messages.contains { m in
            m.role == .assistant && !ActivityRows.closeCards(m.parts.compactMap { part -> ToolCall? in
                if case .tool(let call) = part, call.name == "tasks_update" { return call } else { return nil }
            }).isEmpty
        }
    }

    /// Rebuilds every row, holding the first visible row in place (a Tool Calls setting, display flags).
    func activityRebuildAll() {
        pendingReset = true
        scheduleFlush()
    }

    /// The row with this id, if the table shows it.
    func activityRow(id: String) -> ChatRow? { rows.first { $0.id == id } }

    /// The table still shows step rows of this reply (a fold's removal hasn't landed).
    func activityHasStepRows(of messageId: String) -> Bool { rows.contains { $0.messageId == messageId && $0.isStepBlock } }

    /// A stream glide, the send lift or a jump is moving the rows (the fold's slide waits for it).
    var activityMotionBusy: Bool { streamLink != nil || lift != nil || glideLink != nil }

    /// "Delivery Unconfirmed · Check": a read-only look in the stored chat (spec 04 §2.5). Never resends.
    func chatCellCheckDelivery(rowId: String) {
        // [groups] In a room the line under your bubble is "Not Delivered · Try Again".
        if let roomChrome, let row = rows.first(where: { $0.id == rowId }) { roomChrome.retry(row.messageId); return }
        guard let row = rows.first(where: { $0.id == rowId }), let checker = session as? ChatDeliveryChecking else { return }
        let messageId = row.messageId
        let key = ChatRowBuilder.checkingKey(messageId)
        guard !expanded.contains(key) else { return }
        expanded.insert(key)
        rebuildMessage(messageId)
        Task { [weak self] in
            let found = await checker.checkDelivery(messageId)
            guard let self else { return }
            self.expanded.remove(key)
            self.rebuildMessage(messageId)
            switch found {
            case true?: Haptics.play(.success)
            case false?:
                Haptics.play(.warning)
                self.showNotice("\(HostWord.sentence) doesn’t have this message yet.")
            case nil:
                Haptics.play(.error)
                self.showNotice("Couldn’t check right now. Try again in a moment.")
            }
        }
    }

    /// The error card's ✕: the card goes from this screen (the transcript keeps the turn).
    func chatCellDismissError(rowId: String) {
        guard let row = rows.first(where: { $0.id == rowId }) else { return }
        Haptics.play(.selection)
        expanded.insert(ChatRowBuilder.dismissedErrorKey(row.messageId))
        rebuildMessage(row.messageId)
    }

    func chatCellChooseModel() { presentModelSheet() }

    func chatCellRetry(rowId: String) {
        guard let row = rows.first(where: { $0.id == rowId }), !session.isRunning else { return }
        let messages = session.messages
        guard let index = messages.lastIndex(where: { $0.id == row.messageId }) else { return }
        if case .error = row.kind {
            // The error card's Retry: the turn's own prompt, right above it (`ChatRowBuilder.retryPrompt`).
            guard let text = ChatRowBuilder.retryPrompt(forErrorAt: index, input: input()) else { return }
            send(text)
            return
        }
        // "Stopped before … replied": the newest turn's own prompt, words only (`ChatRowBuilder.retryPrompt(forStoppedAt:)`).
        guard let text = ChatRowBuilder.retryPrompt(forStoppedAt: index, input: input()) else { return }
        send(text)
    }

    func chatCellErrorDetails(rowId: String, details: String) {
        // [error-words] Try Again in the sheet is the error card's own Retry, offered where that is (not while a turn runs).
        let canRetry = !session.isRunning && rows.contains { row in
            guard row.id == rowId, case .error = row.kind else { return false }
            return true
        }
        present(ChatErrorDetailsSheet.make(details: details, retry: canRetry ? { [weak self] in self?.chatCellRetry(rowId: rowId) } : nil),
                animated: true)
    }

    func chatCellOpenTable(_ table: MarkdownTable) {   // [transcript] L309
        TableSheetController.open(table, from: self)
    }

    func chatCellOpenMermaid(_ diagram: MermaidDiagram) {   // [mermaid]
        MermaidSheetController.open(diagram, from: self)
    }

    func chatCellOpenPhoneResult(_ result: PhoneResultCard, sentAt: Date?) {
        PhoneCallChat.open(result, sentAt: sentAt, from: self)
    }

    func chatCellOpenModelFallback(_ detail: ModelFallbackRow.Detail) {
        let services = MainTabController.current?.services
        let canOpenProviders = services != nil
        let openProviders: (() -> Void)? = canOpenProviders ? { [weak self] in
            self?.openProviderSettings(providerId: detail.primaryProvider)
        } : nil
        let runInTerminal: ((String?) -> Void)? = TerminalHooks.canOpen ? { [weak self] command in
            self?.openFallbackTerminal(command: command)
        } : nil
        let gatewaySettings = services as? GatewaySettingsServices
        let canSetEnv = gatewaySettings?.settingsAPI != nil && gatewaySettings?.isReadOnlyGateway == false
        let setEnvVar: ((String) -> Void)? = canSetEnv ? { [weak self] key in
            self?.openEnvKeyEditor(key)
        } : nil
        present(ModelFallbackSheet.make(
            detail: detail,
            onRunInTerminal: runInTerminal,
            onSetEnvVar: setEnvVar,
            onChooseModel: { [weak self] in self?.presentModelSheet() },
            onOpenProviders: openProviders
        ), animated: true)
    }

    func chatCellRunFallbackCommand(_ command: String) {
        openFallbackTerminal(command: command)
    }

    private func openFallbackTerminal(command: String?) {
        TerminalHooks.open(from: self, initialCommand: command)
    }

    private func openEnvKeyEditor(_ key: String) {
        guard let services = MainTabController.current?.services,
              let gateway = services as? GatewaySettingsServices,
              let api = gateway.settingsAPI, !gateway.isReadOnlyGateway else { return }
        let model = EnvKeysModel(api: api, readOnly: false)
        let label = EnvKeys.title(EnvVarInfo(key: key))
        let page = SettingsPageController(title: label, EnvKeyEditor(key: key, label: label, model: model))
        let nav = UINavigationController(rootViewController: page)
        let close = UIBarButtonItem.hqClose(action: UIAction { [weak nav] _ in nav?.dismiss(animated: true) })
        close.accessibilityIdentifier = "sheet.close"
        page.navigationItem.hqPlaceClose(close)
        page.navigationItem.largeTitleDisplayMode = .never
        SheetStyle.apply(nav, from: self, detents: [.large()])
        present(nav, animated: true)
    }

    private func openProviderSettings(providerId: String? = nil) {
        if let providerId, !providerId.isEmpty {
            ProviderPages.openProvider(providerId, from: self)
            return
        }
        #if targetEnvironment(macCatalyst)
        if MacSettingsWindow.open(category: .accounts, then: { SettingsNavigator.openRoot("providers", router: $0) }) { return }
        #endif
        guard let services = MainTabController.current?.services else { return }
        let nav = UINavigationController()
        let router = SettingsRouter(services: services, navigation: nav)
        let page = SettingsPageController(title: "Providers", ProvidersPageView(router: router))
        let close = UIBarButtonItem.hqClose(action: UIAction { [weak nav] _ in nav?.dismiss(animated: true) })
        close.accessibilityIdentifier = "sheet.close"
        page.navigationItem.hqPlaceClose(close)
        page.navigationItem.largeTitleDisplayMode = .never
        nav.viewControllers = [page]
        SheetStyle.apply(nav, from: nil, detents: [.large()])
        present(nav, animated: true)
    }

    func chatCellOpen(url: URL) {
        if PhoneCallChat.open(url, from: self) { return }                                         // [phone-calls] an agent's call proposal
        if openMediaLink(url) { return }                                                          // [attachments] `#media:` links
        if openFileLink(url) { return }                                                           // a path in backticks: Files
        LinkOpener.open(url, from: self)   // [transcript] in-app Safari; a gateway-loopback page says why it can't open
    }

    // MARK: - Server requests [questions] (spec 1x §4; App/Questions/)

    /// The top of what sits at the bottom: the question dock in the composer's place, else the composer.
    private var bottomChromeTop: CGFloat { promptDock?.frame.minY ?? composer.frame.minY }

    /// The dock is so tall (AX sizes, the long set) that the jump button would sit on it or under the status line: no
    /// room for it (the transcript left above the dock is a sliver).
    private var promptDockCrowdsJump: Bool {
        guard let dock = promptDock, dock.frame.height > 0 else { return false }
        let room = dock.frame.minY - ChatMetrics.jumpAboveComposer - ChatMetrics.jumpSize
        return room < view.safeAreaInsets.top + ChatMetrics.statusLineHeight + dp(8)
    }

    /// Bottom of the unobstructed reading area, used for resting insets and scroll targets.
    private var transcriptBottom: CGFloat { voice.talkPillTop(base: bottomStackTop) }

    /// The top of everything that sits at the bottom of the screen.
    private var bottomStackTop: CGFloat {
        var top = queueCard.isHidden ? bottomChromeTop : min(bottomChromeTop, queueCard.frame.minY)
        if !progressCard.isHidden { top = min(top, progressCard.frame.minY) }   // [openclaw-look] Task progress
        if !approvalCard.isHidden { top = min(top, approvalCard.frame.minY) }   // [openclaw-look] the live approval
        if !composerNotices.isHidden { top = min(top, composerNotices.frame.minY) }   // [transcript]
        if !voice.notice.isHidden { top = min(top, voice.notice.frame.minY) }   // VOICE
        top = activity.dockTop(base: top)                                        // [activity] the shelf
        if let chip = promptChip, !chip.isHidden, chip.alpha > 0.01 { top = min(top, chip.frame.minY) }
        top = voice.talkCaptionTop(base: top)                                    // [talk] "Voice chat ended" sits above all of it
        if let roomTop = roomChrome?.dockTop { top = min(top, roomTop) }         // [groups] reply chip, paused
        return top
    }

    #if DEBUG
    /// [desktop-frost] Layout tests: the jump's frame and the visible frames docked over the composer it must not meet.
    var jumpFrameForTests: CGRect { jumpButton.frame }
    var jumpVisibleFrameForTests: CGRect { jumpButton.convert(jumpButton.visibleShapeFrame, to: view) }
    func setJumpShownForTests(_ shown: Bool) {
        loadViewIfNeeded()
        view.layoutIfNeeded()
        jumpButton.setShown(shown, animated: false)
        placeJumpButton()
        view.layoutIfNeeded()
        activity.shelf.layoutIfNeeded()
    }
    var isAtBottomForTests: Bool { isAtBottom }
    var followingForTests: Bool { following }
    var distanceFromBottomForTests: CGFloat { tableView.contentOffset.y - minOffset }
    var holdingAnchorForTests: Bool { holdingAnchor }
    var tableViewForTests: UITableView { tableView }
    var jumpNeighboursForTests: [String: CGRect] {
        var out: [String: CGRect] = [:]
        if let chip = promptChip, !chip.isHidden, chip.alpha > 0.01 { out["chip"] = chip.frame }
        if !queueCard.isHidden, queueCard.frame.height > 0 { out["queue"] = queueCard.frame }
        if !progressCard.isHidden, progressCard.frame.height > 0 { out["progress"] = progressCard.frame }
        if !approvalCard.isHidden, approvalCard.frame.height > 0 { out["approval"] = approvalCard.frame }
        if !voice.notice.isHidden, voice.notice.frame.height > 0 { out["memo"] = voice.notice.frame }
        if !activity.shelf.isHidden, activity.shelf.frame.height > 0 {
            out["shelf"] = activity.shelf.expanded || activity.shelf.showsCallNotice
                ? activity.shelf.frame
                : activity.shelf.convert(activity.shelf.summaryHeader.frame, to: view)
        }
        out["composer"] = composer.frame
        return out
    }
    #endif

    /// The open requests changed: the newest rows (the card, the note) are rebuilt on the next apply. `closingGap`: an
    /// answered card's row goes now; at the newest end the rows above glide down into its place instead of jumping.
    func promptsDidChange(closingGap: Bool = false, touching: [String] = []) {
        guard isViewLoaded else { return }
        if closingGap { promptGapPending = true }
        pendingTouched += touching   // [receipts] an answered approval's line under its message
        if let last = session.messages.last?.id { pendingTouched.append(last) } else { pendingNewest = true }
        updateVerificationCodeBanner()
        scheduleFlush()
        if promptsUI?.prompts.needsInput != nil { onLivePromptWaiting?() }
        menus?.syncApprovalsShield()   // [openclaw-look] the Mac box's shield takes the accent while an approval waits
    }

    /// Shows or clears the inline `.oneTimeCode` AutoFill bar above the composer when the agent's latest message asks
    /// for a verification code from email, SMS, or an authenticator app. Never displaces explicit edit/reply/thread banners.
    func updateVerificationCodeBanner() {
        guard isViewLoaded, viewOnScreen else { return }
        let latest = session.messages.last { $0.role == .user || $0.role == .assistant }
        let key = latest.flatMap { message in
            message.role == .assistant ? VerificationKey(id: message.id, revision: message.revision,
                                                         streaming: message.isStreaming) : nil
        }
        if key != verificationKey {
            verificationGeneration &+= 1
            verificationCheck?.cancel()
            verificationKey = key
            if key?.id != verifiedPromptId { verifiedPromptId = nil }
            if let key, let latest, key.id != dismissedCodeMessageId {
                let generation = verificationGeneration
                verificationCheck = Task { [weak self] in
                    if key.streaming { try? await Task.sleep(for: .milliseconds(120)) }
                    guard !Task.isCancelled else { return }
                    let active = await Task.detached(priority: .utility) {
                        VerificationCodePrompt.activeMessageId(in: [latest])
                    }.value
                    guard !Task.isCancelled, let self, self.verificationGeneration == generation,
                          let current = self.session.messages.last(where: { $0.role == .user || $0.role == .assistant }),
                          current.role == .assistant, current.id == key.id, current.revision == key.revision,
                          current.isStreaming == key.streaming else { return }
                    self.verifiedPromptId = active
                    self.applyVerificationBanner(active)
                }
            }
        }
        applyVerificationBanner(verifiedPromptId)
    }

    private func applyVerificationBanner(_ activeId: String?) {
        let vaultCodeOpen = promptsUI?.prompts.values.contains(where: { $0.kind == .vaultCode }) == true
        let wantedId: String? = (activeId != nil && activeId != dismissedCodeMessageId && composer.isEnabled && promptDock == nil && !vaultCodeOpen) ? activeId : nil
        composer.setOneTimeCodeHint(wantedId != nil)
        let current = composer.editBanner as? VerificationCodeBanner
        if let wantedId {
            guard composer.editBanner == nil || current != nil else { return }
            if current?.messageId == wantedId { return }
            let banner = VerificationCodeBanner(messageId: wantedId)
            banner.onSend = { [weak self] code in
                guard let self else { return }
                self.dismissedCodeMessageId = wantedId
                if self.composer.editBanner === banner { self.composer.editBanner = nil }
                self.composer.setOneTimeCodeHint(false)
                self.send(code)
            }
            banner.onDismiss = { [weak self] in
                guard let self else { return }
                self.dismissedCodeMessageId = wantedId
                if self.composer.editBanner === banner { self.composer.editBanner = nil }
                self.composer.setOneTimeCodeHint(false)
            }
            composer.editBanner = banner
        } else if current != nil {
            composer.editBanner = nil
        }
    }

    /// The chip came or went: the transcript's bottom follows in the same animation.
    func promptChipChanged() {
        guard isViewLoaded else { return }
        view.setNeedsLayout()
        view.layoutIfNeeded()
        if placeJumpButton() { view.layoutIfNeeded() }
    }

    private func closePromptGap(_ growth: CGFloat) {
        guard growth < -0.5, following, glideLink == nil, streamLink == nil, lift == nil, view.window != nil,
              !HQMotion.reduced else { return }
        let end = minOffset
        tableView.contentOffset.y = end + growth
        UIView.animate(withDuration: HQMotion.fade, delay: 0, options: [.curveEaseOut, .allowUserInteraction, .beginFromCurrentState]) {
            self.tableView.contentOffset.y = end
        }
    }

    /// The tucked-prompt chip: centred, 8 pt above the composer, the dock or the queue card (§4.5).
    func installPromptChip(_ chip: UIView) {
        promptChip = chip
        chip.translatesAutoresizingMaskIntoConstraints = false
        view.insertSubview(chip, belowSubview: noticeToast)
        let chipCenterX = chip.centerXAnchor.constraint(equalTo: view.centerXAnchor)
        promptChipCenterX = chipCenterX
        let chipAboveNotice = chip.bottomAnchor.constraint(equalTo: voice.notice.topAnchor, constant: -dp(8))   // VOICE: over the memo notice too
        chipAboveNotice.priority = .defaultHigh
        NSLayoutConstraint.activate([
            chipCenterX,
            chipAboveNotice,
            // [activity] and over the shelf when it shows (an empty shelf's top is 6 pt above the notice's)
            chip.bottomAnchor.constraint(lessThanOrEqualTo: activity.shelf.topAnchor, constant: ActivityShelfView.gap - dp(8)),
            chip.widthAnchor.constraint(lessThanOrEqualToConstant: dp(256)),
            chip.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: dp(16)),
        ])
    }

    /// The question dock replaces the composer (its draft is kept, hidden), pinned to the keyboard with its own gaps:
    /// 8 pt above the screen's bottom with the keyboard down, 4 pt above the keys with it up, 8 pt sides; at most the
    /// chat's height above the keyboard minus the bar, the status line and 30 pt. `nil` brings the composer back.
    // [talk] One dock slot, two owners (docs/spec/3x-talk.md §6.1, DECISION T12): a bot's question outranks the voice
    // dock; each owner keeps its view and the winner shows.
    enum DockOwner: Int { case voice = 0, question = 1 }
    private var docks: [DockOwner: UIView] = [:]

    func setDock(_ dock: UIView?, for owner: DockOwner, animated: Bool) {
        let previous = minimizedQuestion
        docks[owner] = dock
        let resume = minimizedQuestion
        if previous !== resume {
            previous?.removeFromSuperview()
            if let resume { composerNotices.addArrangedSubview(resume) }
            layoutComposerNotices()
        }
        // A minimized question still owns the voice pause and Escape key, while typing goes to chat.
        showPromptDock(resume == nil ? (docks[.question] ?? docks[.voice]) : nil, animated: animated)
        if owner == .question { voice.talkQuestionDock(shown: dock != nil) }
    }
    /// [groups] The room chrome reads these to place and hide its dock.
    var hasPromptDock: Bool { questionWaiting }
    /// Active voice capture, review, prompt dock, or modal sheet over the composer: a task/goal brief tucked for focus
    /// stays tucked when the text field resigns first responder (#512).
    var keepsComposerOpen: Bool {
        composer.memoActive || composer.memoPrimary != .normal || composer.dictating
            || composer.recorderContent != nil || composer.memoChip != nil
            || hasPromptDock || menus?.modelPanelOpen == true
            || (presentedViewController != nil && presentedViewController?.isBeingDismissed == false)
            || TalkController.shared.isLive(in: session as? ChatVoiceTurns)
    }
    func roomChromeChanged(animated: Bool) {
        guard isViewLoaded else { return }
        applyState()
        let changes = {
            self.view.layoutIfNeeded()
            if self.placeJumpButton() { self.view.layoutIfNeeded() }
            self.updateInsets()
        }
        if animated, view.window != nil, !HQMotion.reduced, UIView.areAnimationsEnabled {
            UIView.animate(withDuration: HQMotion.pane, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction], animations: changes)
        } else {
            changes()
        }
    }
    /// [groups] The row for a message (the hold menu's source).
    func roomRow(id: String) -> ChatRow? { rows.first { $0.id == id } }

    /// [macpass-chat] The Mac's message box's place in the column (its sides' inset, its gap above the window's foot),
    /// for the question dock that stands in for it; nil off the Mac or before the box is laid out.
    private func macDockPlace() -> (side: CGFloat, bottom: CGFloat)? {
        guard DeviceWord.isMac, let box = composer.macBoxFrame, composer.window != nil else { return nil }
        let frame = composer.convert(box, to: view)
        let side = (frame.minX - columnGuide.layoutFrame.minX).rounded(), bottom = (view.bounds.maxY - frame.maxY).rounded()
        guard side >= 0, side < 40, bottom > 0, bottom < 40 else { return nil }
        return (side, bottom)
    }

    func showPromptDock(_ dock: UIView?, animated: Bool) {
        guard isViewLoaded else { return }
        let old = promptDock
        guard old !== dock else { return }
        let fade = animated && view.window != nil && !HQMotion.reduced && UIView.areAnimationsEnabled
        #if DEBUG
        activity.motionProbe?.note(String(format: "dock %@ fade=%d composer=%.1f hidden=%d", dock == nil ? "leaves" : "shows", fade ? 1 : 0,
                                          composer.frame.minY, composer.isHidden ? 1 : 0))
        #endif
        promptDock = dock
        updateVerificationCodeBanner()
        if let dock {
            composer.endEditing(true)
            voice.composerCovered()   // VOICE: a take never records on behind the dock (it becomes the draft chip)
            if fade {
                // Verify round 1: a cross-fade drew the half-clear card's text over the transcript's. The card is opaque
                // and rises from below the screen's edge instead, like the keyboard it often replaces. It starts there
                // at its own size, laid out before it joins the screen (so only its position animates, never its
                // contents growing from a zero frame), and the layout pass below moves it into place.
                let side = dock is ComposerRowDock ? ChatMetrics.composerSideDown + composer.columnMargin
                                                   : (macDockPlace()?.side ?? 8) + composer.columnMargin
                let width = max(0, view.bounds.width - 2 * side)
                let height = dock.systemLayoutSizeFitting(CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
                                                          withHorizontalFittingPriority: .required,
                                                          verticalFittingPriority: .fittingSizeLevel).height
                let cap = dock is QuestionDockView ? round(view.bounds.height * (DeviceWord.isMac ? 0.62 : 0.56)) : view.bounds.height
                dock.translatesAutoresizingMaskIntoConstraints = true
                dock.frame = CGRect(x: side, y: view.bounds.maxY + dp(16), width: width, height: min(height, cap))
                dock.layoutIfNeeded()
            }
            dock.translatesAutoresizingMaskIntoConstraints = false
            view.insertSubview(dock, aboveSubview: composer)
            // [talk] The voice bar and its notices sit exactly where the composer's row sits (26 pt sides, 29 pt above the
            // screen's bottom, 8 pt above the keys), so nothing reaches the screen's edges; the question dock keeps its
            // own 8 pt card place.
            let row = dock is ComposerRowDock
            var side = row ? ChatMetrics.composerSideDown : 8
            var bottom = row ? ChatMetrics.composerBottomDown : 8, keys = row ? ChatMetrics.composerBottomUp : 4
            // [macpass-chat] On the Mac the question dock stood ~6 pt off the window's foot and ~7 pt wider each side than
            // the message box it replaces, so it jumped as it came in: it takes the box's own place.
            if !row, let box = macDockPlace() {
                side = box.side; bottom = box.bottom; keys = box.bottom
            }
            let followResting = dock.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -bottom)
            followResting.priority = .defaultHigh
            promptDockRestingBottom = [followResting]
            promptDockKeyboardBottom = []
            promptDockKeysGap = keys
            // [openclaw-look] Task progress (and the queue card on it) sits on the dock; with no progress card it is
            // 0 pt tall and the queue card rests on the dock as before.
            let gap = progressCard.bottomAnchor.constraint(equalTo: dock.topAnchor, constant: 0)
            progressGap.isActive = false
            promptQueueGap?.isActive = false
            promptQueueGap = gap
            syncDockGaps()
            syncProgressHeld()
            // The shelf is the top of what sits on the dock; the dock's page scrolls inside what is left.
            let stackTop = activity.shelf.topAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.topAnchor,
                                                               constant: ChatMetrics.statusLineHeight + dp(8))
            stackTop.priority = .required - 1
            promptStackTop?.isActive = false
            promptStackTop = stackTop
            var dockConstraints: [NSLayoutConstraint] = [
                dock.leadingAnchor.constraint(equalTo: columnGuide.leadingAnchor, constant: side),
                dock.trailingAnchor.constraint(equalTo: columnGuide.trailingAnchor, constant: -side),
                dock.bottomAnchor.constraint(lessThanOrEqualTo: view.bottomAnchor, constant: -bottom),
                dock.topAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.topAnchor,
                                          constant: ChatMetrics.statusLineHeight + dp(30)),
                gap,
                stackTop,
            ]
            if dock is QuestionDockView {
                // Leave room above the dock while the keyboard is down so preceding messages stay readable;
                // internal PagesScrollView scrolls tall choice lists cleanly.
                let maxDockHeight = dock.heightAnchor.constraint(lessThanOrEqualTo: view.heightAnchor,
                                                                 multiplier: DeviceWord.isMac ? 0.62 : 0.56)
                maxDockHeight.priority = UILayoutPriority(998)
                dockConstraints.append(maxDockHeight)
            }
            NSLayoutConstraint.activate(dockConstraints)
            syncPromptDockKeyboardConstraints()
            dock.alpha = 1
        } else {
            promptDockRestingBottom = []
            promptDockKeyboardBottom = []
            promptQueueGap?.isActive = false
            promptQueueGap = nil
            promptStackTop?.isActive = false
            promptStackTop = nil
            progressGap.isActive = true
            syncDockGaps()
            syncProgressHeld()
            composer.isHidden = false
            // [talk] The mic and the circle return under the finger that just dismissed the card: a second tap there
            // (a double tap on End) starts nothing.
            composer.quietActions()
        }
        refreshChatStarters()
        // The card leaving slides down past the screen's bottom edge (opaque all the way), uncovering the composer.
        let drop = old.map { max(120, view.bounds.height - $0.frame.minY + dp(16)) } ?? 0
        let changes = {
            self.composer.alpha = dock == nil ? 1 : 0
            if fade { old?.transform = CGAffineTransform(translationX: 0, y: drop) } else { old?.alpha = 0 }
            if self.isLoadingView {
                self.view.setNeedsLayout()
            } else {
                self.view.layoutIfNeeded()
            }
        }
        let done: (Bool) -> Void = { _ in
            #if DEBUG
            self.activity.motionProbe?.note(String(format: "dock done composer=%.1f", self.composer.frame.minY))
            #endif
            if old !== self.promptDock { old?.removeFromSuperview() }   // [talk] a dock that came back stays
            old?.transform = .identity
            if old === self.promptDock { old?.alpha = 1 }
            if self.promptDock != nil { self.composer.isHidden = true }
            self.updateInsets()
            self.updateJumpButton()
        }
        roomChrome?.stateChanged()   // [groups] its dock gives way to the question dock
        if fade {
            UIView.animate(withDuration: HQMotion.move, delay: 0, usingSpringWithDamping: 1, initialSpringVelocity: 0,   // motion-ok: `fade` is false under Reduce Motion
                           options: [.beginFromCurrentState, .allowUserInteraction], animations: changes, completion: done)
        } else {
            changes(); done(true)
        }
    }

    // MARK: MENUS: Find in chat

    /// ⋯ › Find: the find bar under the status line, its field focused.
    func showFind(selectedText: String? = nil) {
        let find = findController ?? ChatFindController(chat: self)
        findController = find
        #if targetEnvironment(macCatalyst)
        find.open(selectedText: selectedText ?? ChatTextSelector.selectedText(in: viewIfLoaded))
        #else
        find.open(selectedText: selectedText)
        #endif
    }

    private static var findBarSide: CGFloat { DeviceWord.isMac ? ChatMetrics.sideInset : 12 }

    /// [mac] Stress test 2026-10-28 #79: the notice's top constraint, moved under `anchor` (6 pt gap); the old one goes.
    private func noticeTop(under anchor: UIView) -> NSLayoutConstraint {
        noticeToastTop?.isActive = false
        let top = noticeToast.topAnchor.constraint(equalTo: anchor.bottomAnchor, constant: noticeGap(under: anchor))
        noticeToastTop = top
        return top
    }

    /// Owner 2026-11-15: "Model changed to …" sat a whole empty status line below the title. With no status words the
    /// notice takes the status line's place under the title; it steps down under the words when they show.
    private func noticeGap(under anchor: UIView) -> CGFloat {
        anchor === statusPill && statusPill.text == nil ? -ChatMetrics.statusLineHeight : ChatMetrics.underBarGap
    }

    /// [Mac AAA 2026-11-17] The Find bar's and the Search Earlier pill's tops, under the status line.
    private weak var findBarTop: NSLayoutConstraint?
    private weak var earlierPillTop: NSLayoutConstraint?

    /// [Mac AAA 2026-11-17] The Find bar sat a whole empty status line below the title (8 + 34 + 8 pt: twice the gap of
    /// a notice there), the fault the owner caught for the notice on 2026-11-15. As the notice does, with no status
    /// words it takes the status line's place 8 pt under the title, and steps down under the words when they show.
    private var findGap: CGFloat {
        guard DeviceWord.isMac else { return 4 }
        return statusPill.text == nil ? -ChatMetrics.statusLineHeight : ChatMetrics.underBarGap
    }

    /// The Search Earlier pill's top under the status line, every device: in the status line's place with no words,
    /// under the words when they show (the notice's `noticeGap`).
    private var earlierGap: CGFloat {
        statusPill.text == nil ? -ChatMetrics.statusLineHeight : ChatMetrics.underBarGap
    }

    private func updateNoticeTop() {
        if let earlierPillTop, earlierPillTop.constant != earlierGap {
            earlierPillTop.constant = earlierGap
            updateInsets()
            if view.window != nil, !earlierPill.isHidden {
                HQMotion.animate(HQMotion.fade, options: [.beginFromCurrentState], changes: { self.view.layoutIfNeeded() })
            }
        }
        if let findBarTop, findBarTop.constant != findGap {
            findBarTop.constant = findGap
            updateInsets()
            if view.window != nil { HQMotion.animate(HQMotion.fade, options: [.beginFromCurrentState], changes: { self.view.layoutIfNeeded() }) }
        }
        guard let top = noticeToastTop, let anchor = top.secondItem as? UIView else { return }
        let gap = noticeGap(under: anchor)
        guard top.constant != gap else { return }
        top.constant = gap
        guard noticeToast.isShowing, view.window != nil else { return }
        HQMotion.animate(HQMotion.fade, options: [.beginFromCurrentState], changes: { self.view.layoutIfNeeded() })
    }

    func showFindBar(_ bar: ChatFindBar) {
        guard bar.superview == nil else { return }
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.alpha = 0
        // [mac] Stress test 2026-10-28 #79: notices ("Read Replies Aloud is on") draw over the bar and sit under it, not
        // hidden behind it (the Desktop Look bar is opaque; the glass one faded them).
        view.insertSubview(bar, belowSubview: noticeToast)
        let top = bar.topAnchor.constraint(equalTo: statusPill.bottomAnchor, constant: findGap)
        findBarTop = top
        NSLayoutConstraint.activate([
            top,
            // [mac] Stress test 2026-10-28 #53: on the composer's and the bubbles' edges (it was 4 to 14 pt wider).
            bar.leadingAnchor.constraint(equalTo: columnGuide.leadingAnchor, constant: Self.findBarSide),
            bar.trailingAnchor.constraint(equalTo: columnGuide.trailingAnchor, constant: -Self.findBarSide),
        ])
        NSLayoutConstraint.activate([noticeTop(under: bar)])
        findInset = ChatFindBar.height + dp(8)
        onEngage?(.find)   // [tasks] the pinned panel rolls up while you find
        // Two lines at large text, the Search Earlier row: the transcript starts under the bar as drawn.
        bar.onHeightChange = { [weak self] height in
            guard let self, self.findInset > 0 else { return }
            self.findInset = height + dp(8)
            self.updateInsets()
        }
        updateInsets()
        UIView.animate(withDuration: HQMotion.reduced ? 0 : 0.2) { bar.alpha = 1 }
    }

    func hideFindBar(_ bar: ChatFindBar) {
        findInset = 0
        NSLayoutConstraint.activate([noticeTop(under: statusPill)])
        pendingFindRow = nil
        updatesFound = nil
        updateInsets()
        UIView.animate(withDuration: HQMotion.reduced ? 0 : 0.2, animations: { bar.alpha = 0 }) { _ in
            bar.removeFromSuperview()
        }
    }

    /// The matches or the current one changed: the bubbles on screen draw them again.
    func findHighlightsChanged() {
        for case let cell as ChatBubbleCell in tableView.visibleCells {
            cell.setFind(findController?.highlight(forRow: cell.rowId))
        }
    }

    /// The part indices of a reply's built bubbles, oldest first (nil while its rows aren't built). A reply's text parts
    /// with nothing drawn between them are one bubble, under its first part's id (`ChatRowBuilder.appendAssistant`), so
    /// Find puts a match in a later part into the bubble that starts at or before it.
    func findBubbleParts(ofMessage messageId: String) -> [Int]? {
        var parts: [Int] = []
        for row in model.allRows where row.messageId == messageId {
            if case .bubble(let b) = row.kind, !b.mine, row.id == "\(messageId)|b\(b.partIndex)" { parts.append(b.partIndex) }
        }
        return parts.isEmpty ? nil : parts.sorted()
    }

    /// Brings a match into view: its row is shown first (revealed from the hidden old end, or built down to it), then
    /// the current occurrence lands a third of the way down the room between the find bar and the composer.
    func revealFindMatch(_ match: ChatFindMatch) {
        var target = findController?.drawnPlace(of: match).rowId ?? match.rowId
        // [exchange] A reply folded into a talk between bots: Find goes to its line; a tap on the line then opens its
        // sheet at that reply. (The sheet doesn't open by itself: it would cover Find's own Next and Previous at
        // every folded match.)
        var folded = false
        if let at = session.messages.lastIndex(where: { $0.id == match.messageId }),
           let open = UpdateGroups.opening(rowId: match.rowId, message: at, input: input()) {
            target = open.line
            folded = true
            updatesFound = (open.line, open.member)
        }
        if !folded { updatesFound = nil }
        pendingFindRow = target
        if rows.contains(where: { $0.id == target }) {
            scrollToPendingFind()
            return
        }
        if let index = model.allRows.firstIndex(where: { $0.id == target }) {
            model.reveal(index - model.shownCount + 20)
        } else if session.messages.contains(where: { $0.id == match.messageId }) {
            fillGeneration += 1
            model.rebuildAll(input(), syncMessages: Self.syncBuildMessages, oldestShown: match.messageId)
            model.reveal(20)
            // Its rows exist now: the bubble that draws the match (a later part joined into an earlier one).
            pendingFindRow = folded ? target : findController?.drawnPlace(of: match).rowId ?? target
        } else {
            pendingFindRow = nil
            return
        }
        requestApply(urgent: true)
        if pendingFindRow != nil { scrollToPendingFind() }
        startFill()
    }

    private func scrollToPendingFind() {
        guard let id = pendingFindRow, let index = rows.firstIndex(where: { $0.id == id }) else { return }
        // Clamped bubbles shape only the visible pieces. Expand before locating an occurrence in hidden text.
        if layouts.indices.contains(index), case .bubble(let bubble) = layouts[index].content {
            var changed = bubble.showMoreFrame != nil && expanded.insert(id).inserted
            for (i, block) in bubble.blocks.enumerated() where block.codeOpen == false {
                if expanded.insert("\(id)#c\(i)").inserted { changed = true }
            }
            if changed {
                rebuildMessage(rows[index].messageId)
                return
            }
        }
        // Move to the estimate so the layout queue prioritizes this row. Refine the exact
        // occurrence, including any expansion, when that measurement reaches the table.
        if !pendingLayouts.contains(index) { pendingFindRow = nil }
        leadPinEnded = true   // [tasks]
        stopGlide()
        stopStreamGlide()
        following = false
        anchorMessageId = nil
        let room = max(1, tableView.bounds.height - topInset - tableView.contentInset.top)
        let minimum = minOffset
        func place(_ pointY: CGFloat) {
            let maxOffset = max(minimum, tableView.contentSize.height + topInset - tableView.bounds.height)
            let target = pointY + room / 3 - tableView.bounds.height + topInset
            tableView.contentOffset.y = min(maxOffset, max(minimum, target))
        }
        let rect = tableView.rectForRow(at: IndexPath(row: index, section: 0))
        place(rect.maxY)
        tableView.layoutIfNeeded()
        // A tall reply: the occurrence itself, not the bubble's top.
        if let cell = tableView.cellForRow(at: IndexPath(row: index, section: 0)) as? ChatBubbleCell, let box = cell.currentFindRect(),
           box.minY > room / 2 {
            place(rect.maxY - box.minY + dp(8))
            tableView.layoutIfNeeded()
        }
        updateJumpButton()
        updateBottomEdge()
        revealIfNeeded()
        findHighlightsChanged()
    }

    // MARK: [tasks] Lead

    /// [tasks] A task's details above its chat (owner 2026-11-05: the conversation lives on the task page). The lead
    /// scrolls with the rows and shows once every built row is held (a long chat brings it in as you scroll back;
    /// older history read later comes in under it). Its box fills the room a short chat leaves, so the rows sit by the
    /// composer as in any chat and the lead stays at the top. No placeholder shows while there is a lead.
    /// [tasks] Owner 2026-11-07 ("I love all of that. Go." to the Pinned Task design, step 3): a page's own panel
    /// pinned under the bar, outside the transcript, so it never scrolls away with the rows nor waits for them all to be
    /// built (the lead showed only then, so a long chat opened with no task at all). The safe area grows by the panel's
    /// height, as Sessions' chips do: the status line, the notices, the find bar, the empty chat's intro and the rows
    /// all start under it, and the rows scroll up under its edge.
    func setTopAccessory(_ controller: UIViewController) {
        guard topAccessory == nil else { return }
        loadViewIfNeeded()
        topAccessory = controller
        addChild(controller)
        controller.view.translatesAutoresizingMaskIntoConstraints = false
        controller.view.backgroundColor = .clear
        // Over the rows and the top edge's own views (the Mac's bar backing, the edge element and its stand-in: the
        // Mac's hard edge drew over a panel put under them), under the status line, the notices and the composer.
        view.insertSubview(controller.view, aboveSubview: edgeStandIn)
        // The empty chat's intro goes under it: the task's view covers the chat, and the intro had drawn over the task.
        if placeholder.superview === view { view.insertSubview(placeholder, belowSubview: controller.view) }
        let height = controller.view.heightAnchor.constraint(equalToConstant: 0)
        let top = controller.view.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor)
        NSLayoutConstraint.activate([
            controller.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            controller.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            top,
            height,
        ])
        controller.didMove(toParent: self)
        topAccessoryHeight = height
        topAccessoryTop = top
        tableView.alwaysBounceVertical = true   // a short chat can still be pulled, which rolls the panel up
    }

    /// [session-strip] The bot's other chats under the bar (SessionStrip.swift), offered as the screen is made and
    /// taken when it first appears, unless something else (a task's page) has put its own panel there by then.
    var makeTopStrip: (() -> UIViewController?)?
    #if !targetEnvironment(macCatalyst)
    /// Right-edge slide-over drawer showing the bot's chats (`PhoneBotChatsDrawer.swift`).
    var makeBotChatsDrawer: (() -> PhoneBotChatsDrawer?)?
    private(set) var botChatsDrawer: PhoneBotChatsDrawer?
    #endif
    #if targetEnvironment(macCatalyst)
    /// [bot-chat-sessions] The Mac inspector's Chats tab for this chat (every chat of its bot's); nil for a chat with
    /// no bot of its own (a group room).
    var makeChatsPanel: (() -> BotChatsPanel?)?

    /// [bot-chat-back] Owner 2026-11-19: a chat opened from a bot's own chat (a tab, the Chats list, New Chat) takes
    /// the bot chat's place in the pane. While the Mac session tab bar is on (`SessionStripPref.isOn`), the pinned Bot
    /// Chat tab replaces the `<` chevron so the header stays steady, while ⌘[ and Escape's last step still return to
    /// Bot Chat; turning the strip off restores `<` in the bar.
    var backToBotChat: (() -> Void)? {
        didSet { updateBackToBotChatButton() }
    }

    func updateBackToBotChatButton() {
        let had = navigationItem.leftBarButtonItems?.filter { $0.accessibilityIdentifier != Self.backToBotChatID } ?? []
        let besideProject = (topAccessory as? SessionStripController)?.besideOwnProject == true
        guard backToBotChat != nil, !SessionStripPref.isOn || besideProject else {
            navigationItem.leftBarButtonItems = had.isEmpty ? nil : had
            return
        }
        let item = UIBarButtonItem(image: Self.barImage("chevron.backward"), primaryAction: UIAction { [weak self] _ in self?.backToBotChat?() })
        item.accessibilityIdentifier = Self.backToBotChatID
        item.accessibilityLabel = "Back to Bot Chat"
        item.title = "Back to Bot Chat"   // the Mac shows a bar button's title as its tip
        navigationItem.leftBarButtonItems = [item] + had
    }
    #endif
    static let backToBotChatID = "chat.back-to-bot"

    #if targetEnvironment(macCatalyst)
    /// Height of the visible `SessionStripController` under the navigation bar (0 when absent or hidden).
    var visibleSessionStripHeight: CGFloat {
        guard let strip = topAccessory as? SessionStripController, !strip.view.isHidden,
              let height = topAccessoryHeight?.constant, height > 0.5 else { return 0 }
        return height
    }
    #endif

    /// [tasks] The pinned panel's height (the page measures what it draws and caps it); 0 lays it away. `insets`: the
    /// transcript starts under it (a bar); false, it covers the transcript and the chat's layout stays as it is.
    func setTopAccessoryHeight(_ value: CGFloat, insets: Bool = true, animated: Bool) {
        guard let topAccessoryHeight else { return }
        #if !targetEnvironment(macCatalyst)
        updateMobileTopEdgeLook()
        #endif
        let scale = max(view.window?.screen.scale ?? traitCollection.displayScale, 1)
        let target = max(0, (value * scale).rounded(.up) / scale)   // to the pixel: a fraction left a line of rows above it
        let inset = insets ? target : 0
        guard abs(topAccessoryHeight.constant - target) > 0.5 || abs(additionalSafeAreaInsets.top - inset) > 0.5 else { return }
        let change = {
            topAccessoryHeight.constant = target
            self.topAccessoryTop?.constant = -inset
            self.additionalSafeAreaInsets.top = inset
            self.view.layoutIfNeeded()
        }
        if animated, view.window != nil, !HQMotion.reduced, UIView.areAnimationsEnabled {
            UIView.animate(withDuration: HQMotion.pane, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) { change() }   // motion-ok: off under Reduce Motion
        } else {
            change()
        }
        #if targetEnvironment(macCatalyst)
        updateTopBand()
        if Theme.isDesktop {
            let wantClear = visibleSessionStripHeight > 0
            let hasClear = navigationItem.standardAppearance?.shadowColor == .clear
            if wantClear != hasClear {
                let look = macDesktopBar()
                if wantClear { look.shadowColor = .clear }
                navigationItem.standardAppearance = look
                navigationItem.scrollEdgeAppearance = look
                navigationItem.compactAppearance = look
                navigationItem.compactScrollEdgeAppearance = look
            }
        }
        // [mac-ui-audit] The side panel's rule follows the strip's line (`MacInspector.stripHeight`): the split lays out again.
        var holder = parent
        while let next = holder, !(next is RootSplitController) { holder = next.parent }
        holder?.view.setNeedsLayout()
        #endif
    }

    /// [tasks] The room between the bar and the composer (the pinned panel keeps some of it for the chat).
    var roomUnderBar: CGFloat {
        let barBottom = view.safeAreaInsets.top - additionalSafeAreaInsets.top
        return max(0, transcriptBottom - barBottom)
    }

    /// [tasks] The room from the bar down to the composer's top (a panel covering the transcript ends there).
    var roomToComposer: CGFloat {
        let barBottom = view.safeAreaInsets.top - additionalSafeAreaInsets.top
        return max(0, composer.frame.minY - barBottom)
    }

    /// [tasks-first] The room from the bar down to the composer's foot: a task's view covers the composer too (its own
    /// one-line message box stands at its foot), and ends where the composer does (above the keys while they are up).
    var roomToComposerFoot: CGFloat {
        let barBottom = view.safeAreaInsets.top - additionalSafeAreaInsets.top
        return max(0, composer.frame.maxY - barBottom)
    }

    func setLead(_ controller: UIViewController) {
        guard lead == nil else { return }
        lead = controller
        addChild(controller)
        controller.view.backgroundColor = .clear
        leadUpright.addSubview(controller.view)
        controller.didMove(toParent: self)
        if isViewLoaded { installLead(); updatePlaceholder(animated: false) }
    }

    /// [tasks] A view at the foot of the lead's box: it stays right above the first message (or the bar while the
    /// chat is empty), however much room the box fills.
    func setLeadFoot(_ controller: UIViewController) {
        guard leadFoot == nil else { return }
        leadFoot = controller
        addChild(controller)
        controller.view.backgroundColor = .clear
        leadUpright.addSubview(controller.view)
        controller.didMove(toParent: self)
        if isViewLoaded, lead != nil { layoutLead() }
    }

    private func installLead() {
        leadUpright.transform = CGAffineTransform(scaleX: 1, y: -1)   // upright in the inverted table
        leadBox.addSubview(leadUpright)
        leadBox.accessibilityIdentifier = "chat.lead"
        leadSizeWatch = tableView.observe(\.contentSize, options: [.new]) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.queueLeadLayout() }
        }
        for name in [UITextField.textDidBeginEditingNotification, UITextView.textDidBeginEditingNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(leadFieldBegan(_:)), name: name, object: nil)
        }
        layoutLead()
    }

    @objc private func leadFieldBegan(_ note: Notification) {
        guard let field = note.object as? UIView, field.isDescendant(of: leadUpright) else { return }
        leadPinEnded = true   // writing in the lead: the field's place wins over the lead's top
        DispatchQueue.main.async { [weak self] in self?.revealLeadField(animated: true) }
    }

    /// [tasks] A field in the lead that takes the keys (a step, the notes) stays in sight between the top bar and what
    /// sits on the keys. The chat keeps what is just above the composer as the keys rise, which lifted a field near
    /// the top out of view.
    private func revealLeadField(animated: Bool) {
        guard lead != nil, lead?.view.isHidden == false, !tableView.isTracking,
              let field = Self.firstResponder(in: leadUpright) else { return }
        let rect = field.convert(field.bounds, to: view)
        let top = topInset + dp(8), bottom = transcriptBottom - dp(8)
        guard bottom - top > 44 else { return }
        var shift: CGFloat = 0   // how far the content moves up the screen
        if rect.maxY > bottom { shift = rect.maxY - bottom }
        if rect.minY - shift < top { shift = rect.minY - top }
        guard abs(shift) > 0.5 else { return }
        leadPinEnded = true
        stopGlide()
        stopStreamGlide()
        following = false
        anchorMessageId = nil
        // Upside down: a larger offset moves the table's content down the screen.
        let low = -tableView.contentInset.top
        let high = max(low, tableView.contentSize.height + tableView.contentInset.bottom - tableView.bounds.height)
        let y = min(max(tableView.contentOffset.y - shift, low), high)
        tableView.setContentOffset(CGPoint(x: 0, y: y), animated: animated)
    }

    private static func firstResponder(in view: UIView) -> UIView? {
        if view.isFirstResponder { return view }
        for sub in view.subviews { if let hit = firstResponder(in: sub) { return hit } }
        return nil
    }

    /// Off the table's own update: the footer is set again once its rows have settled.
    private func queueLeadLayout() {
        guard !leadLayoutQueued else { return }
        leadLayoutQueued = true
        DispatchQueue.main.async { [weak self] in
            self?.leadLayoutQueued = false
            self?.layoutLead()
        }
    }

    private func layoutLead() {
        guard let lead, isViewLoaded, tableView.bounds.width > 0 else { return }
        let all = model.hiddenOlder == 0 && model.builtFrom == 0
        let boxNow = tableView.tableFooterView === leadBox ? leadBox.bounds.height : 0
        let rowsHeight = max(0, tableView.contentSize.height - boxNow)
        let room = tableView.bounds.height - tableView.contentInset.top - topInset
        let width = tableView.bounds.width
        let column = ReadableColumn.fit(pane: width)
        let foot = leadFoot.map {
            $0.view.systemLayoutSizeFitting(CGSize(width: column.width, height: UIView.layoutFittingCompressedSize.height),
                                            withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel).height.rounded(.up)
        } ?? 0
        let height = all ? max(leadHeight + foot, room - rowsHeight).rounded(.up) : 0
        if tableView.tableFooterView !== leadBox || abs(boxNow - height) > 0.5 || leadBox.bounds.width != width {
            leadBox.frame = CGRect(x: 0, y: 0, width: width, height: height)
            tableView.tableFooterView = leadBox
        }
        leadUpright.bounds = CGRect(x: 0, y: 0, width: width, height: height)
        leadUpright.center = CGPoint(x: width / 2, y: height / 2)
        let frame = CGRect(x: column.margin, y: 0, width: column.width, height: max(leadHeight, 1))
        if lead.view.frame != frame { lead.view.frame = frame }
        lead.view.isHidden = !all
        if let leadFoot {
            let place = CGRect(x: column.margin, y: max(leadHeight, height - foot), width: column.width, height: foot)
            if leadFoot.view.frame != place { leadFoot.view.frame = place }
            leadFoot.view.isHidden = !all
        }
        // The page opens on the task: its top stays put as history, replies, the keys or a tip card come, as any chat
        // scrolled up keeps its place (a task with no chat opened at the bottom of a long lead).
        guard all, leadHeight > 0, !leadPinEnded else { return }
        if tableView.isTracking { leadPinEnded = true; return }
        if tableView.contentSize.height > room + 1 { showLead(animated: false) }
    }

    /// [tasks] The lead in view, the transcript's start (Ask's first look, the title's tap).
    func showLead(animated: Bool) {
        guard lead != nil, tableView.tableFooterView === leadBox else { return }
        stopGlide()
        stopStreamGlide()
        following = false
        anchorMessageId = nil
        let top = max(tableView.contentSize.height + topInset - tableView.bounds.height, -tableView.contentInset.top)
        tableView.setContentOffset(CGPoint(x: 0, y: top), animated: animated)
    }

    // MARK: Debug

    /// Rows the table holds / rows built, and whether older history can still arrive (perf probe).
    var debugCounts: (shown: Int, built: Int, canGrowOlder: Bool) {
        (rows.count, model.allRows.count, model.hiddenOlder > 0 || model.builtFrom > 0 || session.hasOlder || session.isLoadingOlder)
    }

    #if DEBUG
    /// Tests: the layouts of the rows the table holds.
    var debugLayouts: [RowLayout] { layouts }
    var debugLayoutCorrectionPending: Bool { repairingLayouts || !pendingLayouts.isEmpty }

    /// Tests: holds the layout queue until the returned closure runs, so a measure lands after newer deltas.
    func debugHoldLayoutQueue() -> () -> Void {
        let gate = DispatchSemaphore(value: 0)
        layoutQueue.async { gate.wait() }
        return { gate.signal() }
    }

    /// [updates] Opens the sheet of a grouped line (screenshots: `-HQDemoOpenGroups`): the newest one, or with
    /// `-HQDemoOpenGroup <n>` the n-th newest (1 = the newest). `-HQDemoOpenMember <n>` opens it at its n-th member.
    func debugOpenGroups(group: Int?, member: Int?) {
        let lines = model.allRows.filter { $0.id.hasSuffix(UpdateGroups.lineSuffix) }   // newest first
        let n = max(1, group ?? 1)
        guard n <= lines.count else { return }
        let line = lines[n - 1]
        guard let opened = UpdateGroups.opened(line: line.id, messageId: line.messageId, input: input()) else { return }
        let at = member.flatMap { $0 >= 1 && $0 <= opened.members.count ? opened.members[$0 - 1].id : nil }
        openUpdates(lineId: line.id, at: at)
    }

    /// [voice record] Opens every voice chat line (screenshots).
    func debugOpenVoiceRecords() {
        for row in model.allRows where row.id.hasSuffix("|vc") { expanded.insert(row.id) }
        activityRebuildAll()
    }

    /// Opens the tool rows of the newest message that has them (screenshots).
    func debugExpandNewestTools() {
        var lowest: String?
        for row in rows.prefix(40) {
            switch row.kind {
            case .toolRun(let t) where t.tools.count > 1: expanded.insert(row.id); lowest = row.messageId
            case .thought: expanded.insert(row.id); lowest = row.messageId
            case .backgroundResult(let b) where b.group?.count == 1: expanded.insert(row.id); lowest = row.messageId
            default: break
            }
        }
        if let lowest, let index = session.messages.lastIndex(where: { $0.id == lowest }) {
            model.rebuildNewest(input(), fromMessage: max(0, index - 1))
            requestApply(urgent: true)
        }
    }

    func debugSendComposer() { composer.submit() }

    /// Scrolls toward older rows by `points` and stops following (screenshots).
    func debugScroll(by points: CGFloat) {
        following = false
        tableView.contentOffset.y = min(tableView.contentOffset.y + points,
                                        max(minOffset, tableView.contentSize.height + topInset - tableView.bounds.height))
        tableView.layoutIfNeeded()
        updateJumpButton()
        revealIfNeeded()
    }

    /// [shopping] Screenshots: the chat scrolled so the first row whose id starts with `prefix` has its top `top`
    /// points under the screen's top (the table is flipped: a row's visual top is its rect's maxY).
    func debugScrollToRow(prefix: String, top: CGFloat = 110) {
        guard let i = rows.firstIndex(where: { $0.id.hasPrefix(prefix) }) else { return }
        let rect = tableView.rectForRow(at: IndexPath(row: i, section: 0))
        following = false
        tableView.contentOffset.y = max(minOffset, min(rect.maxY - tableView.bounds.height + top,
                                                       tableView.contentSize.height + topInset - tableView.bounds.height))
        updateJumpButton()
        revealIfNeeded()
    }

    /// [Mac AAA 2026-11-16] Tours: back to the newest row, following again.
    func debugScrollToNewest() { scrollToBottom(animated: false) }

    /// [Mac AAA 2026-11-16] Tours: the placeholder in `mode` over the chat (the loading skeleton, which a stand-in
    /// answers too fast to photograph), or gone again with nil.
    func debugShowPlaceholder(_ mode: ChatPlaceholderView.Mode?) {
        placeholder.mode = mode
        placeholder.isHidden = mode == nil
        placeholder.alpha = 1
        tableView.alpha = mode == nil ? 1 : 0
        updatePlaceholderFrame()
    }

    /// [Mac AAA 2026-11-16] Tours: a brand-new chat's intro (the face, the name, Talk and Bot Info) over this chat, as a
    /// stand-in that can't start a chat never shows it.
    func debugShowIntro() {
        var intro = emptyIntro()
        intro.name = true
        debugShowPlaceholder(.empty(name: botName, head: session.head, profile: session.profile, intro: intro))
    }

    /// The held reply's first row: its top, from the screen's top (keyboard checks).
    var debugAnchorRowTop: CGFloat? {
        guard let anchorMessageId, let id = rows.last(where: { $0.messageId == anchorMessageId })?.id else { return nil }
        return screenTop(ofRow: id)
    }

    /// The row ids on screen, top to bottom (tests and traces).
    var debugVisibleRowIds: [String] {
        (tableView.indexPathsForVisibleRows ?? []).sorted { $0.row > $1.row }.map { rows[$0.row].id }
    }

    /// [Mac AAA 2026-11-17] Tours: the status capsule's words through its own path (nil: gone).
    func debugStatus(_ text: String?) { statusPill.set(text); updateTopEdgeReach() }

    /// [Mac AAA 2026-11-17] Tours: the Search Earlier pill in a state, as at the top of what is loaded.
    func debugEarlier(_ state: ChatEarlierPill.State) {
        earlierPill.set(state)
    }

    /// [Mac AAA 2026-11-17] Tours: the light or dark the top bar and everything on it is drawn in, against the window's,
    /// and what could feed the bar from the transcript (the owner: white words on a pale bar over a blue message).
    var debugTopBarReport: String {
        func style(_ v: UIView?) -> String {
            guard let v else { return "-" }
            return v.traitCollection.userInterfaceStyle == .dark ? "dark" : "light"
        }
        let bar = navigationController?.navigationBar
        let scroll = contentScrollView(for: .top)
        let feed = scroll === edgeHost ? "transcript" : scroll == nil ? "none (system picks)" : "still"
        let edges = topEdgeElement.interactions.filter { $0 is UIScrollEdgeElementContainerInteraction }.count
        #if targetEnvironment(macCatalyst)
        let buttons = (headerButtons() ?? []).map(style).joined(separator: ",")
        #else
        let buttons = "-"
        #endif
        return "window \(style(view.window)) bar \(style(bar)) title \(style(titleView)) buttons [\(buttons)] "
            + "status \(style(statusPill)) notice \(style(noticeToast)); bar's scroll view \(feed), top edge effect "
            + "\(edgeHost.topEdgeEffect.isHidden ? "off" : "on"), top edge elements \(edges)"
    }
    #endif
}

/// CSS cubic-bezier timing (x(t) solved by Newton's method, bisection fallback).
nonisolated struct UnitBezier {
    let ax, bx, cx, ay, by, cy: Double

    init(_ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double) {
        cx = 3 * x1; bx = 3 * (x2 - x1) - cx; ax = 1 - cx - bx
        cy = 3 * y1; by = 3 * (y2 - y1) - cy; ay = 1 - cy - by
    }

    private func x(_ t: Double) -> Double { ((ax * t + bx) * t + cx) * t }
    private func y(_ t: Double) -> Double { ((ay * t + by) * t + cy) * t }
    private func dx(_ t: Double) -> Double { (3 * ax * t + 2 * bx) * t + cx }

    func solve(_ progress: Double) -> Double {
        let p = min(1, max(0, progress))
        var t = p
        for _ in 0..<8 {
            let e = x(t) - p
            if abs(e) < 1e-6 { return y(t) }
            let d = dx(t)
            if abs(d) < 1e-6 { break }
            t -= e / d
        }
        var lo = 0.0, hi = 1.0
        t = p
        for _ in 0..<30 {
            let v = x(t)
            if abs(v - p) < 1e-6 { break }
            if v < p { lo = t } else { hi = t }
            t = (lo + hi) / 2
        }
        return y(t)
    }
}

/// Hands immutable values (attributed strings) to a background queue.
nonisolated struct UncheckedSendable<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

/// Pure timing clock for the send lift animation (`ChatViewController.liftStep`).
/// Uses the display link's actual frame interval (`targetTimestamp - timestamp`) rather than hardware minimum
/// `duration` (which stays 8.33 ms on ProMotion Macs even when ticking at 60 Hz), absorbs at most one bounded
/// early commit hitch (`maxEarlyShift`) so frame 0 isn't eaten, and enforces a wall-clock deadline so the lift
/// never stretches into slow motion.
nonisolated struct LiftClock {
    static let maxEarlyShift: CFTimeInterval = 0.08
    private(set) var start: CFTimeInterval?
    private(set) var wallStart: CFTimeInterval?
    private(set) var last: CFTimeInterval = 0
    private(set) var shifted: CFTimeInterval = 0

    mutating func progress(timestamp now: CFTimeInterval, targetTimestamp: CFTimeInterval,
                           duration: CFTimeInterval) -> Double {
        if start == nil {
            start = now
            wallStart = now
            last = now
        }
        let expected = max(1.0 / 120.0, targetTimestamp - now)
        let gap = now - last
        if gap > max(expected * 1.6, 0.028),
           shifted < Self.maxEarlyShift,
           let s = start, now - s < 0.12 {
            let credit = min(gap - expected, Self.maxEarlyShift - shifted)
            if credit > 0 {
                start = s + credit
                shifted += credit
            }
        }
        last = now
        let safeDuration = max(0.001, duration)
        // Because `shifted` is strictly bounded by `maxEarlyShift`, `start <= wallStart + maxEarlyShift`,
        // so `logical` is mathematically guaranteed to reach 1.0 by `wallStart + safeDuration + maxEarlyShift`
        // without jumping forward on frame 1 after an absorbed early commit hitch.
        let logical = (targetTimestamp - (start ?? now)) / safeDuration
        return min(1, max(0, logical))
    }
}

/// A display-link glide's own clock (verify round 3): a frame counts its real length, but a gap longer than `hitch` (a
/// main-thread hitch) counts as one ordinary frame, so the glide pauses for it instead of skipping the rest of its way in
/// one frame. Cumulative hitch dilation is bounded by `maxDilation` so sustained slow frames never drag a glide into
/// multi-second slow motion.
struct GlideClock {
    static let hitch: CFTimeInterval = 0.05
    static let pausedFrame: CFTimeInterval = 1.0 / 60
    static let maxDilation: CFTimeInterval = 0.25
    private(set) var elapsed: CFTimeInterval = 0
    private var last: CFTimeInterval = 0
    private var dilated: CFTimeInterval = 0

    static func started(_ now: CFTimeInterval = CACurrentMediaTime()) -> GlideClock {
        var clock = GlideClock()
        clock.start(now)
        return clock
    }

    mutating func start(_ now: CFTimeInterval = CACurrentMediaTime()) {
        elapsed = 0
        last = now
        dilated = 0
    }

    private static func step(_ gap: CFTimeInterval, remainingDilation: CFTimeInterval) -> (advance: CFTimeInterval, saved: CFTimeInterval) {
        let dt = max(0, gap)
        guard dt > hitch, remainingDilation > 0 else { return (dt, 0) }
        let saved = min(dt - pausedFrame, remainingDilation)
        return (dt - saved, saved)
    }

    /// Advances to `now` and returns the time elapsed on this clock.
    mutating func tick(_ now: CFTimeInterval = CACurrentMediaTime()) -> CFTimeInterval {
        let s = Self.step(now - last, remainingDilation: max(0, Self.maxDilation - dilated))
        elapsed += s.advance
        dilated += s.saved
        last = now
        return elapsed
    }

    /// What `tick` would return now, without advancing.
    func peek(_ now: CFTimeInterval = CACurrentMediaTime()) -> CFTimeInterval {
        elapsed + Self.step(now - last, remainingDilation: max(0, Self.maxDilation - dilated)).advance
    }
}

// [talk] The away pill rests above everything at this screen's bottom (docs/spec/3x-talk.md §6.6).
extension ChatViewController: TalkPillAnchoring {
    var talkPillBottomInWindow: CGFloat {
        guard isViewLoaded else { return 0 }
        return view.convert(CGPoint(x: 0, y: bottomStackTop), to: nil).y
    }

    #if !targetEnvironment(macCatalyst)
    fileprivate func timestampPeekShouldBegin(_ pan: UIPanGestureRecognizer) -> Bool {
        guard botChatsDrawer?.isPresented != true else { return false }
        let v = pan.velocity(in: view)
        // A left drag on an eligible own bubble quotes; elsewhere it reveals the transcript's timestamps.
        guard ReplySwipe.canPeek(velocity: v, claimsReply: false) else { return false }
        // Never hijack horizontal scrolling inside wide code blocks or tables.
        let location = pan.location(in: tableView)
        let translation = pan.translation(in: tableView)
        let pt = CGPoint(x: location.x - translation.x, y: location.y - translation.y)
        var hit = tableView.hitTest(pt, with: nil)
        while let current = hit, current !== tableView {
            if let sv = current as? UIScrollView, sv.isScrollEnabled, sv.contentSize.width > sv.bounds.width + 1 {
                return false
            }
            if let cell = current as? ChatBubbleCell {
                return ReplySwipe.canPeek(velocity: v, claimsReply: cell.claimsReplySwipe(
                    at: tableView.convert(pt, to: cell), velocity: pan.velocity(in: cell)))
            }
            hit = current.superview
        }
        return true
    }

    fileprivate var transcriptPanGesture: UIPanGestureRecognizer { tableView.panGestureRecognizer }

    @objc private func handleTimestampPeek(_ pan: UIPanGestureRecognizer) {
        let cells = tableView.visibleCells.compactMap { $0 as? ChatBubbleCell }
        switch pan.state {
        case .began, .changed:
            let dx = max(0, -pan.translation(in: view).x)
            let progress = min(1, dx / 64)
            for cell in cells { cell.setTimestampPeek(progress, animated: false) }
        case .ended, .cancelled, .failed:
            for cell in cells { cell.setTimestampPeek(0, animated: true) }
        default:
            break
        }
    }
    #endif
}

#if !targetEnvironment(macCatalyst)
private final class TimestampPeekGate: NSObject, UIGestureRecognizerDelegate {
    weak var host: ChatViewController?

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
        return host?.timestampPeekShouldBegin(pan) ?? false
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        otherGestureRecognizer === host?.transcriptPanGesture
    }
}
#endif

/// The chat's table. A drag that starts on a row's button (a tool, delivery or note line, a link chip) scrolls the
/// chat; by default a scroll view leaves a touch that began on a control with the control (owner, 2026-10-18).
final class ChatTableView: UITableView {
    override func touchesShouldCancel(in view: UIView) -> Bool { true }

    /// [tinted-bubbles] Every scroll step and row move lays the table out: tinted bubbles line their slice of the Chat
    /// Background's soft copy up with it again. [reply-backing] A glass bubble taller than the screen moves its glass to
    /// the part on screen.
    override func layoutSubviews() {
        super.layoutSubviews()
        TintedBubbles.realign()
        GlassBubbles.realign()
    }

    #if targetEnvironment(macCatalyst)
    /// [mac] Mac audit 2026-11-02 #11: a drag that starts on a message's text selects it instead of scrolling the chat
    /// (ChatTextSelection.swift); a trackpad or wheel still scrolls.
    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if textSelectionClaims(gestureRecognizer) { return false }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }
    #endif
}
