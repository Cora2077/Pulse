import Foundation
import Observation
import PulseCore

struct IntradayTAllocation: Codable, Equatable {
    var fillID: UUID
    var quantity: Int
}

struct IntradayTRecord: Codable, Equatable, Identifiable {
    var id = UUID()
    var account: BrokerageAccountID
    var symbol: SymbolID
    var security: IntradayTSecurity
    var displayName: String?
    var direction: IntradayTDirection
    var firstPrice: Decimal
    var quantity: Int
    var date: Date
    var targetPrice: Decimal?
    var targetNet: Decimal?
    var lockedPrice: Decimal?
    var firstFillID: UUID?
    var secondFills: [IntradayTAllocation] = []

    var hasLinkedFills: Bool { firstFillID != nil || !secondFills.isEmpty }
}

enum IntradayTLeg: Hashable { case first, second }
enum IntradayTQuoteStatus { case unavailable, stale, reference, live }
enum IntradayTGrouping: String, CaseIterable { case none, direction, date, dateDirection }

struct IntradayTSnapshot {
    var firstPrice: Decimal
    var firstDate: Date
    var openQuantity: Int
    var pairedQuantity = 0
    var realizedGross: Decimal?
    var realizedNet: Decimal?
    var realizedTodayNet: Decimal?
    var pendingFeeFillsToday = 0
    var estimatedNet: Decimal?
    var estimatedGross: Decimal?
    var estimatedFees: Decimal?
    var spreadPercent: Decimal?
    var usesReferenceFees = false
    var breakEven: Decimal?
    var targetExitPrice: Decimal?
    var netAtTarget: Decimal?
    var quoteTime: Date?
    var quotePrice: Decimal?
    var quoteStatus: IntradayTQuoteStatus = .unavailable
    var amountToTarget: Decimal?
    var exitPrice: Decimal?
    var exitDate: Date?
    var needsReview = false
    var feesPending = false

    func isCompleted(_ record: IntradayTRecord) -> Bool {
        !needsReview && (openQuantity == 0 || record.lockedPrice != nil)
    }

    func displayedQuantity(for record: IntradayTRecord) -> Int {
        guard isCompleted(record) else { return openQuantity }
        return record.lockedPrice != nil ? pairedQuantity + openQuantity : pairedQuantity
    }

    func displayedGross(for record: IntradayTRecord) -> Decimal? {
        if isCompleted(record) && record.lockedPrice == nil { return realizedGross }
        guard let estimatedGross else { return nil }
        if record.lockedPrice != nil, let realizedGross {
            return realizedGross + estimatedGross
        }
        return estimatedGross
    }

    func displayedNet(for record: IntradayTRecord) -> Decimal? {
        if isCompleted(record) && record.lockedPrice == nil { return realizedNet }
        guard let estimatedNet else { return nil }
        if record.lockedPrice != nil, pairedQuantity > 0 {
            guard !feesPending, let realizedNet else { return nil }
            return realizedNet + estimatedNet
        }
        return estimatedNet
    }

    func displayedSpreadPercent(for record: IntradayTRecord) -> Decimal? {
        if record.lockedPrice != nil, pairedQuantity > 0 {
            let quantity = displayedQuantity(for: record)
            guard quantity > 0, firstPrice > 0, let gross = displayedGross(for: record) else { return nil }
            return gross / Decimal(quantity) / firstPrice * 100
        }
        return spreadPercent
    }
}

@MainActor
@Observable
final class IntradayTBoardStore {
    private struct FeeKey: Codable, Hashable {
        var account: BrokerageAccountID
        var security: IntradayTSecurity
    }

    private struct Archive: Codable {
        var records: [IntradayTRecord] = []
        var fees: [FeeKey: IntradayTFees] = [:]
        var displayOrders: [BrokerageAccountID: [UUID]]?
    }

    enum Failure: LocalizedError {
        case invalidInput, conflictingFill, missingRecord, unreadableArchive
        var errorDescription: String? {
            switch self {
            case .invalidInput: MainWorkspacePage.copy("请检查标的、价格档位、数量和费率。", "Check the symbol, price tick, quantity, and fees.")
            case .conflictingFill: MainWorkspacePage.copy("成交不匹配、数量不足或已被占用。请核对两侧成交。", "Fill mismatch or insufficient unpaired quantity. Check both fills.")
            case .missingRecord: MainWorkspacePage.copy("这笔记录已变化，请重新打开。", "This record has changed. Open it again.")
            case .unreadableArchive: MainWorkspacePage.copy("无法读取本机做 T 记录。", "The local T board records could not be read.")
            }
        }
    }

    private static let key = "pulse.intradayTBoard.v1"
    private static let openGroupingKey = "pulse.intradayTBoard.openGrouping"
    private static let completedGroupingKey = "pulse.intradayTBoard.completedGrouping"
    private let defaults: UserDefaults
    private let watchlist: WatchlistStore
    private let shared: SharedWatchlist
    private var archive: Archive
    private var openGrouping: IntradayTGrouping
    private var completedGrouping: IntradayTGrouping
    let archiveIsUnreadable: Bool
    var isVisible = false
    var expandedID: UUID?
    var editingID: UUID?
    var scrollTargetID: UUID?
    var addSymbol: SymbolID?
    var isAdding = false
    var showsCompleted = false
    var pickedIDs: Set<UUID> = []
    var recordedFillNotice: String?
    var draftExitPrices: [UUID: String] = [:]
    var draftDirection: IntradayTDirection = .reverse
    var draftFirstPrice = ""
    var draftQuantity = ""
    var draftDate = Date.now
    var draftSearchQuery = ""
    var draftSearchSelection: SymbolInfo?

    init(defaults: UserDefaults, watchlist: WatchlistStore, shared: SharedWatchlist) {
        self.defaults = defaults
        self.watchlist = watchlist
        self.shared = shared
        openGrouping = defaults.string(forKey: Self.openGroupingKey).flatMap(IntradayTGrouping.init(rawValue:)) ?? .none
        completedGrouping = defaults.string(forKey: Self.completedGroupingKey).flatMap(IntradayTGrouping.init(rawValue:)) ?? .none
        if let data = defaults.data(forKey: Self.key) {
            let decoded = try? JSONDecoder().decode(Archive.self, from: data)
            archive = decoded ?? Archive()
            archiveIsUnreadable = decoded == nil
        } else {
            archive = Archive()
            archiveIsUnreadable = false
        }
    }

    func grouping(forCompleted completed: Bool) -> IntradayTGrouping {
        completed ? completedGrouping : openGrouping
    }

    func setGrouping(_ grouping: IntradayTGrouping, forCompleted completed: Bool) {
        if completed {
            completedGrouping = grouping
            defaults.set(grouping.rawValue, forKey: Self.completedGroupingKey)
        } else {
            openGrouping = grouping
            defaults.set(grouping.rawValue, forKey: Self.openGroupingKey)
        }
    }

    func records(for account: BrokerageAccountID) -> [IntradayTRecord] {
        let records = archive.records.filter { $0.account == account }
        guard let order = archive.displayOrders?[account] else { return records }
        var remaining = Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0) })
        let ordered = order.compactMap { remaining.removeValue(forKey: $0) }
        return ordered + records.filter { remaining[$0.id] != nil }
    }

    func move(_ id: UUID, to target: UUID, within visible: [UUID], account: BrokerageAccountID) throws {
        guard id != target else { return }
        let order = records(for: account).map(\.id)
        let visibleIDs = Set(visible)
        guard order.filter({ visibleIDs.contains($0) }) == visible,
              let from = visible.firstIndex(of: id), let to = visible.firstIndex(of: target) else {
            throw Failure.missingRecord
        }
        var reordered = visible
        reordered.remove(at: from)
        reordered.insert(id, at: to)
        var moves = reordered.makeIterator()
        var displayOrders = archive.displayOrders ?? [:]
        displayOrders[account] = order.map { visibleIDs.contains($0) ? (moves.next() ?? $0) : $0 }
        var next = archive
        // The ledger's fee allocation uses the original record order.
        next.displayOrders = displayOrders
        try save(next)
    }

    func security(for item: WatchItem) -> IntradayTSecurity? {
        security(symbol: item.symbol, type: item.resolvedInstrumentType)
    }

    func security(for info: SymbolInfo) -> IntradayTSecurity? {
        security(symbol: info.symbol, type: info.type)
    }

    private func security(symbol: SymbolID, type: InstrumentType?) -> IntradayTSecurity? {
        let code = symbol.code
        guard symbol.market.isChinaA, symbol.indexID == nil, symbol.sectorIndex == nil,
              code.utf8.count == 6, code.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        switch type {
        case .equity: return .stock
        case .etf: return .etf
        case nil:
            // Old self-selected rows may predate instrument metadata. Limit this
            // fallback to local equity and ETF code ranges.
            let prefixes = symbol.market == .sh ? ["60", "68"] : ["00", "30"]
            if prefixes.contains(where: { code.hasPrefix($0) }) { return .stock }
            let etfPrefixes = symbol.market == .sh ? ["51", "56", "58"] : ["159"]
            return etfPrefixes.contains(where: { code.hasPrefix($0) }) ? .etf : nil
        default: return nil
        }
    }

    func candidates(for account: BrokerageAccountID) -> [WatchItem] {
        let portfolio = watchlist.brokeragePortfolio(for: account)
        let held = portfolio.items + portfolio.retainedHistoryItems.filter(\.hasPosition)
        var seen: Set<SymbolID> = []
        return (held + shared.allItems).filter { security(for: $0) != nil && seen.insert($0.symbol).inserted }
    }

    func position(for record: IntradayTRecord) -> WatchItem? {
        watchlist.draftItem(for: record.symbol, account: record.account)
    }

    func add(account: BrokerageAccountID, symbol: SymbolID, direction: IntradayTDirection,
             firstPrice: Decimal, quantity: Int, date: Date, searchResult: SymbolInfo? = nil) throws {
        let item = candidates(for: account).first { $0.symbol == symbol }
        let searchResult = searchResult.flatMap { $0.symbol == symbol ? $0 : nil }
        guard let security = item.flatMap({ self.security(for: $0) }) ?? searchResult.flatMap({ self.security(for: $0) }),
              security.ticks(at: firstPrice) != nil,
              IntradayTCalculation.isQuantity(quantity), date.timeIntervalSince1970.isFinite else { throw Failure.invalidInput }
        let record = IntradayTRecord(account: account, symbol: symbol, security: security,
                                    displayName: item?.resolvedDisplayName ?? searchResult?.resolvedDisplayName, direction: direction,
                                    firstPrice: firstPrice, quantity: quantity, date: date)
        var next = archive
        next.records.append(record)
        try save(next)
        showsCompleted = false
        expandedID = nil
        scrollTargetID = record.id
        cancelAdding()
    }

    func cancelAdding() {
        isAdding = false
        addSymbol = nil
        draftDirection = .reverse
        draftFirstPrice = ""
        draftQuantity = ""
        draftDate = .now
        draftSearchQuery = ""
        draftSearchSelection = nil
    }

    func openRecords(for account: BrokerageAccountID) -> [IntradayTRecord] {
        records(for: account).filter { record in
            // Even a fully paired record stays open if its linked fills need review.
            if !record.hasLinkedFills { return record.lockedPrice == nil }
            if record.lockedPrice == nil && record.secondFills.isEmpty { return true }
            return !snapshot(for: record, quote: nil, now: .now).isCompleted(record)
        }
    }

    func resetSelection() {
        expandedID = nil
        editingID = nil
        scrollTargetID = nil
        pickedIDs.removeAll()
        cancelAdding()
    }

    func open(_ symbol: SymbolID, account: BrokerageAccountID) {
        resetSelection()
        isVisible = true
        showsCompleted = false
        if let record = openRecords(for: account).first(where: { $0.symbol == symbol }) {
            expandedID = record.id
        } else if !archiveIsUnreadable {
            addSymbol = symbol
            isAdding = true
        }
    }

    func update(_ record: IntradayTRecord) throws {
        guard let index = archive.records.firstIndex(where: { $0.id == record.id }) else { throw Failure.missingRecord }
        let current = archive.records[index]
        guard record.targetPrice.map({ current.security.ticks(at: $0) != nil }) ?? true,
              record.targetNet.map({ !$0.isNaN && abs($0) <= 100_000_000_000_000_000 }) ?? true
        else { throw Failure.invalidInput }
        var next = archive
        next.records[index].targetPrice = record.targetPrice
        next.records[index].targetNet = record.targetNet
        try save(next)
    }

    func edit(_ draft: IntradayTRecord, expected: IntradayTRecord) throws {
        guard let index = archive.records.firstIndex(where: { $0.id == expected.id }),
              archive.records[index] == expected else { throw Failure.missingRecord }
        guard (draft.lockedPrice == nil) == (expected.lockedPrice == nil),
              draft.lockedPrice.map({ expected.security.ticks(at: $0) != nil }) ?? true
        else { throw Failure.invalidInput }

        var record = expected
        if record.hasLinkedFills {
            guard draft.direction == expected.direction, draft.firstPrice == expected.firstPrice,
                  draft.quantity == expected.quantity, draft.date == expected.date
            else { throw Failure.conflictingFill }
        } else {
            guard record.security.ticks(at: draft.firstPrice) != nil,
                  IntradayTCalculation.isQuantity(draft.quantity), draft.date.timeIntervalSince1970.isFinite
            else { throw Failure.invalidInput }
            record.direction = draft.direction
            record.firstPrice = draft.firstPrice
            record.quantity = draft.quantity
            record.date = draft.date
        }
        record.lockedPrice = draft.lockedPrice
        guard record != expected else { return }
        var next = archive
        next.records[index] = record
        try save(next)
        if record.direction != expected.direction { draftExitPrices.removeValue(forKey: record.id) }
    }

    func focusAfterFillEdit(_ id: UUID, account: BrokerageAccountID) {
        guard let record = records(for: account).first(where: { $0.id == id }) else { return }
        showsCompleted = snapshot(for: record, quote: nil, now: .now).isCompleted(record)
        editingID = id
    }

    func setEstimateLock(for id: UUID, price: Decimal?) throws {
        guard let index = archive.records.firstIndex(where: { $0.id == id }) else { throw Failure.missingRecord }
        let record = archive.records[index]
        guard record.lockedPrice != price else { return }
        if let price {
            let current = snapshot(for: record, quote: nil, now: .now)
            guard record.lockedPrice == nil, current.openQuantity > 0, !current.needsReview,
                  record.security.ticks(at: price) != nil else { throw Failure.invalidInput }
        }
        var next = archive
        next.records[index].lockedPrice = price
        try save(next)
        draftExitPrices.removeValue(forKey: id)
        if price == nil, let oldPrice = record.lockedPrice {
            draftExitPrices[id] = NSDecimalNumber(decimal: oldPrice).stringValue
        }
        expandedID = nil
        scrollTargetID = id
        showsCompleted = price != nil
    }

    @discardableResult
    func flipDirection(from id: UUID, now: Date = .now) throws -> IntradayTRecord {
        guard let source = archive.records.first(where: { $0.id == id }) else {
            throw Failure.missingRecord
        }
        let current = snapshot(for: source, quote: nil, now: now)
        guard current.isCompleted(source),
              let exitPrice = current.exitPrice,
              source.security.ticks(at: exitPrice) != nil,
              IntradayTCalculation.isQuantity(source.quantity),
              now.timeIntervalSince1970.isFinite else {
            throw Failure.invalidInput
        }
        let flipped = IntradayTRecord(
            account: source.account,
            symbol: source.symbol,
            security: source.security,
            displayName: source.displayName,
            direction: source.direction.opposite,
            firstPrice: exitPrice,
            quantity: source.quantity,
            date: current.exitDate ?? now
        )
        var next = archive
        next.records.append(flipped)
        try save(next)
        showsCompleted = false
        expandedID = nil
        editingID = nil
        scrollTargetID = flipped.id
        cancelAdding()
        return flipped
    }

    func remove(_ id: UUID) throws {
        var next = archive
        if let account = next.records.first(where: { $0.id == id })?.account {
            next.displayOrders?[account]?.removeAll { $0 == id }
        }
        next.records.removeAll { $0.id == id }
        try save(next)
        pickedIDs.remove(id)
        draftExitPrices.removeValue(forKey: id)
        if expandedID == id { expandedID = nil }
        if editingID == id { editingID = nil }
    }

    func fees(for account: BrokerageAccountID, kind: IntradayTSecurity) -> IntradayTFees? {
        archive.fees[FeeKey(account: account, security: kind)]
    }

    func setFees(_ fees: IntradayTFees?, account: BrokerageAccountID, kind: IntradayTSecurity) throws {
        guard fees?.isValid ?? true else { throw Failure.invalidInput }
        var next = archive
        next.fees[FeeKey(account: account, security: kind)] = fees
        try save(next)
    }

    private func save(_ next: Archive) throws {
        guard !archiveIsUnreadable else { throw Failure.unreadableArchive }
        defaults.set(try JSONEncoder().encode(next), forKey: Self.key)
        archive = next
    }

    private func transactions(for record: IntradayTRecord) -> [PositionTransaction] {
        (position(for: record)?.transactions ?? []).filter {
            ($0.brokerageAccountID == nil || $0.brokerageAccountID == record.account)
                && IntradayTCalculation.isPrice(IntradayTCalculation.decimal($0.price) ?? 0)
                && Self.quantity($0) != nil
        }
    }

    func fills(for record: IntradayTRecord, leg: IntradayTLeg) -> [PositionTransaction] {
        let side = leg == .first ? record.direction.firstSide : record.direction.secondSide
        return transactions(for: record).filter { $0.kind == side }.sorted { $0.date > $1.date }
    }

    private static func quantity(_ fill: PositionTransaction) -> Int? {
        guard let count = Int(exactly: fill.quantity), IntradayTCalculation.isQuantity(count) else { return nil }
        return count
    }

    private func reservations(for fill: UUID, matching record: IntradayTRecord) -> [(record: UUID, quantity: Int)] {
        archive.records.filter { $0.account == record.account && $0.symbol == record.symbol }.flatMap { row in
            var bookings = row.firstFillID == fill ? [(record: row.id, quantity: row.quantity)] : []
            for allocation in row.secondFills where allocation.fillID == fill {
                bookings.append((row.id, allocation.quantity))
            }
            return bookings
        }
    }

    private func used(_ fill: UUID, matching record: IntradayTRecord, excluding id: UUID? = nil) -> Int {
        reservations(for: fill, matching: record).reduce(0) {
            $0 + ($1.record == id ? 0 : $1.quantity)
        }
    }

    private func actualFee(_ fill: PositionTransaction, record: IntradayTRecord, quantity: Int, offset: Int = 0) -> Decimal? {
        guard let total = Self.quantity(fill),
              let fee = fill.fee.flatMap(IntradayTCalculation.decimal), fee >= 0 else { return nil }
        let preceding = reservations(for: fill.id, matching: record).prefix { $0.record != record.id }
            .reduce(0) { $0 + $1.quantity }
        return IntradayTCalculation.proratedFee(fee, used: preceding + offset, quantity: quantity, total: total)
    }

    func link(_ fillID: UUID, to record: IntradayTRecord, leg: IntradayTLeg) throws {
        guard let index = archive.records.firstIndex(where: { $0.id == record.id }) else { throw Failure.missingRecord }
        var next = archive
        var row = next.records[index]
        let transactions = transactions(for: row)
        let side = leg == .first ? row.direction.firstSide : row.direction.secondSide
        guard let fill = transactions.first(where: { $0.id == fillID && $0.kind == side }),
              let total = Self.quantity(fill) else { throw Failure.conflictingFill }
        let available = total - used(fill.id, matching: row, excluding: leg == .first ? row.id : nil)
        if leg == .first {
            guard available >= row.quantity,
                  row.secondFills.allSatisfy({ allocation in
                      transactions.first(where: { $0.id == allocation.fillID }).map { Self.isSameOrLater($0.date, than: fill.date) } ?? false
                  })
            else { throw Failure.conflictingFill }
            row.firstFillID = fillID
        } else {
            let remaining = row.quantity - row.secondFills.reduce(0) { $0 + $1.quantity }
            guard !row.secondFills.contains(where: { $0.fillID == fillID }),
                  let first = transactions.first(where: { $0.id == row.firstFillID && $0.kind == row.direction.firstSide }),
                  used(first.id, matching: row) <= (Self.quantity(first) ?? 0),
                  Self.isSameOrLater(fill.date, than: first.date), remaining > 0, available > 0
            else { throw Failure.conflictingFill }
            row.secondFills.append(IntradayTAllocation(fillID: fillID, quantity: min(remaining, available)))
            row.lockedPrice = nil
        }
        next.records[index] = row
        try save(next)
        if leg == .second {
            draftExitPrices.removeValue(forKey: row.id)
            if row.secondFills.reduce(0, { $0 + $1.quantity }) == row.quantity {
                scrollTargetID = row.id
                showsCompleted = true
            }
        }
    }

    func unlink(_ fill: UUID, from record: IntradayTRecord, leg: IntradayTLeg) throws {
        guard let index = archive.records.firstIndex(where: { $0.id == record.id }) else { throw Failure.missingRecord }
        var next = archive
        if leg == .first, next.records[index].firstFillID == fill {
            next.records[index].firstFillID = nil
        } else if leg == .second {
            next.records[index].secondFills.removeAll { $0.fillID == fill }
        }
        try save(next)
        if next.records[index].lockedPrice == nil { showsCompleted = false }
    }

    nonisolated static let marketCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = Market.sh.timeZone
        return calendar
    }()

    private static func isSameOrLater(_ candidate: Date, than first: Date) -> Bool {
        // The ledger records trade days in China A-share market time; createdAt is data entry time.
        marketCalendar.compare(candidate, to: first, toGranularity: .day) != .orderedAscending
    }

    func linkRecorded(_ fill: PositionTransaction, to id: UUID, leg: IntradayTLeg, account: BrokerageAccountID) {
        do {
            guard let row = archive.records.first(where: { $0.id == id && $0.account == account }) else {
                throw Failure.conflictingFill
            }
            try link(fill.id, to: row, leg: leg)
            recordedFillNotice = nil
        } catch {
            recordedFillNotice = MainWorkspacePage.copy("成交已保存，请核对看板关联。", "Fill saved. Check its T board link.")
                + " " + error.localizedDescription
        }
    }

    // The board only supports Shanghai and Shenzhen. A break does not make
    // a stale intraday tick current again. Anchor to the last trading close.
    static func referenceClose(market: Market, now: Date) -> Date? {
        let day = marketCalendar.startOfDay(for: now)
        for offset in 0...31 {
            guard let date = marketCalendar.date(byAdding: .day, value: -offset, to: day) else { return nil }
            let afternoon = date.addingTimeInterval(15 * 3600)
            guard TradingCalendar.state(of: market, at: afternoon.addingTimeInterval(-60)) == .regular else { continue }
            if now >= afternoon { return afternoon }
            let morning = date.addingTimeInterval(11 * 3600 + 1800)
            if now >= morning { return morning }
        }
        return nil
    }

    func snapshot(for record: IntradayTRecord, quote: Quote?, now: Date) -> IntradayTSnapshot {
        var result = IntradayTSnapshot(firstPrice: record.firstPrice, firstDate: record.date, openQuantity: record.quantity)
        if let quote, quote.symbol == record.symbol,
           quote.timestamp.timeIntervalSinceReferenceDate.isFinite,
           let price = IntradayTCalculation.decimal(quote.price), IntradayTCalculation.isPrice(price) {
            result.quotePrice = price
            result.quoteTime = quote.timestamp
            let age = now.timeIntervalSince(quote.timestamp)
            if (quote.sourceDelay ?? 0) != 0 || age < -30 {
                result.quoteStatus = .stale
            } else if TradingCalendar.state(of: record.symbol.market, at: now) == .regular {
                result.quoteStatus = age <= 120 && quote.marketState != .closed ? .live : .stale
            } else if let close = Self.referenceClose(market: record.symbol.market, now: now),
                      (-120...120).contains(quote.timestamp.timeIntervalSince(close)) {
                result.quoteStatus = .reference
            } else {
                result.quoteStatus = .stale
            }
        }

        let fills = transactions(for: record)
        let first = fills.first { $0.id == record.firstFillID && $0.kind == record.direction.firstSide }
        if let first, let price = IntradayTCalculation.decimal(first.price) {
            result.firstPrice = price
            result.firstDate = first.date
        }
        var secondNotional = Decimal.zero
        var latestSecondDate: Date?
        if record.hasLinkedFills {
            guard let first, used(first.id, matching: record) <= (Self.quantity(first) ?? 0) else {
                result.needsReview = true
                return result
            }
            for allocation in record.secondFills {
                guard let second = fills.first(where: { $0.id == allocation.fillID && $0.kind == record.direction.secondSide }),
                      allocation.quantity <= result.openQuantity,
                      used(second.id, matching: record) <= (Self.quantity(second) ?? 0),
                      Self.isSameOrLater(second.date, than: first.date),
                      let secondPrice = IntradayTCalculation.decimal(second.price) else {
                    return reviewRequired(record, quote: result)
                }
                let quantity = allocation.quantity
                let firstFee = actualFee(first, record: record, quantity: quantity, offset: result.pairedQuantity)
                let secondFee = actualFee(second, record: record, quantity: quantity)
                let isToday = Self.marketCalendar.isDate(second.date, inSameDayAs: now)
                let delta = record.direction == .reverse ? result.firstPrice - secondPrice : secondPrice - result.firstPrice
                let gross = delta * Decimal(quantity)
                secondNotional += secondPrice * Decimal(quantity)
                latestSecondDate = latestSecondDate.map { max($0, second.date) } ?? second.date
                result.openQuantity -= quantity
                result.pairedQuantity += quantity
                result.realizedGross = (result.realizedGross ?? 0) + gross
                if let firstFee, let secondFee {
                    let net = gross - firstFee - secondFee
                    result.realizedNet = (result.realizedNet ?? 0) + net
                    if isToday {
                        result.realizedTodayNet = (result.realizedTodayNet ?? 0) + net
                    }
                } else {
                    result.feesPending = true
                    if isToday { result.pendingFeeFillsToday += 1 }
                }
            }
        }
        // An incomplete sum cannot be labelled as the net for the entire row.
        if result.feesPending { result.realizedNet = nil }
        if result.openQuantity == 0, result.pairedQuantity > 0 {
            result.exitPrice = record.security.roundedPrice(secondNotional / Decimal(result.pairedQuantity))
            result.exitDate = latestSecondDate
            return result
        }
        guard result.openQuantity > 0 else { return result }
        if let locked = record.lockedPrice {
            if result.pairedQuantity > 0 {
                let totalQuantity = result.pairedQuantity + result.openQuantity
                let combinedNotional = secondNotional + locked * Decimal(result.openQuantity)
                result.exitPrice = record.security.roundedPrice(combinedNotional / Decimal(totalQuantity))
            } else {
                result.exitPrice = locked
            }
        }
        let configuredFees = fees(for: record.account, kind: record.security)
        let fees = configuredFees ?? .reference(for: record.security)
        result.usesReferenceFees = configuredFees == nil
        let firstFee = first.flatMap {
            actualFee($0, record: record, quantity: result.openQuantity, offset: result.pairedQuantity)
        }
        let entry = result.firstPrice
        let count = result.openQuantity
        func evaluation(_ exit: Decimal) -> IntradayTCalculation.Result? {
            IntradayTCalculation.evaluate(direction: record.direction, entry: entry, exit: exit,
                                          quantity: count, fees: fees, actualFirstFee: firstFee)
        }
        func exitPrice(for net: Decimal) -> Decimal? {
            IntradayTCalculation.exitPrice(direction: record.direction, security: record.security, entry: entry,
                                           quantity: count, fees: fees, targetNet: net, actualFirstFee: firstFee)
        }
        let hasUsableQuote = result.quoteStatus == .live || result.quoteStatus == .reference
        if let price = record.lockedPrice ?? (hasUsableQuote ? result.quotePrice : nil),
           let estimate = evaluation(price) {
            result.estimatedNet = estimate.net
            result.estimatedGross = estimate.gross
            result.estimatedFees = estimate.fees
            result.spreadPercent = estimate.gross / Decimal(count) / entry * 100
        }
        result.breakEven = exitPrice(for: 0)
        result.netAtTarget = record.targetPrice.flatMap { evaluation($0)?.net }
        result.targetExitPrice = record.targetNet.flatMap { exitPrice(for: $0) }
        if result.quoteStatus == .live, let last = result.quotePrice,
           let target = record.targetPrice ?? result.targetExitPrice {
            result.amountToTarget = max(0, record.direction == .reverse ? last - target : target - last)
        }
        return result
    }

    private func reviewRequired(_ record: IntradayTRecord, quote: IntradayTSnapshot) -> IntradayTSnapshot {
        IntradayTSnapshot(firstPrice: quote.firstPrice, firstDate: quote.firstDate, openQuantity: record.quantity,
                          quoteTime: quote.quoteTime, quotePrice: quote.quotePrice, quoteStatus: quote.quoteStatus, needsReview: true)
    }
}

extension IntradayTBoardStore {
    /// Use the persisted bytes for stable preview comparisons, including non-string dictionary keys.
    func backupData() throws -> Data {
        guard !archiveIsUnreadable else { throw Failure.unreadableArchive }
        let data = try defaults.data(forKey: Self.key) ?? JSONEncoder().encode(archive)
        _ = try validatedBoard(data)
        return data
    }

    private func validatedBoard(_ data: Data) throws -> Archive {
        let value = try JSONDecoder().decode(Archive.self, from: data)
        guard Set(value.records.map(\.id)).count == value.records.count,
              value.fees.values.allSatisfy(\.isValid) else { throw Failure.unreadableArchive }
        for row in value.records {
            guard row.symbol.market.isChinaA, row.symbol.indexID == nil, row.symbol.sectorIndex == nil,
                  row.symbol.code.utf8.count == 6, row.symbol.code.utf8.allSatisfy({ (48...57).contains($0) }),
                  row.security.ticks(at: row.firstPrice) != nil, IntradayTCalculation.isQuantity(row.quantity),
                  row.date.timeIntervalSince1970.isFinite,
                  row.targetPrice.map({ row.security.ticks(at: $0) != nil }) ?? true,
                  row.targetNet.map({ !$0.isNaN && abs($0) <= 100_000_000_000_000_000 }) ?? true,
                  row.lockedPrice.map({ row.security.ticks(at: $0) != nil }) ?? true,
                  Set(row.secondFills.map(\.fillID)).count == row.secondFills.count
            else { throw Failure.unreadableArchive }
            var remaining = row.quantity
            for fill in row.secondFills {
                guard fill.quantity > 0, fill.quantity <= remaining, fill.fillID != row.firstFillID else {
                    throw Failure.unreadableArchive
                }
                remaining -= fill.quantity
            }
        }
        for (account, ids) in value.displayOrders ?? [:] {
            let available = Set(value.records.filter { $0.account == account }.map(\.id))
            guard Set(ids).count == ids.count, Set(ids).isSubset(of: available) else { throw Failure.unreadableArchive }
        }
        return value
    }

    /// Finish decoding before the ledger is touched. Links are re-evaluated against the restored ledger.
    func prepareRestore(_ data: Data) throws -> (count: Int, apply: () -> Void) {
        let restored = try validatedBoard(data)
        return (restored.records.count, {
            self.defaults.set(data, forKey: Self.key)
            self.archive = restored
            self.resetSelection()
            self.recordedFillNotice = nil
            self.draftExitPrices.removeAll()
        })
    }
}
