import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Bounded Open Graph fetcher. This is the only networking in the link-enrichment path;
/// the renderer itself never fetches. Every request is cookie-less, size-capped, and
/// checked against current public HTTP(S) DNS answers; imagery is downscaled into data
/// URIs that fit the strict v2 data-image limits.
public struct LinkEnrichmentFetcher: Sendable {
    static let maximumHTMLBytes = 512 * 1_024
    static let maximumImageBytes = 8 * 1_024 * 1_024
    static let maximumThumbnailPixel = 576
    static let maximumFaviconPixel = 64
    static let maximumEncodedThumbnailBytes = 192 * 1_024
    static let maximumEncodedFaviconBytes = 32 * 1_024
    static let totalDecodedImageBudget = 480 * 1_024

    typealias HostResolver = @Sendable (String) -> [String]?

    private let sessionBox: LinkEnrichmentSessionBox
    private let hostResolver: HostResolver

    public init(requestTimeout: TimeInterval = 6, resourceTimeout: TimeInterval = 12) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = requestTimeout
        configuration.timeoutIntervalForResource = resourceTimeout
        configuration.httpAdditionalHeaders = [
            "User-Agent": "Scopy/LinkPreview (+https://github.com/Suehn/Scopy)"
        ]
        self.init(configuration: configuration) { host in
            Self.resolveHostAddresses(host)
        }
    }

    init(configuration: URLSessionConfiguration, hostResolver: @escaping HostResolver) {
        self.hostResolver = hostResolver
        let delegate = LinkEnrichmentSessionDelegate(
            isAllowedRedirect: { url in Self.isPublicURL(url, hostResolver: hostResolver) },
            isAllowedRemoteAddress: { address, isProxyConnection in
                Self.isAllowedRemoteAddress(address, isProxyConnection: isProxyConnection)
            }
        )
        self.sessionBox = LinkEnrichmentSessionBox(configuration: configuration, delegate: delegate)
    }

    #if DEBUG
    func setNextTaskCompletionGateForTesting(_ gate: @escaping @Sendable () -> Void) {
        sessionBox.delegate.setNextTaskCompletionGateForTesting(gate)
    }
    #endif

    public func enrich(urls: [String]) async -> [String: LinkEnrichmentEntry] {
        var entries: [String: LinkEnrichmentEntry] = [:]
        var decodedBudget = Self.totalDecodedImageBudget
        await withTaskGroup(of: (String, PageMetadata?).self) { group in
            var active = 0
            var iterator = urls.makeIterator()
            @discardableResult
            func startNext() -> Bool {
                guard !Task.isCancelled, let url = iterator.next() else { return false }
                active += 1
                group.addTask { (url, await fetchMetadata(urlString: url)) }
                return true
            }
            while active < 3 && startNext() {}
            for await (url, metadata) in group {
                active -= 1
                guard !Task.isCancelled else {
                    group.cancelAll()
                    break
                }
                startNext()
                guard let metadata else { continue }
                var entry = LinkEnrichmentEntry(title: metadata.title)
                entry.source = metadata.siteName
                entry.date = metadata.publishedDate
                entry.snippet = metadata.description
                if let imageURL = metadata.imageURL,
                   let encoded = await fetchDataImage(
                       urlString: imageURL,
                       maxPixel: Self.maximumThumbnailPixel,
                       encodedCap: Self.maximumEncodedThumbnailBytes,
                       type: .jpeg
                   ), encoded.bytes.count <= decodedBudget {
                    decodedBudget -= encoded.bytes.count
                    entry.image = encoded.dataURI
                }
                if let faviconURL = metadata.faviconURL,
                   let encoded = await fetchDataImage(
                       urlString: faviconURL,
                       maxPixel: Self.maximumFaviconPixel,
                       encodedCap: Self.maximumEncodedFaviconBytes,
                       type: .png
                   ), encoded.bytes.count <= decodedBudget {
                    decodedBudget -= encoded.bytes.count
                    entry.favicon = encoded.dataURI
                }
                entries[url] = entry
            }
        }
        return entries
    }

    /// Only a canonical origin is accepted; no article path, query, or credentials are sent.
    func fetchFavicon(origin: URL) async -> Data? {
        guard origin.path == "/", origin.query == nil, origin.fragment == nil,
              origin.user == nil, origin.password == nil else { return nil }
        // Most sites serve /favicon.ico; the homepage (up to 512 KB) is fetched only when it does not.
        if let png = await faviconPNG(origin.appendingPathComponent("favicon.ico").absoluteString) { return png }
        guard !Task.isCancelled,
              let url = await validatedPublicURL(origin.absoluteString),
              let (data, response) = try? await sessionBox.delegate.load(
                from: url, maximumBytes: Self.maximumHTMLBytes, session: sessionBox.session),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode)
        else { return nil }
        let base = http.url ?? origin
        let candidates = Self.faviconCandidates(in: String(decoding: data, as: UTF8.self), base: base)
        for candidate in candidates.prefix(3) {
            guard !Task.isCancelled else { return nil }
            if let png = await faviconPNG(candidate) { return png }
        }
        return nil
    }

    private func faviconPNG(_ url: String) async -> Data? {
        guard !Task.isCancelled,
              let image = await fetchDataImage(urlString: url, maxPixel: Self.maximumFaviconPixel,
                  encodedCap: Self.maximumEncodedFaviconBytes, type: .png)
        else { return nil }
        return image.bytes
    }

    /// Attribute order, quote style, rel token lists and relative CDN URLs are independent.
    /// Raster candidates precede SVG, which ImageIO may not decode; /favicon.ico is tried before this path.
    static func faviconCandidates(in html: String, base: URL) -> [String] {
        var results: [(String, Int)] = []
        for tag in HTMLTagScanner.tags(named: "link", in: Array(html.utf8)).prefix(64) {
            let values = tag.attributes.mapValues(decodeEntities)
            let rel = Set((values["rel"] ?? "").lowercased().split(whereSeparator: { $0.isWhitespace }).map(String.init))
            guard !rel.isDisjoint(with: ["icon", "apple-touch-icon", "apple-touch-icon-precomposed"]),
                  let href = values["href"], let url = URL(string: href, relativeTo: base)?.absoluteURL,
                  !results.contains(where: { $0.0 == url.absoluteString }) else { continue }
            let rank = url.pathExtension.lowercased() == "svg" ? 2 : (rel.contains("icon") ? 0 : 1)
            results.append((url.absoluteString, rank))
        }
        return results.enumerated().sorted { a, b in
            a.element.1 == b.element.1 ? a.offset < b.offset : a.element.1 < b.element.1
        }.map { $0.element.0 }
    }

    func isSafePublicURL(_ urlString: String) -> Bool {
        guard let url = URL(string: urlString) else { return false }
        return Self.isPublicURL(url, hostResolver: hostResolver)
    }

    func isSafeRedirectURL(_ urlString: String) -> Bool {
        guard let url = URL(string: urlString) else { return false }
        return sessionBox.delegate.allowedRedirectRequest(URLRequest(url: url)) != nil
    }

    // MARK: - Page metadata

    private struct PageMetadata {
        var title: String
        var siteName: String?
        var description: String?
        var publishedDate: String?
        var imageURL: String?
        var faviconURL: String?
    }

    private func fetchMetadata(urlString: String) async -> PageMetadata? {
        guard let url = await validatedPublicURL(urlString) else { return nil }
        guard let (data, response) = try? await sessionBox.delegate.load(
            from: url,
            maximumBytes: Self.maximumHTMLBytes,
            session: sessionBox.session
        ),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode)
        else { return nil }
        let head = String(decoding: data, as: UTF8.self)
        let bytes = Array(data)
        let metaContents = Self.metaContents(in: bytes)

        func meta(_ names: [String]) -> String? {
            names.lazy.compactMap { metaContents[$0] }.first
        }
        guard let rawTitle = meta(["og:title", "twitter:title"]) ?? Self.htmlTitle(in: bytes) else { return nil }
        let title = Self.decodeEntities(rawTitle).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return nil }

        let base = http.url ?? url
        var metadata = PageMetadata(title: String(title.prefix(300)))
        metadata.siteName = meta(["og:site_name"]).map { String(Self.decodeEntities($0).prefix(80)) } ?? base.host
        metadata.description = meta(["og:description", "twitter:description", "description"])
            .map { String(Self.decodeEntities($0).prefix(280)) }
        metadata.publishedDate = meta(["article:published_time", "og:updated_time"])
            .map { String($0.prefix(10)) }
        metadata.imageURL = meta(["og:image", "og:image:url", "twitter:image"])
            .flatMap { resolve($0, against: base) }
        metadata.faviconURL = Self.faviconCandidates(in: head, base: base).first
            ?? resolve("/favicon.ico", against: base)
        return metadata
    }

    /// `content` of every `<meta>` by lowercased `property`/`name`; the first declaration of a key wins.
    private static func metaContents(in html: [UInt8]) -> [String: String] {
        var contents: [String: String] = [:]
        for tag in HTMLTagScanner.tags(named: "meta", in: html).prefix(512) {
            guard let content = tag.attributes["content"], !content.isEmpty else { continue }
            for key in ["property", "name"] {
                guard let name = tag.attributes[key]?.lowercased(), contents[name] == nil else { continue }
                contents[name] = content
            }
        }
        return contents
    }

    /// Text of the first `<title>` element, if it is 1–400 characters with no markup.
    private static func htmlTitle(in html: [UInt8]) -> String? {
        guard let tag = HTMLTagScanner.tags(named: "title", in: html).first else { return nil }
        let textStart = tag.endOffset
        let lessThan = UInt8(ascii: "<")
        guard let textEnd = html[textStart...].firstIndex(of: lessThan),
              HTMLTagScanner.hasTagName("/title", in: html, at: textEnd + 1)
        else { return nil }
        let title = String(decoding: html[textStart..<textEnd], as: UTF8.self)
        guard (1...400).contains(title.count) else { return nil }
        return title
    }

    /// Decodes the named and numeric HTML entities that commonly appear in Open Graph
    /// titles and descriptions. Internal so tests can pin the behavior without a network.
    static func decodeEntities(_ value: String) -> String {
        var result = value
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&nbsp;", with: "\u{00A0}")
        if result.contains("&#"),
           let regex = try? NSRegularExpression(pattern: #"&#([xX][0-9a-fA-F]{1,6}|[0-9]{1,7});"#) {
            let matches = regex.matches(in: result, range: NSRange(result.startIndex..., in: result))
            for match in matches.reversed() {
                guard let whole = Range(match.range, in: result),
                      let bodyRange = Range(match.range(at: 1), in: result) else { continue }
                let body = result[bodyRange]
                let scalarValue = body.hasPrefix("x") || body.hasPrefix("X")
                    ? UInt32(body.dropFirst(), radix: 16)
                    : UInt32(body)
                guard let scalarValue, scalarValue >= 0x20, let scalar = Unicode.Scalar(scalarValue) else { continue }
                result.replaceSubrange(whole, with: String(Character(scalar)))
            }
        }
        return result.replacingOccurrences(of: "&amp;", with: "&")
    }

    private func resolve(_ href: String, against base: URL) -> String? {
        URL(string: href, relativeTo: base)?.absoluteString
    }

    // MARK: - Imagery

    private struct EncodedImage {
        let bytes: Data
        let mime: String

        var dataURI: String { "data:\(mime);base64,\(bytes.base64EncodedString())" }
    }

    private func fetchDataImage(
        urlString: String,
        maxPixel: Int,
        encodedCap: Int,
        type: UTType
    ) async -> EncodedImage? {
        guard let url = await validatedPublicURL(urlString) else { return nil }
        guard let (data, response) = try? await sessionBox.delegate.load(
            from: url,
            maximumBytes: Self.maximumImageBytes,
            session: sessionBox.session
        ),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              !data.isEmpty,
              data.count <= Self.maximumImageBytes
        else { return nil }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceCreateThumbnailWithTransform: true
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { return nil }

        let encoded = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            encoded, type.identifier as CFString, 1, nil
        ) else { return nil }
        let properties: [CFString: Any] = type == .jpeg
            ? [kCGImageDestinationLossyCompressionQuality: 0.75]
            : [:]
        CGImageDestinationAddImage(destination, thumbnail, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }

        let bytes = encoded as Data
        guard bytes.count <= encodedCap else { return nil }
        let mime = type == .jpeg ? "image/jpeg" : "image/png"
        return EncodedImage(bytes: bytes, mime: mime)
    }

    // MARK: - URL safety

    /// Blocking `getaddrinfo` calls run here rather than on Swift's cooperative pool, whose few
    /// threads a slow resolver would otherwise stall for every other task in the process.
    private static let resolverQueue = DispatchQueue(
        label: "com.scopy.link-enrichment.dns",
        qos: .utility,
        attributes: .concurrent
    )

    /// http(s) only, no credentials, and every address currently returned for the host
    /// must be globally routable. URLSession still owns the connection-time DNS lookup;
    /// this validation does not pin the resolver result to the socket (see
    /// `isAllowedRemoteAddress` for the post-connection check).
    private func validatedPublicURL(_ urlString: String) async -> URL? {
        guard let url = URL(string: urlString) else { return nil }
        let hostResolver = hostResolver
        let isPublic = await withCheckedContinuation { continuation in
            Self.resolverQueue.async {
                continuation.resume(returning: Self.isPublicURL(url, hostResolver: hostResolver))
            }
        }
        return isPublic ? url : nil
    }

    private static func isPublicURL(_ url: URL, hostResolver: HostResolver) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.user == nil, url.password == nil,
              let rawHost = url.host?.lowercased()
        else { return false }
        // `localhost.` and `router.local.` are the same names as their dotless forms.
        let host = String(rawHost.reversed().drop(while: { $0 == "." }).reversed())
        guard !host.isEmpty,
              host != "localhost", !host.hasSuffix(".localhost"), host != "local", !host.hasSuffix(".local")
        else { return false }

        if let numericAddresses = resolveAddresses(host: host, flags: AI_NUMERICHOST) {
            return !numericAddresses.isEmpty && numericAddresses.allSatisfy(isPublicAddress)
        }
        guard let resolvedAddresses = hostResolver(host), !resolvedAddresses.isEmpty else { return false }
        return resolvedAddresses.allSatisfy {
            isPublicAddress($0) || isFakeIPBenchmarkAddress($0)
        }
    }

    /// Local Fake-IP DNS proxies use RFC 2544 benchmark addresses as routing tokens for
    /// named hosts. Literal URLs in this range remain rejected by the numeric-host branch.
    private static func isFakeIPBenchmarkAddress(_ address: String) -> Bool {
        let addressWithoutZone = address.split(separator: "%", maxSplits: 1).first.map(String.init) ?? address
        var v4 = in_addr()
        guard inet_pton(AF_INET, addressWithoutZone, &v4) == 1 else { return false }
        let value = UInt32(bigEndian: v4.s_addr)
        return value & 0xfffe_0000 == 0xc612_0000
    }

    /// The address URLSession actually connected to. A proxy connection reports the proxy's address
    /// (often loopback), which says nothing about the origin, so only direct connections are checked.
    static func isAllowedRemoteAddress(_ address: String?, isProxyConnection: Bool) -> Bool {
        guard !isProxyConnection, let address else { return true }
        return isPublicAddress(address) || isFakeIPBenchmarkAddress(address)
    }

    private static func isPublicAddress(_ address: String) -> Bool {
        let addressWithoutZone = address.split(separator: "%", maxSplits: 1).first.map(String.init) ?? address
        var v4 = in_addr()
        if inet_pton(AF_INET, addressWithoutZone, &v4) == 1 {
            return isPublicIPv4(UInt32(bigEndian: v4.s_addr))
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, addressWithoutZone, &v6) == 1 {
            return isPublicIPv6(withUnsafeBytes(of: &v6) { Array($0) })
        }
        return false
    }

    private static func isPublicIPv4(_ address: UInt32) -> Bool {
        func belongs(to network: UInt32, prefix: UInt32) -> Bool {
            let mask = prefix == 0 ? 0 : UInt32.max << (32 - prefix)
            return address & mask == network & mask
        }
        return !belongs(to: 0x0000_0000, prefix: 8)
            && !belongs(to: 0x0a00_0000, prefix: 8)
            && !belongs(to: 0x6440_0000, prefix: 10)
            && !belongs(to: 0x7f00_0000, prefix: 8)
            && !belongs(to: 0xa9fe_0000, prefix: 16)
            && !belongs(to: 0xac10_0000, prefix: 12)
            && !belongs(to: 0xc000_0000, prefix: 24)
            && !belongs(to: 0xc000_0200, prefix: 24)
            && !belongs(to: 0xc058_6300, prefix: 24)
            && !belongs(to: 0xc0a8_0000, prefix: 16)
            && !belongs(to: 0xc612_0000, prefix: 15)
            && !belongs(to: 0xc633_6400, prefix: 24)
            && !belongs(to: 0xcb00_7100, prefix: 24)
            && !belongs(to: 0xe000_0000, prefix: 4)
            && !belongs(to: 0xf000_0000, prefix: 4)
    }

    private static func isPublicIPv6(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 16 else { return false }
        if bytes.allSatisfy({ $0 == 0 }) { return false }
        if bytes.dropLast().allSatisfy({ $0 == 0 }), bytes.last == 1 { return false }
        if bytes.prefix(10).allSatisfy({ $0 == 0 }), bytes[10] == 0xff, bytes[11] == 0xff {
            let mapped = UInt32(bytes[12]) << 24
                | UInt32(bytes[13]) << 16
                | UInt32(bytes[14]) << 8
                | UInt32(bytes[15])
            return isPublicIPv4(mapped)
        }
        // Only 2000::/3 is global unicast; this also excludes NAT64 64:ff9b::/96 and 64:ff9b:1::/48.
        guard bytes[0] & 0xe0 == 0x20 else { return false }
        // Documentation 2001:db8::/32.
        if bytes[0] == 0x20, bytes[1] == 0x01, bytes[2] == 0x0d, bytes[3] == 0xb8 { return false }
        // Teredo 2001::/32 and 6to4 2002::/16 tunnel to embedded IPv4 addresses that may be private.
        if bytes[0] == 0x20, bytes[1] == 0x01, bytes[2] == 0x00, bytes[3] == 0x00 { return false }
        if bytes[0] == 0x20, bytes[1] == 0x02 { return false }
        return true
    }

    private static func resolveHostAddresses(_ host: String) -> [String]? {
        resolveAddresses(host: host, flags: 0)
    }

    private static func resolveAddresses(host: String, flags: Int32) -> [String]? {
        var hints = addrinfo()
        hints.ai_flags = flags
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP

        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0, let first = result else { return nil }
        defer { freeaddrinfo(first) }

        var addresses: [String] = []
        var current: UnsafeMutablePointer<addrinfo>? = first
        while let info = current?.pointee {
            if let socketAddress = info.ai_addr {
                var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(
                    socketAddress,
                    info.ai_addrlen,
                    &buffer,
                    socklen_t(buffer.count),
                    nil,
                    0,
                    NI_NUMERICHOST
                ) == 0 {
                    let address = buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
                    if !addresses.contains(address) { addresses.append(address) }
                }
            }
            current = info.ai_next
        }
        return addresses
    }
}

private final class LinkEnrichmentSessionBox: @unchecked Sendable {
    let delegate: LinkEnrichmentSessionDelegate
    let session: URLSession

    init(configuration: URLSessionConfiguration, delegate: LinkEnrichmentSessionDelegate) {
        self.delegate = delegate
        self.session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    deinit {
        session.invalidateAndCancel()
    }
}

private final class LinkEnrichmentSessionDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [Int: LinkEnrichmentBoundedRequest] = [:]
    private let isAllowedRedirect: @Sendable (URL) -> Bool
    private let isAllowedRemoteAddress: @Sendable (String?, Bool) -> Bool
    #if DEBUG
    private var nextTaskCompletionGateForTesting: (@Sendable () -> Void)?

    func setNextTaskCompletionGateForTesting(_ gate: @escaping @Sendable () -> Void) {
        lock.withLock { nextTaskCompletionGateForTesting = gate }
    }
    #endif

    init(
        isAllowedRedirect: @escaping @Sendable (URL) -> Bool,
        isAllowedRemoteAddress: @escaping @Sendable (String?, Bool) -> Bool
    ) {
        self.isAllowedRedirect = isAllowedRedirect
        self.isAllowedRemoteAddress = isAllowedRemoteAddress
    }

    func load(from url: URL, maximumBytes: Int, session: URLSession) async throws -> (Data, URLResponse) {
        let request = LinkEnrichmentBoundedRequest(maximumBytes: maximumBytes)
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: url)
                lock.withLock {
                    requests[task.taskIdentifier] = request
                }
                request.start(task: task, continuation: continuation)
                task.resume()
            }
        }, onCancel: {
            request.cancel()
        })
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(allowedRedirectRequest(request))
    }

    func allowedRedirectRequest(_ request: URLRequest) -> URLRequest? {
        guard let url = request.url, isAllowedRedirect(url) else { return nil }
        return request
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let request = request(for: dataTask.taskIdentifier), request.receive(response: response) else {
            completionHandler(.cancel)
            dataTask.cancel()
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let request = request(for: dataTask.taskIdentifier), request.receive(data: data) else {
            dataTask.cancel()
            return
        }
    }

    /// Closes as much of the DNS-rebinding window as URLSession allows: the preflight cannot bind its answer to the
    /// socket, but the metrics name every address actually connected to. URLSession delivers them before the
    /// terminal callback, so a private connection discards the body instead of returning it.
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        let connectedToPrivateAddress = metrics.transactionMetrics.contains { transaction in
            !isAllowedRemoteAddress(transaction.remoteAddress, transaction.isProxyConnection)
        }
        guard connectedToPrivateAddress else { return }
        request(for: task.taskIdentifier)?.rejectRemoteAddress()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        #if DEBUG
        let gate = lock.withLock {
            let gate = nextTaskCompletionGateForTesting
            nextTaskCompletionGateForTesting = nil
            return gate
        }
        gate?()
        #endif
        let request = lock.withLock { requests.removeValue(forKey: task.taskIdentifier) }
        request?.complete(error: error)
    }

    private func request(for taskIdentifier: Int) -> LinkEnrichmentBoundedRequest? {
        lock.withLock { requests[taskIdentifier] }
    }
}

private final class LinkEnrichmentBoundedRequest: @unchecked Sendable {
    private enum Failure: Error {
        case responseTooLarge
        case missingResponse
        case privateRemoteAddress
    }

    private let lock = NSLock()
    private let maximumBytes: Int
    private var task: URLSessionTask?
    private var continuation: CheckedContinuation<(Data, URLResponse), Error>?
    private var response: URLResponse?
    private var data = Data()
    private var isCancelled = false
    private var failure: Failure?

    init(maximumBytes: Int) {
        self.maximumBytes = maximumBytes
    }

    func start(
        task: URLSessionTask,
        continuation: CheckedContinuation<(Data, URLResponse), Error>
    ) {
        let shouldCancel = lock.withLock {
            self.task = task
            self.continuation = continuation
            return isCancelled
        }
        // URLSession acknowledges cancellation through didCompleteWithError, including
        // cancellation of a suspended task. Install the continuation before requesting it.
        if shouldCancel { task.cancel() }
    }

    func cancel() {
        let task = lock.withLock {
            isCancelled = true
            return self.task
        }
        task?.cancel()
    }

    func rejectRemoteAddress() {
        lock.withLock {
            failure = .privateRemoteAddress
            data = Data()
        }
    }

    func receive(response: URLResponse) -> Bool {
        lock.withLock {
            guard continuation != nil, !isCancelled, failure == nil else { return false }
            guard response.expectedContentLength <= Int64(maximumBytes) else {
                failure = .responseTooLarge
                return false
            }
            self.response = response
            return true
        }
    }

    func receive(data newData: Data) -> Bool {
        lock.withLock {
            guard continuation != nil, !isCancelled, failure == nil else { return false }
            guard newData.count <= maximumBytes - data.count else {
                failure = .responseTooLarge
                return false
            }
            data.append(newData)
            return true
        }
    }

    /// Only URLSession's terminal callback completes the wait. Cancellation and byte-limit
    /// failures stop buffering immediately, but the caller retains its permit until this point.
    func complete(error: Error?) {
        let completion: (CheckedContinuation<(Data, URLResponse), Error>, Result<(Data, URLResponse), Error>)? = lock.withLock {
            guard let continuation else { return nil }
            self.continuation = nil
            task = nil
            let result: Result<(Data, URLResponse), Error>
            if isCancelled {
                result = .failure(CancellationError())
            } else if let failure {
                result = .failure(failure)
            } else if let error {
                result = .failure(error)
            } else if let response {
                result = .success((data, response))
            } else {
                result = .failure(Failure.missingResponse)
            }
            return (continuation, result)
        }
        if let (continuation, result) = completion { continuation.resume(with: result) }
    }
}

/// Finds start tags in fetched HTML in one forward pass. The position of the next `>` only moves forward and
/// attribute parsing never backtracks, so a hostile page (for example 500 KB of unterminated `<meta ` openers)
/// costs linear time instead of the quadratic backtracking of a `<meta[^>]+…` regular expression.
enum HTMLTagScanner {
    struct Tag {
        /// Lowercased attribute names to raw (entity-encoded) values; the first occurrence of a name wins.
        let attributes: [String: String]
        /// Offset just past the tag's closing `>`.
        let endOffset: Int
    }

    static let maximumTagBytes = 4_096

    private static let lessThan = UInt8(ascii: "<")
    private static let greaterThan = UInt8(ascii: ">")
    private static let equals = UInt8(ascii: "=")
    private static let slash = UInt8(ascii: "/")
    private static let doubleQuote = UInt8(ascii: "\"")
    private static let singleQuote = UInt8(ascii: "'")

    static func tags(named name: String, in html: [UInt8]) -> [Tag] {
        let nameLength = name.utf8.count
        var tags: [Tag] = []
        var nextGreaterThan = 0
        var index = 0
        while index < html.count {
            guard html[index] == lessThan, hasTagName(name, in: html, at: index + 1) else {
                index += 1
                continue
            }
            if nextGreaterThan <= index {
                nextGreaterThan = index + 1
                while nextGreaterThan < html.count, html[nextGreaterThan] != greaterThan { nextGreaterThan += 1 }
            }
            guard nextGreaterThan < html.count else { break }
            guard nextGreaterThan - index <= maximumTagBytes else {
                index += 1
                continue
            }
            let attributeBytes = html[(index + 1 + nameLength)..<nextGreaterThan]
            tags.append(Tag(attributes: attributes(in: attributeBytes), endOffset: nextGreaterThan + 1))
            index = nextGreaterThan + 1
        }
        return tags
    }

    /// Whether `name` (ASCII, matched case-insensitively) starts at `offset` and is followed by a tag delimiter.
    static func hasTagName(_ name: String, in html: [UInt8], at offset: Int) -> Bool {
        var position = offset
        for expected in name.utf8 {
            guard position < html.count, asciiLowercased(html[position]) == expected else { return false }
            position += 1
        }
        guard position < html.count else { return true }
        let next = html[position]
        return isSpace(next) || next == greaterThan || next == slash
    }

    private static func attributes(in bytes: ArraySlice<UInt8>) -> [String: String] {
        var result: [String: String] = [:]
        var index = bytes.startIndex
        let end = bytes.endIndex
        func text(_ range: Range<Int>) -> String { String(decoding: bytes[range], as: UTF8.self) }

        while index < end {
            while index < end, isSpace(bytes[index]) || bytes[index] == slash { index += 1 }
            guard index < end else { break }
            let nameStart = index
            // A leading `=` belongs to the name, which also guarantees progress.
            if bytes[index] == equals { index += 1 }
            while index < end, !isSpace(bytes[index]), bytes[index] != equals, bytes[index] != slash { index += 1 }
            let name = text(nameStart..<index).lowercased()
            while index < end, isSpace(bytes[index]) { index += 1 }

            var value = ""
            if index < end, bytes[index] == equals {
                index += 1
                while index < end, isSpace(bytes[index]) { index += 1 }
                if index < end, bytes[index] == doubleQuote || bytes[index] == singleQuote {
                    let quote = bytes[index]
                    index += 1
                    let valueStart = index
                    while index < end, bytes[index] != quote { index += 1 }
                    value = text(valueStart..<index)
                    if index < end { index += 1 }
                } else {
                    let valueStart = index
                    while index < end, !isSpace(bytes[index]) { index += 1 }
                    value = text(valueStart..<index)
                }
            }
            if result[name] == nil { result[name] = value }
        }
        return result
    }

    private static func isSpace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0a || byte == 0x0c || byte == 0x0d
    }

    private static func asciiLowercased(_ byte: UInt8) -> UInt8 {
        (0x41...0x5a).contains(byte) ? byte + 0x20 : byte
    }
}
