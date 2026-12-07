import XCTest
@testable import ATRIL

final class AtrilCoreTests: XCTestCase {
    func testBpmClampingAndTempoMarking() {
        XCTAssertEqual(MusicStudioMath.clampBpm(10), MusicStudioMath.bpmMin)
        XCTAssertEqual(MusicStudioMath.clampBpm(400), MusicStudioMath.bpmMax)
        XCTAssertEqual(MusicStudioMath.clampBpm(99), 99)
        XCTAssertEqual(MusicStudioMath.tempoMarking(for: 52), "Largo")
        XCTAssertEqual(MusicStudioMath.tempoMarking(for: 120), "Allegro")
    }

    func testSubdivisionsAndAccents() {
        XCTAssertEqual(MusicStudioMath.beatsCount(for: .fourFour), 4)
        XCTAssertEqual(MusicStudioMath.beatsCount(for: .threeFour), 3)
        XCTAssertEqual(MusicStudioMath.beatsCount(for: .sixEight), 6)

        XCTAssertEqual(MusicStudioMath.subdivisionCount(for: .quarter), 1)
        XCTAssertEqual(MusicStudioMath.subdivisionCount(for: .eighth), 2)
        XCTAssertEqual(MusicStudioMath.subdivisionCount(for: .triplet), 3)

        XCTAssertEqual(MusicStudioMath.subdivisionStepSeconds(bpm: 120, subdivision: .eighth), 0.25, accuracy: 0.0001)
    }

    func testInsertAndRemoveInterleavedSheetBlocks() {
        let initial = [NoteBlock(id: "b1", text: "Intro\nCoro")]
        let inserted = NoteLogic.insertSheetsIntoBlocks(
            initial,
            targetTextBlockId: "b1",
            cursorPos: 5,
            newAttachmentIds: ["att-1"]
        )
        XCTAssertEqual(inserted.count, 3)
        XCTAssertEqual(inserted[0].text, "Intro")
        XCTAssertEqual(inserted[1].attachmentId, "att-1")
        XCTAssertEqual(inserted[2].text, "Coro")

        let removed = NoteLogic.removeSheetFromBlocks(inserted, attachmentId: "att-1")
        XCTAssertEqual(removed.count, 1)
        XCTAssertEqual(removed[0].text, "Intro\nCoro")
    }

    func testZipArchiveRoundTrip() throws {
        let jsonData = Data("{\"app\":\"ATRIL\",\"version\":2}".utf8)
        let pdfPayload = Data(repeating: 0x41, count: 2048)
        let encoded = ZipArchiveCodec.encode(entries: [
            ZipEntry(path: "atril-backup.json", data: jsonData),
            ZipEntry(path: "files/att-1/partitura.pdf", data: pdfPayload)
        ], compress: true)

        let decoded = try ZipArchiveCodec.decode(data: encoded)
        XCTAssertEqual(decoded.count, 2)
        XCTAssertEqual(decoded[0].path, "atril-backup.json")
        XCTAssertEqual(decoded[0].data, jsonData)
        XCTAssertEqual(decoded[1].path, "files/att-1/partitura.pdf")
        XCTAssertEqual(decoded[1].data, pdfPayload)
    }

    // MARK: - Tuner math

    func testFrequencyMidiCentsConversions() {
        XCTAssertEqual(MusicStudioMath.midiToFrequency(69), 440.0, accuracy: 1e-9)
        XCTAssertEqual(MusicStudioMath.midiToFrequency(69, a4Hz: 432), 432.0, accuracy: 1e-9)
        XCTAssertEqual(MusicStudioMath.midiToFrequency(40), 82.4069, accuracy: 0.001)   // E2
        XCTAssertEqual(MusicStudioMath.midiToFrequency(28), 41.2034, accuracy: 0.001)   // E1
        XCTAssertEqual(MusicStudioMath.midiToFrequency(23), 30.8677, accuracy: 0.001)   // B0
        XCTAssertEqual(MusicStudioMath.frequencyToMidiFloat(440), 69.0, accuracy: 1e-9)
        XCTAssertEqual(MusicStudioMath.frequencyToMidiFloat(880), 81.0, accuracy: 1e-9)
        XCTAssertEqual(MusicStudioMath.centsBetween(880, target: 440), 1200.0, accuracy: 1e-9)
        XCTAssertEqual(MusicStudioMath.centsBetween(440 * pow(2.0, 7.0 / 1200.0), target: 440), 7.0, accuracy: 1e-9)
        for midi in 23...88 {
            let f = MusicStudioMath.midiToFrequency(midi, a4Hz: 432)
            XCTAssertEqual(MusicStudioMath.frequencyToMidiFloat(f, a4Hz: 432), Double(midi), accuracy: 1e-9)
            XCTAssertEqual(MusicStudioMath.midiFloatToFrequency(Double(midi), a4Hz: 432), f, accuracy: 1e-9)
        }
    }

    func testNoteNamesAndStandardTunings() {
        XCTAssertEqual(MusicStudioMath.formatMidiNoteName(69).label, "A4")
        XCTAssertEqual(MusicStudioMath.formatMidiNoteName(40).label, "E2")
        XCTAssertEqual(MusicStudioMath.formatMidiNoteName(23).label, "B0")
        XCTAssertEqual(MusicStudioMath.guitarStrings.map { $0.midi }, [40, 45, 50, 55, 59, 64])
        XCTAssertEqual(MusicStudioMath.bassStrings.map { $0.midi }, [28, 33, 38, 43])
        for tuning in MusicStudioMath.guitarTunings + MusicStudioMath.bassTunings {
            XCTAssertFalse(tuning.strings.isEmpty)
            XCTAssertEqual(tuning.strings.map { $0.midi }, tuning.strings.map { $0.midi }.sorted())
        }
    }

    func testAnalyzeFrequencyCentsAndStatus() {
        let sharp = MusicStudioMath.analyzeFrequency(440 * pow(2.0, 20.0 / 1200.0))
        XCTAssertEqual(sharp?.label, "A4")
        XCTAssertEqual(sharp?.rawCents ?? 0, 20.0, accuracy: 1e-6)
        XCTAssertEqual(sharp?.status, .sharp)
        let flat = MusicStudioMath.analyzeFrequency(440 * pow(2.0, -20.0 / 1200.0))
        XCTAssertEqual(flat?.status, .flat)
        XCTAssertEqual(MusicStudioMath.analyzeFrequency(440)?.status, .inTune)
        let locked = MusicStudioMath.analyzeFrequency(82.4069 * pow(2.0, -80.0 / 1200.0), lockedMidi: 40)
        XCTAssertEqual(locked?.cents ?? 0, -50.0, accuracy: 1e-9)
        XCTAssertEqual(locked?.rawCents ?? 0, -80.0, accuracy: 1e-6)
        XCTAssertNil(MusicStudioMath.analyzeFrequency(10))
    }

    func testNearestStringAndSearchRanges() {
        XCTAssertEqual(MusicStudioMath.nearestStringIndex(frequency: 110.5, strings: MusicStudioMath.guitarStrings), 1)
        XCTAssertNil(MusicStudioMath.nearestStringIndex(frequency: 600, strings: MusicStudioMath.bassStrings))
        let range = MusicStudioMath.lockedSearchRange(targetFrequency: 82.4069)
        XCTAssertLessThan(range.lowerBound, 82.4069)
        XCTAssertGreaterThan(range.upperBound, 82.4069)
        XCTAssertLessThan(range.upperBound, 82.4069 * 2)   // can never reach the octave above
    }

    // MARK: - Pitch detection (MPM)

    private func synth(_ f0: Double, sampleRate: Double = 44100, count: Int = 4096, partials: [Double], noise: Double = 0) -> [Float] {
        var generator = SystemRandomNumberGenerator()
        var out = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let t = Double(i) / sampleRate
            var v = 0.0
            for (idx, amp) in partials.enumerated() {
                v += amp * sin(2.0 * Double.pi * f0 * Double(idx + 1) * t + Double(idx) * 0.7)
            }
            let n = noise > 0 ? Double.random(in: -noise...noise, using: &generator) : 0
            out[i] = Float(0.25 * v / partials.reduce(0, +) + n)
        }
        return out
    }

    func testPitchDetectorAccuracyAcrossGuitarAndBassRange() {
        let detector = PitchDetector()
        let notes: [(Double, ClosedRange<Double>)] = [
            (30.868, 28...420), (41.203, 28...420), (55.0, 28...420), (97.999, 28...420),
            (82.407, 60...1100), (110.0, 60...1100), (146.832, 60...1100), (195.998, 60...1100),
            (246.942, 60...1100), (329.628, 60...1100), (659.255, 60...1100)
        ]
        for sampleRate in [44100.0, 48000.0] {
            for (freq, range) in notes {
                let samples = synth(freq, sampleRate: sampleRate, partials: [1, 0.6, 0.4, 0.25])
                let est = detector.detect(samples: samples, sampleRate: sampleRate, minFrequency: range.lowerBound, maxFrequency: range.upperBound)
                XCTAssertNotNil(est, "no pitch for \(freq) Hz")
                if let est = est {
                    XCTAssertEqual(MusicStudioMath.centsBetween(est.frequency, target: freq), 0, accuracy: 1.5, "\(freq) Hz @ \(sampleRate)")
                }
            }
        }
    }

    func testPitchDetectorDoesNotJumpAnOctave() {
        let detector = PitchDetector()
        // Strong 2nd harmonic, weak fundamental: the classic octave-up trap.
        let weakFundamental = synth(82.407, partials: [0.35, 1.0, 0.5, 0.3])
        let est = detector.detect(samples: weakFundamental, sampleRate: 44100, minFrequency: 60, maxFrequency: 1100)
        XCTAssertEqual(est?.frequency ?? 0, 82.407, accuracy: 1.0)
        // Clean periodic signals must not be reported one octave low (the old YIN post-processing did exactly that).
        for freq in [110.0, 196.0, 329.63] {
            let clean = synth(freq, partials: [1, 0.2])
            let e = detector.detect(samples: clean, sampleRate: 44100, minFrequency: 60, maxFrequency: 1100)
            XCTAssertEqual(e?.frequency ?? 0, freq, accuracy: freq * 0.01)
        }
    }

    func testPitchDetectorRejectsSilenceAndNoise() {
        let detector = PitchDetector()
        let silence = [Float](repeating: 0, count: 4096)
        XCTAssertNil(detector.detect(samples: silence, sampleRate: 44100, minFrequency: 60, maxFrequency: 1100))
        var generator = SystemRandomNumberGenerator()
        let noise = (0..<4096).map { _ in Float.random(in: -0.05...0.05, using: &generator) }
        XCTAssertNil(detector.detect(samples: noise, sampleRate: 44100, minFrequency: 60, maxFrequency: 1100))
    }

    // MARK: - Tracker

    func testTrackerSmoothsRejectsOctaveGlitchAndConfirmsNoteChange() {
        let tracker = TunerTracker()
        var time = 0.0
        let step = 1024.0 / 44100.0
        var last: TunerReading?
        for i in 0..<40 {
            let jitter = (i % 2 == 0 ? 1.0 : -1.0) * 1.5
            last = tracker.process(frequency: 110.0 * pow(2.0, jitter / 1200.0), at: time)
            time += step
        }
        XCTAssertEqual(last?.label, "A2")
        XCTAssertEqual(last?.cents ?? 99, 0, accuracy: 1.0)
        XCTAssertEqual(last?.status, .inTune)

        // A single octave glitch must be ignored.
        let glitched = tracker.process(frequency: 220.0, at: time)
        time += step
        XCTAssertEqual(glitched?.label, "A2")
        _ = tracker.process(frequency: 110.0, at: time)
        time += step

        // A real change of note is accepted after a few consistent frames.
        var after: TunerReading?
        for _ in 0..<8 {
            after = tracker.process(frequency: 146.832, at: time)
            time += step
        }
        XCTAssertEqual(after?.label, "D3")
    }

    func testTrackerCentsSignAndLockedTarget() {
        let tracker = TunerTracker()
        tracker.lockedMidi = 40
        var time = 0.0
        var reading: TunerReading?
        for _ in 0..<30 {
            reading = tracker.process(frequency: 82.4069 * pow(2.0, -25.0 / 1200.0), at: time)
            time += 0.023
        }
        XCTAssertEqual(reading?.label, "E2")
        XCTAssertEqual(reading?.cents ?? 0, -25.0, accuracy: 1.0)
        XCTAssertEqual(reading?.status, .flat)
        XCTAssertEqual(reading?.frequency ?? 0, 82.4069 * pow(2.0, -25.0 / 1200.0), accuracy: 0.05)
        XCTAssertTrue(tracker.noteMissed(at: time + 1.0))
        XCTAssertNil(tracker.reading)
    }

    func testOneEuroFilterIsFrameRateIndependent() {
        func settle(dt: Double) -> Double {
            var filter = OneEuroFilter()
            filter.reset(to: 0, at: 0)
            var t = 0.0
            var value = 0.0
            while t < 0.3 {
                t += dt
                value = filter.filter(20, at: t)
            }
            return value
        }
        XCTAssertEqual(settle(dt: 1.0 / 60.0), settle(dt: 1.0 / 30.0), accuracy: 3.0)
    }

    // MARK: - Note blocks / reordering

    private func makeNote() -> Note {
        let attachments = ["att-1", "att-2", "att-3"].map {
            NoteAttachment(id: $0, fileName: "\($0).pdf", kind: .pdf, mimeType: "application/pdf", size: 10, pageCount: 2, createdAt: 0)
        }
        let blocks = [
            NoteBlock(id: "t0", text: "Intro"),
            NoteBlock(id: "s1", attachmentId: "att-1"),
            NoteBlock(id: "t1", text: "Medio"),
            NoteBlock(id: "s2", attachmentId: "att-2"),
            NoteBlock(id: "s3", attachmentId: "att-3"),
            NoteBlock(id: "t2", text: "Final")
        ]
        return Note(id: "n", title: "T", body: "", pinned: false, attachments: attachments, blocks: blocks, createdAt: 0, updatedAt: 0)
    }

    func testMoveSheetBetweenBlocksPreservesEverything() {
        let note = makeNote()
        let moved = NoteLogic.moveSheet(note.blocks, attachmentId: "att-3", to: .before(blockId: "s1"))
        XCTAssertNotNil(moved)
        guard let blocks = moved else { return }
        XCTAssertEqual(blocks.compactMap { $0.attachmentId }, ["att-3", "att-1", "att-2"])
        XCTAssertTrue(NoteLogic.sheetIdsPreserved(before: note.blocks, after: blocks))
        XCTAssertEqual(Set(blocks.map { $0.id }).count, blocks.count)
        XCTAssertEqual(blocks.first?.type, .text)
        XCTAssertEqual(blocks.last?.type, .text)
        let text = blocks.filter { $0.type == .text }.compactMap { $0.text }.joined(separator: "|")
        XCTAssertTrue(text.contains("Intro") && text.contains("Medio") && text.contains("Final"))
    }

    func testMoveSheetIntoTextSplitsAtOffsetAndNoOpIsDetected() {
        let blocks = [
            NoteBlock(id: "t0", text: "Linea uno\nLinea dos"),
            NoteBlock(id: "s1", attachmentId: "att-1"),
            NoteBlock(id: "t1", text: "Fin")
        ]
        let moved = NoteLogic.moveSheet(blocks, attachmentId: "att-1", to: .inText(blockId: "t0", utf16Offset: 10))
        XCTAssertNotNil(moved)
        XCTAssertEqual(moved?.map { $0.type }, [.text, .sheet, .text])
        XCTAssertEqual(moved?[0].text, "Linea uno")
        XCTAssertEqual(moved?[2].text, "Linea dos\nFin")
        XCTAssertEqual(NoteLogic.moveSheet(blocks, attachmentId: "att-1", to: .after(blockId: "t0")) ?? [], blocks)
        XCTAssertNil(NoteLogic.moveSheet(blocks, attachmentId: "missing", to: .before(blockId: "t0")))
        XCTAssertNil(NoteLogic.moveSheet(blocks, attachmentId: "att-1", to: .before(blockId: "s1")))
    }

    func testReaderSlidesFollowBlockOrderAfterReorder() {
        var note = makeNote()
        let moved = NoteLogic.moveSheet(note.blocks, attachmentId: "att-3", to: .before(blockId: "s1"))!
        note.blocks = moved
        note.attachments = NoteLogic.orderAttachmentsByBlocks(moved, attachments: note.attachments)
        XCTAssertEqual(note.attachments.map { $0.id }, ["att-3", "att-1", "att-2"])
        let slides = NoteLogic.buildNoteSlides(note)
        XCTAssertEqual(slides.map { $0.attachmentId }, ["att-3", "att-3", "att-1", "att-1", "att-2", "att-2"])
        // Even with stale attachment order (legacy data) the reader follows the visual order.
        var legacy = note
        legacy.attachments = legacy.attachments.reversed()
        XCTAssertEqual(NoteLogic.buildNoteSlides(legacy).map { $0.attachmentId }.first, "att-3")
    }

    func testReorderedBlocksSurviveSQLiteReopen() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("atril-test-\(UUID().uuidString).sqlite3")
        defer { try? FileManager.default.removeItem(at: url) }
        var note = makeNote()
        let moved = NoteLogic.moveSheet(note.blocks, attachmentId: "att-2", to: .after(blockId: "t2"))!
        note.blocks = moved
        note.attachments = NoteLogic.orderAttachmentsByBlocks(moved, attachments: note.attachments)
        do {
            let store = try AtrilSQLiteStore(databaseURL: url)
            try store.upsertNote(note)
        }
        let reopened = try AtrilSQLiteStore(databaseURL: url)
        let loaded = try reopened.fetchAllNotes()
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded[0].blocks, moved)
        XCTAssertEqual(loaded[0].attachments.map { $0.id }, note.attachments.map { $0.id })
        XCTAssertEqual(NoteLogic.normalizeNoteBlocks(loaded[0]).compactMap { $0.attachmentId }, ["att-1", "att-3", "att-2"])
    }

    // MARK: - Reader navigation bounds (pure logic)

    func testReaderSlideIndexResolutionIsClamped() {
        let note = makeNote()
        let slides = NoteLogic.buildNoteSlides(note)
        XCTAssertEqual(NoteLogic.resolveReaderSlideIndex(slides: slides, attachmentId: nil, pageNumber: nil), 0)
        XCTAssertEqual(NoteLogic.resolveReaderSlideIndex(slides: slides, attachmentId: "att-2", pageNumber: 2), 3)
        XCTAssertEqual(NoteLogic.resolveReaderSlideIndex(slides: slides, attachmentId: "unknown", pageNumber: 9), 0)
        XCTAssertEqual(NoteLogic.resolveReaderSlideIndex(slides: slides, attachmentId: "att-3", pageNumber: 99), 4)
    }

    func testTapTempoUsesAverageOfRecentIntervals() {
        var taps: [Double] = []
        var bpm: Int?
        for i in 0..<5 {
            let res = MusicStudioMath.computeTapTempoBpm(previousTapsMs: taps, nowMs: Double(i) * 500.0)
            taps = res.nextTaps
            bpm = res.bpm
        }
        XCTAssertEqual(bpm, 120)
    }

    // MARK: - Reader navigation (latest request wins)

    func testRapidNavigationClampsAtBothEnds() {
        var nav = ReaderNavigationState(count: 5, index: 0)
        XCTAssertNil(nav.request(delta: -1))                     // already on the first page
        var generations: [Int] = []
        for _ in 0..<50 {
            if let g = nav.request(delta: 1) { generations.append(g) }
        }
        XCTAssertEqual(nav.targetIndex, 4)                       // clamped to the last page
        XCTAssertEqual(generations.count, 4)                     // later taps were no-ops: no extra work
        XCTAssertEqual(generations, [1, 2, 3, 4])
        for _ in 0..<50 { _ = nav.request(delta: -1) }
        XCTAssertEqual(nav.targetIndex, 0)
    }

    func testStaleLoadCompletionsAreRejected() {
        var nav = ReaderNavigationState(count: 10, index: 0)
        let g1 = nav.request(delta: 1)!
        let g2 = nav.request(delta: 1)!
        let g3 = nav.request(delta: 1)!
        // Loads finish out of order: only the newest may be committed.
        XCTAssertFalse(nav.commit(generation: g2))
        XCTAssertFalse(nav.commit(generation: g1))
        XCTAssertEqual(nav.displayedIndex, 0)
        XCTAssertTrue(nav.commit(generation: g3))
        XCTAssertEqual(nav.displayedIndex, 3)
        XCTAssertFalse(nav.hasPendingTransition)
    }

    func testReaderStartsOnClampedIndexAndHandlesEmptyNotes() {
        XCTAssertEqual(ReaderNavigationState(count: 3, index: 99).targetIndex, 2)
        XCTAssertEqual(ReaderNavigationState(count: 3, index: -4).targetIndex, 0)
        var empty = ReaderNavigationState(count: 0, index: 0)
        XCTAssertNil(empty.request(delta: 1))
    }

    func testSwipeEnabledOnlyInPortraitAndNotWhenZoomed() {
        XCTAssertTrue(ReaderNavigationState.isSwipeEnabled(isLandscape: false, isZoomed: false))
        XCTAssertFalse(ReaderNavigationState.isSwipeEnabled(isLandscape: true, isZoomed: false))
        XCTAssertFalse(ReaderNavigationState.isSwipeEnabled(isLandscape: false, isZoomed: true))
        XCTAssertFalse(ReaderNavigationState.isSwipeEnabled(isLandscape: true, isZoomed: true))
        XCTAssertTrue(ReaderNavigationState.isLandscape(size: CGSize(width: 1024, height: 768)))
        XCTAssertFalse(ReaderNavigationState.isLandscape(size: CGSize(width: 768, height: 1024)))
        XCTAssertFalse(ReaderNavigationState.isLandscape(size: CGSize(width: 768, height: 768)))
    }

    func testRenderTicketCancellation() {
        let ticket = RenderTicket()
        XCTAssertFalse(ticket.isCancelled)
        ticket.cancel()
        XCTAssertTrue(ticket.isCancelled)
    }

    // MARK: - Tracker robustness

    func testTrackerIgnoresWeakFramesAndAttackTransients() {
        let tracker = TunerTracker()
        var time = 0.0
        let step = 0.023
        var reading: TunerReading?
        for _ in 0..<20 {
            reading = tracker.process(frequency: 55.0, clarity: 0.97, rms: 0.05, at: time)
            time += step
        }
        XCTAssertEqual(reading?.label, "A1")
        let before = reading?.cents ?? 0
        // Weak frame at a wildly different pitch must not move anything.
        let weak = tracker.process(frequency: 56.5, clarity: 0.80, rms: 0.05, at: time)
        time += step
        XCTAssertEqual(weak?.cents ?? 0, before, accuracy: 0.001)
        // Attack transient (sudden level jump) is skipped.
        let attack = tracker.process(frequency: 57.0, clarity: 0.95, rms: 0.5, at: time)
        XCTAssertEqual(attack?.cents ?? 0, before, accuracy: 0.001)
    }

    func testTrackerNoteLabelDoesNotFlickerNearBoundary() {
        let tracker = TunerTracker()
        var time = 0.0
        var labels = Set<String>()
        for i in 0..<120 {
            let wobble = (i % 2 == 0) ? 2.0 : -2.0
            let cents = 48.0 + wobble                           // right on the A2/A#2 boundary region
            let f = 110.0 * pow(2.0, cents / 1200.0)
            if let r = tracker.process(frequency: f, clarity: 0.95, rms: 0.05, at: time) {
                labels.insert(r.label)
            }
            time += 0.023
        }
        XCTAssertEqual(labels.count, 1)
    }
}
