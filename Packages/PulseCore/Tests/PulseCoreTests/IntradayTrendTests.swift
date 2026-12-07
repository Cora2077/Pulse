import Foundation
import Testing
@testable import PulseCore

@Suite("Canonical intraday trend")
struct IntradayTrendTests {
    @Test("Keeps only the latest exchange session and sorts it")
    func latestSessionFiltering() throws {
        let calendar = exchangeCalendar(.sh)
        let latestDay = try #require(calendar.date(from: DateComponents(year: 2026, month: 7, day: 15)))
        let priorDay = try #require(calendar.date(byAdding: .day, value: -1, to: latestDay))
        let candles = [
            candle(at: priorDay.addingTimeInterval(14 * 3600), close: 90),
            candle(at: latestDay.addingTimeInterval(13 * 3600 + 5 * 60), close: 102),
            candle(at: latestDay.addingTimeInterval(9 * 3600 + 31 * 60), close: 100),
            candle(at: latestDay.addingTimeInterval(8 * 3600), close: 99),
        ]

        let trend = IntradayTrendSnapshot(candles: candles, market: .sh)

        #expect(trend.candles.map(\.close) == [100, 102])
        #expect(trend.session.minuteOffset(for: trend.candles[0].time) == 1)
        #expect(trend.session.minuteOffset(for: trend.candles[1].time) == 125)
        #expect(trend.session.totalMinutes == 240)
    }

    @Test("The collapsed lunch boundary reads as the afternoon open")
    func lunchBoundaryUsesAfternoon() throws {
        let calendar = exchangeCalendar(.sh)
        let day = try #require(calendar.date(from: DateComponents(year: 2026, month: 7, day: 15)))
        let session = IntradayTradingSession(market: .sh, referenceDate: day)

        #expect(session.date(forMinute: session.morningMinutes) == session.afternoonStart)
        #expect(session.date(forMinute: session.morningMinutes - 0.01) == session.morningEnd?.addingTimeInterval(-0.6))
    }

    @Test("Uses one full day of minute data for every market")
    func recommendedCounts() {
        #expect(IntradayTrendSnapshot.recommendedCandleCount(for: .sh) == 400)
        // Longbridge pages the US request as 1,000 recent + up to 600 older rows.
        #expect(IntradayTrendSnapshot.recommendedCandleCount(for: .us) == 1_600)
        #expect(IntradayTrendSnapshot.recommendedCandleCount(for: .crypto) == 1_440)
        // A metal session is 23 hours plus room for the closing bar.
        #expect(IntradayTrendSnapshot.recommendedCandleCount(for: .metal) == 1_400)
    }

    @Test("A metal chart spans one session, 18:00 ET to 17:00 ET")
    func metalSessionFrame() throws {
        let calendar = exchangeCalendar(.metal)
        let wednesday = try #require(calendar.date(from: DateComponents(year: 2026, month: 8, day: 19)))

        // Morning in New York: the session under way opened the evening before.
        let morning = IntradayTradingSession(
            market: .metal,
            referenceDate: wednesday.addingTimeInterval(9 * 3600)
        )
        #expect(calendar.dateComponents([.day, .hour], from: morning.open) == DateComponents(day: 18, hour: 18))
        #expect(calendar.dateComponents([.day, .hour], from: morning.close) == DateComponents(day: 19, hour: 17))
        #expect(morning.totalMinutes == 23 * 60)
        #expect(morning.morningEnd == nil)
        // 09:00 ET is fifteen hours into a session that opened at 18:00.
        #expect(morning.minuteOffset(for: wednesday.addingTimeInterval(9 * 3600)) == 15 * 60)

        // Past 18:00 the next session has already started.
        let evening = IntradayTradingSession(
            market: .metal,
            referenceDate: wednesday.addingTimeInterval(19 * 3600)
        )
        #expect(calendar.dateComponents([.day, .hour], from: evening.open) == DateComponents(day: 19, hour: 18))
    }

    /// London spot is only quoted from the session open, so its line has to start
    /// at the left edge; the older bars Yahoo returns for the COMEX contract
    /// belong to the previous session and are trimmed by the same frame.
    @Test("A metal trend keeps the session on screen, not the calendar day")
    func metalTrendKeepsSession() throws {
        let calendar = exchangeCalendar(.metal)
        let wednesday = try #require(calendar.date(from: DateComponents(year: 2026, month: 8, day: 19)))
        let tuesday = try #require(calendar.date(byAdding: .day, value: -1, to: wednesday))
        let candles = [
            candle(at: wednesday.addingTimeInterval(10 * 3600), close: 90),    // previous session
            candle(at: wednesday.addingTimeInterval(18 * 3600), close: 100),   // session open
            candle(at: wednesday.addingTimeInterval(22 * 3600), close: 101),   // New York evening
            candle(at: tuesday.addingTimeInterval(48 * 3600 + 3 * 3600), close: 102),  // Thu 03:00, small hours
        ]

        let trend = IntradayTrendSnapshot(candles: candles, market: .metal)

        #expect(trend.candles.map(\.close) == [100, 101, 102])
        // The session open sits at the very left of the axis.
        #expect(trend.session.minuteOffset(for: trend.candles[0].time) == 0)
        #expect(trend.session.minuteOffset(for: trend.candles[1].time) == 4 * 60)
        #expect(trend.session.minuteOffset(for: trend.candles[2].time) == 9 * 60)
    }

    @Test("Extended-hours wings compress onto 15% of the plot each")
    func extendedWingGeometry() throws {
        let calendar = exchangeCalendar(.us)
        let day = try #require(calendar.date(from: DateComponents(year: 2026, month: 7, day: 29)))
        let session = IntradayTradingSession(market: .us, referenceDate: day, includesExtendedHours: true)

        let wing = 390.0 * 3 / 14
        #expect(session.totalMinutes == 390)
        #expect(abs(session.axisLowerBound + wing) < 0.001)
        #expect(abs(session.axisUpperBound - (390 + wing)) < 0.001)

        func at(_ hour: Int, _ minute: Int) -> Date {
            calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day)!
        }
        // Pre wing: 4:00 → left edge, 9:30 → 0; regular unchanged; post wing: 16:00 → 390, 20:00 → right edge
        #expect(abs(session.minuteOffset(for: at(4, 0)) - session.axisLowerBound) < 0.001)
        #expect(abs(session.minuteOffset(for: at(6, 45)) - session.axisLowerBound / 2) < 0.001)
        #expect(session.minuteOffset(for: at(9, 30)) == 0)
        #expect(session.minuteOffset(for: at(12, 0)) == 150)
        #expect(session.minuteOffset(for: at(16, 0)) == 390)
        #expect(abs(session.minuteOffset(for: at(18, 0)) - (390 + wing / 2)) < 0.001)
        #expect(abs(session.minuteOffset(for: at(20, 0)) - session.axisUpperBound) < 0.001)

        // date(forMinute:) inverts the wing mapping
        #expect(session.date(forMinute: session.axisLowerBound) == at(4, 0))
        #expect(session.date(forMinute: session.axisUpperBound) == at(20, 0))
        #expect(session.date(forMinute: 390 + wing / 2) == at(18, 0))

        #expect(session.sessionKind(for: at(5, 0)) == .pre)
        #expect(session.sessionKind(for: at(10, 0)) == .regular)
        #expect(session.sessionKind(for: at(17, 0)) == .post)

        // Overnight bars sit outside the extended frame and get filtered out
        #expect(!session.contains(at(21, 0)))
        #expect(!session.contains(at(3, 0)))
        #expect(session.contains(at(4, 30)))
        #expect(session.contains(at(19, 59)))
    }

    @Test("Regular sessions are unaffected by the extended flag on non-US markets")
    func extendedFlagIgnoredOutsideUS() throws {
        let calendar = exchangeCalendar(.hk)
        let day = try #require(calendar.date(from: DateComponents(year: 2026, month: 7, day: 29)))
        let extended = IntradayTradingSession(market: .hk, referenceDate: day, includesExtendedHours: true)
        let regular = IntradayTradingSession(market: .hk, referenceDate: day)
        #expect(extended == regular)
        #expect(!extended.includesExtendedHours)
    }

    @Test("A pre-market-only morning anchors the regular chart on the prior session")
    func preMarketMorningKeepsPriorRegularSession() throws {
        let calendar = exchangeCalendar(.us)
        let today = try #require(calendar.date(from: DateComponents(year: 2026, month: 7, day: 29)))
        let yesterday = try #require(calendar.date(byAdding: .day, value: -1, to: today))
        let candles = [
            candle(at: yesterday.addingTimeInterval(10 * 3600), close: 100),      // yesterday 10:00 regular
            candle(at: yesterday.addingTimeInterval(15 * 3600 + 59 * 60), close: 101),
            candle(at: yesterday.addingTimeInterval(17 * 3600), close: 102),      // yesterday 17:00 post
            candle(at: today.addingTimeInterval(5 * 3600), close: 103),           // today 5:00 pre
        ]

        // Regular mode skips pre/post bars and keeps showing yesterday's session
        let regular = IntradayTrendSnapshot(candles: candles, market: .us)
        #expect(regular.candles.map(\.close) == [100, 101])

        // Extended mode frames today, so the growing pre-market line is what's shown
        let extended = IntradayTrendSnapshot(candles: candles, market: .us, includesExtendedHours: true)
        #expect(extended.candles.map(\.close) == [103])
        #expect(extended.session.sessionKind(for: extended.candles[0].time) == .pre)
    }

    @Test("Extended snapshot keeps pre, regular and post bars of the same day")
    func extendedSnapshotSpansAllSessions() throws {
        let calendar = exchangeCalendar(.us)
        let day = try #require(calendar.date(from: DateComponents(year: 2026, month: 7, day: 29)))
        let candles = [
            candle(at: day.addingTimeInterval(5 * 3600), close: 99),              // pre
            candle(at: day.addingTimeInterval(10 * 3600), close: 100),            // regular
            candle(at: day.addingTimeInterval(17 * 3600), close: 101),            // post
            candle(at: day.addingTimeInterval(21 * 3600), close: 102),            // overnight — dropped
        ]
        let trend = IntradayTrendSnapshot(candles: candles, market: .us, includesExtendedHours: true)
        #expect(trend.candles.map(\.close) == [99, 100, 101])
    }

    @Test("Historical US minute K filtering follows the chart session preference")
    func historicalSessionFiltering() throws {
        let calendar = exchangeCalendar(.us)
        let day = try #require(calendar.date(from: DateComponents(year: 2026, month: 7, day: 29)))
        let candles = [
            candle(at: day.addingTimeInterval(3 * 3600), close: 98),              // overnight
            candle(at: day.addingTimeInterval(5 * 3600), close: 99),              // pre
            candle(at: day.addingTimeInterval(10 * 3600), close: 100),            // regular
            candle(at: day.addingTimeInterval(17 * 3600), close: 101),            // post
            candle(at: day.addingTimeInterval(21 * 3600), close: 102),            // overnight
        ]

        let regular = IntradayTradingSession.filterCandles(
            candles, market: .us, includesExtendedHours: false
        )
        #expect(regular.map(\.close) == [100])

        let extended = IntradayTradingSession.filterCandles(
            candles, market: .us, includesExtendedHours: true
        )
        #expect(extended.map(\.close) == [99, 100, 101])
        #expect(IntradayTradingSession.usSessionKind(for: extended[0].time) == .pre)
        #expect(IntradayTradingSession.usSessionKind(for: extended[1].time) == .regular)
        #expect(IntradayTradingSession.usSessionKind(for: extended[2].time) == .post)
    }

    @Test("US half-day chart closes at 13:00 with post-market ending at 17:00")
    func earlyCloseChartFrame() throws {
        let calendar = exchangeCalendar(.us)
        let day = try #require(calendar.date(from: DateComponents(year: 2026, month: 11, day: 27)))
        let regular = IntradayTradingSession(market: .us, referenceDate: day)
        let extended = IntradayTradingSession(market: .us, referenceDate: day, includesExtendedHours: true)
        #expect(regular.totalMinutes == 210)
        #expect(calendar.component(.hour, from: regular.close) == 13)
        #expect(calendar.component(.hour, from: try #require(extended.postClose)) == 17)
        let afternoon = try #require(calendar.date(bySettingHour: 14, minute: 0, second: 0, of: day))
        #expect(extended.sessionKind(for: afternoon) == .post)
        #expect(IntradayTradingSession.usSessionKind(for: afternoon) == .post)
        #expect(extended.date(forMinute: extended.axisUpperBound) == extended.postClose)
    }

    @Test("HK half-day chart has no afternoon session or lunch gap")
    func hongKongEarlyCloseChartFrame() throws {
        let calendar = exchangeCalendar(.hk)
        let day = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 24)))
        let session = IntradayTradingSession(market: .hk, referenceDate: day)
        #expect(session.totalMinutes == 160)
        #expect(session.morningEnd == nil)
        #expect(session.afternoonStart == nil)
        #expect(calendar.dateComponents([.hour, .minute], from: session.close) == DateComponents(hour: 12, minute: 10))
        #expect(session.date(forMinute: 160) == session.close)
    }

    @Test("Historical bars respect each date's holiday and half-day bounds")
    func dateSpecificSessionFiltering() throws {
        let calendar = exchangeCalendar(.us)
        func at(_ day: Int, _ hour: Int, _ minute: Int = 0) throws -> Date {
            try #require(calendar.date(from: DateComponents(year: 2026, month: 11, day: day, hour: hour, minute: minute)))
        }
        let candles = [
            candle(at: try at(25, 15), close: 1),
            candle(at: try at(26, 10), close: 2),
            candle(at: try at(27, 13), close: 3),
            candle(at: try at(27, 15), close: 4),
            candle(at: try at(27, 17), close: 5),
            candle(at: try at(27, 17, 1), close: 6),
        ]
        let regular = IntradayTradingSession.filterCandles(candles, market: .us, includesExtendedHours: false)
        let extended = IntradayTradingSession.filterCandles(candles, market: .us, includesExtendedHours: true)
        #expect(regular.map(\.close) == [1, 3])
        #expect(extended.map(\.close) == [1, 3, 4, 5])
    }

    /// A projected session re-reads the same instants in the reference zone, which
    /// is what lets a Korean row and a Chinese row share one Beijing-time axis.
    @Test("Projecting onto Beijing moves Seoul's boundaries by the zone difference")
    func seoulProjectedOntoBeijing() throws {
        let seoul = exchangeCalendar(.kr)
        let day = try #require(seoul.date(from: DateComponents(year: 2026, month: 8, day: 19)))
        let session = IntradayTradingSession(market: .kr, referenceDate: day)

        let projected = session.projected(to: .sh)
        let beijing = exchangeCalendar(.sh)

        // Seoul is one hour ahead, so its 09:00 open is Beijing's 08:00. Reading
        // these in the reference zone's calendar is the whole point: a test that
        // checked `open` against a hard-coded Date would pass even if the hour
        // were placed on the wrong calendar day.
        #expect(beijing.dateComponents([.hour, .minute], from: projected.open) == DateComponents(hour: 8, minute: 0))
        #expect(beijing.dateComponents([.hour, .minute], from: projected.close) == DateComponents(hour: 14, minute: 30))
        // Seoul has no lunch break, so the projected axis has none either: folding
        // one in would silently invent a gap the exchange never had.
        #expect(session.morningEnd == nil)
        #expect(projected.morningEnd == nil)
        #expect(projected.afternoonStart == nil)
        #expect(projected.totalMinutes == 390)
        #expect(projected.preOpen == nil && projected.postClose == nil)

        // The same absolute instant must land on the same axis fraction both
        // before and after projecting, or the two lines drift apart on screen.
        let barTime = try #require(seoul.date(from: DateComponents(year: 2026, month: 8, day: 19, hour: 14, minute: 12)))
        let originalOffset = session.minuteOffset(for: barTime)
        let projectedOffset = projected.minuteOffset(for: barTime)
        #expect(abs(originalOffset - projectedOffset) < 0.001)
        #expect(abs(originalOffset / 390 - projectedOffset / projected.totalMinutes) < 0.001)
    }

    /// Projecting a session onto its own market has to be exact, not merely
    /// close: the caller uses it as the identity case, and a session rebuilt
    /// through a calendar could land a second off and break `==` comparisons
    /// that hold sessions in sets.
    @Test("Projecting onto the same market is the identity")
    func projectionIsIdentityForSameMarket() throws {
        let shanghai = exchangeCalendar(.sh)
        let day = try #require(shanghai.date(from: DateComponents(year: 2026, month: 8, day: 19)))
        let session = IntradayTradingSession(market: .sh, referenceDate: day)

        #expect(session.projected(to: .sh) == session)

        let tokyo = IntradayTradingSession(market: .jp, referenceDate: day)
        #expect(tokyo.projected(to: .jp) == tokyo)
    }

    /// Hong Kong shares Beijing's zone, so its 09:30 open must not move. This
    /// guards the shift calculation itself: a sign error or a missing zone
    /// comparison would show up here as a two-hour drift.
    @Test("Hong Kong keeps its 09:30 open on Beijing time")
    func hongKongProjectedOntoBeijing() throws {
        let hongKong = exchangeCalendar(.hk)
        let day = try #require(hongKong.date(from: DateComponents(year: 2026, month: 8, day: 19)))
        let session = IntradayTradingSession(market: .hk, referenceDate: day)

        let projected = session.projected(to: .sh)
        let beijing = exchangeCalendar(.sh)
        #expect(beijing.dateComponents([.hour, .minute], from: projected.open) == DateComponents(hour: 9, minute: 30))
        // Its lunch break survives the projection unchanged.
        #expect(beijing.dateComponents([.hour, .minute], from: try #require(projected.morningEnd)) == DateComponents(hour: 12, minute: 0))
        #expect(beijing.dateComponents([.hour, .minute], from: try #require(projected.afternoonStart)) == DateComponents(hour: 13, minute: 0))
    }

    /// Shanghai's own lunch boundaries must project to themselves, which is the
    /// case the shared axis actually renders: the A-share line's break has to sit
    /// at 11:30/13:00 on the Beijing axis, not an hour either side of it.
    @Test("Shanghai's lunch boundaries survive projecting onto Beijing")
    func shanghaiLunchBoundariesProjectOntoBeijing() throws {
        let shanghai = exchangeCalendar(.sh)
        let day = try #require(shanghai.date(from: DateComponents(year: 2026, month: 8, day: 19)))
        let session = IntradayTradingSession(market: .sh, referenceDate: day)

        let projected = session.projected(to: .sh)
        #expect(projected.morningEnd == session.morningEnd)
        #expect(projected.afternoonStart == session.afternoonStart)
        #expect(projected.totalMinutes == 240)
    }

    /// The shared clock window every row of an aligned group is plotted against.
    ///
    /// This is the piece that makes the rows line up, and the reason it needs its
    /// own test is that `projected(to:)` alone looks sufficient and is not: it
    /// re-reads a session's boundaries but leaves the row measuring from its own
    /// open, so Seoul's 390-minute axis and Shanghai's 240-minute one put the
    /// same instant 53px apart at a 348px-wide plot. The window is what fixes
    /// both rows to absolute Beijing time.
    @Test("A shared axis window spans every session's Beijing reading")
    func sharedAxisWindowSpansBothSessions() throws {
        let shanghai = exchangeCalendar(.sh)
        let day = try #require(shanghai.date(from: DateComponents(year: 2026, month: 8, day: 19)))
        let seoul = IntradayTradingSession(market: .kr, referenceDate: day)
        let china = IntradayTradingSession(market: .sh, referenceDate: day)

        let bounds = IntradayTradingSession.axisBounds(for: [seoul, china], reference: .sh)

        // Seoul 09:00 KST is 08:00 Beijing; Shanghai closes at 15:00. The window
        // has to start at the earlier open and end at the later close, or one of
        // the two rows is clipped at an edge.
        #expect(bounds.start == 8 * 60)
        #expect(bounds.end == 15 * 60)
        #expect(bounds.end - bounds.start == 420)

        // The same instant must land on the same fraction from either session.
        // 14:12 Beijing is 15:12 Seoul, inside both sessions.
        let bar = try #require(
            shanghai.date(from: DateComponents(year: 2026, month: 8, day: 19, hour: 14, minute: 12))
        )
        let koreanFraction = seoul.projected(to: .sh).axisFraction(for: bar, reference: .sh, bounds: bounds)
        let chineseFraction = china.projected(to: .sh).axisFraction(for: bar, reference: .sh, bounds: bounds)
        #expect(koreanFraction != nil)
        #expect(chineseFraction != nil)
        #expect(abs((koreanFraction ?? -1) - (chineseFraction ?? -2)) < 0.0001)
        // 372 minutes into a 420-minute window.
        #expect(abs((koreanFraction ?? 0) - 372.0 / 420.0) < 0.0001)

        // A bar outside the window is dropped rather than clamped onto the edge,
        // where it would read as a real price at a time the market was shut.
        let beforeOpen = try #require(
            shanghai.date(from: DateComponents(year: 2026, month: 8, day: 19, hour: 7, minute: 30))
        )
        #expect(seoul.projected(to: .sh).axisFraction(for: beforeOpen, reference: .sh, bounds: bounds) == nil)
    }

    /// A single session's own window is its own session, which is the axis every
    /// unaligned row already uses. If this drifted, every existing sparkline
    /// would rescale.
    @Test("A session with no reference market keeps its own window")
    func ownWindowWithoutReference() throws {
        let shanghai = exchangeCalendar(.sh)
        let day = try #require(shanghai.date(from: DateComponents(year: 2026, month: 8, day: 19)))
        let china = IntradayTradingSession(market: .sh, referenceDate: day)
        let bounds = IntradayTradingSession.axisBounds(for: [china], reference: .sh)
        #expect(bounds.start == 9 * 60 + 30)
        #expect(bounds.end == 15 * 60)
    }

    // MARK: - US session/plot scopes

    /// The overnight leg crosses midnight and belongs to the day it runs into, so
    /// it is drawn as one continuous 480-minute window rather than a wing.
    @Test("The overnight scope spans 20:00 to the next 04:00")
    func overnightScopeCrossesMidnight() throws {
        let calendar = exchangeCalendar(.us)
        // 23:00 Wednesday: the night runs into Thursday.
        let lateWednesday = try #require(calendar.date(from: DateComponents(
            year: 2026, month: 7, day: 29, hour: 23)))
        let session = IntradayTradingSession(market: .us, referenceDate: lateWednesday, usScope: .overnight)

        #expect(session.usScope == .overnight)
        #expect(session.totalMinutes == 480)
        #expect(session.axisLowerBound == 0 && session.axisUpperBound == 480)
        #expect(calendar.dateComponents([.day, .hour], from: session.open) == DateComponents(day: 29, hour: 20))
        #expect(calendar.dateComponents([.day, .hour], from: session.close) == DateComponents(day: 30, hour: 4))
        #expect(session.sessionBoundaryDates.isEmpty)
        #expect(session.sessionKind(for: session.open) == .overnight)

        // Midnight reads as four hours in, not as a restart.
        let midnight = try #require(calendar.date(from: DateComponents(
            year: 2026, month: 7, day: 30, hour: 0)))
        #expect(session.minuteOffset(for: midnight) == 240)
        #expect(session.contains(midnight))
        // The 04:00 bar belongs to pre-market, not to the night it ends.
        let four = try #require(calendar.date(from: DateComponents(
            year: 2026, month: 7, day: 30, hour: 4)))
        #expect(!session.contains(four))
        #expect(session.contains(try #require(calendar.date(from: DateComponents(
            year: 2026, month: 7, day: 30, hour: 3, minute: 59)))))
    }

    /// `.all` is the proportional frame from the prior 20:00 through this day's
    /// extended close, with the interior phase boundaries exposed for its axis.
    @Test("The all-sessions scope runs 20:00 through the extended close")
    func allScopeSpansTheWholeTradingDay() throws {
        let calendar = exchangeCalendar(.us)
        let noon = try #require(calendar.date(from: DateComponents(
            year: 2026, month: 7, day: 29, hour: 12)))
        let session = IntradayTradingSession(market: .us, referenceDate: noon, usScope: .all)

        #expect(session.usScope == .all)
        #expect(session.totalMinutes == 24 * 60)
        #expect(session.open == (try #require(calendar.date(from: DateComponents(
            year: 2026, month: 7, day: 28, hour: 20)))))
        #expect(session.close == (try #require(calendar.date(from: DateComponents(
            year: 2026, month: 7, day: 29, hour: 20)))))

        // 04:00, 09:30 and the regular close are the boundary lines.
        #expect(session.sessionBoundaryDates.map {
            calendar.dateComponents([.day, .hour, .minute], from: $0)
        } == [
            DateComponents(day: 29, hour: 4, minute: 0),
            DateComponents(day: 29, hour: 9, minute: 30),
            DateComponents(day: 29, hour: 16, minute: 0),
        ])
        // Proportional time: the night start is the left edge and midnight is four
        // hours in, so the axis is a real clock rather than compressed wings.
        #expect(session.minuteOffset(for: session.open) == 0)
        #expect(session.minuteOffset(for: try #require(calendar.date(from: DateComponents(
            year: 2026, month: 7, day: 29, hour: 0)))) == 240)

        // Each phase keeps its own label so shading can follow it.
        func kind(_ day: Int, _ hour: Int) throws -> IntradaySessionKind {
            session.sessionKind(for: try #require(calendar.date(from: DateComponents(
                year: 2026, month: 7, day: day, hour: hour))))
        }
        #expect(try kind(28, 21) == .overnight)
        #expect(try kind(29, 2) == .overnight)
        #expect(try kind(29, 5) == .pre)
        #expect(try kind(29, 12) == .regular)
        #expect(try kind(29, 18) == .post)
    }

    /// A closed market anchors on the latest *completed* trading day for the
    /// multi-phase scopes, so a weekend or a holiday never becomes "today".
    @Test("A closed session anchors the all and overnight scopes on the last completed day")
    func closedAnchorsOnLatestCompletedTradingDay() throws {
        let calendar = exchangeCalendar(.us)
        // Saturday 2026-07-25 07:00 ET — Friday 07-24 is the last session.
        let saturday = try #require(calendar.date(from: DateComponents(
            year: 2026, month: 7, day: 25, hour: 7)))
        #expect(TradingCalendar.state(of: .us, at: saturday) == .closed)

        let all = IntradayTradingSession(market: .us, referenceDate: saturday, usScope: .all)
        #expect(calendar.dateComponents([.day, .hour], from: all.open) == DateComponents(day: 23, hour: 20))
        #expect(calendar.dateComponents([.day, .hour], from: all.close) == DateComponents(day: 24, hour: 20))

        let night = IntradayTradingSession(market: .us, referenceDate: saturday, usScope: .overnight)
        #expect(calendar.dateComponents([.day, .hour], from: night.open) == DateComponents(day: 23, hour: 20))
        #expect(calendar.dateComponents([.day, .hour], from: night.close) == DateComponents(day: 24, hour: 4))

        // Halloween holiday Thursday 2026-11-26: the multi-phase scopes look back
        // to Wednesday rather than framing the closed day.
        let thanksgiving = try #require(calendar.date(from: DateComponents(
            year: 2026, month: 11, day: 26, hour: 10)))
        #expect(TradingCalendar.state(of: .us, at: thanksgiving) == .closed)
        let holidayAll = IntradayTradingSession(market: .us, referenceDate: thanksgiving, usScope: .all)
        #expect(calendar.dateComponents([.month, .day, .hour], from: holidayAll.open)
            == DateComponents(month: 11, day: 24, hour: 20))
        #expect(calendar.dateComponents([.month, .day, .hour], from: holidayAll.close)
            == DateComponents(month: 11, day: 25, hour: 20))
    }

    /// The explicit frames stay on the day being traded even with no bars at all,
    /// and a regular detail opened during the pre-market or the night still shows
    /// the previous regular session.
    @Test("Explicit scopes anchor on the active day, or the prior session for regular")
    func explicitAnchorsWithoutBars() throws {
        let calendar = exchangeCalendar(.us)
        func at(_ month: Int, _ day: Int, _ hour: Int) throws -> Date {
            try #require(calendar.date(from: DateComponents(
                year: 2026, month: month, day: day, hour: hour)))
        }

        // 03:00 Wednesday is still Tuesday night's leg, running into Wednesday.
        let smallHours = try at(7, 29, 3)
        let night = IntradayTradingSession(market: .us, referenceDate: smallHours, usScope: .overnight)
        #expect(calendar.dateComponents([.day, .hour], from: night.open) == DateComponents(day: 28, hour: 20))
        #expect(calendar.dateComponents([.day, .hour], from: night.close) == DateComponents(day: 29, hour: 4))
        // The all frame belongs to the same trading day.
        let all = IntradayTradingSession(market: .us, referenceDate: smallHours, usScope: .all)
        #expect(calendar.dateComponents([.day, .hour], from: all.close) == DateComponents(day: 29, hour: 20))

        // Regular during that night still shows Tuesday's session.
        let regular = IntradayTradingSession(market: .us, referenceDate: smallHours, usScope: .regular)
        #expect(calendar.dateComponents([.day, .hour], from: regular.open) == DateComponents(day: 28, hour: 9))
        #expect(regular.close.timeIntervalSince(regular.open) == 6.5 * 3600)

        // During the pre-market the regular frame is still the previous session.
        let preTime = try at(7, 29, 6)
        let regularDuringPre = IntradayTradingSession(market: .us, referenceDate: preTime, usScope: .regular)
        #expect(calendar.dateComponents([.day, .hour], from: regularDuringPre.open)
            == DateComponents(day: 28, hour: 9))

        // An empty snapshot keeps that same anchor rather than drifting to now.
        let snapshot = IntradayTrendSnapshot(candles: [], market: .us, now: preTime, usScope: .regular)
        #expect(snapshot.session.open == regularDuringPre.open)
        #expect(snapshot.candles.isEmpty)
        // The all frame with no bars still frames the day that is being traded.
        let emptyAll = IntradayTrendSnapshot(candles: [], market: .us, now: preTime, usScope: .all)
        #expect(calendar.dateComponents([.day, .hour], from: emptyAll.session.close)
            == DateComponents(day: 29, hour: 20))
    }

    /// A Sunday-evening bar belongs to Monday, and a holiday evening opens the
    /// next ordinary session rather than the holiday itself.
    @Test("Historical bars are attributed to the trading day they run into")
    func historicalDayAttribution() throws {
        let calendar = exchangeCalendar(.us)
        func candle(_ day: Int, _ hour: Int, _ minute: Int = 0, _ close: Double) throws -> Candle {
            Candle(time: try #require(calendar.date(from: DateComponents(
                year: 2026, month: 7, day: day, hour: hour, minute: minute))),
                   open: close, high: close, low: close, close: close)
        }
        let candles = [
            try candle(24, 19, 30, 1),   // Friday post — included
            try candle(24, 20, 0, 2),    // Friday 20:00: no night follows, so post's last print
            try candle(26, 20, 0, 3),    // Sunday 20:00 → Monday's night
            try candle(26, 21, 0, 4),    // Sunday night, still Monday's
            try candle(27, 3, 59, 5),    // Monday small hours — Monday's night
            try candle(27, 4, 0, 6),     // 04:00 opens pre-market, not the night
            try candle(27, 9, 30, 7),    // regular open
        ]
        let regular = IntradayTradingSession.filterCandles(
            candles, market: .us, includesExtendedHours: false, usScope: .regular)
        #expect(regular.map(\.close) == [7])

        let extended = IntradayTradingSession.filterCandles(
            candles, market: .us, includesExtendedHours: true, usScope: .extended)
        #expect(extended.map(\.close) == [1, 2, 6, 7])

        let night = IntradayTradingSession.filterCandles(
            candles, market: .us, includesExtendedHours: true, usScope: .overnight)
        // Sunday 20:00 counts; Friday 20:00 does not, because nothing opens a
        // night into Saturday — it stays Friday's last post print instead.
        #expect(night.map(\.close) == [3, 4, 5])

        let all = IntradayTradingSession.filterCandles(
            candles, market: .us, includesExtendedHours: true, usScope: .all)
        #expect(all.map(\.close) == [1, 2, 3, 4, 5, 6, 7])
    }

    /// The chart frame itself and the per-bar filter have to agree: whatever a
    /// frame admits is what a chart draws, boundary stamps included.
    @Test("The frame and the per-bar filter agree about boundary bars", arguments: USIntradayScope.allCases)
    func frameAndFilterAgree(scope: USIntradayScope) throws {
        let calendar = exchangeCalendar(.us)
        // A normal Thursday noon, so every scope resolves to that same day.
        let noon = try #require(calendar.date(from: DateComponents(
            year: 2026, month: 7, day: 30, hour: 12)))
        let session = IntradayTradingSession(market: .us, referenceDate: noon, usScope: scope)

        // Walk the frame's own day plus the night before it, minute by minute at
        // the interesting hours and at every phase boundary.
        var probes: [Date] = []
        let wednesday = try #require(calendar.date(from: DateComponents(
            year: 2026, month: 7, day: 29, hour: 0)))
        var offset = 0.0
        while offset < 48 * 3600 {
            probes.append(wednesday.addingTimeInterval(offset))
            // A minute either side of each quarter hour keeps the scan cheap while
            // still landing on 04:00, 09:30, 16:00 and 20:00.
            offset += 15 * 60
        }
        probes.append(session.open)
        probes.append(session.close)
        probes.append(session.open.addingTimeInterval(-60))
        probes.append(session.close.addingTimeInterval(-60))
        probes.append(session.close.addingTimeInterval(60))

        for probe in probes {
            let filtered = IntradayTradingSession.filterCandles(
                [Candle(time: probe, open: 1, high: 1, low: 1, close: 1)],
                market: .us, includesExtendedHours: true, usScope: scope
            ).count == 1
            // The filter spans every trading day; the frame owns one. They only
            // have to agree on a bar the frame could claim at all.
            if session.contains(probe) { #expect(filtered, "\(scope) drops a bar it frames: \(probe)") }
        }
    }

    /// A half day keeps the early regular close and the 17:00 after-hours end,
    /// and its night still stops at 04:00.
    @Test("Half days keep their early close in every scope")
    func halfDayScopes() throws {
        let calendar = exchangeCalendar(.us)
        // 2026-11-27 (day after Thanksgiving) closes the regular session at 13:00
        // and after-hours at 17:00.
        let noon = try #require(calendar.date(from: DateComponents(
            year: 2026, month: 11, day: 27, hour: 12)))
        func at(_ hour: Int) throws -> Date {
            try #require(calendar.date(from: DateComponents(
                year: 2026, month: 11, day: 27, hour: hour)))
        }

        let regular = IntradayTradingSession(market: .us, referenceDate: noon, usScope: .regular)
        #expect(regular.totalMinutes == 210)
        #expect(calendar.component(.hour, from: regular.close) == 13)

        let post = IntradayTradingSession(market: .us, referenceDate: noon, usScope: .postMarket)
        #expect(post.open == (try at(13)))
        #expect(post.close == (try at(17)))
        #expect(post.totalMinutes == 240)

        // 17:00 is this half day's own last instant: no next session opens a
        // night at 17:00, so the closing print survives.
        #expect(post.contains(try at(17)))
        #expect(!post.contains(try at(17).addingTimeInterval(60)))

        let all = IntradayTradingSession(market: .us, referenceDate: noon, usScope: .all)
        #expect(calendar.dateComponents([.day, .hour], from: all.open) == DateComponents(day: 26, hour: 20))
        #expect(calendar.dateComponents([.day, .hour], from: all.close) == DateComponents(day: 27, hour: 17))
        #expect(all.totalMinutes == 21 * 60)
    }

    /// Attribution must not shift on the DST boundaries: the night is 480 real
    /// minutes in March and November too, because every bound comes from calendar
    /// math rather than a fixed second count.
    @Test("Scope bounds survive the DST transitions")
    func scopeBoundsAcrossDST() throws {
        let calendar = exchangeCalendar(.us)
        // 2026-11-01 is the fall-back Sunday; the following Monday night begins
        // after the change.
        let monday = try #require(calendar.date(from: DateComponents(
            year: 2026, month: 11, day: 2, hour: 22)))
        let night = IntradayTradingSession(market: .us, referenceDate: monday, usScope: .overnight)
        #expect(calendar.dateComponents([.day, .hour], from: night.open) == DateComponents(day: 2, hour: 20))
        #expect(calendar.dateComponents([.day, .hour], from: night.close) == DateComponents(day: 3, hour: 4))
        #expect(night.totalMinutes == 480)

        // Spring forward: 2026-03-08, so Monday 03-09 21:00 is the first night
        // after the change.
        let springNight = try #require(calendar.date(from: DateComponents(
            year: 2026, month: 3, day: 9, hour: 21)))
        let spring = IntradayTradingSession(market: .us, referenceDate: springNight, usScope: .overnight)
        #expect(spring.totalMinutes == 480)
        #expect(calendar.dateComponents([.day, .hour], from: spring.close) == DateComponents(day: 10, hour: 4))
    }

    private func exchangeCalendar(_ market: Market) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = market.timeZone
        return calendar
    }

    private func candle(at time: Date, close: Double) -> Candle {
        Candle(time: time, open: close, high: close, low: close, close: close)
    }
}
