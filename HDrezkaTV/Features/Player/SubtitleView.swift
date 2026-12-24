import UIKit

/// Subtitles over the video: white, with a black outline and a shadow under them.
///
/// The outline is a label of its own below the white one. A single label draws it last, over the letters
/// and around each of the parts the system font puts a letter together from: dark lines crossed «а», «е»
/// and «И», and the outline's shadow turned the white grey.
final class SubtitleView: UIView {
    var text: String? {
        didSet {
            guard text != oldValue else { return }
            // In percent of the font size, half of it inside the letter; a positive one draws no fill.
            outline.attributedText = attributed([.strokeColor: UIColor.black, .strokeWidth: 5])
            fill.attributedText = attributed([.foregroundColor: UIColor.white])
        }
    }

    private let outline = UILabel()
    private let fill = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        for label in [outline, fill] {
            label.numberOfLines = 0
            label.textAlignment = .center
            label.translatesAutoresizingMaskIntoConstraints = false
            addSubview(label)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: leadingAnchor),
                label.trailingAnchor.constraint(equalTo: trailingAnchor),
                label.topAnchor.constraint(equalTo: topAnchor),
                label.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
        }
        // The layer's, not the text's: a label cuts that one off at its edges.
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 1
        layer.shadowRadius = 3
        layer.shadowOffset = CGSize(width: 0, height: 2)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func attributed(_ attributes: [NSAttributedString.Key: Any]) -> NSAttributedString? {
        text.map {
            NSAttributedString(string: $0, attributes: attributes.merging([.font: UIFont.systemFont(ofSize: 48, weight: .semibold)]) { own, _ in own })
        }
    }
}
