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
    @State private var selectedID: String?
    @Namespace private var indicator
    private var index: Int { items.firstIndex { $0.id == selectedID } ?? 0 }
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
                        featureCaption(item, size: size)
                            .padding(.bottom, 24)
                        featureActions(item)
                            .padding(.bottom, min(64, max(32, size.height * 0.057)))
                        choices(width: GalleryMetrics.stripWidth(width: size.width))
                            .frame(height: 80)
                    }
                    .padding(.leading, inset)
                    .padding(.bottom, GalleryMetrics.dockBottom(height: size.height))
                }
                .frame(width: size.width, height: size.height)
                .clipped()
                .onHover { hovering = $0 }
            }
        }
        .onChange(of: items) { updated in
            if !updated.contains(where: { $0.id == selectedID }) { selectedID = nil }
        }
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
            selectedID = items[(next + items.count) % items.count].id
        }
    }

    private func featureCaption(_ item: WorkshopFeed.Item, size: CGSize) -> some View {
        let caption = FeatureCaption(item.title)
        let width = min(size.width * 0.54, 920)
        let fontSize = min(72, size.height * 0.082, size.width * 0.052)
        return VStack(alignment: .leading, spacing: 15) {
            HStack(spacing: 10) {
                Image(systemName: "sparkles").font(.system(size: 15))
                Text("创意工坊精选").font(.system(size: 13, weight: .semibold)).tracking(1)
                if items.count > 1 {
                    Rectangle().fill(.white.opacity(0.48)).frame(width: 32, height: 1)
                    Text(String(format: "%02d / %02d", index + 1, items.count))
                        .font(.system(size: 12, weight: .medium).monospacedDigit()).tracking(1)
                }
            }
            .foregroundStyle(.white.opacity(0.86))
            VStack(alignment: .leading, spacing: 12) {
                Text(caption.title)
                    .font(.system(size: fontSize, weight: .bold))
                    .tracking(-1).lineLimit(2).minimumScaleFactor(0.56)
                if let subtitle = caption.subtitle {
                    Text(subtitle)
                        .font(.system(size: min(18, max(14, size.width * 0.012)), weight: .medium))
                        .foregroundStyle(.white.opacity(0.83)).lineLimit(2)
                }
            }
            .foregroundStyle(.white)
            .frame(width: width, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .id(item.id)
            .transition(.opacity)
            .help(item.title)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(item.title)
        }
        .shadow(color: .black.opacity(0.3), radius: 9, y: 3)
    }

    private func choices(width: CGFloat) -> some View {
        let gap = min(14, width * 0.023)
        let side = min(76, (width - gap * 5) / 6)
        return HStack(spacing: gap) {
            ForEach(Array(items.enumerated()), id: \.element.id) { i, option in
                Button { choose(i) } label: {
                    FeatureChoice(item: option, selected: i == index)
                        .frame(width: side, height: side)
                        .overlay {
                            if i == index {
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .inset(by: -4)
                                    .strokeBorder(.white, lineWidth: 2)
                                    .shadow(color: .black.opacity(0.40), radius: 4)
                                    .matchedGeometryEffect(id: "cover", in: indicator)
                            }
                        }
                }
                .buttonStyle(.plain)
                .contentShape(Rectangle())
                .onHover { inside in
                    if visible && inside && i != index { choose(i, preview: true) }
                }
                .help(option.title)
                .accessibilityLabel(option.title)
                .accessibilityAddTraits(i == index ? .isSelected : [])
            }
        }
        .shadow(color: .black.opacity(0.25), radius: 8, y: 5)
    }

    private func arrow(_ step: Int) -> some View {
        Button { choose(index + step) } label: {
            Image(systemName: step < 0 ? "chevron.left" : "chevron.right")
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 36, height: 42)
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
            if items.count > 1 {
                HStack(spacing: 0) {
                    arrow(-1)
                    Rectangle().fill(.primary.opacity(0.18)).frame(width: 1, height: 14)
                    arrow(1)
                }
                .padding(.horizontal, 4)
                .galleryGlass(Capsule())
            }
        }
    }
}

/// Many workshop titles include translations or author notes after a separator.
struct FeatureCaption {
    let title: String
    let subtitle: String?

    init(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let separators = [" | ", " ｜ ", " / ", "\n"]
        if let split = separators.compactMap({ text.range(of: $0) }).min(by: { $0.lowerBound < $1.lowerBound }),
           text[..<split.lowerBound].count >= 2 {
            title = text[..<split.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            subtitle = text[split.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            title = text
            subtitle = nil
        }
    }
}

private func loadCover(_ url: URL) async -> NSImage? {
    await withCheckedContinuation { continuation in
        ThumbnailCache.shared.remoteThumbnail(for: url) { continuation.resume(returning: $0) }
    }
}

/// Keep cached transitions seamless, but never leave the wrong cover behind a new title.
private struct FeatureArt: View {
    let url: URL
    @State private var image: NSImage?
    @State private var resolvedURL: URL?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            ZStack {
                GalleryBackdrop().environment(\.colorScheme, .dark)
                if let image {
                    // Keep almost the full height of a square cover. Extend its colors under the text.
                    let artWidth = min(size.width, max(size.height * 1.055, size.width * 0.66))
                    ZStack(alignment: .trailing) {
                        Image(nsImage: image).resizable().scaledToFill()
                            .frame(width: size.width / 6, height: size.height / 6)
                            .clipped().blur(radius: 11, opaque: true).scaleEffect(6.2)
                            .frame(width: size.width, height: size.height)
                        Image(nsImage: image)
                            .resizable().interpolation(.high).scaledToFill()
                            .frame(width: artWidth, height: size.height)
                            .clipped()
                            .mask(LinearGradient(stops: [
                                .init(color: .clear, location: 0),
                                .init(color: .black, location: 0.32)
                            ], startPoint: .leading, endPoint: .trailing))
                    }
                    .id(ObjectIdentifier(image))
                    .transition(.opacity)
                }
                LinearGradient(stops: [
                    .init(color: .black.opacity(0.48), location: 0),
                    .init(color: .black.opacity(0.36), location: 0.30),
                    .init(color: .clear, location: 0.69)
                ], startPoint: .leading, endPoint: .trailing)
                LinearGradient(stops: [
                    .init(color: .black.opacity(0.16), location: 0),
                    .init(color: .clear, location: 0.17),
                    .init(color: .clear, location: 0.45),
                    .init(color: .black.opacity(0.22), location: 0.72),
                    .init(color: .black.opacity(0.76), location: 1)
                ], startPoint: .top, endPoint: .bottom)
                if image == nil {
                    Group {
                        if resolvedURL == url {
                            Label("封面暂不可用", systemImage: "photo")
                                .foregroundStyle(.white.opacity(0.75))
                        } else {
                            ProgressView().controlSize(.small).tint(.white)
                                .accessibilityLabel("正在加载封面")
                        }
                    }
                    .position(x: size.width * 0.74, y: size.height * 0.42)
                }
            }
            .frame(width: size.width, height: size.height)
            .clipped()
        }
        .task(id: url) {
            // A slow request must not blank a newer selection when quickly scrubbing.
            do { try await Task.sleep(nanoseconds: 220_000_000) } catch { return }
            if !Task.isCancelled && resolvedURL != url { image = nil }
        }
        .task(id: url) {
            let loaded = await loadCover(url)
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) {
                resolvedURL = url
                image = loaded
            }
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
            .scaleEffect(selected ? 1 : 0.94)
            .task(id: item.previewURL) {
                let loaded = await loadCover(item.previewURL)
                guard !Task.isCancelled else { return }
                image = loaded
            }
    }
}
