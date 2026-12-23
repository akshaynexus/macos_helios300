// SPDX-License-Identifier: GPL-2.0-only
//
// The app: native macOS sidebar + unified toolbar window following Apple HIG (System Settings / Utilities pattern).
// Four sections (Setup, System Status, GPU Apps, Updates) and a Help sheet, all backed by HeliosCore's Engine.
//   --resume             started by the resume LaunchAgent after "Restart now"
//   --background-check   started daily by the update LaunchAgent: checks, posts a notification, quits.
#if canImport(AppKit)
    import AppKit
    import HeliosCore
    import UserNotifications

    private enum NavSection: Int, CaseIterable {
        case setup = 0
        case status = 1
        case gpu = 2
        case updates = 3

        var title: String {
            switch self {
            case .setup: return "Setup"
            case .status: return "System Status"
            case .gpu: return "GPU Apps"
            case .updates: return "Updates"
            }
        }

        var symbol: String {
            switch self {
            case .setup: return "checklist"
            case .status: return "heart.text.square"
            case .gpu: return "cpu"
            case .updates: return "arrow.triangle.2.circlepath"
            }
        }
    }

    final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate,
        NSToolbarDelegate, NSTableViewDataSource, NSTableViewDelegate
    {
        var window: NSWindow?
        private let sidebarTable = NSTableView()
        private let detailContainer = NSView()
        private let footerLine = UI.label("", size: 11, color: .secondaryLabelColor, wrap: false)
        private let busySpinner = NSProgressIndicator()
        private var currentSection: NavSection = .setup
        private var sectionViews: [NavSection: NSView] = [:]

        var setup: SetupPage?
        var status: StatusPage?
        var gpu: GPUAppsPage?
        var updates: UpdatesPage?
        /// One job at a time across every page (the root side holds a lock too; this one says so before the prompt).
        private(set) var busy = false
        /// Created once, on the main thread, before any page uses it from a background queue.
        let engine = Engine(env: .live(gui: true, executable: Bundle.main.executablePath ?? CommandLine.arguments[0]))

        var appVersion: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev" }
        var bundleId: String { Bundle.main.bundleIdentifier ?? "org.helios300.setup" }
        var agents: AgentManager {
            AgentManager(fs: LocalFileSystem(), runner: ProcessRunner(), home: NSHomeDirectory(), uid: getuid())
        }

        func applicationDidFinishLaunching(_ note: Notification) {
            UNUserNotificationCenter.current().delegate = self
            if CommandLine.arguments.contains("--background-check") {
                NSApp.setActivationPolicy(.accessory)
                backgroundCheck()
                return
            }
            NSApp.setActivationPolicy(.regular)
            agents.remove(LaunchAgent.resumeLabel)
            buildMenu()
            buildWindow()
            if store.loadSystem().pending != nil { selectSection(.updates) }
            NSApp.activate(ignoringOtherApps: true)
            if engine.shouldResumeUpdate(arguments: CommandLine.arguments) { updates?.resumeUpdate() }
        }

        func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }

        func applicationWillTerminate(_ note: Notification) {
            (engine.env.privileged as? SessionPrivilegedRunner)?.shutdown()
        }

        var store: StateStore { engine.env.store }

        // MARK: window & HIG chrome

        func buildWindow() {
            let w = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 960, height: 720),
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                backing: .buffered, defer: false)
            w.title = NavSection.setup.title
            w.subtitle = "Helios 300 Setup \(appVersion)"
            w.titlebarAppearsTransparent = false
            w.toolbarStyle = .unified
            w.minSize = NSSize(width: 780, height: 560)

            let toolbar = NSToolbar(identifier: "HeliosSetupToolbar")
            toolbar.delegate = self
            toolbar.displayMode = .iconOnly
            w.toolbar = toolbar

            let setup = SetupPage(app: self)
            let status = StatusPage(app: self)
            let gpu = GPUAppsPage(app: self)
            let updates = UpdatesPage(app: self)
            self.setup = setup
            self.status = status
            self.gpu = gpu
            self.updates = updates
            sectionViews = [
                .setup: setup.view,
                .status: status.view,
                .gpu: gpu.view,
                .updates: updates.view,
            ]

            let split = NSSplitView()
            split.isVertical = true
            split.dividerStyle = .thin
            split.translatesAutoresizingMaskIntoConstraints = false

            let sidebar = buildSidebar()
            let detail = buildDetailPane()
            split.addArrangedSubview(sidebar)
            split.addArrangedSubview(detail)
            split.setHoldingPriority(.defaultHigh, forSubviewAt: 0)
            split.setHoldingPriority(.defaultLow, forSubviewAt: 1)

            w.contentView = split
            sidebar.widthAnchor.constraint(greaterThanOrEqualToConstant: 200).isActive = true
            sidebar.widthAnchor.constraint(lessThanOrEqualToConstant: 250).isActive = true
            split.setPosition(216, ofDividerAt: 0)

            w.center()
            w.setFrameAutosaveName("HeliosSetupMain")
            selectSection(.setup)
            w.makeKeyAndOrderFront(nil)
            window = w
            refreshAll()
        }

        private func buildSidebar() -> NSView {
            let fx = NSVisualEffectView()
            fx.material = .sidebar
            fx.blendingMode = .behindWindow
            fx.state = .followsWindowActiveState

            let brandIcon = NSImageView()
            brandIcon.image =
                NSApp.applicationIconImage ?? UI.symbol("laptopcomputer", size: 24, weight: .semibold, color: .controlAccentColor)
            brandIcon.imageScaling = .scaleProportionallyDown
            brandIcon.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                brandIcon.widthAnchor.constraint(equalToConstant: 32),
                brandIcon.heightAnchor.constraint(equalToConstant: 32),
            ])
            let brandTitle = UI.label("Helios 300", size: 14, weight: .semibold, wrap: false)
            let brandSub = UI.label("v\(appVersion)", size: 11, color: .secondaryLabelColor, wrap: false)
            let brand = UI.stack(
                [brandIcon, UI.stack([brandTitle, brandSub], spacing: 1, alignment: .leading)],
                axis: .horizontal, spacing: 10, alignment: .centerY)
            brand.translatesAutoresizingMaskIntoConstraints = false

            let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("nav"))
            col.width = 190
            sidebarTable.addTableColumn(col)
            sidebarTable.headerView = nil
            sidebarTable.style = .sourceList
            sidebarTable.rowHeight = 32
            sidebarTable.intercellSpacing = NSSize(width: 0, height: 4)
            sidebarTable.backgroundColor = .clear
            sidebarTable.selectionHighlightStyle = .sourceList
            sidebarTable.dataSource = self
            sidebarTable.delegate = self

            let scroll = NSScrollView()
            scroll.documentView = sidebarTable
            scroll.drawsBackground = false
            scroll.hasVerticalScroller = false
            scroll.translatesAutoresizingMaskIntoConstraints = false

            footerLine.translatesAutoresizingMaskIntoConstraints = false
            fx.addSubview(brand)
            fx.addSubview(scroll)
            fx.addSubview(footerLine)
            NSLayoutConstraint.activate([
                brand.topAnchor.constraint(equalTo: fx.safeAreaLayoutGuide.topAnchor, constant: 12),
                brand.leadingAnchor.constraint(equalTo: fx.leadingAnchor, constant: 16),
                brand.trailingAnchor.constraint(equalTo: fx.trailingAnchor, constant: -14),

                scroll.topAnchor.constraint(equalTo: brand.bottomAnchor, constant: 14),
                scroll.leadingAnchor.constraint(equalTo: fx.leadingAnchor),
                scroll.trailingAnchor.constraint(equalTo: fx.trailingAnchor),
                scroll.bottomAnchor.constraint(equalTo: footerLine.topAnchor, constant: -10),

                footerLine.leadingAnchor.constraint(equalTo: fx.leadingAnchor, constant: 16),
                footerLine.trailingAnchor.constraint(equalTo: fx.trailingAnchor, constant: -14),
                footerLine.bottomAnchor.constraint(equalTo: fx.bottomAnchor, constant: -14),
            ])
            return fx
        }

        private func buildDetailPane() -> NSView {
            let container = NSView()
            container.wantsLayer = true
            detailContainer.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(detailContainer)
            NSLayoutConstraint.activate([
                detailContainer.topAnchor.constraint(equalTo: container.safeAreaLayoutGuide.topAnchor),
                detailContainer.bottomAnchor.constraint(equalTo: container.bottomAnchor),
                detailContainer.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                detailContainer.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            ])
            return container
        }

        private func selectSection(_ section: NavSection) {
            currentSection = section
            if sidebarTable.selectedRow != section.rawValue {
                sidebarTable.selectRowIndexes(IndexSet(integer: section.rawValue), byExtendingSelection: false)
            }
            window?.title = section.title
            for v in detailContainer.subviews { v.removeFromSuperview() }
            guard let view = sectionViews[section] else { return }
            view.translatesAutoresizingMaskIntoConstraints = false
            detailContainer.addSubview(view)
            NSLayoutConstraint.activate([
                view.topAnchor.constraint(equalTo: detailContainer.topAnchor),
                view.bottomAnchor.constraint(equalTo: detailContainer.bottomAnchor),
                view.leadingAnchor.constraint(equalTo: detailContainer.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: detailContainer.trailingAnchor),
            ])
        }

        func updateMachineFooter(build: String, bootSource: String) {
            let boot = bootSource == "internal" ? "Internal EFI" : bootSource.uppercased()
            footerLine.stringValue = "macOS \(build) · \(boot)"
        }

        // MARK: sidebar table

        func numberOfRows(in tableView: NSTableView) -> Int { NavSection.allCases.count }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let section = NavSection(rawValue: row) else { return nil }
            let cell = NSTableCellView()
            let iv = NSImageView()
            iv.image = UI.symbol(section.symbol, size: 15, weight: .medium)
            iv.contentTintColor = .controlAccentColor
            iv.translatesAutoresizingMaskIntoConstraints = false
            let tf = UI.label(section.title, size: 13, weight: .medium, wrap: false)
            tf.translatesAutoresizingMaskIntoConstraints = false
            cell.imageView = iv
            cell.textField = tf
            cell.addSubview(iv)
            cell.addSubview(tf)
            NSLayoutConstraint.activate([
                iv.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
                iv.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                iv.widthAnchor.constraint(equalToConstant: 20),
                tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 8),
                tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
                tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
            return cell
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            let row = sidebarTable.selectedRow
            if let section = NavSection(rawValue: row), section != currentSection {
                selectSection(section)
            }
        }

        // MARK: toolbar

        private static let tbBusy = NSToolbarItem.Identifier("busy")
        private static let tbRefresh = NSToolbarItem.Identifier("refresh")
        private static let tbHelp = NSToolbarItem.Identifier("help")

        func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
            [.flexibleSpace, Self.tbBusy, Self.tbRefresh, Self.tbHelp]
        }

        func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
            toolbarDefaultItemIdentifiers(toolbar)
        }

        func toolbar(
            _ toolbar: NSToolbar, itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
            willBeInsertedIntoToolbar flag: Bool
        ) -> NSToolbarItem? {
            switch itemIdentifier {
            case Self.tbBusy:
                let item = NSToolbarItem(itemIdentifier: itemIdentifier)
                busySpinner.style = .spinning
                busySpinner.controlSize = .small
                busySpinner.isDisplayedWhenStopped = false
                item.view = busySpinner
                return item
            case Self.tbRefresh:
                let item = NSToolbarItem(itemIdentifier: itemIdentifier)
                item.label = "Refresh"
                item.toolTip = "Refresh status and installed components (⌘R)"
                item.image = UI.symbol("arrow.clockwise", size: 14, weight: .medium)
                item.isBordered = true
                item.target = self
                item.action = #selector(refreshAction)
                return item
            case Self.tbHelp:
                let item = NSToolbarItem(itemIdentifier: itemIdentifier)
                item.label = "Help"
                item.toolTip = "Recovery and boot order guide"
                item.image = UI.symbol("questionmark.circle", size: 14, weight: .medium)
                item.isBordered = true
                item.target = self
                item.action = #selector(helpAction)
                return item
            default:
                return nil
            }
        }

        @objc func refreshAction() { refreshAll() }
        @objc func helpAction() { showHelp() }
        @objc func navShortcut(_ sender: NSMenuItem) {
            if let s = NavSection(rawValue: sender.tag) { selectSection(s) }
        }

        // MARK: menu bar

        func buildMenu() {
            let main = NSMenu()
            let appItem = NSMenuItem()
            let appMenu = NSMenu()
            appMenu.addItem(
                withTitle: "About Helios 300 Setup", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
                keyEquivalent: "")
            appMenu.addItem(.separator())
            appMenu.addItem(
                withTitle: "Quit Helios 300 Setup", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
            appItem.submenu = appMenu
            main.addItem(appItem)

            let editItem = NSMenuItem()
            let edit = NSMenu(title: "Edit")
            edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
            edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
            editItem.submenu = edit
            main.addItem(editItem)

            let viewItem = NSMenuItem()
            let viewMenu = NSMenu(title: "View")
            for s in NavSection.allCases {
                let mi = NSMenuItem(title: s.title, action: #selector(navShortcut(_:)), keyEquivalent: "\(s.rawValue + 1)")
                mi.tag = s.rawValue
                mi.target = self
                viewMenu.addItem(mi)
            }
            viewMenu.addItem(.separator())
            let ref = NSMenuItem(title: "Refresh", action: #selector(refreshAction), keyEquivalent: "r")
            ref.target = self
            viewMenu.addItem(ref)
            viewItem.submenu = viewMenu
            main.addItem(viewItem)

            let helpItem = NSMenuItem()
            let helpMenu = NSMenu(title: "Help")
            let guide = NSMenuItem(title: "Recovery & Boot Order Guide", action: #selector(helpAction), keyEquivalent: "?")
            guide.target = self
            helpMenu.addItem(guide)
            helpItem.submenu = helpMenu
            main.addItem(helpItem)
            NSApp.mainMenu = main
        }

        func refreshAll() {
            setup?.refresh()
            status?.refresh()
            gpu?.refresh()
            updates?.refresh()
        }

        // MARK: one job at a time

        /// False (and says so) while another job runs.
        func beginWork(in what: String) -> Bool {
            guard !busy else {
                UI.alert("Please Wait", "Another task is still running; \(what) can start once it finishes.", in: window)
                return false
            }
            busy = true
            busySpinner.startAnimation(nil)
            return true
        }

        func endWork() {
            busy = false
            busySpinner.stopAnimation(nil)
        }

        // MARK: help

        func showHelp() {
            guard let window else { return }
            HelpSheet.show(engine.loadRelease().manifest.appHelp, in: window)
        }

        // MARK: restart

        func offerRestart(_ why: String) {
            UI.alert(
                "Restart Needed",
                "\(why)\n\nAfter restarting, Helios 300 Setup reopens automatically to show the result. "
                    + "If macOS does not start, press Shift+Enter in the OpenCore picker for safe mode.",
                buttons: ["Restart Now", "Later"], in: window
            ) { [weak self] choice in
                guard choice == 0, let self else { return }
                self.restartNow()
            }
        }

        func restartNow() {
            do {
                try agents.install(.resume(bundleId: bundleId), load: false)
                try Restarter.restart()
            } catch {
                UI.alert(
                    "Could Not Restart", "\(error). Restart from the Apple menu; the app opens again after login.",
                    in: window)
            }
        }

        // MARK: copy to Applications

        var runsFromApplications: Bool { Bundle.main.bundlePath.hasPrefix("/Applications/") }

        func copyToApplications() {
            let src = Bundle.main.bundlePath
            let dst = "/Applications/Helios 300 Setup.app"
            let rel = engine.loadRelease()
            do {
                try engine.installApp(from: src, to: dst)
                if let dir = rel.dir { engine.setReleaseDir(dir) }
                engine.relaunch(at: dst)
                NSApp.terminate(nil)
            } catch {
                UI.alert("Could Not Copy App", "\(error)", in: window)
            }
        }

        // MARK: background update check

        func backgroundCheck() {
            background(
                { () -> UpdateOffer? in
                    let u = self.store.loadUser()
                    if let later = u.remindLaterUntil, later > Date() { return nil }
                    guard let offer = try? self.engine.checkForUpdates() else { return nil }
                    return offer.candidate.tag == u.skippedTag ? nil : offer
                },
                then: { offer in
                    guard let offer else { NSApp.terminate(nil); return }
                    let content = UNMutableNotificationContent()
                    content.title = "macos_helios300 \(offer.candidate.tag) is available"
                    content.body =
                        "\(offer.diff.artifacts.count) file(s) changed. Open Helios 300 Setup to review and install."
                    content.userInfo = ["tag": offer.candidate.tag]
                    let req = UNNotificationRequest(identifier: "update-\(offer.candidate.tag)", content: content, trigger: nil)
                    UNUserNotificationCenter.current().add(req) { _ in
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { NSApp.terminate(nil) }
                    }
                })
        }

        func userNotificationCenter(
            _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
            withCompletionHandler done: @escaping () -> Void
        ) {
            if window == nil {
                NSApp.setActivationPolicy(.regular)
                buildMenu()
                buildWindow()
            }
            selectSection(.updates)
            updates?.checkNow()
            done()
        }

        func requestNotifications(_ done: @escaping (Bool) -> Void) {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { ok, _ in
                DispatchQueue.main.async { done(ok) }
            }
        }
    }

    enum Restarter {
        static func restart() throws {
            let target = NSAppleEventDescriptor(bundleIdentifier: "com.apple.loginwindow")
            let event = NSAppleEventDescriptor(
                eventClass: 0x6165_7674 /* 'aevt' */, eventID: 0x7265_7374 /* 'rest' */,
                targetDescriptor: target, returnID: -1, transactionID: 0)
            _ = try event.sendEvent(options: [.noReply], timeout: 10)
        }
    }

    /// HIG sheet showing recovery & boot order help from the manifest.
    enum HelpSheet {
        static func show(_ help: AppHelp?, in window: NSWindow) {
            let panel = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 640, height: 520), styleMask: [.titled, .resizable],
                backing: .buffered, defer: false)
            let body = UI.stack([], spacing: 14, alignment: .width)
            body.addArrangedSubview(UI.title("Recovery & Boot Order Guide"))
            for s in help?.sections ?? [] {
                let items = s.lines.map { UI.label("• " + $0, size: 12.5, selectable: true) }
                let group = UI.stack([UI.label(s.title, size: 13.5, weight: .semibold)] + items, spacing: 6, alignment: .leading)
                body.addArrangedSubview(UI.card(group))
            }
            if help == nil { body.addArrangedSubview(UI.secondary("No help sections in this release manifest.")) }
            let close = ActionButton.make("Done", prominent: true) { [weak window, weak panel] in
                if let panel { window?.endSheet(panel) }
            }
            close.keyEquivalent = "\r"
            let page = UI.page(body)
            let footer = UI.stack([UI.spacer(), close], axis: .horizontal)
            let root = UI.stack([page, footer], spacing: 10, alignment: .width)
            root.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 14, right: 0)
            footer.edgeInsets = NSEdgeInsets(top: 0, left: 16, bottom: 0, right: 16)
            page.heightAnchor.constraint(greaterThanOrEqualToConstant: 440).isActive = true
            panel.contentView = root
            window.beginSheet(panel)
        }
    }
#endif
