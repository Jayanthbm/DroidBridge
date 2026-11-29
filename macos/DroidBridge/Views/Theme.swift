import SwiftUI

// MARK: - Palette

enum AppTheme {
    static let accent = Color(red: 0.29, green: 0.55, blue: 1.0)
    static let accentDeep = Color(red: 0.16, green: 0.33, blue: 0.86)
    static let green = Color(red: 0.22, green: 0.82, blue: 0.48)
    static let amber = Color(red: 1.0, green: 0.69, blue: 0.24)
    static let red = Color(red: 0.97, green: 0.37, blue: 0.40)
    static let violet = Color(red: 0.62, green: 0.45, blue: 1.0)
    static let teal = Color(red: 0.24, green: 0.78, blue: 0.86)
}

// MARK: - Brand mark

/// The DroidBridge mark, drawn with the same shapes as the Android launcher
/// icon: a navy squircle holding a lavender screen with a mint base bar.
struct BrandMark: View {
    var size: CGFloat = 34
    /// A phone is being mirrored right now: the panel lights up and a red
    /// live badge appears, so the Dock tile reads differently mid-session.
    var live: Bool = false

    private var radius: CGFloat { size * 0.28 }
    private var panelColor: Color {
        live
            ? Color(red: 0.35, green: 0.79, blue: 1.0)
            : Color(red: 0.49, green: 0.42, blue: 1.0)
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.11, green: 0.13, blue: 0.22),
                            Color(red: 0.05, green: 0.06, blue: 0.11)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )

            VStack(spacing: size * 0.07) {
                ZStack {
                    RoundedRectangle(cornerRadius: size * 0.09, style: .continuous)
                        .fill(panelColor)
                    RoundedRectangle(cornerRadius: size * 0.06, style: .continuous)
                        .fill(.white)
                        .padding(size * 0.055)
                    RoundedRectangle(cornerRadius: size * 0.045, style: .continuous)
                        .fill(live
                              ? Color(red: 0.05, green: 0.30, blue: 0.52)
                              : Color(red: 0.08, green: 0.10, blue: 0.18))
                        .padding(size * 0.125)
                }
                .frame(width: size * 0.63, height: size * 0.45)

                Capsule()
                    .fill(live ? AppTheme.green : Color(red: 0.56, green: 0.95, blue: 0.89))
                    .frame(width: size * 0.42, height: size * 0.06)
            }
        }
        .frame(width: size, height: size)
        .overlay(alignment: .topTrailing) {
            if live {
                Circle()
                    .fill(AppTheme.red)
                    .frame(width: size * 0.22, height: size * 0.22)
                    .overlay {
                        Circle()
                            .strokeBorder(.white.opacity(0.92), lineWidth: max(1, size * 0.018))
                    }
                    .padding(size * 0.04)
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(.white.opacity(0.10), lineWidth: max(1, size * 0.012))
        }
        .shadow(color: AppTheme.accent.opacity(0.25), radius: size * 0.22, y: size * 0.08)
    }
}

// MARK: - Dock icon

/// The Dock tile of a running app comes from `applicationIconImage`, so the
/// static asset catalog icon is swapped for a live variant while a phone is
/// being mirrored.
@MainActor
enum DockIcon {
    static func apply(live: Bool) {
        guard let image = render(live: live) else { return }
        NSApplication.shared.applicationIconImage = image
    }

    private static func render(live: Bool) -> NSImage? {
        let renderer = ImageRenderer(content: BrandMark(size: 1024, live: live))
        renderer.scale = 1
        guard let cgImage = renderer.cgImage else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: 512, height: 512))
    }
}

// MARK: - Ambient background

struct AmbientBackground: View {
    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let height = proxy.size.height

            ZStack {
                LinearGradient(
                    colors: [
                        Color(red: 0.055, green: 0.070, blue: 0.110),
                        Color(red: 0.035, green: 0.042, blue: 0.070),
                        Color(red: 0.020, green: 0.024, blue: 0.040)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )

                Circle()
                    .fill(AppTheme.accent.opacity(0.35))
                    .frame(width: max(width * 0.58, 280), height: max(width * 0.58, 280))
                    .blur(radius: 140)
                    .position(x: width * 0.10, y: height * 0.08)

                Circle()
                    .fill(AppTheme.violet.opacity(0.24))
                    .frame(width: max(width * 0.52, 260), height: max(width * 0.52, 260))
                    .blur(radius: 150)
                    .position(x: width * 0.90, y: height * 0.86)

                Circle()
                    .fill(AppTheme.teal.opacity(0.14))
                    .frame(width: max(width * 0.40, 200), height: max(width * 0.40, 200))
                    .blur(radius: 130)
                    .position(x: width * 0.82, y: height * 0.12)
            }
            .frame(width: width, height: height)
            .clipped()
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}

// MARK: - Glass surfaces

struct GlassCard<Content: View>: View {
    var padding: CGFloat = 18
    var cornerRadius: CGFloat = 22
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassEffect(.regular, in: .rect(cornerRadius: cornerRadius))
    }
}

struct StatusPill: View {
    let label: String
    var color: Color = AppTheme.green
    var symbol: String? = nil

    var body: some View {
        HStack(spacing: 6) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(color)
            } else {
                Circle()
                    .fill(color)
                    .frame(width: 7, height: 7)
                    .shadow(color: color.opacity(0.7), radius: 3)
            }
            Text(label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary.opacity(0.9))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .glassEffect(.regular, in: .capsule)
    }
}

struct FooterBar: View {
    var leading: String = "DroidBridge v2.0.0"
    var trailing: String? = nil

    var body: some View {
        HStack(spacing: 8) {
            Text(leading)
            Spacer()
            if let trailing {
                Text(trailing)
            }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 18)
        .padding(.vertical, 9)
        .background(.ultraThinMaterial)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(.white.opacity(0.07))
                .frame(height: 1)
        }
    }
}

struct SectionLabel: View {
    let text: String

    var body: some View {
        Text(text.uppercased())
            .font(.system(size: 10, weight: .bold))
            .tracking(1.1)
            .foregroundStyle(.secondary)
    }
}

struct ToastView: View {
    let toast: ToastMessage

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: toast.symbol)
                .foregroundStyle(AppTheme.green)
            Text(toast.message)
                .font(.system(size: 12.5, weight: .medium))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .glassEffect(.regular, in: .capsule)
        .shadow(color: .black.opacity(0.25), radius: 18, y: 8)
    }
}

// MARK: - Buttons

struct DangerGlassButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(AppTheme.red)
            .padding(.horizontal, 15)
            .padding(.vertical, 9)
            .background(AppTheme.red.opacity(configuration.isPressed ? 0.22 : 0.12), in: .capsule)
            .overlay {
                Capsule().strokeBorder(AppTheme.red.opacity(0.28), lineWidth: 1)
            }
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
    }
}
