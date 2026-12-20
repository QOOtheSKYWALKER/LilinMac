// StateMachine.swift -- pure reconcile model (design stage 6,
// v0.4.84). No AppKit/CoreAudio imports: this file compiles
// alone with the property tests in tests/, so the transition
// rules can be exercised against a fake HAL without hardware.
//
// The real app still executes transitions through
// AppDelegate.transition(to:) / PassthroughEngine (the
// fail-silent volume sequence lives there). What moved here
// is the decision logic both sides share: what layer is
// wanted while suspended, and whether a change tears down
// to Off first (X -> Off -> Y). AppDelegate consults
// ReconcilePlanner for those decisions, so the tested model
// and the shipped app cannot drift apart on them.

enum StateLayer: Int, Equatable {
    case off = 0
    case pcm = 1
    case dop = 2
}

enum SuspendKind: Hashable {
    case sleep
    case wakeSettling
    case deviceMissing
}

enum TeardownKind: Equatable {
    case normal
    case sleep
}

// One step of a transition plan. Building DoP is direct
// from Off since stage 7 (v0.4.85): no PCM leg, no pause.
enum TransitionStep: Equatable {
    case teardown
    case build(StateLayer)
}

enum ReconcilePlanner {
    // P3/P6: while suspended the wanted layer is Off;
    // otherwise it is the user's intent. Intent itself is
    // never rewritten by sleep/wake/device loss.
    static func want(intent: StateLayer,
                     suspended: Set<SuspendKind>) -> StateLayer {
        if suspended.isEmpty {
            return intent
        }
        return .off
    }

    // P2: every layer change is X -> Off -> Y, and Y is
    // built directly from Off (stage 7: Off -> DoP has no
    // PCM leg). A teardown step is planned when something
    // is (or may be) built and the target differs, when a
    // live pipeline sits under a settled Off, or on a
    // descend-only request.
    static func plan(actual: StateLayer,
                     target: StateLayer,
                     pipelineLive: Bool,
                     descendOnly: Bool) -> [TransitionStep] {
        var steps: [TransitionStep] = []
        if descendOnly || target == .off {
            if actual != .off || pipelineLive {
                steps.append(.teardown)
            }
            return steps
        }
        if (actual != .off || pipelineLive)
            && actual != target {
            steps.append(.teardown)
        }
        let afterTeardown: StateLayer =
            steps.isEmpty ? actual : .off
        if afterTeardown != target {
            steps.append(.build(target))
        }
        return steps
    }
}

// The HAL surface the reconcile model needs (design sec.9).
// Implementations record or perform: volume verification
// before IO starts, teardown with verified volume restore
// before hog/default release, and the Off invariant check.
// build returns false on failure (including OSStatus 35);
// the model then tears down to Off and does not chain a
// fallback build (P5).
protocol AudioHAL: AnyObject {
    func build(_ layer: StateLayer) -> Bool
    func teardown(_ kind: TeardownKind)
    func assertOff() -> Bool
}

// Reference reconcile model driven by events, mirroring
// design sec.4/sec.6. The app delegate keeps its own
// intent/actual/suspended for the menu and persistence;
// this model is the executable specification the property
// tests run against a fake HAL.
final class ReconcileModel {
    private let hal: AudioHAL
    private(set) var intent: StateLayer = .off
    private(set) var actual: StateLayer = .off
    private(set) var suspended: Set<SuspendKind> = []
    private(set) var generation: Int = 0
    // Set when a build failed and the model settled at Off;
    // cleared by the next user selection. No retry chain.
    private(set) var lastBuildFailed: Bool = false

    init(hal: AudioHAL) {
        self.hal = hal
    }

    func userSelect(_ layer: StateLayer) {
        intent = layer
        generation += 1
        lastBuildFailed = false
        reconcile()
    }

    func willSleep() {
        suspended.insert(.sleep)
        generation += 1
        reconcile()
    }

    // Wake readiness finished (device stable). A stale
    // generation (re-sleep or user operation meanwhile)
    // must not clear the suspension.
    func didWakeReady(generation expected: Int) {
        if expected != generation {
            return
        }
        suspended.remove(.sleep)
        suspended.remove(.wakeSettling)
        reconcile()
    }

    func wakeSettling() {
        suspended.insert(.wakeSettling)
        generation += 1
        reconcile()
    }

    func deviceLost() {
        suspended.insert(.deviceMissing)
        generation += 1
        reconcile()
    }

    func deviceFound() {
        suspended.remove(.deviceMissing)
        reconcile()
    }

    func reconcile() {
        let want: StateLayer = ReconcilePlanner.want(
            intent: intent, suspended: suspended)
        if actual == want {
            return
        }
        if actual != .off {
            let kind: TeardownKind =
                suspended.isEmpty ? .normal : .sleep
            hal.teardown(kind)
            _ = hal.assertOff()
            actual = .off
        }
        if want != .off && suspended.isEmpty {
            if hal.build(want) {
                actual = want
            } else {
                // P5: failure converges to Off, no chain.
                hal.teardown(.normal)
                _ = hal.assertOff()
                actual = .off
                lastBuildFailed = true
            }
        }
    }
}
