import Foundation

public struct DownloadedMedia: Sendable {
    public var byteCount: Int64
    public var contentType: String?

    public init(byteCount: Int64, contentType: String?) {
        self.byteCount = byteCount
        self.contentType = contentType
    }
}

public enum DownloadError: Error, Sendable, LocalizedError {
    /// 403 / 404 / 410: the signed URL has expired, or the media is gone.
    case expired(status: Int)
    case http(status: Int)
    case network(String)
    case invalidContent(String)
    case outOfSpace

    public var errorDescription: String? {
        switch self {
        case .expired(let status): return "The download link is no longer valid (HTTP \(status))."
        case .http(let status): return "The media server returned HTTP \(status)."
        case .network(let detail): return detail
        case .invalidContent(let detail): return "Unexpected content: \(detail)"
        case .outOfSpace: return "The disk is full."
        }
    }
}

public protocol MediaDownloading: Sendable {
    /// Downloads `url` to `destination` (a path that does not exist yet). Leaves nothing behind on failure.
    func download(_ url: URL, to destination: URL) async throws -> DownloadedMedia
}

/// Thread-safe running total, shared between the downloader (which adds) and the engine (which reads).
public final class ByteCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var total: Int64 = 0

    public init() {}

    public func add(_ bytes: Int64) {
        lock.lock()
        total += bytes
        lock.unlock()
    }

    public var value: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return total
    }
}

/// Downloads media files from the CDN. The CDN URLs are signed, so no cookies are sent.
public final class URLSessionMediaDownloader: NSObject, MediaDownloading, URLSessionDownloadDelegate, @unchecked Sendable {
    private final class Job {
        let destination: URL
        let continuation: CheckedContinuation<DownloadedMedia, Error>
        var result: Result<DownloadedMedia, Error>?

        init(destination: URL, continuation: CheckedContinuation<DownloadedMedia, Error>) {
            self.destination = destination
            self.continuation = continuation
        }
    }

    private var session: URLSession!
    private let lock = NSLock()
    private var jobs: [Int: Job] = [:]
    private let userAgent: String?
    private let referer: String?
    private let counter: ByteCounter?

    public init(userAgent: String? = nil, referer: String? = nil, counter: ByteCounter? = nil) {
        self.userAgent = userAgent
        self.referer = referer
        self.counter = counter
        super.init()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 60 * 60
        configuration.httpMaximumConnectionsPerHost = 6
        configuration.waitsForConnectivity = true
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.name = "Savebox downloads"
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
    }

    deinit {
        session?.invalidateAndCancel()
    }

    public func download(_ url: URL, to destination: URL) async throws -> DownloadedMedia {
        try Task.checkCancellation()
        var request = URLRequest(url: url)
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        if let userAgent { request.setValue(userAgent, forHTTPHeaderField: "User-Agent") }
        if let referer { request.setValue(referer, forHTTPHeaderField: "Referer") }
        let task = session.downloadTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<DownloadedMedia, Error>) in
                lock.lock()
                jobs[task.taskIdentifier] = Job(destination: destination, continuation: continuation)
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    // MARK: URLSessionDownloadDelegate

    public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        counter?.add(bytesWritten)
    }

    public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        lock.lock()
        let job = jobs[downloadTask.taskIdentifier]
        lock.unlock()
        guard let job else { return }

        // The temporary file is deleted as soon as this method returns, so decide and move now.
        guard let http = downloadTask.response as? HTTPURLResponse else {
            job.result = .failure(DownloadError.network("No HTTP response."))
            return
        }
        guard (200...299).contains(http.statusCode) else {
            let status = http.statusCode
            job.result = .failure([403, 404, 410].contains(status) ? DownloadError.expired(status: status) : DownloadError.http(status: status))
            return
        }
        let contentType = http.value(forHTTPHeaderField: "Content-Type")
        if let type = contentType?.lowercased(), type.hasPrefix("text/") || type.contains("json") || type.contains("html") {
            job.result = .failure(DownloadError.invalidContent(type))
            return
        }
        let fm = FileManager.default
        let size = ((try? fm.attributesOfItem(atPath: location.path)[.size] as? NSNumber)?.int64Value) ?? 0
        guard size > 0 else {
            job.result = .failure(DownloadError.invalidContent("empty file"))
            return
        }
        do {
            try? fm.removeItem(at: job.destination)
            try fm.moveItem(at: location, to: job.destination)
            job.result = .success(DownloadedMedia(byteCount: size, contentType: contentType))
        } catch {
            job.result = .failure(Self.map(error))
        }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let job = jobs.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
        guard let job else { return }
        if let error {
            job.continuation.resume(throwing: Self.map(error))
        } else if let result = job.result {
            job.continuation.resume(with: result)
        } else {
            job.continuation.resume(throwing: DownloadError.network("The download ended without a file."))
        }
    }

    private static func map(_ error: Error) -> Error {
        if error is DownloadError || error is CancellationError { return error }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain, ns.code == NSURLErrorCancelled { return CancellationError() }
        if ns.domain == NSPOSIXErrorDomain, ns.code == Int(ENOSPC) { return DownloadError.outOfSpace }
        if ns.domain == NSCocoaErrorDomain, ns.code == NSFileWriteOutOfSpaceError { return DownloadError.outOfSpace }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError,
           underlying.domain == NSPOSIXErrorDomain, underlying.code == Int(ENOSPC) {
            return DownloadError.outOfSpace
        }
        return DownloadError.network(ns.localizedDescription)
    }
}
