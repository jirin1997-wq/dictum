import SwiftUI

/// Settings → Slovník: word corrections applied to every transcript.
struct DictionarySettings: View {
    @ObservedObject var model: AppModel
    @AppStorage("draftCorrectionFrom") private var from = ""
    @AppStorage("draftCorrectionTo") private var to = ""
    @AppStorage(LearnedVocabulary.enabledKey) private var learnVocabulary = true

    var body: some View {
        Section(L10n.t("Naučená slova")) {
            Toggle(L10n.t("Učit se slova z diktování a schůzek"), isOn: $learnVocabulary)
            LabeledContent(L10n.t("Slov v nápovědě pro přepis"), value: "\(LearnedVocabulary.learnedCount)")
            Button(L10n.t("Smazat naučená slova"), role: .destructive) {
                LearnedVocabulary.clear()
                model.objectWillChange.send()
            }
            Text(L10n.t("Slova, která se opakují aspoň třikrát, se předávají přepisu jako nápověda. Uloženo jen v tomto Macu."))
                .font(.fig(12))
                .foregroundStyle(.secondary)
        }
        Section(L10n.t("Nová oprava")) {
            TextField(L10n.t("Co se přepsalo (např. skruszka)"), text: $from)
                .textFieldStyle(.roundedBorder)
            TextField(L10n.t("Správně (např. zkouška)"), text: $to)
                .textFieldStyle(.roundedBorder)
            Button(L10n.t("Přidat")) {
                model.addCorrection(from: from.trimmingCharacters(in: .whitespaces), to: to.trimmingCharacters(in: .whitespaces))
                from = ""
                to = ""
            }
            .disabled(from.trimmingCharacters(in: .whitespaces).isEmpty || to.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        Section(L10n.t("Opravy")) {
            if model.corrections.isEmpty {
                Text(L10n.t("Zatím žádné. Přidej ručně, nebo oprav poslední diktování v sekci Diktování a klikni Uložit opravu."))
                    .font(.fig(12))
                    .foregroundStyle(.secondary)
            } else {
                ForEach(model.corrections.keys.sorted(), id: \.self) { key in
                    LabeledContent(key) {
                        HStack(spacing: 12) {
                            Text(model.corrections[key] ?? "")
                            Button(role: .destructive) {
                                model.removeCorrection(key)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
            }
        }
    }
}
