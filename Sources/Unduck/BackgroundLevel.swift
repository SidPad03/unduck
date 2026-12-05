import Foundation

/// How loud everything except the call plays while Unduck is routing.
///
/// Sixteen steps, the same count as the system volume, so ⌘ + Volume moves
/// the way the keys it borrows always have. Step 16 cancels the duck exactly
/// (media plays as loud as it did before the call). Each step down is
/// `dbPerStep` quieter, and step 0 is silence.
enum BackgroundLevel {
    static let full = 16
    static let dbPerStep: Float = 2.5

    static func clamp(_ level: Int) -> Int { min(max(level, 0), full) }

    /// Linear gain for the re-injected media. `duckDB` is how far the system
    /// turns our output down during the call, so full level is exactly its
    /// inverse.
    static func gain(level: Int, duckDB: Float) -> Float {
        let level = clamp(level)
        guard level > 0 else { return 0 }
        let dB = duckDB - Float(full - level) * dbPerStep
        return powf(10, dB / 20)
    }

    static func percent(_ level: Int) -> Int {
        Int((Double(clamp(level)) / Double(full) * 100).rounded())
    }

    /// Up to 0.1.x the level was a boost in dB, from 0 to 30, defaulting to the
    /// duck depth. An update maps it to the nearest step, so it keeps what the
    /// user had chosen.
    static func level(fromBoostDB boost: Double, duckDB: Float) -> Int {
        let stepsBelowFull = (Double(duckDB) - boost) / Double(dbPerStep)
        return clamp(full - Int(stepsBelowFull.rounded()))
    }
}
