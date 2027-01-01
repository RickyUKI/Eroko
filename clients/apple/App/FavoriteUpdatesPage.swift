import ParkCore
import SwiftUI

@MainActor @Observable private final class FavoriteUpdateModel {
  var data: FavoriteUpdates?
  var prefs: FavoritePreferences?
  var result: FavoriteCheck?
  var failed = false
  var failedCheck = false
  private(set) var busy = false
  private(set) var checking = false
  @ObservationIgnored private var job: Task<Void, Never>?
  @ObservationIgnored private var generation = UUID()

  func load(session: ProgressSession, category: Int64?) async {
    let token = UUID()
    generation = token
    failed = false
    failedCheck = false
    result = nil
    data = nil
    do {
      async let options = session.favoritePreferences()
      async let updates = session.favoriteUpdates(category: category)
      let (settings, rows) = try await (options, updates)
      guard !Task.isCancelled, token == generation else { return }
      prefs = settings
      data = rows
    } catch { if !Task.isCancelled && token == generation { failed = true } }
  }

  func run(check: Bool = false, _ action: @escaping @MainActor () async throws -> Void) {
    guard !busy else { return }
    failed = false
    failedCheck = false
    busy = true
    checking = check
    job = Task {
      defer { busy = false; checking = false; job = nil }
      do { try await action() }
      catch { if !Task.isCancelled { failed = true; failedCheck = check } }
    }
  }

  func cancel() { job?.cancel() }
}

@MainActor struct FavoriteUpdatesPage: View {
  let session: ProgressSession
  let locale: String
  let incognito: Bool
  let tr: (String) -> String
  let back: () -> Void
  @Environment(DownloadQueue.self) private var downloads
  @Environment(\.sizeCategory) private var size
  @State private var model = FavoriteUpdateModel()
  @State private var category: Int64?
  @State private var showFilters = false
  @State private var revision = 0
  @State private var loadedRevision: Int?
  @State private var entry: FavoriteUpdates.Entry?
  @State private var site: InstalledSite?

  init(session: ProgressSession, locale: String, incognito: Bool, tr: @escaping (String) -> String,
       back: @escaping () -> Void, category: Int64?) {
    self.session = session
    self.locale = locale
    self.incognito = incognito
    self.tr = tr
    self.back = back
    _category = State(initialValue: category)
  }

  private var showingDetail: Bool { entry != nil && site != nil && InstalledSources.library != nil }

  private func closeDetail() {
    entry = nil
    site = nil
  }

  var body: some View {
    ParkPush(isPresented: showingDetail, back: closeDetail) {
      updates
    } destination: {
      if let entry, let site, let library = InstalledSources.library {
        SiteDetails(session: session, library: library, site: site, workId: entry.id,
                    preview: nil, locale: locale, incognito: incognito, tr: tr, close: closeDetail)
      }
    }
    .task(id: revision) { [revision] in
      guard loadedRevision != revision else { return }
      await model.load(session: session, category: category)
      if !Task.isCancelled { loadedRevision = revision }
    }
    .onChange(of: category) { revision += 1 }
    .onDisappear { model.cancel() }
    .sheet(isPresented: $showFilters) { filterSheet }
  }

  private var updates: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack {
        ParkBack(tr("返回"), action: back)
        Text(tr("书库更新")).font(.headline)
        Spacer()
        Button { showFilters = true } label: { ParkControlIcon(symbol: "slider.horizontal.3") }
          .parkRoundButton().disabled(model.prefs == nil || model.busy).accessibilityLabel(tr("筛选"))
      }.parkHeader()
      List {
        if let data = model.data {
          Section {
            Picker(selection: $category) {
              Text(tr("全部")).tag(nil as Int64?)
              ForEach(data.categories) { group in Text(group.name).tag(Optional(group.id)) }
            } label: {
              Label(tr("分类"), systemImage: "folder").foregroundStyle(.primary)
            }.parkSettingPicker().disabled(model.busy).parkListRow()
            if model.busy {
              HStack(spacing: ParkGap.m) {
                ProgressView()
                Text(tr(model.checking ? "正在检查更新…" : "加载中…"))
                Spacer(minLength: 0)
                Button { model.cancel() } label: {
                  Text(tr("取消")).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }.buttonStyle(.borderless).parkNeutralRow()
              }.parkListRow()
            } else {
              Button(action: check) {
                Label(tr(model.failedCheck ? "重试" : "检查更新"), systemImage: "arrow.clockwise")
              }.parkNeutralRow().parkListRow().accessibilityIdentifier("library-update-check")
            }
          }
          if !model.busy && model.failedCheck {
            Label(tr("操作失败，请重试"), systemImage: "exclamationmark.triangle")
              .foregroundStyle(.secondary).parkListRow()
          } else if data.items.isEmpty && !model.busy && !model.failed {
            ParkEmptyState(icon: "books.vertical.fill", title: model.result.map(status) ?? tr("暂无更新"))
              .listRowBackground(Color.clear).listRowInsets(EdgeInsets())
          }
          if !data.items.isEmpty {
            Section {
              ForEach(data.items, id: \.self) { item in updateRow(item) }
            } header: {
              if let result = model.result, !model.busy, !model.failed {
                Text(status(result)).textCase(nil)
              }
            }
          }
        } else if !model.failed { ProgressView().frame(maxWidth: .infinity, minHeight: 150) }
        if model.failed && !model.failedCheck {
          Button { revision += 1 } label: {
            Label(tr("重试"), systemImage: "arrow.clockwise")
          }.parkNeutralRow().parkListRow()
        }
      }.parkInsetList()
    }.nextCanvas()
  }

  private var filterSheet: some View {
    ErokoSheet(title: tr("筛选"), closeTitle: tr("关闭"), close: { showFilters = false }) {
      if model.busy { ProgressView() }
    } content: {
      Form {
        if let prefs = model.prefs {
              Toggle(tr("收藏时选择分类"), isOn: Binding(get: { prefs.askCategoryOnFavorite == true }, set: { enabled in
                run { try await session.askForFavoriteCategory(enabled) }
              }))
              let hours = prefs.libraryUpdateHours ?? 0
              Picker(tr("书库更新"), selection: Binding(get: { hours }, set: { value in
                run { try await session.setFavoriteInterval(value) }
              })) {
                ForEach(Array(Set([0, 6, 12, 24, 48, 168, hours])).sorted(), id: \.self) { item in
                  Text(item == 0 ? tr("关闭") : tr("每 {hours} 小时").replacingOccurrences(of: "{hours}", with: String(item))).tag(item)
                }
              }.parkSettingPicker().disabled(model.busy)
              ForEach(FavoriteFilter.allCases, id: \.self) { filter in
                Toggle(tr(label(filter)), isOn: Binding(get: { prefs.enabled(filter) }, set: { value in
                  run { try await session.setFavoriteFilter(filter, enabled: value) }
                })).disabled(model.busy)
              }
        }
        if model.failed { Label(tr("保存失败，请重试"), systemImage: "exclamationmark.circle") }
      }.formStyle(.grouped).parkListSpacing().disabled(model.busy)
    }
  }

  private func updateRow(_ row: FavoriteUpdates.Entry) -> some View {
    Button {
      model.run {
        guard let library = InstalledSources.library,
              let installed = try await session.sites(library).first(where: { $0.key == row.source && $0.detail })
        else { throw SiteReadError.malformed }
        try Task.checkCancellation()
        site = installed
        entry = row
      }
    } label: {
      HStack(spacing: 12) {
        ParkSiteAvatar(key: row.source, name: row.source, brandColor: nil, size: 34)
        VStack(alignment: .leading, spacing: 6) {
          Text(row.title).font(.body.weight(.semibold)).lineLimit(size.isAccessibilityCategory ? nil : 3)
          Text(row.label).font(.subheadline).foregroundStyle(.secondary)
        }.multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
        Spacer(minLength: 0)
        Image(systemName: "chevron.forward").font(.footnote.bold()).foregroundStyle(.secondary)
      }.frame(minHeight: 54).contentShape(Rectangle())
    }.buttonStyle(.plain).parkListRow(.large).disabled(model.busy)
  }

  private func check() {
    model.run(check: true) {
      guard let library = InstalledSources.library else { throw SiteReadError.malformed }
      let result = try await session.checkFavorites(library, category: category, force: true)
      if (result?.chapters ?? 0) > 0 { downloads.didEnqueue() }
      try Task.checkCancellation()
      let data = try await session.favoriteUpdates(category: category)
      try Task.checkCancellation()
      model.result = result
      model.data = data
    }
  }

  private func label(_ filter: FavoriteFilter) -> String {
    switch filter {
    case .updateOnlyMultiChapter: return "只检查多章节作品"
    case .updateSkipUnread: return "跳过有未读章节的作品"
    case .updateSkipNotStarted: return "跳过还没开始读的作品"
    case .autoDownloadNew: return "自动下载新章节"
    }
  }

  private func status(_ check: FavoriteCheck) -> String {
    if check.busy == true { return tr("正在检查书库更新") }
    let failures = check.failed ?? 0
    let suffix = failures == 0 ? "" : tr("（{value0} 部检查失败）").replacingOccurrences(of: "{value0}", with: String(failures))
    let chapters = check.chapters ?? 0
    if chapters == 0 { return tr("没有新章节{value0}").replacingOccurrences(of: "{value0}", with: suffix) }
    return tr("{value0} 部作品有 {value1} 个新章节").replacingOccurrences(of: "{value0}", with: String(check.updated ?? 0))
      .replacingOccurrences(of: "{value1}", with: String(chapters)) + suffix
  }

  private func run(_ action: @escaping @MainActor () async throws -> Void) {
    model.run {
      try await action()
      let prefs = try await session.favoritePreferences()
      try Task.checkCancellation()
      model.prefs = prefs
    }
  }
}
