// SPDX-License-Identifier: GPL-2.0-only
//
// System Status: Apple HIG health cards reading live hardware/kext probes (ioreg, kmutil, system_profiler, pmset,
// nvram) with SF Symbols, status pills, privacy switch for SSID, and sanitized diagnostics export.
#if canImport(AppKit)
    import AppKit
    import HeliosCore

    final class StatusPage {
        unowned let app: AppDelegate
        let view: NSScrollView
        private let body = UI.stack([], spacing: 16, alignment: .width)
        private let cards = UI.stack([], spacing: 12, alignment: .width)
        private var showPrivate = false
        private var rows: [HealthRow] = []

        init(app: AppDelegate) {
            self.app = app
            view = UI.page(body)

            let copy = ActionButton.make("Copy Diagnostics", symbol: "doc.on.clipboard", prominent: true, controlSize: .small) {
                [weak self] in self?.copyDiagnostics()
            }
            let revealSwitch = ActionSwitch.make(on: false) { [weak self] on in
                self?.showPrivate = on
                self?.render()
            }
            let revealLabel = UI.label("Show Wi-Fi Name", size: 12, color: .secondaryLabelColor, wrap: false)
            let header = UI.stack(
                [
                    UI.stack(
                        [
                            UI.title("System Status"),
                            UI.secondary("Live hardware and driver telemetry read directly from macOS (read-only)."),
                        ], spacing: 4, alignment: .leading),
                    UI.spacer(),
                    revealLabel, revealSwitch, copy,
                ], axis: .horizontal, spacing: 10, alignment: .centerY)

            body.addArrangedSubview(header)
            body.addArrangedSubview(cards)
        }

        func refresh() {
            background(
                { () -> [HealthRow] in
                    let e = self.app.engine
                    return Health.rows(e.loadRelease().manifest, ctx: e.probes())
                },
                then: { rows in
                    self.rows = rows
                    self.render()
                })
        }

        private func symbolFor(_ id: String) -> String {
            switch id {
            case "boot": return "power.circle"
            case "wifi": return "wifi"
            case "bluetooth": return "dot.radiowaves.left.and.right"
            case "gpu": return "cpu"
            case "hdmi": return "display"
            case "brightness": return "sun.max"
            case "audio": return "speaker.wave.2"
            case "sleep": return "moon.zzz"
            default: return "checkmark.shield"
            }
        }

        private func render() {
            UI.clear(cards)
            for r in rows {
                let (pillText, pillSym, tint): (String, String, NSColor) =
                    switch r.ok {
                    case true?: ("Healthy", "checkmark.circle.fill", .systemGreen)
                    case false?: ("Attention", "exclamationmark.triangle.fill", .systemRed)
                    case nil: ("Info", "info.circle.fill", .secondaryLabelColor)
                    }
                let head = UI.stack(
                    [
                        UI.iconView(symbolFor(r.id), size: 16, weight: .semibold, color: tint),
                        UI.label(r.title, size: 14, weight: .semibold, wrap: false),
                        UI.spacer(),
                        UI.pill(text: pillText, symbol: pillSym, tint: tint),
                    ], axis: .horizontal, spacing: 8, alignment: .centerY)

                var lines: [NSView] = [head]
                for l in r.lines {
                    let value = l.result.isPrivate && !showPrivate ? "Hidden" : l.result.value
                    let valColor: NSColor = l.result.ok == false ? .systemRed : .labelColor
                    let keyLabel = UI.label(l.label, size: 12, color: .secondaryLabelColor, wrap: false)
                    keyLabel.widthAnchor.constraint(equalToConstant: 145).isActive = true
                    let valLabel = UI.label(value, size: 12, color: valColor, wrap: true, selectable: true)
                    lines.append(
                        UI.stack([keyLabel, valLabel], axis: .horizontal, spacing: 10, alignment: .firstBaseline))
                }
                cards.addArrangedSubview(UI.card(UI.stack(lines, spacing: 6, alignment: .width)))
            }
        }

        private func copyDiagnostics() {
            let version = app.appVersion
            background(
                { self.app.engine.diagnostics(appVersion: version) },
                then: { text in
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    UI.alert(
                        "Diagnostics Copied",
                        "Sanitized diagnostics are on the clipboard. MAC addresses, serial numbers, "
                            + "UUIDs, Wi-Fi names and local IP addresses were removed.", in: self.app.window)
                })
        }
    }
#endif
