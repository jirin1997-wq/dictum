import AppKit
import ApplicationServices
import CoreGraphics
import SwiftUI

/// "Set up Notetaker" card on the overview: four steps, each done when its condition holds.
/// The card stays until every step is done, so a new user sees what is still missing.
struct SetupChecklistCard: View {
    @ObservedObject var model: AppModel
    /// Sidebar version: short titles only (details as tooltips), hidden once every step is done,
    /// and the model download shown while it runs.
    var compact = false

    private struct Step: Identifiable {
        let id: String
        let title: String
        let detail: String
        let done: Bool
        let action: (() -> Void)?
    }

    private var steps: [Step] {
        [
            Step(
                id: "try",
                title: L10n.t("Vyzkoušet Notetaker"),
                detail: L10n.t("Nahrej schůzku. Přepis najdeš v Schůzkách."),
                done: !model.meetings.isEmpty,
                action: { model.section = .meetings }
            ),
            Step(
                id: "calendar",
                title: L10n.t("Připojit kalendář"),
                detail: L10n.t("Schůzky z Teams jsou v Outlook / Microsoft 365 kalendáři. Google kalendář jde také."),
                done: model.systemCalendarAllowed || model.outlookConnected || model.account != nil,
                action: { Self.openConnections(model) }
            ),
            Step(
                id: "import",
                title: L10n.t("Importovat starší schůzky"),
                detail: L10n.t("Přepisy (.md) nebo nahrávky (wav, m4a, mp3). Z nahrávky vznikne přepis se mluvčími."),
                done: UserDefaults.standard.bool(forKey: "importedMeetings"),
                action: { model.section = .meetings; model.importMeetingsFromPanel() }
            ),
            Step(
                id: "permissions",
                title: L10n.t("Oprávnění"),
                detail: L10n.t("Mikrofon, Usnadnění přístupu a nahrávání systémového zvuku."),
                done: AXIsProcessTrusted() && CGPreflightScreenCaptureAccess(),
                action: { Self.openPermissions(model) }
            ),
            Step(
                id: "summaries",
                title: L10n.t("Názvy a souhrny"),
                detail: L10n.t("Stáhni Ollamu z ollama.com, model pak stáhneš v Nastavení → Propojení jedním tlačítkem. Nebo zapni Claude."),
                // Either language model writes the titles and summaries; without one the rules do.
                done: LanguageModel.isAvailable || MeetingSummarizer.unavailableReason() == nil,
                action: { Self.openConnections(model) }
            )
        ]
    }

    var body: some View {
        if compact {
            compactBody
        } else {
            fullBody
        }
    }

    @ViewBuilder
    private var compactBody: some View {
        let all = steps
        let finished = all.filter(\.done).count
        if finished < all.count || !model.modelReady {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(L10n.t("Nastavení Notetakeru"))
                        .font(.fig(13, .semibold))
                    Spacer(minLength: 4)
                    Text("\(finished)/\(all.count)")
                        .font(.fig(11))
                        .foregroundStyle(.secondary)
                }
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.primary.opacity(0.08))
                        Capsule()
                            .fill(Theme.accentDeep)
                            .frame(width: proxy.size.width * CGFloat(finished) / CGFloat(max(all.count, 1)))
                    }
                }
                .frame(height: 5)
                if !model.modelReady && model.lastError != nil {
                    Button(L10n.t("Zkusit znovu")) { model.loadModel() }
                        .buttonStyle(PaletteButtonStyle(prominent: true))
                        .controlSize(.small)
                } else if !model.modelReady {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(model.modelProgress > 0 && model.modelProgress < 1
                             ? L10n.f("Stahuji model %d %%", Int(model.modelProgress * 100))
                             : L10n.t("Načítám model…"))
                            .font(.fig(12))
                            .foregroundStyle(.secondary)
                    }
                }
                // Only what is still to do, at most three steps, so the sidebar keeps room for the pages.
                let open = all.filter { !$0.done }
                ForEach(Array(open.prefix(3))) { step in
                    Button {
                        if !step.done { step.action?() }
                    } label: {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: step.done ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 15))
                                .foregroundStyle(step.done ? Theme.accentDeep : Color.secondary)
                            Text(step.title)
                                .font(.fig(12))
                                .foregroundStyle(step.done ? Color.secondary : Color.primary)
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(step.done || step.action == nil)
                    .help(step.detail)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.primary.opacity(0.06), lineWidth: 1))
        }
    }

    private var fullBody: some View {
        let all = steps
        let finished = all.filter(\.done).count
        return GlassCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text(L10n.t("Nastavení Notetakeru"))
                        .font(.fig(16, .semibold))
                    Spacer()
                    Text("\(finished)/\(all.count)")
                        .font(.fig(12, .semibold))
                        .foregroundStyle(.secondary)
                }
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.primary.opacity(0.08))
                        Capsule()
                            .fill(Theme.accentDeep)
                            .frame(width: proxy.size.width * CGFloat(finished) / CGFloat(max(all.count, 1)))
                    }
                }
                .frame(height: 6)
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(all) { step in
                        row(step)
                    }
                }
            }
        }
    }

    private func row(_ step: Step) -> some View {
        Button {
            if !step.done { step.action?() }
        } label: {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: step.done ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(step.done ? Theme.accentDeep : .secondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text(step.title)
                        .font(.fig(14, .semibold))
                        .foregroundStyle(step.done ? .secondary : .primary)
                    Text(step.detail)
                        .font(.fig(12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(step.done || step.action == nil)
    }

    private static func openConnections(_ model: AppModel) {
        UserDefaults.standard.set(PreferencesView.Category.connections.rawValue, forKey: "preferencesCategory")
        model.section = .settings
    }

    private static func openPermissions(_ model: AppModel) {
        UserDefaults.standard.set(PreferencesView.Category.permissions.rawValue, forKey: "preferencesCategory")
        model.section = .settings
    }
}
