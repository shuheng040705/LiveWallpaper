import SwiftUI

/// Keep the artwork and controls in separate layers so cycling never moves a button.
struct GalleryFeature: View {
    let items: [WorkshopFeed.Item]
    let libraryIDs: Set<String>
    let backendAvailable: Bool
    let visible: Bool
    let download: (WorkshopFeed.Item) -> Void
    let showDetail: (URL) -> Void
    let playLocal: (WorkshopFeed.Item) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.controlActiveState) private var activeState
    @State private var index = 0
    @State private var hovering = false
    @ObservedObject private var downloader = WorkshopDownloader.shared

    var body: some View {
        GeometryReader { proxy in
            if !items.isEmpty {
                let item = items[min(index, items.count - 1)]
                let size = proxy.size
                let inset = GalleryMetrics.featureInset(width: size.width)
                ZStack(alignment: .bottomLeading) {
                    FeatureArt(url: item.previewURL)
                        .allowsHitTesting(false)
                    if libraryIDs.contains(item.id) {
                        Button { playLocal(item) } label: {
                            Color.clear.contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).accessibilityHidden(true)
                    }
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: 9) {
                            Image(systemName: "sparkles").font(.system(size: 15))
                            Text("创意工坊精选").font(.system(size: 13, weight: .semibold))
                            if items.count > 1 {
                                Capsule().fill(.white.opacity(0.48)).frame(width: 23, height: 1)
                                Text(String(format: "%02d / %02d", min(index + 1, items.count), items.count))
                                    .font(.system(size: 12, weight: .medium).monospacedDigit()).tracking(1)
                            }
                        }
                        .foregroundStyle(.white.opacity(0.9))
                        Text(item.title)
                            .foregroundStyle(.white)
                            .font(.system(size: min(64, max(34, size.width * 0.042)), weight: .bold))
                            .tracking(-0.85).lineLimit(2).minimumScaleFactor(0.67)
                            .frame(width: size.width * 0.74, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .help(item.title).id(item.id).transition(.opacity)
                            .padding(.top, 13)
                        featureActions(item).padding(.top, 23)
                    }
                    .shadow(color: .black.opacity(0.27), radius: 8, y: 2)
                    .padding(.leading, inset)
                    .padding(.bottom, min(214, max(135, size.height * 0.195)))
                    choices(width: GalleryMetrics.stripWidth(width: size.width))
                        .frame(maxWidth: .infinity).frame(height: 80).padding(.bottom, 22)
                }
                .frame(width: size.width, height: size.height)
                .clipped()
                .onHover { hovering = $0 }
            }
        }
        .onChange(of: items.count) { count in if index >= count { index = 0 } }
        .task(id: visible && !hovering && !reduceMotion && activeState != .inactive && items.count > 1) {
            guard visible, !hovering, !reduceMotion, activeState != .inactive, items.count > 1 else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 9_000_000_000) } catch { return }
                guard !Task.isCancelled else { return }
                choose(index + 1)
            }
        }
    }

    private func choose(_ next: Int, preview: Bool = false) {
        guard !items.isEmpty else { return }
        let transition: Animation = preview ? .easeOut(duration: 0.14) : .easeInOut(duration: 0.34)
        withAnimation(reduceMotion ? nil : transition) {
            index = (next + items.count) % items.count
        }
    }

    private func choices(width: CGFloat) -> some View {
        let gap = min(11, width * 0.019)
        let side = max(22, min(62, (width - 70 - gap * 7) / 6))
        return HStack(spacing: gap) {
            if items.count > 1 { arrow(-1) }
            ForEach(Array(items.enumerated()), id: \.element.id) { i, option in
                Button { choose(i) } label: {
                    FeatureChoice(item: option, selected: i == index)
                        .frame(width: side, height: side)
                }
                .buttonStyle(.plain)
                .contentShape(Rectangle())
                .onHover { inside in
                    if inside && i != index { choose(i, preview: true) }
                }
                .help(option.title)
                .accessibilityLabel(option.title)
                .accessibilityAddTraits(i == index ? .isSelected : [])
            }
            if items.count > 1 { arrow(1) }
        }
        .padding(.vertical, 10).padding(.horizontal, 5)
        .background {
            Color.clear.galleryGlass(RoundedRectangle(cornerRadius: 22, style: .continuous))
                .allowsHitTesting(false)
        }
    }

    private func arrow(_ step: Int) -> some View {
        Button { choose(index + step) } label: {
            Image(systemName: step < 0 ? "chevron.left" : "chevron.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.primary)
                .frame(width: 29, height: 36)
                .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(step < 0 ? "上一张" : "下一张")
    }

    private func featureActions(_ item: WorkshopFeed.Item) -> some View {
        let installed = libraryIDs.contains(item.id)
        let job = downloader.jobs.first { $0.id == item.id }
        let busy = job.map { WorkshopDownloader.isActive($0.state) } ?? false
        let title = installed ? "播放壁纸" : busy ? (job?.compactStatus ?? "下载中") : "订阅并下载"
        return HStack(spacing: 10) {
            Button {
                if installed { playLocal(item) }
                else if !busy { download(item) }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: installed ? "play.fill" : busy ? "clock" : "arrow.down")
                    Text(title)
                }.font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.black.opacity(0.87))
                    .padding(.horizontal, 22).frame(height: 42)
                    .background(.white, in: Capsule())
            }
            .buttonStyle(.plain).disabled(busy && !installed)
            .help(installed || backendAvailable ? title : downloader.unavailableMessage)
            Button { showDetail(item.detailURL) } label: {
                HStack(spacing: 5) {
                    Text("详情")
                    Image(systemName: "arrow.up.right").font(.system(size: 10, weight: .bold))
                }
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Color.primary)
                .padding(.horizontal, 20).frame(height: 42)
                .galleryGlass(Capsule())
            }.buttonStyle(.plain).help("查看创意工坊详情")
        }
    }
}

/// Full bleed is confined to the hero. Keep the previous artwork until the next image is decoded.
private struct FeatureArt: View {
    let url: URL
    @State private var image: NSImage?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            ZStack {
                Color(white: 0.12)
                if let image {
                    Image(nsImage: image)
                        .resizable().interpolation(.high).scaledToFill()
                        .frame(width: size.width, height: size.height)
                        .clipped()
                        .id(ObjectIdentifier(image))
                        .transition(.opacity)
                }
                LinearGradient(stops: [
                    .init(color: .black.opacity(0.22), location: 0),
                    .init(color: .clear, location: 0.22),
                    .init(color: .clear, location: 0.41),
                    .init(color: .black.opacity(0.18), location: 0.62),
                    .init(color: .black.opacity(0.66), location: 1)
                ], startPoint: .top, endPoint: .bottom)
                LinearGradient(colors: [.black.opacity(0.63), .clear],
                               startPoint: .bottomLeading, endPoint: .init(x: 0.58, y: 0.43))
            }
            .frame(width: size.width, height: size.height)
            .clipped()
        }
        .task(id: url) {
            let loaded: NSImage? = await withCheckedContinuation { continuation in
                ThumbnailCache.shared.remoteThumbnail(for: url) { continuation.resume(returning: $0) }
            }
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) { image = loaded }
        }
    }
}

private struct FeatureChoice: View {
    let item: WorkshopFeed.Item
    let selected: Bool
    @State private var image: NSImage?
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        GalleryImage(image: image).clipShape(shape).opacity(selected ? 1 : 0.78)
            .overlay(shape.strokeBorder(.white.opacity(0.15), lineWidth: 0.7))
            .overlay(shape.inset(by: -3).stroke(.white.opacity(selected ? 1 : 0), lineWidth: 2))
            .onAppear {
                if image == nil { ThumbnailCache.shared.remoteThumbnail(for: item.previewURL) { image = $0 } }
            }
    }
}
