// WbCreditTip.swift — iBalance
// WorkBuddy 卡片 hover 的「积分包明细」浮窗内容视图（当前账号 + 子账号共用）。
// 数据来自 `WorkBuddyService.creditPackages(uid:)` —— 那是每轮余额查询**顺手聚合**的缓存，
// 这里不再发请求；没有缓存时显示一行提示（等下一轮刷新）。
//
// 版式（对齐 2026-12-14 用户给的官方卡片截图）：
//   昵称 +（待重登徽章）│ 用量状态 正常/已用尽 │ 总剩余积分 + 大数字
//   ── 分隔线 ──
//   每组：icon+名称 … 剩余值 / 已使用 x/y … 剩余 z% / 进度条
// 配色一律走 Palette token（亮暗主题都成立），进度条用「用量色坡」峰值档。

import AppKit

final class WbCreditTipView: NSView {

    private(set) var preferredSize: NSSize = .zero
    override var isFlipped: Bool { true }

    private let pad: CGFloat = 11   // 内容内缩进（原 14，2026-12-14 用户要求缩 3pt）
    private let width: CGFloat
    private let dark: Bool

    init(packages: WorkBuddyService.CreditPackages?,
         nickname: String,
         statusNote: String?,
         width: CGFloat = 180,   // 300 × 60%：2026-12-14 用户「浮窗宽度缩小 40%」
         dark: Bool) {
        self.width = width
        self.dark = dark
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 10))
        build(packages: packages, nickname: nickname, statusNote: statusNote)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: 构建

    private func build(packages: WorkBuddyService.CreditPackages?, nickname: String, statusNote: String?) {
        let contentW = width - pad * 2
        var y = pad

        // 标题行：昵称（左）+ 用量状态（右，**与昵称同一行**，靠右摆放）
        // 账号级状态（待重登）优先占用这一格：那比「正常/已用尽」更要紧。
        let stateValue: String = statusNote
            ?? (packages.map { $0.totalRemain > 0.005 ? "正常" : "已用尽" } ?? "—")
        let stateColor: NSColor
        if statusNote != nil {
            stateColor = Palette.heatLevelColor(4, dark: dark)
        } else if (packages?.totalRemain ?? 0) > 0.005 {
            stateColor = NSColor(calibratedRed: 0.20, green: 0.62, blue: 0.36, alpha: 1)
        } else {
            stateColor = NSColor(calibratedRed: 0.72, green: 0.20, blue: 0.20, alpha: 1)
        }
        let stateLine = NSMutableAttributedString(
            string: "用量状态 ",
            attributes: [.font: PanelFont.system(size: 9, weight: .regular),
                         .foregroundColor: Palette.secondaryForeground])
        stateLine.append(NSAttributedString(
            string: stateValue,
            attributes: [.font: PanelFont.system(size: 9, weight: .semibold),
                         .foregroundColor: stateColor]))
        let stateW = ceil(stateLine.size().width) + 2
        let state = label("", font: PanelFont.system(size: 9, weight: .regular),
                          color: Palette.secondaryForeground, width: min(stateW, contentW * 0.62))
        state.attributedStringValue = stateLine
        state.alignment = .right
        state.frame.origin = NSPoint(x: pad + contentW - min(stateW, contentW * 0.62), y: y + 3)
        addSubview(state)

        let nickFont = PanelFont.system(size: 13, weight: .semibold)
        let nickW = contentW - min(stateW, contentW * 0.62) - 6
        let nick = label(nickname, font: nickFont, color: Palette.cardForeground, width: max(24, nickW))
        nick.lineBreakMode = .byTruncatingTail
        nick.frame.origin = NSPoint(x: pad, y: y + 1)
        addSubview(nick)
        y += 18 + 8

        guard let packages else {
            let hint = label("积分明细将在下一轮刷新后显示", font: PanelFont.system(size: 9, weight: .regular),
                             color: Palette.secondaryForeground, width: contentW)
            hint.lineBreakMode = .byWordWrapping
            hint.maximumNumberOfLines = 2
            hint.frame = NSRect(x: pad, y: y, width: contentW, height: 26)
            addSubview(hint)
            finish(height: y + 26 + pad)
            return
        }

        // 总剩余积分
        let totalCap = label("总剩余积分", font: PanelFont.system(size: 10, weight: .medium),
                             color: Palette.secondaryForeground, width: contentW)
        totalCap.frame.origin = NSPoint(x: pad, y: y)
        addSubview(totalCap)
        y += 14
        let totalValue = label(Self.amount(packages.totalRemain),
                               font: numberFont(22, .semibold),
                               color: Palette.cardForeground, width: contentW)
        // 大号数字的字形在行框里天然偏上（ascender 大于 cap height），下移 3pt 与标题/分隔线对齐
        totalValue.frame.origin = NSPoint(x: pad, y: y + 8)
        addSubview(totalValue)
        y += 28 + 3   // 与下方分隔线的间距再收 2pt（5 → 3）

        // 分隔线
        let divider = NSView(frame: NSRect(x: pad, y: y, width: contentW, height: 1))
        divider.wantsLayer = true
        divider.layer?.backgroundColor = Palette.secondaryForeground.withAlphaComponent(0.15).cgColor
        addSubview(divider)
        y += 1 + 10   // 分隔线下方再收 2pt（12 → 10）

        // 各组
        for (index, group) in packages.groups.enumerated() {
            if index > 0 { y += 12 }
            y = addGroup(group, at: y, contentW: contentW)
        }
        finish(height: y + pad)
    }

    private func addGroup(_ group: WorkBuddyService.CreditGroup, at top: CGFloat, contentW: CGFloat) -> CGFloat {
        var y = top
        // 名称 + 剩余值
        // 名称与数值**同一行、同一字体、同一颜色**（2026-12-14 用户指定）：
        // 此前名称走 system 档、数值走数字档（SG 档下字族不同）且颜色一深一浅，基线看着错位。
        let rowLabelFont = numberFont(11, .medium)
        // icon ↔ 名称间距 6 → 4 → 2pt（2026-12-14 用户两次各收紧 2pt）
        let name = label(group.label, font: rowLabelFont, color: Palette.cardForeground,
                         width: contentW - 11 - 2 - 54)
        name.frame.origin = NSPoint(x: pad + 11 + 2, y: y)
        addSubview(name)
        // icon 与名称行**等高对齐**：按名称行框垂直居中（此前写死 y+1，和 11pt 行的字心差 1~1.5pt）
        let iconBox: CGFloat = 11
        // SF Symbol 的图形在方框里带「基线留白」（下缘空、上缘满），纯几何居中看起来会偏高；
        // 按 1.5pt 下移补偿（想再压就调这一个数）
        let iconYNudge: CGFloat = 1.5
        let icon = NSImageView(frame: NSRect(x: pad, y: name.frame.midY - iconBox / 2 + iconYNudge,
                                             width: iconBox, height: iconBox))
        icon.image = NSImage(systemSymbolName: group.key == "base" ? "shippingbox" : "sparkles",
                             accessibilityDescription: nil)
        icon.contentTintColor = Palette.heatLevelColor(4, dark: dark)
        icon.imageScaling = .scaleProportionallyUpOrDown
        addSubview(icon)
        let value = label(Self.amount(group.remain), font: rowLabelFont,
                          color: Palette.cardForeground, width: 54)
        value.alignment = .right
        value.frame.origin = NSPoint(x: pad + contentW - 54, y: y)
        addSubview(value)
        y += 16 + 3

        // 已使用 x/y（左）+ 剩余 z%（右）
        let subFont = numberFont(9, .regular)
        let used = label("已使用 \(Self.amount(group.used))/\(Self.amount(group.total))",
                         font: subFont, color: Palette.secondaryForeground, width: contentW - 44 - 4)
        used.frame.origin = NSPoint(x: pad, y: y)
        addSubview(used)
        let percent = label("剩余\(Int(group.remainPercent.rounded()))%",
                            font: subFont, color: Palette.secondaryForeground, width: 44)
        percent.alignment = .right
        percent.frame.origin = NSPoint(x: pad + contentW - 44, y: y)
        addSubview(percent)
        y += 13 + 6   // 「已使用」行 → 进度条间距 4 → 6pt（2026-12-14 用户指定 +2）

        // 进度条（轨道 = 第二层背景，填充 = 用量色坡峰值档）
        let bar = WbCreditBarView(frame: NSRect(x: pad, y: y, width: contentW, height: 3))
        bar.percent = group.remainPercent
        bar.fillColor = Palette.heatLevelColor(4, dark: dark)
        bar.trackColor = Palette.secondaryBackgroundActive.nsColor
        addSubview(bar)
        y += 3
        return y
    }

    private func finish(height: CGFloat) {
        preferredSize = NSSize(width: width, height: ceil(height))
        frame = NSRect(origin: .zero, size: preferredSize)
    }

    // MARK: 工具

    private func label(_ text: String, font: NSFont, color: NSColor, width: CGFloat) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = font
        field.textColor = color
        field.usesSingleLineMode = true
        field.lineBreakMode = .byClipping
        let h = ceil(font.ascender - font.descender + font.leading)
        field.frame = NSRect(x: 0, y: 0, width: max(10, width), height: max(11, h))
        return field
    }

    /// 数字字体：与 token 板块同一实现（`PanelFont.font` = SG 开关 + 中文兜底，`monoDigits` 等宽数字）
    private func numberFont(_ size: CGFloat, _ weight: NSFont.Weight) -> NSFont {
        PanelFont.font(size: size, weight: weight, monoDigits: true)
    }

    /// 千分位；整数值不带小数，其余保留 2 位（对齐官方展示：500 / 1,977.39）
    static func amount(_ value: Double) -> String {
        let integer = abs(value - value.rounded()) < 0.005
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.locale = Locale(identifier: "en_US_POSIX")
        f.minimumFractionDigits = integer ? 0 : 2
        f.maximumFractionDigits = integer ? 0 : 2
        return f.string(from: NSNumber(value: value)) ?? String(format: "%.0f", value)
    }
}

/// 3pt 细进度条（轨道 + 填充，圆角随高度）
private final class WbCreditBarView: NSView {
    var percent: Double = 0 { didSet { needsDisplay = true } }
    var fillColor: NSColor = .labelColor { didSet { needsDisplay = true } }
    var trackColor: NSColor = .clear { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds
        let radius = r.height / 2
        trackColor.setFill()
        NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius).fill()
        let w = r.width * CGFloat(max(0, min(100, percent)) / 100)
        guard w > 0.5 else { return }
        fillColor.setFill()
        NSBezierPath(roundedRect: NSRect(x: r.minX, y: r.minY, width: w, height: r.height),
                     xRadius: radius, yRadius: radius).fill()
    }
}
