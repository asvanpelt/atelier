import SwiftUI

struct LogoImage: View {
    var size: CGFloat?

    private static let image: NSImage? = AppResources.bundle
        .url(forResource: "logo_trans", withExtension: "png")
        .flatMap { NSImage(contentsOf: $0) }

    var body: some View {
        if let image = Self.image {
            Image(nsImage: image)
                .resizable()
                // El PNG se reduce varias veces; sin esto los bordes salen picados.
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: size, height: size)
                .accessibilityLabel("Atelier logo")
        } else {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: (size ?? 64) * 0.75))
                .foregroundStyle(.secondary)
                .frame(width: size, height: size)
                .accessibilityLabel("Atelier")
        }
    }
}
