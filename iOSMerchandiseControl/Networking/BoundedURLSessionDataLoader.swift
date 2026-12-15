import Foundation

nonisolated enum BoundedHTTPBodyError: Error, Equatable, Sendable {
    case invalidContentLength
    case responseTooLarge(limit: Int)
}

/// Receives HTTP response bytes incrementally and stops the task before an
/// oversized body is accumulated. Content-Length is enforced at headers time;
/// chunked/unknown-length responses are bounded on every delegate callback.
nonisolated enum BoundedURLSessionDataLoader {
    typealias ResponseValidator = @Sendable (HTTPURLResponse) throws -> Void
    typealias ErrorBodyPolicy = @Sendable (HTTPURLResponse) -> (limit: Int, failure: any Error)?

    static func data(
        for request: URLRequest,
        configuration: URLSessionConfiguration,
        maximumBytes: Int,
        errorBodyPolicy: ErrorBodyPolicy? = nil,
        validateResponse: @escaping ResponseValidator
    ) async throws -> (Data, HTTPURLResponse) {
        let loader = Loader(
            request: request,
            configuration: configuration,
            maximumBytes: maximumBytes,
            errorBodyPolicy: errorBodyPolicy,
            validateResponse: validateResponse
        )
        return try await loader.load()
    }
}

private final class Loader: NSObject, URLSessionDataDelegate, URLSessionTaskDelegate,
    @unchecked Sendable {
    private struct State {
        var continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>?
        var data = Data()
        var response: HTTPURLResponse?
        var errorBody: (limit: Int, failure: any Error)?
        var task: URLSessionDataTask?
        var pendingResult: Result<(Data, HTTPURLResponse), Error>?
        var finished = false
        var cancelled = false
    }

    private let configuration: URLSessionConfiguration
    private let lock = NSLock()
    private let maximumBytes: Int
    private let request: URLRequest
    private var state = State()
    private let errorBodyPolicy: BoundedURLSessionDataLoader.ErrorBodyPolicy?
    private let validateResponse: BoundedURLSessionDataLoader.ResponseValidator
    private lazy var session = URLSession(
        configuration: configuration,
        delegate: self,
        delegateQueue: nil
    )

    init(
        request: URLRequest,
        configuration: URLSessionConfiguration,
        maximumBytes: Int,
        errorBodyPolicy: BoundedURLSessionDataLoader.ErrorBodyPolicy?,
        validateResponse: @escaping BoundedURLSessionDataLoader.ResponseValidator
    ) {
        self.request = request
        self.configuration = configuration
        self.maximumBytes = max(0, maximumBytes)
        self.errorBodyPolicy = errorBodyPolicy
        self.validateResponse = validateResponse
    }

    func load() async throws -> (Data, HTTPURLResponse) {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request)
                let installation: (
                    shouldStart: Bool,
                    pendingResult: Result<(Data, HTTPURLResponse), Error>?
                ) = lock.withLock {
                    if let pendingResult = state.pendingResult {
                        state.pendingResult = nil
                        return (shouldStart: false, pendingResult: pendingResult)
                    }
                    state.continuation = continuation
                    state.task = task
                    return (shouldStart: !state.cancelled, pendingResult: nil)
                }
                if let pendingResult = installation.pendingResult {
                    session.finishTasksAndInvalidate()
                    continuation.resume(with: pendingResult)
                } else if installation.shouldStart {
                    task.resume()
                } else {
                    complete(.failure(CancellationError()))
                }
            }
        } onCancel: {
            self.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        do {
            guard let http = response as? HTTPURLResponse else {
                throw ProductImageError.invalidResponse
            }
            try validateResponse(http)
            let errorBody = errorBodyPolicy?(http)
            lock.withLock { state.errorBody = errorBody }
            try validateContentLength(http, limit: min(maximumBytes, errorBody?.limit ?? maximumBytes))
            lock.withLock { state.response = http }
            completionHandler(.allow)
        } catch {
            completionHandler(.cancel)
            failRead(error)
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive data: Data
    ) {
        let overflow = lock.withLock { () -> BoundedHTTPBodyError? in
            let limit = min(maximumBytes, state.errorBody?.limit ?? maximumBytes)
            guard data.count <= limit - state.data.count else { return .responseTooLarge(limit: limit) }
            state.data.append(data)
            return nil
        }
        if let overflow {
            failRead(overflow)
            dataTask.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        if let error {
            failRead(error)
            return
        }
        let result = lock.withLock { () -> Result<(Data, HTTPURLResponse), Error> in
            guard let response = state.response else {
                return .failure(ProductImageError.invalidResponse)
            }
            return .success((state.data, response))
        }
        complete(result)
    }

    private func failRead(_ error: any Error) {
        let failure = lock.withLock { () -> any Error in
            if state.cancelled { return CancellationError() }
            return state.errorBody?.failure ?? error
        }
        complete(.failure(failure))
    }

    private func validateContentLength(_ response: HTTPURLResponse, limit: Int) throws {
        guard let raw = response.value(forHTTPHeaderField: "Content-Length") else { return }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty,
              value.allSatisfy(\.isNumber),
              let length = Int(value),
              length <= limit else {
            if let length = Int(value), length > limit {
                throw BoundedHTTPBodyError.responseTooLarge(limit: limit)
            }
            throw BoundedHTTPBodyError.invalidContentLength
        }
    }

    private func cancel() {
        let task = lock.withLock { () -> URLSessionDataTask? in
            state.cancelled = true
            return state.task
        }
        task?.cancel()
        complete(.failure(CancellationError()))
    }

    private func complete(_ result: Result<(Data, HTTPURLResponse), Error>) {
        let continuation = lock.withLock { () -> CheckedContinuation<(Data, HTTPURLResponse), Error>? in
            guard !state.finished else { return nil }
            state.finished = true
            defer {
                state.continuation = nil
                state.task = nil
            }
            if state.continuation == nil {
                state.pendingResult = result
            }
            return state.continuation
        }
        guard let continuation else { return }
        session.finishTasksAndInvalidate()
        continuation.resume(with: result)
    }
}
