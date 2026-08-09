import Foundation

private let maximumRetries = 5

internal struct QueuedEvent: Sendable, Equatable {
    let eventID: String
    let serialized: String
    let serializedBytes: Int
    let occurredAtMilliseconds: Int64
    let sequence: Int64
}

internal struct EventBatch: Sendable, Equatable {
    let events: [QueuedEvent]
    let body: Data
}

private actor DeliveryGate {
    private var locked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if !locked {
            locked = true
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func release() {
        if waiters.isEmpty {
            locked = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}

public actor PulsepondClient {
    private enum State: Equatable {
        case active
        case closing
        case closed
    }

    private let config: ResolvedConfig
    private let runtime: PulsepondRuntime
    private let identityWriter: IdentityPersistenceWriter
    private let deliveryGate = DeliveryGate()
    private var identity: IdentityManager
    private var queue: [QueuedEvent] = []
    private var queueBytes = 0
    private var sequence: Int64 = 0
    private var generation: Int64 = 0
    private var effectiveBatchSize: Int
    private var retryBatch: EventBatch?
    private var retryEventID: String?
    private var retryAttempts = 0
    private var flushTimer: Task<Void, Never>?
    private var flushTimerGeneration: Int64 = 0
    private var retryTimer: Task<Void, Never>?
    private var retryTimerGeneration: Int64 = 0
    private var state = State.active

    public static func create(config: PulsepondConfig) async throws -> PulsepondClient {
        let resolved = try resolveConfig(config)
        let runtime = PulsepondRuntime(
            clock: SystemPulsepondClock(),
            transport: URLSessionTransport(endpoint: resolved.endpoint),
            uuid: SecureUUIDGenerator(),
            jitter: SecureRetryJitter()
        )
        return try await make(config: resolved, runtime: runtime, baseDirectory: nil)
    }

    internal static func make(
        config: ResolvedConfig,
        runtime: PulsepondRuntime,
        baseDirectory: URL?
    ) async throws -> PulsepondClient {
        let diagnostic: @Sendable () -> Void = {
            config.onDiagnostic?(
                PulsepondDiagnostic(
                    code: .storageUnavailable,
                    droppedEvents: 0,
                    retryable: false
                )
            )
        }
        let primary: IdentityStorage
        switch config.persistence {
        case .memory:
            primary = MemoryIdentityStorage()
        case let .deviceStorage(namespace):
            do {
                primary = try DeviceIdentityStorage(
                    namespace: namespace,
                    baseDirectory: baseDirectory
                )
            } catch {
                diagnostic()
                primary = MemoryIdentityStorage()
            }
        }
        let storage = ResilientIdentityStorage(primary: primary, onUnavailable: diagnostic)
        let initial = await Task.detached(priority: .utility) { storage.read() }.value
        let writer = IdentityPersistenceWriter(storage: storage)
        let manager = IdentityManager(initial: initial, uuid: runtime.uuid, writer: writer)
        return PulsepondClient(
            config: config,
            runtime: runtime,
            identityWriter: writer,
            identity: manager
        )
    }

    private init(
        config: ResolvedConfig,
        runtime: PulsepondRuntime,
        identityWriter: IdentityPersistenceWriter,
        identity: IdentityManager
    ) {
        self.config = config
        self.runtime = runtime
        self.identityWriter = identityWriter
        self.identity = identity
        effectiveBatchSize = config.batchSize
    }

    /// Returns the event UUIDv7, or nil when the bounded in-memory queue is full.
    @discardableResult
    public func track(
        _ eventName: String,
        properties: PulsepondProperties = [:]
    ) throws -> String? {
        guard state == .active else {
            throw PulsepondValidationError("Pulsepond cannot track after shutdown has started")
        }
        guard queue.count < config.maxQueueSize, queueBytes < maxQueueBytes else {
            emit(.init(code: .queueFull, droppedEvents: 1, retryable: false))
            return nil
        }
        let now = runtime.clock.nowMilliseconds()
        let currentIdentity = identity.current(nowMilliseconds: now)
        let event = try createEvent(
            config: config,
            eventID: runtime.uuid.v7(timestampMilliseconds: now),
            eventName: eventName,
            occurredAtMilliseconds: now,
            identity: currentIdentity,
            properties: properties
        )
        let eventBytes = event.serialized.utf8.count
        guard queue.count < config.maxQueueSize,
              queueBytes < maxQueueBytes,
              queueBytes + eventBytes <= maxQueueBytes else {
            emit(.init(code: .queueFull, droppedEvents: 1, retryable: false))
            return nil
        }
        sequence += 1
        queue.append(
            QueuedEvent(
                eventID: event.eventID,
                serialized: event.serialized,
                serializedBytes: eventBytes,
                occurredAtMilliseconds: now,
                sequence: sequence
            )
        )
        queueBytes += eventBytes
        if queue.count >= effectiveBatchSize {
            launchAutomaticFlush()
        } else {
            scheduleFlush()
        }
        return event.eventID
    }

    /// Makes an immediate delivery attempt for events already enqueued.
    public func flush() async {
        guard state != .closed else { return }
        if state == .closing { return }
        cancelScheduled()
        guard let target = queue.last?.sequence else { return }
        await runFlush(targetSequence: target, oneBatchOnly: false, automatic: false)
    }

    /// Discards unsent events and rotates random installation and session identifiers.
    public func reset() {
        guard state == .active else { return }
        generation += 1
        cancelScheduled()
        queue.removeAll(keepingCapacity: true)
        queueBytes = 0
        effectiveBatchSize = config.batchSize
        resetRetry()
        identity.reset(nowMilliseconds: runtime.clock.nowMilliseconds())
    }

    /// Makes one final bounded delivery attempt and permanently closes the client.
    public func shutdown() async {
        guard state == .active else { return }
        state = .closing
        cancelScheduled()
        if let target = queue.last?.sequence {
            await runFlush(targetSequence: target, oneBatchOnly: true, automatic: false)
        }
        let dropped = queue.count
        queue.removeAll()
        queueBytes = 0
        resetRetry()
        state = .closed
        if dropped > 0 {
            emit(.init(code: .deliveryFailed, droppedEvents: dropped, retryable: false))
        }
        await identityWriter.close()
    }

    private func launchAutomaticFlush() {
        guard state == .active, retryTimer == nil, let target = queue.last?.sequence else { return }
        Task { [weak self] in
            await self?.runFlush(targetSequence: target, oneBatchOnly: false, automatic: true)
        }
    }

    private func scheduleFlush() {
        guard config.flushIntervalMilliseconds > 0,
              !queue.isEmpty,
              flushTimer == nil,
              retryTimer == nil,
              state == .active else { return }
        flushTimerGeneration += 1
        let timerGeneration = flushTimerGeneration
        let delay = UInt64(config.flushIntervalMilliseconds) * 1_000_000
        flushTimer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            await self?.flushTimerFired(timerGeneration)
        }
    }

    private func flushTimerFired(_ timerGeneration: Int64) async {
        guard timerGeneration == flushTimerGeneration else { return }
        flushTimer = nil
        guard state == .active, retryTimer == nil, let target = queue.last?.sequence else { return }
        await runFlush(targetSequence: target, oneBatchOnly: false, automatic: true)
    }

    private func runFlush(targetSequence: Int64, oneBatchOnly: Bool, automatic: Bool) async {
        if automatic && retryTimer != nil { return }
        await deliveryGate.acquire()
        if automatic && retryTimer != nil {
            await deliveryGate.release()
            return
        }
        await performFlush(targetSequence: targetSequence, oneBatchOnly: oneBatchOnly)
        await deliveryGate.release()
        scheduleFlush()
    }

    private func performFlush(targetSequence: Int64, oneBatchOnly: Bool) async {
        var sentBatches = 0
        while state != .closed {
            let stale = dropStaleEvents()
            if stale > 0 {
                emit(.init(code: .staleEvent, droppedEvents: stale, retryable: false))
            }
            let requestGeneration = generation
            guard let batch = nextBatch(targetSequence: targetSequence) else { return }
            let result = await runtime.transport.post(writeKey: config.writeKey, body: batch.body)
            if generation != requestGeneration { return }
            switch result {
            case let .response(status, retryAfter):
                switch status {
                case 202:
                    remove(batch)
                    resetRetry()
                case 413 where batch.events.count > 1:
                    resetRetry()
                    effectiveBatchSize = max(batch.events.count / 2, 1)
                    if oneBatchOnly { return }
                    continue
                case 413:
                    remove(batch)
                    resetRetry()
                    emit(.init(code: .batchRejected, droppedEvents: 1, retryable: false, status: 413))
                case 408, 429, 500...599:
                    if oneBatchOnly { return }
                    let delay = retryAfterMilliseconds(
                        retryAfter,
                        nowMilliseconds: runtime.clock.nowMilliseconds()
                    )
                    if !handleRetry(batch, delayMilliseconds: delay) { return }
                default:
                    remove(batch)
                    resetRetry()
                    emit(
                        .init(
                            code: .batchRejected,
                            droppedEvents: batch.events.count,
                            retryable: false,
                            status: status
                        )
                    )
                }
            case .networkFailure:
                if oneBatchOnly { return }
                if !handleRetry(batch, delayMilliseconds: nil) { return }
            }
            sentBatches += 1
            if oneBatchOnly || sentBatches >= 100 { return }
        }
    }

    private func handleRetry(_ batch: EventBatch, delayMilliseconds: Int?) -> Bool {
        let firstEventID = batch.events.first?.eventID
        guard let firstEventID else { return true }
        if retryEventID != firstEventID {
            retryEventID = firstEventID
            retryAttempts = 0
            retryBatch = batch
        } else if retryBatch == nil {
            retryBatch = batch
        }
        retryAttempts += 1
        if retryAttempts > maximumRetries {
            remove(batch)
            resetRetry()
            emit(.init(code: .retryExhausted, droppedEvents: batch.events.count, retryable: false))
            return true
        }
        emit(.init(code: .deliveryFailed, droppedEvents: 0, retryable: true))
        scheduleRetry(delayMilliseconds ?? runtime.jitter.delayMilliseconds(attempt: retryAttempts))
        return false
    }

    private func scheduleRetry(_ delayMilliseconds: Int) {
        flushTimer?.cancel()
        flushTimer = nil
        retryTimer?.cancel()
        retryTimerGeneration += 1
        let timerGeneration = retryTimerGeneration
        let delay = UInt64(max(0, min(delayMilliseconds, 30_000))) * 1_000_000
        retryTimer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            await self?.retryTimerFired(timerGeneration)
        }
    }

    private func retryTimerFired(_ timerGeneration: Int64) async {
        guard timerGeneration == retryTimerGeneration else { return }
        retryTimer = nil
        guard state == .active, let target = queue.last?.sequence else { return }
        await runFlush(targetSequence: target, oneBatchOnly: false, automatic: true)
    }

    private func dropStaleEvents() -> Int {
        let now = runtime.clock.nowMilliseconds()
        let retained = queue.filter {
            now - $0.occurredAtMilliseconds <= config.eventTTLMilliseconds
        }
        let dropped = queue.count - retained.count
        if dropped > 0 {
            queue = retained
            queueBytes = retained.reduce(0) { $0 + $1.serializedBytes }
            resetRetry()
        }
        return dropped
    }

    private func nextBatch(targetSequence: Int64) -> EventBatch? {
        if let retryBatch { return retryBatch }
        var selected: [QueuedEvent] = []
        var bodyBytes = "{\"events\":[]}".utf8.count
        for event in queue {
            if event.sequence > targetSequence || selected.count >= effectiveBatchSize { break }
            let candidateBytes = bodyBytes + event.serializedBytes + (selected.isEmpty ? 0 : 1)
            if candidateBytes > maxBatchBytes && !selected.isEmpty { break }
            selected.append(event)
            bodyBytes = candidateBytes
        }
        guard !selected.isEmpty else { return nil }
        let json = "{\"events\":[\(selected.map(\.serialized).joined(separator: ","))]}"
        return EventBatch(events: selected, body: Data(json.utf8))
    }

    private func remove(_ batch: EventBatch) {
        guard Array(queue.prefix(batch.events.count)).map(\.eventID) == batch.events.map(\.eventID) else {
            return
        }
        for event in batch.events {
            queueBytes -= event.serializedBytes
        }
        queue.removeFirst(batch.events.count)
    }

    private func resetRetry() {
        retryBatch = nil
        retryEventID = nil
        retryAttempts = 0
        retryTimer?.cancel()
        retryTimer = nil
        retryTimerGeneration += 1
    }

    private func cancelScheduled() {
        flushTimer?.cancel()
        flushTimer = nil
        flushTimerGeneration += 1
        retryTimer?.cancel()
        retryTimer = nil
        retryTimerGeneration += 1
    }

    private func emit(_ diagnostic: PulsepondDiagnostic) {
        config.onDiagnostic?(diagnostic)
    }
}
