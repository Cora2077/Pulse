import Foundation
import Testing
@testable import PulseCore

private final class ResearchPriorityProtocol: URLProtocol, @unchecked Sendable {
    static let lock = NSLock()
    nonisolated(unsafe) static var snapshotStarted = false
    nonisolated(unsafe) static var snapshotFinished: Date?
    nonisolated(unsafe) static var researchStarted: Date?
    nonisolated(unsafe) static var snapshotDelay: TimeInterval = 0.15
    static func reset() { lock.lock(); defer { lock.unlock() }; snapshotStarted = false; snapshotFinished = nil; researchStarted = nil; snapshotDelay = 0.15 }
    static func setSnapshotDelay(_ delay: TimeInterval) { lock.lock(); defer { lock.unlock() }; snapshotDelay = delay }
    static func snapshotIsRunning() -> Bool { lock.lock(); defer { lock.unlock() }; return snapshotStarted }
    static func times() -> (Date?, Date?) { lock.lock(); defer { lock.unlock() }; return (snapshotFinished, researchStarted) }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url!.path
        if path.contains("snapshot") {
            Self.lock.lock(); Self.snapshotStarted = true; let delay = Self.snapshotDelay; Self.lock.unlock()
            DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [self] in
                Self.lock.lock(); Self.snapshotFinished = .now; Self.lock.unlock()
                deliver(#"{"code":0,"data":{"timestamp":1792454400000,"item":[{"thscode":"600519.SH","last_price":11,"prev_price":10}]}}"#)
            }
        } else if path.contains("search") {
            deliver(#"{"code":0,"data":{"item":[{"thscode":"600519.SH","name":"A","asset_type":"a-share"}]}}"#)
        } else {
            Self.lock.lock(); Self.researchStarted = .now; Self.lock.unlock()
            deliver(#"{"code":0,"data":{"timestamp":1792454400000,"item":[]}}"#)
        }
    }
    private func deliver(_ body: String) {
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8)); client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite("Research yields to quotes", .serialized)
struct FuyaoResearchPriorityTests {
    @Test("Background research waits while a quote request is in flight")
    func quotesFirst() async throws {
        ResearchPriorityProtocol.reset()
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [ResearchPriorityProtocol.self]
        let provider = FuyaoProvider(apiKey: "test-only", http: HTTPClient(session: URLSession(configuration: config)),
            pacing: .init(minInterval: 0, sleepsWhenPaced: true))
        _ = try await provider.search("600519.SH")
        let quotes = Task { try await provider.quotes(for: [SymbolID(market: .sh, code: "600519")]) }
        for _ in 0..<100 {
            if ResearchPriorityProtocol.snapshotIsRunning() { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(ResearchPriorityProtocol.snapshotIsRunning())
        let research = Task { try await provider.hotStocks() }
        _ = try await quotes.value
        _ = try await research.value
        let times = ResearchPriorityProtocol.times()
        let finished = try #require(times.0)
        let started = try #require(times.1)
        #expect(started >= finished)
    }

    @Test("A panorama-scoped research call starts before a long snapshot finishes")
    func panoramaResearchTakeSlotWhileQuotesRun() async throws {
        ResearchPriorityProtocol.reset()
        ResearchPriorityProtocol.setSnapshotDelay(1.9)
        defer { ResearchPriorityProtocol.setSnapshotDelay(0.15) }
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [ResearchPriorityProtocol.self]
        let provider = FuyaoProvider(apiKey: "test-only", http: HTTPClient(session: URLSession(configuration: config)),
            pacing: .init(minInterval: 0, sleepsWhenPaced: true))
        _ = try await provider.search("600519.SH")
        let quotes = Task { try await provider.quotes(for: [SymbolID(market: .sh, code: "600519")]) }
        for _ in 0..<100 {
            if ResearchPriorityProtocol.snapshotIsRunning() { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(ResearchPriorityProtocol.snapshotIsRunning())
        let research = Task {
            try await FuyaoProvider.$panoramaRequest.withValue(true) { try await provider.hotStocks() }
        }
        // The scoped call yields to the in-flight quote for at most 750 ms, so it
        // must reach the network while the 1.9 s snapshot is still unanswered.
        for _ in 0..<300 {
            if ResearchPriorityProtocol.times().1 != nil { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let duringSnapshot = ResearchPriorityProtocol.times()
        _ = try await quotes.value
        _ = try await research.value
        let times = ResearchPriorityProtocol.times()
        let started = try #require(duringSnapshot.1)
        #expect(duringSnapshot.0 == nil)
        let finished = try #require(times.0)
        #expect(started < finished)
    }
}
