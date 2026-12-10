import SwiftUI
import Charts
import Observation
import PulseCore

/// Intraday chart: today's trend plus a solid previous-close baseline; the overall tint follows the price change.
/// The x axis is measured in trading minutes with the lunch break collapsed, so the morning and afternoon
/// sessions each get width proportional to actual trading time — the standard layout for CN/HK minute charts.
/// The domain always spans the full session, so an in-progress day fills in from the left.
/// With `showsExtendedHours` (US only), the pre/post-market sessions attach as compressed gray wings on
/// either side of the regular session, separated by the 9:30 / 16:00 gridlines — the mainstream layout.
///
/// `usScope` (US equity/ETF) narrows that frame to one explicit session choice — regular,
/// pre/regular/post, overnight only, or the whole trading day — and is authoritative over the
/// legacy `showsExtendedHours` preference when present. Overnight stretches stay gray in a mixed
/// day, keep the primary tint when only night is shown, and are shaded behind the line so the
/// four sessions read apart without a second palette.
///
/// Performance: every derived value (snapshot, segments, y-domain, tint) is computed once per body
/// evaluation and passed down as plain data, and the hover crosshair owns its state in a child view —
/// mouse movement must never re-evaluate the chart marks (up to ~2000 of them on a US extended day).
public struct IntradayChartView: View {
    let candles: [Candle]
    let previousClose: Double
    let market: Market
    let palette: ChangePalette
    let showsExtendedHours: Bool
    /// Explicit US session scope; nil keeps the legacy extended-hours preference behavior.
    let usScope: USIntradayScope?
    let showsPercentageAxis: Bool
    let annotations: ChartAnnotationConfiguration?
    @State private var crosshairState = IntradayCrosshairState()

    public init(candles: [Candle], previousClose: Double, market: Market, palette: ChangePalette,
                showsExtendedHours: Bool = false,
                usScope: USIntradayScope? = nil,
                showsPercentageAxis: Bool = false,
                annotations: ChartAnnotationConfiguration? = nil) {
        self.candles = candles
        self.previousClose = previousClose
        self.market = market
        self.palette = palette
        self.showsExtendedHours = showsExtendedHours
        self.usScope = usScope
        self.showsPercentageAxis = showsPercentageAxis
        self.annotations = annotations
    }

    private static let wingTint = Color.secondary.opacity(0.75)
    /// Night bars are a shade darker than the pre/post wings so the four sessions stay legible.
    private static let nightTint = Color.indigo.opacity(0.65)
    /// Backdrop wash behind overnight stretches in a mixed-day chart.
    private static let nightShade = Color.indigo.opacity(0.055)

    public var body: some View {
        let trend = IntradayTrendSnapshot(candles: candles, market: market,
                                          includesExtendedHours: resolvedExtendedHours,
                                          usScope: usScope)
        let session = trend.session
        let nightOnly = usScope == .overnight
        let naturalRange = trend.candles.isEmpty ? nil : ChartPriceRangePolicy.range(
            of: trend.candles.map(\.close) + (validPreviousClose.map { [$0] } ?? [])
        )
        let domain = yDomain(
            for: trend.candles,
            additionalPrices: fittedPlanPrices(naturalRange: naturalRange)
        )
        let tint = tint(for: trend)
        let segments = lineSegments(for: trend)
        let formatter = Self.axisFormatter(for: market)
        let percentageAxisEnabled = showsPercentageAxis && validPreviousClose != nil
        let axisTicks = percentageAxisEnabled
            ? ChartPriceRangePolicy.priceAxisTicks(in: domain, including: validPreviousClose)
            : []

        Chart {
            sessionMarks(session: session, domain: domain)
            marks(segments: segments, session: session, tint: tint,
                  nightOnly: nightOnly, domainLower: domain.lowerBound)
        }
        .chartXScale(domain: session.axisLowerBound...session.axisUpperBound)
        .chartYScale(domain: domain)
        .chartXAxis {
            AxisMarks(values: xTicks(session: session)) { value in
                if let minute = value.as(Double.self) {
                    // Edge ticks sit on the plot border — a gridline there is just visual noise
                    if minute > session.axisLowerBound + 0.5 && minute < session.axisUpperBound - 0.5 {
                        AxisGridLine().foregroundStyle(.quaternary)
                    }
                    AxisValueLabel(anchor: tickAnchor(forMinute: minute, session: session)) {
                        Text(tickLabel(forMinute: minute, session: session, formatter: formatter))
                            .font(.caption2)
                    }
                }
            }
        }
        .chartYAxis {
            if percentageAxisEnabled {
                AxisMarks(position: .leading, values: axisTicks) { value in
                    if let price = value.as(Double.self),
                       let change = ChartPriceRangePolicy.percentageChange(
                        price: price,
                        previousClose: previousClose
                       ) {
                        AxisValueLabel {
                            Text(PriceFormatter.percent(change))
                                .font(.caption2)
                                .foregroundStyle(palette.color(for: change))
                        }
                    }
                }
                AxisMarks(position: .trailing, values: axisTicks) { value in
                    AxisGridLine().foregroundStyle(.quaternary)
                    if let price = value.as(Double.self) {
                        AxisValueLabel(PriceFormatter.price(price, market: market)).font(.caption2)
                    }
                }
            } else {
                AxisMarks(position: .trailing, values: .automatic(desiredCount: 4)) { value in
                    AxisGridLine().foregroundStyle(.quaternary)
                    if let price = value.as(Double.self) {
                        AxisValueLabel(PriceFormatter.price(price, market: market)).font(.caption2)
                    }
                }
            }
        }
        .chartLegend(.hidden)
        .chartPlotStyle { plotArea in
            plotArea
                .padding(.leading, 2)
                .padding(.trailing, 6)
        }
        .chartOverlay { proxy in
            GeometryReader { geo in
                ZStack(alignment: .topLeading) {
                    IntradayCrosshairOverlay(
                        hoverState: crosshairState,
                        candles: trend.candles,
                        session: session,
                        market: market,
                        previousClose: previousClose,
                        tint: tint,
                        wingTint: Self.wingTint,
                        sessionKind: session.sessionKind,
                        nightOnly: nightOnly,
                        formatter: formatter,
                        proxy: proxy,
                        geo: geo
                    )
                    if let annotations {
                        let plot = proxy.plotFrame.map { geo[$0] } ?? .zero
                        let scope = intradayAnnotationScope(annotations.scope, session: session)
                        ChartAnnotationOverlay(
                            configuration: annotations,
                            coordinates: intradayCoordinates(
                                plot: plot,
                                proxy: proxy,
                                session: session,
                                domain: domain,
                                candles: trend.candles,
                                crosshairState: crosshairState,
                                latestRealClose: trend.candles.last?.close,
                                scope: scope
                            )
                        )
                    }
                }
            }
        }
        .onChange(of: annotations?.scope) { _, _ in annotations?.controller.resetTransientState() }
        .onChange(of: market) { _, _ in annotations?.controller.resetTransientState() }
    }

    @ChartContentBuilder
    private func marks(segments: [CandleSegment], session: IntradayTradingSession,
                       tint: Color, nightOnly: Bool,
                       domainLower: Double) -> some ChartContent {
        ForEach(segments) { segment in
            let color = color(for: segment.kind, tint: tint, nightOnly: nightOnly)
            ForEach(segment.candles, id: \.time) { candle in
                LineMark(
                    x: .value("Time", session.minuteOffset(for: candle.time)),
                    y: .value("Price", candle.close),
                    series: .value("Series", "price-\(segment.id)")
                )
                .foregroundStyle(color)
                .lineStyle(StrokeStyle(lineWidth: 1.5))
                AreaMark(
                    x: .value("Time", session.minuteOffset(for: candle.time)),
                    yStart: .value("Baseline", domainLower),
                    yEnd: .value("Price", candle.close),
                    series: .value("Series", "price-\(segment.id)")
                )
                .foregroundStyle(LinearGradient(colors: [color.opacity(0.16), color.opacity(0.02)],
                                                startPoint: .top, endPoint: .bottom))
            }
        }
        if let previousClose = validPreviousClose {
            RuleMark(y: .value("Prev Close", previousClose))
                .foregroundStyle(.secondary.opacity(0.5))
                .lineStyle(StrokeStyle(lineWidth: 0.8))
        }
    }

    /// Each session keeps one stroke color: the day's own tint for the regular session, the
    /// muted wing gray for pre/post, and a deeper indigo for overnight. Night keeps the primary
    /// tint when it is the whole chart — with no regular session beside it, a muted line would
    /// read as missing data rather than as night trading.
    private func color(for kind: IntradaySessionKind, tint: Color, nightOnly: Bool) -> Color {
        switch kind {
        case .regular: tint
        case .pre, .post: Self.wingTint
        case .overnight: nightOnly ? tint : Self.nightTint
        }
    }

    private var showsSingleSession: Bool {
        usScope == .overnight || usScope == .preMarket || usScope == .postMarket
    }

    @ChartContentBuilder
    private func sessionMarks(session: IntradayTradingSession, domain: ClosedRange<Double>) -> some ChartContent {
        if let endOfNight = session.sessionBoundaryDates.first {
            RectangleMark(
                xStart: .value("Night Start", session.axisLowerBound),
                xEnd: .value("Night End", session.minuteOffset(for: endOfNight)),
                yStart: .value("Night Bottom", domain.lowerBound),
                yEnd: .value("Night Top", domain.upperBound)
            )
            .foregroundStyle(Self.nightShade)
            .accessibilityHidden(true)
        }
        ForEach(session.sessionBoundaryDates, id: \.self) { date in
            RuleMark(x: .value("Session Boundary", session.minuteOffset(for: date)))
                .foregroundStyle(.separator.opacity(0.55))
                .lineStyle(StrokeStyle(lineWidth: 0.5, dash: [2, 2]))
        }
    }

    /// The boolean only speaks for the legacy wing frame. An explicit scope resolves its own
    /// window in the core (timezone, holiday, half day and trading day included), so this
    /// answers "no wings" for it and never contradicts the scope the caller handed in — in
    /// particular `.regular` must not inherit a `true` fixture flag and grow wings.
    private var resolvedExtendedHours: Bool {
        guard market == .us, usScope != nil else { return showsExtendedHours }
        return false
    }

    /// Three wall-clock ticks, mainstream-app style (e.g. THS): open at the left edge, close at the
    /// right edge, and the lunch boundary (midday for the US) in between. With extended hours the
    /// edges move out to 4:00 / 20:00 and the 9:30 / 16:00 gridlines double as session separators.
    /// An all-sessions frame labels its own interior boundaries plus both edges; a single
    /// extended session (night, pre, or post) labels open / midpoint / close.
    private func xTicks(session: IntradayTradingSession) -> [Double] {
        let boundaries = session.sessionBoundaryDates.map(session.minuteOffset(for:))
        if !boundaries.isEmpty {
            return [session.axisLowerBound] + boundaries + [session.axisUpperBound]
        }
        if showsSingleSession, session.axisUpperBound > session.axisLowerBound {
            // One continuous session: open, midpoint, close — its edges are not 9:30 / 16:00.
            let mid = (session.axisLowerBound + session.axisUpperBound) / 2
            return [session.axisLowerBound, mid, session.axisUpperBound]
        }
        if session.includesExtendedHours {
            return [session.axisLowerBound, 0, session.totalMinutes, session.axisUpperBound]
        }
        switch market {
        case .sh, .sz, .hk, .metalCN, .jp: return [0, session.morningMinutes, session.totalMinutes]
        // Seoul trades straight through; 195 minutes past 9:00 is 12:15.
        case .kr, .kq: return [0, 195, session.totalMinutes]
        case .us: return [0, 150, session.totalMinutes]  // 150 trading minutes past 9:30 = 12:00
        case .crypto: return [0, 720, session.totalMinutes]
        // The metal session opens at 18:00 ET, so its midpoint is 05:30 ET.
        case .metal: return [0, session.totalMinutes / 2, session.totalMinutes]
        }
    }

    /// The compressed wings are too narrow for two time labels each: "4:00" next to "9:30"
    /// (or "16:00" next to "20:00") collides on narrow windows. Name the wings instead —
    /// their exact times are common knowledge and the hover crosshair shows precise values.
    /// An explicit all-day/night frame prints real times, since its edges carry no such names.
    private func tickLabel(forMinute minute: Double, session: IntradayTradingSession,
                           formatter: DateFormatter) -> String {
        if labelsClockTimes(in: session) {
            return formatter.string(from: session.date(forMinute: minute))
        }
        if session.includesExtendedHours {
            if minute < session.axisLowerBound + 0.5 {
                return PulseLocalization.localizedString("marketState.preMarket")
            }
            if minute > session.axisUpperBound - 0.5 {
                return PulseLocalization.localizedString("marketState.postMarket")
            }
        }
        return formatter.string(from: session.date(forMinute: minute))
    }

    /// True when the frame is not the familiar single 9:30–16:00 (or winged) day, so the
    /// axis prints real clock times instead of the wing names.
    private func labelsClockTimes(in session: IntradayTradingSession) -> Bool {
        !session.sessionBoundaryDates.isEmpty || showsSingleSession
    }

    /// Edge labels anchor inward so they hug the plot borders instead of spilling outside.
    /// In extended mode every label leans away from the narrow wings: the wing names lean
    /// inward from the plot edges and the 9:30 / 16:00 boundary times lean into the wide
    /// regular session — a centered 16:00 would collide with "Post" on narrow windows.
    /// Interior boundaries on a multi-session axis lean toward their own session instead.
    private func tickAnchor(forMinute minute: Double, session: IntradayTradingSession) -> UnitPoint {
        if labelsClockTimes(in: session) {
            if minute <= session.axisLowerBound + 0.5 { return .topLeading }
            if minute >= session.axisUpperBound - 0.5 { return .topTrailing }
            let center = (session.axisLowerBound + session.axisUpperBound) / 2
            return minute < center ? .topTrailing : .topLeading
        }
        if session.includesExtendedHours {
            return minute < session.totalMinutes / 2 ? .topLeading : .topTrailing
        }
        if minute < session.axisLowerBound + 0.5 { return .topLeading }
        if minute > session.axisUpperBound - 0.5 { return .topTrailing }
        return .top
    }

    /// DateFormatter construction is expensive; reuse one per market timezone.
    @MainActor private static var formatterCache: [Market: DateFormatter] = [:]

    @MainActor private static func axisFormatter(for market: Market) -> DateFormatter {
        if let cached = formatterCache[market] { return cached }
        let formatter = DateFormatter()
        formatter.dateFormat = "H:mm"
        formatter.timeZone = market.timeZone
        formatterCache[market] = formatter
        return formatter
    }

    // MARK: - Data shaping

    /// Day-change tint, anchored on the regular session so a gray post-market wing
    /// doesn't recolor the whole chart after the close.
    private func tint(for trend: IntradayTrendSnapshot) -> Color {
        guard let previousClose = validPreviousClose else { return .secondary }
        let session = trend.session
        let reference = trend.candles.last(where: { session.sessionKind(for: $0.time) == .regular })
            ?? trend.candles.last
        guard let reference, reference.close.isFinite, reference.close > 0 else { return .secondary }
        return palette.color(for: reference.close - previousClose)
    }

    private func yDomain(for candles: [Candle], additionalPrices: [Double] = []) -> ClosedRange<Double> {
        let prices = candles.map(\.close).filter { $0.isFinite && $0 > 0 }
            + (validPreviousClose.map { [$0] } ?? [])
            + additionalPrices.filter { $0.isFinite && $0 > 0 }
        guard let lo = prices.min(), let hi = prices.max() else { return 0...1 }
        let pad = max((hi - lo) * 0.1, hi * 0.001)
        guard pad.isFinite, pad > 0 else { return 0...1 }
        return (lo - pad)...(hi + pad)
    }

    private var validPreviousClose: Double? {
        previousClose.isFinite && previousClose > 0 ? previousClose : nil
    }

    private func fittedPlanPrices(naturalRange: ClosedRange<Double>?) -> [Double] {
        guard let annotations, annotations.controller.showsPlans, let naturalRange else { return [] }
        let visible = ChartPriceRangePolicy.visiblePlanPrices(
            annotations.plans,
            showsHistorical: annotations.controller.showsHistoricalPlans
        )
        return ChartPriceRangePolicy.pricesToFit(
            visible,
            naturalRange: naturalRange,
            focusedPrice: annotations.controller.focusedPlanPrice,
            fitsAll: annotations.controller.fitsPlans
        )
    }

    private func intradayAnnotationScope(
        _ proposed: ChartDrawingScope,
        session: IntradayTradingSession
    ) -> ChartDrawingScope {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = market.timeZone
        let date: Date
        if case .intraday(let proposedDay) = proposed {
            date = calendar.startOfDay(for: proposedDay)
        } else {
            date = calendar.startOfDay(for: session.open)
        }
        return .intraday(day: date)
    }

    private func intradayCoordinates(
        plot: CGRect,
        proxy: ChartProxy,
        session: IntradayTradingSession,
        domain: ClosedRange<Double>,
        candles: [Candle],
        crosshairState: IntradayCrosshairState,
        latestRealClose: Double?,
        scope: ChartDrawingScope
    ) -> ChartAnnotationCoordinates {
        let times = candles.map(\.time)
        func xForMinute(_ minute: Double) -> CGFloat? {
            if let position = proxy.position(forX: minute) { return plot.minX + position }
            guard plot.width > 0, session.axisUpperBound != session.axisLowerBound else { return nil }
            let fraction = (minute - session.axisLowerBound) / (session.axisUpperBound - session.axisLowerBound)
            return plot.minX + CGFloat(fraction) * plot.width
        }
        func minuteForX(_ x: CGFloat) -> Double? {
            if let minute: Double = proxy.value(atX: x - plot.minX), minute.isFinite { return minute }
            guard plot.width > 0 else { return nil }
            let fraction = Double((x - plot.minX) / plot.width)
            return session.axisLowerBound + fraction * (session.axisUpperBound - session.axisLowerBound)
        }
        func priceForY(_ y: CGFloat) -> Double? {
            if let price: Double = proxy.value(atY: y - plot.minY), price.isFinite, price > 0 { return price }
            guard plot.height > 0 else { return nil }
            let fraction = Double((y - plot.minY) / plot.height)
            let price = domain.upperBound - fraction * (domain.upperBound - domain.lowerBound)
            return price.isFinite && price > 0 ? price : nil
        }
        func yForPrice(_ price: Double) -> CGFloat? {
            if let position = proxy.position(forY: price) { return plot.minY + position }
            guard price.isFinite, plot.height > 0, domain.upperBound != domain.lowerBound else { return nil }
            let fraction = (domain.upperBound - price) / (domain.upperBound - domain.lowerBound)
            return plot.minY + CGFloat(fraction) * plot.height
        }
        func closestCandle(to minute: Double) -> Candle? {
            candles.min {
                abs(session.minuteOffset(for: $0.time) - minute)
                    < abs(session.minuteOffset(for: $1.time) - minute)
            }
        }
        func anchorAt(_ point: CGPoint) -> ChartAnchor? {
            guard plot.contains(point), let minute = minuteForX(point.x),
                  let candle = closestCandle(to: minute), let price = priceForY(point.y) else { return nil }
            return ChartAnchor(time: candle.time, price: price)
        }
        func snappedAnchorAt(_ point: CGPoint) -> ChartAnchor? {
            guard plot.contains(point), let minute = minuteForX(point.x),
                  let candle = closestCandle(to: minute) else { return nil }
            let freeAnchor = anchorAt(point)
            let price = ChartAnchorSnapPolicy.nearestPrice(
                atY: point.y,
                candidates: [candle.close],
                yForPrice: yForPrice
            ) ?? freeAnchor?.price
            guard let price else { return nil }
            return ChartAnchor(time: candle.time, price: price)
        }
        func shift(_ anchor: ChartAnchor, _ dx: CGFloat, _ dy: CGFloat) -> ChartAnchor? {
            guard ChartAnnotationMath.exactIndex(for: anchor.time, sampleTimes: times) != nil,
                  let x = xForMinute(session.minuteOffset(for: anchor.time)),
                  let minute = minuteForX(x + dx),
                  let first = candles.first, let last = candles.last,
                  minute >= session.minuteOffset(for: first.time),
                  minute <= session.minuteOffset(for: last.time),
                  let candle = closestCandle(to: minute),
                  let y = yForPrice(anchor.price), let price = priceForY(y + dy) else { return nil }
            return ChartAnchor(time: candle.time, price: price)
        }
        let pane = ChartAnnotationMath.pricePane(plot: plot, reservesVolume: false, volumeFraction: 0)
        return ChartAnnotationCoordinates(
            plot: plot,
            pricePane: pane,
            sampleTimes: times,
            market: market,
            palette: palette,
            scopeForNewTrend: scope,
            latestRealClose: latestRealClose,
            xForTime: { time in
                guard ChartAnnotationMath.exactIndex(for: time, sampleTimes: times) != nil else { return nil }
                return xForMinute(session.minuteOffset(for: time))
            },
            anchorAt: anchorAt,
            snappedAnchorAt: snappedAnchorAt,
            onHover: { point in
                guard let point, plot.insetBy(dx: -2, dy: -2).contains(point),
                      let minute = minuteForX(point.x) else {
                    crosshairState.hovered = nil
                    return
                }
                crosshairState.hovered = closestCandle(to: minute)
            },
            yForPrice: yForPrice,
            shiftAnchor: shift,
            pan: { _ in },
            resetView: {}
        )
    }

    /// Gaps are measured in trading minutes: the collapsed lunch break spans ~0 trading
    /// minutes and stays continuous, while genuine data holes still break the line.
    /// Segments also split at session boundaries so the wings render gray; the boundary
    /// candle repeats in both segments to keep the line itself continuous.
    private func lineSegments(for trend: IntradayTrendSnapshot) -> [CandleSegment] {
        let sorted = trend.candles
        let session = trend.session
        guard let first = sorted.first else { return [] }
        let breakMinutes: Double = 20
        var segments: [CandleSegment] = []
        var current = [first]
        var currentKind = session.sessionKind(for: first.time)
        for candle in sorted.dropFirst() {
            let kind = session.sessionKind(for: candle.time)
            let previous = current.last
            let gap = previous.map {
                session.minuteOffset(for: candle.time) - session.minuteOffset(for: $0.time)
            } ?? 0
            if kind != currentKind {
                segments.append(CandleSegment(id: segments.count, kind: currentKind, candles: current))
                current = session.usScope != .all && gap <= breakMinutes
                    ? (previous.map { [$0] } ?? []) + [candle]
                    : [candle]
                currentKind = kind
            } else if gap > breakMinutes {
                segments.append(CandleSegment(id: segments.count, kind: currentKind, candles: current))
                current = [candle]
            } else {
                current.append(candle)
            }
        }
        segments.append(CandleSegment(id: segments.count, kind: currentKind, candles: current))
        return segments
    }
}

private struct CandleSegment: Identifiable {
    let id: Int
    let kind: IntradaySessionKind
    let candles: [Candle]
}

enum USSessionBand {
    static func kind(for date: Date, scope: USIntradayScope?) -> IntradaySessionKind {
        IntradayTradingSession.usSessionKind(for: date, scope: scope)
    }

    /// Whether a scope should tint its extended bands at all. A mixed frame does; a single
    /// session is all one band, so a wash there would only dim the whole plot.
    static func shadesMixedSessions(_ scope: USIntradayScope?) -> Bool {
        guard let scope else { return true }
        return switch scope {
        case .extended, .all: true
        case .regular, .overnight, .preMarket, .postMarket: false
        }
    }

    /// Plot tint for a session band behind the candles: night is a shade deeper than the
    /// pre/post wings, so the four sessions separate without a second candle palette.
    /// Regular bars carry no tint — they are the chart's own baseline.
    static func shade(for kind: IntradaySessionKind) -> Color? {
        switch kind {
        case .regular: nil
        case .pre: Color.blue.opacity(0.045)
        case .post: Color.purple.opacity(0.04)
        case .overnight: Color.indigo.opacity(0.055)
        }
    }
}

/// Compact, low-prominence session menu for US equity/ETF intraday surfaces. It repeats the
/// period controls' typography (9pt, secondary until active) so it reads as an annotation to
/// the chart resolution rather than a second control group.
public struct USIntradayScopeMenu: View {
    @Binding private var scope: USIntradayScope

    /// `scope` is non-optional: the owner resolves the app preference into a concrete scope
    /// before showing the control, so the menu never has to invent a selection.
    public init(scope: Binding<USIntradayScope>) {
        _scope = scope
    }

    /// The four canonical choices. A pre/post-only scope exists for routes that open one
    /// extended session directly; it stays listed only while it is active, so the menu can
    /// never misreport what the chart is showing.
    private var options: [USIntradayScope] {
        var values: [USIntradayScope] = [.regular, .extended, .overnight, .all]
        for extra in [USIntradayScope.preMarket, .postMarket] where extra == scope
            && !values.contains(extra) {
            values.append(extra)
        }
        return values
    }

    public var body: some View {
        Menu {
            Picker(PulseLocalization.localizedString("chart.usSession.title"), selection: $scope) {
                ForEach(options, id: \.self) { option in
                    Text(title(for: option)).tag(option)
                }
            }
            .pickerStyle(.inline)
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "clock")
                    .font(.system(size: 7.5, weight: .semibold))
                Text(title(for: scope))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .font(.system(size: 9, weight: scope == .regular ? .medium : .semibold))
            .foregroundStyle(.secondary)
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(PulseLocalization.localizedString("chart.usSession.title"))
        .accessibilityLabel(PulseLocalization.localizedString("chart.usSession.title"))
    }

    private func title(for option: USIntradayScope) -> String {
        switch option {
        case .regular: PulseLocalization.localizedString("chart.usSession.regular")
        case .extended: PulseLocalization.localizedString("chart.usSession.extended")
        case .overnight: PulseLocalization.localizedString("chart.usSession.overnight")
        case .all: PulseLocalization.localizedString("chart.usSession.all")
        case .preMarket: PulseLocalization.localizedString("marketState.preMarket")
        case .postMarket: PulseLocalization.localizedString("marketState.postMarket")
        }
    }
}

/// Hover crosshair as its own view so `hovered` state changes re-render only these few
/// shapes and tags, never the chart marks behind them.
@Observable @MainActor
private final class IntradayCrosshairState {
    var hovered: Candle?
}

private struct IntradayCrosshairOverlay: View {
    let hoverState: IntradayCrosshairState
    let candles: [Candle]
    let session: IntradayTradingSession
    let market: Market
    let previousClose: Double
    let tint: Color
    let wingTint: Color
    /// Resolves a bar's session for the dot color; a scope may add overnight bars that the
    /// frame's regular-only kinds cannot name.
    let sessionKind: (Date) -> IntradaySessionKind
    let nightOnly: Bool
    let formatter: DateFormatter
    let proxy: ChartProxy
    let geo: GeometryProxy

    var body: some View {
        let plot = proxy.plotFrame.map { geo[$0] } ?? .zero
        ZStack(alignment: .topLeading) {
            Rectangle()
                .fill(Color.clear)
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let point):
                        hoverState.hovered = candle(at: point, plot: plot)
                    case .ended:
                        hoverState.hovered = nil
                    }
                }
            if let hovered = hoverState.hovered,
               let xPos = proxy.position(forX: session.minuteOffset(for: hovered.time)),
               let yPos = proxy.position(forY: hovered.close) {
                let px = plot.origin.x + xPos
                let py = plot.origin.y + min(max(yPos, 0), plot.height)
                ChartCrosshair.lines(px: px, py: py, in: plot)
                Circle()
                    .fill(dotColor(for: hovered))
                    .frame(width: 5, height: 5)
                    .position(x: px, y: py)
                timeTag(for: hovered, px: px, plot: plot)
                priceTag(for: hovered, py: py)
            }
        }
        .onChange(of: candles) { _, _ in hoverState.hovered = nil }
    }

    /// The crosshair dot follows the same session colouring as the line it sits on.
    private func dotColor(for candle: Candle) -> Color {
        switch sessionKind(candle.time) {
        case .regular: tint
        case .pre, .post: wingTint
        case .overnight: nightOnly ? tint : wingTint
        }
    }

    /// Snap to the candle closest to the cursor's trading-minute position.
    private func candle(at point: CGPoint, plot: CGRect) -> Candle? {
        guard plot.insetBy(dx: -2, dy: -2).contains(point),
              let minute: Double = proxy.value(atX: point.x - plot.origin.x) else { return nil }
        return candles.min {
            abs(session.minuteOffset(for: $0.time) - minute) < abs(session.minuteOffset(for: $1.time) - minute)
        }
    }

    /// Time tag on the x-axis strip, clamped so it never clips at the plot edges.
    private func timeTag(for candle: Candle, px: CGFloat, plot: CGRect) -> some View {
        let text = formatter.string(from: candle.time)
        let half = ChartCrosshair.tagWidth(text) / 2
        let x = min(max(px, plot.minX + half), plot.maxX - half)
        return CrosshairTag(text: text)
            .position(x: x, y: min(plot.maxY + 9, geo.size.height - 8))
    }

    /// Price and change aligned to the trailing edge at the crosshair height.
    private func priceTag(for candle: Candle, py: CGFloat) -> some View {
        let price = PriceFormatter.price(candle.close, market: market)
        let change = ChartPriceRangePolicy.percentageChange(price: candle.close, previousClose: previousClose)
        let text = change.map { "\(price)  \(PriceFormatter.percent($0))" } ?? price
        return CrosshairTag(text: text)
            .frame(width: geo.size.width, alignment: .trailing)
            .position(x: geo.size.width / 2, y: py)
            .allowsHitTesting(false)
    }
}
