import SwiftUI
import ParkCore

/// One owner per visible site. A ticket binds metadata, rows, continuation
/// and delayed badges to the same user intent, including modal confirmation.
@MainActor @Observable final class SiteFeedModel {
    enum Request { case reset, refresh, next, retry }
    private(set) var window = DiscoveryWindow()
    private(set) var badges: [String: WorkCardStatus] = [:]
    private(set) var loading = true
    private(set) var ticket = 0
    var problem: String?
    var pendingConfirmation: ManualRead?
    private(set) var waitingForRefresh = false
    // Replacing a shelf snapshot is automatic. Only an explicit refresh (or
    // a retry of it) should ask plugins to revalidate their first page.
    private(set) var manualRefresh = false
    @ObservationIgnored private var pull: AsyncStream<Void>.Continuation?
    @ObservationIgnored private var completed: Int?
    @ObservationIgnored private var refreshing = false
    @ObservationIgnored private(set) var userRetry = false

    func request(_ kind: Request) {
        if kind == .refresh && loading { return }
        if kind == .next && (loading || !window.hasNext || problem != nil) { return }
        endPull()
        if kind != .retry { pendingConfirmation = nil }
        waitingForRefresh = false
        switch kind {
        case .reset:
            window = DiscoveryWindow()
            badges.removeAll()
            refreshing = false
            manualRefresh = false
        case .refresh:
            refreshing = true
            manualRefresh = true
        case .next:
            window.resume()
        case .retry: break
        }
        userRetry = kind == .retry
        ticket &+= 1
        problem = nil
        loading = true
    }

    func waitForPull() async {
        guard manualRefresh, loading, pull == nil else { return }
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        pull = continuation
        for await _ in stream { break }
    }

    private func endPull() {
        pull?.finish()
        pull = nil
    }

    func stop() {
        endPull()
        ticket &+= 1
        completed = ticket
        problem = "请求已取消"
        loading = false
    }

    func start(_ token: Int) -> Bool {
        guard token == ticket, completed != ticket, !Task.isCancelled else { return false }
        loading = true
        problem = nil
        return true
    }

    func finish(_ token: Int) {
        guard token == ticket else { return }
        endPull()
        guard !Task.isCancelled || completed == token else { return }
        loading = false
        if completed != token, problem == nil { problem = "请求已取消" }
        completed = token
    }

    func remove(_ id: String) {
        window.remove(id)
        badges[id] = nil
    }

    func settle(_ token: Int) {
        guard token == ticket else { return }
        endPull()
        manualRefresh = false
        completed = token
        loading = false
    }

    var page: Int { refreshing ? 1 : window.nextPage }
    var cursor: String? { refreshing ? nil : window.cursor }

    // Persisted shelf cards are incomplete. Keep them visible while fetching
    // page 1, but only a live result may supply pagination state.
    func adopt(_ start: HomeFeedStart, token: Int, session: ProgressSession,
               source: String, incognito: Bool) async -> Bool {
        guard token == ticket, !Task.isCancelled else { return false }
        if start.needsConfirmation {
            // The shelf already tried this refresh. Do not repeat a challenged
            // request on navigation, or transfer a browser ticket between views.
            window.useSnapshot(start.window.works)
            refreshing = true
            waitingForRefresh = true
            completed = token
            return true
        }
        guard start.window.nextPage > 1, let date = start.loadedAt, date.duration(to: .now) < .seconds(60) else {
            window.useSnapshot(start.window.works)
            refreshing = true
            return false
        }
        window = start.window
        completed = token
        await loadBadges(window.works, token: token, session: session, source: source, incognito: incognito)
        return true
    }

    func commit(_ result: SiteWorkPage, matches: [SiteWork], token: Int,
                session: ProgressSession, source: String, incognito: Bool) async {
        guard token == ticket, !Task.isCancelled else { return }
        // An authoritative empty first page must allow the automatic footer
        // to load the next page even if the old list filled the screen.
        let retain = refreshing && !manualRefresh && matches.isEmpty && result.hasNext
        if refreshing && !retain || incognito { badges.removeAll() }
        window.accept(matches, page: result, replacing: refreshing, emptyLimit: 4, preserveEmpty: retain)
        refreshing = false
        manualRefresh = false
        completed = token
        await loadBadges(matches, token: token, session: session, source: source, incognito: incognito)
    }

    private func loadBadges(_ matches: [SiteWork], token: Int, session: ProgressSession, source: String, incognito: Bool) async {
        guard !incognito, !matches.isEmpty else { return }
        let ids = matches.map(\.id)
        guard let snapshot = try? await session.workCardStatuses(source: source, works: ids, includeHistory: true),
              token == ticket, !Task.isCancelled else { return }
        badges.merge(snapshot) { _, new in new }
    }
}

@MainActor struct SourceResults: View {
  @Environment(\.dataSavingMode) private var savingMode
  let session: ProgressSession
  let library: SourceLibrary
  let site: InstalledSite
  let locale: String
  let incognito: Bool
  let tr: (String) -> String
  var startingTag: DetailSearchTag? = nil
  var startingLink: URL? = nil
  var referenceDomain: String? = nil
  var startInSearch = false
  var categorySelection: SiteCategorySelection? = nil
  var homeStart: HomeFeedStart? = nil
  var replaceSite: ((InstalledSite) -> Void)? = nil
  @AppStorage(DiscoveryOrder.preferenceKey) private var discoveryOrder = DiscoveryOrder.legacyDefault()
  @State private var directoryPage: SiteBrowseOptions.Feed?
  let close: () -> Void
  @State private var model = SiteFeedModel()
  @State private var filterSearch = false
  @State private var input = ""
  @State private var keyword = ""
  @State private var voiceForm = "all"
  @State private var voiceLanguage = "all"
  @State private var selected: SiteWork?
  @State private var randomTarget: String?
  @State private var randomRequest: UUID?
  @State private var randomError: String?
  @State private var catalog: SiteBrowseOptions?
  @State private var chosenFeed: String?
  @State private var preferredFeed: DiscoveryFeedSelection?
  @State private var filters: [String: [String: PluginOptionValue]] = [:]
  @State private var limits: [String: [String: [String: String]]] = [:]
  @State private var dateRanges: [String: ClosedRange<Date>] = [:]
  @State private var remembered: Set<String> = []
  @State private var showFilters = false
  @State private var preparingFilters = false
  @State private var settingsChanged = false
  private enum SettingsPanel: Identifiable {
    case settings, login
    var id: Self { self }
  }
  @State private var settingsPanel: SettingsPanel?
  @State private var albumScope: Data?
  @State private var showShorts = false
  @State private var shortStart: String?
  @State private var translationPage = TranslationPage()
  @State private var prompt = SitePrompt()
  @State private var filterPrompt = SitePrompt()

  private var showsResults: Bool {
    directoryPage == nil && selected == nil && randomTarget == nil && !showShorts && albumScope == nil &&
      !showFilters && settingsPanel == nil && !settingsChanged
  }

  private var feed: String? { categorySelection?.feed ?? chosenFeed ?? site.entryFeed?.key }
  private var pinnedValues: [String: PluginOptionValue] { searching ? [:] : categorySelection?.values ?? [:] }
  private var directoryChannel: SiteBrowseOptions.Feed? {
    guard !searching, categorySelection == nil, referenceDomain == nil else { return nil }
    return catalog?.feeds.first { $0.key == feed && $0.directoryOption != nil }
  }
  private var searchOnly: Bool {
    startInSearch || (savingMode.searchOnlySources && startingLink == nil && referenceDomain == nil)
  }
  private var awaitingSearch: Bool { searchOnly && (site.search != true || keyword.isEmpty && !filterSearch) }
  private var canRefresh: Bool {
    showsResults && !model.loading && !awaitingSearch &&
      (!keyword.isEmpty || filterSearch || startingLink != nil || feed != nil)
  }
  private var searching: Bool { searchOnly || !keyword.isEmpty || filterSearch || startingLink != nil }
  private var scope: String { !searching ? "feed:" + (feed ?? "") : "search" }
  private var commonRules: [String: SiteCommonRule] {
    if searching { return catalog?.searchCommonFilters ?? [:] }
    return catalog?.feeds.first { $0.key == feed }?.commonFilters ?? [:]
  }
  private var sharedDimensions: Set<String> {
    guard !searching, let catalog, catalog.feeds.count > 1 else { return [] }
    return Set(commonRules.keys.filter { dimension in
      catalog.feeds.allSatisfy { $0.commonFilters?[dimension] == commonRules[dimension] }
    })
  }
  private var definitions: [PluginOption] {
    if searching { return catalog?.searchFilters ?? [] }
    return catalog?.feeds.first { $0.key == feed }?.options ?? []
  }
  private var activePreference: DiscoveryFeedSelection? {
    guard !searching, referenceDomain == nil, let feed else { return nil }
    if preferredFeed?.key == feed { return preferredFeed }
    return catalog?.tabSelection(key: feed, order: discoveryOrder)
  }
  private var initialValues: [String: PluginOptionValue] {
    SiteBrowseOptions.defaults(definitions, feed: searching ? nil : feed, preferred: activePreference)
      .merging(pinnedValues) { _, selected in selected }
  }

  @State private var topWorkID: String?
  @Environment(\.sizeCategory) private var textSize
  @FocusState private var searchingText: Bool
  @State private var focusSearch = false
  @Namespace private var controlsID

  private var supportsSearch: Bool {
    categorySelection == nil && (site.search == true || referenceDomain != nil && site.metadataSearch) && startingLink == nil
  }

  @State private var preferList: Bool?
  @Environment(\.colorScheme) private var scheme
  private var category: AppleCategoryOption? {
    appleCategoryOptions.first { $0.id == (referenceDomain ?? site.category) }
  }
  private var accent: Color { NextTheme.tint(scheme) }
  private var useList: Bool {
    preferList ?? (referenceDomain != nil || site.browseLayout == "list" || site.mediaType == "novel" || site.mediaType == "article")
  }
  private var activeFilters: Int {
    let defaults = initialValues
    let changed = filters[scope]?.filter { defaults[$0.key] != $0.value }.count ?? 0
    let bounds = limits[scope]?.values.filter { $0.values.contains(where: { !$0.isEmpty }) }.count ?? 0
    return changed + bounds + (dateRanges[scope] != nil ? 1 : 0)
  }

  private func toolLabel(_ title: String, symbol: String, menu: Bool = false, count: Int = 0) -> some View {
    HStack(spacing: 7) {
      Image(systemName: symbol).foregroundStyle(count > 0 ? accent : Color.primary)
      Text(title).fixedSize(horizontal: false, vertical: true).multilineTextAlignment(.center)
      if count > 0 {
        Text(String(count)).font(.caption.bold().monospacedDigit()).foregroundStyle(accent)
      }
      if menu { Image(systemName: "chevron.down").font(.caption2.bold()).foregroundStyle(.secondary) }
    }.font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
      .padding(.horizontal, 14).frame(maxWidth: .infinity, minHeight: 44).contentShape(Capsule())
  }

  private func tool(_ title: String, symbol: String, count: Int = 0) -> some View {
    toolLabel(title, symbol: symbol, count: count).parkFilterPill(active: count > 0)
  }

  /// Some sources call a feed "Popular" even when its actual order is by date.
  /// Reflect the current filter (including a restored preset) in those labels.
  private func sortLabel(_ channel: SiteBrowseOptions.Feed) -> String? {
    guard let catalog, let order = channel.options?.first(where: { $0.key == "sort" }) else { return nil }
    let selection = preferredFeed?.key == channel.key ? preferredFeed : catalog.tabSelection(key: channel.key, order: discoveryOrder)
    let preferred = selection?.values["sort"]
    let value = filters["feed:" + channel.key]?["sort"] ?? preferred ?? order.defaultValue
    // An empty sort leaves the site's own popularity ranking in effect.
    if channel.key == "popular", value == .text("") { return nil }
    guard let choice = order.values?.first(where: { $0.value == value }) else { return nil }
    return catalog.localized(choice.label)
  }

  private func channelName(_ channel: SiteBrowseOptions.Feed, in catalog: SiteBrowseOptions) -> String {
    if ["popular", "recommended", "trending", "latest"].contains(channel.key), let label = sortLabel(channel) {
      return label
    }
    return catalog.localized(channel.label ?? channel.key)
  }

  private var filterTitle: String {
    guard !searching, let catalog, let channel = catalog.feeds.first(where: { $0.key == feed }),
          let order = sortLabel(channel),
          catalog.feeds.count == 1 || channelName(channel, in: catalog) != order else { return tr("筛选") }
    return tr("筛选") + " · " + order
  }

  @ViewBuilder private var channels: some View {
    if !searching, categorySelection == nil, let catalog, catalog.feeds.count > 1 {
      ScrollViewReader { reader in
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 20) {
            ForEach(catalog.feeds) { channel in
              DiscoveryTab(title: channelName(channel, in: catalog), selected: channel.key == feed) {
                if referenceDomain == nil, channel.directory?.mode == "page", channel.directoryOption != nil {
                  searchingText = false
                  directoryPage = channel
                  return
                }
                guard feed != channel.key else { return }
                chosenFeed = channel.key
                searchingText = false
                restartResults()
              }.id(channel.key)
            }
          }.padding(.horizontal, ParkGap.page)
        }.fixedSize(horizontal: false, vertical: true)
          .onAppear { if let feed { reader.scrollTo(feed, anchor: .center) } }
          .onChange(of: feed) { _, value in if let value { reader.scrollTo(value, anchor: .center) } }
          .accessibilityIdentifier("site-channel")
      }
    }
  }

  private var tools: some View {
    HStack(spacing: 8) {
      if textSize.isAccessibilityCategory {
        ParkGlassGroup { ParkAdaptiveActions(spacing: 8, maxColumns: 1) { controlsBar }.buttonStyle(.plain) }
      } else {
        ScrollView(.horizontal, showsIndicators: false) {
          ParkGlassGroup { HStack(spacing: 8) { controlsBar }.buttonStyle(.plain) }.padding(.vertical, 3)
        }.fixedSize(horizontal: false, vertical: true)
      }
      Button { preferList = !useList } label: {
        ParkControlIcon(symbol: useList ? "square.grid.2x2" : "list.bullet")
      }.parkRoundButton().accessibilityIdentifier("site-layout")
       .accessibilityLabel(tr(useList ? "网格" : "列表"))
    }.padding(.horizontal, ParkGap.page)
  }

  private var voiceFilters: some View {
    let forms = [("audioOnly", "纯音频"), ("videoOnly", "带视频"), ("mixed", "音画混合"), ("unknown", "未标注")]
    let languages = [("chineseSpoken", "中文配音"), ("chineseSubtitled", "中文字幕"), ("foreignOriginal", "外语原版"), ("unknown", "未标注")]
    return ParkAdaptiveActions(spacing: 8) {
      Menu {
        Picker(tr("媒体类型"), selection: $voiceForm) {
          Text(tr("全部")).tag("all")
          ForEach(forms, id: \.0) { key, name in Text(tr(name)).tag(key) }
        }
      } label: {
        toolLabel(tr(forms.first { $0.0 == voiceForm }?.1 ?? "媒体类型"), symbol: "waveform", menu: true)
      }.menuIndicator(.hidden).parkFilterPill(active: voiceForm != "all")
      Menu {
        Picker(tr("语言"), selection: $voiceLanguage) {
          Text(tr("全部")).tag("all")
          ForEach(languages, id: \.0) { key, name in Text(tr(name)).tag(key) }
        }
      } label: {
        toolLabel(tr(languages.first { $0.0 == voiceLanguage }?.1 ?? "语言"), symbol: "globe", menu: true)
      }.menuIndicator(.hidden).parkFilterPill(active: voiceLanguage != "all")
    }.buttonStyle(.plain)
  }

  private var headerBar: some View {
    ParkGlassGroup {
      HStack(spacing: 10) {
        ParkBack(tr("返回"), action: close)
        ParkSiteAvatar(key: site.key, name: site.name ?? site.key, brandColor: site.brandColor, size: 38)
        VStack(alignment: .leading, spacing: 3) {
          Text(site.name ?? site.key).font(.title3.bold()).lineLimit(2).minimumScaleFactor(0.85)
          if model.manualRefresh && model.loading {
            HStack(spacing: 5) {
              ProgressView().controlSize(.mini)
              Text(tr("正在刷新…")).font(.caption.weight(.medium)).lineLimit(1)
            }.foregroundStyle(.secondary).accessibilityElement(children: .combine)
          } else if let selected = categorySelection {
            Text(selected.title).font(.caption.weight(.medium)).foregroundStyle(.secondary).lineLimit(2)
          } else if let category, !textSize.isAccessibilityCategory {
            Label(tr(category.label), systemImage: category.symbol)
              .font(.caption.weight(.medium)).foregroundStyle(.secondary).lineLimit(1)
          }
        }
        Spacer(minLength: 0)
        TranslationControls(page: translationPage, tr: tr, compact: true).parkRoundButton()
        Menu {
          if model.manualRefresh && model.loading {
            Button { model.stop() } label: { Label(tr("取消"), systemImage: "xmark") }
          } else {
            Button { refreshResults() } label: { Label(tr("刷新"), systemImage: "arrow.clockwise") }
              .accessibilityIdentifier("site-results-refresh")
              .disabled(!canRefresh)
          }
          if catalog?.hasSettings == true {
            Button { settingsPanel = .settings } label: { Label(tr("站点设置"), systemImage: "gearshape") }
          }
        } label: { ParkControlIcon(symbol: "ellipsis") }
          .parkRoundButton().accessibilityLabel(tr("更多"))
      }.parkHeader()
    }
  }

  private func shortVideo(_ item: SiteWork) -> (() -> Void)? {
    guard site.category == "shortvideo", site.nativeVideo else { return nil }
    return { shortStart = item.id; showShorts = true }
  }

  @ViewBuilder private var controlsBar: some View {
    if site.category == "shortvideo", site.nativeVideo, catalog != nil, !awaitingSearch {
      Button { shortStart = nil; showShorts = true } label: { tool(tr("短视频模式"), symbol: "play.rectangle.fill") }
        .accessibilityIdentifier("short-range")
    }
    if let channel = directoryChannel {
      Button {
        searchingText = false
        directoryPage = channel
      } label: { tool(tr("分类目录"), symbol: "square.grid.2x2") }
        .accessibilityIdentifier("site-category-directory")
    }
    if searching && !searchOnly && startingLink == nil && feed != nil {
      Button { input = ""; submit() } label: {
        tool(tr("清空"), symbol: "xmark.circle.fill")
      }.accessibilityIdentifier("site-reset-search")
    }
    if startingLink == nil && (!searchOnly || site.search == true) && (searching || feed != nil) {
      let count = activeFilters
      Button {
        searchingText = false
        if filters[scope] == nil {
          preparingFilters = true
          model.request(.retry)
        } else { showFilters = true }
      } label: {
        tool(filterTitle, symbol: "slider.horizontal.3", count: count)
      }.accessibilityIdentifier("site-filter").disabled(catalog == nil || (model.loading && filters[scope] == nil))
    }
    if site.album, let catalog, startingLink == nil, !awaitingSearch,
       catalog.allowsAlbum(feed: feed, searching: searching, filters: filters[scope] ?? initialValues) {
      Button { openAlbum() } label: { tool(tr("相册"), symbol: "photo.stack") }
    }
    if !searchOnly && site.random && startingTag == nil && startingLink == nil {
      Button {
        randomError = nil
        randomRequest = randomRequest == nil ? UUID() : nil
      } label: {
        tool(tr(randomRequest == nil ? "随机一部" : "取消"), symbol: randomRequest == nil ? "dice" : "xmark.circle")
      }
      .task(id: randomRequest) {
        guard let request = randomRequest, showsResults else { return }
        do {
          let reference = try await prompt.perform { ticket in
            try await session.randomReference(library, site: site, confirmation: ticket)
          }
          try Task.checkCancellation()
          guard randomRequest == request, showsResults else { return }
          let target = try await prompt.perform { ticket in
            try await session.resolveWorkReference(library, site: site, reference: reference, confirmation: ticket)
          }
          try Task.checkCancellation()
          guard randomRequest == request, showsResults else { return }
          randomRequest = nil
          randomTarget = target
        } catch {
          if !Task.isCancelled { randomError = siteMessage(error); randomRequest = nil }
        }
      }
    }
  }

  private var filterVoice: Bool {
    site.mediaType == "voice" && referenceDomain == nil && !awaitingSearch && (searching || feed != nil)
  }

  private var resultControls: some View {
    VStack(alignment: .leading, spacing: 10) {
      if supportsSearch {
        HStack(spacing: 10) {
          ParkSearchField(title: tr("搜索"), text: $input, clearTitle: tr("清空"), submit: submit)
            .focused($searchingText).accessibilityIdentifier("site-keyword")
            .task(id: focusSearch) {
              guard focusSearch else { return }
              searchingText = true
              focusSearch = false
            }
          ParkSearchSubmit(title: tr("搜索"), action: submit).accessibilityIdentifier("site-search-submit")
        }.padding(.horizontal, ParkGap.page)
      }
      channels
      if !awaitingSearch || site.search == true { tools }
      if filterVoice { voiceFilters.padding(.horizontal, ParkGap.page) }
      if let randomError {
        Label(tr(randomError), systemImage: "exclamationmark.circle")
          .font(.footnote).foregroundStyle(.secondary).padding(.horizontal, ParkGap.page)
      }
      BundledSiteUpdateButton(session: session, library: library, key: site.key, tr: tr,
                              offerSwitch: site.key == "konachan") { [attempt = model.ticket] in
        if site.key == "konachan", let replaceSite {
          model.stop()
          Task {
            if let updated = try? await session.sites(library).first(where: { $0.key == site.key }) {
              replaceSite(updated)
            } else { close() }
          }
          return
        }
        guard model.ticket == attempt else { return }
        catalog = nil
        preferredFeed = nil
        chosenFeed = nil
        filters = [:]
        limits = [:]
        dateRanges = [:]
        remembered = []
        restartResults()
      }.frame(maxWidth: .infinity)
      if model.waitingForRefresh {
        HStack(spacing: 12) {
          Text(tr("站点需要在浏览器中确认后访问")).font(.footnote).foregroundStyle(.secondary)
          Spacer(minLength: 0)
          Button { model.request(.retry) } label: {
            Label(tr("去确认"), systemImage: "safari")
          }.parkSecondary()
        }.padding(.horizontal, ParkGap.page)
      }
    }
  }

  private func rows(_ items: [SiteWork]) -> some View {
    LazyVStack(alignment: .leading, spacing: 0) {
      ForEach(items) { item in
        VStack(spacing: 0) {
          ParkWorkRow(session: session, library: library, site: site, work: item, locale: locale, tr: tr,
                      translationPage: translationPage, status: model.badges[item.id],
                      onOpen: { selected = item }, onBlocked: { model.remove(item.id) },
                      extraShortVideo: shortVideo(item))
            .padding(.vertical, 12).accessibilityIdentifier("site-item-" + item.id)
          Divider()
        }
      }
    }.parkTargets()
  }

  private func grid(_ items: [SiteWork], aspect: CGFloat, columns: [GridItem]) -> some View {
    LazyVGrid(columns: columns, alignment: .leading, spacing: 19) {
      ForEach(items) { item in
        ParkWorkCard(session: session, library: library, site: site, work: item, aspect: aspect,
                     locale: locale, tr: tr, translationPage: translationPage,
                     status: model.badges[item.id], isLive: site.category == "live", framed: site.category == "live",
                     onOpen: { selected = item }, onBlocked: { model.remove(item.id) },
                     extraShortVideo: shortVideo(item))
          .accessibilityIdentifier("site-item-" + item.id)
      }
    }.parkTargets()
  }

  @ViewBuilder private func loadState(count: Int) -> some View {
    if let problem = model.problem {
      VStack(spacing: 12) {
        Label(tr(site.accessMessage(problem)), systemImage: "exclamationmark.circle")
          .font(.callout.weight(.medium)).multilineTextAlignment(.center)
        if site.offersLogin(for: problem) {
          Button { settingsPanel = .login } label: { Label(tr("去登录"), systemImage: "person.crop.circle") }.parkPrimary()
        }
        let verify = model.pendingConfirmation?.canReadAgain() == true
        Button { model.request(.retry) } label: {
          Label(tr(verify ? "去确认" : "重试"), systemImage: verify ? "safari" : "arrow.clockwise")
        }.parkSecondary()
      }.frame(maxWidth: .infinity, minHeight: count == 0 ? 180 : 88).padding(16)
        .background(NextTheme.paper(scheme), in: RoundedRectangle(cornerRadius: 22))
    } else if model.loading {
      HStack(spacing: 14) {
        ProgressView().controlSize(.small)
        Text(tr("加载中…")).font(.subheadline).foregroundStyle(.secondary)
        Spacer(minLength: 0)
        Button {
          model.stop()
        } label: { Label(tr("取消"), systemImage: "xmark") }
          .parkSecondary().accessibilityIdentifier("cancel-site-load")
      }.frame(minHeight: 50)
    } else if awaitingSearch {
      ParkEmptyState(icon: "magnifyingglass", title: tr("搜索"),
                     detail: tr(site.search == true ? "站点页不自动加载作品，输入关键词后搜索" : "此站点不支持搜索"))
    } else if model.window.hasNext {
      ParkAutoLoadFooter(hasNext: true, loading: false, paused: model.window.paused, error: nil, totalLoaded: count, tr: tr) {
        guard model.window.hasNext, !model.loading, selected == nil, randomTarget == nil, !showShorts else { return }
        model.request(.next)
      }
    } else if count == 0 {
      ParkEmptyState(icon: "tray", title: tr(filterVoice && !model.window.works.isEmpty ? "没有符合条件的曲目" : "暂无内容"))
    } else {
      Text(tr("{value0} 部作品").replacingOccurrences(of: "{value0}", with: String(count)))
        .font(.footnote.weight(.medium)).foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, minHeight: 46)
    }
  }

  private func listSkeleton(aspect: CGFloat) -> some View {
    VStack(spacing: 0) {
      ForEach(0..<5, id: \.self) { _ in
        HStack(alignment: .top, spacing: ParkGap.m) {
          if site.mediaType != "novel" && site.mediaType != "voice" {
            RoundedRectangle(cornerRadius: 8).aspectRatio(aspect, contentMode: .fit)
              .frame(width: aspect >= 1.15 ? 112 : 68)
          }
          VStack(alignment: .leading, spacing: 8) {
            RoundedRectangle(cornerRadius: 4).frame(height: 16)
            RoundedRectangle(cornerRadius: 4).frame(maxWidth: 118).frame(height: 12)
          }.frame(maxWidth: .infinity, alignment: .leading)
        }.padding(.vertical, 12)
        Divider()
      }
    }.foregroundStyle(ParkPalette.surfaceHigh(scheme)).modifier(ParkSkeletonPulse())
      .allowsHitTesting(false).accessibilityHidden(true)
  }

  private func resultsList(width: CGFloat) -> some View {
    let visible = filterVoice ? model.window.works.filter {
      $0.matchesVoiceFilters(form: voiceForm, language: voiceLanguage)
    } : model.window.works
    let aspect = ParkAspect.batchAspect(for: visible, mediaType: site.mediaType, category: site.category)
    let columns = ParkAspect.gridColumns(for: width, aspect: aspect, accessibility: textSize >= .extraExtraLarge)
    return ScrollView {
      LazyVStack(alignment: .leading, spacing: 12) {
        resultControls.id(controlsID)
        if model.manualRefresh && model.problem != nil {
          loadState(count: visible.count).padding(.horizontal, ParkGap.page)
        }
        if visible.isEmpty && model.loading {
          loadState(count: 0).padding(.horizontal, ParkGap.page)
          if useList {
            listSkeleton(aspect: aspect).padding(.horizontal, ParkGap.page)
          } else {
            ParkGridSkeleton(columns: columns, aspect: aspect, count: columns.count * 2)
              .padding(.horizontal, ParkGap.page).allowsHitTesting(false)
          }
        } else {
          if !visible.isEmpty {
            if useList { rows(visible).padding(.horizontal, ParkGap.page) }
            else { grid(visible, aspect: aspect, columns: columns).padding(.horizontal, ParkGap.page) }
          }
          if !model.manualRefresh {
            loadState(count: visible.count).padding(.horizontal, ParkGap.page)
          }
        }
      }.padding(.top, 4).padding(.bottom, 24)
    }.parkPosition($topWorkID).parkScroll().refreshable {
      guard canRefresh else { return }
      refreshResults()
      await model.waitForPull()
    }
  }

  private func closeDetail() {
    selected = nil
    randomTarget = nil
    directoryPage = nil
  }

  private func directory(_ channel: SiteBrowseOptions.Feed, catalog: SiteBrowseOptions,
                         option: PluginOption) -> some View {
    let target = "feed:" + channel.key
    let current = filters[target]
    let seed = current.map {
      SiteFilterPreset(filters: $0, common: (try? SiteCommonRule.validated(limits[target] ?? [:],
                      rules: channel.commonFilters ?? [:])) ?? [:], dates: dateRanges[target])
    }
    return SiteCategoryDirectory(session: session, library: library, site: site, locale: locale,
                                 incognito: incognito, tr: tr, catalog: catalog,
                                 channel: channel, option: option,
                                 seed: seed, remembered: remembered.contains(target),
                                 values: current ?? SiteBrowseOptions.defaults(channel.options ?? []),
                                 close: closeDetail)
  }

  private var resultsPage: some View {
    VStack(alignment: .leading, spacing: 0) {
      headerBar
      GeometryReader { geometry in
        ScrollViewReader { reader in
          let find: () -> Void = {
            reader.scrollTo(controlsID, anchor: .top)
            focusSearch = true
          }
          resultsList(width: geometry.size.width)
            .libraryShortcuts(tr: tr, find: supportsSearch && showsResults ? find : nil,
                              refresh: canRefresh ? { refreshResults() } : nil)
        }
      }
    }.nextCanvas()
  }

  var body: some View {
    ParkPush(isPresented: directoryPage != nil || selected != nil || randomTarget != nil, back: closeDetail) {
      resultsPage
    } destination: {
      if let channel = directoryPage, let catalog, let option = channel.directoryOption {
        directory(channel, catalog: catalog, option: option)
      } else if let target = selected?.id ?? randomTarget {
        if referenceDomain != nil {
          ReferenceDetailPage(session: session, library: library, site: site, id: target, locale: locale,
                              incognito: incognito, domain: referenceDomain, tr: tr, back: closeDetail).id(target)
        } else {
          SiteDetails(session: session, library: library, site: site, workId: target,
                      preview: selected, locale: locale, incognito: incognito, tr: tr, close: closeDetail).id(target)
        }
      }
    }
    .onChange(of:scope){ voiceForm="all";voiceLanguage="all"}
    .onChange(of: showsResults) { if !showsResults { randomRequest = nil } }
    .task(id: showsResults ? model.ticket : nil) { [attempt = model.ticket] in
      guard showsResults, model.start(attempt) else { return }
      defer { model.finish(attempt) }
      let refreshing = model.manualRefresh
      let userRetry = model.userRetry && !preparingFilters
      do {
        var requestKeyword = keyword
        var requestFilterSearch = filterSearch
        var requestValues = filters[scope] ?? initialValues
        if catalog == nil {
          let options = try await session.browseOptions(library, site: site.key, locale: locale)
          try Task.checkCancellation()
          guard model.ticket == attempt else { return }
          catalog = options
          // A tag opens search first. Clearing it should return to the same
          // feed as opening the site directly, without changing search filters.
          if categorySelection == nil, startingLink == nil, !searchOnly, referenceDomain == nil, chosenFeed == nil, let entry = site.entryFeed {
            preferredFeed = options.discoverySelection(defaultKey: entry.key, order: discoveryOrder)
            chosenFeed = preferredFeed?.key
          }
          if let startingTag {
            requestKeyword = startingTag.keyword
            requestFilterSearch = !startingTag.filters.isEmpty
            requestValues = SiteBrowseOptions.defaults(options.searchFilters).merging(startingTag.filters) { _, value in value }
            input = requestKeyword
            keyword = requestKeyword
            filterSearch = requestFilterSearch
            filters["search"] = requestValues
          }
        }
        // A stored dynamic preset may itself need a site request. Wait for explicit search first.
        if searchOnly && site.search != true ||
            !preparingFilters && requestKeyword.isEmpty && !requestFilterSearch && startingLink == nil && (searchOnly || feed == nil) {
          model.settle(attempt)
          return
        }
        let requestedScope = scope
        if startingLink == nil, filters[requestedScope] == nil, searching || feed != nil {
          let savedFeed = searching ? nil : feed
          let preset: SiteFilterPreset?
          let inherited = categorySelection?.seed
          if let inherited { preset = inherited }
          else { preset = incognito ? nil : try await session.filterPreset(source: site.key, feed: savedFeed) }
          try Task.checkCancellation()
          guard model.ticket == attempt, scope == requestedScope else { return }
          if let preset {
            requestValues = try await preset.restored(source: site.key, feed: savedFeed, keyword: requestKeyword,
                                                      definitions: definitions, preferred: activePreference,
                                                      directoryValues: pinnedValues) { query in
              try await prompt.perform(userRetry: userRetry) { ticket in
                try await session.filterChoices(library, query: query, confirmation: ticket)
              }
            }
            try Task.checkCancellation()
            guard model.ticket == attempt, scope == requestedScope else { return }
            limits[requestedScope] = preset.boundaries(commonRules)
            dateRanges[requestedScope] = preset.dates
            if inherited == nil || categorySelection?.remembered == true { remembered.insert(requestedScope) }
          } else {
            requestValues = initialValues
          }
          filters[requestedScope] = requestValues
        }
        if preparingFilters {
          preparingFilters = false
          showFilters = true
          model.settle(attempt)
          return
        }
        let common = try SiteCommonRule.validated(limits[scope] ?? [:], rules: commonRules)
        if attempt == 0, let start = homeStart, site.key == "konachan", start.incognito == incognito,
           !searching, startingTag == nil, categorySelection == nil, referenceDomain == nil,
           feed == (start.selection?.key ?? site.entryFeed?.key),
           requestValues == (start.selection?.values ?? initialValues), common.isEmpty, dateRanges[scope] == nil,
           let partition = try? await session.previewPartition(library, source: site.key),
           start.identity == HomeFeedStart.source(site, locale: locale, order: discoveryOrder) + "|" + partition {
          if await model.adopt(start, token: attempt, session: session, source: site.key, incognito: incognito) { return }
        }
        try Task.checkCancellation()
        guard model.ticket == attempt, scope == requestedScope else { return }
        let number = model.page
        let token = model.cursor
        let pending = userRetry ? model.pendingConfirmation : nil
        model.pendingConfirmation = nil
        func load(_ ticket: ManualRead?) async throws -> SiteWorkPage {
          if ticket == nil, let pending, pending.canReadAgain() { throw SiteReadError.confirmation(pending) }
          return try await session.sitePage(
            library, site: site, keyword: requestKeyword, page: number, cursor: token, feedKey: feed,
            values: requestValues, filterSearch: requestFilterSearch, link: startingLink, referenceDomain: referenceDomain,
            common: common, confirmation: ticket, refresh: refreshing)
        }
        let result: SiteWorkPage
        if site.key == "konachan", !userRetry {
          // Navigation and automatic pagination must not open a browser over the grid.
          do { result = try await load(nil) }
          catch SiteReadError.confirmation(let read) {
            guard model.ticket == attempt, !Task.isCancelled else { return }
            model.pendingConfirmation = read
            throw SiteReadError.confirmation(read)
          }
        } else {
          result = try await prompt.perform(userRetry: userRetry, load)
        }
        try Task.checkCancellation()
        guard model.ticket == attempt, scope == requestedScope else { return }
        let matching = SiteWork.withinDays(result.items, dateRanges[requestedScope])
        let previous = refreshing ? model.window.firstPage : nil
        await model.commit(result, matches: matching, token: attempt, session: session,
                           source: site.key, incognito: incognito)
        if let previous, !Task.isCancelled, model.ticket == attempt, scope == requestedScope, showsResults {
          let unchanged = previous.elementsEqual(model.window.firstPage, by: SiteWork.sameCard)
          ParkToastCenter.shared.show(tr(unchanged ? "已刷新，暂无变化" : "已更新"))
        }
      } catch {
        guard !Task.isCancelled, model.ticket == attempt else { return }
        model.problem = siteMessage(error)
        if refreshing && showsResults { ParkToastCenter.shared.show(tr("刷新失败，请重试")) }
      }
    }.siteConfirmation(prompt, tr: tr)
    .parkFullScreen(isPresented: $showShorts) {
      ShortVideoSequence(session: session, library: library, site: site, initialID: shortStart,
        incognito: incognito, tr: tr, close: { showShorts = false }) { page, cursor, reveal, ticket in
          try await session.sitePage(library, site: site, keyword: keyword, page: page, cursor: cursor, feedKey: feed,
            values: filters[scope] ?? initialValues, filterSearch: filterSearch,
            link: startingLink, referenceDomain: referenceDomain,
            common: try SiteCommonRule.validated(limits[scope] ?? [:], rules: commonRules),
            confirmation: ticket, revealBlocked: reveal)
        }
    }
    .sheet(isPresented: $showFilters) {
      if let catalog {
        let target = scope
        let targetFeed = searching ? nil : feed
        let editable = definitions.filter { pinnedValues[$0.key] == nil }
        PluginFilterForm(localize: catalog.localized, definitions: editable,
                         values: filters[scope] ?? initialValues, tr: tr, resetValues: initialValues,
                         query: { option, values in
                           SiteFilterQuery(source: site.key, feed: !searching ? feed : nil,
                                           keyword: keyword, option: option, values: values, definitions: definitions)
                         }, load: { query in
                           try await filterPrompt.perform { ticket in
                             try await session.filterChoices(library, query: query, confirmation: ticket)
                           }
                         }, commonRules: commonRules, sharedDimensions: sharedDimensions,
                         limits: limits[target] ?? [:], allowsDates: true, dates: dateRanges[target],
                         remember: incognito ? nil : remembered.contains(target)) { values, boundaries, dates, remember in
          guard target == scope else { throw CancellationError() }
          if let remember, !incognito {
            let safe = Set(editable.filter { $0.secret != true && $0.type != "password" }.map(\.key))
            let selected = values.filter { safe.contains($0.key) }
            let common = try SiteCommonRule.validated(boundaries, rules: commonRules)
            // A deliberately selected plugin default (e.g. score) can differ
            // from the latest-first entry. Only an explicit opt-out clears it.
            let usePreset = remember && (!selected.isEmpty || !common.isEmpty || dates != nil)
            if usePreset || remembered.contains(target) {
              let preset = SiteFilterPreset(filters: selected, common: common, dates: dates)
              try await session.saveFilterPreset(source: site.key, feed: targetFeed, value: usePreset ? preset : nil)
            }
            if usePreset { remembered.insert(target) } else { remembered.remove(target) }
          }
          guard target == scope else { throw CancellationError() }
          filters[target] = values
          limits[target] = boundaries
          dateRanges[target] = dates
          if searchOnly { filterSearch = true }
          restartResults()
        }.siteConfirmation(filterPrompt, tr: tr)
      }
    }
    .sheet(item: $settingsPanel, onDismiss: {
      if settingsChanged {
        settingsChanged = false
        filters = [:]
        limits = [:]
        dateRanges = [:]
        remembered = []
        restartResults()
      }
    }) { mode in
      SiteSettingsPage(session: session, library: library, site: site, locale: locale, tr: tr,
                       openLogin: mode == .login, changed: { settingsChanged = true }, signedIn: { settingsPanel = nil })
    }
    .sheet(isPresented: Binding(get: { albumScope != nil }, set: { if !$0 { albumScope = nil } })) {
      if let albumScope {
        SiteAlbumPage(session: session, library: library, site: site, scope: albumScope, locale: locale,
                      incognito: incognito, tr: tr, close: { self.albumScope = nil })
      }
    }
  }

  private func openAlbum() {
    let values = filters[scope] ?? initialValues
    do {
      let options = try JSONSerialization.jsonObject(with: JSONEncoder().encode(values))
      let input: [String:Any]
      if searching { input = ["search":["keyword":keyword,"filters":options] as [String:Any]] }
      else if let feed { input = ["feed":feed,"options":options] }
      else { return }
      albumScope = try JSONSerialization.data(withJSONObject: input)
    } catch { model.problem = siteMessage(error) }
  }

  private func submit() {
    searchingText = false
    let next = input.trimmingCharacters(in: .whitespacesAndNewlines)
    if searchOnly && next.isEmpty { return }
    if next != keyword, let catalog, var values = filters["search"] {
      let dependent = Set(catalog.searchFilters.filter { $0.keywordDependent == true }.map(\.key))
      SiteBrowseOptions.reset(dependent, in: catalog.searchFilters, values: &values)
      filters["search"] = values
    }
    filterSearch = false
    keyword = next
    restartResults()
  }

  private func restartResults() {
    topWorkID = nil
    preparingFilters = false
    model.request(.reset)
  }

  private func refreshResults() {
    guard canRefresh else { return }
    preparingFilters = false
    model.request(.refresh)
  }
}


/// Routing through a separate page keeps the original window, cursor, search and
/// scroll position intact during both the category drill-down and a work search.
struct SiteCategorySelection {
  let feed: String
  let title: String
  let values: [String: PluginOptionValue]
  let seed: SiteFilterPreset?
  let remembered: Bool
}

@MainActor private struct SiteCategoryDirectory: View {
  let session: ProgressSession
  let library: SourceLibrary
  let site: InstalledSite
  let locale: String
  let incognito: Bool
  let tr: (String) -> String
  let catalog: SiteBrowseOptions
  let channel: SiteBrowseOptions.Feed
  let option: PluginOption
  let seed: SiteFilterPreset?
  let remembered: Bool
  @State var values: [String: PluginOptionValue]
  let close: () -> Void

  @State private var term = ""
  @State private var target: SiteCategorySelection?
  @State private var workSearch = false
  @State private var choices: [String: [PluginOption.Choice]] = [:]
  @State private var cache: [SiteFilterQuery: (expires: Date, rows: [PluginOption.Choice])] = [:]
  @State private var prompt = SitePrompt()
  @State private var attempt = 0
  @State private var completed: Int?
  @State private var problem: String?
  @FocusState private var typing: Bool

  private var parents: [PluginOption] {
    let keys = channel.directoryKeys
    return (channel.options ?? []).filter { keys.contains($0.key) && $0.key != option.key }
  }

  private var selected: [PluginOptionValue] {
    if case let .list(items) = values[option.key] { return items }
    return []
  }

  private func label(_ field: PluginOption, _ row: PluginOption.Choice) -> String {
    field.dynamic == true ? row.label : catalog.localized(row.label)
  }

  private var visible: [PluginOption.Choice] {
    let rows = choices[option.key] ?? []
    let query = term.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !query.isEmpty else { return rows }
    return rows.filter { label(option, $0).localizedStandardContains(query) || $0.label.localizedStandardContains(query) }
  }

  private func changeParent(_ field: PluginOption, to value: PluginOptionValue) {
    guard values[field.key] != value else { return }
    SiteBrowseOptions.reset([field.key], in: channel.options ?? [], values: &values)
    values[field.key] = value
    term = ""
    attempt &+= 1
  }

  private func showResults(_ title: String) {
    typing = false
    let keys = channel.directoryKeys
    let pinned = values.filter { keys.contains($0.key) }
    target = SiteCategorySelection(feed: channel.key, title: title, values: pinned, seed: seed, remembered: remembered)
  }

  private func pick(_ row: PluginOption.Choice) {
    if option.type == "multi" {
      let members = selected
      values[option.key] = .list(members.contains(row.value) ? members.filter { $0 != row.value } : members + [row.value])
    } else {
      values[option.key] = row.value
      showResults(label(option, row))
    }
  }

  private var header: some View {
    HStack(spacing: 10) {
      ParkBack(tr("返回"), action: close)
      VStack(alignment: .leading, spacing: 2) {
        Text(tr("分类目录")).font(.title3.bold())
        Text((site.name ?? site.key) + " · " + catalog.localized(channel.label ?? channel.key))
          .font(.caption).lineLimit(1).foregroundStyle(.secondary)
      }
      Spacer()
      if site.search == true {
        Button { typing = false; workSearch = true } label: { ParkControlIcon(symbol: "magnifyingglass") }
          .parkRoundButton().accessibilityLabel(tr("搜索作品")).accessibilityIdentifier("directory-search-works")
      }
    }.parkHeader()
  }

  @ViewBuilder private func parentSelector(_ field: PluginOption) -> some View {
    if let rows = choices[field.key], !rows.isEmpty {
      let title = catalog.localized(field.label ?? field.key)
      let current = rows.first { $0.value == values[field.key] }
      Menu {
        ParkMenuChoices(items: rows, id: \.value, selected: values[field.key], choose: {
          changeParent(field, to: $0.value)
        }) { row in
          Text(verbatim: label(field, row))
        }
      } label: {
        HStack {
          Text(title)
          Spacer()
          Text(current.map { label(field, $0) } ?? tr("选择分类")).foregroundStyle(.secondary)
          Image(systemName: "chevron.up.chevron.down").font(.caption.bold()).foregroundStyle(.secondary).accessibilityHidden(true)
        }.frame(minHeight: 44).contentShape(Rectangle())
      }.buttonStyle(.plain).parkListRow()
    }
  }

  private var list: some View {
    let rows = visible
    return List {
      if !parents.isEmpty {
        Section { ForEach(parents) { parentSelector($0) } }
      }
      Section {
        if completed != attempt {
          ProgressView().frame(maxWidth: .infinity, minHeight: 56)
        } else if let problem {
          VStack(alignment: .leading, spacing: 10) {
            Text(tr(problem)).foregroundStyle(.secondary)
            Button { attempt &+= 1 } label: { Label(tr("重试"), systemImage: "arrow.clockwise") }
              .parkSecondary()
          }
        } else if rows.isEmpty {
          Text(tr(term.isEmpty ? "目录为空" : "没有匹配的分类")).foregroundStyle(.secondary)
        } else {
          ForEach(rows, id: \.value) { row in
            Button { pick(row) } label: {
              HStack(spacing: 12) {
                Text(label(option, row)).foregroundStyle(.primary).multilineTextAlignment(.leading)
                Spacer()
                if option.type == "multi" {
                  Image(systemName: selected.contains(row.value) ? "checkmark.circle.fill" : "circle")
                    .font(.title3).foregroundStyle(selected.contains(row.value) ? Color.accentColor : Color.secondary)
                } else {
                  Image(systemName: "chevron.forward").font(.caption.bold()).foregroundStyle(.secondary)
                }
              }.frame(minHeight: 44).contentShape(Rectangle())
            }.buttonStyle(.plain).parkListRow().accessibilityAddTraits(selected.contains(row.value) ? .isSelected : [])
          }
        }
      } header: { Text(catalog.localized(option.label ?? option.key)).textCase(nil) }
    }.parkInsetList()
  }

  @ViewBuilder private var apply: some View {
    if option.type == "multi" && completed == attempt && problem == nil {
      ParkAdaptiveActions {
        Button { values[option.key] = .list([]) } label: {
          Text(tr("清空")).frame(maxWidth: .infinity)
        }.parkSecondary().controlSize(.large)
        Button {
          let names = (choices[option.key] ?? []).filter { selected.contains($0.value) }.map { label(option, $0) }
          showResults(names.isEmpty ? tr("全部") : names.joined(separator: " · "))
        } label: {
          let count = selected.count
          Text(tr("查看作品") + (count == 0 ? "" : " (\(count))")).frame(maxWidth: .infinity)
        }.parkPrimary().accessibilityIdentifier("directory-apply")
      }.padding(.horizontal, ParkGap.page).padding(.vertical, 10)
    }
  }

  private var presenting: Bool { target != nil || workSearch }
  private func pop() { target = nil; workSearch = false }

  var body: some View {
    ParkPush(isPresented: presenting, back: pop) {
      VStack(spacing: 0) {
        header
        ParkSearchField(title: tr("查找分类"), text: $term, clearTitle: tr("清空"), submit: { typing = false })
          .focused($typing).padding(.horizontal, ParkGap.page).accessibilityIdentifier("directory-filter")
        list
        apply
      }.nextCanvas().libraryShortcuts(tr: tr, find: { typing = true })
    } destination: {
      if presenting {
        // Search and the chosen category are mutually exclusive destinations.
        AnyView(SourceResults(session: session, library: library, site: site, locale: locale, incognito: incognito,
                              tr: tr, startInSearch: workSearch, categorySelection: target, close: pop))
      }
    }
    .task(id: presenting ? nil : attempt) {
      guard !presenting, completed != attempt else { return }
      await load(attempt)
    }
    .siteConfirmation(prompt, tr: tr)
  }

  private func load(_ token: Int) async {
    let fields = channel.options ?? []
    problem = nil
    do {
      var pending = parents + [option]
      var ready = Set<String>()
      var rowsByKey: [String: [PluginOption.Choice]] = [:]
      while !pending.isEmpty {
        try Task.checkCancellation()
        guard token == attempt else { return }
        guard let index = pending.firstIndex(where: { ready.isSuperset(of: $0.dependsOn ?? []) }) else {
          throw SiteReadError.malformed
        }
        let field = pending.remove(at: index)
        guard field.secret != true, field.type != "password" else { throw SiteReadError.malformed }
        let rows: [PluginOption.Choice]
        if field.dynamic == true {
          guard let query = SiteFilterQuery(source: site.key, feed: channel.key, keyword: "", option: field,
                                            values: values, definitions: fields) else {
            choices = rowsByKey
            problem = "请先选择上级条件或输入关键词"
            completed = token
            return
          }
          if let cached = cache[query], cached.expires > Date() {
            rows = cached.rows
          } else {
            rows = try await prompt.perform(userRetry: token > 0) { ticket in
              try await session.filterChoices(library, query: query, confirmation: ticket)
            }
            try Task.checkCancellation()
            guard token == attempt else { return }
            if cache.count >= 16 { cache.removeAll() }
            cache[query] = (Date().addingTimeInterval(120), rows)
          }
        } else { rows = field.values ?? [] }
        rowsByKey[field.key] = rows
        ready.insert(field.key)
        let offered = Set(rows.map(\.value))
        if case let .list(picks) = values[field.key] {
          values[field.key] = .list(picks.filter(offered.contains))
        } else if field.key != option.key, values[field.key].map(offered.contains) != true {
          values[field.key] = field.defaultValue.flatMap { offered.contains($0) ? $0 : nil } ?? rows.first?.value
        }
        if field.key != option.key { choices = rowsByKey }
      }
      choices = rowsByKey
      completed = token
    } catch {
      guard !Task.isCancelled, token == attempt else { return }
      problem = siteMessage(error)
      completed = token
    }
  }
}
