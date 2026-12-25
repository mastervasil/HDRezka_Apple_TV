import UIKit

/// Subtitles over the video: white with either a black outline/shadow or a rounded backdrop,
/// sized according to `SubtitleLook.shared`.
///
/// In `.shadow` mode, the outline is a label of its own below the white one. A single label draws
/// it last, over the letters and around each of the parts the system font puts a letter together from:
/// dark lines crossed «а», «е» and «И», and the outline's shadow turned the white grey.
final class SubtitleView: UIView {
    private static let baseFontSize: CGFloat = 48

    var text: String? {
        didSet {
            guard text != oldValue else { return }
            applyContent()
        }
    }

    private let backdropView = UIView()
    private let outline = UILabel()
    private let fill = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backdropView.translatesAutoresizingMaskIntoConstraints = false
        backdropView.layer.cornerRadius = 14
        backdropView.layer.masksToBounds = true
        addSubview(backdropView)

        NSLayoutConstraint.activate([
            backdropView.leadingAnchor.constraint(equalTo: leadingAnchor),
            backdropView.trailingAnchor.constraint(equalTo: trailingAnchor),
            backdropView.topAnchor.constraint(equalTo: topAnchor),
            backdropView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        for label in [outline, fill] {
            label.numberOfLines = 0
            label.textAlignment = .center
            label.translatesAutoresizingMaskIntoConstraints = false
            backdropView.addSubview(label)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: backdropView.leadingAnchor, constant: 22),
                label.trailingAnchor.constraint(equalTo: backdropView.trailingAnchor, constant: -22),
                label.topAnchor.constraint(equalTo: backdropView.topAnchor, constant: 10),
                label.bottomAnchor.constraint(equalTo: backdropView.bottomAnchor, constant: -10),
            ])
        }
        refreshStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func refreshStyle() {
        let backdrop = SubtitleLook.shared.backdrop
        switch backdrop {
        case .shadow:
            backdropView.backgroundColor = .clear
            outline.isHidden = false
            layer.shadowColor = UIColor.black.cgColor
            layer.shadowOpacity = 1
            layer.shadowRadius = 3
            layer.shadowOffset = CGSize(width: 0, height: 2)
        case .translucent:
            backdropView.backgroundColor = UIColor.black.withAlphaComponent(0.65)
            outline.isHidden = true
            layer.shadowOpacity = 0
        case .black:
            backdropView.backgroundColor = .black
            outline.isHidden = true
            layer.shadowOpacity = 0
        }
        applyContent()
    }

    private func applyContent() {
        let hasText = !(text?.isEmpty ?? true)
        backdropView.isHidden = !hasText
        guard hasText else {
            outline.attributedText = nil
            fill.attributedText = nil
            return
        }
        let font = UIFont.systemFont(ofSize: Self.baseFontSize * SubtitleLook.shared.size.scale, weight: .semibold)
        let backdrop = SubtitleLook.shared.backdrop
        // In percent of the font size, half of it inside the letter; a positive one draws no fill.
        outline.attributedText = backdrop == .shadow
            ? attributed(font: font, attributes: [.strokeColor: UIColor.black, .strokeWidth: 5])
            : nil
        fill.attributedText = attributed(font: font, attributes: [.foregroundColor: UIColor.white])
    }

    private func attributed(font: UIFont, attributes: [NSAttributedString.Key: Any]) -> NSAttributedString? {
        text.map {
            NSAttributedString(string: $0, attributes: attributes.merging([.font: font]) { own, _ in own })
        }
    }
}
