import Foundation
import Observation

/// Combine's `$property.sink` for Observation: `act` gets the value of `read` now and after every
/// change of what `read` touched. Observation fires once per registration, so each change re-arms
/// it; the change is delivered on the next main-actor turn (several mutations in one turn arrive as
/// one call). Lives as long as `read` and `act` do (capture the owner weakly).
@MainActor
enum Observe {
    static func values<T>(_ read: @escaping @MainActor () -> T, _ act: @escaping @MainActor (T) -> Void) {
        let v = withObservationTracking { read() } onChange: {
            Task { @MainActor in values(read, act) }
        }
        act(v)
    }

    /// Like `values`, but only distinct values, each after `quiet` seconds without a newer one.
    static func debounced<T: Equatable>(_ quiet: TimeInterval, _ read: @escaping @MainActor () -> T, _ act: @escaping @MainActor (T) -> Void) {
        var last: T?
        var pending: DispatchWorkItem?
        values(read) { v in
            pending?.cancel()
            let w = DispatchWorkItem { MainActor.assumeIsolated { if last != v { last = v; act(v) } } }
            pending = w
            DispatchQueue.main.asyncAfter(deadline: .now() + quiet, execute: w)
        }
    }
}
