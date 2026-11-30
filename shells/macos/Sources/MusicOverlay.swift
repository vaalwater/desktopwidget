// 球面上的音乐层：一行「曲名 · ⏮ ⏯ ⏭」，压在天气之上。
// 只有三个按钮接收点击，标题和其它空白仍然穿透给 BallView（拖拽 / 点球弹菜单）。

import AppKit

final class MusicOverlay: NSView {
    var onPrev: (() -> Void)?
    var onPlayPause: (() -> Void)?
    var onNext: (() -> Void)?

    private let titleLabel = NSTextField(labelWithString: "")
    private let prevButton = NSButton()
    private let playButton = NSButton()
    private let nextButton = NSButton()

    /// 标题最长这么多点，超了省略；给按钮留出空间。
    private let titleMaxWidth: CGFloat = 138
    private let buttonSide: CGFloat = 22
    private let buttonGap: CGFloat = 4
    private let titleGap: CGFloat = 8

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        titleLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = NSColor(calibratedWhite: 1.0, alpha: 0.95)
        titleLabel.alignment = .left
        titleLabel.maximumNumberOfLines = 1
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.isBezeled = false
        titleLabel.drawsBackground = false
        titleLabel.isEditable = false
        titleLabel.isSelectable = false
        let shadow = NSShadow()
        shadow.shadowColor = NSColor(calibratedWhite: 0.0, alpha: 0.55)
        shadow.shadowBlurRadius = 3
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        titleLabel.shadow = shadow

        configure(prevButton, symbol: "backward.end.fill", action: #selector(prevTapped))
        configure(playButton, symbol: "play.fill", action: #selector(playTapped))
        configure(nextButton, symbol: "forward.end.fill", action: #selector(nextTapped))

        addSubview(titleLabel)
        addSubview(prevButton)
        addSubview(playButton)
        addSubview(nextButton)

        isHidden = true
        layoutRow()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func configure(_ button: NSButton, symbol: String, action: Selector) {
        button.isBordered = false
        button.bezelStyle = .regularSquare
        button.imagePosition = .imageOnly
        button.imageScaling = .scaleProportionallyDown
        button.image = NSImage(
            systemSymbolName: symbol,
            accessibilityDescription: nil
        )?.withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
        button.contentTintColor = NSColor(calibratedWhite: 1.0, alpha: 0.9)
        button.target = self
        button.action = action
        button.focusRingType = .none
    }

    /// 只有按钮吃掉点击；标题和空白都交回 BallView。
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden else { return nil }
        let local = superview.map { convert(point, from: $0) } ?? point
        for button in [prevButton, playButton, nextButton] {
            if button.frame.insetBy(dx: -4, dy: -6).contains(local) {
                return button
            }
        }
        return nil
    }

    @objc private func prevTapped() { onPrev?() }
    @objc private func playTapped() { onPlayPause?() }
    @objc private func nextTapped() { onNext?() }

    func show(title: String, playing: Bool) {
        titleLabel.stringValue = title
        playButton.image = NSImage(
            systemSymbolName: playing ? "pause.fill" : "play.fill",
            accessibilityDescription: nil
        )?.withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
        isHidden = false
        layoutRow()
    }

    func hideRow() {
        isHidden = true
    }

    /// 一行横向居中：标题（可截断）+ 三个按钮。
    private func layoutRow() {
        let w = bounds.width
        let h = bounds.height
        let rowCenterY = h * 0.5 + 44

        titleLabel.sizeToFit()
        let natural = titleLabel.frame.width
        let titleWidth = min(natural, titleMaxWidth)
        let buttonsWidth = buttonSide * 3 + buttonGap * 2
        let total = titleWidth + titleGap + buttonsWidth

        var x = (w - total) / 2
        let titleHeight = titleLabel.frame.height
        titleLabel.frame = NSRect(
            x: x,
            y: rowCenterY - titleHeight / 2,
            width: titleWidth,
            height: titleHeight
        )
        x += titleWidth + titleGap

        for button in [prevButton, playButton, nextButton] {
            button.frame = NSRect(
                x: x,
                y: rowCenterY - buttonSide / 2,
                width: buttonSide,
                height: buttonSide
            )
            x += buttonSide + buttonGap
        }
    }

    override func layout() {
        super.layout()
        layoutRow()
    }
}
