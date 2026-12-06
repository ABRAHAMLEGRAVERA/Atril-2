import UIKit

final class NoteRowCell: UITableViewCell {
    static let reuseId = "NoteRowCell"

    private static let openOffset: CGFloat = -156

    private(set) var noteId: String = ""
    var isSwipeOpen: Bool { currentOffset <= -80 }

    var onPinAction: (() -> Void)?
    var onDeleteAction: (() -> Void)?
    var onWillOpenSwipe: ((String) -> Void)?
    var onDidCloseSwipe: ((String) -> Void)?

    private let actionsStack = UIStackView()
    private let pinButton = AtrilButton(type: .system)
    private let pinIconView = UIImageView()
    private let pinTitleLabel = UILabel()
    private let deleteButton = AtrilButton(type: .system)

    private let cardView = UIView()
    private let titleLabel = UILabel()
    private let pinImageView = UIImageView()
    private let subtitleLabel = UILabel()

    private lazy var panGesture = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
    private var panStartOffset: CGFloat = 0
    private var currentOffset: CGFloat = 0

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        contentView.backgroundColor = .clear
        selectionStyle = .none

        setupActions()
        setupCard()
        setupGesture()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        noteId = ""
        onPinAction = nil
        onDeleteAction = nil
        onWillOpenSwipe = nil
        onDidCloseSwipe = nil
        applyOffset(0, animated: false)
    }

    private func setupActions() {
        actionsStack.axis = .horizontal
        actionsStack.alignment = .fill
        actionsStack.distribution = .fillEqually
        actionsStack.spacing = 6
        actionsStack.alpha = 0
        actionsStack.isUserInteractionEnabled = false
        actionsStack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(actionsStack)

        // Pin / Unpin rounded button
        pinButton.backgroundColor = AtrilColors.gold
        pinButton.layer.cornerRadius = 12
        pinButton.clipsToBounds = true
        pinButton.addTarget(self, action: #selector(handlePinTap), for: .touchUpInside)

        pinIconView.contentMode = .scaleAspectFit
        pinIconView.tintColor = AtrilColors.bgPrimary
        pinIconView.isUserInteractionEnabled = false
        pinIconView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            pinIconView.widthAnchor.constraint(equalToConstant: 16),
            pinIconView.heightAnchor.constraint(equalToConstant: 16)
        ])

        pinTitleLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        pinTitleLabel.textColor = AtrilColors.bgPrimary
        pinTitleLabel.textAlignment = .center
        pinTitleLabel.isUserInteractionEnabled = false

        let pinInner = UIStackView(arrangedSubviews: [pinIconView, pinTitleLabel])
        pinInner.axis = .vertical
        pinInner.alignment = .center
        pinInner.spacing = 4
        pinInner.isUserInteractionEnabled = false
        pinInner.translatesAutoresizingMaskIntoConstraints = false
        pinButton.addSubview(pinInner)
        NSLayoutConstraint.activate([
            pinInner.centerXAnchor.constraint(equalTo: pinButton.centerXAnchor),
            pinInner.centerYAnchor.constraint(equalTo: pinButton.centerYAnchor)
        ])

        // Delete rounded button
        deleteButton.backgroundColor = AtrilColors.red
        deleteButton.layer.cornerRadius = 12
        deleteButton.clipsToBounds = true
        deleteButton.addTarget(self, action: #selector(handleDeleteTap), for: .touchUpInside)

        let delCfg = UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        let delIcon = UIImageView(image: UIImage(systemName: "trash.fill", withConfiguration: delCfg))
        delIcon.contentMode = .scaleAspectFit
        delIcon.tintColor = .white
        delIcon.isUserInteractionEnabled = false
        delIcon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            delIcon.widthAnchor.constraint(equalToConstant: 16),
            delIcon.heightAnchor.constraint(equalToConstant: 16)
        ])

        let delTitle = UILabel()
        delTitle.text = "Eliminar"
        delTitle.font = .systemFont(ofSize: 11, weight: .semibold)
        delTitle.textColor = .white
        delTitle.textAlignment = .center
        delTitle.isUserInteractionEnabled = false

        let delInner = UIStackView(arrangedSubviews: [delIcon, delTitle])
        delInner.axis = .vertical
        delInner.alignment = .center
        delInner.spacing = 4
        delInner.isUserInteractionEnabled = false
        delInner.translatesAutoresizingMaskIntoConstraints = false
        deleteButton.addSubview(delInner)
        NSLayoutConstraint.activate([
            delInner.centerXAnchor.constraint(equalTo: deleteButton.centerXAnchor),
            delInner.centerYAnchor.constraint(equalTo: deleteButton.centerYAnchor)
        ])

        actionsStack.addArrangedSubview(pinButton)
        actionsStack.addArrangedSubview(deleteButton)

        NSLayoutConstraint.activate([
            actionsStack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 2),
            actionsStack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -2),
            actionsStack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -8),
            actionsStack.widthAnchor.constraint(equalToConstant: 150)
        ])
    }

    private func setupCard() {
        cardView.layer.cornerRadius = 12
        cardView.clipsToBounds = true
        cardView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(cardView)

        titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        pinImageView.image = UIImage(systemName: "pin.fill")
        pinImageView.tintColor = AtrilColors.gold
        pinImageView.contentMode = .scaleAspectFit
        pinImageView.translatesAutoresizingMaskIntoConstraints = false
        pinImageView.setContentCompressionResistancePriority(.required, for: .horizontal)

        let topRow = UIStackView(arrangedSubviews: [titleLabel, pinImageView])
        topRow.axis = .horizontal
        topRow.alignment = .center
        topRow.spacing = 6
        topRow.translatesAutoresizingMaskIntoConstraints = false

        subtitleLabel.font = .systemFont(ofSize: 12.5, weight: .regular)
        subtitleLabel.textColor = AtrilColors.textSecondary
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false

        let vStack = UIStackView(arrangedSubviews: [topRow, subtitleLabel])
        vStack.axis = .vertical
        vStack.spacing = 4
        vStack.translatesAutoresizingMaskIntoConstraints = false

        cardView.addSubview(vStack)

        NSLayoutConstraint.activate([
            cardView.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 2),
            cardView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -2),
            cardView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 8),
            cardView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -8),

            pinImageView.widthAnchor.constraint(equalToConstant: 13),
            pinImageView.heightAnchor.constraint(equalToConstant: 13),

            vStack.topAnchor.constraint(equalTo: cardView.topAnchor, constant: 10),
            vStack.bottomAnchor.constraint(equalTo: cardView.bottomAnchor, constant: -10),
            vStack.leadingAnchor.constraint(equalTo: cardView.leadingAnchor, constant: 12),
            vStack.trailingAnchor.constraint(equalTo: cardView.trailingAnchor, constant: -12)
        ])
    }

    private func setupGesture() {
        panGesture.delegate = self
        panGesture.cancelsTouchesInView = true
        contentView.addGestureRecognizer(panGesture)
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === panGesture {
            let v = panGesture.velocity(in: contentView)
            return abs(v.x) > abs(v.y) * 1.15 && (isSwipeOpen || v.x < 0)
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }

    func configure(with note: Note, isSelected: Bool, isSwipeOpen: Bool) {
        self.noteId = note.id
        let displayTitle = note.title.trimmingCharacters(in: .whitespacesAndNewlines)
        titleLabel.text = displayTitle.isEmpty ? "Nota sin título" : displayTitle
        titleLabel.textColor = isSelected ? AtrilColors.gold : AtrilColors.textPrimary
        pinImageView.isHidden = !note.pinned
        cardView.backgroundColor = isSelected ? AtrilColors.activeNoteBg : AtrilColors.bgPrimary

        let pinCfg = UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        pinIconView.image = UIImage(systemName: note.pinned ? "pin.slash.fill" : "pin.fill", withConfiguration: pinCfg)
        pinTitleLabel.text = note.pinned ? "Desfijar" : "Fijar"

        let datePart = NoteLogic.formatDateShort(note.updatedAt)
        let snippetPart = NoteLogic.getNoteSnippet(note)
        let attributed = NSMutableAttributedString(
            string: "\(datePart) · ",
            attributes: [.foregroundColor: AtrilColors.textMuted]
        )
        attributed.append(NSAttributedString(
            string: snippetPart,
            attributes: [.foregroundColor: AtrilColors.textSecondary]
        ))
        subtitleLabel.attributedText = attributed

        applyOffset(isSwipeOpen ? NoteRowCell.openOffset : 0, animated: false)
    }

    func closeSwipe(animated: Bool) {
        if currentOffset != 0 {
            applyOffset(0, animated: animated)
        }
    }

    private func applyOffset(_ offset: CGFloat, animated: Bool) {
        currentOffset = offset
        let reveal = min(1.0, max(0.0, (-offset - 10) / (-NoteRowCell.openOffset - 10)))
        let scale = 0.88 + 0.12 * reveal
        actionsStack.isUserInteractionEnabled = (offset <= -80)

        let updates = {
            self.cardView.transform = offset == 0 ? .identity : CGAffineTransform(translationX: offset, y: 0)
            self.actionsStack.alpha = reveal
            self.actionsStack.transform = reveal >= 0.999 ? .identity : CGAffineTransform(scaleX: scale, y: scale)
        }

        if animated {
            UIView.animate(
                withDuration: 0.34,
                delay: 0,
                usingSpringWithDamping: 0.82,
                initialSpringVelocity: 0.4,
                options: [.allowUserInteraction, .beginFromCurrentState],
                animations: updates
            )
        } else {
            updates()
        }
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        let tx = gesture.translation(in: contentView).x
        switch gesture.state {
        case .began:
            panStartOffset = currentOffset
            onWillOpenSwipe?(noteId)
        case .changed:
            var raw = panStartOffset + tx
            if raw > 0 {
                raw = raw * 0.18
            } else if raw < NoteRowCell.openOffset {
                let excess = NoteRowCell.openOffset - raw
                raw = NoteRowCell.openOffset - excess * 0.25
            }
            applyOffset(raw, animated: false)
        case .ended, .cancelled:
            let vx = gesture.velocity(in: contentView).x
            let shouldOpen = vx < -320 || (vx <= 180 && currentOffset < NoteRowCell.openOffset * 0.45)
            applyOffset(shouldOpen ? NoteRowCell.openOffset : 0, animated: true)
            if !shouldOpen {
                onDidCloseSwipe?(noteId)
            }
        default:
            break
        }
    }

    @objc private func handlePinTap() {
        applyOffset(0, animated: true)
        onDidCloseSwipe?(noteId)
        onPinAction?()
    }

    @objc private func handleDeleteTap() {
        applyOffset(0, animated: true)
        onDidCloseSwipe?(noteId)
        onDeleteAction?()
    }
}
