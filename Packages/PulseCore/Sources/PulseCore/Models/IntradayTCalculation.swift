import Foundation

public enum IntradayTSecurity: String, Codable, CaseIterable, Sendable {
    case stock, etf

    public var decimals: Int { self == .stock ? 2 : 3 }

    private var scale: Decimal { self == .stock ? 100 : 1_000 }

    public func ticks(at price: Decimal) -> Int64? {
        guard IntradayTCalculation.isPrice(price) else { return nil }
        let value = price * scale
        let integer = NSDecimalNumber(decimal: value).int64Value
        return value == Decimal(integer) ? integer : nil
    }

    public func roundedPrice(_ price: Decimal) -> Decimal? {
        guard IntradayTCalculation.isPrice(price) else { return nil }
        var value = price
        var rounded = Decimal.zero
        NSDecimalRound(&rounded, &value, decimals, .plain)
        return ticks(at: rounded) != nil ? rounded : nil
    }

    fileprivate func price(atTicks ticks: Int64) -> Decimal { Decimal(ticks) / scale }
}

public enum IntradayTDirection: String, Codable, CaseIterable, Sendable {
    case forward, reverse

    public var opposite: Self { self == .forward ? .reverse : .forward }
    public var firstSide: PositionTransaction.Kind { self == .forward ? .buy : .sell }
    public var secondSide: PositionTransaction.Kind { self == .forward ? .sell : .buy }
}

public struct IntradayTFees: Codable, Equatable, Sendable {
    public var commissionRate: Decimal
    public var minimumCommission: Decimal
    public var sellTaxRate: Decimal
    public var transferRate: Decimal

    public init(commissionRate: Decimal, minimumCommission: Decimal, sellTaxRate: Decimal, transferRate: Decimal) {
        self.commissionRate = commissionRate
        self.minimumCommission = minimumCommission
        self.sellTaxRate = sellTaxRate
        self.transferRate = transferRate
    }

    public static func reference(for security: IntradayTSecurity) -> IntradayTFees {
        IntradayTFees(commissionRate: Decimal(25) / 100_000, minimumCommission: 5,
                      sellTaxRate: security == .stock ? Decimal(5) / 10_000 : 0,
                      transferRate: security == .stock ? Decimal(1) / 100_000 : 0)
    }

    public var isValid: Bool {
        [commissionRate, sellTaxRate, transferRate].allSatisfy { !$0.isNaN && $0 >= 0 && $0 <= Decimal(1) / 10 }
            && !minimumCommission.isNaN && minimumCommission >= 0 && minimumCommission <= 100_000
    }

    fileprivate func amount(at turnover: Decimal, selling: Bool) -> Decimal {
        max(turnover * commissionRate, minimumCommission)
            + turnover * (transferRate + (selling ? sellTaxRate : 0))
    }
}

public enum IntradayTCalculation {
    public struct Result: Equatable, Sendable {
        public let gross: Decimal
        public let fees: Decimal
        public var net: Decimal { gross - fees }
    }

    public static let maximumPrice: Decimal = 100_000_000
    public static let maximumQuantity = 1_000_000_000

    public static func isPrice(_ price: Decimal) -> Bool {
        !price.isNaN && price > 0 && price <= maximumPrice
    }

    public static func isQuantity(_ quantity: Int) -> Bool { (1...maximumQuantity).contains(quantity) }

    public static func decimal(_ value: Double) -> Decimal? {
        guard value.isFinite else { return nil }
        return Decimal(string: String(value), locale: Locale(identifier: "en_US_POSIX"))
    }

    public static func cents(_ value: Decimal) -> Decimal {
        var value = value
        var rounded = Decimal.zero
        NSDecimalRound(&rounded, &value, 2, .plain)
        return rounded
    }

    /// A cumulative split keeps the cents from a broker's fee on the source fill.
    public static func proratedFee(_ fee: Decimal, used: Int, quantity: Int, total: Int) -> Decimal {
        if quantity == total { return fee }
        let end = used + quantity
        let part = end == total ? fee : cents(fee * Decimal(end) / Decimal(total))
        return part - cents(fee * Decimal(used) / Decimal(total))
    }

    public static func evaluate(direction: IntradayTDirection, entry: Decimal, exit: Decimal, quantity: Int,
                                fees: IntradayTFees?, actualFirstFee: Decimal? = nil) -> Result? {
        guard isPrice(entry), isPrice(exit), isQuantity(quantity),
              let fees, fees.isValid else { return nil }
        let count = Decimal(quantity)
        let firstSells = direction == .reverse
        let firstFee = actualFirstFee ?? fees.amount(at: entry * count, selling: firstSells)
        let secondFee = fees.amount(at: exit * count, selling: !firstSells)
        return Result(gross: (firstSells ? entry - exit : exit - entry) * count, fees: firstFee + secondFee)
    }

    public static func exitPrice(direction: IntradayTDirection, security: IntradayTSecurity, entry: Decimal,
                                 quantity: Int, fees: IntradayTFees?, targetNet: Decimal,
                                 actualFirstFee: Decimal? = nil) -> Decimal? {
        guard !targetNet.isNaN, let end = security.ticks(at: maximumPrice),
              let a = evaluate(direction: direction, entry: entry, exit: security.price(atTicks: 1),
                               quantity: quantity, fees: fees, actualFirstFee: actualFirstFee),
              let b = evaluate(direction: direction, entry: entry, exit: maximumPrice,
                               quantity: quantity, fees: fees, actualFirstFee: actualFirstFee) else { return nil }
        let reverse = direction == .reverse
        guard (reverse ? a.net : b.net) >= targetNet else { return nil }
        var lower: Int64 = 1
        var upper = end
        while lower < upper {
            let middle = lower + (upper - lower + (reverse ? 1 : 0)) / 2
            guard let result = evaluate(direction: direction, entry: entry, exit: security.price(atTicks: middle),
                                        quantity: quantity, fees: fees, actualFirstFee: actualFirstFee) else { return nil }
            if (result.net >= targetNet) == reverse { lower = middle + (reverse ? 0 : 1) }
            else { upper = middle - (reverse ? 1 : 0) }
        }
        return security.price(atTicks: lower)
    }
}
