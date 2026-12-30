import AppKit
import AVFoundation
import ServiceManagement
import SeirenKit

/// The menu-bar agent. Owns the status item and a `MonitorEngine`, reflects the
/// engine's state into the menu, and persists the user's monitoring mode.
///
/// Lifetime: the app delegate is created in `main.swift` and lives for the whole
/// process, so the strong reference from `AppDelegate` to `MonitorEngine`, plus
/// the engine's `weak` delegate back to us, is correct and cycle-free.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, MonitorEngineDelegate,
                         LightingControllerDelegate, MixerEngineDelegate, NSMenuDelegate {

    // MARK: - State

    private var statusItem: NSStatusItem!
    /// Tests read the items `populateStatusMenu()` puts here.
    let statusMenu = NSMenu()
    private var statusMenuIsOpen = false
    /// The items from `driverItems` that the menu shows, and where they start.
    private var shownDriverItems: [NSMenuItem] = []
    private var driverItemsIndex = 0
    /// The lines from `wrongMicrophoneLines` that the menu shows, below the level bar.
    private var shownWrongMicrophoneItems: [NSMenuItem] = []
    private let statusLineItem = AppDelegate.disabledItem("")
    private let levelMeterItem = AppDelegate.disabledItem("")
    private lazy var levelMeter = LevelMeterView(read: engine.takeMeterReading)
    /// While true, mode and mixer choices are only saved; the engines get
    /// them when the driver change ends.
    var driverChangeInProgress = false
    /// The latest wait for coreaudiod after a driver change, for tests to await.
    var lastDriverChangeTask: Task<Void, Never>?
    /// `SEIREN_DEVICE_MATCH` lets a developer point the app at another input
    /// device (e.g. an input-only USB codec standing in for a jack-less Seiren)
    /// to exercise the menu without the hardware. Not a user setting.
    let engine: MonitorEngine
    let mixer: MixerEngine
    let lighting = LightingController()
    let settings: Settings
    private let requestMicrophoneAccess: @MainActor (@escaping @MainActor () -> Void) -> Void
    let launchAtLoginStatus: @MainActor () -> SMAppService.Status
    let hostFacts: @MainActor () -> HostFacts
    let driverInstaller: DriverInstaller.Actions
    let showAlert: @MainActor (NSAlert) -> NSApplication.ModalResponse
    let sleep: @MainActor (Duration) async -> Void
    private let updateChecker: UpdateChecker
    var levelSlider: NSSlider?
    var mixerMenu: NSMenu?
    var mixerRows: [MixerChannelView] = []
    /// The items from `mixerStateItems` that the Stream Mixer menu shows.
    var shownMixerStateItems: [NSMenuItem] = []
    var displayedMixerState: MixerMenuState?
    // Who is at the Mac, for Auto's standby (see applicationDidFinishLaunching).
    private var screensAsleep = false
    private var systemAsleep = false
    private var sessionInactive = false
    /// The report macOS wrote for a crash the user has not dismissed yet.
    var crashReport: URL?

    struct MixerMenuState: Equatable {
        var enabled: Bool
        var availability: MixerEngine.State
        var state: MixerEngine.State
        var sources: [MixerEngine.Source]
        var voiceOff: Bool

        /// Whether both states show the same items above the state lines.
        func hasSameControls(as other: Self) -> Bool {
            enabled == other.enabled && availability == other.availability && sources == other.sources
        }
    }

    var mixerMenuState: MixerMenuState {
        MixerMenuState(enabled: mixer.isEnabled, availability: mixer.availability,
                       state: mixer.state, sources: mixer.channels.map(\.source), voiceOff: settings.mode == .off)
    }

    // MARK: - Lifecycle

    /// Tests pass engines on fake hardware, their own settings, a
    /// permission request that never reaches macOS, a fixed login item status,
    /// fixed host facts, a driver installer that changes nothing, a dialog
    /// answer, a sleep that returns at once and, to test the update check, a
    /// checker with a fake request.
    init(engine: MonitorEngine, mixer: MixerEngine, settings: Settings,
         requestMicrophoneAccess: @escaping @MainActor (@escaping @MainActor () -> Void) -> Void,
         launchAtLoginStatus: @escaping @MainActor () -> SMAppService.Status,
         hostFacts: @escaping @MainActor () -> HostFacts,
         driverInstaller: DriverInstaller.Actions,
         showAlert: @escaping @MainActor (NSAlert) -> NSApplication.ModalResponse,
         sleep: @escaping @MainActor (Duration) async -> Void,
         updateChecker: UpdateChecker? = nil) {
        self.engine = engine
        self.mixer = mixer
        self.settings = settings
        self.requestMicrophoneAccess = requestMicrophoneAccess
        self.launchAtLoginStatus = launchAtLoginStatus
        self.hostFacts = hostFacts
        self.driverInstaller = driverInstaller
        self.showAlert = showAlert
        self.sleep = sleep
        self.updateChecker = updateChecker ?? UpdateChecker(settings: settings, runningVersion: hostFacts().appVersion)
        super.init()
    }

    override convenience init() {
        let settings = Settings()
        let engine = MonitorEngine(
            deviceNameMatch: ProcessInfo.processInfo.environment["SEIREN_DEVICE_MATCH"] ?? "seiren",
            microphoneAccess: {
                switch AVCaptureDevice.authorizationStatus(for: .audio) {
                case .authorized: return .granted
                case .denied, .restricted: return .denied
                case .notDetermined: return .undetermined
                @unknown default: return .undetermined
                }
            },
            settings: settings)
        self.init(engine: engine, mixer: MixerEngine(), settings: settings,
                  requestMicrophoneAccess: { AppDelegate.requestMicrophoneAccessThen($0) },
                  launchAtLoginStatus: { SMAppService.mainApp.status },
                  hostFacts: { HostFacts.current() },
                  driverInstaller: .init(install: DriverInstaller.install, uninstall: DriverInstaller.uninstall),
                  showAlert: { AppDelegate.runAlert($0) },
                  sleep: { try? await Task.sleep(for: $0) })
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        crashReport = Self.unseenCrashReport(in: Self.diagnosticReportsDirectory, settings: settings)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusMenu.delegate = self
        statusItem.menu = statusMenu
        configureStatusButtonImage()

        engine.delegate = self
        mixer.setChannels(settings.mixerChannels)
        mixer.delegate = self
        mixer.setEnabled(settings.mixerEnabled)
        engine.includeStreamMixInTriggers = mixer.isEnabled

        // Restore persisted level + EQ + noise suppression before auto-resume.
        restoreVoiceSettings()

        // Lighting: watch for the device; only touch its lights if the user has
        // configured lighting before (state is volatile across replugs).
        lighting.delegate = self
        lighting.start()
        if let state = settings.lightingState { lighting.apply(state) }

        // Sleep wipes the ring: USB power drops and the firmware falls back to
        // its default spectrum effect, usually WITHOUT re-enumerating on wake -
        // so the hotplug callback never fires and the user's choice stays lost.
        // Re-assert it on every wake instead.
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(systemDidWake),
            name: NSWorkspace.didWakeNotification, object: nil)
        // Auto's standby keeps the Seiren's headphone side running, and running
        // output holds an idle-sleep assertion, so it only runs while someone
        // is at the Mac: displays awake, system awake, this user's session active.
        for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification,
                     NSWorkspace.willSleepNotification,
                     NSWorkspace.sessionDidResignActiveNotification,
                     NSWorkspace.sessionDidBecomeActiveNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(
                self, selector: #selector(standbyConditionChanged(_:)), name: name, object: nil)
        }
        updateStandbyAllowed()

        rebuildMenu()

        updateChecker.onChange = { [weak self] in self?.rebuildMenu() }
        updateChecker.start()

        // Restore the saved mode (migrating the pre-mode Bool if present).
        applySavedMode()

        // A new install starts in Off with a dimmed icon and no window, so say
        // where the app is and offer the recommended mode, once.
        Self.welcomeOnFirstLaunch(settings: settings, ask: {
            NSApp.activate(ignoringOtherApps: true)
            return Self.welcomeAlert().runModal()
        }, turnOnAuto: { applyMode(.auto) })
    }

    /// Hands the saved voice settings to the engine.
    func restoreVoiceSettings() {
        if let lvl = settings.level { engine.level = lvl }
        engine.setEQPreset(settings.eqPreset)
        engine.setEQEnabled(settings.eqEnabled)
        engine.setNoiseSuppression(settings.noiseSuppression)
        engine.setInputPreference(settings.inputPreference)
        engine.setGateThreshold(settings.gateThreshold)
    }

    func applicationWillTerminate(_ notification: Notification) {
        mixer.shutdown()
        engine.shutdown()
    }

    // MARK: - MonitorEngineDelegate

    nonisolated func monitorEngineDidChange(_ engine: MonitorEngine) {
        Task { @MainActor in
            if case .device(let uid) = engine.inputPreference,
               let input = engine.availableInputs.first(where: { $0.uid == uid }) {
                self.settings.inputSourceName = input.name
            }
            self.rebuildMenu()
            self.configureStatusButtonImage()
        }
    }

    nonisolated func mixerEngineDidChange(_ mixer: MixerEngine) {
        Task { @MainActor in
            self.engine.includeStreamMixInTriggers = mixer.isEnabled
            self.updateMixerMenu()
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === mixerMenu { populateMixerMenu(menu) }
        if menu === statusMenu {
            // System Settings can change authorization while the app stays open.
            engine.recheckMicrophoneAccess()
            populateStatusMenu()
            configureStatusButtonImage()
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        if menu === statusMenu {
            statusMenuIsOpen = true
            engine.watchesRecorders = true
            updateStatusRows()
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        if menu === statusMenu {
            statusMenuIsOpen = false
            engine.watchesRecorders = false
            levelMeter.setSampling(false)
        }
    }

    // MARK: - LightingControllerDelegate

    nonisolated func lightingControllerDidChange(_ controller: LightingController) {
        Task { @MainActor in self.rebuildMenu() }
    }

    // MARK: - Status item icon

    /// A mic glyph: bright with a waveform while actively monitoring, plain mic
    /// while armed/idle, crossed out when the user has to act, dimmed when off.
    /// Template-rendered for light/dark bars.
    func configureStatusButtonImage() {
        guard let button = statusItem?.button else { return }
        configureStatusButton(button)
    }

    /// Tests pass their own button: they have no status item.
    func configureStatusButton(_ button: NSStatusBarButton) {
        Self.configureStatusButton(button, for: engine.state, fxRouteFailed: engine.fxRouteFailure != nil,
                                   status: statusLine())
        button.appearsDisabled = (engine.mode == .off)
    }

    /// The tooltip and the image's accessibility description use the same
    /// text, so VoiceOver speaks what the tooltip shows. A failed Seiren FX
    /// route appends its warning to `status`, because headphone monitoring
    /// still works while apps recording from Seiren FX hear silence.
    static func configureStatusButton(_ button: NSButton, for state: MonitorEngine.State,
                                      fxRouteFailed: Bool, status: String) {
        let description = fxRouteFailed ? "\(status)\n\(Strings.fxRouteFailed)" : status
        let image = NSImage(systemSymbolName: statusSymbolName(for: state, fxRouteFailed: fxRouteFailed),
                            accessibilityDescription: description)
        image?.isTemplate = true
        button.image = image
        button.toolTip = description
    }

    /// `fxRouteFailed` is whether Seiren FX failed to start and direct
    /// monitoring runs in its place, which needs the user's attention as well.
    static func statusSymbolName(for state: MonitorEngine.State, fxRouteFailed: Bool) -> String {
        if fxRouteFailed { return "mic.badge.xmark" }
        switch state {
        case .permissionDenied, .needsFX, .failed: return "mic.badge.xmark"
        case .running: return "waveform.and.mic"
        case .stopped, .waiting, .noDevice: return "mic"
        }
    }

    // MARK: - Menu construction

    /// The menu on screen keeps its items, except the status, wrong microphone
    /// and Seiren FX rows; `menuNeedsUpdate` populates it again before the next display.
    func rebuildMenu() {
        if statusMenuIsOpen {
            updateStatusRows()
            updateWrongMicrophoneItems()
            updateDriverItems()
        } else {
            populateStatusMenu()
        }
    }

    /// Auto can start or stop broadcasting while this same menu is on screen.
    private func updateStatusRows() {
        statusLineItem.title = statusLine()
        let live = engine.state == .running
        var note = ""
        if engine.state == .waiting, let source = engine.activeSource {
            if !source.isSeiren {
                note = engine.includeStreamMixInTriggers
                    ? Strings.waitingForFXOrStreamMixRecording : Strings.waitingForFXRecording
            } else if engine.fxAvailable {
                note = Strings.meterWaiting
            }
        }
        levelMeterItem.title = note
        if live { levelMeter.setLabel(engine.isRoutingThroughFX ? Strings.meterLabel : Strings.meterMicrophoneLabel) }
        levelMeterItem.view = live ? levelMeter : nil
        levelMeterItem.isHidden = !live && note.isEmpty
        levelMeter.setSampling(statusMenuIsOpen && live)
    }

    /// An app can start or stop recording while the menu is on screen.
    private func updateWrongMicrophoneItems() {
        let lines = wrongMicrophoneLines()
        guard lines != shownWrongMicrophoneItems.map(\.title) else { return }
        for item in shownWrongMicrophoneItems { statusMenu.removeItem(item) }
        driverItemsIndex += lines.count - shownWrongMicrophoneItems.count
        shownWrongMicrophoneItems = lines.map { disabledItem($0) }
        let start = statusMenu.index(of: levelMeterItem) + 1
        for (offset, item) in shownWrongMicrophoneItems.enumerated() { statusMenu.insertItem(item, at: start + offset) }
    }

    /// A microphone or Seiren FX can come or go while the menu is on screen.
    /// Rows that are still right stay, because one of them can be highlighted.
    private func updateDriverItems() {
        let items = driverItems()
        guard items.map(\.title) != shownDriverItems.map(\.title) else { return }
        for item in shownDriverItems { statusMenu.removeItem(item) }
        shownDriverItems = items
        for (offset, item) in items.enumerated() { statusMenu.insertItem(item, at: driverItemsIndex + offset) }
    }

    func populateStatusMenu() {
        let menu = statusMenu
        menu.removeAllItems()

        // 0. The app crashed last time: offer the report macOS wrote.
        if crashReport != nil {
            menu.addItem(disabledItem(Strings.crashNotice))
            for (title, action) in [(Strings.crashCopy, #selector(copyCrashReport)),
                                    (Strings.crashReport, #selector(reportCrashOnGitHub)),
                                    (Strings.crashDismiss, #selector(dismissCrashReport))] {
                let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
                item.target = self
                menu.addItem(item)
            }
            menu.addItem(.separator())
        }

        // 1. Device / state line (disabled, informational).
        updateStatusRows()
        menu.addItem(statusLineItem)
        menu.addItem(levelMeterItem)
        shownWrongMicrophoneItems = []
        updateWrongMicrophoneItems()
        if engine.fxRouteFailure != nil {
            menu.addItem(disabledItem(Strings.fxRouteFailed))
        }

        // 2. Helpers for the states only the user can fix.
        if engine.state == .permissionDenied {
            menu.addItem(disabledItem(Strings.microphoneAccessRequired))
            let open = NSMenuItem(title: Strings.openMicrophoneSettings,
                                  action: #selector(openMicrophoneSettings),
                                  keyEquivalent: "")
            open.target = self
            menu.addItem(open)
        }
        driverItemsIndex = menu.numberOfItems
        shownDriverItems = []
        updateDriverItems()
        let failureCode: OSStatus?
        if case .failed(let code) = engine.state { failureCode = code } else { failureCode = engine.fxRouteFailure }
        if let code = failureCode {
            menu.addItem(disabledItem(CoreAudioCode.errorDescription(code)))
            let retry = NSMenuItem(title: Strings.tryAgain, action: #selector(retryAudio), keyEquivalent: "")
            retry.target = self
            menu.addItem(retry)
        }

        menu.addItem(.separator())

        // 3. Mode — three mutually-exclusive choices (radio-style checkmarks).
        menu.addItem(modeItem(Strings.modeOff, .off))
        menu.addItem(modeItem(Strings.modeAlways, .always))
        let auto = modeItem(Strings.modeAuto, .auto)
        menu.addItem(auto)

        menu.addItem(.separator())

        // 4. Volume — an embedded NSSlider. Enabled whenever monitoring isn't off.
        //    A jack-less mic (V3 Mini) has no monitor to set a level for, so the
        //    slider is left out rather than shown dead.
        if engine.deviceHasHeadphoneOutput {
            menu.addItem(volumeItem(enabled: engine.mode != .off))
            menu.addItem(.separator())
        }

        // 5. Voice — parametric EQ (creator path; needs SeirenFX).
        menu.addItem(inputMenuItem())
        menu.addItem(voiceMenuItem())
        menu.addItem(streamMixerMenuItem())

        menu.addItem(.separator())

        // 5b. Lighting — the Chroma ring, over the vendor HID channel. Hidden
        //     when the attached mic is a known model without one (V3 Mini):
        //     controls that can never apply are worse than none.
        if lightingApplies {
            menu.addItem(lightingMenuItem())
            menu.addItem(.separator())
        }

        // 6. Launch at login (SMAppService, macOS 13+). The status is read on
        //    every menu open, so a change made in System Settings shows up.
        let host = hostFacts()
        let login = Self.launchAtLoginItem(Self.launchAtLoginState(
            status: launchAtLoginStatus(), isAppBundle: host.isAppBundle))
        login.target = self
        menu.addItem(login)

        menu.addItem(.separator())

        // 7. Versions, the update check, and a bug report that needs no Swift toolchain.
        menu.addItem(disabledItem(Strings.versionLine(app: host.appVersion, installedFX: host.installedDriverDescription)))
        if let release = updateChecker.available {
            menu.addItem(Self.newReleaseItem(release, target: self))
        }
        let updateCheck = NSMenuItem(title: Strings.checkForUpdatesDaily,
                                     action: #selector(toggleUpdateCheck), keyEquivalent: "")
        updateCheck.target = self
        updateCheck.state = settings.updateCheckEnabled ? .on : .off
        menu.addItem(updateCheck)
        let copy = NSMenuItem(title: Strings.copyDiagnostics, action: #selector(copyDiagnostics), keyEquivalent: "")
        copy.target = self
        menu.addItem(copy)

        menu.addItem(.separator())

        // 8. Quit.
        let quit = NSMenuItem(title: Strings.quit,
                              action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    private func modeItem(_ title: String, _ mode: MonitorEngine.Mode) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(selectMode(_:)), keyEquivalent: "")
        item.target = self
        item.state = (settings.mode == mode) ? .on : .off
        item.representedObject = mode.rawValue
        return item
    }

    /// Human-readable device + state line for the top of the menu / tooltip.
    private func statusLine() -> String {
        Self.statusLine(state: engine.state, source: engine.activeSource, inputPreference: engine.inputPreference,
                        deviceHasHeadphoneOutput: engine.deviceHasHeadphoneOutput,
                        fxAvailable: engine.fxAvailable, otherInputsSupported: engine.otherInputsSupported,
                        driverChangeInProgress: driverChangeInProgress)
    }

    /// While a Seiren FX change waits for coreaudiod, the engine is held off
    /// and the line says why rather than describing that stopped engine.
    static func statusLine(state: MonitorEngine.State, source: MonitorEngine.InputDevice?,
                           inputPreference: MonitorEngine.InputPreference, deviceHasHeadphoneOutput: Bool,
                           fxAvailable: Bool, otherInputsSupported: Bool, driverChangeInProgress: Bool) -> String {
        if driverChangeInProgress { return Strings.statusRestartingAudio }
        let device = source?.name ?? Strings.defaultDeviceName
        if source?.isSeiren == false {
            switch state {
            case .running:
                return inputPreference == .automatic
                    ? Strings.statusNoSeirenUsing(device)
                    : Strings.statusProcessing(device)
            case .waiting:
                return inputPreference == .automatic
                    ? Strings.statusNoSeirenWillUse(device)
                    : Strings.statusStandby(device)
            default: break
            }
        }
        switch state {
        case .running:
            // A jack-less mic isn't being monitored - its voice is being
            // processed into Seiren FX for other apps. Say that instead.
            return deviceHasHeadphoneOutput
                ? Strings.statusMonitoring(device)
                : Strings.statusProcessing(device)
        case .waiting:
            return Strings.statusAutoWaiting
        case .noDevice:
            return fxAvailable && otherInputsSupported ? Strings.statusNoMicrophone : Strings.statusNoSeiren
        case .needsFX:
            return Strings.statusNeedsFX(device)
        case .permissionDenied:
            return Strings.statusPermissionDenied
        case .failed:
            return Strings.statusFailed
        case .stopped:
            return source.map { Strings.statusReady($0.name) } ?? Strings.statusOff
        }
    }

    /// A menu item hosting a slider under a small visible caption. The slider
    /// carries the full name as its accessibility label and tooltip, so the
    /// caption is hidden from accessibility to keep VoiceOver from reading it twice.
    /// Both are set on the cells: accessibility ignores a single-cell control and
    /// exposes its cell, and a setting made on the control never reaches the cell.
    static func sliderItem(caption: String, label: String, slider: PercentSlider) -> NSMenuItem {
        let item = NSMenuItem()
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 40))
        container.autoresizingMask = [.width]   // the menu sizes it to its own width

        let captionField = NSTextField(labelWithString: caption)
        captionField.frame = NSRect(x: 14, y: 22, width: 100, height: 14)
        captionField.font = .menuFont(ofSize: NSFont.smallSystemFontSize)
        captionField.textColor = .secondaryLabelColor
        captionField.cell?.setAccessibilityElement(false)
        container.addSubview(captionField)

        slider.frame = NSRect(x: 14, y: 4, width: 212, height: 19)
        slider.autoresizingMask = [.width]
        slider.toolTip = label
        slider.cell?.setAccessibilityLabel(label)
        container.addSubview(slider)

        item.view = container
        return item
    }

    static func disabledItem(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    func disabledItem(_ title: String) -> NSMenuItem {
        Self.disabledItem(title)
    }

    // MARK: - Actions

    @objc private func selectMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = MonitorEngine.Mode(rawValue: raw) else { return }
        applyMode(mode)
    }

    func applyMode(_ mode: MonitorEngine.Mode) {
        settings.mode = mode
        applySavedMode()
    }

    /// Hands the saved mode to the engine, which stays off while a driver
    /// change is under way. A permission answer can arrive after a later
    /// choice or during a driver change, so both are read when it does.
    func applySavedMode() {
        if settings.mode == .off || driverChangeInProgress {
            engine.setMode(.off)
            rebuildMenu()
        } else {
            // Both always/auto read the mic → ensure permission, then apply.
            requestMicrophoneAccess { [weak self] in
                guard let self else { return }
                self.engine.setMode(self.driverChangeInProgress ? .off : self.settings.mode)
                self.rebuildMenu()
            }
        }
    }

    @objc func systemDidWake() {
        EventLog.shared.log(category: .system, message: "system woke")
        systemAsleep = false
        updateStandbyAllowed()
        // The clock behind the wait after a failed start stops during sleep, so
        // the rest of that wait would still be ahead.
        engine.retryNow()
        mixer.retryNow()
        lighting.reassert()
    }

    @objc private func standbyConditionChanged(_ note: Notification) {
        let event: EventLog.Message
        switch note.name {
        case NSWorkspace.screensDidSleepNotification: screensAsleep = true; event = "screens slept"
        case NSWorkspace.screensDidWakeNotification: screensAsleep = false; event = "screens woke"
        case NSWorkspace.willSleepNotification: systemAsleep = true; event = "system will sleep"
        case NSWorkspace.sessionDidResignActiveNotification: sessionInactive = true; event = "session resigned active"
        case NSWorkspace.sessionDidBecomeActiveNotification: sessionInactive = false; event = "session became active"
        default: return
        }
        EventLog.shared.log(category: .system, message: event)
        updateStandbyAllowed()
    }

    private func updateStandbyAllowed() {
        guard settings.autoStandbyEnabled else {
            engine.setStandbyAllowed(false, reason: "disabled by preference")
            return
        }
        engine.setStandbyAllowed(!screensAsleep && !systemAsleep && !sessionInactive)
    }

    @objc private func toggleUpdateCheck() {
        settings.updateCheckEnabled.toggle()
        updateChecker.settingChanged()
        rebuildMenu()
    }

    @objc private func retryAudio() {
        engine.retryNow()
    }

    @objc private func quit() {
        NSApplication.shared.terminate(nil)
    }

    func presentError(_ message: String) {
        let alert = NSAlert()
        alert.messageText = Strings.errorTitle
        alert.informativeText = message
        alert.alertStyle = .warning
        _ = showAlert(alert)
    }

    /// Brings the app forward, then runs `alert`. The app has no Dock icon, so
    /// a dialog run without activating first can open behind the window the
    /// user is working in.
    @discardableResult
    static func runAlert(_ alert: NSAlert,
                         activate: () -> Void = { NSApp.activate(ignoringOtherApps: true) },
                         run: (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() })
        -> NSApplication.ModalResponse {
        activate()
        return run(alert)
    }
}
