import Foundation
import Testing
import PulseCore
@testable import PulseUI

struct IntradaySparklineSessionTests {
    private func time(_ hour: Int, _ minute: Int = 0, market: Market = .sh) -> Date {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = market.timeZone
        return calendar.date(from: DateComponents(year: 2026, month: 10, day: 21, hour: hour, minute: minute))!
    }
    private func bars(_ times: [Date]) -> [Candle] {
        times.enumerated().map { .init(time: $0.element, open: 100, high: 102, low: 99, close: 100 + Double($0.offset), volume: 100) }
    }
    private func axis(_ markets: [Market]) throws -> IntradaySharedAxis {
        try #require(IntradaySharedAxis(markets: markets, referenceDate: time(10)))
    }

    @Test("The actual renderer places Chinese and Korean opening points on the group ruler")
    func groupOpeningCoordinates() throws {
        let shared = try axis([.sh, .kr])
        let china = IntradaySparklineGeometry(candles: bars([time(9, 30), time(10)]), market: .sh, sharedAxis: shared)
        let korea = IntradaySparklineGeometry(candles: bars([time(8), time(10)]), market: .kr, sharedAxis: shared)
        #expect(abs((china.xFraction(for: time(9, 30)) ?? -1) - 90.0 / 420) < 0.000001)
        #expect(korea.xFraction(for: time(8)) == 0)
        #expect(china.xFraction(for: time(10)) == korea.xFraction(for: time(10)))
        #expect(china.xFraction(for: time(10)) == shared.fraction(for: time(10)))
    }

    @Test("Hong Kong widens one shared frame for all rows, including rows with no data")
    func hongKongUnionAndMissingData() throws {
        let shared = try axis([.sh, .kr, .hk])
        let china = IntradaySparklineGeometry(candles: bars([time(9, 30), time(10)]), market: .sh, sharedAxis: shared)
        let korea = IntradaySparklineGeometry(candles: [], market: .kr, sharedAxis: shared)
        #expect(shared.startMinute == 480); #expect(shared.endMinute == 960)
        #expect(china.xFraction(for: time(14, 12)) == korea.xFraction(for: time(14, 12)))
        #expect(china.xFraction(for: time(14, 12)) == shared.fraction(for: time(14, 12)))
        #expect(korea.candles.isEmpty)
    }

    @Test("Synchronized China breaks across lunch while Korea remains continuous")
    func lunchSegments() throws {
        let shared = try axis([.sh, .kr])
        let china = IntradaySparklineGeometry(candles: bars([time(11, 29), time(11, 30), time(12), time(13), time(13, 1)]), market: .sh, sharedAxis: shared)
        let korea = IntradaySparklineGeometry(candles: bars((0...90).map { time(11, 30).addingTimeInterval(Double($0) * 60) }), market: .kr, sharedAxis: shared)
        #expect(china.segments.count == 2)
        #expect(china.candles.count == 4)
        #expect(china.segments[0].points.last?.time == time(11, 30))
        #expect(china.segments[1].points.first?.time == time(13))
        #expect(korea.segments.count == 1)
        let lunch = try #require(shared.lunchFractions)
        #expect(lunch.lowerBound == china.xFraction(for: time(11, 30)))
        #expect(lunch.upperBound == korea.xFraction(for: time(13)))
    }

    @Test("Synchronization off retains lunch compression, rather than changing the old chart")
    func independentChinaUsesTradingMinutes() {
        let chart = IntradaySparklineGeometry(candles: bars([time(11, 30), time(13), time(13, 1)]), market: .sh)
        #expect(chart.xFraction(for: time(11, 30)) == 0.5)
        #expect(chart.xFraction(for: time(13)) == 0.5)
        #expect(chart.segments.count == 1)
        #expect(chart.axis == nil)
    }

    @Test("Out of bounds data is omitted instead of falling back to an unrelated axis")
    func noFallbackAtEdges() throws {
        let shared = try axis([.sh, .kr])
        let geometry = IntradaySparklineGeometry(candles: bars([time(9, 30), time(10)]), market: .sh, sharedAxis: shared)
        #expect(geometry.xFraction(for: time(7, 59)) == nil)
        #expect(geometry.xFraction(for: time(15, 1)) == nil)
    }

    @Test("Unsupported US rows keep independent regular and extended sessions")
    func usWingsRemainIndependent() throws {
        let shared = try axis([.sh, .kr])
        let chart = IntradaySparklineGeometry(candles: bars([time(4, market: .us), time(20, market: .us)]), market: .us, includesExtendedHours: true, sharedAxis: shared)
        #expect(chart.axis == nil)
        #expect(abs((chart.xFraction(for: time(9, 30, market: .us)) ?? -1) - 0.15) < 0.000001)
        #expect(abs((chart.xFraction(for: time(16, market: .us)) ?? -1) - 0.85) < 0.000001)
        #expect(chart.xFraction(for: time(4, market: .us)) == 0)
        #expect(chart.xFraction(for: time(20, market: .us)) == 1)
    }

    @Test("Narrow ruler labels do not collide or change tick positions")
    func rulerDensity() throws {
        let shared = try axis([.sh, .kr])
        for width in [80.0, 100, 160, 260, 348] {
            let ticks = IntradayAxisRuler.visibleTicks(axis: shared, width: width)
            #expect(ticks.contains(570)); #expect(ticks.last == shared.endMinute)
            let positions = ticks.map { min(max(width * (shared.fraction(minute: $0) ?? 0), 13), width - 13) }
            for (a, b) in zip(positions, positions.dropFirst()) { #expect(b - a >= 28) }
        }
        #expect(IntradayAxisRuler.visibleTicks(axis: shared, width: 348).contains(570))
        #expect(IntradayAxisRuler.visibleTicks(axis: shared, width: 40) == [570])
        #expect(!shared.tickMinutes.contains(540)) // No 09:00 tick masquerading as 09:30.
    }

    @Test("Unsupported-only groups do not create a misleading Asian clock")
    func unsupportedGroup() {
        #expect(IntradaySharedAxis(markets: [.us, .crypto, .metal], referenceDate: time(10)) == nil)
    }
}

/// Bounded one-session support for the watchlist sparkline. The scoped frame comes
/// from `IntradayTrendSnapshot(_:usScope:)`, so these tests check that this view
/// passes the group's shared reference through instead of re-deriving a row's own
/// session, and that a quote only extends the session it was printed in.
struct IntradaySparklineUSScopeTests {
    private let symbol = SymbolID(market: .us, code: "AAPL")

    private func us(_ day: Int, _ hour: Int, _ minute: Int = 0, month: Int = 11,
                     year: Int = 2026) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = Market.us.timeZone
        return calendar.date(from: DateComponents(year: year, month: month, day: day,
                                                  hour: hour, minute: minute))!
    }

    private func bars(_ times: [Date], base: Double = 100) -> [Candle] {
        times.enumerated().map {
            .init(time: $0.element, open: base, high: base + 2, low: base - 1,
                  close: base + Double($0.offset), volume: 100)
        }
    }

    private func quote(_ time: Date, price: Double = 105, state: MarketState?) -> Quote {
        .init(symbol: symbol, price: price, previousClose: 99, timestamp: time,
              marketState: state, priceSession: state)
    }

    private func geometry(_ candles: [Candle], scope: USIntradayScope,
                          reference: Date, quote: Quote? = nil) -> IntradaySparklineGeometry {
        .init(candles: candles, market: .us, liveQuote: quote,
              usScope: scope, sessionReferenceDate: reference)
    }

    @Test("Every row shares one scoped frame even when a row has no or stale bars")
    func sharedFrameAcrossRows() {
        // 10:05 ET on an ordinary Tuesday: the regular frame is that day's session.
        let reference = us(10, 10, 5)
        let empty = geometry([], scope: .regular, reference: reference)
        let stale = geometry(bars([us(3, 11)]), scope: .regular, reference: reference)
        let filled = geometry(bars([us(10, 9, 31), us(10, 10)]), scope: .regular, reference: reference)

        #expect(empty.session.open == filled.session.open)
        #expect(empty.session.close == filled.session.close)
        #expect(stale.session.open == filled.session.open)
        #expect(stale.candles.isEmpty)
        #expect(empty.points.isEmpty)
        #expect(empty.xFraction(for: us(10, 9, 30)) == 0)
        #expect(filled.points.count == 2)
    }

    @Test("A quote whose session label disagrees with the scope is dropped")
    func mismatchedQuoteDropped() {
        let reference = us(10, 21)
        let history = bars([us(10, 20, 5)])
        // Timestamp sits inside the night window, but the print says regular.
        let mislabeled = geometry(history, scope: .overnight, reference: reference,
                                  quote: quote(us(10, 20, 30), state: .regular))
        #expect(mislabeled.quotePoint == nil)
        // A regular scope refuses an overnight print on the same floor.
        let regular = geometry([], scope: .regular, reference: us(10, 10),
                               quote: quote(us(10, 10), state: .overnight))
        #expect(regular.quotePoint == nil)
    }

    @Test("Sparse one-session curves keep their gaps instead of inventing points")
    func sparseGapsPreserved() {
        let reference = us(10, 10, 30)
        let geometry = geometry(bars([us(10, 9, 31), us(10, 10, 29)]), scope: .regular,
                                reference: reference)
        #expect(geometry.points.count == 2)
        #expect(geometry.segments.count == 2)
        #expect(geometry.segments.allSatisfy { $0.kind == .regular })
    }

    private func time(_ hour: Int, _ minute: Int = 0, market: Market) -> Date {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = market.timeZone
        return calendar.date(from: DateComponents(year: 2026, month: 10, day: 21,
                                                  hour: hour, minute: minute))!
    }
}
