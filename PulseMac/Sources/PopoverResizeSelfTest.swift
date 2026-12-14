#if DEBUG
import AppKit
import SwiftUI
import PulseCore

/// Real root and native grip, with fictional offline plans and disposable defaults.
/// Run: FFF --main-window-demo --popover-resize-selftest --export-render-base64
@MainActor
enum PopoverResizeSelfTest {
    private static var failures: [String] = []

    static func run() -> Bool {
        failures = []
        checkSizing()
        checkPersistence()
        let appState = AppState()
        seedPlans(appState)
        let baseline = appState.watchlist.syncSnapshot()
        for scheme in [ColorScheme.light, .dark] {
            checkNativeRoot(appState, scheme: scheme)
        }
        expect(appState.watchlist.syncSnapshot() == baseline, "resizing must not change any holdings, plans or accounts")
        checkWatchlistChrome()
        checkRouteAppearance(appState)
        for failure in failures { print("PULSE_POPOVER_RESIZE_SELFTEST failure: \(failure)") }
        print("PULSE_POPOVER_RESIZE_SELFTEST \(failures.isEmpty ? "passed" : "failed")")
        return failures.isEmpty
    }

    private static func checkRouteAppearance(_ state: AppState) {
        guard let symbol = MainWindowDemo.infos.first?.symbol else { return }
        var routes: [(String, PopoverRoute)] = [
            ("watchlist", .list), ("detail", .detail(symbol)), ("profile", .profile(symbol)),
            ("position", .position(symbol, .list)), ("trade", .trade(symbol, .buy, .list)),
            ("trade-history", .transactions(symbol, .list)), ("calibration", .calibrate(symbol, .list)),
            ("plans", .planList), ("plan-editor", .plan(symbol, nil, .list)),
            ("settings", .settings), ("appearance", .appearanceSettings), ("data", .dataSettings),
            ("provider-list", .providerList(.builtin)), ("longbridge", .providerDetail("longbridge")),
            ("fuyao", .providerDetail("fuyao")), ("mcp", .mcpSettings)
        ]
        if let transaction = state.watchlist.item(for: symbol)?.transactions.first {
            routes.append(("trade-edit", .editTrade(symbol, transaction.id, .list)))
        }
        for scheme in [ColorScheme.light, .dark] {
            let suffix = scheme == .dark ? "dark" : "light"
            for (name, route) in routes {
                let (window, hosting) = makeRoot(state, scheme: scheme, host: .menuBar, height: 420, route: route)
                defer { window.orderOut(nil) }
                settle(hosting)
                guard let bitmap = capture(hosting, name: "watchlist-\(name)-\(suffix).png"),
                      let color = bitmap.colorAt(x: 6, y: bitmap.pixelsHigh - 6)?.usingColorSpace(.deviceRGB) else {
                    expect(false, "\(name) must render the menu-bar panel in \(suffix) mode")
                    continue
                }
                expect(color.blueComponent - color.redComponent > 0.012,
                       "\(name) must carry the cool menu-bar backdrop through the resize strip in \(suffix) mode")
            }
        }
        print("PULSE_POPOVER_ROUTE_APPEARANCE checked=\(2 * routes.count)")
    }

    private static func checkWatchlistChrome() {
        let state = AppState()
        guard let first = state.sharedWatchlist.selectedGroupID,
              state.sharedWatchlist.renameGroup(first, to: "持仓"),
              let second = state.sharedWatchlist.createGroup(named: "指数") else {
            expect(false, "offline watchlist groups must be available")
            return
        }
        for name in ["跟踪", "美股", "行业", "ETF"] {
            _ = state.sharedWatchlist.createGroup(named: name)
        }
        let symbol = SymbolID(market: .sh, code: "588170")
        state.sharedWatchlist.add(.init(symbol: symbol, name: "分组点击测试 ETF", type: .etf), to: second)
        state.sharedWatchlist.selectGroup(first)
        var search = SearchSession()
        var route = PopoverRoute.list
        let root = AnyView(WatchlistView(
            route: Binding(get: { route }, set: { route = $0 }),
            searchSession: Binding(get: { search }, set: { search = $0 })
        )
        .environment(state)
        .environment(\.pulseHost, .menuBar)
        .environment(\.colorScheme, .light))
        let (window, hosting) = host(root, scheme: .light, height: 380, width: 340)
        defer { window.orderOut(nil) }
        settle(hosting)
        func click(_ x: CGFloat, _ y: CGFloat) {
            let local = NSPoint(x: x, y: hosting.isFlipped ? y : hosting.bounds.height - y)
            let position = hosting.convert(local, to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(with: type, location: position, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0) else {
                    expect(false, "watchlist mouse event must be constructed")
                    return
                }
                window.sendEvent(event)
            }
            settle(hosting)
        }

        click(263, 23)
        expect(search.isActive, "Search must respond to a click through the glass toolbar")
        click(263, 23)
        expect(!search.isActive, "Search must close when its toolbar button is clicked again")
        click(125, 58)
        expect(state.panorama.visible && !state.intradayT.isVisible, "Market overview tab")
        click(208, 58)
        expect(state.intradayT.isVisible && !state.intradayT.showsCompleted, "Open T tab")
        click(270, 58)
        expect(state.intradayT.isVisible && state.intradayT.showsCompleted, "T history tab")
        click(65, 58)
        expect(!state.intradayT.isVisible, "Quotes tab")
        _ = capture(hosting, name: "menu-groups.png")
        expect(!state.offersMenuHoldings && state.menuQuoteItems == state.sharedWatchlist.items,
               "A user-managed holdings group suppresses automatic positions")
        click(74, 93)
        expect(!state.showsMenuHoldings && state.sharedWatchlist.selectedGroupID == second,
               "A single click selects the index group beside a group named Holdings")
        _ = capture(hosting, name: "menu-index.png")
        click(53, 163)
        expect(route == .detail(symbol), "A watchlist row must still open the instrument after changing groups")
    }

    private static func checkSizing() {
        func resolve(_ preferred: CGFloat?, _ automatic: CGFloat = 478, _ minimum: CGFloat = 300, _ maximum: CGFloat = 900) -> CGFloat {
            PopoverPanelSizing.resolveHeight(preferred: preferred, automatic: automatic, minimum: minimum, maximum: maximum)
        }
        expect(resolve(nil) == 478, "missing preference keeps automatic height")
        expect(resolve(700) == 700, "manual height may exceed the old 600pt ceiling")
        expect(resolve(100) == 300, "scrolling panel respects minimum height")
        expect(resolve(1_500, 478, 300, 720) == 720, "screen space caps manual height")
        expect(resolve(700, 478, 400, 250) == 250, "small screen wins over page minimum")
        expect(resolve(.nan) == 478 && resolve(.infinity) == 478 && resolve(-50) == 478,
               "invalid preferred height falls back to automatic sizing")
        let invalidAuto = resolve(nil, .nan)
        expect(invalidAuto.isFinite && invalidAuto >= 300 && invalidAuto <= 900,
               "invalid automatic height cannot produce an invalid frame")
    }

    private static func checkPersistence() {
        let suite = "app.pulse.mac.popover-resize-selftest.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            expect(false, "disposable settings suite must open"); return
        }
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        expect(settings.menuBarPanelHeight == nil, "fresh settings have no manual override")
        settings.redUp = false
        settings.setMenuBarPanelHeight(710)
        let restored = AppSettings(defaults: defaults)
        expect(restored.menuBarPanelHeight == 710 && !restored.redUp,
               "height survives a settings reload without losing other settings")
        restored.setMenuBarPanelHeight(nil)
        expect(AppSettings(defaults: defaults).menuBarPanelHeight == nil, "reset removes persistent override")
        // A pre-feature snapshot is still readable, and does not gain an override.
        if let data = defaults.data(forKey: "pulse.settings.v1"),
           var payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            payload.removeValue(forKey: "menuBarPanelHeight")
            if let legacy = try? JSONSerialization.data(withJSONObject: payload) {
                defaults.set(legacy, forKey: "pulse.settings.v1")
                let reloaded = AppSettings(defaults: defaults)
                expect(reloaded.menuBarPanelHeight == nil && !reloaded.redUp, "legacy settings preserve automatic sizing")
            }
            payload["menuBarPanelHeight"] = -40
            if let invalid = try? JSONSerialization.data(withJSONObject: payload) {
                defaults.set(invalid, forKey: "pulse.settings.v1")
                let reloaded = AppSettings(defaults: defaults)
                expect(reloaded.menuBarPanelHeight == nil && !reloaded.redUp, "invalid stored height is discarded, not other settings")
            }
        } else { expect(false, "settings snapshot must be persisted") }
    }

    private static func seedPlans(_ state: AppState) {
        let store = state.watchlist
        for item in store.allItems {
            for plan in item.plans { store.deleteTradePlan(plan.id, for: item.symbol) }
        }
        let symbol = SymbolID(market: .us, code: "RESIZEQA")
        store.add(SymbolInfo(symbol: symbol, name: "虚构高度调整验证", type: .equity))
        for index in 0..<10 {
            expect(store.setTradePlan(TradePlan(kind: index % 3 == 0 ? .sell : .buy,
                price: 100 + Double(index) * 5, quantity: 100), for: symbol), "fictional plan must save")
        }
        state.market.apply(quotes: [Quote(symbol: symbol, price: 105, previousClose: 100, timestamp: .now)])
    }

    private static func checkNativeRoot(_ state: AppState, scheme: ColorScheme) {
        state.settings.setMenuBarPanelHeight(nil)
        let suffix = scheme == .dark ? "dark" : "light"
        let (window, hosting) = makeRoot(state, scheme: scheme, host: .menuBar, height: 478)
        defer { window.orderOut(nil) }
        settle(hosting)
        guard let grip = descendant(PopoverResizeGripView.self, in: hosting) else {
            expect(false, "real menu-bar root must contain a native resize grip"); return
        }
        // NSView.hitTest takes its superview's coordinates. The hosting view
        // and the panel frame have different flippedness even at the same origin.
        let hitPoint = grip.convert(NSPoint(x: grip.bounds.midX, y: grip.bounds.midY), to: hosting.superview)
        let hit = hosting.hitTest(hitPoint)
        expect(hit === grip, "visible footer is the actual mouse hit target (\(String(describing: hit)))")
        let originalHeight = window.contentLayoutRect.height
        let originalWidth = window.frame.width
        let originalTop = window.frame.maxY
        capture(hosting, name: "popover-plans-before-\(suffix).png")
        let start = pointerPosition(grip)
        let upperLimit = PopoverPanelSizing.maximumHeight(for: window)
        let target = min(originalHeight + 180, upperLimit)
        send(grip, type: .leftMouseDown, point: start)
        send(grip, type: .leftMouseDragged, point: NSPoint(x: start.x, y: start.y - 90))
        settle(hosting)
        send(grip, type: .leftMouseDragged, point: NSPoint(x: start.x, y: start.y - 180))
        settle(hosting)
        expect(abs(window.contentLayoutRect.height - target) < 2,
               "drag follows absolute screen delta, without compounding movement")
        expect(abs(window.frame.width - originalWidth) < 1 && abs(window.frame.maxY - originalTop) < 1,
               "vertical drag preserves width and top anchor")
        expect(state.settings.menuBarPanelHeight == nil, "drag does not persist on every mouse event")
        send(grip, type: .leftMouseUp, point: NSPoint(x: start.x, y: start.y - 180))
        settle(hosting)
        expect(abs((state.settings.menuBarPanelHeight ?? 0) - target) < 2, "mouse-up commits the selected height")
        capture(hosting, name: "popover-plans-taller-\(suffix).png")
        print("POPOVER_NATIVE_HEIGHTS \(suffix) before=\(originalHeight) after=\(window.contentLayoutRect.height) topDelta=\(window.frame.maxY - originalTop)")

        // A fresh root uses the same stored preference. The test host applies the
        // root's fitting size just as MenuBarExtra's content-size host does.
        let (reopened, reopenedHost) = makeRoot(state, scheme: scheme, host: .menuBar, height: target)
        settle(reopenedHost)
        expect(abs(reopenedHost.fittingSize.height - target) < 2, "reopened root retains the selected height")
        reopened.orderOut(nil)

        let shortStart = pointerPosition(grip)
        send(grip, type: .leftMouseDown, point: shortStart)
        let shortEnd = NSPoint(x: shortStart.x, y: shortStart.y + 10_000)
        send(grip, type: .leftMouseDragged, point: shortEnd)
        send(grip, type: .leftMouseUp, point: shortEnd)
        settle(hosting)
        expect(abs(window.contentLayoutRect.height - min(300, upperLimit)) < 2,
               "upward drag stops at the safe minimum")
        expect(window.contentLayoutRect.height > PopoverPanelSizing.gripHeight,
               "grip remains reachable at minimum height")
        capture(hosting, name: "popover-plans-shorter-\(suffix).png")
        // A second drag has a fresh origin, and must not retain the first delta.
        let nextStart = pointerPosition(grip)
        send(grip, type: .leftMouseDown, point: nextStart)
        let nextEnd = NSPoint(x: nextStart.x, y: nextStart.y - 70)
        send(grip, type: .leftMouseDragged, point: nextEnd)
        send(grip, type: .leftMouseUp, point: nextEnd)
        settle(hosting)
        expect(abs(window.contentLayoutRect.height - min(370, upperLimit)) < 2,
               "subsequent drag starts from current height")
        let accessibleBefore = state.settings.menuBarPanelHeight ?? 0
        expect(grip.accessibilityPerformIncrement(), "grip supports accessibility height adjustment")
        settle(hosting)
        expect((state.settings.menuBarPanelHeight ?? 0) > accessibleBefore,
               "accessibility adjustment persists a height change")
        send(grip, type: .leftMouseDown, point: pointerPosition(grip), clicks: 2)
        settle(hosting)
        expect(state.settings.menuBarPanelHeight == nil, "double-click restores automatic mode")
        expect(abs(window.contentLayoutRect.height - originalHeight) < 2, "reset restores automatic native height")
        capture(hosting, name: "popover-plans-reset-\(suffix).png")
        state.settings.setMenuBarPanelHeight(20_000)
        settle(hosting)
        expect(window.contentLayoutRect.height <= upperLimit + 2 && state.settings.menuBarPanelHeight == 20_000,
               "screen clamping fits the real window without overwriting the preference")
        send(grip, type: .leftMouseDown, point: pointerPosition(grip), clicks: 2)
        settle(hosting)

        // The preference does not change the floating pinned window's layout.
        state.settings.setMenuBarPanelHeight(710)
        let (pinned, pinnedHost) = makeRoot(state, scheme: scheme, host: .pinnedWindow, height: 520, width: 520)
        settle(pinnedHost)
        expect(descendant(PopoverResizeGripView.self, in: pinnedHost) == nil,
               "pinned window does not acquire the menu-bar grip")
        expect(abs(pinnedHost.fittingSize.height - 520) < 2 && state.settings.menuBarPanelHeight == 710,
               "pinned route size and menu preference stay independent")
        pinned.orderOut(nil)
        state.settings.setMenuBarPanelHeight(nil)
    }

    private static func makeRoot(_ state: AppState, scheme: ColorScheme, host: PulseHost, height: CGFloat,
                                 width: CGFloat = 340, route: PopoverRoute = .planList) -> (NSPanel, NSHostingView<AnyView>) {
        let root = AnyView(PopoverRootView(initialRoute: route)
            .environment(state).environment(\.pulseHost, host).environment(\.colorScheme, scheme)
            .background(Color(nsColor: .windowBackgroundColor)))
        return Self.host(root, scheme: scheme, height: height, width: width)
    }

    private static func host(_ root: AnyView, scheme: ColorScheme, height: CGFloat,
                             width: CGFloat) -> (NSPanel, NSHostingView<AnyView>) {
        let hosting = NSHostingView(rootView: root)
        hosting.sizingOptions = [.intrinsicContentSize]
        hosting.autoresizingMask = [.width, .height]
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.hasShadow = false
        window.hidesOnDeactivate = false
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        hosting.appearance = window.appearance
        window.contentView = hosting
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.orderBack(nil)
        return (window, hosting)
    }

    private static func descendant<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let match = view as? T { return match }
        for child in view.subviews {
            if let match = descendant(type, in: child) { return match }
        }
        return nil
    }

    private static func pointerPosition(_ view: NSView) -> NSPoint {
        let local = NSPoint(x: view.bounds.midX, y: view.bounds.midY)
        return view.window?.convertPoint(toScreen: view.convert(local, to: nil)) ?? .zero
    }

    private static func send(_ view: PopoverResizeGripView, type: NSEvent.EventType, point: NSPoint, clicks: Int = 1) {
        guard let window = view.window,
              let event = NSEvent.mouseEvent(with: type, location: window.convertPoint(fromScreen: point),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1,
                clickCount: clicks, pressure: type == .leftMouseUp ? 0 : 1) else {
            expect(false, "native drag event must be constructed"); return
        }
        // Route through the real window's hit testing and drag recipient,
        // rather than bypassing AppKit by calling the view's handlers directly.
        window.sendEvent(event)
    }

    private static func settle(_ view: NSView) {
        for _ in 0..<8 {
            view.layoutSubtreeIfNeeded()
            view.displayIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
    }

    @discardableResult
    private static func capture(_ view: NSView, name: String) -> NSBitmapImageRep? {
        do {
            let directory = URL(fileURLWithPath: "build/artifacts/popover-resize", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
                expect(false, "native render bitmap must allocate"); return nil
            }
            view.cacheDisplay(in: view.bounds, to: bitmap)
            guard let data = bitmap.representation(using: .png, properties: [:]) else {
                expect(false, "native render must encode"); return nil
            }
            try data.write(to: directory.appendingPathComponent(name))
            if CommandLine.arguments.contains("--export-render-base64") {
                print("PULSE_RENDER_BASE64 \(name) \(data.base64EncodedString())")
            }
            return bitmap
        } catch {
            expect(false, "native render failed: \(error)")
            return nil
        }
    }

    private static func expect(_ value: Bool, _ message: String) {
        if !value { failures.append(message) }
    }
}
#endif
