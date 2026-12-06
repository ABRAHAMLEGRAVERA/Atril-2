import Foundation

enum MusicStudioMath {
    static let bpmMin = 30
    static let bpmMax = 240

    static let noteNames = [
        "C", "C#", "D", "D#", "E", "F",
        "F#", "G", "G#", "A", "A#", "B"
    ]

    private static func spec(_ label: String, _ midi: Int) -> TunerStringSpec {
        return TunerStringSpec(id: label, label: label, midi: midi)
    }

    static let guitarStrings: [TunerStringSpec] = [
        spec("E2", 40), spec("A2", 45), spec("D3", 50),
        spec("G3", 55), spec("B3", 59), spec("E4", 64)
    ]

    static let bassStrings: [TunerStringSpec] = [
        spec("E1", 28), spec("A1", 33), spec("D2", 38), spec("G2", 43)
    ]

    static let guitarTunings: [TunerTuning] = [
        TunerTuning(id: "guitar-standard", name: "Estándar (EADGBE)", instrument: .guitar, strings: guitarStrings),
        TunerTuning(id: "guitar-drop-d", name: "Drop D (DADGBE)", instrument: .guitar, strings: [
            spec("D2", 38), spec("A2", 45), spec("D3", 50), spec("G3", 55), spec("B3", 59), spec("E4", 64)
        ]),
        TunerTuning(id: "guitar-half-down", name: "Medio tono abajo (Eb)", instrument: .guitar, strings: [
            spec("Eb2", 39), spec("Ab2", 44), spec("Db3", 49), spec("Gb3", 54), spec("Bb3", 58), spec("Eb4", 63)
        ]),
        TunerTuning(id: "guitar-dadgad", name: "DADGAD", instrument: .guitar, strings: [
            spec("D2", 38), spec("A2", 45), spec("D3", 50), spec("G3", 55), spec("A3", 57), spec("D4", 62)
        ])
    ]

    static let bassTunings: [TunerTuning] = [
        TunerTuning(id: "bass-standard", name: "Estándar 4 cuerdas (EADG)", instrument: .bass, strings: bassStrings),
        TunerTuning(id: "bass-five", name: "5 cuerdas (BEADG)", instrument: .bass, strings: [
            spec("B0", 23), spec("E1", 28), spec("A1", 33), spec("D2", 38), spec("G2", 43)
        ]),
        TunerTuning(id: "bass-drop-d", name: "Drop D (DADG)", instrument: .bass, strings: [
            spec("D1", 26), spec("A1", 33), spec("D2", 38), spec("G2", 43)
        ])
    ]

    static func tunings(for instrument: TunerInstrument) -> [TunerTuning] {
        return instrument == .guitar ? guitarTunings : bassTunings
    }

    static func defaultTuning(for instrument: TunerInstrument) -> TunerTuning {
        return tunings(for: instrument)[0]
    }

    static func tuning(withId id: String?, instrument: TunerInstrument) -> TunerTuning {
        return tunings(for: instrument).first { $0.id == id } ?? defaultTuning(for: instrument)
    }

    /// Fundamental search band used by the pitch detector in free (chromatic) mode.
    static func freeSearchRange(for instrument: TunerInstrument) -> ClosedRange<Double> {
        switch instrument {
        case .guitar: return 60.0...1100.0
        case .bass: return 28.0...420.0
        }
    }

    /// Search band around a locked string (±7 semitones) so harmonics/sub-harmonics outside it can never win.
    static func lockedSearchRange(targetFrequency: Double) -> ClosedRange<Double> {
        let lo = max(20.0, targetFrequency / 1.5)
        let hi = min(2000.0, targetFrequency * 1.5)
        return lo...max(lo + 1.0, hi)
    }

    /// Index of the string whose pitch is closest (in cents) to `frequency`, only if within `maxCents`.
    static func nearestStringIndex(frequency: Double, strings: [TunerStringSpec], a4Hz: Double = 440.0, maxCents: Double = 300.0) -> Int? {
        guard frequency.isFinite, frequency > 0 else { return nil }
        var best: (idx: Int, dist: Double)?
        for (idx, spec) in strings.enumerated() {
            let dist = abs(centsBetween(frequency, target: midiToFrequency(spec.midi, a4Hz: a4Hz)))
            if best == nil || dist < best!.dist {
                best = (idx, dist)
            }
        }
        guard let found = best, found.dist <= maxCents else { return nil }
        return found.idx
    }

    static func clampBpm(_ bpm: Int) -> Int {
        return max(bpmMin, min(bpmMax, bpm))
    }

    static func clampBpm(_ bpm: Double) -> Int {
        guard bpm.isFinite else { return 120 }
        return clampBpm(Int(bpm.rounded()))
    }

    static func beatsCount(for signature: TimeSignature) -> Int {
        switch signature {
        case .fourFour: return 4
        case .threeFour: return 3
        case .sixEight: return 6
        }
    }

    static func defaultAccents(for signature: TimeSignature) -> [BeatAccent] {
        let count = beatsCount(for: signature)
        return (0..<count).map { $0 == 0 ? .strong : .normal }
    }

    static func resizeAccents(_ existing: [BeatAccent], for signature: TimeSignature) -> [BeatAccent] {
        let count = beatsCount(for: signature)
        return (0..<count).map { idx in
            if idx < existing.count {
                return existing[idx]
            }
            return idx == 0 ? .strong : .normal
        }
    }

    static func cycleAccent(_ accent: BeatAccent) -> BeatAccent {
        switch accent {
        case .strong: return .normal
        case .normal: return .mute
        case .mute: return .strong
        }
    }

    static func tempoMarking(for bpm: Int) -> String {
        let v = clampBpm(bpm)
        if v < 60 { return "Largo" }
        if v < 76 { return "Adagio" }
        if v < 108 { return "Andante" }
        if v < 120 { return "Moderato" }
        if v < 156 { return "Allegro" }
        if v < 176 { return "Vivace" }
        return "Presto"
    }

    static func beatIntervalSeconds(bpm: Int) -> Double {
        return 60.0 / Double(clampBpm(bpm))
    }

    static func subdivisionCount(for subdivision: RhythmicSubdivision) -> Int {
        switch subdivision {
        case .quarter: return 1
        case .eighth: return 2
        case .triplet: return 3
        }
    }

    static func subdivisionStepSeconds(bpm: Int, subdivision: RhythmicSubdivision) -> Double {
        return beatIntervalSeconds(bpm: bpm) / Double(subdivisionCount(for: subdivision))
    }

    static func computeTapTempoBpm(previousTapsMs: [Double], nowMs: Double) -> (bpm: Int?, nextTaps: [Double]) {
        var recent: [Double]
        if let last = previousTapsMs.last, nowMs - last <= 2000.0 {
            recent = Array((previousTapsMs + [nowMs]).suffix(6))
        } else {
            recent = [nowMs]
        }

        guard recent.count >= 2 else {
            return (nil, recent)
        }

        var totalDiff = 0.0
        for i in 1..<recent.count {
            totalDiff += recent[i] - recent[i - 1]
        }
        let avgMs = totalDiff / Double(recent.count - 1)
        guard avgMs > 0 else {
            return (nil, recent)
        }
        return (clampBpm(60000.0 / avgMs), recent)
    }

    static func midiToFrequency(_ midi: Int, a4Hz: Double = 440.0) -> Double {
        return a4Hz * pow(2.0, Double(midi - 69) / 12.0)
    }

    static func midiFloatToFrequency(_ midi: Double, a4Hz: Double = 440.0) -> Double {
        return a4Hz * pow(2.0, (midi - 69.0) / 12.0)
    }

    static func frequencyToMidiFloat(_ freq: Double, a4Hz: Double = 440.0) -> Double {
        return 69.0 + 12.0 * log2(freq / a4Hz)
    }

    static func centsBetween(_ freq: Double, target: Double) -> Double {
        guard freq > 0, target > 0 else { return 0.0 }
        return 1200.0 * log2(freq / target)
    }

    static func formatMidiNoteName(_ midi: Int) -> (noteName: String, octave: Int, label: String) {
        let idx = ((midi % 12) + 12) % 12
        let noteName = noteNames[idx]
        let octave = Int(floor(Double(midi) / 12.0)) - 1
        return (noteName, octave, "\(noteName)\(octave)")
    }

    static func analyzeFrequency(_ freq: Double, a4Hz: Double = 440.0, lockedMidi: Int? = nil) -> DetectedNoteInfo? {
        guard freq.isFinite, freq >= 25.0, freq <= 2200.0 else { return nil }

        let targetMidi = lockedMidi ?? Int(frequencyToMidiFloat(freq, a4Hz: a4Hz).rounded())
        let targetFreq = midiToFrequency(targetMidi, a4Hz: a4Hz)
        let rawCents = centsBetween(freq, target: targetFreq)
        let cents = max(-50.0, min(50.0, rawCents))
        let formatted = formatMidiNoteName(targetMidi)

        let status: TuningStatus
        if rawCents < -5.0 {
            status = .flat
        } else if rawCents > 5.0 {
            status = .sharp
        } else {
            status = .inTune
        }

        return DetectedNoteInfo(
            midi: targetMidi,
            noteName: formatted.noteName,
            octave: formatted.octave,
            label: formatted.label,
            frequency: freq,
            targetFrequency: targetFreq,
            cents: cents,
            rawCents: rawCents,
            status: status
        )
    }
}
