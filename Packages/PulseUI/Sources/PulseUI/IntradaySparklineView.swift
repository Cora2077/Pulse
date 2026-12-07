import SwiftUI
import PulseCore

/// Shared by Canvas and coordinate/segment regression checks. A nil shared axis
/// retains trading-minute compression and the US extended-hours wings.
struct IntradaySparklineGeometry {
    struct Point: Equatable {
        let time: Date
        let price: Double
    }
    struct Segment {
        let kind: IntradaySessionKind
        let points: [Point]
    }
    let session: IntradayTradingSession
    let axis: IntradaySharedAxis?
    /// The explicit one-session scope this frame was built for, or nil for the
    /// legacy regular/wing frames every other caller still uses.
    let usScope: USIntradayScope?
    /// The band every point of a one-session frame belongs to. Nil when the frame
    /// is a legacy regular/wing frame or a multi-session scope, where the session's
    /// own per-bar classification stays authoritative.
    let singleSessionKind: IntradaySessionKind?
    /// Unmodified provider bars. Quote samples never become fabricated OHLC/volume.
    let candles: [Candle]
    let points: [Point]
    let quotePoint: Point?

    init(candles: [Candle], market: Market, includesExtendedHours: Bool = false,
         sharedAxis: IntradaySharedAxis? = nil, liveQuote: Quote? = nil, now: Date = .now,
         usScope: USIntradayScope? = nil, sessionReferenceDate: Date? = nil) {
        // Only a US row can carry a US session scope; every other market keeps the
        // frame it always had even if a caller hands one in by mistake.
        let scope = market == .us ? usScope : nil
        // A scoped frame is resolved from the reference the watchlist shares with
        // every row (`now` when the caller has none), never from this row's bars, so
        // an empty or stale row still draws the group's one session.
        let reference = sessionReferenceDate ?? now
        let trend = IntradayTrendSnapshot(candles: candles, market: market,
                                          includesExtendedHours: includesExtendedHours,
                                          now: scope == nil ? now : reference,
                                          usScope: scope)
        let quote = liveQuote.flatMap { quote -> Quote? in
            guard quote.symbol.market == market, quote.price.isFinite, quote.price > 0 else { return nil }
            if let scope {
                return Self.eligibleQuote(quote, inScope: scope, session: trend.session, reference: reference)
            }
            guard quote.timestamp.timeIntervalSince(now) <= 60,
                  quote.marketState == nil || quote.marketState == .regular else { return nil }
            let frame = IntradayTradingSession(market: market, referenceDate: quote.timestamp)
            let atBoundary = quote.timestamp == frame.morningEnd || quote.timestamp == frame.close
            let regular = TradingCalendar.state(of: market, at: quote.timestamp) == .regular
                || (atBoundary && TradingCalendar.state(of: market, at: quote.timestamp.addingTimeInterval(-1)) == .regular)
            return regular && frame.contains(quote.timestamp) ? quote : nil
        }
        // A new trading day's quote (or a cold start with no bars) anchors its own session
        // rather than joining onto yesterday's curve or falling back to wall-clock `.now`.
        // An explicit scope deliberately skips this: its window is the caller's shared
        // clock, so a quote can never re-anchor (or resurrect) the row's session.
        let frame = scope != nil ? trend.session : (quote.map {
            (trend.candles.isEmpty || $0.timestamp > trend.session.close)
                ? IntradayTradingSession(market: market, referenceDate: $0.timestamp, includesExtendedHours: includesExtendedHours)
                : trend.session
        } ?? trend.session)
        session = frame
        self.usScope = scope
        self.singleSessionKind = scope.flatMap { scope -> IntradaySessionKind? in
            switch scope {
            case .regular: .regular
            case .preMarket: .pre
            case .postMarket: .post
            case .overnight: .overnight
            // The watchlist never sends these; they stay on the legacy mixed/wing
            // presentation and therefore keep per-bar classification.
            case .extended, .all: nil
            }
        }
        let axis = IntradaySharedAxis.supports(market) ? sharedAxis : nil
        self.axis = axis
        self.candles = trend.candles.filter { candle in
            guard frame.contains(candle.time) else { return false }
            if let axis, axis.fraction(for: candle.time) == nil { return false }
            if axis != nil, let morning = frame.morningEnd, let afternoon = frame.afternoonStart,
               candle.time > morning && candle.time < afternoon { return false }
            return true
        }
        var samples = self.candles.map { Point(time: $0.time, price: $0.close) }
        var quotePoint: Point?
        if let quote, frame.contains(quote.timestamp),
           quote.timestamp >= (samples.last?.time ?? frame.open),
           axis == nil || axis?.fraction(for: quote.timestamp) != nil {
            let sample = Point(time: quote.timestamp, price: quote.price)
            if samples.last?.time == sample.time { samples.removeLast() }
            samples.append(sample)
            quotePoint = sample
        }
        points = samples
        self.quotePoint = quotePoint
    }

    /// A one-session frame is a single band, so its curve is drawn in the caller's
    /// tint rather than as a muted extended-hours wing.
    var showsSingleSession: Bool { singleSessionKind != nil }

    // MARK: - Explicit US scope

    /// A quote may only extend the session it was actually printed in: its timestamp
    /// has to land inside the shared frame, and its own price session has to name the
    /// selected scope. Without both checks a stale regular or post sample could be
    /// reused as the endpoint of another session's curve.
    private static func eligibleQuote(_ candidate: Quote, inScope scope: USIntradayScope,
                                      session: IntradayTradingSession, reference: Date) -> Quote? {
        // A provider clock cannot lead the shared reference by more than the minute
        // tolerance the legacy rule allows, or the point would sit in the future.
        guard candidate.timestamp <= reference.addingTimeInterval(60),
              session.contains(candidate.timestamp) else { return nil }
        let printed = candidate.priceSession ?? candidate.marketState
        switch scope {
        case .preMarket, .regular, .postMarket, .overnight:
            let expected = expectedPriceSession(for: scope)
            // A regular print may arrive without a state; every extended session has
            // to name itself, or the sample belongs to some other session.
            guard printed == expected || (printed == nil && expected == .regular) else {
                return nil
            }
        case .extended, .all:
            guard printed == nil || printed == .regular else { return nil }
        }
        return candidate
    }

    private static func expectedPriceSession(for scope: USIntradayScope) -> MarketState? {
        switch scope {
        case .preMarket: .preMarket
        case .regular: .regular
        case .postMarket: .postMarket
        case .overnight: .overnight
        case .extended, .all: nil
        }
    }

    func xFraction(for date: Date) -> Double? {
        if let axis { return axis.fraction(for: date) }
        let span = session.axisUpperBound - session.axisLowerBound
        guard span > 0 else { return nil }
        return (session.minuteOffset(for: date) - session.axisLowerBound) / span
    }

    /// Session band of one point. A one-session frame is entirely that band, which
    /// keeps its whole curve in the caller's tint. A multi-session scope (`extended`,
    /// `all`) reuses the module's own US band rule — the frame resolved by the core no
    /// longer carries wings, so its `sessionKind` alone would call every bar regular.
    /// A nil scope keeps the session's own legacy classification.
    private func kind(for date: Date) -> IntradaySessionKind {
        session.sessionKind(for: date)
    }

    var segments: [Segment] {
        guard let first = points.first else { return [] }
        var result: [Segment] = []
        var current = [first]
        var currentKind = kind(for: first.time)
        for candle in points.dropFirst() {
            let previous = current.last!
            let kind = kind(for: candle.time)
            let gap = axis == nil
                ? session.minuteOffset(for: candle.time) - session.minuteOffset(for: previous.time)
                : candle.time.timeIntervalSince(previous.time) / 60
            let crossesLunch: Bool
            if axis != nil, let morning = session.morningEnd, let afternoon = session.afternoonStart {
                crossesLunch = previous.time <= morning && candle.time >= afternoon
            } else { crossesLunch = false }
            if crossesLunch || gap > 20 {
                result.append(Segment(kind: currentKind, points: current))
                current = [candle]; currentKind = kind
            } else if kind != currentKind {
                result.append(Segment(kind: currentKind, points: current))
                current = session.usScope == .all ? [candle] : [previous, candle]; currentKind = kind
            } else { current.append(candle) }
        }
        result.append(Segment(kind: currentKind, points: current))
        return result
    }
}

/// Lightweight Canvas chart. A synchronized group must pass one sharedAxis to
/// all rows and its ruler. Unsupported markets keep their independent session.
public struct IntradaySparklineView: View {
    let candles: [Candle]
    let previousClose: Double?
    let market: Market
    let tint: Color
    let includesExtendedHours: Bool
    let sharedAxis: IntradaySharedAxis?
    let liveQuote: Quote?
    /// Explicit one-session US window, or nil for the legacy regular/wing frame.
    let usScope: USIntradayScope?
    /// The clock the watchlist shares with every row of the group. Nil falls back
    /// to `now`, which is what a caller with no group reference means.
    let sessionReferenceDate: Date?

    public init(candles: [Candle], previousClose: Double? = nil, market: Market, tint: Color,
                includesExtendedHours: Bool = false, referenceMarket: Market? = nil,
                sharedAxis: IntradaySharedAxis? = nil, liveQuote: Quote? = nil,
                usScope: USIntradayScope? = nil, sessionReferenceDate: Date? = nil) {
        self.candles = candles; self.previousClose = previousClose
        self.market = market; self.tint = tint; self.includesExtendedHours = includesExtendedHours
        self.liveQuote = liveQuote
        self.usScope = usScope
        self.sessionReferenceDate = sessionReferenceDate
        // Compatibility for older single-reference callers. The app passes its
        // actual group axis, keeping filters and missing data from changing it.
        self.sharedAxis = sharedAxis ?? referenceMarket.flatMap {
            IntradaySharedAxis(markets: [.sh, .sz, .kr, .kq, .hk, .jp], referenceDate: candles.last?.time ?? .now, reference: $0)
        }
    }

    public var body: some View {
        // `now` stays the legacy clock every existing caller already gets; the
        // watchlist's shared `sessionReferenceDate` only steers an explicit scope.
        let geometry = IntradaySparklineGeometry(candles: candles, market: market,
            includesExtendedHours: includesExtendedHours, sharedAxis: sharedAxis, liveQuote: liveQuote,
            usScope: usScope, sessionReferenceDate: sessionReferenceDate)
        Canvas { context, size in
            context.clip(to: Path(CGRect(origin: .zero, size: size)))
            if let lunch = geometry.axis?.lunchFractions {
                context.fill(Path(CGRect(x: size.width * lunch.lowerBound, y: 0,
                    width: size.width * (lunch.upperBound - lunch.lowerBound), height: size.height)),
                    with: .color(.orange.opacity(0.13)))
            }
            guard !geometry.points.isEmpty else { return }
            let domain = yDomain(for: geometry.points)
            func point(for candle: IntradaySparklineGeometry.Point) -> CGPoint {
                CGPoint(x: size.width * (geometry.xFraction(for: candle.time) ?? 0),
                    y: size.height * (1 - (candle.price - domain.lowerBound) / (domain.upperBound - domain.lowerBound)))
            }
            let session = geometry.session
            if geometry.axis == nil, session.includesExtendedHours {
                for minute in [0.0, session.totalMinutes] {
                    let x = size.width * (minute - session.axisLowerBound) / (session.axisUpperBound - session.axisLowerBound)
                    var rule = Path()
                    rule.move(to: CGPoint(x: x, y: 0)); rule.addLine(to: CGPoint(x: x, y: size.height))
                    context.stroke(rule, with: .color(.secondary.opacity(0.18)), lineWidth: 0.5)
                }
            }
            for segment in geometry.segments {
                // One explicit session is the whole plot, so it keeps the row's tint
                // instead of reading as a muted wing beside a regular curve.
                let color = geometry.showsSingleSession || segment.kind == .regular
                    ? tint : Color.secondary.opacity(0.75)
                var line = Path()
                line.move(to: point(for: segment.points[0]))
                for candle in segment.points.dropFirst() { line.addLine(to: point(for: candle)) }
                var area = line
                area.addLine(to: CGPoint(x: point(for: segment.points.last!).x, y: size.height))
                area.addLine(to: CGPoint(x: point(for: segment.points[0]).x, y: size.height))
                area.closeSubpath()
                context.fill(area, with: .linearGradient(Gradient(colors: [color.opacity(0.16), color.opacity(0.01)]),
                    startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
                context.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: 1.2, lineCap: .round, lineJoin: .round))
            }
            if let sample = geometry.quotePoint {
                let endpoint = point(for: sample)
                context.fill(Path(ellipseIn: CGRect(x: endpoint.x - 1.5, y: endpoint.y - 1.5, width: 3, height: 3)), with: .color(tint))
            }
            if let previousClose {
                let y = size.height * (1 - (previousClose - domain.lowerBound) / (domain.upperBound - domain.lowerBound))
                var rule = Path()
                rule.move(to: CGPoint(x: 0, y: y)); rule.addLine(to: CGPoint(x: size.width, y: y))
                context.stroke(rule, with: .color(.secondary.opacity(0.35)), style: StrokeStyle(lineWidth: 0.5, dash: [2, 2]))
            }
        }
    }

    private func yDomain(for candles: [IntradaySparklineGeometry.Point]) -> ClosedRange<Double> {
        let closes = candles.map(\.price)
        let baseline = previousClose ?? closes.first ?? 0
        var low = min(closes.min() ?? baseline, baseline), high = max(closes.max() ?? baseline, baseline)
        let padding = max((high - low) * 0.1, high * 0.001, 0.0001)
        low -= padding; high += padding
        return low...high
    }
}
