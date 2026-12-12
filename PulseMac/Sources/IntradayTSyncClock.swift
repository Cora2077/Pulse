import Foundation

/// Each device advances its own counter. Incomparable histories require review.
struct IntradayTSyncClock: Codable, Sendable, Equatable {
    /// The ordering of `self` relative to another clock. A component that is
    /// absent from either side is treated as zero.
    enum Relation: Equatable {
        case before
        case equal
        case after
        case concurrent
    }

    /// Reasons `advanced(by:)` refuses to derive a new clock.
    enum ValidationError: Error, Equatable {
        /// The device identifier is not a canonical lowercase UUID string.
        case malformedDeviceID
        /// The existing counters are unusable: empty keys are not allowed here,
        /// and zero or saturated counters cannot describe a real device.
        case invalidClock
        /// The device counter is already at the highest usable value.
        case overflow
    }

    var counters: [String: UInt64] = [:]

    /// A clock is valid when it has at least one component, every key is a
    /// canonical lowercase UUID string, and every counter is in `1..<UInt64.max`.
    ///
    /// An empty clock is not valid, but it is a legitimate starting point for
    /// `advanced(by:)`.
    var isValid: Bool {
        guard !counters.isEmpty else { return false }
        return counters.allSatisfy { deviceID, counter in
            Self.isCanonicalDeviceID(deviceID) && counter > 0 && counter < UInt64.max
        }
    }

    /// The component-wise maximum of both clocks.
    ///
    /// Merging is the join of the vector clock lattice, so the result dominates
    /// both inputs. Empty inputs contribute nothing and therefore behave as
    /// identity elements.
    func merged(with other: Self) -> Self {
        Self(counters: counters.merging(other.counters, uniquingKeysWith: max))
    }

    /// Returns a copy with the counter for `deviceID` incremented by one.
    ///
    /// An empty clock may be used to create the first component. A non-empty
    /// clock must already be valid, the identifier must be canonical, and the
    /// incremented value must stay below `UInt64.max`.
    func advanced(by deviceID: String) throws -> Self {
        guard Self.isCanonicalDeviceID(deviceID) else { throw ValidationError.malformedDeviceID }
        guard counters.isEmpty || isValid else { throw ValidationError.invalidClock }
        let current = counters[deviceID] ?? 0
        // `UInt64.max` is reserved as invalid, so it is not a usable counter.
        guard current < UInt64.max - 1 else { throw ValidationError.overflow }
        var next = self
        next.counters[deviceID] = current + 1
        return next
    }

    /// The order of `self` relative to `other`; missing components count as zero.
    func relation(to other: Self) -> Relation {
        var selfAhead = false
        var otherAhead = false
        for deviceID in Set(counters.keys).union(other.counters.keys) {
            let mine = counters[deviceID] ?? 0
            let theirs = other.counters[deviceID] ?? 0
            if mine > theirs { selfAhead = true }
            if mine < theirs { otherAhead = true }
        }
        switch (selfAhead, otherAhead) {
        case (false, false): return .equal
        case (true, false): return .after
        case (false, true): return .before
        case (true, true): return .concurrent
        }
    }

    static func isCanonicalDeviceID(_ deviceID: String) -> Bool {
        UUID(uuidString: deviceID)?.uuidString.lowercased() == deviceID
    }
}
