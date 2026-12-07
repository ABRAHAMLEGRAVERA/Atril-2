import UIKit

protocol SheetReorderDelegate: AnyObject {
    func sheetReorder(didDrop attachmentId: String, target: SheetDropTarget)
}

/// Long-press-and-drag reordering of images / PDFs inside the note canvas.
///
/// Design notes
/// - Fully custom (no UIDragInteraction), so it never collides with the editor's external drop interaction.
/// - The dragged card stays in place (dimmed) while a light snapshot follows the finger: no layout churn,
///   no re-render of PDF pages and no extra memory while dragging.
/// - A gold insertion line shows the exact drop slot: between blocks, or inside a text block at a paragraph boundary.
/// - A recognized long press cancels the card's tap, so dragging can never open the reader.
/// - The scroll view auto-scrolls near its edges while dragging.
final class SheetReorderController: NSObject, UIGestureRecognizerDelegate {
    weak var delegate: SheetReorderDelegate?

    private weak var scrollView: UIScrollView?
    private weak var container: UIView?
    private weak var blocksStack: UIStackView?
    private weak var overlayHost: UIView?

    private var blocks: [NoteBlock] = []
    private var recognizerAttachmentIds: [ObjectIdentifier: String] = [:]

    private let indicator = UIView()
    private var proxy: UIView?
    private var grabOffset: CGPoint = .zero
    private weak var draggedCard: UIView?
    private var draggedAttachmentId: String?
    private var currentTarget: SheetDropTarget?
    private weak var activeRecognizer: UILongPressGestureRecognizer?
    private var autoScrollLink: CADisplayLink?
    private var lastAutoScrollTimestamp: CFTimeInterval = 0
    private let feedback = UIImpactFeedbackGenerator(style: .medium)

    init(scrollView: UIScrollView, container: UIView, blocksStack: UIStackView, overlayHost: UIView) {
        self.scrollView = scrollView
        self.container = container
        self.blocksStack = blocksStack
        self.overlayHost = overlayHost
        super.init()

        indicator.backgroundColor = AtrilColors.gold
        indicator.layer.cornerRadius = 1.5
        indicator.isUserInteractionEnabled = false
        indicator.isHidden = true
        indicator.layer.zPosition = 100
        container.addSubview(indicator)
    }

    /// Call after every rebuild of the blocks stack (same order as the stack's arranged subviews).
    func update(blocks: [NoteBlock]) {
        self.blocks = blocks
        recognizerAttachmentIds.removeAll()
        if container?.subviews.contains(indicator) == false {
            container?.addSubview(indicator)
        }
    }

    func attach(to card: UIView, attachmentId: String) {
        let press = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        press.minimumPressDuration = 0.35
        press.allowableMovement = 14
        press.delegate = self
        card.addGestureRecognizer(press)
        recognizerAttachmentIds[ObjectIdentifier(press)] = attachmentId
    }

    // MARK: - UIGestureRecognizerDelegate

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        return !(touch.view is UIControl)
    }

    // MARK: - Gesture

    @objc private func handleLongPress(_ gr: UILongPressGestureRecognizer) {
        switch gr.state {
        case .began:
            beginDrag(gr)
        case .changed:
            guard draggedAttachmentId != nil else { return }
            updateDrag(gr)
        case .ended:
            finishDrag(commit: true)
        case .cancelled, .failed:
            finishDrag(commit: false)
        default:
            break
        }
    }

    private func beginDrag(_ gr: UILongPressGestureRecognizer) {
        guard draggedAttachmentId == nil,
              let card = gr.view,
              let attachmentId = recognizerAttachmentIds[ObjectIdentifier(gr)],
              let host = overlayHost,
              let scroll = scrollView else { return }

        host.endEditing(true)
        scroll.panGestureRecognizer.isEnabled = false
        scroll.panGestureRecognizer.isEnabled = true
        scroll.isScrollEnabled = false

        draggedCard = card
        draggedAttachmentId = attachmentId
        activeRecognizer = gr
        currentTarget = nil
        feedback.prepare()
        feedback.impactOccurred()

        let snapHeight = min(card.bounds.height, 300)
        let snapRect = CGRect(x: 0, y: 0, width: card.bounds.width, height: snapHeight)
        let snapshot = card.resizableSnapshotView(from: snapRect, afterScreenUpdates: false, withCapInsets: .zero)
            ?? UIView(frame: snapRect)
        let hostFrame = card.convert(snapRect, to: host)
        snapshot.frame = hostFrame
        snapshot.layer.cornerRadius = 12
        snapshot.clipsToBounds = true

        let wrapper = UIView(frame: hostFrame)
        wrapper.layer.shadowColor = UIColor.black.cgColor
        wrapper.layer.shadowOpacity = 0.4
        wrapper.layer.shadowRadius = 14
        wrapper.layer.shadowOffset = CGSize(width: 0, height: 8)
        wrapper.layer.shadowPath = UIBezierPath(roundedRect: wrapper.bounds, cornerRadius: 12).cgPath
        snapshot.frame = wrapper.bounds
        wrapper.addSubview(snapshot)
        wrapper.alpha = 0.0
        host.addSubview(wrapper)
        proxy = wrapper

        let touch = gr.location(in: host)
        grabOffset = CGPoint(x: touch.x - wrapper.center.x, y: touch.y - wrapper.center.y)

        UIView.animate(withDuration: 0.18, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
            wrapper.alpha = 0.94
            wrapper.transform = CGAffineTransform(scaleX: 1.03, y: 1.03)
            card.alpha = 0.28
        }

        startAutoScroll()
        updateDrag(gr)
    }

    private func updateDrag(_ gr: UILongPressGestureRecognizer) {
        guard let host = overlayHost, let wrapper = proxy else { return }
        let touch = gr.location(in: host)
        wrapper.center = CGPoint(x: touch.x - grabOffset.x, y: touch.y - grabOffset.y)
        refreshTarget()
    }

    private func refreshTarget() {
        guard let gr = activeRecognizer, let container = container, let movingId = draggedAttachmentId else { return }
        let point = gr.location(in: container)
        if let resolved = resolveTarget(at: point, movingAttachmentId: movingId) {
            currentTarget = resolved.target
            showIndicator(atY: resolved.indicatorY)
        } else {
            currentTarget = nil
            hideIndicator()
        }
    }

    private func finishDrag(commit: Bool) {
        let attachmentId = draggedAttachmentId
        let target = currentTarget
        let card = draggedCard
        let wrapper = proxy

        stopAutoScroll()
        scrollView?.isScrollEnabled = true
        hideIndicator()
        draggedAttachmentId = nil
        draggedCard = nil
        proxy = nil
        activeRecognizer = nil
        currentTarget = nil

        UIView.animate(withDuration: 0.16, delay: 0, options: [.curveEaseIn], animations: {
            wrapper?.alpha = 0
            wrapper?.transform = .identity
            card?.alpha = 1
        }, completion: { _ in
            wrapper?.removeFromSuperview()
        })

        if commit, let attachmentId = attachmentId, let target = target {
            delegate?.sheetReorder(didDrop: attachmentId, target: target)
        }
    }

    // MARK: - Drop target resolution

    private func resolveTarget(at point: CGPoint, movingAttachmentId: String) -> (target: SheetDropTarget, indicatorY: CGFloat)? {
        guard let stack = blocksStack, let container = container else { return nil }
        let views = stack.arrangedSubviews
        guard views.count == blocks.count, !views.isEmpty else { return nil }

        let frames = views.map { stack.convert($0.frame, to: container) }
        let gap: CGFloat = 7

        var hit: Int?
        for (idx, frame) in frames.enumerated() where point.y >= frame.minY - gap && point.y <= frame.maxY + gap {
            hit = idx
            break
        }
        if hit == nil {
            hit = point.y < frames[0].minY ? 0 : views.count - 1
        }
        guard let idx = hit else { return nil }
        let block = blocks[idx]
        let frame = frames[idx]

        if block.type == .sheet {
            if block.attachmentId == movingAttachmentId { return nil }
            if point.y < frame.midY {
                return (target: .before(blockId: block.id), indicatorY: frame.minY - gap)
            }
            return (target: .after(blockId: block.id), indicatorY: frame.maxY + gap)
        }

        // Text block.
        let edge = min(16, frame.height / 2)
        if point.y <= frame.minY + edge {
            return (target: .before(blockId: block.id), indicatorY: frame.minY - gap)
        }
        if point.y >= frame.maxY - edge {
            return (target: .after(blockId: block.id), indicatorY: frame.maxY + gap)
        }
        guard let textView = views[idx] as? InlineTextBlockView else { return nil }
        let local = container.convert(point, to: textView)
        guard let drop = textView.dropPosition(atPointInSelf: local) else { return nil }
        let length = (textView.currentText as NSString).length
        if drop.offset <= 0 {
            return (target: .before(blockId: block.id), indicatorY: frame.minY - gap)
        }
        if drop.offset >= length {
            return (target: .after(blockId: block.id), indicatorY: frame.maxY + gap)
        }
        let lineY = textView.convert(CGPoint(x: 0, y: drop.lineY), to: container).y
        return (target: .inText(blockId: block.id, utf16Offset: drop.offset), indicatorY: lineY - 2)
    }

    // MARK: - Indicator

    private func showIndicator(atY y: CGFloat) {
        guard let stack = blocksStack, let container = container else { return }
        let stackFrame = stack.convert(stack.bounds, to: container)
        let frame = CGRect(x: stackFrame.minX, y: y - 1.5, width: stackFrame.width, height: 3)
        if indicator.isHidden {
            indicator.frame = frame
            indicator.alpha = 0
            indicator.isHidden = false
            container.bringSubviewToFront(indicator)
            UIView.animate(withDuration: 0.12) { self.indicator.alpha = 1 }
        } else {
            UIView.animate(withDuration: 0.1, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                self.indicator.frame = frame
            }
        }
    }

    private func hideIndicator() {
        indicator.isHidden = true
    }

    // MARK: - Auto scroll

    private func startAutoScroll() {
        guard autoScrollLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(stepAutoScroll(_:)))
        link.preferredFramesPerSecond = 60
        lastAutoScrollTimestamp = 0
        link.add(to: .main, forMode: .common)
        autoScrollLink = link
    }

    private func stopAutoScroll() {
        autoScrollLink?.invalidate()
        autoScrollLink = nil
    }

    @objc private func stepAutoScroll(_ link: CADisplayLink) {
        let dt = lastAutoScrollTimestamp > 0 ? min(0.05, link.timestamp - lastAutoScrollTimestamp) : 1.0 / 60.0
        lastAutoScrollTimestamp = link.timestamp
        guard let gr = activeRecognizer, let scroll = scrollView, let host = overlayHost else { return }

        let visibleY = gr.location(in: host).y - scroll.frame.minY
        let zone: CGFloat = 90
        var speed: CGFloat = 0
        if visibleY < zone {
            speed = -(zone - max(0, visibleY)) / zone
        } else if visibleY > scroll.bounds.height - zone {
            speed = (visibleY - (scroll.bounds.height - zone)) / zone
        }
        guard speed != 0 else { return }

        let maxOffset = max(-scroll.contentInset.top, scroll.contentSize.height - scroll.bounds.height + scroll.contentInset.bottom)
        let minOffset = -scroll.contentInset.top
        let next = max(minOffset, min(maxOffset, scroll.contentOffset.y + speed * 700 * CGFloat(dt)))
        if next != scroll.contentOffset.y {
            scroll.contentOffset = CGPoint(x: scroll.contentOffset.x, y: next)
            refreshTarget()
        }
    }
}
