import Foundation

/// Fan-out of a value to any number of `AsyncStream` subscribers. Used by stores and the sync
/// engine so several view models can observe the same source without sharing one consumer.
public final class Multicast<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [UUID: AsyncStream<Element>.Continuation] = [:]

    public init() {}

    /// A new stream. If `initial` is given it is delivered first, so subscribers never miss current state.
    public func stream(initial: Element? = nil) -> AsyncStream<Element> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            if let initial { continuation.yield(initial) }
            self.lock.lock()
            self.continuations[id] = continuation
            self.lock.unlock()
            continuation.onTermination = { [weak self] _ in
                self?.lock.lock()
                self?.continuations[id] = nil
                self?.lock.unlock()
            }
        }
    }

    public func send(_ value: Element) {
        lock.lock()
        let targets = Array(continuations.values)
        lock.unlock()
        targets.forEach { $0.yield(value) }
    }

    public func finish() {
        lock.lock()
        let targets = Array(continuations.values)
        continuations.removeAll()
        lock.unlock()
        targets.forEach { $0.finish() }
    }
}

/// Exponential backoff with full jitter, capped. Pure function of the attempt number so it is unit-testable.
public struct RetryPolicy: Sendable {
    public var base: Duration
    public var cap: Duration
    public var maxAttempts: Int?

    public init(base: Duration = .seconds(1), cap: Duration = .seconds(60), maxAttempts: Int? = nil) {
        self.base = base
        self.cap = cap
        self.maxAttempts = maxAttempts
    }

    /// `jitter` is a unit-interval random sample, injected so tests are deterministic.
    public func delay(forAttempt attempt: Int, jitter: Double) -> Duration {
        let exponent = min(max(attempt - 1, 0), 20)
        let ceiling = min(base * Int(truncatingIfNeeded: 1 << exponent), cap)
        let factor = 0.5 + 0.5 * min(max(jitter, 0), 1) // never collapse to zero
        return ceiling * factor
    }

    public func shouldRetry(attempt: Int) -> Bool {
        maxAttempts.map { attempt <= $0 } ?? true
    }
}

/// Minimal dependency container, used only at the composition root to wire singletons lazily.
/// Everything below the root receives its dependencies through initializers (never from here).
public final class DependencyContainer: @unchecked Sendable {
    private let lock = NSLock()
    private var factories: [ObjectIdentifier: () -> Any] = [:]
    private var singletons: [ObjectIdentifier: Any] = [:]
    private var singletonKeys: Set<ObjectIdentifier> = []

    public init() {}

    public func register<T>(_ type: T.Type, singleton: Bool = true, factory: @escaping (DependencyContainer) -> T) {
        let key = ObjectIdentifier(type)
        lock.lock(); defer { lock.unlock() }
        factories[key] = { [unowned self] in factory(self) }
        if singleton { singletonKeys.insert(key) } else { singletonKeys.remove(key) }
        singletons[key] = nil
    }

    public func resolve<T>(_ type: T.Type = T.self) -> T {
        let key = ObjectIdentifier(type)
        lock.lock()
        if let cached = singletons[key] as? T { lock.unlock(); return cached }
        guard let factory = factories[key] else {
            lock.unlock()
            fatalError("No registration for \(T.self). Register it in the composition root.")
        }
        let isSingleton = singletonKeys.contains(key)
        lock.unlock()
        // Build outside the lock so factories can resolve their own dependencies.
        guard let built = factory() as? T else { fatalError("Registration for \(T.self) returned the wrong type.") }
        if isSingleton {
            lock.lock()
            if let raced = singletons[key] as? T { lock.unlock(); return raced }
            singletons[key] = built
            lock.unlock()
        }
        return built
    }
}
