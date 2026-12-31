import SwiftUI
import UniformTypeIdentifiers
import ParkCore
import ImageIO
import LocalAuthentication
#if os(iOS)
import UIKit
#else
import AppKit
#endif

let librarySections = ["发现", "收藏", "下载", "我的"]

#if os(macOS)
private struct LibraryFindKey: FocusedValueKey { typealias Value = () -> Void }
private struct LibraryRefreshKey: FocusedValueKey { typealias Value = () -> Void }
private struct LibrarySettingsKey: FocusedValueKey { typealias Value = () -> Void }

extension FocusedValues {
    var libraryFind: (() -> Void)? {
        get { self[LibraryFindKey.self] }
        set { self[LibraryFindKey.self] = newValue }
    }
    var libraryRefresh: (() -> Void)? {
        get { self[LibraryRefreshKey.self] }
        set { self[LibraryRefreshKey.self] = newValue }
    }
    var librarySettings: (() -> Void)? {
        get { self[LibrarySettingsKey.self] }
        set { self[LibrarySettingsKey.self] = newValue }
    }
}
#endif

extension View {
    /// Attach to the visible page, so a pushed reader keeps its own search shortcut.
    func libraryShortcuts(tr: (String) -> String, find: (() -> Void)? = nil,
                          refresh: (() -> Void)? = nil) -> some View {
        #if os(macOS)
        self.focusedSceneValue(\.libraryFind, find).focusedSceneValue(\.libraryRefresh, refresh)
        #else
        let searchLabel = tr("搜索"), refreshLabel = tr("刷新")
        return self.background {
            Group {
                if let find { Button(searchLabel, action: find).keyboardShortcut("f", modifiers: .command) }
                if let refresh { Button(refreshLabel, action: refresh).keyboardShortcut("r", modifiers: .command) }
            }.frame(width: 0, height: 0).clipped().allowsHitTesting(false).accessibilityHidden(true)
        }
        #endif
    }
}

/// One immutable projection per read. Do not sort or filter the whole library in View.body.
private struct LibrarySnapshot: Sendable {
    let works: [LibraryWork]
    let hidden: Set<LibraryWorkID>
    let index: NextLibraryIndex

    static func load(_ session: ProgressSession, replacing previous: Self?) async throws -> Self? {
        let rows = try await session.libraryWorks()
        try Task.checkCancellation()
        let hidden = try await session.hiddenHistoryIDs(rows)
        try Task.checkCancellation()
        if let previous, previous.works == rows, previous.hidden == hidden { return nil }
        return Self(works: rows, hidden: hidden, index: NextEngine.library(rows, hidden: hidden))
    }
}

@MainActor @Observable private final class LibraryModel {
    private(set) var snapshot: LibrarySnapshot?
    private(set) var failed = false
    private(set) var session: ProgressSession?
    @ObservationIgnored private var epoch: UInt64 = 0
    var works: [LibraryWork]? { snapshot?.works }

    func refresh() async {
        epoch &+= 1
        let ticket = epoch
        do {
            let reader: ProgressSession
            if let session { reader = session }
            else {
                reader = try await ProgressSession.openApplicationLibrary()
                guard epoch == ticket, !Task.isCancelled else { await reader.close(); return }
                session = reader
            }
            let result = try await LibrarySnapshot.load(reader, replacing: snapshot)
            guard epoch == ticket, !Task.isCancelled else { return }
            if let result { snapshot = result }
            if failed { failed = false }
        } catch {
            if epoch == ticket && !Task.isCancelled { failed = true }
        }
    }

    func close() {
        epoch &+= 1
        let reader = session
        session = nil
        snapshot = nil
        ParkArtwork.shared.reset()
        Task { await reader?.close() }
    }
}

enum LibraryDestination {
    case authorPlaylists, reverseImage
    case tavernHistory(String)
    case sites, manageSites, siteAccounts, localTavern, search, subscriptions, updates(Int64?), rankings, recordings, settings, categories
    case site(InstalledSite, HomeFeedStart? = nil), preview(InstalledSite, SiteWork)
    case domainSearch(String)
    case references(String, [InstalledSite])
    case work(LibraryWork), chapter(ChapterKey)
}

@MainActor struct LibraryWindow: View {
    let access: LibraryAccess
    @Environment(DownloadQueue.self) private var downloads
    @State private var model = LibraryModel()
    @State private var shelf = ShelfOptions()
    @State private var downloadSelection = DownloadSelection()
    @State private var siteRevision = 0
    @State private var discoveryRefresh = 0
    @State private var appliedRefresh: [Int]?
    @State private var siteDisplayOrder = SiteDisplayOrder()
    @Binding var group: Int
    @State private var retry = 0
    @Binding var destination: LibraryDestination?
    @State private var novelAnchor: NovelReaderAnchor?
    @State private var presentedHistory: HistoryShelf.Scope?
    @State private var historyReader: LibraryDestination?
    @State private var historyNovelAnchor: NovelReaderAnchor?
    @State private var showingComicExports = false
    @State private var scheduledBackupFailed = false
    private let labels = librarySections
    private let symbols = ["safari", "heart", "arrow.down.circle", "person.crop.circle"]
    @Environment(\.colorScheme) private var scheme
    @Environment(\.sizeCategory) private var textSize
    @Environment(\.scenePhase) private var phase
    @Environment(\.privacyObscured) private var obscured
    private var canCheckAppOnLaunch: Bool {
        phase == .active && !obscured && access.privacy?.permitsAppUpdateCheckOnLaunch == true
    }
    #if os(iOS)
    @ObservedObject private var notices = SubscriptionNotifications.shared
    @Environment(\.windowSceneIdentifier) private var sceneIdentifier

    private func openNotification() {
        guard phase == .active, !obscured, let sceneIdentifier, notices.take(scene: sceneIdentifier) else { return }
        group = 0
        destination = .subscriptions
    }
    #endif

    var body: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width >= (textSize.isAccessibilityCategory ? 1100 : 900)
            #if os(iOS)
            let rail = UIDevice.current.userInterfaceIdiom == .pad && wide
            #else
            let rail = wide
            #endif
            HStack(spacing: 0) {
                if rail {
                    sidebar.frame(width: geometry.size.width > 1120 ? 224 : 174)
                    Divider()
                }
                navigation(wide: rail, innerDisplay: DisplayFold.read(in: geometry) != nil)
            }.nextCanvas()
        }
        .environment(siteDisplayOrder)
        #if os(macOS)
        .sheet(item: $presentedHistory, onDismiss: clearHistoryReader) { history($0) }
        #endif
        .sheet(isPresented: $showingComicExports) {
            if let session = model.session {
                ComicExportShelf(jobs: downloads.exports, session: session, tr: access.tr)
            }
        }
        // Download rows observe their own byte progress. Only a visible
        // downloads root needs to refresh the library when its queue changes.
        .task(id: [retry, group, group == 2 && destination == nil ? downloads.revision : -1]) {
            let request = [retry, downloads.revision]
            guard model.snapshot == nil || appliedRefresh != request else { return }
            await model.refresh()
            if !Task.isCancelled, !model.failed { appliedRefresh = request }
        }
        .task(id: [retry, group, model.works == nil ? 0 : 1]) {
            if group == 1, let session = model.session { await shelf.refresh(session) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .parkFavoritesChanged)) { _ in retry += 1 }
        .onReceive(NotificationCenter.default.publisher(for: .parkHistoryChanged)) { _ in retry += 1 }
        .onDisappear { model.close() }
        #if os(iOS)
        .onAppear { openNotification() }
        .onChange(of: notices.pending) { openNotification() }
        .onChange(of: sceneIdentifier) { openNotification() }
        .onChange(of: obscured) { openNotification() }
        #endif
        .task(id: canCheckAppOnLaunch) {
            guard canCheckAppOnLaunch else { return }
            // Keep the initial library load independent of the optional app check.
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            await access.appUpdates.check(automatic: true, proxy: access.privacy?.proxy)
        }
        .task(id: phase == .active && !obscured) {
            guard phase == .active && !obscured else { return }
            #if os(iOS)
            openNotification()
            #endif
            // Opening the library and drawing the first shelf have priority over maintenance.
            do { try await Task.sleep(for: .milliseconds(950)) } catch { return }
            guard !Task.isCancelled, let session = try? await ProgressSession.openApplicationLibrary() else { return }
            // A notification can open a different tab before Discover starts.
            if let library = InstalledSources.library {
                try? await session.prepareBundledSites(library)
            }
            #if os(iOS)
            try? await notices.deliver(session)
            #endif
            do {
                try await session.checkScheduledBackup()
                scheduledBackupFailed = false
            } catch {
                if !Task.isCancelled { scheduledBackupFailed = true }
            }
            if !Task.isCancelled, access.privacy?.incognito != true, let library = InstalledSources.library,
               let check = try? await session.checkFavorites(library, category: nil, force: false),
               (check.chapters ?? 0) > 0 { downloads.didEnqueue() }
            await session.close()
        }
        #if os(macOS)
        .focusedSceneValue(\.navigateLibrary, choose)
        .focusedSceneValue(\.librarySettings, rootActive ? { destination = .settings } : nil)
        #endif
    }

    init(access: LibraryAccess, group: Binding<Int>, destination: Binding<LibraryDestination?>) {
        self.access = access
        self._group = group
        self._destination = destination
    }

    private func choose(_ index: Int) {
        guard index != group else { return }
        if group == 1 && (shelf.selecting || !shelf.selected.isEmpty) { shelf.finishSelection() }
        if group == 2 && (downloadSelection.selecting || !downloadSelection.selected.isEmpty) { downloadSelection.finish() }
        if destination != nil { destination = nil }
        group = index
        ParkHaptics.selection()
    }

    private var selection: Binding<Int> { Binding(get: { group }, set: { choose($0) }) }

    private func rootLabel(_ index: Int) -> some View {
        Label(access.tr(labels[index]), systemImage: symbols[index])
    }

    private var sidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    LibraryMark(size: 32)
                    Text("Eroko").font(.headline)
                }.padding(.horizontal, 10).padding(.vertical, 20)
                ForEach(labels.indices, id: \.self) { i in
                    Button { choose(i) } label: {
                        HStack {
                            rootLabel(i).font(.body.weight(group == i ? .bold : .regular))
                            Spacer(minLength: 0)
                        }.frame(minHeight: 48).padding(.horizontal, 12)
                            .background(group == i ? NextTheme.accent.opacity(0.14) : .clear,
                                        in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityAddTraits(group == i ? .isSelected : [])
                }
            }.padding(.horizontal, 10)
        }.background(NextTheme.paper(scheme).ignoresSafeArea())
    }

    private func clearHistoryReader() {
        historyReader = nil
        historyNovelAnchor = nil
    }

    @ViewBuilder private func history(_ scope: HistoryShelf.Scope) -> some View {
        if let session = model.session {
            HistoryShelf(session: session, locale: access.locale, incognito: access.privacy?.incognito == true,
                         tr: access.tr, scope: scope, discover: {
                             presentedHistory = nil
                             choose(0)
                         }) { work, chapter in
                historyNovelAnchor = nil
                historyReader = work.source == "tavern-session" ? .tavernHistory(work.workId) :
                    .chapter(ChapterKey(source: work.source, workId: work.workId, chapterId: chapter))
            }
            #if os(iOS)
            .navigationDestination(isPresented: historyReaderPresented) {
                detail(showBack: true, history: true).parkStackPage()
            }
            #else
            .sheet(isPresented: historyReaderPresented) { detail(showBack: true, history: true) }
            #endif
        }
    }

    @ViewBuilder private func navigation(wide: Bool, innerDisplay: Bool) -> some View {
        #if os(iOS)
        NavigationStack {
            // The custom wide sidebar changes only tab-bar visibility. The system
            // TabView keeps each tab's navigation, scroll anchors and loaded pages.
            TabView(selection: selection) {
                ForEach(labels.indices, id: \.self) { section in
                    root(section)
                        // Keep the original fill on prominent buttons inside each tab.
                        .tint(access.privacy?.seedColor.map { Color(parkRGB: $0) } ?? NextTheme.accent)
                        .toolbar(wide ? .hidden : .automatic, for: .tabBar)
                        .tabItem { rootLabel(section) }.tag(section)
                }
            }
            .tint(access.privacy?.seedColor.map { Color(parkRGB: $0) } ?? NextTheme.tint(scheme))
            .parkTabs(innerDisplay: innerDisplay)
            .navigationBarHidden(true)
            .navigationDestination(item: $presentedHistory) { scope in
                history(scope).parkStackPage()
            }
            .navigationDestination(isPresented: showingDetail) {
                detail(showBack: true).parkStackPage()
            }
        }
        #else
        NavigationStack {
            VStack(spacing: 0) {
                if !wide {
                    Picker(access.tr("书库"), selection: selection) {
                        ForEach(labels.indices, id: \.self) { index in Text(access.tr(labels[index])).tag(index) }
                    }.pickerStyle(.segmented).labelsHidden().padding()
                }
                root(group)
            }
            .navigationDestination(isPresented: showingDetail) {
                detail(showBack: true).parkStackPage()
            }
        }
        #endif
    }

    private var showingDetail: Binding<Bool> {
        Binding(get: { destination != nil }, set: { shown in
            if !shown { leaveChapter() }
        })
    }

    private var rootActive: Bool {
        destination == nil && presentedHistory == nil && !showingComicExports && !obscured
    }

    private func root(_ tab: Int) -> some View {
        let active = rootActive && group == tab
        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text(access.tr(labels[tab])).font(.system(.largeTitle, design: .rounded).bold())
                    .accessibilityAddTraits(.isHeader).lineLimit(2).minimumScaleFactor(0.72)
                Spacer(minLength: 4)
                if tab == 0 {
                    Button { destination = .search } label: { ParkControlIcon(symbol: "magnifyingglass") }
                        .parkRoundButton().accessibilityLabel(access.tr("搜索"))
                        .accessibilityIdentifier("root-search-\(tab)")
                }
            }.frame(minHeight: 44).padding(.horizontal, ParkGap.page).padding(.vertical, 10)
            if model.failed && model.snapshot != nil {
                Button { retry += 1 } label: { Label(access.tr("加载失败") + " · " + access.tr("重试"), systemImage: "arrow.clockwise") }
                    .parkSecondary().controlSize(.large).padding(.bottom, 8)
            }
            section(tab).frame(maxWidth: .infinity, maxHeight: .infinity)
        }.nextCanvas()
        .libraryShortcuts(tr: access.tr, find: active && (tab != 1 || !shelf.selecting) ? {
                              if tab == 1 { shelf.searchRequested = true }
                              else { destination = .search }
                          } : nil,
                          refresh: active ? {
                              if tab == 0 { discoveryRefresh &+= 1 } else { retry += 1 }
                          } : nil)
        #if os(iOS)
        .background {
            if active {
                Button(access.tr("应用设置")) { destination = .settings }
                    .keyboardShortcut(",", modifiers: .command)
                    .frame(width: 0, height: 0).clipped().allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        #endif
    }

    @ViewBuilder private func section(_ tab: Int) -> some View {
        if tab == 3 {
            LibraryDashboard(access: access, index: model.snapshot?.index,
                history: { presentedHistory = .all }, push: { destination = $0 })
        } else if let snapshot = model.snapshot, let session = model.session {
            switch tab {
            case 1:
                NextFavorites(options: shelf, works: snapshot.works, index: snapshot.index, session: session,
                    incognito: access.privacy?.incognito == true, locale: access.locale, tr: access.tr,
                    manageCategories: { destination = .categories }, openUpdates: { destination = .updates(shelf.category) },
                    openPlaylists: { destination = .authorPlaylists },
                    details: showDetails, open: open)
            case 2:
                NextDownloads(selection: downloadSelection, works: snapshot.works, index: snapshot.index, session: session,
                    allowRemote: access.privacy?.savingMode.showsHomeFeeds == true, tr: access.tr,
                    showRecordings: { destination = .recordings }, showExports: { showingComicExports = true },
                    manageCategories: { destination = .categories }, retry: { retry += 1 }, details: showDetails, open: open)
            default:
                if let library = InstalledSources.library {
                    HomeSiteGroups(session: session, library: library, interests: access.privacy?.homeCategories ?? [],
                        locale: access.locale, incognito: access.privacy?.incognito == true, revision: siteRevision,
                        refreshRequest: discoveryRefresh, tr: access.tr,
                        search: { destination = .domainSearch($0) },
                        references: { destination = .references($0, $1) },
                        open: { destination = .site($0, $1) }, preview: { destination = .preview($0, $1) }) {
                            shortcuts
                        }
                } else {
                    ScrollView {
                        shortcuts
                        ParkEmptyState(icon: "exclamationmark.triangle", title: access.tr("站点加载失败，请重试"),
                                       actionTitle: access.tr("重试"), action: { retry += 1 })
                    }
                }
            }
        } else if model.failed {
            ParkEmptyState(icon: "arrow.clockwise", title: access.tr("加载失败"),
                           actionTitle: access.tr("重试"), action: { retry += 1 })
        } else { ProgressView(access.tr("加载中…")) }
    }

    private var shortcuts: some View {
        DiscoveryShortcuts(tr: access.tr, push: { destination = $0 })
            .padding(.horizontal, ParkGap.page)
    }

    @ViewBuilder private func detail(showBack: Bool, history: Bool = false) -> some View {
        let route = history ? $historyReader : $destination
        let back: () -> Void = history ? { historyReader = nil; historyNovelAnchor = nil; retry += 1 } : leaveChapter
        let anchor = history ? $historyNovelAnchor : $novelAnchor
        if case .categories? = route.wrappedValue, let session = model.session {
            ShelfCategoryManager(session: session, tr: access.tr, back: back)
        } else if case .updates(let scope)? = route.wrappedValue, let session = model.session {
            FavoriteUpdatesPage(session: session, locale: access.locale, incognito: access.privacy?.incognito == true,
                                tr: access.tr, back: back, category: scope).id(scope)
        } else if case .subscriptions? = route.wrappedValue, let session = model.session {
            SubscriptionPage(session: session, locale: access.locale, incognito: access.privacy?.incognito == true, tr: access.tr, back: back)
        } else if case .rankings? = route.wrappedValue, let session = model.session {
            ChartPage(session: session, locale: access.locale, incognito: access.privacy?.incognito == true, tr: access.tr, back: back)
        } else if case .domainSearch(let domain)? = route.wrappedValue, let session = model.session {
            AggregateSearchPage(session: session, locale: access.locale, incognito: access.privacy?.incognito == true,
                                tr: access.tr, back: back, category: domain)
        } else if case .search? = route.wrappedValue, let session = model.session {
            AggregateSearchPage(session: session, locale: access.locale, incognito: access.privacy?.incognito == true,
                                tr: access.tr, back: back)
        } else if case .reverseImage? = route.wrappedValue, let session = model.session, let library = InstalledSources.library {
            ReverseImagePage(session: session, library: library, locale: access.locale,
                             incognito: access.privacy?.incognito == true, tr: access.tr, back: back)
        } else if case .authorPlaylists? = route.wrappedValue, let session = model.session, let library = InstalledSources.library {
            SavedAuthorVideoLists(session: session, library: library, incognito: access.privacy?.incognito == true, tr: access.tr, back: back)
        } else if case .recordings? = route.wrappedValue, let session = model.session {
            BroadcastRecordings(session: session, tr: access.tr, back: back, liveLocale: access.locale,
                                incognito: access.privacy?.incognito == true)
        } else if case .localTavern? = route.wrappedValue, let session = model.session {
            TavernLibraryPage(session: session, incognito: access.privacy?.incognito == true, tr: access.tr, back: back)
        } else if case .settings? = route.wrappedValue {
            AppleSettingsPanel(access: access, session: model.session, scheduledBackupFailed: scheduledBackupFailed, back: back)
        } else if case .references(let domain, let sources)? = route.wrappedValue, let session = model.session,
                  let library = InstalledSources.library {
            ReferenceDirectory(session: session, library: library, domain: domain, sites: sources, locale: access.locale,
                incognito: access.privacy?.incognito == true, tr: access.tr, back: back)
        } else if case .sites? = route.wrappedValue, let session = model.session {
            SourceDirectory(session:session, locale:access.locale, incognito:access.privacy?.incognito==true, tr:access.tr, close:back)
        } else if case .manageSites? = route.wrappedValue, let session = model.session, let library = InstalledSources.library {
            SiteOrderView(session: session, library: library, locale: access.locale, tr: access.tr, back: back)
        } else if case .siteAccounts? = route.wrappedValue, let session = model.session, let library = InstalledSources.library {
            SiteAccountDirectory(session: session, library: library, locale: access.locale, tr: access.tr, back: back)
        } else if case .preview(let site, let work)? = route.wrappedValue, let session = model.session,
                  let library = InstalledSources.library {
            SiteDetails(session: session, library: library, site: site, workId: work.id,
                        preview: work.hasListingSeed ? work : nil, locale: access.locale,
                        incognito: access.privacy?.incognito == true, tr: access.tr, close: back)
        } else if case .site(let site, let start)? = route.wrappedValue, let session = model.session, let library = InstalledSources.library {
            SourceResults(session: session, library: library, site: site, locale: access.locale,
                incognito: access.privacy?.incognito == true, tr: access.tr, homeStart: start,
                replaceSite: { updated in
                    guard case .site(let current, _)? = route.wrappedValue, current.key == updated.key else { return }
                    route.wrappedValue = .site(updated)
                }, close: back).id(site.id + "|" + (site.entryFeed?.previewIdentity ?? ""))
        } else if case .tavernHistory(let sessionID)? = route.wrappedValue,let session=model.session{
            TavernSessionsPage(session:session,incognito:access.privacy?.incognito==true,tr:access.tr,close:back,initialSessionID:sessionID).id(sessionID)
        } else if case .work(let onlineWork)? = route.wrappedValue, let session = model.session {
            StoredSiteDetails(session:session,source:onlineWork.source,workId:onlineWork.workId,title:onlineWork.title,locale:access.locale,incognito:access.privacy?.incognito==true,tr:access.tr,back:back).id(onlineWork)
        } else if case .chapter(let key)? = route.wrappedValue, let session = model.session, let work = model.works?.first(where: {
            $0.source == key.source && $0.workId == key.workId
        }) {
            let offline = work.media != "voice" && !work.invalidDownload && work.chapters.contains { $0.id == key.chapterId } && work.downloaded
            let online = offline ? nil : InstalledSources.library
            if work.media == "bundle" {
                BundleReaderPage(session: session, work: work, chapter: key.chapterId, incognito: access.privacy?.incognito == true,
                    tr: access.tr, back: back).id(key)
            } else if !offline && online==nil {
                ParkEmptyState(icon: "exclamationmark.triangle", title: access.tr("站点加载失败，请重试"),
                               actionTitle: access.tr("返回"), action: back)
                    .parkEdgeBack(back)
            } else if work.media == "novel" {
                NovelReader(session: session, key: key, work: work, incognito: access.privacy?.incognito == true,
                             locale: access.locale, showBack: showBack, tr: access.tr, back: back, library:online,
                             changeChapter: { route.wrappedValue = .chapter($0) }, navigationAnchor: anchor).id(key)
            } else if work.media == "voice", let online {
                StoredVoiceReader(session: session, library: online, key: key,
                    title: work.chapters.first { $0.id == key.chapterId }?.title ?? work.title, workTitle:work.title,
                    incognito: access.privacy?.incognito == true, showBack: showBack,
                    tr: access.tr, back: back).id(key)
            } else if work.media == "video" {
                MovieReader(key: key, title: work.chapters.first(where: { $0.id == key.chapterId })?.title ?? work.title,
                             incognito: access.privacy?.incognito == true, showBack: showBack, tr: access.tr, back: back, library:online).id(key)
            } else {
                PageReader(incognito:access.privacy?.incognito==true,tr:access.tr,session:session,key:key,work:work,showBack:showBack,back:back,library:online,changeChapter: { route.wrappedValue = .chapter($0) }).id(key)
            }
        } else if model.session == nil && !model.failed {
            ProgressView().parkEdgeBack(back)
        } else {
            ParkEmptyState(icon: "books.vertical", title: access.tr("选择作品"),
                           actionTitle: access.tr("返回"), action: back)
                .parkEdgeBack(back)
        }
    }

    private var historyReaderPresented:Binding<Bool> {
        Binding(get: { historyReader != nil }, set: { if !$0 { clearHistoryReader() } })
    }
    private func leaveChapter() {
        guard let previous = destination else { return }
        destination = nil
        novelAnchor = nil
        switch previous {
        case .manageSites, .siteAccounts, .sites, .settings: siteRevision &+= 1
        default: break
        }
        retry += 1
    }

    private func showDetails(_ work:LibraryWork){
        destination = work.source=="tavern-session" ? .tavernHistory(work.workId):.work(work)
    }
    private func open(_ work: LibraryWork, _ chapter: String) {
        if work.source=="tavern-session"{destination = .tavernHistory(work.workId);return}
        destination = .chapter(ChapterKey(source: work.source, workId: work.workId, chapterId: chapter))
    }
}


private struct DiscoveryShortcuts: View {
    let tr: (String) -> String
    let push: (LibraryDestination) -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        CollectionCommands {
            shortcut("全部站点", "square.grid.2x2.fill", NextTheme.tint(scheme), .sites)
            shortcut("排行榜", "chart.bar.fill", ParkTone.tangerine, .rankings)
            shortcut("图片反搜", "viewfinder", ParkTone.iris, .reverseImage)
                .accessibilityIdentifier("reverse-image")
            shortcut("订阅", "bell.fill", ParkTone.rose, .subscriptions)
        }
    }

    private func shortcut(_ name: String, _ icon: String, _ tint: Color, _ route: LibraryDestination) -> some View {
        Button { push(route) } label: {
            CollectionCommand(title: tr(name), icon: icon, tint: tint)
        }
    }
}

@MainActor private struct LibraryDashboard: View {
    let access: LibraryAccess
    let index: NextLibraryIndex?
    let history: () -> Void
    let push: (LibraryDestination) -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.sizeCategory) private var category

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 22) {
                    HStack(spacing: 12) {
                        LibraryMark(size: 48)
                        Text("Eroko").font(.title2.bold())
                        Spacer()
                        if access.privacy?.incognito == true { Image(systemName: "eye.slash.fill").font(.title2) }
                    }
                    if let index {
                        Divider().overlay(Color.white.opacity(0.24))
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .topLeading),
                                                count: category.isAccessibilityCategory ? 1 : 3), spacing: 12) {
                            metric("收藏", count: index.favorites.count)
                            metric("下载", count: index.downloads.count)
                            Button(action: history) {
                                metric("浏览历史", count: index.history.count, showsChevron: true)
                            }.buttonStyle(.plain).accessibilityIdentifier("dashboard-history")
                        }
                    }
                }.padding(20).foregroundStyle(.white)
                    .background(LinearGradient(colors: [NextTheme.ink, Color(parkRGB: 0x493DA1)],
                                               startPoint: .topLeading, endPoint: .bottomTrailing),
                                in: RoundedRectangle(cornerRadius: 26, style: .continuous))
                VStack(spacing: 0) {
                    Toggle(isOn: Binding(get: { access.privacy?.incognito == true }, set: { value in
                        Task { await access.setIncognito(value) }
                    })) {
                        HStack(spacing: 12) {
                            ParkGlyph(name: "eye.slash.fill", tint: NextTheme.accent)
                            Text(access.tr("无痕模式")).font(.body.weight(.medium))
                        }.padding(.vertical, 6).frame(minHeight: ParkListRowSize.regular.rawValue)
                    }.toggleStyle(.switch).disabled(access.busy)
                    if access.failed { Text(access.tr("保存失败，请重试")).foregroundStyle(.red) }
                    Divider().padding(.leading, 46)
                    ParkActionRow(name: access.tr("应用设置"), symbol: "gearshape.fill", tint: ParkTone.slate,
                                  detail: access.appUpdates.available.map { access.tr("发现软件新版本") + " · " + $0.version }) {
                        push(.settings)
                    }.accessibilityIdentifier("dashboard-settings")
                }.dashboardCard(scheme)
                VStack(spacing: 0) {
                    row("站点管理", "globe", ParkTone.ocean, .manageSites)
                    Divider().padding(.leading, 46)
                    row("站点账号管理", "person.crop.circle.badge.checkmark", ParkTone.iris, .siteAccounts)
                        .accessibilityIdentifier("dashboard-site-accounts")
                    Divider().padding(.leading, 46)
                    row("角色卡与世界书", "person.text.rectangle.fill", ParkTone.iris, .localTavern)
                }.dashboardCard(scheme).disabled(index == nil)
            }.padding(.horizontal, ParkGap.page).padding(.bottom, 24).frame(maxWidth: 760).frame(maxWidth: .infinity)
        }.parkScroll()
    }

    private func metric(_ name: String, count: Int, showsChevron: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(String(count)).font(.system(.title, design: .rounded).bold()).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.7)
            HStack(spacing: 4) {
                Text(access.tr(name)).font(.subheadline).multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                if showsChevron {
                    Image(systemName: "chevron.forward").font(.caption.bold()).accessibilityHidden(true)
                }
            }.opacity(0.85)
        }.frame(maxWidth: .infinity, minHeight: 48, alignment: .leading).contentShape(Rectangle())
            .accessibilityElement(children: .ignore).accessibilityLabel(access.tr(name)).accessibilityValue(String(count))
    }

    private func row(_ name: String, _ icon: String, _ tint: Color, _ route: LibraryDestination) -> some View {
        ParkActionRow(name: access.tr(name), symbol: icon, tint: tint) { push(route) }
    }
}

private extension View {
    func dashboardCard(_ scheme: ColorScheme) -> some View {
        padding(.horizontal, ParkGap.page)
            .background(NextTheme.paper(scheme), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }
}
