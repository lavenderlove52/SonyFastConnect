#if os(iOS) && canImport(SwiftUI) && canImport(UIKit)
import SwiftUI

/// Cohesive Apple HIG / Pro Photography design tokens (inspired by iOS 18 Photos, Camera & Final Cut Camera).
enum AppleTheme {
    /// Iconic iOS Camera / Photos active accent gold (#FFD60A).
    static let cameraGold = Color(red: 1.0, green: 0.84, blue: 0.04)
    /// Subtle dark-room surface for pro editing decks.
    static let studioDeck = Color(white: 0.08)
    /// Elevated control surface inside dark-room studios.
    static let studioChip = Color.white.opacity(0.10)
    /// Subtle hairline border for light/dark cards.
    static let hairline = Color.primary.opacity(0.08)
    /// Subtle dark-room hairline.
    static let darkHairline = Color.white.opacity(0.10)
}

/// Primary tactile capsule button (Apple HIG: solid high-contrast monochrome or subtle accent, subtle press scale).
struct ApplePrimaryPillStyle: ButtonStyle {
    var background: Color = .primary
    var foreground: Color = Color(uiColor: .systemBackground)

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(foreground)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 18)
            .padding(.vertical, 13)
            .background(background.opacity(configuration.isPressed ? 0.82 : 1.0))
            .clipShape(Capsule())
            .scaleEffect(configuration.isPressed ? 0.985 : 1.0)
            .animation(.easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

/// Secondary subtle tinted capsule button for light/adaptive Apple screens.
struct AppleSecondaryPillStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.primary)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(Color.primary.opacity(configuration.isPressed ? 0.12 : 0.065))
            .clipShape(Capsule())
            .scaleEffect(configuration.isPressed ? 0.985 : 1.0)
            .animation(.easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

/// Translucent frosted glass capsule button for dark-room photo/video viewers (iOS 18 Photos style).
struct AppleGlassPillStyle: ButtonStyle {
    var highlighted: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(highlighted ? .black : .white)
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            .background {
                if highlighted {
                    Color.white.opacity(configuration.isPressed ? 0.85 : 0.96)
                } else {
                    Color.white.opacity(configuration.isPressed ? 0.22 : 0.14)
                }
            }
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .stroke(Color.white.opacity(highlighted ? 0 : 0.14), lineWidth: 0.5)
            )
            .scaleEffect(configuration.isPressed ? 0.98 : 1.0)
            .animation(.easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

/// Compact circular glass icon button for top toolbars in dark-room studios.
struct AppleCircleIconStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(.white.opacity(0.92))
            .frame(width: 34, height: 34)
            .background(Color.white.opacity(configuration.isPressed ? 0.24 : 0.12))
            .clipShape(Circle())
            .scaleEffect(configuration.isPressed ? 0.94 : 1.0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

extension View {
    /// Applies `.presentationBackground(Color.black)` on iOS/iPadOS 16.4+ while remaining compatible with 16.2.
    @ViewBuilder
    func darkPresentationBackground() -> some View {
        if #available(iOS 16.4, *) {
            self.presentationBackground(Color.black)
        } else {
            self
        }
    }
}
#endif
