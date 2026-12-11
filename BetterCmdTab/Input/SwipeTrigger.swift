import AppKit
import os

/// Experimental: detects trackpad swipes without the keyboard.
///
/// Reads raw trackpad contacts via Apple's private `MultitouchSupport`
/// framework — the same mechanism BetterTouchTool / Swish use. Unlike the public
/// `NSEvent` `.swipe` monitor (which only fires when the user has set Trackpad →
/// "Swipe between pages" to three fingers, and isn't reliably delivered to a
/// background app), this works out of the box and regardless of which app is
/// frontmost.
///
/// The gesture is continuous: while exactly the set number of fingers (3 or 4) stays
/// down, horizontal travel is accumulated and emits one step per
/// `MTGesture.stepDistance` moved, so a single slide can advance several apps.
/// Direction is configurable. The four-finger down mode opens once per touch.
///
/// Because it's a private framework the symbols and the contact-frame struct
/// layout are undocumented and could change between macOS releases — that's why
/// the feature is off by default and labeled experimental. Everything is loaded
/// with `dlopen`/`dlsym` so a missing or renamed symbol degrades to "feature
/// unavailable" instead of crashing at launch.
@MainActor
final class SwipeTrigger {
    /// `+1` for a swipe that should advance forward, `-1` for backward.
    var onSwipe: (Int) -> Void = { _ in }

    /// `+1` for a slide down a row, `-1` for up. Never fires in one-shot modes.
    var onRowSwipe: (Int) -> Void = { _ in }

    /// Open the switcher once on a four-finger swipe down.
    var onOpen: () -> Void = {}
    var onDismiss: (UInt64) -> Void = { _ in }

    /// Called when the gesture ends (all fingers lifted) and the
    /// "commit on release" option is on — the switcher commits its selection.
    var onCommit: () -> Void = {}

    /// The currently-installed trigger. The C contact callback can't capture
    /// `self`, so it hops to the main actor and forwards through this.
    fileprivate static weak var active: SwipeTrigger?

    /// Live multitouch devices we registered a callback on (built-in trackpad
    /// plus any Magic Trackpads connected when the feature was enabled).
    private var devices: [UnsafeMutableRawPointer] = []

    /// `true` once a callback is live on at least one multitouch device. Stays
    /// `false` when no trackpad is present (or MultitouchSupport is unavailable),
    /// so the controller can skip arming the space-swipe suppressor — there is no
    /// gesture to suppress, and the native three-finger swipe keeps working.
    var isInstalled: Bool { !devices.isEmpty }

    func setEnabled(_ enabled: Bool) {
        if enabled { install() } else { uninstall() }
    }

    /// When `true`, sliding right moves the selection left and vice versa.
    func setReverseDirection(_ reverse: Bool) {
        MTGesture.setReverse(reverse)
    }

    /// When `true`, lifting all fingers commits the current selection; when
    /// `false` (default) the switcher stays open to commit with a click/Return.
    func setCommitOnRelease(_ commit: Bool) {
        MTGesture.setCommitOnRelease(commit)
    }

    /// Sets how far fingers must travel to advance one app, from a 1–10
    /// sensitivity level. Higher = more sensitive = shorter travel per step.
    func setSensitivity(_ level: Int) {
        MTGesture.setSensitivity(level)
    }

    func setDistancePercent(_ percent: Int) {
        MTGesture.setDistancePercent(percent)
    }

    func setMode(_ mode: SwipeMode) {
        MTGesture.reset(mode: mode)
    }

    func setFingerCount(_ count: Int) {
        MTGesture.setFingerCount(count)
    }

    private func install() {
        guard devices.isEmpty else { return }
        guard let api = MultitouchAPI.shared else {
            Log.priv.error("MultitouchSupport unavailable — swipe trigger disabled")
            return
        }
        guard let list = api.createList()?.takeRetainedValue() else { return }

        SwipeTrigger.active = self
        MTGesture.reset()

        let count = CFArrayGetCount(list)
        for i in 0..<count {
            guard let raw = CFArrayGetValueAtIndex(list, i) else { continue }
            let device = UnsafeMutableRawPointer(mutating: raw)
            // Own the MTDeviceRef for the registration's lifetime. The list
            // array (released at scope exit) holds the only guaranteed retain;
            // MTDeviceStop's run-thread teardown drops the framework's own
            // retain before MTUnregisterContactFrameCallback touches the
            // device, so without this the uninstall path writes to a freed
            // CF object.
            _ = Unmanaged<AnyObject>.fromOpaque(device).retain()
            api.registerCallback(device, multitouchSwipeCallback)
            api.start(device, 0)
            devices.append(device)
        }
        if devices.isEmpty {
            SwipeTrigger.active = nil
        }
    }

    private func uninstall() {
        // Invalidate actions already queued from the private callback before
        // detaching it. Their generation check on main then cannot deliver an
        // old gesture into a later re-enable session.
        MTGesture.reset()
        guard !devices.isEmpty, let api = MultitouchAPI.shared else {
            devices.removeAll()
            if SwipeTrigger.active === self { SwipeTrigger.active = nil }
            return
        }
        for device in devices {
            // Unregister while the device is still valid, then stop; release
            // last — it balances the retain taken in `install()`.
            api.unregisterCallback(device, multitouchSwipeCallback)
            api.stop(device)
            Unmanaged<AnyObject>.fromOpaque(device).release()
        }
        devices.removeAll()
        if SwipeTrigger.active === self { SwipeTrigger.active = nil }
    }

    nonisolated deinit {
        tearDownOnMainActor { uninstall() }
    }

    /// Called on the main actor from the contact callback once a swipe is
    /// recognized; routes to the live trigger's handler.
    fileprivate static func deliver(_ direction: Int) {
        active?.onSwipe(direction)
    }

    fileprivate static func deliverRow(_ direction: Int) {
        active?.onRowSwipe(direction)
    }

    fileprivate static func deliverOpen() {
        active?.onOpen()
    }

    fileprivate static func deliverDismiss(_ session: UInt64) {
        active?.onDismiss(session)
    }

    /// Called on the main actor when a gesture ends and commit-on-release is on.
    fileprivate static func deliverCommit() {
        active?.onCommit()
    }
}

// MARK: - Private MultitouchSupport bindings

/// Opaque device handle (`MTDeviceRef`).
private typealias MTDeviceRef = UnsafeMutableRawPointer

/// `int callback(int device, MTTouch *contacts, int numContacts, double timestamp, int frame)`.
/// `contacts` points at a C array of contact-frame structs; we read fields by
/// explicit byte offset (see `MTGesture`) rather than mirroring the whole struct.
private typealias MTContactCallback = @convention(c) (Int32, UnsafeRawPointer?, Int32, Double, Int32) -> Int32

/// `dlopen`/`dlsym` view of the handful of MultitouchSupport entry points we
/// need. Resolved once; `nil` if the framework or any symbol is missing.
private struct MultitouchAPI: @unchecked Sendable {
    typealias CreateListFn = @convention(c) () -> Unmanaged<CFMutableArray>?
    typealias RegisterFn = @convention(c) (MTDeviceRef, MTContactCallback) -> Void
    typealias UnregisterFn = @convention(c) (MTDeviceRef, MTContactCallback) -> Void
    typealias StartFn = @convention(c) (MTDeviceRef, Int32) -> Void
    typealias StopFn = @convention(c) (MTDeviceRef) -> Void

    let createList: CreateListFn
    let registerCallback: RegisterFn
    let unregisterCallback: UnregisterFn
    let start: StartFn
    let stop: StopFn
    /// Keep the image loaded for as long as its function pointers can be called.
    /// A partially-resolved image is closed on the failure path in `load()`.
    private let handle: UnsafeMutableRawPointer

    static let shared: MultitouchAPI? = load()

    private static func load() -> MultitouchAPI? {
        let path = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"
        guard let handle = dlopen(path, RTLD_LAZY) else { return nil }
        var loaded = false
        defer {
            if !loaded { dlclose(handle) }
        }
        func sym<T>(_ name: String, _ type: T.Type) -> T? {
            guard let p = dlsym(handle, name) else { return nil }
            return unsafeBitCast(p, to: T.self)
        }
        guard
            let createList = sym("MTDeviceCreateList", CreateListFn.self),
            let register = sym("MTRegisterContactFrameCallback", RegisterFn.self),
            let unregister = sym("MTUnregisterContactFrameCallback", UnregisterFn.self),
            let start = sym("MTDeviceStart", StartFn.self),
            let stop = sym("MTDeviceStop", StopFn.self)
        else { return nil }
        let api = MultitouchAPI(
            createList: createList,
            registerCallback: register,
            unregisterCallback: unregister,
            start: start,
            stop: stop,
            handle: handle
        )
        loaded = true
        return api
    }
}

// MARK: - Gesture recognition (runs on the MultitouchSupport callback thread)

/// Byte layout of the contact-frame struct, stable across macOS releases:
/// the `normalized` readout (position then velocity, each two `Float`s) starts
/// at offset 32, so the normalized position x lives at 32 and y at 36. Each
/// contact is 96 bytes. We only read the normalized position, so we avoid
/// mirroring the rest.
private enum MTLayout {
    static let stride = 96
    static let normalizedPosX = 32
    static let normalizedPosY = 36
}

/// Per-gesture state shared by MultitouchSupport callbacks and main-actor
/// preference updates. Private-framework callbacks are not documented to use a
/// single thread (and separate devices may call concurrently), so every field —
/// including the read/modify/write accumulator — lives behind one unfair lock.
/// One lock acquisition per contact frame is cheaper than dispatching the frame
/// and makes configuration changes immediately coherent with gesture handling.
enum MTGesture {
    /// Sensitivity 1 (least) → longest travel per step; 10 (most) → shortest.
    /// The 1–10 level is mapped linearly between these bounds.
    static let leastSensitiveStep: Float = 0.10
    static let mostSensitiveStep: Float = 0.025
    static let defaultSensitivityLevel = 5

    /// Travel per app step for a 1–10 sensitivity level (clamped).
    static func stepDistance(forLevel level: Int) -> Float {
        let clamped = min(10, max(1, level))
        let t = Float(clamped - 1) / 9  // 0 at level 1 … 1 at level 10
        return leastSensitiveStep - t * (leastSensitiveStep - mostSensitiveStep)
    }

    /// Normalized travel needed to trigger a one-shot swipe action.
    static let oneShotThreshold: Float = 0.08
    /// The minimum allows direction detection before a vertical swipe completes.
    static let swipeDistancePercentRange = 8...30
    static let defaultSwipeDistancePercent = 10
    /// Silence from the latched device beyond this (seconds) lets another device
    /// take over. Gesture frames arrive at ≥60 Hz, so this is far longer than any
    /// real inter-frame gap — only a truly dead device crosses it.
    static let latchStaleWindow: Double = 0.5
    /// Steps wait this long after the fingers land, so a late fourth finger rejects first (#259).
    /// shortcut: 50 ms is a guess, size it from real four-finger landings on a trackpad.
    static let settleWindow: Double = 0.05

    struct MissionControlProbe: Sendable {
        let generation: UInt64
        let touch: UInt64
    }

    private enum DownSwipe: Sendable {
        case blocked, checking, waitingToOpen, allowed
    }

    private enum VerticalDirection: Sendable {
        case down, up, other
    }

    private struct State: Sendable {
        /// Bumped at every install/uninstall/reset boundary. An action carries
        /// the generation that recognized it so a delayed main-queue hop cannot
        /// target a newer trigger session.
        var generation: UInt64 = 1
        var stepDistance = MTGesture.stepDistance(forLevel: defaultSensitivityLevel)
        var verticalSwipeDistance = Float(defaultSwipeDistancePercent) / 100
        /// A swipe gesture has begun and not yet fully lifted. Survives a brief
        /// drop below `fingerCount` fingers so finger flicker does not end it.
        var active = false
        var tracking = false
        var lastX: Float = 0
        var lastY: Float = 0
        var accumulator: Float = 0
        var rowAccumulator: Float = 0
        var reverse = false
        var commitOnRelease = false
        var mode: SwipeMode = .openSwitcher
        var fingerCount = 3
        var fired = false
        var touch: UInt64 = 0
        var downSwipe: DownSwipe = .blocked
        var verticalDirection: VerticalDirection?
        var presentedSwipeSession: UInt64?
        var touchedSwipeSession: UInt64?
        /// Set once more than `fingerCount` fingers touch: that touch is another
        /// gesture, such as a four-finger Space swipe (#259), until every finger lifts.
        var rejected = false
        /// This touch moved the selection, so its lift still commits after an extra finger rejects it.
        var stepped = false
        /// The touch on the pad, or the last one to lift, is this gesture's. Kept past the
        /// lift, briefly: a system Space swipe can send phases after the fingers leave.
        var ownsTouch = false
        /// Uptime (ns) when the gesture's own touch lifted.
        var ownedLiftAt: UInt64 = 0
        /// Frame time when the touch first held exactly `fingerCount` fingers.
        var activeSince: Double = 0
        /// Device the current gesture is latched to (`-1` = none).
        var latchedDevice: Int32 = -1
        /// Timestamp of the latched device's most recent frame.
        var latchedAt: Double = 0
    }

    struct Action: Sendable {
        /// Signed number of selection steps. Positive means forward.
        var steps = 0
        /// Signed number of row steps. Positive means down.
        var rows = 0
        var open = false
        var dismissSession: UInt64?
        var commit = false
        var generation: UInt64 = 0
        var missionControlProbe: MissionControlProbe?
        static let none = Action()
    }

    private static let state = OSAllocatedUnfairLock<State>(initialState: State())

    static func setReverse(_ reverse: Bool) {
        state.withLock { $0.reverse = reverse }
    }

    static func setCommitOnRelease(_ commit: Bool) {
        state.withLock { $0.commitOnRelease = commit }
    }

    static func setSensitivity(_ level: Int) {
        let distance = stepDistance(forLevel: level)
        state.withLock { $0.stepDistance = distance }
    }

    static func setDistancePercent(_ percent: Int) {
        let clamped = min(swipeDistancePercentRange.upperBound, max(swipeDistancePercentRange.lowerBound, percent))
        state.withLock { $0.verticalSwipeDistance = Float(clamped) / 100 }
    }

    static func setFingerCount(_ count: Int) {
        state.withLock { $0.fingerCount = count }
    }

    static func setPresentedSwipeSession(_ session: UInt64?) {
        state.withLock { $0.presentedSwipeSession = session }
    }

    static var suppressesVerticalSwipe: Bool {
        state.withLock { $0.mode == .openSwitcherDown && $0.presentedSwipeSession != nil }
    }

    static func reset(mode: SwipeMode? = nil) {
        state.withLock { current in
            if let mode, mode == current.mode { return }
            let config = (
                current.stepDistance,
                current.reverse,
                current.commitOnRelease,
                mode ?? current.mode,
                current.fingerCount,
                current.verticalSwipeDistance
            )
            var nextGeneration = current.generation &+ 1
            if nextGeneration == 0 { nextGeneration = 1 }
            current = State()
            current.generation = nextGeneration
            current.stepDistance = config.0
            current.reverse = config.1
            current.commitOnRelease = config.2
            current.mode = config.3
            current.fingerCount = config.4
            current.verticalSwipeDistance = config.5
        }
    }

    /// Read by `SpaceSwipeSuppressor` on its tap thread.
    static var ownsTouch: Bool {
        ownsTouch(now: DispatchTime.now().uptimeNanoseconds)
    }

    /// Ownership outlives the lift by `latchStaleWindow` only: a pad connected after
    /// `install()` sends no frame that would clear it, so its Space swipes must pass.
    static func ownsTouch(now: UInt64) -> Bool {
        state.withLock { s in
            s.ownsTouch && (s.active || now &- s.ownedLiftAt < UInt64(latchStaleWindow * 1_000_000_000))
        }
    }

    static func isCurrent(generation: UInt64) -> Bool {
        generation != 0 && state.withLock { $0.generation == generation }
    }

    static func missionControlChecked(_ probe: MissionControlProbe, isOpen: Bool) -> Action {
        state.withLock { state in
            guard state.generation == probe.generation, state.touch == probe.touch,
                  state.downSwipe == .checking || state.downSwipe == .waitingToOpen else { return .none }
            let shouldOpen = !isOpen && state.downSwipe == .waitingToOpen
            state.downSwipe = isOpen ? .blocked : .allowed
            return Action(open: shouldOpen, generation: state.generation)
        }
    }

    /// Consume one contact frame and return work to deliver after releasing the
    /// lock. `position` is pre-read from the callback's transient C buffer, so no
    /// unsafe pointer crosses into the lock closure.
    static func consume(
        device: Int32,
        contactCount: Int32,
        position: (x: Float, y: Float)?,
        timestamp: Double
    ) -> Action {
        state.withLock { state in
            let opensDown = state.mode == .openSwitcherDown
            let fingerCount = opensDown ? 4 : state.fingerCount
            if state.latchedDevice != -1, device != state.latchedDevice {
                guard contactCount >= fingerCount,
                      timestamp.isFinite,
                      timestamp - state.latchedAt > latchStaleWindow else {
                    return .none
                }
                state.latchedDevice = -1
                state.tracking = false
                state.active = false
                state.rejected = false
                state.stepped = false
                state.accumulator = 0
                state.rowAccumulator = 0
                state.fired = false
                state.downSwipe = .blocked
                state.verticalDirection = nil
            }
            // A malformed private-framework timestamp must not poison stale-
            // device takeover forever. Preserve the last valid frame time.
            if timestamp.isFinite { state.latchedAt = timestamp }

            if contactCount > fingerCount {
                state.rejected = true
                state.active = false
                state.latchedDevice = device
                state.downSwipe = .blocked
            }

            if !state.rejected, contactCount == fingerCount, let position {
                // Reject before latching/storing `lastX`. In one-shot mode a
                // NaN accumulator never crosses either threshold and otherwise
                // remains poisoned until lift.
                guard position.x.isFinite, position.y.isFinite else {
                    state.tracking = false
                    state.accumulator = 0
                    state.rowAccumulator = 0
                    return .none
                }
                state.latchedDevice = device
                let newTouch = !state.active
                if newTouch { state.activeSince = timestamp }
                state.active = true
                state.ownsTouch = !opensDown
                if !state.tracking {
                    state.tracking = true
                    state.lastX = position.x
                    state.lastY = position.y
                    if opensDown && newTouch {
                        state.touchedSwipeSession = state.presentedSwipeSession
                        if state.touchedSwipeSession != nil { return .none }
                        // Snapshot before macOS can start dismissing its overlay.
                        // Keep that answer for this touch, even once the overlay disappears.
                        state.touch &+= 1
                        state.downSwipe = .checking
                        return Action(
                            missionControlProbe: MissionControlProbe(generation: state.generation, touch: state.touch)
                        )
                    }
                    return .none
                }

                state.accumulator += position.x - state.lastX
                state.rowAccumulator += position.y - state.lastY
                state.lastX = position.x
                state.lastY = position.y
                if timestamp - state.activeSince < settleWindow { return .none }
                if opensDown {
                    guard state.verticalDirection == nil else { return .none }
                    let horizontal = abs(state.accumulator)
                    let vertical = abs(state.rowAccumulator)
                    guard max(horizontal, vertical) >= oneShotThreshold else { return .none }
                    // A reversal must not turn a system gesture into an open.
                    if vertical <= horizontal * 1.25 {
                        state.verticalDirection = .other
                    } else {
                        state.verticalDirection = state.rowAccumulator < 0 ? .down : .up
                    }
                    return .none
                }
                let rightward = state.reverse ? -1 : 1

                if state.mode != .openSwitcher {
                    guard !state.fired else { return .none }
                    if state.accumulator >= oneShotThreshold {
                        state.fired = true
                        state.stepped = true
                        return Action(steps: rightward, generation: state.generation)
                    }
                    if state.accumulator <= -oneShotThreshold {
                        state.fired = true
                        state.stepped = true
                        return Action(steps: -rightward, generation: state.generation)
                    }
                    return .none
                }

                // A step on one axis drops the other axis's drift, so a long
                // horizontal slide never banks a stray row step, and vice versa.
                let physicalSteps = takeWholeSteps(from: &state.accumulator, distance: state.stepDistance)
                if physicalSteps != 0 {
                    state.rowAccumulator = 0
                    state.stepped = true
                    return Action(steps: physicalSteps * rightward, generation: state.generation)
                }
                let rowSteps = takeWholeSteps(from: &state.rowAccumulator, distance: state.stepDistance)
                if rowSteps != 0 {
                    state.accumulator = 0
                    state.stepped = true
                }
                // Normalized y grows upward, so an upward slide is a row up (-1).
                return Action(rows: -rowSteps, generation: state.generation)
            }

            if !state.active, contactCount > 0 { state.ownsTouch = false }
            state.tracking = false
            guard contactCount == 0 else { return .none }
            let shouldCommit = !opensDown && (state.active || state.stepped) && state.commitOnRelease
            var action = Action(commit: shouldCommit, generation: state.generation)
            if opensDown && state.active && !state.rejected {
                let dy = state.rowAccumulator
                if abs(dy) > abs(state.accumulator) * 1.25 {
                    if let session = state.touchedSwipeSession {
                        if session == state.presentedSwipeSession,
                           state.verticalDirection == .up, dy >= state.verticalSwipeDistance {
                            action.dismissSession = session
                        }
                    } else if state.presentedSwipeSession == nil,
                              state.verticalDirection == .down, -dy >= state.verticalSwipeDistance {
                        if state.downSwipe == .checking { state.downSwipe = .waitingToOpen }
                        action.open = state.downSwipe == .allowed
                    }
                }
            }
            if state.active { state.ownedLiftAt = DispatchTime.now().uptimeNanoseconds }
            state.active = false
            state.rejected = false
            state.stepped = false
            state.accumulator = 0
            state.rowAccumulator = 0
            state.fired = false
            state.verticalDirection = nil
            state.touchedSwipeSession = nil
            state.latchedDevice = -1
            if state.downSwipe != .waitingToOpen { state.downSwipe = .blocked }
            return action
        }
    }

    /// Removes the whole steps `accumulator` holds and returns them signed,
    /// in one calculation instead of a loop on the private callback thread.
    private static func takeWholeSteps(from accumulator: inout Float, distance: Float) -> Int {
        guard accumulator.isFinite, distance.isFinite, distance > 0 else {
            accumulator = 0
            return 0
        }
        let quotient = accumulator / distance
        // Normalized contact coordinates make |quotient| tiny. Clamp a
        // malformed private-framework frame so conversion cannot trap or
        // enqueue an unbounded burst onto the main thread.
        let bounded = min(16, max(-16, quotient))
        let steps = Int(bounded.rounded(.towardZero))
        if quotient != bounded {
            accumulator = 0
        } else if steps != 0 {
            accumulator -= Float(steps) * distance
        }
        return steps
    }
}

/// Hop the frame's coalesced steps to the main actor and into the live trigger.
private func mtEmitSteps(_ signedCount: Int, generation: UInt64, deliver: @escaping @MainActor (Int) -> Void) {
    guard signedCount != 0 else { return }
    DispatchQueue.main.async {
        MainActor.assumeIsolated {
            guard MTGesture.isCurrent(generation: generation) else { return }
            let direction = signedCount > 0 ? 1 : -1
            for _ in 0..<abs(signedCount) {
                deliver(direction)
            }
        }
    }
}

/// Hop an open or commit to the main actor.
private func mtEmitAction(generation: UInt64, deliver: @escaping @MainActor () -> Void) {
    DispatchQueue.main.async {
        MainActor.assumeIsolated {
            guard MTGesture.isCurrent(generation: generation) else { return }
            deliver()
        }
    }
}

private let missionControlQueue = DispatchQueue(label: "pro.bettercmdtab.mission-control", qos: .userInteractive)

/// `@convention(c)` contact-frame callback. Non-capturing, so it can be passed
/// as a C function pointer. While the set fingers stay down it accumulates
/// horizontal and vertical travel and emits one step per `stepDistance` moved,
/// so continuing to slide keeps moving the selection. Other modes fire once.
private func multitouchSwipeCallback(
    _ device: Int32,
    _ contacts: UnsafeRawPointer?,
    _ numContacts: Int32,
    _ timestamp: Double,
    _ frame: Int32
) -> Int32 {
    var position: (x: Float, y: Float)?
    if let contacts, (3...4).contains(numContacts) {
        // Average the normalized position of every participating contact.
        var sumX: Float = 0
        var sumY: Float = 0
        for i in 0..<Int(numContacts) {
            let base = contacts.advanced(by: i * MTLayout.stride)
            sumX += base.loadUnaligned(fromByteOffset: MTLayout.normalizedPosX, as: Float.self)
            sumY += base.loadUnaligned(fromByteOffset: MTLayout.normalizedPosY, as: Float.self)
        }
        position = (sumX / Float(numContacts), sumY / Float(numContacts))
    }
    let action = MTGesture.consume(
        device: device,
        contactCount: numContacts,
        position: position,
        timestamp: timestamp
    )
    if let probe = action.missionControlProbe {
        missionControlQueue.async {
            let result = MTGesture.missionControlChecked(probe, isOpen: MissionControl.isOpen())
            if result.open { mtEmitAction(generation: result.generation, deliver: SwipeTrigger.deliverOpen) }
        }
    }
    mtEmitSteps(action.steps, generation: action.generation, deliver: SwipeTrigger.deliver)
    mtEmitSteps(action.rows, generation: action.generation, deliver: SwipeTrigger.deliverRow)
    if action.open { mtEmitAction(generation: action.generation, deliver: SwipeTrigger.deliverOpen) }
    if let session = action.dismissSession {
        mtEmitAction(generation: action.generation) { SwipeTrigger.deliverDismiss(session) }
    }
    if action.commit { mtEmitAction(generation: action.generation, deliver: SwipeTrigger.deliverCommit) }
    return 0
}
