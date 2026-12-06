import Foundation

/// Adaptive low-pass filter (Casiez et al., "1€ filter"): heavy smoothing while the value is steady
/// (no needle jitter) and almost no lag when it moves quickly (tuning-peg turns).
/// All time handling is based on real timestamps, never on a fixed number of frames.
struct OneEuroFilter {
    var minCutoff: Double
    var beta: Double
    var derivativeCutoff: Double

    private(set) var value: Double?
    private var derivative: Double = 0
    private var lastTime: TimeInterval = 0

    init(minCutoff: Double = 1.5, beta: Double = 0.04, derivativeCutoff: Double = 1.0) {
        self.minCutoff = minCutoff
        self.beta = beta
        self.derivativeCutoff = derivativeCutoff
    }

    private static func alpha(cutoff: Double, dt: Double) -> Double {
        let tau = 1.0 / (2.0 * Double.pi * cutoff)
        return 1.0 / (1.0 + tau / dt)
    }

    mutating func reset(to newValue: Double, at time: TimeInterval) {
        value = newValue
        derivative = 0
        lastTime = time
    }

    mutating func clear() {
        value = nil
        derivative = 0
        lastTime = 0
    }

    @discardableResult
    mutating func filter(_ sample: Double, at time: TimeInterval) -> Double {
        guard let current = value else {
            reset(to: sample, at: time)
            return sample
        }
        let dt = max(0.001, min(0.25, time - lastTime))
        lastTime = time
        let rawDerivative = (sample - current) / dt
        derivative += OneEuroFilter.alpha(cutoff: derivativeCutoff, dt: dt) * (rawDerivative - derivative)
        let cutoff = minCutoff + beta * abs(derivative)
        let next = current + OneEuroFilter.alpha(cutoff: cutoff, dt: dt) * (sample - current)
        value = next
        return next
    }
}

/// Turns the raw stream of detector frequencies into one stable reading:
/// - outlier / octave-glitch rejection (a jump must be confirmed by several consecutive frames),
/// - adaptive smoothing in the cents domain,
/// - note-name hysteresis (the label never flickers around the ±50 cent boundary),
/// - in-tune hysteresis,
/// - frequency, note, cents and needle all derive from the same smoothed value.
final class TunerTracker {
    struct Configuration {
        var a4Hz: Double = 440.0
        /// Largest deviation (cents) from the tracked pitch still treated as the same note.
        var followWindowCents: Double = 60.0
        /// Consecutive consistent frames needed to accept a jump to another note.
        var jumpConfirmFrames: Int = 3
        /// Same for jumps by (almost) whole octaves, which are the typical detector glitch.
        var octaveJumpConfirmFrames: Int = 6
        var holdSeconds: TimeInterval = 0.6
        var staleSeconds: TimeInterval = 0.25
        var inTuneEnterCents: Double = 5.0
        var inTuneExitCents: Double = 7.0
        var noteSwitchHysteresisCents: Double = 10.0
    }

    var configuration: Configuration {
        didSet { reset() }
    }

    /// When set, the displayed note is always this MIDI note and cents are measured against it.
    var lockedMidi: Int? {
        didSet {
            if lockedMidi != oldValue {
                displayMidi = nil
                inTune = false
            }
        }
    }

    private var filter = OneEuroFilter()
    private var startBuffer: [Double] = []
    private var candidate: Double?
    private var candidateCount = 0
    private var displayMidi: Int?
    private var inTune = false
    private(set) var lastValidTime: TimeInterval = -Double.infinity
    private(set) var reading: TunerReading?

    var isTracking: Bool { return filter.value != nil }

    init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    func reset() {
        filter.clear()
        startBuffer.removeAll(keepingCapacity: true)
        candidate = nil
        candidateCount = 0
        displayMidi = nil
        inTune = false
        lastValidTime = -Double.infinity
        reading = nil
    }

    /// True while the last valid frame is recent enough to be considered live.
    func isLive(at time: TimeInterval) -> Bool {
        return isTracking && (time - lastValidTime) <= configuration.staleSeconds
    }

    /// Feeds one detector frame. Returns the (possibly unchanged) reading, or nil when no track is established yet.
    @discardableResult
    func process(frequency: Double, at time: TimeInterval) -> TunerReading? {
        guard frequency.isFinite, frequency > 0 else { return reading }
        let midiFloat = MusicStudioMath.frequencyToMidiFloat(frequency, a4Hz: configuration.a4Hz)
        let sampleCents = midiFloat * 100.0

        guard let tracked = filter.value else {
            // Acquire: two consistent frames avoid latching onto a single spurious detection.
            startBuffer.append(sampleCents)
            if startBuffer.count > 2 { startBuffer.removeFirst() }
            if startBuffer.count == 2, abs(startBuffer[0] - startBuffer[1]) < configuration.followWindowCents {
                filter.reset(to: (startBuffer[0] + startBuffer[1]) / 2.0, at: time)
                startBuffer.removeAll(keepingCapacity: true)
                lastValidTime = time
                rebuildReading()
            }
            return reading
        }

        let deviation = sampleCents - tracked
        if abs(deviation) <= configuration.followWindowCents {
            candidate = nil
            candidateCount = 0
            lastValidTime = time
            filter.filter(sampleCents, at: time)
            rebuildReading()
            return reading
        }

        // Large jump: only accept it when several consecutive frames agree on the new pitch.
        let absDev = abs(deviation)
        let remainder = absDev.truncatingRemainder(dividingBy: 1200.0)
        let nearOctave = absDev >= 1100.0 && (remainder < 90.0 || remainder > 1110.0)
        let needed = nearOctave ? configuration.octaveJumpConfirmFrames : configuration.jumpConfirmFrames

        if let current = candidate, abs(sampleCents - current) < 50.0 {
            candidateCount += 1
            candidate = sampleCents
        } else {
            candidate = sampleCents
            candidateCount = 1
        }

        if candidateCount >= needed, let confirmed = candidate {
            filter.reset(to: confirmed, at: time)
            candidate = nil
            candidateCount = 0
            lastValidTime = time
            displayMidi = nil
            inTune = false
            rebuildReading()
        }
        return reading
    }

    /// Call for frames without a pitch. Returns true when the track has just been dropped (clear the UI).
    @discardableResult
    func noteMissed(at time: TimeInterval) -> Bool {
        guard isTracking else {
            startBuffer.removeAll(keepingCapacity: true)
            return false
        }
        if time - lastValidTime > configuration.holdSeconds {
            reset()
            return true
        }
        return false
    }

    private func rebuildReading() {
        guard let smoothedCents = filter.value else {
            reading = nil
            return
        }
        let smoothedMidi = smoothedCents / 100.0

        let midi: Int
        if let locked = lockedMidi {
            midi = locked
        } else if let current = displayMidi,
                  abs(smoothedMidi - Double(current)) <= 0.5 + configuration.noteSwitchHysteresisCents / 100.0 {
            midi = current
        } else {
            midi = Int(smoothedMidi.rounded())
        }
        displayMidi = midi

        let cents = (smoothedMidi - Double(midi)) * 100.0
        let magnitude = abs(cents)
        if inTune {
            if magnitude > configuration.inTuneExitCents { inTune = false }
        } else if magnitude <= configuration.inTuneEnterCents {
            inTune = true
        }

        let status: TuningStatus
        if inTune {
            status = .inTune
        } else {
            status = cents < 0 ? .flat : .sharp
        }

        let formatted = MusicStudioMath.formatMidiNoteName(midi)
        reading = TunerReading(
            midi: midi,
            noteName: formatted.noteName,
            octave: formatted.octave,
            label: formatted.label,
            frequency: MusicStudioMath.midiFloatToFrequency(smoothedMidi, a4Hz: configuration.a4Hz),
            targetFrequency: MusicStudioMath.midiToFrequency(midi, a4Hz: configuration.a4Hz),
            cents: cents,
            status: status,
            isLocked: lockedMidi != nil
        )
    }
}
