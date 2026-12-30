import AppKit
import Combine
import NookCore
import SwiftUI

extension Notification.Name {
    static let nookDataChanged = Notification.Name("NookDataChanged")
    static let nookTaggerStatus = Notification.Name("NookTaggerStatus")
    static let nookDemoAttach = Notification.Name("NookDemoAttach")
}

struct Toast: Identifiable, Equatable {
    let id = UUID()
    var message: String
    var canUndo: Bool
    var isError: Bool
}

struct PaletteCommand: Identifiable {
    let id = UUID()
    var title: String
    var section: String
    var systemImage: String
    var shortcut: String?
    var action: () -> Void
}

enum PaletteMode: Equatable {
    case everything
    case tags
}

/// The app's state and the actions the UI and keyboard can take. Everything here runs on the main actor;
/// network and model work happens in `SyncEngine` and `Tagger`.
@MainActor
final class AppStore: ObservableObject {
    // MARK: Data

    @Published private(set) var accounts: [Account] = []
    @Published private(set) var tags: [Tag] = []
    @Published private(set) var threads: [ThreadSummary] = []
    @Published private(set) var unreadCounts: [String: Int] = [:]
    @Published private(set) var splitCounts = SplitCounts()
    /// Unread conversations per split. Only used to decide where to show a quiet "something new" dot.
    @Published private(set) var unreadSplitCounts = SplitCounts()

    // MARK: What's showing

    @Published private(set) var scope: String?
    @Published private(set) var mailbox: Mailbox = .inbox
    @Published private(set) var split: InboxSplit = .everything
    @Published var searchText = ""
    @Published var selectedID: ThreadSummary.ID?
    @Published private(set) var openThread: ThreadSummary?
    @Published private(set) var openMessages: [MailMessage] = []
    @Published var remoteContentAllowed: Set<ThreadSummary.ID> = []

    // MARK: Status

    @Published private(set) var isSyncing = false
    /// Whether any mail is stored at all. Separates "your first sync is running" from "this view is empty".
    @Published private(set) var hasStoredMail = false
    /// Accounts that have to be signed in again: their sign-in is missing (a Keychain reset, say) or Google ended it.
    @Published private(set) var signedOutAccounts: [String] = []
    /// Older mail being loaded, per account, from 0 to 1. Shown in Settings → Accounts.
    @Published var historyProgress: [String: Double] = [:]
    private var historyLoads: Set<String> = []
    private var historyFailedAt: [String: Date] = [:]
    /// Accounts whose sign-in Google revoked or expired, found by a failed sync.
    @Published private(set) var expiredSignIns: Set<String> = []
    /// Whether each account lets Nook fetch profile photos.
    @Published private(set) var photoAccess: [String: PhotoAccess] = [:]
    private var photosRefreshed: Date?
    /// Profile photos on disk. Not used in demo mode.
    let avatars: AvatarStore?
    @Published private(set) var lastSynced: Date?
    @Published private(set) var syncErrors: [String: String] = [:]
    @Published private(set) var taggerStatus = TaggerStatus()
    @Published private(set) var isSigningIn = false
    @Published private(set) var onboardingStep: OnboardingStep = .connectAccount
    @Published private(set) var toast: Toast?

    // MARK: Overlays

    @Published var showPalette = false
    @Published var paletteMode: PaletteMode = .everything
    @Published var showHelp = false
    /// The conversation the reminder picker is choosing a time for.
    @Published var reminderTarget: ThreadSummary?
    /// Your schedule, for the calendar view and the agenda.
    let calendar = CalendarModel()
    /// The day view (g c) is showing in place of the mail list.
    @Published private(set) var showCalendar = false
    /// The day the calendar view shows.
    @Published private(set) var calendarDay = Calendar.current.startOfDay(for: Date())
    /// Day, week or month. Remembered between launches.
    @Published var calendarScope: CalendarScope = .day {
        didSet { defaults.set(calendarScope.rawValue, forKey: "ui.calendarScope") }
    }
    /// The quick agenda (t) is open over whatever's on screen.
    @Published var showAgenda = false
    @Published var draft: Draft?
    /// A newer version of the open draft, saved by Claude while it was open. The sheet takes it, or asks first
    /// when you've changed something.
    @Published var draftUpdate: Draft?
    /// A calendar invite an assistant prepared, open for you to check and send.
    @Published var eventInvite: EventInvite?
    /// A change or deletion an assistant asked for on an event with guests, waiting for you to confirm it.
    @Published var eventReview: EventReview?
    /// Accounts Google refused an event for (their sign-in predates the permission). Demo: ones set up that way.
    @Published var cannotAddEvents: Set<String> = []
    /// Bumped when a sign-in's permissions become known, so views that show them look again.
    @Published private(set) var grantsChecked = 0

    /// Whether this account's sign-in lets Nook add calendar events: false says to sign in again, nil isn't known yet.
    func canAddEvents(_ email: String) -> Bool? {
        _ = grantsChecked
        if cannotAddEvents.contains(email) { return false }
        if isDemo { return true }
        return secrets.tokens(for: email)?.allows(GoogleOAuth.calendarEventsScope)
    }

    /// Sign-ins saved before Nook kept their permissions get them now, with an ordinary token refresh, so Settings
    /// can say which accounts need to sign in again (for adding events) before anyone tries.
    private func learnGrantedScopes() {
        guard !isDemo else { return }
        let config = googleConfig
        for email in accounts.map(\.email) where !signedOutAccounts.contains(email) {
            guard let tokens = secrets.tokens(for: email), tokens.scopes == nil else { continue }
            let provider = OAuthTokenProvider(email: email, tokens: tokens, config: config, store: secrets)
            Task {
                _ = try? await provider.accessToken(forceRefresh: true)
                grantsChecked += 1
            }
        }
    }
    /// Recipient suggestions for the To and Cc fields. Rebuilt in the background each time a message is started.
    @Published private(set) var contactBook = ContactBook()
    private var contactsLoading = false
    @Published var showSidebar = false {
        didSet { defaults.set(showSidebar, forKey: "ui.showSidebar") }
    }
    /// The inbox shows only conversations with something unread. Remembered between launches.
    @Published private(set) var unreadOnly = false

    /// Where preferences live. Demo mode uses its own, emptied at launch, so it never changes the real app's settings.
    let defaults: UserDefaults
    static let demoDefaultsSuite = "com.devenbhooshan.nook.demo"
    /// Conversations read while the unread filter is on stay listed until you change views.
    private var keptVisible: Set<ThreadSummary.ID> = []
    /// How many conversations the list holds. Grows a page at a time as you scroll.
    private var listLimit = AppStore.pageSize
    static let pageSize = 100
    @Published private(set) var focusSearchRequest = 0

    @Published private(set) var isFullScreen = false
    private(set) weak var mainWindow: NSWindow?
    /// The open conversation's scroll view, so the keyboard can scroll it.
    weak var readerScrollView: NSScrollView?

    /// Remembers the main window and tracks full screen, where the traffic lights are hidden.
    func attach(to window: NSWindow) {
        guard mainWindow !== window else { return }
        mainWindow = window
        isFullScreen = window.styleMask.contains(.fullScreen)
        DemoData.applyWindowOptions(to: window)
        // Replace, don't add: the window is recreated each time it's reopened from the Dock.
        windowSubscriptions.removeAll()
        for name in [NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification] {
            NotificationCenter.default.publisher(for: name, object: window)
                .sink { [weak self, weak window] _ in self?.isFullScreen = window?.styleMask.contains(.fullScreen) ?? false }
                .store(in: &windowSubscriptions)
        }
    }

    let repo: MailRepository
    let secrets: SecretStore
    private let sync: SyncEngine
    private let tagger: Tagger
    let isDemo: Bool
    private var sendingDrafts: Set<UUID> = []
    /// Fetches, previews and saves attachments.
    lazy var attachmentFiles = AttachmentFiles { [sync, repo] ref in
        if let stored = repo.storedAttachment(account: ref.account, messageId: ref.messageId, partId: ref.attachment.partId) {
            return stored
        }
        return try await sync.service(for: ref.account).data(for: ref.attachment, messageId: ref.messageId)
    }
    /// The file Quick Look is showing, and the files it can page through.
    @Published var quickLookURL: URL?
    @Published private(set) var quickLookItems: [URL] = []
    /// The previous mail store couldn't be unlocked and was set aside; mail downloads again.
    var startedWithFreshStore = false
    private var demoOnboardingCompleted: Bool? = true
    private var demoTaggingReviewed = true
    /// Undo for the toast currently on screen; it goes away with the toast.
    private var undoAction: (id: UUID, action: () -> Void)?
    /// The last Gmail change sent per account, so changes reach Gmail in the order they were made.
    private var remoteQueue: [String: Task<Void, Never>] = [:]
    private var windowSubscriptions = Set<AnyCancellable>()
    private var started = false
    private var reloadPending = false
    private var subscriptions = Set<AnyCancellable>()
    private var syncLoop: Task<Void, Never>?
    /// Sleeps until the next reminder is due.
    private var reminderTimer: Task<Void, Never>?
    private lazy var keyRouter = KeyRouter(store: self)

    static let syncInterval: Duration = .seconds(30)

    /// - Parameters:
    ///   - makeService: How to reach Gmail for an account. Defaults to the real API with Keychain tokens.
    ///   - isDemo: Demo stores keep onboarding state in memory, so they never touch the real app's settings.
    init(repo: MailRepository, secrets: SecretStore, makeService: SyncEngine.ServiceFactory? = nil, isDemo: Bool = false) {
        self.repo = repo
        self.secrets = secrets
        self.isDemo = isDemo
        avatars = isDemo ? nil : (try? AvatarStore.defaultDirectory()).map(AvatarStore.init(directory:))
        if isDemo, let demo = UserDefaults(suiteName: Self.demoDefaultsSuite) {
            demo.removePersistentDomain(forName: Self.demoDefaultsSuite)
            defaults = demo
        } else {
            defaults = .standard
        }
        let defaults = defaults
        showSidebar = defaults.bool(forKey: "ui.showSidebar")
        unreadOnly = defaults.bool(forKey: "ui.unreadOnly")
        calendarScope = defaults.string(forKey: "ui.calendarScope").flatMap(CalendarScope.init(rawValue:)) ?? .day

        let notify: @Sendable () -> Void = {
            Task { @MainActor in NotificationCenter.default.post(name: .nookDataChanged, object: nil) }
        }
        self.sync = SyncEngine(repo: repo, makeService: makeService ?? { email in
            guard let tokens = secrets.tokens(for: email) else { throw GmailError.notSignedIn(email) }
            let provider = OAuthTokenProvider(email: email, tokens: tokens, config: GoogleClientConfig.load(from: secrets), store: secrets)
            return GmailClient(tokens: provider)
        }, onChange: notify, attachmentBudget: { AttachmentStorage.limit(in: defaults) })

        self.tagger = Tagger(
            repo: repo,
            modelProvider: { [suite = isDemo ? Self.demoDefaultsSuite : nil] in
                await TaggingSettings.load(suite.flatMap(UserDefaults.init(suiteName:)) ?? .standard).resolveModel()
            },
            onUpdate: { status in
                Task { @MainActor in
                    NotificationCenter.default.post(name: .nookTaggerStatus, object: nil, userInfo: ["status": status])
                }
            }
        )
        // Decide between onboarding and the inbox before the first frame, so neither flashes.
        loadAccounts(checkSignIns: true)
    }

    static func live() -> AppStore {
        let store = makeLive()
        // The app delegate starts it, so sync runs even if the app launches without its window.
        current = store
        return store
    }

    private static func makeLive() -> AppStore {
        if CommandLine.arguments.contains("--demo") { return DemoData.store() }
        LegacySettings.migrateIfNeeded()
        do {
            // Encrypted at rest with a key from the Keychain. The first launch after updating converts the old,
            // unencrypted store in place. The UI gets its own read-only connection, so it never waits on a sync.
            let secrets = KeychainStore()
            let opened = try MailStore.open(path: try Database.defaultURL().path, secrets: secrets)
            let store = AppStore(repo: opened.repository, secrets: secrets)
            store.startedWithFreshStore = opened.startedFresh
            return store
        } catch {
            fatalError("Nook couldn't open its mail store: \(error.localizedDescription)")
        }
    }

    // MARK: Lifecycle

    func start() {
        guard !started else { return }
        started = true
        Self.current = self
        startDiagnostics()
        moveAttachmentsOutOfStore()
        AttachmentFiles.clearTemporaryFiles()
        loadAccounts()
        learnGrantedScopes()
        upgradeTagsIfNeeded()
        tags = repo.tags()
        reload()
        restoreSnoozedConversations()
        // Reminders that came due while Nook wasn't running go off now.
        wakeDueReminders()
        calendar.makeSources = { [weak self] in self?.calendarSources() ?? [:] }
        // Fetched now, so the agenda opens with your day already in it.
        calendar.refresh()

        $searchText
            .removeDuplicates()
            .debounce(for: .milliseconds(120), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                self?.listLimit = AppStore.pageSize
                self?.reload(resetSelection: true)
            }
            .store(in: &subscriptions)

        NotificationCenter.default.publisher(for: .nookDataChanged)
            .sink { [weak self] _ in self?.scheduleReload() }
            .store(in: &subscriptions)

        NotificationCenter.default.publisher(for: .nookTaggerStatus)
            .compactMap { $0.userInfo?["status"] as? TaggerStatus }
            .sink { [weak self] status in
                self?.taggerStatus = status
                self?.scheduleReload()
            }
            .store(in: &subscriptions)

        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                self?.syncNow()
                // Badge permission may have changed in System Settings.
                ReminderNotifier.shared.refreshBadgeSetting()
            }
            .store(in: &subscriptions)

        keyRouter.install()
        if let avatars { AvatarImages.shared.loaded(avatars, updated: []) }
        DemoData.applyLaunchOptions(to: self)
        if startedWithFreshStore {
            showToast("Nook couldn't unlock its saved mail, so it's downloading it again.", isError: true)
        }
        syncLoop = Task { [weak self] in
            while !Task.isCancelled {
                self?.syncNow()
                try? await Task.sleep(for: Self.syncInterval)
            }
        }
    }

    // MARK: Loading

    /// - Parameter checkSignIns: Re-read sign-in state from the Keychain. That's slow-ish, so it happens only at launch
    ///   and when it can have changed (accounts added or removed, a sync reporting a missing sign-in), not every sync.
    private func loadAccounts(checkSignIns: Bool = false) {
        accounts = repo.accounts()
        if checkSignIns {
            hasGoogleClient = isDemo || googleConfig.isComplete
            // Demo accounts never have stored sign-ins; don't call them signed out.
            let missing = isDemo ? [] : accounts.map(\.email).filter { secrets.tokens(for: $0) == nil }
            signedOutAccounts = accounts.map(\.email).filter { missing.contains($0) || expiredSignIns.contains($0) }
        } else {
            signedOutAccounts.removeAll { email in !accounts.contains { $0.email == email } }
        }
        if let scope, !accounts.contains(where: { $0.email == scope }) { self.scope = nil }
        refreshOnboarding()
    }

    // MARK: Onboarding

    private var onboardingCompleted: Bool? {
        get { isDemo ? demoOnboardingCompleted : UserDefaults.standard.object(forKey: OnboardingStep.completedKey) as? Bool }
        set {
            if isDemo { demoOnboardingCompleted = newValue } else { UserDefaults.standard.set(newValue, forKey: OnboardingStep.completedKey) }
        }
    }

    private var taggingReviewed: Bool {
        get { isDemo ? demoTaggingReviewed : UserDefaults.standard.bool(forKey: OnboardingStep.taggingReviewedKey) }
        set {
            if isDemo { demoTaggingReviewed = newValue } else { UserDefaults.standard.set(newValue, forKey: OnboardingStep.taggingReviewedKey) }
        }
    }

    private func refreshOnboarding() {
        // Starting from no accounts means running the whole flow, including tagging and the optional assistant step.
        if accounts.isEmpty {
            if onboardingCompleted != false { onboardingCompleted = false }
            if taggingReviewed { taggingReviewed = false }
        }
        let step = demoOnboardingStep
            ?? OnboardingStep.current(hasAccounts: !accounts.isEmpty, completed: onboardingCompleted, taggingReviewed: taggingReviewed)
        if step != onboardingStep {
            withAnimation(.snappy(duration: 0.25)) { onboardingStep = step }
        }
    }

    /// Leaves the tagging step, starting the tagger with whatever was chosen.
    func finishTaggingSetup() {
        taggingReviewed = true
        refreshOnboarding()
        runTagger()
    }

    func finishOnboarding() {
        onboardingCompleted = true
        refreshOnboarding()
    }

    /// For demo screenshots of onboarding after mail is connected.
    /// Demo only: shows an onboarding step even though the demo has accounts, for screenshots.
    func showDemoOnboarding(_ step: OnboardingStep) {
        guard isDemo else { return }
        demoOnboardingStep = step
        onboardingStep = step
    }

    /// Demo only: an onboarding step to keep showing, whatever the accounts say.
    private var demoOnboardingStep: OnboardingStep?

    func restartOnboarding(at step: OnboardingStep) {
        onboardingCompleted = false
        taggingReviewed = step == .connectAssistant
        refreshOnboarding()
    }

    /// Coalesces bursts of change notifications (a sync stores many batches) into one reload.
    private func scheduleReload() {
        guard !reloadPending else { return }
        reloadPending = true
        // While older mail pours in, every batch would redraw the list. Refresh every 2 s instead.
        let delay = historyLoads.isEmpty ? 0.15 : 2.0
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.reloadPending = false
            self?.reload(inBackground: true)
        }
    }

    var currentQuery: ThreadQuery {
        let search = SearchQuery.parse(searchText)
        // Splits divide the inbox; other mailboxes and search results show everything.
        let inInbox = mailbox == .inbox && search == nil
        return ThreadQuery(
            account: scope, mailbox: mailbox, split: inInbox ? self.split : .everything, search: search,
            unreadOnly: inInbox && unreadOnly, keepVisible: keptVisible, limit: listLimit
        )
    }

    /// Loads the next page when a row near the end of the list appears.
    func loadMoreIfNeeded(after thread: ThreadSummary) {
        guard threads.count >= listLimit,
              let index = threads.firstIndex(where: { $0.id == thread.id }),
              index >= threads.count - 20 else { return }
        listLimit += Self.pageSize
        reload(inBackground: true)
    }

    private var searchGeneration = 0

    /// Re-reads the list. Your own actions (Esc, mark done, switching tabs) read it right away, so what you did shows
    /// at once. Searches, and refreshes because mail arrived (`inBackground`), read it off the main thread: with
    /// gigabytes of mail a read now and then has to go to disk, and doing that on the main thread froze Nook.
    func reload(resetSelection: Bool = false, inBackground: Bool = false) {
        let query = currentQuery
        searchGeneration += 1
        // The demo's searches stay immediate for screenshots; its background refreshes take the real path.
        guard (query.search != nil && !isDemo) || inBackground else {
            let step = Diagnostics.step("list query")
            let updated = repo.threads(query)
            step?.end()
            apply(updated, resetSelection: resetSelection)
            return
        }
        // Searching years of mail can take a moment. Do it off the main thread so typing stays smooth,
        // and drop results a newer keystroke has already replaced.
        let generation = searchGeneration, repo = repo
        // The search or refresh this one replaces would only hold it up.
        repo.cancelSearch()
        Task.detached(priority: .userInitiated) { [weak self] in
            let step = Diagnostics.step(query.search != nil ? "search query" : "list query · background")
            let updated = repo.threadsForDisplay(query)
            step?.end()
            await MainActor.run {
                guard let self, self.searchGeneration == generation else { return }
                self.apply(updated, resetSelection: resetSelection)
            }
        }
    }

    private func apply(_ updated: [ThreadSummary], resetSelection: Bool) {
        let step = Diagnostics.step("apply list (\(updated.count) rows)")
        defer { step?.end() }
        let previous = threads
        let previousIndex = selectedID.flatMap { id in previous.firstIndex { $0.id == id } }
        if updated != threads { threads = updated }

        if resetSelection || selectedID == nil {
            selectedID = threads.first?.id
        } else if let id = selectedID, !threads.contains(where: { $0.id == id }) {
            // The selected thread left the list (archived elsewhere, say). Select its neighbor.
            selectedID = threads.isEmpty ? nil : threads[min(previousIndex ?? 0, threads.count - 1)].id
        }

        hasStoredMail = !threads.isEmpty || repo.hasMessages()
        // Typing a search doesn't change any counts, and recounting would compete with the search for the store.
        if !isSearching { refreshCounts() }
        if let open = openThread {
            let messagesStep = Diagnostics.step("re-read open conversation")
            let messages = repo.threadMessages(account: open.account, threadId: open.threadId)
            messagesStep?.end()
            if messages.isEmpty {
                closeThread()
            } else if messages != openMessages {
                openMessages = messages
            }
        }
    }

    private var countsTask: Task<Void, Never>?

    /// Counts scan every conversation, which takes a while with years of mail. Work them out off the main
    /// thread so the list never waits for them; a newer refresh replaces one still running.
    /// One count at a time, then one more if anything changed meanwhile. Restarting on every refresh meant that
    /// while mail poured in, counts started over every couple of seconds and never finished, keeping the disk busy.
    private func refreshCounts() {
        if countsRunning {
            countsAgain = true
            return
        }
        countsRunning = true
        let repo = repo, scope = scope
        countsTask = Task.detached(priority: .utility) { [weak self] in
            let step = Diagnostics.step("counts")
            let unread = repo.unreadInboxCounts()
            let split = repo.splitCounts(account: scope)
            let unreadSplit = repo.splitCounts(account: scope, unreadOnly: true)
            step?.end()
            await MainActor.run {
                guard let self else { return }
                self.countsRunning = false
                if self.scope == scope {
                    if self.unreadCounts != unread { self.unreadCounts = unread }
                    if self.splitCounts != split { self.splitCounts = split }
                    if self.unreadSplitCounts != unreadSplit { self.unreadSplitCounts = unreadSplit }
                    self.updateDockBadge()
                }
                if self.countsAgain || self.scope != scope {
                    self.countsAgain = false
                    self.refreshCounts()
                }
            }
        }
    }
    private var countsRunning = false
    private var countsAgain = false

    // MARK: Navigation

    var selectedThread: ThreadSummary? {
        selectedID.flatMap { id in threads.first { $0.id == id } }
    }

    /// The thread actions apply to: the open one, otherwise the selected one. None in Drafts: a reply draft's row
    /// stands for the draft, and archiving or trashing would act on the conversation it belongs to.
    var currentThread: ThreadSummary? { effectiveMailbox == .drafts ? nil : openThread ?? selectedThread }

    var isSearching: Bool { SearchQuery.parse(searchText) != nil }

    var effectiveMailbox: Mailbox { currentQuery.effectiveMailbox }

    func setScope(_ email: String?) {
        guard scope != email || openThread != nil else { return }
        scope = email
        keptVisible = []
        listLimit = Self.pageSize
        closeThread()
        reload(resetSelection: true)
    }

    func setMailbox(_ mailbox: Mailbox) {
        showCalendar = false
        self.mailbox = mailbox
        split = .everything
        keptVisible = []
        listLimit = Self.pageSize
        searchText = ""
        closeThread()
        reload(resetSelection: true)
    }

    /// The split inbox tabs to show right now.
    var visibleSplits: [InboxSplit] {
        guard mailbox == .inbox, !isSearching else { return [] }
        return InboxSplit.visible(tags: tags, counts: splitCounts, selected: split)
    }

    /// Shows one split of the inbox.
    func setSplit(_ split: InboxSplit) {
        mailbox = .inbox
        searchText = ""
        self.split = split
        keptVisible = []
        listLimit = Self.pageSize
        closeThread()
        reload(resetSelection: true)
    }

    /// ⇧U: show only unread conversations in the inbox, or everything again.
    func toggleUnreadOnly() {
        unreadOnly.toggle()
        defaults.set(unreadOnly, forKey: "ui.unreadOnly")
        keptVisible = []
        listLimit = Self.pageSize
        if mailbox != .inbox || isSearching { setMailbox(.inbox) } else { reload(resetSelection: true) }
    }

    /// Tab and Shift-Tab: move between splits, wrapping around.
    func cycleSplit(by offset: Int) {
        let splits = visibleSplits
        guard splits.count > 1 else { return }
        let index = splits.firstIndex(of: split) ?? 0
        setSplit(splits[(index + offset + splits.count) % splits.count])
    }

    func move(by offset: Int) {
        guard !threads.isEmpty else { return }
        let current = (openThread ?? selectedThread).flatMap { thread in threads.firstIndex { $0.id == thread.id } }
        if openThread != nil, offset > 0 {
            // In the reader, Next goes to the next conversation still to read. Under "Unread only" that skips what
            // you've already read here; when nothing is left, the reader closes onto the empty list.
            let start = (current ?? -1) + 1
            let rest = start < threads.count ? threads[start...] : []
            let skipRead = unreadOnly && currentQuery.unreadOnly
            if let next = rest.first(where: { !skipRead || $0.isUnread }) { return open(next) }
            closeThread()
            showToast(skipRead ? "No more unread mail" : "No more conversations", undo: nil)
            return
        }
        let target = max(0, min(threads.count - 1, (current ?? -1) + offset))
        if openThread != nil {
            open(threads[target])
        } else {
            selectedID = threads[target].id
        }
    }

    func open(_ thread: ThreadSummary? = nil) {
        guard let thread = thread ?? selectedThread else { return }
        let step = Diagnostics.step("open conversation")
        defer { step?.end() }
        selectedID = thread.id
        if effectiveMailbox == .drafts { return openGmailDraft(thread) }
        if unreadOnly { keptVisible.insert(thread.id) }
        ReminderAlerts.shared.dismiss(account: thread.account, threadId: thread.threadId)
        openThread = thread
        let messagesStep = Diagnostics.step("read conversation messages")
        openMessages = repo.threadMessages(account: thread.account, threadId: thread.threadId)
        messagesStep?.end()
        if thread.isUnread { markRead(thread) }
        fillInAttachments(thread)
    }

    /// Mail stored before Nook kept attachments is fetched again when it's opened, so its files show up. So is mail
    /// from a verified company stored before Nook kept DMARC results, so its verified check can show.
    private func fillInAttachments(_ thread: ThreadSummary) {
        let avatars = AvatarImages.shared
        let unchecked = repo.messagesMissingDMARC(account: thread.account, threadId: thread.threadId)
            .filter { avatars.hasVerifiedMark($0.fromEmail) }.map(\.id)
        let missing = Array(Set(repo.messagesMissingAttachments(account: thread.account, threadId: thread.threadId) + unchecked))
        guard !missing.isEmpty, !isDemo else { return }
        let sync = sync
        Task {
            try? await sync.fillInAttachments(account: thread.account, ids: missing)
            guard openThread?.id == thread.id else { return }
            openMessages = repo.threadMessages(account: thread.account, threadId: thread.threadId)
        }
    }

    func closeThread() {
        let step = Diagnostics.step("close conversation")
        defer { step?.end() }
        openThread = nil
        openMessages = []
        // Under "Unread only", what you read while in the reader leaves the list once you're back in it.
        if !keptVisible.isEmpty {
            keptVisible = []
            reload(inBackground: true)
        }
    }

    /// Esc: close the thread, then clear the search, then go back to the whole inbox.
    func back() {
        if openThread != nil {
            closeThread()
        } else if !searchText.isEmpty {
            searchText = ""
        } else if split != .everything {
            setSplit(.everything)
        }
    }

    func focusSearch() {
        showCalendar = false
        closeThread()
        focusSearchRequest += 1
    }

    func openPalette(_ mode: PaletteMode = .everything) {
        paletteMode = mode
        showPalette = true
    }

    // MARK: Sync

    func syncNow() {
        guard !isSyncing, !accounts.isEmpty else { return }
        isSyncing = true
        let emails = accounts.map(\.email)
        let sync = sync
        let tagger = tagger
        // Tag alongside the sync rather than after it: the tagger keeps draining while new batches land,
        // so a long first sync doesn't leave the inbox untagged until every account finishes.
        Task.detached { await tagger.run() }
        Task {
            let errors = await withTaskGroup(of: (String, Error?).self) { group in
                for email in emails {
                    group.addTask {
                        do {
                            try await sync.sync(email)
                            return (email, nil)
                        } catch {
                            return (email, error)
                        }
                    }
                }
                var errors: [String: Error] = [:]
                for await (email, error) in group { errors[email] = error }
                return errors
            }
            syncErrors = errors.mapValues(\.localizedDescription)
            expiredSignIns = Set(errors.filter { GoogleOAuth.requiresSignIn($0.value) }.keys)
            isSyncing = false
            lastSynced = Date()
            loadAccounts(checkSignIns: !syncErrors.isEmpty || !signedOutAccounts.isEmpty)
            reload(inBackground: true)
            // Google may have calendar changes too (an event added in Google Calendar, say): fetch them now rather
            // than when the five minutes the calendar keeps its events run out.
            calendar.refresh(around: calendarDay, maxAge: CalendarFreshness.afterSync, quietly: true)
            // New mail may answer a follow-up.
            wakeDueReminders()
            refreshPhotosIfDue()
            loadMailHistoryIfNeeded()
            Task.detached { await tagger.run() }
        }
    }

    /// Loads mail older than the first sync's 60 days, as far back as Settings → Accounts asks, in the background.
    /// Runs after each sync until an account has it all; mail already here is skipped, so stopping part way is fine.
    func loadMailHistoryIfNeeded() {
        let wanted = defaults.integer(forKey: MailHistory.yearsKey)
        guard let query = MailHistory.query(years: wanted) else { return }
        for account in accounts where account.lastSync != nil && !historyLoads.contains(account.email) {
            let email = account.email
            let loadedKey = MailHistory.loadedKey(email)
            if MailHistory.covers(defaults.object(forKey: loadedKey) as? Int ?? 0, wanted) { continue }
            // After a failure, wait a while instead of listing the whole mailbox again on every sync.
            if let failed = historyFailedAt[email], Date().timeIntervalSince(failed) < 300 { continue }
            historyLoads.insert(email)
            historyProgress[email] = -1  // Still listing the mailbox; how much there is isn't known yet.
            let sync = sync
            Task {
                do {
                    try await sync.loadOlderMail(account: email, query: query) { done, total in
                        Task { @MainActor [weak self] in self?.historyProgress[email] = total == 0 ? 1 : Double(done) / Double(total) }
                    }
                    defaults.set(wanted, forKey: loadedKey)
                    historyFailedAt[email] = nil
                } catch {
                    historyFailedAt[email] = Date()
                }
                historyLoads.remove(email)
                historyProgress[email] = nil
                reload(inBackground: true)
                // The choice may have grown while this ran.
                if accounts.contains(where: { $0.email == email }) { loadMailHistoryIfNeeded() }
            }
        }
    }

    /// After a tagging prompt change, fixes the worst old verdicts now and re-tags the last month in the background.
    private func upgradeTagsIfNeeded() {
        let key = "tagging.promptVersion"
        guard UserDefaults.standard.integer(forKey: key) < TagPrompt.version else { return }
        if (try? repo.upgradeTags(since: Date().addingTimeInterval(-30 * 86400))) != nil {
            UserDefaults.standard.set(TagPrompt.version, forKey: key)
        }
    }

    func retagAll() {
        try? repo.resetAutoTags()
        reload()
        let tagger = tagger
        Task.detached { await tagger.run() }
    }

    func runTagger() {
        let tagger = tagger
        Task.detached { await tagger.run() }
    }

    // MARK: Accounts

    var googleConfig: GoogleClientConfig { GoogleClientConfig.load(from: secrets) }

    /// Whether the Google OAuth client is filled in. Cached so views don't read the Keychain on every render.
    @Published private(set) var hasGoogleClient = false

    func saveGoogleConfig(clientId: String, clientSecret: String) {
        do {
            let config = GoogleClientConfig(clientId: clientId, clientSecret: clientSecret)
            try config.save(to: secrets)
            calendarSourceCache = nil
            if hasGoogleClient != config.isComplete { hasGoogleClient = config.isComplete }
        } catch {
            showToast(error.localizedDescription, isError: true)
        }
    }

    /// Opens Google sign-in. With an address, Google preselects that account, for signing it in again.
    func addAccount(hint: String? = nil) {
        guard !isSigningIn else { return }
        isSigningIn = true
        let config = googleConfig
        Task {
            defer { isSigningIn = false }
            do {
                let result = try await GoogleOAuth.signIn(config: config, loginHint: hint, openURL: { url in
                    DispatchQueue.main.async { NSWorkspace.shared.open(url) }
                })
                try secrets.setTokens(result.tokens, for: result.email)
                cannotAddEvents.remove(result.email)
                grantsChecked += 1
                try repo.addAccount(email: result.email, name: result.name)
                await sync.forget(result.email)
                expiredSignIns.remove(result.email)
                photosRefreshed = nil
                // The new sign-in may have granted the calendar: fetch it again now, with the new tokens.
                calendarSourceCache = nil
                calendar.refresh(around: calendarDay, force: true)
                NSApp.activate()
                loadAccounts(checkSignIns: true)
                syncErrors[result.email] = nil
                showToast("Added \(result.email)")
                // Start this account now rather than waiting for a sync round that may already be running.
                let sync = sync
                let tagger = tagger
                Task {
                    do { try await sync.sync(result.email) } catch { syncErrors[result.email] = error.localizedDescription }
                    loadAccounts()
                    reload(inBackground: true)
                    refreshPhotosIfDue()
                    Task.detached { await tagger.run() }
                }
            } catch is CancellationError {
            } catch {
                showToast(error.localizedDescription, isError: true)
            }
        }
    }

    // MARK: Profile photos

    /// Demo only: one account signed out and another missing photo permission, for checking the notices.
    func showDemoAccountProblems() {
        guard isDemo, accounts.count > 1 else { return }
        expiredSignIns = [accounts[1].email]
        photoAccess = [accounts[0].email: .needsPermission]
        loadAccounts(checkSignIns: true)
    }

    /// Refreshes profile photos at most once a day: Google's photo links for every account, then any photo that's new.
    private func refreshPhotosIfDue() {
        guard let avatars, photosRefreshed.map({ Date().timeIntervalSince($0) > 86_400 }) ?? true else { return }
        let signedIn = accounts.map(\.email).filter { !signedOutAccounts.contains($0) }
        guard !signedIn.isEmpty else { return }
        photosRefreshed = Date()
        let secrets = secrets
        let config = googleConfig
        var directories: [String: PhotoDirectory] = [:]
        for email in signedIn {
            guard let tokens = secrets.tokens(for: email) else { continue }
            directories[email] = GooglePeople(tokens: OAuthTokenProvider(email: email, tokens: tokens, config: config, store: secrets))
        }
        let brandLogos = defaults.bool(forKey: BrandLogos.enabledKey)
        let repo = repo
        Task {
            let result = await PhotoSync.run(directories: directories)
            photoAccess = result.access
            let updated = await avatars.download(result.photos)
            AvatarImages.shared.loaded(avatars, updated: updated)
            if brandLogos {
                // Two scans of the store: off the main thread.
                let domains = await Task.detached(priority: .utility) { repo.senderDomains() }.value
                // Logos show batch by batch: a full pass over a few hundred domains takes a while.
                await BrandLogos.refresh(domains: domains, store: avatars) { saved in
                    await MainActor.run { AvatarImages.shared.loaded(avatars, updated: Set(saved.map(BrandLogos.key(for:)))) }
                }
            }
        }
    }

    /// Turns brand logos on or off. Turning them on fetches them now rather than at the next daily refresh.
    func setBrandLogos(_ enabled: Bool) {
        AvatarImages.shared.brandLogosChanged()
        if enabled {
            photosRefreshed = nil
            refreshPhotosIfDue()
        }
    }

    func removeAccount(_ email: String) {
        // Stop the account's sync before deleting its mail, so a batch in flight can't write it back.
        let sync = sync
        Task {
            await sync.forget(email)
            do {
                try repo.removeAccount(email)
                secrets.removeTokens(for: email)
            } catch {
                showToast(error.localizedDescription, isError: true)
            }
            if scope == email { scope = nil }
            closeThread()
            loadAccounts()
            reload(resetSelection: true)
        }
    }

    /// Whether an account has lost its stored sign-in (for example, after Keychain was reset) and needs a fresh one.
    func needsSignIn(_ email: String) -> Bool {
        signedOutAccounts.contains(email)
    }

    /// Set by the root view from SwiftUI's `openSettings` action. The old AppKit selector
    /// (`showSettingsWindow:`) no longer opens SwiftUI Settings windows on current macOS.
    var openSettingsHandler: (() -> Void)?
    /// Set by the root view from SwiftUI's `openWindow` action, so the Dock icon can reopen a closed window.
    var openMainWindowHandler: (() -> Void)?

    // MARK: Attachment storage

    private static let compactPendingKey = "storage.compactPending"
    private var inactiveSince: Date?
    private var compactTimer: Timer?

    /// Attachments used to live inside the store, which made it gigabytes big and every read slower. Moves them to
    /// encrypted files beside it, a few at a time in the background, then compacts the store once you're away.
    private func moveAttachmentsOutOfStore() {
        guard repo.vault != nil, !isDemo else { return }
        let repo = repo, defaults = defaults
        Task.detached(priority: .background) { [weak self] in
            var movedAny = false
            while repo.attachmentsLeftInStore {
                let step = Diagnostics.step("move attachments to files")
                let moved = (try? repo.moveAttachmentsToVault(limit: 20)) ?? 0
                step?.end()
                guard moved > 0 else { break }
                movedAny = true
                try? await Task.sleep(for: .milliseconds(20))
            }
            if movedAny { defaults.set(true, forKey: Self.compactPendingKey) }

            // Then the bodies, compressed, and the search index without its second copy of every email's text.
            // Small batches at the lowest priority with a pause between them, so the store's write lock is free
            // nearly all the time for whatever you do; each resumes where it stopped after a restart.
            var cursor = defaults.integer(forKey: Self.bodiesCursorKey)
            while true {
                let step = Diagnostics.step("compress 200 bodies")
                guard let next = try? repo.compressBodies(after: cursor, limit: 200) else { step?.end(); break }
                step?.end()
                cursor = next
                defaults.set(cursor, forKey: Self.bodiesCursorKey)
                try? await Task.sleep(for: .milliseconds(100))
            }
            cursor = defaults.integer(forKey: Self.searchCursorKey)
            while !repo.searchIndexIsLean {
                defer { if repo.searchIndexIsLean { defaults.set(true, forKey: Self.compactPendingKey) } }
                let step = Diagnostics.step("slim 100 search entries")
                let next = try? repo.slimSearchIndex(after: cursor, limit: 100)
                step?.end()
                guard let next else { break }
                cursor = next
                defaults.set(cursor, forKey: Self.searchCursorKey)
                try? await Task.sleep(for: .milliseconds(100))
            }
            await MainActor.run { self?.compactWhenAway() }
        }
    }

    private static let bodiesCursorKey = "storage.bodiesCompressedThrough"
    private static let searchCursorKey = "storage.searchSlimmedThrough"

    /// Compacting takes the store's write lock for several seconds, so it waits until Nook has been in the
    /// background for a minute with nothing syncing: then nobody's marking mail done while it runs.
    private func compactWhenAway() {
        guard defaults.bool(forKey: Self.compactPendingKey), compactTimer == nil else { return }
        NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.inactiveSince = Date() }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.inactiveSince = nil }
        }
        if !NSApp.isActive { inactiveSince = Date() }
        compactTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.compactIfAway() }
        }
    }

    private func compactIfAway() {
        guard let since = inactiveSince, Date().timeIntervalSince(since) >= 60, !isSyncing, historyLoads.isEmpty else { return }
        compactTimer?.invalidate()
        compactTimer = nil
        let repo = repo, defaults = defaults
        Task.detached(priority: .utility) {
            // Stores that free space as they go (auto-vacuum) have little to give back, and compacting rewrites the
            // whole file under the write lock: only worth it when at least a tenth of the file is free.
            let space = repo.storageBreakdown()
            let total = space.first { $0.name == "store file" }?.bytes ?? 0
            let free = space.first { $0.name.hasPrefix("free space") }?.bytes ?? 0
            if repo.hasRetiredSearchIndex || (total > 0 && free * 10 >= total) {
                let step = Diagnostics.step("compact the mail store")
                try? repo.compact()
                step?.end()
            }
            defaults.set(false, forKey: Self.compactPendingKey)
        }
    }

    // MARK: Diagnostics (dev builds)

    private func startDiagnostics() {
        guard Diagnostics.isEnabled else { return }
        Diagnostics.shared.context = { [weak self] in
            guard let self else { return "" }
            let screen = self.showPalette ? "palette" : self.showCalendar ? "calendar" : self.openThread != nil ? "reader" : self.isSearching ? "search" : "list"
            return "\(screen) · \(self.mailbox.title) · \(self.threads.count) rows"
        }
        Diagnostics.shared.start()
    }

    /// Mail → Copy Diagnostics: the timing report, for pasting into a bug report or a chat.
    func copyDiagnostics() {
        showToast("Measuring…")
        let repo = repo
        // Counting messages and measuring a store of several gigabytes reads all of it: not on the main thread.
        Task.detached(priority: .userInitiated) { [weak self] in
            let messages = (try? repo.db.query("SELECT COUNT(*) AS n FROM messages").first?.int("n")) ?? 0
            let storage = repo.storageBreakdown()
                .map { "  \($0.name): \(ByteCountFormatter.string(fromByteCount: Int64($0.bytes), countStyle: .file))" }
                .joined(separator: "\n")
            let vaultBytes = repo.vault.map { Self.folderSize($0.root) } ?? 0
            await MainActor.run {
                guard let self else { return }
                let summary = "\(self.accounts.count) accounts · \(messages) messages stored · \(self.threads.count) rows in the list · history loading: \(self.historyLoads.isEmpty ? "no" : self.historyLoads.sorted().joined(separator: ", ")) · tagging pending: \(self.taggerStatus.pending)"
                    + "\n\nSTORE SPACE\n" + storage
                    + "\n  attachment files beside the store: \(ByteCountFormatter.string(fromByteCount: Int64(vaultBytes), countStyle: .file))"
                let report = Diagnostics.shared.report(summary: summary)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(report, forType: .string)
                // Also on disk, since a long paste can get cut short on its way into a chat.
                if let url = try? Database.defaultURL().deletingLastPathComponent().appendingPathComponent("diagnostics.txt") {
                    try? report.write(to: url, atomically: true, encoding: .utf8)
                }
                self.showToast("Diagnostics copied")
            }
        }
    }

    nonisolated private static func folderSize(_ url: URL) -> Int {
        let files = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey])?.allObjects as? [URL] ?? []
        return files.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }

    /// The running app's store, for AppKit callbacks that can't reach SwiftUI state.
    static weak var current: AppStore?
    /// Opens Settings, optionally on a specific tab.
    func openSettings(tab: SettingsTab? = nil) {
        if let tab { defaults.set(tab.rawValue, forKey: SettingsTab.storageKey) }
        openSettingsHandler?()
        NSApp.activate()
    }

    func showMainWindow() {
        openMainWindowHandler?()
        NSApp.activate()
    }

    // MARK: Dock badge

    static let dockBadgeKey = "ui.dockBadge"

    /// Unread inbox conversations across all accounts, on the Dock icon. Optional, in Settings → General.
    func updateDockBadge() {
        let showBadge = defaults.object(forKey: Self.dockBadgeKey) as? Bool ?? true
        let unread = unreadCounts.values.reduce(0, +)
        let label = showBadge && unread > 0 ? (unread > 999 ? "999+" : "\(unread)") : nil
        if NSApp.dockTile.badgeLabel != label { NSApp.dockTile.badgeLabel = label }
    }

    /// Sets the badge again from scratch, for after notification permission changes what macOS shows.
    func refreshDockBadge() {
        NSApp.dockTile.badgeLabel = nil
        updateDockBadge()
    }

    func account(for email: String) -> Account? {
        accounts.first { $0.email == email }
    }

    // MARK: Tags

    /// Saves the tag list. `renames` (old name → new name) keeps a renamed tag's assignments. Rebuilding the
    /// conversation index can take a moment on a big mailbox, so it happens off the main thread.
    func saveTags(_ updated: [Tag], renames: [String: String] = [:]) {
        let repo = repo
        Task {
            do {
                try await Task.detached { try repo.saveTags(updated, renames: renames) }.value
            } catch {
                showToast(error.localizedDescription, isError: true)
            }
            tags = repo.tags()
            // If the open tab's tag was renamed or removed, follow the rename or fall back to Everything.
            if case .tag(let name) = split, !tags.contains(where: { $0.name == name }) {
                if let renamed = renames[name] { setSplit(.tag(renamed)) } else { setSplit(.everything) }
            }
            reload()
        }
    }

    func toggleTag(_ tag: String) {
        guard let thread = currentThread else { return }
        try? repo.toggleTag(tag, account: thread.account, threadId: thread.threadId)
        reload()
    }

    func tag(named name: String) -> Tag? {
        tags.first { $0.name == name }
    }

    // MARK: Actions

    func archive() {
        guard let thread = currentThread else { return }
        // In Reminders, done means done with the reminder.
        if effectiveMailbox == .reminders, thread.reminder?.isPending == true { return removeReminder(thread) }
        let inInbox = repo.threadMessages(account: thread.account, threadId: thread.threadId).contains { $0.labels.contains(SystemLabel.inbox) }
        if inInbox {
            changeLabels(thread, add: [], remove: [SystemLabel.inbox], message: "Marked done")
        } else {
            changeLabels(thread, add: [SystemLabel.inbox], remove: [], message: "Moved to Inbox")
        }
    }

    func trash() {
        if effectiveMailbox == .drafts { return deleteDraft() }
        guard let thread = currentThread else { return }
        let snapshots = (try? repo.modifyThread(account: thread.account, threadId: thread.threadId, add: [SystemLabel.trash], remove: [SystemLabel.inbox])) ?? []
        advance(after: thread)
        remote(thread, rollback: snapshots) { try await $0.trashThread(id: thread.threadId) }
        showToast("Moved to Trash", undo: { [weak self] in
            try? self?.repo.restore(snapshots)
            self?.remote(thread, rollback: []) { try await $0.untrashThread(id: thread.threadId) }
        })
    }

    /// ⌫ in Drafts: deletes the selected draft, never the conversation a reply draft belongs to. Gmail keeps no
    /// copy of a deleted draft, so it's deleted there only once the Undo toast has gone.
    func deleteDraft() {
        guard let row = selectedThread, let message = repo.message(account: row.account, id: row.latestMessageId) else { return }
        let account = row.account, messageId = message.id
        try? repo.deleteMessages(account: account, ids: [messageId])
        advance(after: row)
        let sync = sync
        let removal = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            do {
                let service = try await sync.service(for: account)
                if let id = try await service.draftID(messageId: messageId) { try await service.deleteDraft(id: id) }
            } catch {
                try? self?.repo.upsert([message])
                self?.reload(inBackground: true)
                self?.showToast("Couldn't delete the draft in Gmail, so it's back. \(error.localizedDescription)", isError: true)
            }
        }
        showToast("Draft deleted", undo: { [weak self] in
            removal.cancel()
            try? self?.repo.upsert([message])
        })
    }

    func toggleStar() {
        guard let thread = currentThread else { return }
        if thread.isStarred || openMessages.contains(where: \.isStarred) {
            changeLabels(thread, add: [], remove: [SystemLabel.starred], message: nil)
        } else {
            let snapshots = (try? repo.modifyMessage(account: thread.account, id: thread.latestMessageId, add: [SystemLabel.starred], remove: [])) ?? []
            refreshAfterChange(thread)
            remote(thread, rollback: snapshots) { try await $0.modifyMessage(id: thread.latestMessageId, add: [SystemLabel.starred], remove: []) }
        }
    }

    func toggleRead() {
        guard let thread = currentThread else { return }
        let unread = repo.threadMessages(account: thread.account, threadId: thread.threadId).contains(where: \.isUnread)
        if unread {
            changeLabels(thread, add: [], remove: [SystemLabel.unread], message: nil)
        } else {
            changeLabels(thread, add: [SystemLabel.unread], remove: [], message: nil)
            if openThread?.id == thread.id { closeThread() }
        }
    }

    private func markRead(_ thread: ThreadSummary) {
        let step = Diagnostics.step("mark read")
        defer { step?.end() }
        // Written in the background: opening an email waited on the store's write lock while a sync held it.
        let repo = repo
        Task.detached(priority: .userInitiated) { [weak self] in
            let snapshots = (try? repo.modifyThread(account: thread.account, threadId: thread.threadId, add: [], remove: [SystemLabel.unread])) ?? []
            await MainActor.run {
                guard let self else { return }
                self.remote(thread, rollback: snapshots) { try await $0.modifyThread(id: thread.threadId, add: [], remove: [SystemLabel.unread]) }
                self.scheduleReload()
            }
        }
    }

    /// Applies a label change locally right away, mirrors it to Gmail, and offers undo when there's a message to show.
    private func changeLabels(_ thread: ThreadSummary, add: Set<String>, remove: Set<String>, message: String?) {
        let step = Diagnostics.step("change labels")
        defer { step?.end() }
        let snapshots = (try? repo.modifyThread(account: thread.account, threadId: thread.threadId, add: add, remove: remove)) ?? []
        if message != nil { advance(after: thread) } else { refreshAfterChange(thread) }
        remote(thread, rollback: snapshots) { try await $0.modifyThread(id: thread.threadId, add: Array(add), remove: Array(remove)) }

        if let message {
            showToast(message, undo: { [weak self] in
                try? self?.repo.restore(snapshots)
                self?.remote(thread, rollback: []) { try await $0.modifyThread(id: thread.threadId, add: Array(remove), remove: Array(add)) }
            })
        }
    }

    private func refreshAfterChange(_ thread: ThreadSummary) {
        reload()
        if openThread?.id == thread.id, let updated = threads.first(where: { $0.id == thread.id }) {
            openThread = updated
        }
    }

    /// After a thread leaves the list, move to the next one, like Superhuman.
    private func advance(after thread: ThreadSummary) {
        let wasOpen = openThread?.id == thread.id
        guard let index = threads.firstIndex(where: { $0.id == thread.id }) else {
            // Opened from a link or search result that isn't in this list: there's no "next", so just close it,
            // rather than opening (and marking read) whatever happens to be first.
            reload()
            if wasOpen { closeThread() }
            return
        }
        reload()
        guard !threads.contains(where: { $0.id == thread.id }) else {
            refreshAfterChange(thread)
            return
        }
        let next = threads.isEmpty ? nil : threads[min(index, threads.count - 1)]
        selectedID = next?.id
        if wasOpen {
            if let next { open(next) } else { closeThread() }
        }
    }

    /// Mirrors a local change to Gmail in the background. Changes for an account go out one at a time, in the order
    /// they were made, so "archive, then undo" can't reach Gmail as "undo, then archive".
    ///
    /// While the change is in flight, the conversation is shielded from a sync that started earlier and would write
    /// the old labels back. If Gmail refuses, the local change is rolled back and the conversation is re-read from
    /// Gmail, so Nook never shows a state Gmail doesn't have. (A history sync can't fix that on its own: a change
    /// Gmail never applied leaves no history to replay.)
    ///
    /// - Parameter onFailure: Undoes anything else the change did locally. With it set, a failure is quiet: the
    ///   caller decides whether to try again.
    private func remote(
        _ thread: ThreadSummary, rollback: [LabelSnapshot], onFailure: (() -> Void)? = nil,
        _ operation: @escaping @Sendable (GmailService) async throws -> Void
    ) {
        let sync = sync
        let previous = remoteQueue[thread.account]
        remoteQueue[thread.account] = Task {
            await previous?.value
            await sync.protect(account: thread.account, threadId: thread.threadId)
            do {
                try await operation(try await sync.service(for: thread.account))
            } catch {
                try? repo.restore(rollback)
                if let onFailure {
                    onFailure()
                } else {
                    showToast("Couldn't update Gmail, so the change was undone. \(error.localizedDescription)", isError: true)
                }
                reload(inBackground: true)
                try? await sync.refreshThread(account: thread.account, threadId: thread.threadId)
            }
        }
    }

    /// Undoes the action whose toast is on screen. Once the toast is gone, there's nothing to undo,
    /// so a stray "z" minutes later can't reverse something long forgotten.
    func undo() {
        guard let pending = undoAction, toast?.id == pending.id else { return }
        undoAction = nil
        pending.action()
        reload()
        showToast("Undone")
    }

    // MARK: Calendar

    /// g c: the day view, in place of the mail list.
    func openCalendar(day: Date = Date()) {
        showAgenda = false
        closeThread()
        calendarDay = Calendar.current.startOfDay(for: day)
        showCalendar = true
        calendar.refresh(around: calendarDay)
    }

    func closeCalendar() {
        showCalendar = false
    }

    func moveCalendarDay(by days: Int) {
        guard let day = Calendar.current.date(byAdding: .day, value: days, to: calendarDay) else { return }
        calendarDay = day
        calendar.refresh(around: day)
    }

    /// The previous or next day, week or month, whichever is showing.
    func moveCalendar(by steps: Int) {
        let unit: Calendar.Component = switch calendarScope {
        case .day: .day
        case .week: .weekOfYear
        case .month: .month
        }
        guard let day = Calendar.current.date(byAdding: unit, value: steps, to: calendarDay) else { return }
        calendarDay = Calendar.current.startOfDay(for: day)
        calendar.refresh(around: calendarDay)
    }

    /// A day picked in the week or month: show it on its own.
    func showCalendarDay(_ day: Date) {
        calendarDay = Calendar.current.startOfDay(for: day)
        calendarScope = .day
        calendar.refresh(around: calendarDay)
    }

    func showCalendarToday() {
        calendarDay = Calendar.current.startOfDay(for: Date())
        calendar.refresh(around: calendarDay)
    }

    /// t: today and tomorrow at a glance, over whatever's on screen.
    func toggleAgenda() {
        showAgenda.toggle()
        if showAgenda { calendar.refresh() }
    }

    /// One Google Calendar per signed-in account; the demo's own events in demo mode.
    /// Kept between fetches, since every sync round fetches the calendar and building them reads the Keychain.
    /// Each source's token provider refreshes its own access token. Built again when the accounts change.
    private var calendarSourceCache: (accounts: [String], sources: [String: CalendarSource])?

    private func calendarSources() -> [String: CalendarSource] {
        if isDemo { return DemoData.calendarSources(accounts: accounts.map(\.email)) }
        let emails = accounts.map(\.email).filter { !signedOutAccounts.contains($0) }
        if let cached = calendarSourceCache, cached.accounts == emails { return cached.sources }
        let config = googleConfig
        var sources: [String: CalendarSource] = [:]
        for email in emails {
            guard let tokens = secrets.tokens(for: email) else { continue }
            sources[email] = GoogleCalendar(account: email, tokens: OAuthTokenProvider(email: email, tokens: tokens, config: config, store: secrets))
        }
        // An account without tokens yet isn't cached, so it's picked up once it has them.
        if sources.count == emails.count { calendarSourceCache = (emails, sources) }
        return sources
    }

    // MARK: Reminders

    /// H: choose when to be reminded about the conversation.
    func showReminderPicker() {
        guard let thread = currentThread else { return }
        reminderTarget = thread
    }

    /// Reminds you about the conversation at `date`. Nothing else changes: it stays wherever it is until then.
    /// On a conversation that already has a reminder waiting, moves it to the new time.
    func remind(_ thread: ThreadSummary, at date: Date) {
        let previous = repo.reminder(account: thread.account, threadId: thread.threadId)
        // Moving a follow-up keeps it a follow-up: it still only goes off if nobody replies.
        let kind = previous?.isPending == true ? previous?.kind ?? .remind : .remind
        do {
            try repo.setReminder(Reminder(
                account: thread.account, threadId: thread.threadId, kind: kind, due: date, since: kind == .followUp ? previous?.since : nil
            ))
        } catch {
            return showToast("Couldn't set the reminder: \(error.localizedDescription)", isError: true)
        }
        ReminderNotifier.shared.requestPermission()
        refreshAfterChange(thread)
        scheduleReminders()
        let when = ReminderTime.describe(date)
        showToast(kind == .remind ? "Reminding you \(when)" : "Reminding you \(when) if there's no reply", undo: { [weak self] in
            if let previous { try? self?.repo.setReminder(previous) } else { try? self?.repo.removeReminder(account: thread.account, threadId: thread.threadId) }
            self?.scheduleReminders()
        })
    }

    /// "Later" on a reminder's alert.
    func remindAgain(account: String, threadId: String, at date: Date) {
        guard let thread = repo.thread(account: account, threadId: threadId) else { return }
        remind(thread, at: date)
    }

    /// "Done" on a reminder's alert: archive the conversation.
    func markDone(account: String, threadId: String) {
        guard let thread = repo.thread(account: account, threadId: threadId) else { return }
        changeLabels(thread, add: [], remove: [SystemLabel.inbox], message: "Marked done")
    }

    /// Cancels a waiting reminder. The conversation stays where it is.
    func removeReminder(_ thread: ThreadSummary) {
        guard let removed = try? repo.removeReminder(account: thread.account, threadId: thread.threadId), removed.isPending else { return }
        // In Reminders it leaves the list; anywhere else it stays put.
        advance(after: thread)
        scheduleReminders()
        showToast("Reminder removed", undo: { [weak self] in
            try? self?.repo.setReminder(removed)
            self?.scheduleReminders()
        })
    }

    /// A build that briefly had snooze archived conversations when you set a reminder on them. Puts them back in the
    /// inbox, here and in Gmail; their reminders stay.
    private func restoreSnoozedConversations() {
        guard let snoozed = try? repo.takeSnoozeBuildReminders(), !snoozed.isEmpty else { return }
        for reminder in snoozed where reminder.isPending {
            guard let thread = repo.thread(account: reminder.account, threadId: reminder.threadId) else { continue }
            let snapshots = (try? repo.modifyThread(account: reminder.account, threadId: reminder.threadId, add: [SystemLabel.inbox], remove: [])) ?? []
            remote(thread, rollback: snapshots) { try await $0.modifyThread(id: reminder.threadId, add: [SystemLabel.inbox], remove: []) }
        }
        reload()
    }

    /// Sets off every reminder that's due, and drops reminders with nothing left to do.
    private func wakeDueReminders() {
        let now = Date()
        let settled = (try? repo.settleReminders()) ?? 0
        let due = repo.dueReminders(at: now)
        for reminder in due { wake(reminder, at: now) }
        if settled > 0 || !due.isEmpty { reload(inBackground: true) }
        scheduleReminders()
    }

    /// A notification, and the conversation at the top of the inbox, unread.
    private func wake(_ reminder: Reminder, at now: Date) {
        let messages = repo.threadMessages(account: reminder.account, threadId: reminder.threadId)
        guard let latest = messages.last(where: { !$0.labels.contains(SystemLabel.trash) }),
              let thread = repo.thread(account: reminder.account, threadId: reminder.threadId) else {
            // Deleted or in the trash: nothing to remind you about.
            try? repo.removeReminder(account: reminder.account, threadId: reminder.threadId)
            return
        }
        let snapshots = (try? repo.modifyThread(account: reminder.account, threadId: reminder.threadId, add: [SystemLabel.inbox], remove: [])) ?? []
        _ = try? repo.modifyMessage(account: reminder.account, id: latest.id, add: [SystemLabel.unread], remove: [])
        try? repo.markReminderWoken(account: reminder.account, threadId: reminder.threadId, at: now)
        // Who it's from, or for a follow-up, who you're waiting on.
        let person = reminder.kind == .followUp
            ? Addresses.parseList(latest.to).first.map { Addresses.displayName(name: $0.name, email: $0.email) } ?? ""
            : messages.last(where: { $0.fromEmail.lowercased() != reminder.account.lowercased() })
                .map { Addresses.displayName(name: $0.fromName, email: $0.fromEmail) } ?? ""
        ReminderAlerts.shared.show(reminder, subject: thread.subject, person: person)
        let latestId = latest.id
        // If Gmail can't be reached, the reminder waits and goes off again on the next check.
        remote(thread, rollback: snapshots, onFailure: { [weak self] in try? self?.repo.setReminder(reminder) }) { service in
            try await service.modifyThread(id: reminder.threadId, add: [SystemLabel.inbox], remove: [])
            try await service.modifyMessage(id: latestId, add: [SystemLabel.unread], remove: [])
        }
    }

    /// Demo only: Claude saves a new version of the open draft, which arrives as update_draft's link does.
    func demoClaudeUpdatesDraft() {
        guard isDemo, let open = draft, let messageId = open.gmailDraftMessageId,
              var message = repo.message(account: open.from, id: messageId) else { return }
        message.id = messageId + "-v2"
        message.bodyText = "Hi team,\n\nNew version: the lakeside venue is cheaper and has rooms for everyone."
        message.bodyHTML = message.bodyHTML.isEmpty ? "" : #"<div dir="ltr">Hi team,<br><br>New version: <a href="https://example.com/lakeside">the lakeside venue</a> is cheaper and has rooms for everyone.</div>"#
        try? repo.upsert([message])
        handle(NookURL.draft(account: open.from, messageId: message.id, draftId: "demo-saved-draft").url)
        print("demo: claude-updated-draft"); fflush(stdout)
    }

    /// Demo only: the soonest reminder goes off in a couple of seconds, to check what happens when one does.
    func demoWakeSoon() {
        guard isDemo, let next = repo.threads(ThreadQuery(mailbox: .reminders)).first?.reminder else { return }
        var soon = next
        soon.due = Date().addingTimeInterval(2)
        try? repo.setReminder(soon)
        scheduleReminders()
    }

    /// Wakes up when the next reminder is due. Syncs check too, so a missed wake-up (the Mac was asleep) is caught.
    private func scheduleReminders() {
        reminderTimer?.cancel()
        guard let next = repo.nextReminderDue() else { return }
        let delay = max(0, next.timeIntervalSinceNow) + 0.5
        reminderTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.wakeDueReminders()
        }
    }

    // MARK: Compose

    /// Opens a new draft unless one is already open: replacing it would throw away what's been typed.
    private func openDraft(_ new: Draft) {
        guard draft == nil else {
            showToast("Finish or discard the message you're writing first.")
            return
        }
        draft = new
        Diagnostics.LinkTiming.finish("opened the sheet")
        if bringForwardWithNextDraft { bringForward() }
        refreshContacts()
    }

    /// Set while a `nook://` draft link waits for its draft, so Nook comes forward with the sheet, not before it.
    private var bringForwardWithNextDraft = false

    private func bringForward() {
        bringForwardWithNextDraft = false
        NSApp.activate()
        Diagnostics.LinkTiming.mark("came forward")
    }

    private func refreshContacts() {
        guard !contactsLoading else { return }
        contactsLoading = true
        let repo = repo
        let own = Set(accounts.map(\.email))
        let useAddressBook = !isDemo
        Task {
            let addressBook = useAddressBook ? await AddressBook.entries() : []
            let book = await Task.detached(priority: .userInitiated) {
                ContactBook(history: repo.contactHistory(), addressBook: addressBook, own: own)
            }.value
            contactBook = book
            contactsLoading = false
        }
    }

    /// Opens a Gmail draft to finish. A reply draft stays in its conversation.
    private func openGmailDraft(_ row: ThreadSummary, draftId: String? = nil) {
        // Saving rewrites the draft, so its attachments have to be known first or they'd be dropped.
        if !isDemo, repo.message(account: row.account, id: row.latestMessageId)?.attachments.isEmpty == true,
           !repo.messagesMissingAttachments(account: row.account, threadId: row.threadId).isEmpty {
            let sync = sync
            Task {
                try? await sync.fillInAttachments(account: row.account, ids: [row.latestMessageId])
                if repo.messagesMissingAttachments(account: row.account, threadId: row.threadId).contains(row.latestMessageId) {
                    return showToast("Couldn't load this draft's attachments. Try again in a moment.", isError: true)
                }
                openGmailDraft(row, draftId: draftId)
            }
            return
        }
        guard let message = repo.message(account: row.account, id: row.latestMessageId) else { return }
        let opened = gmailDraft(message, account: row.account, draftId: draftId)
        openDraft(opened)
        guard draft?.id == opened.id, draftId == nil else { return }
        // Opened from Drafts: learn its Gmail id in the background, so a change Claude makes to it while it's open
        // can be recognised (the message id changes with every save).
        let sync = sync
        Task {
            guard let id = try? await sync.service(for: row.account).draftID(messageId: message.id), draft?.id == opened.id else { return }
            openDraftGmailId = (opened.id, id)
        }
    }

    /// The Gmail id of the draft open in the sheet, if known.
    private var openDraftGmailId: (draft: UUID, id: String)?

    private func gmailDraftId(of open: Draft) -> String? {
        open.gmailDraftId ?? openDraftGmailId.flatMap { $0.draft == open.id ? $0.id : nil }
    }

    /// A saved Gmail draft, ready to edit.
    private func gmailDraft(_ message: MailMessage, account: String, draftId: String?) -> Draft {
        let isReply = !repo.threadMessages(account: account, threadId: message.threadId).isEmpty
        let references = message.references.trimmingCharacters(in: .whitespaces)
        var draft = Draft(
            from: account, to: message.to, cc: message.cc, subject: message.subject, body: message.bodyText,
            threadId: isReply ? message.threadId : nil,
            inReplyTo: references.split(separator: " ").last.map(String.init),
            references: references.isEmpty ? nil : references,
            gmailDraftMessageId: message.id,
            attachments: message.listedAttachments.map { OutgoingAttachment(forwarding: $0, account: account, messageId: message.id) }
        )
        draft.gmailDraftId = draftId
        RichText.keepFormatting(of: message, in: &draft)
        return draft
    }

    /// Saves to Gmail: over the draft this was opened from, or as a new draft.
    func saveDraft(_ draft: Draft) {
        self.draft = nil
        let name = account(for: draft.from)?.name ?? ""
        let sync = sync
        Task {
            do {
                let service = try await sync.service(for: draft.from)
                let raw = try await rawMessage(draft, fromName: name)
                if let messageId = draft.gmailDraftMessageId {
                    var id = gmailDraftId(of: draft)
                    if id == nil { id = try await service.draftID(messageId: messageId) }
                    guard let id else {
                        return showToast("That draft was sent or deleted elsewhere.", isError: true)
                    }
                    try await service.updateDraft(id: id, raw: raw, threadId: draft.threadId)
                } else {
                    try await service.createDraft(raw: raw, threadId: draft.threadId)
                }
                showToast("Draft saved")
                syncNow()
            } catch {
                if self.draft == nil { self.draft = draft }
                showToast("Couldn't save the draft: \(error.localizedDescription)", isError: true)
            }
        }
    }

    func compose() {
        openDraft(Draft(from: scope ?? accounts.first?.email ?? ""))
    }

    func reply(_ kind: ReplyComposer.Kind) {
        guard let thread = currentThread else { return }
        let messages = openThread?.id == thread.id ? openMessages : repo.threadMessages(account: thread.account, threadId: thread.threadId)
        guard let latest = messages.last else { return }
        var draft = ReplyComposer.draft(kind, to: latest, account: thread.account)
        if kind == .forward {
            // Forwarding keeps the files. They're fetched from Gmail when you press Send.
            draft.attachments = latest.listedAttachments.map { OutgoingAttachment(forwarding: $0, account: thread.account, messageId: latest.id) }
        }
        openDraft(draft)
    }

    /// The message ready for Gmail. Files still in Gmail are fetched, and the encoding runs off the main thread.
    private func rawMessage(_ draft: Draft, fromName: String) async throws -> String {
        var resolved = draft
        for index in resolved.attachments.indices {
            if case let .gmail(account, messageId, attachment) = resolved.attachments[index].source {
                let data = try await attachmentFiles.data(AttachmentRef(attachment: attachment, account: account, messageId: messageId))
                resolved.attachments[index].source = .data(data)
            }
        }
        let ready = resolved
        return await Task.detached(priority: .userInitiated) { MIMEBuilder.gmailRaw(ready, fromName: fromName) }.value
    }

    func send(_ draft: Draft) {
        // A second ⌘↵ during the sheet's closing animation must not send the same message twice.
        guard !sendingDrafts.contains(draft.id) else { return }
        sendingDrafts.insert(draft.id)
        self.draft = nil
        let name = account(for: draft.from)?.name ?? ""
        showToast("Sending…")
        let sync = sync
        Task {
            do {
                let service = try await sync.service(for: draft.from)
                let raw = try await rawMessage(draft, fromName: name)
                // A Gmail draft is sent as that draft, so it leaves Drafts everywhere instead of lingering there.
                let threadId: String?
                var draftId = gmailDraftId(of: draft)
                if draftId == nil, let messageId = draft.gmailDraftMessageId { draftId = try await service.draftID(messageId: messageId) }
                if let messageId = draft.gmailDraftMessageId, let id = draftId {
                    try await service.updateDraft(id: id, raw: raw, threadId: draft.threadId)
                    threadId = try await service.sendDraft(id: id) ?? draft.threadId
                    try? repo.deleteMessages(account: draft.from, ids: [messageId])
                    reload(inBackground: true)
                } else {
                    threadId = try await service.send(raw: raw, threadId: draft.threadId)
                }
                if let after = draft.followUpAfter, let threadId {
                    let sentAt = Date()
                    try? repo.setReminder(Reminder(
                        account: draft.from, threadId: threadId, kind: .followUp, due: sentAt.addingTimeInterval(after), since: sentAt
                    ))
                    scheduleReminders()
                    ReminderNotifier.shared.requestPermission()
                    showToast("Sent. Reminding you \(ReminderTime.describe(sentAt.addingTimeInterval(after))) if there's no reply")
                } else {
                    showToast("Sent")
                }
                syncNow()
            } catch {
                sendingDrafts.remove(draft.id)
                // Bring the draft back, unless another one is open by now; never overwrite it.
                if self.draft == nil {
                    self.draft = draft
                    showToast("Couldn't send: \(error.localizedDescription)", isError: true)
                } else {
                    showToast("Couldn't send \"\(draft.subject)\": \(error.localizedDescription)", isError: true)
                }
            }
        }
    }

    // MARK: Links

    /// Handles `nook://` links. They come from the MCP server and other local tools, and only ever open
    /// something for you to look at. Drafts still need you to press Send.
    func handle(_ url: URL) {
        guard let link = NookURL(url) else { return }
        Diagnostics.LinkTiming.arrive()
        // A saved draft may need fetching first. Coming forward then would show the inbox until it arrives, so
        // that link brings Nook forward when the sheet opens (or with a message saying why it didn't).
        if case .draft = link {
            bringForwardWithNextDraft = true
        } else {
            bringForward()
        }
        switch link {
        case let .compose(from, to, cc, subject, body):
            let sender = from.flatMap { account(for: $0)?.email } ?? scope ?? accounts.first?.email ?? ""
            openDraft(Draft(from: sender, to: to, cc: cc, subject: subject, body: body))
        case let .reply(account, threadId, body, all):
            let messages = repo.threadMessages(account: account, threadId: threadId)
            guard let latest = messages.last else { return showToast("That conversation isn't on this Mac.", isError: true) }
            var reply = ReplyComposer.draft(all ? .replyAll : .reply, to: latest, account: account)
            reply.body = body
            openDraft(reply)
        case let .open(account, threadId):
            guard let thread = repo.thread(account: account, threadId: threadId) else {
                return showToast("That conversation isn't on this Mac.", isError: true)
            }
            open(thread)
        case let .draft(account, messageId, draftId):
            openSavedDraft(account: account, messageId: messageId, draftId: draftId)
        case let .event(invite):
            guard account(for: invite.account) != nil else { return showToast("\(invite.account) isn't an account in Nook.", isError: true) }
            guard eventInvite == nil, draft == nil else {
                return showToast("Finish what's open first, then ask again for the invite to \(invite.title).", isError: true)
            }
            eventInvite = invite
        case let .editEvent(id, change):
            openEventReview(id: id, change: change)
        case let .deleteEvent(id):
            openEventReview(id: id, change: nil)
        }
    }

    /// Opens a Gmail draft another tool just saved. It reaches this Mac with the next sync, so this asks for one and waits.
    private func openSavedDraft(account: String, messageId: String, draftId: String?, attempt: Int = 0) {
        if let open = draft {
            // The draft Claude changed is the one open: show the new version (the sheet asks first if you've edited it).
            if let draftId, open.from == account, gmailDraftId(of: open) == draftId {
                return refreshOpenDraft(open, account: account, messageId: messageId, draftId: draftId)
            }
            // Never replace what someone is writing.
            let same = open.gmailDraftMessageId != nil && open.from == account
            bringForward()
            return showToast(same
                ? "A draft was updated. Close the message you're writing to see the new version."
                : "A new draft was saved. It's in Drafts when you finish this message.")
        }
        if let message = repo.message(account: account, id: messageId) {
            return openGmailDraft(ThreadSummary(
                account: account, threadId: message.threadId, latestMessageId: message.id, fromName: "", fromEmail: "",
                subject: message.subject, snippet: "", date: message.date, messageCount: 1, isUnread: false, isStarred: false, tags: []
            ), draftId: draftId)
        }
        guard attempt < 20 else {
            bringForward()
            return showToast("The draft is saved in Gmail. It'll show in Drafts after the next sync.")
        }
        if attempt == 0 {
            // Fetch just this draft: one request, where waiting for a sync took seconds.
            let sync = sync
            Task {
                let step = Diagnostics.step("fetch a draft from a link")
                Diagnostics.LinkTiming.mark("started fetching the draft")
                let fetched = (try? await sync.fetchNow(account: account, ids: [messageId])) != nil
                step?.end()
                Diagnostics.LinkTiming.mark(fetched ? "fetched the draft" : "couldn't fetch the draft")
                if fetched, repo.message(account: account, id: messageId) != nil {
                    return openSavedDraft(account: account, messageId: messageId, draftId: draftId, attempt: 1)
                }
                // Not there yet (or offline): fall back to syncing and looking again.
                syncNow()
                openSavedDraft(account: account, messageId: messageId, draftId: draftId, attempt: 1)
            }
            return
        }
        Task {
            try? await Task.sleep(for: .seconds(attempt < 5 ? 0.5 : 1.5))
            if attempt == 6 { syncNow() }
            openSavedDraft(account: account, messageId: messageId, draftId: draftId, attempt: attempt + 1)
        }
    }

    /// Loads the version Claude just saved of the draft that's open, and hands it to the sheet.
    private func refreshOpenDraft(_ open: Draft, account: String, messageId: String, draftId: String) {
        bringForward()
        let sync = sync
        Task {
            if repo.message(account: account, id: messageId) == nil {
                _ = try? await sync.fetchNow(account: account, ids: [messageId])
            }
            // Saving rewrites the draft, so its files have to be known too.
            if repo.messagesMissingAttachments(account: account, threadId: repo.message(account: account, id: messageId)?.threadId ?? "").contains(messageId) {
                try? await sync.fillInAttachments(account: account, ids: [messageId])
            }
            guard let message = repo.message(account: account, id: messageId) else {
                return showToast("This draft was updated, but the new version didn't load. Close it and open it from Drafts.", isError: true)
            }
            // Closed meanwhile: open the new version instead.
            guard draft?.id == open.id else {
                return draft == nil ? openSavedDraft(account: account, messageId: messageId, draftId: draftId) : ()
            }
            var newer = gmailDraft(message, account: account, draftId: draftId)
            newer.id = open.id
            draftUpdate = newer
        }
    }

    /// What writes to an account's calendar, or nil when it isn't signed in.
    private func calendarWriter(_ account: String) -> CalendarWriter? {
        if isDemo { return DemoData.calendarWriter }
        guard let tokens = secrets.tokens(for: account) else { return nil }
        return GoogleCalendar(account: account, tokens: OAuthTokenProvider(email: account, tokens: tokens, config: googleConfig, store: secrets))
    }

    /// Send Invite: creates the event on the account's calendar, and Google emails the guests. The only way an
    /// invite an assistant prepared reaches anyone.
    func sendInvite(_ invite: EventInvite) {
        eventInvite = nil
        showToast("Sending the invite…")
        guard let writer = calendarWriter(invite.account) else {
            eventInvite = invite
            return showToast("Sign in to \(invite.account) again in Settings → Accounts, then send.", isError: true)
        }
        Task {
            do {
                let made = try await writer.insert(invite)
                let guests = invite.guestEmails.count == 1 ? invite.guestEmails[0] : "\(invite.guestEmails.count) guests"
                showToast(invite.guestEmails.isEmpty ? "Added to your calendar" : "Invite sent to \(guests)\(made.meetLink == nil ? "" : ", with a Meet link")")
                calendar.refresh(around: calendarDay, force: true)
            } catch {
                if case CalendarWriteError.needsPermission = error { cannotAddEvents.insert(invite.account) }
                // Back to the sheet, so nothing typed is lost; it says what to do when it's the permission.
                if eventInvite == nil, draft == nil { eventInvite = invite }
                showToast("Couldn't send the invite: \(error.localizedDescription)", isError: true)
            }
        }
    }

    /// Shows an event's change (or, with no change, its deletion) to confirm. It reads the event fresh from Google first,
    /// so what you confirm is what's on the calendar now.
    private func openEventReview(id: String, change: EventChange?) {
        guard let ref = EventRef(id), account(for: ref.account) != nil else {
            return showToast("That event isn't on a calendar in Nook.", isError: true)
        }
        guard eventInvite == nil, eventReview == nil, draft == nil else {
            return showToast("Finish what's open first, then ask again.", isError: true)
        }
        guard let writer = calendarWriter(ref.account) else {
            return showToast("Sign in to \(ref.account) again in Settings → Accounts, then ask again.", isError: true)
        }
        Task {
            do {
                let event = try await writer.event(id)
                guard eventInvite == nil, eventReview == nil, draft == nil else { return }
                eventReview = EventReview(event: event, change: change)
                bringForward()
            } catch {
                showToast("Couldn't open the event: \(error.localizedDescription)", isError: true)
            }
        }
    }

    /// Send Update or Delete and Notify Guests: the only way an assistant's change to an event with guests happens.
    func confirmEventReview(_ review: EventReview) {
        eventReview = nil
        let event = review.event
        guard let writer = calendarWriter(event.account) else {
            eventReview = review
            return showToast("Sign in to \(event.account) again in Settings → Accounts, then try again.", isError: true)
        }
        let guests = event.otherGuests.count == 1 ? event.otherGuests[0].displayName : "\(event.otherGuests.count) guests"
        showToast(review.change == nil ? "Deleting \(event.title)…" : "Updating \(event.title)…")
        Task {
            do {
                if let change = review.change {
                    let updated = try await writer.update(event.id, change, notifyGuests: true)
                    let now = updated.otherGuests.count == 1 ? updated.otherGuests[0].displayName : "\(updated.otherGuests.count) guests"
                    showToast(updated.otherGuests.isEmpty ? "Updated \(updated.title)" : "Updated \(updated.title) and told \(now)")
                } else {
                    try await writer.delete(event.id, notifyGuests: true)
                    showToast(event.otherGuests.isEmpty ? "Deleted \(event.title)" : "Deleted \(event.title) and told \(guests)")
                }
                calendar.refresh(around: calendarDay, force: true)
            } catch CalendarWriteError.notFound {
                showToast("\(event.title) isn't on the calendar anymore.", isError: true)
                calendar.refresh(around: calendarDay, force: true)
            } catch {
                if case CalendarWriteError.needsPermission = error { cannotAddEvents.insert(event.account) }
                if eventReview == nil, eventInvite == nil, draft == nil { eventReview = review }
                showToast("Couldn't \(review.change == nil ? "delete" : "update") \(event.title): \(error.localizedDescription)", isError: true)
            }
        }
    }

    // MARK: Toasts

    func showToast(_ message: String, isError: Bool = false, undo: (() -> Void)? = nil) {
        // A draft link waiting to come forward with its sheet shows its message instead, so it must be seen.
        if bringForwardWithNextDraft { bringForward() }
        let toast = Toast(message: message, canUndo: undo != nil, isError: isError)
        undoAction = undo.map { (toast.id, $0) }
        withAnimation(.snappy(duration: 0.2)) { self.toast = toast }
        Task {
            try? await Task.sleep(for: .seconds(isError ? 6 : 4))
            if self.toast?.id == toast.id {
                withAnimation(.easeOut(duration: 0.2)) { self.toast = nil }
                if undoAction?.id == toast.id { undoAction = nil }
            }
        }
    }

    // MARK: Attachments

    /// The attachments listed in the open conversation, oldest message first.
    var openAttachments: [AttachmentRef] {
        openMessages.flatMap { message in
            message.listedAttachments.map { AttachmentRef(attachment: $0, account: message.account, messageId: message.id) }
        }
    }

    /// Shows a file in Quick Look. The arrow keys page through the conversation's other files once they're fetched.
    func quickLook(_ ref: AttachmentRef) {
        Task {
            do {
                let url = try await attachmentFiles.temporaryFile(ref)
                quickLookItems = [url]
                quickLookURL = url
                // Fetch the rest in the background so Quick Look can page through them.
                var items: [URL] = []
                for other in openAttachments {
                    if let file = try? await attachmentFiles.temporaryFile(other) { items.append(file) }
                }
                if quickLookURL == url, items.contains(url) { quickLookItems = items }
            } catch {
                showToast("Couldn't open \(ref.attachment.filename): \(error.localizedDescription)", isError: true)
            }
        }
    }

    func openAttachment(_ ref: AttachmentRef) {
        Task {
            do {
                NSWorkspace.shared.open(try await attachmentFiles.temporaryFile(ref))
            } catch {
                showToast("Couldn't open \(ref.attachment.filename): \(error.localizedDescription)", isError: true)
            }
        }
    }

    func saveAttachments(_ refs: [AttachmentRef]) {
        guard !refs.isEmpty else { return }
        Task {
            do {
                let saved = try await attachmentFiles.saveToDownloads(refs)
                showToast(saved.count == 1 ? "Saved \(saved[0].lastPathComponent) to Downloads" : "Saved \(saved.count) files to Downloads")
            } catch {
                showToast("Couldn't save: \(error.localizedDescription)", isError: true)
            }
        }
    }

    func saveAttachmentAs(_ ref: AttachmentRef) {
        Task {
            do {
                if let url = try await attachmentFiles.saveWithPanel(ref) { showToast("Saved \(url.lastPathComponent)") }
            } catch {
                showToast("Couldn't save: \(error.localizedDescription)", isError: true)
            }
        }
    }

    func revealAttachment(_ ref: AttachmentRef) {
        Task {
            guard let urls = try? await attachmentFiles.saveToDownloads([ref]) else {
                return showToast("Couldn't save \(ref.attachment.filename)", isError: true)
            }
            NSWorkspace.shared.activateFileViewerSelecting(urls)
        }
    }

    // MARK: Command palette

    func paletteCommands() -> [PaletteCommand] {
        if paletteMode == .tags {
            let applied = Set(currentThread?.tags ?? [])
            return tags.map { tag in
                PaletteCommand(
                    title: tag.name, section: "Tag conversation",
                    systemImage: applied.contains(tag.name) ? "checkmark.circle.fill" : "circle", shortcut: nil
                ) { [weak self] in self?.toggleTag(tag.name) }
            }
        }

        var commands: [PaletteCommand] = []
        // The calendar hides the list, so its selection isn't something to act on.
        if currentThread != nil, !showCalendar {
            commands += [
                PaletteCommand(title: "Mark done", section: "Conversation", systemImage: "checkmark", shortcut: "E") { [weak self] in self?.archive() },
                PaletteCommand(title: "Remind me…", section: "Conversation", systemImage: "bell", shortcut: "H") { [weak self] in
                    DispatchQueue.main.async { self?.showReminderPicker() }
                },
                PaletteCommand(title: "Reply", section: "Conversation", systemImage: "arrowshape.turn.up.left", shortcut: "R") { [weak self] in self?.reply(.reply) },
                PaletteCommand(title: "Reply all", section: "Conversation", systemImage: "arrowshape.turn.up.left.2", shortcut: "A") { [weak self] in self?.reply(.replyAll) },
                PaletteCommand(title: "Forward", section: "Conversation", systemImage: "arrowshape.turn.up.right", shortcut: "F") { [weak self] in self?.reply(.forward) },
                PaletteCommand(title: "Star", section: "Conversation", systemImage: "star", shortcut: "S") { [weak self] in self?.toggleStar() },
                PaletteCommand(title: "Toggle read", section: "Conversation", systemImage: "envelope.badge", shortcut: "U") { [weak self] in self?.toggleRead() },
                PaletteCommand(title: "Tag…", section: "Conversation", systemImage: "tag", shortcut: "L") { [weak self] in
                    DispatchQueue.main.async { self?.openPalette(.tags) }
                },
                PaletteCommand(title: "Move to Trash", section: "Conversation", systemImage: "trash", shortcut: "#") { [weak self] in self?.trash() },
            ]
            if let thread = currentThread, let reminder = thread.reminder, reminder.isPending {
                commands.append(PaletteCommand(
                    title: "Remove reminder", section: "Conversation", systemImage: "bell.slash", shortcut: nil
                ) { [weak self] in self?.removeReminder(thread) })
            }
            let files = openAttachments
            if let first = files.first {
                commands += [
                    PaletteCommand(title: "Quick Look attachments", section: "Conversation", systemImage: "eye", shortcut: nil) { [weak self] in self?.quickLook(first) },
                    PaletteCommand(
                        title: files.count == 1 ? "Save attachment to Downloads" : "Save all attachments to Downloads",
                        section: "Conversation", systemImage: "arrow.down.circle", shortcut: nil
                    ) { [weak self] in self?.saveAttachments(files) },
                ]
            }
        }
        commands += [
            PaletteCommand(title: "New message", section: "General", systemImage: "square.and.pencil", shortcut: "C") { [weak self] in self?.compose() },
            PaletteCommand(title: "Search", section: "General", systemImage: "magnifyingglass", shortcut: "/") { [weak self] in self?.focusSearch() },
            PaletteCommand(title: "Today's agenda", section: "General", systemImage: "calendar.day.timeline.left", shortcut: "T") { [weak self] in
                DispatchQueue.main.async { self?.toggleAgenda() }
            },
            PaletteCommand(title: "Calendar", section: "General", systemImage: "calendar", shortcut: "G C") { [weak self] in self?.openCalendar() },
            PaletteCommand(
                title: unreadOnly ? "Show all mail" : "Show only unread", section: "General",
                systemImage: unreadOnly ? "tray" : "circle.inset.filled", shortcut: "⇧U"
            ) { [weak self] in self?.toggleUnreadOnly() },
            PaletteCommand(title: "Sync now", section: "General", systemImage: "arrow.triangle.2.circlepath", shortcut: "⌘R") { [weak self] in self?.syncNow() },
            PaletteCommand(title: "Keyboard shortcuts", section: "General", systemImage: "keyboard", shortcut: "?") { [weak self] in self?.showHelp = true },
            PaletteCommand(title: "Settings", section: "General", systemImage: "gearshape", shortcut: "⌘,") { [weak self] in
                self?.openSettings()
            },
        ]
        if Diagnostics.isEnabled {
            commands.append(PaletteCommand(title: "Copy diagnostics", section: "General", systemImage: "stopwatch", shortcut: "⌥⌘D") { [weak self] in self?.copyDiagnostics() })
        }
        commands += Mailbox.allCases.map { mailbox in
            PaletteCommand(title: "Go to \(mailbox.title)", section: "Go to", systemImage: mailbox.systemImage, shortcut: nil) { [weak self] in self?.setMailbox(mailbox) }
        }
        commands.append(PaletteCommand(title: "All accounts", section: "Accounts", systemImage: "tray.2", shortcut: "⌘0") { [weak self] in self?.setScope(nil) })
        commands += accounts.enumerated().map { index, account in
            PaletteCommand(title: account.email, section: "Accounts", systemImage: "person.crop.circle", shortcut: index < 9 ? "⌘\(index + 1)" : nil) { [weak self] in
                self?.setScope(account.email)
            }
        }
        commands += tags.map { tag in
            PaletteCommand(title: "Show \(tag.name)", section: "Tags", systemImage: "tag", shortcut: nil) { [weak self] in self?.setSplit(.tag(tag.name)) }
        }
        return commands
    }
}

enum CalendarScope: String, CaseIterable, Identifiable {
    case day, week, month
    var id: String { rawValue }
    var title: String {
        switch self {
        case .day: "Day"
        case .week: "Week"
        case .month: "Month"
        }
    }
}

/// An event change, or deletion when `change` is nil, waiting for you to confirm it.
struct EventReview: Identifiable {
    let id = UUID()
    var event: CalendarEvent
    var change: EventChange?
}
