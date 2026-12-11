import AppKit
import SwiftUI

@MainActor
final class PillWindowController: NSObject, NSWindowDelegate {
    private var panel: NSPanel?
    private let model: AppModel
    private var ignoreMove = false

    init(model: AppModel) {
        self.model = model
    }

    func show() {
        let panel = self.panel ?? makePanel()
        self.panel = panel
        applyStoredOrigin(panel)
        if !panel.isVisible {
            panel.orderFrontRegardless()
        }
    }

    func hide(silent: Bool = false) {
        guard !model.isPlacementMode else { return }
        if !silent, panel?.isVisible == true {
            PillSound.play(.action)
        }
        panel?.orderOut(nil)
    }

    var isVisible: Bool { panel?.isVisible == true }

    func resize(to size: CGSize) {
        guard let panel, size.width > 1, size.height > 1 else { return }
        ignoreMove = true
        defer { ignoreMove = false }

        var frame = panel.frame
        let midX = frame.midX
        let minY = frame.minY
        frame.size = NSSize(width: ceil(size.width), height: ceil(size.height))
        frame.origin.x = midX - frame.width / 2
        frame.origin.y = minY
        frame.origin = Self.clamped(frame.origin, size: frame.size)
        panel.setFrame(frame, display: true, animate: false)
    }

    func windowDidMove(_ notification: Notification) {
        guard !ignoreMove, let panel else { return }
        SettingsStore.shared.pillOrigin = panel.frame.origin
        model.pillWasPlaced = true
    }

    private func makePanel() -> NSPanel {
        let hosting = NSHostingView(rootView: Host(model: model))
        hosting.frame = NSRect(x: 0, y: 0, width: 140, height: 44)

        let panel = NonKeyPanel(
            contentRect: hosting.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.contentView = hosting
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isMovableByWindowBackground = true
        panel.delegate = self
        return panel
    }

    private func applyStoredOrigin(_ panel: NSPanel) {
        ignoreMove = true
        defer { ignoreMove = false }

        let size = panel.frame.size
        let origin = SettingsStore.shared.pillOrigin ?? Self.defaultOrigin(size: size)
        var frame = NSRect(origin: origin, size: size)
        frame.origin = Self.clamped(origin, size: size)
        panel.setFrameOrigin(frame.origin)
    }

    static func defaultOrigin(size: NSSize) -> NSPoint {
        let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 800)
        return NSPoint(
            x: visible.midX - size.width / 2,
            y: visible.minY + 64
        )
    }

    static func clamped(_ origin: NSPoint, size: NSSize) -> NSPoint {
        let screens = NSScreen.screens
        let screen = screens.first(where: {
            $0.visibleFrame.insetBy(dx: -40, dy: -40).contains(origin)
        }) ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 800)
        return NSPoint(
            x: min(max(origin.x, visible.minX + 8), visible.maxX - size.width - 8),
            y: min(max(origin.y, visible.minY + 8), visible.maxY - size.height - 8)
        )
    }
}

private final class NonKeyPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private struct PillSizeKey: PreferenceKey {
    static var defaultValue: CGSize = .zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        value = nextValue()
    }
}

private struct Host: View {
    @Bindable var model: AppModel

    var body: some View {
        PillView(
            caption: model.pillCaption,
            phase: model.phase,
            waveform: model.waveform,
            isHandsFree: model.isHandsFree,
            isPlacementMode: model.isPlacementMode,
            onConfirm: { model.toggleFromPill() },
            onCancel: { model.cancelFromPill() }
        )
        .fixedSize()
        .background(
            GeometryReader { geo in
                Color.clear.preference(key: PillSizeKey.self, value: geo.size)
            }
        )
        .onPreferenceChange(PillSizeKey.self) { size in
            model.resizePill(to: size)
        }
        .padding(.top, model.isPlacementMode ? 20 : 0)
    }
}
