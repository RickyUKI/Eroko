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
    @ObservationIgnored private var completed: Int?
    @ObservationIgnored private var refreshing = false
    @ObservationIgnored private(set) var userRetry = false

    func request(_ kind: Request) {
        switch kind {
        case .reset:
            window = DiscoveryWindow()
            badges.removeAll()
            refreshing = false
        case .refresh:
            refreshing = true
        case .next:
            guard !loading, window.hasNext else { return }
            window.resume()
        case .retry: break
        }
        userRetry = kind == .retry
        ticket &+= 1
        problem = nil
        loading = true
    }

    func stop() {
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
        guard token == ticket, !Task.isCancelled || completed == token else { return }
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
        completed = token
        loading = false
    }

    var page: Int { refreshing ? 1 : window.nextPage }
    var cursor: String? { refreshing ? nil : window.cursor }

    func commit(_ result: SiteWorkPage, matches: [SiteWork], token: Int,
                session: ProgressSession, source: String, incognito: Bool) async {
        guard token == ticket, !Task.isCancelled else { return }
        let retain = refreshing && matches.isEmpty && result.hasNext
        if refreshing && !retain || incognito { badges.removeAll() }
        window.accept(matches, page: result, replacing: refreshing, emptyLimit: 4, preserveEmpty: retain)
        refreshing = false
        completed = token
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
    selected == nil && randomTarget == nil && !showShorts && albumScope == nil &&
      !showFilters && settingsPanel == nil && !settingsChanged
  }

  private var feed: String? { chosenFeed ?? site.entryFeed?.key }
  private var searchOnly: Bool {
    startInSearch || (savingMode.searchOnlySources && startingLink == nil && referenceDomain == nil)
  }
  private var awaitingSearch: Bool { searchOnly && (site.search != true || keyword.isEmpty && !filterSearch) }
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
    return catalog?.tabSelection(key: feed)
  }
  private var initialValues: [String: PluginOptionValue] {
    SiteBrowseOptions.defaults(definitions, feed: searching ? nil : feed, preferred: activePreference)
  }

  @State private var topWorkID: String?
  @Environment(\.sizeCategory) private var textSize
  @FocusState private var searchingText: Bool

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

  private func tool(_ title: String, symbol: String, highlight: Bool = false, menu: Bool = false, count: Int = 0) -> some View {
    HStack(spacing: 7) {
      Image(systemName: symbol).foregroundStyle(accent)
      Text(title).lineLimit(1)
      if count > 0 {
        Text(String(count)).font(.caption.bold().monospacedDigit()).foregroundStyle(accent)
      }
      if menu { Image(systemName: "chevron.down").font(.caption2.bold()).foregroundStyle(.secondary) }
    }.font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
      .padding(.horizontal, 14).parkFilterPill(active: highlight)
  }

  /// Some sources call a feed "Popular" even when its actual order is by date.
  /// Reflect the current filter (including a restored preset) in those labels.
  private func sortLabel(_ channel: SiteBrowseOptions.Feed) -> String? {
    guard let catalog, let order = channel.options?.first(where: { $0.key == "sort" }) else { return nil }
    let selection = preferredFeed?.key == channel.key ? preferredFeed : catalog.tabSelection(key: channel.key)
    let preferred = selection?.values["sort"]
    let value = filters["feed:" + channel.key]?["sort"] ?? preferred ?? order.defaultValue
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
    if !searching, let catalog, catalog.feeds.count > 1 {
      ScrollViewReader { reader in
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 20) {
            ForEach(catalog.feeds) { channel in
              DiscoveryTab(title: channelName(channel, in: catalog), selected: channel.key == feed) {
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
      ScrollView(.horizontal, showsIndicators: false) {
        ParkGlassGroup { controlsBar.buttonStyle(.plain).fixedSize() }.padding(.vertical, 3)
      }.fixedSize(horizontal: false, vertical: true)
      Button { preferList = !useList } label: {
        ParkControlIcon(symbol: useList ? "square.grid.2x2" : "list.bullet")
      }.parkRoundButton().accessibilityIdentifier("site-layout")
       .accessibilityLabel(tr(useList ? "网格" : "列表"))
    }.padding(.horizontal, ParkGap.page)
  }

  private var voiceFilters: some View {
    let forms = [("audioOnly", "纯音频"), ("videoOnly", "带视频"), ("mixed", "音画混合"), ("unknown", "未标注")]
    let languages = [("chineseSpoken", "中文配音"), ("chineseSubtitled", "中文字幕"), ("foreignOriginal", "外语原版"), ("unknown", "未标注")]
    return ParkFlowLayout(spacing: 8) {
      Menu {
        Picker(tr("媒体类型"), selection: $voiceForm) {
          Text(tr("全部")).tag("all")
          ForEach(forms, id: \.0) { key, name in Text(tr(name)).tag(key) }
        }
      } label: {
        tool(tr(forms.first { $0.0 == voiceForm }?.1 ?? "媒体类型"), symbol: "waveform", highlight: voiceForm != "all", menu: true)
      }
      Menu {
        Picker(tr("语言"), selection: $voiceLanguage) {
          Text(tr("全部")).tag("all")
          ForEach(languages, id: \.0) { key, name in Text(tr(name)).tag(key) }
        }
      } label: {
        tool(tr(languages.first { $0.0 == voiceLanguage }?.1 ?? "语言"), symbol: "globe", highlight: voiceLanguage != "all", menu: true)
      }
    }.buttonStyle(.plain)
  }

  private var headerBar: some View {
    ParkGlassGroup {
      HStack(spacing: 10) {
        ParkBack(tr("返回"), action: close)
        ParkSiteAvatar(key: site.key, name: site.name ?? site.key, brandColor: site.brandColor, size: 38)
        VStack(alignment: .leading, spacing: 3) {
          Text(site.name ?? site.key).font(.title3.bold()).lineLimit(2).minimumScaleFactor(0.85)
          if let category, !textSize.isAccessibilityCategory {
            Label(tr(category.label), systemImage: category.symbol)
              .font(.caption.weight(.medium)).foregroundStyle(.secondary).lineLimit(1)
          }
        }
        Spacer(minLength: 0)
        TranslationControls(page: translationPage, tr: tr, compact: true).parkRoundButton()
        Menu {
          Button { refreshResults() } label: { Label(tr("刷新"), systemImage: "arrow.clockwise") }
            .accessibilityIdentifier("site-results-refresh")
            .disabled(model.loading || awaitingSearch || (keyword.isEmpty && !filterSearch && startingLink == nil && feed == nil))
          if catalog?.hasSettings == true {
            Button { settingsPanel = .settings } label: { Label(tr("站点设置"), systemImage: "gearshape") }
          }
          if site.category == "shortvideo", site.nativeVideo, catalog != nil, !awaitingSearch {
            Button { shortStart = nil; showShorts = true } label: {
              Label(tr("短视频模式"), systemImage: "play.rectangle")
            }.accessibilityIdentifier("short-range")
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
    HStack(spacing: 8) {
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
          tool(filterTitle, symbol: "slider.horizontal.3", highlight: count > 0, count: count)
        }.accessibilityIdentifier("site-filter").disabled(catalog == nil || (model.loading && filters[scope] == nil))
      }
      if site.album, catalog != nil, startingLink == nil, !awaitingSearch, searching || feed != nil {
        Button { openAlbum() } label: { tool(tr("相册"), symbol: "photo.stack") }
      }
      if site.category == "shortvideo", site.nativeVideo, catalog != nil, !awaitingSearch {
        Button { shortStart = nil; showShorts = true } label: { tool(tr("短视频模式"), symbol: "play.rectangle.fill") }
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
  }

  private var filterVoice: Bool {
    site.mediaType == "voice" && referenceDomain == nil && !awaitingSearch && (searching || feed != nil)
  }

  private var resultControls: some View {
    VStack(alignment: .leading, spacing: 10) {
      if (site.search == true || referenceDomain != nil && site.metadataSearch) && startingLink == nil {
        HStack(spacing: 10) {
          ParkSearchField(title: tr("搜索"), text: $input, clearTitle: tr("清空"), submit: submit)
            .focused($searchingText).accessibilityIdentifier("site-keyword")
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
      BundledSiteUpdateButton(session: session, library: library, key: site.key, tr: tr) { [attempt = model.ticket] in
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
        Label(tr(problem), systemImage: "exclamationmark.circle")
          .font(.callout.weight(.medium)).multilineTextAlignment(.center)
        if problem == "这个站点需要登录后才能浏览" {
          Button { settingsPanel = .login } label: { Label(tr("去登录"), systemImage: "person.crop.circle") }.parkPrimary()
        }
        Button { model.request(.retry) } label: { Label(tr("重试"), systemImage: "arrow.clockwise") }.parkSecondary()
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

  private var resultsList: some View {
    let visible = filterVoice ? model.window.works.filter {
      $0.matchesVoiceFilters(form: voiceForm, language: voiceLanguage)
    } : model.window.works
    let aspect = ParkAspect.batchAspect(for: visible, mediaType: site.mediaType, category: site.category)
    let minimum: CGFloat = textSize.isAccessibilityCategory ? 240 : (aspect >= 1.15 ? 162 : 136)
    let columns = [GridItem(.adaptive(minimum: minimum), spacing: 13, alignment: .top)]
    return ScrollView {
      LazyVStack(alignment: .leading, spacing: 12) {
        resultControls
        if visible.isEmpty && model.loading {
          loadState(count: 0).padding(.horizontal, ParkGap.page)
          if !useList {
            ParkGridSkeleton(columns: columns, aspect: aspect, count: 4)
              .padding(.horizontal, ParkGap.page).allowsHitTesting(false)
          }
        } else {
          if !visible.isEmpty {
            if useList { rows(visible).padding(.horizontal, ParkGap.page) }
            else { grid(visible, aspect: aspect, columns: columns).padding(.horizontal, ParkGap.page) }
          }
          loadState(count: visible.count).padding(.horizontal, ParkGap.page)
        }
      }.padding(.top, 4).padding(.bottom, 24)
    }.parkPosition($topWorkID).parkScroll()
  }

  private func closeDetail() {
    selected = nil
    randomTarget = nil
  }

  var body: some View {
    ParkPush(isPresented: selected != nil || randomTarget != nil, back: closeDetail) {
      VStack(alignment: .leading, spacing: 0) {
        headerBar
        resultsList
      }.nextCanvas()
    } destination: {
      if let target = selected?.id ?? randomTarget {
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
          if startingLink == nil, !searchOnly, referenceDomain == nil, chosenFeed == nil, let entry = site.entryFeed {
            preferredFeed = options.discoverySelection(defaultKey: entry.key)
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
          let preset = incognito ? nil : try await session.filterPreset(source: site.key, feed: savedFeed)
          try Task.checkCancellation()
          guard model.ticket == attempt, scope == requestedScope else { return }
          if let preset {
            requestValues = try await preset.restored(source: site.key, feed: savedFeed, keyword: requestKeyword,
                                                      definitions: definitions, preferred: activePreference) { query in
              try await prompt.perform(userRetry: userRetry) { ticket in
                try await session.filterChoices(library, query: query, confirmation: ticket)
              }
            }
            try Task.checkCancellation()
            guard model.ticket == attempt, scope == requestedScope else { return }
            limits[requestedScope] = preset.boundaries(commonRules)
            dateRanges[requestedScope] = preset.dates
            remembered.insert(requestedScope)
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
        let number = model.page
        let token = model.cursor
        let result = try await prompt.perform(userRetry: userRetry) { ticket in
          try await session.sitePage(
            library, site: site, keyword: requestKeyword, page: number, cursor: token, feedKey: feed,
            values: requestValues, filterSearch: requestFilterSearch, link: startingLink, referenceDomain: referenceDomain,
            common: try SiteCommonRule.validated(limits[scope] ?? [:], rules: commonRules), confirmation: ticket)
        }
        try Task.checkCancellation()
        guard model.ticket == attempt, scope == requestedScope else { return }
        let matching = SiteWork.withinDays(result.items, dateRanges[requestedScope])
        await model.commit(result, matches: matching, token: attempt, session: session,
                           source: site.key, incognito: incognito)
      } catch { if !Task.isCancelled && model.ticket == attempt { model.problem = siteMessage(error) } }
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
        PluginFilterForm(localize: catalog.localized, definitions: definitions,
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
            let safe = Set(definitions.filter { $0.secret != true && $0.type != "password" }.map(\.key))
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
    preparingFilters = false
    model.request(.refresh)
  }
}

