import Accelerate
import Foundation

struct PitchEstimate: Equatable {
    /// Fundamental frequency in Hz.
    let frequency: Double
    /// Normalized peak height (0...1). Values close to 1 mean a very periodic (clean) signal.
    let clarity: Float
    /// RMS level of the analysed window after DC removal.
    let rms: Float
}

/// McLeod Pitch Method (MPM) fundamental detector.
///
/// Why MPM instead of the previous YIN variant:
/// - The Normalized Square Difference Function (NSDF) is bounded in [-1, 1], so "first peak that is at
///   least `peakSelectionFactor` × the highest peak" picks the *first* periodicity. A stronger 2nd harmonic
///   (very common on low strings and bass) therefore cannot pull the result an octave up, and a repeating
///   multiple of the period (sub-octave) cannot win either.
/// - The old code forced a sub-octave jump whenever the CMNDF dipped near 2τ, which for any clean periodic
///   signal always happens: it systematically reported notes one octave too low.
/// - The search band is explicit (`minFrequency...maxFrequency`), so a locked string can restrict the search
///   to ±7 semitones around its target.
///
/// Cost: one vDSP dot product per lag (≤ ~1600 lags for E1/B0 at 44.1 kHz on a 4096-sample window),
/// all buffers are pre-allocated, no allocation happens per analysis except a tiny peak list reused in place.
final class PitchDetector {
    static let defaultCapacity = 4096

    /// A peak is accepted when its height >= factor × highest peak. 0.93 removes octave-up errors on
    /// strongly 2nd-harmonic-dominated notes while still avoiding multiples of the period.
    var peakSelectionFactor: Float = 0.93
    /// Minimum normalized peak height to report a pitch (rejects noise / unvoiced sounds).
    var clarityThreshold: Float = 0.78

    /// RMS of the last analysed window (valid even when no pitch was reported); used for the adaptive noise gate.
    private(set) var lastRMS: Float = 0

    private let capacity: Int
    private var centered: [Float]
    private var squaresPrefix: [Double]
    private var nsdf: [Float]
    private var peakTaus: [Int] = []
    private var peakValues: [Float] = []

    init(capacity: Int = PitchDetector.defaultCapacity) {
        self.capacity = max(1024, capacity)
        self.centered = [Float](repeating: 0, count: self.capacity)
        self.squaresPrefix = [Double](repeating: 0, count: self.capacity + 1)
        self.nsdf = [Float](repeating: 0, count: self.capacity + 2)
        self.peakTaus.reserveCapacity(64)
        self.peakValues.reserveCapacity(64)
    }

    /// Returns the detected fundamental or nil if there is no sufficiently periodic signal.
    func detect(
        samples: [Float],
        sampleRate: Double,
        minFrequency: Double,
        maxFrequency: Double,
        rmsGate: Float = 0.004
    ) -> PitchEstimate? {
        let n = min(samples.count, capacity)
        guard n >= 1024, sampleRate > 0, minFrequency > 0, maxFrequency > minFrequency else { return nil }

        // DC removal + level gate (vDSP / NEON).
        var mean: Float = 0
        vDSP_meanv(samples, 1, &mean, vDSP_Length(n))
        var negMean = -mean
        vDSP_vsadd(samples, 1, &negMean, &centered, 1, vDSP_Length(n))

        var rms: Float = 0
        vDSP_rmsqv(centered, 1, &rms, vDSP_Length(n))
        lastRMS = rms.isFinite ? rms : 0
        guard rms.isFinite, rms >= rmsGate else { return nil }

        // Prefix sums of squares make the NSDF normalizer O(1) per lag.
        var acc = 0.0
        squaresPrefix[0] = 0
        for i in 0..<n {
            let v = Double(centered[i])
            acc += v * v
            squaresPrefix[i + 1] = acc
        }
        let total = squaresPrefix[n]
        guard total > 0 else { return nil }

        let tauMin = max(2, Int((sampleRate / maxFrequency).rounded(.down)))
        // Require at least half of the window as overlap for the longest lag.
        let tauMax = min(n / 2, Int((sampleRate / minFrequency).rounded(.up)) + 1)
        guard tauMax > tauMin + 2 else { return nil }
        let computeUpTo = tauMax + 1

        centered.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            nsdf[0] = 1
            for tau in 1...computeUpTo {
                var r: Float = 0
                vDSP_dotpr(base, 1, base + tau, 1, &r, vDSP_Length(n - tau))
                let m = squaresPrefix[n - tau] + (total - squaresPrefix[tau])
                nsdf[tau] = m > 0 ? Float(2.0 * Double(r) / m) : 0
            }
        }

        // Key maxima: highest point of every positive lobe, skipping the initial lobe around τ = 0.
        peakTaus.removeAll(keepingCapacity: true)
        peakValues.removeAll(keepingCapacity: true)
        var tau = 1
        while tau < tauMax && nsdf[tau] > 0 { tau += 1 }
        while tau < tauMax {
            while tau < tauMax && nsdf[tau] <= 0 { tau += 1 }
            var bestTau = -1
            var bestVal: Float = -Float.greatestFiniteMagnitude
            while tau < tauMax && nsdf[tau] > 0 {
                if nsdf[tau] > bestVal {
                    bestVal = nsdf[tau]
                    bestTau = tau
                }
                tau += 1
            }
            if bestTau >= tauMin && peakTaus.count < 64 {
                peakTaus.append(bestTau)
                peakValues.append(bestVal)
            }
        }
        guard let highest = peakValues.max(), highest.isFinite else { return nil }

        let cutoff = peakSelectionFactor * highest
        var chosen = -1
        for i in 0..<peakTaus.count where peakValues[i] >= cutoff {
            chosen = i
            break
        }
        guard chosen >= 0 else { return nil }
        let chosenTau = peakTaus[chosen]
        let chosenVal = peakValues[chosen]
        guard chosenVal >= clarityThreshold else { return nil }

        // Parabolic interpolation around the selected maximum for sub-sample period accuracy.
        var refined = Double(chosenTau)
        if chosenTau >= 2 && chosenTau + 1 <= computeUpTo {
            let a = Double(nsdf[chosenTau - 1])
            let b = Double(nsdf[chosenTau])
            let c = Double(nsdf[chosenTau + 1])
            let denom = a - 2.0 * b + c
            if abs(denom) > 1e-12 {
                let shift = 0.5 * (a - c) / denom
                if abs(shift) <= 1.0 {
                    refined += shift
                }
            }
        }
        guard refined > 0 else { return nil }
        let frequency = sampleRate / refined
        guard frequency.isFinite, frequency >= minFrequency * 0.9, frequency <= maxFrequency * 1.1 else { return nil }

        return PitchEstimate(frequency: frequency, clarity: min(1, chosenVal), rms: rms)
    }
}
