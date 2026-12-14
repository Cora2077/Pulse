#if DEBUG
import AppKit
import PulseCore
import SwiftUI

@MainActor
enum IntradayTBoardSelfTest {
    static func run(panorama: [PanoramaFrame] = []) throws {
        try verifySync()
        try verifyMixedFees()
        let market = PanoramaBoard(id: "a", name: "行业", change: 1.25, turnover: 1, category: 0)
        let old = PanoramaFrame(date: Date(timeIntervalSince1970: 3600), boards: [market],
                                rising: 2, flat: 1, falling: 1, total: 4, expectedBoards: 1)
        let laterFrame = PanoramaFrame(date: old.date.addingTimeInterval(302), boards: [],
                                rising: 1, flat: 1, falling: 2, total: 4, expectedBoards: 1)
        try expect(PanoramaComparison.baseline(for: laterFrame, in: [old, laterFrame])?.date == old.date, "five minute baseline")
        try expect(PanoramaComparison.baseline(for: laterFrame, in: [laterFrame]) == nil, "no invented baseline")
        let moved = PanoramaBoard(id: "a", name: "行业", change: -0.25, turnover: 1, category: 0)
        try expect(PanoramaComparison.changes([moved], since: old).first?.1 == -1.5, "percentage points")
        let state = AppState()
        state.panorama.frames = panorama
        let board = state.intradayT
        let watchlist = state.watchlist
        let account = watchlist.activeBrokerageAccountID
        let stock = SymbolID(market: .sz, code: "002001")
        let etf = SymbolID(market: .sh, code: "510001")
        let now = try require(ISO8601DateFormatter().date(from: "2026-11-30T02:30:00Z"), "fixture date")
        let groupID = try require(watchlist.selectedGroup?.id, "fixture group")
        watchlist.add(SymbolInfo(symbol: stock, name: "示例股票 A", type: .equity), to: groupID)
        watchlist.add(SymbolInfo(symbol: etf, name: "示例 ETF B", type: .etf), to: groupID)

        let estimatedFees = IntradayTFees(commissionRate: 0, minimumCommission: 5, sellTaxRate: 0, transferRate: 0)
        try board.setFees(estimatedFees, account: account, kind: .stock)
        try board.setFees(estimatedFees, account: account, kind: .etf)
        try board.add(account: account, symbol: stock, direction: .reverse, firstPrice: 10.2, quantity: 400, date: now)
        let recordID = try require(board.scrollTargetID, "new row focuses in its account")
        try expect(board.expandedID == nil, "new row leaves results unobstructed")
        var record = try require(board.records(for: account).first, "new record")
        record.targetPrice = Decimal(string: "10.05")
        record.targetNet = 50
        try board.update(record)
        var quote = Quote(symbol: stock, price: 10.1, previousClose: 10.15, timestamp: now, marketState: .regular)
        var result = board.snapshot(for: record, quote: quote, now: now)
        try expect(result.quoteStatus == .live && result.estimatedGross == 40 && result.estimatedNet == 30, "live pre-fee and post-fee result")
        try expect(result.breakEven == Decimal(string: "10.17") && result.targetExitPrice == Decimal(string: "10.05"), "target reverse solver")
        let curve = TProfitSeries(record: record, snapshot: result, fees: estimatedFees)
        try expect(curve.includingLatest([]).last?.net == result.estimatedNet, "reverse curve agrees with row")
        func bar(_ offset: Double, _ price: Double) -> Candle {
            Candle(time: now.addingTimeInterval(offset), open: price, high: price, low: price, close: price)
        }
        let samples = curve.history(minutes: [bar(-60, 10), bar(60, 10.3), bar(60, 10.1), bar(5400, 11),
                                               bar(86400 * 3, 20)],
                                    days: [bar(0, 10), bar(86400, 10.3), bar(172800, 11)],
                                    now: now.addingTimeInterval(172800))
        try expect(samples.map(\.net) == [30, -50] && samples.last?.daily == true,
                   "exclude pre-entry, lunch, future and duplicate samples, use missing day's close")
        quote.timestamp = now.addingTimeInterval(-121)
        result = board.snapshot(for: record, quote: quote, now: now)
        try expect(TProfitSeries(record: record, snapshot: result, fees: estimatedFees).includingLatest([]).isEmpty,
                   "stale quote cannot extend history")
        try expect(result.quoteStatus == .stale && result.estimatedNet == nil && result.netAtTarget == 50, "stale quote retains manual scenario")
        quote.timestamp = now.addingTimeInterval(5)
        try expect(board.snapshot(for: record, quote: quote, now: now).quoteStatus == .live, "minor clock skew stays live")
        quote.timestamp = now.addingTimeInterval(31)
        try expect(board.snapshot(for: record, quote: quote, now: now).quoteStatus == .stale, "future quote cannot drive the estimate")

        quote.timestamp = now
        let lunch = now.addingTimeInterval(7200)
        let saturday = lunch.addingTimeInterval(5 * 86400)
        for date in [lunch, saturday] {
            let stale = board.snapshot(for: record, quote: quote, now: date)
            try expect(stale.quoteStatus == .stale && stale.estimatedNet == nil, "break cannot revive an old tick")
        }
        quote.timestamp = now.addingTimeInterval(3600)
        try expect(board.snapshot(for: record, quote: quote, now: lunch).quoteStatus == .reference, "morning close")
        quote.timestamp = now.addingTimeInterval(4 * 86400 + 16200)
        try expect(board.snapshot(for: record, quote: quote, now: saturday).quoteStatus == .reference, "Friday close")
        let fridayClose = quote.timestamp
        let monday = fridayClose.addingTimeInterval(3 * 86400 - 6 * 3600)
        for minutes in [75, 95] {
            quote.timestamp = fridayClose.addingTimeInterval(Double(minutes * 60))
            for check in [fridayClose.addingTimeInterval(7 * 3600), saturday, monday] {
                let reference = board.snapshot(for: record, quote: quote, now: check)
                try expect(reference.quoteStatus == .reference && reference.estimatedGross == 40
                           && reference.estimatedNet == 30, "late Friday snapshot supports pre-open estimates")
            }
        }
        try expect(board.snapshot(for: record, quote: quote, now: monday.addingTimeInterval(900)).quoteStatus == .stale,
                   "opening auction requires a fresh quote")
        quote.timestamp = fridayClose.addingTimeInterval(-86400 + 4500)
        try expect(board.snapshot(for: record, quote: quote, now: monday).quoteStatus == .stale,
                   "Thursday close cannot stand in for Friday")
        quote.timestamp = fridayClose
        quote.sourceDelay = 900
        try expect(board.snapshot(for: record, quote: quote, now: saturday).quoteStatus == .stale, "delayed close")
        quote.sourceDelay = nil
        quote.timestamp = now.addingTimeInterval(31)
        let ledgerBeforeLock = watchlist.item(for: stock)?.transactions
        do {
            try board.setEstimateLock(for: recordID, price: Decimal(string: "10.123"))
            throw Check.failed("locked estimate accepted an invalid stock tick")
        } catch IntradayTBoardStore.Failure.invalidInput { }
        let exitPrice = try require(Decimal(string: "10.05"), "manual exit price")
        try board.setEstimateLock(for: recordID, price: exitPrice)
        let locked = try require(board.records(for: account).first, "locked record")
        let estimate = board.snapshot(for: locked, quote: quote, now: now)
        try expect(board.showsCompleted && board.scrollTargetID == recordID && board.expandedID == nil,
                   "quick lock reveals the completed row without expanding it")
        try expect(estimate.estimatedNet == 50 && estimate.realizedNet == nil, "manual exit freezes the estimate only")
        var correctedLock = locked
        correctedLock.lockedPrice = 10.1
        try board.edit(correctedLock, expected: locked)
        let editedLock = try require(board.records(for: account).first, "edited lock")
        try expect(editedLock == correctedLock && board.showsCompleted
                   && board.snapshot(for: editedLock, quote: nil, now: now).estimatedNet == 30,
                   "editing the exit preserves the lock and recalculates the result")
        do {
            try board.edit(locked, expected: locked)
            throw Check.failed("stale edit overwrote changed record")
        } catch IntradayTBoardStore.Failure.missingRecord { }
        try board.edit(locked, expected: editedLock)
        try expect(watchlist.item(for: stock)?.transactions == ledgerBeforeLock, "quick lock does not touch the ledger")
        // One-click flip from a locked reverse T starts an open forward T at the locked exit price.
        let flippedFromLock = try board.flipDirection(from: recordID, now: now)
        try expect(flippedFromLock.direction == .forward
                   && flippedFromLock.firstPrice == exitPrice
                   && flippedFromLock.quantity == locked.quantity
                   && flippedFromLock.symbol == stock
                   && flippedFromLock.account == account
                   && !flippedFromLock.hasLinkedFills
                   && !board.showsCompleted
                   && board.scrollTargetID == flippedFromLock.id
                   && board.records(for: account).contains(where: { $0.id == recordID && $0.lockedPrice == exitPrice }),
                   "flipping a locked reverse T creates an open forward T and preserves the completed row")
        do {
            _ = try board.flipDirection(from: flippedFromLock.id, now: now)
            throw Check.failed("incomplete open row should not flip")
        } catch IntradayTBoardStore.Failure.invalidInput { }
        try board.remove(flippedFromLock.id)
        try board.setEstimateLock(for: recordID, price: nil)
        try expect(!board.showsCompleted && board.draftExitPrices[recordID] == "10.05", "unlock returns to the open row with its last price")
        var correctedFirst = record
        correctedFirst.direction = .forward
        correctedFirst.firstPrice = 10
        correctedFirst.quantity = 300
        correctedFirst.date = now.addingTimeInterval(-86400)
        try board.edit(correctedFirst, expected: record)
        let editedFirst = try require(board.records(for: account).first, "edited first leg")
        quote.timestamp = now
        try expect(editedFirst == correctedFirst && board.draftExitPrices[recordID] == nil
                   && board.snapshot(for: editedFirst, quote: quote, now: now).estimatedNet == 20
                   && watchlist.item(for: stock)?.transactions == ledgerBeforeLock,
                   "first-leg edit preserves identity and targets, recalculates, and leaves the ledger intact")
        try board.edit(record, expected: editedFirst)

        let first = PositionTransaction(kind: .sell, price: 10.2, quantity: 400, date: now, fee: 5)
        let partial = PositionTransaction(kind: .buy, price: 10.1, quantity: 200, date: now, fee: 3)
        let final = PositionTransaction(kind: .buy, price: 10.05, quantity: 200, date: now, fee: 2)
        watchlist.addTransaction(stock, PositionTransaction(kind: .buy, price: 9, quantity: 1_000,
            date: now.addingTimeInterval(-86400), fee: 5))
        for fill in [first, partial, final] { watchlist.addTransaction(stock, fill) }
        try board.link(first.id, to: record, leg: .first)
        board.linkRecorded(partial, to: record.id, leg: .second, account: account)
        try expect(board.recordedFillNotice == nil, "recorded fill links on return from entry")
        record = try require(board.records(for: account).first, "partially paired record")
        result = board.snapshot(for: record, quote: nil, now: now)
        try expect(result.pairedQuantity == 200 && result.openQuantity == 200
            && result.realizedTodayNet == Decimal(string: "14.50"), "partial quantity and actual fees")
        // Locking the open remainder combines paired realized amounts with the locked estimate.
        try board.setEstimateLock(for: record.id, price: Decimal(string: "10.05"))
        let partlyLocked = try require(board.records(for: account).first, "partially paired and locked record")
        let combined = board.snapshot(for: partlyLocked, quote: nil, now: now)
        let split = IntradayTBoardView.Amounts([.init(record: partlyLocked, snapshot: combined)])
        try expect(split.verified == [14.5] && split.estimated == [22.5], "locked remainder and verified pair remain separate")
        try expect(combined.isCompleted(partlyLocked)
                   && combined.displayedQuantity(for: partlyLocked) == 400
                   && combined.displayedGross(for: partlyLocked) == 50
                   && combined.displayedNet(for: partlyLocked) == 37,
                   "partially paired locked row combines paired and locked amounts")
        try board.setEstimateLock(for: record.id, price: nil)
        record = try require(board.records(for: account).first, "unlocked partial record")
        do {
            try board.link(partial.id, to: record, leg: .second)
            throw Check.failed("duplicate fill reuse")
        } catch IntradayTBoardStore.Failure.conflictingFill { }
        try board.link(final.id, to: record, leg: .second)
        record = try require(board.records(for: account).first, "completed record")
        result = board.snapshot(for: record, quote: nil, now: now)
        try expect(result.pairedQuantity == 400 && result.openQuantity == 0 && result.realizedNet == 40
                   && result.exitPrice == Decimal(string: "10.08"), "two actual outgoing fills and tick-rounded exit average")
        let flippedFromPaired = try board.flipDirection(from: recordID, now: now)
        try expect(flippedFromPaired.direction == .forward
                   && flippedFromPaired.firstPrice == Decimal(string: "10.08")
                   && flippedFromPaired.quantity == 400
                   && !flippedFromPaired.hasLinkedFills
                   && board.snapshot(for: record, quote: nil, now: now).realizedNet == 40
                   && !board.snapshot(for: record, quote: nil, now: now).needsReview,
                   "flipping a paired record uses its fill average without over-reserving ledger fills")
        try board.remove(flippedFromPaired.id)
        var invalidEdit = record
        invalidEdit.quantity = 100
        do {
            try board.edit(invalidEdit, expected: record)
            throw Check.failed("board edit changed a linked quantity")
        } catch IntradayTBoardStore.Failure.conflictingFill { }
        var correctedFill = final
        correctedFill.price = 10
        _ = try watchlist.updateTransaction(stock, correctedFill).get()
        board.focusAfterFillEdit(recordID, account: account)
        try expect(board.showsCompleted && board.editingID == recordID
                   && board.snapshot(for: record, quote: nil, now: now).realizedNet == 50,
                   "ledger correction returns to the completed record and recalculates the paired result")
        try expect(PositionReturnRoute.intradayT(recordID, .second).tradeEditBackRoute(for: stock) == .list
                   && PositionReturnRoute.intradayT(recordID, nil).tradeEditBackRoute(for: stock)
                       == .transactions(stock, .intradayT(recordID, nil)),
                   "direct linked fill edits return to the board and log edits return to the log")
        var unverified = final
        unverified.fee = nil
        _ = try watchlist.updateTransaction(stock, unverified).get()
        result = board.snapshot(for: record, quote: nil, now: now)
        try expect(result.pendingFeeFillsToday == 1 && result.realizedTodayNet == Decimal(string: "14.50"), "fees pending are excluded and counted")
        try expect(result.realizedNet == nil && result.displayedNet(for: record) == nil, "incomplete net is not the full net")
        unverified.fee = 0
        _ = try watchlist.updateTransaction(stock, unverified).get()
        try expect(board.snapshot(for: record, quote: nil, now: now).realizedNet == 42, "explicit zero fee resolves the whole row")
        _ = try watchlist.deleteTransaction(stock, id: final.id).get()
        try expect(board.snapshot(for: record, quote: nil, now: now).needsReview, "deleted fill invalidates pairing")
        board.open(stock, account: account)
        try expect(board.expandedID == recordID && !board.isAdding, "a broken fill opens for review instead of starting another T")
        board.focusAfterFillEdit(recordID, account: account)
        try expect(!board.showsCompleted && board.editingID == recordID, "changed pairing opens its review row")
        try board.unlink(final.id, from: record, leg: .second)

        try board.add(account: account, symbol: etf, direction: .forward,
                      firstPrice: try require(Decimal(string: "1.015"), "ETF price"), quantity: 1_000, date: now)
        let other = try require(BrokerageAccountID.allCases.first { $0 != account }, "alternate account")
        try expect(board.records(for: other).isEmpty && board.fees(for: other, kind: .stock) == nil, "account isolation")
        let defaults = try require(UserDefaults(suiteName: MainWindowDemo.userDefaultsSuite), "isolated defaults")
        let reopened = IntradayTBoardStore(defaults: defaults, watchlist: watchlist, shared: state.sharedWatchlist)
        try expect(reopened.records(for: account) == board.records(for: account), "persisted records")
        try expect(reopened.fees(for: account, kind: .etf) == estimatedFees, "persisted fees")
        try expect(board.grouping(forCompleted: false) == .none && board.grouping(forCompleted: true) == .none,
                   "existing archives start ungrouped")
        board.setGrouping(.direction, forCompleted: false)
        board.setGrouping(.date, forCompleted: true)
        let restoredGrouping = IntradayTBoardStore(defaults: defaults, watchlist: watchlist, shared: state.sharedWatchlist)
        try expect(restoredGrouping.grouping(forCompleted: false) == .direction
                   && restoredGrouping.grouping(forCompleted: true) == .date,
                   "open and completed grouping preferences persist independently")
        board.setGrouping(.none, forCompleted: false)
        try expect(board.grouping(forCompleted: true) == .date && board.records(for: account) == reopened.records(for: account),
                   "changing grouping leaves the other tab, records and order untouched")
        board.setGrouping(.none, forCompleted: true)
        try verifyGroupOrder(using: record)

        let discovered = try require(MainWindowDemo.search("588007").first, "external ETF search result")
        try expect(!board.candidates(for: account).contains { $0.symbol == discovered.symbol }, "search fixture starts outside the watchlist")
        try board.add(account: account, symbol: discovered.symbol, direction: .forward,
                      firstPrice: 1, quantity: 1_000, date: now, searchResult: discovered)
        let searchRow = try require(board.records(for: account).first { $0.symbol == discovered.symbol }, "search result is stored")
        try expect(searchRow.displayName == discovered.name && board.position(for: searchRow) == nil,
                   "search adds a board record without adding a watchlist position")
        try board.setFees(nil, account: account, kind: .etf)
        let outsideQuote = Quote(symbol: discovered.symbol, price: 1.05, previousClose: 1.1, timestamp: now)
        let referenced = board.snapshot(for: searchRow, quote: outsideQuote, now: now)
        try expect(referenced.estimatedGross == 50 && referenced.estimatedNet == 40 && referenced.usesReferenceFees,
                   "reference ETF fee makes both amounts visible before configuring fees")
        try board.setEstimateLock(for: searchRow.id, price: Decimal(string: "1.050"))
        let flippedFromForward = try board.flipDirection(from: searchRow.id, now: now)
        try expect(flippedFromForward.direction == .reverse
                   && flippedFromForward.firstPrice == Decimal(string: "1.050")
                   && flippedFromForward.security == .etf
                   && flippedFromForward.quantity == 1_000,
                   "flipping a completed forward ETF T creates an open reverse ETF T at the exit price")
        try board.remove(flippedFromForward.id)
        try board.setEstimateLock(for: searchRow.id, price: nil)
        try verifyReordering(state: state, account: account, group: groupID, at: now)

        board.isVisible = true
        board.showsCompleted = false
        board.expandedID = nil
        board.editingID = nil
        board.pickedIDs = []
        let renderTime = Date.now
        quote.timestamp = TradingCalendar.state(of: .sh, at: renderTime) == .regular ? renderTime
            : IntradayTBoardStore.referenceClose(market: .sh, now: renderTime) ?? renderTime
        if IntradayTBoardStore.marketCalendar.component(.hour, from: quote.timestamp) == 15,
           renderTime.timeIntervalSince(quote.timestamp) >= 4500 {
            quote.timestamp.addTimeInterval(4500)
        }
        state.market.apply(quotes: [quote, Quote(symbol: etf, price: 1.030, previousClose: 1.032, timestamp: quote.timestamp)])
        if CommandLine.arguments.contains("--export-render-base64") {
            try verifyMenu(state: state, stock: stock, at: quote.timestamp)
            try render(state: state, scheme: .light, name: "t-board-light.png")
            try render(state: state, scheme: .dark, name: "t-board-dark.png")
            try board.setEstimateLock(for: recordID, price: exitPrice)
            try render(state: state, scheme: .light, name: "t-board-locked.png")
            board.editingID = recordID
            try render(state: state, scheme: .light, name: "t-board-edit-linked.png")
            try board.setEstimateLock(for: searchRow.id, price: 1.05)
            board.editingID = searchRow.id
            try render(state: state, scheme: .light, name: "t-board-edit.png")
            try renderGrouping(state: state, symbol: etf)
        }
    }

    private static func verifyMenu(state: AppState, stock: SymbolID, at time: Date) throws {
        let board = state.intradayT
        let store = state.watchlist
        board.resetSelection()
        board.isVisible = false
        let original = store.activeBrokerageAccountID
        _ = store.enableBrokerageAccounts()
        try expect(state.selectBrokerageAccount(.financing), "switch to empty demo account")
        try expect(!state.showsMenuHoldings && state.menuQuoteItems == state.sharedWatchlist.items, "empty account falls back to groups")
        let group = try require(store.selectedGroupID, "empty account group")
        store.add(SymbolInfo(symbol: stock, name: "示例股票 A", type: .equity), to: group)
        store.addTransaction(stock, .init(kind: .buy, price: 9, quantity: 200, date: time, fee: 5))
        let start = try require(ISO8601DateFormatter().date(from: "2026-11-30T01:30:00Z"), "curve start")
        let minuteBars: [Candle] = (0..<120).map { n in
            let x = Double(n)
            let price = 9.92 + x * 0.0016 + sin(x / 5) * 0.018 + sin(x * 1.3) * 0.009
            return Candle(time: start.addingTimeInterval(x * 60), open: price, high: price, low: price, close: price)
        }
        state.market.cache(candles: minuteBars, for: CandleCacheKey(symbol: stock, period: .minute1, adjustment: .none))
        let days: [Candle] = [1, 2, 3, 4, 7, 8, 9, 10, 11].map { offset in
            let price = 10.08 + sin(Double(offset)) * 0.04
            return Candle(time: start.addingTimeInterval(Double(offset * 86400)),
                          open: price, high: price, low: price, close: price)
        }
        state.market.cache(candles: days, for: CandleCacheKey(symbol: stock, period: .day, adjustment: .none))
        try board.add(account: .financing, symbol: stock, direction: .forward, firstPrice: 9.95, quantity: 200, date: start)
        let recordID = try require(board.scrollTargetID, "new T for the active account")
        state.settings.setMenuBarPanelHeight(620)
        state.settings.watchRowMetricMode = .changePercent
        let defaults = try require(UserDefaults(suiteName: MainWindowDemo.userDefaultsSuite), "isolated quote preferences")
        defaults.set(WatchlistOrderMode.manual.rawValue, forKey: "pulse.watchlist.orderMode.v1")
        let names = ["海风科技", "晨光能源", "远山股份", "云帆材料", "星河电子", "北辰电力", "青禾制造", "江南汽车"]
        for (index, name) in names.enumerated() {
            let symbol = SymbolID(market: .sh, code: String(600101 + index))
            store.add(SymbolInfo(symbol: symbol, name: name, type: .equity), to: group)
            let base = 12.0 + Double(index * 7)
            store.addTransaction(symbol, .init(kind: .buy, price: base, quantity: 100, date: time, fee: 5))
            let direction = index.isMultiple(of: 2) ? 1.0 : -1.0
            let bars: [Candle] = (0..<48).map { n in
                let x = Double(n)
                let delta = direction * (x / 40 + sin(x / 4 + Double(index)) * 0.45 + sin(x * 1.4) * 0.15)
                let price = base * (1 + delta * 0.02)
                let date = time.addingTimeInterval((x - 47) * 300 - (n < 24 ? 5400 : 0))
                return .init(time: date, open: price, high: price, low: price, close: price, volume: 100)
            }
            if index == 0 {
                let sample = bars.map { candle -> Candle in
                    let value = 10.10 + (bars.last!.close - candle.close) * 0.45
                    return .init(time: candle.time, open: value, high: value, low: value, close: value, volume: 100)
                }
                state.market.apply(sparkline: sample, for: stock)
            }
            state.market.apply(sparkline: bars, for: symbol)
            state.market.apply(quotes: [Quote(symbol: symbol, price: bars.last!.close, previousClose: base, timestamp: time)])
        }
        let holdings = state.menuQuoteItems
        try expect(state.showsMenuHoldings && holdings.count == 9 && holdings.first?.symbol == stock,
                   "default quotes show only the active account's holdings")
        let count = board.records(for: store.activeBrokerageAccountID).count
        if CommandLine.arguments.contains("--panorama-preview") {
            try expect(!state.panorama.frames.isEmpty, "read shared market snapshots")
            let demo = try require(UserDefaults(suiteName: MainWindowDemo.userDefaultsSuite), "panorama demo defaults")
            let key = "pulse.panorama.favorites"
            let previous = demo.string(forKey: key)
            defer { demo.set(previous, forKey: key) }
            demo.removeObject(forKey: key)
            state.panorama.visible = true
            try render(state: state, scheme: .light, name: "panorama-replay.png") { view in
                try capture(view, name: "panorama.png")
                let firstY: CGFloat = PanoramaComparison.baseline(for: state.panorama.frames.last!, in: state.panorama.frames) == nil ? 257 : 277
                try click(in: view, x: 22, y: firstY)
                try expect(demo.string(forKey: key)?.isEmpty == false, "favorite saved")
                try capture(view, name: "panorama-favorites.png")
                try click(in: view, x: 22, y: 258)
                try expect(demo.string(forKey: key) == "", "favorite removed")
                func scrollView(_ root: NSView) -> NSScrollView? {
                    if let scroll = root as? NSScrollView, scroll.documentView?.frame.height ?? 0 > 550 { return scroll }
                    for child in root.subviews {
                        if let scroll = scrollView(child) { return scroll }
                    }
                    return nil
                }
                if let scroll = scrollView(view) {
                    scroll.contentView.scroll(to: NSPoint(x: 0, y: 260))
                    settle(view)
                    try capture(view, name: "panorama-scrolled.png")
                    scroll.contentView.scroll(to: .zero)
                    settle(view)
                }
                try click(in: view, x: 65, y: firstY)
                try capture(view, name: "panorama-leader.png")
                try click(in: view, x: 92, y: 211)
                try capture(view, name: "panorama-heat.png")
                try click(in: view, x: 143, y: 211)
                try capture(view, name: "panorama-rotation.png")
                try click(in: view, x: 34, y: 211)
                try click(in: view, x: 315, y: 211)
                try capture(view, name: "panorama-all.png")
                try click(in: view, x: 22, y: 268)
                try expect(demo.string(forKey: key)?.isEmpty == false, "favorite added from search list")
                try capture(view, name: "panorama-all-star.png")
                try click(in: view, x: 315, y: 211)
                try click(in: view, x: 95, y: 557)
            }
            try render(state: state, scheme: .dark, name: "panorama-dark.png")
            state.panorama.visible = false
        }
        try render(state: state, scheme: .light, name: "t-fees.png", route: .settings) { view in
            try capture(view, name: "t-fees-closed.png")
            try click(in: view, x: 34, y: 237)
            RunLoop.current.run(until: .now.addingTimeInterval(0.5))
            try capture(view, name: "t-fees-stock.png")
            try click(in: view, x: 94, y: 284)
            RunLoop.current.run(until: .now.addingTimeInterval(0.25))
            try capture(view, name: "t-fees-etf.png")
            let originalFee = board.fees(for: original, kind: .etf)
            try click(in: view, x: 289, y: 385)
            try expect(board.fees(for: .financing, kind: .etf) == .reference(for: .etf)
                       && board.fees(for: .financing, kind: .stock) == nil
                       && board.fees(for: original, kind: .etf) == originalFee, "save only the selected ETF fee")
            try capture(view, name: "t-fees-saved.png")
            try click(in: view, x: 62, y: 385)
            try expect(board.fees(for: .financing, kind: .etf) == nil
                       && store.activeBrokerageAccountID == .financing, "restore the ETF reference without changing accounts")
        }
        try render(state: state, scheme: .dark, name: "menu-quotes-dark.png")
        try render(state: state, scheme: .light, name: "menu-new.png") { view in
            try capture(view, name: "menu-quotes.png")
            let firstGroup = try require(state.sharedWatchlist.groups.first, "first shared group")
            try click(in: view, x: 76, y: 93)
            try expect(!state.showsMenuHoldings && state.sharedWatchlist.selectedGroupID == firstGroup.id,
                       "one click selects the first shared group")
            try capture(view, name: "menu-group.png")
            try click(in: view, x: 30, y: 93)
            try expect(state.showsMenuHoldings, "one click returns to holdings")
            try click(in: view, x: 317, y: 163)
            try expect(board.isVisible && !board.showsCompleted && board.expandedID == recordID && !board.isAdding,
                       "T opens the matching record")
            try capture(view, name: "menu-open.png")
            try render(state: state, scheme: .dark, name: "menu-open-dark.png")
            try click(in: view, x: 270, y: 58)
            try expect(board.showsCompleted && board.expandedID == nil, "history clears the expanded row")
            try click(in: view, x: 65, y: 58)
            try expect(!board.isVisible, "quotes tab returns to holdings")
            try click(in: view, x: 317, y: 211)
            try expect(board.isAdding && board.addSymbol == holdings[1].symbol && !board.showsCompleted,
                       "plus opens a draft with the row symbol")
            try expect(board.records(for: store.activeBrokerageAccountID).count == count, "navigation never books fills")
        }
        board.pickedIDs = [recordID]
        try expect(state.selectBrokerageAccount(original), "return to the original demo account with the menu closed")
        try expect(!board.isAdding && board.addSymbol == nil && board.pickedIDs.isEmpty && board.expandedID == nil,
                   "switching accounts clears the previous draft and selection")
    }

    /// Exercise the actual coordinated file path using two disposable Mac profiles.
    static func verifyFolder() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let bookmark = try folder.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        let names = ["a", "b"].map { "fff.t.folder.\($0).\(UUID())" }
        let domains = try names.map { try require(UserDefaults(suiteName: $0), "folder profile") }
        defer { for (profile, name) in zip(domains, names) { profile.removePersistentDomain(forName: name) } }
        let profiles = domains.map { defaults in
            defaults.set(bookmark, forKey: "pulse.folderSync.bookmark.v1")
            let store = WatchlistStore(defaults: defaults)
            let board = IntradayTBoardStore(defaults: defaults, watchlist: store,
                                           shared: SharedWatchlist(store: store, defaults: defaults))
            return (store, board, FolderSyncController(store: store, board: board, defaults: defaults))
        }
        let (ledgerA, a, syncA) = profiles[0], (ledgerB, b, syncB) = profiles[1]
        // New installations have different default group UUIDs. Start with
        // identical ledgers so any change below is attributable to the board.
        _ = ledgerB.applySyncSnapshot(ledgerA.syncSnapshot())
        let before = [ledgerA.syncSnapshot(), ledgerB.syncSnapshot()]
        try expect(before[0] == before[1], "identical ledger fixtures")
        func waitForSync(_ controller: FolderSyncController) async throws {
            for _ in 0..<200 where controller.isSyncing { try await Task.sleep(for: .milliseconds(25)) }
            try expect(!controller.isSyncing && controller.lastError == nil,
                       controller.lastError ?? "folder sync timed out")
        }
        let symbol = SymbolID(market: .sh, code: "600002")
        try a.add(account: .unassigned, symbol: symbol, direction: .forward, firstPrice: 10, quantity: 100,
                  date: .now, searchResult: SymbolInfo(symbol: symbol, name: "Fixture", type: .equity))
        let id = try require(a.scrollTargetID, "fixture")
        syncA.syncNow()
        try await waitForSync(syncA)
        syncB.syncNow()
        try await waitForSync(syncB)
        try expect(b.records(for: .unassigned).first?.id == id, "second Mac reads the first Mac's file")
        syncA.syncNow()
        try await waitForSync(syncA)
        try expect(before == [ledgerA.syncSnapshot(), ledgerB.syncSnapshot()], "identical ledger baseline")
        try b.setEstimateLock(for: id, price: 12)
        // Let the debounce publish this board-only edit, without a manual sync on B.
        try await Task.sleep(for: .seconds(2))
        try await waitForSync(syncB)
        syncA.syncNow()
        try await waitForSync(syncA)
        try expect(a.records(for: .unassigned).first?.lockedPrice == 12, "lock returns via unchanged ledger")
        try expect(before == [ledgerA.syncSnapshot(), ledgerB.syncSnapshot()], "no ledger change")
        func correctLock(_ board: IntradayTBoardStore, to price: Decimal) throws {
            let current = try require(board.records(for: .unassigned).first, "locked fixture")
            var draft = current
            draft.lockedPrice = price
            try board.edit(draft, expected: current)
        }
        try correctLock(a, to: 13)
        try correctLock(b, to: 14)
        syncA.syncNow()
        try await waitForSync(syncA)
        syncB.syncNow()
        try await waitForSync(syncB)
        let conflict = try require(syncB.boardConflicts.first, "both versions require confirmation")
        syncB.resolveBoardConflict(conflict, useRemote: false)
        try await waitForSync(syncB)
        syncA.syncNow()
        try await waitForSync(syncA)
        try expect(syncB.boardConflicts.isEmpty && a.records(for: .unassigned).first?.lockedPrice == 14,
                   "confirmed resolution reaches peer")
        try a.remove(id)
        syncA.syncNow()
        try await waitForSync(syncA)
        syncB.syncNow()
        try await waitForSync(syncB)
        try expect(b.records(for: .unassigned).isEmpty, "deletion crosses folder")
    }

    private static func verifyClocks() throws {
        let a = UUID().uuidString.lowercased(), b = UUID().uuidString.lowercased()
        let left = try IntradayTSyncClock().advanced(by: a)
        let right = try IntradayTSyncClock().advanced(by: b)
        let both = left.merged(with: right)
        try expect(left.relation(to: right) == .concurrent && both == right.merged(with: left), "parallel updates")
        try expect(both.relation(to: left) == .after && right.relation(to: both) == .before, "merged clock")
        try expect(both.relation(to: both) == .equal && both.merged(with: both) == both, "idempotent clock")
        let decoded = try JSONDecoder().decode(IntradayTSyncClock.self, from: JSONEncoder().encode(both))
        try expect(decoded == both && decoded.isValid, "persisted clock")
        for invalid in [[:], [a: 0], [a: UInt64.max], ["bad": 1]] {
            try expect(!IntradayTSyncClock(counters: invalid).isValid, "reject malformed clock")
        }
        do {
            _ = try IntradayTSyncClock(counters: [a: UInt64.max - 1]).advanced(by: a)
            throw Check.failed("counter overflow")
        } catch IntradayTSyncClock.ValidationError.overflow {}
    }

    private static func verifySync() throws {
        try verifyClocks()
        let suites = (0..<3).map { _ in "fff.t.sync.\(UUID())" }
        let domains = try suites.map { try require(UserDefaults(suiteName: $0), "sync profile") }
        defer { for (domain, name) in zip(domains, suites) { domain.removePersistentDomain(forName: name) } }
        let stores = domains.map { WatchlistStore(defaults: $0) }
        func make(_ index: Int) -> IntradayTBoardStore {
            IntradayTBoardStore(defaults: domains[index], watchlist: stores[index],
                shared: SharedWatchlist(store: stores[index], defaults: domains[index]))
        }
        let a = make(0), b = make(1), c = make(2)
        let symbol = SymbolID(market: .sh, code: "600002")
        let info = SymbolInfo(symbol: symbol, name: "同步测试", type: .equity)
        let account = BrokerageAccountID.unassigned
        let ledger = stores.map { $0.syncSnapshot() }
        var notifications = 0
        a.onLocalSyncChange = { notifications += 1 }
        func add(_ board: IntradayTBoardStore, _ price: Decimal) throws -> UUID {
            try board.add(account: account, symbol: symbol, direction: .forward, firstPrice: price,
                          quantity: 100, date: .now, searchResult: info)
            return try require(board.scrollTargetID, "sync fixture id")
        }
        let id = try add(a, 10)
        let first = try a.syncData()
        var legacy = try require(JSONSerialization.jsonObject(with: first) as? [String: Any], "legacy fixture")
        legacy.removeValue(forKey: "revisions")
        let legacyData = try JSONSerialization.data(withJSONObject: legacy)
        let key = "pulse.intradayTBoard.v1"
        domains[2].set(legacyData, forKey: key)
        let copy = make(2)
        let migrated = try copy.mergeSyncData(make(2).syncData())
        try expect(!migrated.changed && migrated.conflicts.isEmpty && copy.records(for: account).count == 1,
                   "two copies of the same pre-sync board match")
        domains[2].removeObject(forKey: key)
        try expect(notifications == 1, "board-only commit schedules sync")
        _ = try b.mergeSyncData(first)
        let replay = try b.mergeSyncData(first)
        try expect(!replay.changed && b.records(for: account).count == 1, "replay cannot duplicate a row")
        try a.setEstimateLock(for: id, price: 11)
        let other = try add(b, 20)
        try b.setFees(.reference(for: .stock), account: account, kind: .stock)
        _ = try b.mergeSyncData(a.syncData())
        _ = try a.mergeSyncData(b.syncData())
        try expect(notifications == 2 && a.records(for: account) == b.records(for: account)
            && a.records(for: account).count == 2 && a.fees(for: account, kind: .stock) != nil, "merge independent changes")
        let beforeDelete = try a.syncData()
        try a.remove(id)
        _ = try b.mergeSyncData(a.syncData())
        _ = try c.mergeSyncData(b.syncData())
        _ = try c.mergeSyncData(beforeDelete)
        try expect(make(2).records(for: account).map(\.id) == [other], "stale file cannot resurrect deletion after restart")
        try a.setEstimateLock(for: other, price: 21)
        try b.setEstimateLock(for: other, price: 22)
        let conflict = try require(a.mergeSyncData(b.syncData()).conflicts.first, "simultaneous locks require review")
        try expect(a.records(for: account).first?.lockedPrice == 21, "no silent overwrite")
        if CommandLine.arguments.contains("--export-render-base64") {
            try renderConflict(conflict)
        }
        let resolved = try a.mergeSyncData(b.syncData(), resolving: (conflict, true))
        _ = try b.mergeSyncData(a.syncData())
        try expect(resolved.conflicts.isEmpty && a.records(for: account) == b.records(for: account)
                   && a.records(for: account).first?.lockedPrice == 22, "chosen lock converges")
        try b.remove(other)
        try a.setEstimateLock(for: other, price: nil)
        let deletion = try require(a.mergeSyncData(b.syncData()).conflicts.first, "delete versus edit")
        try a.setEstimateLock(for: other, price: 24)
        do {
            _ = try a.mergeSyncData(b.syncData(), resolving: (deletion, true))
            throw Check.failed("stale resolution")
        } catch IntradayTBoardStore.Failure.missingRecord {}
        let refreshed = try require(a.mergeSyncData(b.syncData()).conflicts.first, "refresh after edit")
        _ = try a.mergeSyncData(b.syncData(), resolving: (refreshed, false))
        _ = try b.mergeSyncData(a.syncData())
        try expect(b.records(for: account).first?.lockedPrice == 24, "local resolution supersedes delete")
        let original = try a.backupData()
        do {
            _ = try a.mergeSyncData(Data("{}".utf8))
            throw Check.failed("accepted malformed peer")
        } catch is DecodingError {}
        let after = try a.backupData()
        try expect(original == after && stores.map { $0.syncSnapshot() } == ledger, "merges preserve ledger and reject corrupt rows")
        let order = a.records(for: account).map(\.id)
        try a.remove(other)
        try a.prepareRestore(original).apply()
        _ = try b.mergeSyncData(a.syncData())
        try expect(b.records(for: account).map(\.id) == order, "explicit restore is a fresh edit")
        print("PULSE_T_SYNC_SELFTEST passed")
    }

    private static func renderConflict(_ conflict: IntradayTBoardStore.SyncConflict) throws {
        let card = IntradayTSyncConflictCard(conflict: .init(peerID: "fixture-id", item: conflict), isWorking: false) { _ in }
        let view = NSHostingView(rootView: card.padding(10).frame(width: 310, height: 300)
            .background(Color(nsColor: .windowBackgroundColor)))
        view.frame = NSRect(x: 0, y: 0, width: 310, height: 300)
        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        settle(view)
        for style in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: style)
            settle(view)
            try capture(view, name: style == .aqua ? "t-sync-conflict-light.png" : "t-sync-conflict-dark.png")
        }
    }

    private static func verifyMixedFees() throws {
        let suite = "fff.t-fees.\(UUID())"
        let defaults = try require(UserDefaults(suiteName: suite), "isolated fee fixture")
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = WatchlistStore(defaults: defaults)
        let board = IntradayTBoardStore(defaults: defaults, watchlist: store,
            shared: SharedWatchlist(store: store, defaults: defaults))
        let symbol = SymbolID(market: .sz, code: "002001")
        store.add(.init(symbol: symbol, name: "Fixture", type: .equity))
        let day = Date.now
        let buy = PositionTransaction(kind: .buy, price: 10, quantity: 200, date: day, fee: 4)
        let sale = PositionTransaction(kind: .sell, price: 11, quantity: 100, date: day, fee: 3)
        var loss = PositionTransaction(kind: .sell, price: 8, quantity: 100, date: day)
        for trade in [buy, sale, loss] { store.addTransaction(symbol, trade) }
        for exits in [[sale, loss], [loss, sale]] {
            try board.add(account: .unassigned, symbol: symbol, direction: .forward, firstPrice: 10, quantity: 200, date: day)
            let draft = try require(board.records(for: .unassigned).first, "fee fixture")
            try board.link(buy.id, to: draft, leg: .first)
            for fill in exits {
                try board.link(fill.id, to: draft, leg: .second)
                let item = try require(board.records(for: .unassigned).first, "chart fee fixture")
                let partial = board.snapshot(for: item, quote: nil, now: day)
                if partial.openQuantity == 100 {
                    let series = TProfitSeries(record: item, snapshot: partial, fees: .reference(for: .stock))
                    try expect(partial.actualEntryFee == 2 && series.net(at: 11) == Decimal(string: "92.439"),
                               "remaining units use allocated actual entry fee and estimated sale fee")
                }
            }
            let record = try require(board.records(for: .unassigned).first, "paired fixture")
            let snapshot = board.snapshot(for: record, quote: nil, now: day)
            let totals = IntradayTBoardView.Amounts([.init(record: record, snapshot: snapshot)])
            try expect(snapshot.realizedGross == -100 && snapshot.displayedNet(for: record) == nil
                       && totals.pending == 1 && totals.verified.isEmpty, "partial fees cannot turn a loss into a gain")
            loss.fee = 0
            _ = try store.updateTransaction(symbol, loss).get()
            try expect(board.snapshot(for: record, quote: nil, now: day).realizedNet == -107, "known zero fee")
            try board.remove(record.id)
            loss.fee = nil
            _ = try store.updateTransaction(symbol, loss).get()
        }
    }

    private static func verifyGroupOrder(using record: IntradayTRecord) throws {
        let formatter = ISO8601DateFormatter()
        let first = try require(formatter.date(from: "2026-11-30T15:59:00Z"), "before market midnight")
        let nextDay = try require(formatter.date(from: "2026-11-30T16:01:00Z"), "after market midnight")
        var reverse = record
        reverse.direction = .reverse
        var forward = record
        forward.id = UUID()
        forward.direction = .forward
        var latest = forward
        latest.id = UUID()
        let rows: [IntradayTBoardView.Row] = [
            .init(record: reverse, snapshot: .init(firstPrice: 10, firstDate: first, openQuantity: 100)),
            .init(record: latest, snapshot: .init(firstPrice: 10, firstDate: nextDay, openQuantity: 100)),
            .init(record: forward, snapshot: .init(firstPrice: 10, firstDate: first, openQuantity: 100))
        ]
        let dateGroups = IntradayTBoardView.Group.make(from: rows, by: .dateDirection)
        try expect(dateGroups.map { $0.rows.map(\.id) } == [[latest.id], [reverse.id, forward.id]],
                   "China trade dates are newest first and keep row order within the date")
        let directionGroups = IntradayTBoardView.Group.make(from: rows, by: .direction)
        try expect(directionGroups.map { $0.rows.map(\.id) } == [[latest.id, forward.id], [reverse.id]],
                   "buy-first and sell-first groups retain the underlying manual order")
    }

    private static func renderGrouping(state: AppState, symbol: SymbolID) throws {
        let board = state.intradayT
        let watchlist = state.watchlist
        let account = watchlist.activeBrokerageAccountID
        let now = Date.now
        let previous = now.addingTimeInterval(-86_400)
        try board.add(account: account, symbol: symbol, direction: .forward, firstPrice: 1.01, quantity: 1000, date: now)
        let paired = try require(board.scrollTargetID, "paired grouping fixture")
        let buy = PositionTransaction(kind: .buy, price: 1.01, quantity: 1000, date: previous, fee: 5)
        let sell = PositionTransaction(kind: .sell, price: 1.03, quantity: 1000, date: now, fee: nil)
        for fill in [buy, sell] { watchlist.addTransaction(symbol, fill) }
        let row = try require(board.records(for: account).first { $0.id == paired }, "grouping fixture record")
        try board.link(buy.id, to: row, leg: .first)
        try board.link(sell.id, to: row, leg: .second)
        let linked = try require(board.records(for: account).first { $0.id == paired }, "linked grouping fixture")
        let snapshot = board.snapshot(for: linked, quote: nil, now: now)
        try expect(snapshot.firstDate == previous && snapshot.exitDate == now && snapshot.pendingFeeFillsToday == 1,
                   "group starts on the actual first-leg day while today's booking uses the second leg")

        try board.add(account: account, symbol: symbol, direction: .reverse, firstPrice: 1.03, quantity: 5000, date: previous)
        let locked = try require(board.scrollTargetID, "locked grouping fixture")
        try board.setEstimateLock(for: locked, price: 1.01)
        board.editingID = nil
        board.pickedIDs = []
        board.setGrouping(.date, forCompleted: true)
        try render(state: state, scheme: .light, name: "t-board-grouped-completed.png")

        try board.add(account: account, symbol: symbol, direction: .reverse, firstPrice: 1.05, quantity: 1000, date: now)
        try board.add(account: account, symbol: symbol, direction: .forward, firstPrice: 1.01, quantity: 1000, date: now)
        let openTarget = try require(board.scrollTargetID, "open grouping fixture")
        board.setGrouping(.dateDirection, forCompleted: false)
        try render(state: state, scheme: .light, name: "t-board-grouped-open-light.png")
        try render(state: state, scheme: .dark, name: "t-board-grouped-open-dark.png")
        try render(state: state, scheme: .light, name: "t-board-grouped-return.png") { view in
            try click(in: view, x: 100, y: 177)
            try click(in: view, x: 315, y: 89)
            try click(in: view, x: 27, y: 120)
            let open = board.records(for: account).filter {
                !board.snapshot(for: $0, quote: nil, now: now).isCompleted($0)
            }
            try expect(board.pickedIDs == Set(open.map(\.id)), "select all still includes collapsed rows")
            try capture(view, name: "t-board-grouped-folded.png")
            board.focusAfterFillEdit(openTarget, account: account)
        }
        board.editingID = nil
        board.pickedIDs = []
        board.setGrouping(.direction, forCompleted: false)
        try render(state: state, scheme: .light, name: "t-board-grouped-direction.png")
    }

    private static func click(in view: NSView, x: CGFloat, y: CGFloat) throws {
        let window = try require(view.window, "native fixture window")
        let point = view.convert(NSPoint(x: x, y: view.isFlipped ? y : view.bounds.height - y), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0),
                "native click")
            window.sendEvent(event)
        }
        settle(view)
    }

    private static func verifyReordering(state: AppState, account: BrokerageAccountID, group: UUID, at date: Date) throws {
        let board = state.intradayT
        let watchlist = state.watchlist
        let symbol = SymbolID(market: .sh, code: "600006")
        watchlist.add(SymbolInfo(symbol: symbol, name: "排序样例", type: .equity), to: group)
        let buy = PositionTransaction(kind: .buy, price: 10, quantity: 3, date: date, fee: 1)
        let sell = PositionTransaction(kind: .sell, price: 11, quantity: 3, date: date, fee: 1)
        watchlist.addTransaction(symbol, buy)
        watchlist.addTransaction(symbol, sell)
        for _ in 0..<3 {
            try board.add(account: account, symbol: symbol, direction: .forward, firstPrice: 10, quantity: 1, date: date)
            let row = try require(board.records(for: account).last, "new split-fill record")
            try board.link(buy.id, to: row, leg: .first)
            try board.link(sell.id, to: row, leg: .second)
        }
        let before = board.records(for: account).filter { $0.symbol == symbol }
        let ids = before.map(\.id)
        let estimates = before.map { board.snapshot(for: $0, quote: nil, now: date).realizedNet }
        try expect(estimates[0] != estimates[1], "split fixture assigns the rounding remainder to one row")
        try board.move(ids[0], to: ids[1], within: Array(ids.prefix(2)), account: account)
        let expectedOrder = [ids[1], ids[0], ids[2]]
        let after = board.records(for: account).filter { $0.symbol == symbol }
        try expect(after.map(\.id) == expectedOrder, "reorder moves only the visible records")
        try expect(after.map { board.snapshot(for: $0, quote: nil, now: date).realizedNet }
                   == [estimates[1], estimates[0], estimates[2]], "visual order does not change fill-fee allocation")
        let defaults = try require(UserDefaults(suiteName: MainWindowDemo.userDefaultsSuite), "isolated defaults")
        let reopened = IntradayTBoardStore(defaults: defaults, watchlist: watchlist, shared: state.sharedWatchlist)
        try expect(reopened.records(for: account).filter { $0.symbol == symbol }.map(\.id) == expectedOrder,
                   "visual order survives reloading the board")
        do {
            try board.move(ids[0], to: ids[1], within: Array(ids.prefix(2)), account: account)
            throw Check.failed("stale reorder overwrote the current order")
        } catch IntradayTBoardStore.Failure.missingRecord { }
        for id in ids { try board.remove(id) }
    }

    private enum Check: Error { case failed(String) }

    private static func expect(_ condition: Bool, _ message: String) throws {
        guard condition else { throw Check.failed(message) }
    }

    private static func require<T>(_ value: T?, _ message: String) throws -> T {
        guard let value else { throw Check.failed(message) }
        return value
    }

    private static func render(state: AppState, scheme: ColorScheme, name: String, route: PopoverRoute = .list,
                               afterLayout: ((NSView) throws -> Void)? = nil) throws {
        let defaults = try require(UserDefaults(suiteName: MainWindowDemo.userDefaultsSuite), "demo defaults")
        let root = PopoverRootView(initialRoute: route)
            .defaultAppStorage(defaults)
            .environment(state)
            .environment(\.pulseHost, .menuBar)
            .environment(\.colorScheme, scheme)
            .frame(width: 340, height: 620)
            .background(Color(nsColor: .windowBackgroundColor))
        let view = NSHostingView(rootView: root)
        view.frame = NSRect(x: 0, y: 0, width: 340, height: 620)
        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        view.appearance = window.appearance
        window.contentView = view
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        settle(view)
        if let afterLayout {
            try afterLayout(view)
            settle(view)
        }
        try capture(view, name: name)
    }

    private static func settle(_ view: NSView) {
        RunLoop.current.run(until: .now.addingTimeInterval(0.1))
        view.layoutSubtreeIfNeeded()
    }

    private static func capture(_ view: NSView, name: String) throws {
        let bitmap = try require(view.bitmapImageRepForCachingDisplay(in: view.bounds), "native bitmap")
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let png = try require(bitmap.representation(using: .png, properties: [:]), "native PNG")
        print("PULSE_RENDER_BASE64 \(name) \(png.base64EncodedString())")
    }
}
#endif
