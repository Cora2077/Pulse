#if DEBUG
import AppKit
import SwiftUI
import PulseCore

@MainActor
enum TimeAxisSelfTest {
    static func run() -> Bool {
        guard CommandLine.arguments.contains("--main-window-demo") else { return false }
        let state = AppState()
        state.prefersMenuHoldings = false
        let defaults = UserDefaults(suiteName: MainWindowDemo.userDefaultsSuite)!
        defaults.set(WatchlistOrderMode.manual.rawValue, forKey: "pulse.watchlist.orderMode.v1")
        guard let group = state.sharedWatchlist.createGroup(named: "同轴验证") else { return false }
        let infos: [SymbolInfo] = [
            .init(symbol: .init(market: .sh, code: "600519"), name: "合成 A 股", type: .equity),
            .init(symbol: .init(market: .sz, code: "300750"), name: "合成深市", type: .equity),
            .init(symbol: .init(market: .kr, code: "005930"), name: "合成三星", type: .equity),
            .init(symbol: .init(market: .kr, code: "000660"), name: "合成海力士", type: .equity),
            .init(symbol: .init(market: .kr, code: "KOSPI"), name: "合成韩国指数", type: .index)]
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = Market.sh.timeZone
        let day = calendar.startOfDay(for: .now)
        func at(_ hour: Int, _ minute: Int) -> Date { calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day)! }
        for (index, info) in infos.enumerated() {
            state.sharedWatchlist.add(info, to: group)
            let isChina = info.symbol.market == .sh || info.symbol.market == .sz
            let times = stride(from: isChina ? 570 : 480, through: 870, by: 5).filter { !isChina || $0 <= 690 || $0 >= 780 }
            let base = Double(index + 1) * 100
            let bars: [Candle] = times.map { minute in
                let price = base + sin(Double(minute - 480) / 38) * 2 + Double(minute - 480) / 120
                return .init(time: at(minute / 60, minute % 60), open: price, high: price, low: price, close: price, volume: 100)
            }
            state.market.apply(sparkline: bars, for: info.symbol)
            state.market.apply(quotes: [.init(symbol: info.symbol, name: info.name, price: bars.last!.close,
                previousClose: base, timestamp: at(14, 30))])
        }
        state.sharedWatchlist.selectGroup(group)
        state.sharedWatchlist.setChinaAligned(true, for: group)
        do {
            for width in [340.0, 280.0] {
                for scheme in [ColorScheme.light, .dark] {
                    let view = WatchlistView(route: .constant(.list), searchSession: .constant(SearchSession()))
                        .environment(state).defaultAppStorage(defaults)
                    try render(view, name: "popover-\(Int(width))-\(scheme == .dark ? "dark" : "light")", width: width, height: 380, scheme: scheme)
                }
            }
            let sidebar = MainWatchlistSidebar(selectedSymbol: .constant(nil), currentPage: nil, onShowPage: { _ in })
                .environment(state).defaultAppStorage(defaults)
            try render(sidebar, name: "sidebar-aligned", width: 281, height: 960, scheme: .light)
            state.sharedWatchlist.setChinaAligned(false, for: group)
            try render(WatchlistView(route: .constant(.list), searchSession: .constant(SearchSession())).environment(state).defaultAppStorage(defaults),
                name: "popover-independent", width: 340, height: 380, scheme: .light)
            // Freeze all historical bars at 10:00, then move only the quote.
            // This exercises the actual WatchRow -> Canvas integration.
            for (index, info) in infos.enumerated() {
                let base = Double(index + 1) * 100
                let firstMinute = info.symbol.market == .kr ? 480 : 570
                let frozen = stride(from: firstMinute, through: 600, by: 2).map { minute -> Candle in
                    let price = base + sin(Double(minute - 480) / 20)
                    return .init(time: at(minute / 60, minute % 60), open: price, high: price, low: price, close: price, volume: 100)
                }
                state.market.apply(sparkline: frozen, for: info.symbol)
                state.market.apply(quotes: [.init(symbol: info.symbol, name: info.name, price: base + 0.5,
                    previousClose: base, sourceID: "synthetic-live", timestamp: at(10, 2))])
            }
            try render(WatchlistView(route: .constant(.list), searchSession: .constant(SearchSession())).environment(state).defaultAppStorage(defaults),
                name: "live-history-fixed-1000-quote-1002", width: 340, height: 380, scheme: .light)
            for (index, info) in infos.enumerated() {
                let base = Double(index + 1) * 100
                state.market.apply(quotes: [.init(symbol: info.symbol, name: info.name, price: base + 2,
                    previousClose: base, sourceID: "synthetic-live", timestamp: at(10, 8))])
            }
            try render(WatchlistView(route: .constant(.list), searchSession: .constant(SearchSession())).environment(state).defaultAppStorage(defaults),
                name: "live-history-fixed-1000-quote-1008", width: 340, height: 380, scheme: .light)
            print("PULSE_TIME_AXIS_SELFTEST ok renders=8")
            return true
        } catch { print("PULSE_TIME_AXIS_SELFTEST failed: \(error.localizedDescription)"); return false }
    }

    static func runUSWatchlistSessions() -> Bool {
        guard CommandLine.arguments.contains("--main-window-demo") else { return false }
        let state = AppState()
        state.prefersMenuHoldings = false
        let defaults = UserDefaults(suiteName: MainWindowDemo.userDefaultsSuite)!
        let night = IntradayTrendSnapshot(candles: [], market: .us, now: .now, usScope: .overnight).session
        let now = night.open.addingTimeInterval(5 * 3_600)
        let current = USWatchlistSession(at: now, regularOnly: false)
        let regular = USWatchlistSession(at: now, regularOnly: true)
        guard current.scope == .overnight, regular.scope == .regular,
              let group = state.sharedWatchlist.createGroup(named: "夜盘验证") else { return false }
        let stocks = [("QQQ", "纳指 100 ETF"), ("NVDA", "英伟达"), ("SOXQ", "费城半导体 ETF")]
        var detailSymbol: SymbolID?
        for (index, stock) in stocks.enumerated() {
            let symbol = SymbolID(market: .us, code: stock.0)
            state.sharedWatchlist.add(.init(symbol: symbol, name: stock.1, type: .equity), to: group)
            let close = Double((index + 1) * 100)
            let missing = index == stocks.count - 1
            let price = missing ? close : close - Double(index) * 4 + 2
            var quote = Quote(symbol: symbol, price: price, previousClose: 900,
                              timestamp: missing ? regular.frame.close : now.addingTimeInterval(-60),
                              marketState: .overnight,
                              regularSession: .init(price: close, previousClose: close + 1),
                              priceSession: missing ? .regular : .overnight)
            let displayed = current.display(quote)
            guard displayed.showsFallback == missing,
                  displayed.quote?.price == price,
                  displayed.quote?.previousClose == (missing ? close + 1 : close),
                  regular.display(quote).quote?.price == close else { return false }
            if missing {
                var previousSession = quote
                previousSession.timestamp = current.frame.open
                previousSession.priceSession = .postMarket
                guard current.display(previousSession).liveQuote == nil else { return false }
            }
            quote.previousClose = missing ? close + 1 : close
            let prior = Self.bars(start: regular.frame.open, minutes: 389, base: close)
            let overnight = missing ? [] : Self.bars(start: night.open, minutes: 295, base: close)
            let candles = prior + overnight
            state.market.apply(quotes: [quote])
            state.market.apply(sparkline: candles, for: symbol)
            state.market.cache(candles: candles, for: CandleCacheKey(symbol: symbol, period: .minute1))
            let priorAll = IntradayTradingSession(market: .us, referenceDate: regular.frame.open, usScope: .all)
            let older = Self.bars(start: priorAll.open, minutes: Int(priorAll.totalMinutes) - 1, base: close, step: 30)
            let current = missing ? [] : Self.bars(start: night.open, minutes: 295, base: close, step: 30)
            state.market.cache(candles: older + current, for: CandleCacheKey(symbol: symbol, period: .minute30))
            if detailSymbol == nil { detailSymbol = symbol }
        }
        guard state.showsUSWatchlistSessionControls, let detailSymbol else { return false }
        do {
            for (name, regularOnly, scheme) in [("night", false, ColorScheme.light), ("regular", true, .dark)] {
                defaults.set(regularOnly, forKey: "pulse.watchlist.usRegularOnly.v1")
                let list = WatchlistView(route: .constant(.list), searchSession: .constant(SearchSession()), referenceDate: now)
                    .environment(state).defaultAppStorage(defaults)
                try render(list, name: "us-\(name)", width: 340, height: 275, scheme: scheme)
            }
            let detail = DetailView(symbol: detailSymbol, route: .constant(.detail(detailSymbol, usScope: .overnight)),
                                    initialUSScope: .overnight).environment(state)
            try render(detail, name: "us-overnight-detail", width: 340, height: 570, scheme: .light)
            let allPeriods = DetailView(symbol: detailSymbol, route: .constant(.detail(detailSymbol, usScope: .all)),
                                        initialPeriod: .minute30, initialUSScope: .all).environment(state)
            try render(allPeriods, name: "us-all-session-detail", width: 340, height: 570, scheme: .light)
            print("PULSE_US_WATCHLIST_SESSION_SELFTEST ok renders=4")
            return true
        } catch {
            print("PULSE_US_WATCHLIST_SESSION_SELFTEST failed: \(error)")
            return false
        }
    }

    private static func bars(start: Date, minutes: Int, base: Double, step: Int = 4) -> [Candle] {
        stride(from: 0, through: minutes, by: step).map { minute in
            let elapsed = Double(minute)
            let price = base + sin(elapsed / 17) + sin(elapsed / 4) * 0.3 + elapsed / 230
            let open = price + sin(elapsed / 21) * 0.7
            return Candle(time: start.addingTimeInterval(elapsed * 60), open: open,
                          high: max(open, price) + 0.25, low: min(open, price) - 0.25,
                          close: price, volume: 100)
        }
    }

    private static func render<V: View>(_ view: V, name: String, width: CGFloat, height: CGFloat, scheme: ColorScheme) throws {
        let frame = NSRect(x: 0, y: 0, width: width, height: height)
        let hosting = NSHostingView(rootView: view.frame(width: width, height: height)
            .environment(\.locale, Locale(identifier: "zh_CN")).environment(\.colorScheme, scheme)
            .background(Color(nsColor: .windowBackgroundColor)))
        hosting.frame = frame
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        hosting.appearance = window.appearance; window.contentView = hosting
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000)); window.orderBack(nil)
        defer { window.orderOut(nil) }
        for _ in 0..<6 { hosting.layoutSubtreeIfNeeded(); hosting.displayIfNeeded(); RunLoop.current.run(until: .now.addingTimeInterval(0.1)) }
        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { throw CocoaError(.fileWriteUnknown) }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
        print("PULSE_TIME_AXIS_RENDER \(name) \(png.base64EncodedString())")
    }
}
#endif
