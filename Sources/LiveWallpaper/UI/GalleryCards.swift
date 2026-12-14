import SwiftUI

private struct ShelfPosition: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

struct GalleryShelf<Item: Identifiable, Tile: View>: View {
    let title: String
    let width: CGFloat
    let items: [Item]
    let more: () -> Void
    @ViewBuilder let tile: (Item) -> Tile
    @State private var firstVisible = 0
    @Namespace private var coordinateSpace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let columns = GalleryMetrics.shelfColumns(width: width)
        let step = (width + GalleryMetrics.spacing) / CGFloat(columns)
        let cardWidth = step - GalleryMetrics.spacing
        let last = max(0, items.count - columns)
        ScrollViewReader { reader in
            VStack(spacing: 13) {
                HStack(spacing: 0) {
                    Button(action: more) {
                        HStack(spacing: 6) {
                            Text(title).font(GalleryStyle.sectionTitle)
                            Image(systemName: "chevron.right").font(.system(size: 12, weight: .bold))
                                .foregroundStyle(.secondary)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain).help("查看全部").accessibilityAddTraits(.isHeader)
                    Spacer()
                    if last > 0 {
                        HStack(spacing: 1) {
                            ForEach([-1, 1], id: \.self) { direction in
                                GalleryIcon(direction < 0 ? "chevron.left" : "chevron.right",
                                            label: direction < 0 ? "上一组" : "下一组") {
                                    let next = min(last, max(0, firstVisible + direction * columns))
                                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.30)) {
                                        reader.scrollTo(items[next].id, anchor: .leading)
                                    }
                                }.disabled(direction < 0 ? firstVisible == 0 : firstVisible >= last)
                            }
                        }.padding(3).galleryGlass(Capsule())
                    }
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: GalleryMetrics.spacing) {
                        ForEach(items) { item in
                            tile(item).frame(width: cardWidth).id(item.id)
                        }
                    }
                    .background(GeometryReader { metrics in
                        Color.clear.preference(key: ShelfPosition.self, value: -metrics.frame(in: .named(coordinateSpace)).minX)
                    })
                }
                .coordinateSpace(name: coordinateSpace)
                .onPreferenceChange(ShelfPosition.self) { x in
                    let index = min(last, max(0, Int((x / step).rounded())))
                    if firstVisible != index { firstVisible = index }
                }
                .frame(width: width, height: ceil(cardWidth) + 58, alignment: .top)
            }
        }
    }
}

private struct GalleryTile: View {
    let image: NSImage?
    let title: String
    let subtitle: String
    let symbol: String
    let highlight: Bool
    let feedback: String
    let busy: Bool
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 17, style: .continuous)
        Button(action: action) {
            VStack(alignment: .leading, spacing: 11) {
                Color.clear.aspectRatio(1, contentMode: .fit)
                    .overlay { GalleryImage(image: image) }
                    .overlay {
                        if hovering || busy {
                            Color.black.opacity(0.18)
                            if busy { ProgressView().controlSize(.small).colorScheme(.dark) }
                            else {
                                Image(systemName: feedback).font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(.white).frame(width: 44, height: 44)
                                    .background(.black.opacity(0.22), in: Circle()).galleryGlass(Circle()).environment(\.colorScheme, .dark)
                            }
                        }
                    }
                    .clipShape(shape)
                    .shadow(color: .black.opacity(0.10), radius: 4, y: 2)
                    .overlay(shape.strokeBorder(highlight ? Color.accentColor : GalleryStyle.stroke, lineWidth: highlight ? 2.5 : 0.75))
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: hovering)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                    HStack(spacing: 5) {
                        Image(systemName: symbol).font(.system(size: 10.5, weight: .medium))
                        Text(subtitle).font(.system(size: 12)).lineLimit(1)
                    }
                    .foregroundStyle(highlight || symbol == "display" ? Color.accentColor : .secondary)
                }.frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 1).padding(.trailing, 27)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

struct GalleryLocalCard: View {
    let item: WallpaperItem
    let current: Bool
    let selected: Bool
    let favorite: Bool
    let select: () -> Void
    let toggleFavorite: () -> Void
    @State private var thumb: NSImage?
    @State private var hover = false
    var body: some View {
        GalleryTile(image: thumb, title: item.title,
                    subtitle: current ? "当前桌面 · " + item.type.displayName : item.type.displayName,
                    symbol: current ? "display" : item.type.gallerySymbol, highlight: selected || current,
                    feedback: "play.fill", busy: false, action: select)
            .help(item.title)
            .overlay(alignment: .bottomTrailing) {
                Button(action: toggleFavorite) {
                    Image(systemName: favorite ? "heart.fill" : "heart")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(favorite ? Color.pink : Color.secondary.opacity(hover ? 1 : 0.65))
                        .frame(width: 25, height: 29).contentShape(Rectangle())
                }.buttonStyle(.plain).help(favorite ? "取消收藏" : "收藏")
                    .accessibilityLabel(favorite ? "取消收藏" : "收藏")
            }
            .onHover { hover = $0 }
            .onAppear {
                guard thumb == nil, let url = item.previewURL else { return }
                ThumbnailCache.shared.thumbnail(for: url) { image in
                    thumb = image
                    guard item.type == .scene, let image, ThumbnailCache.shared.isNearBlack(image) else { return }
                    RenderedPreviewCache.shared.image(for: item) { rendered in
                        if let rendered { thumb = rendered }
                    }
                }
            }
            .onDisappear { RenderedPreviewCache.shared.cancel(item.id) }
    }
}

struct GalleryRemoteCard: View {
    let item: WorkshopFeed.Item
    let installed: Bool
    let current: Bool
    let available: Bool
    let play: () -> Void
    let download: () -> Void
    let showLocal: () -> Void
    let showDetail: () -> Void
    @State private var thumb: NSImage?
    @ObservedObject private var downloader = WorkshopDownloader.shared

    var body: some View {
        let job = downloader.jobs.first { $0.id == item.id }
        let busy = job.map { WorkshopDownloader.isActive($0.state) } ?? false
        let failed = job.map { if case .failed = $0.state { return true }; return false } ?? false
        let label = installed ? (current ? "当前桌面" : "已在壁纸库") : busy ? (job?.compactStatus ?? "下载中") : failed ? "重新下载" : "订阅并下载"
        let icon = installed ? (current ? "display" : "checkmark.circle") : failed ? "arrow.clockwise" : "arrow.down.circle"
        GalleryTile(image: thumb, title: item.title, subtitle: label, symbol: icon, highlight: installed && current,
                    feedback: installed ? "play.fill" : "arrow.down", busy: !installed && busy) {
            if installed { play() }
            else if !busy { download() }
        }
        .help(installed ? "播放「" + item.title + "」" : available ? item.title + " · " + label : downloader.unavailableMessage)
        .accessibilityHint(installed ? "播放壁纸" : label)
        .overlay(alignment: .bottomTrailing) {
            Button(action: showDetail) {
                Image(systemName: "arrow.up.right").font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary).frame(width: 25, height: 29).contentShape(Rectangle())
            }.buttonStyle(.plain).help("查看工坊详情").accessibilityLabel("查看工坊详情")
        }
        .contextMenu {
            if installed { Button("播放壁纸", action: play) }
            Button("查看工坊详情", action: showDetail)
            if installed { Button("在壁纸库中查看", action: showLocal) }
            else if !busy { Button("订阅并下载", action: download) }
        }
        .onAppear {
            if thumb == nil { ThumbnailCache.shared.remoteThumbnail(for: item.previewURL) { thumb = $0 } }
        }
    }
}
