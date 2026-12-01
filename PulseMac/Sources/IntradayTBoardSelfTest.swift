#if DEBUG
import AppKit
import PulseCore
import SwiftUI

@MainActor
enum IntradayTBoardSelfTest {
    static func run() throws {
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
        _ = try watchlist.deleteTransaction(stock, id: final.id).get()
        try expect(board.snapshot(for: record, quote: nil, now: now).needsReview, "deleted fill invalidates pairing")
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
        board.pickedIDs = [recordID]
        quote.timestamp = .now
        state.market.apply(quotes: [quote, Quote(symbol: etf, price: 1.030, previousClose: 1.032, timestamp: .now)])
        if CommandLine.arguments.contains("--export-render-base64") {
            try render(state: state, scheme: .light, name: "t-board-light.png")
            try render(state: state, scheme: .dark, name: "t-board-dark.png")
            try board.setEstimateLock(for: recordID, price: exitPrice)
            try render(state: state, scheme: .light, name: "t-board-locked.png")
            board.editingID = recordID
            try render(state: state, scheme: .light, name: "t-board-edit-linked.png")
            try board.setEstimateLock(for: searchRow.id, price: 1.05)
            board.editingID = searchRow.id
            try render(state: state, scheme: .light, name: "t-board-edit.png")
        }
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

    private static func render(state: AppState, scheme: ColorScheme, name: String) throws {
        let root = PopoverRootView()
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
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        view.layoutSubtreeIfNeeded()
        let bitmap = try require(view.bitmapImageRepForCachingDisplay(in: view.bounds), "native bitmap")
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let png = try require(bitmap.representation(using: .png, properties: [:]), "native PNG")
        print("PULSE_RENDER_BASE64 \(name) \(png.base64EncodedString())")
    }
}
#endif
