import SwiftUI

struct OnboardingView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            progress
                .padding(.bottom, 28)
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            footer
        }
        .padding(36)
        .frame(width: 560, height: 640)
        .background(Palette.void)
        .foregroundStyle(Palette.ink)
        .onAppear { model.refreshPermissions() }
    }

    private var progress: some View {
        HStack(spacing: 6) {
            ForEach(OnboardingStep.allCases, id: \.rawValue) { step in
                Capsule()
                    .fill(step.rawValue <= model.onboardingStep.rawValue ? Palette.live : Palette.well)
                    .frame(height: 3)
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch model.onboardingStep {
        case .welcome:
            stepLayout(
                eyebrow: "Sopro",
                title: "Dite no Mac, localmente.",
                body: "Segure fn e fale. O texto entra no campo em que você já está. Tudo acontece no seu Mac — nada vai para a internet."
            ) {
                feature("fn  ·  segurar", "Fala enquanto segura, solta para colar.")
                feature("fn fn  ·  duas vezes", "A pill fica no ar até você encerrar.")
                feature("Português e inglês", "Reconhecimento de voz no próprio Mac, sem internet.")
            }
        case .microphone:
            stepLayout(
                eyebrow: "Passo 1 de 7",
                title: "O Sopro precisa ouvir você.",
                body: "O microfone só liga enquanto a pill está ditando. O áudio não é gravado em arquivo nem enviado a servidor."
            ) {
                permissionCard(
                    ok: model.micGranted,
                    title: "Microfone",
                    detail: model.micGranted ? "Autorizado." : "O macOS vai perguntar agora."
                )
            }
        case .accessibility:
            stepLayout(
                eyebrow: "Passo 2 de 7",
                title: "Acessibilidade liga o fn e a cola.",
                body: "O interruptor azul da lista antiga não vale. O macOS amarra a permissão à assinatura do app. Sem o Sopro de Aplicativos, o passo não avança."
            ) {
                permissionCard(
                    ok: model.axGranted,
                    title: "Acessibilidade",
                    detail: model.axGranted
                        ? "Ativa neste processo. Pode continuar."
                        : "1. Selecione Sopro na lista e toque −\n2. Toque + e escolha Aplicativos → Sopro\n3. Ligue o interruptor, depois reabra"
                )
                Text(model.runningAppPath)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Palette.mute)
                    .padding(.top, 6)
                Button("Abrir Ajustes de Acessibilidade") {
                    model.requestAccessibility()
                }
                .buttonStyle(.link)
                .foregroundStyle(Palette.live)
                .padding(.top, 4)
            }
        case .keyboard:
            stepLayout(
                eyebrow: "Passo 3 de 7",
                title: "O pio BR/US não é o Sopro.",
                body: "Aquela cápsula BR | US é o seletor de teclado do macOS. O Flow some com ela porque a tecla Globe está em Nada. O Sopro assume o fn; o seletor some."
            ) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Ajustes → Teclado → “Pressionar a tecla Globe” → Nada.")
                        .font(.system(size: 14))
                        .foregroundStyle(Palette.mute)
                    Button("Abrir Ajustes de Teclado") {
                        Permissions.openKeyboardSettings()
                    }
                    .buttonStyle(.link)
                    .foregroundStyle(Palette.live)
                    Toggle(isOn: keyboardBinding) {
                        Text("Já deixei em Nada — o pio BR/US sumiu")
                    }
                    .toggleStyle(.checkbox)
                    .tint(Palette.live)
                }
            }
        case .language:
            stepLayout(
                eyebrow: "Passo 4 de 7",
                title: "Como você fala.",
                body: "Marque os idiomas. Se os dois estiverem ligados, um ditado pode começar em português e no meio passar para inglês — só aquele trecho sai em inglês."
            ) {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(SpokenLanguage.allCases) { item in
                        Toggle(isOn: languageToggle(item)) {
                            Text(item.menuTitle)
                        }
                        .toggleStyle(.checkbox)
                        .tint(Palette.live)
                    }
                    Text("Não é tradução. O texto segue a língua da fala.")
                        .font(.system(size: 13))
                        .foregroundStyle(Palette.mute)
                }
            }
        case .gestures:
            stepLayout(
                eyebrow: "Passo 5 de 7",
                title: "Dois jeitos, como no Flow.",
                body: "A pill sempre abre no lugar que você escolher no próximo passo — não segue o mouse."
            ) {
                feature("Apertar e segurar", "A pill aparece. Fale. Solte o fn: o texto cola e a pill some.")
                feature("Duas vezes rápido", "A pill fica. Fale à vontade. Fn de novo encerra e cola.")
            }
        case .placePill:
            stepLayout(
                eyebrow: "Passo 6 de 7",
                title: "Escolha o lugar da pill.",
                body: "Ela já está na tela. Arraste para o canto que você sempre usa. Esse ponto fica salvo."
            ) {
                Text(model.pillWasPlaced ? "Posição salva. Pode ajustar quando quiser, arrastando de novo." : "Arraste a pill agora. Solte onde ela deve nascer.")
                    .font(.system(size: 14))
                    .foregroundStyle(Palette.mute)
            }
        case .model:
            stepLayout(
                eyebrow: "Passo 7 de 7",
                title: "Preparar o reconhecimento de voz.",
                body: modelStepBody
            ) {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(TranscriptionEngine.allCases) { item in
                        choiceRow(
                            title: item.title,
                            detail: item == .apple && !TranscriptionEngine.appleAvailable
                                ? TranscriptionEngine.appleUnavailableHelp
                                : item.detail,
                            selected: model.engineChoice == item,
                            enabled: item != .apple || TranscriptionEngine.appleAvailable
                        ) {
                            model.changeEngine(item)
                        }
                    }
                }
                if model.engineChoice == .whisper {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Qualidade")
                            .font(.system(size: 12, weight: .semibold, design: .rounded))
                            .foregroundStyle(Palette.mute)
                        ForEach(WhisperModelOption.allCases) { item in
                            choiceRow(
                                title: item.title,
                                detail: item.detail,
                                selected: model.modelChoice == item,
                                enabled: true
                            ) {
                                model.changeModel(item)
                            }
                        }
                    }
                    .padding(.top, 8)
                }
                if model.phase == .downloading || model.phase == .loading {
                    ProgressView(value: model.downloadProgress) {
                        Text(model.statusLine)
                            .font(.system(size: 12))
                            .foregroundStyle(Palette.mute)
                    }
                    .tint(Palette.live)
                    .padding(.top, 8)
                } else if model.phase == .ready {
                    Text("Pronto. Já funciona sem internet.")
                        .font(.system(size: 14))
                        .foregroundStyle(Palette.live)
                } else if model.phase == .failed {
                    Text(model.errorMessage ?? "Não deu para baixar. Confira a internet e tente de novo.")
                        .font(.system(size: 13))
                        .foregroundStyle(.orange)
                }
            }
        case .ready:
            stepLayout(
                eyebrow: "Sopro",
                title: "Pode ditar.",
                body: "Clique num campo de texto, segure fn e fale. O ícone fica na barra de menus se precisar reabrir este guia."
            ) {
                feature("Segurar fn", "Ditação rápida.")
                feature("fn duas vezes", "Ditação que fica.")
            }
        }
    }

    private var footer: some View {
        HStack {
            if model.onboardingStep != .welcome {
                Button("Voltar") { model.goBack() }
                    .buttonStyle(.plain)
                    .foregroundStyle(Palette.mute)
            }
            Spacer()
            Button(primaryTitle) { primaryAction() }
                .buttonStyle(.borderedProminent)
                .tint(canContinue ? Palette.live : Palette.well)
                .foregroundStyle(canContinue ? Palette.void : Palette.mute)
                .disabled(!canContinue)
                .keyboardShortcut(.defaultAction)
        }
        .padding(.top, 24)
    }

    private var primaryTitle: String {
        switch model.onboardingStep {
        case .welcome: return "Começar"
        case .microphone: return model.micGranted ? "Continuar" : "Permitir microfone"
        case .accessibility: return model.axGranted ? "Continuar" : "Reabrir o Sopro"
        case .keyboard: return "Continuar"
        case .placePill: return "É este o lugar"
        case .model: return model.phase == .ready ? "Continuar" : "Preparar e continuar"
        case .ready: return "Começar a ditar"
        default: return "Continuar"
        }
    }

    private var canContinue: Bool {
        switch model.onboardingStep {
        case .microphone: return true
        case .accessibility: return true
        case .keyboard: return model.keyboardAcknowledged
        case .model: return model.phase != .downloading && model.phase != .loading
        default: return true
        }
    }

    private func primaryAction() {
        switch model.onboardingStep {
        case .microphone:
            if model.micGranted {
                model.goForward()
            } else {
                model.requestMicrophone()
            }
        case .accessibility:
            if model.axGranted {
                model.goForward()
            } else {
                model.relaunchToApplyAccessibility()
            }
        case .keyboard:
            model.goForward()
        case .placePill:
            model.goForward()
        case .model:
            if model.phase == .ready {
                model.goForward()
            } else {
                Task { await model.ensureReady(force: true) }
            }
        case .ready:
            model.finishOnboarding()
        default:
            model.goForward()
        }
    }

    private func stepLayout<Content: View>(
        eyebrow: String,
        title: String,
        body: String,
        @ViewBuilder extra: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(eyebrow.uppercased())
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .tracking(1.4)
                .foregroundStyle(Palette.live)
            Text(title)
                .font(.system(size: 28, weight: .semibold, design: .rounded))
                .fixedSize(horizontal: false, vertical: true)
            Text(body)
                .font(.system(size: 15))
                .foregroundStyle(Palette.mute)
                .fixedSize(horizontal: false, vertical: true)
            extra()
                .padding(.top, 8)
        }
    }

    private func feature(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 14, weight: .semibold, design: .rounded))
            Text(detail)
                .font(.system(size: 13))
                .foregroundStyle(Palette.mute)
        }
        .padding(.bottom, 8)
    }

    private var modelStepBody: String {
        if model.engineChoice == .apple {
            return "O Ditado do Mac já vem no sistema. Só falta preparar o idioma; leva alguns segundos."
        }
        return "O Sopro baixa o reconhecimento de voz uma vez só. Depois disso funciona sem internet."
    }

    private func choiceRow(
        title: String,
        detail: String,
        selected: Bool,
        enabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .font(.system(size: 16))
                    .foregroundStyle(selected ? Palette.live : Palette.mute)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 14, weight: .semibold, design: .rounded))
                    Text(detail)
                        .font(.system(size: 13))
                        .foregroundStyle(Palette.mute)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(selected ? Palette.bar : Palette.void)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.45)
    }

    private func permissionCard(ok: Bool, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Circle()
                .fill(ok ? Palette.live : Color.orange)
                .frame(width: 10, height: 10)
                .padding(.top, 5)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 16, weight: .semibold, design: .rounded))
                Text(detail)
                    .font(.system(size: 13))
                    .foregroundStyle(Palette.mute)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Palette.bar))
    }

    private func languageToggle(_ language: SpokenLanguage) -> Binding<Bool> {
        Binding(
            get: { model.enabledLanguages.contains(language) },
            set: { model.setLanguage(language, enabled: $0) }
        )
    }

    private var keyboardBinding: Binding<Bool> {
        Binding(
            get: { model.keyboardAcknowledged },
            set: { newValue in
                if newValue { model.acknowledgeKeyboard() }
            }
        )
    }
}
