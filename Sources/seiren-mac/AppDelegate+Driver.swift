import AppKit
import SeirenKit

extension AppDelegate {
    /// The top-level rows about Seiren FX, with at most one item that changes
    /// the driver, so a user who never opens Voice still learns about it.
    func driverItems() -> [NSMenuItem] {
        if engine.state == .needsFX { return needsFXItems() }
        guard hostFacts().isDriverBundled, let action = offeredDriverAction else { return [] }
        if action == .install { return driverOfferItems() }
        return [disabledItem(action == .reinstall ? Strings.driverNeedsReinstall : Strings.driverUpdateAvailable),
                driverMenuItem(action)]
    }

    /// Top-level helper for `.needsFX`: the attached mic has no headphone jack
    /// and Seiren FX isn't installed, so nothing can run yet. Says why in one
    /// line and puts the install action where the user is already looking.
    private func needsFXItems() -> [NSMenuItem] {
        [disabledItem(Strings.driverNoHeadphoneJack),
         hostFacts().isDriverBundled ? driverMenuItem(offeredDriverAction ?? .install)
                                     : disabledItem(Strings.driverInstallFirst)]
    }

    /// A Seiren with a headphone jack is monitored without Seiren FX, so this
    /// says what is missing until the user dismisses it.
    private func driverOfferItems() -> [NSMenuItem] {
        guard engine.seirenHasHeadphoneOutput, !settings.driverOfferDismissed else { return [] }
        let dismiss = NSMenuItem(title: Strings.driverOfferDismiss, action: #selector(dismissDriverOffer),
                                 keyEquivalent: "")
        dismiss.target = self
        return [disabledItem(Strings.driverOffer), driverMenuItem(.install), dismiss]
    }

    @objc private func dismissDriverOffer() {
        settings.driverOfferDismissed = true
        rebuildMenu()
    }

    /// The driver change the menu offers for the current state, if any.
    var offeredDriverAction: DriverAction? {
        Self.offeredDriverAction(fxLoaded: engine.fxAvailable, needsReinstall: engine.fxNeedsReinstall,
                                 updateAvailable: hostFacts().driverUpdateAvailable)
    }

    /// A Seiren FX that macOS has not loaded is offered as a first install,
    /// whatever is on disk: the user has never had it working.
    static func offeredDriverAction(fxLoaded: Bool, needsReinstall: Bool, updateAvailable: Bool) -> DriverAction? {
        if needsReinstall { return .reinstall }
        if !fxLoaded { return .install }
        return updateAvailable ? .update : nil
    }

    /// A menu item that runs `action`; the confirmation and result dialogs use
    /// the same verb as the item's title.
    static func driverMenuItem(_ action: DriverAction) -> NSMenuItem {
        let item = NSMenuItem(title: Strings.driverMenuItem(action.verb),
                              action: #selector(AppDelegate.changeDriver(_:)), keyEquivalent: "")
        item.representedObject = action
        return item
    }

    /// Disabled while an earlier change waits for coreaudiod, when
    /// `changeDriver` would ignore it. The top-level menu enables its items
    /// itself, so `validateMenuItem` says the same there.
    func driverMenuItem(_ action: DriverAction) -> NSMenuItem {
        let item = Self.driverMenuItem(action)
        item.target = self
        item.isEnabled = !driverChangeInProgress
        return item
    }

    enum DriverAction {
        case install, update, reinstall, uninstall

        var verb: String {
            switch self {
            case .install: Strings.driverVerbInstall
            case .update: Strings.driverVerbUpdate
            case .reinstall: Strings.driverVerbReinstall
            case .uninstall: Strings.driverVerbUninstall
            }
        }
    }

    /// Asked before the password prompt: every driver change restarts coreaudiod.
    static func driverConfirmationAlert(_ action: DriverAction) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = Strings.driverConfirmTitle(action.verb)
        alert.informativeText = action == .uninstall ? Strings.driverConfirmUninstalling
                                                     : Strings.driverConfirmInstalling
        alert.addButton(withTitle: action.verb)
        alert.addButton(withTitle: Strings.cancel)
        return alert
    }

    /// Shown once the installed Seiren FX device has loaded. Only a first
    /// install gets the setup advice.
    static func driverInstalledAlert(_ action: DriverAction) -> NSAlert {
        let alert = NSAlert()
        if action == .install {
            alert.messageText = Strings.driverInstalledTitle
            alert.informativeText = Strings.driverInstalledMessage
        } else {
            alert.messageText = action == .update ? Strings.driverUpdatedTitle : Strings.driverReinstalledTitle
            alert.informativeText = Strings.driverReplacedMessage
        }
        return alert
    }

    static func driverNotLoadedAlert() -> NSAlert {
        let alert = NSAlert()
        alert.messageText = Strings.driverNotLoadedTitle
        alert.informativeText = Strings.driverNotLoadedMessage(DriverInstaller.installedPath)
        alert.alertStyle = .warning
        return alert
    }

    /// Runs the driver change named by the clicked item. Ignored while an
    /// earlier change is still waiting for coreaudiod, so the first one to
    /// finish can't end the pause while the second restart is under way.
    @objc private func changeDriver(_ sender: NSMenuItem) {
        guard !driverChangeInProgress, let action = sender.representedObject as? DriverAction,
              showAlert(Self.driverConfirmationAlert(action)) == .alertFirstButtonReturn else { return }
        if action == .uninstall { uninstallDriver() } else { installDriver(action) }
    }

    private func installDriver(_ action: DriverAction) {
        switch driverInstaller.install() {
        case .cancelled:
            return
        case .failed(let why):
            presentError(Strings.driverInstallFailed(why))
            return
        case .ok:
            // coreaudiod just restarted: force a clean re-acquire so the engine
            // drops the now-dead IOProc and picks up the new Seiren FX device
            // once macOS has loaded it.
            let resume = pauseAudioForRestart()
            lastDriverChangeTask = Task { @MainActor [weak self] in
                guard let self else { return }
                let loaded = await DriverInstaller.waitForDevice(deviceLoaded: { [engine] in
                    engine.fxAvailable && !engine.fxNeedsReinstall
                }, sleep: sleep)
                resume()
                _ = showAlert(loaded ? Self.driverInstalledAlert(action) : Self.driverNotLoadedAlert())
            }
        }
    }

    private func uninstallDriver() {
        switch driverInstaller.uninstall() {
        case .cancelled:
            return
        case .failed(let why):
            presentError(Strings.driverUninstallFailed(why))
        case .ok:
            // Whoever removes Seiren FX here knows it and chose to be without it.
            settings.driverOfferDismissed = true
            // Nothing to wait for once the device is gone; give coreaudiod
            // time to come back before re-acquiring.
            let resume = pauseAudioForRestart()
            lastDriverChangeTask = Task { @MainActor [sleep] in
                await sleep(DriverInstaller.restartSettle)
                resume()
            }
        }
    }

    /// Stops the engine and mixer while coreaudiod restarts; the returned
    /// closure applies the saved mode and mixer choice, which include any made
    /// during the wait.
    func pauseAudioForRestart() -> @MainActor () -> Void {
        driverChangeInProgress = true
        engine.setMode(.off)
        mixer.setEnabled(false)
        rebuildMenu()
        configureStatusButtonImage()
        return { [weak self] in
            guard let self else { return }
            self.driverChangeInProgress = false
            self.applySavedMixer()
            self.applySavedMode()
            self.rebuildMenu()
            self.configureStatusButtonImage()
        }
    }
}

extension AppDelegate: NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        menuItem.action != #selector(changeDriver(_:)) || !driverChangeInProgress
    }
}
