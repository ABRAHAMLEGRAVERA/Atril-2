import AVFoundation
import Foundation

protocol MetronomeObserver: AnyObject {
    func metronomeDidUpdateState(_ engine: MetronomeAudioEngine)
    func metronomeDidTickBeat(_ engine: MetronomeAudioEngine, beatIndex: Int, beatTick: Int)
}

/// Sample-accurate metronome using AVAudioEngine + pre-synthesized PCM click buffers
/// with DispatchSourceTimer lookahead so audio stays steady across tab switches on iPad Air 2.
final class MetronomeAudioEngine {
    static let shared = MetronomeAudioEngine()

    private let audioEngine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let renderFormat = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!

    private var strongBuffer: AVAudioPCMBuffer!
    private var normalBuffer: AVAudioPCMBuffer!
    private var subdivisionBuffer: AVAudioPCMBuffer!

    private let schedulerQueue = DispatchQueue(label: "com.atril.metronome.scheduler", qos: .userInteractive)
    private var timer: DispatchSourceTimer?

    // State is owned by `schedulerQueue`. Public getters read through the queue so the UI thread never sees
    // a half-mutated array while the scheduler is running.
    private var _isRunning = false
    private var _bpm = 120
    private var _timeSignature: TimeSignature = .fourFour
    private var _subdivision: RhythmicSubdivision = .quarter
    private var _accents: [BeatAccent] = MusicStudioMath.defaultAccents(for: .fourFour)
    private var _currentBeat: Int?
    private var _beatTick = 0

    var isRunning: Bool { return schedulerQueue.sync { _isRunning } }
    var bpm: Int { return schedulerQueue.sync { _bpm } }
    var timeSignature: TimeSignature { return schedulerQueue.sync { _timeSignature } }
    var subdivision: RhythmicSubdivision { return schedulerQueue.sync { _subdivision } }
    var accents: [BeatAccent] { return schedulerQueue.sync { _accents } }
    var currentBeat: Int? { return schedulerQueue.sync { _currentBeat } }
    var beatTick: Int { return schedulerQueue.sync { _beatTick } }

    private var tapHistoryMs: [Double] = []
    private var nextStepIndex: Int = 0
    private var nextStepHostTime: UInt64 = 0
    private var timebaseInfo = mach_timebase_info_data_t()

    private let observers = NSHashTable<AnyObject>.weakObjects()

    private init() {
        mach_timebase_info(&timebaseInfo)
        strongBuffer = makeClickBuffer(startHz: 1480, endHz: 920, duration: 0.036, gain: 0.72, triangle: true)
        normalBuffer = makeClickBuffer(startHz: 960, endHz: 620, duration: 0.028, gain: 0.45, triangle: false)
        subdivisionBuffer = makeClickBuffer(startHz: 1240, endHz: 760, duration: 0.022, gain: 0.28, triangle: false)

        audioEngine.attach(playerNode)
        audioEngine.connect(playerNode, to: audioEngine.mainMixerNode, format: renderFormat)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleInterruption(_:)),
            name: AVAudioSession.interruptionNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleEngineConfigurationChange(_:)),
            name: .AVAudioEngineConfigurationChange,
            object: audioEngine
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        stop()
    }

    func addObserver(_ observer: MetronomeObserver) {
        observers.add(observer)
    }

    func removeObserver(_ observer: MetronomeObserver) {
        observers.remove(observer)
    }

    private func notifyState() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            for obj in self.observers.allObjects {
                (obj as? MetronomeObserver)?.metronomeDidUpdateState(self)
            }
        }
    }

    /// Must be called on the main thread.
    private func notifyBeatOnMain(beatIndex: Int, tick: Int) {
        for obj in observers.allObjects {
            (obj as? MetronomeObserver)?.metronomeDidTickBeat(self, beatIndex: beatIndex, beatTick: tick)
        }
    }

    /// Route changes (headphones, Bluetooth, speaker) stop the engine; bring the click back without losing the tempo.
    @objc private func handleEngineConfigurationChange(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.isRunning else { return }
            do {
                if !self.audioEngine.isRunning { try self.audioEngine.start() }
                if !self.playerNode.isPlaying { self.playerNode.play() }
            } catch {
                self.stop()
            }
        }
    }

    @objc private func handleInterruption(_ notification: Notification) {
        guard let info = notification.userInfo,
              let typeVal = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeVal) else { return }
        if type == .began && isRunning {
            stop()
        }
    }

    // MARK: - Controls

    func toggle() {
        if isRunning {
            stop()
        } else {
            start()
        }
    }

    func start() {
        guard !isRunning else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .mixWithOthers, .allowBluetoothA2DP])
            try session.setActive(true)
            if !audioEngine.isRunning {
                try audioEngine.start()
            }
            if !playerNode.isPlaying {
                playerNode.play()
            }
        } catch {
            // Best-effort playback even if session category partially constrained
            try? audioEngine.start()
            playerNode.play()
        }

        schedulerQueue.sync {
            _isRunning = true
            nextStepIndex = 0
            _beatTick = 0
            _currentBeat = 0
            let leadNs: UInt64 = 60_000_000
            nextStepHostTime = mach_absolute_time() + nanosToHostTicks(leadNs)
        }

        startSchedulerTimer()
        notifyState()
    }

    func stop() {
        schedulerQueue.sync {
            timer?.cancel()
            timer = nil
            _isRunning = false
            _currentBeat = nil
            nextStepIndex = 0
        }
        playerNode.stop()
        notifyState()
    }

    func setBpm(_ next: Int) {
        let clamped = MusicStudioMath.clampBpm(next)
        var changed = false
        schedulerQueue.sync {
            if clamped != _bpm {
                _bpm = clamped
                changed = true
            }
        }
        if changed { notifyState() }
    }

    func adjustBpm(_ delta: Int) {
        setBpm(bpm + delta)
    }

    func setTimeSignature(_ signature: TimeSignature) {
        var changed = false
        schedulerQueue.sync {
            guard signature != _timeSignature else { return }
            changed = true
            _timeSignature = signature
            _accents = MusicStudioMath.resizeAccents(_accents, for: signature)
            // Restart the bar on the next scheduled pulse; the host-time grid is untouched, so the tempo never glitches.
            nextStepIndex = 0
            if _isRunning {
                _currentBeat = 0
            }
        }
        if changed { notifyState() }
    }

    func setSubdivision(_ next: RhythmicSubdivision) {
        var changed = false
        schedulerQueue.sync {
            guard next != _subdivision else { return }
            changed = true
            // Keep the current beat: continue from the next beat boundary expressed in the new subdivision units.
            let oldCount = max(1, MusicStudioMath.subdivisionCount(for: _subdivision))
            let newCount = max(1, MusicStudioMath.subdivisionCount(for: next))
            let beatsDone = (nextStepIndex + oldCount - 1) / oldCount
            nextStepIndex = beatsDone * newCount
            _subdivision = next
        }
        if changed { notifyState() }
    }

    func cycleAccent(at index: Int) {
        schedulerQueue.sync {
            guard index >= 0 && index < _accents.count else { return }
            _accents[index] = MusicStudioMath.cycleAccent(_accents[index])
        }
        notifyState()
    }

    func tapTempo() {
        let nowMs = ProcessInfo.processInfo.systemUptime * 1000.0
        let res = MusicStudioMath.computeTapTempoBpm(previousTapsMs: tapHistoryMs, nowMs: nowMs)
        tapHistoryMs = res.nextTaps
        if let newBpm = res.bpm {
            setBpm(newBpm)
        }
    }

    // MARK: - Scheduling & PCM Synthesis

    private func startSchedulerTimer() {
        timer?.cancel()
        let src = DispatchSource.makeTimerSource(queue: schedulerQueue)
        src.schedule(deadline: .now(), repeating: .milliseconds(16), leeway: .milliseconds(3))
        src.setEventHandler { [weak self] in
            self?.scheduleLookahead()
        }
        timer = src
        src.resume()
    }

    private func scheduleLookahead() {
        guard _isRunning else { return }
        let nowHost = mach_absolute_time()
        let lookaheadTicks = nanosToHostTicks(120_000_000) // 120ms lookahead
        let horizon = nowHost + lookaheadTicks

        while nextStepHostTime <= horizon {
            let subCount = max(1, MusicStudioMath.subdivisionCount(for: _subdivision))
            let beatCount = max(1, _accents.count)
            let beatIdx = (nextStepIndex / subCount) % beatCount
            let subStep = nextStepIndex % subCount
            let accent = _accents[beatIdx]
            let stepSec = MusicStudioMath.subdivisionStepSeconds(bpm: _bpm, subdivision: _subdivision)

            let scheduleTime = AVAudioTime(hostTime: nextStepHostTime)

            if accent != .mute {
                if subStep == 0 {
                    let buf: AVAudioPCMBuffer = (accent == .strong) ? strongBuffer : normalBuffer
                    playerNode.scheduleBuffer(buf, at: scheduleTime, options: [], completionHandler: nil)
                } else {
                    playerNode.scheduleBuffer(subdivisionBuffer, at: scheduleTime, options: [], completionHandler: nil)
                }
            }

            if subStep == 0 {
                let tickNumber = _beatTick + 1
                _beatTick = tickNumber
                // The click leaves the speaker `outputLatency` after its host time: delay the visual beat by the same
                // amount so eyes and ears stay together (matters most with Bluetooth outputs).
                let latencyNs = UInt64(max(0, AVAudioSession.sharedInstance().outputLatency) * 1_000_000_000.0)
                let aheadTicks = nextStepHostTime > nowHost ? (nextStepHostTime - nowHost) : 0
                let delayNs = hostTicksToNanos(aheadTicks) + latencyNs
                DispatchQueue.main.asyncAfter(deadline: .now() + .nanoseconds(Int(delayNs))) { [weak self] in
                    guard let self = self else { return }
                    var stillRunning = false
                    self.schedulerQueue.sync {
                        stillRunning = self._isRunning
                        if stillRunning { self._currentBeat = beatIdx }
                    }
                    guard stillRunning else { return }
                    self.notifyBeatOnMain(beatIndex: beatIdx, tick: tickNumber)
                }
            }

            nextStepIndex += 1
            let stepNs = UInt64(stepSec * 1_000_000_000.0)
            nextStepHostTime += nanosToHostTicks(stepNs)
        }
    }

    private func nanosToHostTicks(_ nanos: UInt64) -> UInt64 {
        let numer = UInt64(timebaseInfo.numer)
        let denom = UInt64(timebaseInfo.denom)
        guard numer > 0 else { return nanos }
        return (nanos / numer) * denom + ((nanos % numer) * denom) / numer
    }

    private func hostTicksToNanos(_ ticks: UInt64) -> UInt64 {
        let numer = UInt64(timebaseInfo.numer)
        let denom = UInt64(timebaseInfo.denom)
        guard denom > 0 else { return ticks }
        return (ticks / denom) * numer + ((ticks % denom) * numer) / denom
    }

    private func makeClickBuffer(startHz: Double, endHz: Double, duration: Double, gain: Float, triangle: Bool) -> AVAudioPCMBuffer {
        let sampleRate = renderFormat.sampleRate
        let frameCount = AVAudioFrameCount(max(64, Int(sampleRate * duration)))
        let buffer = AVAudioPCMBuffer(pcmFormat: renderFormat, frameCapacity: frameCount)!
        buffer.frameLength = frameCount

        guard let samples = buffer.floatChannelData?[0] else { return buffer }
        var phase = 0.0
        for i in 0..<Int(frameCount) {
            let t = Double(i) / Double(frameCount)
            let freq = startHz + (endHz - startHz) * t
            phase += (2.0 * Double.pi * freq) / sampleRate
            let wave: Double
            if triangle {
                let norm = (phase / (2.0 * Double.pi)).truncatingRemainder(dividingBy: 1.0)
                wave = 4.0 * abs(norm - 0.5) - 1.0
            } else {
                wave = sin(phase)
            }
            let env = Float(pow(1.0 - t, 2.4))
            samples[i] = Float(wave) * gain * env
        }
        return buffer
    }
}
