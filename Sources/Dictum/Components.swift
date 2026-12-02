import SwiftUI

// MARK: - Buttons

/// Palette button: deep-teal capsule when prominent, soft tinted capsule otherwise.
/// Replaces the system button look everywhere in the app.
struct PaletteButtonStyle: ButtonStyle {
    var prominent = false

    func makeBody(configuration: Configuration) -> some View {
        PaletteButtonBody(configuration: configuration, prominent: prominent)
    }
}

private struct PaletteButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let prominent: Bool
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        configuration.label
            .font(.fig(13, .semibold))
            .foregroundStyle(prominent ? Color.white : Theme.accentDeep)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(
                Capsule().fill(prominent ? Theme.accentDeep : Theme.accentDeep.opacity(0.13))
            )
            .overlay(
                Capsule().stroke(Theme.accentDeep.opacity(prominent ? 0 : 0.18), lineWidth: 1)
            )
            .opacity(isEnabled ? (configuration.isPressed ? 0.75 : 1) : 0.4)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

// MARK: - Menus

/// Shared state so only one palette menu is open at a time.
final class PaletteMenuState: ObservableObject {
    static let shared = PaletteMenuState()
    @Published var openID: String?
}

/// Palette dropdown in a form row: label on the left, current value as a capsule on the right,
/// options in a palette popover. Replaces the system pop-up (blue highlight).
struct PaletteMenu<T: Hashable>: View {
    let title: String
    @Binding var selection: T
    let options: [(value: T, label: String)]

    @ObservedObject private var menus = PaletteMenuState.shared

    private var isOpen: Binding<Bool> {
        Binding(
            get: { menus.openID == title },
            set: { menus.openID = $0 ? title : nil }
        )
    }

    private var currentLabel: String {
        options.first { $0.value == selection }?.label ?? ""
    }

    var body: some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.fig(14))
            Spacer(minLength: 12)
            Button {
                isOpen.wrappedValue.toggle()
            } label: {
                HStack(spacing: 8) {
                    Text(currentLabel)
                        .font(.fig(14, .medium))
                        .lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                }
                .foregroundStyle(Theme.accentDeep)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Capsule().fill(Theme.accentDeep.opacity(0.13)))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .popover(isPresented: isOpen, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                        let selected = option.value == selection
                        Button {
                            selection = option.value
                            menus.openID = nil
                        } label: {
                            HStack(spacing: 10) {
                                Text(option.label)
                                    .font(.fig(14, selected ? .semibold : .medium))
                                    .foregroundStyle(selected ? Theme.accentDeep : .primary)
                                Spacer(minLength: 8)
                                if selected {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 12, weight: .bold))
                                        .foregroundStyle(Theme.accentDeep)
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .frame(width: 240, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(selected ? Theme.accentDeep.opacity(0.12) : Color.clear)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(8)
            }
        }
    }
}
