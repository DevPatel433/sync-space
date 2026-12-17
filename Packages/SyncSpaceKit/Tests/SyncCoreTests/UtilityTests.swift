import XCTest
@testable import SyncCore

final class RetryPolicyTests: XCTestCase {
    private func ms(_ d: Duration) -> Double { Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15 }

    func testBackoffDoublesPerAttemptAndIsCapped() {
        let policy = RetryPolicy(base: .seconds(1), cap: .seconds(60))
        XCTAssertEqual(ms(policy.delay(forAttempt: 1, jitter: 1)), 1000, accuracy: 0.01)
        XCTAssertEqual(ms(policy.delay(forAttempt: 2, jitter: 1)), 2000, accuracy: 0.01)
        XCTAssertEqual(ms(policy.delay(forAttempt: 3, jitter: 1)), 4000, accuracy: 0.01)
        XCTAssertEqual(ms(policy.delay(forAttempt: 7, jitter: 1)), 60_000, accuracy: 0.01)
        XCTAssertEqual(ms(policy.delay(forAttempt: 500, jitter: 1)), 60_000, accuracy: 0.01, "huge attempt numbers must not overflow")
    }

    func testJitterScalesBetweenHalfAndFullAndNeverReachesZero() {
        let policy = RetryPolicy(base: .seconds(4), cap: .seconds(60))
        XCTAssertEqual(ms(policy.delay(forAttempt: 1, jitter: 0)), 2000, accuracy: 0.01)
        XCTAssertEqual(ms(policy.delay(forAttempt: 1, jitter: 0.5)), 3000, accuracy: 0.01)
        XCTAssertEqual(ms(policy.delay(forAttempt: 1, jitter: 99)), 4000, accuracy: 0.01, "out-of-range jitter is clamped")
    }

    func testMaxAttempts() {
        let limited = RetryPolicy(maxAttempts: 3)
        XCTAssertTrue(limited.shouldRetry(attempt: 3))
        XCTAssertFalse(limited.shouldRetry(attempt: 4))
        XCTAssertTrue(RetryPolicy().shouldRetry(attempt: 10_000))
    }

    func testTransientClassification() {
        XCTAssertTrue(RemoteError.offline.isTransient)
        XCTAssertTrue(RemoteError.server(status: 503, code: nil).isTransient)
        XCTAssertTrue(RemoteError.server(status: 429, code: nil).isTransient)
        XCTAssertFalse(RemoteError.server(status: 422, code: "bad").isTransient)
        XCTAssertFalse(RemoteError.unauthorized.isTransient)
    }
}

final class DependencyContainerTests: XCTestCase {
    private protocol Greeter { var greeting: String { get } }
    private final class English: Greeter { let greeting = "hello" }
    private final class Service { let greeter: Greeter; init(greeter: Greeter) { self.greeter = greeter } }

    func testSingletonsAreBuiltOnceAndTransientsEveryTime() {
        let container = DependencyContainer()
        container.register(English.self) { _ in English() }
        container.register(Service.self, singleton: false) { c in Service(greeter: c.resolve(English.self)) }
        XCTAssertTrue(container.resolve(English.self) === container.resolve(English.self))
        XCTAssertFalse(container.resolve(Service.self) === container.resolve(Service.self))
    }

    func testFactoriesCanResolveTheirOwnDependenciesThroughProtocols() {
        let container = DependencyContainer()
        container.register(Greeter.self) { _ in English() }
        container.register(Service.self) { c in Service(greeter: c.resolve(Greeter.self)) }
        XCTAssertEqual(container.resolve(Service.self).greeter.greeting, "hello")
    }

    func testReRegisteringReplacesTheCachedInstance() {
        let container = DependencyContainer()
        container.register(English.self) { _ in English() }
        let first = container.resolve(English.self)
        container.register(English.self) { _ in English() }
        XCTAssertFalse(first === container.resolve(English.self))
    }
}

final class MulticastTests: XCTestCase {
    func testEverySubscriberReceivesEachValue() async {
        let hub = Multicast<Int>()
        let a = hub.stream(), b = hub.stream()
        hub.send(1)
        var ia = a.makeAsyncIterator(), ib = b.makeAsyncIterator()
        let x = await ia.next(), y = await ib.next()
        XCTAssertEqual(x, 1)
        XCTAssertEqual(y, 1)
    }

    func testInitialValueIsDeliveredFirst() async {
        let hub = Multicast<String>()
        var iterator = hub.stream(initial: "now").makeAsyncIterator()
        hub.send("later")
        let first = await iterator.next()
        XCTAssertEqual(first, "now")
    }

    func testFinishEndsAllStreams() async {
        let hub = Multicast<Int>()
        var iterator = hub.stream().makeAsyncIterator()
        hub.finish()
        let value = await iterator.next()
        XCTAssertNil(value)
    }
}
