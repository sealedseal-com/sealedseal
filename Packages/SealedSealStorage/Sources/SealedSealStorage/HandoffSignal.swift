import Foundation
import notify

/// Tells the app that shared files wait for it. It covers an app that is open next to the one that shares, on iPad.
///
/// It carries nothing and any process may send it, so it is only a hint to look into the container.
public struct HandoffSignal: Sendable {
    private let name: String

    public init() { self.init(name: "com.sealedseal.app.handoff") }
    init(name: String) { self.name = name }

    public func send() { notify_post(name) }

    /// Several signals that come before the last one is handled are one.
    public func arrivals() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        var token = NOTIFY_TOKEN_INVALID
        guard notify_register_dispatch(name, &token, .global(), { _ in continuation.yield() }) == NOTIFY_STATUS_OK
        else {
            continuation.finish()
            return stream
        }
        continuation.onTermination = { [token] _ in notify_cancel(token) }
        return stream
    }
}
