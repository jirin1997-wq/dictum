import AppKit
import SwiftUI

/// Where a floating panel sits. `custom` = position the user dragged to (saved in UserDefaults).
enum PanelPosition: String, CaseIterable, Identifiable {
    case bottomCenter, bottomLeft, bottomRight, middleLeft, middleRight, topCenter, topLeft, topRight, custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .bottomCenter: "Dole uprostřed"
        case .bottomLeft: "Dole vlevo"
        case .bottomRight: "Dole vpravo"
        case .topCenter: "Nahoře uprostřed"
        case .topLeft: "Nahoře vlevo"
        case .topRight: "Nahoře vpravo"
        case .middleLeft: "Vlevo uprostřed"
        case .middleRight: "Vpravo uprostřed"
        case .custom: "Vlastní (přetažené)"
        }
    }
}

/// Floating, non-activating panels: the dictation HUD (✕ / waveform / ✓) and toast notifications.
@MainActor
final class FloatingPanels {
    private var hudPanel: NSPanel?
    private var toastPanel: NSPanel?
    private var toastTimer: Timer?

    // MARK: - Dictation HUD

    func showHUD(onConfirm: @escaping () -> Void, onCancel: @escaping () -> Void) {
        let hosting = NSHostingView(rootView: DictationHUDView(onConfirm: onConfirm, onCancel: onCancel))
        let panel = hudPanel ?? makePanel(key: "hud")
        panel.contentView = hosting
        panel.setContentSize(hosting.fittingSize)
        panel.hasShadow = true
        position(panel, key: "hud")
        panel.orderFrontRegardless()
        hudPanel = panel
    }

    func hideHUD() {
        hudPanel?.orderOut(nil)
    }

    // MARK: - Launcher

    private var launcherPanel: NSPanel?

    func showLauncher<V: View>(_ view: V) {
        let hosting = NSHostingView(rootView: view)
        let panel = launcherPanel ?? makePanel(key: "launcher")
        panel.contentView = hosting
        panel.setContentSize(hosting.fittingSize)
        position(panel, key: "launcher")
        panel.orderFrontRegardless()
        launcherPanel = panel
        LauncherState.shared.panel = panel
    }

    func hideLauncher() {
        launcherPanel?.orderOut(nil)
    }

    // MARK: - Toast

    func showToast(
        title: String,
        message: String,
        primary: (label: String, action: () -> Void)?,
        secondary: (label: String, action: () -> Void)?
    ) {
        let hosting = NSHostingView(rootView: ToastView(
            title: title,
            message: message,
            primary: primary.map { ToastAction(label: $0.label, action: $0.action) },
            secondary: secondary.map { ToastAction(label: $0.label, action: $0.action) }
        ))
        let panel = toastPanel ?? makePanel(key: "toast")
        panel.contentView = hosting
        panel.setContentSize(hosting.fittingSize)
        position(panel, key: "toast")
        panel.orderFrontRegardless()
        toastPanel = panel

        toastTimer?.invalidate()
        toastTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.toastPanel?.orderOut(nil) }
        }
    }

    /// Hides the toast now (the call came back while its end was being counted down).
    func hideToast() {
        toastTimer?.invalidate()
        toastTimer = nil
        toastPanel?.orderOut(nil)
    }

    // MARK: - Side prompt (meeting detected)

    private var promptPanel: NSPanel?
    private var promptTimer: Timer?

    /// Meeting card (name, split button Start Notetaker + menu). Placed by the prompt position setting. Hides after 25 s.
    func showMeetingPrompt(name: String, start: @escaping () -> Void, dismiss: @escaping () -> Void) {
        let hosting = NSHostingView(rootView: MeetingPromptView(name: name, start: start, dismiss: dismiss))
        let panel = promptPanel ?? makePanel(key: "prompt")
        panel.contentView = hosting
        panel.setContentSize(hosting.fittingSize)
        position(panel, key: "prompt")
        panel.orderFrontRegardless()
        promptPanel = panel

        promptTimer?.invalidate()
        promptTimer = Timer.scheduledTimer(withTimeInterval: 25, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.promptPanel?.orderOut(nil) }
        }
    }

    // MARK: - Helpers

    private func makePanel(key: String) -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 80),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

        // Dragged by the user: remember the spot as "custom". Programmatic moves are ignored
        // because no mouse button is pressed then.
        NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: panel, queue: .main) { note in
            guard NSEvent.pressedMouseButtons & 1 != 0, let moved = note.object as? NSPanel else { return }
            let origin = moved.frame.origin
            UserDefaults.standard.set(Double(origin.x), forKey: "\(key)X")
            UserDefaults.standard.set(Double(origin.y), forKey: "\(key)Y")
            UserDefaults.standard.set(PanelPosition.custom.rawValue, forKey: "\(key)Position")
        }
        return panel
    }

    /// Places the panel by the saved setting for `key` ("hud" or "toast").
    /// Defaults: HUD bottom center (above the Dock), toast top center.
    private func position(_ panel: NSPanel, key: String) {
        guard let frame = NSScreen.main?.visibleFrame else { return }
        let size = panel.frame.size
        let margin: CGFloat = 16
        // The launcher handle sits flush with the screen edge (its own 2 pt padding is the only gap); other panels keep the margin.
        let edge: CGFloat = key == "launcher" ? 0 : margin
        let defaultPosition: PanelPosition = {
            switch key {
            case "hud": return .bottomCenter
            case "launcher": return .bottomRight
            case "prompt": return .topRight
            default: return .topCenter
            }
        }()
        let saved = UserDefaults.standard.string(forKey: "\(key)Position")
        let position = saved.flatMap(PanelPosition.init(rawValue:)) ?? defaultPosition

        let bottomY = frame.minY + 90
        let topY = frame.maxY - size.height - margin
        let origin: NSPoint
        if key == "prompt", saved == nil {
            // Default for the meeting prompt: right edge, vertically centred, clear of the launcher.
            panel.setFrameOrigin(NSPoint(x: frame.maxX - size.width - margin, y: frame.midY - size.height / 2))
            return
        }
        switch position {
        case .bottomCenter: origin = NSPoint(x: frame.midX - size.width / 2, y: bottomY)
        case .bottomLeft: origin = NSPoint(x: frame.minX + edge, y: bottomY)
        case .bottomRight: origin = NSPoint(x: frame.maxX - size.width - edge, y: bottomY)
        case .topCenter: origin = NSPoint(x: frame.midX - size.width / 2, y: topY)
        case .topLeft: origin = NSPoint(x: frame.minX + edge, y: topY)
        case .topRight: origin = NSPoint(x: frame.maxX - size.width - edge, y: topY)
        case .middleLeft: origin = NSPoint(x: frame.minX + edge, y: frame.midY - size.height / 2)
        case .middleRight: origin = NSPoint(x: frame.maxX - size.width - edge, y: frame.midY - size.height / 2)
        case .custom:
            let x = UserDefaults.standard.double(forKey: "\(key)X")
            let y = UserDefaults.standard.double(forKey: "\(key)Y")
            origin = NSPoint(x: x, y: y)
        }
        panel.setFrameOrigin(origin)
        // Debug: where the panel really ends up, appended to Dictum/panel-debug.txt (the unified log is not readable here).
        let line = "\(Date()) panel=\(key) pos=\(position.rawValue) saved=\(saved ?? "-") size=\(NSStringFromSize(size)) origin=\(NSStringFromPoint(origin)) visible=\(NSStringFromRect(frame)) screen=\(NSStringFromRect(NSScreen.main?.frame ?? .zero))\n"
        let logURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Dictum/panel-debug.txt")
        try? FileManager.default.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = line.data(using: .utf8) {
            if let handle = try? FileHandle(forWritingTo: logURL) {
                handle.seekToEndOfFile()
                handle.write(data)
                try? handle.close()
            } else {
                try? data.write(to: logURL)
            }
        }
    }
}

// MARK: - Views

struct DictationHUDView: View {
    let onConfirm: () -> Void
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            HUDIconButton(systemName: "xmark", tint: .white.opacity(0.14), action: onCancel)

            VStack(spacing: 2) {
                Waveform(active: true, height: 26)
                    .frame(width: 120)
                Text(L10n.t("Diktuji"))
                    .font(.fig(10, .medium))
                    .foregroundStyle(.white.opacity(0.55))
            }

            HUDIconButton(systemName: "checkmark", tint: Theme.gradient, action: onConfirm)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Capsule().fill(Color.black.opacity(0.92)))
        .overlay(Capsule().stroke(.white.opacity(0.12), lineWidth: 1))
        // No SwiftUI shadow here: the hosting view clips it at the panel edge and leaves a grey box.
        // The window shadow (panel.hasShadow in showHUD) follows the pill's alpha instead.
        .padding(10)
    }
}

struct HUDIconButton<Fill: ShapeStyle>: View {
    let systemName: String
    let tint: Fill
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.fig(12, .bold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(Circle().fill(tint))
        }
        .buttonStyle(.plain)
    }
}

struct ToastAction {
    let label: String
    let action: () -> Void
}

struct ToastView: View {
    let title: String
    let message: String
    let primary: ToastAction?
    let secondary: ToastAction?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.yellow)
                Text(title)
                    .font(.fig(14, .semibold))
                    .foregroundStyle(.white)
            }
            Text(message)
                .font(.fig(12))
                .foregroundStyle(.white.opacity(0.6))
            HStack(spacing: 8) {
                if let primary {
                    Button(primary.label, action: primary.action)
                        .buttonStyle(ToastButtonStyle())
                }
                if let secondary {
                    Button(secondary.label, action: secondary.action)
                        .buttonStyle(ToastButtonStyle())
                }
            }
        }
        .padding(16)
        .frame(width: 380, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.black.opacity(0.92)))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(.white.opacity(0.1), lineWidth: 1))
        // The panel is only as large as its content: the padding has to hold the whole shadow, or the panel edge
        // cuts it into a grey rectangle around the toast (2026-12-02).
        .shadow(color: .black.opacity(0.3), radius: 14, y: 6)
        .padding(Self.shadowRoom)
    }

    /// Transparent room around the card for its shadow (radius 14, 6 down).
    static let shadowRoom: CGFloat = 32
}

struct ToastButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.fig(13, .semibold))
            .foregroundStyle(.black)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(Capsule().fill(Color(white: 0.96)))
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

/// Card for a detected call: name of the meeting, and a split button. The main part starts the notetaker,
/// the chevron opens a menu with "Nepřipomínat tuto schůzku".
struct MeetingPromptView: View {
    let name: String
    let start: () -> Void
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(L10n.t("Schůzka zjištěna"))
                    .font(.fig(15, .semibold))
                    .foregroundStyle(.white)
                Text(name)
                    .font(.fig(12))
                    .foregroundStyle(.white.opacity(0.6))
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            HStack(spacing: 0) {
                Button(action: start) {
                    HStack(spacing: 8) {
                        Image(systemName: "waveform")
                            .font(.system(size: 13, weight: .bold))
                        Text(L10n.t("Spustit Notetaker"))
                            .font(.fig(13, .semibold))
                    }
                    .foregroundStyle(.black)
                    .padding(.leading, 14)
                    .padding(.trailing, 12)
                    .padding(.vertical, 9)
                }
                .buttonStyle(.plain)
                Rectangle()
                    .fill(Color.black.opacity(0.15))
                    .frame(width: 1, height: 22)
                Menu {
                    Button(L10n.t("Nepřipomínat tuto schůzku"), action: dismiss)
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 9)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
            }
            .background(Capsule().fill(Color(red: 1.0, green: 0.98, blue: 0.80)))
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color(white: 0.08).opacity(0.94))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(.white.opacity(0.08), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.3), radius: 14, y: 6)
        // Room for the whole shadow inside the panel (see ToastView.shadowRoom).
        .padding(ToastView.shadowRoom)
        .fixedSize()
    }
}
