import SwiftUI
import PulseCore
import PulseUI

/// Each point answers "what would closing this quantity here have netted?"
/// A partial trade uses the same remaining lot and allocated entry fee as its row.
struct TProfitSeries {
    struct Point: Equatable {
        let date: Date
        let net: Decimal
        var daily = false
        var value: Double { NSDecimalNumber(decimal: net).doubleValue }
    }

    let record: IntradayTRecord
    let snapshot: IntradayTSnapshot
    let fees: IntradayTFees
    private let calendar = IntradayTBoardStore.marketCalendar

    func net(at price: Decimal) -> Decimal? {
        IntradayTCalculation.evaluate(direction: record.direction, entry: snapshot.firstPrice, exit: price,
            quantity: snapshot.openQuantity > 0 ? snapshot.openQuantity : snapshot.pairedQuantity,
            fees: fees, actualFirstFee: snapshot.actualEntryFee)?.net
    }

    func history(minutes: [Candle], days: [Candle], now: Date) -> [Point] {
        let end = min(now, snapshot.exitDate ?? now)
        var points: [Date: Point] = [:]
        var detailedDays = Set<Date>()
        func add(_ bar: Candle, at date: Date, daily: Bool) {
            guard date >= snapshot.firstDate, date <= end,
                  let price = IntradayTCalculation.decimal(bar.close), let value = net(at: price) else { return }
            points[date] = Point(date: date, net: value, daily: daily)
            if !daily { detailedDays.insert(calendar.startOfDay(for: date)) }
        }
        for bar in minutes where bar.time >= snapshot.firstDate && bar.time <= end {
            let minute = bar.time.timeIntervalSince(calendar.startOfDay(for: bar.time)) / 60
            guard (570...690).contains(minute) || (780...900).contains(minute) else { continue }
            add(bar, at: bar.time, daily: false)
        }
        for bar in days {
            let day = calendar.startOfDay(for: bar.time)
            guard !detailedDays.contains(day) else { continue }
            add(bar, at: day.addingTimeInterval(15 * 3600), daily: true)
        }
        return points.values.sorted { $0.date < $1.date }
    }

    func includingLatest(_ history: [Point]) -> [Point] {
        guard snapshot.openQuantity > 0, snapshot.quoteStatus == .live || snapshot.quoteStatus == .reference,
              let time = snapshot.quoteTime, let price = snapshot.quotePrice, let value = net(at: price) else { return history }
        let day = calendar.startOfDay(for: time)
        let closeHour = time.timeIntervalSince(day) >= 14 * 3600 ? 15.0 : 11.5
        let stamp = snapshot.quoteStatus == .reference ? day.addingTimeInterval(closeHour * 3600) : time
        guard stamp >= snapshot.firstDate, stamp >= (history.last?.date ?? .distantPast) else { return history }
        var result = history
        if result.last?.date == stamp { result.removeLast() }
        result.append(Point(date: stamp, net: value))
        return result
    }
}

struct IntradayTProfitChart: View {
    @Environment(AppState.self) private var appState
    let record: IntradayTRecord
    let snapshot: IntradayTSnapshot
    @State private var history: [TProfitSeries.Point] = []
    @State private var loaded = false

    private struct Request: Equatable {
        let record: IntradayTRecord
        let entry: Date
        let price: Decimal
        let exit: Date?
        let firstFee: Decimal?
        let fees: IntradayTFees
    }

    var body: some View {
        let fees = appState.intradayT.fees(for: record.account, kind: record.security) ?? .reference(for: record.security)
        let series = TProfitSeries(record: record, snapshot: snapshot, fees: fees)
        let request = Request(record: record, entry: snapshot.firstDate, price: snapshot.firstPrice,
                              exit: snapshot.exitDate, firstFee: snapshot.actualEntryFee, fees: fees)
        let title = if snapshot.openQuantity == 0 {
            tCopy("全量平仓模拟", "Simulated exit")
        } else if record.lockedPrice != nil {
            tCopy("余量市价模拟", "Open at market")
        } else if snapshot.pairedQuantity > 0 {
            tCopy("余量预计净盈亏", "Open net P&L")
        } else {
            tCopy("预计净盈亏", "Est. net P&L")
        }
        TProfitPlot(title: title, points: series.includingLatest(history), loaded: loaded)
            .padding(8)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 7))
            .task(id: request) {
                loaded = false
                let symbol = record.symbol
                let calendar = IntradayTBoardStore.marketCalendar
                let loader = appState.detailMarketData
                let cache = appState.market
                var minutes = cache.cachedCandles(for: .init(symbol: symbol, period: .minute1), maxAge: .infinity) ?? []
                var days = cache.cachedCandles(for: .init(symbol: symbol, period: .day), maxAge: .infinity) ?? []
                @MainActor func draw() {
                    let spark = cache.sparklines[symbol] ?? []
                    let bars = (spark.last?.time ?? .distantPast) > (minutes.last?.time ?? .distantPast)
                        ? minutes + spark : (minutes.isEmpty ? spark : minutes)
                    history = series.history(minutes: bars, days: days, now: .now)
                }
                draw()
                var lastDay: Date?
                while !Task.isCancelled {
                    let today = calendar.startOfDay(for: .now)
                    await withTaskGroup(of: (CandlePeriod, [Candle]).self) { group in
                        group.addTask {
                            (.minute1, await loader.loadCandles(symbol: symbol, period: .minute1, count: 1200))
                        }
                        if snapshot.firstDate < today, lastDay != today {
                            group.addTask {
                                (.day, await loader.loadCandles(symbol: symbol, period: .day, count: 500))
                            }
                        }
                        for await (period, bars) in group {
                            guard !Task.isCancelled, !bars.isEmpty else { continue }
                            if period == .day {
                                lastDay = today
                                guard bars != days else { continue }
                                days = bars
                            } else {
                                guard bars != minutes else { continue }
                                minutes = bars
                            }
                            draw()
                        }
                    }
                    guard !Task.isCancelled else { return }
                    loaded = true
                    if snapshot.exitDate != nil { return }
                    repeat {
                        do { try await Task.sleep(for: .seconds(60)) } catch { return }
                    } while !minutes.isEmpty && TradingCalendar.state(of: record.symbol.market, at: .now) != .regular
                }
            }
    }
}

private struct TProfitPlot: View {
    @Environment(AppState.self) private var appState
    let title: String
    let points: [TProfitSeries.Point]
    let loaded: Bool
    @State private var cursor: CGFloat?
    private let calendar = IntradayTBoardStore.marketCalendar

    private func label(_ date: Date, full: Bool = false) -> String {
        let parts = calendar.dateComponents([.month, .day, .hour, .minute], from: date)
        guard let month = parts.month, let dayOfMonth = parts.day,
              let hour = parts.hour, let minute = parts.minute else { return "—" }
        let day = String(format: "%02d/%02d", month, dayOfMonth)
        let time = String(format: "%02d:%02d", hour, minute)
        if full { return day + " " + time }
        guard let start = points.first?.date, let end = points.last?.date else { return day }
        return calendar.isDate(start, inSameDayAs: end) ? time : day
    }

    // Keep trading minutes proportional. Give overnight gaps and close-only
    // days a short, dashed interval so they cannot crowd out the intraday line.
    private var positions: [CGFloat] {
        guard points.count > 1 else { return points.map { _ in 0 } }
        let intervals = zip(points, points.dropFirst()).map { $1.date.timeIntervalSince($0.date) / 60 }
        let regular = intervals.filter { $0 <= 5 }.reduce(0, +)
        let gapCount = max(1, intervals.filter { $0 > 5 }.count)
        let gapWidth = min(20, max(1, regular / Double(gapCount)))
        var offsets: [CGFloat] = [0]
        var elapsed: CGFloat = 0
        for interval in intervals {
            elapsed += interval > 5 ? gapWidth : interval
            offsets.append(elapsed)
        }
        return offsets.map { $0 / max(0.0001, elapsed) }
    }

    var body: some View {
        let x = positions
        let gaps = Set(points.indices.dropFirst().filter {
            points[$0].date.timeIntervalSince(points[$0 - 1].date) > 5 * 60
        })
        let index = cursor.flatMap { location in x.indices.min { abs(x[$0] - location) < abs(x[$1] - location) } }
        let focus = index.map { points[$0] } ?? points.last
        VStack(spacing: 5) {
            HStack(spacing: 4) {
                Text(title).fontWeight(.medium)
                Spacer(minLength: 0)
                if let focus {
                    Text(label(focus.date, full: true)).foregroundStyle(.secondary).font(.caption2)
                    Text(PriceFormatter.signedMoney(focus.value, currencyCode: "CNY"))
                        .foregroundStyle(appState.palette.color(for: focus.value)).fontWeight(.semibold)
                }
            }.lineLimit(1).minimumScaleFactor(0.75)
            if points.count > 1 {
                graph(x: x, gaps: gaps, index: index)
                HStack {
                    Text(label(points[0].date))
                    Spacer()
                    if points.contains(where: \.daily) {
                        Text(tCopy("含日收盘价", "Includes closes"))
                    } else if !gaps.isEmpty {
                        Text(tCopy("虚线为间隔", "Gaps dashed"))
                    }
                    Spacer()
                    Text(label(points[points.count - 1].date))
                }.font(.caption2).foregroundStyle(.secondary).padding(.leading, 42)
            } else {
                Text(!loaded ? tCopy("加载历史行情…", "Loading history…")
                     : tCopy("历史行情不足，暂无法绘制曲线", "Not enough price history"))
                    .foregroundStyle(.secondary).frame(height: 28)
            }
        }
        .font(.caption).monospacedDigit()
    }

    private func graph(x: [CGFloat], gaps: Set<Int>, index: Int?) -> some View {
        let values = points.map(\.value)
        let high = max(0, values.max() ?? 0)
        let low = min(0, values.min() ?? 0)
        let range = max(0.01, high - low)
        let positive = appState.palette.color(for: 1)
        let negative = appState.palette.color(for: -1)
        return Canvas { context, size in
            let left: CGFloat = 44
            let width = size.width - left - 4
            let height = size.height - 12
            func y(_ v: Double) -> CGFloat { 6 + (high - v) / range * height }
            func position(_ i: Int) -> CGPoint { CGPoint(x: left + x[i] * width, y: y(values[i])) }
            let zero = y(0)
            for (index, value) in [0, high, low].enumerated() where index == 0 || abs(y(value) - zero) > 12 {
                let row = y(value)
                var rule = Path()
                rule.move(to: CGPoint(x: left, y: row))
                rule.addLine(to: CGPoint(x: left + width, y: row))
                context.stroke(rule, with: .color(.secondary.opacity(index == 0 ? 0.55 : 0.18)),
                               style: StrokeStyle(lineWidth: 0.7, dash: index == 0 ? [3, 3] : []))
                let label = value.formatted(.number.notation(.compactName).precision(.significantDigits(1...3)))
                context.draw(Text(label).font(.system(size: 9)).foregroundColor(.secondary),
                             at: CGPoint(x: left - 5, y: row), anchor: .trailing)
            }
            var line = Path()
            var bridges = Path()
            var area = Path()
            let start = position(0)
            line.move(to: start)
            area.move(to: CGPoint(x: start.x, y: zero))
            area.addLine(to: start)
            for i in values.indices.dropFirst() {
                let point = position(i)
                if gaps.contains(i) {
                    let previous = position(i - 1)
                    bridges.move(to: previous)
                    bridges.addLine(to: point)
                    line.move(to: point)
                    area.addLine(to: CGPoint(x: previous.x, y: zero))
                    area.closeSubpath()
                    area.move(to: CGPoint(x: point.x, y: zero))
                } else {
                    line.addLine(to: point)
                }
                area.addLine(to: point)
            }
            area.addLine(to: CGPoint(x: left + width, y: zero))
            area.closeSubpath()
            for (color, top, bottom) in [(positive, CGFloat.zero, zero), (negative, zero, size.height)] {
                var layer = context
                layer.clip(to: Path(CGRect(x: 0, y: top, width: size.width, height: bottom - top)))
                layer.fill(area, with: .color(color.opacity(0.09)))
                layer.stroke(bridges, with: .color(color.opacity(0.75)),
                             style: StrokeStyle(lineWidth: 1.1, dash: [3, 3]))
                layer.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: 1.4, lineJoin: .round))
            }
            for i in gaps {
                for sample in [i - 1, i] {
                    let p = position(sample)
                    let dot = Path(ellipseIn: CGRect(x: p.x - 1.6, y: p.y - 1.6, width: 3.2, height: 3.2))
                    context.fill(dot, with: .color(values[sample] >= 0 ? positive : negative))
                }
            }
            let i = index ?? (values.count - 1)
            let point = position(i)
            if index != nil {
                var guide = Path()
                guide.move(to: CGPoint(x: point.x, y: 0))
                guide.addLine(to: CGPoint(x: point.x, y: size.height))
                context.stroke(guide, with: .color(.secondary), style: StrokeStyle(lineWidth: 0.7, dash: [2, 2]))
            }
            let dot = Path(ellipseIn: CGRect(x: point.x - 3, y: point.y - 3, width: 6, height: 6))
            context.fill(dot, with: .color(values[i] >= 0 ? positive : negative))
            context.stroke(dot, with: .color(.white), lineWidth: 1)
        }
        .frame(height: 84)
        .overlay {
            GeometryReader { proxy in
                Color.clear.contentShape(Rectangle()).onContinuousHover { phase in
                    switch phase {
                    case .active(let p): cursor = (p.x - 44) / max(1, proxy.size.width - 48)
                    case .ended: cursor = nil
                    }
                }
            }
        }
    }
}
