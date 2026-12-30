/// What the app tells the user in a notification.
public enum ConnectionNotice: Sendable, Equatable {
    /// Distinguish a manual retry from one the app will perform.
    case lost, lostRetrying
    case protectionFailed
    /// The tunnel is back after a drop.
    case restored
    /// The server rejected the login or password; no more retries.
    case loginRejected
}

public enum NoticePolicy {
    /// - Parameter recovering: the tunnel dropped earlier in this connection
    ///   and the app has been bringing it back.
    public static func notice(
        previous: ConnectionState,
        next: ConnectionState,
        wantsConnection: Bool,
        recovering: Bool,
        willRetry: Bool = false
    ) -> ConnectionNotice? {
        if previous == .connected, next == .dropped || next == .disconnected, wantsConnection {
            return willRetry ? .lostRetrying : .lost
        }
        if next == .connected, previous != .connected, recovering {
            return .restored
        }
        return nil
    }
}

/// Byte totals for a single network interface.
public struct TrafficCounters: Sendable, Equatable {
    public var received: Int64
    public var sent: Int64

    public init(received: Int64, sent: Int64) {
        self.received = received
        self.sent = sent
    }
}
