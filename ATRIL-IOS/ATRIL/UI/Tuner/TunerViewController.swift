import UIKit

final class TunerViewController: UIViewController {
    private enum DefaultsKey {
        static let instrument = "atril.tuner.instrument"
        static let tuning = "atril.tuner.tuning"
        static let a4 = "atril.tuner.a4"
        static let refTone = "atril.tuner.refTone"
    }

    private let audioEngine = TunerAudioEngine()
    private let tracker = TunerTracker()

    private var instrument: TunerInstrument = .guitar
    private var tuning: TunerTuning = MusicStudioMath.defaultTuning(for: .guitar)
    private var a4Hz: Double = 440.0
    private var lockedMidi: Int?
    private var playRefToneOnTap: Bool = true
    private var listening: Bool = false
    private var micError: String?
    private var reading: TunerReading?
    private var highlightedStringIndex: Int?

    // Needle: the target comes from the tracker (same value as the text readouts); the display value
    // follows it with a frame-time based exponential filter, independent of the display refresh rate.
    private var needleTarget: Double = 0
    private var displayedNeedle: Double = 0
    private var lastFrameTimestamp: CFTimeInterval = 0
    private var displayLink: CADisplayLink?

    private let instrumentControl = UISegmentedControl(items: ["GUITARRA", "BAJO"])
    private let a4Button = AtrilButton(type: .system)
    private let titleLbl = UILabel()
    private var headerLeading: NSLayoutConstraint!
    private var rightHeaderTrailing: NSLayoutConstraint!
    private var gridMaxW: NSLayoutConstraint!
    private var gridFillW: NSLayoutConstraint!
    private var gaugeWidthConstraint: NSLayoutConstraint!
    private var gaugeHeightConstraint: NSLayoutConstraint!

    private let noteReadoutLabel = UILabel()
    private let hzLabel = UILabel()
    private let statusLabel = UILabel()
    private let gaugeView = TunerGaugeView()
    private let centsLabel = UILabel()

    private let tuningButton = AtrilButton(type: .system)
    private let modeLabel = UILabel()
    private let speakerButton = AtrilButton(type: .system)
    private let stringsContainer = UIStackView()
    private var stringButtons: [(spec: TunerStringSpec, button: UIButton)] = []

    private let micStatusLabel = UILabel()
    private let micButton = AtrilButton(type: .system)
    private let adaptiveGrid = UIStackView()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = AtrilColors.bgPrimary
        loadPreferences()
        setupUI()
        applyTrackerConfiguration()
        applySearchRange()
        syncUI()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if listening {
            stopMicrophone()
        }
        audioEngine.stopReferenceTone()
    }

    deinit {
        stopDisplayLink()
        audioEngine.stopMicrophone()
        audioEngine.stopReferenceTone()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        applyResponsiveSizing()
    }

    private func applyResponsiveSizing() {
        let w = view.bounds.width
        guard w > 0 else { return }
        let narrow = w < 440

        let targetTitle = narrow ? "Afinador" : "Afinador Cromático"
        if titleLbl.text != targetTitle { titleLbl.text = targetTitle }
        let targetLead: CGFloat = narrow ? 12 : 20
        if headerLeading.constant != targetLead {
            headerLeading.constant = targetLead
            rightHeaderTrailing.constant = -targetLead
        }
        let targetFill: CGFloat = narrow ? -24 : -40
        if gridFillW.constant != targetFill { gridFillW.constant = targetFill }

        let gw = min(332, max(240, w - (narrow ? 28 : 48)))
        let gh = (gw * (188.0 / 332.0)).rounded()
        if abs(gaugeWidthConstraint.constant - gw) > 1 {
            gaugeWidthConstraint.constant = gw
            gaugeHeightConstraint.constant = gh
        }
        let targetNoteSize: CGFloat = narrow ? 50 : 60
        if noteReadoutLabel.font.pointSize != targetNoteSize {
            noteReadoutLabel.font = .monospacedDigitSystemFont(ofSize: targetNoteSize, weight: .bold)
        }
    }

    private func setupUI() {
        let header = UIView()
        header.backgroundColor = AtrilColors.bgPrimary
        header.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(header)

        let headerSep = UIView()
        headerSep.backgroundColor = UIColor(white: 1, alpha: 0.06)
        headerSep.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(headerSep)

        titleLbl.text = "Afinador Cromático"
        titleLbl.font = .systemFont(ofSize: 17, weight: .semibold)
        titleLbl.textColor = AtrilColors.textPrimary
        titleLbl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLbl.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(titleLbl)

        instrumentControl.selectedSegmentIndex = instrument == .bass ? 1 : 0
        instrumentControl.backgroundColor = UIColor(hex: 0x202026)
        instrumentControl.selectedSegmentTintColor = UIColor(hex: 0x2E2E36)
        instrumentControl.setTitleTextAttributes([
            .foregroundColor: AtrilColors.textSecondary,
            .font: UIFont.systemFont(ofSize: 11.5, weight: .semibold)
        ], for: .normal)
        instrumentControl.setTitleTextAttributes([
            .foregroundColor: AtrilColors.textPrimary,
            .font: UIFont.systemFont(ofSize: 11.5, weight: .semibold)
        ], for: .selected)
        instrumentControl.addTarget(self, action: #selector(handleInstrumentChanged), for: .valueChanged)

        a4Button.setTitleColor(AtrilColors.textPrimary, for: .normal)
        a4Button.titleLabel?.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        a4Button.backgroundColor = UIColor(hex: 0x202026)
        a4Button.layer.cornerRadius = 11
        a4Button.layer.borderWidth = 1
        a4Button.layer.borderColor = AtrilColors.borderSubtle.cgColor
        a4Button.contentEdgeInsets = UIEdgeInsets(top: 8, left: 10, bottom: 8, right: 10)
        a4Button.addTarget(self, action: #selector(handleToggleA4), for: .touchUpInside)

        let rightHeader = UIStackView(arrangedSubviews: [instrumentControl, a4Button])
        rightHeader.axis = .horizontal
        rightHeader.alignment = .center
        rightHeader.spacing = 6
        rightHeader.setContentCompressionResistancePriority(.required, for: .horizontal)
        rightHeader.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(rightHeader)

        let scrollView = UIScrollView()
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.alwaysBounceVertical = true
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scrollView)

        let guide = view.safeAreaLayoutGuide
        headerLeading = titleLbl.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 20)
        rightHeaderTrailing = rightHeader.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -20)

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: guide.topAnchor, constant: 8),
            header.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            header.heightAnchor.constraint(equalToConstant: 54),

            headerSep.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            headerSep.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            headerSep.bottomAnchor.constraint(equalTo: header.bottomAnchor),
            headerSep.heightAnchor.constraint(equalToConstant: 1),

            headerLeading,
            titleLbl.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            titleLbl.trailingAnchor.constraint(lessThanOrEqualTo: rightHeader.leadingAnchor, constant: -8),

            rightHeaderTrailing,
            rightHeader.centerYAnchor.constraint(equalTo: header.centerYAnchor),

            scrollView.topAnchor.constraint(equalTo: header.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: guide.bottomAnchor)
        ])

        // Top section: Note Readout + Gauge + Cents
        let topCol = UIStackView()
        topCol.axis = .vertical
        topCol.alignment = .center
        topCol.spacing = 8

        noteReadoutLabel.font = .monospacedDigitSystemFont(ofSize: 60, weight: .bold)
        noteReadoutLabel.textAlignment = .center

        hzLabel.font = .monospacedDigitSystemFont(ofSize: 13.5, weight: .medium)
        hzLabel.textColor = AtrilColors.textSecondary

        let dotLbl = UILabel()
        dotLbl.text = "·"
        dotLbl.textColor = AtrilColors.placeholder

        statusLabel.font = .systemFont(ofSize: 13.5, weight: .semibold)

        let subRow = UIStackView(arrangedSubviews: [hzLabel, dotLbl, statusLabel])
        subRow.axis = .horizontal
        subRow.spacing = 8

        gaugeView.translatesAutoresizingMaskIntoConstraints = false
        gaugeWidthConstraint = gaugeView.widthAnchor.constraint(equalToConstant: 332)
        gaugeHeightConstraint = gaugeView.heightAnchor.constraint(equalToConstant: 188)
        NSLayoutConstraint.activate([gaugeWidthConstraint, gaugeHeightConstraint])

        centsLabel.font = .monospacedDigitSystemFont(ofSize: 13.5, weight: .medium)
        centsLabel.textColor = AtrilColors.textSecondary
        centsLabel.textAlignment = .center

        topCol.addArrangedSubview(noteReadoutLabel)
        topCol.addArrangedSubview(subRow)
        topCol.addArrangedSubview(gaugeView)
        topCol.addArrangedSubview(centsLabel)

        // Bottom section: Mode bar + Strings Grid + Mic CTA
        let bottomCol = UIStackView()
        bottomCol.axis = .vertical
        bottomCol.spacing = 14

        let modeCard = UIView()
        modeCard.backgroundColor = AtrilColors.card
        modeCard.layer.cornerRadius = 12
        modeCard.layer.borderWidth = 1
        modeCard.layer.borderColor = AtrilColors.borderSubtle.cgColor

        modeLabel.font = .systemFont(ofSize: 12.5)
        modeLabel.textColor = UIColor(hex: 0xD1D1D6)
        modeLabel.numberOfLines = 2
        modeLabel.adjustsFontSizeToFitWidth = true
        modeLabel.minimumScaleFactor = 0.85
        modeLabel.lineBreakMode = .byTruncatingTail
        modeLabel.translatesAutoresizingMaskIntoConstraints = false

        speakerButton.layer.cornerRadius = 9
        speakerButton.addTarget(self, action: #selector(handleToggleSpeaker), for: .touchUpInside)
        speakerButton.translatesAutoresizingMaskIntoConstraints = false

        modeCard.addSubview(modeLabel)
        modeCard.addSubview(speakerButton)
        NSLayoutConstraint.activate([
            modeCard.heightAnchor.constraint(greaterThanOrEqualToConstant: 46),
            modeLabel.leadingAnchor.constraint(equalTo: modeCard.leadingAnchor, constant: 14),
            modeLabel.topAnchor.constraint(equalTo: modeCard.topAnchor, constant: 6),
            modeLabel.bottomAnchor.constraint(equalTo: modeCard.bottomAnchor, constant: -6),
            modeLabel.trailingAnchor.constraint(lessThanOrEqualTo: speakerButton.leadingAnchor, constant: -8),
            speakerButton.trailingAnchor.constraint(equalTo: modeCard.trailingAnchor, constant: -8),
            speakerButton.centerYAnchor.constraint(equalTo: modeCard.centerYAnchor),
            speakerButton.widthAnchor.constraint(equalToConstant: 34),
            speakerButton.heightAnchor.constraint(equalToConstant: 34)
        ])

        stringsContainer.axis = .vertical
        stringsContainer.spacing = 8

        micStatusLabel.font = .systemFont(ofSize: 12.5)
        micStatusLabel.textAlignment = .center
        micStatusLabel.numberOfLines = 0

        micButton.layer.cornerRadius = 16
        micButton.titleLabel?.font = .systemFont(ofSize: 15, weight: .semibold)
        micButton.heightAnchor.constraint(equalToConstant: 54).isActive = true
        micButton.addTarget(self, action: #selector(handleToggleMic), for: .touchUpInside)

        tuningButton.backgroundColor = AtrilColors.card
        tuningButton.layer.cornerRadius = 12
        tuningButton.layer.borderWidth = 1
        tuningButton.layer.borderColor = AtrilColors.borderSubtle.cgColor
        tuningButton.setTitleColor(AtrilColors.textPrimary, for: .normal)
        tuningButton.titleLabel?.font = .systemFont(ofSize: 14, weight: .semibold)
        tuningButton.titleLabel?.lineBreakMode = .byTruncatingTail
        tuningButton.contentHorizontalAlignment = .leading
        tuningButton.contentEdgeInsets = UIEdgeInsets(top: 0, left: 14, bottom: 0, right: 34)
        tuningButton.showsMenuAsPrimaryAction = true
        tuningButton.accessibilityLabel = "Seleccionar afinación"
        tuningButton.heightAnchor.constraint(equalToConstant: 44).isActive = true
        let chevron = UIImageView(image: UIImage(systemName: "chevron.up.chevron.down", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)))
        chevron.tintColor = AtrilColors.textMuted
        chevron.isUserInteractionEnabled = false
        chevron.translatesAutoresizingMaskIntoConstraints = false
        tuningButton.addSubview(chevron)
        NSLayoutConstraint.activate([
            chevron.trailingAnchor.constraint(equalTo: tuningButton.trailingAnchor, constant: -14),
            chevron.centerYAnchor.constraint(equalTo: tuningButton.centerYAnchor)
        ])

        bottomCol.addArrangedSubview(tuningButton)
        bottomCol.addArrangedSubview(modeCard)
        bottomCol.addArrangedSubview(stringsContainer)
        bottomCol.addArrangedSubview(micStatusLabel)
        bottomCol.addArrangedSubview(micButton)

        adaptiveGrid.axis = .vertical
        adaptiveGrid.alignment = .fill
        adaptiveGrid.distribution = .fill
        adaptiveGrid.spacing = 18
        adaptiveGrid.addArrangedSubview(topCol)
        adaptiveGrid.addArrangedSubview(bottomCol)
        adaptiveGrid.translatesAutoresizingMaskIntoConstraints = false

        let holder = UIView()
        holder.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(holder)
        holder.addSubview(adaptiveGrid)

        gridMaxW = adaptiveGrid.widthAnchor.constraint(lessThanOrEqualToConstant: 860)
        gridMaxW.priority = .required
        gridFillW = adaptiveGrid.widthAnchor.constraint(equalTo: holder.widthAnchor, constant: -40)
        gridFillW.priority = .defaultHigh

        NSLayoutConstraint.activate([
            holder.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            holder.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            holder.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            holder.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            holder.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor),
            holder.heightAnchor.constraint(greaterThanOrEqualTo: scrollView.frameLayoutGuide.heightAnchor),

            adaptiveGrid.centerXAnchor.constraint(equalTo: holder.centerXAnchor),
            adaptiveGrid.centerYAnchor.constraint(equalTo: holder.centerYAnchor),
            adaptiveGrid.topAnchor.constraint(greaterThanOrEqualTo: holder.topAnchor, constant: 18),
            adaptiveGrid.bottomAnchor.constraint(lessThanOrEqualTo: holder.bottomAnchor, constant: -18),
            adaptiveGrid.widthAnchor.constraint(lessThanOrEqualTo: holder.widthAnchor, constant: -16),
            gridMaxW,
            gridFillW
        ])

        rebuildStringsGrid()
    }

    // MARK: - Preferences

    private func loadPreferences() {
        let defaults = UserDefaults.standard
        if let raw = defaults.string(forKey: DefaultsKey.instrument), let saved = TunerInstrument(rawValue: raw) {
            instrument = saved
        }
        tuning = MusicStudioMath.tuning(withId: defaults.string(forKey: DefaultsKey.tuning), instrument: instrument)
        let savedA4 = defaults.double(forKey: DefaultsKey.a4)
        if savedA4 == 432.0 || savedA4 == 440.0 {
            a4Hz = savedA4
        }
        if defaults.object(forKey: DefaultsKey.refTone) != nil {
            playRefToneOnTap = defaults.bool(forKey: DefaultsKey.refTone)
        }
        instrumentControl.selectedSegmentIndex = instrument == .bass ? 1 : 0
    }

    private func savePreferences() {
        let defaults = UserDefaults.standard
        defaults.set(instrument.rawValue, forKey: DefaultsKey.instrument)
        defaults.set(tuning.id, forKey: DefaultsKey.tuning)
        defaults.set(a4Hz, forKey: DefaultsKey.a4)
        defaults.set(playRefToneOnTap, forKey: DefaultsKey.refTone)
    }

    // MARK: - Detector / tracker configuration

    private func applyTrackerConfiguration() {
        var cfg = tracker.configuration
        cfg.a4Hz = a4Hz
        tracker.configuration = cfg
        tracker.lockedMidi = lockedMidi
    }

    private func applySearchRange() {
        if let locked = lockedMidi {
            let target = MusicStudioMath.midiToFrequency(locked, a4Hz: a4Hz)
            audioEngine.setSearchRange(MusicStudioMath.lockedSearchRange(targetFrequency: target))
        } else {
            audioEngine.setSearchRange(MusicStudioMath.freeSearchRange(for: instrument))
        }
    }

    private func resetReading() {
        tracker.reset()
        tracker.lockedMidi = lockedMidi
        reading = nil
        needleTarget = 0
        highlightedStringIndex = nil
    }

    // MARK: - Strings grid & tuning menu

    private func rebuildStringsGrid() {
        stringsContainer.arrangedSubviews.forEach { $0.removeFromSuperview() }
        stringButtons.removeAll()

        let specs = tuning.strings
        let cols = specs.count <= 4 ? 2 : 3
        let rowCount = Int(ceil(Double(specs.count) / Double(cols)))

        for r in 0..<rowCount {
            let row = UIStackView()
            row.axis = .horizontal
            row.distribution = .fillEqually
            row.spacing = 8
            for c in 0..<cols {
                let idx = r * cols + c
                if idx < specs.count {
                    let spec = specs[idx]
                    let btn = AtrilButton(type: .system)
                    btn.tag = spec.midi
                    btn.layer.cornerRadius = 12
                    btn.layer.borderWidth = 1
                    btn.titleLabel?.numberOfLines = 2
                    btn.titleLabel?.textAlignment = .center
                    btn.heightAnchor.constraint(equalToConstant: 58).isActive = true
                    btn.accessibilityLabel = "Cuerda \(spec.label)"
                    btn.addTarget(self, action: #selector(handleStringTap(_:)), for: .touchUpInside)
                    row.addArrangedSubview(btn)
                    stringButtons.append((spec: spec, button: btn))
                } else {
                    // Keep column widths equal on the last, partially filled row.
                    let spacer = UIView()
                    row.addArrangedSubview(spacer)
                }
            }
            stringsContainer.addArrangedSubview(row)
        }
    }

    private func rebuildTuningMenu() {
        let actions = MusicStudioMath.tunings(for: instrument).map { option -> UIAction in
            UIAction(title: option.name, state: option.id == tuning.id ? .on : .off) { [weak self] _ in
                self?.selectTuning(option)
            }
        }
        tuningButton.menu = UIMenu(title: "Afinación", children: actions)
        tuningButton.setTitle("Afinación · \(tuning.name)", for: .normal)
    }

    private func selectTuning(_ option: TunerTuning) {
        guard option.id != tuning.id else { return }
        tuning = option
        lockedMidi = nil
        resetReading()
        applyTrackerConfiguration()
        applySearchRange()
        rebuildStringsGrid()
        savePreferences()
        syncUI()
    }

    // MARK: - Needle animation (frame-time based)

    private func startDisplayLink() {
        if let link = displayLink {
            link.isPaused = false
            return
        }
        let link = CADisplayLink(target: self, selector: #selector(stepFrame(_:)))
        link.preferredFramesPerSecond = 60
        lastFrameTimestamp = 0
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func wakeDisplayLink() {
        displayLink?.isPaused = false
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        lastFrameTimestamp = 0
    }

    @objc private func stepFrame(_ link: CADisplayLink) {
        let timestamp = link.timestamp
        let dt = lastFrameTimestamp > 0 ? max(0.001, min(0.1, timestamp - lastFrameTimestamp)) : 1.0 / 60.0
        lastFrameTimestamp = timestamp

        // Track expiry also runs here, so a stalled detector can never leave a frozen reading on screen.
        let mediaNow = CACurrentMediaTime()
        if reading != nil, tracker.noteMissed(at: mediaNow) {
            reading = nil
            highlightedStringIndex = nil
            updateReadout()
            refreshStringStyles()
        }

        let hasReading = reading != nil
        let goal = hasReading ? needleTarget : 0.0
        let tau = hasReading ? 0.035 : 0.28
        displayedNeedle += (goal - displayedNeedle) * (1.0 - exp(-dt / tau))

        let state: TunerGaugeView.NeedleState
        if let r = reading {
            if !tracker.isLive(at: mediaNow) {
                state = .stale
            } else {
                state = r.status == .inTune ? .inTune : .active
            }
        } else {
            state = .idle
        }
        gaugeView.setNeedle(cents: displayedNeedle, state: state)

        if !hasReading && abs(displayedNeedle) < 0.05 {
            displayedNeedle = 0
            gaugeView.setNeedle(cents: 0, state: .idle)
            link.isPaused = true
            lastFrameTimestamp = 0
        }
    }

    // MARK: - Detection callbacks

    private func handlePitch(_ sample: PitchSample) {
        guard listening else { return }
        guard let r = tracker.process(frequency: sample.frequency, clarity: sample.clarity, rms: sample.rms, at: sample.timestamp) else { return }
        let previousStatus = reading?.status
        reading = r
        needleTarget = r.needleCents
        updateReadout()
        if previousStatus != r.status || highlightedStringIndex != currentNearestStringIndex() {
            refreshStringStyles()
        }
        wakeDisplayLink()
    }

    private func handleNoPitch(_ timestamp: TimeInterval) {
        guard listening else { return }
        if tracker.noteMissed(at: timestamp) {
            reading = nil
            highlightedStringIndex = nil
            updateReadout()
            refreshStringStyles()
            wakeDisplayLink()
        }
    }

    private func currentNearestStringIndex() -> Int? {
        guard lockedMidi == nil, let r = reading else { return nil }
        return MusicStudioMath.nearestStringIndex(frequency: r.frequency, strings: tuning.strings, a4Hz: a4Hz)
    }

    // MARK: - UI sync

    private func setTextIfNeeded(_ label: UILabel, _ text: String) {
        if label.text != text { label.text = text }
    }

    /// Integer shown for the cents readout. It only changes when the value moves clearly past the current digit,
    /// so the number does not flicker between neighbours when the pitch sits near a rounding boundary.
    private var shownCents: Int = 0

    private func signedCentsText(_ cents: Double) -> String {
        if abs(cents - Double(shownCents)) > 0.75 || reading == nil {
            shownCents = Int(cents.rounded())
        }
        let rounded = shownCents
        if rounded == 0 { return "0 cents" }
        return "\(rounded > 0 ? "+" : "−")\(abs(rounded)) cents"
    }

    private func updateReadout() {
        let lockedSpec = tuning.strings.first { $0.midi == lockedMidi }

        if let r = reading {
            let inTune = r.status == .inTune
            setTextIfNeeded(noteReadoutLabel, r.label)
            noteReadoutLabel.textColor = inTune ? AtrilColors.green : AtrilColors.textPrimary
            setTextIfNeeded(hzLabel, String(format: "%.1f Hz", r.frequency))
            setTextIfNeeded(centsLabel, signedCentsText(r.cents))
            gaugeView.accessibilityValue = "\(r.label), \(signedCentsText(r.cents))"
        } else {
            setTextIfNeeded(noteReadoutLabel, lockedSpec?.label ?? "–")
            noteReadoutLabel.textColor = AtrilColors.textPrimary
            setTextIfNeeded(hzLabel, "— Hz")
            setTextIfNeeded(centsLabel, "— cents")
            gaugeView.accessibilityValue = "Sin señal"
        }

        if !listening {
            setTextIfNeeded(statusLabel, "En espera")
            statusLabel.textColor = AtrilColors.textSecondary
        } else if let r = reading {
            switch r.status {
            case .inTune:
                setTextIfNeeded(statusLabel, "Afinado")
                statusLabel.textColor = AtrilColors.green
            case .flat:
                setTextIfNeeded(statusLabel, abs(r.cents) > 50 ? "Muy bajo (tensar)" : "Bajo (tensar)")
                statusLabel.textColor = AtrilColors.gold
            case .sharp:
                setTextIfNeeded(statusLabel, abs(r.cents) > 50 ? "Muy alto (aflojar)" : "Alto (aflojar)")
                statusLabel.textColor = AtrilColors.gold
            }
        } else {
            setTextIfNeeded(statusLabel, "Escuchando...")
            statusLabel.textColor = AtrilColors.textSecondary
        }
    }

    private func refreshStringStyles() {
        highlightedStringIndex = currentNearestStringIndex()
        let liveStatus = reading?.status
        for (idx, item) in stringButtons.enumerated() {
            let spec = item.spec
            let btn = item.button
            let hz = MusicStudioMath.midiToFrequency(spec.midi, a4Hz: a4Hz)
            let isLocked = lockedMidi == spec.midi
            let isNearest = highlightedStringIndex == idx
            let lockedInTune = isLocked && liveStatus == .inTune

            if lockedInTune {
                btn.backgroundColor = AtrilColors.green.withAlphaComponent(0.16)
                btn.layer.borderColor = AtrilColors.green.cgColor
            } else if isLocked {
                btn.backgroundColor = AtrilColors.gold.withAlphaComponent(0.18)
                btn.layer.borderColor = AtrilColors.gold.cgColor
            } else if isNearest {
                btn.backgroundColor = AtrilColors.card
                btn.layer.borderColor = AtrilColors.gold.withAlphaComponent(0.5).cgColor
            } else {
                btn.backgroundColor = AtrilColors.card
                btn.layer.borderColor = AtrilColors.borderSubtle.cgColor
            }

            let attr = NSMutableAttributedString(
                string: "\(spec.label)\n",
                attributes: [.font: UIFont.systemFont(ofSize: 14.5, weight: .semibold), .foregroundColor: AtrilColors.textPrimary]
            )
            attr.append(NSAttributedString(
                string: String(format: "%.2f Hz", hz),
                attributes: [.font: UIFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular), .foregroundColor: AtrilColors.textSecondary]
            ))
            btn.setAttributedTitle(attr, for: .normal)
        }
    }

    private func syncUI() {
        a4Button.setTitle("A4 = \(Int(a4Hz)) Hz", for: .normal)
        rebuildTuningMenu()
        updateReadout()

        let lockedSpec = tuning.strings.first { $0.midi == lockedMidi }
        if let locked = lockedSpec {
            let hz = MusicStudioMath.midiToFrequency(locked.midi, a4Hz: a4Hz)
            modeLabel.text = String(format: "Fijada: %@ · %.2f Hz · toca otra vez para modo libre", locked.label, hz)
        } else {
            modeLabel.text = "Modo libre · toca una cuerda para fijarla y oír su tono"
        }

        let spkCfg = UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        if playRefToneOnTap {
            speakerButton.setImage(UIImage(systemName: "speaker.wave.2.fill", withConfiguration: spkCfg), for: .normal)
            speakerButton.tintColor = AtrilColors.gold
            speakerButton.backgroundColor = AtrilColors.gold.withAlphaComponent(0.14)
            speakerButton.accessibilityLabel = "Tono de referencia activado"
        } else {
            speakerButton.setImage(UIImage(systemName: "speaker.slash.fill", withConfiguration: spkCfg), for: .normal)
            speakerButton.tintColor = AtrilColors.textMuted
            speakerButton.backgroundColor = .clear
            speakerButton.accessibilityLabel = "Tono de referencia desactivado"
        }

        refreshStringStyles()

        if let err = micError {
            micStatusLabel.text = err
            micStatusLabel.textColor = UIColor(hex: 0xFF6961)
        } else if listening {
            micStatusLabel.text = "Micrófono activo · toca una cuerda para fijarla"
            micStatusLabel.textColor = UIColor(hex: 0x8E8E93)
        } else {
            micStatusLabel.text = "Pulsa «Iniciar micrófono» para afinar"
            micStatusLabel.textColor = UIColor(hex: 0x8E8E93)
        }

        let micCfg = UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        if listening {
            micButton.backgroundColor = AtrilColors.red
            micButton.setTitle(" Detener micrófono", for: .normal)
            micButton.setTitleColor(.white, for: .normal)
            micButton.tintColor = .white
            micButton.setImage(UIImage(systemName: "mic.slash.fill", withConfiguration: micCfg), for: .normal)
        } else {
            micButton.backgroundColor = AtrilColors.gold
            micButton.setTitle(" Iniciar micrófono", for: .normal)
            micButton.setTitleColor(AtrilColors.bgPrimary, for: .normal)
            micButton.tintColor = AtrilColors.bgPrimary
            micButton.setImage(UIImage(systemName: "mic.fill", withConfiguration: micCfg), for: .normal)
        }
    }

    // MARK: - Microphone control

    private func startMicrophone() {
        micError = nil
        resetReading()
        displayedNeedle = 0
        applyTrackerConfiguration()
        applySearchRange()

        audioEngine.startMicrophone(
            onPitch: { [weak self] sample in
                self?.handlePitch(sample)
            },
            onNoPitch: { [weak self] timestamp in
                self?.handleNoPitch(timestamp)
            },
            onStateChange: { [weak self] active in
                guard let self = self else { return }
                self.listening = active
                if active {
                    self.startDisplayLink()
                } else {
                    self.stopDisplayLink()
                }
                self.syncUI()
            },
            onError: { [weak self] msg in
                guard let self = self else { return }
                self.micError = msg
                self.listening = false
                self.stopDisplayLink()
                self.syncUI()
            }
        )
    }

    private func stopMicrophone() {
        stopDisplayLink()
        audioEngine.stopMicrophone()
        listening = false
        resetReading()
        displayedNeedle = 0
        gaugeView.setNeedle(cents: 0, state: .idle)
        syncUI()
    }

    // MARK: - Actions

    @objc private func handleInstrumentChanged() {
        instrument = instrumentControl.selectedSegmentIndex == 1 ? .bass : .guitar
        tuning = MusicStudioMath.defaultTuning(for: instrument)
        lockedMidi = nil
        resetReading()
        applyTrackerConfiguration()
        applySearchRange()
        rebuildStringsGrid()
        savePreferences()
        syncUI()
    }

    @objc private func handleToggleA4() {
        a4Hz = (a4Hz == 440.0) ? 432.0 : 440.0
        resetReading()
        applyTrackerConfiguration()
        applySearchRange()
        savePreferences()
        syncUI()
    }

    @objc private func handleToggleSpeaker() {
        playRefToneOnTap.toggle()
        if !playRefToneOnTap {
            audioEngine.stopReferenceTone()
        }
        savePreferences()
        syncUI()
    }

    @objc private func handleStringTap(_ sender: UIButton) {
        let midi = sender.tag
        lockedMidi = (lockedMidi == midi) ? nil : midi
        resetReading()
        tracker.lockedMidi = lockedMidi
        applySearchRange()
        if playRefToneOnTap {
            audioEngine.playReferenceTone(frequency: MusicStudioMath.midiToFrequency(midi, a4Hz: a4Hz))
        }
        syncUI()
    }

    @objc private func handleToggleMic() {
        if listening {
            stopMicrophone()
        } else {
            startMicrophone()
        }
    }
}

/// Semicircular cents gauge. The static dial (arc, ticks, labels) is drawn once per size with Core Graphics;
/// the needle is a CAShapeLayer rotated by the GPU, so moving it costs almost nothing on an A8X.
/// The sweep is ±60° for ±50 cents, with the in-tune zone (±5 cents) drawn to scale.
private final class TunerGaugeView: UIView {
    enum NeedleState {
        case idle
        case stale
        case active
        case inTune
    }

    private static let referenceSize = CGSize(width: 332, height: 188)
    private let halfSweep: CGFloat = .pi / 3.0

    private let needleLayer = CAShapeLayer()
    private let hubLayer = CAShapeLayer()
    private var laidOutSize: CGSize = .zero
    private var state: NeedleState = .idle
    private var cents: Double = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        contentMode = .redraw
        layer.addSublayer(needleLayer)
        layer.addSublayer(hubLayer)
        isAccessibilityElement = true
        accessibilityLabel = "Aguja del afinador"
        accessibilityTraits = .updatesFrequently
        applyColors()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private var geometry: (center: CGPoint, radius: CGFloat, scale: CGFloat) {
        let ref = TunerGaugeView.referenceSize
        let scale = max(0.1, min(bounds.width / ref.width, bounds.height / ref.height))
        return (CGPoint(x: bounds.midX, y: bounds.height - 22 * scale), 112 * scale, scale)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != laidOutSize, bounds.width > 0, bounds.height > 0 else { return }
        laidOutSize = bounds.size
        let g = geometry

        let tipR = g.radius - 3 * g.scale
        let reach = tipR + 6
        let layerBounds = CGRect(x: -reach, y: -reach, width: reach * 2, height: reach * 2)

        let needle = UIBezierPath()
        let headHalf = 7 * g.scale
        let tailHalf = 3.2 * g.scale
        needle.move(to: CGPoint(x: 0, y: -tipR))
        needle.addLine(to: CGPoint(x: headHalf, y: -tipR * 0.2))
        needle.addLine(to: CGPoint(x: tailHalf, y: 14 * g.scale))
        needle.addLine(to: CGPoint(x: -tailHalf, y: 14 * g.scale))
        needle.addLine(to: CGPoint(x: -headHalf, y: -tipR * 0.2))
        needle.close()

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        needleLayer.bounds = layerBounds
        needleLayer.position = g.center
        needleLayer.path = needle.cgPath
        needleLayer.lineJoin = .round
        needleLayer.lineWidth = 1

        hubLayer.bounds = layerBounds
        hubLayer.position = g.center
        let hubD = 16 * g.scale
        hubLayer.path = UIBezierPath(ovalIn: CGRect(x: -hubD / 2, y: -hubD / 2, width: hubD, height: hubD)).cgPath
        hubLayer.lineWidth = max(2.2, 3 * g.scale)
        CATransaction.commit()

        applyColors()
        setNeedle(cents: cents, state: state)
    }

    func setNeedle(cents newCents: Double, state newState: NeedleState) {
        cents = newCents
        let clamped = max(-50.0, min(50.0, newCents))
        let angle = CGFloat(clamped / 50.0) * halfSweep

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        needleLayer.transform = CATransform3DMakeRotation(angle, 0, 0, 1)
        if newState != state {
            state = newState
            applyColors()
        }
        CATransaction.commit()
    }

    private func applyColors() {
        let fill: UIColor
        let hubStroke: UIColor
        switch state {
        case .idle:
            fill = UIColor(white: 1, alpha: 0.28)
            hubStroke = AtrilColors.textMuted
        case .stale:
            fill = UIColor(white: 1, alpha: 0.55)
            hubStroke = AtrilColors.textMuted
        case .active:
            fill = AtrilColors.textPrimary
            hubStroke = AtrilColors.gold
        case .inTune:
            fill = AtrilColors.green
            hubStroke = AtrilColors.green
        }
        needleLayer.fillColor = fill.cgColor
        needleLayer.strokeColor = UIColor(white: 0.05, alpha: 0.6).cgColor
        hubLayer.fillColor = AtrilColors.bgPrimary.cgColor
        hubLayer.strokeColor = hubStroke.cgColor
    }

    override func draw(_ rect: CGRect) {
        let g = geometry
        let center = g.center
        let radius = g.radius
        let scale = g.scale
        let top = -CGFloat.pi / 2.0

        let track = UIBezierPath(arcCenter: center, radius: radius, startAngle: top - halfSweep, endAngle: top + halfSweep, clockwise: true)
        UIColor(white: 1, alpha: 0.12).setStroke()
        track.lineWidth = max(7, 11 * scale)
        track.lineCapStyle = .round
        track.stroke()

        // In-tune zone: ±5 cents, to scale.
        let greenDelta = halfSweep * (5.0 / 50.0)
        let zone = UIBezierPath(arcCenter: center, radius: radius, startAngle: top - greenDelta, endAngle: top + greenDelta, clockwise: true)
        AtrilColors.green.withAlphaComponent(0.85).setStroke()
        zone.lineWidth = max(7, 11 * scale)
        zone.lineCapStyle = .round
        zone.stroke()

        for c in stride(from: -50, through: 50, by: 5) {
            let frac = CGFloat(c) / 50.0
            let angle = top + frac * halfSweep
            let isCenter = c == 0
            let isMajor = c % 25 == 0
            let innerR = radius - (isCenter ? 16 : (isMajor ? 13 : 10)) * scale
            let outerR = radius + (isCenter ? 9 : (isMajor ? 6 : 4)) * scale
            let tick = UIBezierPath()
            tick.move(to: CGPoint(x: center.x + cos(angle) * innerR, y: center.y + sin(angle) * innerR))
            tick.addLine(to: CGPoint(x: center.x + cos(angle) * outerR, y: center.y + sin(angle) * outerR))
            (isCenter ? AtrilColors.green : UIColor(white: 1, alpha: isMajor ? 0.34 : 0.2)).setStroke()
            tick.lineWidth = isCenter ? 2.5 : (isMajor ? 1.8 : 1.2)
            tick.lineCapStyle = .round
            tick.stroke()
        }

        let labels: [(text: String, frac: CGFloat, color: UIColor)] = [
            ("−50", -1.0, AtrilColors.textMuted),
            ("−25", -0.5, AtrilColors.textMuted),
            ("0", 0.0, AtrilColors.green),
            ("+25", 0.5, AtrilColors.textMuted),
            ("+50", 1.0, AtrilColors.textMuted)
        ]
        for item in labels {
            let angle = top + item.frac * halfSweep
            let labelRadius = radius + 26 * scale
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedDigitSystemFont(ofSize: max(9.5, (item.frac == 0 ? 12.5 : 11) * scale), weight: item.frac == 0 ? .bold : .medium),
                .foregroundColor: item.color
            ]
            let size = (item.text as NSString).size(withAttributes: attrs)
            let point = CGPoint(
                x: center.x + cos(angle) * labelRadius - size.width / 2,
                y: center.y + sin(angle) * labelRadius - size.height / 2
            )
            (item.text as NSString).draw(at: point, withAttributes: attrs)
        }

        // Flat / sharp glyphs at the ends of the dial.
        let glyphAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: max(14, 18 * scale), weight: .semibold),
            .foregroundColor: AtrilColors.textSecondary
        ]
        for (glyph, frac) in [("♭", CGFloat(-1.0)), ("♯", CGFloat(1.0))] {
            let angle = top + frac * halfSweep
            let r = radius - 34 * scale
            let size = (glyph as NSString).size(withAttributes: glyphAttrs)
            let point = CGPoint(
                x: center.x + cos(angle) * r - size.width / 2,
                y: center.y + sin(angle) * r - size.height / 2
            )
            (glyph as NSString).draw(at: point, withAttributes: glyphAttrs)
        }
    }
}
