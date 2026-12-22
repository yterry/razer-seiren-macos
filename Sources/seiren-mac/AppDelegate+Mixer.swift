import AppKit
import SeirenKit

@MainActor
protocol MixerAppCandidate {
    var processIdentifier: pid_t { get }
    var activationPolicy: NSApplication.ActivationPolicy { get }
    var bundleIdentifier: String? { get }
    var localizedName: String? { get }
    var icon: NSImage? { get }
}

extension NSRunningApplication: MixerAppCandidate {}

extension AppDelegate {
    func streamMixerMenuItem() -> NSMenuItem {
        let item = NSMenuItem(title: Strings.mixerTitle, action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        submenu.delegate = self
        mixerMenu = submenu
        populateMixerMenu(submenu)
        item.submenu = submenu
        return item
    }

    /// The menu can be open with a slider held, so its items stay while they
    /// are still right, and only the lines about the mixer's state change.
    func updateMixerMenu() {
        guard let menu = mixerMenu, let displayed = displayedMixerState else { return }
        let current = mixerMenuState
        guard displayed.hasSameControls(as: current) else {
            populateMixerMenu(menu)
            return
        }
        for row in mixerRows {
            if let channel = mixer.channels.first(where: { $0.source == row.channel.source }) {
                row.update(channel)
            }
        }
        if displayed != current {
            displayedMixerState = current
            replaceMixerStateItems(in: menu)
        }
    }

    /// Does nothing while the menu shows no state lines, as when the mixer is off.
    private func replaceMixerStateItems(in menu: NSMenu) {
        guard let first = shownMixerStateItems.first else { return }
        let index = menu.index(of: first)
        for item in shownMixerStateItems { menu.removeItem(item) }
        shownMixerStateItems = currentMixerStateItems()
        for (offset, item) in shownMixerStateItems.enumerated() { menu.insertItem(item, at: index + offset) }
    }

    private func currentMixerStateItems() -> [NSMenuItem] {
        Self.mixerStateItems(state: mixer.state, voiceOff: settings.mode == .off, target: self)
    }

    func populateMixerMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        mixerRows = []
        shownMixerStateItems = []
        displayedMixerState = mixerMenuState
        switch mixer.availability {
        case .needsFX, .needsDriverUpdate:
            let updating = mixer.availability == .needsDriverUpdate
            if hostFacts().isDriverBundled {
                menu.addItem(driverMenuItem(offeredDriverAction ?? (updating ? .update : .install)))
                menu.addItem(disabledItem(updating ? Strings.mixerAddsStreamMix : Strings.mixerAddsFXAndStreamMix))
            } else {
                menu.addItem(disabledItem(Strings.mixerRebuildDriver))
                menu.addItem(disabledItem(Strings.mixerThenInstallDriver))
            }
            return
        case .unsupportedOS:
            menu.addItem(disabledItem(Strings.mixerNeedsMacOS))
            return
        default: break
        }
        let toggle = NSMenuItem(title: Strings.mixerToggle,
                                action: #selector(toggleMixer), keyEquivalent: "")
        toggle.target = self
        toggle.state = settings.mixerEnabled ? .on : .off
        menu.addItem(toggle)
        menu.addItem(disabledItem(Strings.mixerOBSHint))
        guard settings.mixerEnabled else { return }
        menu.addItem(.separator())
        for channel in mixer.channels {
            let item = NSMenuItem()
            let row = MixerChannelView(channel: channel, icon: mixerIcon(for: channel.source)) { [weak self] updated in
                guard let self else { return }
                self.mixer.setLevel(updated.level, for: updated.source)
                self.mixer.setMuted(updated.muted, for: updated.source)
                self.settings.mixerChannels = self.mixer.channels
            }
            if channel.source == .desktop { row.toolTip = Strings.mixerDesktopTooltip }
            item.view = row
            mixerRows.append(row)
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let appChannels = mixer.channels.filter { if case .app = $0.source { return true }; return false }
        let add = NSMenuItem(title: Strings.mixerAddApp, action: nil, keyEquivalent: "")
        add.submenu = Self.addAppMenu(appChannels: appChannels, runningApps: NSWorkspace.shared.runningApplications,
                                      target: self)
        menu.addItem(add)
        let remove = NSMenuItem(title: Strings.mixerRemoveApp, action: nil, keyEquivalent: "")
        let removing = NSMenu()
        removing.autoenablesItems = false
        for channel in appChannels {
            guard case .app(let id) = channel.source else { continue }
            let choice = NSMenuItem(title: channel.name, action: #selector(removeMixerApp(_:)), keyEquivalent: "")
            choice.target = self
            choice.representedObject = id
            choice.image = mixerIcon(for: channel.source)
            removing.addItem(choice)
        }
        remove.submenu = removing
        remove.isHidden = appChannels.isEmpty
        menu.addItem(remove)
        menu.addItem(.separator())
        shownMixerStateItems = currentMixerStateItems()
        for item in shownMixerStateItems { menu.addItem(item) }
    }

    /// The lines at the bottom of the Stream Mixer menu: what the mixer is
    /// doing, and a note when monitoring is Off. A separator keeps that note
    /// apart from the error block when the mixer failed.
    static func mixerStateItems(state: MixerEngine.State, voiceOff: Bool, target: AnyObject?) -> [NSMenuItem] {
        var items: [NSMenuItem] = []
        switch state {
        case .running: items.append(disabledItem(Strings.mixerLive))
        case .failed(let code):
            items.append(disabledItem(Strings.mixerFailed))
            items.append(disabledItem(CoreAudioCode.errorDescription(code)))
            let retry = NSMenuItem(title: Strings.tryAgain, action: #selector(AppDelegate.retryMixer), keyEquivalent: "")
            retry.target = target
            items.append(retry)
        default: items.append(disabledItem(Strings.mixerWaiting))
        }
        if voiceOff {
            if case .failed = state { items.append(.separator()) }
            items.append(disabledItem(Strings.mixerVoiceSilent))
        }
        return items
    }

    /// List each eligible app without a channel, or explain why none can be added.
    static func addAppMenu(appChannels: [MixerEngine.Channel], runningApps: @autoclosure () -> [any MixerAppCandidate],
                           ownBundleID: String? = Bundle.main.bundleIdentifier, target: AnyObject?) -> NSMenu {
        let apps = NSMenu()
        apps.autoenablesItems = false
        if appChannels.count >= MixerEngine.maxAppChannels {
            apps.addItem(disabledItem(Strings.mixerAppLimit))
            return apps
        }
        let eligibleApps = runningApps().filter { app in
            guard let id = app.bundleIdentifier else { return false }
            return app.activationPolicy == .regular && app.processIdentifier != ProcessInfo.processInfo.processIdentifier
                && id != ownBundleID && !MixerEngine.isWebAppShim(bundleID: id)
        }.sorted { ($0.localizedName ?? "").localizedCaseInsensitiveCompare($1.localizedName ?? "") == .orderedAscending }
        var seen: Set<String> = []
        for app in eligibleApps {
            guard let id = app.bundleIdentifier, !appChannels.contains(where: { $0.source == .app(bundleID: id) }),
                  seen.insert(id).inserted else { continue }
            let choice = NSMenuItem(title: app.localizedName ?? id, action: #selector(AppDelegate.addMixerApp(_:)),
                                    keyEquivalent: "")
            choice.target = target
            choice.representedObject = id
            choice.image = sizedMixerIcon(app.icon)
            apps.addItem(choice)
        }
        if apps.items.isEmpty {
            apps.addItem(disabledItem(eligibleApps.isEmpty ? Strings.mixerNoOtherApps : Strings.mixerAllAppsAssigned))
        }
        return apps
    }

    private static func sizedMixerIcon(_ image: NSImage?) -> NSImage? {
        let icon = image?.copy() as? NSImage
        icon?.size = NSSize(width: 16, height: 16)
        return icon
    }

    private func mixerIcon(for source: MixerEngine.Source) -> NSImage? {
        switch source {
        case .voice: return NSImage(systemSymbolName: "mic.fill", accessibilityDescription: nil)
        case .desktop: return NSImage(systemSymbolName: "desktopcomputer", accessibilityDescription: nil)
        case .app(let id):
            let running = NSRunningApplication.runningApplications(withBundleIdentifier: id).first?.icon
            let installed = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id).map {
                NSWorkspace.shared.icon(forFile: $0.path)
            }
            return Self.sizedMixerIcon(running ?? installed)
        }
    }

    @objc func toggleMixer() {
        settings.mixerEnabled.toggle()
        applySavedMixer()
    }

    /// Hands the saved mixer choice to the engines, unless a driver change
    /// holds it.
    func applySavedMixer() {
        guard !driverChangeInProgress else { return }
        mixer.setEnabled(settings.mixerEnabled)
        engine.includeStreamMixInTriggers = mixer.isEnabled
    }

    @objc private func retryMixer() {
        mixer.retryNow()
    }

    @objc private func addMixerApp(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        mixer.addApp(bundleID: id, name: sender.title)
        settings.mixerChannels = mixer.channels
    }

    @objc private func removeMixerApp(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        mixer.removeApp(bundleID: id)
        settings.mixerChannels = mixer.channels
    }
}
