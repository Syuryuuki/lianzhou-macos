import Foundation

/// Regular process-exit reconnect policy. Independent from the network-change
/// reconnect option; both are configured per connection profile.
struct ReconnectPolicy: Equatable, Sendable {
    var enabled: Bool
    var delay: Duration

    init(enabled: Bool = false, delay: Duration = .seconds(1)) {
        self.enabled = enabled
        self.delay = delay
    }
}

enum ProcessFinishAction: Equatable, Sendable {
    case complete
    case reconnect
}

/// Subset of the core error taxonomy that decides whether an ordinary exit is
/// retried. AUTH_EXPIRED and OTHER are reconnectable in
/// `core/connectionsessionstate.cpp`; the verified clean-restart exit is
/// reconnectable here. Authentication and configuration failures are not.
enum CoreSessionError: Equatable, Sendable {
    case programNotFound
    case unknownStartup
    case invalidDetail
    case bruteForce
    case otherLoginFailed
    case accessDenied
    case listenFailed
    case clientFailed
    case captchaFailed
    case interactiveError
    case authNotAvailable
    case authExpired
    case other
    /// The core printed the fixed clean-restart marker and exited with status 2
    /// after an established connection. Recorded only when both are verified.
    case serverShutdownRestart
}

/// Faithful port of `core/connectionsessionstate.cpp`.
struct ConnectionSessionState {
    private(set) var state: ConnectionState = .disconnected
    private(set) var error: CoreSessionError?
    private(set) var reconnectPolicy = ReconnectPolicy()
    private(set) var desiredConnected = false
    private(set) var networkReconnectPending = false

    var reconnectDelay: Duration { reconnectPolicy.delay }
    var wantsConnection: Bool { desiredConnected }

    var isActive: Bool {
        state == .starting || state == .running || state == .stopping || state == .reconnecting
    }

    mutating func requestStart(_ policy: ReconnectPolicy) -> Bool {
        guard !isActive else { return false }
        reconnectPolicy = policy
        networkReconnectPending = false
        desiredConnected = true
        error = nil
        state = .starting
        return true
    }

    mutating func connectionEstablished() {
        if state == .starting {
            state = .running
        }
    }

    /// `VPN client started` is the authoritative ready signal. Errors that were
    /// recorded before it (for example a rejected captcha later retried
    /// successfully) are resolved and must not block a later reconnect.
    mutating func clearResolvedError() {
        if state == .starting || state == .running {
            error = nil
        }
    }

    mutating func recordError(_ newError: CoreSessionError) {
        if error == nil {
            error = newError
        }
    }

    mutating func requestStop() -> Bool {
        desiredConnected = false
        networkReconnectPending = false
        if state == .reconnecting {
            state = .disconnected
            return false
        }
        if state == .starting || state == .running {
            state = .stopping
            return true
        }
        return state == .stopping
    }

    mutating func processFinished(waitForNetworkChange: Bool = false) -> ProcessFinishAction {
        let connectionWasEstablished = state == .running
        if desiredConnected, networkReconnectPending,
           error == nil || error == .clientFailed || Self.isReconnectable(error) {
            state = .reconnecting
            return .reconnect
        }
        networkReconnectPending = false
        if desiredConnected, reconnectPolicy.enabled, Self.isReconnectable(error) {
            state = .reconnecting
            return .reconnect
        }
        if desiredConnected, waitForNetworkChange, connectionWasEstablished,
           error == nil || Self.isReconnectable(error) || error == .clientFailed {
            // The lower layer is known to be offline. Keep the intent without
            // attempting authentication until the network comes back.
            networkReconnectPending = true
            state = .reconnecting
            return .reconnect
        }

        desiredConnected = false
        if connectionWasEstablished {
            state = .interrupted
        } else {
            state = error == nil ? .disconnected : .failed
        }
        return .complete
    }

    mutating func beginReconnect() {
        if state == .reconnecting, desiredConnected {
            networkReconnectPending = false
            error = nil
            state = .starting
        }
    }

    mutating func queueNetworkReconnect() -> Bool {
        guard desiredConnected,
              state == .starting || state == .running || state == .reconnecting
                || (state == .stopping && networkReconnectPending) else {
            return false
        }
        networkReconnectPending = true
        return true
    }

    mutating func stopForNetworkReconnect() -> Bool {
        guard desiredConnected, networkReconnectPending, state == .running else {
            return false
        }
        state = .stopping
        return true
    }

    mutating func cancelNetworkReconnect() {
        guard networkReconnectPending else { return }
        networkReconnectPending = false
        if state == .stopping || state == .reconnecting {
            _ = requestStop()
        }
    }

    var hasNetworkReconnect: Bool { networkReconnectPending }

    static func isReconnectable(_ error: CoreSessionError?) -> Bool {
        error == .authExpired || error == .other || error == .serverShutdownRestart
    }
}

/// Injectable timer so XCTest can drive the stabilization window and retry
/// delays without wall-clock sleeps. The production implementation uses the
/// monotonic continuous clock and replaces any earlier schedule (coalescing).
@MainActor
protocol ReconnectScheduler: AnyObject {
    func schedule(after delay: Duration, action: @escaping @MainActor () -> Void)
    func cancel()
}

@MainActor
final class MonotonicReconnectScheduler: ReconnectScheduler {
    private var task: Task<Void, Never>?

    func schedule(after delay: Duration, action: @escaping @MainActor () -> Void) {
        cancel()
        task = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: delay, clock: .continuous)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.task = nil
            action()
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
    }
}
