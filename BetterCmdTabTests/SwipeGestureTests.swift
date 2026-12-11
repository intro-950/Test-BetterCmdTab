import CoreGraphics
import Dispatch
import Testing
@testable import BetterCmdTab

// One suite: every case drives the process-wide MTGesture state, so they cannot run in parallel.
@Suite("Swipe gesture", .serialized)
struct SwipeGestureTests {
    private typealias CGS = SpaceSwipeSuppressor.CGS

    private func frame(fingers: Int32 = 3, x: Float = 0.5, y: Float = 0.5, device: Int32 = 1, at time: Double) -> MTGesture.Action {
        MTGesture.consume(device: device, contactCount: fingers, position: fingers >= 3 ? (x, y) : nil, timestamp: time)
    }

    private func spaceSwipe(phase: Int64, motion: Int64 = CGS.motionHorizontal) throws -> CGEvent {
        let event = try #require(CGEvent(source: nil))
        // kCGSEventType (field 55) first: the gesture fields only stick on a dock-control event.
        event.setIntegerValueField(unsafeBitCast(UInt32(55), to: CGEventField.self), value: Int64(CGS.eventDockControl))
        event.setIntegerValueField(unsafeBitCast(CGS.fieldHIDType, to: CGEventField.self), value: CGS.hidDockSwipe)
        event.setIntegerValueField(unsafeBitCast(CGS.fieldSwipeMotion, to: CGEventField.self), value: motion)
        event.setIntegerValueField(unsafeBitCast(CGS.fieldPhase, to: CGEventField.self), value: phase)
        event.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
        return event
    }

    private func startScrubbing(fingers: Int = 3) {
        MTGesture.reset(mode: .openSwitcher)
        MTGesture.setFingerCount(fingers)
        MTGesture.setCommitOnRelease(true)
        MTGesture.setSensitivity(MTGesture.defaultSensitivityLevel)
        MTGesture.reset()
    }

    @Test("a four-finger swipe just over the minimum opens on lift without committing")
    func downOpensOnceWithoutCommitting() throws {
        startScrubbing()
        MTGesture.setReverse(true)
        defer { MTGesture.setReverse(false) }
        MTGesture.reset(mode: .openSwitcherDown)
        let probe = try #require(frame(fingers: 4, y: 0.84, at: 0).missionControlProbe)
        #expect(!MTGesture.missionControlChecked(probe, isOpen: false).open)
        let down = frame(fingers: 4, x: 0.52, y: 0.73, at: 0.06)
        #expect(!down.open && down.rows == 0 && down.steps == 0 && !down.commit)
        #expect(!MTGesture.ownsTouch)
        #expect(!frame(fingers: 4, y: 0.73, at: 0.08).open)
        #expect(!frame(fingers: 3, y: 0.73, at: 0.09).commit)
        let lift = frame(fingers: 0, at: 0.1)
        #expect(lift.open && !lift.commit)
        #expect(!frame(fingers: 0, at: 0.12).open)
    }

    @Test("a partial swipe or a retreat before lift cannot open",
          arguments: [[Float(0.86)], [0.82], [0.77], [0.17, 0.77]])
    func shortOrRetractedSwipeDoesNotOpen(positions: [Float]) throws {
        MTGesture.reset()
        MTGesture.reset(mode: .openSwitcherDown)
        let probe = try #require(frame(fingers: 4, y: 0.86, at: 0).missionControlProbe)
        _ = MTGesture.missionControlChecked(probe, isOpen: false)
        for (index, y) in positions.enumerated() {
            #expect(!frame(fingers: 4, y: y, at: 0.06 + Double(index) * 0.02).open)
        }
        #expect(!frame(fingers: 0, at: 0.12).open)
    }

    @Test("the configured distance controls opening and dismissal after reset",
          arguments: [(8, Float(0.085), true), (15, 0.12, false), (15, 0.16, true), (30, 0.29, false)])
    func configuredVerticalSwipeDistance(percent: Int, distance: Float, reachesThreshold: Bool) throws {
        MTGesture.setDistancePercent(percent)
        defer { MTGesture.setDistancePercent(MTGesture.defaultSwipeDistancePercent) }
        MTGesture.reset(mode: .openSwitcher)
        MTGesture.reset(mode: .openSwitcherDown)
        let probe = try #require(frame(fingers: 4, at: 0).missionControlProbe)
        _ = MTGesture.missionControlChecked(probe, isOpen: false)
        #expect(!frame(fingers: 4, y: 0.5 - distance, at: 0.06).open)
        #expect(frame(fingers: 0, at: 0.08).open == reachesThreshold)

        MTGesture.reset()
        MTGesture.setPresentedSwipeSession(10)
        defer { MTGesture.reset() }
        _ = frame(fingers: 4, at: 0.2)
        #expect(frame(fingers: 4, y: 0.5 + distance, at: 0.26).dismissSession == nil)
        #expect(frame(fingers: 0, at: 0.28).dismissSession == (reachesThreshold ? 10 : nil))
    }

    @Test("only the swipe that dismisses Mission Control is blocked during the closing animation")
    func missionControlDismissalDoesNotOpenSwitcher() throws {
        MTGesture.reset()
        MTGesture.reset(mode: .openSwitcherDown)
        let display = CGRect(x: 0, y: 0, width: 1470, height: 956)
        let active = MissionControl.isOverlay(owner: "WindowManager", layer: 19, bounds: display,
                                              displays: [display], acceptsDockShield: false)
        let closing = MissionControl.isOverlay(owner: "Dock", layer: 20, bounds: display,
                                               displays: [display], acceptsDockShield: false)
        #expect(active)
        #expect(!closing)
        let probe = try #require(frame(fingers: 4, y: 0.88, at: 0).missionControlProbe)
        #expect(!MTGesture.missionControlChecked(probe, isOpen: active).open)
        #expect(!frame(fingers: 4, y: 0.36, at: 0.06).open)
        // The system can close before the user finishes the swipe.
        #expect(!MTGesture.missionControlChecked(probe, isOpen: closing).open)
        #expect(!frame(fingers: 4, y: 0.2, at: 0.08).open)
        #expect(!frame(fingers: 0, at: 0.10).open)

        let nextProbe = try #require(frame(fingers: 4, y: 0.88, at: 0.2).missionControlProbe)
        _ = MTGesture.missionControlChecked(nextProbe, isOpen: closing)
        #expect(!frame(fingers: 4, y: 0.18, at: 0.26).open)
        #expect(frame(fingers: 0, at: 0.28).open)
    }

    @Test("a quick swipe waits for its own Mission Control snapshot")
    func swipeWaitsForItsOwnSnapshot() throws {
        MTGesture.reset()
        MTGesture.reset(mode: .openSwitcherDown)
        let closing = try #require(frame(fingers: 4, y: 0.88, at: 0).missionControlProbe)
        #expect(!frame(fingers: 4, y: 0.18, at: 0.06).open)
        _ = frame(fingers: 0, at: 0.08)

        let next = try #require(frame(fingers: 4, y: 0.88, at: 0.20).missionControlProbe)
        #expect(!frame(fingers: 4, y: 0.18, at: 0.26).open)
        #expect(!MTGesture.missionControlChecked(closing, isOpen: true).open)
        _ = frame(fingers: 0, at: 0.28)
        #expect(MTGesture.missionControlChecked(next, isOpen: false).open)
        #expect(!MTGesture.missionControlChecked(next, isOpen: false).open)
    }

    @Test("four fingers up dismiss only the switcher session visible when the touch began")
    func upwardSwipeDismissesPresentedSession() throws {
        MTGesture.reset()
        MTGesture.reset(mode: .openSwitcherDown)
        MTGesture.setPresentedSwipeSession(10)
        #expect(frame(fingers: 4, y: 0.25, at: 0).missionControlProbe == nil)
        #expect(frame(fingers: 4, y: 0.62, at: 0.06).dismissSession == nil)
        #expect(frame(fingers: 0, at: 0.1).dismissSession == 10)
        #expect(frame(fingers: 0, at: 0.12).dismissSession == nil)
        _ = frame(fingers: 4, y: 0.25, at: 0.2)
        MTGesture.setPresentedSwipeSession(11)
        _ = frame(fingers: 4, y: 0.62, at: 0.26)
        #expect(frame(fingers: 0, at: 0.3).dismissSession == nil)
    }

    @Test("a vertical Dock swipe stays suppressed through lift when it began over the swipe switcher")
    @MainActor func suppressorKeepsVerticalVerdict() throws {
        MTGesture.reset()
        MTGesture.reset(mode: .openSwitcherDown)
        let suppressor = SpaceSwipeSuppressor()
        func vertical(_ phase: Int64) throws -> CGEvent {
            try spaceSwipe(phase: phase, motion: CGS.motionVertical)
        }
        #expect(suppressor.handle(type: .null, event: try vertical(CGS.phaseBegan)) != nil)
        MTGesture.setPresentedSwipeSession(10)
        #expect(suppressor.handle(type: .null, event: try vertical(CGS.phaseEnded)) != nil)
        #expect(suppressor.handle(type: .null, event: try vertical(CGS.phaseBegan)) == nil)
        MTGesture.setPresentedSwipeSession(nil)
        #expect(suppressor.handle(type: .null, event: try vertical(CGS.phaseEnded)) == nil)
        #expect(suppressor.handle(type: .null, event: try vertical(CGS.phaseBegan)) != nil)
    }

    @Test("Mission Control uses a full-display shield and accepts Dock on legacy macOS only")
    func missionControlOverlayNeedsCoverage() {
        let display = CGRect(x: -1280, y: 120, width: 1280, height: 800)
        #expect(MissionControl.isOverlay(owner: "Dock", layer: 20, bounds: display, displays: [display],
                                         acceptsDockShield: true))
        #expect(!MissionControl.isOverlay(owner: "WindowManager", layer: 14, bounds: display, displays: [display],
                                          acceptsDockShield: false))
        #expect(!MissionControl.isOverlay(owner: "WindowManager", layer: 19,
                                          bounds: CGRect(x: 2823, y: 771, width: 66, height: 82), displays: [display],
                                          acceptsDockShield: false))
        #expect(!MissionControl.isOverlay(owner: "WindowManager", layer: 19,
                                          bounds: display.offsetBy(dx: 1280, dy: 0), displays: [display],
                                          acceptsDockShield: false))
    }

    @Test("upward, sideways and near-diagonal swipes never open, even after reversing",
          arguments: [(Float(0.52), Float(0.97)), (0.65, 0.78), (0.60, 0.71)])
    func otherDirectionsNeverOpen(x: Float, y: Float) throws {
        MTGesture.reset(mode: .openSwitcherDown)
        MTGesture.reset()
        let probe = try #require(frame(fingers: 4, y: 0.82, at: 0).missionControlProbe)
        _ = MTGesture.missionControlChecked(probe, isOpen: false)
        let action = frame(fingers: 4, x: x, y: y, at: 0.06)
        #expect(!action.open && action.rows == 0 && action.steps == 0)
        _ = frame(fingers: 4, y: 0.16, at: 0.08)
        let lift = frame(fingers: 0, at: 0.1)
        #expect(!lift.open && !lift.commit)
    }

    @Test("a downward swipe must have exactly four fingers and enough travel")
    func fingerCountAndDistance() {
        MTGesture.reset(mode: .openSwitcherDown)
        MTGesture.reset()
        _ = frame(fingers: 3, at: 0)
        #expect(!frame(fingers: 3, y: 0.3, at: 0.06).open)
        _ = frame(fingers: 4, at: 0.08)
        #expect(!frame(fingers: 4, y: 0.46, at: 0.14).open)
        _ = frame(fingers: 5, y: 0.45, at: 0.16)
        #expect(!frame(fingers: 4, y: 0.2, at: 0.2).open)
    }

    @Test("an upward slide steps a row up, a downward slide a row down")
    func verticalSlideStepsRows() {
        startScrubbing()
        let step = MTGesture.stepDistance(forLevel: MTGesture.defaultSensitivityLevel)
        _ = frame(at: 0)
        #expect(frame(y: 0.5 + step * 1.1, at: 0.06).rows == -1)
        #expect(frame(y: 0.5 - step * 0.2, at: 0.08).rows == 1)
    }

    @Test("a horizontal slide with vertical drift never banks a row step")
    func horizontalSlideDropsVerticalDrift() {
        startScrubbing()
        let step = MTGesture.stepDistance(forLevel: MTGesture.defaultSensitivityLevel)
        var rows = 0
        var steps = 0
        for i in 0...8 {
            let action = frame(x: 0.1 + Float(i) * step * 0.7, y: 0.5 + Float(i) * step * 0.3, at: Double(i) * 0.02)
            rows += action.rows
            steps += action.steps
        }
        #expect(steps == 5)
        #expect(rows == 0)
    }

    @Test("a fourth finger that lands before any travel rejects the touch (#259)")
    func extraFingerRejectsTheTouch() {
        startScrubbing(fingers: 3)
        let step = MTGesture.stepDistance(forLevel: MTGesture.defaultSensitivityLevel)
        // Fingers land one by one, so a four-finger swipe passes through three.
        var actions = [frame(fingers: 3, x: 0.1, at: 0)]
        for i in 0...10 {
            actions.append(frame(fingers: 4, x: 0.1 + Float(i) * step, at: 0.01 + Double(i) * 0.01))
        }
        actions.append(frame(fingers: 3, x: 0.8, at: 0.2))
        actions.append(frame(fingers: 3, x: 0.8 + step * 1.5, at: 0.21))
        actions.append(frame(fingers: 0, at: 0.22))
        #expect(actions.allSatisfy { $0.steps == 0 && $0.rows == 0 && !$0.commit })
        #expect(!MTGesture.ownsTouch)
    }

    @Test("three fingers that slide a step before the fourth lands never step (#259)")
    func lateFourthFingerNeverSteps() {
        startScrubbing(fingers: 3)
        let step = MTGesture.stepDistance(forLevel: MTGesture.defaultSensitivityLevel)
        let actions = [
            frame(fingers: 3, x: 0.1, at: 0),
            frame(fingers: 3, x: 0.1 + step * 1.5, at: 0.02),
            frame(fingers: 4, x: 0.1 + step * 2, at: 0.04),
            frame(fingers: 0, at: 0.06),
        ]
        #expect(actions.allSatisfy { $0.steps == 0 && $0.rows == 0 && !$0.commit })
    }

    @Test("a fourth finger after the swipe stepped still commits on lift")
    func extraFingerAfterAStepStillCommits() {
        startScrubbing(fingers: 3)
        let step = MTGesture.stepDistance(forLevel: MTGesture.defaultSensitivityLevel)
        _ = frame(fingers: 3, x: 0.1, at: 0)
        #expect(frame(fingers: 3, x: 0.1 + step * 1.1, at: 0.06).steps == 1)
        _ = frame(fingers: 4, x: 0.1 + step * 2, at: 0.08)
        #expect(frame(fingers: 0, at: 0.1).commit)
    }

    @Test("the next three-finger touch after a rejected one steps again")
    func rejectionEndsAtLift() {
        startScrubbing(fingers: 3)
        let step = MTGesture.stepDistance(forLevel: MTGesture.defaultSensitivityLevel)
        _ = frame(fingers: 4, x: 0.1, at: 0)
        _ = frame(fingers: 0, at: 0.01)
        _ = frame(fingers: 3, x: 0.1, at: 1)
        #expect(frame(fingers: 3, x: 0.1 + step * 1.1, at: 1.06).steps == 1)
        #expect(frame(fingers: 0, at: 1.07).commit)
    }

    @Test("another device's lift does not end a rejection")
    func rejectionLatchesTheDevice() {
        startScrubbing(fingers: 3)
        let step = MTGesture.stepDistance(forLevel: MTGesture.defaultSensitivityLevel)
        _ = frame(fingers: 4, x: 0.1, device: 1, at: 0)
        _ = frame(fingers: 0, device: 2, at: 0.01)
        _ = frame(fingers: 3, x: 0.1, device: 1, at: 0.02)
        #expect(frame(fingers: 3, x: 0.1 + step * 1.1, device: 1, at: 0.08).steps == 0)
    }

    @Test("a device that takes over from a stale rejected touch steps")
    func takeoverEndsTheRejection() {
        startScrubbing(fingers: 3)
        let step = MTGesture.stepDistance(forLevel: MTGesture.defaultSensitivityLevel)
        _ = frame(fingers: 4, x: 0.1, device: 1, at: 0)
        _ = frame(fingers: 3, x: 0.1, device: 2, at: 1)
        #expect(frame(fingers: 3, x: 0.1 + step * 1.1, device: 2, at: 1.06).steps == 1)
    }

    @Test("the gesture owns its touch past the lift, until another touch lands")
    func ownershipOutlivesTheLift() {
        startScrubbing(fingers: 3)
        _ = frame(fingers: 3, x: 0.1, at: 0)
        _ = frame(fingers: 0, at: 0.01)
        #expect(MTGesture.ownsTouch)
        _ = frame(fingers: 1, at: 1)
        #expect(!MTGesture.ownsTouch)
    }

    @Test("ownership of a lifted touch expires, so a pad the trigger never saw is not swallowed")
    func ownershipExpiresAfterTheLift() {
        startScrubbing(fingers: 3)
        _ = frame(fingers: 3, x: 0.1, at: 0)
        _ = frame(fingers: 0, at: 0.01)
        let lifted = DispatchTime.now().uptimeNanoseconds
        #expect(MTGesture.ownsTouch(now: lifted))
        #expect(!MTGesture.ownsTouch(now: lifted + 600_000_000))
    }

    @Test("with four fingers set, a three-finger swipe is not the gesture's")
    func fewerFingersAreNotOwned() {
        startScrubbing(fingers: 4)
        let step = MTGesture.stepDistance(forLevel: MTGesture.defaultSensitivityLevel)
        _ = frame(fingers: 4, x: 0.1, at: 0)
        _ = frame(fingers: 0, at: 0.01)
        _ = frame(fingers: 3, x: 0.1, at: 1)
        #expect(frame(fingers: 3, x: 0.1 + step * 1.1, at: 1.06).steps == 0)
        #expect(!MTGesture.ownsTouch)
    }

    @Test("the system Space swipe of an owned touch is swallowed, another touch's passes")
    @MainActor func suppressorSwallowsOnlyOwnedSwipes() throws {
        startScrubbing(fingers: 3)
        let suppressor = SpaceSwipeSuppressor()
        _ = frame(fingers: 3, x: 0.1, at: 0)
        #expect(suppressor.handle(type: .null, event: try spaceSwipe(phase: CGS.phaseBegan)) == nil)
        #expect(suppressor.handle(type: .null, event: try spaceSwipe(phase: CGS.phaseEnded)) == nil)
        _ = frame(fingers: 0, at: 0.01)
        _ = frame(fingers: 4, x: 0.1, at: 1)
        #expect(suppressor.handle(type: .null, event: try spaceSwipe(phase: CGS.phaseBegan)) != nil)
    }

    @Test("a finger that lands mid-swipe does not split the system Space swipe (#259)")
    @MainActor func suppressorKeepsTheBeganVerdict() throws {
        startScrubbing(fingers: 3)
        let suppressor = SpaceSwipeSuppressor()
        _ = frame(fingers: 3, x: 0.1, at: 0)
        #expect(suppressor.handle(type: .null, event: try spaceSwipe(phase: CGS.phaseBegan)) == nil)
        _ = frame(fingers: 4, x: 0.1, at: 0.01)
        #expect(!MTGesture.ownsTouch)
        #expect(suppressor.handle(type: .null, event: try spaceSwipe(phase: CGS.phaseEnded)) == nil)
    }
}
