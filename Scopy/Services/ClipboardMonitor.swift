import AppKit
import Foundation

/// Polls the system pasteboard, records Scopy's own writes as the capture baseline, and feeds
/// every capture through one serial ingest FIFO into `contentStream`. Reading, type decisions,
/// text extraction, the durable spool, and envelope processing live in `Services/Capture`.
@MainActor
public final class ClipboardMonitor {

    // MARK: - Types

    private struct SendableTimer: @unchecked Sendable {
        let timer: Timer
    }

    private final class TimerBox: @unchecked Sendable {
        private let lock = NSLock()
        private var timer: Timer?

        func set(_ timer: Timer?) {
            lock.lock()
            defer { lock.unlock() }
            self.timer = timer
        }

        func take() -> Timer? {
            lock.lock()
            defer { lock.unlock() }
            let value = timer
            timer = nil
            return value
        }
    }

    public struct ClipboardContent: Sendable {
        public let type: ClipboardItemType
        public let plainText: String
        public let payload: CapturedPayload
        public let note: String?
        public let appBundleID: String?
        public let contentHash: String
        public let sizeBytes: Int
        public let fileSizeBytes: Int?
        /// When the pasteboard was read, however much later the content is stored; nil means now.
        public let capturedAt: Date?

        public init(
            type: ClipboardItemType,
            plainText: String,
            payload: CapturedPayload,
            note: String? = nil,
            appBundleID: String?,
            contentHash: String,
            sizeBytes: Int,
            fileSizeBytes: Int? = nil,
            capturedAt: Date? = nil
        ) {
            self.type = type
            self.plainText = plainText
            self.payload = payload
            self.note = note
            self.appBundleID = appBundleID
            self.contentHash = contentHash
            self.sizeBytes = sizeBytes
            self.fileSizeBytes = fileSizeBytes
            self.capturedAt = capturedAt
        }

        public var rawData: Data? {
            guard case .data(let data) = payload.storage else { return nil }
            return data
        }

        public var isEmpty: Bool {
            switch payload.storage {
            case .none:
                return plainText.isEmpty
            case .data(let data):
                return plainText.isEmpty && data.isEmpty
            case .file:
                return false
            }
        }
    }

    /// One pasteboard change as read on the main actor. Hashing happens later: inline for small
    /// text, in envelope processing off the main actor for images and large payloads.
    struct RawClipboardData: Sendable {
        let type: ClipboardItemType
        let plainText: String
        let rawData: Data?
        let appBundleID: String?
        let sizeBytes: Int
        let precomputedHash: String?  // A hash decided at read time overrides the content-hash policy.
        let imageDataWasTIFF: Bool
        let capturedAt: Date

        init(
            type: ClipboardItemType,
            plainText: String,
            rawData: Data?,
            appBundleID: String?,
            sizeBytes: Int,
            precomputedHash: String? = nil,
            imageDataWasTIFF: Bool = false,
            capturedAt: Date = Date()
        ) {
            self.type = type
            self.plainText = plainText
            self.rawData = rawData
            self.appBundleID = appBundleID
            self.sizeBytes = sizeBytes
            self.precomputedHash = precomputedHash
            self.imageDataWasTIFF = imageDataWasTIFF
            self.capturedAt = capturedAt
        }
    }

    /// One entry of the serial ingest FIFO. Small captures are ready immediately; large ones
    /// are durable envelopes processed off the main actor in queue order.
    private enum IngestJob: Sendable {
        case ready(ClipboardContent, sessionID: UInt64)
        case envelope(DurableCapture, sessionID: UInt64)
        /// Starts the session's replay when no capture follows.
        case replay(sessionID: UInt64)

        var sessionID: UInt64 {
            switch self {
            case .ready(_, let sessionID), .envelope(_, let sessionID), .replay(let sessionID): sessionID
            }
        }
    }

    /// A capture whose envelope belongs at `envelopeURL`. `unpersisted` keeps the extracted content
    /// while that envelope could not be written; the worker writes it when its turn comes.
    private struct DurableCapture: Sendable {
        let id: UUID
        let envelopeURL: URL
        var unpersisted: RawClipboardData?

        var unpersistedBytes: Int {
            guard let unpersisted else { return 0 }
            return unpersisted.plainText.utf8.count + (unpersisted.rawData?.count ?? 0)
        }
    }

    /// What the monitor knows about waiting captures. The backend adds the state of the database.
    struct CaptureStatus: Equatable, Sendable {
        var blockReason: CaptureBlock.Reason?
        /// A pasteboard change was left unread because too much is waiting already.
        var isPaused = false
    }

    public struct TerminalIngestAcknowledgement: Sendable {
        public let ingestID: UUID
        let markerURL: URL
        let payloadFileName: String?
    }

    public enum IngestAcknowledgementOutcome: Sendable {
        case terminal(TerminalIngestAcknowledgement)
        case rejected
    }

    // MARK: - Properties

    private let pasteboard: NSPasteboard
    private let writer: PasteboardWriter

    nonisolated private let timerBox: TimerBox

    /// The last changeCount that was handled: captured, found empty, or written by Scopy itself.
    private var handledChangeCount: Int = 0

    /// Incremented by every Scopy pasteboard write, so a capture that suspended across one does
    /// not move the baseline back to the pre-write changeCount.
    private var ownWriteGeneration: UInt64 = 0

    private var isMonitoring = false

    private var monitoringSessionID: UInt64 = 0

    private var isCheckingClipboard = false
    private var captureDrained: CheckedContinuation<Void, Never>?
    private var ingestWorkerTask: Task<Void, Never>?
    private var shutdownTask: Task<Void, Never>?

    /// The changeCount whose last read found no types. A second empty read at the same count
    /// settles it, so a pasteboard left cleared is not reread on every poll.
    private var noTypesChangeCount: Int?

    /// Serial, bounded FIFO shared by small and large captures, so history order follows
    /// capture order and a full queue applies backpressure to polling.
    private let ingestJobs: AsyncBoundedQueue<IngestJob>
    /// Captures handed to the FIFO whose processing has not ended, and the bytes among them that
    /// exist only in memory. Polling reads no further change once either reaches its limit.
    private var pendingCaptureCount = 0
    private var unpersistedBytes = 0

    private var activeEnvelopeWork: Task<IngestEnvelopeProcessor.Outcome, Never>?
    private var retryWait: Task<Void, Never>?
    /// The session whose envelopes from earlier sessions were already looked up.
    private var replayedSessionID: UInt64?

    private var trackedPendingEnvelopePaths = Set<String>()

    private(set) var captureStatus = CaptureStatus()
    private var captureStatusRevision: UInt64 = 0
    var onCaptureStatusChanged: (@MainActor @Sendable (CaptureStatus, UInt64) -> Void)?

    /// Test injection: delay applied before each envelope is processed.
    var ingestProcessingDelay: Duration = .zero

    #if DEBUG
    var beforeDurablePersistenceForTesting: (@Sendable () async -> Void)?
    var isShuttingDownForTesting: Bool { shutdownTask != nil }
    var handledChangeCountForTesting: Int { handledChangeCount }
    #endif

    private let contentQueue: AsyncBoundedQueue<ClipboardContent>

    public let contentStream: AsyncStream<ClipboardContent>

    nonisolated private let ingestSpoolDirectory: URL

    /// User-selected idle cadence. Explicit timer overrides (e.g. service clients) stay fixed.
    public private(set) var pollingInterval: TimeInterval = 0.5
    private let adaptivePolling: Bool
    /// Intervals slower than the standard 500 ms are an explicit power-saving choice.
    private var usesRapidDetection: Bool {
        adaptivePolling && pollingInterval > Self.rapidInterval && pollingInterval <= 0.5
    }
    private static let rapidInterval: TimeInterval = 0.1
    private static let burstDuration: TimeInterval = 10
    private var rapidUntil: TimeInterval = 0
    private var lastPoll: TimeInterval = 0

    // MARK: - Lifecycle

    public convenience init(
        pasteboard: NSPasteboard = .general,
        pollingInterval: TimeInterval? = nil,
        ingestSpoolDirectory: URL? = nil,
        legacyIngestSpoolDirectory: URL? = nil
    ) {
        self.init(
            pasteboard: pasteboard,
            pollingInterval: pollingInterval,
            ingestSpoolDirectory: ingestSpoolDirectory,
            legacyIngestSpoolDirectory: legacyIngestSpoolDirectory,
            spoolAlreadyPrepared: false
        )
    }

    init(
        pasteboard: NSPasteboard,
        pollingInterval: TimeInterval?,
        ingestSpoolDirectory: URL?,
        legacyIngestSpoolDirectory: URL?,
        spoolAlreadyPrepared: Bool,
        adaptivePolling: Bool = false
    ) {
        self.adaptivePolling = adaptivePolling
        self.pasteboard = pasteboard
        self.writer = PasteboardWriter(pasteboard: pasteboard)
        self.timerBox = TimerBox()
        if let pollingInterval {
            self.pollingInterval = max(0.1, min(5.0, pollingInterval))
        }

        let ingestDir: URL
        let legacyIngestDir: URL?
        if let ingestSpoolDirectory {
            ingestDir = ingestSpoolDirectory
            legacyIngestDir = legacyIngestSpoolDirectory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? {
                ScopyLog.monitor.warning("Failed to resolve Application Support; falling back to temporary directory")
                return FileManager.default.temporaryDirectory
            }()
            ingestDir = appSupport
                .appendingPathComponent("Scopy", isDirectory: true)
                .appendingPathComponent("ingest", isDirectory: true)

            legacyIngestDir = legacyIngestSpoolDirectory ?? Self.defaultLegacyIngestSpoolDirectory()
        }
        self.ingestSpoolDirectory = ingestDir
        if !spoolAlreadyPrepared {
            Self.prepareIngestSpoolDirectory(
                ingestDir,
                legacyDirectory: legacyIngestDir
            )
        }

        let queue = AsyncBoundedQueue<ClipboardContent>(capacity: ScopyThresholds.monitorContentStreamMaxBufferedItems)
        self.contentQueue = queue
        self.contentStream = AsyncStream(unfolding: { await queue.dequeue() })
        let jobs = AsyncBoundedQueue<IngestJob>(capacity: ScopyThresholds.ingestMaxPendingItems)
        self.ingestJobs = jobs
        self.handledChangeCount = pasteboard.changeCount
        // One worker drains the FIFO for the monitor's lifetime; shutdown joins it before the
        // backend releases the spool's storage-root lock.
        ingestWorkerTask = Task { [weak self] in
            while let job = await jobs.dequeue() {
                guard let self else { return }
                await self.process(job)
            }
        }
    }

    nonisolated static func defaultLegacyIngestSpoolDirectory() -> URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Scopy", isDirectory: true)
            .appendingPathComponent("ingest", isDirectory: true)
    }

    /// Performs potentially large legacy copies and artifact enumeration outside the monitor's
    /// main-actor lifecycle in production. The public initializer keeps a synchronous fallback for
    /// standalone callers that cannot participate in ClipboardBackend startup orchestration.
    nonisolated static func prepareIngestSpoolDirectory(
        _ ingestDirectory: URL,
        legacyDirectory: URL?
    ) {
        do {
            try FileManager.default.createDirectory(
                at: ingestDirectory,
                withIntermediateDirectories: true
            )
        } catch {
            ScopyLog.monitor.warning(
                "Failed to create ingest spool directory: \(error.localizedDescription, privacy: .private)"
            )
        }
        if let legacyDirectory {
            IngestSpool.migrateLegacyPendingEnvelopes(from: legacyDirectory, to: ingestDirectory)
        }
        IngestSpool.cleanupStaleControlledArtifacts(in: ingestDirectory)
    }

    deinit {
        ingestWorkerTask?.cancel()
        Task { [contentQueue, ingestJobs] in
            await ingestJobs.finish()
            await contentQueue.finish()
        }

        // Ensure the RunLoop timer is invalidated even if `stopMonitoring()` was not called.
        if let timer = timerBox.take() {
            let sendableTimer = SendableTimer(timer: timer)
            DispatchQueue.main.async {
                sendableTimer.timer.invalidate()
            }
        }
    }

    public func startMonitoring() {
        // The timer is added to the main run loop; started elsewhere it would never fire.
        assert(Thread.isMainThread, "startMonitoring must be called on main thread")

        guard !isMonitoring, shutdownTask == nil else { return }
        isMonitoring = true
        monitoringSessionID &+= 1
        handledChangeCount = pasteboard.changeCount
        lastPoll = ProcessInfo.processInfo.systemUptime
        rapidUntil = lastPoll + Self.burstDuration
        let sessionID = monitoringSessionID
        Task { await ingestJobs.enqueue(.replay(sessionID: sessionID)) }
        installMonitoringTimer()
    }

    public func stopMonitoring() {
        guard isMonitoring else { return }
        // The worker skips jobs of an ended session; their envelopes stay on disk and replay on the
        // next start, which itself begins at the then current changeCount.
        isMonitoring = false
        monitoringSessionID &+= 1

        if let timer = timerBox.take() {
            timer.invalidate()
        }
        activeEnvelopeWork?.cancel()
        retryWait?.cancel()
        trackedPendingEnvelopePaths.removeAll()
        updateCaptureStatus(CaptureStatus())
        publishIngestSnapshot()
    }

    /// Permanently closes this monitor and waits for every task that can touch its spool.
    /// `stopMonitoring` alone only pauses polling so the same monitor can be started again.
    ///
    /// Captures already read still reach `contentStream` when they exist only in memory; those with
    /// an envelope stay on disk for the next start.
    func stopAndWait() async {
        if let shutdownTask {
            await shutdownTask.value
            return
        }
        timerBox.take()?.invalidate()
        activeEnvelopeWork?.cancel()
        retryWait?.cancel()
        let task = Task {
            if isCheckingClipboard {
                await withCheckedContinuation { captureDrained = $0 }
            }
            await ingestJobs.finish()
            await ingestWorkerTask?.value
            ingestWorkerTask = nil
            await contentQueue.finish()
            stopMonitoring()
        }
        shutdownTask = task
        await task.value
    }

    public func setPollingInterval(_ interval: TimeInterval) {
        pollingInterval = max(0.1, min(5.0, interval)) // Clamp between 100ms and 5s
        if isMonitoring, shutdownTask == nil {
            installMonitoringTimer()
        }
    }

    // MARK: - Polling And Baseline

    func checkClipboard() async {
        guard isMonitoring, shutdownTask == nil else { return }
        guard !isCheckingClipboard else { return }
        let sessionID = monitoringSessionID
        isCheckingClipboard = true
        defer {
            isCheckingClipboard = false
            captureDrained?.resume()
            captureDrained = nil
        }

        let currentChangeCount = pasteboard.changeCount
        let previousChangeCount = handledChangeCount

        guard currentChangeCount != previousChangeCount else { return }
        guard hasRoomForCapture else {
            // Everything already read is kept; this change is read once something is saved.
            updateCaptureStatus(CaptureStatus(blockReason: captureStatus.blockReason, isPaused: true))
            return
        }
        rapidUntil = ProcessInfo.processInfo.systemUptime + Self.burstDuration
        let generation = ownWriteGeneration
        let delta = currentChangeCount - previousChangeCount
        if delta > 1 {
            ScopyLog.monitor.debug("Pasteboard changeCount jumped by \(delta) (prev=\(previousChangeCount), current=\(currentChangeCount))")
            Task {
                await ClipboardIngestMetrics.shared.recordChangeDelta(delta)
            }
        }

        // Read this change's representations on the main actor.
        let extractStart = ProcessInfo.processInfo.systemUptime
        let rawData: RawClipboardData
        switch await PasteboardReadSession(pasteboard: pasteboard, changeCount: currentChangeCount).read() {
        case .changedDuringRead:
            return
        case .noTypes:
            guard noTypesChangeCount == currentChangeCount else {
                noTypesChangeCount = currentChangeCount
                return
            }
            settle(currentChangeCount, ownWriteGeneration: generation, sessionID: sessionID)
            return
        case .nothing:
            // Empty or unsupported content is evaluated once instead of being reread every poll.
            settle(currentChangeCount, ownWriteGeneration: generation, sessionID: sessionID)
            return
        case .content(let extracted):
            rawData = extracted
        }
        let extractMs = (ProcessInfo.processInfo.systemUptime - extractStart) * 1000
        let extractSummary = "\(rawData.type.rawValue) \(rawData.sizeBytes) bytes, main-thread wait \(Int(extractMs)) ms"
        ScopyLog.monitor.debug("Capture extract \(extractSummary, privacy: .public)")

        // Skip empty content
        guard !rawData.plainText.isEmpty || (rawData.rawData != nil && !rawData.rawData!.isEmpty) else {
            settle(currentChangeCount, ownWriteGeneration: generation, sessionID: sessionID)
            return
        }

        // Images always take the durable envelope path so their SHA-256 runs off the main
        // actor; other content does so from the durable-envelope size up. Everything smaller
        // is hashed inline and queued directly.
        if rawData.type == .image || rawData.sizeBytes >= ScopyThresholds.ingestDurableEnvelopeBytes {
            await submitDurableCapture(rawData, sessionID: sessionID)
            settle(currentChangeCount, ownWriteGeneration: generation, sessionID: sessionID)
            return
        }

        // Small non-image content: hash inline, then queue behind any earlier large capture.
        let hash = CapturePolicy.contentHash(
            type: rawData.type,
            plainText: rawData.plainText,
            payloadData: rawData.rawData,
            precomputedHash: rawData.precomputedHash
        )
        let content = ClipboardContent(
            type: rawData.type,
            plainText: rawData.plainText,
            payload: rawData.rawData.map(CapturedPayload.data) ?? .none,
            appBundleID: rawData.appBundleID,
            contentHash: hash,
            sizeBytes: rawData.sizeBytes,
            capturedAt: rawData.capturedAt
        )
        guard isCurrentSession(sessionID) else { return }
        await enqueueCapture(.ready(content, sessionID: sessionID))
        settle(currentChangeCount, ownWriteGeneration: generation, sessionID: sessionID)
    }

    /// Advances the baseline to a handled changeCount unless a Scopy write or a stop/start
    /// happened meanwhile; those already own a newer baseline that must not move back.
    private func settle(_ changeCount: Int, ownWriteGeneration generation: UInt64, sessionID: UInt64) {
        guard sessionID == monitoringSessionID, generation == ownWriteGeneration else { return }
        handledChangeCount = changeCount
    }

    /// Called once per Scopy pasteboard write after its representations are written, whether or
    /// not all of them succeeded, so polling never recaptures Scopy's own write.
    private func recordOwnWrite() {
        handledChangeCount = pasteboard.changeCount
        ownWriteGeneration &+= 1
    }

    private func installMonitoringTimer() {
        if let timer = timerBox.take() {
            timer.invalidate()
        }

        let interval = usesRapidDetection ? Self.rapidInterval : pollingInterval
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isMonitoring else { return }
                if self.usesRapidDetection {
                    let now = ProcessInfo.processInfo.systemUptime
                    guard self.shouldPoll(at: now, recentInput: {
                        // Elapsed time only. Never observe key codes, modifiers or event payloads.
                        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown) < 1 ||
                            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDown) < 1
                    }) else { return }
                }
                await self.checkClipboard()
            }
        }
        timer.tolerance = interval / 10
        RunLoop.main.add(timer, forMode: .common)
        timerBox.set(timer)
    }

    /// Notice the first copy after an idle spell, before a second one can overwrite it.
    /// A timer tick during idle normally skips the cross-process pasteboard read entirely.
    func shouldPoll(at now: TimeInterval, recentInput: () -> Bool) -> Bool {
        if now >= rapidUntil {
            if recentInput() {
                rapidUntil = now + Self.burstDuration
            } else if now - lastPoll + 0.01 < pollingInterval {
                return false
            }
        }
        lastPoll = now
        return true
    }

    // MARK: - Ingest Orchestration

    private var hasRoomForCapture: Bool {
        pendingCaptureCount < ScopyThresholds.ingestMaxPendingItems
            && unpersistedBytes < ScopyThresholds.ingestMaxUnpersistedBytes
    }

    private func isCurrentSession(_ sessionID: UInt64) -> Bool {
        isMonitoring && monitoringSessionID == sessionID
    }

    private func enqueueCapture(_ job: IngestJob) async {
        pendingCaptureCount += 1
        if await !ingestJobs.enqueue(job) { pendingCaptureCount -= 1 }
    }

    /// Writes the durable envelope off the main actor, then queues it behind earlier captures.
    /// When it cannot be written, the content itself is queued and the worker retries in order.
    private func submitDurableCapture(_ rawData: RawClipboardData, sessionID: UInt64) async {
        let id = UUID()
        let envelopeURL = IngestSpool.pendingEnvelopeURL(id: id, in: ingestSpoolDirectory)
        // Tracked before the file exists, so a replay scan never takes it for an earlier session's.
        trackedPendingEnvelopePaths.insert(envelopeURL.path)
        var capture = DurableCapture(id: id, envelopeURL: envelopeURL, unpersisted: rawData)
        if await persist(rawData, id: id) { capture.unpersisted = nil }

        // A completed envelope is durable. If monitoring stopped while the write was in flight,
        // leave it on disk for the next replay instead of queueing it in a stopped session.
        guard isCurrentSession(sessionID) else { return }
        if trackedPendingEnvelopePaths.count > ScopyThresholds.ingestMaxPendingItems {
            Task {
                await ClipboardIngestMetrics.shared.recordSoftLimitHit()
            }
        }
        publishIngestSnapshot()
        unpersistedBytes += capture.unpersistedBytes
        await enqueueCapture(.envelope(capture, sessionID: sessionID))
    }

    private func persist(_ rawData: RawClipboardData, id: UUID) async -> Bool {
        let ingestDirectory = ingestSpoolDirectory
        #if DEBUG
        let beforePersistence = beforeDurablePersistenceForTesting
        #endif
        do {
            try await Task.detached(priority: .userInitiated) {
                #if DEBUG
                await beforePersistence?()
                #endif
                _ = try IngestSpool.persistPendingEnvelope(for: rawData, id: id, in: ingestDirectory)
            }.value
        } catch {
            ScopyLog.monitor.error(
                "Failed to persist ingest envelope; keeping it in memory: \(error.localizedDescription, privacy: .private)"
            )
            return false
        }
        await ClipboardIngestMetrics.shared.recordPersistedEnvelope()
        return true
    }

    private func process(_ job: IngestJob) async {
        if isCurrentSession(job.sessionID), replayedSessionID != job.sessionID {
            replayedSessionID = job.sessionID
            await replayEnvelopesFromDisk(sessionID: job.sessionID)
        }
        switch job {
        case .replay:
            return
        case .ready(let content, let sessionID):
            // Nothing else holds this content, so a shutdown still hands it to the consumer.
            if isCurrentSession(sessionID) { await contentQueue.enqueue(content) }
        case .envelope(let capture, let sessionID):
            let isPersisted = await persistIfNeeded(capture, sessionID: sessionID)
            unpersistedBytes -= capture.unpersistedBytes
            if isPersisted { await processEnvelope(at: capture.envelopeURL, sessionID: sessionID) }
        }
        pendingCaptureCount -= 1
        if captureStatus.isPaused, hasRoomForCapture {
            updateCaptureStatus(CaptureStatus(blockReason: captureStatus.blockReason))
        }
    }

    /// Waits before another attempt. Stopping ends the wait early.
    private func waitToRetry(_ delay: Duration) async {
        guard shutdownTask == nil else { return }
        let wait = Task { _ = try? await Task.sleep(for: delay) }
        retryWait = wait
        await wait.value
        retryWait = nil
    }

    /// Returns true once the capture is on disk. A shutdown leaves time for one last attempt.
    private func persistIfNeeded(_ capture: DurableCapture, sessionID: UInt64) async -> Bool {
        guard let rawData = capture.unpersisted else { return true }
        var backoff = RetryBackoff()
        while isCurrentSession(sessionID) {
            let isLastAttempt = shutdownTask != nil
            if await persist(rawData, id: capture.id) {
                setBlockReason(nil)
                return true
            }
            guard !isLastAttempt else {
                ScopyLog.monitor.error("Quitting with a capture that could not be written to disk")
                return false
            }
            setBlockReason(.unwritableStorage)
            await waitToRetry(backoff.next())
        }
        return false
    }

    private func processEnvelope(at envelopeURL: URL, sessionID: UInt64) async {
        // Retain the FIFO head across read failures, so later captures cannot overtake it.
        var backoff = RetryBackoff()
        while isCurrentSession(sessionID), shutdownTask == nil {
            let ingestDirectory = ingestSpoolDirectory
            let processingDelay = ingestProcessingDelay
            let work = Task.detached(priority: .userInitiated) {
                await IngestEnvelopeProcessor.buildContent(
                    from: envelopeURL,
                    ingestDirectory: ingestDirectory,
                    delay: processingDelay
                )
            }
            activeEnvelopeWork = work
            publishIngestSnapshot()
            let result = await work.value
            activeEnvelopeWork = nil
            publishIngestSnapshot()

            // Check every outcome, including invalid data, before touching any artifact.
            guard isCurrentSession(sessionID), shutdownTask == nil else { return }
            switch result {
            case .cancelled:
                return
            case .content(let content):
                setBlockReason(nil)
                await contentQueue.enqueue(content)
                return
            case .invalid:
                if IngestSpool.quarantinePendingEnvelope(at: envelopeURL, ingestDirectory: ingestDirectory) {
                    ScopyLog.monitor.warning("Rejected invalid ingest envelope; owned source bytes retained")
                    trackedPendingEnvelopePaths.remove(envelopeURL.path)
                    setBlockReason(nil)
                    publishIngestSnapshot()
                    return
                }
            case .unavailable:
                break
            }
            setBlockReason(.unreadableItem)
            await waitToRetry(backoff.next())
        }
    }

    /// Runs before the session's first job, so new captures wait behind the envelopes it finds.
    private func replayEnvelopesFromDisk(sessionID: UInt64) async {
        let ingestDirectory = ingestSpoolDirectory
        var backoff = RetryBackoff()
        var discovered: [URL]?
        while discovered == nil {
            guard isCurrentSession(sessionID), shutdownTask == nil else { return }
            do {
                discovered = try await Task.detached(priority: .userInitiated) {
                    try IngestSpool.discoverPendingEnvelopeURLs(in: ingestDirectory)
                }.value
            } catch {
                ScopyLog.monitor.warning(
                    "Failed to list the ingest spool: \(error.localizedDescription, privacy: .private)"
                )
                setBlockReason(.unreadableItem)
                await waitToRetry(backoff.next())
            }
        }
        guard isCurrentSession(sessionID) else { return }
        setBlockReason(nil)
        let replayed = (discovered ?? []).filter { trackedPendingEnvelopePaths.insert($0.path).inserted }
        guard !replayed.isEmpty else { return }
        publishIngestSnapshot()
        await ClipboardIngestMetrics.shared.recordReplay(count: replayed.count)
        for envelopeURL in replayed {
            await processEnvelope(at: envelopeURL, sessionID: sessionID)
        }
    }

    private func setBlockReason(_ reason: CaptureBlock.Reason?) {
        updateCaptureStatus(CaptureStatus(blockReason: reason, isPaused: captureStatus.isPaused))
    }

    private func updateCaptureStatus(_ status: CaptureStatus) {
        guard status != captureStatus else { return }
        captureStatus = status
        captureStatusRevision &+= 1
        let reason = status.blockReason.map(String.init(describing:)) ?? "none"
        ScopyLog.monitor.notice("Capture blocked: \(reason, privacy: .public), paused: \(status.isPaused, privacy: .public)")
        onCaptureStatusChanged?(status, captureStatusRevision)
    }

    private func publishIngestSnapshot() {
        let activeCount = activeEnvelopeWork == nil ? 0 : 1
        let persistedCount = trackedPendingEnvelopePaths.count
        let pendingCount = max(0, persistedCount - activeCount)
        Task {
            await ClipboardIngestMetrics.shared.updateQueueSnapshot(
                pendingCount: pendingCount,
                activeCount: activeCount,
                persistedCount: persistedCount
            )
        }
    }

    @discardableResult
    public func acknowledgeIngestEnvelope(at url: URL) -> IngestAcknowledgementOutcome {
        guard let acknowledgement = IngestSpool.transitionEnvelopeToTerminal(
            at: url,
            ingestDirectory: ingestSpoolDirectory
        ) else {
            return .rejected
        }

        trackedPendingEnvelopePaths.remove(url.path)
        publishIngestSnapshot()
        Task {
            await ClipboardIngestMetrics.shared.recordAcknowledgedEnvelope()
        }
        return .terminal(acknowledgement)
    }

    /// Reads the spool directory; callable off the main actor so startup recovery never blocks it.
    nonisolated public func pendingTerminalIngestAcknowledgements(
        limit: Int = 256,
        excluding excludedIDs: Set<UUID> = []
    ) -> [TerminalIngestAcknowledgement] {
        IngestSpool.discoverTerminalAcknowledgements(
            in: ingestSpoolDirectory,
            limit: max(0, limit),
            excluding: excludedIDs
        )
    }

    @discardableResult
    nonisolated public func completeTerminalIngestAcknowledgement(
        _ acknowledgement: TerminalIngestAcknowledgement
    ) -> Bool {
        guard IngestSpool.validateTerminalAcknowledgement(
            acknowledgement,
            ingestDirectory: ingestSpoolDirectory
        ) else {
            return false
        }
        return IngestSpool.cleanupTerminalAcknowledgement(
            acknowledgement,
            ingestDirectory: ingestSpoolDirectory
        )
    }

    // MARK: - Pasteboard Writes

    /// Every write goes through PasteboardWriter and is then recorded as the capture baseline,
    /// so polling never recaptures Scopy's own write.
    public func copyToClipboard(text: String) throws {
        defer { recordOwnWrite() }
        try writer.write(text: text)
    }

    public func copyToClipboard(
        data: Data,
        type: NSPasteboard.PasteboardType,
        imageWriteMode: ImagePasteboardWriteMode = .standard
    ) throws {
        defer { recordOwnWrite() }
        try writer.write(data: data, type: type, imageWriteMode: imageWriteMode)
    }

    public func copyToClipboard(
        imageData data: Data,
        fileURL: URL,
        imageWriteMode: ImagePasteboardWriteMode = .standard
    ) throws {
        defer { recordOwnWrite() }
        try writer.write(imageData: data, fileURL: fileURL, imageWriteMode: imageWriteMode)
    }

    public func copyToClipboard(text: String, data: Data, type: NSPasteboard.PasteboardType) throws {
        defer { recordOwnWrite() }
        try writer.write(text: text, data: data, type: type)
    }

    public func copyToClipboard(fileURLs: [URL]) throws {
        defer { recordOwnWrite() }
        try writer.write(fileURLs: fileURLs)
    }
}
