import Foundation
import Testing
@testable import PulseCore

struct IntradayTCalculationTests {
    private let fixed = IntradayTFees(commissionRate: 0, minimumCommission: 5, sellTaxRate: 0, transferRate: 0)

    @Test func thresholdPicksTheFirstProfitableTickInEachDirection() throws {
        let stockEntry = try #require(Decimal(string: "10.20"))
        let reverse = try #require(IntradayTCalculation.exitPrice(direction: .reverse, security: .stock,
            entry: stockEntry, quantity: 400, fees: fixed, targetNet: 0))
        #expect(reverse == Decimal(string: "10.17"))
        #expect(IntradayTCalculation.evaluate(direction: .reverse, entry: stockEntry, exit: reverse,
            quantity: 400, fees: fixed)?.net == 2)
        let etfEntry = try #require(Decimal(string: "1.015"))
        #expect(IntradayTCalculation.exitPrice(direction: .forward, security: .etf,
            entry: etfEntry, quantity: 1_000, fees: fixed, targetNet: 0) == Decimal(string: "1.025"))
        #expect(IntradayTSecurity.etf.ticks(at: etfEntry) == 1_015)
        #expect(IntradayTSecurity.stock.ticks(at: etfEntry) == nil)
    }

    @Test func actualFirstFeeAndSellSideTaxFeedTheSameSolver() throws {
        let tax = try #require(Decimal(string: "0.001"))
        let fees = IntradayTFees(commissionRate: 0, minimumCommission: 5, sellTaxRate: tax, transferRate: 0)
        let result = IntradayTCalculation.evaluate(direction: .forward, entry: 10, exit: 11,
            quantity: 100, fees: fees, actualFirstFee: 3)
        #expect(result?.gross == 100)
        #expect(result?.fees == Decimal(string: "9.10"))
        #expect(IntradayTCalculation.exitPrice(direction: .forward, security: .stock, entry: 10,
            quantity: 100, fees: fees, targetNet: 0, actualFirstFee: 3) == Decimal(string: "10.10"))
        #expect(IntradayTCalculation.exitPrice(direction: .reverse, security: .stock,
            entry: 1, quantity: 1, fees: fees, targetNet: 0) == nil)
        #expect(IntradayTCalculation.evaluate(direction: .forward, entry: 10, exit: 11,
            quantity: 100, fees: nil) == nil)
    }

    @Test func allocatingPartialFillsConservesTheActualFee() {
        let first = IntradayTCalculation.proratedFee(10, used: 0, quantity: 1, total: 3)
        let second = IntradayTCalculation.proratedFee(10, used: 1, quantity: 1, total: 3)
        let third = IntradayTCalculation.proratedFee(10, used: 2, quantity: 1, total: 3)
        #expect(first == Decimal(string: "3.33"))
        #expect(second == Decimal(string: "3.34"))
        #expect(first + second + third == 10)
    }

    @Test func referenceFeesUseSeparateStockAndETFProfiles() {
        let stock = IntradayTFees.reference(for: .stock)
        let etf = IntradayTFees.reference(for: .etf)
        #expect(stock.sellTaxRate == Decimal(string: "0.0005"))
        #expect(etf.sellTaxRate == 0 && etf.transferRate == 0)
        #expect(stock.minimumCommission == etf.minimumCommission)
    }

    @Test func directionOppositeAndTickRounding() throws {
        #expect(IntradayTDirection.forward.opposite == .reverse)
        #expect(IntradayTDirection.reverse.opposite == .forward)
        #expect(IntradayTSecurity.stock.roundedPrice(try #require(Decimal(string: "10.075"))) == Decimal(string: "10.08"))
        #expect(IntradayTSecurity.etf.roundedPrice(try #require(Decimal(string: "10.075"))) == Decimal(string: "10.075"))
        #expect(IntradayTSecurity.stock.roundedPrice(try #require(Decimal(string: "0.001"))) == nil)
    }
}
