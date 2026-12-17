import AppKit
import SwiftUI

@main @MainActor
final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let session = Session()
    private var status: NSStatusItem!
    private var window: NSWindow?

    static func main() {
        let application = NSApplication.shared
        let delegate = App()
        application.delegate = delegate
        withExtendedLifetime(delegate) { application.run() }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task {
            await session.shutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        session.updateShortcut = { [weak self] in
            guard let self else { return }
            status.button?.toolTip = "PromptVoice · Hold " + session.keys.label(.hold) + " · Toggle " + session.keys.label(.toggle)
        }
        session.updateShortcut()
        status.menu = NSMenu()
        status.menu?.delegate = self
        session.updateIcon = { [weak self] recording in
            let icon = NSImage(systemSymbolName: recording ? "record.circle.fill" : "waveform",
                               accessibilityDescription: recording ? "Recording" : "PromptVoice")
            self?.status.button?.image = icon
            self?.status.button?.contentTintColor = recording ? .systemRed : nil
        }
        session.updateIcon(false)
        session.start()
        show()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.autoenablesItems = false
        func item(_ title: String, _ action: Selector?, _ key: String = "") {
            let entry = NSMenuItem(title: title, action: action, keyEquivalent: key)
            entry.target = self
            entry.isEnabled = action != nil
            menu.addItem(entry)
        }
        item("PromptVoice  ·  " + session.message, nil)
        item("Hold to dictate     " + session.keys.label(.hold), nil)
        menu.addItem(.separator())
        if session.phase == .listening {
            item("Finish dictation", #selector(toggle))
            item("Cancel recording", #selector(cancel))
        } else if session.phase == .idle {
            item("Start dictation     " + session.keys.label(.toggle), #selector(toggle))
        }
        if !session.isBusy, !session.last.isEmpty {
            item("Copy last transcript", #selector(copyLast))
        }
        let microphone = NSMenuItem(title: "Microphone", action: nil, keyEquivalent: "")
        microphone.submenu = microphoneMenu()
        microphone.isEnabled = !session.isBusy
        menu.addItem(microphone)
        item("Open PromptVoice…", #selector(show))
        menu.addItem(.separator())
        item("Quit PromptVoice", #selector(quit), "q")
    }

    private func microphoneMenu() -> NSMenu {
        let menu = NSMenu(title: "Microphone")
        menu.autoenablesItems = false
        func add(_ name: String, uid: String, available: Bool = true) {
            let item = menu.addItem(withTitle: name, action: #selector(selectMicrophone(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = uid
            item.state = session.selectedInputUID == uid ? .on : .off
            item.isEnabled = available && !session.isBusy
        }
        add("System Default", uid: "")
        if !session.inputDevices.isEmpty { menu.addItem(.separator()) }
        for device in session.inputDevices { add(device.name, uid: device.id) }
        if session.selectedInputUnavailable {
            add(session.unavailableInputLabel, uid: session.selectedInputUID, available: false)
        }
        return menu
    }

    @objc private func selectMicrophone(_ sender: NSMenuItem) {
        if let uid = sender.representedObject as? String { session.selectInput(uid: uid) }
    }

    @objc private func toggle() { session.toggle() }
    @objc private func cancel() { session.cancel() }
    @objc private func copyLast() { session.copyLast() }
    @objc private func quit() { NSApp.terminate(nil) }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        show()
        return true
    }

    @objc private func show() {
        session.checkPermissions()
        if window == nil {
            let panel = NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .fullSizeContentView],
                                 backing: .buffered, defer: false)
            panel.title = "PromptVoice"
            panel.titleVisibility = .hidden
            panel.titlebarAppearsTransparent = true
            panel.isMovableByWindowBackground = true
            panel.isReleasedWhenClosed = false
            let view = NSHostingView(rootView: Dashboard(session: session))
            // The banner already leaves room for the transparent title bar.
            view.safeAreaRegions = []
            panel.contentView = view
            panel.setContentSize(view.fittingSize)
            panel.center()
            window = panel
        } else if let view = window?.contentView {
            window?.setContentSize(view.fittingSize)
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    func applicationDidBecomeActive(_ notification: Notification) { session.checkPermissions() }
}
