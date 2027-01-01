import AppKit
import SeirenKit

extension AppDelegate {
    /// Static color choices for the Lighting menu (name, hex).
    ///
    /// These are LED colors, not screen colors: the ring drives raw RGB
    /// emitters with no color management, so Razer's *brand* green (#44D62C,
    /// an sRGB value for displays) renders washed-out and dim there. The
    /// iconic Razer glow on the hardware itself is pure green - the same
    /// 00FF00 Synapse and openrazer use.
    private static let lightingPalette: [(String, String)] = [
        (Strings.lightingRazerGreen, "00FF00"), (Strings.lightingWhite, "FFFFFF"), (Strings.lightingRed, "FF0000"),
        (Strings.lightingOrange, "FF6A00"), (Strings.lightingYellow, "FFD400"), (Strings.lightingCyan, "00FFFF"),
        (Strings.lightingBlue, "0066FF"), (Strings.lightingPurple, "8A2BE2"), (Strings.lightingPink, "FF1493"),
    ]

    /// Show the Lighting submenu unless the only Seiren we can see is a model
    /// with no Chroma zone. With nothing attached it stays visible (with its
    /// "applies when connected" caption) so a V3 Pro owner can pre-set it.
    var lightingApplies: Bool {
        lighting.deviceConnected || lighting.attachedModel?.chromaLighting != false
    }

    /// The "Lighting ▸" submenu: effect picker, static colors, brightness.
    /// Choices apply immediately when the mic is attached and are re-asserted
    /// on every replug (device lighting state is volatile). Until the user
    /// picks something, the device's own lighting is left untouched.
    func lightingMenuItem() -> NSMenuItem {
        let item = NSMenuItem(title: Strings.lightingTitle, action: nil, keyEquivalent: "")
        item.submenu = Self.lightingMenu(lastError: lighting.lastError, deviceConnected: lighting.deviceConnected,
                                         current: settings.lightingState,
                                         waveReactsToSound: lighting.attachedModel?.waveReactsToSound ?? false,
                                         target: self)
        return item
    }

    static func lightingMenu(lastError: LightingError?, deviceConnected: Bool, current: LightingState?,
                             waveReactsToSound: Bool = false, target: AnyObject?) -> NSMenu {
        let submenu = NSMenu()
        submenu.autoenablesItems = false

        if lastError == .permissionDenied {
            submenu.addItem(disabledItem(Strings.lightingNeedsInputMonitoring))
            let open = NSMenuItem(title: Strings.lightingOpenInputMonitoringSettings,
                                  action: #selector(AppDelegate.openInputMonitoringSettings),
                                  keyEquivalent: "")
            open.target = target
            open.isEnabled = true
            submenu.addItem(open)
            submenu.addItem(.separator())
        } else if !deviceConnected {
            submenu.addItem(disabledItem(Strings.lightingAppliesWhenConnected))
            submenu.addItem(.separator())
        }

        func effectItem(_ title: String, _ effect: ChromaEffect) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: #selector(AppDelegate.selectLightingEffect(_:)),
                               keyEquivalent: "")
            i.target = target
            i.isEnabled = true
            i.state = (current?.effect == effect) ? .on : .off
            i.representedObject = Int(effect.rawValue)
            return i
        }

        submenu.addItem(effectItem(Strings.lightingSpectrum, .spectrum))
        submenu.addItem(effectItem(Strings.lightingBreathing, .breathing))
        submenu.addItem(effectItem(waveReactsToSound ? Strings.lightingSoundReactive : Strings.lightingWave, .wave))

        // Static ▸ color palette.
        let staticItem = NSMenuItem(title: Strings.lightingStatic, action: nil, keyEquivalent: "")
        staticItem.state = (current?.effect == .static) ? .on : .off
        let colors = NSMenu()
        colors.autoenablesItems = false
        for (name, hex) in Self.lightingPalette {
            let c = NSMenuItem(title: name, action: #selector(AppDelegate.selectLightingColor(_:)),
                               keyEquivalent: "")
            c.target = target
            c.isEnabled = true
            c.state = (current?.effect == .static && current?.color?.hex == hex) ? .on : .off
            c.representedObject = hex
            c.image = swatch(hex: hex)
            colors.addItem(c)
        }
        staticItem.submenu = colors
        submenu.addItem(staticItem)

        submenu.addItem(effectItem(Strings.lightingOff, .off))

        submenu.addItem(.separator())
        submenu.addItem(lightingBrightnessItem(percent: current?.brightnessPercent ?? 100, target: target))

        if deviceConnected, lastError != nil, lastError != .permissionDenied {
            submenu.addItem(.separator())
            submenu.addItem(disabledItem(Strings.lightingUnreachable))
            let retry = NSMenuItem(title: Strings.tryAgain, action: #selector(AppDelegate.retryLighting), keyEquivalent: "")
            retry.target = target
            submenu.addItem(retry)
        }

        return submenu
    }

    /// A small filled-circle color swatch for the palette items.
    private static func swatch(hex: String) -> NSImage? {
        guard let rgb = RGB(hex: hex) else { return nil }
        let size = NSSize(width: 14, height: 14)
        let image = NSImage(size: size, flipped: false) { rect in
            let color = NSColor(srgbRed: CGFloat(rgb.r) / 255,
                                green: CGFloat(rgb.g) / 255,
                                blue: CGFloat(rgb.b) / 255, alpha: 1)
            color.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).fill()
            return true
        }
        return image
    }

    static func lightingBrightnessItem(percent: Int, target: AnyObject?) -> NSMenuItem {
        let slider = PercentSlider(value: Double(percent),
                                   minValue: 0, maxValue: 100,
                                   target: target, action: #selector(lightingBrightnessChanged(_:)))
        // Not continuous: each change talks to the device, so send on release.
        slider.isContinuous = false
        slider.isEnabled = true
        return sliderItem(caption: Strings.lightingBrightnessCaption, label: Strings.lightingBrightnessLabel,
                          slider: slider)
    }

    @objc private func selectLightingEffect(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? Int,
              let effect = ChromaEffect(rawValue: UInt8(clamping: raw)) else { return }
        var state = settings.lightingState
            ?? LightingState(effect: effect, brightnessPercent: 100)
        state.effect = effect
        applyLighting(state)
    }

    @objc private func selectLightingColor(_ sender: NSMenuItem) {
        guard let hex = sender.representedObject as? String,
              let color = RGB(hex: hex) else { return }
        var state = settings.lightingState
            ?? LightingState(effect: .static, brightnessPercent: 100)
        state.effect = .static
        state.color = color
        applyLighting(state)
    }

    @objc private func lightingBrightnessChanged(_ sender: NSSlider) {
        // Brightness alone shouldn't force an effect on an untouched device,
        // but a bare brightness with no effect is meaningless — default to the
        // device's own spectrum effect in that case.
        var state = settings.lightingState
            ?? LightingState(effect: .spectrum, brightnessPercent: 100)
        state.brightnessPercent = Int(sender.doubleValue)
        applyLighting(state)
    }

    private func applyLighting(_ state: LightingState) {
        settings.lightingState = state
        lighting.apply(state)
        rebuildMenu()
    }

    @objc private func retryLighting() {
        lighting.reassert()
    }

    @objc private func openInputMonitoringSettings() {
        if let url = URL(string:
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            NSWorkspace.shared.open(url)
        }
    }
}
