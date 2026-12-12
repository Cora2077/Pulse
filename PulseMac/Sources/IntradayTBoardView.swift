import SwiftUI
import PulseCore
import PulseUI

private func tCopy(_ chinese: String, _ english: String) -> String {
    MainWorkspacePage.copy(chinese, english)
}

private func tPrice(_ value: Decimal?, digits: Int) -> String {
    guard let value else { return "—" }
    return value.formatted(.number.precision(.fractionLength(digits)))
}

private func tMoney(_ value: Decimal?) -> String {
    guard let value else { return "—" }
    return PriceFormatter.signedMoney(NSDecimalNumber(decimal: value).doubleValue, currencyCode: "CNY")
}

/// Collapsed rows print the trade day in market time, not the machine's.
private func tShortDate(_ date: Date) -> String {
    let calendar = IntradayTBoardStore.marketCalendar
    return date.formatted(Date.FormatStyle(locale: PulseLocalization.currentLocale, calendar: calendar,
                                           timeZone: calendar.timeZone).month(.twoDigits).day(.twoDigits))
}

private func tDecimal(_ raw: String) -> Decimal? {
    let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard value.wholeMatch(of: #/[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)/#) != nil else { return nil }
    return Decimal(string: value, locale: Locale(identifier: "en_US_POSIX"))
}

private extension IntradayTDirection {
    var label: String { self == .reverse ? tCopy("倒 T", "Sell first") : tCopy("正 T", "Buy first") }
    /// The collapsed row keeps the direction at badge width so the name and
    /// amount columns still fit in the 340pt panel.
    var shortLabel: String { self == .reverse ? tCopy("倒T", "Sell") : tCopy("正T", "Buy") }
    var flipLabel: String { self == .forward ? tCopy("转倒 T", "To sell first") : tCopy("转正 T", "To buy first") }
    var comparison: String { self == .reverse ? "≤ " : "≥ " }
}

private extension IntradayTGrouping {
    var label: String {
        switch self {
        case .none: tCopy("不分组", "No grouping")
        case .direction: tCopy("按方向", "By direction")
        case .date: tCopy("按首笔日", "Entry date")
        case .dateDirection: tCopy("首笔日 → 方向", "Entry date → Direction")
        }
    }
}

struct IntradayTBoardView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var route: PopoverRoute
    @State private var rowBounds: [UUID: CGRect] = [:]
    @State private var orderError: String?
    @State private var collapsedGroups: Set<CollapseKey> = []
    @State private var pendingReveal: UUID?
    @State private var isManaging = false
    @GestureState private var dragging: RowDrag?

    private struct RowDrag {
        let source: UUID
        let target: UUID?
        let afterTarget: Bool
    }

    private let orderSpace = "intraday-t-order"

    private var board: IntradayTBoardStore { appState.intradayT }
    private var account: BrokerageAccountID { appState.watchlist.activeBrokerageAccountID }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 15)) { context in
            // Quotes can refresh every 1–3s between timeline ticks; using the later
            // clock avoids treating newly arrived live quotes as future timestamps.
            content(at: max(context.date, Date.now))
        }
    }

    private func content(at now: Date) -> some View {
        let rows = board.records(for: account).map {
            Row(record: $0, snapshot: board.snapshot(for: $0, quote: appState.market.quote(for: $0.symbol), now: now))
        }
        let open = rows.filter { !$0.isCompleted }
        let closed = rows.filter(\.isCompleted)
        let visible = board.showsCompleted ? closed : open
        let picked = isManaging ? visible.filter { board.pickedIDs.contains($0.id) } : []
        let grouping = board.grouping(forCompleted: board.showsCompleted)
        let groups = Group.make(from: visible, by: grouping)
        let layoutIDs = visible.map { row in
            RowPlacement(id: row.id, group: row.groupKey(for: grouping))
        }
        return VStack(spacing: 6) {
            header(count: visible.count, grouping: grouping)
            totals(for: picked.isEmpty ? visible : picked, all: visible,
                   scopeCompleted: board.showsCompleted, pickedCount: picked.count)
            if board.showsCompleted { dailyPairedTotal(rows) }
            ScrollViewReader { reader in
                rowsView(visible, groups: groups, grouping: grouping, now: now)
                    .onChange(of: board.expandedID, initial: true) { _, id in
                        reveal(id, in: visible, groupedBy: grouping, reader: reader)
                    }
                    .onChange(of: board.editingID, initial: true) { _, id in
                        reveal(id, in: visible, groupedBy: grouping, reader: reader)
                    }
                    .onChange(of: layoutIDs) { previous, placements in
                        let oldIDs = Set(previous.map(\.id))
                        let newIDs = Set(placements.map(\.id))
                        rowBounds = rowBounds.filter { newIDs.contains($0.key) }
                        if let id = board.editingID ?? board.expandedID,
                           let placement = placements.first(where: { $0.id == id }), !previous.contains(placement) {
                            reveal(id, in: visible, groupedBy: grouping, reader: reader)
                        } else if let id = board.scrollTargetID, !oldIDs.contains(id), newIDs.contains(id) {
                            reveal(id, in: visible, groupedBy: grouping, reader: reader)
                        }
                    }
                    .onChange(of: pendingReveal) { _, id in
                        guard let id else { return }
                        reader.scrollTo(id)
                        pendingReveal = nil
                    }
                    .onChange(of: board.addSymbol) { _, symbol in
                        if board.isAdding && symbol != nil { reader.scrollTo("add-form", anchor: .bottom) }
                    }
                    .onChange(of: board.isAdding, initial: true) { _, adding in
                        if adding { reader.scrollTo("add-form", anchor: .bottom) }
                    }
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 4)
        .controlSize(.small)
        .onChange(of: isManaging) { _, managing in
            if !managing { board.pickedIDs.removeAll() }
        }
        .onChange(of: account) { isManaging = false }
        .onChange(of: board.showsCompleted) {
            isManaging = false
            board.pickedIDs.removeAll()
        }
    }

    private func rowsView(_ visible: [Row], groups: [Group], grouping: IntradayTGrouping, now: Date) -> some View {
        let ids = grouping == .none ? visible.map(\.id) : []
        let entries = listEntries(visible, groups: groups, grouping: grouping)
        return ScrollView {
            VStack(spacing: 0) {
                if board.archiveIsUnreadable {
                    Text(tCopy("无法读取本机做 T 记录。", "Local T board records could not be read."))
                        .font(.caption).foregroundStyle(.red)
                }
                if let notice = board.recordedFillNotice {
                    HStack {
                        Text(notice).font(.caption2).foregroundStyle(.orange)
                        Spacer()
                        Button(tCopy("关闭", "Dismiss")) { board.recordedFillNotice = nil }
                    }
                }
                if let orderError {
                    Text(orderError).font(.caption2).foregroundStyle(.red).padding(.bottom, 6)
                }
                if visible.isEmpty && !board.isAdding {
                    Text(board.showsCompleted
                         ? tCopy("暂无已完成记录", "No completed records")
                         : tCopy("添加一笔，开始跟踪做 T", "Add a record to start tracking"))
                        .font(.caption).foregroundStyle(.secondary).padding(.vertical, 22)
                        .frame(maxWidth: .infinity)
                }
                ForEach(entries) { entry in
                    switch entry {
                    case .group(let group):
                        groupHeader(group, now: now)
                    case .subgroup(_, let direction, let count):
                        Text(direction.label + " · " + countLabel(count))
                            .font(.caption2.weight(.medium)).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.leading, 22).padding(.top, 6)
                    case .row(let row, let index, let folded):
                        // Keep an editing row's identity and draft through folds and regrouping.
                        rowContent(row, index: index, ids: ids)
                            .frame(height: folded ? 0 : nil)
                            .opacity(folded ? 0 : 1)
                            .allowsHitTesting(!folded)
                            .accessibilityHidden(folded)
                            .id(row.id)
                    }
                }
                if board.isAdding {
                    VStack(spacing: 6) {
                        addBar
                        IntradayTAddForm(account: account)
                    }
                    .id("add-form").padding(.top, 7)
                }
            }
            .coordinateSpace(name: orderSpace)
        }
        .scrollIndicators(.hidden)
    }

    private func rowContent(_ row: Row, index: Int, ids: [UUID]) -> some View {
        let opened = board.expandedID == row.id || board.editingID == row.id
        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                line(row, index: index, ids: ids)
                if opened {
                    if board.editingID == row.id {
                        IntradayTEditForm(record: row.record, route: $route)
                            .padding(.horizontal, 5).padding(.bottom, 9)
                    } else if row.isCompleted || !row.snapshot.needsReview {
                        IntradayTExitControls(record: row.record, snapshot: row.snapshot, route: $route) {
                            beginEditing(row.id)
                        }
                        .padding(.leading, 6).padding(.trailing, 7).padding(.bottom, 10)
                    } else {
                        Button(tCopy("修改", "Edit")) { beginEditing(row.id) }
                            .font(.caption2).buttonStyle(.link)
                            .padding(.leading, 6).padding(.bottom, 10)
                    }
                    if board.expandedID == row.id {
                        IntradayTRowEditor(record: row.record, snapshot: row.snapshot, route: $route)
                            .padding(.horizontal, 5).padding(.bottom, 9)
                    }
                }
            }
            .background(isManaging && board.pickedIDs.contains(row.id) ? Color.accentColor.opacity(0.055) : .clear,
                        in: RoundedRectangle(cornerRadius: 6))
            .opacity(dragging?.source == row.id ? 0.55 : 1)
            .overlay(alignment: dragging?.afterTarget == true ? .bottom : .top) {
                if dragging?.target == row.id {
                    Rectangle().fill(Color.accentColor).frame(height: 2).allowsHitTesting(false)
                }
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(orderSpace)) } action: { bounds in
                if !ids.isEmpty { rowBounds[row.id] = bounds }
            }
            Divider().padding(.horizontal, 4)
        }
    }

    struct Row: Identifiable {
        var record: IntradayTRecord
        var snapshot: IntradayTSnapshot
        var id: UUID { record.id }
        var isCompleted: Bool { snapshot.isCompleted(record) }
        var gross: Decimal? { snapshot.displayedGross(for: record) }
        var net: Decimal? { snapshot.displayedNet(for: record) }

        func groupKey(for grouping: IntradayTGrouping) -> GroupKey? {
            switch grouping {
            case .none: nil
            case .direction: .direction(record.direction)
            case .date, .dateDirection: .day(IntradayTBoardStore.marketCalendar.startOfDay(for: snapshot.firstDate))
            }
        }
    }

    enum GroupKey: Hashable {
        case direction(IntradayTDirection)
        case day(Date)
    }

    struct Group {
        let key: GroupKey
        let rows: [Row]

        static func make(from rows: [Row], by grouping: IntradayTGrouping) -> [Group] {
            guard grouping != .none else { return [] }
            let buckets = Dictionary(grouping: rows) { $0.groupKey(for: grouping) }
            let keys: [GroupKey] = if grouping == .direction {
                IntradayTDirection.allCases.map(GroupKey.direction)
            } else {
                buckets.keys.compactMap { key -> Date? in
                    if case .day(let day) = key { return day }
                    return nil
                }.sorted(by: >).map(GroupKey.day)
            }
            return keys.compactMap { key in
                buckets[key].map { Group(key: key, rows: $0) }
            }
        }
    }

    private struct CollapseKey: Hashable {
        let account: BrokerageAccountID
        let completed: Bool
        let group: GroupKey
    }

    private struct RowPlacement: Equatable {
        let id: UUID
        let group: GroupKey?
    }

    private enum ListEntry: Identifiable {
        enum ID: Hashable {
            case group(GroupKey)
            case subgroup(Date, IntradayTDirection)
            case row(UUID)
        }

        case group(Group)
        case subgroup(Date, IntradayTDirection, Int)
        case row(Row, index: Int = 0, folded: Bool = false)

        var id: ID {
            switch self {
            case .group(let group): .group(group.key)
            case .subgroup(let day, let direction, _): .subgroup(day, direction)
            case .row(let row, _, _): .row(row.id)
            }
        }
    }

    private func listEntries(_ rows: [Row], groups: [Group], grouping: IntradayTGrouping) -> [ListEntry] {
        if grouping == .none {
            return rows.enumerated().map { .row($0.element, index: $0.offset) }
        }
        return groups.flatMap { group -> [ListEntry] in
            let folded = collapsedGroups.contains(collapseKey(group.key))
            var entries: [ListEntry] = [.group(group)]
            if grouping == .dateDirection, case .day(let day) = group.key {
                let directions = Dictionary(grouping: group.rows) { $0.record.direction }
                for direction in IntradayTDirection.allCases {
                    guard let members = directions[direction] else { continue }
                    if !folded { entries.append(.subgroup(day, direction, members.count)) }
                    entries += members.map { .row($0, folded: folded) }
                }
            } else {
                entries += group.rows.map { .row($0, folded: folded) }
            }
            return entries
        }
    }

    private func collapseKey(_ group: GroupKey) -> CollapseKey {
        CollapseKey(account: account, completed: board.showsCompleted, group: group)
    }

    private func reveal(_ id: UUID?, in rows: [Row], groupedBy grouping: IntradayTGrouping, reader: ScrollViewProxy) {
        guard let id, let row = rows.first(where: { $0.id == id }) else { return }
        if let group = row.groupKey(for: grouping), collapsedGroups.remove(collapseKey(group)) != nil {
            pendingReveal = id
        } else {
            reader.scrollTo(id)
        }
    }

    private func groupingMenu(_ grouping: IntradayTGrouping) -> some View {
        let completed = board.showsCompleted
        let selection = Binding(
            get: { board.grouping(forCompleted: completed) },
            set: { board.setGrouping($0, forCompleted: completed) }
        )
        return Menu {
            Picker(tCopy("分组", "Grouping"), selection: selection) {
                ForEach(IntradayTGrouping.allCases, id: \.self) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            .pickerStyle(.inline)
        } label: {
            Text(grouping == .none ? tCopy("分组", "Group") : grouping.label).font(.caption)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityLabel(tCopy("分组方式", "Grouping"))
        .accessibilityValue(grouping.label)
        .accessibilityIdentifier("intraday-t-grouping")
    }

    private func groupTitle(_ key: GroupKey, now: Date) -> String {
        switch key {
        case .direction(let direction):
            return direction == .forward ? tCopy("正 T · 先买后卖", "Buy then sell") : tCopy("倒 T · 先卖后买", "Sell then buy")
        case .day(let day):
            let calendar = IntradayTBoardStore.marketCalendar
            var style = Date.FormatStyle(
                locale: PulseLocalization.currentLocale, calendar: calendar, timeZone: calendar.timeZone
            ).month().day()
            if !calendar.isDate(day, equalTo: now, toGranularity: .year) { style = style.year() }
            let date = day.formatted(style)
            if calendar.isDate(day, inSameDayAs: now) { return tCopy("今天", "Today") + " · " + date }
            if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
               calendar.isDate(day, inSameDayAs: yesterday) { return tCopy("昨天", "Yesterday") + " · " + date }
            return date
        }
    }

    private func countLabel(_ count: Int) -> String {
        tCopy("\(count) 笔", "\(count) records")
    }

    private func groupHeader(_ group: Group, now: Date) -> some View {
        let key = collapseKey(group.key)
        let folded = collapsedGroups.contains(key)
        return Button {
            if folded { collapsedGroups.remove(key) }
            else { collapsedGroups.insert(key) }
        } label: {
            HStack(alignment: .top, spacing: 5) {
                Image(systemName: folded ? "chevron.right" : "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .frame(width: 10, height: 14)
                Text(groupTitle(group.key, now: now)).fontWeight(.semibold)
                Text(countLabel(group.rows.count)).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                groupAmounts(group.rows)
            }
            .font(.caption2)
            .padding(.horizontal, 6).padding(.vertical, 5)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .accessibilityValue(folded ? tCopy("已折叠", "Collapsed") : tCopy("已展开", "Expanded"))
        .padding(.top, 4)
    }

    // A partially filled row can contribute to both columns. Its combined
    // display value must never be added to either total.
    struct Amounts {
        let paired: [IntradayTSnapshot]
        let estimates: [IntradayTSnapshot]
        let pending: Int
        let referenceFees: Bool
        init(_ rows: [Row]) {
            let snapshots = rows.map(\.snapshot)
            paired = snapshots.filter { $0.pairedQuantity > 0 && !$0.needsReview }
            estimates = snapshots.filter { $0.openQuantity > 0 && $0.estimatedGross != nil }
            pending = paired.filter(\.feesPending).count
            referenceFees = estimates.contains { $0.usesReferenceFees && $0.estimatedNet != nil }
        }
        var verified: [Decimal] { paired.filter { !$0.feesPending }.compactMap(\.realizedNet) }
        var estimated: [Decimal] { estimates.compactMap(\.estimatedNet) }
    }

    private func groupAmounts(_ rows: [Row]) -> some View {
        let amounts = Amounts(rows)
        return VStack(alignment: .trailing, spacing: 2) {
            if board.showsCompleted && !amounts.paired.isEmpty {
                groupAmount(amounts.pending > 0 ? tCopy("已核配对净额", "Verified paired net") : tCopy("已配对净额", "Paired net"),
                            amounts: amounts.verified)
            }
            if !board.showsCompleted || !amounts.estimates.isEmpty {
                groupAmount(board.showsCompleted ? tCopy("锁价预估净额", "Locked est. net") : tCopy("预估净额", "Estimated net"),
                            amounts: amounts.estimated)
            }
            if amounts.pending > 0 {
                Text(tCopy("\(amounts.pending) 笔费用待核", "\(amounts.pending) fees pending")).foregroundStyle(.secondary)
            }
            if amounts.referenceFees {
                Text(tCopy("含参考费率", "Reference fees")).foregroundStyle(.secondary)
            }
        }
    }

    private func groupAmount(_ title: String, amounts: [Decimal]) -> some View {
        let value = amounts.isEmpty ? nil : amounts.reduce(0, +)
        let amount = Text(tMoney(value)).foregroundStyle(netColor(value)).monospacedDigit()
        return Text("\(title) \(amount)").foregroundStyle(.secondary)
            .multilineTextAlignment(.trailing)
    }

    @ViewBuilder
    private func dailyPairedTotal(_ rows: [Row]) -> some View {
        let booked = rows.compactMap { $0.snapshot.realizedTodayNet }
        let pending = rows.reduce(0) { $0 + $1.snapshot.pendingFeeFillsToday }
        if !booked.isEmpty || pending > 0 {
            HStack(spacing: 4) {
                Text(tCopy("账户今日配对净额", "Account paired today"))
                Spacer()
                if pending > 0 {
                    Text(tCopy("\(pending) 笔费用待核", "\(pending) fees pending")).foregroundStyle(.orange)
                } else {
                    Text(tMoney(booked.reduce(0, +))).monospacedDigit()
                }
            }.font(.caption2).foregroundStyle(.secondary)
        }
    }

    private var addBar: some View {
        @Bindable var board = board
        return HStack(spacing: 6) {
            TextField(tCopy("添加标的 · 代码或名称", "Search by name or code"), text: $board.draftSearchQuery)
                .accessibilityIdentifier("intraday-t-search")
            Button(tCopy("取消", "Cancel")) {
                board.cancelAdding()
            }
        }
        .disabled(board.archiveIsUnreadable)
    }

    private func beginAdding() {
        guard !board.isAdding else { return }
        board.expandedID = nil
        board.editingID = nil
        board.draftDate = .now
        board.isAdding = true
    }

    private func beginEditing(_ id: UUID) {
        board.cancelAdding()
        board.expandedID = nil
        board.editingID = id
    }

    private func header(count: Int, grouping: IntradayTGrouping) -> some View {
        HStack(spacing: 6) {
            if !board.showsCompleted {
                Button {
                    beginAdding()
                } label: {
                    Image(systemName: "plus.circle.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.pressable)
                .help(tCopy("新建做 T", "New T record"))
                .accessibilityLabel(tCopy("新建做 T", "New T record"))
                .accessibilityIdentifier("intraday-t-new")
                .disabled(board.archiveIsUnreadable || board.isAdding)
            }
            Text(board.showsCompleted ? tCopy("已完成", "Closed") : tCopy("进行中", "Open"))
                .font(.caption.weight(.medium))
            Text(countLabel(count))
                .font(.caption2).foregroundStyle(.secondary)
            Spacer(minLength: 4)
            groupingMenu(grouping)
            Button {
                isManaging.toggle()
            } label: {
                Text(isManaging ? tCopy("完成", "Done") : tCopy("管理", "Manage"))
                    .font(.caption)
                    .foregroundStyle(isManaging ? Color.accentColor : .secondary)
            }
            .buttonStyle(.pressable)
            .accessibilityAddTraits(isManaging ? .isSelected : [])
            .accessibilityIdentifier("intraday-t-manage")
        }
        .padding(.horizontal, 2)
    }

    private func totals(for scope: [Row], all: [Row], scopeCompleted: Bool, pickedCount: Int) -> some View {
        let amounts = Amounts(scope)
        let showPaired = scopeCompleted && !amounts.paired.isEmpty
        let showLockedTotal = scopeCompleted && !showPaired && !scope.isEmpty
        let gross = showPaired ? amounts.paired.compactMap(\.realizedGross) : amounts.estimates.compactMap(\.estimatedGross)
        let net = showPaired ? amounts.verified : amounts.estimated
        let grossAmount = gross.isEmpty ? nil : gross.reduce(0, +)
        let netAmount = net.isEmpty ? nil : net.reduce(0, +)
        let hasReferenceQuote = scope.contains { !$0.isCompleted && $0.gross != nil && $0.snapshot.quoteStatus == .reference }
        let hasReferenceFees = amounts.referenceFees
        let label = pickedCount > 0 ? tCopy("选中 \(pickedCount) 笔", "\(pickedCount) selected") : tCopy("合计", "Total")
        let grossTitle = showLockedTotal ? tCopy("锁价预估毛额", "Locked est. gross")
            : scopeCompleted ? tCopy("已配对毛额", "Paired gross") : tCopy("预估毛额", "Est. gross")
        let netTitle = showLockedTotal ? tCopy("锁价预估净额", "Locked est. net")
            : showPaired && amounts.pending > 0 ? tCopy("已核配对净额", "Verified paired net")
            : scopeCompleted ? tCopy("已配对净额", "Paired net") : tCopy("预估净额", "Est. net")
        let selectAll = all.map(\.id)
        return VStack(spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                if isManaging {
                    Button {
                        if pickedCount == all.count { board.pickedIDs.subtract(selectAll) }
                        else { board.pickedIDs.formUnion(selectAll) }
                    } label: {
                        Image(systemName: pickedCount == 0 ? "square" : pickedCount == all.count
                              ? "checkmark.square.fill" : "minus.square.fill")
                            .foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.pressable)
                    .disabled(all.isEmpty)
                    .accessibilityLabel(pickedCount == all.count ? tCopy("清除勾选", "Clear selection") : tCopy("全选", "Select all"))
                }
                Text(label + " · " + grossTitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                if gross.count < scope.count {
                    Text("\(gross.count)/\(scope.count)").font(.caption2).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Text(tMoney(grossAmount))
                    .font(.system(size: 15, weight: .semibold)).monospacedDigit()
                    .foregroundStyle(netColor(grossAmount)).lineLimit(1).minimumScaleFactor(0.66)
                    .accessibilityIdentifier("intraday-t-total-gross")
            }
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(netTitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                if amounts.pending > 0 {
                    Text(tCopy("\(amounts.pending) 笔费用待核", "\(amounts.pending) fees pending"))
                        .font(.caption2).foregroundStyle(.orange).lineLimit(1)
                }
                if hasReferenceFees && !showPaired {
                    Text(tCopy("含参考费率", "Reference fees"))
                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
                if hasReferenceQuote {
                    Text(tCopy("休市参考", "Reference quote"))
                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 4)
                Text(tMoney(netAmount))
                    .font(.system(size: 13, weight: .semibold)).monospacedDigit()
                    .foregroundStyle(netColor(netAmount)).lineLimit(1).minimumScaleFactor(0.7)
            }
            if showPaired && !amounts.estimates.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(tCopy("锁价预估净额", "Locked est. net")).font(.caption2).foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    if hasReferenceFees { Text(tCopy("含参考费率", "Reference fees")).font(.caption2).foregroundStyle(.secondary) }
                    groupAmount("", amounts: amounts.estimated)
                }
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 7))
    }

    private func line(_ row: Row, index: Int, ids: [UUID]) -> some View {
        let record = row.record
        let snapshot = row.snapshot
        let expanded = board.expandedID == row.id
        let picked = isManaging && board.pickedIDs.contains(row.id)
        let quantity = snapshot.displayedQuantity(for: record)
        let title = record.displayName ?? appState.displayName(for: record.symbol)
        let status = state(for: row)
        let note = quoteNote(for: row)
        let netHint = netLabel(for: row)
        return HStack(alignment: .top, spacing: 6) {
            if isManaging {
                VStack(alignment: .leading, spacing: 4) {
                    Button {
                        if picked { board.pickedIDs.remove(row.id) }
                        else { board.pickedIDs.insert(row.id) }
                    } label: {
                        Image(systemName: picked ? "checkmark.square.fill" : "square")
                            .foregroundStyle(picked ? Color.accentColor : Color.secondary)
                            .frame(width: 15, height: 15, alignment: .leading)
                    }
                    .buttonStyle(.pressable)
                    .accessibilityLabel((picked ? tCopy("取消勾选 ", "Deselect ") : tCopy("勾选 ", "Select ")) + title)
                    if ids.count > 1 { orderHandle(index: index, ids: ids) }
                }
                .padding(.top, 1)
            }
            Button {
                board.editingID = nil
                board.expandedID = expanded ? nil : row.id
            } label: {
                VStack(alignment: .leading, spacing: 5) {
                    // Line 1 — name, direction, chevron on the left; money on the right.
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(title).font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(expanded ? Color.accentColor : Color.primary)
                            .lineLimit(1).truncationMode(.middle)
                        Text(record.direction.shortLabel).font(.system(size: 9, weight: .medium))
                            .fixedSize()
                            .padding(.horizontal, 3).padding(.vertical, 1)
                            .foregroundStyle(.secondary)
                            .background(.quaternary, in: RoundedRectangle(cornerRadius: 3))
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 7, weight: .semibold)).foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        if row.gross == nil {
                            Text(snapshot.needsReview ? tCopy("待核对", "Review")
                                 : snapshot.quoteStatus == .stale ? tCopy("报价过期", "Stale") : tCopy("待报价", "No quote"))
                                .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        } else {
                            Text(tMoney(row.gross))
                                .font(.system(size: 16, weight: .semibold)).monospacedDigit()
                                .foregroundStyle(netColor(row.gross))
                                .lineLimit(1).minimumScaleFactor(0.66)
                        }
                    }
                    // Line 2 — first fill on the left; live or exit price on the right.
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(tPrice(snapshot.firstPrice, digits: record.security.decimals) + " × " + quantity.formatted())
                            .font(.caption2).monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
                        Spacer(minLength: 4)
                        HStack(spacing: 3) {
                            if row.isCompleted {
                                if snapshot.pairedQuantity > 0 && (record.lockedPrice != nil || record.secondFills.count > 1) {
                                    Text(tCopy("均价", "Avg"))
                                } else {
                                    Text(record.direction == .reverse ? tCopy("回补", "Buy") : tCopy("卖出", "Sell"))
                                }
                            } else if snapshot.quoteStatus == .live {
                                Text(tCopy("现价", "Last"))
                            } else if snapshot.quoteStatus == .reference {
                                Text(tCopy("收盘", "Close"))
                            }
                            Text(tPrice(row.isCompleted ? snapshot.exitPrice : snapshot.quotePrice, digits: record.security.decimals))
                                .monospacedDigit().foregroundStyle(record.lockedPrice == nil && !row.isCompleted ? .primary : .secondary)
                                .lineLimit(1)
                        }
                        .font(.caption2).foregroundStyle(.secondary)
                    }
                    // Line 3 — date and state on the left; net (or what still blocks it) on the right.
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(tShortDate(snapshot.firstDate))
                            .font(.caption2).monospacedDigit().foregroundStyle(.secondary)
                        if let status {
                            Text(status).font(.caption2)
                                .foregroundStyle(snapshot.needsReview || snapshot.feesPending ? .orange : .secondary)
                                .lineLimit(1)
                        }
                        if let note {
                            Text(note).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        HStack(spacing: 3) {
                            if let netHint { Text(netHint).foregroundStyle(.secondary).lineLimit(1) }
                            if row.net != nil {
                                Text(tMoney(row.net)).foregroundStyle(netColor(row.net)).monospacedDigit()
                            }
                        }
                        .font(.caption2).lineLimit(1).minimumScaleFactor(0.76)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.pressable)
            .accessibilityHint(tCopy("展开保本价、目标测算和成交", "Show break-even, targets, and fills"))
        }
        .padding(.top, 6)
        .padding(.bottom, 5)
        .padding(.horizontal, 4)
        .contextMenu {
            if row.isCompleted, row.snapshot.exitPrice != nil {
                Button(row.record.direction.flipLabel) { flip(row.record) }
            }
            Button(tCopy("修改记录", "Edit record")) { beginEditing(row.id) }
            if ids.count > 1 {
                Divider()
                Button(tCopy("上移", "Move up")) { move(at: index, to: index - 1, ids: ids) }.disabled(index == 0)
                Button(tCopy("下移", "Move down")) { move(at: index, to: index + 1, ids: ids) }.disabled(index == ids.count - 1)
                Divider()
                Button(tCopy("移到顶部", "Move to top")) { move(at: index, to: 0, ids: ids) }.disabled(index == 0)
                Button(tCopy("移到底部", "Move to bottom")) { move(at: index, to: ids.count - 1, ids: ids) }.disabled(index == ids.count - 1)
            }
        }
    }

    private func netLabel(for row: Row) -> String? {
        guard row.net != nil else {
            if row.isCompleted && row.snapshot.feesPending { return tCopy("净额待核", "Net unverified") }
            return nil
        }
        if row.snapshot.usesReferenceFees { return tCopy("参考净", "Ref. net") }
        if row.isCompleted && row.record.lockedPrice == nil { return tCopy("配对净", "Paired net") }
        return tCopy("预估净", "Est. net")
    }

    private func orderHandle(index: Int, ids: [UUID]) -> some View {
        Image(systemName: "line.3.horizontal")
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(width: 18, height: 16, alignment: .leading)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 3, coordinateSpace: .named(orderSpace))
                .updating($dragging) { value, state, _ in
                    let target = dropIndex(at: value.location.y, from: index, ids: ids)
                    state = RowDrag(source: ids[index], target: target.map { ids[$0] }, afterTarget: target.map { $0 > index } ?? false)
                }
                .onEnded { value in
                    if let target = dropIndex(at: value.location.y, from: index, ids: ids) {
                        move(at: index, to: target, ids: ids)
                    }
                })
            .help(tCopy("拖动调整顺序", "Drag to reorder"))
            .accessibilityLabel(tCopy("调整顺序", "Reorder"))
            .accessibilityAction(named: Text(tCopy("上移", "Move up"))) { move(at: index, to: index - 1, ids: ids) }
            .accessibilityAction(named: Text(tCopy("下移", "Move down"))) { move(at: index, to: index + 1, ids: ids) }
    }

    private func dropIndex(at y: CGFloat, from index: Int, ids: [UUID]) -> Int? {
        guard let source = rowBounds[ids[index]] else { return nil }
        if y < source.midY {
            return (0..<index).first { rowBounds[ids[$0]].map { y <= $0.midY } ?? false }
        }
        return ((index + 1)..<ids.count).reversed().first { rowBounds[ids[$0]].map { y >= $0.midY } ?? false }
    }

    private func move(at index: Int, to target: Int, ids: [UUID]) {
        guard ids.indices.contains(target), index != target else { return }
        do {
            try withAnimation(reduceMotion ? nil : .snappy(duration: 0.18)) {
                try board.move(ids[index], to: ids[target], within: ids, account: account)
            }
            orderError = nil
        } catch {
            orderError = error.localizedDescription
        }
    }

    private func flip(_ record: IntradayTRecord) {
        do {
            try board.flipDirection(from: record.id)
            orderError = nil
        } catch {
            orderError = error.localizedDescription
        }
    }

    private func state(for row: Row) -> String? {
        if row.snapshot.needsReview { return tCopy("待核对", "Review") }
        if row.record.lockedPrice != nil {
            return row.snapshot.pairedQuantity > 0
                ? tCopy("部分入账 · 余量锁价", "Partly paired · locked")
                : tCopy("锁价未入账", "Estimate only")
        }
        if row.isCompleted { return row.snapshot.feesPending ? tCopy("费用待核", "Check fees") : tCopy("已配对", "Paired") }
        if row.snapshot.pairedQuantity > 0 { return tCopy("部分成交", "Partly paired") }
        return nil
    }

    private func quoteNote(for row: Row) -> String? {
        let snap = row.snapshot
        if snap.needsReview || row.record.lockedPrice != nil || row.isCompleted { return nil }
        switch snap.quoteStatus {
        case .unavailable, .stale: return nil
        case .reference:
            let calendar = IntradayTBoardStore.marketCalendar
            let style = Date.FormatStyle(locale: PulseLocalization.currentLocale, calendar: calendar, timeZone: calendar.timeZone)
                .month(.twoDigits).day(.twoDigits).hour().minute()
            return snap.quoteTime.map { tCopy("参考 ", "Ref ") + $0.formatted(style) }
        case .live:
            guard let gap = snap.amountToTarget else { return nil }
            if gap == 0 { return tCopy("已到目标", "At target") }
            return (row.record.direction == .reverse ? tCopy("再跌 ", "Down ") : tCopy("再涨 ", "Up "))
                + tPrice(gap, digits: row.record.security.decimals)
        }
    }

    private func netColor(_ value: Decimal?) -> Color {
        guard let value else { return .secondary }
        return appState.palette.color(for: NSDecimalNumber(decimal: value).doubleValue)
    }
}

private struct IntradayTAddForm: View {
    @Environment(AppState.self) private var appState
    let account: BrokerageAccountID
    @State private var error: String?
    @State private var response: (request: SearchRequest, matches: [SymbolInfo]?)?
    @State private var retry = 0

    private struct SearchRequest: Equatable {
        let query: String
        let retry: Int
    }

    var body: some View {
        @Bindable var board = appState.intradayT
        let query = board.draftSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let request = SearchRequest(query: query, retry: retry)
        let choices = board.candidates(for: account)
        VStack(alignment: .leading, spacing: 6) {
            if !query.isEmpty {
                results(for: request, board: board)
            } else if let selected = board.draftSearchSelection, selected.symbol == board.addSymbol {
                HStack {
                    Text(selected.resolvedDisplayName + " · " + selected.symbol.displayCode).lineLimit(1)
                    Spacer()
                    Button(tCopy("换标的", "Change")) {
                        board.draftSearchSelection = nil
                        board.addSymbol = nil
                    }
                }
            } else if !choices.isEmpty {
                Picker(tCopy("标的", "Symbol"), selection: $board.addSymbol) {
                    Text(tCopy("选择标的", "Select a symbol")).tag(nil as SymbolID?)
                    ForEach(choices) { item in
                        Text(item.resolvedDisplayName + " · " + item.symbol.displayCode).tag(Optional(item.symbol))
                    }
                }
            } else {
                Text(tCopy("输入股票或 ETF 的代码或名称。", "Enter a mainland stock or ETF code or name."))
                    .font(.caption).foregroundStyle(.secondary)
            }

            if query.isEmpty && board.addSymbol != nil {
                Picker(tCopy("方向", "Direction"), selection: $board.draftDirection) {
                    Text(tCopy("正 T · 先买后卖", "Buy first")).tag(IntradayTDirection.forward)
                    Text(tCopy("倒 T · 先卖后买", "Sell first")).tag(IntradayTDirection.reverse)
                }.pickerStyle(.segmented)
                HStack {
                    TextField(tCopy("首笔价格", "First price"), text: $board.draftFirstPrice)
                        .accessibilityLabel(tCopy("首笔价格", "First price"))
                    TextField(tCopy("股数 / 份数", "Units"), text: $board.draftQuantity)
                        .accessibilityLabel(tCopy("股数 / 份数", "Units"))
                }
                HStack {
                    DatePicker(tCopy("首笔日期", "First date"), selection: $board.draftDate, in: ...Date.now, displayedComponents: .date)
                        .labelsHidden().accessibilityLabel(tCopy("首笔日期", "First date"))
                    Spacer()
                    Button(tCopy("添加测算", "Add estimate")) { add(board) }.buttonStyle(.borderedProminent)
                }
            }
            if let error { Text(error).font(.caption2).foregroundStyle(.red) }
        }
        .padding(8).frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 7))
        .task(id: request) { await search(request, board: board) }
    }

    @ViewBuilder
    private func results(for request: SearchRequest, board: IntradayTBoardStore) -> some View {
        if request.query.count > 64 {
            Text(tCopy("请输入较短的名称或代码。", "Enter a shorter name or code.")).font(.caption).foregroundStyle(.secondary)
        } else if let response, response.request == request {
            if let matches = response.matches {
                if matches.isEmpty {
                    Text(tCopy("未找到沪深股票或 ETF。", "No mainland stocks or ETFs found."))
                        .font(.caption).foregroundStyle(.secondary)
                }
                ForEach(matches) { info in
                    Button {
                        board.draftSearchSelection = info
                        board.addSymbol = info.symbol
                        board.draftSearchQuery = ""
                        error = nil
                    } label: {
                        HStack {
                            Text(info.resolvedDisplayName).lineLimit(1)
                            Spacer()
                            Text(info.symbol.displayCode).monospacedDigit().foregroundStyle(.secondary)
                            Image(systemName: "plus").foregroundStyle(Color.accentColor)
                        }.frame(minHeight: 25)
                    }.buttonStyle(.pressable)
                }
            } else {
                HStack {
                    Text(tCopy("查询失败", "Search failed")).foregroundStyle(.secondary)
                    Spacer()
                    Button(tCopy("重试", "Retry")) { retry += 1 }
                }.font(.caption)
            }
        } else {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(tCopy("正在查找标的", "Searching")).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func search(_ request: SearchRequest, board: IntradayTBoardStore) async {
        guard !request.query.isEmpty, request.query.count <= 64 else { return }
        do {
            try await Task.sleep(for: .milliseconds(220))
            let results = try await appState.search(request.query)
            try Task.checkCancellation()
            var seen: Set<SymbolID> = []
            let supported = results.filter { board.security(for: $0) != nil && seen.insert($0.symbol).inserted }
            response = (request, Array(supported.prefix(6)))
        } catch {
            if !Task.isCancelled { response = (request, nil) }
        }
    }

    private func add(_ board: IntradayTBoardStore) {
        guard let symbol = board.addSymbol, let price = tDecimal(board.draftFirstPrice),
              let quantity = Int(board.draftQuantity.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            error = tCopy("请输入首笔价格和整数数量。", "Enter a first price and a whole quantity.")
            return
        }
        do {
            try board.add(account: account, symbol: symbol, direction: board.draftDirection,
                          firstPrice: price, quantity: quantity, date: board.draftDate, searchResult: board.draftSearchSelection)
        } catch { self.error = error.localizedDescription }
    }
}

private struct IntradayTExitControls: View {
    @Environment(AppState.self) private var appState
    let record: IntradayTRecord
    let snapshot: IntradayTSnapshot
    @Binding var route: PopoverRoute
    let onEdit: () -> Void
    @State private var error: String?

    private var board: IntradayTBoardStore { appState.intradayT }
    private var priceLabel: String {
        record.direction == .reverse ? tCopy("回补价", "Buy-back price") : tCopy("卖出价", "Sell price")
    }
    private var completedPriceLabel: String {
        if record.lockedPrice != nil {
            return snapshot.pairedQuantity > 0 ? tCopy("均价", "Avg") : priceLabel
        }
        return record.secondFills.count > 1 ? tCopy("均价", "Avg") : tCopy("成交价", "Fill")
    }

    var body: some View {
        let text = board.draftExitPrices[record.id] ?? ""
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                if snapshot.isCompleted(record) {
                    if let price = snapshot.exitPrice ?? record.lockedPrice {
                        Text(completedPriceLabel + " " + tPrice(price, digits: record.security.decimals))
                            .monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
                        Button(record.direction.flipLabel) { flip() }
                            .help(tCopy(
                                "以 \(tPrice(price, digits: record.security.decimals)) 为首笔价新建\(record.direction.opposite.label)",
                                "Start a \(record.direction.opposite.label.lowercased()) record from \(tPrice(price, digits: record.security.decimals))"
                            ))
                            .accessibilityIdentifier("intraday-t-flip")
                    }
                    Spacer(minLength: 4)
                    Button(tCopy("修改", "Edit"), action: onEdit)
                        .buttonStyle(.borderless)
                    if record.lockedPrice != nil {
                        Button(tCopy("解锁", "Unlock")) { setLock(nil) }
                            .buttonStyle(.borderless)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    TextField(priceLabel, text: Binding(
                        get: { board.draftExitPrices[record.id] ?? "" },
                        set: {
                            board.draftExitPrices[record.id] = $0
                            error = nil
                        }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 99)
                    .monospacedDigit()
                    .onSubmit { lock(text) }
                    .accessibilityLabel(priceLabel)
                    .accessibilityIdentifier("intraday-t-exit-price")
                    Button(tCopy("锁定", "Lock")) { lock(text) }
                        .help(tCopy("按成交价锁定测算", "Lock the estimate at the fill price"))
                        .accessibilityIdentifier("intraday-t-lock")
                        .disabled(text.isEmpty)
                    Spacer(minLength: 4)
                    Button(tCopy("修改", "Edit"), action: onEdit)
                        .buttonStyle(.borderless)
                    if board.position(for: record) != nil {
                        Button(tCopy("记成交", "Record fill")) { recordFill(text) }
                            .buttonStyle(.borderless)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if let error { Text(error).foregroundStyle(.red) }
        }
        .font(.caption2)
    }

    private func lock(_ text: String) {
        guard let price = tDecimal(text), record.security.ticks(at: price) != nil else {
            error = tCopy("请输入有效的" + priceLabel + "。", "Enter a valid fill price.")
            return
        }
        setLock(price)
    }

    private func setLock(_ price: Decimal?) {
        do { try board.setEstimateLock(for: record.id, price: price); error = nil }
        catch { self.error = error.localizedDescription }
    }

    private func flip() {
        do { try board.flipDirection(from: record.id); error = nil }
        catch { self.error = error.localizedDescription }
    }

    private func recordFill(_ text: String) {
        let price = tDecimal(text)
        guard text.isEmpty || price.flatMap({ record.security.ticks(at: $0) }) != nil else {
            error = tCopy("请输入有效的" + priceLabel + "。", "Enter a valid fill price.")
            return
        }
        let side: TradeSide = record.direction == .reverse ? .buy : .sell
        route = .trade(record.symbol, side, .intradayT(record.id, .second, price: price, quantity: snapshot.openQuantity))
    }
}

private struct IntradayTEditForm: View {
    @Environment(AppState.self) private var appState
    @Binding var route: PopoverRoute
    @State private var original: IntradayTRecord
    @State private var draft: IntradayTRecord
    @State private var firstPrice: String
    @State private var quantity: String
    @State private var exitPrice: String
    @State private var error: String?

    init(record: IntradayTRecord, route: Binding<PopoverRoute>) {
        _route = route
        _original = State(initialValue: record)
        _draft = State(initialValue: record)
        _firstPrice = State(initialValue: NSDecimalNumber(decimal: record.firstPrice).stringValue)
        _quantity = State(initialValue: String(record.quantity))
        _exitPrice = State(initialValue: record.lockedPrice.map { NSDecimalNumber(decimal: $0).stringValue } ?? "")
    }

    private var board: IntradayTBoardStore { appState.intradayT }

    var body: some View {
        let canSave = !original.hasLinkedFills || original.lockedPrice != nil
        VStack(alignment: .leading, spacing: 8) {
            Text(tCopy("修改做 T 记录", "Edit T record")).fontWeight(.semibold)
            if original.hasLinkedFills {
                linkedFills
            } else {
                Picker(tCopy("方向", "Direction"), selection: $draft.direction) {
                    Text(IntradayTDirection.forward.label).tag(IntradayTDirection.forward)
                    Text(IntradayTDirection.reverse.label).tag(IntradayTDirection.reverse)
                }.pickerStyle(.segmented).labelsHidden()
                HStack(alignment: .top, spacing: 8) {
                    field(tCopy("首笔价格", "First price"), text: $firstPrice)
                    field(tCopy("股数 / 份数", "Units"), text: $quantity)
                }
                DatePicker(tCopy("首笔日期", "First date"), selection: $draft.date,
                           in: ...max(.now, original.date), displayedComponents: .date)
            }
            if original.lockedPrice != nil {
                field(draft.direction == .reverse ? tCopy("回补价", "Buy-back price") : tCopy("卖出价", "Sell price"),
                      text: $exitPrice)
            }
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button(canSave ? tCopy("取消", "Cancel") : tCopy("完成", "Done")) { board.editingID = nil }
                if canSave {
                    Button(tCopy("保存修改", "Save changes"), action: save).buttonStyle(.borderedProminent)
                }
            }
        }
        .font(.caption)
        .padding(9)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 7))
    }

    private var linkedFills: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(tCopy("成交修改会同步到账本。", "Fill edits update the ledger.")).foregroundStyle(.secondary)
            ForEach([IntradayTLeg.first, .second], id: \.self) { leg in
                let ids = leg == .first ? [original.firstFillID].compactMap { $0 } : original.secondFills.map(\.fillID)
                let fills = board.fills(for: original, leg: leg).filter { ids.contains($0.id) }
                ForEach(fills) { fill in
                    HStack {
                        Text(tPrice(IntradayTCalculation.decimal(fill.price), digits: original.security.decimals)
                             + " × " + PriceFormatter.quantity(fill.quantity)).monospacedDigit()
                        Text(fill.date.formatted(date: .numeric, time: .omitted)).foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        Button(fill.kind == .buy ? tCopy("改买入", "Edit buy") : tCopy("改卖出", "Edit sell")) {
                            route = .editTrade(original.symbol, fill.id, .intradayT(original.id, leg))
                        }
                    }
                }
                if fills.count < ids.count {
                    Text(tCopy("有成交已变更，请在「关联成交」核对。", "A fill has changed. Review linked fills."))
                        .foregroundStyle(.orange)
                }
            }
        }
    }

    private func field(_ label: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).foregroundStyle(.secondary)
            TextField(label, text: text).textFieldStyle(.roundedBorder).monospacedDigit().accessibilityLabel(label)
        }
    }

    private func save() {
        var updated = draft
        if !original.hasLinkedFills {
            guard let price = tDecimal(firstPrice), let count = Int(quantity.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                error = tCopy("请输入有效的首笔价格和数量。", "Enter a valid first price and quantity.")
                return
            }
            updated.firstPrice = price
            updated.quantity = count
        }
        if original.lockedPrice != nil {
            guard let price = tDecimal(exitPrice) else {
                error = tCopy("请输入有效的锁定价格。", "Enter a valid locked price.")
                return
            }
            updated.lockedPrice = price
        }
        do {
            try board.edit(updated, expected: original)
            board.editingID = nil
        } catch { self.error = error.localizedDescription }
    }
}

private struct IntradayTRowEditor: View {
    @Environment(AppState.self) private var appState
    let record: IntradayTRecord
    let snapshot: IntradayTSnapshot
    @Binding var route: PopoverRoute
    @State private var showsTargets = false
    @State private var targetPrice = ""
    @State private var targetNet = ""
    @State private var confirmsRemoval = false
    @State private var error: String?

    private var board: IntradayTBoardStore { appState.intradayT }
    private var digits: Int { record.security.decimals }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(tCopy(record.firstFillID == nil ? "首笔 · 手填" : "首笔 · 已关联", "First fill")).foregroundStyle(.secondary)
                Spacer()
                Text(tPrice(snapshot.firstPrice, digits: digits) + " × " + record.quantity.formatted()).monospacedDigit()
            }
            Text(snapshot.firstDate.formatted(date: .abbreviated, time: .omitted))
                .font(.caption2).foregroundStyle(.secondary)
            if let spread = snapshot.displayedSpreadPercent(for: record) {
                HStack {
                    Text(tCopy("价差", "Spread")).foregroundStyle(.secondary)
                    Spacer()
                    Text(PriceFormatter.percent(NSDecimalNumber(decimal: spread).doubleValue)).monospacedDigit()
                }
            }
            position
            if snapshot.openQuantity > 0 && !snapshot.needsReview {
                HStack {
                    Text(record.direction == .reverse ? tCopy("保本回补", "Break-even buy") : tCopy("保本卖出", "Break-even sell"))
                    Spacer()
                    Text(threshold(snapshot.breakEven)).monospacedDigit()
                }.foregroundStyle(Color.accentColor).fontWeight(.semibold)
                DisclosureGroup(tCopy("目标测算", "Targets"), isExpanded: $showsTargets) { targets }
            }
            if record.direction == .forward && snapshot.openQuantity > 0 {
                Text(record.security == .stock
                     ? tCopy("同日卖出使用原有可卖份额。", "Same-day sales use previously sellable shares.")
                     : tCopy("按该 ETF 的回转规则核对可卖份额。", "Check sellable units under this ETF’s turnaround rules."))
                    .font(.caption2).foregroundStyle(.secondary)
            }
            if snapshot.pairedQuantity > 0 {
                Text(tCopy("已配对 \(snapshot.pairedQuantity) · 未配对 \(snapshot.openQuantity)",
                           "\(snapshot.pairedQuantity) paired · \(snapshot.openQuantity) open")
                     + (snapshot.feesPending ? tCopy(" · 费用待核", " · Check fees") : " · " + tMoney(snapshot.realizedNet)))
                    .foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button(role: .destructive) { confirmsRemoval = true } label: {
                    Image(systemName: "trash").accessibilityLabel(tCopy("移除记录", "Remove record"))
                }.buttonStyle(.borderless)
            }
            if confirmsRemoval {
                HStack {
                    Text(tCopy("移除此看板记录？", "Remove this board record?")).foregroundStyle(.secondary)
                    Spacer()
                    Button(tCopy("取消", "Cancel")) { confirmsRemoval = false }
                    Button(tCopy("移除", "Remove"), role: .destructive) { perform { try board.remove(record.id) } }
                }
            }
            DisclosureGroup(tCopy("关联成交", "Link fills")) {
                IntradayTFillLinks(record: record, leg: .first, route: $route)
                IntradayTFillLinks(record: record, leg: .second, route: $route)
                if record.firstFillID != nil || !record.secondFills.isEmpty {
                    Button(tCopy("查看成交记录", "View trade records")) {
                        route = .transactions(record.symbol, .intradayT(record.id, nil))
                    }.padding(.top, 3)
                }
            }
            DisclosureGroup(board.fees(for: record.account, kind: record.security) == nil
                            ? tCopy("参考费率", "Reference fees") : tCopy("账户费率", "Account fees")) {
                if let estimate = snapshot.estimatedFees {
                    Text(tCopy("本次余量估算费用", "Estimated fees on open units") + " " + tMoney(estimate))
                        .foregroundStyle(.secondary)
                }
                IntradayTFeeEditor(record: record)
            }
            if let error { Text(error).foregroundStyle(.red) }
        }
        .font(.caption)
        .padding(8)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 7))
        .onAppear {
            showsTargets = record.targetPrice != nil || record.targetNet != nil
            targetPrice = record.targetPrice.map { NSDecimalNumber(decimal: $0).stringValue } ?? ""
            targetNet = record.targetNet.map { NSDecimalNumber(decimal: $0).stringValue } ?? ""
        }
    }

    private var position: some View {
        let item = board.position(for: record)
        let tactical = item?.positionAllocationNeedsReconciliation == false
            ? item?.positionAllocation?.portions.filter { $0.pool == .tactical }.reduce(0) { $0 + $1.quantity } : nil
        return HStack(alignment: .firstTextBaseline) {
            Text(tCopy("持仓 / 机动仓", "Holding / tactical")).foregroundStyle(.secondary)
            Spacer()
            Text((item.map { PriceFormatter.quantity($0.positionQuantity) } ?? "—") + " / "
                 + (tactical.map { PriceFormatter.quantity($0) } ?? "—"))
            Text(tCopy("可卖待确认", "Sellable unverified")).font(.caption2).foregroundStyle(.secondary)
        }
    }

    private var targets: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(tCopy("目标价", "Exit price")).foregroundStyle(.secondary)
                TextField(tCopy("目标价", "Exit price"), text: $targetPrice)
                    .onChange(of: targetPrice) { _, text in
                        updateTarget(text, keyPath: \.targetPrice)
                    }
                Text(tMoney(snapshot.netAtTarget)).monospacedDigit()
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(tCopy("目标净额", "Target net")).foregroundStyle(.secondary)
                TextField(tCopy("目标净额", "Target net"), text: $targetNet)
                    .onChange(of: targetNet) { _, text in
                        updateTarget(text, keyPath: \.targetNet)
                    }
                Text(threshold(snapshot.targetExitPrice)).monospacedDigit()
            }
        }
    }

    private func threshold(_ value: Decimal?) -> String {
        value.map { record.direction.comparison + tPrice($0, digits: digits) } ?? "—"
    }

    private func updateTarget(_ text: String, keyPath: WritableKeyPath<IntradayTRecord, Decimal?>) {
        let value = tDecimal(text)
        guard text.isEmpty || value != nil else { return }
        if record[keyPath: keyPath] != value { update { $0[keyPath: keyPath] = value } }
    }

    private func update(_ change: (inout IntradayTRecord) -> Void) {
        perform {
            var fresh = board.records(for: record.account).first { $0.id == record.id } ?? record
            change(&fresh)
            try board.update(fresh)
        }
    }

    private func perform(_ operation: () throws -> Void) {
        do { try operation(); error = nil }
        catch { self.error = error.localizedDescription }
    }
}

private struct IntradayTFillLinks: View {
    @Environment(AppState.self) private var appState
    let record: IntradayTRecord
    let leg: IntradayTLeg
    @Binding var route: PopoverRoute
    @State private var error: String?

    var body: some View {
        let board = appState.intradayT
        let candidates = board.fills(for: record, leg: leg)
        let ids = leg == .first ? [record.firstFillID].compactMap { $0 } : record.secondFills.map(\.fillID)
        let side = leg == .first ? record.direction.firstSide : record.direction.secondSide
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(leg == .first ? tCopy("首笔", "First fill") : tCopy("第二笔", "Second fill"))
                Spacer()
                Menu(tCopy("从成交选择", "Choose fill")) {
                    if candidates.isEmpty { Text(tCopy("暂无成交", "No fills")) }
                    ForEach(candidates.filter { !ids.contains($0.id) }) { fill in
                        Button(label(fill)) { perform { try board.link(fill.id, to: record, leg: leg) } }
                    }
                }.fixedSize()
            }
            ForEach(ids, id: \.self) { id in
                HStack {
                    if let fill = candidates.first(where: { $0.id == id }) {
                        let quantity = leg == .first ? record.quantity : record.secondFills.first { $0.fillID == id }?.quantity ?? 0
                        Text(label(fill, quantity: quantity))
                    } else {
                        Text(tCopy("成交已更正或删除", "Fill changed or removed")).foregroundStyle(.orange)
                    }
                    Spacer(minLength: 4)
                    Button(tCopy("解除", "Unlink")) { perform { try board.unlink(id, from: record, leg: leg) } }
                }
            }
            if board.position(for: record) != nil {
                Button(side == .buy ? tCopy("录入买入", "Record buy") : tCopy("录入卖出", "Record sell")) {
                    route = .trade(record.symbol, side == .buy ? .buy : .sell, .intradayT(record.id, leg))
                }.buttonStyle(.link)
            }
            if let error { Text(error).foregroundStyle(.red) }
        }.padding(.top, 5)
    }

    private func label(_ fill: PositionTransaction, quantity: Int? = nil) -> String {
        fill.date.formatted(date: .numeric, time: .omitted) + " · "
            + tPrice(IntradayTCalculation.decimal(fill.price), digits: record.security.decimals)
            + " × " + (quantity?.formatted() ?? PriceFormatter.quantity(fill.quantity))
    }

    private func perform(_ action: () throws -> Void) {
        do { try action(); error = nil }
        catch { self.error = error.localizedDescription }
    }
}

private struct IntradayTFeeEditor: View {
    @Environment(AppState.self) private var appState
    let record: IntradayTRecord
    @State private var commission = ""
    @State private var minimum = ""
    @State private var tax = ""
    @State private var transfer = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(record.security == .stock ? tCopy("当前账户 · 股票", "Account · Stocks") : tCopy("当前账户 · ETF", "Account · ETFs"))
                .foregroundStyle(.secondary)
            HStack {
                feeField(tCopy("佣金 %", "Commission %"), text: $commission)
                feeField(tCopy("最低佣金 ¥", "Minimum ¥"), text: $minimum)
            }
            HStack {
                feeField(tCopy("卖出税 %", "Sell tax %"), text: $tax)
                feeField(tCopy("过户费 %", "Transfer %"), text: $transfer)
            }
            HStack {
                Button(tCopy("恢复参考费率", "Use reference fees")) { save(nil) }
                Spacer()
                Button(tCopy("保存费率", "Save")) {
                    guard let commission = tDecimal(commission), let minimum = tDecimal(minimum),
                          let tax = tDecimal(tax), let transfer = tDecimal(transfer) else {
                        error = tCopy("请填写各项费率，不收取的项目填 0。", "Enter each fee. Set unused fees to 0.")
                        return
                    }
                    save(IntradayTFees(commissionRate: commission / 100, minimumCommission: minimum,
                                       sellTaxRate: tax / 100, transferRate: transfer / 100))
                }.buttonStyle(.borderedProminent)
            }
            if let error { Text(error).foregroundStyle(.red) }
        }.padding(.top, 5).onAppear { load() }
    }

    private func feeField(_ label: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).foregroundStyle(.secondary)
            TextField(label, text: text)
        }
    }

    private func load() {
        let fees = appState.intradayT.fees(for: record.account, kind: record.security) ?? .reference(for: record.security)
        func string(_ value: Decimal) -> String { NSDecimalNumber(decimal: value).stringValue }
        commission = string(fees.commissionRate * 100)
        minimum = string(fees.minimumCommission)
        tax = string(fees.sellTaxRate * 100)
        transfer = string(fees.transferRate * 100)
    }

    private func save(_ fees: IntradayTFees?) {
        do {
            try appState.intradayT.setFees(fees, account: record.account, kind: record.security)
            load()
            error = nil
        } catch { self.error = error.localizedDescription }
    }
}
