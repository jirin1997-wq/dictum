import AppKit
import SwiftUI

/// Hover state of the launcher, shared so the panel and its views agree.
final class LauncherState: ObservableObject {
    static let shared = LauncherState()
    @Published var expanded = false
    /// Button under the pointer; its label bubble is shown to the left of it.
    @Published var hovered: String?
    /// The pointer is on or near the collapsed handle: the recording counter shows only then, so it stays out of the way.
    @Published var nearHandle = false
    /// The "Notetaker stopped" banner, shown for a few seconds after a meeting recording ends.
    @Published var stopNotice: StopNotice?
    private var noticeWork: [DispatchWorkItem] = []

    struct StopNotice: Equatable {
        let title: String
        /// Why it stopped ("Hovor skončil.") or what happens now ("Dokončuji přepis…").
        let detail: String
        /// False while the recording handle turns into the banner (waveform), true once it shows the check mark.
        var done: Bool
        /// The recording stopped because the meeting ended: the banner offers to go on recording.
        var resumable = false
    }
    private var resumeAction: (() -> Void)?
    /// How long a banner with the resume button stays.
    static let resumableDuration: TimeInterval = 12

    /// How long the banner stays, and when its waveform turns into the check mark.
    static let noticeDuration: TimeInterval = 4.2
    static let noticeMorph: TimeInterval = 0.65

    /// The recording handle grows into a banner "Notetaker zastaven" with the waveform, the waveform turns into a check
    /// mark, and after `noticeDuration` the banner slides back into the idle handle. A new stop restarts it.
    func showStopped(detail: String, onResume: (() -> Void)? = nil) {
        noticeWork.forEach { $0.cancel() }
        noticeWork.removeAll()
        resumeAction = onResume
        hovered = nil
        insideSince = nil
        outsideSince = nil
        if expanded { withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { expanded = false } }
        withAnimation(.spring(response: 0.45, dampingFraction: 0.78)) {
            stopNotice = StopNotice(title: L10n.t("Notetaker zastaven"), detail: detail, done: false, resumable: onResume != nil)
        }
        let morph = DispatchWorkItem { [weak self] in
            withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) { self?.stopNotice?.done = true }
        }
        let hide = DispatchWorkItem { [weak self] in self?.hideStopped() }
        noticeWork = [morph, hide]
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.noticeMorph, execute: morph)
        DispatchQueue.main.asyncAfter(deadline: .now() + (onResume != nil ? Self.resumableDuration : Self.noticeDuration), execute: hide)
    }

    /// The resume button of the banner: the banner goes, the recording goes on (AppModel.resumeMeeting).
    func resume() {
        let action = resumeAction
        hideStopped()
        action?()
    }

    func hideStopped() {
        noticeWork.forEach { $0.cancel() }
        noticeWork.removeAll()
        resumeAction = nil
        guard stopNotice != nil else { return }
        withAnimation(.spring(response: 0.4, dampingFraction: 0.9)) { stopNotice = nil }
    }
    /// The launcher panel, set by FloatingPanels. Its frame tells where the handle and the pill are on screen.
    weak var panel: NSPanel? {
        didSet { if panel != nil { watchPointer() } }
    }
    private var watchTimer: Timer?
    /// Since when the pointer has been near the closed handle, or away from the open pill.
    private var insideSince: Date?
    private var outsideSince: Date?

    /// Size of the open pill before scaling: three 48 pt buttons, 10 pt gaps, 9 pt padding.
    static let pillSize = CGSize(width: 66, height: 182)
    /// Gap between the open pill and the screen edge, before scaling. The grey bar stays flush with the edge,
    /// so the pointer thrown to the edge still finds it.
    static let pillInset: CGFloat = 8
    /// Closed handle before scaling: as wide as the recording handle, as tall as the idle bar (6 × 56 pt).
    /// The recording handle is 30 % larger than the first 17 × 40, which was hard to see and to hit (2026-11-25).
    static let handleSize = CGSize(width: 22, height: 56)
    /// Gap between the recording handle and the screen edge, so it does not look cut off by the edge.
    static let handleInset: CGFloat = 5
    /// The pill opens when the pointer rests this close to the closed handle (screen points).
    static let openMargin: CGFloat = 48
    /// The pointer must stay in that zone this long before the pill opens.
    static let openDelay: TimeInterval = 0.25
    /// The pill stays open while the pointer is this close to it, the screen edge beyond it included.
    static let keepOpenMargin: CGFloat = 24
    /// The pointer must stay outside that zone this long before the pill closes.
    static let closeDelay: TimeInterval = 0.4

    /// Screen area that opens the closed pill: the handle plus `openMargin` on every side. `panel` is the launcher
    /// panel's frame; the handle sits at its trailing edge, vertically centred. `handleScale` is the handle size
    /// setting (Settings → Vzhled), `scale` the launcher size. It lies inside `keepOpenZone`, so the pill that
    /// opens under the pointer never closes at once.
    static func openZone(panel: NSRect, scale: CGFloat, handleScale: CGFloat) -> NSRect {
        let width = handleSize.width * handleScale * scale
        let height = handleSize.height * handleScale * scale
        let inset = handleInset * scale
        return NSRect(x: panel.maxX - width - inset - openMargin,
                      y: panel.midY - height / 2 - openMargin,
                      width: width + inset + 2 * openMargin,
                      height: height + 2 * openMargin)
    }

    /// Screen area that keeps the open pill open: the pill plus `keepOpenMargin` on every side. `panel` is the
    /// launcher panel's frame; the pill sits at its trailing edge, vertically centred.
    /// Until 2026-11-23 the pill closed on SwiftUI's hover exit. At the screen edge, beside the pill, that exit
    /// fired while the pill was still sliding in, the grey bar came back under the pointer and opened it again:
    /// the launcher kept sliding out and in. Now only the pointer position against these zones counts.
    static func keepOpenZone(panel: NSRect, scale: CGFloat) -> NSRect {
        let width = pillSize.width * scale
        let height = pillSize.height * scale
        let inset = pillInset * scale
        // From the margin left of the pill to the margin right of the panel: the gap at the edge counts as "on the pill".
        return NSRect(x: panel.maxX - inset - width - keepOpenMargin,
                      y: panel.midY - height / 2 - keepOpenMargin,
                      width: width + inset + 2 * keepOpenMargin,
                      height: height + 2 * keepOpenMargin)
    }

    /// Checks the pointer every 0.1 s while the launcher panel exists: opens the pill once the pointer has rested
    /// in `openZone` for `openDelay`, closes it once the pointer has been outside `keepOpenZone` for `closeDelay`.
    private func watchPointer() {
        watchTimer?.invalidate()
        insideSince = nil
        outsideSince = nil
        watchTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            self?.checkPointer()
        }
        // Runs all day: some slack lets macOS fold its wake-ups into others.
        watchTimer?.tolerance = 0.03
    }

    private func checkPointer() {
        guard let panel else {
            watchTimer?.invalidate()
            watchTimer = nil
            return
        }
        guard panel.isVisible else {
            // Hidden launcher (turned off in Settings): it shows up closed next time.
            insideSince = nil
            outsideSince = nil
            if expanded { expanded = false }
            return
        }
        let defaults = UserDefaults.standard
        let scale = LauncherView.scale(for: defaults.string(forKey: "launcherSize") ?? LauncherView.defaultSize)
        let handleScale = CGFloat(defaults.object(forKey: "launcherHandlePercent") as? Int ?? 90) / 100
        let pointer = NSEvent.mouseLocation
        let now = Date()

        if !expanded {
            outsideSince = nil
            // The banner sits where the handle was: resting on it must not open the pill over it.
            guard stopNotice == nil else {
                insideSince = nil
                return
            }
            let near = Self.openZone(panel: panel.frame, scale: scale, handleScale: handleScale).contains(pointer)
            if near != nearHandle { withAnimation(.easeOut(duration: 0.15)) { nearHandle = near } }
            guard near else {
                insideSince = nil
                return
            }
            guard let since = insideSince else {
                insideSince = now
                return
            }
            guard now.timeIntervalSince(since) >= Self.openDelay else { return }
            insideSince = nil
            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { expanded = true }
            return
        }

        insideSince = nil
        if nearHandle { nearHandle = false }
        if Self.keepOpenZone(panel: panel.frame, scale: scale).contains(pointer) {
            outsideSince = nil
            return
        }
        guard let since = outsideSince else {
            outsideSince = now
            return
        }
        guard now.timeIntervalSince(since) >= Self.closeDelay else { return }
        outsideSince = nil
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { expanded = false }
        hovered = nil
    }
}

/// Floating launcher. Collapsed it is a small grey handle at the screen edge;
/// hovering it expands the pill with dictation, meeting and open-Dictum buttons.
/// Shown only when enabled in Settings → Vzhled.
struct LauncherView: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var state = LauncherState.shared
    @AppStorage("launcherSize") private var sizeRaw: String = LauncherView.defaultSize
    /// Size of the collapsed handle in percent of its base size. Set in Settings → Vzhled.
    @AppStorage("launcherHandlePercent") private var handlePercent: Int = 90
    private var handleScale: CGFloat { CGFloat(handlePercent) / 100 }

    /// Size choices in Settings → Vzhled. Scales the whole launcher, buttons and labels included.
    static let defaultSize = "medium"
    static let sizes: [(value: String, label: String, scale: CGFloat)] = [
        ("small", "Malá", 0.8),
        ("medium", "Střední", 0.86),
        ("large", "Velká", 1.25)
    ]
    static func scale(for raw: String) -> CGFloat {
        sizes.first { $0.value == raw }?.scale ?? 1.0
    }
    private var scale: CGFloat { Self.scale(for: sizeRaw) }

    /// Fixed panel size: the handle and the expanded pill both fit inside it.
    /// Wide enough for the pill and the label bubble that opens to its left.
    static let panelWidth: CGFloat = 300
    static let panelHeight: CGFloat = 244

    var body: some View {
        ZStack(alignment: .trailing) {
            if state.expanded {
                pill
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            } else if let notice = state.stopNotice {
                // Grows out of the recording handle at the edge, slides back into it when it goes.
                stoppedBanner(notice)
                    .transition(.asymmetric(
                        insertion: .scale(scale: 0.25, anchor: .trailing).combined(with: .opacity),
                        removal: .move(edge: .trailing).combined(with: .opacity)))
            } else {
                handle
                    .transition(.opacity)
            }
        }
        .frame(width: Self.panelWidth, height: Self.panelHeight, alignment: .trailing)
        // Scale around the trailing middle: the panel gets the scaled size, so nothing is clipped.
        .scaleEffect(scale, anchor: .trailing)
        .frame(width: Self.panelWidth * scale, height: Self.panelHeight * scale, alignment: .trailing)
        // Hover is handled by the handle and the pill separately (see LauncherState), so the panel never opens by accident.
        .onAppear {
            // Development aid: DICTUM_LAUNCHER_DEMO opens the pill with one label, for checking the look.
            if ProcessInfo.processInfo.environment["DICTUM_LAUNCHER_DEMO"] == "stopped" {
                state.showStopped(detail: L10n.t("Hovor skončil."))
            } else if ProcessInfo.processInfo.environment["DICTUM_LAUNCHER_DEMO"] != nil {
                state.expanded = true
                // The pointer is not over the panel in this demo, so the label is set after the hover callback.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { state.hovered = "dictate" }
            }
        }
    }

    /// Collapsed: a thin grey tab, subdued, so it stays out of the way.
    /// While a meeting records it becomes a small dark pill with the animated waveform, visible without hovering.
    /// The pill opens when the pointer rests on the grey bar, or within 48 pt of it, for a moment.
    private var handle: some View {
        Group {
            if model.isMeetingRecording {
                recordingHandle
            } else {
                idleHandle
            }
        }
        .contentShape(Rectangle())
        // Opening is driven by the pointer position near the handle (LauncherState.checkPointer).
    }

    /// The recording handle; the counter beside it appears only while the pointer is on or near the handle
    /// (the user found a counter that is always there distracting, 2026-12-04).
    private var recordingHandle: some View {
        HStack(spacing: 6) {
            if state.nearHandle, let start = model.recordingClockStart {
                recordingCounter(start)
            }
            recordingCapsule
        }
    }

    /// "12:34" in green on the dark recording colour, next to the handle. Clicks pass to the handle's own area only.
    private func recordingCounter(_ start: Date) -> some View {
        RecordingClock(start: start, size: 12 * handleScale, color: Theme.accent)
            .padding(.horizontal, 8 * handleScale)
            .padding(.vertical, 4 * handleScale)
            .background(Capsule().fill(Color.black.opacity(0.92)))
            .overlay(Capsule().stroke(Theme.accent.opacity(0.35), lineWidth: 1))
            .shadow(color: .black.opacity(0.25), radius: 4, x: -1, y: 1)
            .allowsHitTesting(false)
            .transition(.opacity)
    }

    private var recordingCapsule: some View {
        // Green ring = recording. Animated waveform on top, stop square below (click the handle to stop).
        Capsule()
            .fill(Color.black.opacity(0.92))
            .overlay(Capsule().stroke(Theme.accent, lineWidth: 2))
            .overlay(
                VStack(spacing: 4) {
                    Image(systemName: "waveform")
                        .font(.system(size: 9 * handleScale, weight: .semibold))
                        .foregroundStyle(Theme.red)
                        .symbolEffect(.variableColor.iterative, isActive: true)
                    Image(systemName: "stop.fill")
                        .font(.system(size: 6.5 * handleScale, weight: .bold))
                        .foregroundStyle(.white.opacity(0.8))
                }
            )
            .frame(width: 22 * handleScale, height: 52 * handleScale)
            .shadow(color: Theme.accent.opacity(0.35), radius: 5, x: -1, y: 1)
            .contentShape(Capsule())
            .onTapGesture { model.toggleMeeting() }
            .padding(.trailing, LauncherState.handleInset)
            .help(L10n.t("Nahrávám schůzku. Klik ukončí nahrávání."))
    }

    /// "Notetaker zastaven": the dark recording capsule widened, the red waveform turning into a green check mark.
    /// A click opens Dictum (the meeting is being finished there) and hides the banner.
    private func stoppedBanner(_ notice: LauncherState.StopNotice) -> some View {
        HStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(notice.done ? Theme.accent : Color.white.opacity(0.08))
                Image(systemName: notice.done ? "checkmark" : "waveform")
                    .font(.system(size: notice.done ? 13 : 12, weight: .bold))
                    .foregroundStyle(notice.done ? Color.black : Theme.red)
                    .contentTransition(.symbolEffect(.replace))
            }
            .frame(width: 30, height: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text(notice.title)
                    .font(.fig(13, .semibold))
                    .foregroundStyle(.white)
                Text(notice.detail)
                    .font(.fig(11))
                    .foregroundStyle(.white.opacity(0.65))
                    .lineLimit(2)
            }
            .frame(maxWidth: notice.resumable ? 150 : 190, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            if notice.resumable {
                Button { state.resume() } label: {
                    Text(L10n.t("Pokračovat"))
                        .font(.fig(12, .semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Capsule().fill(Theme.accent))
                }
                .buttonStyle(.plain)
                .help(L10n.t("Nahrávat dál do stejné schůzky"))
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, 16)
        .padding(.vertical, 8)
        .background(Capsule().fill(Color.black.opacity(0.92)))
        .overlay(Capsule().stroke(notice.done ? Theme.accent : Theme.red.opacity(0.7), lineWidth: 1.5))
        .shadow(color: (notice.done ? Theme.accent : Theme.red).opacity(0.3), radius: 6, x: -1, y: 1)
        .contentShape(Capsule())
        .onTapGesture {
            state.hideStopped()
            model.openMainWindow()
        }
        .padding(.trailing, LauncherState.handleInset)
        .help(L10n.t("Otevřít Dictum"))
    }

    private var idleHandle: some View {
        Capsule()
            .fill(
                LinearGradient(
                    colors: [Color(white: 0.62), Color(white: 0.42)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            .opacity(0.85)
            // Longer and narrower than the first 8 × 40, and off the edge like the recording handle (2026-11-25).
            .frame(width: 6 * handleScale, height: 56 * handleScale)
            .shadow(color: .black.opacity(0.25), radius: 4, x: -1, y: 1)
            .padding(.trailing, LauncherState.handleInset)
    }

    /// Expanded: the dark pill with the three actions.
    private var pill: some View {
        VStack(spacing: 10) {
            launcherButton(
                id: "dictate",
                symbol: "mic.fill",
                active: model.isDictating,
                label: Self.dictateLabel(),
                help: Self.dictateHelp()
            ) { model.toggleDictationTap() }

            launcherButton(
                id: "meeting",
                symbol: "record.circle",
                active: model.isMeetingRecording,
                label: model.isMeetingRecording ? L10n.t("Ukončit Notetaker") : L10n.t("Spustit Notetaker"),
                help: L10n.t("Schůzka"),
                live: model.isMeetingRecording,
                since: model.isMeetingRecording ? model.recordingClockStart : nil
            ) { model.toggleMeeting() }

            launcherButton(
                id: "open",
                symbol: "doc.text",
                active: false,
                label: L10n.t("Otevřít Dictum"),
                help: L10n.t("Otevřít Dictum")
            ) { model.openMainWindow() }
        }
        .padding(9)
        .background(
            RoundedRectangle(cornerRadius: 34, style: .continuous)
                .fill(Color(white: 0.16).opacity(0.96))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 34, style: .continuous)
                .stroke(.white.opacity(0.1), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.35), radius: 14, y: 6)
        .padding(.trailing, LauncherState.pillInset)
        // Closing is driven by the pointer position (LauncherState.checkPointer), not by hover exit events.
    }

    /// "Diktovat Pravý ⌥": the dictation key set in Settings (the same one the dictation page shows), read each time the
    /// pill is drawn, so a changed key shows at once. Was "Diktovat fn" whatever the key.
    static func dictateLabel(_ bindings: [ShortcutBinding] = ShortcutStore.load()) -> String {
        let keys = DictationView.dictationShortcut(bindings).caps.joined(separator: " ")
        return keys.isEmpty ? L10n.t("Diktovat") : L10n.f("Diktovat %@", keys)
    }

    static func dictateHelp(_ bindings: [ShortcutBinding] = ShortcutStore.load()) -> String {
        let keys = DictationView.dictationShortcut(bindings).caps.joined(separator: " ")
        return keys.isEmpty ? L10n.t("Diktovat") : L10n.f("Diktovat (klávesa %@)", keys)
    }

    private func launcherButton(id: String, symbol: String, active: Bool, label: String, help: String, live: Bool = false,
                                since: Date? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Group {
                if live {
                    // Recording: the same waveform symbol as the menu bar, animated.
                    Image(systemName: "waveform")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(Theme.red)
                        .symbolEffect(.variableColor.iterative, isActive: true)
                } else {
                    Image(systemName: symbol)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(active ? Theme.red : Color.white)
                }
            }
            .frame(width: 48, height: 48)
            .background(Circle().fill(Color.black))
            .overlay(Circle().stroke(active ? Theme.red.opacity(0.7) : Color.clear, lineWidth: 1.5))
        }
        .buttonStyle(.plain)
        .help(help)
        .onHover { inside in
            withAnimation(.easeOut(duration: 0.15)) {
                if inside {
                    state.hovered = id
                } else if state.hovered == id {
                    state.hovered = nil
                }
            }
        }
        // Label bubble to the left of the button, like the Flow launcher.
        .overlay(alignment: .leading) {
            // While recording, the open pill shows "Ukončit Notetaker 12:34" beside the meeting button until the
            // pointer rests on another button, so the counter seen on the handle does not vanish when the pill opens.
            if state.hovered == id || (since != nil && state.expanded && state.hovered == nil) {
                HStack(spacing: 8) {
                    Text(label)
                        .font(.fig(15, .semibold))
                        .foregroundStyle(.white)
                    // The recording's counter beside "Ukončit Notetaker".
                    if let since {
                        RecordingClock(start: since, size: 13, color: Theme.accent)
                    }
                }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Capsule().fill(Color.black))
                    .overlay(Capsule().stroke(.white.opacity(0.1), lineWidth: 1))
                    .fixedSize()
                    // Right-aligned in a 220 pt box that ends 12 pt left of the button (button leading = 0).
                    .frame(width: 220, alignment: .trailing)
                    .offset(x: -232)
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
        }
    }
}
