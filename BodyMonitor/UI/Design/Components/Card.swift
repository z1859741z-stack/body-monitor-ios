import SwiftUI

/// The one container: surface tone, radius 20, 16pt padding, and a hairline edge that keeps the
/// card's shape on the dark canvas. No shadow.
struct Card<Content: View>: View {
    var padding: CGFloat = FBSpace.cardPadding
    @ViewBuilder var content: Content

    var body: some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(padding)
            .fbCardBackground()
    }
}

extension View {
    /// Wraps a view in the card surface without padding (list cards, charts that bleed).
    /// 身体检测: Liquid Glass on iOS 26, a thin material with a hairline edge before it.
    func fbCardBackground() -> some View {
        modifier(FBGlassCard())
    }
}

/// Section title above a card ("Today", "Contributors"), with an optional trailing note.
struct SectionHeader: View {
    let title: String
    var trailing: String?

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline))
        layout {
            Text(title)
                .textStyle(.headline)
                .foregroundStyle(.textPrimary)
                .accessibilityAddTraits(.isHeader)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let trailing {
                Text(trailing)
                    .textStyle(.subhead)
                    .foregroundStyle(.textSecondary)
            }
        }
    }
}

/// Footnote under a card ("Compared with your 7-day average.").
struct Footnote: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .textStyle(.subhead)
            .foregroundStyle(.textSecondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Preview helper: the same content in light and dark, at default and AX3 text sizes.
struct FBPreviewMatrix<Content: View>: View {
    @ViewBuilder var content: Content

    private let variants: [(String, ColorScheme, DynamicTypeSize)] = [
        ("Light · default", .light, .large),
        ("Dark · default", .dark, .large),
        ("Light · AX3", .light, .accessibility3),
        ("Dark · AX3", .dark, .accessibility3),
    ]

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(variants, id: \.0) { name, scheme, size in
                    VStack(alignment: .leading, spacing: FBSpace.xs) {
                        Text(name).textStyle(.caption).foregroundStyle(.textSecondary)
                        content
                    }
                    .padding(FBSpace.gutter)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.canvas)
                    .environment(\.colorScheme, scheme)
                    .environment(\.dynamicTypeSize, size)
                }
            }
        }
    }
}

#Preview("Card") {
    FBPreviewMatrix {
        SectionHeader(title: "Today", trailing: "Tue 14 Oct")
        Card {
            Text("Cards hold rows, charts and context. Nothing sits on the canvas without one.")
                .textStyle(.body)
                .foregroundStyle(.textBody)
        }
        Footnote("Compared with your 7-day average.")
    }
}

/// Liquid Glass card surface (iOS 26+), material fallback below. Cheap: no shadows, no blur of
/// its own on iOS 26 (the system glass), one material layer below it.
struct FBGlassCard: ViewModifier {
    var radius: CGFloat = FBRadius.card

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        if #available(iOS 26.0, *) {
            content
                .glassEffect(.regular, in: shape)
        } else {
            content
                .background(.ultraThinMaterial, in: shape)
                .background(Color.surface.opacity(0.55), in: shape)
                .overlay(shape.strokeBorder(.hairline, lineWidth: FBStroke.hairline))
        }
    }
}

/// Soft, static colour behind every screen so the glass has something to refract. Drawn once
/// (no animation) and rasterised, so it costs nothing while scrolling at 120 Hz.
struct FBAmbientBackground: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let dark = scheme == .dark
        ZStack {
            Color.canvas
            Circle()
                .fill(Color(red: 1.0, green: 0.36, blue: 0.45).opacity(dark ? 0.22 : 0.16))
                .frame(width: 420, height: 420)
                .blur(radius: 120)
                .offset(x: -140, y: -300)
            Circle()
                .fill(Color(red: 0.36, green: 0.55, blue: 1.0).opacity(dark ? 0.20 : 0.14))
                .frame(width: 460, height: 460)
                .blur(radius: 130)
                .offset(x: 170, y: 120)
            Circle()
                .fill(Color(red: 0.30, green: 0.85, blue: 0.75).opacity(dark ? 0.12 : 0.10))
                .frame(width: 360, height: 360)
                .blur(radius: 120)
                .offset(x: -120, y: 420)
        }
        .drawingGroup()
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}
