//
// Copyright 2025 Ermis Inc.
//

import ErmisChat
import UIKit

/// The cell that displays the message content of a dynamic type and layout.
/// Once the cell is set up it is expected to be dequeued for messages with
/// the same content and layout the cell has already been configured with.
public class MessageCell: _TableViewCell, UIProvider {
    public static var reuseId: String { "\(self)" }

    /// The container that holds the header, footer and the message content view.
    internal lazy var containerStackView = UIStackView()
        .withoutAutoresizingMaskConstraints
        .withAccessibilityIdentifier(identifier: "containerStackView")

    /// The header View of the cell. It can be used to display additional information
    /// about the message above the message's content.
    internal lazy var headerContainerView: UIView = .init()
        .withoutAutoresizingMaskConstraints
        .withAccessibilityIdentifier(identifier: "headerContainerView")

    /// Collapsible banner displayed for messages sent by a globally blocked user in non-DM channels.
    internal lazy var blockedBannerContainerView: UIView = {
        let wrapper = UIView()
        wrapper.translatesAutoresizingMaskIntoConstraints = false
        wrapper.isHidden = true
        wrapper.accessibilityIdentifier = "blockedMessageBannerContainer"

        let pill = UIView()
        pill.translatesAutoresizingMaskIntoConstraints = false
        pill.layer.cornerRadius = 14
        pill.layer.borderWidth = 1
        pill.layer.borderColor = UIColor.separator.cgColor
        pill.backgroundColor = UIColor.secondarySystemBackground
        pill.accessibilityIdentifier = "blockedMessageBannerPill"

        let label = blockedBannerLabel
        let button = blockedBannerToggleButton

        let stack = UIStackView(arrangedSubviews: [label, button])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = 10

        pill.addSubview(stack)
        wrapper.addSubview(pill)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: pill.topAnchor, constant: 6),
            stack.bottomAnchor.constraint(equalTo: pill.bottomAnchor, constant: -6),
            stack.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -12),
            pill.topAnchor.constraint(equalTo: wrapper.topAnchor, constant: 4),
            pill.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor, constant: -4),
            pill.leadingAnchor.constraint(greaterThanOrEqualTo: wrapper.leadingAnchor, constant: 16),
            pill.trailingAnchor.constraint(lessThanOrEqualTo: wrapper.trailingAnchor, constant: -16),
            pill.centerXAnchor.constraint(equalTo: wrapper.centerXAnchor)
        ])
        return wrapper
    }()

    private lazy var blockedBannerLabel: UILabel = {
        let label = UILabel()
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = .preferredFont(forTextStyle: .footnote)
        label.textColor = .secondaryLabel
        label.text = "Blocked user message hidden"
        label.numberOfLines = 1
        return label
    }()

    private lazy var blockedBannerToggleButton: UIButton = {
        let button = UIButton(type: .system)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.setTitle("Show", for: .normal)
        button.titleLabel?.font = .systemFont(ofSize: 13, weight: .semibold)
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        button.addTarget(self, action: #selector(handleBlockedBannerToggleTapped), for: .touchUpInside)
        button.accessibilityIdentifier = "blockedMessageToggleButton"
        return button
    }()

    private var onToggleBlockedMessageBanner: (() -> Void)?

    /// The message content view the cell is showing.
    public private(set) var messageContentView: MessageContentView?

    /// The footer View of the cell. It can be used to display additional information
    /// about the message below the message's content.
    internal lazy var footerContainerView: UIView = .init()
        .withoutAutoresizingMaskConstraints
        .withAccessibilityIdentifier(identifier: "footerContainerView")

    /// The minimum spacing below the cell.
    public var minimumSpacingBelow: CGFloat = 2 {
        didSet { updateBottomSpacing() }
    }

    /// The spacing between the header, content and footer
    public var spacingBetween: CGFloat = 8 {
        didSet { updateSpacingBetween() }
    }

    override public func setUp() {
        super.setUp()
        selectionStyle = .none
    }

    override public func setUpUI() {
        super.setUpUI()

        containerStackView.axis = .vertical
        containerStackView.alignment = .center

        containerStackView.addArrangedSubview(headerContainerView)
        containerStackView.addArrangedSubview(blockedBannerContainerView)
        messageContentView.map { containerStackView.addArrangedSubview($0) }
        containerStackView.addArrangedSubview(footerContainerView)
        contentView.addSubview(containerStackView)

        containerStackView.pin(
            anchors: [.leading, .top, .trailing, .bottom],
            to: contentView
        )

        headerContainerView.pin(
            anchors: [.leading, .trailing],
            to: containerStackView
        )

        blockedBannerContainerView.pin(
            anchors: [.leading, .trailing],
            to: containerStackView
        )

        messageContentView?.pin(
            anchors: [.leading, .trailing],
            to: containerStackView
        )

        footerContainerView.pin(
            anchors: [.leading, .trailing],
            to: containerStackView
        )

        updateBottomSpacing()
    }

    override public func setUpTheme() {
        super.setUpTheme()

        backgroundColor = .clear
        backgroundView = nil

        headerContainerView.backgroundColor = nil
        footerContainerView.backgroundColor = nil
    }

    override public func prepareForReuse() {
        super.prepareForReuse()
        messageContentView?.content = nil
        messageContentView?.prepareForReuse()

        headerContainerView.subviews.forEach { $0.removeFromSuperview() }
        footerContainerView.subviews.forEach { $0.removeFromSuperview() }

        headerContainerView.isHidden = true
        footerContainerView.isHidden = true
        blockedBannerContainerView.isHidden = true
        messageContentView?.isHidden = false
        onToggleBlockedMessageBanner = nil
    }

    /// Configures collapsible banner presentation for messages authored by a blocked user in group/topic channels.
    public func configureBlockedMessageBanner(
        isBlockedSender: Bool,
        isRevealed: Bool,
        onToggle: (() -> Void)?
    ) {
        onToggleBlockedMessageBanner = onToggle
        guard isBlockedSender else {
            blockedBannerContainerView.isHidden = true
            messageContentView?.isHidden = false
            return
        }
        blockedBannerContainerView.isHidden = false
        if isRevealed {
            blockedBannerLabel.text = "Blocked user message"
            blockedBannerToggleButton.setTitle("Hide", for: .normal)
            messageContentView?.isHidden = false
        } else {
            blockedBannerLabel.text = "Blocked user message hidden"
            blockedBannerToggleButton.setTitle("Show", for: .normal)
            messageContentView?.isHidden = true
        }
        blockedBannerToggleButton.setTitleColor(theme.colors.primary, for: .normal)
    }

    @objc private func handleBlockedBannerToggleTapped() {
        onToggleBlockedMessageBanner?()
    }

    /// Sets a decoration surrounding the content view
    /// - Parameters:
    /// - decorationType: The type of the decoration to set. Currently supporting header and footer
    /// - decorationView: The view to use as decoration. If nil, the UI space will be released
    public func setDecoration(
        for decorationType: MessageDecorationType,
        decorationView: MessageCellHeaderFooterView?
    ) {
        let container = decorationType == .header ? headerContainerView : footerContainerView

        container.subviews.forEach { $0.removeFromSuperview() }

        guard let decorationView = decorationView else {
            container.isHidden = true
            return
        }

        decorationView.translatesAutoresizingMaskIntoConstraints = false
        switch decorationType {
        case .header:
            container.embed(decorationView, insets: .init(top: 0, leading: 0, bottom: spacingBetween, trailing: 0))
            containerStackView.insertArrangedSubview(container, at: 0)
        case .footer:
            container.embed(decorationView, insets: .init(top: spacingBetween, leading: 0, bottom: 0, trailing: 0))
            containerStackView.addArrangedSubview(container)
        }

        container.isHidden = false
    }

    /// Creates a message content view
    /// - Parameters:
    ///   - contentViewClass: The type of message content view.
    ///   - customCellViewInjectorType: The type of attachment injector.
    ///   - options: The layout options describing the message content view layout.
    public func setMessageContentIfNeeded(
        contentViewClass: MessageContentView.Type,
        customCellViewInjectorType: CustomCellViewInjector.Type?,
        options: MessageLayoutOptions
    ) {
        guard messageContentView == nil else {
            log.assert(type(of: messageContentView!) == contentViewClass, """
            Attempt to setup different content class: ("\(contentViewClass)")
            """)
            return
        }

        // Instantiate message content view of the given type
        messageContentView = contentViewClass.init()
            .withoutAutoresizingMaskConstraints
            .withAccessibilityIdentifier(identifier: "messageContentView")
        messageContentView!.setUpUIIfNeeded(
            options: options,
            customCellViewInjectorType: customCellViewInjectorType
        )
    }

    private func updateBottomSpacing() {
        guard let contentView = messageContentView else { return }

        contentView.mainContainer.layoutMargins.bottom = max(
            contentView.mainContainer.layoutMargins.bottom,
            minimumSpacingBelow
        )
    }

    private func updateSpacingBetween() {
        if let headerDecorationView = headerContainerView.subviews.first as? MessageCellHeaderFooterView {
            setDecoration(for: .header, decorationView: headerDecorationView)
        }

        if let footerDecorationView = footerContainerView.subviews.first as? MessageCellHeaderFooterView {
            setDecoration(for: .footer, decorationView: footerDecorationView)
        }
    }
}
