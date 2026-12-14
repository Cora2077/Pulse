import Foundation
import Observation
import PulseCore

enum PanoramaTime {
    static let calendar = IntradayTBoardStore.marketCalendar
    static func day(_ date: Date) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }
    static func clock(_ date: Date) -> String {
        let c = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
    }
    static func collecting(_ now: Date) -> Bool {
        let minute = calendar.component(.hour, from: now) * 60 + calendar.component(.minute, from: now)
        guard (570...691).contains(minute) || (780...901).contains(minute) else { return false }
        return TradingCalendar.state(of: .sh, at: calendar.startOfDay(for: now).addingTimeInterval(36000)) == .regular
    }
}

@MainActor @Observable
final class PanoramaData {
    static let enabledKey = "pulse.panorama.collect"
    var visible = false
    var frames: [PanoramaFrame] = []
    var days: [String] = []
    var status: String?
    var collectorStatus: String?
    private let archive = PanoramaArchive()
    private var catalog: ([FuyaoBoard], [FuyaoBoard], Date)?
    private var pending: Task<PanoramaFrame, Error>?
    private var recent: PanoramaFrame?
    private var lastAttempt: Date?
    private var collector: Task<Void, Never>?

    func fetch(_ provider: FuyaoProvider) async throws -> PanoramaFrame {
        if let pending { return try await pending.value }
        if let recent, Date.now.timeIntervalSince(recent.date) < 40 { return recent }
        if let lastAttempt, Date.now.timeIntervalSince(lastAttempt) < 35 { throw ProviderError.rateLimited }
        lastAttempt = .now
        let task = Task { () throws -> PanoramaFrame in
            if catalog.map({ PanoramaTime.day($0.2) }) != PanoramaTime.day(.now) {
                let (industries, concepts) = try await provider.panoramaCatalog()
                catalog = (industries, concepts, Date())
            }
            guard let catalog else { throw ProviderError.badResponse("no catalog") }
            return try await provider.panorama(industries: catalog.0, concepts: catalog.1)
        }
        pending = task
        defer { pending = nil }
        let frame = try await task.value
        recent = frame
        return frame
    }

    func capture(_ provider: FuyaoProvider) async throws -> PanoramaFrame {
        // A restart or a second capture in the same minute must not buy
        // another full snapshot that the immutable archive would discard.
        if let saved = try await archive.read(day: PanoramaTime.day(.now), latestOnly: true).1.last,
           Int(saved.date.timeIntervalSince1970 / 60) == Int(Date.now.timeIntervalSince1970 / 60) {
            return saved
        }
        // Keep subsecond request pacing accurate while the menu bar is closed.
        let activity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep, reason: "A 股全景分钟快照")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        let frame = try await fetch(provider)
        guard abs(frame.date.timeIntervalSinceNow) < 90, PanoramaTime.collecting(frame.date) else {
            throw ProviderError.badResponse("market timestamp outside capture window")
        }
        try await archive.save(frame)
        return frame
    }

    func start(_ app: AppState) {
        guard collector == nil else { return }
        collector = Task { [weak app] in
            while !Task.isCancelled {
                guard let app else { return }
                if UserDefaults.standard.bool(forKey: Self.enabledKey), PanoramaTime.collecting(.now) {
                    if await app.fuyao.dailyLimitReached {
                        collectorStatus = "扶摇今日额度已用完，次日恢复"
                    } else if app.fuyaoResearchAvailable && app.folderSync.isConfigured {
                        do {
                            let saved = try await capture(app.fuyao)
                            collectorStatus = "最近采集 " + PanoramaTime.clock(saved.date)
                        } catch { collectorStatus = "采集失败，下一分钟重试" }
                    } else { collectorStatus = "请启用扶摇及文件夹同步" }
                }
                let seconds = 65 - Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 60)
                do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            }
        }
    }

    func load(_ day: String?, app: AppState) async {
        guard !app.isMainWindowDemo else { return }
        var history: [PanoramaFrame] = []
        var notice: String?
        do {
            if frames.isEmpty {
                let (dates, first) = try await archive.read(day: day, latestOnly: true)
                guard !Task.isCancelled else { return }
                days = dates; frames = first
            }
            let result = try await archive.read(day: day)
            guard !Task.isCancelled else { return }
            days = result.0
            history = result.1
        } catch { notice = "共享快照不可用" }
        guard !Task.isCancelled else { return }
        if day != nil {
            frames = history
            status = history.isEmpty ? notice ?? "等待同步快照" : nil
            return
        }
        if let last = history.last, let recent, recent.date > last.date,
           PanoramaTime.day(last.date) == PanoramaTime.day(recent.date) { history.append(recent) }
        if !history.isEmpty { frames = history }
        let active = PanoramaTime.collecting(.now)
        let stale = Date.now.timeIntervalSince(history.last?.date ?? .distantPast) > 90
        // In a shared setup the scheduled collector is the only writer. A slow
        // sync, opening the panel or scrubbing back to live must never re-fetch.
        if await app.fuyao.dailyLimitReached, history.isEmpty || (active && stale) {
            status = "扶摇今日额度已用完，次日恢复"
            return
        }
        if app.folderSync.isConfigured {
            status = notice ?? (history.isEmpty ? "等待共享快照" : nil)
            return
        }
        if app.fuyaoResearchAvailable && (history.isEmpty || (active && stale)) {
            do {
                let live = try await fetch(app.fuyao)
                guard !Task.isCancelled else { return }
                if history.last.map({ PanoramaTime.day($0.date) }) != PanoramaTime.day(live.date) { history = [] }
                if live.date > (history.last?.date ?? .distantPast) { history.append(live) }
                frames = history
            } catch {
                guard !Task.isCancelled else { return }
                notice = "行情暂未更新"
            }
        } else if history.isEmpty { notice = "请启用扶摇或配置文件夹同步" }
        status = notice
    }
}
