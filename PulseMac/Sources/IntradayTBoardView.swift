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

private func tDecimal(_ raw: String) -> Decimal? {
    let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard value.wholeMatch(of: #/[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)/#) != nil else { return nil }
    return Decimal(string: value, locale: Locale(identifier: "en_US_POSIX"))
}

private extension IntradayTDirection {
    var label: String { self == .reverse ? tCopy("倒 T", "Sell first") : tCopy("正 T", "Buy first") }
    var comparison: String { self == .reverse ? "≤ " : "≥ " }
}

struct IntradayTBoardView: View {
    @Environment(AppState.self) private var appState
    @Binding var route: PopoverRoute

    private var board: IntradayTBoardStore { appState.intradayT }
    private var account: BrokerageAccountID { appState.watchlist.activeBrokerageAccountID }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 15)) { context in
            content(at: context.date)
        }
    }

    private func content(at now: Date) -> some View {
        let rows = board.records(for: account).map {
            Row(record: $0, snapshot: board.snapshot(for: $0, quote: appState.market.quote(for: $0.symbol), now: now))
        }
        let running = rows.filter { !$0.isCompleted }
        let done = rows.filter(\.isCompleted)
        let liveAmounts = running.compactMap { $0.snapshot.estimatedNet }
        let booked = rows.compactMap { $0.snapshot.realizedTodayNet }
        let pendingFees = rows.reduce(0) { $0 + $1.snapshot.pendingFeeFillsToday }
        return ScrollViewReader { reader in
            scrollContent(running: running, done: done,
                          liveAmount: liveAmounts.isEmpty ? nil : liveAmounts.reduce(0, +),
                          valuedCount: liveAmounts.count, realized: booked.isEmpty ? nil : booked.reduce(0, +),
                          pendingFees: pendingFees)
                .onChange(of: board.expandedID, initial: true) { _, id in
                    if let id { reader.scrollTo(id) }
                }
        }
    }

    private func scrollContent(running: [Row], done: [Row], liveAmount: Decimal?, valuedCount: Int,
                               realized: Decimal?, pendingFees: Int) -> some View {
        ScrollView {
            VStack(spacing: 7) {
                header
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
                if board.isAdding { IntradayTAddForm(account: account).id(account) }
                totals(liveAmount: liveAmount, count: valuedCount, openCount: running.count,
                       realized: realized, pendingFees: pendingFees)
                HStack(spacing: 4) {
                    stage(tCopy("进行中", "Open") + " \(running.count)", completed: false)
                    stage(tCopy("已完成", "Closed") + " \(done.count)", completed: true)
                    Spacer()
                    Text("CNY").font(.caption2).foregroundStyle(.secondary)
                }
                let visible = board.showsCompleted ? done : running
                if visible.isEmpty {
                    Text(board.showsCompleted
                         ? tCopy("暂无已完成记录", "No completed records")
                         : tCopy("添加一笔，开始跟踪做 T", "Add a record to start tracking"))
                        .font(.caption).foregroundStyle(.secondary).padding(.vertical, 22)
                        .frame(maxWidth: .infinity)
                } else {
                    VStack(spacing: 0) {
                        HStack(spacing: 8) {
                            Text(tCopy("标的", "Symbol")).frame(maxWidth: .infinity, alignment: .leading)
                            Text(tCopy("现价", "Price")).frame(width: 63, alignment: .trailing)
                            Text(board.showsCompleted ? tCopy("净额 / 状态", "Net / status") : tCopy("净额 / 离目标", "Net / target"))
                                .frame(width: 94, alignment: .trailing)
                        }
                        .font(.caption2).foregroundStyle(.secondary).padding(.horizontal, 4).padding(.bottom, 5)
                        Divider()
                        ForEach(visible) { row in
                            line(row).id(row.id)
                            if board.expandedID == row.id {
                                IntradayTRowEditor(record: row.record, snapshot: row.snapshot, route: $route)
                                    .padding(.bottom, 8)
                            }
                            Divider()
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 10)
            .controlSize(.small)
        }
        .scrollIndicators(.hidden)
    }

    private struct Row: Identifiable {
        var record: IntradayTRecord
        var snapshot: IntradayTSnapshot
        var id: UUID { record.id }
        var isCompleted: Bool { !snapshot.needsReview && (snapshot.openQuantity == 0 || record.lockedPrice != nil) }
    }

    private var header: some View {
        HStack {
            if appState.watchlist.brokerageAccountsEnabled {
                Menu {
                    ForEach(BrokerageAccountID.allCases) { id in
                        Button(AccountIdentity.title(id)) { _ = appState.selectBrokerageAccount(id) }
                    }
                } label: {
                    Text(AccountIdentity.title(account)).lineLimit(1)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            } else {
                Text(AccountIdentity.title(account)).font(.system(size: 12, weight: .semibold))
            }
            Spacer()
            Button {
                if board.isAdding { board.cancelAdding() }
                else {
                    board.draftDate = .now
                    board.isAdding = true
                }
            } label: {
                if board.isAdding { Text(tCopy("取消", "Cancel")) }
                else { Label(tCopy("添加", "Add"), systemImage: "plus") }
            }
            .disabled(board.archiveIsUnreadable)
        }
    }

    private func totals(liveAmount: Decimal?, count: Int, openCount: Int, realized: Decimal?, pendingFees: Int) -> some View {
        HStack(spacing: 10) {
            metric(tCopy("预估净额", "Estimated net"), value: liveAmount,
                   detail: tCopy("\(count) / \(openCount) 笔有效", "\(count) of \(openCount) valued"))
            Divider()
            metric(tCopy("今日已入账", "Booked today"), value: realized,
                   detail: pendingFees > 0 ? tCopy("\(pendingFees) 笔费用待核", "\(pendingFees) with unverified fees")
                       : tCopy("按已配对成交", "From paired fills"))
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(9).background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
    }

    private func metric(_ title: String, value: Decimal?, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(tMoney(value)).font(.system(size: 18, weight: .semibold)).monospacedDigit()
                .foregroundStyle(netColor(value)).lineLimit(1).minimumScaleFactor(0.65)
            Text(detail).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func stage(_ label: String, completed: Bool) -> some View {
        let selected = board.showsCompleted == completed
        return Button { board.showsCompleted = completed } label: {
            Text(label).font(.caption).padding(.horizontal, 6).padding(.vertical, 4)
                .foregroundStyle(selected ? Color.accentColor : .secondary)
                .background(selected ? Color.accentColor.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.pressable)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func line(_ row: Row) -> some View {
        let record = row.record
        let snapshot = row.snapshot
        let selected = board.expandedID == row.id
        let amount = row.isCompleted && record.lockedPrice == nil ? snapshot.realizedNet : snapshot.estimatedNet
        return Button {
            board.expandedID = selected ? nil : row.id
        } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(appState.displayName(for: record.symbol)).font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(selected ? Color.accentColor : Color.primary).lineLimit(1)
                    Text(record.direction.label + " · " + state(for: row))
                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }.frame(maxWidth: .infinity, alignment: .leading)
                Text(tPrice(snapshot.quotePrice, digits: record.security.decimals))
                    .font(.system(size: 12, weight: .medium)).monospacedDigit()
                    .lineLimit(1).minimumScaleFactor(0.75)
                    .frame(width: 63, alignment: .trailing)
                VStack(alignment: .trailing, spacing: 2) {
                    Text(tMoney(amount)).font(.system(size: 12, weight: .semibold)).monospacedDigit()
                        .foregroundStyle(netColor(amount)).lineLimit(1).minimumScaleFactor(0.75)
                    Text(quoteNote(for: row)).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }.frame(width: 94, alignment: .trailing)
            }
            .padding(.horizontal, 4).frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func state(for row: Row) -> String {
        if row.snapshot.needsReview { return tCopy("待核对", "Review") }
        if row.record.lockedPrice != nil { return tCopy("已锁定", "Locked") }
        if row.isCompleted { return tCopy("已配对", "Paired") }
        if row.snapshot.pairedQuantity > 0 { return tCopy("部分成交", "Partly paired") }
        return row.record.direction == .reverse ? tCopy("待买回", "Awaiting buy") : tCopy("待卖出", "Awaiting sell")
    }

    private func quoteNote(for row: Row) -> String {
        let snap = row.snapshot
        if snap.needsReview { return tCopy("核对成交", "Check fills") }
        if row.record.lockedPrice != nil { return tCopy("锁价未入账", "Estimate only") }
        if row.isCompleted { return snap.feesPending ? tCopy("费用待核", "Check fees") : tCopy("已入账", "Booked") }
        switch snap.quoteStatus {
        case .unavailable: return tCopy("待报价", "No quote")
        case .stale: return tCopy("延迟或过期", "Delayed or stale")
        case .reference: return tCopy("休市参考", "Reference")
        case .live:
            guard let gap = snap.amountToTarget else { return tCopy("目标未设", "No target") }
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

    var body: some View {
        @Bindable var board = appState.intradayT
        let candidates = board.candidates(for: account)
        VStack(alignment: .leading, spacing: 6) {
            if candidates.isEmpty {
                Text(tCopy("先在自选添加沪深股票或 ETF。", "Add a mainland stock or ETF to your watchlist first."))
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Picker(tCopy("标的", "Symbol"), selection: $board.addSymbol) {
                    Text(tCopy("选择标的", "Select a symbol")).tag(nil as SymbolID?)
                    ForEach(candidates) { item in
                        Text(item.resolvedDisplayName + " · " + item.symbol.displayCode).tag(Optional(item.symbol))
                    }
                }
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
                        .disabled(board.addSymbol == nil)
                }
            }
            if let error { Text(error).font(.caption2).foregroundStyle(.red) }
        }
        .padding(8).background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 7))
    }

    private func add(_ board: IntradayTBoardStore) {
        guard let symbol = board.addSymbol, let price = tDecimal(board.draftFirstPrice),
              let quantity = Int(board.draftQuantity.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            error = tCopy("请输入首笔价格和整数数量。", "Enter a first price and a whole quantity.")
            return
        }
        do {
            try board.add(account: account, symbol: symbol, direction: board.draftDirection,
                          firstPrice: price, quantity: quantity, date: board.draftDate)
        } catch { self.error = error.localizedDescription }
    }
}

private struct IntradayTRowEditor: View {
    @Environment(AppState.self) private var appState
    let record: IntradayTRecord
    let snapshot: IntradayTSnapshot
    @Binding var route: PopoverRoute
    @State private var targetPrice = ""
    @State private var targetNet = ""
    @State private var lockPrice = ""
    @State private var showsLock = false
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
            position
            HStack {
                Text(record.direction == .reverse ? tCopy("保本回补", "Break-even buy") : tCopy("保本卖出", "Break-even sell"))
                Spacer()
                Text(threshold(snapshot.breakEven)).monospacedDigit()
            }.foregroundStyle(Color.accentColor).fontWeight(.semibold)
            if snapshot.openQuantity > 0 && !snapshot.needsReview {
                targets
                if board.fees(for: record.account, kind: record.security) == nil,
                   let price = record.lockedPrice ?? (snapshot.quoteStatus == .live ? snapshot.quotePrice : nil) {
                    let spread = record.direction == .reverse ? snapshot.firstPrice - price : price - snapshot.firstPrice
                    Text(tCopy("毛价差金额", "Gross spread") + " " + tMoney(spread * Decimal(snapshot.openQuantity)))
                        .foregroundStyle(.secondary)
                }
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
                if record.lockedPrice != nil {
                    Button(tCopy("解除锁定", "Unlock")) {
                        update { $0.lockedPrice = nil }
                        if error == nil { board.showsCompleted = false }
                    }
                } else if snapshot.openQuantity > 0 && !snapshot.needsReview {
                    Button(tCopy("锁定测算", "Lock estimate")) { showsLock.toggle() }
                }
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
            if showsLock && record.lockedPrice == nil {
                HStack {
                    TextField(tCopy("第二笔价格", "Second price"), text: $lockPrice).onSubmit(lock)
                    Button(tCopy("锁定", "Lock"), action: lock)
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
                            ? tCopy("费率待配置", "Set estimated fees") : tCopy("估算费率", "Estimated fees")) {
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

    private func lock() {
        guard let price = tDecimal(lockPrice) else { error = tCopy("请输入第二笔价格。", "Enter the second price."); return }
        update { $0.lockedPrice = price }
        if error == nil {
            showsLock = false
            board.showsCompleted = true
        }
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
                Button(tCopy("清除费率", "Clear")) { save(nil) }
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
        let fees = appState.intradayT.fees(for: record.account, kind: record.security)
        func string(_ value: Decimal?) -> String { value.map { NSDecimalNumber(decimal: $0).stringValue } ?? "" }
        commission = string(fees.map { $0.commissionRate * 100 })
        minimum = string(fees?.minimumCommission)
        tax = string(fees.map { $0.sellTaxRate * 100 })
        transfer = string(fees.map { $0.transferRate * 100 })
    }

    private func save(_ fees: IntradayTFees?) {
        do {
            try appState.intradayT.setFees(fees, account: record.account, kind: record.security)
            load()
            error = nil
        } catch { self.error = error.localizedDescription }
    }
}
