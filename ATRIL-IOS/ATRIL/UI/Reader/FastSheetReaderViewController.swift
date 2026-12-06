import PDFKit
import UIKit

/// Zero-lag borderless fullscreen sheet reader powered natively by PDFKit + UIPageViewController
/// with pinch-to-zoom, 4-slide memory-bounded cache for iPad Air 2, and discreet Study Click capsule.
final class FastSheetReaderViewController: UIViewController,
    UIPageViewControllerDataSource,
    UIPageViewControllerDelegate,
    UIGestureRecognizerDelegate,
    MetronomeObserver {

    private let slides: [ReaderSlide]
    private var currentIndex: Int
    private let liveMode: Bool
    private var studyControlsExpanded = false

    private var pageViewController: UIPageViewController!
    private let closeButton = AtrilButton(type: .system)
    private let pageBadgeLabel = UILabel()
    private var badgeHideWork: DispatchWorkItem?
    private var isTransitioning = false
    private var pagingScrollView: UIScrollView?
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
        self.slides = NoteLogic.buildNoteSlides(note)
        self.currentIndex = NoteLogic.resolveReaderSlideIndex(
            slides: self.slides,
            attachmentId: initialAttachmentId,
            pageNumber: initialPageNumber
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

        setupPageViewController()
        setupOverlayControls()
        setupNavigationGestures()
        MetronomeAudioEngine.shared.addObserver(self)
        syncUI()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        prefetchNeighbours()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let narrow = view.bounds.width < 430
        let desiredAxis: NSLayoutConstraint.Axis = narrow ? .vertical : .horizontal
        if studyContainer.axis != desiredAxis {
            studyContainer.axis = desiredAxis
            studyContainer.alignment = narrow ? .leading : .center
        }
    }

    deinit {
        MetronomeAudioEngine.shared.removeObserver(self)
    }

    private func setupPageViewController() {
        pageViewController = UIPageViewController(transitionStyle: .scroll, navigationOrientation: .horizontal)
        pageViewController.dataSource = self
        pageViewController.delegate = self

        addChild(pageViewController)
        pageViewController.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(pageViewController.view)
        pageViewController.didMove(toParent: self)

        let guide = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            pageViewController.view.topAnchor.constraint(equalTo: guide.topAnchor),
            pageViewController.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            pageViewController.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            pageViewController.view.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])

        if !slides.isEmpty {
            let initialVC = makeSlideVC(at: currentIndex)
            pageViewController.setViewControllers([initialVC], direction: .forward, animated: false)
        }
    }

    private func setupOverlayControls() {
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

    private func makeSlideVC(at index: Int) -> ReaderSlidePageViewController {
        let vc = ReaderSlidePageViewController(slide: slides[index], index: index)
        vc.onZoomStateChanged = { [weak self] zoomed in
            self?.setPagingEnabled(!zoomed)
        }
        return vc
    }

    private var currentSlideVC: ReaderSlidePageViewController? {
        return pageViewController.viewControllers?.first as? ReaderSlidePageViewController
    }

    private func setPagingEnabled(_ enabled: Bool) {
        if pagingScrollView == nil {
            pagingScrollView = pageViewController.view.subviews.compactMap { $0 as? UIScrollView }.first
        }
        pagingScrollView?.isScrollEnabled = enabled
    }

    /// Renders the neighbouring pages in the background so a page turn is instant.
    private func prefetchNeighbours() {
        let scale = min(UIScreen.main.scale, 2.0)
        let size = view.bounds.size
        guard size.width > 100 else { return }
        for idx in [currentIndex + 1, currentIndex - 1] where idx >= 0 && idx < slides.count {
            let slide = slides[idx]
            let att = ReaderSlidePageViewController.attachment(for: slide)
            AtrilRepository.shared.renderPage(for: att, pageNumber: slide.pageNumber, fitSize: size, scale: scale) { _ in }
        }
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

    /// Single entry point for every page turn (side taps, keyboard). Clamped to the first / last page.
    private func navigate(by delta: Int) {
        let target = currentIndex + delta
        guard target >= 0, target < slides.count else { return }
        // A turn requested while the previous animation is running jumps without animation so taps are never lost.
        let animated = !isTransitioning
        isTransitioning = animated
        currentIndex = target
        setPagingEnabled(true)
        pageViewController.setViewControllers(
            [makeSlideVC(at: target)],
            direction: delta > 0 ? .forward : .reverse,
            animated: animated
        ) { [weak self] _ in
            self?.isTransitioning = false
        }
        syncUI()
        prefetchNeighbours()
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
    }

    private func zone(for x: CGFloat) -> Int {
        let width = view.bounds.width
        guard width > 0 else { return 0 }
        if x < width * sideZoneFraction { return -1 }
        if x > width * (1 - sideZoneFraction) { return 1 }
        return 0
    }

    private var isCurrentPageZoomed: Bool {
        return currentSlideVC?.isZoomed ?? false
    }

    @objc private func handleSideTap(_ gr: UITapGestureRecognizer) {
        guard gr.state == .ended, !isCurrentPageZoomed else { return }
        let direction = zone(for: gr.location(in: view).x)
        if direction != 0 { navigate(by: direction) }
    }

    @objc private func handleDoubleTap(_ gr: UITapGestureRecognizer) {
        guard gr.state == .ended else { return }
        currentSlideVC?.toggleZoom(atPointIn: view, point: gr.location(in: view))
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

    // MARK: - UIPageViewControllerDataSource / Delegate

    func pageViewController(_ pageViewController: UIPageViewController, viewControllerBefore viewController: UIViewController) -> UIViewController? {
        guard let vc = viewController as? ReaderSlidePageViewController, vc.index > 0 else { return nil }
        return makeSlideVC(at: vc.index - 1)
    }

    func pageViewController(_ pageViewController: UIPageViewController, viewControllerAfter viewController: UIViewController) -> UIViewController? {
        guard let vc = viewController as? ReaderSlidePageViewController, vc.index < slides.count - 1 else { return nil }
        return makeSlideVC(at: vc.index + 1)
    }

    func pageViewController(_ pageViewController: UIPageViewController, didFinishAnimating finished: Bool, previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
        guard completed, let currentVC = pageViewController.viewControllers?.first as? ReaderSlidePageViewController else {
            return
        }
        currentIndex = currentVC.index
        syncUI()
        prefetchNeighbours()
    }

    // MARK: - MetronomeObserver

    func metronomeDidUpdateState(_ engine: MetronomeAudioEngine) {
        syncUI()
    }

    func metronomeDidTickBeat(_ engine: MetronomeAudioEngine, beatIndex: Int, beatTick: Int) {
        visualDots.update(accents: engine.accents, currentBeat: beatIndex, isRunning: engine.isRunning)
    }
}

/// Individual zoomable page inside UIPageViewController (pinch zoom 1x..5x).
/// - The base bitmap matches the screen (fit size × scale): small, fast to produce, cheap to keep in memory.
/// - While zoomed, a sharp detail tile of the visible region is rendered straight from the PDF vectors
///   and laid over the base image, so notation stays crisp at any magnification without huge bitmaps.
/// - Zoom keeps the page centred (no jump when zooming out), and re-fits on rotation.
private final class ReaderSlidePageViewController: UIViewController, UIScrollViewDelegate {
    let slide: ReaderSlide
    let index: Int
    var onZoomStateChanged: ((Bool) -> Void)?

    private let scrollView = UIScrollView()
    private let imageView = UIImageView()
    private let detailView = UIImageView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let errorLabel = UILabel()
    private var loadedKey: String = ""
    private var baseImageSize: CGSize = .zero
    private var detailToken = 0
    private var detailWork: DispatchWorkItem?
    private var lastReportedZoomed = false
    private let attachment: NoteAttachment

    var isZoomed: Bool { return scrollView.zoomScale > 1.02 }

    static func attachment(for slide: ReaderSlide) -> NoteAttachment {
        return NoteAttachment(
            id: slide.attachmentId,
            fileName: slide.fileName,
            kind: slide.kind,
            mimeType: slide.kind == .pdf ? "application/pdf" : "image/jpeg",
            size: 0,
            pageCount: slide.totalAttachmentPages,
            createdAt: 0
        )
    }

    init(slide: ReaderSlide, index: Int) {
        self.slide = slide
        self.index = index
        self.attachment = ReaderSlidePageViewController.attachment(for: slide)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        scrollView.delegate = self
        scrollView.minimumZoomScale = 1.0
        scrollView.maximumZoomScale = 5.0
        scrollView.bouncesZoom = true
        scrollView.showsVerticalScrollIndicator = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.decelerationRate = .fast
        scrollView.frame = view.bounds
        scrollView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(scrollView)

        imageView.contentMode = .scaleToFill
        imageView.backgroundColor = .black
        scrollView.addSubview(imageView)

        detailView.contentMode = .scaleToFill
        detailView.isUserInteractionEnabled = false
        detailView.isHidden = true
        imageView.addSubview(detailView)

        spinner.color = AtrilColors.gold
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.startAnimating()
        view.addSubview(spinner)

        errorLabel.text = "No se pudo mostrar esta página."
        errorLabel.font = .systemFont(ofSize: 14, weight: .medium)
        errorLabel.textColor = AtrilColors.textSecondary
        errorLabel.textAlignment = .center
        errorLabel.isHidden = true
        errorLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(errorLabel)

        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            errorLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            errorLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ])
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let size = view.bounds.size
        guard size.width > 100, size.height > 100 else { return }
        let key = "\(Int(size.width))x\(Int(size.height))"
        if key != loadedKey {
            loadedKey = key
            loadBaseImage(fitSize: size)
        }
        layoutImage()
    }

    private func loadBaseImage(fitSize: CGSize) {
        let scale = min(UIScreen.main.scale, 2.0)
        AtrilRepository.shared.renderPage(for: attachment, pageNumber: slide.pageNumber, fitSize: fitSize, scale: scale) { [weak self] img in
            guard let self = self else { return }
            self.spinner.stopAnimating()
            if let img = img, img.size.width > 0 {
                self.errorLabel.isHidden = true
                self.imageView.image = img
                self.baseImageSize = img.size
                self.scrollView.setZoomScale(1.0, animated: false)
                self.detailView.isHidden = true
                self.layoutImage()
            } else if self.imageView.image == nil {
                self.errorLabel.isHidden = false
            }
        }
    }

    /// Sizes the image view to the page fitted inside the viewport and centres it.
    private func layoutImage() {
        guard baseImageSize.width > 0, scrollView.zoomScale <= 1.0001 else {
            centerContent()
            return
        }
        let bounds = view.bounds.size
        let ratio = min(bounds.width / baseImageSize.width, bounds.height / baseImageSize.height)
        let fitted = CGSize(width: (baseImageSize.width * ratio).rounded(), height: (baseImageSize.height * ratio).rounded())
        imageView.frame = CGRect(origin: .zero, size: fitted)
        scrollView.contentSize = fitted
        centerContent()
    }

    private func centerContent() {
        let bounds = scrollView.bounds.size
        var frame = imageView.frame
        frame.origin.x = frame.width < bounds.width ? (bounds.width - frame.width) / 2 : 0
        frame.origin.y = frame.height < bounds.height ? (bounds.height - frame.height) / 2 : 0
        imageView.frame = frame
    }

    // MARK: - UIScrollViewDelegate

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        return imageView
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerContent()
        reportZoomState()
    }

    func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) {
        // Pinching must never flip the page.
        onZoomStateChanged?(true)
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        reportZoomState()
        scheduleDetailRender()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { scheduleDetailRender() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        scheduleDetailRender()
    }

    private func reportZoomState() {
        let zoomed = isZoomed
        if zoomed != lastReportedZoomed {
            lastReportedZoomed = zoomed
            onZoomStateChanged?(zoomed)
        }
        if !zoomed {
            detailToken += 1
            detailView.isHidden = true
            detailView.image = nil
        }
    }

    // MARK: - Zoom control

    func toggleZoom(atPointIn host: UIView, point: CGPoint) {
        if isZoomed {
            scrollView.setZoomScale(1.0, animated: true)
            return
        }
        let target: CGFloat = 2.5
        let local = host.convert(point, to: imageView)
        let w = scrollView.bounds.width / target
        let h = scrollView.bounds.height / target
        scrollView.zoom(to: CGRect(x: local.x - w / 2, y: local.y - h / 2, width: w, height: h), animated: true)
    }

    // MARK: - Sharp detail tile while zoomed

    private func scheduleDetailRender() {
        detailWork?.cancel()
        guard slide.kind == .pdf, isZoomed else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.renderDetailTile()
        }
        detailWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: work)
    }

    private func renderDetailTile() {
        guard isZoomed, imageView.bounds.width > 0 else { return }
        let zoom = scrollView.zoomScale
        let screenScale = min(UIScreen.main.scale, 2.0)

        // Visible region in the image view's own (unzoomed) coordinates, with a margin for smooth panning.
        let visible = scrollView.convert(scrollView.bounds, to: imageView)
        let margin = CGSize(width: visible.width * 0.1, height: visible.height * 0.1)
        let region = visible.insetBy(dx: -margin.width, dy: -margin.height).intersection(imageView.bounds)
        guard region.width > 4, region.height > 4 else { return }

        let pixelsPerPoint = zoom * screenScale
        let fullSize = CGSize(width: imageView.bounds.width * pixelsPerPoint, height: imageView.bounds.height * pixelsPerPoint)
        let pixelRegion = CGRect(
            x: (region.minX * pixelsPerPoint).rounded(.down),
            y: (region.minY * pixelsPerPoint).rounded(.down),
            width: (region.width * pixelsPerPoint).rounded(.up),
            height: (region.height * pixelsPerPoint).rounded(.up)
        )

        detailToken += 1
        let token = detailToken
        AtrilRepository.shared.renderPdfRegion(
            for: attachment,
            pageNumber: slide.pageNumber,
            fullSize: fullSize,
            region: pixelRegion
        ) { [weak self] image in
            guard let self = self, token == self.detailToken, self.isZoomed, let image = image else { return }
            self.detailView.image = image
            self.detailView.frame = CGRect(
                x: pixelRegion.minX / pixelsPerPoint,
                y: pixelRegion.minY / pixelsPerPoint,
                width: pixelRegion.width / pixelsPerPoint,
                height: pixelRegion.height / pixelsPerPoint
            )
            self.detailView.isHidden = false
        }
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        detailToken += 1
        detailView.image = nil
        detailView.isHidden = true
    }
}
