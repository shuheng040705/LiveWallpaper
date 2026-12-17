import SwiftUI
import Combine

/// The tab bar and macOS menu commands navigate the same window.
final class GalleryNavigation: ObservableObject {
    @Published var tab: LibraryView.Tab
    init() {
        tab = WPEnv.vars["WP_PREVIEW_SETTINGS"] != nil ? .settings :
            WPEnv.vars["WP_PREVIEW_TAB"].flatMap(LibraryView.Tab.init(rawValue:)) ?? .home
    }
}

struct LibraryView: View {
    @ObservedObject var library: WallpaperLibrary
    @ObservedObject var navigation: GalleryNavigation
    var currentID: String?
    var actions: LibraryActions

    init(library: WallpaperLibrary, currentID: String?, actions: LibraryActions, navigation: GalleryNavigation) {
        self.navigation = navigation
        self.library = library
        self.currentID = currentID
        self.actions = actions
        // libraryWindow 在扫描完成后才构造视图；预览模式可在第一帧直接带出侧栏，避免截图时序竞争。
        if let preview = WPEnv.vars["WP_PREVIEW_PANEL"] {
            _settingsItemID = State(initialValue: library.item(id: preview)?.id ?? library.items.first?.id)
        }
    }

    /// 首页精选和各工坊分类共享同一份缓存。
    @ObservedObject private var workshopFeed = WorkshopFeed.shared

    enum Tab: String, CaseIterable, Identifiable {
        case home, library, workshop, settings
        var id: String { rawValue }
        var title: String {
            switch self {
            case .home: return "首页"
            case .library: return "壁纸库"
            case .workshop: return "创意工坊"
            case .settings: return "设置"
            }
        }
        var icon: String {
            switch self {
            case .home: return "house"
            case .library: return "square.grid.2x2"
            case .workshop: return "safari"
            case .settings: return "gearshape"
            }
        }
    }

    private var tab: Tab { navigation.tab }
    @State private var search = ""
    @State private var favorites: Set<String> = PreferencesStore.shared.favorites
    @State private var downloadBackendAvailable = false
    @State private var settingsItemID: String?

    // 壁纸库筛选:类型(nil=全部)、仅收藏、搜索、分级、排序、网格大小。
    @State private var typeFilter: WallpaperType? = nil
    @State private var favOnly = false

    enum GridSize: String, CaseIterable {
        case small, medium, large
        var title: String { switch self { case .small: return "小"; case .medium: return "中"; case .large: return "大" } }
        var icon: String { switch self { case .small: return "square.grid.3x3"; case .medium: return "square.grid.2x2"; case .large: return "square" } }
        var minimum: CGFloat { switch self { case .small: return 178; case .medium: return 242; case .large: return 322 } }
    }
    @State private var gridSize = GridSize(rawValue: PreferencesStore.shared.gridSizeRaw) ?? .medium


    enum SortKey: String, CaseIterable {
        case date, name, type, size
        var title: String {
            switch self {
            case .date: return "添加时间"
            case .name: return "名称"
            case .type: return "类型"
            case .size: return "大小"
            }
        }
    }
    @State private var sortKey = SortKey(rawValue: PreferencesStore.shared.sortKeyRaw) ?? .date
    @State private var sortDesc = PreferencesStore.shared.sortDescending

    @State private var selectedRatings: Set<ContentRating> =
        Set(PreferencesStore.shared.selectedRatings.compactMap { ContentRating(rawValue: $0) })

    private func ratingOK(_ item: WallpaperItem) -> Bool {
        let r: ContentRating = item.contentRating == .unknown ? .everyone : item.contentRating
        return selectedRatings.contains(r)
    }
    private var ratingFilteredItems: [WallpaperItem] { library.items.filter(ratingOK) }

    private var filtered: [WallpaperItem] {
        let matched = ratingFilteredItems.filter { item in
            (typeFilter == nil || item.type == typeFilter)
            && (!favOnly || favorites.contains(item.id))
            && (search.isEmpty || item.title.localizedCaseInsensitiveContains(search))
        }
        return sorted(matched)
    }

    private func sorted(_ items: [WallpaperItem]) -> [WallpaperItem] {
        let asc: (WallpaperItem, WallpaperItem) -> Bool
        switch sortKey {
        case .type:
            asc = { a, b in
                if a.type != b.type { return a.type.sortOrder < b.type.sortOrder }
                return a.title.localizedStandardCompare(b.title) == .orderedAscending
            }
        case .name: asc = { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .date: asc = { $0.modifiedDate < $1.modifiedDate }
        case .size: asc = { $0.fileSize < $1.fileSize }
        }
        let s = items.sorted(by: asc)
        return sortDesc ? s.reversed() : s
    }

    private func toggleRating(_ r: ContentRating) {
        var s = selectedRatings
        if s.contains(r) { if s.count > 1 { s.remove(r) } } else { s.insert(r) }
        selectedRatings = s
        PreferencesStore.shared.selectedRatings = Set(s.map { $0.rawValue })
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var searchFocused: Bool
    @State private var paused = false
    @State private var returnToFeature = false
    @State private var featured: [WorkshopFeed.Item] = []
    private var layoutAnimation: Animation? { reduceMotion ? nil : .easeOut(duration: 0.2) }

    private var inspector: WallpaperItem? { settingsItemID.flatMap { library.item(id: $0) } }
    var body: some View {
        GeometryReader { proxy in
            HStack(spacing: 0) {
                ZStack(alignment: .top) {
                    GalleryBackdrop()
                    Group {
                        switch tab {
                        case .home: homeView
                        case .library: libraryBrowse
                        case .workshop: WorkshopView(library: library, actions: actions, openSettings: { go(.settings) })
                        case .settings:
                            VStack(alignment: .leading, spacing: 0) {
                                Text("设置").font(.system(size: 26, weight: .bold))
                                    .padding(.horizontal, 22).accessibilityAddTraits(.isHeader)
                                SettingsForm(actions: actions, currentItem: currentID.flatMap { library.item(id: $0) })
                                    .scrollContentBackground(.hidden)
                            }
                            .frame(maxWidth: 860)
                        }
                    }
                    .padding(.top, tab == .home ? 0 : GalleryStyle.header)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    GalleryTabs(selected: tab) { destination in
                        if destination == .home && tab == .home { returnToFeature.toggle() }
                        go(destination)
                    }
                    .padding(.top, 14)
                }
                if let item = inspector {
                    Divider()
                    WallpaperSettingsPanel(
                        item: item,
                        onApply: { actions.onApplySettings(item) },
                        onClose: { withAnimation(layoutAnimation) { self.settingsItemID = nil } },
                        onOpenWorkshop: {
                            if let url = WorkshopWebAddress.detailURL(item.id) { openWorkshop(url) }
                        },
                        onUnsubscribe: WallpaperUninstallPolicy.isSteamWorkshopID(item.id) ? {
                            actions.onUnsubscribe(item)
                            favorites = PreferencesStore.shared.favorites
                            withAnimation(layoutAnimation) { self.settingsItemID = nil }
                        } : nil
                    )
                    .frame(width: proxy.size.width >= 1340 ? 360 : 332)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .ignoresSafeArea(.container, edges: .top)
        .frame(minWidth: 990, minHeight: 640)
        .background {
            if tab == .home || tab == .library {
                Button("搜索壁纸库", action: focusLibrarySearch)
                    .keyboardShortcut("f", modifiers: .command)
                    .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .galleryPlaybackChanged)) { _ in paused = actions.isPaused() }
        .onChange(of: currentID) { _ in paused = actions.isPaused() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            paused = actions.isPaused()
            refreshDownloadBackendAvailability()
        }
        .onAppear {
            paused = actions.isPaused()
            favorites = PreferencesStore.shared.favorites
            refreshDownloadBackendAvailability()
            if WPEnv.vars["WP_PREVIEW_PANEL"] != nil, settingsItemID == nil {
                settingsItemID = filtered.first?.id
            }
        }
        .onReceive(WorkshopDownloader.shared.$backend.receive(on: DispatchQueue.main)) { _ in
            refreshDownloadBackendAvailability()
        }
        .onChange(of: tab) { newTab in
            if newTab == .home { refreshDownloadBackendAvailability() }
            if newTab == .settings {
                searchFocused = false
                settingsItemID = nil
            }
        }
        // UI 截图模式下库扫描可能晚于 onAppear 完成；首项出现时再打开一次侧栏，避免预览图漏掉面板。
        .onChange(of: library.items.map(\.id)) { ids in
            if let selected = settingsItemID, !ids.contains(selected) { settingsItemID = nil }
            if WPEnv.vars["WP_PREVIEW_PANEL"] != nil, settingsItemID == nil {
                settingsItemID = filtered.first?.id
            }
        }
    }

    // MARK: - Navigation

    private func go(_ destination: Tab) {
        searchFocused = false
        search = ""
        typeFilter = nil
        favOnly = false
        settingsItemID = nil
        navigation.tab = destination
    }

    private func focusLibrarySearch() {
        if tab != .library { go(.library) }
        DispatchQueue.main.async { searchFocused = true }
    }

    private func desktopControls(compact: Bool) -> some View {
        HStack(spacing: 10) {
            Button { go(.settings) } label: {
                Image(systemName: "gearshape").font(.system(size: 18, weight: .medium))
                    .frame(width: 44, height: 44).contentShape(Circle())
            }
            .buttonStyle(.plain).galleryGlass(Circle()).help("设置").accessibilityLabel("设置")
            if let currentID, let active = library.item(id: currentID), ratingOK(active) {
                GalleryPlayer(item: active, paused: paused, compact: compact, open: {
                    go(.library)
                    settingsItemID = active.id
                }, toggle: {
                    actions.onTogglePause()
                    paused = actions.isPaused()
                }).id(active.id)
            }
        }
    }

    private func collectionBar(count: Int, compact: Bool) -> some View {
        HStack(spacing: compact ? 7 : 12) {
            HStack(spacing: 8) {
                Text("壁纸库")
                    .font(.system(size: compact ? 24 : 30, weight: .bold))
                    .accessibilityAddTraits(.isHeader)
                Text("\(count)")
                    .font(.system(size: 13, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(GalleryStyle.stroke, in: Capsule())
                    .accessibilityLabel("\(count) 张壁纸")
            }
            Spacer(minLength: 0)
            Button { favOnly.toggle() } label: {
                HStack(spacing: 6) {
                    Image(systemName: favOnly ? "heart.fill" : "heart")
                        .foregroundStyle(favOnly ? Color.pink : Color.primary)
                    if !compact { Text("收藏") }
                }
                .font(.system(size: 13, weight: .medium))
                .frame(height: 35).padding(.horizontal, 12).contentShape(Capsule())
            }
            .buttonStyle(.plain).galleryGlass(Capsule())
            .help("只看收藏").accessibilityLabel("只看收藏").accessibilityAddTraits(favOnly ? .isSelected : [])
            libraryTools
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("搜索壁纸库", text: $search)
                    .textFieldStyle(.plain).focused($searchFocused)
                    .onExitCommand { search = ""; searchFocused = false }
                if !search.isEmpty {
                    Button { search = ""; searchFocused = true } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }.buttonStyle(.plain).help("清除搜索")
                } else if !searchFocused && !compact {
                    Text("⌘F").font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
            .font(.system(size: 13))
            .padding(.horizontal, 12).frame(width: compact ? 146 : 214, height: 35)
            .galleryGlass(Capsule())
            .overlay(Capsule().strokeBorder(searchFocused ? Color.accentColor : .clear, lineWidth: 2))
        }
        .padding(.horizontal, GalleryStyle.inset).padding(.bottom, 16)
    }

    private var typePicker: some View {
        HStack(spacing: 8) {
            ForEach([nil, WallpaperType.scene, .video, .web], id: \.self) { type in
                let active = typeFilter == type
                Button { typeFilter = type } label: {
                    HStack(spacing: 6) {
                        Image(systemName: type?.gallerySymbol ?? "square.grid.2x2")
                            .font(.system(size: 12, weight: .medium))
                        Text(type?.displayName ?? "全部")
                            .font(.system(size: 13, weight: active ? .semibold : .medium))
                    }
                    .padding(.horizontal, 15).frame(height: 32)
                    .foregroundStyle(active ? Color(nsColor: .windowBackgroundColor) : .secondary)
                    .background(active ? Color.primary : .clear, in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(active ? .isSelected : [])
            }
            Spacer()
        }
        .padding(.horizontal, GalleryStyle.inset)
        .padding(.bottom, 13)
    }

    private var libraryTools: some View {
        HStack(spacing: 5) {
            Menu {
                Picker("缩略图大小", selection: Binding(get: { gridSize }, set: { size in
                    gridSize = size
                    PreferencesStore.shared.gridSizeRaw = size.rawValue
                })) {
                    ForEach(GridSize.allCases, id: \.self) { size in
                        Label(size.title, systemImage: size.icon).tag(size)
                    }
                }
            } label: {
                Image(systemName: gridSize.icon).font(.system(size: 15)).frame(width: 29, height: 28)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("缩略图大小")
            sortMenu
            Menu {
                Section("显示内容分级") {
                    ForEach([ContentRating.everyone, .questionable, .mature], id: \.self) { rating in
                        Toggle(rating.displayName, isOn: Binding(get: { selectedRatings.contains(rating) },
                                                               set: { _ in toggleRating(rating) }))
                            .disabled(selectedRatings == [rating])
                    }
                }
            } label: {
                Image(systemName: selectedRatings.count < 3
                      ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                    .font(.system(size: 16)).frame(width: 29, height: 28)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("内容分级")
            GalleryIcon("gearshape", label: "设置") { go(.settings) }
        }.fixedSize().padding(.horizontal, 8).frame(height: 35).galleryGlass(Capsule())
    }

    private var sortMenu: some View {
        Menu {
            Picker("排序", selection: Binding(get: { sortKey }, set: { sortKey = $0; PreferencesStore.shared.sortKeyRaw = $0.rawValue })) {
                ForEach(SortKey.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Divider()
            Picker("顺序", selection: Binding(get: { sortDesc }, set: { sortDesc = $0; PreferencesStore.shared.sortDescending = $0 })) {
                Text("降序").tag(true); Text("升序").tag(false)
            }
        } label: {
            Image(systemName: "arrow.up.arrow.down").font(.system(size: 15, weight: .medium))
                .frame(width: 29, height: 28)
        }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help("排序 · " + sortKey.title + (sortDesc ? "降序" : "升序"))
    }

    // MARK: - Home

    private var homeView: some View {
        let candidates = workshopFeed.heroItems(18)
        return GeometryReader { proxy in
            let width = max(1, proxy.size.width - 2 * GalleryStyle.inset)
            let libraryIDs = Set(library.items.map(\.id))
            let picks = featured.isEmpty ? Array(candidates.prefix(6)) : featured
            let recent = Array(ratingFilteredItems.sorted { $0.modifiedDate > $1.modifiedDate }.prefix(14))
            if !picks.isEmpty {
                HomePager(returnToFeature: returnToFeature) { visible in
                    GalleryFeature(items: picks, libraryIDs: libraryIDs,
                                   backendAvailable: downloadBackendAvailable, visible: visible,
                                   download: startWorkshopDownload, showDetail: openWorkshop, playLocal: playLocal)
                } controls: {
                    desktopControls(compact: proxy.size.width < 1080)
                } shelves: {
                    homeShelves(width: width, recent: recent, libraryIDs: libraryIDs)
                        .frame(width: width, alignment: .leading)
                }
            } else {
                ScrollView {
                    VStack(spacing: 28) {
                        HStack {
                            if workshopFeed.isLoadingAny {
                                ProgressView().controlSize(.small)
                            } else if workshopFeed.allFailed {
                                offlineNotice
                            }
                            Spacer()
                            desktopControls(compact: true)
                        }
                        homeShelves(width: width, recent: recent, libraryIDs: libraryIDs)
                    }
                    .frame(width: width, alignment: .leading)
                    .padding(.horizontal, GalleryStyle.inset)
                    .padding(.bottom, 36)
                }
                .padding(.top, GalleryStyle.header)
            }
        }
        .task(id: candidates) {
            let large = await ThumbnailCache.shared.largeCachedPreviews(candidates.map(\.previewURL))
            guard !Task.isCancelled else { return }
            // Prefer crisp artwork for the opening slides. Keep the week's top picks accessible.
            let lead = candidates.filter { large.contains($0.previewURL) }.prefix(3)
            let rest = candidates.filter { !lead.contains($0) }
            featured = Array((Array(lead) + rest).prefix(6))
        }
        .onAppear {
            workshopFeed.loadHome(limit: 18)
            refreshDownloadBackendAvailability()
        }
    }

    private func homeShelves(width: CGFloat, recent: [WallpaperItem], libraryIDs: Set<String>) -> some View {
        VStack(alignment: .leading, spacing: 27) {
            if !recent.isEmpty {
                GalleryShelf(title: "最近添加", symbol: "clock", width: width, items: recent,
                             more: { go(.library) }) { item in
                    localCard(item)
                }
            }
            ForEach(WorkshopFeed.Sort.allCases, id: \.self) { sort in
                let section = workshopFeed.section(sort)
                if !section.items.isEmpty {
                    GalleryShelf(title: sort.shelfTitle, symbol: sort.shelfIcon, width: width, items: section.items,
                                 more: { openWorkshop(WorkshopWebAddress.browseURL(for: sort)) }) { item in
                        GalleryRemoteCard(item: item, installed: libraryIDs.contains(item.id),
                                          current: item.id == currentID, available: downloadBackendAvailable,
                                          play: { playLocal(item) },
                                          download: { startWorkshopDownload(item) },
                                          showLocal: { showLocal(item) },
                                          showDetail: { openWorkshop(item.detailURL) })
                    }
                } else if section.isLoading && workshopFeed.hasAnyContent {
                    HStack {
                        Text(sort.shelfTitle).font(GalleryStyle.sectionTitle)
                        ProgressView().controlSize(.small)
                    }
                } else if section.failed && !workshopFeed.allFailed {
                    HStack {
                        Text(sort.shelfTitle).font(GalleryStyle.sectionTitle)
                        Spacer()
                        Button("重新加载") { workshopFeed.loadIfNeeded(sort: sort, limit: 18, force: true) }
                    }
                }
            }
        }
    }

    private var offlineNotice: some View {
        HStack(spacing: 18) {
            Image(systemName: "wifi.exclamationmark").font(.title)
            VStack(alignment: .leading, spacing: 5) {
                Text("暂时无法载入工坊精选").font(.headline)
                Text("仍可浏览本地壁纸。").foregroundStyle(.secondary)
            }
            Spacer()
            Button("重新加载") { workshopFeed.loadHome(limit: 18, force: true) }
            Button("查看壁纸库") { go(.library) }
        }
        .padding(24).background(GalleryStyle.field, in: RoundedRectangle(cornerRadius: 16))
    }

    private func playLocal(_ remote: WorkshopFeed.Item) {
        guard let local = library.item(id: remote.id) else { return }
        guard ratingOK(local) else {
            let alert = NSAlert()
            alert.messageText = "这张壁纸已被内容分级筛选隐藏"
            alert.informativeText = "可在壁纸库的筛选菜单中调整内容分级。"
            alert.addButton(withTitle: "知道了")
            if let window = NSApp.keyWindow { alert.beginSheetModal(for: window) }
            return
        }
        actions.onSelect(local)
    }

    private func showLocal(_ remote: WorkshopFeed.Item) {
        guard let local = library.item(id: remote.id), ratingOK(local) else {
            go(.library)
            return
        }
        go(.library)
        settingsItemID = local.id
    }

    // MARK: - Collection

    private var libraryBrowse: some View {
        let result = filtered
        return GeometryReader { proxy in
            let width = max(1, proxy.size.width - 2 * GalleryStyle.inset)
            let count = GalleryMetrics.columnCount(width: width, minimum: gridSize.minimum)
            let columns = Array(repeating: GridItem(.flexible(), spacing: GalleryMetrics.spacing), count: count)
            VStack(spacing: 0) {
                collectionBar(count: result.count, compact: width < 780)
                typePicker
                if result.isEmpty {
                    Spacer()
                    collectionEmpty
                    Spacer()
                } else {
                    ScrollViewReader { reader in
                        ScrollView {
                            VStack(spacing: 21) {
                                if settingsItemID == nil, !favOnly, search.isEmpty, typeFilter == nil,
                                   let currentID, let active = library.item(id: currentID), ratingOK(active) {
                                    GalleryDesktop(item: active, paused: paused, open: {
                                        withAnimation(layoutAnimation) { settingsItemID = currentID }
                                    }, toggle: {
                                        actions.onTogglePause()
                                        paused = actions.isPaused()
                                    }, next: actions.onNext)
                                }
                                LazyVGrid(columns: columns, spacing: 25) {
                                    ForEach(result) { item in localCard(item).id(item.id) }
                                }
                            }
                            .id("collection-top")
                            .padding(.horizontal, GalleryStyle.inset).padding(.top, 5).padding(.bottom, 32)
                        }
                        .task(id: settingsItemID) {
                            guard let id = settingsItemID else { return }
                            // Let the new grid settle when the inspector changes its column count.
                            await Task.yield()
                            if !Task.isCancelled { reader.scrollTo(id, anchor: .center) }
                        }
                        .onChange(of: result.first?.id) { first in
                            if first != nil, settingsItemID == nil { reader.scrollTo("collection-top", anchor: .top) }
                        }
                    }
                }
            }
        }
    }

    private var collectionEmpty: some View {
        let empty = library.items.isEmpty
        return VStack(spacing: 12) {
            Image(systemName: empty ? "photo.on.rectangle.angled" : (favOnly ? "heart" : "magnifyingglass"))
                .font(.system(size: 36, weight: .light)).foregroundStyle(.secondary)
            Text(empty ? (library.isScanning ? "正在扫描壁纸…" : "壁纸库为空") :
                    (favOnly && favorites.isEmpty ? "还没有收藏" : "没有匹配的壁纸"))
                .font(.title3.weight(.semibold))
            Text(empty ? library.rootURL.path : (favOnly && favorites.isEmpty ?
                 "点按壁纸旁的爱心即可收藏。" : "试试其他关键词，或调整内容分级。"))
                .foregroundStyle(.secondary).lineLimit(2)
            if !library.isScanning {
                Button(empty ? "浏览创意工坊" : "查看全部壁纸") { go(empty ? .workshop : .library) }
                    .controlSize(.large).padding(.top, 4)
            }
        }.padding(.horizontal, 28)
    }

    private func localCard(_ item: WallpaperItem) -> some View {
        GalleryLocalCard(item: item, current: item.id == currentID,
                         selected: item.id == settingsItemID, favorite: favorites.contains(item.id),
                         select: { selectWallpaper(item) }, toggleFavorite: { toggleFavorite(item.id) })
            .contextMenu { cardMenu(item) }
    }

    private func openWorkshop(_ url: URL) {
        SteamWorkshopBrowser.shared.open(url)
        go(.workshop)
    }

    private func toggleFavorite(_ id: String) {
        PreferencesStore.shared.toggleFavorite(id)
        favorites = PreferencesStore.shared.favorites
    }

    private func refreshDownloadBackendAvailability() {
        downloadBackendAvailable = WorkshopDownloader.shared.isSelectedBackendAvailable
    }

    private func workshopInLibraryOnAction(_ id: String) -> Bool {
        library.items.contains { $0.id == id } || LocalWallpaperProbe.isReady(
            at: PreferencesStore.shared.libraryRoot.appendingPathComponent(id, isDirectory: true)
        )
    }

    /// 点击工坊推荐卡片/hero:**直接在 app 内订阅 + 下载**该壁纸到本地库(不再跳转创意工坊网页 tab)。
    private func startWorkshopDownload(_ item: WorkshopFeed.Item) {
        // A download can finish between rendering the button and handling its click.
        if workshopInLibraryOnAction(item.id) { playLocal(item); return }
        let backendOK = WorkshopDownloader.shared.isSelectedBackendAvailable
        downloadBackendAvailable = backendOK
        guard backendOK else {
            let alert = NSAlert()
            alert.messageText = "没有可用的 Steam 下载后端"
            alert.informativeText = WorkshopDownloader.shared.unavailableMessage
            alert.alertStyle = .warning
            alert.addButton(withTitle: "好")
            alert.runModal()
            return
        }
        // 立即入队并开始下载(尺寸只用于进度估算,这里拿不到精确大小传 0,不影响下载与块进度)。
        WorkshopAcquisition.start(id: item.id, title: item.title)
    }

    // MARK: - Local wallpaper actions

    private func selectWallpaper(_ item: WallpaperItem) {
        actions.onSelect(item)
        guard tab == .library else { return }
        withAnimation(layoutAnimation) { settingsItemID = item.id }
    }

    @ViewBuilder
    private func cardMenu(_ item: WallpaperItem) -> some View {
        Button { selectWallpaper(item) } label: { Label("设为壁纸", systemImage: "play.fill") }
        Button { withAnimation(layoutAnimation) { settingsItemID = item.id } } label: { Label("壁纸设置…", systemImage: "slider.horizontal.3") }
        Button {
            toggleFavorite(item.id)
        } label: {
            Label(favorites.contains(item.id) ? "取消收藏" : "收藏",
                  systemImage: favorites.contains(item.id) ? "heart.slash" : "heart")
        }
        Button { NSWorkspace.shared.activateFileViewerSelecting([item.folderURL]) } label: { Label("在访达中显示", systemImage: "folder") }
        Divider()
        if WallpaperUninstallPolicy.isSteamWorkshopID(item.id) {
            Button(role: .destructive) {
                // 删除动作不再弹确认框；右键即执行。Steam 工坊项目仍由 onUnsubscribe
                // 先同步退订，成功后再清理本地文件，失败时保留本地壁纸。
                actions.onUnsubscribe(item)
                favorites = PreferencesStore.shared.favorites
            } label: {
                Label("卸载（同时同步订阅）", systemImage: "trash")
            }
        } else {
            Button(role: .destructive) {
                // 本地壁纸右键直接移入废纸篓，不再打断操作询问。
                actions.onDelete(item)
                favorites = PreferencesStore.shared.favorites
            } label: {
                Label("卸载本地壁纸", systemImage: "trash")
            }
        }
    }

}
