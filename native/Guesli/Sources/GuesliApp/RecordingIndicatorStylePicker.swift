import SwiftUI

enum RecordingIndicatorStyle: String, CaseIterable {
    case classic, notch

    var title: String {
        switch self {
        case .classic: return String(localized: "Classic")
        case .notch: return String(localized: "Notch")
        }
    }

    var description: String {
        switch self {
        case .classic: return String(localized: "A compact floating capsule.")
        case .notch: return String(localized: "Activity around your camera notch.")
        }
    }
}

extension AppConfig {
    var recordingIndicatorStyle: RecordingIndicatorStyle {
        indicatorAnchor == .notch ? .notch : .classic
    }

    /// Switching through Notch restores the pill's previous position.
    mutating func selectRecordingIndicatorStyle(_ style: RecordingIndicatorStyle) {
        switch style {
        case .notch:
            if indicatorAnchor != .notch { savedFloatingIndicatorAnchor = indicatorAnchor }
            indicatorAnchor = .notch
        case .classic:
            guard indicatorAnchor == .notch else { return }
            indicatorAnchor = savedFloatingIndicatorAnchor.flatMap { $0 == .notch ? nil : $0 } ?? .midTrailing
        }
    }
}

struct RecordingIndicatorStylePicker: View {
    let selection: RecordingIndicatorStyle
    var accent: Color = GuesliTheme.accent
    let onSelect: (RecordingIndicatorStyle) -> Void

    var body: some View {
        HStack(spacing: 12) {
            ForEach(RecordingIndicatorStyle.allCases, id: \.self) { style in
                Button { onSelect(style) } label: {
                    VStack(spacing: 12) {
                        RecordingIndicatorPreview(style: style, accent: accent)
                            .frame(height: 200)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .accessibilityHidden(true)
                        HStack(spacing: 8) {
                            Image(systemName: selection == style ? "largecircle.fill.circle" : "circle")
                                .foregroundStyle(selection == style ? GuesliTheme.accent : GuesliTheme.textSecondary)
                            Text(style.title).font(GuesliTheme.headline())
                        }
                        .frame(maxWidth: .infinity)
                        Text(style.description).font(GuesliTheme.caption()).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity, minHeight: 32, alignment: .top)
                    }
                    .padding(12)
                    .background(Color.primary.opacity(0.025))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12)
                            .strokeBorder(selection == style ? GuesliTheme.accent : GuesliTheme.surfaceBorder,
                                          lineWidth: selection == style ? 2 : 1)
                            .allowsHitTesting(false)
                    }
                    .contentShape(RoundedRectangle(cornerRadius: 12))
                }
                .buttonStyle(.plain)
                .frame(maxWidth: 240)
                .accessibilityLabel(style.title)
                .accessibilityValue(selection == style ? String(localized: "Selected") : String(localized: "Not selected"))
                .accessibilityHint(style.description)
                .accessibilityAddTraits(selection == style ? [.isSelected] : [])
            }
        }
        .frame(maxWidth: .infinity, alignment: .center)
    }
}

/// Resolution-independent previews: labels remain native text, and the resting
/// mark uses the same renderer as the real GooseLee indicator.
struct RecordingIndicatorPreview: View {
    let style: RecordingIndicatorStyle
    var accent: Color = GuesliTheme.accent

    var body: some View {
        GeometryReader { geometry in
            VStack(spacing: 18) {
                sample(active: false)
                sample(active: true)
            }
            .frame(width: 240, height: 200)
            .scaleEffect(min(1, geometry.size.width / 240))
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .background(LinearGradient(colors: [Color(white: 0.64), Color(white: 0.76)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing))
    }

    private var logo: some View {
        Group {
            if let image = MenuBarIconRenderer.make(choice: "guesli") {
                Image(nsImage: image).resizable().scaledToFit()
            }
        }.frame(width: 22, height: 22).foregroundStyle(.white)
    }

    private func bars(_ color: Color) -> some View {
        HStack(spacing: 3) {
            ForEach(0..<5) { index in
                Capsule().fill(color).frame(width: 3, height: [9.0, 16, 21, 16, 9][index])
            }
        }
    }

    private func sample(active: Bool) -> some View {
        VStack(spacing: 12) {
            Text(active ? "Recording" : "At rest").font(.system(size: 11)).foregroundStyle(.black.opacity(0.7))
            Group {
                if style == .notch {
                    notch(active: active)
                } else {
                    HStack(spacing: 17) {
                        if active {
                            Image(systemName: "xmark").font(.system(size: 10))
                            bars(.white)
                            Image(systemName: "stop.fill").font(.system(size: 9))
                        } else { logo }
                    }
                    .foregroundStyle(.white)
                    .frame(width: active ? 138 : 66, height: 34)
                    .background(active ? accent.opacity(0.85) : Color(white: 0.07), in: Capsule())
                    .overlay { Capsule().strokeBorder(.white.opacity(0.35), lineWidth: 0.75) }
                    .shadow(color: .black.opacity(0.22), radius: 5, y: 3)
                }
            }.frame(height: 36)
        }
    }

    private func notch(active: Bool) -> some View {
        HStack(spacing: 0) {
            if active {
                HStack(spacing: 4) {
                    logo.frame(width: 16).scaleEffect(0.7)
                    Text("Listening").font(.system(size: 8))
                }.frame(width: 76)
            }
            Color.black.frame(width: 74)
            if active {
                HStack(spacing: 8) {
                    bars(accent).scaleEffect(0.75)
                    Image(systemName: "xmark").font(.system(size: 8))
                }.frame(width: 76)
            }
        }
        .foregroundStyle(.white)
        .frame(height: 30)
        .background(.black)
        .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: 10, bottomTrailingRadius: 10))
        .overlay {
            if active {
                UnevenRoundedRectangle(bottomLeadingRadius: 10, bottomTrailingRadius: 10)
                    .strokeBorder(accent.opacity(0.45), lineWidth: 0.7)
            }
        }
        .frame(width: 240, height: 30, alignment: .top)
        .background(.white.opacity(0.18))
    }
}
