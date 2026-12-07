import Foundation

/// Session bucket for a point on the intraday axis.
public enum IntradaySessionKind: Sendable, Hashable {
    case pre, regular, post
    /// 20:00 → 04:00 ET, the leg that belongs to the *next* trading day.
    case overnight
}

/// One of the US intraday windows a chart can be scoped to.
///
/// `regular` and `extended` reproduce the legacy presentations (the regular
/// session alone, and the 04:00–20:00 wings). `preMarket`, `postMarket`,
/// `overnight` and `all` render one explicit window on its own full-width
/// clock, with strict session filtering, so an overnight or all-sessions chart
/// can cross midnight without compressing the night into a wing.
public enum USIntradayScope: String, CaseIterable, Sendable, Hashable {
    case regular, extended, overnight, all, preMarket, postMarket

    /// The scope a live session state opens as. Only the four tradable US
    /// states name a single-session scope; a closed market has none.
    public init?(state: SessionState) {
        switch state {
        case .preMarket: self = .preMarket
        case .regular: self = .regular
        case .postMarket: self = .postMarket
        case .overnight: self = .overnight
        case .closed, .lunchBreak: return nil
        }
    }
}

// MARK: - US scope resolution

/// One US chart scope resolved to the trading day that owns it.
///
/// Which night a bar belongs to follows `TradingCalendar`'s provider-compatible
/// 20:00–04:00 definition — Sunday evening opens Monday, a holiday evening opens
/// the next ordinary session — not a Nasdaq venue calendar, so the chart and the
/// quote header cannot disagree about the session on screen.
struct USSessionWindow: Sendable, Hashable {
    let scope: USIntradayScope
    /// The trading day this window belongs to. A night leg belongs to the day it
    /// runs into, so Sunday 20:00 is Monday's.
    let tradingDay: CalendarDay
    /// 20:00 ET on the calendar day before `tradingDay`.
    let nightStart: Date
    /// 04:00, 09:30 and the two closes of `tradingDay` itself.
    let preOpen: Date
    let regularOpen: Date
    let regularClose: Date
    let extendedClose: Date
    let endsAtNextNightOpen: Bool

    /// Left edge of the full-width axis: the night start for scopes that include
    /// the night, otherwise the phase that opens the window.
    var start: Date {
        switch scope {
        case .overnight, .all: nightStart
        case .preMarket: preOpen
        case .postMarket: regularClose
        case .extended: preOpen
        case .regular: regularOpen
        }
    }

    /// Right edge of the full-width axis: the next phase's first instant, or the
    /// day's last close for scopes that end the day.
    var end: Date {
        switch scope {
        case .overnight: preOpen
        case .preMarket: regularOpen
        case .regular: regularClose
        case .postMarket, .extended, .all: extendedClose
        }
    }

    /// Whether a bar stamped exactly on the right edge belongs here.
    ///
    /// The 04:00 and 09:30 stamps open the phase that follows, so a night and a
    /// pre-market window both stop just before them. A close belongs to the
    /// session it closes, but 20:00 only does so when no next session opens its
    /// night there: otherwise 20:00 is the next trading day's night start, not
    /// this day's post endpoint.
    var endIncludesInstant: Bool {
        switch scope {
        case .overnight, .preMarket: false
        case .regular: true
        case .postMarket, .extended, .all: !endsAtNextNightOpen
        }
    }

    func contains(_ date: Date) -> Bool {
        guard date >= start else { return false }
        return endIncludesInstant ? date <= end : date < end
    }

    /// Phase label for shading. A single-session window is entirely that phase,
    /// and `all` is the only multi-phase frame.
    func kind(for date: Date) -> IntradaySessionKind {
        switch scope {
        case .overnight: return .overnight
        case .preMarket: return .pre
        case .postMarket: return .post
        case .regular: return .regular
        case .extended:
            if date < regularOpen { return .pre }
            if date > regularClose { return .post }
            return .regular
        case .all:
            if date < preOpen { return .overnight }
            if date < regularOpen { return .pre }
            if date < regularClose { return .regular }
            return .post
        }
    }

    init(scope: USIntradayScope, at referenceDate: Date, calendar: Calendar) {
        self.scope = scope
        let day = CalendarDay(referenceDate, in: calendar.timeZone)
        let minute = Self.minuteOfDay(referenceDate, calendar)
        let state = TradingCalendar.state(of: .us, at: referenceDate)
        let earlyForDay = ExchangeCalendar.earlyCloseMinutes(.us, on: day)

        // The active trading day: the day the current state belongs to. An
        // evening leg belongs to the day it runs into, and a closed market to the
        // last day that finished its extended session — which is what keeps a
        // holiday morning from showing the holiday itself as a trading day.
        let activeDay: CalendarDay
        switch state {
        case .preMarket, .regular, .postMarket:
            activeDay = day
        case .overnight:
            activeDay = minute >= 20 * 60 ? ExchangeCalendar.nextDay(day) : day
        case .closed, .lunchBreak:
            let extendedClose = earlyForDay?.extended ?? 20 * 60
            activeDay = ExchangeCalendar.isTradingDay(.us, on: day) && minute >= extendedClose
                ? day : Self.previousTradingDay(before: day)
        }

        // Every explicit scope anchors on the active trading day, so its frame
        // stays on the day being traded even with no bars yet. The two legacy
        // presentations are the exception: until their own session has opened on
        // that day, they keep showing the previous session — which is what keeps
        // a regular detail chart on yesterday's close through pre-market and the
        // night.
        let owner: CalendarDay
        switch scope {
        case .preMarket, .postMarket, .overnight, .all:
            owner = activeDay
        case .regular, .extended:
            let opensAt = scope == .regular ? 9 * 60 + 30 : 4 * 60
            let opened: Bool
            if activeDay != day {
                opened = activeDay < day
            } else {
                opened = ExchangeCalendar.isTradingDay(.us, on: day) && minute >= opensAt
            }
            owner = opened ? activeDay : Self.previousTradingDay(before: activeDay)
        }

        let early = ExchangeCalendar.earlyCloseMinutes(.us, on: owner)
        self.tradingDay = owner
        self.endsAtNextNightOpen = (early?.extended ?? 20 * 60) == 20 * 60
            && ExchangeCalendar.isTradingDay(.us, on: ExchangeCalendar.nextDay(owner))
        self.nightStart = Self.instant(ExchangeCalendar.previousDay(owner), minute: 20 * 60,
                                       calendar: calendar)
        self.preOpen = Self.instant(owner, minute: 4 * 60, calendar: calendar)
        self.regularOpen = Self.instant(owner, minute: 9 * 60 + 30, calendar: calendar)
        self.regularClose = Self.instant(owner, minute: early?.regular ?? 16 * 60, calendar: calendar)
        self.extendedClose = Self.instant(owner, minute: early?.extended ?? 20 * 60, calendar: calendar)
    }

    // MARK: Clock helpers

    static func minuteOfDay(_ date: Date, _ calendar: Calendar) -> Int {
        let components = calendar.dateComponents([.hour, .minute], from: date)
        return (components.hour ?? 0) * 60 + (components.minute ?? 0)
    }

    /// The most recent trading day strictly before `day`. The bound only has to
    /// clear a holiday run plus a weekend; a market with no verified table trades
    /// weekdays, so ten probes always find one.
    static func previousTradingDay(before day: CalendarDay) -> CalendarDay {
        var candidate = ExchangeCalendar.previousDay(day)
        for _ in 0..<10 where !ExchangeCalendar.isTradingDay(.us, on: candidate) {
            candidate = ExchangeCalendar.previousDay(candidate)
        }
        return candidate
    }

    /// An instant on `day` by calendar math, so a DST change moves it with the
    /// zone instead of by a fixed number of seconds.
    static func instant(_ day: CalendarDay, minute: Int, calendar: Calendar) -> Date {
        let base = calendar.date(from: DateComponents(year: day.year, month: day.month, day: day.day))
            ?? Date(timeIntervalSince1970: 0)
        return calendar.date(bySettingHour: minute / 60, minute: minute % 60, second: 0, of: base)
            ?? base
    }

    /// Whether a historical bar belongs to `scope`, attributed to the trading day
    /// it runs into — so Sunday evening is Monday's, never Sunday's — using each
    /// date's own holiday and half-day bounds.
    ///
    /// This is the per-bar form of the same rules `init` resolves a frame with,
    /// kept side by side with it so a historical series and a live frame cannot
    /// drift apart.
    static func admits(_ date: Date, scope: USIntradayScope, calendar: Calendar) -> Bool {
        let day = CalendarDay(date, in: calendar.timeZone)
        let minute = minuteOfDay(date, calendar)
        let early = ExchangeCalendar.earlyCloseMinutes(.us, on: day)
        let regularClose = early?.regular ?? 16 * 60
        let extendedClose = early?.extended ?? 20 * 60

        // 20:00 opens the *next* trading day's night when one trades. When none
        // does — a Friday, or an eve before a holiday — it is instead this day's
        // last post print. The two readings never both apply, so no bar is
        // counted twice or dropped.
        let nextTrades = ExchangeCalendar.isTradingDay(
            .us, on: ExchangeCalendar.nextDay(day))
        let isEvening = minute >= 20 * 60
        let isNightStart = isEvening && nextTrades
        let tradingDay = isNightStart ? ExchangeCalendar.nextDay(day) : day
        guard ExchangeCalendar.isTradingDay(.us, on: tradingDay) else { return false }

        let inNight = isNightStart || minute < 4 * 60
        let inPre = !isNightStart && (4 * 60..<(9 * 60 + 30)).contains(minute)
        let inRegular = !isNightStart && (9 * 60 + 30...regularClose).contains(minute)
        // A close stamp belongs to the session that closes there only when no
        // night opens right after it.
        let inPost = !isNightStart && minute >= regularClose
            && (minute < extendedClose || ((!nextTrades || extendedClose < 20 * 60) && minute == extendedClose))

        switch scope {
        case .overnight: return inNight
        case .preMarket: return inPre
        case .regular: return inRegular
        case .postMarket: return inPost
        case .extended: return inPre || inRegular || inPost
        case .all: return inNight || inPre || inRegular || inPost
        }
    }
}

/// One exchange trading day expressed in trading minutes. Lunch breaks collapse to a
/// single x-axis boundary so every surface can position intraday points identically.
///
/// When built with `includesExtendedHours` (US only), the pre-market (4:00–9:30 ET) and
/// post-market (16:00–20:00 ET) sessions attach as compressed "wings" on either side of
/// the regular session: each wing maps onto 15% of the plot width, leaving 70% for the
/// regular session — the layout mainstream brokerage apps use. The regular session keeps
/// its 0...totalMinutes coordinates, so wings extend the axis outward instead of shifting it.
public struct IntradayTradingSession: Sendable, Hashable {
    /// The exchange this session belongs to. Needed by `projected(to:)` to know
    /// which time zone the boundaries were originally read in; without it a
    /// projected session cannot tell 09:00-KST from 09:00-CST.
    public let market: Market
    public let open: Date
    public let morningEnd: Date?
    public let afternoonStart: Date?
    public let close: Date
    /// Extended-hours wing bounds; nil when the session covers regular hours only.
    public let preOpen: Date?
    public let postClose: Date?

    /// The explicit US chart scope, or nil for the legacy regular/wing frames.
    /// Nil on every non-US market.
    public let usScope: USIntradayScope?

    /// Interior phase boundaries of an explicit `.all` frame in axis order:
    /// 04:00, 09:30 and the regular close. Empty for every other scope, whose
    /// window is a single phase with no line to draw inside it.
    public var sessionBoundaryDates: [Date]

    /// The resolved window behind an explicit scope; nil for legacy frames and
    /// for every non-US market.
    let usWindow: USSessionWindow?

    public init(
        market: Market,
        referenceDate: Date,
        includesExtendedHours: Bool = false,
        usScope: USIntradayScope? = nil
    ) {
        self.market = market
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = market.timeZone

        // An explicit US scope names one window and resolves it from the trading
        // day that owns `referenceDate` — not from its calendar date — so a
        // regular view opened during pre-market or the night still shows the
        // previous regular session, and a night that has just opened still shows
        // the day it runs into.
        if market == .us, let usScope {
            let window = USSessionWindow(scope: usScope, at: referenceDate, calendar: calendar)
            self.usScope = usScope
            self.sessionBoundaryDates = usScope == .all
                ? [window.preOpen, window.regularOpen, window.regularClose]
                : []
            self.usWindow = window
            morningEnd = nil
            afternoonStart = nil
            switch usScope {
            case .extended:
                // The legacy presentation: the regular axis with compressed
                // pre/post wings, just anchored on the resolved trading day.
                open = window.regularOpen
                close = window.regularClose
                preOpen = window.preOpen
                postClose = window.extendedClose
            case .regular:
                open = window.regularOpen
                close = window.regularClose
                preOpen = nil
                postClose = nil
            case .preMarket, .postMarket, .overnight, .all:
                // One continuous window drawn at its real width: these cross
                // phases or midnight, so a wing layout would misstate them.
                open = window.start
                close = window.end
                preOpen = nil
                postClose = nil
            }
            return
        }
        self.usScope = nil
        self.sessionBoundaryDates = []
        self.usWindow = nil

        let day = calendar.startOfDay(for: referenceDate)
        let exchangeDay = CalendarDay(referenceDate, in: market.timeZone)
        let earlyClose = ExchangeCalendar.earlyCloseMinutes(market, on: exchangeDay)
        func at(_ hour: Int, _ minute: Int) -> Date {
            calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day) ?? day
        }

        switch market {
        case .sh, .sz:
            open = at(9, 30)
            morningEnd = at(11, 30)
            afternoonStart = at(13, 0)
            close = at(15, 0)
        case .hk:
            open = at(9, 30)
            morningEnd = earlyClose == nil ? at(12, 0) : nil
            afternoonStart = earlyClose == nil ? at(13, 0) : nil
            close = earlyClose.map { at($0.regular / 60, $0.regular % 60) } ?? at(16, 0)
        case .jp:
            open = at(9, 0)
            morningEnd = at(11, 30)
            afternoonStart = at(12, 30)
            close = at(15, 30)
        case .kr, .kq:
            open = at(9, 0)
            morningEnd = nil
            afternoonStart = nil
            close = at(15, 30)
        case .us:
            open = at(9, 30)
            morningEnd = nil
            afternoonStart = nil
            close = earlyClose.map { at($0.regular / 60, $0.regular % 60) } ?? at(16, 0)
        case .crypto:
            open = at(0, 0)
            morningEnd = nil
            afternoonStart = nil
            close = at(23, 59)
        case .metal:
            // One metal session runs 18:00 ET through 17:00 ET the next day, and
            // the axis follows it rather than the calendar day: London spot is
            // only quoted from the session open, so a midnight axis would strand
            // its line in the right quarter of an otherwise empty plot. Framing
            // the session also trims the older bars Yahoo returns for `GC=F`
            // (its window starts at midnight) down to the session on screen.
            let openDay = calendar.component(.hour, from: referenceDate) >= 18
                ? day
                : calendar.date(byAdding: .day, value: -1, to: day) ?? day
            let nextDay = calendar.date(byAdding: .day, value: 1, to: openDay) ?? openDay
            func at(_ hour: Int, _ minute: Int, of base: Date) -> Date {
                calendar.date(bySettingHour: hour, minute: minute, second: 0, of: base) ?? base
            }
            open = at(18, 0, of: openDay)
            morningEnd = nil
            afternoonStart = nil
            close = at(17, 0, of: nextDay)
        case .metalCN:
            // One Shanghai trading day opens with the night session at 20:00 and
            // settles at 15:30 the next afternoon — the union of the two
            // exchanges' hours. The 02:30–09:00 gap collapses onto the axis
            // exactly the way an A-share lunch break does.
            let openDay = calendar.component(.hour, from: referenceDate) >= 20
                ? day
                : calendar.date(byAdding: .day, value: -1, to: day) ?? day
            let nextDay = calendar.date(byAdding: .day, value: 1, to: openDay) ?? openDay
            func at(_ hour: Int, _ minute: Int, of base: Date) -> Date {
                calendar.date(bySettingHour: hour, minute: minute, second: 0, of: base) ?? base
            }
            open = at(20, 0, of: openDay)
            morningEnd = at(2, 30, of: nextDay)
            afternoonStart = at(9, 0, of: nextDay)
            close = at(15, 30, of: nextDay)
        }
        if includesExtendedHours, market == .us {
            preOpen = at(4, 0)
            postClose = earlyClose.map { at($0.extended / 60, $0.extended % 60) } ?? at(20, 0)
        } else {
            preOpen = nil
            postClose = nil
        }
    }

    public var morningMinutes: Double {
        (morningEnd ?? close).timeIntervalSince(open) / 60
    }

    /// Constructs a session from already-resolved boundaries. Used by
    /// `projected(to:)`, which has to hand back exact wall-clock dates rather than
    /// re-derive them from a market's fixed hours. Not public: every other caller
    /// should name a market and a date, which is the only way the boundaries can
    /// be known to be right.
    init(
        market: Market,
        open: Date,
        morningEnd: Date?,
        afternoonStart: Date?,
        close: Date
    ) {
        self.market = market
        self.open = open
        self.morningEnd = morningEnd
        self.afternoonStart = afternoonStart
        self.close = close
        self.preOpen = nil
        self.postClose = nil
        self.usScope = nil
        self.sessionBoundaryDates = []
        self.usWindow = nil
    }

    /// The same trading session with its boundaries re-read in `reference`'s time
    /// zone, so a bar is positioned by its absolute clock time rather than by how
    /// far into its own exchange's session it falls.
    ///
    /// Seoul 09:00 open reads as 08:00 in Beijing and Seoul's 15:30 close as
    /// 14:30, which is what lets a Korean line and a Chinese line share one
    /// Beijing-time axis: both are drawn against `minuteOffset(for:)`, and a bar
    /// stamped 14:12 Beijing / 15:12 Seoul lands on the same fraction of the plot
    /// width in each.
    ///
    /// The absolute instants are unchanged — only the wall-clock reading moves.
    /// A session with no lunch break (`morningEnd == nil`) projects to one with
    /// no lunch break, so Seoul's unbroken 390-minute axis stays unbroken.
    /// US extended-hours wings are deliberately not projected: they are a
    /// US-only presentation and a reference market with different wings would
    /// misstate them.
    ///
    /// This only re-reads the boundaries. Positioning a row against a *shared*
    /// axis is `axisBounds(for:)`, which is what the aligned list rows use:
    /// re-reading the frame alone leaves each row still measuring from its own
    /// open, so two sessions of different lengths would place the same instant
    /// at two different fractions of the plot.
    public func projected(to reference: Market) -> IntradayTradingSession {
        // Same zone: the boundaries already read correctly, so return them as they
        // are rather than round-tripping through a calendar that could shift them.
        guard reference != market else { return self }

        // The offset is read at the session's own open, not at "now": on a
        // daylight-saving transition day the two zones' offsets differ by an hour
        // from their usual difference, and only the transition-aware overload
        // knows that. Seoul and Beijing have no DST, but this also has to hold for
        // a US reference.
        let shift = reference.timeZone.secondsFromGMT(for: open)
            - market.timeZone.secondsFromGMT(for: open)

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = reference.timeZone
        // Every boundary is re-placed on the reference zone's own calendar day, so
        // a session that opens near midnight keeps the day its bars are stamped
        // with instead of sliding to the neighbouring one.
        let referenceDay = calendar.startOfDay(for: open)

        func project(_ boundary: Date) -> Date {
            let components = calendar.dateComponents([.hour, .minute, .second], from: boundary)
            return calendar.date(
                bySettingHour: components.hour ?? 0,
                minute: components.minute ?? 0,
                second: components.second ?? 0,
                of: referenceDay
            ) ?? boundary.addingTimeInterval(TimeInterval(shift))
        }

        return IntradayTradingSession(
            market: reference,
            open: project(open),
            morningEnd: morningEnd.map(project),
            afternoonStart: afternoonStart.map(project),
            close: project(close)
        )
    }

    /// The clock window every row of an aligned group is drawn against, as
    /// (start, end) in minutes past midnight of `reference`'s own calendar day.
    ///
    /// This is the piece that actually aligns the rows. `projected(to:)` alone
    /// re-reads a session's boundaries but leaves `minuteOffset` measuring from
    /// that session's own open, so Seoul's 390-minute axis and Shanghai's
    /// 240-minute one would still put the same instant at two different
    /// fractions of the plot. Measuring against one window fixes both rows to
    /// absolute Beijing time instead.
    ///
    /// The window is the union of every session in the group, widened to the
    /// reference market's own session when that is wider: a Korean row and a
    /// Chinese row in one group have to share the left edge and the right edge,
    /// or the axis strip above them has nothing to label.
    public static func axisBounds(
        for sessions: [IntradayTradingSession],
        reference: Market
    ) -> (start: Double, end: Double) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = reference.timeZone

        func minuteOfDay(_ date: Date) -> Double {
            let components = calendar.dateComponents([.hour, .minute, .second], from: date)
            return Double(components.hour ?? 0) * 60
                + Double(components.minute ?? 0)
                + Double(components.second ?? 0) / 60
        }

        // The reference market's own session is the floor: the axis strip is
        // labelled in its clock, so it has to be fully inside the window.
        let referenceFrame = IntradayTradingSession(
            market: reference, referenceDate: sessions.first?.open ?? .now
        )
        var start = min(minuteOfDay(referenceFrame.open), minuteOfDay(referenceFrame.preOpen ?? referenceFrame.open))
        var end = max(minuteOfDay(referenceFrame.close), minuteOfDay(referenceFrame.postClose ?? referenceFrame.close))

        for session in sessions {
            let projected = session.projected(to: reference)
            start = min(start, minuteOfDay(projected.preOpen ?? projected.open))
            end = max(end, minuteOfDay(projected.postClose ?? projected.close))
        }
        // A window with no width would divide by zero in every x position.
        guard end > start else { return (start, start + 1) }
        return (start, end)
    }

    /// Axis fraction (0…1) of an instant against a shared clock window.
    /// Returns nil when the instant falls outside the window, so a caller can
    /// drop the bar rather than clamp it onto the plot edge where it would read
    /// as a real price at a time the market was shut.
    public func axisFraction(
        for date: Date,
        reference: Market,
        bounds: (start: Double, end: Double)
    ) -> Double? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = reference.timeZone
        let components = calendar.dateComponents([.hour, .minute, .second], from: date)
        let minute = Double(components.hour ?? 0) * 60
            + Double(components.minute ?? 0)
            + Double(components.second ?? 0) / 60
        guard minute >= bounds.start, minute <= bounds.end else { return nil }
        return (minute - bounds.start) / (bounds.end - bounds.start)
    }

    public var totalMinutes: Double {
        guard let afternoonStart else { return morningMinutes }
        return morningMinutes + close.timeIntervalSince(afternoonStart) / 60
    }

    // MARK: - Extended-hours wings

    public var includesExtendedHours: Bool { preOpen != nil || postClose != nil }

    /// Axis width of each wing: 15% of the plot against the regular session's 70%.
    private var wingAxisMinutes: Double { totalMinutes * 3 / 14 }

    public var preAxisMinutes: Double { preOpen == nil ? 0 : wingAxisMinutes }
    public var postAxisMinutes: Double { postClose == nil ? 0 : wingAxisMinutes }

    /// Chart x-domain, wings included. Equals 0...totalMinutes for regular-only sessions.
    public var axisLowerBound: Double { -preAxisMinutes }
    public var axisUpperBound: Double { totalMinutes + postAxisMinutes }

    public func sessionKind(for date: Date) -> IntradaySessionKind {
        if let usWindow { return usWindow.kind(for: date) }
        if preOpen != nil, date < open { return .pre }
        if postClose != nil, date > close { return .post }
        return .regular
    }

    /// Keeps US intraday bars inside the user-selected chart session across every
    /// trading day in a historical series.
    ///
    /// Without an explicit scope this keeps the legacy promise: regular alone, or
    /// pre-market + regular + post-market (04:00–20:00 ET) — never overnight
    /// trading. An explicit scope switches to that scope's own strict bounds, so
    /// the night ends before the 04:00 bar, 20:00 is the next trading day's night
    /// start rather than this day's post endpoint, a Sunday-evening bar counts as
    /// Monday's, and each date keeps its own holiday and half-day bounds.
    public static func filterCandles(
        _ candles: [Candle],
        market: Market,
        includesExtendedHours: Bool,
        usScope: USIntradayScope? = nil
    ) -> [Candle] {
        guard market == .us else { return candles }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = market.timeZone

        // An explicit scope always resolves per bar, so it can attribute an
        // evening bar to the day it runs into. Only a nil scope falls back to the
        // legacy minute windows below, which are what keeps them unchanged.
        if let usScope {
            return candles.filter {
                USSessionWindow.admits($0.time, scope: usScope, calendar: calendar)
            }
        }
        let lowerMinute = includesExtendedHours ? 4 * 60 : 9 * 60 + 30
        return candles.filter { candle in
            let day = CalendarDay(candle.time, in: market.timeZone)
            guard ExchangeCalendar.isTradingDay(market, on: day) else { return false }
            let earlyClose = ExchangeCalendar.earlyCloseMinutes(market, on: day)
            let upperMinute = includesExtendedHours
                ? (earlyClose?.extended ?? 20 * 60) : (earlyClose?.regular ?? 16 * 60)
            let components = calendar.dateComponents([.hour, .minute], from: candle.time)
            let minute = (components.hour ?? 0) * 60 + (components.minute ?? 0)
            return minute >= lowerMinute && minute <= upperMinute
        }
    }

    /// Classifies a US intraday bar for subtle pre/post chart shading.
    public static func usSessionKind(for date: Date, scope: USIntradayScope? = nil) -> IntradaySessionKind {
        if scope == .all {
            switch TradingCalendar.state(of: .us, at: date) {
            case .overnight: return .overnight
            case .preMarket: return .pre
            case .regular: return .regular
            case .postMarket, .closed: return .post
            case .lunchBreak: break
            }
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = Market.us.timeZone
        let components = calendar.dateComponents([.hour, .minute], from: date)
        let minute = (components.hour ?? 0) * 60 + (components.minute ?? 0)
        if minute < 9 * 60 + 30 { return .pre }
        let close = ExchangeCalendar.earlyCloseMinutes(.us,
            on: CalendarDay(date, in: Market.us.timeZone))?.regular ?? 16 * 60
        if minute > close { return .post }
        return .regular
    }

    /// Includes a one-minute tolerance for providers that timestamp the opening/closing bucket edge.
    ///
    /// A scope that owns a single phase or the whole day knows exactly which side
    /// of a boundary a bar belongs to, so it gets no tolerance: a 04:00 bar opens
    /// pre-market rather than closing the night. The legacy regular and
    /// extended-wing frames keep the tolerance they have always had.
    public func contains(_ date: Date) -> Bool {
        if let usWindow { return usWindow.contains(date) }
        let start = preOpen ?? open
        let end = postClose ?? close
        return date >= start.addingTimeInterval(-60) && date <= end.addingTimeInterval(60)
    }

    /// Wall-clock date → axis-minute offset; lunch collapses onto the morning close and
    /// extended-hours wings compress linearly onto their fixed axis widths.
    public func minuteOffset(for date: Date) -> Double {
        if date <= open { return preWingOffset(for: date) }
        if date > close { return postWingOffset(for: date) }
        if let morningEnd, let afternoonStart {
            if date <= morningEnd { return date.timeIntervalSince(open) / 60 }
            if date < afternoonStart { return morningMinutes }
            return min(morningMinutes + date.timeIntervalSince(afternoonStart) / 60, totalMinutes)
        }
        return min(date.timeIntervalSince(open) / 60, totalMinutes)
    }

    /// Axis-minute offset → wall-clock date, using the afternoon side of the lunch boundary.
    public func date(forMinute minute: Double) -> Date {
        if minute < 0, let preOpen, preAxisMinutes > 0 {
            let fraction = min(max(1 + minute / preAxisMinutes, 0), 1)
            return preOpen.addingTimeInterval(fraction * open.timeIntervalSince(preOpen))
        }
        if minute > totalMinutes, let postClose, postAxisMinutes > 0 {
            let fraction = min(max((minute - totalMinutes) / postAxisMinutes, 0), 1)
            return close.addingTimeInterval(fraction * postClose.timeIntervalSince(close))
        }
        if let afternoonStart, minute >= morningMinutes {
            return afternoonStart.addingTimeInterval((minute - morningMinutes) * 60)
        }
        return open.addingTimeInterval(minute * 60)
    }

    private func preWingOffset(for date: Date) -> Double {
        guard let preOpen else { return 0 }
        let span = open.timeIntervalSince(preOpen)
        guard span > 0 else { return 0 }
        let fraction = min(max(date.timeIntervalSince(preOpen) / span, 0), 1)
        return (fraction - 1) * preAxisMinutes
    }

    private func postWingOffset(for date: Date) -> Double {
        guard let postClose else { return totalMinutes }
        let span = postClose.timeIntervalSince(close)
        guard span > 0 else { return totalMinutes }
        let fraction = min(max(date.timeIntervalSince(close) / span, 0), 1)
        return totalMinutes + fraction * postAxisMinutes
    }
}

/// Canonical current-session series shared by the list, detail chart, and share cards.
public struct IntradayTrendSnapshot: Sendable, Hashable {
    public let session: IntradayTradingSession
    public let candles: [Candle]

    /// `usScope` switches a US chart to an explicit window. Without it the
    /// legacy anchor rules below apply unchanged.
    public init(
        candles: [Candle],
        market: Market,
        includesExtendedHours: Bool = false,
        now: Date = .now,
        usScope: USIntradayScope? = nil
    ) {
        // Providers return ascending series; only pay for a sort when one actually arrives unordered.
        var sorted = candles
        if !sorted.isSortedByTime { sorted.sort { $0.time < $1.time } }
        let scope = market == .us ? usScope : nil
        let extended = (includesExtendedHours || scope == .extended) && market == .us
        // An explicit scope is anchored on the trading day its own clock names,
        // never on the bars: a day with no bars yet still frames itself, and the
        // previous day's night cannot leak into it. `now` supplies the anchor so
        // callers and tests can pin it.
        let session = Self.anchorSession(
            for: sorted,
            market: market,
            includesExtendedHours: extended,
            now: now,
            usScope: scope
        )
        self.session = session
        self.candles = sorted.filter { session.contains($0.time) }
    }

    /// Fetches may carry pre/post (or overnight) bars, so anchor the displayed day on the newest
    /// candle that falls inside its own day's session frame — otherwise a morning with only
    /// pre-market bars would frame "today" and leave the regular chart empty.
    ///
    /// Session frames construct `Calendar`s, which are far too expensive to build per candle
    /// (this runs on every chart body evaluation). Instead hop day by day: probe a frame, use
    /// cheap date comparisons to find the newest candle at or before its upper bound, and only
    /// when that candle sits below the frame's lower bound (an overnight stray or a data gap)
    /// re-frame from the previous calendar day. A few hops cover weekends and gaps.
    private static func anchorSession(
        for sorted: [Candle],
        market: Market,
        includesExtendedHours: Bool,
        now: Date,
        usScope: USIntradayScope? = nil
    ) -> IntradayTradingSession {
        func frame(_ date: Date) -> IntradayTradingSession {
            IntradayTradingSession(market: market, referenceDate: date,
                                   includesExtendedHours: includesExtendedHours,
                                   usScope: usScope)
        }
        // An explicit scope resolves its own trading day from `now`, so it never
        // needs a candle to find one.
        if usScope != nil { return frame(now) }
        guard var probe = sorted.last?.time else { return frame(now) }
        for _ in 0..<6 {
            let candidate = frame(probe)
            let lower = (candidate.preOpen ?? candidate.open).addingTimeInterval(-60)
            let upper = (candidate.postClose ?? candidate.close).addingTimeInterval(60)
            guard let newest = sorted.last(where: { $0.time <= upper })?.time else { break }
            if newest >= lower { return candidate }
            // Hop far enough to land in the previous calendar day, then re-frame from there.
            probe = lower.addingTimeInterval(-12 * 3600)
        }
        return frame(probe)
    }

    public static func recommendedCandleCount(for market: Market) -> Int {
        switch market {
        case .crypto: 24 * 60
        // A metal session is 23 hours long; ask for a little more so the closing
        // minute still fits.
        case .metal: 1_400
        // A Shanghai session is 390 night minutes plus 390 day minutes.
        case .metalCN: 800
        // Longbridge's All session can contain 1,440 minute slots: overnight 480 +
        // pre 330 + regular 390 + post 240. Its API caps a page at 1,000, so the
        // provider loads 1,000 recent rows plus a 600-row older page when needed.
        case .us: 1_600
        case .sh, .sz, .hk: 400
        // Tokyo trades 330 minutes, Seoul 390.
        case .jp, .kr, .kq: 400
        }
    }
}

private extension [Candle] {
    var isSortedByTime: Bool {
        var previous = Date.distantPast
        for candle in self {
            if candle.time < previous { return false }
            previous = candle.time
        }
        return true
    }
}
