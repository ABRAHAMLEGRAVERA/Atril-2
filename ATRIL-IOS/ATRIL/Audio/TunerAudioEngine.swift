import AVFoundation
import Foundation

/// Real-time chromatic tuner engine using AVAudioEngine input tap, lock-free circular ring buffer,
/// hardware-accelerated YIN pitch detection, and non-disruptive reference tone synthesis.
final class TunerAudioEngine {
    private var captureEngine: AVAudioEngine?
    private let toneEngine = AVAudioEngine()
    private let tonePlayer = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!

    private let dspQueue = DispatchQueue(label: "com.atril.tuner.dsp", qos: .userInteractive)
    private let windowSize = 4096
    private var ringBuffer = [Float](repeating: 0, count: 4096)
    private var ringHead = 0
    private var ringFilled = 0
    private var orderedScratch = [Float](repeating: 0, count: 4096)
    private var lastAnalysisTime: CFAbsoluteTime = 0
    private var suppressUntilTime: CFAbsoluteTime = 0
    private(set) var isListening = false

    init() {
        toneEngine.attach(tonePlayer)
        toneEngine.connect(tonePlayer, to: toneEngine.mainMixerNode, format: format)
    }

    deinit {
        stopMicrophone()
        toneEngine.stop()
    }

    func playReferenceTone(frequency: Double) {
        guard frequency > 20, frequency < 3000 else { return }
        // Only reconfigure AVAudioSession when mic is NOT actively capturing; changing mode mid-tap stutters hardware I/O.
        if !isListening {
            do {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker, .mixWithOthers, .allowBluetoothA2DP])
                try session.setActive(true)
            } catch {
                // Fall back to starting tone engine with current route
            }
        }
        if !toneEngine.isRunning {
            try? toneEngine.start()
        }

        let duration = 1.15
        let sr = format.sampleRate
        let frames = AVAudioFrameCount(sr * duration)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return }
        buffer.frameLength = frames

        if let data = buffer.floatChannelData?[0] {
            for i in 0..<Int(frames) {
                let t = Double(i) / sr
                let attack = min(1.0, t / 0.02)
                let decay = exp(-3.2 * t)
                let fundamental = sin(2.0 * Double.pi * frequency * t)
                let harmonic2 = 0.24 * sin(2.0 * Double.pi * frequency * 2.0 * t)
                data[i] = Float((fundamental + harmonic2) * 0.28 * attack * decay)
            }
        }

        // Briefly ignore speaker attack bleed if user tapped a string while mic is active
        if isListening {
            dspQueue.async { [weak self] in
                self?.suppressUntilTime = CFAbsoluteTimeGetCurrent() + 0.35
            }
        }

        tonePlayer.stop()
        tonePlayer.scheduleBuffer(buffer, at: nil, options: [], completionHandler: nil)
        tonePlayer.play()
    }

    func startMicrophone(
        onPitch: @escaping (Double) -> Void,
        onSignalSilence: (() -> Void)? = nil,
        onStateChange: @escaping (Bool) -> Void,
        onError: @escaping (String) -> Void
    ) {
        let session = AVAudioSession.sharedInstance()
        let permission = session.recordPermission

        let proceed = { [weak self] (granted: Bool) in
            guard let self = self else { return }
            guard granted else {
                onStateChange(false)
                onError("Permiso de micrófono denegado. Actívalo en Ajustes > ATRIL.")
                return
            }
            self.beginAudioCapture(
                onPitch: onPitch,
                onSignalSilence: onSignalSilence,
                onStateChange: onStateChange,
                onError: onError
            )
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

    private func beginAudioCapture(
        onPitch: @escaping (Double) -> Void,
        onSignalSilence: (() -> Void)?,
        onStateChange: @escaping (Bool) -> Void,
        onError: @escaping (String) -> Void
    ) {
        stopMicrophone()
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker, .mixWithOthers, .allowBluetoothA2DP])
            try session.setPreferredIOBufferDuration(0.023)
            try session.setActive(true)

            let engine = AVAudioEngine()
            let inputNode = engine.inputNode
            let hwFormat = inputNode.outputFormat(forBus: 0)
            guard hwFormat.channelCount > 0 else {
                onStateChange(false)
                onError("No se detectó entrada de micrófono disponible.")
                return
            }
            let sampleRate = hwFormat.sampleRate > 0 ? hwFormat.sampleRate : 44100.0

            ringBuffer = [Float](repeating: 0, count: windowSize)
            orderedScratch = [Float](repeating: 0, count: windowSize)
            ringHead = 0
            ringFilled = 0
            lastAnalysisTime = 0
            suppressUntilTime = 0

            inputNode.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { [weak self] pcmBuffer, _ in
                guard let self = self,
                      let channelData = pcmBuffer.floatChannelData?[0] else { return }
                let count = Int(pcmBuffer.frameLength)
                guard count > 0 else { return }

                let chunk = Array(UnsafeBufferPointer(start: channelData, count: count))
                self.dspQueue.async { [weak self] in
                    guard let self = self, self.isListening else { return }
                    self.pushCircular(chunk)
                    guard self.ringFilled >= self.windowSize else { return }

                    let now = CFAbsoluteTimeGetCurrent()
                    guard now >= self.suppressUntilTime, now - self.lastAnalysisTime >= 0.025 else { return }
                    self.lastAnalysisTime = now

                    self.copyRingInOrder()
                    if let freq = MusicStudioMath.detectPitchYIN(samples: self.orderedScratch, sampleRate: sampleRate) {
                        DispatchQueue.main.async {
                            onPitch(freq)
                        }
                    } else if let onSignalSilence = onSignalSilence {
                        DispatchQueue.main.async {
                            onSignalSilence()
                        }
                    }
                }
            }

            engine.prepare()
            try engine.start()
            captureEngine = engine
            isListening = true
            onStateChange(true)
        } catch {
            stopMicrophone()
            onStateChange(false)
            onError("No se pudo iniciar el micrófono.")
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

    func stopMicrophone() {
        isListening = false
        if let engine = captureEngine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            captureEngine = nil
        }
    }
}
