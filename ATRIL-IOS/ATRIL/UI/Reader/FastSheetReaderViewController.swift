import PDFKit
import UIKit

/// Borderless fullscreen sheet reader for the iPad Air 2.
///
/// Navigation model ("latest request wins"): every page turn moves the target page immediately; only the newest
/// request is ever loaded (older loads are cancelled before they start) and a finished load is shown only if it is
/// still the newest one. The current page stays on screen until the next bitmap is decoded, then the two pages
/// crossfade (no black frame). Two reusable page views are used for the whole session: no per-page controllers.
final class FastSheetReaderViewController: UIViewController,
    UIGestureRecognizerDelegate,
    MetronomeObserver {

    private let slides: [ReaderSlide]
    private var nav: ReaderNavigationState
    private let liveMode: Bool
    private var studyControlsExpanded = false

    private let pager = ReaderPagerView()
    private var currentIndex: Int { return nav.targetIndex }
    private let closeButton = AtrilButton(type: .system)
    private let pageBadgeLabel = UILabel()
    private var badgeHideWork: DispatchWorkItem?
    private var loadTicket: RenderTicket?
    private var prefetchTicket: RenderTicket?
    private var relayoutTicket: RenderTicket?
    private var prefetchWork: DispatchWorkItem?
    private var relayoutWork: DispatchWorkItem?
    private var lastDirection = 1
    private var lastLaidOutSize: CGSize = .zero
    private var didStartInitialLoad = false
    private var isLandscape = false
    private var swipeLeftRecognizer: UISwipeGestureRecognizer!
    private var swipeRightRecognizer: UISwipeGestureRecognizer!
    private var sideTapRecognizer: UITapGestureRecognizer!
    private var doubleTapRecognizer: UITapGestureRecognizer!
    /// Fraction of the width on each side that turns pages. Wide enough for a thumb, never reaching the middle.
    private let sideZoneFraction: CGFloat = 0.28

    // Floating top-left study click controls
    private let studyContainer = UIStackView()
    private let collapsedGaugeButton = AtrilButton(type: .system)
    private let expandedPill = UIView()
    private let pillPlayButton = AtrilButton(type: .system)
    private let pillBpmLabel = UILabel()
    private let pillMinusBtn = AtrilButton(type: .system)
    private let pillPlusBtn = AtrilButton(type: .system)
    private let pillCloseBtn = AtrilButton(type: .system)
    private let dotsPill = UIView()
    private let visualDots = VisualBeatDotsView(size: .sm)

    init(note: Note, initialAttachmentId: String?, initialPageNumber: Int?, liveMode: Bool) {
        let built = NoteLogic.buildNoteSlides(note)
        self.slides = built
        self.nav = ReaderNavigationState(
            count: built.count,
            index: NoteLogic.resolveReaderSlideIndex(slides: built, attachmentId: initialAttachmentId, pageNumber: initialPageNumber)
        )
        self.liveMode = liveMode
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .fullScreen
        modalTransitionStyle = .crossDissolve
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var prefersStatusBarHidden: Bool { false }
    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        setupPager()
        configureReaderOverlayControls()
        setupNavigationGestures()
        MetronomeAudioEngine.shared.addObserver(self)
        syncUI()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        schedulePrefetch()
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        // Orientation comes from the real layout size (never from the accelerometer), so face-up/flat positions
        // cannot flip the mode and no reader state is rebuilt.
        isLandscape = ReaderNavigationState.isLandscape(size: size)
        updateSwipeAvailability()
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        prefetchWork?.cancel()
        prefetchTicket?.cancel()
        prefetchTicket = nil
        pager.releaseMemory()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        isLandscape = ReaderNavigationState.isLandscape(size: view.bounds.size)
        updateSwipeAvailability()
        handlePagerSizeChange()
        let narrow = view.bounds.width < 430
        let desiredAxis: NSLayoutConstraint.Axis = narrow ? .vertical : .horizontal
        if studyContainer.axis != desiredAxis {
            studyContainer.axis = desiredAxis
            studyContainer.alignment = narrow ? .leading : .center
        }
    }

    deinit {
        loadTicket?.cancel()
        prefetchTicket?.cancel()
        relayoutTicket?.cancel()
        prefetchWork?.cancel()
        relayoutWork?.cancel()
        badgeHideWork?.cancel()
        MetronomeAudioEngine.shared.removeObserver(self)
    }

    private func setupPager() {
        pager.translatesAutoresizingMaskIntoConstraints = false
        pager.onZoomChanged = { [weak self] _ in
            self?.updateSwipeAvailability()
        }
        view.addSubview(pager)
        let guide = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            pager.topAnchor.constraint(equalTo: guide.topAnchor),
            pager.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            pager.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            pager.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])
    }

    private func configureReaderOverlayControls() {
        let guide = view.safeAreaLayoutGuide

        // Top-right close button
        let xCfg = UIImage.SymbolConfiguration(pointSize: 16, weight: .bold)
        closeButton.setImage(UIImage(systemName: "xmark", withConfiguration: xCfg), for: .normal)
        closeButton.tintColor = .white
        closeButton.backgroundColor = UIColor.black.withAlphaComponent(0.65)
        closeButton.layer.cornerRadius = 22
        closeButton.layer.borderWidth = 1
        closeButton.layer.borderColor = UIColor(white: 1, alpha: 0.16).cgColor
        closeButton.accessibilityLabel = "Cerrar lector"
        closeButton.addTarget(self, action: #selector(handleCloseTap), for: .touchUpInside)
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(closeButton)

        // Top-left study click capsule (hidden in liveMode)
        studyContainer.axis = .horizontal
        studyContainer.alignment = .center
        studyContainer.spacing = 6
        studyContainer.isHidden = liveMode
        studyContainer.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(studyContainer)

        let gaugeCfg = UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)
        collapsedGaugeButton.setImage(UIImage(systemName: "speedometer", withConfiguration: gaugeCfg), for: .normal)
        collapsedGaugeButton.tintColor = UIColor(white: 1, alpha: 0.72)
        collapsedGaugeButton.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        collapsedGaugeButton.layer.cornerRadius = 22
        collapsedGaugeButton.layer.borderWidth = 1
        collapsedGaugeButton.layer.borderColor = UIColor(white: 1, alpha: 0.14).cgColor
        collapsedGaugeButton.accessibilityLabel = "Click de estudio"
        collapsedGaugeButton.addTarget(self, action: #selector(handleExpandStudyTap), for: .touchUpInside)
        collapsedGaugeButton.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            collapsedGaugeButton.widthAnchor.constraint(equalToConstant: 44),
            collapsedGaugeButton.heightAnchor.constraint(equalToConstant: 44)
        ])

        // Expanded study pill
        expandedPill.backgroundColor = UIColor.black.withAlphaComponent(0.78)
        expandedPill.layer.cornerRadius = 21
        expandedPill.layer.borderWidth = 1
        expandedPill.layer.borderColor = UIColor(white: 1, alpha: 0.16).cgColor
        expandedPill.translatesAutoresizingMaskIntoConstraints = false

        pillPlayButton.layer.cornerRadius = 17
        pillPlayButton.addTarget(self, action: #selector(handleToggleClickTap), for: .touchUpInside)
        pillPlayButton.translatesAutoresizingMaskIntoConstraints = false

        pillBpmLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .bold)
        pillBpmLabel.textColor = .white
        pillBpmLabel.textAlignment = .center
        pillBpmLabel.translatesAutoresizingMaskIntoConstraints = false
        pillBpmLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 30).isActive = true

        configureMiniCircleBtn(pillMinusBtn, title: "−", action: #selector(handleMinusTap))
        configureMiniCircleBtn(pillPlusBtn, title: "+", action: #selector(handlePlusTap))

        let smXCfg = UIImage.SymbolConfiguration(pointSize: 12, weight: .bold)
        pillCloseBtn.setImage(UIImage(systemName: "xmark", withConfiguration: smXCfg), for: .normal)
        pillCloseBtn.tintColor = UIColor(white: 1, alpha: 0.75)
        pillCloseBtn.addTarget(self, action: #selector(handleCollapseStudyTap), for: .touchUpInside)
        pillCloseBtn.translatesAutoresizingMaskIntoConstraints = false

        let pillStack = UIStackView(arrangedSubviews: [pillPlayButton, pillBpmLabel, pillMinusBtn, pillPlusBtn, pillCloseBtn])
        pillStack.axis = .horizontal
        pillStack.alignment = .center
        pillStack.spacing = 6
        pillStack.translatesAutoresizingMaskIntoConstraints = false
        expandedPill.addSubview(pillStack)

        NSLayoutConstraint.activate([
            pillPlayButton.widthAnchor.constraint(equalToConstant: 34),
            pillPlayButton.heightAnchor.constraint(equalToConstant: 34),
            pillCloseBtn.widthAnchor.constraint(equalToConstant: 32),
            pillCloseBtn.heightAnchor.constraint(equalToConstant: 32),
            pillStack.topAnchor.constraint(equalTo: expandedPill.topAnchor, constant: 4),
            pillStack.bottomAnchor.constraint(equalTo: expandedPill.bottomAnchor, constant: -4),
            pillStack.leadingAnchor.constraint(equalTo: expandedPill.leadingAnchor, constant: 5),
            pillStack.trailingAnchor.constraint(equalTo: expandedPill.trailingAnchor, constant: -6)
        ])

        dotsPill.backgroundColor = UIColor.black.withAlphaComponent(0.72)
        dotsPill.layer.cornerRadius = 15
        dotsPill.layer.borderWidth = 1
        dotsPill.layer.borderColor = UIColor(white: 1, alpha: 0.16).cgColor
        dotsPill.isUserInteractionEnabled = false
        dotsPill.translatesAutoresizingMaskIntoConstraints = false
        visualDots.translatesAutoresizingMaskIntoConstraints = false
        dotsPill.addSubview(visualDots)
        NSLayoutConstraint.activate([
            visualDots.topAnchor.constraint(equalTo: dotsPill.topAnchor, constant: 8),
            visualDots.bottomAnchor.constraint(equalTo: dotsPill.bottomAnchor, constant: -8),
            visualDots.leadingAnchor.constraint(equalTo: dotsPill.leadingAnchor, constant: 10),
            visualDots.trailingAnchor.constraint(equalTo: dotsPill.trailingAnchor, constant: -10)
        ])

        studyContainer.addArrangedSubview(collapsedGaugeButton)
        studyContainer.addArrangedSubview(expandedPill)
        studyContainer.addArrangedSubview(dotsPill)

        // Discreet page indicator (flat, translucent, no blur: cheap on the A8X).
        pageBadgeLabel.backgroundColor = UIColor.black.withAlphaComponent(0.5)
        pageBadgeLabel.textColor = UIColor(white: 1, alpha: 0.82)
        pageBadgeLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        pageBadgeLabel.textAlignment = .center
        pageBadgeLabel.layer.cornerRadius = 10
        pageBadgeLabel.clipsToBounds = true
        pageBadgeLabel.isUserInteractionEnabled = false
        pageBadgeLabel.alpha = 0
        pageBadgeLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(pageBadgeLabel)

        NSLayoutConstraint.activate([
            closeButton.topAnchor.constraint(equalTo: guide.topAnchor, constant: 12),
            closeButton.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -14),
            closeButton.widthAnchor.constraint(equalToConstant: 44),
            closeButton.heightAnchor.constraint(equalToConstant: 44),

            studyContainer.topAnchor.constraint(equalTo: guide.topAnchor, constant: 12),
            studyContainer.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 14),
            studyContainer.trailingAnchor.constraint(lessThanOrEqualTo: closeButton.leadingAnchor, constant: -8),

            pageBadgeLabel.bottomAnchor.constraint(equalTo: guide.bottomAnchor, constant: -12),
            pageBadgeLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            pageBadgeLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 56),
            pageBadgeLabel.heightAnchor.constraint(equalToConstant: 22)
        ])
    }

    private func configureMiniCircleBtn(_ btn: UIButton, title: String, action: Selector) {
        btn.setTitle(title, for: .normal)
        btn.setTitleColor(.white, for: .normal)
        btn.titleLabel?.font = .monospacedDigitSystemFont(ofSize: 14, weight: .semibold)
        btn.backgroundColor = UIColor(white: 1, alpha: 0.12)
        btn.layer.cornerRadius = 17
        btn.addTarget(self, action: action, for: .touchUpInside)
        btn.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            btn.widthAnchor.constraint(equalToConstant: 34),
            btn.heightAnchor.constraint(equalToConstant: 34)
        ])
    }

    private var screenScale: CGFloat { return min(UIScreen.main.scale, 2.0) }

    /// Called from layout: starts the first load once the real size is known, and re-renders the visible page
    /// at the new resolution (debounced) after a rotation.
    private func handlePagerSizeChange() {
        let size = pager.bounds.size
        guard size.width > 100, size.height > 100 else { return }
        if !didStartInitialLoad {
            didStartInitialLoad = true
            lastLaidOutSize = size
            guard !slides.isEmpty else { return }
            loadPage(index: nav.targetIndex, generation: nav.generation, initial: true)
            return
        }
        guard abs(size.width - lastLaidOutSize.width) > 1 || abs(size.height - lastLaidOutSize.height) > 1 else { return }
        lastLaidOutSize = size
        relayoutWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.refreshCurrentPageResolution()
        }
        relayoutWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
    }

    /// Loads `index` for the given generation. Anything older is cancelled; the result is shown only if still newest.
    private func loadPage(index: Int, generation: Int, initial: Bool) {
        loadTicket?.cancel()
        loadTicket = nil
        guard index >= 0, index < slides.count else { return }
        let slide = slides[index]
        let attachment = slide.readerAttachment
        let fit = pager.bounds.size
        guard fit.width > 100, fit.height > 100 else { return }

        let present: (UIImage?) -> Void = { [weak self] image in
            guard let self = self, self.nav.commit(generation: generation) else { return }
            self.loadTicket = nil
            self.pager.setLoading(false)
            let shown = image ?? FastSheetReaderViewController.placeholderImage()
            if initial {
                self.pager.showImmediately(image: shown, slide: slide, attachment: attachment)
            } else {
                self.pager.crossfade(to: shown, slide: slide, attachment: attachment)
            }
            self.updateSwipeAvailability()
            self.schedulePrefetch()
        }

        if let cached = AtrilRepository.shared.cachedPage(for: attachment, pageNumber: slide.pageNumber, fitSize: fit, scale: screenScale) {
            present(cached)
            return
        }
        pager.setLoading(true)
        loadTicket = AtrilRepository.shared.renderPage(
            for: attachment,
            pageNumber: slide.pageNumber,
            fitSize: fit,
            scale: screenScale
        ) { image in
            present(image)
        }
    }

    private func refreshCurrentPageResolution() {
        guard pager.front.hasImage, !nav.hasPendingTransition else { return }
        let index = nav.displayedIndex
        guard index >= 0, index < slides.count else { return }
        let slide = slides[index]
        let generation = nav.generation
        relayoutTicket?.cancel()
        relayoutTicket = AtrilRepository.shared.renderPage(
            for: slide.readerAttachment,
            pageNumber: slide.pageNumber,
            fitSize: pager.bounds.size,
            scale: screenScale
        ) { [weak self] image in
            guard let self = self, let image = image,
                  self.nav.generation == generation, self.nav.displayedIndex == index else { return }
            self.pager.front.replaceImage(image)
        }
        schedulePrefetch()
    }

    /// Prefetches one page (in the direction of travel) only after the reader has been idle for a moment, so rapid
    /// taps never queue background renders.
    private func schedulePrefetch() {
        prefetchWork?.cancel()
        prefetchTicket?.cancel()
        prefetchTicket = nil
        let work = DispatchWorkItem { [weak self] in
            self?.startPrefetch()
        }
        prefetchWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    private func startPrefetch() {
        guard !nav.hasPendingTransition else { return }
        let index = nav.displayedIndex + lastDirection
        let fit = pager.bounds.size
        guard index >= 0, index < slides.count, fit.width > 100 else { return }
        let slide = slides[index]
        prefetchTicket = AtrilRepository.shared.renderPage(
            for: slide.readerAttachment,
            pageNumber: slide.pageNumber,
            fitSize: fit,
            scale: screenScale
        ) { _ in }
    }

    private static func placeholderImage() -> UIImage {
        let size = CGSize(width: 600, height: 780)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            UIColor(white: 0.06, alpha: 1).setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            let text = "No se pudo mostrar esta página" as NSString
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 26, weight: .medium),
                .foregroundColor: UIColor(white: 0.6, alpha: 1)
            ]
            let textSize = text.size(withAttributes: attrs)
            text.draw(at: CGPoint(x: (size.width - textSize.width) / 2, y: (size.height - textSize.height) / 2), withAttributes: attrs)
        }
    }

    private func updateSwipeAvailability() {
        let enabled = ReaderNavigationState.isSwipeEnabled(isLandscape: isLandscape, isZoomed: pager.front.isZoomed)
        swipeLeftRecognizer?.isEnabled = enabled
        swipeRightRecognizer?.isEnabled = enabled
    }

    private func syncUI() {
        let total = slides.count
        let multi = total > 1
        let badgeText = "\(currentIndex + 1) / \(total)"
        if pageBadgeLabel.text != "  \(badgeText)  " {
            pageBadgeLabel.text = "  \(badgeText)  "
            flashPageBadge()
        }
        if !multi { pageBadgeLabel.alpha = 0 }
        pageBadgeLabel.isHidden = !multi
        pageBadgeLabel.accessibilityLabel = "Página \(currentIndex + 1) de \(total)"

        let engine = MetronomeAudioEngine.shared
        let expanded = engine.isRunning || studyControlsExpanded
        collapsedGaugeButton.isHidden = expanded
        expandedPill.isHidden = !expanded
        dotsPill.isHidden = !expanded
        pillCloseBtn.isHidden = engine.isRunning

        pillBpmLabel.text = "\(engine.bpm)"
        let iconCfg = UIImage.SymbolConfiguration(pointSize: 12, weight: .bold)
        if engine.isRunning {
            pillPlayButton.backgroundColor = AtrilColors.red
            pillPlayButton.tintColor = .white
            pillPlayButton.setImage(UIImage(systemName: "pause.fill", withConfiguration: iconCfg), for: .normal)
        } else {
            pillPlayButton.backgroundColor = AtrilColors.gold
            pillPlayButton.tintColor = AtrilColors.bgPrimary
            pillPlayButton.setImage(UIImage(systemName: "play.fill", withConfiguration: iconCfg), for: .normal)
        }
        visualDots.update(accents: engine.accents, currentBeat: engine.currentBeat, isRunning: engine.isRunning)
    }

    // MARK: - Actions & Hardware Keyboard

    @objc private func handleCloseTap() {
        dismiss(animated: true)
    }

    @objc private func handleExpandStudyTap() {
        studyControlsExpanded = true
        MetronomeAudioEngine.shared.start()
        syncUI()
    }

    @objc private func handleCollapseStudyTap() {
        studyControlsExpanded = false
        syncUI()
    }

    @objc private func handleToggleClickTap() {
        MetronomeAudioEngine.shared.toggle()
    }

    @objc private func handleMinusTap() {
        MetronomeAudioEngine.shared.adjustBpm(-1)
    }

    @objc private func handlePlusTap() {
        MetronomeAudioEngine.shared.adjustBpm(1)
    }

    @objc private func goPrev() {
        navigate(by: -1)
    }

    @objc private func goNext() {
        navigate(by: 1)
    }

    /// Single entry point for every page turn (side taps, swipes, keyboard). Clamped to the first / last page.
    private func navigate(by delta: Int) {
        guard let generation = nav.request(delta: delta) else { return }
        lastDirection = delta > 0 ? 1 : -1
        prefetchWork?.cancel()
        prefetchTicket?.cancel()
        prefetchTicket = nil
        syncUI()

        // Back on the page that is already on screen: nothing to load, just drop the superseded load.
        if nav.targetIndex == nav.displayedIndex {
            loadTicket?.cancel()
            loadTicket = nil
            _ = nav.commit(generation: generation)
            pager.setLoading(false)
            schedulePrefetch()
            return
        }
        loadPage(index: nav.targetIndex, generation: generation, initial: false)
    }

    private func flashPageBadge() {
        badgeHideWork?.cancel()
        UIView.animate(withDuration: 0.15) { self.pageBadgeLabel.alpha = 1 }
        let work = DispatchWorkItem { [weak self] in
            UIView.animate(withDuration: 0.4) { self?.pageBadgeLabel.alpha = 0 }
        }
        badgeHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2, execute: work)
    }

    // MARK: - Side tap zones (invisible)

    private func setupNavigationGestures() {
        let single = UITapGestureRecognizer(target: self, action: #selector(handleSideTap(_:)))
        single.numberOfTapsRequired = 1
        single.numberOfTouchesRequired = 1
        single.cancelsTouchesInView = false
        single.delaysTouchesBegan = false
        single.delegate = self
        view.addGestureRecognizer(single)
        sideTapRecognizer = single

        let double = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        double.numberOfTapsRequired = 2
        double.numberOfTouchesRequired = 1
        double.cancelsTouchesInView = false
        double.delegate = self
        view.addGestureRecognizer(double)
        doubleTapRecognizer = double

        // Swipe navigation: real recognizers whose isEnabled follows orientation (portrait only) and zoom state.
        let left = UISwipeGestureRecognizer(target: self, action: #selector(handleSwipe(_:)))
        left.direction = .left
        left.numberOfTouchesRequired = 1
        left.cancelsTouchesInView = false
        left.delegate = self
        view.addGestureRecognizer(left)
        swipeLeftRecognizer = left

        let right = UISwipeGestureRecognizer(target: self, action: #selector(handleSwipe(_:)))
        right.direction = .right
        right.numberOfTouchesRequired = 1
        right.cancelsTouchesInView = false
        right.delegate = self
        view.addGestureRecognizer(right)
        swipeRightRecognizer = right

        updateSwipeAvailability()
    }

    @objc private func handleSwipe(_ gr: UISwipeGestureRecognizer) {
        guard gr.state == .ended,
              ReaderNavigationState.isSwipeEnabled(isLandscape: isLandscape, isZoomed: pager.front.isZoomed) else { return }
        // Swipe left = next page, swipe right = previous page.
        navigate(by: gr.direction == .left ? 1 : -1)
    }

    private func zone(for x: CGFloat) -> Int {
        let width = view.bounds.width
        guard width > 0 else { return 0 }
        let zoneWidth = min(width * sideZoneFraction, 260)
        if x < zoneWidth { return -1 }
        if x > width - zoneWidth { return 1 }
        return 0
    }

    private var isCurrentPageZoomed: Bool {
        return pager.front.isZoomed
    }

    @objc private func handleSideTap(_ gr: UITapGestureRecognizer) {
        guard gr.state == .ended, !isCurrentPageZoomed else { return }
        let direction = zone(for: gr.location(in: view).x)
        if direction != 0 { navigate(by: direction) }
    }

    @objc private func handleDoubleTap(_ gr: UITapGestureRecognizer) {
        guard gr.state == .ended else { return }
        pager.front.toggleZoom(atPointIn: view, point: gr.location(in: view))
    }

    // MARK: - UIGestureRecognizerDelegate

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        // Never steal touches from the floating controls.
        if let hit = touch.view {
            if hit is UIControl { return false }
            if hit.isDescendant(of: studyContainer) || hit.isDescendant(of: closeButton) { return false }
        }
        let direction = zone(for: touch.location(in: view).x)
        if gestureRecognizer === sideTapRecognizer {
            // Side taps only act on the lateral zones and only while the page is not magnified.
            return direction != 0 && !isCurrentPageZoomed
        }
        if gestureRecognizer === doubleTapRecognizer {
            // Double-tap zoom lives in the centre (no conflict with page turns) or anywhere to zoom back out.
            return direction == 0 || isCurrentPageZoomed
        }
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        return true
    }

    override var keyCommands: [UIKeyCommand]? {
        return [
            UIKeyCommand(input: UIKeyCommand.inputRightArrow, modifierFlags: [], action: #selector(goNext)),
            UIKeyCommand(input: UIKeyCommand.inputLeftArrow, modifierFlags: [], action: #selector(goPrev)),
            UIKeyCommand(input: " ", modifierFlags: [], action: #selector(goNext)),
            UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(handleCloseTap))
        ]
    }

    // MARK: - MetronomeObserver

    func metronomeDidUpdateState(_ engine: MetronomeAudioEngine) {
        syncUI()
    }

    func metronomeDidTickBeat(_ engine: MetronomeAudioEngine, beatIndex: Int, beatTick: Int) {
        visualDots.update(accents: engine.accents, currentBeat: beatIndex, isRunning: engine.isRunning)
    }
}

private extension ReaderSlide {
    /// Lightweight attachment descriptor used by the renderer (only id / kind matter for rendering).
    var readerAttachment: NoteAttachment {
        return NoteAttachment(
            id: attachmentId,
            fileName: fileName,
            kind: kind,
            mimeType: kind == .pdf ? "application/pdf" : "image/jpeg",
            size: 0,
            pageCount: totalAttachmentPages,
            createdAt: 0
        )
    }
}
