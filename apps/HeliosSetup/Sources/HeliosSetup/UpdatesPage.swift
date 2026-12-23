// SPDX-License-Identifier: GPL-2.0-only
//
// Updates: Apple HIG software-update layout with detected-installation summary, release notes card,
// System Settings-style preference switches, Dortania third-party kext checker, rollback card and Activity Log.
#if canImport(AppKit)
    import AppKit
    import HeliosCore

    final class UpdatesPage {
        unowned let app: AppDelegate
        let view: NSScrollView
        private let body = UI.stack([], spacing: 16, alignment: .width)
        private let installedTitle = UI.label("Checking installed version…", size: 14, weight: .semibold)
        private let installedSub = UI.secondary("")
        private let stateLine = UI.secondary("Click Check Now to query GitHub releases.")
        private let (notesScroll, notes) = UI.logView(height: 200)
        private let planLine = UI.label("", size: 12, color: .secondaryLabelColor)
        private let actions = UI.stack([], axis: .horizontal, spacing: 8)
        private let thirdParty = UI.stack([], spacing: 8, alignment: .width)
        private let (logScroll, logText) = UI.logView(height: 140)
        private var offer: UpdateOffer?
        private var staged: StagedRelease?

        init(app: AppDelegate) {
            self.app = app
            view = UI.page(body)
            let u = app.store.loadUser()

            let check = ActionButton.make("Check Now", symbol: "arrow.triangle.2.circlepath", prominent: true) { [weak self] in
                self?.checkNow()
            }
            let statusHead = UI.stack(
                [
                    UI.iconView("shippingbox.fill", size: 22, weight: .medium, color: .controlAccentColor),
                    UI.stack([installedTitle, installedSub], spacing: 2, alignment: .leading),
                    UI.spacer(),
                    check,
                ], axis: .horizontal, spacing: 12, alignment: .centerY)
            let statusCard = UI.card(UI.stack([statusHead, stateLine], spacing: 10, alignment: .width))

            let notesCard = UI.card(
                UI.stack(
                    [UI.sectionHeader("Release Notes & Plan"), notesScroll, planLine, actions],
                    spacing: 10, alignment: .width))

            let preSwitch = ActionSwitch.make(on: u.includePrereleases ?? true) { [weak self] on in
                self?.editUser { $0.includePrereleases = on }
            }
            let dailySwitch = ActionSwitch.make(on: u.dailyUpdateCheck) { [weak self] on in
                self?.setDaily(on)
            }
            let tpSwitch = ActionSwitch.make(on: u.thirdPartyUpdates) { [weak self] on in
                self?.editUser { $0.thirdPartyUpdates = on }
                self?.renderThirdParty([])
            }
            let prefsCard = UI.groupedList([
                UI.settingRow(
                    title: "Include pre-releases",
                    subtitle: "Offer pre-release test builds from GitHub Releases", control: preSwitch),
                UI.settingRow(
                    title: "Check automatically once a day",
                    subtitle: "Shows a notification only; never installs without your click", control: dailySwitch),
                UI.settingRow(
                    title: "Check Dortania third-party kexts",
                    subtitle: "Lilu, WhateverGreen, AppleALC, VirtualSMC, VoodooPS2, BlueToolFixup…", control: tpSwitch),
            ])

            let rollbackBtn = ActionButton.make("Roll Back Last Update", symbol: "arrow.uturn.backward", destructive: true) {
                [weak self] in self?.confirmRollback()
            }
            let rollbackCard = UI.card(
                UI.settingRow(
                    title: "Restore previous kexts and config.plist",
                    subtitle: "Reverts the last applied update unit. Safe mode (Shift+Enter in OpenCore) is also available.",
                    control: rollbackBtn))

            let logCard = UI.card(UI.stack([UI.sectionHeader("Activity Log"), logScroll], spacing: 10, alignment: .width))

            body.addArrangedSubview(
                UI.stack(
                    [UI.title("Software Update"), UI.secondary("Signed, verified updates with automatic per-unit rollback.")],
                    spacing: 4, alignment: .leading))
            body.addArrangedSubview(statusCard)
            body.addArrangedSubview(notesCard)
            body.addArrangedSubview(UI.sectionHeader("Preferences"))
            body.addArrangedSubview(prefsCard)
            body.addArrangedSubview(thirdParty)
            body.addArrangedSubview(UI.sectionHeader("Recovery"))
            body.addArrangedSubview(rollbackCard)
            body.addArrangedSubview(logCard)
        }

        private func editUser(_ change: (inout UserState) -> Void) {
            var u = app.store.loadUser()
            change(&u)
            try? app.store.saveUser(u)
        }

        func refresh() {
            background(
                { () -> (SystemState, LoadedRelease, [String]) in
                    let s = self.app.store.loadSystem()
                    let rel = self.app.engine.loadRelease()
                    let drivers = self.app.engine.detectedDrivers(rel.manifest, ctx: self.app.engine.probes())
                    return (s, rel, drivers)
                },
                then: { s, rel, drivers in
                    if let i = s.installed {
                        self.installedTitle.stringValue =
                            "macos_helios300 \(i.tag)\(i.preRelease ? " (Pre-release)" : "")"
                        self.installedSub.stringValue =
                            "Recorded installation · manifest \(i.manifestSha256.prefix(16))…"
                    } else if let tag = rel.manifest.release?.tag, !drivers.isEmpty {
                        self.installedTitle.stringValue = "macos_helios300 \(tag) (Detected)"
                        self.installedSub.stringValue = "Active on this Mac: \(drivers.joined(separator: ", "))"
                    } else if !drivers.isEmpty {
                        self.installedTitle.stringValue = "Helios 300 Drivers Detected"
                        self.installedSub.stringValue = drivers.joined(separator: ", ")
                    } else {
                        self.installedTitle.stringValue = "No Release Recorded Yet"
                        self.installedSub.stringValue = "Choose a release folder or run a setup step to record a baseline."
                    }
                    if let p = s.pending {
                        self.stateLine.stringValue =
                            "Update \(p.tag) is partially applied (\(p.applied.count) unit(s) done): click Check Now to continue."
                    }
                    self.renderActions()
                })
        }

        // MARK: check / download / apply

        func checkNow(then: (() -> Void)? = nil) {
            stateLine.stringValue = "Checking GitHub releases…"
            let pre = app.store.loadUser().includePrereleases
            background(
                { Result { try self.app.engine.checkForUpdates(includePrereleases: pre) } },
                then: { r in
                    switch r {
                    case .success(let o?):
                        self.offer = o
                        self.notes.string = o.changelog
                        self.stateLine.stringValue =
                            "\(o.candidate.tag) is available\(o.candidate.preRelease ? " (pre-release)" : "")."
                        self.planLine.stringValue =
                            "Plan: "
                            + o.plan.batches.enumerated().map { n, b in
                                "\(n + 1). \(b.map(\.title).joined(separator: ", "))\(b.contains(where: \.requiresRestart) ? " (restart)" : "")"
                            }.joined(separator: "   ")
                    case .success(nil):
                        self.offer = nil
                        self.notes.string = ""
                        self.stateLine.stringValue = "Your Mac is up to date."
                        self.planLine.stringValue = ""
                    case .failure(let e):
                        self.stateLine.stringValue = "Could not check: \(e)"
                    }
                    self.renderActions()
                    if self.app.store.loadUser().thirdPartyUpdates { self.checkThirdParty() }
                    then?()
                })
        }

        func resumeUpdate() {
            checkNow { [weak self] in
                guard let self, let o = self.offer else { return }
                UI.alert(
                    "Continue Updating to \(o.candidate.tag)?",
                    "The previous part has been applied. Click Continue to install the next part.",
                    buttons: ["Continue", "Later"], in: self.app.window
                ) { [weak self] c in
                    if c == 0 { self?.apply(all: true) }
                }
            }
        }

        private func renderActions() {
            UI.clear(actions)
            guard let o = offer else { return }
            actions.addArrangedSubview(
                ActionButton.make("Install Next Step", prominent: true) { [weak self] in self?.apply(all: false) })
            actions.addArrangedSubview(
                ActionButton.make("Update All") { [weak self] in self?.apply(all: true) })
            actions.addArrangedSubview(
                ActionButton.make("Remind Tomorrow") { [weak self] in
                    self?.editUser { $0.remindLaterUntil = Date().addingTimeInterval(86_400) }
                    self?.stateLine.stringValue = "Reminder set for tomorrow."
                })
            actions.addArrangedSubview(
                ActionButton.make("Skip Version") { [weak self] in
                    self?.editUser { $0.skippedTag = o.candidate.tag }
                    self?.offer = nil
                    self?.renderActions()
                })
        }

        private func apply(all: Bool) {
            guard let o = offer, app.beginWork(in: "the update") else { return }
            let log = logFile("update")
            let t = LogTail(path: log, view: logText)
            t.start()
            stateLine.stringValue = "Downloading and verifying \(o.candidate.tag)…"
            let appliedBefore = Set(app.store.loadSystem().pending?.applied ?? [])
            background(
                { () -> Result<Int32, Error> in
                    Result {
                        let s = try self.staged.flatMap { $0.manifest == o.manifest ? $0 : nil } ?? self.app.engine.download(o)
                        self.staged = s
                        return try self.app.engine.applyNextUpdate(s, baseline: o.baseline, output: log)
                    }
                },
                then: { r in
                    t.stop()
                    self.app.endWork()
                    switch r {
                    case .success(0):
                        self.finishedApply(o, all: all, appliedBefore: appliedBefore)
                    case .success(let rc):
                        self.stateLine.stringValue =
                            "Update stopped (exit \(rc)). See Activity Log; applied changes can be rolled back."
                        UI.alert(
                            "Update Stopped", "Exit \(rc). Review the Activity Log for details.", style: .warning,
                            in: self.app.window)
                    case .failure(let e):
                        self.stateLine.stringValue = "\(e)"
                        UI.alert("Update Did Not Run", "\(e)", style: .warning, in: self.app.window)
                    }
                    self.app.refreshAll()
                })
        }

        private func finishedApply(_ o: UpdateOffer, all: Bool, appliedBefore: Set<String>) {
            let pending = app.store.loadSystem().pending
            editUser { $0.resumeAfterLogin = all && pending != nil }
            if pending == nil { stateLine.stringValue = "\(o.candidate.tag) is installed." }
            let applied = Set(pending?.applied ?? o.plan.units.map(\.id)).subtracting(appliedBefore)
            let units = o.plan.units.filter { applied.contains($0.id) }
            if units.contains(where: \.requiresRestart) {
                let next = pending != nil && all ? " After restarting, the app will prompt to continue." : ""
                app.offerRestart("Part of \(o.candidate.tag) was applied; restart to load it.\(next)")
            } else if units.contains(where: { $0.kind == .app }) {
                UI.alert(
                    "App Updated", "Reopen Helios 300 Setup to use the new version.", buttons: ["Reopen Now", "Later"],
                    in: app.window
                ) { [weak self] c in
                    if c == 0, self?.app.engine.relaunch() == true { NSApp.terminate(nil) }
                }
            }
        }

        private func confirmRollback() {
            guard let last = app.store.loadSystem().rollbacks.last else {
                UI.alert("Nothing to Roll Back", "No update has been applied by this app yet.", in: app.window)
                return
            }
            UI.alert(
                "Roll Back \(last.unit)?",
                "Restores the files replaced by \(last.toTag) (applied \(last.date)). A restart follows.",
                buttons: ["Roll Back", "Cancel"], style: .warning, in: app.window
            ) { [weak self] c in
                guard c == 0, let self, self.app.beginWork(in: "the rollback") else { return }
                let log = self.logFile("rollback")
                let t = LogTail(path: log, view: self.logText)
                t.start()
                background(
                    { Result { try self.app.engine.rollbackLast(output: log) } },
                    then: { r in
                        t.stop()
                        self.app.endWork()
                        switch r {
                        case .success(0): self.app.offerRestart("Rolled back \(last.unit).")
                        case .success(let rc):
                            UI.alert(
                                "Rollback Stopped", "Exit \(rc). Review the Activity Log.", style: .warning, in: self.app.window)
                        case .failure(let e):
                            UI.alert("Rollback Did Not Run", "\(e)", style: .warning, in: self.app.window)
                        }
                        self.app.refreshAll()
                    })
            }
        }

        private func setDaily(_ on: Bool) {
            editUser { $0.dailyUpdateCheck = on }
            if on {
                app.requestNotifications { _ in }
                let exe = Bundle.main.executablePath ?? ""
                try? app.agents.install(.updateCheck(appExecutable: exe), load: true)
            } else {
                app.agents.remove(LaunchAgent.updateLabel)
            }
        }

        // MARK: third-party kexts

        private func checkThirdParty() {
            let m = app.engine.loadRelease().manifest
            background(
                { Result { try self.app.engine.thirdPartyUpdates(m) } },
                then: { r in
                    if case .success(let ups) = r { self.renderThirdParty(ups) }
                })
        }

        private func renderThirdParty(_ ups: [ThirdPartyUpdate]) {
            UI.clear(thirdParty)
            guard app.store.loadUser().thirdPartyUpdates else { return }
            if ups.isEmpty {
                thirdParty.addArrangedSubview(
                    UI.callout(symbol: "checkmark.circle.fill", message: "Third-party kexts are up to date.", tint: .systemGreen))
                return
            }
            let rows = ups.map { u in
                let b = ActionButton.make("Update", prominent: true, controlSize: .small) { [weak self] in
                    self?.applyThirdParty(u)
                }
                return UI.settingRow(
                    title: u.product, subtitle: "\(u.installed ?? "?") → \(u.available)", control: b)
            }
            thirdParty.addArrangedSubview(UI.groupedList(rows))
        }

        private func applyThirdParty(_ u: ThirdPartyUpdate) {
            guard app.beginWork(in: "the kext update") else { return }
            let log = logFile("third-party")
            let t = LogTail(path: log, view: logText)
            t.start()
            background(
                { Result { try self.app.engine.applyThirdParty(u, output: log) } },
                then: { r in
                    t.stop()
                    self.app.endWork()
                    switch r {
                    case .success(0): self.app.offerRestart("\(u.product) \(u.available) was installed to the EFI partition.")
                    case .success(let rc):
                        UI.alert(
                            "\(u.product): Update Stopped", "Exit \(rc). Review the Activity Log.", style: .warning,
                            in: self.app.window)
                    case .failure(let e):
                        UI.alert("\(u.product): Update Did Not Run", "\(e)", style: .warning, in: self.app.window)
                    }
                    self.app.refreshAll()
                })
        }

        private func logFile(_ what: String) -> String {
            let p = (StatePaths.logs(home: NSHomeDirectory()) as NSString).appendingPathComponent(
                "\(what)-\(Int(Date().timeIntervalSince1970)).log")
            try? LocalFileSystem().write(Data(), to: p)
            return p
        }
    }
#endif
