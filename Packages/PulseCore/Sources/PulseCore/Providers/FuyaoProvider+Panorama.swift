import Foundation

public struct PanoramaBoard: Identifiable, Codable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let change: Double
    public let turnover: Double
    public let category: Int

    public init(id: String, name: String, change: Double, turnover: Double, category: Int) {
        self.id = id; self.name = name; self.change = change; self.turnover = turnover; self.category = category
    }
}

/// Same-day cumulative volume and value from 同花顺全A (沪深京).
public struct PanoramaTrading: Codable, Sendable {
    static let allACode = "883957.TI"
    public let shares: Double
    public let yuan: Double
    /// Only older, locally summed snapshots have a coverage count.
    public let covered: Int?

    init?(snapshot: FuyaoProvider.SnapshotItem) {
        guard snapshot.thscode == Self.allACode, let shares = snapshot.volume, let yuan = snapshot.turnover,
              shares.isFinite, yuan.isFinite, shares >= 0, yuan >= 0 else { return nil }
        self.shares = shares
        self.yuan = yuan
        covered = nil
    }
}

public struct PanoramaFrame: Codable, Sendable {
    public let date: Date
    public let boards: [PanoramaBoard]
    public let rising: Int
    public let flat: Int
    public let falling: Int
    public let total: Int
    public let expectedBoards: Int
    public let trading: PanoramaTrading?

    public init(date: Date, boards: [PanoramaBoard], rising: Int, flat: Int, falling: Int, total: Int, expectedBoards: Int, trading: PanoramaTrading? = nil) {
        self.date = date; self.boards = boards; self.rising = rising; self.flat = flat
        self.falling = falling; self.total = total; self.expectedBoards = expectedBoards; self.trading = trading
    }
}

extension FuyaoProvider {
    private struct Page: Decodable {
        let timestamp: Double?
        let total: Int?
        let item: [SnapshotItem]
    }

    public func panoramaCatalog() async throws -> ([FuyaoBoard], [FuyaoBoard]) {
        try await Self.$panoramaRequest.withValue(true) {
            let industries = try await boardCatalog(industry: true).value
            let concepts = try await boardCatalog(industry: false).value
            return (industries, concepts)
        }
    }

    /// Take the oldest upstream time across the batches. No partial page is
    /// extrapolated to a market-wide advance/decline count.
    public func panorama(industries: [FuyaoBoard], concepts: [FuyaoBoard]) async throws -> PanoramaFrame {
        try await Self.$panoramaRequest.withValue(true) {
            try await panoramaBatches(industries: industries, concepts: concepts)
        }
    }

    private func panoramaBatches(industries: [FuyaoBoard], concepts: [FuyaoBoard]) async throws -> PanoramaFrame {
        let benchmarks = ["000001.SH":"上证指数","399001.SZ":"深证成指","000016.SH":"上证50","000300.SH":"沪深300",
                          "000905.SH":"中证500","000852.SH":"中证1000","000688.SH":"科创50","399006.SZ":"创业板指"]
        var catalog = benchmarks.mapValues { ($0, 2) }
        for board in industries { catalog[board.id] = (board.name, board.id.hasPrefix("884") ? 3 : 0) }
        for board in concepts { catalog[board.id] = (board.name, 1) }
        // Reuse the existing index batches without adding 全A to sector rankings.
        catalog.removeValue(forKey: PanoramaTrading.allACode)
        let codes = catalog.keys.sorted() + [PanoramaTrading.allACode]
        var trading: PanoramaTrading?
        var times = [Date]()
        var boards = [String: PanoramaBoard]()
        for start in stride(from: 0, to: codes.count, by: 100) {
            try Task.checkCancellation()
            let batch = codes[start..<min(start + 100, codes.count)]
            let data = try await fetchResearchData(path: "/api/a-share-index/prices/snapshot",
                query: [.init(name: "thscodes", value: batch.joined(separator: ","))])
            let page = try Self.decodePayload(Page.self, from: data, endpoint: "sector snapshot")
            guard let time = Self.batchTimestamp(page.timestamp) else { throw ProviderError.badResponse("missing sector time") }
            times.append(time)
            for item in page.item {
                if item.thscode == PanoramaTrading.allACode {
                    trading = PanoramaTrading(snapshot: item)
                    continue
                }
                guard let (name, category) = catalog[item.thscode], let last = item.lastPrice, last > 0,
                      let prev = item.prevPrice, prev > 0, let turnover = item.turnover, turnover >= 0 else { continue }
                let change = (last - prev) / prev * 100
                guard change.isFinite else { continue }
                boards[item.thscode] = PanoramaBoard(id: item.thscode, name: name, change: change, turnover: turnover, category: category)
            }
        }
        guard !boards.isEmpty else { throw ProviderError.badResponse("no sector prices") }
        var seen = Set<String>()
        var up = 0, flat = 0, down = 0, offset = 0
        var expected: Int?
        for _ in 0..<10 {
            try Task.checkCancellation()
            let data = try await fetchResearchData(path: Self.shareSnapshotPath,
                query: [.init(name: "limit", value: "5000"), .init(name: "offset", value: String(offset))])
            let page = try Self.decodePayload(Page.self, from: data, endpoint: "market breadth")
            guard let time = Self.batchTimestamp(page.timestamp), !page.item.isEmpty else {
                throw ProviderError.badResponse("missing market snapshot")
            }
            times.append(time)
            if let total = page.total {
                guard expected == nil || expected == total else { throw ProviderError.badResponse("market size changed") }
                expected = total
            }
            for item in page.item {
                guard seen.insert(item.thscode).inserted else { throw ProviderError.badResponse("overlapping market pages") }
                guard let last = item.lastPrice, last > 0, let prev = item.prevPrice, prev > 0 else { continue }
                if last > prev { up += 1 } else if last < prev { down += 1 } else { flat += 1 }
            }
            offset += page.item.count
            if offset == expected || (expected == nil && page.item.count < 5000) { break }
        }
        guard expected == nil || offset == expected, let oldest = times.min(), let newest = times.max(),
              newest.timeIntervalSince(oldest) < 60, newest.timeIntervalSinceNow < 30,
              up + down + flat > 0 else { throw ProviderError.badResponse("incomplete or inconsistent market snapshot") }
        return PanoramaFrame(date: oldest, boards: boards.values.sorted { $0.id < $1.id },
                             rising: up, flat: flat, falling: down, total: seen.count, expectedBoards: catalog.count,
                             trading: trading)
    }
}
