import Foundation
import Testing
@testable import PulseCore

struct FuyaoPanoramaTests {
    private func snapshot(_ code: String, volume: Double? = 500, turnover: Double? = 10_500) -> PanoramaTrading? {
        PanoramaTrading(snapshot: .init(thscode: code, lastPrice: nil, prevPrice: nil,
            openPrice: nil, highPrice: nil, lowPrice: nil, volume: volume, turnover: turnover))
    }

    @Test func onlyAllASnapshotSuppliesMarketTotals() throws {
        #expect(snapshot("000001.SH") == nil)
        #expect(snapshot("883957.TI", volume: nil) == nil)
        #expect(snapshot("883957.TI", turnover: -1) == nil)
        #expect(snapshot("883957.TI", volume: .infinity) == nil)
        let trading = try #require(snapshot("883957.TI"))
        let frame = PanoramaFrame(date: Date(), boards: [], rising: 1, flat: 1, falling: 1,
                                  total: 7, expectedBoards: 0, trading: trading)
        let data = try PropertyListEncoder().encode(frame)
        let decoded = try PropertyListDecoder().decode(PanoramaFrame.self, from: data)
        #expect(decoded.trading?.shares == 500)
        #expect(decoded.trading?.yuan == 10_500)
        #expect(decoded.trading?.covered == nil)
    }

    @Test func legacyCoverageIsPreserved() throws {
        let old = Data(#"{"shares":100,"yuan":1500,"covered":3}"#.utf8)
        let trading = try JSONDecoder().decode(PanoramaTrading.self, from: old)
        #expect(trading.covered == 3)
        #expect(trading.yuan == 1500)
        let legacy = PanoramaFrame(date: Date(), boards: [], rising: 1, flat: 1, falling: 1, total: 3, expectedBoards: 0)
        let data = try PropertyListEncoder().encode(legacy)
        let decoded = try PropertyListDecoder().decode(PanoramaFrame.self, from: data)
        #expect(decoded.trading == nil)
    }
}
