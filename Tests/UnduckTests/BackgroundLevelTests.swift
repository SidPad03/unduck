import Testing
import Foundation
@testable import Unduck

@Suite("Background level")
struct BackgroundLevelTests {
    let duck: Float = 25

    @Test("Full level cancels the duck exactly; zero is silence")
    func ends() {
        #expect(abs(BackgroundLevel.gain(level: 16, duckDB: duck) - powf(10, 25 / 20)) < 1e-4)
        #expect(BackgroundLevel.gain(level: 0, duckDB: duck) == 0)
    }

    @Test("Every step up is louder, by the same amount in dB")
    func monotonic() {
        var previous: Float = -1
        for level in 0...16 {
            let gain = BackgroundLevel.gain(level: level, duckDB: duck)
            #expect(gain > previous)
            previous = gain
        }
        for level in 2...16 {
            let step = 20 * log10f(BackgroundLevel.gain(level: level, duckDB: duck)
                                   / BackgroundLevel.gain(level: level - 1, duckDB: duck))
            #expect(abs(step - BackgroundLevel.dbPerStep) < 1e-3)
        }
    }

    @Test("With the duck gone, full level is unity and the rest sit where they did on the call")
    func afterTheCall() {
        // What the gain releases to when the call's mic stops: the level the
        // user was hearing, now that the system no longer takes 25 dB off.
        #expect(BackgroundLevel.gain(level: 16, duckDB: 0) == 1)
        #expect(abs(20 * log10f(BackgroundLevel.gain(level: 8, duckDB: 0)) - -20) < 1e-3)
        #expect(BackgroundLevel.gain(level: 0, duckDB: 0) == 0)
        for level in 1...16 {
            let inCall = 20 * log10f(BackgroundLevel.gain(level: level, duckDB: duck)) - duck
            #expect(abs(20 * log10f(BackgroundLevel.gain(level: level, duckDB: 0)) - inCall) < 1e-3)
        }
    }

    @Test("Out-of-range levels clamp rather than overshoot")
    func clamps() {
        #expect(BackgroundLevel.gain(level: 40, duckDB: duck) == BackgroundLevel.gain(level: 16, duckDB: duck))
        #expect(BackgroundLevel.gain(level: -3, duckDB: duck) == 0)
        #expect(BackgroundLevel.clamp(17) == 16)
        #expect(BackgroundLevel.clamp(-1) == 0)
    }

    @Test("Percent follows the sixteen steps")
    func percent() {
        #expect(BackgroundLevel.percent(16) == 100)
        #expect(BackgroundLevel.percent(12) == 75)
        #expect(BackgroundLevel.percent(0) == 0)
    }

    @Test("An update from 0.1.x keeps the boost the user had",
          arguments: [(25.0, 16), (30.0, 16), (20.0, 14), (0.0, 6), (-80.0, 0)])
    func migration(boost: Double, expected: Int) {
        #expect(BackgroundLevel.level(fromBoostDB: boost, duckDB: duck) == expected)
    }

    @Test("A migrated level plays at the old boost, to the nearest step")
    func migrationRoundTrip() {
        for boost in stride(from: 0.0, through: 25.0, by: 1.0) {
            let level = BackgroundLevel.level(fromBoostDB: boost, duckDB: duck)
            let dB = 20 * log10(Double(BackgroundLevel.gain(level: level, duckDB: duck)))
            #expect(abs(dB - boost) <= Double(BackgroundLevel.dbPerStep) / 2 + 1e-6)
        }
    }
}
