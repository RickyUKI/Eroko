import ParkCore
import SwiftUI

import UIKit

/// Give the system paste control the same target as the adjacent menus. A
/// SwiftUI frame around PasteButton only enlarges its surrounding whitespace.
@MainActor private struct SearchPasteControl: UIViewRepresentable {
  let submit: (String) -> Void
  @Environment(\.isEnabled) private var enabled

  final class Coordinator: UIResponder {
    var submit: ((String) -> Void)?

    override func paste(itemProviders: [NSItemProvider]) {
      guard let item = itemProviders.first(where: { $0.canLoadObject(ofClass: NSString.self) }) else { return }
      item.loadObject(ofClass: NSString.self) { [weak self] value, _ in
        guard let text = value as? String else { return }
        Task { @MainActor in self?.submit?(text) }
      }
    }
  }

  func makeCoordinator() -> Coordinator {
    let target = Coordinator()
    target.pasteConfiguration = UIPasteConfiguration(forAccepting: NSString.self)
    return target
  }

  func makeUIView(context: Context) -> UIPasteControl {
    let config = UIPasteControl.Configuration()
    config.displayMode = .iconOnly
    config.cornerStyle = .capsule
    config.baseBackgroundColor = UIColor(NextTheme.accent)
    config.baseForegroundColor = .white
    return UIPasteControl(configuration: config)
  }

  func updateUIView(_ control: UIPasteControl, context: Context) {
    context.coordinator.submit = enabled ? submit : nil
    control.target = enabled ? context.coordinator : nil
  }

  func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIPasteControl, context: Context) -> CGSize? {
    CGSize(width: 44, height: 44)
  }
}

@MainActor struct AggregateSearchPage: View {
  let session: ProgressSession
  let locale: String
  let incognito: Bool
  let tr: (String) -> String
  let back: () -> Void
  var initialKeyword = ""
  var category: String? = nil
  var preferred: String? = nil
  var metadataOnly = false
  @State private var history: [String] = []
  @State private var historyError = false
  @State private var historyEpoch=UUID()
  @State private var initialConsumed=false
  @State private var didFocus = false
  @State private var repeatAfterScopeChange = false
  @State private var selectedDomain = ""
  @State private var availableDomains: [String] = []
  private var domain: String? { category ?? (selectedDomain.isEmpty ? nil : selectedDomain) }
  private var historyScope: [String] { domain.map { ["domain",$0] } ?? ["all"] }

  @State private var scope: SearchScope?
  @State private var query = ""
  @State private var term = ""
  @State private var revision = 0
  @State private var reload = 0
  @State private var loadedScope: Int?
  @State private var search = ErokoSearchModel()
  @State private var prompt = SitePrompt()
  @State private var groupPrompt = SitePrompt()
  @State private var stream = ResultStream()

  // A pushed page hides the previous list. Keep its search cursor until the
  // query changes or the entire search leaves the navigation stack.
  @MainActor private final class ResultStream {
    private var listener: Task<Void, Never>?
    private(set) var revision: Int?

    func open(_ batch: AggregateSearch, in search: ErokoSearchModel, revision: Int, expected: Int) {
      cancel()
      self.revision = revision
      listener = Task {
        guard !Task.isCancelled else { await batch.close(); return }
        await search.open(batch, expected: expected)
      }
    }

    func cancel() {
      listener?.cancel()
      listener = nil
      revision = nil
    }

    deinit { listener?.cancel() }
  }
  @State private var batch: AggregateSearch?
  @State private var confirmation: Confirmation?
  @State private var requestedSource: String?

  private struct Confirmation: Identifiable {
    let id = UUID()
    let source: String
    let read: ManualRead
    let batch: AggregateSearch
    let revision: Int
  }

  @AppStorage("eroko.search.autoTranslate") private var autoTranslate = false
  private var rows: [SiteSearchSection] { search.results }
  private var rankedRows: [SiteSearchSection] {
    let visible = rows.filter { group == nil || $0.id == group }
    return visible.sorted { a, b in
      hidePreviews ? a.bestNonPreviewMatch < b.bestNonPreviewMatch : a.bestMatch < b.bestMatch
    }
  }
  @State private var group: String?
  @State private var selected: (site: InstalledSite, item: SiteWork)?
  @State private var suggestedRoute:(site:InstalledSite,word:String)?
  private struct WorkChoice:Identifiable{
    let site:InstalledSite
    let work:String
    var id:[String]{[site.key,work]}
  }
  @State private var direct:WorkChoice?
  @State private var choices:[WorkChoice]=[]
  @State private var choicesFor:[String]=[]
  @State private var referenceError=false
  private var referenceKey:[String]{
    let word=query.trimmingCharacters(in:.whitespacesAndNewlines)
    guard !metadataOnly,!word.isEmpty,group==nil,direct==nil,suggestedRoute==nil,selected==nil else{return []}
    return [word,domain ?? "",locale]
  }
  @State private var suggestions:[String:[SiteQuerySuggestion]]=[:]
  @State private var suggestionsFor:[String]=[]
  @FocusState private var queryFocused:Bool
  private var suggestionSites:[InstalledSite]{
    guard let scope,!metadataOnly else{return []}
    return scope.sites.filter{$0.searchSuggestions && !scope.excluded.contains($0.key)}
  }
  private var suggestionKey:[String]{
    guard queryFocused,suggestedRoute==nil,selected==nil,group==nil else{return []}
    let word=query.trimmingCharacters(in:.whitespacesAndNewlines)
    guard !word.isEmpty else{return []}
    return [word,locale]+suggestionSites.map(\.key)
  }
  @State private var choosing = false
  @State private var excluded = Set<String>()
  @State private var saving = false
  @State private var revealBlocked=false
  @State private var hidePreviews=false
  @State private var translatePrompt=false
  @State private var translatedWords:[String]=[]
  @State private var confirmReveal=false
  @State private var status: String?

  private func closeGroup() {
    requestedSource = nil
    confirmation = nil
    group = nil
  }

  private var scopeKeys: Set<String> { Set(scope?.sites.map(\.key) ?? []) }
  private var excludedCount: Int { scopeKeys.intersection(scope?.excluded ?? []).count }

  private func searchBar(group: String?) -> some View {
    HStack {
      ParkBack(tr("返回"), action: group == nil ? back : closeGroup)
      if let group {
        Text(rows.first(where: { $0.id == group })?.site.name ?? group).font(.headline)
      } else {
        ParkSearchField(title: tr("搜索"), text: $query, clearTitle: tr("清空")) { submit() }.focused($queryFocused)
          .accessibilityIdentifier("aggregate-keyword")
        ParkSearchSubmit(title: tr("搜索"), action: { submit() }).accessibilityIdentifier("aggregate-submit").disabled(scope == nil)
        if metadataOnly && (!query.isEmpty || !term.isEmpty) {
          Button(tr("清空")){query="";term="";search.reset();initialConsumed=true;revision+=1}
            .accessibilityIdentifier("reference-clear-search")
        }
        if category == nil {
          Button {
            queryFocused = false
            excluded = scope?.excluded ?? []
            choosing = true
          } label: {
            ParkControlIcon(symbol: "slider.horizontal.3")
          }.parkRoundButton()
            .overlay(alignment: .topTrailing) {
              if excludedCount > 0 {
                Text(String(excludedCount)).font(.caption2.bold().monospacedDigit())
                  .foregroundStyle(.white).padding(.horizontal, 4).frame(minWidth: 18, minHeight: 18)
                  .background(Color.red, in: Capsule()).allowsHitTesting(false)
              }
            }
            .accessibilityLabel(tr("站点"))
            .accessibilityValue(Text("\(scopeKeys.count - excludedCount) / \(scopeKeys.count)"))
            .accessibilityIdentifier("aggregate-sites").disabled(scope == nil)
        }
      }
    }.parkHeader()
  }

  private func searchResults(for row: SiteSearchSection, grouped: Bool) -> some View {
    Section {

      let visible = hidePreviews ? row.items.filter { !$0.onlyPreviews } : row.items
      ForEach(visible) { item in
        if let library = InstalledSources.library, metadataOnly ? row.site.metadataDetail : (row.site.detail || item.isListingPost) {
          ParkWorkRow(session: session, library: library, site: row.site, work: item, locale: locale, tr: tr,
                      onOpen: { selected = (row.site, item) })
        } else { Text(item.title) }
      }
      if search.cancelled {
        if visible.isEmpty { Text(tr("已取消")).foregroundStyle(.secondary) }
      } else if row.busy {
        ProgressView().frame(maxWidth: .infinity).parkListRow()
      } else if let error = row.error {
        if case SiteReadError.confirmation(let read) = error {
          verificationRow(source: row.id, read: read)
        } else if case SourceFailure.LoginRequired = error, row.site.canSignIn, let library = InstalledSources.library {
          SiteLoginAction(session: session, library: library, site: row.site, locale: locale, tr: tr) {
            requestMore(row.id)
          }.parkListRow()
        } else {
          LabeledContent {
            Button { requestMore(row.id) } label: { Label(tr("重试"), systemImage: "arrow.clockwise") }
              .labelStyle(.iconOnly).parkRoundButton().accessibilityLabel(tr("重试"))
          } label: { Text(tr(row.site.accessMessage(siteMessage(error)))).font(.callout).foregroundStyle(.secondary) }
            .parkListRow()
        }
      } else if row.hasNext && !grouped && search.total > 1 {
        Button { queryFocused = false; group = row.id } label: {
          Label(tr("查看全部结果"), systemImage: "arrow.right.circle")
        }.parkSettingsDisclosure().accessibilityHint(row.site.name ?? row.id).accessibilityIdentifier("results:" + row.id)
      } else if row.hasNext {
        Button { requestMore(row.id) } label: {
          Label(tr("加载更多"), systemImage: "plus.circle")
        }.parkNeutralRow()
      } else if visible.isEmpty { Text(tr("暂无内容")).foregroundStyle(.secondary) }
    } header: {
      HStack(spacing: 10) {
        ParkSiteAvatar(key: row.id, name: row.site.name ?? row.id, brandColor: row.site.brandColor, size: 28)
        Text(row.site.name ?? row.id).font(.headline).foregroundStyle(.primary)
        Spacer()
        if !row.items.isEmpty {
          Text(String(row.total ?? row.items.count)).monospacedDigit().font(.subheadline.weight(.medium))
        }
      }.textCase(nil).padding(.vertical, 5)
    }
  }

  private func requestMore(_ source: String) {
    guard batch != nil, confirmation == nil, !search.cancelled else { return }
    // Only a direct retry or load-more tap may present automatically.
    // Parallel results from the original search keep their inline button.
    queryFocused = false
    requestedSource = source
    search.more(source)
  }

  private var requestedRead: ManualRead? {
    guard let requestedSource, let error = rows.first(where: { $0.id == requestedSource })?.error,
          case SiteReadError.confirmation(let read) = error else { return nil }
    return read
  }

  private func confirm(_ source: String, read: ManualRead) {
    guard let batch, confirmation == nil, !search.cancelled else { return }
    requestedSource = nil
    queryFocused = false
    confirmation = Confirmation(source: source, read: read, batch: batch, revision: revision)
  }

  private func verificationRow(source: String, read: ManualRead) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      Label(tr("站点需要在浏览器中确认后访问"), systemImage: "lock.shield")
        .font(.callout).foregroundStyle(.secondary)
      Button {
        confirm(source, read: read)
      } label: {
        Label(tr("去确认"), systemImage: "safari").frame(maxWidth: .infinity)
      }.parkSecondary().controlSize(.large).disabled(confirmation != nil || batch == nil)
        .accessibilityIdentifier("aggregate-confirm-" + source)
    }.padding(.vertical, 4)
  }

  private func verify(_ request: Confirmation) async {
    defer { if confirmation?.id == request.id { confirmation = nil } }
    guard request.batch === batch, request.revision == revision, !search.cancelled else { return }
    do {
      // Present the existing challenge via the same isolated flow as a single
      // site. Never issue an extra request just to rediscover the challenge.
      let presenter = group == nil ? prompt : groupPrompt
      let ticket: ManualRead = try await presenter.perform { ticket in
        guard let ticket else { throw SiteReadError.confirmation(request.read) }
        return ticket
      }
      try Task.checkCancellation()
      guard request.batch === batch, request.revision == revision, !search.cancelled,
            confirmation?.id == request.id, ticket === request.read, ticket.canReadAgain() else { return }
      await request.batch.more(site: request.source, confirmation: ticket)
    } catch {
      // The prompt owns verification errors and cancellation. Leave this
      // section intact so the user can explicitly reopen it on dismissal.
    }
  }

  @ViewBuilder private var searchProgress: some View {
    if search.running {
      HStack(spacing: 12) {
        ProgressView(value: Double(search.total - search.pending), total: Double(max(1, search.total)))
          .tint(NextTheme.accent).accessibilityLabel(tr("搜索"))
        Text("\(search.total - search.pending) / \(search.total)")
          .monospacedDigit().font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
        Button { search.stop() } label: { ParkControlIcon(symbol: "stop.fill") }
          .parkRoundButton().accessibilityLabel(tr("取消")).accessibilityIdentifier("aggregate-cancel")
      }.padding(.horizontal, ParkGap.page)
    } else if search.cancelled {
      HStack {
        Text(tr("已取消")).foregroundStyle(.secondary)
        Spacer()
        Button { submit(translations: translatedWords) } label: { Label(tr("重试"), systemImage: "arrow.clockwise") }
          .parkSecondary()
      }.padding(.horizontal, ParkGap.page)
    }
  }

  private var showingDetail: Bool {
    InstalledSources.library != nil && (direct != nil || suggestedRoute != nil || selected != nil)
  }

  private func closeDetail() {
    direct = nil
    suggestedRoute = nil
    selected = nil
  }

  private func toolLabel(_ title: String, menu: Bool = false) -> some View {
    HStack(spacing: 5) {
      Text(title).font(.subheadline.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
      if menu { Image(systemName: "chevron.down").font(.caption2.bold()) }
    }.padding(.horizontal, 8).padding(.vertical, 6)
      .frame(maxWidth: .infinity, minHeight: 44).contentShape(Capsule())
  }

  private func pasteSearch(_ value: String) {
    let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard scope != nil, !text.isEmpty else { return }
    query = text
    submit()
  }

  @ViewBuilder private func pasteTool() -> some View {
    SearchPasteControl(submit: pasteSearch).dynamicTypeSize(.large).disabled(scope == nil)
  }

  @ViewBuilder private func categoryTool() -> some View {
    if category == nil && !availableDomains.isEmpty {
      let title = appleCategoryOptions.first { $0.id == selectedDomain }?.label ?? "全部分类"
      Menu {
        Picker(tr("内容分类"), selection: $selectedDomain) {
          Text(tr("全部分类")).tag("")
          ForEach(availableDomains, id: \.self) { value in
            Text(tr(appleCategoryOptions.first { $0.id == value }?.label ?? value)).tag(value)
          }
        }
      } label: { toolLabel(tr(title), menu: true) }
        .buttonStyle(.plain).menuIndicator(.hidden).parkFilterPill(active: !selectedDomain.isEmpty)
        .accessibilityIdentifier("aggregate-domain")
    }
  }

  @ViewBuilder private func resultTools(group: String?) -> some View {
    if scope != nil {
      Menu {
        Button(tr(revealBlocked ? "隐藏被过滤内容" : "显示被过滤内容")) {
          if revealBlocked { setReveal(false) } else { confirmReveal = true }
        }
        if group == nil && !metadataOnly {
          if incognito {
            Label(tr("无痕模式下暂停自动翻译"), systemImage: "eye.slash")
          } else {
            Toggle(tr("按站点语言自动翻译搜索词"), isOn: $autoTranslate)
              .accessibilityIdentifier("aggregate-auto-translate")
          }
        }
        Button(tr(hidePreviews ? "显示预览内容" : "隐藏预览内容")) { hidePreviews.toggle() }
      } label: { toolLabel(tr("筛选"), menu: true) }
        .buttonStyle(.plain).menuIndicator(.hidden).parkFilterPill(active: hidePreviews || revealBlocked)
        .accessibilityIdentifier("aggregate-result-visibility")
      if group == nil {
        Button {
          queryFocused = false
          translatePrompt = true
        } label: { toolLabel(tr("多语言搜索")) }
          .buttonStyle(.plain).parkFilterPill(active: !translatedWords.isEmpty)
          .disabled(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }
    }
  }

  private func searchTools(group: String?) -> some View {
    ParkGlassGroup {
      ViewThatFits(in: .horizontal) {
        // Paste is a square system control. Only the text actions share the remaining width.
        HStack(spacing: 10) {
          if group == nil { pasteTool().fixedSize() }
          ParkAdaptiveActions(spacing: 8) {
            if group == nil { categoryTool() }
            resultTools(group: group)
          }
        }
        VStack(spacing: 10) {
          if group == nil { HStack(spacing: 10) { pasteTool().fixedSize(); categoryTool() } }
          ParkAdaptiveActions(spacing: 8) { resultTools(group: group) }
        }
      }
    }.padding(.horizontal, ParkGap.page).padding(.vertical, 4)
      .onChange(of: selectedDomain) {
        guard group == nil else { return }
        // Never send an unsubmitted draft or an in-progress IME composition
        // to another set of sites. Repeat only the current committed search.
        let submitted = query.trimmingCharacters(in: .whitespacesAndNewlines) == term && !term.isEmpty
        repeatAfterScopeChange = submitted
        if !submitted { term = ""; translatedWords = [] }
        scope = nil
        stream.cancel(); batch = nil; search.reset(); revealBlocked = false
        status = nil; referenceError = false
        historyEpoch = UUID(); history = []; historyError = false
        revision += 1
        reload += 1
      }
  }

  private func resultsPage(group: String?) -> some View {
    ParkPush(isPresented: self.group == group && showingDetail, back: closeDetail) {
      VStack(alignment: .leading) {
        searchBar(group: group)
        if !metadataOnly {
          searchTools(group: group)
        }
        if historyError && !incognito {
          HStack {Text(tr("保存失败，请重试"));Button(tr("重试")){editHistory(.read)}}.padding(.horizontal)
        }
        if let status {
          VStack(spacing: 10) {
            Text(tr(status)).multilineTextAlignment(.center)
            if scope == nil { Button(tr("重试")) { reload += 1 }.parkSecondary() }
            else if referenceError { Button(tr("重试")) { statusReset(); revision += 1 }.parkSecondary() }
          }.frame(maxWidth: .infinity).padding(.horizontal, ParkGap.page)
        } else if scope == nil { ProgressView().frame(maxWidth: .infinity, minHeight: 44) }
        searchProgress
        List {
          if !referenceKey.isEmpty,choicesFor==referenceKey,!choices.isEmpty {
            Section(header:Text(tr("选择作品"))){
              ForEach(choices) { hit in
                Button { queryFocused = false; direct = hit } label: {
                  HStack {
                    Text((hit.site.name ?? hit.site.key) + "  " + hit.work)
                      .multilineTextAlignment(.leading)
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.forward").font(.footnote).foregroundStyle(.secondary)
                      .accessibilityHidden(true)
                  }.contentShape(Rectangle())
                }.buttonStyle(.plain).parkListRow()
              }
            }
          }
          if !suggestionKey.isEmpty && suggestionsFor==suggestionKey {
            ForEach(suggestionSites){source in
              if let words=suggestions[source.key],!words.isEmpty{
                Section(header:Text(source.name ?? source.key)){
                  ForEach(words,id:\.keyword){suggestion in
                    Button {
                      queryFocused=false;suggestions=[:];suggestedRoute=(source,suggestion.keyword)
                    } label: {
                      VStack(alignment: .leading, spacing: 4) {
                        Text(suggestion.label)
                        if !suggestion.subtitle.isEmpty { Text(suggestion.subtitle).font(.footnote).foregroundStyle(.secondary) }
                      }.multilineTextAlignment(.leading)
                    }.buttonStyle(.plain).parkListRow(suggestion.subtitle.isEmpty ? .compact : .large)
                  }
                }
              }
            }
          }
          if group == nil && !incognito && !metadataOnly && query.isEmpty && !history.isEmpty {
            Section(header: Text(tr("搜索历史"))) {
              ForEach(history,id: \.self) { word in
                HStack {
                  Button { query = word; submit() } label: {
                    Text(word).foregroundStyle(.primary).multilineTextAlignment(.leading)
                      .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                      .contentShape(Rectangle())
                  }
                  Button(role: .destructive) { editHistory(.remove(term: word)) } label: {
                    ParkControlIcon(symbol: "trash").foregroundStyle(.red)
                  }.accessibilityLabel(tr("删除") + " " + word)
                }.buttonStyle(.borderless).parkListRow()
              }
              Button(tr("清空"),role: .destructive) { editHistory(.clear) }
            }
          }
          ForEach(rankedRows) { row in
            searchResults(for: row, grouped: group != nil)
          }
          if scope != nil && !term.isEmpty && rows.isEmpty && !search.running && !search.cancelled && status == nil && search.total == 0 { Text(tr("暂无内容")) }
        }.parkInsetList().parkScroll().scrollDismissesKeyboard(.interactively).overlay {
          if scope != nil && status == nil && term.isEmpty && query.isEmpty && rows.isEmpty && (history.isEmpty || incognito || metadataOnly) {
            ParkEmptyState(icon: "magnifyingglass", title: tr("搜索"),
                           detail: tr("搜索作品、标签，或粘贴链接 / 车号")).allowsHitTesting(false)
          }
        }
      }.nextCanvas()
        .libraryShortcuts(tr: tr, find: group == nil ? { queryFocused = true } : nil,
                          refresh: group == nil && !term.isEmpty && scope != nil && !search.running ? {
                            statusReset(); revision += 1
                          } : nil)
        .task {
          guard group == nil, !didFocus, initialKeyword.isEmpty else { return }
          didFocus = true
          queryFocused = true
        }
    } destination: {
      if let library = InstalledSources.library {
        if let direct {
          SiteDetails(session: session, library: library, site: direct.site, workId: direct.work, preview: nil,
            locale: locale, incognito: incognito, tr: tr, close: closeDetail)
        } else if let target = suggestedRoute {
          SourceResults(session: session, library: library, site: target.site, locale: locale, incognito: incognito,
            tr: tr, startingTag: DetailSearchTag(name: target.word), close: closeDetail).id([target.site.key, target.word])
        } else if let selected {
          if metadataOnly {
            ReferenceDetailPage(session: session, library: library, site: selected.site, id: selected.item.id,
              locale: locale, incognito: incognito, domain: domain, tr: tr, back: closeDetail)
          } else {
            SiteDetails(session: session, library: library, site: selected.site, workId: selected.item.id,
              preview: selected.item, locale: locale, incognito: incognito, tr: tr, close: closeDetail)
          }
        }
      }
    }
    .task(id: revision) {
      guard self.group == group, stream.revision != revision else { return }
      stream.cancel()
      batch = nil
      guard let library = InstalledSources.library, let scope, !term.isEmpty else { return }
      if translatedWords.isEmpty && !metadataOnly {
        let word=term,key=referenceKey
        // Pure manifest lookup happens before an ordinary search can transmit a recognized work URL.
        do {
          let matches=try await session.recognizedSearchWorks(library,keyword:word,category:domain,linksOnly:true)
          try Task.checkCancellation();guard term==word else{return}
          if !matches.isEmpty{
            search.reset();term=""
            let found=matches.map{WorkChoice(site:$0.0,work:$0.1)}
            if found.count==1{direct=found[0]}else{choices=found;choicesFor=key}
            return
          }
        }catch {if !Task.isCancelled{referenceError=true;status="站点加载失败，请重试"};return}
      }
      let batch = AggregateSearch(session: session, library: library, keyword: term, scope: scope,revealBlocked:revealBlocked && !metadataOnly,translatedKeywords:translatedWords, autoTranslate:autoTranslate && !incognito && !metadataOnly)
      guard !Task.isCancelled else { await batch.close(); return }
      self.batch = batch
      stream.open(batch, in: search, revision: revision, expected: scope.sites.count { !scope.excluded.contains($0.key) })
    }
    .task(id: confirmation?.id) { [confirmation] in
      if self.group == group, let confirmation { await verify(confirmation) }
    }
    .onChange(of: requestedRead != nil) {
      guard self.group == group, let source = requestedSource, let read = requestedRead else { return }
      requestedSource = nil
      guard selected == nil, direct == nil, suggestedRoute == nil, !choosing, !translatePrompt,
            !confirmReveal, !queryFocused, group == nil || group == source else { return }
      confirm(source, read: read)
    }
    .siteConfirmation(group == nil ? prompt : groupPrompt, tr: tr)
    .alert(tr("内容已屏蔽"), isPresented: Binding(
      get: { self.group == group && confirmReveal }, set: { confirmReveal = $0 }
    )) {
      Button(tr("取消"), role: .cancel) {}
      Button(tr("继续")) { setReveal(true) }
    }
  }

  var body: some View {
    ParkPush(isPresented: group != nil, back: closeGroup) {
      resultsPage(group: nil)
    } destination: {
      if let group { resultsPage(group: group) }
    }.task(id:referenceKey){
      let key=referenceKey;choices=[];choicesFor=[]
      guard let word=key.first,let lib=InstalledSources.library else{return}
      do{
        try await Task.sleep(for: .milliseconds(140))
        let matches=try await session.recognizedSearchWorks(lib,keyword:word,category:domain,linksOnly:false)
        try Task.checkCancellation();guard key==referenceKey else{return}
        choices=matches.map{WorkChoice(site:$0.0,work:$0.1)};choicesFor=key
      }catch{}
    }.task(id:suggestionKey){
      let key=suggestionKey;suggestions=[:];suggestionsFor=key
      guard key.count>2,let library=InstalledSources.library,let word=key.first else{return}
      do{try await Task.sleep(nanoseconds:300_000_000)}catch{return}
      let sites=suggestionSites
      // A recognized URL belongs to its declared site, never to suggestion providers.
      do {
        let matches = try await session.recognizedSearchWorks(library, keyword: word, category: domain, linksOnly: true)
        guard !Task.isCancelled, key == suggestionKey, matches.isEmpty else { return }
      } catch { return }
      await ErokoWorkers.run(sites, limit: 4) { [session, locale] site in
        (try? await session.querySuggestions(library, site: site, keyword: word, locale: locale)) ?? []
      } receive: { source, words in
        guard !words.isEmpty, suggestionKey == key else { return }
        suggestions[source.key] = words
      }
    }.onChange(of:incognito){
      historyEpoch=UUID();history=[];historyError=false;initialConsumed=true;repeatAfterScopeChange=false
      queryFocused=false;suggestions=[:];suggestedRoute=nil;selected=nil
      choices=[];choicesFor=[];direct=nil
      translatedWords=[];translatePrompt=false
      revealBlocked=false;hidePreviews=false
      query="";term="";search.reset();group=nil;revision+=1;reload+=1
    }.task(id: reload) {
      guard loadedScope != reload else { return }
      do {
        guard let library = InstalledSources.library else { throw SiteReadError.malformed }
        var full: SearchScope?
        if category == nil && !metadataOnly {
          let all = try await session.searchScope(library, preferred: preferred)
          try Task.checkCancellation()
          full = all
          let available = Set(all.sites.compactMap(\.category))
          let known = appleCategoryOptions.map(\.id)
          availableDomains = known.filter(available.contains) + available.subtracting(known).sorted()
        }
        if domain == nil, let full {
          scope = full
        } else {
          let next = try await session.searchScope(library, category: domain, preferred: preferred, metadataOnly: metadataOnly)
          try Task.checkCancellation()
          scope = next
        }
        if repeatAfterScopeChange {
          repeatAfterScopeChange = false
          if !term.isEmpty { revision += 1 }
        }
        if !metadataOnly && !incognito {
          let key=historyScope, stamp=historyEpoch
          do {
            let saved=try await session.searchHistory(key)
            try Task.checkCancellation()
            if stamp==historyEpoch && key==historyScope {history=saved;historyError=false}
          }catch {
            try Task.checkCancellation()
            if stamp==historyEpoch && key==historyScope {historyError=true}
          }
        }
        loadedScope = reload
        if !initialConsumed && !initialKeyword.isEmpty && term.isEmpty { initialConsumed=true;query = initialKeyword; submit() }
        status = nil
      } catch { if !Task.isCancelled { status = "站点加载失败，请重试" } }
    }
    .onChange(of: group) { requestedSource = nil }
    .onChange(of: revision) { requestedSource = nil; confirmation = nil }
    .onChange(of: search.cancelled) { if search.cancelled { requestedSource = nil; confirmation = nil } }
    .onDisappear {
      guard group == nil, !showingDetail else { return }
      stream.cancel()
      batch = nil
      requestedSource = nil
      confirmation = nil
    }
    .sheet(isPresented: $choosing) {
      ErokoSheet(title: tr("站点"), closeTitle: tr("取消"), close: { choosing = false }) {
        Button(tr("应用")) { saveScope() }.disabled(saving || scopeKeys.isEmpty)
      } content: {
        List {
          if let status { Text(tr(status)).foregroundStyle(.secondary) }
          if scopeKeys.isEmpty && status == nil {
            Text(tr("暂无内容")).foregroundStyle(.secondary).parkListRow()
          }
          if !scopeKeys.isEmpty {
            ParkAdaptiveActions {
              Button(tr("全选")) { excluded.subtract(scopeKeys) }
                .frame(minHeight: 44)
              Button(tr("反选")) { excluded.formSymmetricDifference(scopeKeys) }
                .frame(minHeight: 44)
            }.buttonStyle(.borderless).parkNeutralRow().parkListRow()
          }
          ForEach(scope?.sites ?? []) { site in
            Toggle(isOn: Binding(get: { !excluded.contains(site.key) }, set: { include in
              if include { excluded.remove(site.key) } else { excluded.insert(site.key) }
            })) {
              Label {
                Text(site.name ?? site.key)
              } icon: {
                ParkSiteAvatar(key: site.key, name: site.name ?? site.key, brandColor: site.brandColor, size: 28)
              }
            }.parkListRow(.regular)
          }
        }.parkInsetList()
      }.disabled(saving).interactiveDismissDisabled(saving)
    }
    .sheet(isPresented:$translatePrompt){
      SearchTranslationPanel(session:session,library:InstalledSources.library,original:query.trimmingCharacters(in:.whitespacesAndNewlines),tr:tr,
                             close:{translatePrompt=false},accepted:{words in translatePrompt=false;submit(translations:words)})
    }
  }

  private func saveScope() {
    guard !saving else { return }
    saving = true
    Task {
      defer { saving = false }
      do {
        guard let library = InstalledSources.library else { throw SiteReadError.malformed }
        try await session.setSearchExcluded(excluded)
        scope = try await session.searchScope(library,category: domain,preferred: preferred,metadataOnly: metadataOnly)
        status = nil
        choosing = false
        search.reset()
        revision += 1
      } catch { status = "保存失败，请重试" }
    }
  }

  private func setReveal(_ flag:Bool){
    guard revealBlocked != flag else{return}
    revealBlocked=flag;search.reset();revision+=1
  }

  private func editHistory(_ edit: KeywordHistoryEdit) {
    guard !incognito && !metadataOnly else{return}
    let key=historyScope, stamp=historyEpoch
    Task {
      do {
        let saved = try await session.searchHistory(key,edit: edit)
        if stamp==historyEpoch && key == historyScope { history = saved; historyError = false }
      } catch { if stamp==historyEpoch && key == historyScope { historyError = true } }
    }
  }

  private func submit(translations:[String]=[]) {
    guard scope != nil else { return }
    statusReset();search.reset()
    translatedWords=translations
    queryFocused=false;suggestions=[:]
    group = nil
    term = query.trimmingCharacters(in: .whitespacesAndNewlines)
    if !metadataOnly && !incognito && !term.isEmpty { editHistory(.remember(term: term)) }
    revision += 1
  }
  private func statusReset(){if referenceError{referenceError=false;status=nil}}
}

@MainActor struct SearchTranslationPanel:View {
  let session:ProgressSession
  let library:SourceLibrary?
  let original:String?
  let tr:(String)->String
  let close:()->Void
  let accepted:([String])->Void
  private let languages=[("zh-CN","简体中文"),("zh-TW","繁體中文"),("en","English"),("ja","日本語"),("ko","한국어"),("es","Español"),("ru","Русский"),("ar","العربية")]
  @State private var selected=Set<String>()
  @State private var ready=false
  @State private var error:String?
  @State private var loadID=0
  @State private var operation:Task<Void,Never>?
  @State private var generation=UUID()
  var body:some View {
    ErokoSheet(title: tr(original == nil ? "目标语言" : "多语言搜索"), closeTitle: tr("取消"),
      close: { cancel(); close() }) {
      if operation != nil { ProgressView() }
      else {
        Button(tr(original == nil ? "保存" : "多语言搜索")) { apply() }
          .disabled(!ready || (original != nil && (selected.isEmpty || original?.isEmpty == true || library == nil)))
      }
    } content: {
      List {
        if let original {
          Section {
            Text(original).font(.headline).textSelection(.enabled)
            Text(tr("将关键词翻译为所选语言，同时搜索原词和译词并合并结果。")).font(.callout)
          } footer: {
            Text(tr("翻译时，所选标题、简介、标签、评论、正文、字幕、弹幕及搜索词会发送给 Google 翻译。已命中当前语言词包的内容不发送；账号凭据、Cookie 和阅读记录不作为翻译数据发送。"))
          }
        }
        if ready {
          Section(tr("目标语言")) {
            ForEach(languages, id: \.0) { option in
              Toggle(option.1, isOn: Binding(get: { selected.contains(option.0) }, set: { enabled in
                if enabled { selected.insert(option.0) } else { selected.remove(option.0) }
              }))
            }
          }.disabled(operation != nil)
        } else if error == nil { ProgressView().frame(maxWidth: .infinity) }
        if let error {
          Text(tr(error)).foregroundStyle(.secondary)
          if !ready { Button(tr("重试")) { self.error = nil; loadID += 1 } }
        }
      }.parkInsetList()
    }.task(id:loadID){
      do{let words=try await session.searchTranslationTargets();try Task.checkCancellation();selected=Set(words);ready=true}
      catch{if !Task.isCancelled{self.error="保存失败，请重试"}}
    }.onDisappear{cancel()}
  }
  private func cancel(){generation=UUID();operation?.cancel();operation=nil}
  private func apply(){
    guard ready,operation==nil else{return}
    let targets=languages.map{$0.0}.filter(selected.contains)
    let ticket=UUID();generation=ticket;error=nil
    operation=Task{
      defer{if ticket==generation{operation=nil}}
      do{
        try await session.setSearchTranslationTargets(targets);try Task.checkCancellation()
        guard let original else{close();return}
        guard let library else{throw SiteReadError.malformed}
        var completed = [String: String]()
        await ErokoWorkers.run(targets, limit: 3) { [session] target in
          try? await session.translateTag(original, locale: target, library: library)
        } receive: { target, result in
          if let value = result?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
            completed[target] = value
          }
        }
        let words = targets.compactMap { completed[$0] }
        try Task.checkCancellation()
        guard !words.isEmpty else{throw SiteReadError.malformed}
        var seen=Set([original.lowercased()])
        let unique=words.filter{seen.insert($0.lowercased()).inserted}
        if ticket==generation{accepted(unique)}
      }catch{if !Task.isCancelled,ticket==generation{self.error=original==nil ? "保存失败，请重试":"翻译失败，请重试"}}
    }
  }
}
