import Foundation
import Testing
@testable import PulseCore

struct FuyaoPanoramaTests {
    @Test func cumulativeTrading() throws {
        var trading = PanoramaTrading()
        trading.add(volume: 300, turnover: 4_500)
        trading.add(volume: 200, turnover: 6_000)
        trading.add(volume: 0, turnover: 0)
        trading.add(volume: nil, turnover: 1)
        trading.add(volume: 500, turnover: nil)
        trading.add(volume: -1, turnover: 0)
        trading.add(volume: .infinity, turnover: 10)
        #expect(trading.covered == 3)
        #expect(trading.shares == 500)
        #expect(trading.yuan == 10_500)

        func roundTrip(_ totals: PanoramaTrading?) throws -> PanoramaFrame {
            let frame = PanoramaFrame(date: Date(), boards: [], rising: 1, flat: 1, falling: 1,
                                      total: 7, expectedBoards: 0, trading: totals)
            let data = try PropertyListEncoder().encode(frame)
            return try PropertyListDecoder().decode(PanoramaFrame.self, from: data)
        }
        let decoded = try roundTrip(trading)
        #expect(decoded.trading?.shares == 500)
        #expect(decoded.trading?.yuan == 10_500)
        #expect(decoded.trading?.covered == 3)
        let legacy = try roundTrip(nil)
        #expect(legacy.trading == nil)
    }
}
