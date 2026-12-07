import AVFoundation
import Foundation
import QuartzCore

/// One analysed pitch frame delivered to the UI (main thread).
struct PitchSample {
    let frequency: Double
    let clarity: Float
    let rms: Float
    /// `CACurrentMediaTime()` at the moment the analysis finished (same clock as CADisplayLink).
    let timestamp: TimeInterval
}

/// Real-time chromatic tuner engine: AVAudioEngine input tap → ring buffer → MPM pitch detection
/// on a dedicated high-priority queue, plus a non-disruptive reference-tone synthesizer.
final class TunerAudioEngine {
    struct Callbacks {
        let onPitch: (PitchSample) -> Void
        let onNoPitch: (TimeInterval) -> Void
        let onStateChange: (Bool) -> Void
        let onError: (String) -> Void
    }

    private var captureEngine: AVAudioEngine?
    private let toneEngine = AVAudioEngine()
    private let tonePlayer = AVAudioPlayerNode()
    private let toneFormat = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
    private let toneQueue = DispatchQueue(label: "com.atril.tuner.tone", qos: .userInitiated)
    private var toneGeneration = 0

    private let dspQueue = DispatchQueue(label: "com.atril.tuner.dsp", qos: .userInteractive)
    private let windowSize = PitchDetector.defaultCapacity
    private let detector = PitchDetector(capacity: PitchDetector.defaultCapacity)
    private var ringBuffer: [Float]
    private var ringHead = 0
    private var ringFilled = 0
    private var orderedScratch: [Float]
    private var lastAnalysisTime: CFAbsoluteTime = 0
    private var suppressUntil: TimeInterval = 0
    private var searchRange: ClosedRange<Double> = MusicStudioMath.freeSearchRange(for: .guitar)
    /// Slow estimate of the room's background level; the gate follows it so noisy rooms don't produce false pitches.
    private var noiseFloor: Float = 0.002
    private var captureGeneration = 0
    /// Only touched on the main thread; analysis closures capture their own copy.
    private var callbacks: Callbacks?
    private(set) var isListening = false

    init() {
        ringBuffer = [Float](repeating: 0, count: PitchDetector.defaultCapacity)
        orderedScratch = [Float](repeating: 0, count: PitchDetector.defaultCapacity)
        toneEngine.attach(tonePlayer)
        toneEngine.connect(tonePlayer, to: toneEngine.mainMixerNode, format: toneFormat)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleEngineConfigurationChange(_:)),
            name: .AVAudioEngineConfigurationChange,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleInterruption(_:)),
            name: AVAudioSession.interruptionNotification,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        teardownCapture()
        toneEngine.stop()
    }

    // MARK: - Search band

    /// Restricts the fundamental search band (free mode per instrument, or ±7 semitones around a locked string).
    func setSearchRange(_ range: ClosedRange<Double>) {
        dspQueue.async { [weak self] in
            self?.searchRange = range
        }
    }

    // MARK: - Reference tone

    /// Plays a reference pitch. Low notes get stronger upper partials so they remain audible on the iPad speakers.
    func playReferenceTone(frequency: Double) {
        guard frequency > 20, frequency < 3000 else { return }
        if !isListening {
            do {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker, .mixWithOthers, .allowBluetoothA2DP])
                try session.setActive(true)
            } catch {
                // Continue with the current route.
            }
        }
        if !toneEngine.isRunning {
            try? toneEngine.start()
        }

        let duration = 2.0
        let format = toneFormat
        toneGeneration += 1
        let generation = toneGeneration

        if isListening {
            // The microphone would hear the speaker: ignore analysis while the tone is sounding.
            let until = CACurrentMediaTime() + duration + 0.2
            dspQueue.async { [weak self] in
                self?.suppressUntil = until
            }
        }

        toneQueue.async { [weak self] in
            guard let buffer = TunerAudioEngine.makeToneBuffer(frequency: frequency, duration: duration, format: format) else { return }
            DispatchQueue.main.async {
                guard let self = self, self.toneGeneration == generation else { return }
                self.tonePlayer.stop()
                self.tonePlayer.scheduleBuffer(buffer, at: nil, options: [], completionHandler: nil)
                self.tonePlayer.play()
            }
        }
    }

    func stopReferenceTone() {
        toneGeneration += 1
        tonePlayer.stop()
        dspQueue.async { [weak self] in
            self?.suppressUntil = 0
        }
    }

    private static func makeToneBuffer(frequency: Double, duration: Double, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let sr = format.sampleRate
        let frames = AVAudioFrameCount(sr * duration)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        buffer.frameLength = frames
        guard let data = buffer.floatChannelData?[0] else { return nil }

        let partials: [(mult: Double, amp: Double)]
        if frequency < 100 {
            partials = [(1, 1.0), (2, 0.8), (3, 0.5), (4, 0.25)]
        } else if frequency < 200 {
            partials = [(1, 1.0), (2, 0.45), (3, 0.18)]
        } else {
            partials = [(1, 1.0), (2, 0.22)]
        }
        let norm = 0.5 / partials.reduce(0.0) { $0 + $1.amp }
        let total = Int(frames)
        let release = max(1, Int(0.04 * sr))
        for i in 0..<total {
            let t = Double(i) / sr
            let attack = min(1.0, t / 0.015)
            let decay = exp(-1.1 * t)
            let tail = i >= total - release ? Double(total - i) / Double(release) : 1.0
            var sample = 0.0
            for p in partials {
                sample += p.amp * sin(2.0 * Double.pi * frequency * p.mult * t)
            }
            data[i] = Float(sample * norm * attack * decay * tail)
        }
        return buffer
    }

    // MARK: - Microphone

    func startMicrophone(
        onPitch: @escaping (PitchSample) -> Void,
        onNoPitch: @escaping (TimeInterval) -> Void,
        onStateChange: @escaping (Bool) -> Void,
        onError: @escaping (String) -> Void
    ) {
        let cb = Callbacks(onPitch: onPitch, onNoPitch: onNoPitch, onStateChange: onStateChange, onError: onError)
        let session = AVAudioSession.sharedInstance()
        let permission = session.recordPermission

        let proceed = { [weak self] (granted: Bool) in
            guard let self = self else { return }
            guard granted else {
                cb.onStateChange(false)
                cb.onError("Permiso de micrófono denegado. Actívalo en Ajustes > ATRIL.")
                return
            }
            self.callbacks = cb
            self.beginAudioCapture()
        }

        if permission == .granted {
            proceed(true)
        } else if permission == .denied {
            proceed(false)
        } else {
            session.requestRecordPermission { granted in
                DispatchQueue.main.async {
                    proceed(granted)
                }
            }
        }
    }

    private func beginAudioCapture() {
        guard let cb = callbacks else { return }
        teardownCapture()
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker, .mixWithOthers, .allowBluetoothA2DP])
            try session.setPreferredIOBufferDuration(0.011)
            try session.setActive(true)

            let engine = AVAudioEngine()
            let inputNode = engine.inputNode
            let hwFormat = inputNode.outputFormat(forBus: 0)
            guard hwFormat.channelCount > 0, hwFormat.sampleRate > 0 else {
                cb.onStateChange(false)
                cb.onError("No se detectó entrada de micrófono disponible.")
                return
            }
            let sampleRate = hwFormat.sampleRate

            captureGeneration += 1
            let generation = captureGeneration
            dspQueue.sync {
                self.ringHead = 0
                self.ringFilled = 0
                self.lastAnalysisTime = 0
                self.suppressUntil = 0
                self.noiseFloor = 0.002
                for i in 0..<self.ringBuffer.count { self.ringBuffer[i] = 0 }
            }

            inputNode.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { [weak self] pcmBuffer, _ in
                guard let self = self,
                      let channelData = pcmBuffer.floatChannelData?[0] else { return }
                let count = Int(pcmBuffer.frameLength)
                guard count > 0 else { return }
                let chunk = Array(UnsafeBufferPointer(start: channelData, count: count))
                self.dspQueue.async { [weak self] in
                    self?.analyze(chunk: chunk, sampleRate: sampleRate, generation: generation, callbacks: cb)
                }
            }

            engine.prepare()
            try engine.start()
            captureEngine = engine
            isListening = true
            cb.onStateChange(true)
        } catch {
            teardownCapture()
            cb.onStateChange(false)
            cb.onError("No se pudo iniciar el micrófono.")
        }
    }

    /// Runs on `dspQueue`.
    private func analyze(chunk: [Float], sampleRate: Double, generation: Int, callbacks cb: Callbacks) {
        guard generation == captureGeneration else { return }
        pushCircular(chunk)
        guard ringFilled >= windowSize else { return }

        let wallNow = CFAbsoluteTimeGetCurrent()
        guard wallNow - lastAnalysisTime >= 0.02 else { return }
        lastAnalysisTime = wallNow

        guard CACurrentMediaTime() >= suppressUntil else { return }

        copyRingInOrder()
        let range = searchRange
        let gate = min(0.02, max(0.004, noiseFloor * 2.5))
        let detected = detector.detect(
            samples: orderedScratch,
            sampleRate: sampleRate,
            minFrequency: range.lowerBound,
            maxFrequency: range.upperBound,
            rmsGate: gate
        )
        if detected == nil {
            let level = detector.lastRMS
            if level < 0.03 {
                noiseFloor = noiseFloor * 0.95 + level * 0.05
            }
        }
        if let estimate = detected {
            let sample = PitchSample(
                frequency: estimate.frequency,
                clarity: estimate.clarity,
                rms: estimate.rms,
                timestamp: CACurrentMediaTime()
            )
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.captureGeneration == generation else { return }
                cb.onPitch(sample)
            }
        } else {
            let stamp = CACurrentMediaTime()
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.captureGeneration == generation else { return }
                cb.onNoPitch(stamp)
            }
        }
    }

    private func pushCircular(_ chunk: [Float]) {
        let cap = windowSize
        let n = chunk.count
        if n >= cap {
            let tailStart = n - cap
            for i in 0..<cap {
                ringBuffer[i] = chunk[tailStart + i]
            }
            ringHead = 0
            ringFilled = cap
            return
        }

        let firstPart = min(n, cap - ringHead)
        for i in 0..<firstPart {
            ringBuffer[ringHead + i] = chunk[i]
        }
        let remaining = n - firstPart
        if remaining > 0 {
            for i in 0..<remaining {
                ringBuffer[i] = chunk[firstPart + i]
            }
        }
        ringHead = (ringHead + n) % cap
        ringFilled = min(cap, ringFilled + n)
    }

    private func copyRingInOrder() {
        let cap = windowSize
        let tailCount = cap - ringHead
        for i in 0..<tailCount {
            orderedScratch[i] = ringBuffer[ringHead + i]
        }
        for i in 0..<ringHead {
            orderedScratch[tailCount + i] = ringBuffer[i]
        }
    }

    private func teardownCapture() {
        isListening = false
        captureGeneration += 1
        if let engine = captureEngine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            captureEngine = nil
        }
    }

    func stopMicrophone() {
        teardownCapture()
        callbacks = nil
    }

    // MARK: - Route / session changes

    @objc private func handleEngineConfigurationChange(_ notification: Notification) {
        guard let engine = notification.object as? AVAudioEngine, engine === captureEngine else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.callbacks != nil, self.isListening else { return }
            self.beginAudioCapture()
        }
    }

    @objc private func handleInterruption(_ notification: Notification) {
        guard let info = notification.userInfo,
              let typeVal = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeVal),
              type == .began else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.isListening else { return }
            let cb = self.callbacks
            self.stopMicrophone()
            cb?.onStateChange(false)
        }
    }
}
