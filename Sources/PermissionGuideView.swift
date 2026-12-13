import Cocoa

// MARK: - 首次启动 / 无权限时的完全磁盘访问权限引导页

private final class PermissionStepsCard: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        updateColors()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
        layer?.borderColor = NSColor.separatorColor.cgColor
    }
}

private final class StepNumberBadge: NSView {
    private let label = NSTextField(labelWithString: "")

    init(number: Int) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 11
        updateColors()

        label.stringValue = "\(number)"
        label.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
        label.textColor = .controlAccentColor
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 22),
            heightAnchor.constraint(equalToConstant: 22),
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.14).cgColor
    }
}

final class PermissionGuideView: NSView {
    var onOpenSettings: (() -> Void)?
    var onRevealApp: (() -> Void)?
    var onRelaunch: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupUI()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func setupUI() {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        addSubview(container)

        let iconView = NSImageView()
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyUpOrDown
        if let symbol = NSImage(systemSymbolName: "lock.shield.fill", accessibilityDescription: nil) {
            let cfg = NSImage.SymbolConfiguration(pointSize: 44, weight: .regular)
            iconView.image = symbol.withSymbolConfiguration(cfg)
            iconView.contentTintColor = .controlAccentColor
        } else {
            iconView.image = NSApp.applicationIconImage
        }

        let titleLabel = NSTextField(labelWithString: L10n.t("需要“完全磁盘访问权限”", "Full Disk Access Required"))
        titleLabel.font = .systemFont(ofSize: 22, weight: .bold)
        titleLabel.alignment = .center
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        let subtitleLabel = NSTextField(wrappingLabelWithString: L10n.t(
            "读取和修改“信息”数据库（~/Library/Messages/chat.db）需要此权限。",
            "Required to read and modify the Messages database (~/Library/Messages/chat.db)."
        ))
        subtitleLabel.font = .systemFont(ofSize: 13.5)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.alignment = .center
        subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false

        let stepsCard = PermissionStepsCard()
        stepsCard.translatesAutoresizingMaskIntoConstraints = false

        let stepsStack = NSStackView(views: [
            makeStepRow(
                number: 1,
                text: L10n.t(
                    "进入 系统设置 › 隐私与安全性 › 完全磁盘访问权限",
                    "Go to System Settings › Privacy & Security › Full Disk Access"
                )
            ),
            makeStepRow(
                number: 2,
                text: L10n.t(
                    "添加或拖入 SMSCleaner 并打开开关",
                    "Add or drag in SMSCleaner and turn on the toggle"
                )
            ),
            makeStepRow(
                number: 3,
                text: L10n.t(
                    "返回此窗口或重新启动应用生效",
                    "Return to this window or relaunch the app"
                )
            ),
        ])
        stepsStack.orientation = .vertical
        stepsStack.alignment = .leading
        stepsStack.spacing = 12
        stepsStack.translatesAutoresizingMaskIntoConstraints = false
        stepsCard.addSubview(stepsStack)

        for row in stepsStack.arrangedSubviews {
            row.widthAnchor.constraint(equalTo: stepsStack.widthAnchor).isActive = true
        }

        NSLayoutConstraint.activate([
            stepsStack.topAnchor.constraint(equalTo: stepsCard.topAnchor, constant: 18),
            stepsStack.bottomAnchor.constraint(equalTo: stepsCard.bottomAnchor, constant: -18),
            stepsStack.leadingAnchor.constraint(equalTo: stepsCard.leadingAnchor, constant: 20),
            stepsStack.trailingAnchor.constraint(equalTo: stepsCard.trailingAnchor, constant: -20),
        ])

        let openSettingsBtn = NSButton(
            title: L10n.t("打开系统设置", "Open System Settings"),
            target: self,
            action: #selector(handleOpenSettings)
        )
        openSettingsBtn.bezelStyle = .rounded
        openSettingsBtn.controlSize = .large
        openSettingsBtn.bezelColor = .controlAccentColor
        openSettingsBtn.keyEquivalent = "\r"

        let revealBtn = NSButton(
            title: L10n.t("在 Finder 中显示", "Reveal in Finder"),
            target: self,
            action: #selector(handleRevealApp)
        )
        revealBtn.bezelStyle = .rounded
        revealBtn.controlSize = .large

        let relaunchBtn = NSButton(
            title: L10n.t("重新启动应用", "Relaunch App"),
            target: self,
            action: #selector(handleRelaunch)
        )
        relaunchBtn.bezelStyle = .rounded
        relaunchBtn.controlSize = .large

        let buttonRow = NSStackView(views: [openSettingsBtn, revealBtn, relaunchBtn])
        buttonRow.orientation = .horizontal
        buttonRow.spacing = 10
        buttonRow.alignment = .centerY
        buttonRow.translatesAutoresizingMaskIntoConstraints = false

        for v in [iconView, titleLabel, subtitleLabel, stepsCard, buttonRow] as [NSView] {
            container.addSubview(v)
        }

        NSLayoutConstraint.activate([
            container.centerXAnchor.constraint(equalTo: centerXAnchor),
            container.centerYAnchor.constraint(equalTo: centerYAnchor),
            container.widthAnchor.constraint(equalToConstant: 500),
            container.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 24),
            container.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -24),

            iconView.topAnchor.constraint(equalTo: container.topAnchor),
            iconView.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 54),
            iconView.heightAnchor.constraint(equalToConstant: 54),

            titleLabel.topAnchor.constraint(equalTo: iconView.bottomAnchor, constant: 14),
            titleLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            titleLabel.trailingAnchor.constraint(equalTo: container.trailingAnchor),

            subtitleLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 8),
            subtitleLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            subtitleLabel.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),

            stepsCard.topAnchor.constraint(equalTo: subtitleLabel.bottomAnchor, constant: 20),
            stepsCard.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stepsCard.trailingAnchor.constraint(equalTo: container.trailingAnchor),

            buttonRow.topAnchor.constraint(equalTo: stepsCard.bottomAnchor, constant: 22),
            buttonRow.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            buttonRow.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
    }

    private func makeStepRow(number: Int, text: String) -> NSView {
        let badge = StepNumberBadge(number: number)

        let textField = NSTextField(wrappingLabelWithString: text)
        textField.font = .systemFont(ofSize: 13.5)
        textField.textColor = .labelColor
        textField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let row = NSStackView(views: [badge, textField])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 12
        row.translatesAutoresizingMaskIntoConstraints = false
        return row
    }

    @objc private func handleOpenSettings() { onOpenSettings?() }
    @objc private func handleRevealApp() { onRevealApp?() }
    @objc private func handleRelaunch() { onRelaunch?() }
}
