import AppKit
import SwiftUI

struct MenuBarView: View {
    @Environment(AppModel.self) private var model
    @AppStorage("menuAdvancedExpanded") private var advancedExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            if model.phase == .downloading || model.phase == .loading {
                ProgressView(value: model.downloadProgress)
                    .tint(Palette.live)
            }
            languageBlock
            dictionaryBlock
            advancedBlock
            actions
            if !model.recentHistory.isEmpty {
                historyBlock
            } else if !model.lastTranscript.isEmpty {
                transcriptBlock
            }
            footer
        }
        .padding(16)
        .frame(width: 320)
        .onAppear { model.refreshPermissions() }
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Sopro")
                .font(.system(size: 17, weight: .semibold, design: .rounded))
            Text(model.statusLine)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .lineLimit(3)
        }
    }

    // MARK: - Everyday settings

    private var languageBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionTitle("Você fala em")
            ForEach(SpokenLanguage.allCases) { item in
                Toggle(isOn: languageToggle(item)) {
                    Text(item.menuTitle)
                }
                .toggleStyle(.checkbox)
            }
            help(languageHelp)
        }
    }

    private var languageHelp: String {
        if model.enabledLanguages.count > 1 {
            if model.engineChoice == .apple {
                return "Com o Ditado do Mac, só o português é reconhecido. Para misturar os dois, use o motor Sopro."
            }
            return "Pode misturar os dois na mesma frase."
        }
        return "Marque os dois se costuma misturar."
    }

    private var dictionaryBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionTitle("Palavras que o Sopro deve conhecer")
            TextField("Ex.: nomes de pessoas, empresas, siglas", text: dictionaryBinding)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12))
            help("Separe por vírgula. Se você corrigir uma palavra depois de colar, ela entra aqui sozinha.")
            if let last = model.learnedTerms.last {
                Button("Desfazer “\(last)” (aprendida)") {
                    model.undoLastLearned()
                }
                .buttonStyle(.link)
                .font(.system(size: 11))
            }
        }
    }

    private var snippetsBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionTitle("Atalhos de voz")
            TextEditor(text: snippetsBinding)
                .font(.system(size: 12, design: .monospaced))
                .frame(height: 64)
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.secondary.opacity(0.3)))
            help("Um por linha: meu email = nome@exemplo.com. Diga só o gatilho e o texto é colado. Use \\n para quebrar linha.")
        }
    }

    private var historyBlock: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                sectionTitle("Histórico · clique para copiar")
                Spacer()
                Button("Limpar") { model.clearHistory() }
                    .buttonStyle(.link)
                    .font(.system(size: 11))
            }
            ForEach(model.recentHistory.prefix(5)) { entry in
                Button {
                    model.copyFromHistory(entry)
                } label: {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(entry.pasted.trimmingCharacters(in: .whitespaces))
                            .font(.system(size: 12, design: .rounded))
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text(historyCaption(entry))
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            help("Fica só neste Mac. ⌘⌃V cola o último de novo.")
        }
    }

    private func historyCaption(_ entry: DictationHistory.Entry) -> String {
        var parts = [entry.createdAt.formatted(date: .omitted, time: .shortened)]
        if let app = entry.app { parts.append(app) }
        if entry.mode == "command" { parts.append("comando") }
        parts.append("\(entry.latencyMs) ms")
        return parts.joined(separator: " · ")
    }

    // MARK: - Advanced

    private var advancedBlock: some View {
        DisclosureGroup(isExpanded: $advancedExpanded) {
            VStack(alignment: .leading, spacing: 14) {
                engineBlock
                cleanupBlock
                snippetsBlock
                help("fn + Control com um texto selecionado: diga o que fazer (“deixa mais formal”, “traduz para inglês”).")
            }
            .padding(.top, 8)
        } label: {
            Text("Avançado")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
        }
    }

    private var engineBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("Reconhecimento de voz")
            ForEach(TranscriptionEngine.allCases) { item in
                engineRow(item)
            }
        }
    }

    private func engineRow(_ engine: TranscriptionEngine) -> some View {
        let available = engine != .apple || TranscriptionEngine.appleAvailable
        let selected = model.engineChoice == engine
        return Button {
            model.changeEngine(engine)
        } label: {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .font(.system(size: 14))
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 2) {
                    Text(engine.title)
                        .font(.system(size: 13))
                    help(available ? engine.detail : TranscriptionEngine.appleUnavailableHelp)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!available)
        .opacity(available ? 1 : 0.5)
    }

    private var cleanupBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: cleanupToggle) {
                Text("Pontuar e corrigir automaticamente")
            }
            .toggleStyle(.checkbox)
            help(cleanupHelp)
        }
    }

    private var cleanupHelp: String {
        if !model.aiCleanupEnabled {
            return "Só a pontuação que você falar (\"vírgula\", \"ponto\")."
        }
        if TranscriptRefiner.onDeviceAvailable {
            return "Vírgulas, pontos e pequenos erros de gramática, sem mudar o que você disse. Tudo no seu Mac."
        }
        return "Indisponível neste Mac. Fica só a pontuação que você falar."
    }

    // MARK: - Actions

    private var actions: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button("Mostrar a pill de ditado") {
                model.revealPill()
            }
            .buttonStyle(.link)
            Button("Rever o guia inicial") {
                model.presentOnboarding()
            }
            .buttonStyle(.link)
            Button("Configurar a tecla fn (🌐) no sistema") {
                Permissions.openKeyboardSettings()
            }
            .buttonStyle(.link)
        }
    }

    private var transcriptBlock: some View {
        VStack(alignment: .leading, spacing: 4) {
            sectionTitle("Último texto")
            Text(model.lastTranscript)
                .font(.system(size: 12, design: .rounded))
                .textSelection(.enabled)
        }
    }

    private var footer: some View {
        HStack {
            Button("Sair") {
                NSApplication.shared.terminate(nil)
            }
            Spacer()
        }
    }

    // MARK: - Pieces

    private func sectionTitle(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
    }

    private func help(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - Bindings

    private func languageToggle(_ language: SpokenLanguage) -> Binding<Bool> {
        Binding(
            get: { model.enabledLanguages.contains(language) },
            set: { model.setLanguage(language, enabled: $0) }
        )
    }

    private var cleanupToggle: Binding<Bool> {
        Binding(
            get: { model.aiCleanupEnabled },
            set: { model.aiCleanupEnabled = $0 }
        )
    }

    private var snippetsBinding: Binding<String> {
        Binding(
            get: { model.snippetsText },
            set: { model.snippetsText = $0 }
        )
    }

    private var dictionaryBinding: Binding<String> {
        Binding(
            get: { model.dictionaryText },
            set: { model.dictionaryText = $0 }
        )
    }
}
