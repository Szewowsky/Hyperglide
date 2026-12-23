import Foundation
import GlideCore

enum UpdateTransferError: Error, Equatable {
    /// Not HTTPS, or not GitHub, possibly only after a redirect.
    case untrustedAddress
    case status(Int)
    case tooLarge
}

/// One GET from GitHub, delivered piece by piece. Every address on the way, redirects included, must pass
/// `UpdateSource.isTrusted`, and the size limit counts the bytes that arrive, not what the server announces.
///
/// The request says nothing but the app's version: no cookies, no credentials, a fixed Accept-Language instead of
/// the person's own.
final class UpdateTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    struct Options {
        var userAgent: String
        /// For one silent stretch and for the whole transfer.
        var timeouts: (idle: TimeInterval, total: TimeInterval) = (20, 60)
        /// Tests answer requests here; nothing else sets it.
        var protocolClasses: [AnyClass] = []
    }

    private let limit: Int64
    private let userAgent: String
    private let receive: (Data) throws -> Void
    // Touched only on the session's serial queue, except `continuation`, which is set before the task starts.
    private var received: Int64 = 0
    private var failure: Error?
    private var continuation: CheckedContinuation<Void, Error>?

    private init(limit: Int64, userAgent: String, receive: @escaping (Data) throws -> Void) {
        self.limit = limit
        self.userAgent = userAgent
        self.receive = receive
    }

    /// `receive` runs on a background queue, one call at a time.
    static func get(_ url: URL, limit: Int64, options: Options, receive: @escaping (Data) throws -> Void) async throws {
        guard UpdateSource.isTrusted(url) else { throw UpdateTransferError.untrustedAddress }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = options.timeouts.idle
        configuration.timeoutIntervalForResource = options.timeouts.total
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        if !options.protocolClasses.isEmpty { configuration.protocolClasses = options.protocolClasses }

        let transfer = UpdateTransfer(limit: limit, userAgent: options.userAgent, receive: receive)
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: configuration, delegate: transfer, delegateQueue: queue)
        let task = session.dataTask(with: transfer.request(url))
        defer { session.finishTasksAndInvalidate() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                transfer.continuation = continuation
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    private func request(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("en", forHTTPHeaderField: "Accept-Language")
        return request
    }

    private func stop(_ task: URLSessionTask, _ error: Error) {
        if failure == nil { failure = error }
        task.cancel()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let url = newRequest.url, UpdateSource.isTrusted(url) else {
            stop(task, UpdateTransferError.untrustedAddress)
            completionHandler(nil)
            return
        }
        completionHandler(request(url))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if response.url.map(UpdateSource.isTrusted) != true {
            stop(dataTask, UpdateTransferError.untrustedAddress)
        } else if status != 200 {
            stop(dataTask, UpdateTransferError.status(status))
        } else if response.expectedContentLength > limit {
            stop(dataTask, UpdateTransferError.tooLarge)
        }
        completionHandler(failure == nil ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        received += Int64(data.count)
        guard received <= limit else { return stop(dataTask, UpdateTransferError.tooLarge) }
        do {
            try receive(data)
        } catch {
            stop(dataTask, error)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // Stopping the task arrives here as "cancelled": the recorded reason says more.
        let outcome = failure ?? error
        continuation?.resume(with: outcome.map { .failure($0) } ?? .success(()))
        continuation = nil
    }
}

extension UpdateTransfer {
    static func manifest(options: Options) async throws -> UpdateManifest {
        let body = Body()
        try await get(UpdateSource.manifestURL, limit: UpdateSource.manifestLimit, options: options) { body.data.append($0) }
        return try UpdateManifest(data: body.data)
    }

    /// Written by the transfer's queue, read after it has finished.
    private final class Body: @unchecked Sendable {
        var data = Data()
    }

    /// Downloads into a new file only this user can read. Nothing is left at `file` after an error or a cancel.
    static func package(_ manifest: UpdateManifest, to file: URL, options: Options,
                        progress: @escaping @Sendable (Double) -> Void) async throws {
        let descriptor = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var written: Int64 = 0
        do {
            try await get(manifest.url, limit: min(manifest.size, UpdateSource.packageLimit), options: options) { data in
                try handle.write(contentsOf: data)
                written += Int64(data.count)
                progress(Double(written) / Double(manifest.size))
            }
            try handle.close()
        } catch {
            try? handle.close()
            unlink(file.path)
            // Larger than announced: not the announced package, which is no trouble with the connection.
            if error as? UpdateTransferError == .tooLarge { throw PackageRejection.size(written) }
            throw error
        }
    }
}
