import AgentsProtocol
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The real network. Keeps no cookies and no cache, and follows no redirects.
///
/// The errors of `URLSession` name the URL that failed, and that of a WebSocket has a ticket in it. They stay in this file.
public final class URLSessionTransport: Transport {
    private struct Failure: Error {}

    private let session: URLSession

    public init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        self.session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }

    deinit {
        self.session.finishTasksAndInvalidate()
    }

    public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        guard let (body, response) = try? await self.session.data(for: URLRequest(request)),
              let status = (response as? HTTPURLResponse)?.statusCode else { throw Failure() }
        return HTTPResponse(status: status, body: body)
    }

    public func openWebSocket(_ request: HTTPRequest) -> WebSocketChannel {
        var request = URLRequest(request)
        var url = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
        url.scheme = url.scheme == "https" ? "wss" : "ws"
        request.url = url.url
        let task = self.session.webSocketTask(with: request)
        // For a server that does not send large frames in parts. The default is 1 MB.
        task.maximumMessageSize = 64 << 20
        task.resume()
        return Channel(task: task)
    }

    private struct Channel: WebSocketChannel {
        let task: URLSessionWebSocketTask

        func send(_ text: String) async throws {
            do {
                try await self.task.send(.string(text))
            } catch {
                throw Failure()
            }
        }

        func receive() async throws -> Data {
            do {
                let message = try await withTaskCancellationHandler { try await self.task.receive() } onCancel: { self.close() }
                switch message {
                case let .data(data): return data
                case let .string(text): return Data(text.utf8)
                @unknown default: throw Failure()
                }
            } catch {
                if let status = (self.task.response as? HTTPURLResponse)?.statusCode, status != 101 {
                    throw WebSocketRefusal(status: status)
                }
                throw Failure()
            }
        }

        func close() {
            self.task.cancel(with: .goingAway, reason: nil)
        }
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _: URLSession,
            task _: URLSessionTask,
            willPerformHTTPRedirection _: HTTPURLResponse,
            newRequest _: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }
}

extension URLRequest {
    fileprivate init(_ request: HTTPRequest) {
        self.init(url: request.url)
        self.httpMethod = request.method
        self.httpBody = request.body
        for (name, value) in request.headers {
            self.setValue(value, forHTTPHeaderField: name)
        }
    }
}
