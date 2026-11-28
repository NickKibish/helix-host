import AVFoundation
import AppKit
import CoreAudio
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var window: NSWindow!
    private var pluginView: NSView?
    private var plugin: PluginHost?
    private var audio: AudioIO?
    private let settings = AudioSettings()
    private var settingsWindow: NSWindow?
    private var saveTimer: Timer?
    private var lastSavedState: Data?
    private var statusText = "Audio not started"
    private var deviceListeners: [(AudioObjectPropertySelector, AudioObjectPropertyListenerBlock)] = []

    private lazy var stateURL: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Helix Host", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("PluginState.plist")
    }()

    // MARK: Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMenu()

        do {
            plugin = try PluginHost()
        } catch {
            fail(error)
            return
        }
        audio = AudioIO(plugin: plugin!)
        audio?.onSampleRateChange = { [weak self] in self?.restartAudio() }
        settings.onChange = { [weak self] in self?.restartAudio() }

        // Initialize Helix before audio starts so state can be restored and the UI shown even without audio.
        let rate = HAL.resolve(uid: settings.outputUID, input: false).map { HAL.nominalSampleRate($0.id) } ?? 48_000
        try? audio?.preparePlugin(sampleRate: rate > 0 ? rate : 48_000, stereoInput: settings.stereoInput)
        restoreState()
        createWindow()
        installDeviceListeners()

        requestMicrophoneAccess { [weak self] in self?.restartAudio() }

        saveTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.saveState() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        saveState()
        audio?.stop()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    // MARK: Plug-in state

    private func restoreState() {
        guard let plugin, let data = try? Data(contentsOf: stateURL) else { return }
        if plugin.restoreState(data) { lastSavedState = data }
    }

    private func saveState() {
        guard let data = plugin?.stateData(), data != lastSavedState else { return }
        do {
            try data.write(to: stateURL, options: .atomic)
            lastSavedState = data
        } catch {
            NSLog("Helix Host: failed to save state: \(error)")
        }
    }

    // MARK: Audio

    private func requestMicrophoneAccess(then start: @escaping () -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            start()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                DispatchQueue.main.async {
                    if !granted { self.showMicrophoneDeniedAlert() }
                    start()
                }
            }
        default:
            showMicrophoneDeniedAlert()
            start()
        }
    }

    private func restartAudio() {
        guard let audio else { return }
        do {
            try audio.start(config: settings.config)
            statusText = audio.running?.description ?? ""
        } catch {
            statusText = "Audio error: \(error.localizedDescription)"
        }
        NSLog("Helix Host: %@", statusText)
        window?.subtitle = statusText
        NotificationCenter.default.post(name: .audioStatusChanged, object: nil)
    }

    private func installDeviceListeners() {
        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDefaultOutputDevice] {
            var addr = HAL.address(selector)
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.devicesChanged() }
            if AudioObjectAddPropertyListenerBlock(HAL.system, &addr, .main, block) == noErr {
                deviceListeners.append((selector, block))
            }
        }
    }

    /// Restart only when the devices we would pick now differ from the ones running
    /// (an interface was plugged in/out, or the system default changed).
    private func devicesChanged() {
        NotificationCenter.default.post(name: .audioDevicesChanged, object: nil)
        guard let audio else { return }
        let wanted = AudioIO.resolvedUIDs(for: settings.config)
        if let running = audio.running, running.inputUID == wanted.input, running.outputUID == wanted.output { return }
        if audio.running == nil, wanted.output == nil { return }
        restartAudio()
    }

    // MARK: Window

    private func createWindow() {
        let view = plugin?.makeView() ?? placeholderView()
        pluginView = view
        let size = view.frame.size.width > 10 ? view.frame.size : NSSize(width: 900, height: 600)

        window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                          styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = plugin?.name ?? "Helix Host"
        window.subtitle = statusText
        window.delegate = self
        window.isReleasedWhenClosed = false

        let container = NSView(frame: NSRect(origin: .zero, size: size))
        view.frame.origin = .zero
        container.addSubview(view)
        window.contentView = container

        // Helix can change its own size (UI scale); follow it.
        view.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: view, queue: .main) { [weak self] _ in
            guard let self, let view = self.pluginView else { return }
            if self.window.contentView?.frame.size != view.frame.size {
                self.window.setContentSize(view.frame.size)
                view.setFrameOrigin(.zero)
            }
        }

        window.center()
        window.setFrameAutosaveName("HelixHostMainWindow")
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    private func placeholderView() -> NSView {
        let label = NSTextField(labelWithString: "Helix Native did not provide a Cocoa view.")
        label.alignment = .center
        label.frame = NSRect(x: 0, y: 280, width: 900, height: 40)
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        view.addSubview(label)
        return view
    }

    @objc private func showSettings(_ sender: Any?) {
        if settingsWindow == nil {
            let host = NSHostingController(rootView: SettingsView(settings: settings) { [weak self] in self?.statusText ?? "" })
            host.sizingOptions = [.preferredContentSize]
            let w = NSWindow(contentViewController: host)
            w.title = "Audio Settings"
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            settingsWindow = w
            w.center()
        }
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    // MARK: Menu

    private func buildMenu() {
        let main = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About Helix Host", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Audio Settings…", action: #selector(showSettings(_:)), keyEquivalent: ",").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Helix Host", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Helix Host", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        main.addItem(editItem)

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowItem.submenu = windowMenu
        main.addItem(windowItem)
        NSApp.windowsMenu = windowMenu

        NSApp.mainMenu = main
    }

    // MARK: Alerts

    private func fail(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "Helix Host can't start"
        alert.informativeText = error.localizedDescription
        alert.runModal()
        NSApp.terminate(nil)
    }

    private func showMicrophoneDeniedAlert() {
        let alert = NSAlert()
        alert.messageText = "No access to audio input"
        alert.informativeText = "Allow Helix Host in System Settings → Privacy & Security → Microphone, then restart the app. Until then the input is silent."
        alert.runModal()
    }
}
