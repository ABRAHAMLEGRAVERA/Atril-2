import UIKit

/// One zoomable sheet page (pinch 1x...5x). The view is reused for every page of the reader: it never
/// owns a view controller, so rapid navigation creates no controllers and no retain cycles.
///
/// - The base bitmap matches the screen (fit size × scale): small and cheap to keep.
/// - While zoomed, a sharp detail tile of the visible region is rendered from the PDF vectors and laid over the base.
/// - Pending tile renders are cancelled as soon as they are superseded.
final class ReaderPageView: UIView, UIScrollViewDelegate {
    var onZoomChanged: ((Bool) -> Void)?

    private let scrollView = UIScrollView()
    private let imageView = UIImageView()
    private let detailView = UIImageView()
    private var slide: ReaderSlide?
    private var attachment: NoteAttachment?
    private var baseImageSize: CGSize = .zero
    private var detailTicket: RenderTicket?
    private var detailWork: DispatchWorkItem?
    private var detailToken = 0
    private var lastReportedZoomed = false

    var isZoomed: Bool { return scrollView.zoomScale > 1.02 }
    var hasImage: Bool { return imageView.image != nil }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true

        scrollView.delegate = self
        scrollView.minimumZoomScale = 1.0
        scrollView.maximumZoomScale = 5.0
        scrollView.bouncesZoom = true
        scrollView.showsVerticalScrollIndicator = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.decelerationRate = .fast
        addSubview(scrollView)

        imageView.contentMode = .scaleToFill
        imageView.backgroundColor = .black
        scrollView.addSubview(imageView)

        detailView.contentMode = .scaleToFill
        detailView.isUserInteractionEnabled = false
        detailView.isHidden = true
        imageView.addSubview(detailView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if scrollView.frame != bounds {
            scrollView.frame = bounds
        }
        layoutImage()
    }

    // MARK: - Content

    /// Shows a freshly rendered page: zoom is reset to fit.
    func display(image: UIImage, slide: ReaderSlide, attachment: NoteAttachment) {
        cancelDetail()
        self.slide = slide
        self.attachment = attachment
        scrollView.setZoomScale(1.0, animated: false)
        applyImage(image)
        reportZoomState(forceReset: true)
    }

    /// Swaps in a re-rendered bitmap of the same page (e.g. after rotation) without any visual jump.
    func replaceImage(_ image: UIImage) {
        cancelDetail()
        scrollView.setZoomScale(1.0, animated: false)
        applyImage(image)
        reportZoomState(forceReset: true)
    }

    /// Releases the bitmap(s) so an off-screen page costs no memory.
    func clear() {
        cancelDetail()
        scrollView.setZoomScale(1.0, animated: false)
        imageView.image = nil
        detailView.image = nil
        detailView.isHidden = true
        baseImageSize = .zero
        slide = nil
        attachment = nil
        lastReportedZoomed = false
    }

    private func applyImage(_ image: UIImage) {
        imageView.image = image
        baseImageSize = image.size
        detailView.image = nil
        detailView.isHidden = true
        layoutImage()
    }

    /// Fits the page inside the viewport and centres it (only while not magnified).
    private func layoutImage() {
        guard baseImageSize.width > 0, bounds.width > 0, bounds.height > 0 else { return }
        guard scrollView.zoomScale <= 1.0001 else {
            centerContent()
            return
        }
        let ratio = min(bounds.width / baseImageSize.width, bounds.height / baseImageSize.height)
        let fitted = CGSize(width: (baseImageSize.width * ratio).rounded(), height: (baseImageSize.height * ratio).rounded())
        imageView.frame = CGRect(origin: .zero, size: fitted)
        scrollView.contentSize = fitted
        centerContent()
    }

    private func centerContent() {
        let size = scrollView.bounds.size
        var frame = imageView.frame
        frame.origin.x = frame.width < size.width ? (size.width - frame.width) / 2 : 0
        frame.origin.y = frame.height < size.height ? (size.height - frame.height) / 2 : 0
        imageView.frame = frame
    }

    // MARK: - UIScrollViewDelegate

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        return imageView
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerContent()
        reportZoomState(forceReset: false)
    }

    func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) {
        // A pinch must never be read as a page-turn swipe.
        if !lastReportedZoomed {
            lastReportedZoomed = true
            onZoomChanged?(true)
        }
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        reportZoomState(forceReset: false)
        scheduleDetailRender()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { scheduleDetailRender() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        scheduleDetailRender()
    }

    private func reportZoomState(forceReset: Bool) {
        let zoomed = isZoomed
        if forceReset || zoomed != lastReportedZoomed {
            let changed = zoomed != lastReportedZoomed
            lastReportedZoomed = zoomed
            if changed || forceReset { onZoomChanged?(zoomed) }
        }
        if !zoomed {
            cancelDetail()
            detailView.isHidden = true
            detailView.image = nil
        }
    }

    // MARK: - Zoom control

    func toggleZoom(atPointIn host: UIView, point: CGPoint) {
        guard hasImage else { return }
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

    private func cancelDetail() {
        detailWork?.cancel()
        detailWork = nil
        detailTicket?.cancel()
        detailTicket = nil
        detailToken += 1
    }

    private func scheduleDetailRender() {
        detailWork?.cancel()
        guard let slide = slide, slide.kind == .pdf, isZoomed else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.renderDetailTile()
        }
        detailWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: work)
    }

    private func renderDetailTile() {
        guard isZoomed, imageView.bounds.width > 0, let slide = slide, let attachment = attachment else { return }
        let zoom = scrollView.zoomScale
        let screenScale = min(UIScreen.main.scale, 2.0)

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

        detailTicket?.cancel()
        detailToken += 1
        let token = detailToken
        detailTicket = AtrilRepository.shared.renderPdfRegion(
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

    func dropDetail() {
        cancelDetail()
        detailView.image = nil
        detailView.isHidden = true
    }
}

/// Holds exactly two reusable page views and crossfades between them.
///
/// The outgoing page stays on screen, untouched, until the incoming page already holds its decoded bitmap, so
/// there is never a black frame, a half-loaded image or a flash. A new request that arrives mid-fade first
/// completes the running fade instantly (idempotently), so two transitions can never overlap.
final class ReaderPagerView: UIView {
    /// Called when the zoom state of the *current* page changes.
    var onZoomChanged: ((Bool) -> Void)?

    private(set) var front = ReaderPageView()
    private var back = ReaderPageView()
    private let spinner = UIActivityIndicatorView(style: .medium)

    private var fadePending = false
    private var fadeToken = 0
    private var fadingOut: ReaderPageView?

    private static let fadeDuration: TimeInterval = 0.16

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        for page in [front, back] {
            page.frame = bounds
            page.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            addSubview(page)
            page.onZoomChanged = { [weak self, weak page] zoomed in
                guard let self = self, let page = page, page === self.front else { return }
                self.onZoomChanged?(zoomed)
            }
        }
        back.isHidden = true
        back.isUserInteractionEnabled = false

        spinner.color = AtrilColors.gold
        spinner.hidesWhenStopped = true
        spinner.translatesAutoresizingMaskIntoConstraints = false
        addSubview(spinner)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setLoading(_ loading: Bool) {
        if loading && !front.hasImage {
            spinner.startAnimating()
        } else {
            spinner.stopAnimating()
        }
    }

    /// First page (or a failed/empty state): no animation.
    func showImmediately(image: UIImage, slide: ReaderSlide, attachment: NoteAttachment) {
        completeFadeNow()
        spinner.stopAnimating()
        front.display(image: image, slide: slide, attachment: attachment)
    }

    func crossfade(to image: UIImage, slide: ReaderSlide, attachment: NoteAttachment) {
        guard front.hasImage else {
            showImmediately(image: image, slide: slide, attachment: attachment)
            return
        }
        completeFadeNow()
        spinner.stopAnimating()

        let incoming = back
        let outgoing = front
        incoming.display(image: image, slide: slide, attachment: attachment)
        incoming.layer.removeAllAnimations()
        incoming.alpha = 0
        incoming.isHidden = false
        incoming.isUserInteractionEnabled = true
        outgoing.isUserInteractionEnabled = false
        insertSubview(incoming, aboveSubview: outgoing)
        bringSubviewToFront(spinner)

        front = incoming
        back = outgoing
        fadingOut = outgoing
        fadePending = true
        fadeToken += 1
        let token = fadeToken
        onZoomChanged?(false)

        UIView.animate(
            withDuration: ReaderPagerView.fadeDuration,
            delay: 0,
            options: [.curveEaseInOut, .allowUserInteraction],
            animations: { incoming.alpha = 1 },
            completion: { [weak self] _ in self?.finishFade(token: token) }
        )
    }

    /// Instantly completes a running fade (safe to call at any time, even when nothing is fading).
    func completeFadeNow() {
        guard fadePending else { return }
        front.layer.removeAllAnimations()
        finishFade(token: fadeToken)
    }

    private func finishFade(token: Int) {
        guard fadePending, token == fadeToken else { return }
        fadePending = false
        front.alpha = 1
        if let outgoing = fadingOut {
            outgoing.isHidden = true
            outgoing.clear()
        }
        fadingOut = nil
    }

    func releaseMemory() {
        completeFadeNow()
        front.dropDetail()
        back.clear()
    }
}
