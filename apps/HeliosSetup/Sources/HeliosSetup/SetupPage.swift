// SPDX-License-Identifier: GPL-2.0-only
//
// Setup: Apple HIG System Settings-style checklist with detected active drivers summary, grouped step rows,
// SF Symbols, tinted status pills, one-time-password Check/Install flow, and a live Activity Log card.
#if canImport(AppKit)
    import AppKit
    import HeliosCore

    final class SetupPage {
        unowned let app: AppDelegate
        let view: NSScrollView
        private let body = UI.stack([], spacing: 16, alignment: .width)
        private let banners = UI.stack([], spacing: 8, alignment: .width)
        private let rowsHost = UI.stack([], spacing: 12, alignment: .width)
        private let batchActions = UI.stack([], axis: .horizontal, spacing: 8)
        private let releaseLine = UI.secondary("")
        private let (logScroll, logText) = UI.logView(height: 180)
        private var tail: LogTail?
        private var overview: Overview?

        init(app: AppDelegate) {
            self.app = app
            view = UI.page(body)

            let choose = ActionButton.make("Choose Folder…", symbol: "folder", controlSize: .small) { [weak self] in
                self?.chooseRelease()
            }
            let header = UI.stack(
                [
                    UI.stack(
                        [
                            UI.title("Set Up This Mac"),
                            UI.secondary(
                                "Check and install components individually, or use Check All / Install All Missing "
                                    + "to set up everything in one pass and restart once. Administrator access is asked at most once per session."
                            ),
                        ], spacing: 4, alignment: .leading),
                    UI.stack([releaseLine, UI.spacer(), choose], axis: .horizontal, spacing: 10),
                ], spacing: 10, alignment: .width)

            let copy = ActionButton.make("Copy Log", symbol: "doc.on.doc", controlSize: .small) { [weak self] in
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(self?.logText.string ?? "", forType: .string)
            }
            let logHeader = UI.stack(
                [UI.sectionHeader("Activity Log"), UI.spacer(), copy], axis: .horizontal, spacing: 8)
            let logCard = UI.card(UI.stack([logHeader, logScroll], spacing: 10, alignment: .width))

            let sectionBar = UI.stack(
                [UI.sectionHeader("Components"), UI.spacer(), batchActions], axis: .horizontal, spacing: 8, alignment: .centerY)
            body.addArrangedSubview(header)
            body.addArrangedSubview(banners)
            body.addArrangedSubview(sectionBar)
            body.addArrangedSubview(rowsHost)
            body.addArrangedSubview(logCard)
        }

        // MARK: refresh

        func refresh() {
            background(
                { self.app.engine.overview() },
                then: { o in
                    self.overview = o
                    self.app.updateMachineFooter(build: o.build, bootSource: o.bootSource)
                    self.render(o)
                })
        }

        private func render(_ o: Overview) {
            let rel = o.release
            releaseLine.stringValue =
                rel.dir.map { "Release \(rel.manifest.release?.tag ?? "?") · \($0) (\(rel.source.rawValue))" }
                ?? "No release folder selected (checklist is read-only)"
            UI.clear(banners)
            renderBanners(o)
            renderBatchActions(o)
            UI.clear(rowsHost)
            let rowViews = o.items.map { item in row(item, o.statuses[item.id] ?? .notInstalled, o) }
            if !rowViews.isEmpty { rowsHost.addArrangedSubview(UI.groupedList(rowViews, rowPadding: 14)) }
        }

        private func renderBatchActions(_ o: Overview) {
            UI.clear(batchActions)
            let missing = app.engine.missingItems()
            guard o.release.canAct, !missing.isEmpty else { return }
            let checkAll = ActionButton.make(
                "Check All Missing (\(missing.count))", symbol: "checkmark.circle", controlSize: .small
            ) {
                [weak self] in self?.runBatch(missing, action: "check")
            }
            let installAll = ActionButton.make(
                "Install All Missing (\(missing.count))", symbol: "arrow.down.circle.fill", prominent: true, controlSize: .small
            ) { [weak self] in self?.confirmInstallAll(missing) }
            checkAll.isEnabled = !app.busy
            installAll.isEnabled = !app.busy
            batchActions.addArrangedSubview(checkAll)
            batchActions.addArrangedSubview(installAll)
        }

        private func renderBanners(_ o: Overview) {
            if let p = o.release.problem {
                banners.addArrangedSubview(UI.callout(symbol: "exclamationmark.triangle.fill", message: p, tint: .systemOrange))
            }
            if let p = o.stateProblem {
                banners.addArrangedSubview(UI.callout(symbol: "xmark.octagon.fill", message: p, tint: .systemRed))
            }
            for (name, ok) in o.scripts where !ok {
                banners.addArrangedSubview(
                    UI.callout(
                        symbol: "xmark.octagon.fill",
                        message: "\(name) inside this app does not match the selected release folder.",
                        tint: .systemRed))
            }
            if !o.detectedDrivers.isEmpty {
                banners.addArrangedSubview(
                    UI.callout(
                        symbol: "checkmark.seal.fill",
                        title: "Active on this Mac",
                        message: o.detectedDrivers.joined(separator: "  ·  "),
                        tint: .systemGreen))
            }
            if let r = o.restartPending {
                let b = ActionButton.make("Restart Now", symbol: "arrow.clockwise", prominent: true, controlSize: .small) {
                    [weak self] in self?.app.restartNow()
                }
                banners.addArrangedSubview(
                    UI.callout(
                        symbol: "arrow.clockwise.circle.fill", title: "Restart Pending", message: r,
                        tint: .systemOrange, trailing: b))
            }
            if o.bootSource == "usb" {
                banners.addArrangedSubview(
                    UI.callout(
                        symbol: "externaldrive.fill",
                        message: "Started from USB. Install OpenCore to the internal disk to boot without the stick.",
                        tint: .systemBlue))
            }
            if !app.runsFromApplications {
                let b = ActionButton.make("Copy to Applications", prominent: true, controlSize: .small) { [weak self] in
                    self?.app.copyToApplications()
                }
                banners.addArrangedSubview(
                    UI.callout(
                        symbol: "app.badge.checkmark",
                        title: "Move to Applications",
                        message: "Copy Helios 300 Setup to /Applications so it can resume automatically after restarts.",
                        tint: .controlAccentColor, trailing: b))
            }
            if let n = o.next, o.restartPending == nil {
                banners.addArrangedSubview(
                    UI.callout(
                        symbol: "arrow.right.circle.fill",
                        title: "Recommended Next Step",
                        message: n.title,
                        tint: .controlAccentColor))
            }
        }

        private func stepSymbol(_ id: String) -> String {
            switch id {
            case "opencore": return "internaldrive"
            case "gpu-fb": return "display"
            case "gpu-metal": return "sparkles"
            case "gpu-accel": return "cpu"
            case "audio-applehda", "audio-voodoohda": return "speaker.wave.2"
            case "sleep": return "moon.zzz"
            default: return "puzzlepiece.extension"
            }
        }

        private func row(_ item: SetupItem, _ status: ItemStatus, _ o: Overview) -> NSView {
            let canAct = o.release.canAct && !app.busy && !(status.isNotAvailable)
            let checked =
                DryRunRule.check(
                    item, user: app.store.loadUser(), boot: o.boot,
                    manifestSha256: o.release.sha256 ?? "", now: Date()) == .allowed

            let check = ActionButton.make("Check", controlSize: .small) { [weak self] in self?.run(item, "check") }
            let isRecommended = o.next?.id == item.id
            let primary = ActionButton.make(
                primaryTitle(item, status), prominent: checked && status != .installed, controlSize: .small
            ) { [weak self] in self?.confirmInstall(item) }
            let undo = ActionButton.make("Undo", destructive: true, controlSize: .small) { [weak self] in
                self?.confirmUndo(item)
            }
            check.isEnabled = canAct && item.command("check") != nil
            primary.isEnabled = canAct && checked && status != .installed && item.command("install") != nil
            primary.keyEquivalent = isRecommended && primary.isEnabled ? "\r" : ""
            undo.isEnabled =
                o.release.canAct && !app.busy && item.command("revert") != nil
                && (status == .installed || status.isFailed || status.label == "Needs restart")
            primary.toolTip = checked ? nil : "Run Check first to verify this step before installing"

            var buttons: [NSView] = [check, primary, undo]
            if (item.command("install") ?? "").hasPrefix("helios-setup efi") {
                buttons.insert(
                    ActionButton.make("EFI Folder…", controlSize: .small) { [weak self] in self?.chooseEFI() }, at: 0)
            }

            let iconColor: NSColor = status == .installed ? .systemGreen : .controlAccentColor
            let icon = UI.iconView(stepSymbol(item.id), size: 18, weight: .medium, color: iconColor)
            icon.widthAnchor.constraint(equalToConstant: 24).isActive = true

            let titleRow = UI.stack(
                [UI.label(item.title, size: 13.5, weight: .semibold, wrap: false), UI.badge(status)],
                axis: .horizontal, spacing: 8, alignment: .centerY)
            var detailLines: [NSView] = [titleRow, UI.secondary(item.what)]
            if !status.detail.isEmpty {
                detailLines.append(UI.label(status.detail, size: 11.5, weight: .medium, color: UI.color(status)))
            }
            if !item.needs.isEmpty {
                detailLines.append(
                    UI.label("Requires: " + item.needs.joined(separator: "; "), size: 11, color: .tertiaryLabelColor))
            }
            if item.reboot {
                detailLines.append(UI.label("Requires a restart after Install or Undo.", size: 11, color: .tertiaryLabelColor))
            }
            let textCol = UI.stack(detailLines, spacing: 4, alignment: .leading)
            let buttonCol = UI.stack(buttons, axis: .horizontal, spacing: 6, alignment: .centerY)
            buttonCol.setContentHuggingPriority(.required, for: .horizontal)
            buttonCol.setContentCompressionResistancePriority(.required, for: .horizontal)

            return UI.stack([icon, textCol, UI.spacer(), buttonCol], axis: .horizontal, spacing: 12, alignment: .top)
        }

        private func primaryTitle(_ item: SetupItem, _ status: ItemStatus) -> String {
            if (item.command("install") ?? "").hasPrefix("sudo ") { return status == .installed ? "Enabled" : "Enable" }
            return status == .installed ? "Installed" : "Install"
        }

        // MARK: actions

        private func confirmInstall(_ item: SetupItem) {
            let restart = item.reboot ? " You can install additional components before restarting." : ""
            UI.alert(
                "Install \(item.title)?", "The dry run passed and its output is in the Activity Log.\(restart)",
                buttons: ["Install", "Cancel"], in: app.window
            ) { [weak self] c in
                if c == 0 { self?.run(item, "install") }
            }
        }

        private func confirmInstallAll(_ items: [SetupItem]) {
            let names = items.map { "• \($0.title)" }.joined(separator: "\n")
            UI.alert(
                "Install \(items.count) Missing Component(s)?",
                "Each component will be checked and installed in order:\n\n\(names)\n\n"
                    + "Administrator access is requested at most once for this session.",
                buttons: ["Install All", "Cancel"], in: app.window
            ) { [weak self] c in
                if c == 0 { self?.runBatch(items, action: "install") }
            }
        }

        private func runBatch(_ items: [SetupItem], action: String) {
            guard !items.isEmpty, app.beginWork(in: "batch \(action)") else { return }
            let log = logPath("batch", action)
            try? LocalFileSystem().write(Data(), to: log)
            let t = LogTail(path: log, view: logText)
            tail = t
            t.start()
            refreshButtonsOnly()
            let ids = items.map(\.id)
            let needsRestart = action == "install" && items.contains(where: \.reboot)
            background(
                { () -> Result<[(id: String, status: Int32)], Error> in
                    Result { try self.app.engine.performBatch(ids, action, output: log) }
                },
                then: { result in
                    t.stop()
                    self.app.endWork()
                    switch result {
                    case .failure(let e):
                        UI.alert("Batch \(action) did not finish", "\(e)", in: self.app.window)
                    case .success(let outcomes):
                        if let bad = outcomes.first(where: { $0.status != 0 }) {
                            UI.alert(
                                "Stopped at \(bad.id) (exit \(bad.status))",
                                "Review the Activity Log for details.", style: .warning, in: self.app.window)
                        } else if needsRestart {
                            self.app.offerRestart("Installed \(outcomes.count) component(s). Restart to load them.")
                        }
                    }
                    self.app.refreshAll()
                })
        }

        private func confirmUndo(_ item: SetupItem) {
            let note = item.undoNote.map { "\n\n\($0)." } ?? ""
            UI.alert(
                "Undo \(item.title)?", "This reverts the changes made by this step.\(note)", buttons: ["Undo", "Cancel"],
                style: .warning, in: app.window
            ) { [weak self] c in
                if c == 0 { self?.run(item, "revert") }
            }
        }

        func run(_ item: SetupItem, _ action: String) {
            guard app.beginWork(in: "this step") else { return }
            let log = logPath(item.id, action)
            try? LocalFileSystem().write(Data(), to: log)
            let t = LogTail(path: log, view: logText)
            tail = t
            t.start()
            refreshButtonsOnly()
            background(
                { () -> Result<Int32, Error> in
                    Result { try self.app.engine.perform(item.id, action, output: log) }
                },
                then: { result in
                    t.stop()
                    self.app.endWork()
                    self.finished(item, action, result)
                    self.app.refreshAll()
                })
        }

        private func finished(_ item: SetupItem, _ action: String, _ result: Result<Int32, Error>) {
            switch result {
            case .failure(let e):
                UI.alert("\(item.title): \(action) did not run", "\(e)", in: app.window)
            case .success(let rc) where rc != 0:
                UI.alert(
                    "\(item.title): \(action) failed (exit \(rc))",
                    "Review the Activity Log for details. Nothing after the error was changed.",
                    style: .warning, in: app.window)
            case .success where (action == "install" || action == "revert") && item.reboot:
                app.offerRestart(
                    "\(item.title) was \(action == "install" ? "installed" : "undone"). Restart to apply it.")
            default:
                break
            }
        }

        private func refreshButtonsOnly() {
            if let o = overview { render(o) }
        }

        private func logPath(_ id: String, _ action: String) -> String {
            let f = DateFormatter()
            f.dateFormat = "yyyyMMdd-HHmmss"
            return (StatePaths.logs(home: NSHomeDirectory()) as NSString)
                .appendingPathComponent("\(id)-\(action)-\(f.string(from: Date())).log")
        }

        private func chooseRelease() {
            let p = NSOpenPanel()
            p.canChooseDirectories = true
            p.canChooseFiles = false
            p.message = "Choose the folder containing manifest.json and release files"
            if p.runModal() == .OK, let url = p.url {
                app.engine.setReleaseDir(url.path)
                app.refreshAll()
            }
        }

        private func chooseEFI() {
            let p = NSOpenPanel()
            p.canChooseDirectories = true
            p.canChooseFiles = false
            p.message = "Choose the OpenCore EFI folder (containing BOOT and OC)"
            if p.runModal() == .OK, let url = p.url {
                app.engine.setEFISource(url.path)
                refresh()
            }
        }
    }

    extension ItemStatus {
        var isNotAvailable: Bool { if case .notAvailable = self { return true } else { return false } }
        var isFailed: Bool { if case .failed = self { return true } else { return false } }
    }
#endif
