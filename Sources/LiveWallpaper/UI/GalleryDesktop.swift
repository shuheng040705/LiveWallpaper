import SwiftUI

/// Keep the active wallpaper's controls close to the library without covering the grid.
struct GalleryDesktop: View {
    let item: WallpaperItem
    let paused: Bool
    let open: () -> Void
    let toggle: () -> Void
    let next: () -> Void
    @State private var image: NSImage?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)
        HStack(spacing: 16) {
            Button(action: open) {
                HStack(spacing: 19) {
                    GalleryImage(image: image)
                        .frame(width: 96, height: 96)
                        .clipShape(RoundedRectangle(cornerRadius: 15))
                        .overlay(RoundedRectangle(cornerRadius: 15).strokeBorder(.white.opacity(0.23)))
                        .shadow(color: .black.opacity(0.22), radius: 8, y: 4)
                    VStack(alignment: .leading, spacing: 7) {
                        HStack(spacing: 7) {
                            Image(systemName: paused ? "pause.fill" : "waveform")
                            Text(paused ? "当前桌面 · 已暂停" : "当前桌面")
                        }
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.84))
                        Text(item.title)
                            .font(.system(size: 23, weight: .bold))
                            .lineLimit(1)
                        HStack(spacing: 6) {
                            Image(systemName: item.type.gallerySymbol)
                            Text(item.type.displayName)
                            if item.type == .video && item.fileSize > 0 {
                                Text("·")
                                Text(ByteCountFormatter.string(fromByteCount: item.fileSize, countStyle: .file))
                            }
                        }
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.8))
                    }
                    Spacer(minLength: 0)
                }
                .foregroundStyle(.white)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(item.title)
            HStack(spacing: 10) {
                control(paused ? "play.fill" : "pause.fill", paused ? "继续播放" : "暂停播放", toggle)
                control("shuffle", "换一张", next)
                control("slider.horizontal.3", "壁纸设置", open)
            }
        }
        .padding(16).padding(.trailing, 10)
        .background {
            ZStack {
                Color(red: 0.14, green: 0.16, blue: 0.22)
                if let image {
                    GeometryReader { proxy in
                        Image(nsImage: image).resizable().scaledToFill()
                            .frame(width: proxy.size.width, height: proxy.size.height)
                            .clipped()
                            .blur(radius: 24, opaque: true)
                            .saturation(1.24)
                    }
                }
                LinearGradient(colors: [.black.opacity(0.62), .black.opacity(0.56), .black.opacity(0.17)],
                               startPoint: .leading, endPoint: .trailing)
            }
        }
        .clipShape(shape)
        .overlay(shape.strokeBorder(.white.opacity(0.16), lineWidth: 0.8).allowsHitTesting(false))
        .task(id: item.previewURL) {
            image = nil
            guard let url = item.previewURL else { return }
            let loaded = await withCheckedContinuation { continuation in
                ThumbnailCache.shared.thumbnail(for: url) { continuation.resume(returning: $0) }
            }
            if !Task.isCancelled { image = loaded }
        }
    }

    private func control(_ symbol: String, _ title: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .semibold))
                .frame(width: 42, height: 42)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .galleryGlass(Circle())
        .accessibilityLabel(title)
        .help(title)
    }
}
