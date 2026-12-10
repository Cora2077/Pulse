import OSLog
import SwiftUI
import PulseCore
import PulseUI

private let watchlistReorderLogger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "app.pulse.mac",
    category: "WatchlistReorder"
)

/// Search UI state shared between the list page and the popover root: the root
/// keeps it alive across detail pushes and uses it to size the search panel.
struct SearchSession {
    var text = ""
    var isActive = false
    var cache: [String: [SymbolInfo]] = [:]
}

private enum PulseExternalLinks {
    static let website = URL(string: "https://www.pulseticker.app/?utm_source=pulse_macos&utm_medium=app&utm_campaign=menu_links&utm_content=official_website")!
    static let github = URL(string: "https://github.com/fatwang2/Pulse?utm_source=pulse_macos&utm_medium=app&utm_campaign=menu_links&utm_content=github_repository")!
}

struct WatchlistView: View {
    static let usSessionBarHeight: CGFloat = 30
    @ObservedObject private var softwareUpdate = SoftwareUpdateController.shared
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.pulseHost) private var host
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @Binding var route: PopoverRoute

    @Binding var searchSession: SearchSession
    var referenceDate: Date?
    @FocusState private var searchFieldFocused: Bool
    @State private var searchResults: [SymbolInfo] = []
    @State private var completedSearchQuery: String?
    @State private var isSearching = false
    @State private var searchError: String?
    @State private var refreshHovering = false
    @State private var isReordering = false
    /// The row being dragged in reorder mode, if any. Reordering runs on a SwiftUI
    /// drag gesture rather than List's AppKit drag session: the MenuBarExtra panel
    /// on macOS 26 never accepts the drop (the drag image slides back and `onMove`
    /// is never called), while the same List works in the pinned window.
    @State private var reorderDrag: ReorderDrag?
    /// Freeze the visible arrangement while the user adjusts it.
    @State private var reorderSymbols: [SymbolID]?
    /// Measured from the first row; every watch row lays out to the same height.
    @State private var reorderRowHeight: CGFloat = 46
    @State private var shareFeedback: ShareFeedback?
    @State private var hostWindow: NSWindow?
    @State private var showsMoreMenu = false
    @FocusState private var focusedMoreItem: WatchlistMoreItem?
    @FocusState private var moreButtonFocused: Bool
    /// Widest metric column seen for the current list and metric mode. Prices
    /// print only the decimals the tick needs, so one quote can gain or lose a
    /// digit between refreshes; sizing the column from the live text alone
    /// would let it breathe on every tick and shove every sparkline with it.
    /// Within one membership/mode the column only widens. A new key starts
    /// the measurement over, since a switched metric can legitimately be
    /// narrower.
    @State private var metricColumnHighWater: MetricColumnMeasurement?

    private struct MetricColumnMeasurement: Equatable {
        var mode: WatchRowMetricMode
        var symbols: Set<SymbolID>
        var width: CGFloat
    }
    @AppStorage("pulse.watchlist.orderMode.v1") private var listOrderMode = WatchlistOrderMode.manual.rawValue
    @AppStorage("pulse.watchlist.sortOption.v1") private var listSortOption = WatchlistSortOption.changePercent.rawValue
    @AppStorage("pulse.watchlist.usRegularOnly.v1") private var usRegularOnly = false

    private enum SearchTerminalState: Equatable {
        case none
        case failure(String)
        case noResults
    }

    var body: some View {
        VStack(spacing: 0) {
            // Keep the chrome in the layout so the first rows never render behind
            // the brand, actions, or group tabs. A safe-area inset still lets List
            // content underlap its inset on macOS, which makes the chrome unreadable.
            chrome

            ZStack {
                baseContent
                    .opacity(searchSession.isActive || appState.intradayT.isVisible ? 0 : 1)
                    .allowsHitTesting(!searchSession.isActive && !appState.intradayT.isVisible)
                    .accessibilityHidden(searchSession.isActive || appState.intradayT.isVisible)
                if appState.intradayT.isVisible {
                    IntradayTBoardView(route: $route)
                        .opacity(searchSession.isActive ? 0 : 1)
                        .allowsHitTesting(!searchSession.isActive)
                        .accessibilityHidden(searchSession.isActive)
                }
                // Focusing the field is entering search: an empty query shows recent
                // queries (or a hint) and typing swaps them for live results.
                searchEmptyPanel
                    .opacity(searchSession.isActive && searchSession.text.isEmpty ? 1 : 0)
                    .allowsHitTesting(searchSession.isActive && searchSession.text.isEmpty)
                searchList
                    .opacity(searchSession.isActive && !searchSession.text.isEmpty ? 1 : 0)
                    .allowsHitTesting(searchSession.isActive && !searchSession.text.isEmpty)
            }
            // Crossfade the watchlist ↔ search swap; within search it only fires at the
            // empty ↔ non-empty boundary, so typing stays instant after the first character.
            .animation(.easeOut(duration: 0.15), value: searchSession.isActive)
            .animation(.easeOut(duration: 0.15), value: searchSession.text.isEmpty)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .softScrollEdgeEffect(for: .all)

            bottomBar
                .frame(height: 30)
                .opacity(searchSession.isActive ? 0 : 1)
                .allowsHitTesting(!searchSession.isActive)
        }
        .accessibilityHidden(showsMoreMenu)
        .overlayPreferenceValue(WatchlistMoreAnchor.self, moreMenuOverlay)
        // Every enter/exit path (adjust action, Done, sort menu, group switch) funnels
        // through this one state, so the quote-write hold can't leak in either direction.
        .onChange(of: isReordering) { _, active in
            appState.setUserReordering(active)
            if active {
                watchlistReorderLogger.info(
                    "Reorder mode entered; itemCount=\(appState.sharedWatchlist.items.count, privacy: .public)"
                )
                ReorderDiagnostics.shared.reorderModeEntered(
                    itemCount: appState.sharedWatchlist.items.count,
                    orderMode: listOrderMode,
                    sortOption: listSortOption,
                    prioritizesOpenMarkets: appState.settings.prioritizeOpenMarkets,
                    reduceMotion: reduceMotion,
                    host: host == .pinnedWindow ? "pinnedWindow" : "menuBar",
                    window: hostWindow
                )
            } else {
                reorderSymbols = nil
                watchlistReorderLogger.info("Reorder mode exited")
                ReorderDiagnostics.shared.reorderModeExited()
            }
        }
        .onAppear { maybeStartTour() }
        .onChange(of: usesExpandingMoreMenu) { _, available in
            if !available { showsMoreMenu = false }
        }
        .task(id: tBoardQuoteInterests) {
            let symbols = tBoardQuoteInterests
            let controller = appState.detailMarketData
            await withTaskGroup(of: Void.self) { tasks in
                for symbol in symbols {
                    tasks.addTask { await controller.run(symbol: symbol) }
                }
            }
        }
        .onChange(of: appState.watchlist.activeBrokerageAccountID) { _, _ in
            appState.intradayT.expandedID = nil
            appState.intradayT.editingID = nil
            appState.intradayT.cancelAdding()
        }
        // Only the host currently carrying the tour may pause it: the panel
        // closing must not interrupt a bubble shown in the pinned window.
        .onDisappear {
            showsMoreMenu = false
            if isTourHost { appState.onboarding.pauseTour() }
        }
        .onChange(of: appState.sharedWatchlist.allItems.isEmpty) { _, isEmpty in
            // A first symbol from any path retires the search step.
            if !isEmpty { appState.onboarding.completeStep(.search) }
            maybeStartTour()
        }
        .onChange(of: searchSession.isActive) { _, active in
            closeMoreMenu()
            if active {
                // Opening search is the search step performed; later steps pause.
                appState.onboarding.completeStep(.search)
                if isTourHost { appState.onboarding.pauseTour() }
            } else {
                maybeStartTour()
            }
        }
        .onChange(of: route) { _, newRoute in
            closeMoreMenu()
            if newRoute == .list {
                maybeStartTour()
            } else {
                // Opening any detail page is the detail step performed. The share
                // stop belongs to that page and must survive this transition.
                if case .detail = newRoute { appState.onboarding.completeStep(.detail) }
                if isTourHost, let step = appState.onboarding.activeTourStep, step != .kline {
                    appState.onboarding.pauseTour()
                }
            }
        }
        // The detail page moves the resume position on its way out (share seen,
        // pin next); by then the route is already back on the list, so that
        // route change alone would have checked too early.
        .onChange(of: appState.onboarding.tourResumeStep) { _, _ in maybeStartTour() }
    }

    private var tBoardQuoteSymbols: Set<SymbolID> {
        guard appState.intradayT.isVisible, route == .list else { return [] }
        return Set(appState.intradayT.records(for: appState.watchlist.activeBrokerageAccountID).map(\.symbol))
    }

    private var tBoardQuoteInterests: Set<SymbolID> {
        tBoardQuoteSymbols.subtracting(appState.watchlist.symbols)
    }

    @ViewBuilder
    private var baseContent: some View {
        if appState.sharedWatchlist.items.isEmpty {
            emptyState
        } else {
            let showsSession = appState.showsUSWatchlistSessionControls
            let minute = Calendar.current.dateInterval(of: .minute, for: .now)?.start ?? .now
            TimelineView(.periodic(from: minute, by: showsSession ? 60 : 3600)) { context in
                let date = referenceDate ?? context.date
                let session = showsSession ? USWatchlistSession(at: date, regularOnly: usRegularOnly) : nil
                VStack(spacing: 0) {
                    if let session { usSessionBar(session) }
                    watchList(at: date, usSession: session)
                }
            }
        }
    }

    private func usSessionBar(_ session: USWatchlistSession) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(session.phase == .closed ? Color.secondary : Color.accentColor)
                .frame(width: 5, height: 5)
                .accessibilityHidden(true)
            Text(PulseLocalization.localizedString(session.phaseLabel))
                .font(.system(size: 11, weight: .medium))
            Spacer()
            Picker(PulseLocalization.localizedString("chart.usSession.title"), selection: $usRegularOnly) {
                Text(PulseLocalization.localizedString("watchlist.usSession.current")).tag(false)
                Text(PulseLocalization.localizedString("chart.usSession.regular")).tag(true)
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .fixedSize()
            .controlSize(.small)
        }
        .padding(.horizontal, 10)
        .frame(height: Self.usSessionBarHeight)
        .overlay(alignment: .bottom) { Divider() }
    }

    // MARK: - Floating chrome (header + search field)

    // MARK: Actions

    /// The share and more menus' contents, shared by both renderings of the action
    /// cluster below so the menus themselves are defined once.
    @ViewBuilder private var shareMenuContent: some View {
        Button {
            copyShareImage()
        } label: {
            Label(
                PulseLocalization.localizedString("action.copyAsImage"),
                systemImage: "photo"
            )
        }
        Button {
            copyShareText()
        } label: {
            Label(
                PulseLocalization.localizedString("action.copyAsText"),
                systemImage: "doc.text"
            )
        }
    }

    private var moreMenuContent: some View {
        ForEach(WatchlistMoreItem.allCases, id: \.self) { item in
            if item.hasDivider { Divider() }
            moreMenuItem(item, presented: false)
        }
    }

    @ViewBuilder
    private func moreMenuItem(_ item: WatchlistMoreItem, presented: Bool) -> some View {
        switch item {
        case .openWindow:
            Button {
                closeMoreMenu()
                openMainWindow()
            } label: {
                Label(PulseLocalization.localizedString("main.openWindow"), systemImage: "macwindow")
            }
        case .display:
            Menu {
                ForEach(WatchRowMetricMode.allCases, id: \.self) { mode in
                    Toggle(mode.displayName, isOn: moreMenuBinding(metricModeBinding(mode)))
                }
            } label: {
                moreSubmenuLabel("watchlist.menu.display", presented: presented)
            }
        case .sort:
            Menu {
                Toggle(PulseLocalization.localizedString("watchlist.sort.manual"),
                       isOn: moreMenuBinding(orderModeBinding(.manual)))
                Divider()
                ForEach(WatchlistSortOption.allCases) { option in
                    Toggle(option.title, isOn: moreMenuBinding(sortOptionBinding(option)))
                }
                Divider()
                Button {
                    closeMoreMenu()
                    beginAdjustingOrder()
                } label: {
                    Text(PulseLocalization.localizedString(
                        isReordering ? "watchlist.sort.adjustActive" : "watchlist.sort.adjust"
                    ))
                }
                .disabled(isReordering)
            } label: {
                moreSubmenuLabel("watchlist.menu.sort", presented: presented)
            }
        case .website:
            moreButton("action.openWebsite") { NSWorkspace.shared.open(PulseExternalLinks.website) }
        case .github:
            moreButton("action.openGitHub") { NSWorkspace.shared.open(PulseExternalLinks.github) }
        case .feedback:
            Menu {
                Button {
                    closeMoreMenu()
                    emailFeedback()
                } label: {
                    Text(PulseLocalization.localizedString("feedback.email", SupportLinks.supportEmail))
                }
                moreButton("feedback.copyDiagnostics") {
                    let copied = SupportDiagnostics.copyReport(appState: appState, host: host)
                    showShareFeedback(content: .diagnostics, isSuccess: copied)
                }
            } label: {
                moreSubmenuLabel("feedback.menu", presented: presented)
            }
        case .updates:
            moreButton("watchlist.menu.checkForUpdates") { softwareUpdate.checkForUpdates() }
                .badge(softwareUpdate.availableUpdate.map { Text($0.displayVersion) })
                .disabled(!softwareUpdate.isConfigured)
        case .settings:
            moreButton("settings.title") { route = .settings }
        case .quit:
            moreButton("action.quitPulse") { NSApplication.shared.terminate(nil) }
        }
    }

    private func moreButton(_ key: String, action: @escaping () -> Void) -> some View {
        Button(PulseLocalization.localizedString(key)) {
            closeMoreMenu()
            action()
        }
    }

    private func moreSubmenuLabel(_ key: String, presented: Bool) -> some View {
        Text(PulseLocalization.localizedString(key))
            .frame(maxWidth: presented ? .infinity : nil, alignment: .leading)
    }

    private func moreMenuBinding(_ binding: Binding<Bool>) -> Binding<Bool> {
        Binding(get: { binding.wrappedValue }, set: {
            binding.wrappedValue = $0
            closeMoreMenu()
        })
    }

    private func openMainWindow() {
        openWindow(id: MainWindow.id)
        MainWindow.activate()
    }

    private var usesExpandingMoreMenu: Bool {
        if #available(macOS 26, *) {
            return host == .menuBar && !reduceMotion && !reduceTransparency
        }
        return false
    }

    private func closeMoreMenu(restoringFocus: Bool = false) {
        guard showsMoreMenu else { return }
        withAnimation(.easeOut(duration: 0.18)) { showsMoreMenu = false }
        if restoringFocus { moreButtonFocused = true }
    }

    @available(macOS 26, *)
    private var expandedMoreMenu: some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(WatchlistMoreItem.allCases, id: \.self) { item in
                if item.hasDivider { Divider().padding(.vertical, 1) }
                moreMenuItem(item, presented: true)
                    .focusable(item != .updates || softwareUpdate.isConfigured)
                    .focusEffectDisabled()
                    .focused($focusedMoreItem, equals: item)
                    .background {
                        if focusedMoreItem == item {
                            RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.08))
                        }
                    }
            }
        }
        .font(.system(size: 12))
        .buttonStyle(WatchlistMenuRowStyle())
        .menuStyle(.borderlessButton)
        .padding(6)
    }

    private func moveMoreFocus(_ direction: MoveCommandDirection) {
        guard direction == .up || direction == .down else { return }
        let items = WatchlistMoreItem.allCases.filter { $0 != .updates || softwareUpdate.isConfigured }
        let step = direction == .up ? -1 : 1
        if let focusedMoreItem, let index = items.firstIndex(of: focusedMoreItem) {
            self.focusedMoreItem = items[(index + step + items.count) % items.count]
        } else {
            focusedMoreItem = direction == .up ? items.last : items.first
        }
    }

    @ViewBuilder
    private func moreMenuOverlay(anchor: Anchor<CGRect>?) -> some View {
        if #available(macOS 26, *), usesExpandingMoreMenu, let anchor {
            GeometryReader { geometry in
                if showsMoreMenu {
                    let trigger = geometry[anchor]
                    let width = min(236, geometry.size.width - 24)
                    ZStack(alignment: .topTrailing) {
                        Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture { closeMoreMenu(restoringFocus: true) }
                            .accessibilityHidden(true)

                        ViewThatFits(in: .vertical) {
                            expandedMoreMenu
                            ScrollView { expandedMoreMenu }
                        }
                        .frame(width: width)
                        .glassEffect(.regular, in: .rect(cornerRadius: 12))
                        .defaultFocus($focusedMoreItem, .openWindow)
                        .onAppear { focusedMoreItem = .openWindow }
                        .onKeyPress(.upArrow) {
                            moveMoreFocus(.up)
                            return .handled
                        }
                        .onKeyPress(.downArrow) {
                            moveMoreFocus(.down)
                            return .handled
                        }
                        .onKeyPress(.escape) {
                            closeMoreMenu(restoringFocus: true)
                            return .handled
                        }
                        .onExitCommand { closeMoreMenu(restoringFocus: true) }
                        .transition(.scale(scale: 0.16, anchor: .topTrailing).combined(with: .opacity))
                        .frame(maxHeight: max(0, geometry.size.height - trigger.maxY - 10), alignment: .top)
                        .padding(.top, trigger.maxY + 3)
                        .padding(.trailing, max(6, geometry.size.width - trigger.maxX))
                    }
                }
            }
        }
    }

    private var pinHelp: String {
        PulseLocalization.localizedString(isPinned ? "action.unpinWindow" : "action.pinWindow")
    }

    private var actionButtons: some View {
        HStack(spacing: 6) {
            WatchlistActionGroup {
                ClusterIcon(
                    systemName: "macwindow",
                    help: PulseLocalization.localizedString("main.openWindow"),
                    springs: true,
                    action: openMainWindow
                )
                ClusterIcon(systemName: "pin", help: pinHelp, isActive: isPinned, springs: true) {
                    togglePinnedWindow()
                }
                .popover(isPresented: tourBinding(.pin), arrowEdge: .bottom) {
                    tourBubble(.pin)
                }
            }
            WatchlistActionGroup {
                ClusterIcon(
                    systemName: "magnifyingglass",
                    help: PulseLocalization.localizedString("action.search"),
                    isActive: searchSession.isActive,
                    springs: true
                ) {
                    toggleSearch()
                }
                .disabled(isReordering)
                .opacity(isReordering ? 0.45 : 1)
                .popover(isPresented: tourBinding(.search), arrowEdge: .bottom) {
                    tourBubble(.search)
                }
                ClusterMenu(
                    systemName: "square.and.arrow.up",
                    help: PulseLocalization.localizedString("action.share")
                ) {
                    shareMenuContent
                }
                .disabled(appState.sharedWatchlist.items.isEmpty)
                .opacity(appState.sharedWatchlist.items.isEmpty ? 0.45 : 1)
                moreControl
            }
        }
        .frame(height: 26)
    }

    @ViewBuilder private var moreControl: some View {
        let help = PulseLocalization.localizedString("action.more")
        let hasUpdate = softwareUpdate.availableUpdate != nil
        if usesExpandingMoreMenu {
            ClusterIcon(systemName: "ellipsis.circle", help: help, isActive: showsMoreMenu,
                        springs: true, badge: hasUpdate) {
                if showsMoreMenu {
                    closeMoreMenu(restoringFocus: true)
                } else {
                    hostWindow?.makeKey()
                    withAnimation(.spring(duration: 0.32, bounce: 0.10)) { showsMoreMenu = true }
                }
            }
            .focused($moreButtonFocused)
            .anchorPreference(key: WatchlistMoreAnchor.self, value: .bounds) { $0 }
        } else {
            ClusterMenu(systemName: "ellipsis.circle", help: help, badge: hasUpdate) {
                moreMenuContent
            }
        }
    }

    /// The same actions for the pinned window's title bar, as plain toolbar controls.
    ///
    /// A toolbar already owns this treatment: it draws the container and the selected
    /// state for its items. Reusing `ClusterIcon` here nested its own tinted chip inside
    /// the system's, leaving two chips with mismatched corners.
    ///
    /// The pin is a plain button, not a lit toggle. While this window is up the pin is
    /// always "on", so any selected chrome — accent, primary, or secondary gray — would
    /// sit permanently in the title-bar corner and outweigh quieter neighbors. The
    /// window's existence is the on-state; the control only needs to offer unpin.
    /// Search stays a toggle: its accent chrome is brief.
    @ViewBuilder private var toolbarActions: some View {
        Button {
            togglePinnedWindow()
        } label: {
            Label(pinHelp, systemImage: "pin")
        }
        .help(pinHelp)
        .popover(isPresented: tourBinding(.pin), arrowEdge: .bottom) {
            tourBubble(.pin)
        }

        Toggle(isOn: Binding(get: { searchSession.isActive }, set: { _ in toggleSearch() })) {
            Label(PulseLocalization.localizedString("action.search"), systemImage: "magnifyingglass")
        }
        .toggleStyle(.button)
        .help(PulseLocalization.localizedString("action.search"))
        .disabled(isReordering)
        .popover(isPresented: tourBinding(.search), arrowEdge: .bottom) {
            tourBubble(.search)
        }

        Menu {
            shareMenuContent
        } label: {
            Label(
                PulseLocalization.localizedString("action.share"),
                systemImage: "square.and.arrow.up"
            )
        }
        .menuIndicator(.hidden)
        .help(PulseLocalization.localizedString("action.share"))
        .disabled(appState.sharedWatchlist.items.isEmpty)

        Menu {
            moreMenuContent
        } label: {
            Label(
                PulseLocalization.localizedString("action.more"),
                systemImage: "ellipsis.circle"
            )
        }
        .menuIndicator(.hidden)
        .help(PulseLocalization.localizedString("action.more"))
    }

    @ViewBuilder private var shareFeedbackOverlay: some View {
        if let shareFeedback {
            ShareFeedbackHUD(feedback: shareFeedback)
                .padding(.trailing, host == .pinnedWindow ? 0 : 62)
                .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .trailing)))
                .allowsHitTesting(false)
        }
    }

    private var chrome: some View {
        VStack(spacing: 7) {
            // The pinned window has a title bar of its own; its actions move up into it
            // rather than repeating a brand row underneath.
            if host == .menuBar {
                HStack(spacing: 8) {
                    PulseWaveformMark(primaryColor: .accentColor)
                        .frame(width: 15, height: 11.5)
                        .frame(width: 17, height: 13, alignment: .trailing)
                        .accessibilityHidden(true)
                    // Keep the development suffix supplied by the bundle.
                    Text(AppBrand.displayName)
                        .font(.system(size: 12.5, weight: .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    Spacer(minLength: 4)
                    actionButtons
                        .fixedSize()
                }
                .overlay(alignment: .trailing) {
                    shareFeedbackOverlay
                }
            }
            HStack(spacing: 6) {
                WatchlistGroupBar(isDisabled: isReordering, showsSelection: !appState.intradayT.isVisible,
                                  usesGlass: host == .menuBar, onSelect: selectGroup)
                    .frame(maxWidth: .infinity)
                Divider().frame(height: 15)
                Button {
                    exitSearch()
                    appState.intradayT.isVisible = true
                    if isTourHost { appState.onboarding.pauseTour() }
                } label: {
                    Text(MainWorkspacePage.copy("做 T", "T Board"))
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(appState.intradayT.isVisible ? Color.accentColor : Color.secondary)
                        .padding(.horizontal, 8)
                        .frame(height: 22)
                        .background(appState.intradayT.isVisible ? Color.accentColor.opacity(0.13) : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 6))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.pressable)
                .accessibilityAddTraits(appState.intradayT.isVisible ? .isSelected : [])
                .disabled(isReordering)
                .fixedSize()
            }
            if searchSession.isActive {
                searchField
            }
        }
        .overlay(alignment: .topTrailing) {
            // The panel hangs this off its header row. With the pinned window's actions
            // up in the title bar, the copy confirmation lands just under them instead.
            if host == .pinnedWindow {
                shareFeedbackOverlay
            }
        }
        .padding(.horizontal, 12)
        // The system title bar already supplies separation below its controls.
        // Keep the pinned surface compact instead of stacking the panel's full
        // top inset on top of that built-in spacing.
        .padding(.top, host == .pinnedWindow ? 5 : 10)
        .padding(.bottom, 7)
        .animation(.snappy(duration: 0.18), value: searchSession.isActive)
        .background {
            // Standard find shortcut; keeps working while the button itself is hidden chrome.
            Button("", action: activateSearch)
                .keyboardShortcut("f", modifiers: .command)
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
        .background {
            HostWindowReader { hostWindow = $0 }
        }
        // Keep the list's toolbar skeleton mounted while a child page covers it.
        // The list itself stays mounted to preserve scroll position; removing its
        // toolbar at route change would also remove 20pt of safe area and make the
        // outgoing list jump upward before its horizontal exit begins.
        .toolbar {
            if host == .pinnedWindow {
                FlexibleToolbarSpacer()
                if route == .list {
                    ToolbarItemGroup(placement: .primaryAction) {
                        toolbarActions
                    }
                }
            }
        }
    }

    /// Pinned state is a property of the app, not of the surface reading it: the panel
    /// opened while the window is already up shows the same "unpin" affordance rather
    /// than a pin that would do nothing.
    private var isPinned: Bool { appState.settings.pinnedWindowVisible }

    /// Pinning hands the watchlist over to the floating window: park it where the panel
    /// stands so it reads as detaching in place, open it, bring the app forward (an
    /// accessory app is not frontmost, so the window would otherwise surface behind
    /// whatever the user was in), then close the panel, which does not dismiss itself
    /// for a click inside its own bounds. Unpinning closes the window from either
    /// surface; the menu bar icon always brings the watchlist back.
    private func togglePinnedWindow() {
        // Clicking the pin while its tip points at it is the tip followed:
        // retire it instead of re-offering on the next visit.
        if appState.onboarding.activeTourStep == .pin {
            appState.onboarding.endTour()
        }
        guard !isPinned else {
            dismissWindow(id: PinnedWindow.id)
            return
        }
        if let panel = hostWindow {
            PinnedWindow.pendingTopLeft = CGPoint(x: panel.frame.minX, y: panel.frame.maxY)
        }
        openWindow(id: PinnedWindow.id)
        PinnedWindow.activate()
        hostWindow?.close()
    }

    // MARK: - Onboarding tour

    /// Both hosts render the same shared tour, but only one carries it at a
    /// time: the pinned window when it is up, else the menu bar panel.
    private var isTourHost: Bool {
        host == .pinnedWindow || !appState.settings.pinnedWindowVisible
    }

    private func tourBinding(_ step: OnboardingState.TourStep) -> Binding<Bool> {
        Binding(
            // Gated on the list route: while a child page covers this view its
            // anchors are off screen, and the pin stop set up from the detail
            // page must wait for the trip back.
            get: { isTourHost && route == .list && appState.onboarding.activeTourStep == step },
            set: { presented in
                // Interactive dismissal is disabled; this fires for lifecycle
                // teardown (host closing under an open bubble). Pause, not skip.
                if !presented, appState.onboarding.activeTourStep == step {
                    appState.onboarding.pauseTour()
                }
            }
        )
    }

    private func tourBubble(_ step: OnboardingState.TourStep) -> OnboardingTourBubble {
        let key = switch step {
        case .search:
            "onboarding.tour.search"
        case .detail:
            "onboarding.tour.detail"
        case .kline:
            // Anchored in DetailView; listed here only for exhaustiveness.
            "onboarding.tour.kline"
        case .pin:
            // The same control, opposite meanings: the window's pin tucks Pulse
            // away, the panel's pin breaks it out.
            host == .pinnedWindow ? "onboarding.tour.pin.window" : "onboarding.tour.pin.panel"
        }
        return OnboardingTourBubble(
            step: step,
            text: PulseLocalization.localizedString(key),
            onAdvance: tourAdvanceAction(step)
        )
    }

    /// Next on an action step performs the taught action itself; the step then
    /// completes through the same observers as a manual click. The bubble is
    /// retired first and the action follows a beat later: overlapping the
    /// popover's dismissal with a page transition reads as two unrelated
    /// animations fighting, where the ordinary navigation has only one.
    private func tourAdvanceAction(_ step: OnboardingState.TourStep) -> (() -> Void)? {
        switch step {
        case .search:
            {
                appState.onboarding.completeStep(.search)
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(180))
                    activateSearch()
                }
            }
        case .detail:
            {
                appState.onboarding.completeStep(.detail)
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(180))
                    if let first = appState.sharedWatchlist.items.first {
                        route = .detail(first.symbol)
                    }
                }
            }
        case .kline, .pin:
            nil
        }
    }

    /// The pending stop's anchor must be on this page: the search step lives on
    /// the empty state, detail and pin on a populated list, and share not here
    /// at all — the detail page offers that one itself.
    private var tourAnchorAvailable: Bool {
        switch appState.onboarding.tourResumeStep {
        case .search:
            appState.sharedWatchlist.items.isEmpty
        case .detail, .pin:
            !appState.sharedWatchlist.items.isEmpty
        case .kline:
            false
        }
    }

    /// Starts (or resumes) the tour while the list is the quiet foreground:
    /// no search, no reorder, no pushed page, and the next stop's anchor visible.
    private func maybeStartTour() {
        guard isTourHost,
              appState.onboarding.tourAvailable,
              appState.onboarding.activeTourStep == nil,
              tourAnchorAvailable,
              !searchSession.isActive,
              !appState.intradayT.isVisible,
              !isReordering,
              route == .list else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(0.8))
            guard isTourHost,
                  appState.onboarding.tourAvailable,
                  appState.onboarding.activeTourStep == nil,
                  tourAnchorAvailable,
                  !searchSession.isActive,
                  !appState.intradayT.isVisible,
                  !isReordering,
                  route == .list else { return }
            appState.onboarding.beginTourIfNeeded()
        }
    }

    private func activateSearch() {
        guard !isReordering else { return }
        searchSession.isActive = true
        focusSearchField()
    }

    private func focusSearchField() {
        Task { @MainActor in
            // The field is inserted conditionally. Let SwiftUI finish that update
            // before asking it to become the first responder.
            await Task.yield()
            guard searchSession.isActive else { return }
            searchFieldFocused = true
        }
    }

    private func toggleSearch() {
        if searchSession.isActive {
            exitSearch()
        } else {
            activateSearch()
        }
    }

    private func exitSearch() {
        searchSession.text = ""
        searchSession.isActive = false
        searchFieldFocused = false
    }

    private func selectGroup(_ id: UUID) {
        if appState.intradayT.isVisible {
            appState.intradayT.isVisible = false
            exitSearch()
            maybeStartTour()
        }
        guard appState.sharedWatchlist.selectedGroupID != id else { return }
        exitSearch()
        isReordering = false

        // Switching tags is a high-frequency navigation action. Apply the final
        // list state in one non-animated transaction so rows do not look as if
        // they were individually inserted, removed, and sorted.
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            appState.sharedWatchlist.selectGroup(id)
            if listOrderMode == WatchlistOrderMode.manual.rawValue {
                _ = appState.sharedWatchlist.restoreManualOrder()
                enforcePinnedOrder()
            } else if let option = WatchlistSortOption(rawValue: listSortOption) {
                applySort(option, animated: false)
            }
        }
    }

    /// The column width to lay rows out with: the recorded high-water mark
    /// when it belongs to this list and mode, otherwise the fresh measurement.
    private func stableMetricColumnWidth(for measurement: MetricColumnMeasurement) -> CGFloat {
        guard let mark = metricColumnHighWater,
              mark.mode == measurement.mode, mark.symbols == measurement.symbols else {
            return measurement.width
        }
        return max(mark.width, measurement.width)
    }

    /// Advances the high-water mark, or restarts it when the list or mode
    /// changed. Called from `onChange` so state never mutates mid-render.
    private func recordMetricColumn(_ measurement: MetricColumnMeasurement) {
        if let mark = metricColumnHighWater,
           mark.mode == measurement.mode, mark.symbols == measurement.symbols {
            guard measurement.width > mark.width else { return }
        }
        metricColumnHighWater = measurement
    }

    private func watchRowMetricColumnWidth(for items: [WatchItem], usSession: USWatchlistSession?) -> CGFloat {
        let mode = appState.settings.watchRowMetricMode
        let widths = items.map { item -> CGFloat in
            let rawQuote = appState.market.quote(for: item.symbol)
            let session = appState.isIndex(item.symbol) ? nil : usSession
            let selection = session?.display(rawQuote)
            let quote = selection == nil ? rawQuote : selection?.quote
            let metrics = quote.flatMap { PositionMetrics(item: item, quote: $0) }
            let display = WatchRow.metricDisplay(
                selection: selection,
                quote: quote,
                metrics: metrics,
                mode: mode,
                item: item,
                palette: appState.palette,
                basis: appState.settings.positionCostBasis,
                records: appState.sharedWatchlist.records(for: item.symbol)
            )
            let priceText = quote.map { PriceFormatter.price($0.price, market: item.symbol.market) } ?? "—"
            let sessionLabel = appState.isIndex(item.symbol) || session != nil
                ? nil
                : quote?.marketState?.extendedSessionLabel
            return WatchRowColumnLayout.metricWidth(
                priceText: priceText,
                metricText: display.text,
                sessionLabel: sessionLabel,
                presentation: .popover
            )
        }
        return widths.max() ?? 52
    }

    private var watchRowTitleColumnWidth: CGFloat {
        let widths = displayedItems().map { item in
            WatchRowColumnLayout.titleWidth(
                name: item.resolvedDisplayName,
                symbolCode: item.symbol.displayCode,
                marketName: item.symbol.market.displayName,
                presentation: .popover,
                trailingAccessoryWidth: appState.sharedWatchlist.isPinned(item.symbol) ? 11 : 0
            )
        }
        return widths.max() ?? 48
    }

    private func automaticSortValue(usSession: USWatchlistSession?) -> ((WatchItem) -> Double?)? {
        guard listOrderMode == WatchlistOrderMode.automatic.rawValue,
              let option = WatchlistSortOption(rawValue: listSortOption) else { return nil }
        return { item in
            guard let usSession, !appState.isIndex(item.symbol) else {
                return WatchlistDisplayOrder.value(for: item, option: option, appState: appState)
            }
            let selected = usSession.display(appState.market.quote(for: item.symbol))
            guard !selected.showsFallback, let quote = selected.quote,
                  selected.hasChange || (option != .changePercent && option != .todayPnL) else { return nil }
            return WatchlistDisplayOrder.value(for: item, option: option, appState: appState, quote: quote)
        }
    }

    private func displayedItems(at date: Date = .now, usSession: USWatchlistSession? = nil) -> [WatchItem] {
        if isReordering, let reorderSymbols {
            let base = appState.sharedWatchlist.items
            let bySymbol = Dictionary(uniqueKeysWithValues: base.map { ($0.symbol, $0) })
            let staged = Set(reorderSymbols)
            return reorderSymbols.compactMap { bySymbol[$0] } + base.filter { !staged.contains($0.symbol) }
        }
        return WatchlistDisplayOrder.items(
            from: appState.sharedWatchlist,
            prioritizeOpenMarkets: appState.settings.prioritizeOpenMarkets,
            at: date,
            bypass: isReordering,
            sortValue: automaticSortValue(usSession: usSession ?? (appState.showsUSWatchlistSessionControls
                ? USWatchlistSession(at: date, regularOnly: usRegularOnly) : nil))
        )
    }

    /// Health line with the manual-refresh button beside it. With per-provider cadences and
    /// push updates there is no single "refreshed at" moment anymore, so the line carries
    /// health only: a status dot, plus the fallback notice when a source is failing.
    private var footer: some View {
        HStack(spacing: 5) {
            if isReordering {
                Text(PulseLocalization.localizedString("status.reorderHint"))
            } else {
                Circle()
                    .fill(footerShowsFallback ? .orange : Color.green.opacity(0.8))
                    .frame(width: 6, height: 6)
                if footerShowsFallback {
                    Text(PulseLocalization.localizedString("status.providerFallback"))
                } else if appState.liveStreaming {
                    Text(PulseLocalization.localizedString("status.streaming"))
                } else {
                    Text(PulseLocalization.localizedString("status.healthy"))
                }
                Button {
                    PulseTelemetry.signal(.manualRefreshRequested)
                    appState.engine.poke()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(refreshHovering ? .primary : .secondary)
                        .frame(width: 16, height: 16)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(refreshHovering ? Color.primary.opacity(0.08) : .clear)
                        )
                }
                .buttonStyle(.pressable)
                .onHover { refreshHovering = $0 }
                .help(PulseLocalization.localizedString("action.refreshNow"))
            }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .frame(height: 22)
        .padding(.leading, 12)
        .padding(.bottom, 4)
    }

    private var bottomBar: some View {
        HStack {
            footer
            Spacer()
            if isReordering {
                Button {
                    withAnimation(.snappy(duration: 0.25)) { isReordering = false }
                } label: {
                    Label(PulseLocalization.localizedString("action.done"), systemImage: "checkmark")
                        .font(.system(size: 11, weight: .semibold))
                }
                .prominentButtonStyle()
                .controlSize(.small)
                .padding(.trailing, 12)
                .padding(.bottom, 4)
            } else if appState.intradayT.isVisible {
                if let quote = tBoardQuoteSymbols.compactMap({ appState.market.quote(for: $0) }).max(by: { $0.timestamp < $1.timestamp }) {
                    Text(appState.quoteMarketTimeText(for: quote))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.trailing, 12)
                        .padding(.bottom, 4)
                }
            } else {
                planEntryChip
            }
        }
    }

    /// The trade-plan overview lives here rather than in the header's action
    /// cluster or a strip under the group bar.
    ///
    /// This row is already the status line — the market's health is a couple of
    /// points to the left — and a plan coming into range is the same kind of
    /// fact. It also costs nothing: the list is `110 + 48 per row` against a
    /// 600pt cap, so a strip of its own would have taken a row off every
    /// watchlist already at ten instruments. The header cluster was the other
    /// candidate, and a fifth glyph beside the pin would still have had to say
    /// how many plans were in range, which is the only part worth knowing.
    ///
    /// It is always present — never appearing and disappearing — so the list
    /// below it never shifts by a row, and the target glyph gains a lit chip
    /// once something is in range. That is the whole "notice without opening
    /// the app" story, with no notification permission involved.
    private var planEntryChip: some View {
        let summary = TradePlanOverview.summary(
            appState.watchlist.tradePlanEntries,
            currentPrice: { appState.market.quote(for: $0)?.price }
        )
        let isLit = summary.reached > 0
        return Button {
            route = .planList
        } label: {
            HStack(spacing: 4) {
                Image(systemName: isLit ? "target" : "scope")
                    .font(.system(size: 9, weight: .medium))
                Text(planEntryLabel(summary))
                    .font(.system(size: 10, weight: isLit ? .semibold : .regular))
            }
            // The accent rather than the up/down colours: this badge speaks for
            // plans across several instruments at once, and a buy plan arriving
            // in range means the price *fell* — painting that red would read as
            // a gain. The row-level bar on the overview page keeps the
            // direction colour, because there a single plan owns the row.
            .foregroundStyle(isLit ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
            .padding(.horizontal, 6)
            .frame(height: 22)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(isLit ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.05))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .help(PulseLocalization.localizedString("plan.entry.help"))
        .padding(.trailing, 12)
        .padding(.bottom, 4)
    }

    /// Counts every plan rather than only the live ones, so this badge and the
    /// overview header can never print different totals for the same watchlist.
    /// The header is where the live/settled split gets explained.
    private func planEntryLabel(_ summary: TradePlanOverview.Summary) -> String {
        if summary.total == 0 {
            return PulseLocalization.localizedString("plan.entry.empty")
        }
        if summary.reached > 0 {
            return PulseLocalization.localizedString(
                "plan.entry.reached", summary.total, summary.reached
            )
        }
        return PulseLocalization.localizedString("plan.entry.waiting", summary.total)
    }

    private var footerShowsFallback: Bool {
        if appState.market.lastError != nil || !appState.market.candleErrors.isEmpty { return true }
        guard appState.longbridgeConfigured,
              appState.isProviderEnabled(LongbridgeProvider.providerID) else { return false }
        if case .failed = appState.longbridgeConnectionStatus { return true }
        return false
    }

    @MainActor
    private func copyShareImage() {
        do {
            let snapshot = WatchlistShareSnapshot(appState: appState)
            let palette = ChangePalette(redUp: snapshot.redUp)
            let card = PulseShareCard(
                ambientColor: snapshot.ambientChange.map(palette.color(for:))
            ) {
                WatchlistShareContent(snapshot: snapshot)
            }
            let artifact = try ShareImageRenderer.render(
                card,
                configuration: .watchlistSquare(
                    height: snapshot.preferredImageHeight,
                    colorScheme: colorScheme,
                    locale: appState.settings.locale
                )
            )
            try ClipboardImageExporter.write(artifact)
            showShareFeedback(content: .image, isSuccess: true)
        } catch {
            showShareFeedback(content: .image, isSuccess: false)
        }
    }

    @MainActor
    private func copyShareText() {
        do {
            let snapshot = WatchlistTextSnapshot(appState: appState)
            try ClipboardTextExporter.write(snapshot.renderedText())
            showShareFeedback(content: .text, isSuccess: true)
        } catch {
            showShareFeedback(content: .text, isSuccess: false)
        }
    }

    @MainActor
    private func emailFeedback() {
        switch SupportDiagnostics.emailReport(appState: appState, host: host) {
        case .drafted: break
        case .copiedInstead: showShareFeedback(content: .emailFallback, isSuccess: true)
        case .failed: showShareFeedback(content: .emailFallback, isSuccess: false)
        }
    }

    @MainActor
    private func showShareFeedback(content: ShareFeedback.Content, isSuccess: Bool) {
        let feedback = ShareFeedback(content: content, isSuccess: isSuccess)
        withAnimation(.snappy(duration: 0.2)) {
            shareFeedback = feedback
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(isSuccess ? 1.5 : 3))
            guard shareFeedback?.id == feedback.id else { return }
            withAnimation(.snappy(duration: 0.2)) {
                shareFeedback = nil
            }
        }
    }

    // MARK: - Search

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            TextField(PulseLocalization.localizedString("search.placeholder"), text: $searchSession.text)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .focused($searchFieldFocused)
                // Two-stage escape, matching NSSearchField: clear the query first,
                // then collapse back to the list (a further Esc closes the popover).
                .onExitCommand {
                    if searchSession.text.isEmpty {
                        exitSearch()
                    } else {
                        searchSession.text = ""
                    }
                }
                .onAppear { focusSearchField() }
            if isSearching {
                ProgressView().controlSize(.mini)
            } else if !searchSession.text.isEmpty {
                Button {
                    searchSession.text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.pressable)
            }
        }
        .padding(.horizontal, 9)
        .frame(height: 26)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(.separator.opacity(0.35), lineWidth: 0.5)
        }
        .disabled(isReordering)
        .opacity(isReordering ? 0.45 : 1)
        .task(id: searchSession.text) {
            let query = normalizedSearchQuery(searchSession.text)
            guard shouldRunSearch(for: query) else {
                isSearching = false
                searchResults = []
                searchError = nil
                completedSearchQuery = nil
                return
            }
            let cacheKey = normalizedSearchCacheKey(query)
            if let cached = searchSession.cache[cacheKey] {
                isSearching = false
                searchResults = cached
                searchError = nil
                completedSearchQuery = query
                return
            }
            isSearching = true
            searchResults = []
            searchError = nil
            completedSearchQuery = nil
            defer {
                if query == normalizedSearchQuery(searchSession.text) {
                    isSearching = false
                }
            }
            do {
                try await Task.sleep(for: .milliseconds(350))
                try Task.checkCancellation()
                let results = try await appState.search(query)
                try Task.checkCancellation()
                guard query == normalizedSearchQuery(searchSession.text) else { return }
                // Never make a transient all-source failure sticky for the lifetime
                // of the popover. Successful results remain instant on repeat search.
                if !results.isEmpty {
                    searchSession.cache[cacheKey] = results
                }
                searchResults = results
                searchError = nil
                completedSearchQuery = query
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, query == normalizedSearchQuery(searchSession.text) else { return }
                searchResults = []
                searchError = shortErrorText(error)
                completedSearchQuery = query
            }
        }
    }

    private var searchList: some View {
        ScrollView {
            LazyVStack(spacing: 1) {
                ForEach(searchResults) { info in
                    SearchResultRow(
                        info: info,
                        onOpen: { openSearchResult(info) },
                        onAdd: { addSearchResult(info) },
                        onRemove: { removeSearchResult(info) }
                    )
                }
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 4)
        }
        .scrollIndicators(.never, axes: .vertical)
        .softScrollEdgeEffect(for: .vertical)
        .overlay {
            switch searchTerminalState {
            case .failure(let searchError):
                VStack(spacing: 6) {
                    Image(systemName: "wifi.exclamationmark")
                        .font(.system(size: 22))
                        .foregroundStyle(.orange)
                    Text(PulseLocalization.localizedString("search.failed")).font(.callout)
                    Text(searchError)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                }
                .transition(.opacity)
            case .noResults:
                Text(PulseLocalization.localizedString("search.noResults"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .transition(.opacity)
            case .none:
                EmptyView()
            }
        }
        .animation(.easeOut(duration: 0.15), value: searchTerminalState)
    }

    /// Search is active but nothing is typed yet: recent queries first (when any),
    /// then curated popular symbols as one-click starting points.
    private var searchEmptyPanel: some View {
        let queries = appState.settings.recentSearchQueries
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if !queries.isEmpty {
                    HStack {
                        Text(PulseLocalization.localizedString("search.recent.title"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button(PulseLocalization.localizedString("search.recent.clear")) {
                            appState.settings.clearRecentSearches()
                        }
                        .buttonStyle(.plain)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 10)
                    .padding(.bottom, 8)

                    ChipFlowLayout(spacing: 6) {
                        ForEach(queries, id: \.self) { query in
                            SearchChip(label: query) {
                                // Re-recording moves the query back to the front of the list
                                appState.settings.recordRecentSearch(query)
                                searchSession.text = query
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                }

                Text(PulseLocalization.localizedString("search.hot.title"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
                    .padding(.top, queries.isEmpty ? 10 : 16)
                    .padding(.bottom, 8)

                ChipFlowLayout(spacing: 6) {
                    ForEach(hotSymbols) { hot in
                        SearchChip(label: hot.localizedName(isChinese: usesChineseNames)) {
                            // Tapping a suggestion is itself a deliberate search
                            let query = hot.query(isChinese: usesChineseNames)
                            appState.settings.recordRecentSearch(query)
                            searchSession.text = query
                        }
                    }
                }
                .padding(.horizontal, 14)
            }
            .padding(.bottom, 8)
        }
        .scrollIndicators(.never, axes: .vertical)
    }

    private var usesChineseNames: Bool {
        appState.settings.locale.language.languageCode?.identifier == "zh"
    }

    /// Curated starting points, not live rankings: familiar names across the
    /// markets Pulse covers, so an empty panel is never a dead end.
    private var hotSymbols: [HotSymbol] {
        [
            HotSymbol(code: "AAPL", zhName: "苹果", enName: "Apple", zhQuery: "AAPL"),
            HotSymbol(code: "NVDA", zhName: "英伟达", enName: "NVIDIA", zhQuery: "NVDA"),
            HotSymbol(code: "TSLA", zhName: "特斯拉", enName: "Tesla", zhQuery: "TSLA"),
            HotSymbol(code: "SPY", zhName: "标普500 ETF", enName: "S&P 500 ETF", zhQuery: "SPY"),
            HotSymbol(code: "00700", zhName: "腾讯控股", enName: "Tencent", zhQuery: "腾讯", enQuery: "Tencent"),
            HotSymbol(code: "09988", zhName: "阿里巴巴", enName: "Alibaba", zhQuery: "阿里巴巴", enQuery: "Alibaba"),
            HotSymbol(code: "600519", zhName: "贵州茅台", enName: "Kweichow Moutai", enQuery: "600519"),
            HotSymbol(code: "BTC", zhName: "比特币", enName: "Bitcoin", zhQuery: "BTC"),
        ]
    }

    private var searchTerminalState: SearchTerminalState {
        let query = normalizedSearchQuery(searchSession.text)
        guard completedSearchQuery == query, shouldRunSearch(for: query) else {
            return .none
        }
        if let searchError { return .failure(searchError) }
        if searchResults.isEmpty { return .noResults }
        return .none
    }

    private func normalizedSearchQuery(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func normalizedSearchCacheKey(_ query: String) -> String {
        query.lowercased()
    }

    private func shouldRunSearch(for query: String) -> Bool {
        !query.isEmpty
    }

    /// Opens the quote page without adding; the search session survives at the
    /// popover root, so backing out lands on the same results.
    private func openSearchResult(_ info: SymbolInfo) {
        appState.settings.recordRecentSearch(normalizedSearchQuery(searchSession.text))
        route = .detail(info.symbol)
    }

    private func addSearchResult(_ info: SymbolInfo) {
        let queryAtAddition = normalizedSearchQuery(searchSession.text)
        appState.settings.recordRecentSearch(queryAtAddition)
        appState.sharedWatchlist.add(info)
        appState.engine.poke()

        // Keep the result visible just long enough for its plus icon to become a
        // checkmark, then return to the selected list.
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            guard normalizedSearchQuery(searchSession.text) == queryAtAddition else { return }
            exitSearch()
        }
    }

    /// Unlike adding, removal stays on the results so the user can keep curating.
    private func removeSearchResult(_ info: SymbolInfo) {
        appState.sharedWatchlist.remove(info.symbol)
    }

    private func shortErrorText(_ error: any Error) -> String {
        if let providerError = error as? ProviderError {
            return switch providerError {
            case .network(let detail): PulseLocalization.localizedString("error.network", detail)
            case .rateLimited: PulseLocalization.localizedString("error.rateLimited")
            case .clientError(_, let detail): PulseLocalization.localizedString("error.client", detail)
            case .badResponse(let detail): detail
            case .sourceRefused: PulseLocalization.localizedString("error.sourceRefused")
            case .unsupported: PulseLocalization.localizedString("error.unsupported")
            case .symbolNotFound: PulseLocalization.localizedString("error.symbolNotFound")
            }
        }
        return error.localizedDescription
    }

    // MARK: - Watchlist

    @State private var emptyStateShown = false

    /// First-run is the one rare moment that earns an entrance: icon and text
    /// fade up with a short stagger. Reduced motion drops the offset, keeps the fade.
    private var emptyState: some View {
        let shouldAnimateEntrance = appState.sharedWatchlist.isEmpty
        return VStack(spacing: 10) {
            Spacer()
            Image(systemName: "chart.line.uptrend.xyaxis")
                .font(.system(size: 34))
                .foregroundStyle(.quaternary)
                .opacity(shouldAnimateEntrance ? (emptyStateShown ? 1 : 0) : 1)
                .offset(y: shouldAnimateEntrance && !emptyStateShown && !reduceMotion ? 6 : 0)
                .animation(
                    shouldAnimateEntrance ? .snappy(duration: 0.35) : nil,
                    value: emptyStateShown
                )
            Text(PulseLocalization.localizedString("empty.watchlist"))
                .font(.callout)
                .foregroundStyle(.secondary)
                .opacity(shouldAnimateEntrance ? (emptyStateShown ? 1 : 0) : 1)
                .offset(y: shouldAnimateEntrance && !emptyStateShown && !reduceMotion ? 6 : 0)
                .animation(
                    shouldAnimateEntrance ? .snappy(duration: 0.35).delay(0.06) : nil,
                    value: emptyStateShown
                )
            // The hint made clickable: same action as the magnifying glass above, so
            // the first add teaches where search lives without leaving this screen.
            Button {
                activateSearch()
            } label: {
                Label(
                    PulseLocalization.localizedString("empty.searchButton"),
                    systemImage: "magnifyingglass"
                )
                .font(.system(size: 12, weight: .semibold))
            }
        .prominentButtonStyle()
            .padding(.top, 6)
            .opacity(shouldAnimateEntrance ? (emptyStateShown ? 1 : 0) : 1)
            .offset(y: shouldAnimateEntrance && !emptyStateShown && !reduceMotion ? 6 : 0)
            .animation(
                shouldAnimateEntrance ? .snappy(duration: 0.35).delay(0.12) : nil,
                value: emptyStateShown
            )
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .onAppear { emptyStateShown = true }
        .onDisappear { emptyStateShown = false }
    }

    /// One scroll container for both modes, a plain stack rather than a List on
    /// purpose. List bridges to NSTableView, which draws an accent-colored ring around
    /// a row while its context menu is up, and whose AppKit drag session never lands in
    /// the MenuBarExtra panel on macOS 26. Nothing here needs either: rows carry their
    /// own hover treatment, and reordering is a SwiftUI gesture.
    private func watchList(at date: Date, usSession: USWatchlistSession?) -> some View {
        let items = displayedItems(at: date, usSession: usSession)
        let titleColumnWidth = watchRowTitleColumnWidth
        let measurement = MetricColumnMeasurement(
            mode: appState.settings.watchRowMetricMode,
            symbols: Set(items.map(\.symbol)),
            width: watchRowMetricColumnWidth(for: items, usSession: usSession)
        )
        let metricColumnWidth = stableMetricColumnWidth(for: measurement)
        // One switch decides the whole group: every row on this list either shares
        // the reference clock or keeps its own, never a mix, or two rows would
        // claim the same x means different things.
        let sharedAxis = appState.sharedWatchlist.isChinaAligned(appState.sharedWatchlist.selectedGroupID)
            && items.contains(where: { IntradaySharedAxis.supports($0.symbol.market) })
            ? IntradaySharedAxis(markets: (appState.sharedWatchlist.selectedGroup?.symbols ?? []).map(\.market), referenceDate: date)
            : nil
        return ScrollView {
            LazyVStack(spacing: 0) {
                if let sharedAxis {
                    IntradayAxisRuler(axis: sharedAxis)
                        .padding(.leading, 8 + titleColumnWidth + 8)
                        .padding(.trailing, 8 + metricColumnWidth + 8 + (isReordering ? 32 : 0))
                        .help("北京时间；阴影为 A 股午休，韩国仍连续交易")
                }
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    let isDragging = reorderDrag?.originIndex == index
                    let session = appState.isIndex(item.symbol) ? nil : usSession
                    WatchRow(
                        item: item,
                        titleColumnWidth: titleColumnWidth,
                        metricColumnWidth: metricColumnWidth,
                        isPinned: appState.sharedWatchlist.isPinned(item.symbol),
                        isReordering: isReordering,
                        sharedAxis: sharedAxis,
                        usSession: session
                    ) {
                        route = .detail(item.symbol, usScope: session?.scope == .overnight ? .overnight : nil)
                    }
                    // The detail stop anchors on the first row: one bubble, not one per row.
                    .popover(
                        isPresented: item.symbol == items.first?.symbol
                            ? tourBinding(.detail)
                            : .constant(false),
                        arrowEdge: .bottom
                    ) {
                        tourBubble(.detail)
                    }
                    .contextMenu {
                        if !isReordering {
                            Toggle(
                                PulseLocalization.localizedString("watchlist.sort.pinToTop"),
                                isOn: pinnedBinding(item.symbol)
                            )
                            Divider()
                            Button(PulseLocalization.localizedString("action.pinToMenuBar")) {
                                appState.settings.primarySymbol = item.symbol
                                appState.settings.menuBarMode = .single
                                appState.settings.showPriceInMenuBar = true
                            }
                            if item.supportsPosition {
                                Button(PulseLocalization.localizedString("action.editPosition")) {
                                    if appState.watchlist.item(for: item.symbol) == nil {
                                        _ = appState.watchlist.materializeItem(SymbolInfo(
                                            symbol: item.symbol, name: item.resolvedDisplayName,
                                            type: item.resolvedInstrumentType ?? .equity
                                        ))
                                    }
                                    route = .position(item.symbol, .list)
                                }
                            }
                            if appState.intradayT.security(for: item) != nil {
                                Button(MainWorkspacePage.copy("加入做 T", "Add to T Board")) {
                                    appState.intradayT.open(item.symbol, account: appState.watchlist.activeBrokerageAccountID)
                                    if isTourHost { appState.onboarding.pauseTour() }
                                }
                            }
                            Menu(PulseLocalization.localizedString("watchlist.group.membership")) {
                                ForEach(appState.sharedWatchlist.groups) { group in
                                    // Toggle renders as a native checkmark menu
                                    // item; a Label's icon does not survive menu
                                    // rendering on macOS.
                                    Toggle(group.name, isOn: membershipBinding(item.symbol, group.id))
                                }
                            }
                            Divider()
                            Button(PulseLocalization.localizedString("watchlist.sort.adjust")) {
                                beginAdjustingOrder()
                            }
                            if let currentGroup = appState.sharedWatchlist.selectedGroup {
                                Divider()
                                Button(
                                    PulseLocalization.localizedString(
                                        "watchlist.group.removeCurrent",
                                        currentGroup.name
                                    ),
                                    role: .destructive
                                ) {
                                    withAnimation(.snappy(duration: 0.22)) {
                                        appState.sharedWatchlist.setMembership(
                                            item.symbol,
                                            in: currentGroup.id,
                                            included: false
                                        )
                                    }
                                }
                            }
                        }
                    }
                    .offset(y: reorderOffset(for: index))
                    .zIndex(isDragging ? 1 : 0)
                    .shadow(color: .black.opacity(isDragging ? 0.18 : 0), radius: 6, y: 2)
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        proxy.size.height
                    } action: { height in
                        if index == 0, height > 0 { reorderRowHeight = height }
                    }
                    .gesture(
                        reorderGesture(index: index, item: item, itemCount: items.count),
                        isEnabled: isReordering
                    )
                }
            }
            // Inset 4 + the row's internal 8pt padding puts row content on the same 12pt grid as the chrome
            .padding(.horizontal, 4)
        }
        .background {
            ReorderPointerMonitor(enabled: isReordering)
        }
        // A persistent AppKit scroller becomes a heavy dark rail in this compact
        // glass popover. The system soft edge effect communicates overflow instead.
        .scrollIndicators(.never, axes: .vertical)
        .softScrollEdgeEffect(for: .vertical)
        .animation(.snappy(duration: 0.16), value: items.map(\.symbol))
        .onChange(of: isReordering) { _, active in
            if !active { reorderDrag = nil }
        }
        .onChange(of: measurement, initial: true) { _, measurement in
            recordMetricColumn(measurement)
        }
    }

    // MARK: - Reorder mode

    struct ReorderDrag {
        let symbol: SymbolID
        let originIndex: Int
        var translation: CGFloat = 0
        var proposedIndex: Int
    }

    /// Global coordinates on purpose: the dragged row moves with the pointer, so a
    /// local-space translation would chase its own offset.
    private func reorderGesture(index: Int, item: WatchItem, itemCount: Int) -> some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .global)
            .onChanged { value in
                if reorderDrag == nil {
                    reorderDrag = ReorderDrag(symbol: item.symbol, originIndex: index, proposedIndex: index)
                }
                guard var drag = reorderDrag, drag.originIndex == index else { return }
                drag.translation = value.translation.height
                let shift = Int((value.translation.height / max(reorderRowHeight, 1)).rounded())
                let proposed = min(max(drag.originIndex + shift, 0), itemCount - 1)
                if proposed != drag.proposedIndex {
                    drag.proposedIndex = proposed
                    withAnimation(.snappy(duration: 0.18)) { reorderDrag = drag }
                } else {
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) { reorderDrag = drag }
                }
            }
            .onEnded { _ in
                guard let drag = reorderDrag, drag.originIndex == index else { return }
                withAnimation(.snappy(duration: 0.2)) {
                    reorderDrag = nil
                    if drag.proposedIndex != drag.originIndex {
                        commitReorder(from: drag.originIndex, to: drag.proposedIndex)
                    }
                }
            }
    }

    /// Rows between the origin and the proposed slot step aside by one row height;
    /// the dragged row follows the pointer.
    private func reorderOffset(for index: Int) -> CGFloat {
        guard let drag = reorderDrag else { return 0 }
        if index == drag.originIndex { return drag.translation }
        if drag.originIndex < index, index <= drag.proposedIndex { return -reorderRowHeight }
        if drag.proposedIndex <= index, index < drag.originIndex { return reorderRowHeight }
        return 0
    }

    /// Reorder always edits the persisted baseline. Session grouping is bypassed
    /// while `isReordering`, so the indices match `group.symbols`.
    private func commitReorder(from origin: Int, to target: Int) {
        let currentSymbols = displayedItems().map(\.symbol)
        guard currentSymbols.indices.contains(origin), currentSymbols.indices.contains(target) else { return }
        watchlistReorderLogger.info(
            "Reorder gesture ended; from=\(origin, privacy: .public) to=\(target, privacy: .public)"
        )
        var orderedSymbols = currentSymbols
        let moving = orderedSymbols.remove(at: origin)
        orderedSymbols.insert(moving, at: target)
        let committed = appState.sharedWatchlist.commitManualMove(
            orderedSymbols: orderedSymbols,
            movingSymbols: [moving]
        )
        watchlistReorderLogger.info(
            "Reorder move commit completed; success=\(committed, privacy: .public)"
        )
        ReorderDiagnostics.shared.moveReceived(
            sourceCount: 1,
            destination: target,
            itemCount: currentSymbols.count,
            committed: committed
        )
        if committed {
            reorderSymbols = appState.sharedWatchlist.items.map(\.symbol)
            listOrderMode = WatchlistOrderMode.manual.rawValue
        }
    }

    /// Membership as a menu Toggle binding: unchecking the current group slides
    /// the row out of this list; unchecking the last group removes the symbol
    /// from the watchlist entirely.
    private func membershipBinding(_ symbol: SymbolID, _ groupID: UUID) -> Binding<Bool> {
        Binding(
            get: { appState.sharedWatchlist.contains(symbol, in: groupID) },
            set: { included in
                withAnimation(.snappy(duration: 0.22)) {
                    appState.sharedWatchlist.setMembership(symbol, in: groupID, included: included)
                }
            }
        )
    }

    private func pinnedBinding(_ symbol: SymbolID) -> Binding<Bool> {
        Binding(
            get: { appState.sharedWatchlist.isPinned(symbol) },
            set: { pinned in
                let usesAutomaticSort = listOrderMode == WatchlistOrderMode.automatic.rawValue
                if !usesAutomaticSort {
                    // Capture the unpinned baseline before the pin membership changes.
                    appState.sharedWatchlist.rememberManualOrder()
                }
                guard appState.sharedWatchlist.setPinned(symbol, pinned: pinned) else { return }
                withAnimation(.snappy(duration: 0.16)) {
                    if usesAutomaticSort,
                       let option = WatchlistSortOption(rawValue: listSortOption) {
                        applySort(option)
                    } else {
                        _ = appState.sharedWatchlist.restoreManualOrder()
                        enforcePinnedOrder()
                    }
                }
            }
        )
    }

    /// State switch: bring back the remembered custom order. Does not enter the reorder UI.
    private func selectCustomOrder() {
        searchSession.text = ""
        withAnimation(.snappy(duration: 0.16)) {
            _ = appState.sharedWatchlist.restoreManualOrder()
            enforcePinnedOrder()
        }
        listOrderMode = WatchlistOrderMode.manual.rawValue
    }

    /// Custom order remains stable within the pinned and unpinned sections.
    /// Dragging across their boundary cannot leave a pinned row below a regular row.
    private func enforcePinnedOrder() {
        appState.sharedWatchlist.reorder(
            WatchlistSortResolver.pinnedFirstSymbols(
                items: appState.sharedWatchlist.items,
                pinnedSymbols: appState.sharedWatchlist.selectedGroup?.pinnedSymbols ?? []
            )
        )
    }

    /// Action: start adjusting the arrangement currently on screen. Order mode and the remembered
    /// custom order stay untouched until the first actual drag (onMove commits both), so exiting
    /// without dragging changes nothing.
    private func beginAdjustingOrder() {
        searchSession.text = ""
        reorderSymbols = displayedItems().map(\.symbol)
        withAnimation(.snappy(duration: 0.25)) { isReordering = true }
    }

    private func applySort(_ option: WatchlistSortOption, animated: Bool = true) {
        if listOrderMode == WatchlistOrderMode.manual.rawValue {
            appState.sharedWatchlist.rememberManualOrder()
        }

        searchSession.text = ""
        isReordering = false
        listOrderMode = WatchlistOrderMode.automatic.rawValue
        listSortOption = option.rawValue
        // Quotes are observed by displayedItems. Automatic order is never
        // written back into the shared watchlist or its remembered custom order.
    }

    private func metricModeBinding(_ mode: WatchRowMetricMode) -> Binding<Bool> {
        Binding(
            get: { appState.settings.watchRowMetricMode == mode },
            set: { isSelected in
                guard isSelected else { return }
                appState.settings.watchRowMetricMode = mode
            }
        )
    }

    private func orderModeBinding(_ mode: WatchlistOrderMode) -> Binding<Bool> {
        Binding(
            get: { listOrderMode == mode.rawValue },
            // Menu radio semantics: selecting an item always fires, even when already checked
            // (a checked Toggle sends `false` on click). Restoring is idempotent, so this is safe.
            set: { _ in
                switch mode {
                case .manual:
                    selectCustomOrder()
                case .automatic:
                    break
                }
            }
        )
    }

    private func sortOptionBinding(_ option: WatchlistSortOption) -> Binding<Bool> {
        Binding(
            get: {
                listOrderMode == WatchlistOrderMode.automatic.rawValue
                    && listSortOption == option.rawValue
            },
            set: { isSelected in
                guard isSelected else { return }
                applySort(option)
            }
        )
    }

}

// MARK: - Components

/// Compact icon button for popover chrome.
struct IconButton: View {
    let systemName: String
    let help: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(hovering ? .primary : .secondary)
                .frame(width: 24, height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(hovering ? Color.primary.opacity(0.08) : .clear)
                )
        }
        .buttonStyle(.pressable)
        .onHover { hovering = $0 }
        .help(help)
    }
}

private enum WatchlistMoreItem: CaseIterable {
    case openWindow, display, sort, website, github, feedback, updates, settings, quit

    var hasDivider: Bool {
        switch self {
        case .display, .sort, .website, .updates, .quit: true
        case .openWindow, .github, .feedback, .settings: false
        }
    }
}

private struct WatchlistMoreAnchor: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

private struct WatchlistMenuRowStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(maxWidth: .infinity, minHeight: 21, alignment: .leading)
            .padding(.horizontal, 8)
            .background {
                if isEnabled && (hovering || configuration.isPressed) {
                    RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.08))
                }
            }
            .opacity(isEnabled ? 1 : 0.48)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}

private struct WatchlistActionGroup<Content: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var hovering = false
    @ViewBuilder var content: Content

    var body: some View {
        surface
            .scaleEffect(hovering && !reduceMotion ? 1.035 : 1)
            .animation(reduceMotion ? nil : .spring(duration: 0.24, bounce: 0.18), value: hovering)
            .onHover { hovering = $0 }
    }

    @ViewBuilder private var surface: some View {
        let buttons = HStack(spacing: 1) { content }
            .padding(.horizontal, 3)
            .padding(.vertical, 2)
        if #available(macOS 26, *), !reduceTransparency {
            buttons.glassEffect(.regular, in: .capsule)
        } else {
            buttons.background(Color.primary.opacity(0.06), in: Capsule())
        }
    }
}

/// Menu variant of `ClusterIcon`: same compact chrome look, but opens a menu instead of firing an action.
struct ClusterMenu<Content: View>: View {
    let systemName: String
    let help: String
    /// A dot on the icon's corner for something waiting inside the menu (an
    /// update). System red rather than the up/down palette: it is a notice,
    /// not a price move.
    let badge: Bool
    @ViewBuilder let content: Content
    @State private var hovering = false

    init(systemName: String, help: String, badge: Bool = false, @ViewBuilder content: () -> Content) {
        self.systemName = systemName
        self.help = help
        self.badge = badge
        self.content = content()
    }

    var body: some View {
        Menu {
            content
        } label: {
            Image(systemName: systemName)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(hovering ? .primary : .secondary)
                .frame(width: 24, height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(hovering ? Color.primary.opacity(0.08) : .clear)
                )
                .overlay(alignment: .topTrailing) {
                    if badge {
                        Circle()
                            .fill(Color(nsColor: .systemRed))
                            .frame(width: 6, height: 6)
                            .padding(.top, 3)
                            .padding(.trailing, 3)
                    }
                }
        }
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { hovering = $0 }
        .help(help)
    }
}

/// Small icon button for dense menu-bar popover chrome.
struct ClusterIcon: View {
    let systemName: String
    let help: String
    var isActive: Bool = false
    var springs = false
    var badge = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(isActive ? Color.accentColor : (hovering ? .primary : .secondary))
                .frame(width: 24, height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(isActive ? Color.accentColor.opacity(0.12)
                              : (hovering ? Color.primary.opacity(0.08) : .clear))
                )
                .overlay(alignment: .topTrailing) {
                    if badge {
                        Circle()
                            .fill(Color(nsColor: .systemRed))
                            .frame(width: 6, height: 6)
                            .padding(3)
                    }
                }
        }
        .buttonStyle(PressableButtonStyle(springs: springs))
        .onHover { hovering = $0 }
        .accessibilityLabel(help)
        .help(help)
    }
}

struct HotSymbol: Identifiable {
    let code: String
    let zhName: String
    let enName: String
    var zhQuery: String?
    var enQuery: String?

    var id: String { code }

    func localizedName(isChinese: Bool) -> String {
        isChinese ? zhName : enName
    }

    /// The query that most reliably surfaces this instrument through the search
    /// providers; defaults to the localized name for CN/HK names, the code otherwise.
    func query(isChinese: Bool) -> String {
        if isChinese { return zhQuery ?? zhName }
        return enQuery ?? code
    }
}

/// Leading-aligned wrap layout for natural-width chips: each chip hugs its label,
/// rows fill left-to-right, and the ragged right edge keeps a scannable left rail.
struct ChipFlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 0
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: width, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: .unspecified)
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

/// One chip style for every search shortcut; the section headers carry the semantics.
struct SearchChip: View {
    let label: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 11.5, weight: .medium))
                .lineLimit(1)
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
            // A hierarchical fill stays visible over the popover's vibrancy material;
            // hover jumps a full step so the affordance is unmistakable.
            .background(.quaternary.opacity(hovering ? 1 : 0.45), in: Capsule(style: .continuous))
            .overlay {
                Capsule(style: .continuous)
                    .stroke(.separator.opacity(0.35), lineWidth: 0.5)
            }
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.pressable)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.15), value: hovering)
    }
}

struct SearchResultRow: View {
    @Environment(AppState.self) private var appState
    let info: SymbolInfo
    let onOpen: () -> Void
    let onAdd: () -> Void
    let onRemove: () -> Void
    @State private var hovering = false

    var body: some View {
        let isIncluded = appState.sharedWatchlist.contains(info.symbol)
        let selectedGroupName = appState.sharedWatchlist.selectedGroup?.name ?? ""
        let addLabel = PulseLocalization.localizedString("search.addToGroup", selectedGroupName)
        let removeLabel = PulseLocalization.localizedString(
            "watchlist.group.removeCurrent",
            selectedGroupName
        )

        // The row navigates to the quote page; the trailing accessory toggles
        // membership in the selected group — checkmark is a click-to-remove.
        Button(action: onOpen) {
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(info.resolvedDisplayName)
                        .font(.system(size: 12.5))
                        .lineLimit(1)
                    HStack(spacing: 4) {
                        MarketBadge(market: info.symbol.market)
                        Text(info.symbol.displayCode)
                            .font(.system(size: 10).monospaced())
                            .foregroundStyle(.secondary)
                        if let typeLabel {
                            Text(typeLabel)
                                .font(.system(size: 9))
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
                Spacer()
                if isIncluded {
                    Button(action: onRemove) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 15))
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.pressable)
                    .help(removeLabel)
                    .accessibilityLabel(removeLabel)
                } else {
                    Button(action: onAdd) {
                        Image(systemName: "plus.circle.fill")
                            .font(.system(size: 15))
                            .foregroundStyle(.tint)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.pressable)
                    .help(addLabel)
                    .accessibilityLabel(addLabel)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(hovering ? Color.primary.opacity(0.05) : .clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(PulseLocalization.localizedString("search.viewDetail", info.resolvedDisplayName))
        .onHover { hovering = $0 }
    }

    private var typeLabel: String? {
        switch info.type {
        // The market badge already names these; a second tag would repeat it.
        case .equity, .crypto, .commodity:
            nil
        case .etf:
            "ETF"
        case .index:
            PulseLocalization.localizedString("assetType.index")
        case .fund:
            PulseLocalization.localizedString("assetType.fund")
        case .other:
            nil
        }
    }
}

struct USWatchlistSession {
    struct Display {
        var quote: Quote?
        var liveQuote: Quote?
        var hasChange: Bool
        var showsFallback: Bool
    }

    let date: Date
    let phase: SessionState
    let scope: USIntradayScope
    let frame: IntradayTradingSession

    init(at date: Date, regularOnly: Bool) {
        self.date = date
        phase = TradingCalendar.state(of: .us, at: date)
        scope = regularOnly ? .regular : USIntradayScope(state: phase) ?? .regular
        frame = IntradayTrendSnapshot(candles: [], market: .us, now: date, usScope: scope).session
    }

    var phaseLabel: String {
        switch phase {
        case .preMarket: "marketState.preMarket"
        case .regular: "chart.usSession.regular"
        case .postMarket: "marketState.postMarket"
        case .overnight: "watchlist.usSession.overnight"
        case .closed, .lunchBreak: "watchlist.usSession.closed"
        }
    }

    func display(_ quote: Quote?) -> Display {
        guard var quote, quote.price.isFinite, quote.price > 0 else {
            return Display(quote: nil, liveQuote: nil, hasChange: false, showsFallback: false)
        }
        let expected: MarketState = switch scope {
        case .preMarket: .preMarket
        case .postMarket: .postMarket
        case .overnight: .overnight
        case .regular, .all, .extended: .regular
        }
        let priceSession = quote.priceSession ?? quote.marketState
        if (priceSession == expected || (priceSession == nil && expected == .regular)),
           expected != .overnight || quote.priceSession == .overnight,
           frame.contains(quote.timestamp),
           quote.timestamp <= date.addingTimeInterval(60) {
            if scope != .regular, let close = quote.regularSession?.price { quote.previousClose = close }
            quote.marketState = expected
            return Display(quote: quote, liveQuote: quote, hasChange: Self.valid(quote.previousClose), showsFallback: false)
        }
        guard let close = quote.regularSession ?? (priceSession == .regular
            ? Quote.RegularSessionClose(price: quote.price, previousClose: quote.previousClose) : nil),
            Self.valid(close.price) else {
            return Display(quote: nil, liveQuote: nil, hasChange: false, showsFallback: false)
        }
        quote.price = close.price
        quote.previousClose = close.previousClose ?? 0
        return Display(quote: quote, liveQuote: nil, hasChange: Self.valid(quote.previousClose),
                       showsFallback: scope != .regular || phase == .regular)
    }

    private static func valid(_ value: Double) -> Bool { value > 0 && value.isFinite }
}

struct WatchRow: View {
    @Environment(AppState.self) private var appState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let item: WatchItem
    let titleColumnWidth: CGFloat
    let metricColumnWidth: CGFloat
    var isPinned: Bool = false
    var isReordering: Bool = false
    /// The clock this row's sparkline is positioned against. Nil keeps the row on
    /// its own exchange's session, which is the behaviour every group had before
    /// the shared axis existed.
    var sharedAxis: IntradaySharedAxis?
    var usSession: USWatchlistSession?
    let onOpen: () -> Void
    @State private var hovering = false

    var body: some View {
        let rawQuote = appState.market.quote(for: item.symbol)
        let selection = usSession?.display(rawQuote)
        let quote = selection == nil ? rawQuote : selection?.quote
        let change = selection?.hasChange == false || selection?.showsFallback == true ? 0 : (quote?.change ?? 0)
        let color = appState.palette.color(for: change)
        let metrics = quote.flatMap { PositionMetrics(item: item, quote: $0) }
        let metricMode = appState.settings.watchRowMetricMode
        let metricDisplay = Self.metricDisplay(
            selection: selection,
            quote: quote,
            metrics: metrics,
            mode: metricMode,
            item: item,
            palette: appState.palette,
            basis: appState.settings.positionCostBasis,
                records: appState.sharedWatchlist.records(for: item.symbol)
        )
        let priceText = quote.map { PriceFormatter.price($0.price, market: item.symbol.market) } ?? "—"
        // Indices don't trade pre/post; their quote is just the last regular
        // print, so a session label would mislabel it.
        let sessionLabel = appState.isIndex(item.symbol) || usSession != nil
            ? nil
            : quote?.marketState?.extendedSessionLabel

        // In reorder mode, row tap gestures are fully detached so the row-move drag gesture owns mousedown.
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                // The list's widest required title establishes one shared column; the aligned remainder goes to every sparkline.
                VStack(alignment: .leading, spacing: 2.5) {
                    titleLabel
                    HStack(spacing: 4) {
                        MarketBadge(market: item.symbol.market)
                            .fixedSize(horizontal: true, vertical: false)
                        Text(item.symbol.displayCode)
                            .font(.system(size: 10).monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        // A written thesis is invisible otherwise, and the whole
                        // point of writing one is to read it again later.
                        if item.thesis?.isEmpty == false {
                            Image(systemName: "text.alignleft")
                                .font(.system(size: 8))
                                .foregroundStyle(.tertiary)
                                .help(PulseLocalization.localizedString("detail.section.thesis"))
                        }
                        // The whole point of a plan is the moment its price
                        // arrives, which is only useful if it can be seen from
                        // the list. Nothing is stored for this: the row asks
                        // the quote, exactly like the detail block does.
                        planIndicator(for: item, quote: rawQuote)
                    }
                }
                .frame(width: titleColumnWidth, alignment: .leading)

                sparkline(selection: selection, rawQuote: rawQuote, tint: color)
                .frame(maxWidth: .infinity, minHeight: 30, maxHeight: 30)
            }
            .contentShape(Rectangle())
            .gesture(TapGesture().onEnded { onOpen() }, isEnabled: !isReordering)

            VStack(alignment: .trailing, spacing: 2.5) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    if let sessionLabel {
                        Text(sessionLabel)
                            .font(.system(size: 8.5, weight: .medium))
                            .foregroundStyle(.tertiary)
                    }
                    Text(priceText)
                        .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .allowsTightening(true)
                        // numericText(value:) rolls digits up on an uptick and down on a downtick;
                        // the scoped .animation supplies the transaction that quote refreshes lack.
                        // Animate the same magnitude the string prints so a third decimal the
                        // market allows stays in sync with the transition.
                        .contentTransition(
                            reduceMotion
                                ? .opacity
                                : .numericText(value: PriceFormatter.animatablePrice(
                                    quote?.price ?? 0,
                                    market: item.symbol.market
                                ))
                        )
                        .animation(.snappy(duration: 0.25), value: priceText)
                }
                rowMetricView(display: metricDisplay)
            }
            .frame(width: metricColumnWidth, alignment: .trailing)
            .layoutPriority(2)
            .contentShape(Rectangle())
            // Fast path for switching the metric column (THS-style): tap the numbers to cycle.
            // The open-detail tap is scoped to the name/sparkline group, so the two never double-fire.
            .gesture(TapGesture().onEnded {
                appState.settings.watchRowMetricMode = appState.settings.watchRowMetricMode.next
            }, isEnabled: !isReordering)
            .help(PulseLocalization.localizedString("watchRow.metricHelp"))

            if isReordering {
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .frame(width: 24)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                    .help(PulseLocalization.localizedString("watchRow.dragHelp"))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(hovering || isReordering ? Color.primary.opacity(0.05) : .clear)
        )
        .contentShape(RoundedRectangle(cornerRadius: 7))
        // Hover feedback stays frozen while a row is being dragged: the row surfaces
        // already show the reorder tint, and toggling hover under the pointer as it
        // crosses rows would flicker mid-drag.
        .onHover { isHovering in
            guard !isReordering else { return }
            hovering = isHovering
        }
        .onChange(of: isReordering) { _, active in
            if active { hovering = false }
        }
    }

    @ViewBuilder
    private func sparkline(selection: USWatchlistSession.Display?, rawQuote: Quote?, tint: Color) -> some View {
        let candles = appState.market.sparklines[item.symbol] ?? []
        let quote = selection == nil ? rawQuote : selection?.liveQuote
        if let usSession, usSession.scope != .regular, quote == nil,
           !candles.contains(where: { usSession.frame.contains($0.time) }) {
            Text(PulseLocalization.localizedString(usSession.scope == .overnight
                ? "watchlist.usSession.missingOvernight" : "watchlist.usSession.missing"))
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        } else {
            IntradaySparklineView(
                candles: candles,
                previousClose: selection == nil ? rawQuote?.previousClose
                    : selection.flatMap { $0.hasChange && !$0.showsFallback ? $0.quote?.previousClose : nil },
                market: item.symbol.market,
                tint: tint,
                sharedAxis: sharedAxis,
                liveQuote: quote,
                usScope: usSession?.scope,
                sessionReferenceDate: usSession?.date
            )
        }
    }

    static func metricDisplay(
        selection: USWatchlistSession.Display?,
        quote: Quote?,
        metrics: PositionMetrics?,
        mode: WatchRowMetricMode,
        item: WatchItem,
        palette: ChangePalette,
        basis: PositionCostBasis,
        records: [WatchItem]
    ) -> (text: String, color: Color) {
        if selection?.showsFallback == true {
            return (PulseLocalization.localizedString("watchlist.usSession.regularClose"), .secondary)
        }
        if selection?.hasChange == false && (mode == .changePercent || mode == .todayPnL) {
            return ("—", .secondary)
        }
        return rowMetricDisplay(quote: quote, metrics: metrics, mode: mode, item: item,
                                palette: palette, basis: basis, records: records)
    }

    /// A filled target once any plan's price has arrived, a hollow scope while
    /// plans are only waiting, and nothing at all without plans. Tinted by the
    /// direction the reached plan trades in, matching the detail block.
    @ViewBuilder
    private func planIndicator(for item: WatchItem, quote: Quote?) -> some View {
        if let reached = quote.flatMap({ item.reachedPlan(at: $0.price) }) {
            Image(systemName: "target")
                .font(.system(size: 8))
                .foregroundStyle(PlanSideStyle.color(for: reached.kind))
                .help(PulseLocalization.localizedString("plan.reached"))
        } else if item.hasActivePlans {
            Image(systemName: "scope")
                .font(.system(size: 8))
                .foregroundStyle(.tertiary)
                .help(PulseLocalization.localizedString("detail.section.plan"))
        }
    }

    @ViewBuilder
    private var titleLabel: some View {
        HStack(spacing: 3) {
            let label = Text(item.resolvedDisplayName)
                .font(.system(size: 12.5, weight: .medium))
                .lineLimit(1)
                .truncationMode(.tail)

            if WatchRowColumnLayout.nameIsTruncated(
                item.resolvedDisplayName,
                availableWidth: titleColumnWidth - (isPinned ? 11 : 0),
                presentation: .popover
            ) {
                label.help(item.resolvedDisplayName)
            } else {
                label
            }

            if isPinned {
                Image(systemName: "pin.fill")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .fixedSize()
                    .help(PulseLocalization.localizedString("watchlist.sort.pinned"))
                    .accessibilityLabel(PulseLocalization.localizedString("watchlist.sort.pinned"))
            }
        }
    }

    @ViewBuilder
    private func rowMetricView(quote: Quote?, metrics: PositionMetrics?, mode: WatchRowMetricMode) -> some View {
        let display = Self.rowMetricDisplay(
            quote: quote,
            metrics: metrics,
            mode: mode,
            item: item,
            palette: appState.palette,
            basis: appState.settings.positionCostBasis,
                records: appState.sharedWatchlist.records(for: item.symbol)
        )
        rowMetricView(display: display)
    }

    @ViewBuilder
    private func rowMetricView(display: (text: String, color: Color)) -> some View {
        Text(display.text)
            .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
            .foregroundStyle(display.color)
            .lineLimit(1)
            .minimumScaleFactor(0.65)
            .allowsTightening(true)
            .contentTransition(reduceMotion ? .opacity : .numericText())
            .animation(.snappy(duration: 0.25), value: display.text)
    }

    static func rowMetricDisplay(
        quote: Quote?,
        metrics: PositionMetrics?,
        mode: WatchRowMetricMode,
        item: WatchItem,
        palette: ChangePalette,
        basis: PositionCostBasis = .average,
        records: [WatchItem]? = nil
    ) -> (text: String, color: Color) {
        let display = WatchRowMetricDisplay.resolve(
            quote: quote,
            metrics: metrics,
            mode: mode,
            item: item,
            basis: basis,
            records: records
        )
        return (
            display.text,
            display.colorValue.map(palette.color(for:)) ?? .secondary
        )
    }

}
