import Foundation
import Network
import os

struct NetworkPathState: Equatable, Sendable {
    let satisfied: Bool
    let route: String
}

/// The first path only sets the baseline; later ones count when the network comes back or its route changes.
struct NetworkRecoveryDetector: Sendable {
    private var last: NetworkPathState?

    mutating func observe(_ state: NetworkPathState) -> Bool {
        defer { last = state }
        guard let last, state.satisfied else { return false }
        return !last.satisfied || last.route != state.route
    }
}

@MainActor
protocol NetworkRecoveryMonitoring: AnyObject {
    func start(onRecovery: @escaping @Sendable () -> Void)
    func stop()
}

@MainActor
final class NetworkRecoveryMonitor: NetworkRecoveryMonitoring {
    private let current = OSAllocatedUnfairLock<NWPathMonitor?>(initialState: nil)

    deinit { current.withLock { $0?.cancel() } }

    func start(onRecovery: @escaping @Sendable () -> Void) {
        stop()
        // A cancelled NWPathMonitor cannot restart.
        let monitor = NWPathMonitor()
        let detector = OSAllocatedUnfairLock(initialState: NetworkRecoveryDetector())
        monitor.pathUpdateHandler = { path in
            let route = (path.availableInterfaces.map(\.name) + path.gateways.map { "\($0)" }).joined(separator: ",")
            let state = NetworkPathState(satisfied: path.status == .satisfied, route: route)
            if detector.withLock({ $0.observe(state) }) { onRecovery() }
        }
        current.withLock { $0 = monitor }
        monitor.start(queue: DispatchQueue(label: "UsageRings.NetworkRecovery", qos: .utility))
    }

    func stop() {
        current.withLock { monitor in
            monitor?.cancel()
            monitor = nil
        }
    }
}
