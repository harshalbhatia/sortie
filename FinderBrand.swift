import AppKit
import SwiftUI

enum SortiePalette {
    static let signal = Color(.sRGB, red: 1, green: 210 / 255, blue: 92 / 255)
    static let actionText = Color(.sRGB, red: 48 / 255, green: 34 / 255, blue: 45 / 255)
}

struct SortiePrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .fontWeight(.semibold)
            .padding(.horizontal, 11)
            .padding(.vertical, 5)
            .foregroundStyle(isEnabled ? SortiePalette.actionText : Color.secondary)
            .background {
                RoundedRectangle(cornerRadius: 6)
                    .fill(isEnabled ? SortiePalette.signal : Color.secondary.opacity(0.12))
                    .overlay {
                        if configuration.isPressed && isEnabled {
                            RoundedRectangle(cornerRadius: 6).fill(.black.opacity(0.10))
                        }
                    }
            }
            .contentShape(RoundedRectangle(cornerRadius: 6))
    }
}

struct SortieMark: View {
    @Environment(\.colorScheme) private var colorScheme
    var size: CGFloat = 18

    static let template: NSImage = {
        let image = NSImage(named: "SwitchTrackTemplate") ?? NSImage()
        image.isTemplate = true
        return image
    }()

    var body: some View {
        let ink = colorScheme == .dark
            ? SortiePalette.signal
            : Color(.sRGB, red: 72/255, green: 51/255, blue: 71/255)
        Image(nsImage: Self.template)
            .renderingMode(.template)
            .resizable()
            .frame(width: size, height: size)
            .foregroundStyle(ink)
            .accessibilityHidden(true)
    }
}
