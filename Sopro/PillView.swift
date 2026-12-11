import SwiftUI

struct PillView: View {
    var caption: String
    var phase: AppModel.Phase
    var waveform: [Float]
    var isHandsFree: Bool
    var isPlacementMode: Bool
    var onConfirm: () -> Void
    var onCancel: () -> Void

    @State private var hovered = false

    private var expanded: Bool {
        isPlacementMode || hovered
    }

    /// Hover target. Fixed so the panel never resizes while the pill morphs,
    /// which is what made the old version flicker under the cursor.
    private static let hoverSize = CGSize(width: 150, height: 44)

    var body: some View {
        pill
            .frame(width: Self.hoverSize.width, height: Self.hoverSize.height)
            .contentShape(Rectangle())
            .animation(.spring(response: 0.28, dampingFraction: 0.82), value: expanded)
            .onHover { hovering in
                hovered = hovering
            }
            .help(helpText)
    }

    /// One capsule that grows from 92×22 to 140×30. Buttons scale in from the
    /// middle bar instead of being swapped in.
    private var pill: some View {
        HStack(spacing: expanded ? 8 : 0) {
            sideButton(
                systemName: "xmark",
                tint: .white.opacity(0.9),
                fill: Color.white.opacity(0.12),
                help: "Cancelar",
                action: onCancel
            )

            ZStack {
                Capsule()
                    .fill(Color.white.opacity(expanded ? 0.08 : 0.22))
                if phase == .transcribing {
                    SpinDot()
                } else if phase == .listening, !waveform.isEmpty {
                    MiniWave(samples: waveform)
                        .frame(width: expanded ? 60 : innerBarWidth, height: expanded ? 12 : 5)
                        .clipShape(Capsule())
                } else if expanded {
                    Capsule()
                        .fill(Color.white.opacity(0.28))
                        .frame(width: 36, height: 4)
                }
            }
            .frame(
                width: expanded ? 72 : innerBarWidth,
                height: expanded ? 18 : (phase == .transcribing ? 16 : 5)
            )
            .onTapGesture(perform: onConfirm)

            sideButton(
                systemName: phase == .transcribing ? "ellipsis" : "checkmark",
                tint: .black.opacity(0.85),
                fill: Color.white,
                help: "Confirmar",
                action: onConfirm
            )
        }
        .padding(.horizontal, expanded ? 6 : 26)
        .padding(.vertical, expanded ? 5 : 8.5)
        .background(
            Capsule()
                .fill(Color.black.opacity(0.92))
                .shadow(color: .black.opacity(expanded ? 0.35 : 0.28), radius: expanded ? 10 : 8, y: expanded ? 4 : 3)
        )
        .overlay(alignment: .top) {
            if isPlacementMode {
                Text(caption)
                    .font(.system(size: 9, weight: .medium, design: .rounded))
                    .foregroundStyle(.white.opacity(0.7))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.black.opacity(0.85)))
                    .offset(y: -18)
            }
        }
        .environment(\.colorScheme, .dark)
    }

    private func sideButton(
        systemName: String,
        tint: Color,
        fill: Color,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(tint)
                .frame(width: 20, height: 20)
                .background(Circle().fill(fill))
        }
        .buttonStyle(.plain)
        .help(help)
        .frame(width: expanded ? 20 : 0, height: 20)
        .scaleEffect(expanded ? 1 : 0.4)
        .opacity(expanded ? 1 : 0)
        .allowsHitTesting(expanded)
    }

    private var innerBarWidth: CGFloat {
        if phase == .listening { return 48 }
        if phase == .transcribing { return 16 }
        return 40
    }

    private var helpText: String {
        if isPlacementMode { return caption }
        if isHandsFree { return "Toque fn para encerrar" }
        return "Segure fn, ou toque duas vezes"
    }
}

private struct SpinDot: View {
    @State private var spinning = false

    var body: some View {
        Circle()
            .trim(from: 0.15, to: 0.85)
            .stroke(Color.white.opacity(0.92), style: StrokeStyle(lineWidth: 1.7, lineCap: .round))
            .frame(width: 11, height: 11)
            .rotationEffect(.degrees(spinning ? 360 : 0))
            .animation(.linear(duration: 0.68).repeatForever(autoreverses: false), value: spinning)
            .onAppear { spinning = true }
    }
}

private struct MiniWave: View {
    var samples: [Float]

    var body: some View {
        HStack(alignment: .center, spacing: 1.5) {
            ForEach(0..<12, id: \.self) { bar in
                let index = min(samples.count - 1, bar * max(1, samples.count / 12))
                Capsule()
                    .fill(Color.white.opacity(0.85))
                    .frame(width: 2, height: max(3, CGFloat(samples[max(0, index)]) * 12 + 3))
            }
        }
    }
}
