// SPDX-License-Identifier: GPL-2.0-only
//
// GPU Apps: Apple HIG app-offload manager with native app icons, NSSwitch toggles, and one-shot launch on GTX 1060.
#if canImport(AppKit)
    import AppKit
    import HeliosCore

    final class GPUAppsPage: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        unowned let app: AppDelegate
        let view: NSScrollView
        private let body = UI.stack([], spacing: 16, alignment: .width)
        private let table = NSTableView()
        private let bannerHost = UI.stack([], spacing: 8, alignment: .width)
        private var apps: [(AppEntry, GPUApps.Decision)] = []
        private var withLog = false

        static let explanation =
            "Selected apps render on the GTX 1060 and present frames through the Intel HD 630 display output. "
            + "System UI processes always remain on the HD 630. Changes apply the next time an app launches."

        init(app: AppDelegate) {
            self.app = app
            view = UI.page(body)
            super.init()

            let appCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("app"))
            appCol.title = "Application"
            appCol.width = 460
            let useCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("use"))
            useCol.title = "GTX 1060"
            useCol.width = 90

            table.addTableColumn(appCol)
            table.addTableColumn(useCol)
            table.style = .inset
            table.rowHeight = 40
            table.usesAlternatingRowBackgroundColors = true
            table.dataSource = self
            table.delegate = self

            let scroll = NSScrollView()
            scroll.documentView = table
            scroll.hasVerticalScroller = true
            scroll.drawsBackground = false
            scroll.heightAnchor.constraint(equalToConstant: 360).isActive = true

            let runOnce = ActionButton.make("Run Selected Once on GTX 1060", symbol: "play.fill", prominent: true) {
                [weak self] in self?.runSelected()
            }
            let logSwitch = ActionSwitch.make(on: false) { [weak self] on in self?.withLog = on }
            let footer = UI.stack(
                [
                    runOnce, UI.spacer(), UI.label("Capture plugin log", size: 12, color: .secondaryLabelColor, wrap: false),
                    logSwitch,
                ],
                axis: .horizontal, spacing: 10, alignment: .centerY)

            body.addArrangedSubview(
                UI.stack(
                    [UI.title("GPU Apps"), UI.secondary(Self.explanation)],
                    spacing: 4, alignment: .leading))
            body.addArrangedSubview(bannerHost)
            body.addArrangedSubview(UI.card(scroll, padding: NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)))
            body.addArrangedSubview(footer)
        }

        func refresh() {
            background(
                { self.app.engine.gpuApps() },
                then: { r in
                    self.apps = r.apps
                    UI.clear(self.bannerHost)
                    if r.listPresent {
                        self.bannerHost.addArrangedSubview(
                            UI.callout(
                                symbol: "checkmark.circle.fill",
                                message: "Per-app allow list is active at /Library/GPUBundles/nvmtl-allow.txt.",
                                tint: .systemGreen))
                    } else {
                        self.bannerHost.addArrangedSubview(
                            UI.callout(
                                symbol: "info.circle.fill",
                                title: "Metal Userspace Not Installed",
                                message:
                                    "Install “Metal plugin, translator and NVK” in Setup first to enable per-app GPU selection.",
                                tint: .systemOrange))
                    }
                    self.table.reloadData()
                })
        }

        func numberOfRows(in tableView: NSTableView) -> Int { apps.count }

        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            let (entry, decision) = apps[row]
            if column?.identifier.rawValue == "use" {
                let sw = ActionSwitch.make(on: decision == .allowed) { [weak self] on in self?.set(entry, on) }
                sw.isEnabled = decision != .denied
                sw.toolTip = decision == .denied ? "System process pinned to Intel HD 630" : nil
                let wrap = NSView()
                sw.translatesAutoresizingMaskIntoConstraints = false
                wrap.addSubview(sw)
                NSLayoutConstraint.activate([
                    sw.centerXAnchor.constraint(equalTo: wrap.centerXAnchor),
                    sw.centerYAnchor.constraint(equalTo: wrap.centerYAnchor),
                ])
                return wrap
            }
            let icon = NSImageView()
            icon.image = NSWorkspace.shared.icon(forFile: entry.path)
            icon.imageScaling = .scaleProportionallyDown
            icon.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                icon.widthAnchor.constraint(equalToConstant: 24),
                icon.heightAnchor.constraint(equalToConstant: 24),
            ])
            let name = UI.label(entry.name, size: 13, weight: .medium, wrap: false)
            let sub = UI.label(
                decision == .denied ? "\(entry.executable) · System UI (HD 630 only)" : entry.executable,
                size: 11, color: .secondaryLabelColor, wrap: false)
            let textCol = UI.stack([name, sub], spacing: 1, alignment: .leading)
            return UI.stack([icon, textCol], axis: .horizontal, spacing: 10, alignment: .centerY)
        }

        private func set(_ entry: AppEntry, _ on: Bool) {
            guard app.beginWork(in: "this change") else {
                refresh()
                return
            }
            background(
                { Result { try self.app.engine.setGPU(entry, use: on) } },
                then: { r in
                    self.app.endWork()
                    if case .failure(let e) = r { UI.alert("Not Changed", "\(e)", in: self.app.window) }
                    self.refresh()
                })
        }

        private func runSelected() {
            guard table.selectedRow >= 0, table.selectedRow < apps.count else {
                UI.alert("No App Selected", "Select an application in the list first.", in: app.window)
                return
            }
            let entry = apps[table.selectedRow].0
            let log = withLog
            DispatchQueue.global().async {
                _ = try? self.app.engine.runOnGPU(entry, withLog: log, output: "/dev/null")
            }
            if log {
                UI.alert(
                    "Launched on GTX 1060",
                    "\(entry.name) started with GTX 1060 offload enabled.\nLog: /tmp/nvmtl-\(entry.executable).log",
                    in: app.window)
            }
        }
    }
#endif
