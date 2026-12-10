import Testing
import Foundation
import CUnduckRender
@testable import Unduck

/// The gain ramp in the render core. Whatever Unduck does to the background
/// level - a key press, a call starting or ending, a rebuild - has to arrive as
/// a fade, never as a step: a step of +25 dB is what made hanging up hurt.
@Suite("Gain ramp")
struct GainRampTests {
    static let rate: Float = 48_000

    /// A state at `gain`, with a ceiling far above anything the tests play so
    /// the limiter never joins in.
    private func makeState(gain: Float) -> UnsafeMutablePointer<UnduckRenderState> {
        let state = UnsafeMutablePointer<UnduckRenderState>.allocate(capacity: 1)
        unduck_init(state, Self.rate, gain, 1_000)
        return state
    }

    /// Renders `frames` of a constant 0.001 into a planar stereo pair and returns
    /// the gain applied to each frame. `tapFrames` shorter than `frames` is a tap
    /// that came up short.
    @discardableResult
    private func render(_ state: UnsafeMutablePointer<UnduckRenderState>, frames: Int, tapFrames: Int? = nil) -> [Float] {
        let level: Float = 0.001
        let input = [Float](repeating: level, count: frames)
        var left = [Float](repeating: 0, count: frames)
        var right = [Float](repeating: 0, count: frames)
        input.withUnsafeBufferPointer { inp in
            left.withUnsafeMutableBufferPointer { l in
                right.withUnsafeMutableBufferPointer { r in
                    unduck_render(state,
                                  UnduckSrc(base: inp.baseAddress, stride: 1), UnduckSrc(base: nil, stride: 0),
                                  Int32(tapFrames ?? frames),
                                  UnduckDst(base: l.baseAddress, stride: 1), UnduckDst(base: r.baseAddress, stride: 1),
                                  Int32(frames))
                }
            }
        }
        return left.map { $0 / level }
    }

    private func dB(_ gain: Float) -> Float { 20 * log10f(gain) }
    private func seconds(_ s: Double) -> Int { Int(Double(Self.rate) * s) }

    @Test("A new gain is approached, not jumped to")
    func noStep() {
        let state = makeState(gain: 1)
        defer { state.deallocate() }
        unduck_set_gain(state, BackgroundLevel.gain(level: 16, duckDB: 25), Ramp.restore)
        let gains = render(state, frames: 512)
        #expect(dB(gains[0]) < 0.01)        // the first sample is still at unity
        for i in 1..<gains.count { #expect(gains[i] >= gains[i - 1]) }
        // No sample-to-sample change anywhere near audible as a click.
        for i in 1..<gains.count { #expect(dB(gains[i]) - dB(gains[i - 1]) < 0.01) }
    }

    @Test("Ramps move at their rate in dB, whatever the distance",
          arguments: [Ramp.step, Ramp.mute, Ramp.restore, Ramp.release, Ramp.handBack])
    func linearInDB(rate: Float) {
        let state = makeState(gain: 1)
        defer { state.deallocate() }
        unduck_set_gain(state, powf(10, 30 / 20), rate)   // +30 dB, beyond any of these in 0.1 s
        render(state, frames: seconds(0.1))
        #expect(abs(dB(state.pointee.currentGain) - min(30, rate * 0.1)) < 0.05)

        // And down again at the same speed.
        unduck_set_gain(state, 1, rate)
        let before = dB(state.pointee.currentGain)
        render(state, frames: seconds(0.05))
        #expect(abs((before - dB(state.pointee.currentGain)) - min(before, rate * 0.05)) < 0.05)
    }

    @Test("Restoring a call's 25 dB takes a second or two; releasing it takes a tenth")
    func callTimings() {
        let full = BackgroundLevel.gain(level: 16, duckDB: 25)
        let state = makeState(gain: 1)
        defer { state.deallocate() }

        unduck_set_gain(state, full, Ramp.restore)
        render(state, frames: seconds(1.0))
        #expect(state.pointee.currentGain < full)           // still on its way after a second
        render(state, frames: seconds(0.7))
        #expect(state.pointee.currentGain == full)          // and there by 1.7 s

        unduck_set_gain(state, 1, Ramp.release)
        render(state, frames: seconds(0.1))
        #expect(state.pointee.currentGain == 1)
    }

    @Test("A fade to zero ends in silence, and a fade up from zero starts at the floor")
    func throughZero() {
        let state = makeState(gain: 1)
        defer { state.deallocate() }
        unduck_set_gain(state, 0, Ramp.step)
        render(state, frames: seconds(0.6))                 // 40 dB to the floor at 80 dB/s
        #expect(state.pointee.currentGain == 0)

        unduck_set_gain(state, 1, Ramp.step)
        let gains = render(state, frames: seconds(0.6))
        #expect(abs(gains[0] - UNDUCK_GAIN_FLOOR) < 1e-6)  // not stuck at zero forever
        #expect(state.pointee.currentGain == 1)
    }

    @Test("⌘ + Mute is silent within half a second, and unmuting fades back in")
    func mute() {
        let full = BackgroundLevel.gain(level: 16, duckDB: 25)
        let state = makeState(gain: full)
        defer { state.deallocate() }

        unduck_set_gain(state, 0, Ramp.mute)
        let out = render(state, frames: seconds(0.45))
        #expect(dB(out[seconds(0.125)]) < 25 - 19.9)       // the first 20 dB in an eighth of a second
        #expect(state.pointee.currentGain == 0)

        unduck_set_gain(state, full, Ramp.step)
        let back = render(state, frames: seconds(1.0))
        #expect(abs(back[0] - UNDUCK_GAIN_FLOOR) < 1e-6)   // from the floor, not straight back to full
        #expect(zip(back, back.dropFirst()).allSatisfy { $1 >= $0 })
        #expect(back[seconds(0.4)] < full / 10)              // still well short of full partway
        #expect(state.pointee.currentGain == full)
    }

    @Test("The ramp keeps time through samples the tap didn't cover")
    func shortTap() {
        let state = makeState(gain: 1)
        defer { state.deallocate() }
        unduck_set_gain(state, powf(10, 30 / 20), Ramp.handBack)
        render(state, frames: seconds(0.1), tapFrames: seconds(0.05))
        #expect(abs(dB(state.pointee.currentGain) - Ramp.handBack * 0.1) < 0.05)
    }

    @Test("A gain the ramp is already at needs no time")
    func alreadyThere() {
        let state = makeState(gain: 1)
        defer { state.deallocate() }
        unduck_set_gain(state, 1, Ramp.release)
        let gains = render(state, frames: 64)
        #expect(gains.allSatisfy { abs($0 - 1) < 1e-6 })
    }
}
