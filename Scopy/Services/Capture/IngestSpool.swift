import Foundation

/// The Application Support ingest spool: envelope format, durable writes, ownership
/// validation, terminal markers, quarantine, stale-artifact sweeps and the legacy Caches
/// migration. Every function takes the spool directory explicitly and touches nothing else.
enum IngestSpool {
    enum ReadError: Error {
        /// The bytes may still exist but cannot be read now (I/O or permission failure, unreachable spool).
        case unavailable
        /// The spool directory is reachable and the artifact is gone; nothing will bring it back.
        case missing
        case invalidEnvelope
        case unsafeArtifact
    }

    /// On-disk description of one externally backed capture; the same document is read back
    /// from the pending envelope and from its terminal marker.
    struct Envelope: Codable, Sendable {
        let id: UUID
        let typeRawValue: String
        let plainText: String
        let appBundleID: String?
        let sizeBytes: Int
        let precomputedHash: String?
        let imageDataWasTIFF: Bool
        let payloadFileName: String?
        /// When the pasteboard was read; replay keeps it as the item's time. Envelopes written
        /// before this field existed decode without it.
        let capturedAt: Date?

        var type: ClipboardItemType {
            ClipboardItemType(rawValue: typeRawValue) ?? .other
        }
    }

    private static let terminalEnvelopeSuffix = ".envelope.acked"

    static let pendingEnvelopeSuffix = ".envelope.json"

    static let transientWorkPrefix = ".ingest-work-"

    private static let corruptEnvelopeSuffix = ".quarantine"

    private static let staleControlledArtifactAge: TimeInterval = 24 * 60 * 60

    private static let maxControlledArtifactsPerSweep = 256

    static func pendingEnvelopeURL(id: UUID, in ingestDirectory: URL) -> URL {
        ingestDirectory.appendingPathComponent("\(id.uuidString)\(pendingEnvelopeSuffix)")
    }

    /// Repeating a failed call with the same `id` rewrites the same files, so a capture never
    /// becomes two envelopes.
    @discardableResult
    static func persistPendingEnvelope(
        for rawData: ClipboardMonitor.RawClipboardData,
        id: UUID = UUID(),
        in ingestDirectory: URL
    ) throws -> URL {
        // The directory may have been removed since the start; without it no retry could succeed.
        try FileManager.default.createDirectory(at: ingestDirectory, withIntermediateDirectories: true)
        let payloadFileName = rawData.rawData.map { _ in "\(id.uuidString).payload" }
        var payloadURL: URL?
        var envelopeCommitted = false
        defer {
            if !envelopeCommitted, let payloadURL {
                try? FileManager.default.removeItem(at: payloadURL)
            }
        }
        if let payloadData = rawData.rawData, let payloadFileName {
            let url = ingestDirectory.appendingPathComponent(payloadFileName)
            payloadURL = url
            try StorageService.writeAtomically(payloadData, to: url.path)
        }

        let envelope = Envelope(
            id: id,
            typeRawValue: rawData.type.rawValue,
            plainText: rawData.plainText,
            appBundleID: rawData.appBundleID,
            sizeBytes: rawData.sizeBytes,
            precomputedHash: rawData.precomputedHash,
            imageDataWasTIFF: rawData.imageDataWasTIFF,
            payloadFileName: payloadFileName,
            capturedAt: rawData.capturedAt
        )

        let envelopeURL = pendingEnvelopeURL(id: id, in: ingestDirectory)
        try Self.writePendingEnvelope(envelope, to: envelopeURL)
        envelopeCommitted = true
        return envelopeURL
    }

    private static func writePendingEnvelope(_ envelope: Envelope, to url: URL) throws {
        let data = try JSONEncoder().encode(envelope)
        try StorageService.writeAtomically(data, to: url.path)
    }

    /// Only the capture time, so ordering never keeps a decoded envelope's text.
    private struct CaptureTime: Decodable {
        let capturedAt: Date?
    }

    /// Pending envelopes in capture order: the recorded capture time, or for an older envelope
    /// without one its creation date (it was renamed into place right after capture); the file
    /// name breaks ties deterministically. Throws when the directory cannot be listed, which says
    /// nothing about its contents; a directory that does not exist has none.
    static func discoverPendingEnvelopeURLs(in directory: URL) throws -> [URL] {
        let urls: [URL]
        do {
            urls = try FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.creationDateKey],
                options: [.skipsHiddenFiles]
            )
        } catch where isNoSuchFile(error) {
            return []
        }

        func captureTime(_ url: URL) -> Date {
            if let data = try? Data(contentsOf: url),
               let capturedAt = (try? JSONDecoder().decode(CaptureTime.self, from: data))?.capturedAt {
                return capturedAt
            }
            return (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
        }
        let envelopes: [(url: URL, created: Date)] = urls
            .filter { $0.lastPathComponent.hasSuffix(pendingEnvelopeSuffix) }
            .map { ($0, captureTime($0)) }
        return envelopes
            .sorted { lhs, rhs in
                if lhs.created != rhs.created { return lhs.created < rhs.created }
                return lhs.url.lastPathComponent < rhs.url.lastPathComponent
            }
            .map { $0.url }
    }

    static func validatePendingSource(_ ingest: CapturedPayload.IngestReference) throws {
        guard validateOwnedEnvelopeURL(
            ingest.envelopeURL,
            in: ingest.directory,
            suffix: pendingEnvelopeSuffix,
            requireExistingRegularFile: true
        ) == ingest.id else {
            throw ReadError.unsafeArtifact
        }
        try requireOwnedRegularFile(
            ingest.payloadURL,
            in: ingest.directory,
            expectedFileName: "\(ingest.id.uuidString).payload"
        )
    }

    static func validatePreparedFile(_ url: URL, in ingestDirectory: URL) throws {
        try requireOwnedRegularFile(url, in: ingestDirectory, expectedFileName: url.lastPathComponent)
    }

    private static func pendingPayloadURL(for envelope: Envelope, ingestDirectory: URL) -> URL? {
        guard let payloadFileName = envelope.payloadFileName else { return nil }
        guard payloadFileName == "\(envelope.id.uuidString).payload" else { return nil }
        let url = ingestDirectory.appendingPathComponent(payloadFileName)
        guard validateOwnedRegularFile(
            url,
            in: ingestDirectory,
            expectedFileName: payloadFileName
        ) else {
            return nil
        }
        return url
    }

    static func loadPendingPayload(from envelope: Envelope, ingestDirectory: URL) throws -> Data? {
        guard let name = envelope.payloadFileName else { return nil }
        guard name == "\(envelope.id.uuidString).payload" else { throw ReadError.invalidEnvelope }
        let url = ingestDirectory.appendingPathComponent(name)
        try requireOwnedRegularFile(url, in: ingestDirectory, expectedFileName: name)
        return try readData(from: url, options: [.mappedIfSafe])
    }

    static func loadValidatedEnvelope(
        from url: URL,
        ingestDirectory: URL,
        suffix: String
    ) throws -> Envelope {
        guard let pathID = validateOwnedEnvelopeURL(
            url,
            in: ingestDirectory,
            suffix: suffix,
            requireExistingRegularFile: false
        ) else {
            throw ReadError.unsafeArtifact
        }
        try requireOwnedRegularFile(url, in: ingestDirectory, expectedFileName: url.lastPathComponent)
        let data = try readData(from: url)
        let envelope: Envelope
        do {
            envelope = try JSONDecoder().decode(Envelope.self, from: data)
        } catch {
            throw ReadError.invalidEnvelope
        }
        guard envelope.id == pathID else { throw ReadError.invalidEnvelope }
        if let payloadFileName = envelope.payloadFileName,
           payloadFileName != "\(envelope.id.uuidString).payload" {
            throw ReadError.invalidEnvelope
        }
        return envelope
    }

    private static func readData(from url: URL, options: Data.ReadingOptions = []) throws -> Data {
        do {
            return try Data(contentsOf: url, options: options)
        } catch {
            throw readFailure(error, at: url)
        }
    }

    /// Only Scopy writes the spool, so a file absent from a reachable spool directory never reappears;
    /// waiting for it would block every later capture. Any other failure may recover and is retried.
    private static func readFailure(_ error: Error, at url: URL) -> ReadError {
        let directoryIsReachable = (try? url.deletingLastPathComponent().checkResourceIsReachable()) == true
        let failure: ReadError = isNoSuchFile(error) && directoryIsReachable ? .missing : .unavailable
        ScopyLog.monitor.warning(
            "Ingest artifact read failed (\(String(describing: failure), privacy: .public)): \(error.localizedDescription, privacy: .private)"
        )
        return failure
    }

    private static func isNoSuchFile(_ error: Error) -> Bool {
        let error = error as NSError
        switch (error.domain, error.code) {
        case (NSCocoaErrorDomain, NSFileNoSuchFileError), (NSCocoaErrorDomain, NSFileReadNoSuchFileError),
             (NSPOSIXErrorDomain, Int(ENOENT)):
            return true
        default:
            return (error.userInfo[NSUnderlyingErrorKey] as? Error).map(isNoSuchFile) ?? false
        }
    }

    private static func validateOwnedEnvelopeURL(
        _ url: URL,
        in ingestDirectory: URL,
        suffix: String,
        requireExistingRegularFile: Bool
    ) -> UUID? {
        let directory = ingestDirectory.standardizedFileURL
        let candidate = url.standardizedFileURL
        guard candidate.deletingLastPathComponent().path == directory.path else { return nil }
        guard candidate.lastPathComponent.hasSuffix(suffix) else { return nil }
        let idText = String(candidate.lastPathComponent.dropLast(suffix.count))
        guard let id = UUID(uuidString: idText) else { return nil }
        guard !requireExistingRegularFile || validateOwnedRegularFile(
            candidate,
            in: directory,
            expectedFileName: candidate.lastPathComponent
        ) else {
            return nil
        }
        return id
    }

    private static func validateOwnedRegularFile(
        _ url: URL,
        in directory: URL,
        expectedFileName: String
    ) -> Bool {
        (try? requireOwnedRegularFile(url, in: directory, expectedFileName: expectedFileName)) != nil
    }

    private static func requireOwnedRegularFile(
        _ url: URL,
        in directory: URL,
        expectedFileName: String
    ) throws {
        let ownedRoot = directory.standardizedFileURL
        let candidate = url.standardizedFileURL
        guard candidate.lastPathComponent == expectedFileName,
              candidate.deletingLastPathComponent().path == ownedRoot.path else {
            throw ReadError.unsafeArtifact
        }
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: candidate.path)
        } catch {
            throw readFailure(error, at: candidate)
        }
        guard let fileType = attributes[.type] as? FileAttributeType else { throw ReadError.unavailable }
        guard fileType == .typeRegular else {
            throw ReadError.unsafeArtifact
        }
        // The candidate is a regular file, so its directory decides containment; resolving the file
        // itself returns another spelling of a symlinked root when the file is removed mid-call.
        let resolvedRoot = ownedRoot.resolvingSymlinksInPath().path
        guard candidate.deletingLastPathComponent().resolvingSymlinksInPath().path == resolvedRoot else {
            throw ReadError.unsafeArtifact
        }
    }

    static func transitionEnvelopeToTerminal(
        at pendingURL: URL,
        ingestDirectory: URL
    ) -> ClipboardMonitor.TerminalIngestAcknowledgement? {
        guard let pathID = validateOwnedEnvelopeURL(
            pendingURL,
            in: ingestDirectory,
            suffix: pendingEnvelopeSuffix,
            requireExistingRegularFile: false
        ) else {
            return nil
        }
        let markerURL = ingestDirectory.appendingPathComponent(
            "\(pathID.uuidString)\(terminalEnvelopeSuffix)"
        )

        if FileManager.default.fileExists(atPath: pendingURL.path) {
            guard (try? loadValidatedEnvelope(
                from: pendingURL,
                ingestDirectory: ingestDirectory,
                suffix: pendingEnvelopeSuffix
            )) != nil else {
                return nil
            }
            if FileManager.default.fileExists(atPath: markerURL.path) {
                // An earlier acknowledgement already reached the terminal state, which owns the
                // payload. The redundant pending copy only blocks the FIFO, so remove it.
                guard (try? loadValidatedEnvelope(
                    from: markerURL,
                    ingestDirectory: ingestDirectory,
                    suffix: terminalEnvelopeSuffix
                )) != nil else {
                    return nil
                }
                do {
                    try FileManager.default.removeItem(at: pendingURL)
                } catch {
                    ScopyLog.monitor.warning(
                        "Failed to remove an already acknowledged ingest envelope: \(error.localizedDescription, privacy: .private)"
                    )
                    return nil
                }
            } else {
                do {
                    try FileManager.default.moveItem(at: pendingURL, to: markerURL)
                } catch {
                    ScopyLog.monitor.warning(
                        "Failed to transition ingest envelope to terminal state: \(error.localizedDescription, privacy: .private)"
                    )
                    return nil
                }
            }
        }

        guard let envelope = try? loadValidatedEnvelope(
            from: markerURL,
            ingestDirectory: ingestDirectory,
            suffix: terminalEnvelopeSuffix
        ) else {
            return nil
        }
        return ClipboardMonitor.TerminalIngestAcknowledgement(
            ingestID: envelope.id,
            markerURL: markerURL,
            payloadFileName: envelope.payloadFileName
        )
    }

    static func discoverTerminalAcknowledgements(
        in directory: URL,
        limit: Int,
        excluding excludedIDs: Set<UUID>
    ) -> [ClipboardMonitor.TerminalIngestAcknowledgement] {
        guard limit > 0,
              let urls = try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
              ) else {
            return []
        }
        // The file name carries the ID, so excluded markers are skipped before any read, and
        // reading stops once `limit` valid markers are found.
        var acknowledgements: [ClipboardMonitor.TerminalIngestAcknowledgement] = []
        let markers = urls
            .filter { $0.lastPathComponent.hasSuffix(terminalEnvelopeSuffix) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        for markerURL in markers {
            guard acknowledgements.count < limit else { break }
            let idText = String(markerURL.lastPathComponent.dropLast(terminalEnvelopeSuffix.count))
            guard let id = UUID(uuidString: idText), !excludedIDs.contains(id),
                  let envelope = try? loadValidatedEnvelope(
                    from: markerURL,
                    ingestDirectory: directory,
                    suffix: terminalEnvelopeSuffix
                  ) else {
                continue
            }
            acknowledgements.append(ClipboardMonitor.TerminalIngestAcknowledgement(
                ingestID: envelope.id,
                markerURL: markerURL,
                payloadFileName: envelope.payloadFileName
            ))
        }
        return acknowledgements
    }

    static func validateTerminalAcknowledgement(
        _ acknowledgement: ClipboardMonitor.TerminalIngestAcknowledgement,
        ingestDirectory: URL
    ) -> Bool {
        guard let envelope = try? loadValidatedEnvelope(
            from: acknowledgement.markerURL,
            ingestDirectory: ingestDirectory,
            suffix: terminalEnvelopeSuffix
        ) else {
            return false
        }
        return envelope.id == acknowledgement.ingestID &&
            envelope.payloadFileName == acknowledgement.payloadFileName
    }

    static func cleanupTerminalAcknowledgement(
        _ acknowledgement: ClipboardMonitor.TerminalIngestAcknowledgement,
        ingestDirectory: URL
    ) -> Bool {
        if let payloadFileName = acknowledgement.payloadFileName,
           payloadFileName == "\(acknowledgement.ingestID.uuidString).payload" {
            let payloadURL = ingestDirectory.appendingPathComponent(payloadFileName)
            if FileManager.default.fileExists(atPath: payloadURL.path) {
                guard validateOwnedRegularFile(
                    payloadURL,
                    in: ingestDirectory,
                    expectedFileName: payloadFileName
                ) else {
                    return false
                }
                do {
                    try FileManager.default.removeItem(at: payloadURL)
                } catch {
                    ScopyLog.monitor.warning(
                        "Failed to remove terminal ingest payload: \(error.localizedDescription, privacy: .private)"
                    )
                    return false
                }
                guard !FileManager.default.fileExists(atPath: payloadURL.path) else { return false }
            }
        }
        guard validateOwnedRegularFile(
            acknowledgement.markerURL,
            in: ingestDirectory,
            expectedFileName: acknowledgement.markerURL.lastPathComponent
        ) else {
            return false
        }
        BestEffortFileOps.removeItem(
            at: acknowledgement.markerURL,
            logger: ScopyLog.monitor,
            operation: "cleanupTerminalIngest.removeMarker"
        )
        return !FileManager.default.fileExists(atPath: acknowledgement.markerURL.path)
    }

    /// True means processing may continue: the owned envelope was isolated, or the URL was
    /// rejected without touching it. False leaves the FIFO head in place for an I/O retry.
    static func quarantinePendingEnvelope(
        at url: URL,
        ingestDirectory: URL
    ) -> Bool {
        guard validateOwnedEnvelopeURL(
            url,
            in: ingestDirectory,
            suffix: pendingEnvelopeSuffix,
            requireExistingRegularFile: false
        ) != nil else {
            return true // Foreign paths and malformed names are never touched.
        }
        do {
            try requireOwnedRegularFile(url, in: ingestDirectory, expectedFileName: url.lastPathComponent)
        } catch ReadError.unsafeArtifact {
            return true // In particular, do not follow or remove a symlink.
        } catch ReadError.missing {
            return true // Nothing is left to isolate.
        } catch {
            return false
        }
        var quarantineURL = ingestDirectory.appendingPathComponent(
            url.lastPathComponent + corruptEnvelopeSuffix
        )
        if FileManager.default.fileExists(atPath: quarantineURL.path) {
            // An earlier copy is already isolated and keeps the payload; a retry would block capture for good.
            quarantineURL = ingestDirectory.appendingPathComponent(
                url.lastPathComponent + "." + UUID().uuidString + corruptEnvelopeSuffix
            )
        }
        do {
            try FileManager.default.moveItem(at: url, to: quarantineURL)
            return true
        } catch {
            ScopyLog.monitor.warning(
                "Failed to quarantine corrupt ingest envelope: \(error.localizedDescription, privacy: .private)"
            )
            return false
        }
    }

    static func migrateLegacyPendingEnvelopes(
        from legacyDirectory: URL,
        to destinationDirectory: URL
    ) {
        guard legacyDirectory.standardizedFileURL.path != destinationDirectory.standardizedFileURL.path,
              let pendingURLs = try? discoverPendingEnvelopeURLs(in: legacyDirectory) else {
            return
        }
        for legacyEnvelopeURL in pendingURLs {
            guard let envelope = try? loadValidatedEnvelope(
                from: legacyEnvelopeURL,
                ingestDirectory: legacyDirectory,
                suffix: pendingEnvelopeSuffix
            ) else {
                continue
            }

            var legacyPayloadURL: URL?
            if envelope.payloadFileName != nil {
                guard let payloadURL = pendingPayloadURL(
                    for: envelope,
                    ingestDirectory: legacyDirectory
                ) else {
                    continue
                }
                legacyPayloadURL = payloadURL
                let destinationPayloadURL = destinationDirectory.appendingPathComponent(
                    payloadURL.lastPathComponent
                )
                guard copyOwnedMigrationFileIfNeeded(
                    from: payloadURL,
                    to: destinationPayloadURL,
                    destinationDirectory: destinationDirectory
                ) else {
                    continue
                }
            }

            let destinationEnvelopeURL = destinationDirectory.appendingPathComponent(
                legacyEnvelopeURL.lastPathComponent
            )
            guard copyOwnedMigrationFileIfNeeded(
                from: legacyEnvelopeURL,
                to: destinationEnvelopeURL,
                destinationDirectory: destinationDirectory
            ), (try? loadValidatedEnvelope(
                from: destinationEnvelopeURL,
                ingestDirectory: destinationDirectory,
                suffix: pendingEnvelopeSuffix
            )) != nil else {
                continue
            }

            if let legacyPayloadURL {
                try? FileManager.default.removeItem(at: legacyPayloadURL)
            }
            try? FileManager.default.removeItem(at: legacyEnvelopeURL)
        }
    }

    private static func copyOwnedMigrationFileIfNeeded(
        from sourceURL: URL,
        to destinationURL: URL,
        destinationDirectory: URL
    ) -> Bool {
        if FileManager.default.fileExists(atPath: destinationURL.path) {
            guard validateOwnedRegularFile(
                destinationURL,
                in: destinationDirectory,
                expectedFileName: destinationURL.lastPathComponent
            ) else {
                return false
            }
            return FileManager.default.contentsEqual(
                atPath: sourceURL.path,
                andPath: destinationURL.path
            )
        }

        let temporaryURL = destinationDirectory.appendingPathComponent(
            "\(transientWorkPrefix)\(UUID().uuidString).migration.tmp"
        )
        defer { try? FileManager.default.removeItem(at: temporaryURL) }
        do {
            try FileManager.default.copyItem(at: sourceURL, to: temporaryURL)
            try FileManager.default.moveItem(at: temporaryURL, to: destinationURL)
            guard validateOwnedRegularFile(
                destinationURL,
                in: destinationDirectory,
                expectedFileName: destinationURL.lastPathComponent
            ) else {
                return false
            }
            return FileManager.default.contentsEqual(
                atPath: sourceURL.path,
                andPath: destinationURL.path
            )
        } catch {
            ScopyLog.monitor.warning(
                "Failed to migrate a legacy ingest artifact: \(error.localizedDescription, privacy: .private)"
            )
            return false
        }
    }

    static func cleanupStaleControlledArtifacts(in directory: URL) {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: []
        ) else {
            return
        }
        let cutoff = Date().addingTimeInterval(-staleControlledArtifactAge)
        let names = Set(urls.map(\.lastPathComponent))
        var removed = 0
        for url in urls.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard removed < maxControlledArtifactsPerSweep else { break }
            let name = url.lastPathComponent
            let orphanPayloadID = standalonePayloadID(from: name)
            guard isControlledTransientArtifactName(name) || orphanPayloadID != nil else { continue }
            if let orphanPayloadID,
               hasEnvelopeAuthority(for: orphanPayloadID, among: names) {
                continue
            }
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]),
                  values.isRegularFile == true,
                  let modifiedAt = values.contentModificationDate,
                  modifiedAt < cutoff,
                  validateOwnedRegularFile(url, in: directory, expectedFileName: name) else {
                continue
            }
            do {
                try FileManager.default.removeItem(at: url)
                removed += 1
            } catch {
                ScopyLog.monitor.warning(
                    "Failed to remove stale ingest work artifact: \(error.localizedDescription, privacy: .private)"
                )
            }
        }
    }

    private static func isControlledTransientArtifactName(_ name: String) -> Bool {
        // A crashed `writeAtomically` leaves a hidden sibling named after its target.
        if let target = StorageService.atomicWriteTarget(ofTemporaryName: name) {
            return target.hasPrefix(transientWorkPrefix) || isControlledTransientArtifactName(target + ".tmp")
        }
        if name.hasPrefix(transientWorkPrefix) { return true }
        guard name.hasSuffix(".tmp") else { return false }
        let base = String(name.dropLast(4))
        if base.hasSuffix(".payload") {
            return UUID(uuidString: String(base.dropLast(".payload".count))) != nil
        }
        if base.hasSuffix(pendingEnvelopeSuffix) {
            return UUID(uuidString: String(base.dropLast(pendingEnvelopeSuffix.count))) != nil
        }
        return false
    }

    private static func standalonePayloadID(from name: String) -> UUID? {
        guard name.hasSuffix(".payload") else { return nil }
        return UUID(uuidString: String(name.dropLast(".payload".count)))
    }

    /// A pending, terminal, or quarantined envelope remains the conservative authority for its
    /// payload. Quarantine keeps the pending name plus `.quarantine`, or plus a unique infix when
    /// an earlier copy was already isolated. Only an aged UUID payload with no such sibling is an
    /// owned crash orphan.
    private static func hasEnvelopeAuthority(for id: UUID, among names: Set<String>) -> Bool {
        let pendingName = id.uuidString + pendingEnvelopeSuffix
        if names.contains(pendingName) || names.contains(id.uuidString + terminalEnvelopeSuffix) {
            return true
        }
        return names.contains { $0.hasPrefix(pendingName) && $0.hasSuffix(corruptEnvelopeSuffix) }
    }
}
