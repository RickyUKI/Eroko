import ParkCore
import SwiftUI

@MainActor struct ChartPage: View {
  let session: ProgressSession
  let locale: String
  let incognito: Bool
  let tr: (String) -> String
  let back: () -> Void
  @Environment(\.colorScheme) private var scheme
  @State private var catalog: [InstalledSite] = []
  @State private var charts: [SiteChart]?
  @State private var active: SiteChart?
  @State private var settings: ChartSettings?
  @State private var busy = false
  @State private var error: String?
  @State private var attempt = 0

  var body: some View {
    Group {
      if let error {
        VStack {
          ParkTitleBar(backTitle: tr("返回"), title: tr("排行榜"), back: back)
          ParkEmptyState(icon: "exclamationmark.triangle", title: tr(error), actionTitle: tr("重试"), action: { attempt += 1 })
        }
      } else if let charts, charts.isEmpty {
        VStack {
          ParkTitleBar(backTitle: tr("返回"), title: tr("排行榜"), back: back)
          ParkEmptyState(icon: "chart.bar.fill", title: tr("暂无可用排行榜"))
        }
      } else if let charts, let active, let settings, let library = InstalledSources.library {
        ChartResults(session: session, library: library, chart: active, charts: charts, catalog: catalog,
                     reloadCatalog: { self.active = nil; attempt += 1 },
                     locale: locale, incognito: incognito, tr: tr, settings: settings,
                     saved: { self.settings = $0 }, back: back) {
          selectors(active, charts, settings)
        }.id(active.id)
      } else {
        VStack {
          ParkTitleBar(backTitle: tr("返回"), title: tr("排行榜"), back: back)
          ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
      }
    }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    .nextCanvas()
    .task(id: attempt) {
      guard active == nil || error != nil else { return }
      do {
        guard let library = InstalledSources.library else { throw SiteReadError.malformed }
        let sites = try await session.installedSites(library)
        let boards = try await session.charts(library, locale: locale, sites: sites)
        let saved = try await session.chartSettings()
        try Task.checkCancellation()
        catalog = sites
        charts = boards; settings = saved; active = saved.board(in: boards); error = nil
      } catch { if !Task.isCancelled { self.error = siteMessage(error) } }
    }
  }

  private func selectors(_ active: SiteChart, _ charts: [SiteChart], _ settings: ChartSettings) -> some View {
    let rows = charts.filter { $0.category == active.category }
    let group = rows.filter { $0.section == active.section }
    let boards = group.filter { $0.kind == active.kind }
    return VStack(alignment: .leading, spacing: 14) {
      if boards.count > 1 {
        Menu {
          ForEach(boards) { board in
            Button { select(board) } label: {
              if board.id == active.id { Label(boardLabel(board), systemImage: "checkmark") }
              else { Text(boardLabel(board)) }
            }
          }
        } label: { boardHeader(active, selectable: true) }
          .buttonStyle(.plain).menuIndicator(.hidden)
          .accessibilityLabel(boardLabel(active)).accessibilityIdentifier("chart-board")
      } else {
        boardHeader(active, selectable: false)
          .accessibilityElement(children: .combine).accessibilityIdentifier("chart-board")
      }
      ParkGlassGroup {
        ParkAdaptiveActions {
          choice(active.category, charts.map(\.category), categoryName) { select(settings.board(in: charts, category: $0)) }
            .accessibilityIdentifier("chart-category")
          choice(active.section, rows.map(\.section), sectionName) { select(settings.board(in: charts, category: active.category, section: $0)) }
            .accessibilityIdentifier("chart-section")
          choice(active.kind, group.map(\.kind), kindName) { select(settings.board(in: charts, category: active.category, section: active.section, kind: $0)) }
            .accessibilityIdentifier("chart-kind")
        }
      }
      if !active.metric.isEmpty {
        Label(active.metric, systemImage: "chart.bar.fill").font(.footnote).foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }.disabled(busy).erokoPanel()
  }

  // Keep the entire label a single menu target. Glass on a nested glyph can
  // become the menu's preview shape and shrink its hit area to the glyph.
  private func boardHeader(_ board: SiteChart, selectable: Bool) -> some View {
    let name = board.site.name ?? board.site.key
    return HStack(spacing: 12) {
      ParkSiteAvatar(key: board.site.key, name: name, brandColor: board.site.brandColor, size: 44)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 3) {
        Text(name).font(.headline).foregroundStyle(.primary)
        if board.label != name { Text(board.label).font(.subheadline).foregroundStyle(.secondary) }
      }.fixedSize(horizontal: false, vertical: true).multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
      if selectable {
        Image(systemName: "chevron.up.chevron.down").font(.subheadline.bold())
          .foregroundStyle(NextTheme.tint(scheme)).accessibilityHidden(true)
      }
    }.frame(maxWidth: .infinity, minHeight: 52, alignment: .leading).contentShape(Rectangle())
  }

  private func select(_ board: SiteChart?) {
    guard let board, board.id != active?.id, !busy else { return }
    busy = true
    Task {
      defer { busy = false }
      do { settings = try await session.rememberChart(board); active = board }
      catch { self.error = "保存失败，请重试" }
    }
  }
  private func boardLabel(_ board: SiteChart) -> String {
    let name = board.site.name ?? board.site.key
    return name == board.label ? name : name + " · " + board.label
  }
  private func choice(_ title: String, _ keys: [String], _ label: @escaping (String) -> String,
                      _ change: @escaping (String) -> Void) -> some View {
    var seen = Set<String>()
    let values = keys.filter { seen.insert($0).inserted }
    let name = Text(label(title)).font(.subheadline.weight(.medium)).fixedSize(horizontal: false, vertical: true)
    return Group {
      if values.count <= 1 {
        name.foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 44)
      } else {
        Menu {
          ForEach(values, id: \.self) { key in
            Button { change(key) } label: {
              if key == title { Label(label(key), systemImage: "checkmark") } else { Text(label(key)) }
            }
          }
        } label: {
          HStack(spacing: 5) {
            name
            Image(systemName: "chevron.down").font(.caption2.bold())
          }.padding(.horizontal, 8).padding(.vertical, 6)
            .foregroundStyle(NextTheme.tint(scheme)).frame(maxWidth: .infinity, minHeight: 44).contentShape(Capsule())
        }.buttonStyle(.plain).menuIndicator(.hidden).parkGlass(in: Capsule(), interactive: true)
      }
    }
  }
  private func sectionName(_ id: String) -> String { tr(id == "market" ? "市场排行榜" : "站点排行榜") }
  private func kindName(_ id: String) -> String { tr(["work":"作品榜","seller":"卖家榜","actress":"女优榜","genre":"分类榜"][id] ?? id) }
  private func categoryName(_ id: String) -> String {
    tr(["feed":"吃瓜","gallery":"三次元美图","illustration":"二次元美图","doujin":"本子","anime":"里番",
        "jav":"JAV","adult":"成人视频","shortvideo":"短视频","aiDrama":"AI短剧","recording":"录播",
        "live":"直播","asmr":"音声","novel":"小说","tavern":"酒馆","onlineGame":"在线游戏","game":"游戏资源","other":"创作社区"][id] ?? id)
  }
}

/// Offsets count received items, including hidden ones. Display positions
/// are instead assigned after deduplication and never used as request offsets.
private struct RankingFeed {
  struct Entry: Identifiable {
    let item: SiteWork
    let position: Int
    var id: String { item.id }
  }

  private(set) var entries: [Entry] = []
  private(set) var page = 1
  private(set) var offset = 0
  private(set) var cursor: String?
  private(set) var more = true
  private(set) var paused = false
  private var seen = Set<String>()
  private var ids = Set<String>()

  mutating func receive(_ result: SiteWorkPage, replacing: Bool) {
    if replacing { self = RankingFeed() }
    let previousCount = entries.count
    for item in result.items where ids.insert(item.id).inserted {
      entries.append(Entry(item: item, position: entries.count))
    }
    cursor = result.cursor
    let repeats = cursor.map { !seen.insert($0).inserted } ?? false
    let stalled = cursor == nil && previousCount == entries.count && result.receivedCount == 0
    more = result.hasNext && !repeats && !stalled
    // Hidden and duplicate-only pages may advance a cursor forever. Let
    // the user explicitly continue when a page produced no visible rows.
    paused = more && previousCount == entries.count
    offset += result.receivedCount
    page += 1
  }
}

@MainActor private struct ChartResults<Selectors: View>: View {
  @Environment(\.openURL) private var openURL
  let session: ProgressSession
  let library: SourceLibrary
  let chart: SiteChart
  let charts: [SiteChart]
  let catalog: [InstalledSite]
  let reloadCatalog: () -> Void
  let locale: String
  let incognito: Bool
  let tr: (String) -> String
  let settings: ChartSettings
  let saved: (ChartSettings) -> Void
  let back: () -> Void
  @ViewBuilder let selectors: () -> Selectors
  @State private var prompt = SitePrompt()
  @State private var definitions: [PluginOption]?
  @State private var values: [String: PluginOptionValue] = [:]
  @State private var feed = RankingFeed()
  @Environment(\.scenePhase) private var phase
  @Environment(\.privacyObscured) private var obscured
  @State private var pull: AsyncStream<Void>.Continuation?
  @State private var completedRevision: Int?
  @Environment(\.colorScheme) private var scheme
  @State private var candidates = [InstalledSite]()
  @State private var searchSites = [InstalledSite]()
  @State private var searchSiteError = false
  @State private var loading = true
  @State private var error: String?
  @State private var revision = 0
  @State private var replacing=false
  @State private var revealBlocked=false
  @State private var confirmReveal=false
  @State private var original: URL?
  @State private var failedExternal:URL?
  @State private var search: String?
  @State private var work: (id: String, preview: SiteWork?)?
  @State private var info: RankingFeed.Entry?
  @State private var filters = false
  @State private var configuring = false
  @State private var committing = false

  private var showsBoard: Bool {
    search == nil && work == nil && info == nil && original == nil &&
      !filters && !configuring && !confirmReveal
  }

  private func closeResult() {
    search = nil
    work = nil
  }

  var body: some View {
    ParkPush(isPresented: search != nil || work != nil, back: closeResult) {
      board
    } destination: {
      if let search {
        AggregateSearchPage(session: session, locale: locale, incognito: incognito, tr: tr, back: closeResult,
                            initialKeyword: search, category: chart.category, preferred: settings.searchSources?[chart.category])
      } else if let work {
        SiteDetails(session: session, library: library, site: chart.site, workId: work.id, preview: work.preview,
                    locale: locale, incognito: incognito, tr: tr, close: closeResult)
      }
    }.task(id: showsBoard ? revision : nil) {
      guard showsBoard, completedRevision != revision else { return }
      let ticket = revision
      loading = true; error = nil
      defer {
        if ticket == revision { finishPull() }
        if !Task.isCancelled, ticket == revision {
          loading = false
          completedRevision = ticket
        }
      }
      do {
        if definitions == nil {
          let defs = try await prompt.perform { try await session.chartOptions(library, chart: chart, confirmation: $0) }
          let resolved = settings.values(for: chart, definitions: defs)
          if settings.selected != chart.id || settings.options?[chart.id] != resolved {
            saved(try await session.rememberChart(chart, values: resolved))
          }
          try Task.checkCancellation()
          candidates = ProgressSession.chartDetailSites(catalog, chart: chart, charts: charts)
          definitions = defs; values = resolved
        }
        let reset = replacing
        let n = reset ? 1 : feed.page
        let start = reset ? 0 : feed.offset
        let token = reset ? nil : feed.cursor
        let result = try await prompt.perform {
          try await session.chartPage(library, chart: chart, page:n, offset:start, cursor:token, values: values, confirmation: $0,revealBlocked:revealBlocked)
        }
        try Task.checkCancellation()
        guard ticket == revision else { return }
        feed.receive(result, replacing: reset)
        replacing = false
      } catch { if !Task.isCancelled, ticket == revision { self.error = siteMessage(error) } }
    }.siteConfirmation(prompt, tr: tr)
    .alert(tr("内容已屏蔽"),isPresented:$confirmReveal){
      Button(tr("取消"),role:.cancel){};Button(tr("继续")){setReveal(true)}
    }
    .sheet(item: $info) { item in
      ChartInformation(session: session, library: library, chart: chart, row: item.item, rank: item.item.rankingPosition ?? item.position + 1, sites: candidates,
                       preferred: settings.detailSources?[chart.category], locale: locale,
                       incognito: incognito, tr: tr) { info = nil }
        .parkModalRoot()
    }
    .sheet(isPresented: Binding(get: { original != nil }, set: { if !$0 { original = nil } })) {
      if let original {
        RankedOriginalPage(url: original, site: chart.site, incognito: incognito, tr: tr) { self.original = nil }
      }
    }
    .sheet(isPresented: $filters) {
      let options = definitions ?? []
      let form = PluginFilterForm(localize: chart.localized, definitions: options, values: values, tr: tr) { next, _, _, _ in
        let state = try await session.rememberChart(chart, values: next)
        saved(state); values = next; resetFeed()
      }
      if options.count == 1, let choices = options.first?.values, choices.count <= 4 {
        form.parkCompactSheet()
      } else { form }
    }
    .sheet(isPresented: $configuring) {
      ErokoSheet(title: tr("排行榜配置"), closeTitle: tr("关闭"), close: { configuring = false }, actions: { EmptyView() }) {
        List {
          Section(tr("详情站点")) {
            Menu {
                Button(tr("源站优先")) { configure(detail: "") }
                ForEach(candidates) { site in Button(site.name ?? site.key) { configure(detail: site.key) } }
            } label: { settingLabel(candidates.first { $0.key == settings.detailSources?[chart.category] }?.name ?? tr("源站优先"), icon: "doc.text.fill") }
              .buttonStyle(.plain).menuIndicator(.hidden).parkListRow()
              .accessibilityIdentifier("chart-detail-source")
          }
          Section(tr("搜索站点")) {
            if searchSiteError { Text(tr("站点加载失败，请重试")).foregroundStyle(.secondary) }
            let chosen = settings.searchSources?[chart.category]
            Menu {
                Button(tr("全部")) { configure(search: "") }
                Button(tr("域首选项")) { configure(search: "preferred") }
                ForEach(searchSites) { site in Button(site.name ?? site.key) { configure(search: site.key) } }
            } label: { settingLabel(searchSites.first { $0.key == chosen }?.name ?? tr(chosen == "preferred" ? "域首选项" : "全部"), icon: "magnifyingglass") }
              .buttonStyle(.plain).menuIndicator(.hidden).parkListRow()
              .accessibilityIdentifier("chart-search-source")
          }
          if let error { Text(tr(error)) }
        }.parkInsetList()
      }.parkCompactSheet().disabled(committing).interactiveDismissDisabled(committing)
       .task {
         do {
           let options = try await session.searchScope(library, category: chart.category)
           try Task.checkCancellation()
           searchSiteError = false
           searchSites = options.sites
         } catch { if !Task.isCancelled { searchSiteError = true } }
       }
    }
  }

  private var board: some View {
    VStack(spacing: 0) {
      HStack(spacing: 8) {
        ParkBack(tr("返回"), action: back)
        Text(tr("排行榜")).font(.headline).accessibilityAddTraits(.isHeader)
        Spacer(minLength: 0)
        if let definitions, !definitions.isEmpty {
          Button { filters = true } label: { ParkControlIcon(symbol: "line.3.horizontal.decrease") }
            .parkRoundButton().accessibilityLabel(tr("筛选")).accessibilityIdentifier("chart-filters")
        }
        Button(action: refresh) { ParkControlIcon(symbol: "arrow.clockwise") }
          .parkRoundButton().disabled(loading || committing).accessibilityLabel(tr("刷新"))
          .accessibilityIdentifier("chart-refresh-current")
        Menu {
          Button { configuring = true } label: { Label(tr("排行榜配置"), systemImage: "gearshape") }
            .accessibilityIdentifier("chart-settings")
          Button {
            if revealBlocked { setReveal(false) } else { confirmReveal = true }
          } label: {
            Label(tr(revealBlocked ? "隐藏已屏蔽内容" : "显示已屏蔽内容"), systemImage: revealBlocked ? "eye.slash" : "eye")
          }.disabled(committing).accessibilityIdentifier("chart-reveal-this-board")
        } label: { ParkControlIcon(symbol: "ellipsis") }
          .parkRoundButton().accessibilityLabel(tr("更多")).accessibilityIdentifier("chart-more")
      }.parkHeader()
      ScrollView {
        LazyVStack(spacing: 12) {
          selectors()
          BundledSiteUpdateButton(session: session, library: library, key: chart.site.key, tr: tr) {
            reloadCatalog()
          }
          if !feed.entries.isEmpty {
            ErokoHeading(title: kindName, icon: "chart.bar", count: feed.entries.count)
          }
          ForEach(feed.entries) { item in
            entry(item)
          }
          if let error {
            SiteAccessIssue(session: session, library: library, site: chart.site, locale: locale, tr: tr,
                            message: error, retry: { revision += 1 })
          } else if loading {
            ProgressView(tr("加载中…")).frame(maxWidth: .infinity, minHeight: 120)
          } else if feed.more {
            ParkAutoLoadFooter(hasNext: true, loading: loading,
                               paused: feed.paused || !canLoad, error: nil,
                               totalLoaded: feed.entries.count, tr: tr) {
              guard canLoad, feed.more, error == nil, completedRevision == revision else { return }
              loading = true
              revision += 1
            }
          } else if feed.entries.isEmpty { ParkEmptyState(icon: "chart.bar.fill", title: tr("暂无内容")) }
        }.erokoColumn()
      }.parkScroll().refreshable { await pullToRefresh() }
    }
    .libraryShortcuts(tr: tr, refresh: canLoad ? { refresh() } : nil)
    .onDisappear { finishPull() }
  }

  private var canLoad: Bool { showsBoard && !loading && !committing && phase == .active && !obscured }

  private func refresh() {
    guard canLoad else { return }
    replacing = true
    loading = true
    revision += 1
  }

  private func pullToRefresh() async {
    guard canLoad, pull == nil else { return }
    let (stream, continuation) = AsyncStream<Void>.makeStream()
    pull = continuation
    refresh()
    for await _ in stream { break }
  }

  private func finishPull() {
    pull?.finish()
    pull = nil
  }

  private func settingLabel(_ text: String, icon: String) -> some View {
    HStack(spacing: 12) {
      ParkGlyph(name: icon, tint: icon == "magnifyingglass" ? ParkTone.ocean : ParkTone.tangerine)
      Text(text).foregroundStyle(.primary).multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
      Spacer()
      Image(systemName: "chevron.up.chevron.down").font(.footnote.weight(.bold)).foregroundStyle(NextTheme.tint(scheme))
    }.frame(minHeight: 44).contentShape(Rectangle())
  }

  /// The cover and title share the primary action. Keep secondary actions
  /// separate, below the summary when large text needs the available width.
  @Environment(\.dynamicTypeSize) private var typeSize

  private struct RowAction: Identifiable {
    let id: String
    let title: String
    let symbol: String
    let run: () -> Void
  }

  private func actions(for item: RankingFeed.Entry) -> [RowAction] {
    let row = item.item
    var actions: [RowAction] = []
    if chart.kind == "work", !candidates.isEmpty {
      actions.append(RowAction(id: "chart-detail", title: tr("详情"), symbol: "doc.text") { info = item })
    }
    if let own = chart.workID(for: row) {
      // Keep the direct original work available if another detail provider is selected.
      if actions.isEmpty || settings.detailSources?[chart.category].map({ $0 != chart.site.key }) == true {
        actions.append(RowAction(id: "chart-open", title: tr("打开"), symbol: "arrow.right.circle") {
          work = (own, row.isListingPost && own == row.id ? row : nil)
        })
      }
    } else if chart.kind != "seller" {
      actions.append(RowAction(id: "chart-search", title: tr("搜索"), symbol: "magnifyingglass") {
        search = row.rankingKeyword
      })
    }
    if let url = row.rankingLink {
      let embedded = chart.owns(url)
      actions.append(RowAction(id: "chart-original", title: tr(embedded ? "打开原站" : "在浏览器中打开"),
                               symbol: embedded ? "globe" : "safari") {
        if embedded { original = url }
        else {
          failedExternal = nil
          openURL(url) { ok in if !ok { failedExternal = url } }
        }
      })
    }
    return actions
  }

  private func entry(_ item: RankingFeed.Entry) -> some View {
    let actions = actions(for: item)
    let largeText = typeSize >= .xxLarge
    let rowLayout = largeText ? AnyLayout(VStackLayout(alignment: .trailing, spacing: 4)) : AnyLayout(HStackLayout(spacing: 4))
    let actionLayout = largeText ? AnyLayout(HStackLayout(spacing: 8)) : AnyLayout(VStackLayout(spacing: 2))
    let summary = ChartRowSummary(session: session, chart: chart, row: item.item,
                                  rank: item.item.rankingPosition ?? item.position + 1, tr: tr)
    return VStack(alignment: .leading, spacing: 8) {
      rowLayout {
        if let primary = actions.first {
          Button(action: primary.run) { summary }
            .buttonStyle(.plain).accessibilityHint(primary.title)
            .accessibilityIdentifier("chart-entry-" + String(item.position))
        } else { summary }
        if actions.count > 1 {
          actionLayout {
            ForEach(actions.dropFirst()) { action in
              Button(action: action.run) {
                Image(systemName: action.symbol).font(.body.weight(.medium))
                  .frame(width: 44, height: 44).contentShape(Rectangle())
              }.buttonStyle(.plain).foregroundStyle(NextTheme.tint(scheme))
                .accessibilityLabel(action.title).accessibilityIdentifier(action.id)
            }
          }
        }
      }
      if let failedExternal, failedExternal == item.item.rankingLink {
        Text(tr("无法打开原站，请稍后重试")).font(.callout).foregroundStyle(.secondary)
      }
    }.erokoPanel(12)
  }

  private func resetFeed() {
    finishPull()
    feed = RankingFeed()
    replacing = true
    revision += 1
  }

  private func setReveal(_ value: Bool) {
    revealBlocked = value
    resetFeed()
  }

  private var kindName: String {
    tr(["work": "作品榜", "seller": "卖家榜", "actress": "女优榜", "genre": "分类榜"][chart.kind] ?? "排行榜")
  }

  private func configure(search: String? = nil, detail: String? = nil) {
    guard !committing else { return }
    committing = true
    Task {
      defer { committing = false }
      do {
        saved(try await session.rememberChart(chart, searchSite: search, detailSite: detail))
        configuring = false
      } catch { self.error = "保存失败，请重试" }
    }
  }
}

@MainActor private struct ChartRowSummary: View {
  let session: ProgressSession
  let chart: SiteChart
  let row: SiteWork
  let rank: Int
  let tr: (String) -> String
  @Environment(\.dynamicTypeSize) private var typeSize
  @Environment(\.colorScheme) private var scheme

  private var aspect: CGFloat {
    if chart.kind == "actress" || chart.kind == "seller" { return 1 }
    if let ratio = row.coverAspect { return ParkAspect.clamped(ratio) }
    if chart.category == "jav" { return 1.12 }
    return ParkAspect.itemAspect(for: row, mediaType: chart.site.mediaType, category: chart.category)
  }

  private var tint: Color {
    switch rank {
    case 1: Color(parkRGB: 0xAC5D05)
    case 2: ParkTone.slate
    case 3: Color(parkRGB: 0xA54A26)
    default: NextTheme.tint(scheme)
    }
  }

  var body: some View {
    let stacked = typeSize.isAccessibilitySize
    let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
                         : AnyLayout(HStackLayout(alignment: .center, spacing: 12))
    layout {
      if let cover = row.cover?.trimmingCharacters(in: .whitespacesAndNewlines), !cover.isEmpty {
        ParkCoverImage(session: session, source: chart.site.key, address: cover, aspect: aspect,
                       placeholder: "photo", coverBlurred: row.coverBlurred == true, maxDecodeSize: 540,
                       cornerRadius: 13)
          .containerRelativeFrame(.horizontal) { width, _ in
            if stacked { return min(240, width * 0.55) }
            return min(136, max(72, 104 * aspect), width * 0.30)
          }
      }
      VStack(alignment: .leading, spacing: 6) {
        HStack(spacing: 7) {
          HStack(spacing: 4) {
            if (1...3).contains(rank) { Image(systemName: "trophy.fill").font(.caption2) }
            Text(String(rank)).font(.system(.subheadline, design: .rounded, weight: .bold)).monospacedDigit()
          }.padding(.horizontal, 8).padding(.vertical, 4)
            .foregroundStyle(rank <= 3 ? Color.white : tint)
            .background(rank <= 3 ? tint : tint.opacity(0.12), in: Capsule())
            .accessibilityLabel(tr("第 {rank} 名").replacingOccurrences(of: "{rank}", with: String(rank)))
            .fixedSize()
          if chart.kind == "work", row.rankingKeyword != row.title, row.rankingKeyword != row.subtitle,
             row.rankingKeyword.count <= 20, !stacked {
            ViewThatFits(in: .horizontal) {
              Text(verbatim: row.rankingKeyword).font(.caption.monospaced().weight(.medium))
                .foregroundStyle(.secondary).fixedSize()
              Color.clear.frame(width: 0, height: 0)
            }
          }
        }
        Text(verbatim: row.title).font(.headline).lineLimit(stacked ? nil : 3)
          .fixedSize(horizontal: false, vertical: true)
        if let subtitle = row.subtitle, !subtitle.isEmpty, subtitle != row.title {
          Text(verbatim: subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(stacked ? nil : 2)
        }
        if let count = row.rankingWorkCount {
          Text(tr("作品数：{count}").replacingOccurrences(of: "{count}", with: String(count)))
            .font(.footnote).foregroundStyle(.secondary)
        }
        if let text = row.description, !text.isEmpty, text != row.subtitle, text != row.title {
          Text(verbatim: text).font(.footnote).foregroundStyle(.secondary).lineLimit(stacked ? nil : 2)
        }
      }.frame(maxWidth: .infinity, alignment: .leading)
    }
    .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
    .multilineTextAlignment(.leading).contentShape(Rectangle())
    .accessibilityElement(children: .combine)
  }
}

private extension View {
  @ViewBuilder func filterKeyboard(signed: Bool) -> some View {
    #if os(iOS)
    keyboardType(signed ? .numbersAndPunctuation : .decimalPad)
    #else
    self
    #endif
  }
}

/// The keyboard may use a localized separator. Keep submitted limits in
/// the same decimal format as the shared validator and saved presets.
private struct FilterNumberDraft {
  static func normalized(_ input: String, locale: Locale = .current) -> String {
    let separator = locale.decimalSeparator ?? "."
    return input.trimmingCharacters(in: .whitespacesAndNewlines)
      .replacingOccurrences(of: separator, with: ".")
      .map { character -> String in
        if character.isNumber, let digit = character.wholeNumberValue, (0...9).contains(digit) { return String(digit) }
        return String(character)
      }.joined()
  }

  static func issue(_ dimension: String, fields: [String: String], rule: SiteCommonRule) -> String? {
    let rules = [dimension: rule]
    for bound in ["min", "max"] where rule.range.contains(bound) {
      guard let input = fields[bound], !input.isEmpty else { continue }
      guard let value = try? SiteCommonRule.number(input) else { return "请输入有效的数字" }
      if dimension != "score" && value < 0 { return "请输入有效的非负数" }
      if (try? SiteCommonRule.validated([dimension: [bound: input]], rules: rules)) == nil {
        return "请输入有效的整数"
      }
    }
    if let low = fields["min"].flatMap({ try? SiteCommonRule.number($0) }),
       let high = fields["max"].flatMap({ try? SiteCommonRule.number($0) }), low > high {
      return "最小值不能大于最大值"
    }
    return nil
  }
}

@MainActor struct PluginFilterForm: View {
  let localize: (String) -> String
  let definitions: [PluginOption]
  @State var values: [String: PluginOptionValue]
  let tr: (String) -> String
  var resetValues: [String: PluginOptionValue]? = nil
  var query: ((PluginOption, [String: PluginOptionValue]) -> SiteFilterQuery?)? = nil
  var load: ((SiteFilterQuery) async throws -> [PluginOption.Choice])? = nil
  var commonRules: [String: SiteCommonRule] = [:]
  var sharedDimensions: Set<String> = []
  @State var limits: [String: [String: String]] = [:]
  var allowsDates = false
  @State var dates: ClosedRange<Date>? = nil
  @State var remember: Bool? = nil
  let apply: ([String: PluginOptionValue], [String: [String: String]], ClosedRange<Date>?, Bool?) async throws -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var active: String?
  @State private var choices: [SiteFilterQuery: [PluginOption.Choice]] = [:]
  @State private var expiry: [SiteFilterQuery: Date] = [:]
  @State private var busy = false
  @State private var problem: String?
  private let labels = ["pages": "页数", "likes": "点赞数", "duration": "时长", "score": "评分", "favorites": "收藏数"]

  private func change(_ option: PluginOption, _ value: PluginOptionValue) {
    guard values[option.key] != value else { return }
    SiteBrowseOptions.reset([option.key], in: definitions, values: &values)
    values[option.key] = value
  }

  private func pick(_ option: PluginOption, _ choice: PluginOption.Choice, remote: Bool) -> some View {
    let selected = values[option.key]
    let members: [PluginOptionValue] = { if case .list(let group) = selected { return group }; return [] }()
    return Button {
      if option.type == "multi" {
        change(option, .list(members.contains(choice.value) ? members.filter { $0 != choice.value } : members + [choice.value]))
      } else { change(option, choice.value) }
    } label: {
      HStack {
        let on = selected == choice.value || members.contains(choice.value)
        Text(remote ? choice.label : localize(choice.label)).foregroundStyle(.primary).multilineTextAlignment(.leading)
        Spacer()
        Image(systemName: on ? "checkmark.circle.fill" : "circle")
          .font(.title3).foregroundStyle(on ? Color.accentColor : Color.secondary.opacity(0.4))
      }.frame(minHeight: 44).contentShape(Rectangle())
    }.buttonStyle(.plain).parkListRow().accessibilityAddTraits(selected == choice.value || members.contains(choice.value) ? .isSelected : [])
  }

  @ViewBuilder private func commonFields(_ dimensions: [String]) -> some View {
    ForEach(dimensions, id: \.self) { dimension in
      if let rule = commonRules[dimension], let label = labels[dimension] {
        VStack(alignment: .leading, spacing: 6) {
          Text(tr(label)).font(.headline)
          ForEach(["min", "max"].filter(rule.range.contains), id: \.self) { key in
            let title = tr(key == "min" ? "最小值" : "最大值")
            LabeledContent(title) {
              TextField(tr("不限"), text: Binding(
                get: { limits[dimension]?[key] ?? "" },
                set: { limits[dimension, default: [:]][key] = $0 }))
                .filterKeyboard(signed: dimension == "score")
                .multilineTextAlignment(.trailing).accessibilityLabel(tr(label) + " · " + title)
            }.frame(minHeight: 44)
          }
          if !rule.sort.isEmpty {
            LabeledContent(tr("排序")) {
              Picker(tr("排序"), selection: Binding(get: { limits[dimension]?["order"] ?? "" }, set: { order in
                if !order.isEmpty {
                  for other in SiteCommonRule.dimensions where other != dimension { limits[other]?["order"] = nil }
                }
                limits[dimension, default: [:]]["order"] = order
              })) {
                Text(tr("不限")).tag("")
                if rule.sort.contains("asc") { Text(tr("升序")).tag("asc") }
                if rule.sort.contains("desc") { Text(tr("降序")).tag("desc") }
              }
              .pickerStyle(.menu).labelsHidden()
            }.frame(minHeight: 44)
          }
        }
      }
    }
  }

  var body: some View {
    ErokoSheet(title: tr("筛选"), closeTitle: tr("取消"), close: { dismiss() },
               closeID: "filter-close", actions: { EmptyView() }) {
      filterContent
    }.disabled(busy).interactiveDismissDisabled(busy)
  }

  private func submit() {
    guard !busy else { return }
    problem = nil
    var next = values
    for option in definitions where option.type == "number" {
      guard case .text(let text) = next[option.key] else { continue }
      let input = FilterNumberDraft.normalized(text)
      if input.isEmpty { next[option.key] = option.defaultValue; continue }
      let field = localize(option.label ?? option.key) + " · "
      guard let number = try? SiteCommonRule.number(input) else {
        problem = field + tr("请输入有效的数字"); return
      }
      if let min = option.min, number < min {
        problem = field + tr("最小值") + " " + min.formatted(); return
      }
      if let max = option.max, number > max {
        problem = field + tr("最大值") + " " + max.formatted(); return
      }
      next[option.key] = .number(number)
    }
    var boundaries = limits
    for dimension in SiteCommonRule.dimensions {
      guard let rule = commonRules[dimension], var fields = limits[dimension] else { continue }
      for key in rule.range {
        if let value = fields[key] { fields[key] = FilterNumberDraft.normalized(value) }
      }
      if let issue = FilterNumberDraft.issue(dimension, fields: fields, rule: rule) {
        problem = tr(labels[dimension] ?? dimension) + " · " + tr(issue)
        return
      }
      boundaries[dimension] = fields
    }
    guard (try? SiteCommonRule.validated(boundaries, rules: commonRules)) != nil else {
      problem = tr("排序") + " · " + tr("请求参数无效"); return
    }
    busy = true
    Task {
      defer { busy = false }
      do { try await apply(next, boundaries, dates, remember); dismiss() }
      catch { problem = tr("保存失败，请重试") }
    }
  }

  private var filterContent: some View {
    VStack(spacing: 0) {
      List {
        if allowsDates {
          if let dates {
            DatePicker(tr("开始日期"), selection: Binding(get: { dates.lowerBound }, set: {
              self.dates = Calendar(identifier: .gregorian).startOfDay(for: $0)...dates.upperBound
            }), in: ...dates.upperBound, displayedComponents: .date)
            DatePicker(tr("结束日期"), selection: Binding(get: { dates.upperBound }, set: {
              self.dates = dates.lowerBound...Calendar(identifier: .gregorian).startOfDay(for: $0)
            }), in: dates.lowerBound..., displayedComponents: .date)
            Button { self.dates = nil } label: { Label(tr("清除日期"), systemImage: "calendar.badge.minus") }
          } else {
            Button {
              let today = Calendar(identifier: .gregorian).startOfDay(for: Date())
              dates = today...today
            } label: { Label(tr("日期范围"), systemImage: "calendar") }
          }
        }
        ForEach(definitions) { option in
          let label = localize(option.label ?? option.key)
          Section {
            if option.dynamic == true, let query, let load {
              let request = query(option, values)
              Button { active = active == option.key ? nil : option.key } label: {
                HStack {
                  Image(systemName: "line.3.horizontal.decrease.circle").foregroundStyle(Color.accentColor)
                  Text(label).font(.body).multilineTextAlignment(.leading)
                  Spacer()
                  Image(systemName: active == option.key ? "chevron.up" : "chevron.down").font(.caption.bold()).foregroundStyle(.secondary)
                }.frame(minHeight: 44).contentShape(Rectangle())
              }.buttonStyle(.plain).parkListRow().disabled(request == nil)
              if active == option.key, let request {
                RemoteFilterChoices(load: {
                  if let cached = choices[request], let end = expiry[request], end > Date() { return cached }
                  let rows = try await load(request)
                  try Task.checkCancellation()
                  choices[request] = rows
                  expiry[request] = Date().addingTimeInterval(120)
                  return rows
                }, tr: tr) { row in pick(option, row, remote: true) }.id(request)
              }
            } else if let options = option.values, !options.isEmpty {
              ForEach(options, id: \.value) { pick(option, $0, remote: false) }
            } else if option.type == "switch" {
              Toggle(label, isOn: Binding(get: { values[option.key] == .flag(true) }, set: { change(option, .flag($0)) }))
            } else if option.type != "select" && option.type != "multi" {
              let text = Binding<String>(get: {
                switch values[option.key] {
                case .text(let s): return s
                case .number(let n): return NSDecimalNumber(decimal: n).stringValue
                default: return ""
                }
              }, set: { change(option, .text($0)) })
              if option.type == "password" || option.secret == true { SecureField(label, text: text) }
              else if option.type == "number" {
                TextField(label, text: text).filterKeyboard(signed: (option.min ?? 0) < 0 || option.min == nil)
              } else { TextField(label, text: text) }
            }
          } header: {
            if option.dynamic != true && option.type != "switch" { Text(label).font(.subheadline.bold()).textCase(nil) }
          }
        }
        let dimensions = SiteCommonRule.dimensions.filter { commonRules[$0] != nil }
        commonFields(dimensions.filter { !sharedDimensions.contains($0) })
        let shared = dimensions.filter(sharedDimensions.contains)
        if !shared.isEmpty { Section(header: Text(tr("通用筛选"))) { commonFields(shared) } }
        if remember != nil {
          Toggle(tr("记住筛选项"), isOn: Binding(get: { remember == true }, set: { remember = $0 }))
        }
      }.parkInsetList()
      if let problem {
        Label(problem, systemImage: "exclamationmark.circle")
          .font(.footnote).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
          .padding(.horizontal, ParkGap.page).accessibilityIdentifier("filter-validation")
      }
      ParkAdaptiveActions {
        Button {
          active = nil
          values = resetValues ?? SiteBrowseOptions.defaults(definitions)
          dates = nil
          limits = [:]
          if remember != nil { remember = false }
          problem = nil
        } label: {
          Label(tr("重置"), systemImage: "arrow.counterclockwise").frame(maxWidth: .infinity)
        }.parkSecondary().controlSize(.large)
        Button {
          submit()
        } label: {
          Label(tr("应用"), systemImage: "checkmark").frame(maxWidth: .infinity)
            .opacity(busy ? 0 : 1).overlay { if busy { ProgressView() } }
        }.parkPrimary().accessibilityIdentifier("filter-apply")
      }.padding(.horizontal, ParkGap.page).padding(.vertical, 12)
    }
  }
}

@MainActor private struct RemoteFilterChoices<Choice: View>: View {
  let load: () async throws -> [PluginOption.Choice]
  let tr: (String) -> String
  @ViewBuilder let choice: (PluginOption.Choice) -> Choice
  @State private var rows: [PluginOption.Choice]?
  @State private var failed = false
  @State private var attempt = 0

  var body: some View {
    Group {
      if let rows {
        if rows.isEmpty { Text(tr("暂无内容")) }
        ForEach(rows, id: \.value) { choice($0) }
      } else if failed { Button(tr("重试")) { attempt += 1 } }
      else { ProgressView() }
    }.task(id: attempt) {
      failed = false
      do {
        let found = try await load()
        try Task.checkCancellation()
        rows = found
      } catch { if !Task.isCancelled { failed = true } }
    }
  }
}

@MainActor private struct ChartInformation: View {
  let session: ProgressSession
  let library: SourceLibrary
  let chart: SiteChart
  let row: SiteWork
  let rank: Int
  let sites: [InstalledSite]
  let preferred: String?
  let locale: String
  let incognito: Bool
  let tr: (String) -> String
  let back: () -> Void
  @State private var prompt = SitePrompt()
  @State private var choice: String?
  @State private var references = [ChartReference]()
  @State private var works = [SiteWork]()
  @State private var detail: ChartReference?
  @State private var work: String?
  @State private var selectedID: String?
  @State private var automatic = false
  @State private var loading = true
  @State private var error: String?
  @State private var attempt = 0

  private var ordered: [InstalledSite] {
    sites.filter { $0.key == chart.site.key } + sites.filter { $0.key != chart.site.key }
  }
  private var site: InstalledSite? {
    ordered.first { $0.key == choice } ?? ordered.first { $0.key == preferred } ?? ordered.first
  }
  private func closeDetail() {
    if automatic { back() }
    else { selectedID = nil; detail = nil; work = nil }
  }

  var body: some View {
    Group {
      if let work, let site {
        SiteDetails(session: session, library: library, site: site, workId: work,
                    preview: site.key == chart.site.key && row.isListingPost && row.id == work ? row : works.first { $0.id == work }, locale: locale, incognito: incognito, tr: tr, close: closeDetail)
      } else {
        VStack(spacing: 0) {
          HStack(spacing: 8) {
            ParkBack(tr("返回"), action: detail != nil || selectedID != nil ? closeDetail : back)
            Text(tr("详情")).font(.headline)
            Spacer(minLength: 0)
            if let site {
              Menu {
                ForEach(ordered) { other in
                  Button { switchSite(other) } label: {
                    if other.key == site.key { Label(other.name ?? other.key, systemImage: "checkmark") }
                    else { Text(other.name ?? other.key) }
                  }
                }
              } label: {
                HStack(spacing: 6) {
                  ParkSiteAvatar(key: site.key, name: site.name ?? site.key, brandColor: site.brandColor, size: 26)
                  Text(site.name ?? site.key).font(.subheadline.weight(.medium)).lineLimit(1)
                  if sites.count > 1 { Image(systemName: "chevron.down").font(.caption.bold()) }
                }.padding(.horizontal, 12).frame(minHeight: 44).contentShape(Capsule())
              }.buttonStyle(.plain).menuIndicator(.hidden).parkFilterPill(active: false)
                .disabled(sites.count < 2 || loading).accessibilityLabel(tr("详情站点") + " " + (site.name ?? site.key))
            }
          }.parkHeader()
          ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
              if let detail, let site {
                ReferenceContent(session: session, library: library, site: site, item: detail, domain: chart.category,
                                 locale: locale, incognito: incognito, tr: tr, board: chart.label, rank: rank,
                                 listing: site.key == chart.site.key && detail.id == row.id ? row : nil)
                  .id([site.key, detail.id])
              } else {
                HStack(spacing: 12) {
                  if let cover = row.cover, !cover.isEmpty {
                    ParkCoverImage(session: session, source: chart.site.key, address: cover, aspect: 1.4,
                                   placeholder: "photo", coverBlurred: row.coverBlurred == true, maxDecodeSize: 360)
                      .frame(width: 104)
                  }
                  ReferenceHeading(title: row.title, subtitle: row.subtitle, board: chart.label, rank: rank, tr: tr)
                }.erokoPanel()
                if let error, let site {
                  SiteAccessIssue(session: session, library: library, site: site, locale: locale, tr: tr,
                                  message: error, retry: { attempt += 1 })
                } else if loading {
                  ProgressView(tr("加载中…")).frame(maxWidth: .infinity, minHeight: 160)
                } else if references.isEmpty && works.isEmpty {
                  ParkEmptyState(icon: "doc.text.magnifyingglass", title: tr("未找到作品资料"))
                } else {
                  ErokoHeading(title: tr("选择作品"), icon: "text.magnifyingglass", count: works.count + references.count)
                  ForEach(references) { item in
                    match(item.title, subtitle: item.code, cover: item.cover?.absoluteString ?? item.previews.first?.thumbnail.absoluteString) {
                      automatic = false
                      selectedID = item.id
                      attempt += 1
                    }
                  }
                  ForEach(works) { item in
                    match(item.title, subtitle: item.subtitle, cover: item.cover) { automatic = false; work = item.id }
                  }
                }
              }
            }.erokoColumn()
          }.parkScroll()
        }.nextCanvas()
      }
    }.task(id: attempt) {
      guard let site else { loading = false; return }
      loading = true; error = nil
      defer { if !Task.isCancelled { loading = false } }
      do {
        if site.key == chart.site.key, let own = chart.workID(for: row) { automatic = true; work = own; return }
        if site.metadataDetail && (site.metadataSearch || site.key == chart.site.key) {
          if selectedID == nil && site.key == chart.site.key { selectedID = row.id; automatic = true }
          if selectedID == nil {
            let found = try await prompt.perform { try await session.chartReferences(library, site: site, chart: chart, row: row, confirmation: $0) }
            try Task.checkCancellation();guard self.site?.key==site.key else{return};references=found
            let exact = references.filter { $0.matches(row) }
            if exact.count == 1 { selectedID = exact[0].id; automatic = true }
          }
          if let selectedID {
            let found = try await prompt.perform { try await session.chartReference(library, site: site, chart: chart, row: row, referenceID: selectedID, confirmation: $0) }
            try Task.checkCancellation();guard self.site?.key==site.key && self.selectedID==selectedID else{return};detail=found
          }
        } else if site.search == true && site.detail {
          let found = try await prompt.perform {
            try await session.sitePage(library, site: site, keyword: row.rankingKeyword, page: 1, cursor: nil, confirmation: $0).items
          }
          try Task.checkCancellation();guard self.site?.key==site.key else{return};works=found
          let exact = works.filter { $0.matchesChartWork(row) }
          if exact.count == 1 { automatic = true; work = exact[0].id }
        }
        try Task.checkCancellation()
        if works.isEmpty && references.isEmpty && detail == nil && work == nil,
           !ordered.contains(where: { $0.key == preferred }), let index = ordered.firstIndex(where: { $0.key == site.key }),
           index + 1 < ordered.count { switchSite(ordered[index + 1]) }
      } catch { if !Task.isCancelled { self.error = siteMessage(error) } }
    }.siteConfirmation(prompt, tr: tr)
  }

  private func match(_ title: String, subtitle: String?, cover: String?, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      HStack(spacing: 12) {
        if let cover, !cover.isEmpty, let site {
          ParkCoverImage(session: session, source: site.key, address: cover, maxDecodeSize: 180).frame(width: 52)
        } else { ParkGlyph(name: "doc.text", tint: ParkTone.iris) }
        VStack(alignment: .leading, spacing: 5) {
          Text(title).font(.headline).lineLimit(3)
          if let subtitle, !subtitle.isEmpty { Text(subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(2) }
        }.frame(maxWidth: .infinity, alignment: .leading)
        Image(systemName: "chevron.forward").font(.caption.bold()).foregroundStyle(.secondary)
      }.multilineTextAlignment(.leading).erokoPanel(14).contentShape(Rectangle())
    }.buttonStyle(.plain)
  }

  private func switchSite(_ next: InstalledSite) {
    loading = true; error = nil
    choice = next.key; works = []; references = []; detail = nil; work = nil; selectedID = nil;automatic=false;attempt += 1
  }
}

@MainActor struct RankedOriginalPage: View {
  let url: URL
  let site: InstalledSite
  let incognito: Bool
  let tr: (String) -> String
  let back: () -> Void
  @Environment(\.openURL) private var openURL
  @State private var navigation = OriginalNavigation()
  @State private var ready = false
  @State private var failed = false
  @State private var externalFailure = false
  @State private var attempt = 0

  private func refresh() {
    externalFailure = false
    if ready, !failed, let page = navigation.page {
      page.reload()
    } else {
      navigation.reset()
      failed = false
      ready = false
      attempt += 1
    }
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 10) {
        ParkSiteAvatar(key: site.key, name: site.name ?? site.key, brandColor: site.brandColor, size: 36)
        VStack(alignment: .leading, spacing: 2) {
          Text(site.name ?? site.key).font(.headline).lineLimit(1)
          Label(navigation.host ?? url.host ?? site.key, systemImage: incognito ? "eye.slash" : "globe")
            .font(.caption).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading)
        Button(action: back) { ParkControlIcon(symbol: "xmark") }
          .parkRoundButton().accessibilityLabel(tr("关闭")).accessibilityIdentifier("original-close")
          .parkEdgeBack {
            if navigation.back { navigation.page?.goBack() } else { back() }
          }
      }.parkHeader()
      if !ready && !failed { ProgressView().progressViewStyle(.linear).tint(NextTheme.accent) }
      ZStack {
        IsolatedSitePage(policy: .confirmation(url), originalSite: incognito ? nil : site.key,
                         navigation: navigation, ready: $ready, failed: $failed)
          .id(attempt).opacity(failed || (!ready && navigation.page == nil) ? 0 : 1)
        if failed {
          ParkEmptyState(icon: "wifi.exclamationmark", title: tr("站点加载失败，请重试"),
                         detail: url.host, actionTitle: tr("重试"), action: refresh)
        } else if !ready {
          ProgressView(tr("加载中…")).padding(20).parkGlass(radius: 20).allowsHitTesting(false)
        }
      }.frame(maxWidth: .infinity, maxHeight: .infinity)
      if externalFailure { Text(tr("无法打开原站，请稍后重试")).font(.footnote).padding(.top, 6) }
      HStack {
        Button { navigation.page?.goBack() } label: { ParkControlIcon(symbol: "chevron.backward") }
          .disabled(!navigation.back).accessibilityLabel(tr("上一页"))
        Button { navigation.page?.goForward() } label: { ParkControlIcon(symbol: "chevron.forward") }
          .disabled(!navigation.forward).accessibilityLabel(tr("下一页"))
        Spacer()
        Button(action: refresh) { ParkControlIcon(symbol: "arrow.clockwise") }
          .accessibilityLabel(tr("刷新")).accessibilityIdentifier("original-refresh")
        Button { openURL(url) { externalFailure = !$0 } } label: { ParkControlIcon(symbol: "safari") }
          .accessibilityLabel(tr("在浏览器中打开")).accessibilityIdentifier("original-external")
      }.erokoDock()
    }.nextCanvas()
  }
}
