// SPDX-License-Identifier: GPL-2.0-only
//
// HIG AppKit building blocks: SF Symbols, continuous-corner grouped cards, native switches, tinted status pills,
// callout banners, adaptive dark/light colors, scrolling detail pages and live log tailing.
// Pure programmatic AppKit (no storyboards/nibs) so the app cross-builds cleanly on Linux.
#if canImport(AppKit)
    import AppKit
    import HeliosCore

    /// A button that runs a closure, with optional SF Symbol and HIG accent/destructive styling.
    final class ActionButton: NSButton {
        var handler: (() -> Void)?

        static func make(
            _ title: String, symbol: String? = nil, prominent: Bool = false, destructive: Bool = false,
            controlSize: NSControl.ControlSize = .regular, _ handler: @escaping () -> Void
        ) -> ActionButton {
            let b = ActionButton(title: title, target: nil, action: nil)
            b.bezelStyle = .rounded
            b.controlSize = controlSize
            b.font = .systemFont(ofSize: controlSize == .small ? 11.5 : 13, weight: prominent ? .medium : .regular)
            if let symbol, let img = UI.symbol(symbol, size: controlSize == .small ? 11 : 13, weight: .medium) {
                b.image = img
                b.imagePosition = title.isEmpty ? .imageOnly : .imageLeading
            }
            if prominent {
                b.bezelColor = .controlAccentColor
            }
            if destructive {
                b.hasDestructiveAction = true
            }
            b.handler = handler
            b.target = b
            b.action = #selector(fire)
            return b
        }

        static func checkbox(_ title: String, on: Bool, _ handler: @escaping (Bool) -> Void) -> ActionButton {
            let b = ActionButton(checkboxWithTitle: title, target: nil, action: nil)
            b.state = on ? .on : .off
            b.handler = { [weak b] in handler(b?.state == .on) }
            b.target = b
            b.action = #selector(fire)
            return b
        }

        @objc func fire() { handler?() }
    }

    /// Native macOS System Settings-style toggle switch with a closure.
    final class ActionSwitch: NSSwitch {
        var handler: ((Bool) -> Void)?

        static func make(on: Bool, _ handler: @escaping (Bool) -> Void) -> ActionSwitch {
            let s = ActionSwitch()
            s.state = on ? .on : .off
            s.controlSize = .small
            s.handler = handler
            s.target = s
            s.action = #selector(toggled)
            return s
        }

        @objc func toggled() { handler?(state == .on) }
    }

    /// Adaptive rounded surface that updates its layer colors automatically across Light/Dark Mode changes.
    final class SurfaceView: NSView {
        var fillColor: NSColor
        var strokeColor: NSColor
        var radius: CGFloat

        init(fill: NSColor, stroke: NSColor, radius: CGFloat = 12) {
            fillColor = fill
            strokeColor = stroke
            self.radius = radius
            super.init(frame: .zero)
            wantsLayer = true
            layer?.cornerRadius = radius
            layer?.cornerCurve = .continuous
            layer?.borderWidth = 1
            updateLayerColors()
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            updateLayerColors()
        }

        private func updateLayerColors() {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                layer?.backgroundColor = fillColor.cgColor
                layer?.borderColor = strokeColor.cgColor
            }
        }
    }

    enum UI {
        static func symbol(
            _ name: String, size: CGFloat = 14, weight: NSFont.Weight = .regular, color: NSColor? = nil
        ) -> NSImage? {
            var cfg = NSImage.SymbolConfiguration(pointSize: size, weight: weight)
            if let color { cfg = cfg.applying(.init(paletteColors: [color])) }
            let img = NSImage(systemSymbolName: name, accessibilityDescription: name)?.withSymbolConfiguration(cfg)
            if color == nil { img?.isTemplate = true }
            return img
        }

        static func iconView(
            _ name: String, size: CGFloat = 16, weight: NSFont.Weight = .medium, color: NSColor = .controlAccentColor
        ) -> NSImageView {
            let v = NSImageView()
            v.image = symbol(name, size: size, weight: weight, color: color)
            v.imageScaling = .scaleProportionallyDown
            v.setContentHuggingPriority(.required, for: .horizontal)
            v.setContentCompressionResistancePriority(.required, for: .horizontal)
            return v
        }

        static func label(
            _ text: String, size: CGFloat = 13, weight: NSFont.Weight = .regular,
            color: NSColor = .labelColor, wrap: Bool = true, selectable: Bool = false
        ) -> NSTextField {
            let l = wrap ? NSTextField(wrappingLabelWithString: text) : NSTextField(labelWithString: text)
            l.font = .systemFont(ofSize: size, weight: weight)
            l.textColor = color
            l.isSelectable = selectable
            l.lineBreakMode = wrap ? .byWordWrapping : .byTruncatingTail
            l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            return l
        }

        static func mono(_ text: String, size: CGFloat = 11.5, color: NSColor = .labelColor, selectable: Bool = true)
            -> NSTextField
        {
            let l = NSTextField(wrappingLabelWithString: text)
            l.font = .monospacedSystemFont(ofSize: size, weight: .regular)
            l.textColor = color
            l.isSelectable = selectable
            l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            return l
        }

        static func title(_ text: String) -> NSTextField { label(text, size: 22, weight: .bold, wrap: false) }

        static func sectionHeader(_ text: String) -> NSTextField {
            label(text, size: 13, weight: .semibold, color: .secondaryLabelColor, wrap: false)
        }

        static func secondary(_ text: String) -> NSTextField { label(text, size: 12, color: .secondaryLabelColor) }

        static func spacer() -> NSView {
            let v = NSView()
            v.setContentHuggingPriority(.defaultLow, for: .horizontal)
            return v
        }

        static func stack(
            _ views: [NSView], axis: NSUserInterfaceLayoutOrientation = .vertical, spacing: CGFloat = 8,
            alignment: NSLayoutConstraint.Attribute? = nil
        ) -> NSStackView {
            let s = NSStackView(views: views)
            s.orientation = axis
            s.spacing = spacing
            s.alignment = alignment ?? (axis == .vertical ? .leading : .centerY)
            return s
        }

        /// System Settings-style inset grouped card with continuous corners and subtle hairline border.
        static func card(_ content: NSView, padding: NSEdgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16))
            -> NSView
        {
            let box = SurfaceView(
                fill: NSColor.controlBackgroundColor.withAlphaComponent(0.72),
                stroke: NSColor.separatorColor.withAlphaComponent(0.55),
                radius: 12)
            content.translatesAutoresizingMaskIntoConstraints = false
            box.addSubview(content)
            NSLayoutConstraint.activate([
                content.topAnchor.constraint(equalTo: box.topAnchor, constant: padding.top),
                content.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -padding.bottom),
                content.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: padding.left),
                content.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -padding.right),
            ])
            return box
        }

        /// Grouped card containing stacked rows separated by crisp inset dividers (macOS System Settings pattern).
        static func groupedList(_ rows: [NSView], rowPadding: CGFloat = 12) -> NSView {
            let list = stack([], spacing: 0, alignment: .width)
            for (idx, row) in rows.enumerated() {
                let wrap = NSView()
                row.translatesAutoresizingMaskIntoConstraints = false
                wrap.addSubview(row)
                NSLayoutConstraint.activate([
                    row.topAnchor.constraint(equalTo: wrap.topAnchor, constant: rowPadding),
                    row.bottomAnchor.constraint(equalTo: wrap.bottomAnchor, constant: -rowPadding),
                    row.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: 16),
                    row.trailingAnchor.constraint(equalTo: wrap.trailingAnchor, constant: -16),
                ])
                list.addArrangedSubview(wrap)
                if idx + 1 < rows.count {
                    let divWrap = NSView()
                    let div = separator()
                    div.translatesAutoresizingMaskIntoConstraints = false
                    divWrap.addSubview(div)
                    NSLayoutConstraint.activate([
                        div.topAnchor.constraint(equalTo: divWrap.topAnchor),
                        div.bottomAnchor.constraint(equalTo: divWrap.bottomAnchor),
                        div.leadingAnchor.constraint(equalTo: divWrap.leadingAnchor, constant: 16),
                        div.trailingAnchor.constraint(equalTo: divWrap.trailingAnchor, constant: -16),
                        div.heightAnchor.constraint(equalToConstant: 1),
                    ])
                    list.addArrangedSubview(divWrap)
                }
            }
            return card(list, padding: NSEdgeInsets(top: 2, left: 0, bottom: 2, right: 0))
        }

        /// Tinted HIG callout banner with SF Symbol, message, and optional trailing action view.
        static func callout(
            symbol name: String, title: String? = nil, message: String, tint: NSColor, trailing: NSView? = nil
        ) -> NSView {
            let box = SurfaceView(
                fill: tint.withAlphaComponent(0.11),
                stroke: tint.withAlphaComponent(0.32),
                radius: 10)
            let icon = iconView(name, size: 16, weight: .semibold, color: tint)
            var textViews: [NSView] = []
            if let title { textViews.append(label(title, size: 12.5, weight: .semibold, color: .labelColor)) }
            textViews.append(label(message, size: 12, color: title == nil ? .labelColor : .secondaryLabelColor))
            let textCol = stack(textViews, spacing: 2, alignment: .leading)
            var rowViews: [NSView] = [icon, textCol, spacer()]
            if let trailing { rowViews.append(trailing) }
            let row = stack(rowViews, axis: .horizontal, spacing: 10, alignment: .centerY)
            row.translatesAutoresizingMaskIntoConstraints = false
            box.addSubview(row)
            NSLayoutConstraint.activate([
                row.topAnchor.constraint(equalTo: box.topAnchor, constant: 10),
                row.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -10),
                row.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 14),
                row.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -14),
            ])
            return box
        }

        /// Modern capsule status pill with SF Symbol and soft tinted fill.
        static func pill(text: String, symbol name: String, tint: NSColor) -> NSView {
            let box = SurfaceView(
                fill: tint.withAlphaComponent(0.14),
                stroke: tint.withAlphaComponent(0.28),
                radius: 10)
            let row = stack(
                [
                    iconView(name, size: 11, weight: .semibold, color: tint),
                    label(text, size: 11, weight: .semibold, color: tint, wrap: false),
                ], axis: .horizontal, spacing: 4, alignment: .centerY)
            row.translatesAutoresizingMaskIntoConstraints = false
            box.addSubview(row)
            NSLayoutConstraint.activate([
                row.topAnchor.constraint(equalTo: box.topAnchor, constant: 3),
                row.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -3),
                row.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 8),
                row.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -8),
            ])
            box.setContentHuggingPriority(.required, for: .horizontal)
            box.setContentCompressionResistancePriority(.required, for: .horizontal)
            return box
        }

        static func badge(_ status: ItemStatus) -> NSView {
            pill(text: status.label, symbol: statusSymbol(status), tint: color(status))
        }

        static func statusSymbol(_ s: ItemStatus) -> String {
            switch s {
            case .installed: return "checkmark.circle.fill"
            case .notInstalled: return "circle.dashed"
            case .needsRestart: return "arrow.clockwise.circle.fill"
            case .failed: return "exclamationmark.triangle.fill"
            case .notAvailable: return "minus.circle.fill"
            }
        }

        static func color(_ s: ItemStatus) -> NSColor {
            switch s {
            case .installed: return .systemGreen
            case .notInstalled: return .secondaryLabelColor
            case .needsRestart: return .systemOrange
            case .failed: return .systemRed
            case .notAvailable: return .tertiaryLabelColor
            }
        }

        /// A vertical page that scrolls; `content` spans the full viewport width with HIG 24pt margins.
        static func page(_ content: NSStackView) -> NSScrollView {
            let scroll = NSScrollView()
            scroll.hasVerticalScroller = true
            scroll.drawsBackground = false
            scroll.autohidesScrollers = true
            let clip = FlippedClipView()
            clip.drawsBackground = false
            scroll.contentView = clip
            content.translatesAutoresizingMaskIntoConstraints = false
            content.alignment = .width
            content.edgeInsets = NSEdgeInsets(top: 22, left: 24, bottom: 26, right: 24)
            scroll.documentView = content
            NSLayoutConstraint.activate([
                content.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
                content.trailingAnchor.constraint(equalTo: clip.trailingAnchor),
                content.topAnchor.constraint(equalTo: clip.topAnchor),
            ])
            return scroll
        }

        /// A monospaced, read-only text view inside a rounded card container.
        static func logView(height: CGFloat = 170) -> (NSScrollView, NSTextView) {
            let scroll = NSTextView.scrollableTextView()
            scroll.borderType = .noBorder
            scroll.drawsBackground = false
            scroll.wantsLayer = true
            scroll.layer?.cornerRadius = 8
            scroll.layer?.cornerCurve = .continuous
            guard let text = scroll.documentView as? NSTextView else { return (scroll, NSTextView()) }
            text.isEditable = false
            text.drawsBackground = true
            text.backgroundColor = NSColor.textBackgroundColor.withAlphaComponent(0.6)
            text.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            text.textColor = .textColor
            text.textContainerInset = NSSize(width: 10, height: 10)
            scroll.heightAnchor.constraint(equalToConstant: height).isActive = true
            return (scroll, text)
        }

        static func separator() -> NSBox {
            let b = NSBox()
            b.boxType = .separator
            return b
        }

        static func settingRow(title: String, subtitle: String? = nil, control: NSView) -> NSView {
            var left: [NSView] = [label(title, size: 13, weight: .medium)]
            if let subtitle { left.append(secondary(subtitle)) }
            return stack([stack(left, spacing: 2, alignment: .leading), spacer(), control], axis: .horizontal, spacing: 12)
        }

        static func alert(
            _ title: String, _ text: String, buttons: [String] = ["OK"], style: NSAlert.Style = .informational,
            in window: NSWindow?, _ done: ((Int) -> Void)? = nil
        ) {
            let a = NSAlert()
            a.messageText = title
            a.informativeText = text
            a.alertStyle = style
            for b in buttons { a.addButton(withTitle: b) }
            if let window {
                a.beginSheetModal(for: window) { r in
                    done?(r.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue)
                }
            } else {
                done?(a.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue)
            }
        }

        static func clear(_ stack: NSStackView) {
            for v in stack.arrangedSubviews {
                stack.removeArrangedSubview(v)
                v.removeFromSuperview()
            }
        }
    }

    final class FlippedClipView: NSClipView {
        override var isFlipped: Bool { true }
    }

    /// Follows a log file the root job appends to, and shows it live.
    final class LogTail {
        private var timer: Timer?
        private var offset: UInt64 = 0
        let path: String
        weak var view: NSTextView?

        init(path: String, view: NSTextView) {
            self.path = path
            self.view = view
            view.string = ""
        }

        func start() {
            timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.poll() }
        }

        func stop() {
            poll()
            timer?.invalidate()
            timer = nil
        }

        func poll() {
            guard let h = FileHandle(forReadingAtPath: path) else { return }
            defer { h.closeFile() }
            h.seek(toFileOffset: offset)
            let data = h.readDataToEndOfFile()
            guard !data.isEmpty, let view else { return }
            offset += UInt64(data.count)
            view.textStorage?.append(
                NSAttributedString(
                    string: String(decoding: data, as: UTF8.self),
                    attributes: [
                        .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
                        .foregroundColor: NSColor.textColor,
                    ]))
            view.scrollToEndOfDocument(nil)
        }
    }

    /// Runs work off the main thread and comes back to it.
    func background<T>(_ work: @escaping () -> T, then done: @escaping (T) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let r = work()
            DispatchQueue.main.async { done(r) }
        }
    }
#endif
