import SwiftUI

extension Notification.Name {
    static let galleryPlaybackChanged = Notification.Name("LiveWallpaper.galleryPlaybackChanged")
}

enum GalleryMetrics {
    static let spacing: CGFloat = 20
    static func columnCount(width: CGFloat, minimum: CGFloat) -> Int {
        max(1, Int((width + spacing) / (minimum + spacing)))
    }
    static func featureInset(width: CGFloat) -> CGFloat {
        min(68, max(22, width * 0.042))
    }

    static func dockBottom(height: CGFloat) -> CGFloat {
        min(76, max(49, height * 0.075))
    }

    static func stripWidth(width: CGFloat) -> CGFloat {
        let playerWidth: CGFloat = width < 1080 ? 144 : 280
        let available = width - 2 * featureInset(width: width) - playerWidth - 28
        return max(0, min(available, 620, max(440, width * 0.48)))
    }

    static func shelfColumns(width: CGFloat) -> Int {
        max(2, columnCount(width: width, minimum: LibraryView.GridSize.medium.minimum))
    }
}

enum GalleryStyle {
    static let inset: CGFloat = 34
    static let header: CGFloat = 78
    static let sectionTitle = Font.system(size: 22, weight: .bold)
    static let field = Color.primary.opacity(0.055)
    static let stroke = Color.primary.opacity(0.09)
    static let sidebar = Color(nsColor: .windowBackgroundColor).opacity(0.50)
}

extension WallpaperType {
    var gallerySymbol: String {
        switch self {
        case .scene: return "square.3.layers.3d"
        case .video: return "film"
        case .web: return "globe"
        case .application: return "macwindow"
        case .unknown: return "photo"
        }
    }
}

struct GalleryIcon: View {
    let symbol: String
    let label: String
    let action: () -> Void
    @State private var hovering = false
    init(_ symbol: String, label: String, action: @escaping () -> Void) {
        self.symbol = symbol; self.label = label; self.action = action
    }
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .medium)).foregroundStyle(.primary.opacity(0.85))
                .frame(width: 30, height: 28)
                .background(hovering ? GalleryStyle.stroke : .clear, in: RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).onHover { hovering = $0 }.help(label).accessibilityLabel(label)
    }
}

/// Use the system material where available. Keep contrast and the same shapes on older systems.
extension View {
    @ViewBuilder
    func galleryGlass<S: InsettableShape>(_ shape: S) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            self.glassEffect(.regular, in: shape)
        } else {
            self.galleryMaterial(shape)
        }
        #else
        self.galleryMaterial(shape)
        #endif
    }

    private func galleryMaterial<S: InsettableShape>(_ shape: S) -> some View {
        background(.regularMaterial, in: shape)
            .overlay(shape.strokeBorder(.white.opacity(0.19), lineWidth: 0.8).allowsHitTesting(false))
            .shadow(color: .black.opacity(0.1), radius: 8, y: 4)
    }
}

struct GalleryBackdrop: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let dark = scheme == .dark
        ZStack {
            Color(white: dark ? 0.073 : 0.968)
            RadialGradient(colors: [Color.indigo.opacity(dark ? 0.25 : 0.13), .clear],
                           center: .init(x: 0.83, y: -0.14), startRadius: 0, endRadius: 700)
            RadialGradient(colors: [Color.teal.opacity(dark ? 0.12 : 0.08), .clear],
                           center: .init(x: 0.02, y: 1.1), startRadius: 0, endRadius: 600)
        }
        .allowsHitTesting(false)
    }
}

struct GalleryTabs: View {
    let selected: LibraryView.Tab
    let select: (LibraryView.Tab) -> Void
    @Environment(\.colorScheme) private var scheme
    @Namespace private var namespace
    @State private var hovered: LibraryView.Tab?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 3) {
            ForEach([LibraryView.Tab.home, .workshop, .library]) { tab in
                let active = selected == tab
                Button { select(tab) } label: {
                    HStack(spacing: 7) {
                        Image(systemName: tab.icon).symbolVariant(active ? .fill : .none)
                            .font(.system(size: 14, weight: .medium))
                        Text(tab.title).font(.system(size: 14, weight: .semibold))
                    }
                    .foregroundStyle(.primary.opacity(active || hovered == tab ? 1 : 0.76))
                    .padding(.horizontal, 19).frame(height: 36)
                    .background {
                        if active {
                            Capsule()
                                .fill(LinearGradient(colors: [
                                    Color.white.opacity(scheme == .dark ? 0.24 : 0.95),
                                    Color.white.opacity(scheme == .dark ? 0.10 : 0.55)
                                ], startPoint: .topLeading, endPoint: .bottomTrailing))
                                .overlay(Capsule().strokeBorder(.white.opacity(scheme == .dark ? 0.25 : 0.72), lineWidth: 0.75))
                                .shadow(color: .black.opacity(0.12), radius: 4, y: 2)
                                .matchedGeometryEffect(id: "selection", in: namespace)
                        } else if hovered == tab {
                            Capsule().fill(.primary.opacity(0.055))
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(active ? .isSelected : [])
                .onHover { if $0 { hovered = tab } else if hovered == tab { hovered = nil } }
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.86), value: selected)
        .padding(5).galleryGlass(Capsule())
    }
}

struct GalleryPlayer: View {
    let item: WallpaperItem
    let paused: Bool
    let compact: Bool
    let open: () -> Void
    let toggle: () -> Void
    @State private var thumb: NSImage?
    var body: some View {
        HStack(spacing: 8) {
            Button(action: open) {
                HStack(spacing: 9) {
                    GalleryImage(image: thumb)
                        .frame(width: 34, height: 34)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    if !compact {
                        VStack(alignment: .leading, spacing: 3) {
                            Label(paused ? "已暂停" : "当前桌面", systemImage: paused ? "pause.fill" : "waveform")
                                .font(.system(size: 10.5, weight: .medium)).foregroundStyle(.secondary)
                            Text(item.title).font(.system(size: 12, weight: .medium)).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).help(item.title)
            GalleryIcon(paused ? "play.fill" : "pause.fill", label: paused ? "继续播放" : "暂停播放", action: toggle)
        }
        .frame(width: compact ? 72 : 210)
        .padding(.horizontal, 8).padding(.vertical, 6)
        .galleryGlass(RoundedRectangle(cornerRadius: 17, style: .continuous))
        .onAppear {
            if let url = item.previewURL { ThumbnailCache.shared.thumbnail(for: url) { thumb = $0 } }
        }
    }
}

/// Scale the complete preview into its slot. The image never determines its parent's layout.
struct GalleryImage: View {
    let image: NSImage?
    var body: some View {
        GalleryStyle.field.overlay {
            if let image {
                Image(nsImage: image).resizable().interpolation(.high).scaledToFit()
            } else {
                Image(systemName: "photo").foregroundStyle(.tertiary)
            }
        }
    }
}
