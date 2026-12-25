//
// Copyright 2025 Ermis Inc.
//

import Foundation
import UIKit

public
class ComposerBannedView: _View, UIProvider {
    public enum Style {
        case banned
        case restricted
    }

    private lazy var cardView: UIView = {
        let view = UIView()
        view.layer.cornerRadius = 16
        view.layer.borderWidth = 1
        view.withoutAutoresizingMaskConstraints
        return view
    }()

    private lazy var iconBadge: UIView = {
        let view = UIView()
        view.layer.cornerRadius = 17
        view.withoutAutoresizingMaskConstraints
        return view
    }()

    private lazy var iconImageView: UIImageView = {
        let imageView = UIImageView()
        imageView.contentMode = .scaleAspectFit
        imageView.withoutAutoresizingMaskConstraints
        return imageView
    }()

    private lazy var titleLabel: UILabel = {
        let label = UILabel()
        label.numberOfLines = 0
        label.text = L10n.ui("ui.you-have-been-banned-from-interacting-in-this-channe")
        label.withoutAutoresizingMaskConstraints
        return label
    }()

    private lazy var subtitleLabel: UILabel = {
        let label = UILabel()
        label.numberOfLines = 0
        label.isHidden = true
        label.withoutAutoresizingMaskConstraints
        return label
    }()

    private lazy var textStack: UIStackView = {
        let stack = UIStackView(arrangedSubviews: [titleLabel, subtitleLabel])
        stack.axis = .vertical
        stack.spacing = 2
        stack.withoutAutoresizingMaskConstraints
        return stack
    }()

    private lazy var contentStack: UIStackView = {
        let stack = UIStackView(arrangedSubviews: [iconBadge, textStack])
        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = 12
        stack.withoutAutoresizingMaskConstraints
        return stack
    }()

    public var style: Style = .banned {
        didSet { applyStyle() }
    }

    public var messageText: String? {
        didSet {
            titleLabel.text = messageText ?? L10n.ui("ui.you-have-been-banned-from-interacting-in-this-channe")
        }
    }

    public var subtitleText: String? {
        didSet {
            subtitleLabel.text = subtitleText
            subtitleLabel.isHidden = (subtitleText ?? "").isEmpty
        }
    }

    public
    override func setUp() {

    }

    public
    override func setUpUI() {
        iconBadge.addSubview(iconImageView)
        cardView.addSubview(contentStack)
        addSubview(cardView)

        NSLayoutConstraint.activate([
            iconBadge.widthAnchor.constraint(equalToConstant: 34),
            iconBadge.heightAnchor.constraint(equalToConstant: 34),
            iconImageView.centerXAnchor.constraint(equalTo: iconBadge.centerXAnchor),
            iconImageView.centerYAnchor.constraint(equalTo: iconBadge.centerYAnchor),
            iconImageView.widthAnchor.constraint(equalToConstant: 17),
            iconImageView.heightAnchor.constraint(equalToConstant: 17),
            contentStack.topAnchor.constraint(equalTo: cardView.topAnchor, constant: 11),
            contentStack.leadingAnchor.constraint(equalTo: cardView.leadingAnchor, constant: 14),
            contentStack.trailingAnchor.constraint(equalTo: cardView.trailingAnchor, constant: -14),
            contentStack.bottomAnchor.constraint(equalTo: cardView.bottomAnchor, constant: -11),
            cardView.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            cardView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            cardView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            cardView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
        ])
    }

    public
    override func setUpTheme() {
        backgroundColor = theme.colors.surface
        titleLabel.textColor = theme.colors.text
        titleLabel.font = .systemFont(ofSize: 13.5, weight: .semibold)
        subtitleLabel.textColor = theme.colors.subtitleText
        subtitleLabel.font = .systemFont(ofSize: 12, weight: .regular)
        applyStyle()
    }

    public override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.hasDifferentColorAppearance(comparedTo: traitCollection) == true {
            applyStyle()
        }
    }

    private func applyStyle() {
        let isDark = traitCollection.userInterfaceStyle == .dark
        let symbolConfig = UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        switch style {
        case .restricted:
            cardView.backgroundColor = UIColor(red: 0.96, green: 0.62, blue: 0.04, alpha: isDark ? 0.14 : 0.085)
            cardView.layer.borderColor = UIColor(red: 0.85, green: 0.47, blue: 0.02, alpha: isDark ? 0.34 : 0.24).cgColor
            iconBadge.backgroundColor = UIColor(red: 0.96, green: 0.62, blue: 0.04, alpha: isDark ? 0.22 : 0.17)
            iconImageView.tintColor = isDark
                ? UIColor(red: 0.98, green: 0.75, blue: 0.14, alpha: 1)
                : UIColor(red: 0.71, green: 0.33, blue: 0.04, alpha: 1)
            iconImageView.image = UIImage(systemName: "speaker.slash.fill", withConfiguration: symbolConfig)
        case .banned:
            cardView.backgroundColor = UIColor(red: 0.94, green: 0.27, blue: 0.27, alpha: isDark ? 0.14 : 0.075)
            cardView.layer.borderColor = UIColor(red: 0.94, green: 0.27, blue: 0.27, alpha: isDark ? 0.32 : 0.22).cgColor
            iconBadge.backgroundColor = UIColor(red: 0.94, green: 0.27, blue: 0.27, alpha: isDark ? 0.22 : 0.15)
            iconImageView.tintColor = isDark
                ? UIColor(red: 0.97, green: 0.44, blue: 0.44, alpha: 1)
                : UIColor(red: 0.86, green: 0.15, blue: 0.15, alpha: 1)
            iconImageView.image = UIImage(systemName: "nosign", withConfiguration: symbolConfig)
        }
    }
}
