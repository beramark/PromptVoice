import SwiftUI
import AppKit
@MainActor
final class Overlay {
    private let panel: NSPanel
    private var hide: Task<Void, Never>?

    init(session: Session) {
        panel = NSPanel(contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.contentView = NSHostingView(rootView: RecordingHUD(session: session))
    }

    func teardown() {
        hide?.cancel()
        hide = nil
        panel.orderOut(nil)
        panel.contentView = nil
    }

    func show(temporary: Bool = false) {
        hide?.cancel()
        guard let area = NSScreen.main?.visibleFrame else { return }
        panel.setFrame(NSRect(x: area.midX - 172, y: area.minY + 40, width: 344, height: 54), display: true)
        panel.orderFrontRegardless()
        if temporary {
            hide = Task { [weak self] in
                try? await Task.sleep(for: .seconds(2))
                if !Task.isCancelled { self?.panel.orderOut(nil) }
            }
        }
    }
}
