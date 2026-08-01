import AppKit
import Foundation
import AynCore

@MainActor
public final class AppController: NSObject, NSApplicationDelegate {
    private let store = CaptionStore()
    private let status = HUDStatus()
    private let pipeline: CaptionPipeline

    private var panel: HUDPanel?
    private var statusItem: NSStatusItem?
    private var capture: SystemAudioCapture?
    private var isListening = false
    /// How many times a starving stream is worth restarting, and what to say
    /// when it is not.
    private var recovery = CaptureRecovery()

    public override init() {
        pipeline = CaptionPipeline.app(store: store)
        super.init()
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        panel = HUDPanel(store: store, status: status) { [weak self] in
            self?.toggle()
        }
        panel?.show()
        installMenuBarItem()

        // Eager, at launch. Loading and warming is tens of seconds; doing it on
        // the first Listen means the first thing the button does is stall.
        Task { await prepareModels() }
    }

    private func prepareModels() async {
        status.phase = .loading("Loading")
        Log.write("prepareModels: start")
        do {
            try await pipeline.prepare { [weak self] stage, fraction in
                Task { @MainActor in
                    guard let self else { return }
                    self.status.phase =
                        fraction > 0 && fraction < 1
                        ? .downloading(stage, fraction)
                        : .loading(stage)
                }
            }
            status.phase = .idle
            Log.write("prepareModels: ready")
        } catch {
            Log.write("prepareModels: FAILED \(error.localizedDescription)")
            status.phase = .error(error.localizedDescription)
        }
    }

    private func toggle() {
        isListening ? stopListening() : startListening()
    }

    private func startListening() {
        guard case .idle = status.phase else { return }

        isListening = true
        recovery.beginSession()
        store.clear()
        status.phase = .loading("Starting")
        Log.write("startListening: begin")

        Task {
            await pipeline.begin()
            Log.write("startListening: pipeline ready, starting capture")
            let capture = SystemAudioCapture(
                onSamples: { [weak self] samples in
                    self?.pipeline.append(samples)
                },
                onEvent: { [weak self] event in
                    Log.write("capture event: \(event)")
                    Task { @MainActor in self?.handle(event) }
                }
            )
            self.capture = capture
            capture.start()
        }
    }

    private func stopListening() {
        isListening = false
        capture?.stop()
        capture = nil
        // Not `.idle` yet. `startListening` gates on `.idle` and `finish` is
        // asynchronous, so going idle here lets a second Listen run `begin`
        // against a pipeline that is still draining — which replaces the queues
        // that drain is waiting on and strands the keep-warm task, leaving an
        // inference firing every 20 s for the rest of the process. A busy phase
        // holds the button until the last caption has landed.
        status.phase = .loading("Stopping")
        Task {
            await pipeline.finish()
            status.phase = .idle
            Log.write("stopListening: drained")
        }
    }

    private func handle(_ event: CaptureEvent) {
        switch recovery.response(to: event) {
        case .listening:
            status.phase = .listening

        case .restart:
            capture?.stop()
            capture?.start()

        case .fail(let message):
            isListening = false
            status.phase = .error(message)

        case .failAndOpenSettings(let message):
            isListening = false
            status.phase = .error(message)
            openScreenRecordingSettings()
        }
    }

    private func openScreenRecordingSettings() {
        guard
            let url = URL(
                string:
                    "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
        else { return }
        NSWorkspace.shared.open(url)
    }

    private func installMenuBarItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = "ع"

        let menu = NSMenu()
        menu.addItem(
            NSMenuItem(title: "Show / Hide HUD", action: #selector(toggleHUD), keyEquivalent: "h"))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(quit), keyEquivalent: "q"))
        for menuItem in menu.items { menuItem.target = self }

        item.menu = menu
        statusItem = item
    }

    @objc private func toggleHUD() {
        guard let panel else { return }
        panel.isVisible ? panel.hide() : panel.show()
    }

    @objc private func quit() {
        NSApplication.shared.terminate(nil)
    }
}
