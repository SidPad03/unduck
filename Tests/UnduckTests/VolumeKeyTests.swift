import Testing
import CoreGraphics
@testable import Unduck

@Suite("Volume key events")
struct VolumeKeyTests {
    /// `data1` as the system packs it: key code high, state and repeat flag low.
    private func data1(key: Int, state: Int, isRepeat: Bool = false) -> Int {
        (key << 16) | (state << 8) | (isRepeat ? 1 : 0)
    }

    @Test("Volume Up and Down, pressed and released")
    func decodes() {
        let upDown = VolumeKeyEvent(subtype: 8, data1: data1(key: 0, state: 0xA))
        #expect(upDown?.key == .up)
        #expect(upDown?.isDown == true)
        #expect(upDown?.isRepeat == false)

        let downUp = VolumeKeyEvent(subtype: 8, data1: data1(key: 1, state: 0xB))
        #expect(downUp?.key == .down)
        #expect(downUp?.isDown == false)
    }

    @Test("Mute, pressed and released")
    func mute() {
        let down = VolumeKeyEvent(subtype: 8, data1: data1(key: 7, state: 0xA))
        #expect(down?.key == .mute)
        #expect(down?.isDown == true)
        #expect(VolumeKeyEvent(subtype: 8, data1: data1(key: 7, state: 0xB))?.isDown == false)
        #expect(VolumeKeyEvent(subtype: 8, data1: data1(key: 7, state: 0xA, isRepeat: true))?.isRepeat == true)
    }

    @Test("Holding the key auto-repeats")
    func repeats() {
        let held = VolumeKeyEvent(subtype: 8, data1: data1(key: 1, state: 0xA, isRepeat: true))
        #expect(held?.isDown == true)
        #expect(held?.isRepeat == true)
    }

    @Test("Other media keys and other subtypes are left alone",
          arguments: [(8, 16), (8, 3), (8, 14), (7, 0), (7, 7)])  // play, brightness, eject, wrong subtype
    func ignores(subtype: Int, key: Int) {
        #expect(VolumeKeyEvent(subtype: Int16(subtype), data1: data1(key: key, state: 0xA)) == nil)
    }

    @Test("A state that is neither down nor up is ignored")
    func badState() {
        #expect(VolumeKeyEvent(subtype: 8, data1: data1(key: 0, state: 0x3)) == nil)
    }

    @Test("Only ⌘ on its own (Fn allowed) takes the keys")
    func modifiers() {
        #expect(VolumeKeyEvent.isCommandOnly([.maskCommand]))
        #expect(VolumeKeyEvent.isCommandOnly([.maskCommand, .maskSecondaryFn]))
        #expect(VolumeKeyEvent.isCommandOnly([.maskCommand, .maskAlphaShift]))
        #expect(!VolumeKeyEvent.isCommandOnly([]))
        #expect(!VolumeKeyEvent.isCommandOnly([.maskAlternate]))
        #expect(!VolumeKeyEvent.isCommandOnly([.maskCommand, .maskAlternate]))
        #expect(!VolumeKeyEvent.isCommandOnly([.maskCommand, .maskShift]))
        #expect(!VolumeKeyEvent.isCommandOnly([.maskCommand, .maskControl]))
    }
}
