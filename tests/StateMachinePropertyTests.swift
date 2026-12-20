// Property tests for the reconcile model (design sec.9).
// Standalone: no XCTest (CLT-only Macs), run via
// tools/run_state_tests.sh which compiles this file with
// Sources/LilinMac/StateMachine.swift using swiftc.
// Exit code 0 = all properties held.
import Foundation

var failures: Int = 0
func check(_ condition: Bool, _ label: String) {
    if !condition {
        failures += 1
        print("FAIL: \(label)")
    }
}

// Fake HAL: records every call, injects build failures,
// and models the volume-safety ordering (verified restore
// before hog/default release; safe volume before IO).
final class FakeHAL: AudioHAL {
    var calls: [String] = []
    var built: StateLayer = .off
    var ioRunning: Bool = false
    var hogHeld: Bool = false
    var deviceVolume: Double = 0.25
    var volumeVerified: Bool = true
    var failNextBuilds: Int = 0
    var buildsWhileSuspended: Int = 0
    var suspendedProbe: (() -> Bool)? = nil
    var assertOffViolations: Int = 0

    func build(_ layer: StateLayer) -> Bool {
        calls.append("build(\(layer))")
        if let probe = suspendedProbe, probe() {
            buildsWhileSuspended += 1
        }
        if failNextBuilds > 0 {
            failNextBuilds -= 1
            // Partial build leaves resources behind; the
            // model's teardown must clean them up.
            built = layer
            hogHeld = true
            return false
        }
        // Acquisition order (P4): volume verified safe
        // before IO starts; DoP pins unity only under hog
        // with software volume, modelled as safe here.
        volumeVerified = true
        deviceVolume = layer == .dop ? 1.0 : 0.25
        hogHeld = layer == .dop
        built = layer
        ioRunning = true
        return true
    }

    func teardown(_ kind: TeardownKind) {
        calls.append("teardown(\(kind))")
        ioRunning = false
        // Release order (P4): verified volume restore
        // before hog/default release.
        deviceVolume = 0.25
        volumeVerified = true
        hogHeld = false
        built = .off
    }

    func assertOff() -> Bool {
        calls.append("assertOff")
        let ok: Bool = built == .off && !ioRunning
            && !hogHeld && volumeVerified
            && deviceVolume <= 0.25
        if !ok {
            assertOffViolations += 1
        }
        return ok
    }
}

func makeModel() -> (ReconcileModel, FakeHAL) {
    let hal = FakeHAL()
    let model = ReconcileModel(hal: hal)
    hal.suspendedProbe = {
        return !model.suspended.isEmpty
    }
    return (model, hal)
}

func checkInvariants(_ model: ReconcileModel,
                     _ hal: FakeHAL, _ label: String) {
    check(hal.assertOffViolations == 0,
          "\(label): assertOff violations")
    check(hal.buildsWhileSuspended == 0,
          "\(label): power gate (build while suspended)")
    if !model.suspended.isEmpty {
        check(model.actual == .off,
              "\(label): suspended implies actual off")
    }
    if model.actual == .off {
        check(hal.built == .off && !hal.ioRunning
              && !hal.hogHeld,
              "\(label): off holds nothing")
        check(hal.deviceVolume <= 0.25,
              "\(label): off volume safe")
    }
    if hal.ioRunning && model.actual == .pcm {
        check(hal.deviceVolume <= 0.25,
              "\(label): PCM IO volume safe")
    }
}

// Planner: X -> Off -> Y shape, descend-only, direct
// Off -> DoP build (stage 7, no PCM leg).
func testPlanner() {
    check(ReconcilePlanner.want(intent: .dop,
          suspended: [.sleep]) == .off, "planner want sleep")
    check(ReconcilePlanner.want(intent: .dop,
          suspended: []) == .dop, "planner want awake")
    let cross = ReconcilePlanner.plan(
        actual: .dop, target: .pcm, pipelineLive: true,
        descendOnly: false)
    check(cross == [.teardown, .build(.pcm)],
          "planner dop->off->pcm")
    let down = ReconcilePlanner.plan(
        actual: .dop, target: .off, pipelineLive: true,
        descendOnly: false)
    check(down == [.teardown], "planner dop->off")
    let idle = ReconcilePlanner.plan(
        actual: .off, target: .off, pipelineLive: false,
        descendOnly: true)
    check(idle.isEmpty, "planner idle descend is empty")
    let liveOff = ReconcilePlanner.plan(
        actual: .off, target: .off, pipelineLive: true,
        descendOnly: true)
    check(liveOff == [.teardown],
          "planner live pipeline under off tears down")
    let crossUp = ReconcilePlanner.plan(
        actual: .pcm, target: .dop, pipelineLive: true,
        descendOnly: false)
    check(crossUp == [.teardown, .build(.dop)],
          "planner pcm->off->dop")
    let direct = ReconcilePlanner.plan(
        actual: .off, target: .dop, pipelineLive: false,
        descendOnly: false)
    check(direct == [.build(.dop)],
          "planner off->dop direct, no PCM leg")
    let liveOffUp = ReconcilePlanner.plan(
        actual: .off, target: .dop, pipelineLive: true,
        descendOnly: false)
    check(liveOffUp == [.teardown, .build(.dop)],
          "planner live pipeline under off tears down first")
}

// Intent survives sleep/wake/device loss; user wins.
// Includes the known regression: re-sleep during the wake
// readiness wait must keep the restore target (intent),
// and a stale wake callback must not clear suspension.
func testIntentAndRegression() {
    let pair = makeModel()
    let model = pair.0
    let hal = pair.1
    model.userSelect(.dop)
    check(model.actual == .dop, "select dop builds")
    model.willSleep()
    check(model.intent == .dop && model.actual == .off,
          "sleep keeps intent, actual off")
    model.wakeSettling()
    let stale: Int = model.generation
    model.willSleep()
    check(model.intent == .dop,
          "re-sleep during wake wait keeps intent")
    model.didWakeReady(generation: stale)
    check(model.actual == .off
          && !model.suspended.isEmpty,
          "stale wake callback ignored")
    model.didWakeReady(generation: model.generation)
    check(model.actual == .dop, "wake restores intent")
    model.deviceLost()
    check(model.intent == .dop && model.actual == .off,
          "device loss keeps intent")
    model.userSelect(.pcm)
    check(model.intent == .pcm && model.actual == .off,
          "user wins while device missing")
    model.deviceFound()
    check(model.actual == .pcm,
          "device return builds latest intent")
    checkInvariants(model, hal, "intent")
}

// Build failure (incl. injected 35) converges to Off with
// no fallback chain; next user selection retries cleanly.
func testFailureConvergence() {
    let pair = makeModel()
    let model = pair.0
    let hal = pair.1
    hal.failNextBuilds = 1
    model.userSelect(.dop)
    check(model.actual == .off && model.lastBuildFailed,
          "failed build settles off")
    let builds: Int = hal.calls.filter {
        $0.hasPrefix("build")
    }.count
    check(builds == 1, "no fallback build chain")
    checkInvariants(model, hal, "failure")
    model.userSelect(.dop)
    check(model.actual == .dop, "retry after failure")
    checkInvariants(model, hal, "failure retry")
}

// Deterministic random event sequences: properties must
// hold after every event, whatever the order.
struct Lcg {
    var state: UInt64
    mutating func next(_ bound: Int) -> Int {
        state = state &* 6364136223846793005
            &+ 1442695040888963407
        return Int((state >> 33) % UInt64(bound))
    }
}

func testRandomSequences() {
    var rng = Lcg(state: 0x4C696C696E)
    let layers: [StateLayer] = [.off, .pcm, .dop]
    for sequence in 0..<200 {
        let pair = makeModel()
        let model = pair.0
        let hal = pair.1
        var intentBefore: StateLayer = model.intent
        for step in 0..<60 {
            let event: Int = rng.next(8)
            let userEvent: Bool = event == 0
            if event == 0 {
                model.userSelect(layers[rng.next(3)])
            } else if event == 1 {
                model.willSleep()
            } else if event == 2 {
                model.wakeSettling()
            } else if event == 3 {
                model.didWakeReady(
                    generation: model.generation)
            } else if event == 4 {
                // Stale wake callback.
                model.didWakeReady(
                    generation: model.generation - 1)
            } else if event == 5 {
                model.deviceLost()
            } else if event == 6 {
                model.deviceFound()
            } else {
                hal.failNextBuilds = 1
                model.userSelect(layers[rng.next(3)])
            }
            if !userEvent && event != 7 {
                check(model.intent == intentBefore,
                      "random \(sequence)/\(step): "
                      + "intent unchanged by system event")
            }
            intentBefore = model.intent
            checkInvariants(model, hal,
                            "random \(sequence)/\(step)")
            if failures > 20 {
                return
            }
        }
    }
}

// Entry point. swiftc allows top-level statements only
// in a file named main.swift; this file is compiled
// alongside StateMachine.swift, so use @main instead.
@main
struct StateMachinePropertyTests {
    static func main() {
        testPlanner()
        testIntentAndRegression()
        testFailureConvergence()
        testRandomSequences()
        if failures == 0 {
            print("state machine property tests: all passed")
        } else {
            print("state machine property tests: "
                  + "\(failures) failure(s)")
        }
        exit(failures == 0 ? 0 : 1)
    }
}
