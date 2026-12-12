#if DEBUG
import AppKit
import PulseCore
import SwiftUI

@MainActor
enum IntradayTBoardSelfTest {
    static func run() throws {
        try verifyMixedFees()
        let state = AppState()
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
        quote.timestamp = now.addingTimeInterval(-121)
        result = board.snapshot(for: record, quote: quote, now: now)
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
        try board.add(account: .financing, symbol: stock, direction: .forward, firstPrice: 9.95, quantity: 200, date: time)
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
        try render(state: state, scheme: .dark, name: "menu-quotes-dark.png")
        try render(state: state, scheme: .light, name: "menu-new.png") { view in
            try capture(view, name: "menu-quotes.png")
            try click(in: view, x: 317, y: 135)
            try expect(board.isVisible && !board.showsCompleted && board.expandedID == recordID && !board.isAdding,
                       "T opens the matching record")
            try capture(view, name: "menu-open.png")
            try click(in: view, x: 270, y: 58)
            try expect(board.showsCompleted && board.expandedID == nil, "history clears the expanded row")
            try click(in: view, x: 65, y: 58)
            try expect(!board.isVisible, "quotes tab returns to holdings")
            try click(in: view, x: 317, y: 183)
            try expect(board.isAdding && board.addSymbol == holdings[1].symbol && !board.showsCompleted,
                       "plus opens a draft with the row symbol")
            try expect(board.records(for: store.activeBrokerageAccountID).count == count, "navigation never books fills")
        }
        board.pickedIDs = [recordID]
        try expect(state.selectBrokerageAccount(original), "return to the original demo account with the menu closed")
        try expect(!board.isAdding && board.addSymbol == nil && board.pickedIDs.isEmpty && board.expandedID == nil,
                   "switching accounts clears the previous draft and selection")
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
            for fill in exits { try board.link(fill.id, to: draft, leg: .second) }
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

    private static func render(state: AppState, scheme: ColorScheme, name: String,
                               afterLayout: ((NSView) throws -> Void)? = nil) throws {
        let defaults = try require(UserDefaults(suiteName: MainWindowDemo.userDefaultsSuite), "demo defaults")
        let root = PopoverRootView()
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
