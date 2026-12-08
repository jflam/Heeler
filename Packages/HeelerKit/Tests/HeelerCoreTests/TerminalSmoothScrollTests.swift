import CoreGraphics
import Testing
@testable import HeelerCore

@Suite("Terminal smooth sub-row scroll")
struct TerminalSmoothScrollTests {
    private let midLocal = TerminalSmoothScrollState.Bounds.local(
        total: 500, offset: 250, len: 40, cellHeight: 20, viewportHeight: 800)

    @Test("Sub-row drag translates smoothly without snapping a row")
    func subRowDragTranslatesContinuously() {
        var state = TerminalSmoothScrollState()
        let first = state.drag(deltaY: 6, bounds: midLocal)
        #expect(first.rows == 0)
        #expect(first.visualOffsetY == 6)
        #expect(!first.hitBoundary)

        let second = state.drag(deltaY: 7, bounds: midLocal)
        #expect(second.rows == 0)
        #expect(second.visualOffsetY == 13)
    }

    @Test("Crossing cell height emits exact row steps and preserves fractional remainder")
    func crossingCellHeightStepsAndWraps() {
        var state = TerminalSmoothScrollState()
        let step1 = state.drag(deltaY: 14, bounds: midLocal)
        #expect(step1.rows == 0)
        #expect(step1.visualOffsetY == 14)

        let step2 = state.drag(deltaY: 11, bounds: midLocal)
        #expect(step2.rows == 1)
        #expect(abs(step2.visualOffsetY - 5) < 0.001)

        let step3 = state.drag(deltaY: -30, bounds: midLocal)
        #expect(step3.rows == -1)
        #expect(abs(step3.visualOffsetY - (-5)) < 0.001)
    }

    @Test("Pulling past bottom boundary rubber-bands and springs smoothly back to zero")
    func bottomBoundaryRubberBandsAndSettles() {
        let atBottom = TerminalSmoothScrollState.Bounds.local(
            total: 200, offset: 160, len: 40, cellHeight: 20, viewportHeight: 800)
        var state = TerminalSmoothScrollState()

        let pull = state.drag(deltaY: -40, bounds: atBottom)
        #expect(pull.rows == 0)
        #expect(pull.hitBoundary)
        #expect(pull.visualOffsetY < 0 && pull.visualOffsetY > -40)
        #expect(state.needsSettle(isRemote: false))

        var velocity: CGFloat = 0
        var ticks = 0
        while state.tickFrame(velocityY: &velocity, dt: 1.0 / 120.0, bounds: atBottom) != nil {
            ticks += 1
            #expect(ticks < 300)
        }
        #expect(ticks > 10)
        #expect(state.rubberBandOffset == 0)
        #expect(state.visualOffsetY(for: atBottom) == 0)
    }

    @Test("Dragging out into rubber-band and back unwinds before scrolling")
    func rubberBandUnwindsBeforeScrolling() {
        let atBottom = TerminalSmoothScrollState.Bounds.local(
            total: 200, offset: 160, len: 40, cellHeight: 20, viewportHeight: 800)
        var state = TerminalSmoothScrollState()

        _ = state.drag(deltaY: -20, bounds: atBottom)
        #expect(state.rubberBandOffset == -20)

        let back = state.drag(deltaY: 12, bounds: atBottom)
        #expect(back.rows == 0)
        #expect(state.rubberBandOffset == -8)

        let pastZero = state.drag(deltaY: 15, bounds: atBottom)
        #expect(state.rubberBandOffset == 0)
        #expect(pastZero.rows == 0)
        #expect(abs(pastZero.visualOffsetY - 7) < 0.001)
    }

    @Test("Momentum coasts smoothly at 120Hz and rests cleanly on fractional sub-row")
    func momentumCoastsAt120Hz() {
        var state = TerminalSmoothScrollState()
        var velocity: CGFloat = 900
        var totalRows = 0
        var subPixelFrames = 0
        var ticks = 0

        while let step = state.tickFrame(velocityY: &velocity, dt: 1.0 / 120.0, bounds: midLocal) {
            totalRows += step.rows
            if step.rows == 0 && step.visualOffsetY != 0 {
                subPixelFrames += 1
            }
            ticks += 1
            #expect(ticks < 1_000)
        }

        #expect(totalRows > 10)
        #expect(subPixelFrames > 50)
        #expect(velocity == 0)
    }

    @Test("Remote alternate-screen TUI damps visual drag and springs back to zero on release")
    func remoteTUIDampedAndSettlesToZero() {
        let remote = TerminalSmoothScrollState.Bounds.remote(cellHeight: 20, viewportHeight: 800)
        var state = TerminalSmoothScrollState()

        let drag = state.drag(deltaY: 12, bounds: remote)
        #expect(drag.rows == 0)
        #expect(drag.visualOffsetY > 0 && drag.visualOffsetY < 12)
        #expect(state.needsSettle(isRemote: true))

        var velocity: CGFloat = 0
        var ticks = 0
        while state.tickFrame(velocityY: &velocity, dt: 1.0 / 120.0, bounds: remote) != nil {
            ticks += 1
            #expect(ticks < 300)
        }
        #expect(state.subRowOffset == 0)
        #expect(state.visualOffsetY(for: remote) == 0)
    }

    @Test("Reduce Motion disables boundary rubber-banding and remote visual deflection")
    func reduceMotionOmitsRubberBandAndRemoteDeflection() {
        let atBottom = TerminalSmoothScrollState.Bounds.local(
            total: 200, offset: 160, len: 40, cellHeight: 20, viewportHeight: 800, reduceMotion: true)
        var localState = TerminalSmoothScrollState()
        let pull = localState.drag(deltaY: -40, bounds: atBottom)
        #expect(pull.rows == 0)
        #expect(pull.hitBoundary)
        #expect(pull.visualOffsetY == 0)
        #expect(localState.rubberBandOffset == 0)
        #expect(!localState.needsSettle(isRemote: false))

        let remote = TerminalSmoothScrollState.Bounds.remote(
            cellHeight: 20, viewportHeight: 800, reduceMotion: true)
        var remoteState = TerminalSmoothScrollState()
        let drag = remoteState.drag(deltaY: 12, bounds: remote)
        #expect(drag.rows == 0)
        #expect(drag.visualOffsetY == 0)
    }
}
