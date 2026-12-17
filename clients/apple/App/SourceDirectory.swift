import ParkCore
import SwiftUI
import ImageIO
#if os(macOS)
import AppKit
#else
import UIKit
#endif

extension Notification.Name {
  static let parkSiteOrderChanged = Notification.Name("ParkSiteOrderChanged")
}

@MainActor final class SiteDisplayOrder: ObservableObject {
  @Published private(set) var elapsed: [String: TimeInterval] = [:]
  @Published private(set) var measured = false

  func ordered(_ sites: [InstalledSite]) -> [InstalledSite] {
    guard measured else { return sites }
    return sites.enumerated().sorted { first, second in
      let a = elapsed[first.element.id] ?? .infinity, b = elapsed[second.element.id] ?? .infinity
      return a == b ? first.offset < second.offset : a < b
    }.map(\.element)
  }

  func clear() { elapsed = [:]; measured = false }

  func measure(_ session: ProgressSession, library: SourceLibrary) async throws {
    let sites = try await session.sites(library).filter { $0.unavailable != true && $0.entryFeed != nil }
    var result: [String: TimeInterval] = [:]
    await withTaskGroup(of: (String, TimeInterval?).self) { group in
      var remaining = sites.makeIterator()
      func submit(_ site: InstalledSite) {
        group.addTask {
          let start = ProcessInfo.processInfo.systemUptime
          let elapsed = await withTaskGroup(of: TimeInterval?.self) { probe in
            probe.addTask {
              do {
                _ = try await session.sitePage(library, site: site, keyword: "", page: 1, cursor: nil)
                return ProcessInfo.processInfo.systemUptime - start
              } catch { return nil }
            }
            probe.addTask { try? await Task.sleep(nanoseconds: 8_000_000_000); return nil }
            let first = await probe.next() ?? nil
            probe.cancelAll()
            return first
          }
          return (site.id, elapsed)
        }
      }
      for _ in 0..<6 { if let site = remaining.next() { submit(site) } }
      while let (id, time) = await group.next() {
        if let time { result[id] = time }
        if !Task.isCancelled, let site = remaining.next() { submit(site) }
      }
    }
    try Task.checkCancellation()
    elapsed = result
    measured = true
  }
}

enum InstalledSources {
  static let library: SourceLibrary? = {
    guard let resources = Bundle.main.url(forResource: "ParkSources", withExtension: nil),
      let cache = try? FileManager.default.url(
        for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
    else { return nil }
    return SourceLibrary(resources: resources, cache: cache)
  }()
}

@MainActor struct SourceDirectory: View {
  @EnvironmentObject private var displayOrder: SiteDisplayOrder
  let session: ProgressSession
  let locale: String
  let incognito: Bool
  let tr: (String) -> String
  var liveOnly = false
  let close: () -> Void
  @Environment(\.colorScheme) private var scheme
  @Environment(\.sizeCategory) private var size
  @State private var sites: [InstalledSite]?
  @State private var query = ""
  @State private var category: String?
  @State private var chosen: InstalledSite?
  @State private var managing = false
  @State private var options: InstalledSite?
  @State private var searchOnly = false
  @State private var hidden = Set<String>()
  @State private var changingVisibility = false
  @State private var problem: String?
  @State private var retry = 0

  var body: some View {
    if managing, let library = InstalledSources.library {
      SiteOrderView(session: session, library: library, locale: locale, tr: tr) {
        managing = false
        retry += 1
      }
    } else if let chosen, let library = InstalledSources.library {
      SourceResults(
        session: session, library: library, site: chosen, locale: locale, incognito: incognito,
        tr: tr, startInSearch: searchOnly
      ) { self.chosen = nil; searchOnly = false }.id(chosen.id)
    } else {
      directory
    }
  }

  private var directory: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 12) {
        ParkBack(tr("返回"), action: close)
        Text(tr(liveOnly ? "直播" : "全部站点")).font(.title2.bold()).lineLimit(2)
        Spacer(minLength: 0)
        Button { managing = true } label: { ParkControlIcon(symbol: "slider.horizontal.3") }
          .parkRoundButton().accessibilityLabel(Text(tr("站点管理")))
      }.parkHeader()
      ParkSearchField(title: tr("搜索"), text: $query, clearTitle: tr("清空"), submit: {})
        .padding(.horizontal, ParkGap.page).accessibilityIdentifier("site-name-filter")
      if let problem {
        Button { retry += 1 } label: { Label(tr(problem), systemImage: "arrow.clockwise") }
          .parkSecondary().padding(ParkGap.page)
      }
      if let sites {
        directoryContent(sites)
      } else if problem == nil {
        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top).nextCanvas()
      .onReceive(NotificationCenter.default.publisher(for: .parkHomeSiteVisibilityChanged)) { _ in retry += 1 }
      .onReceive(NotificationCenter.default.publisher(for: .parkSiteOrderChanged)) { _ in retry += 1 }
      .task(id: retry) { [retry] in
        do {
          guard let library = InstalledSources.library else { throw CocoaError(.fileNoSuchFile) }
          let all = try await session.sites(library)
          let excluded = try await session.privacySettings().homeHiddenSources ?? []
          try Task.checkCancellation()
          guard self.retry == retry else { return }
          sites = all.filter { !liveOnly || ($0.category == "live" && $0.nativeVideo) }
          if let category, !all.contains(where: { $0.category == category }) { self.category = nil }
          hidden = Set(excluded)
          problem = nil
        } catch { if !Task.isCancelled { problem = "站点加载失败，请重试" } }
      }.sheet(item: $options) { site in
        if let library = InstalledSources.library {
          SiteSettingsPage(session: session, library: library, site: site, locale: locale, tr: tr,
                           changed: { retry += 1 }, signedIn: { options = nil })
        }
      }
  }

  private func directoryContent(_ sites: [InstalledSite]) -> some View {
    let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
    let enabled = Set(sites.compactMap(\.category))
    let rows = displayOrder.ordered(sites).filter { site in
      (category == nil || category == site.category) &&
         (term.isEmpty || site.key.localizedCaseInsensitiveContains(term) ||
          (site.name ?? "").localizedCaseInsensitiveContains(term))
    }
    return ScrollView {
      LazyVStack(alignment: .leading, spacing: 16) {
        if !liveOnly, enabled.count > 1 {
          ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 18) {
              DiscoveryTab(title: tr("全部"), selected: category == nil) { category = nil }
              ForEach(appleCategoryOptions.filter { enabled.contains($0.id) }) { option in
                DiscoveryTab(title: tr(option.label), selected: category == option.id) { category = option.id }
              }
            }.padding(.horizontal, ParkGap.page)
          }.fixedSize(horizontal: false, vertical: true)
        }
        if rows.isEmpty {
          ParkEmptyState(icon: "magnifyingglass", title: tr("暂无内容"))
        } else {
          LazyVGrid(columns: [GridItem(.adaptive(minimum: size.isAccessibilityCategory ? 300 : 255),
                                       spacing: 14, alignment: .top)], spacing: 12) {
            ForEach(rows) { site in directoryTile(site) }
          }.padding(.horizontal, ParkGap.page)
        }
      }.padding(.top, 12).padding(.bottom, 28)
    }.parkScroll()
  }

  private func directoryTile(_ site: InstalledSite) -> some View {
    HStack(spacing: 6) {
      Button { searchOnly = false; chosen = site } label: {
        HStack(spacing: 12) {
          ParkSiteAvatar(key: site.key, name: site.name ?? site.key, brandColor: site.brandColor, size: 42)
          VStack(alignment: .leading, spacing: 4) {
            Text(site.name ?? site.key).font(.headline).lineLimit(3)
            if site.unavailable == true {
              Text(tr("站点加载失败，请重试")).font(.footnote).foregroundStyle(.secondary)
            } else if let category = appleCategoryOptions.first(where: { $0.id == site.category }) {
              Text(tr(category.label)).font(.footnote).foregroundStyle(.secondary)
            }
          }.multilineTextAlignment(.leading)
          Spacer(minLength: 0)
        }.frame(maxWidth: .infinity, minHeight: 50, alignment: .leading).contentShape(Rectangle())
      }.buttonStyle(.plain).contextMenu { options(for: site) }
      Menu { options(for: site) } label: { ParkControlIcon(symbol: "ellipsis") }
        .buttonStyle(.plain).accessibilityLabel(tr("更多") + " · " + (site.name ?? site.key))
    }.padding(.vertical, 12).padding(.leading, 15).padding(.trailing, 7)
      .background(NextTheme.paper(scheme), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
  }

  @ViewBuilder private func options(for site: InstalledSite) -> some View {
    Button { options = site } label: { Label(tr("站点设置"), systemImage: "gearshape") }
    if site.search == true {
      Button { searchOnly = true; chosen = site } label: { Label(tr("搜索"), systemImage: "magnifyingglass") }
    }
    Toggle(tr("显示该站点的作品并自动加载"), isOn: Binding(get: { !hidden.contains(site.key) }, set: { value in
      guard !changingVisibility else { return }
      changingVisibility = true
      Task {
        defer { changingVisibility = false }
        do { hidden = Set(try await session.setHomeSite(site.key, visible: value)) }
        catch { problem = "保存失败，请重试" }
      }
    })).disabled(changingVisibility)
  }
}

struct DiscoveryTab: View {
  let title: String
  let selected: Bool
  let choose: () -> Void

  var body: some View {
    Button(action: choose) {
      VStack(spacing: 7) {
        Text(title).font(.body.weight(selected ? .bold : .medium)).lineLimit(1)
          .foregroundStyle(selected ? Color.primary : Color.secondary)
        Capsule().fill(selected ? NextTheme.accent : Color.clear).frame(height: 3)
      }.fixedSize(horizontal: true, vertical: false).frame(minHeight: 44).contentShape(Rectangle())
    }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
  }
}

@MainActor struct ReferenceDirectory: View {
  let session: ProgressSession
  let library: SourceLibrary
  let domain: String
  let sites: [InstalledSite]
  let locale: String
  let incognito: Bool
  let tr: (String) -> String
  let back: () -> Void
  @State private var input = ""
  @State private var keyword: String?
  @State private var source: InstalledSite?

  var body: some View {
    if let keyword {
      AggregateSearchPage(session: session, locale: locale, incognito: incognito, tr: tr,
          back: { self.keyword = nil }, initialKeyword: keyword, category: domain, metadataOnly: true)
    } else if let source {
      SourceResults(session: session, library: library, site: source, locale: locale, incognito: incognito,
                    tr: tr, referenceDomain: domain) { self.source = nil }
    } else {
      VStack(alignment: .leading) {
        ParkTitleBar(backTitle: tr("返回"), title: tr("搜索作品资料"), back: back)
        HStack {
          ParkSearchField(title: tr(domain == "jav" ? "搜索番号、作品名或演员" : "搜索作品名、标签或作者"),
                          text: $input, clearTitle: tr("清空"), submit: submit)
            .accessibilityIdentifier("reference-keyword")
          ParkSearchSubmit(title: tr("搜索"), action: submit)
        }.padding(.horizontal, ParkGap.page)
        List(sites) { site in Button(site.name ?? site.key) { source = site } }.parkInsetList()
      }.parkCanvas()
    }
  }

  private func submit() {
    let term = input.trimmingCharacters(in: .whitespacesAndNewlines)
    if !term.isEmpty { keyword = term }
  }
}

@MainActor struct ReferenceDetailPage: View {
  let session: ProgressSession
  let library: SourceLibrary
  let site: InstalledSite
  let id: String
  let locale:String
  let incognito:Bool
  let domain:String?
  let tr: (String) -> String
  let back: () -> Void
  @StateObject private var prompt = SitePrompt()
  @State private var reference: ChartReference?
  @State private var failure: String?
  @State private var attempt = 0

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 10) {
        ParkBack(tr("返回"), action: back)
        ParkSiteAvatar(key: site.key, name: site.name ?? site.key, brandColor: site.brandColor, size: 32)
        Text(site.name ?? site.key).font(.headline).lineLimit(1)
        Spacer()
        Text(tr("详情")).font(.subheadline).foregroundStyle(.secondary)
      }.parkHeader()
      ScrollView {
        if let reference {
          ReferenceContent(session: session, library: library, site: site, item: reference, domain: domain,
                           locale: locale, incognito: incognito, tr: tr)
            .id([site.key, reference.id]).padding(.horizontal, ParkGap.page).padding(.vertical, 10)
        } else if let failure {
          ParkEmptyState(icon: "wifi.exclamationmark", title: tr(failure), actionTitle: tr("重试"), action: { attempt += 1 })
        } else { ProgressView(tr("加载中…")).frame(maxWidth: .infinity, minHeight: 200) }
      }.parkScroll()
    }.parkCanvas(ParkTone.iris).task(id: attempt) {
      failure = nil
      do {
        let result = try await prompt.perform { ticket in
          try await session.referenceDetail(library, site: site, referenceID: id, confirmation: ticket)
        }
        try Task.checkCancellation()
        reference = result
      } catch { if !Task.isCancelled { failure = siteMessage(error) } }
    }.siteConfirmation(prompt, tr: tr)
  }
}

@MainActor struct ReferenceHeading: View {
  let title: String
  let subtitle: String?
  let board: String?
  let rank: Int?
  let tr: (String) -> String

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      if let board {
        HStack(spacing: 8) {
          Image(systemName: "trophy.fill").foregroundStyle(ParkTone.tangerine)
          Text(board).lineLimit(2)
          Spacer(minLength: 0)
          if let rank {
            Text(tr("第 {rank} 名").replacingOccurrences(of: "{rank}", with: String(rank)))
              .monospacedDigit().padding(.horizontal, 10).padding(.vertical, 6)
              .background(ParkTone.tangerine.opacity(0.14), in: Capsule())
          }
        }.font(.subheadline.bold())
      }
      Text(title).font(.system(.title2, design: .rounded).bold()).textSelection(.enabled)
      if let subtitle, !subtitle.isEmpty, subtitle != title {
        Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
      }
    }.frame(maxWidth: .infinity, alignment: .leading).padding(18)
     .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 23))
  }
}

@MainActor struct ReferenceContent: View {
  let session: ProgressSession
  let library: SourceLibrary
  let site: InstalledSite
  let item: ChartReference
  let domain: String?
  let locale: String
  let incognito: Bool
  let tr: (String) -> String
  var board: String? = nil
  var rank: Int? = nil
  @State private var original = false

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      ReferenceHeading(title: item.title, subtitle: nil, board: board, rank: rank, tr: tr)
      ReferenceCodeActions(session: session, code: item.code, domain: domain, locale: locale, incognito: incognito, tr: tr)
      if let url = item.originalURL {
        Button { original = true } label: {
          HStack(spacing: 12) {
            ParkSiteAvatar(key: site.key, name: site.name ?? site.key, brandColor: site.brandColor, size: 40)
            VStack(alignment: .leading, spacing: 4) {
              Text(tr("打开原站")).font(.headline)
              Text(url.host ?? site.key).font(.subheadline).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "arrow.up.forward.square").font(.title3).foregroundStyle(Color.accentColor)
          }.padding(15).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 19)).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityIdentifier("reference-open-original")
         .sheet(isPresented: $original) {
           RankedOriginalPage(url: url, site: site, incognito: incognito, tr: tr) { original = false }
         }
      }
      if let description = item.description, !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        Text(description).lineSpacing(5).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
          .padding(16).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
      }
      ReferenceResources(session: session, library: library, site: site, item: item, tr: tr)
    }
  }
}

@MainActor struct ReferenceCodeActions:View {
  let session:ProgressSession
  let code:String?
  let domain:String?
  let locale:String
  let incognito:Bool
  let tr:(String)->String
  @State private var searching=false
  @State private var copied=false
  var body:some View {
    if let code=code?.trimmingCharacters(in:.whitespacesAndNewlines),!code.isEmpty {
      VStack(alignment: .leading, spacing: 12) {
        HStack(spacing: 10) {
          Text(code).font(.system(.headline, design: .monospaced)).textSelection(.enabled)
          Spacer(minLength: 0)
          Button {
        #if os(iOS)
        UIPasteboard.general.string=code
        #elseif os(macOS)
        NSPasteboard.general.clearContents();NSPasteboard.general.setString(code,forType:.string)
        #endif
        copied=true
          } label: {
            Label(tr(copied ? "已复制" : "复制编号"), systemImage: copied ? "checkmark" : "doc.on.doc").font(.subheadline.weight(.medium))
          }.parkSecondary().accessibilityIdentifier("reference-copy-code")
        }
        Button { searching = true } label: {
          Label(tr("跨站查找版本"), systemImage: "magnifyingglass").frame(maxWidth: .infinity)
        }.parkPrimary().accessibilityIdentifier("reference-find-code")
        .sheet(isPresented:$searching){
          AggregateSearchPage(session:session,locale:locale,incognito:incognito,tr:tr,back:{searching=false},initialKeyword:code,category:domain,metadataOnly:false)
        }
      }.padding(16).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
    }
  }
}

@MainActor struct ReferenceResources:View {
  let session:ProgressSession
  let library:SourceLibrary
  let site:InstalledSite
  let item:ChartReference
  let tr:(String)->String
  @Environment(\.openURL) private var openURL
  @State private var expanded=false
  @State private var attempt=0
  @State private var rows:[ChartReferenceMagnet]?
  @State private var failure:String?
  @State private var notice:String?
  @State private var copied:String?
  @State private var image:Selection?
  @StateObject private var prompt=SitePrompt()
  private struct Selection:Identifiable { let id:Int }

  var body:some View {
    Group {
      if !item.imageURLs.isEmpty {
        DisclosureGroup(tr("预览图")){
          ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 10) {
              ForEach(item.imageURLs.indices,id:\.self){idx in
                Button { image = Selection(id: idx) } label: {
                  ParkCoverImage(session: session, source: site.key, address: item.imageURLs[idx].absoluteString,
                                 aspect: 1.35, placeholder: "photo", maxDecodeSize: 320).frame(width: 150)
                }.buttonStyle(.plain)
                 .accessibilityLabel(tr("预览图 {index}").replacingOccurrences(of:"{index}",with:String(idx+1)))
              }
            }.padding(.top, 12)
          }.frame(height: 130)
        }.padding(16).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
         .sheet(item:$image){selection in
          ReferencePhoto(session:session,library:library,site:site.key,urls:item.imageURLs,start:selection.id,tr:tr,close:{image=nil})
        }
      }
      if site.metadataMagnets {
        DisclosureGroup(tr("磁链资源"),isExpanded:$expanded){
          if let failure {
            Text(tr(failure))
            Button(tr("重试")){self.failure=nil;attempt+=1}.accessibilityIdentifier("reference-retry-magnets")
          } else if let rows {
            if rows.isEmpty { Text(tr("暂无磁链资源")).foregroundStyle(.secondary) }
            ForEach(rows){row in
              VStack(alignment:.leading){
                Text(row.name).font(.headline)
                if !row.info.isEmpty { Text(row.info) }
                if !row.tags.isEmpty { Text(row.tags.joined(separator:" · ")).foregroundStyle(.secondary) }
                HStack {
                  Button(tr(copied==row.id ? "已复制":"复制磁链")){
                    #if os(macOS)
                    NSPasteboard.general.clearContents();NSPasteboard.general.setString(row.url.absoluteString,forType:.string)
                    #else
                    UIPasteboard.general.string=row.url.absoluteString
                    #endif
                    notice=nil;copied=row.id
                  }
                  Button(tr("打开磁链")){notice=nil;openURL(row.url){ok in if !ok {notice="无法打开磁链，请安装支持磁链的应用或复制链接"}}}
                }.parkSecondary()
              }.padding(.vertical, 10).frame(maxWidth: .infinity, alignment: .leading)
              Divider()
            }
          } else { ProgressView() }
        }.padding(16).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
         .task(id:expanded ? attempt : -1){
          guard expanded,rows==nil else{return}
          do{
            let value=try await prompt.perform{try await session.referenceMagnets(library,site:site,referenceID:item.id,confirmation:$0)}
            try Task.checkCancellation();rows=value;failure=nil
          }catch{if !Task.isCancelled {failure=siteMessage(error)}}
        }.siteConfirmation(prompt,tr:tr)
      }
      if let notice {Text(tr(notice)).foregroundStyle(.secondary)}
    }
  }
}

@MainActor private struct ReferencePhoto:View {
  let session:ProgressSession
  let library:SourceLibrary
  let site:String
  let urls:[URL]
  let tr:(String)->String
  let close:()->Void
  @State private var index:Int
  @State private var image:CGImage?
  @State private var failed=false
  @State private var attempt=0
  @State private var zoom:CGFloat=1
  @GestureState private var pinch:CGFloat=1
  init(session:ProgressSession,library:SourceLibrary,site:String,urls:[URL],start:Int,tr:@escaping(String)->String,close:@escaping()->Void){
    self.session=session;self.library=library;self.site=site;self.urls=urls;self.tr=tr;self.close=close;_index=State(initialValue:start)
  }
  var body:some View{
    VStack{
      HStack{
        Button(tr("关闭"),action:close)
        Spacer()
        Button{move(-1)}label:{Image(systemName:"chevron.backward")}.accessibilityLabel(tr("上一页")).disabled(index==0)
        Text("\(index+1) / \(urls.count)").monospacedDigit()
        Button{move(1)}label:{Image(systemName:"chevron.forward")}.accessibilityLabel(tr("下一页")).disabled(index+1>=urls.count)
      }.padding()
      if let image {
        GeometryReader { geo in
          let fit=min(geo.size.width/CGFloat(image.width),geo.size.height/CGFloat(image.height))
          let scale=max(1,min(6,zoom*pinch))
          ScrollView([.horizontal,.vertical]){
            Image(decorative:image,scale:1).resizable()
              .frame(width:CGFloat(image.width)*fit*scale,height:CGFloat(image.height)*fit*scale)
              .frame(minWidth:geo.size.width,minHeight:geo.size.height)
              .simultaneousGesture(MagnificationGesture().updating($pinch){v,s,_ in s=v}.onEnded{zoom=max(1,min(6,zoom*$0))})
              .onTapGesture(count:2){zoom=zoom>1 ? 1:2}
          }
        }
      } else if failed {
        Text(tr("图片加载失败"));Button(tr("重试")){failed=false;attempt+=1}
      }else{ProgressView()}
    }.task(id:[index,attempt]){
      let requested=index
      guard urls.indices.contains(requested) else{failed=true;return}
      do{
        let asset=try await session.siteImage(library,site:site,address:urls[requested].absoluteString)
        let value=try await decodedPage(asset,maxSize:4096)
        try Task.checkCancellation();guard index==requested else{return};image=value
      }catch{if !Task.isCancelled && index==requested{failed=true}}
    }
  }
  private func move(_ off:Int){
    guard urls.indices.contains(index+off) else{return}
    image=nil;failed=false;zoom=1;index+=off
  }
}

@MainActor struct SiteOrderView: View {
  @EnvironmentObject private var displayOrder: SiteDisplayOrder
  let session: ProgressSession
  let library: SourceLibrary
  let locale: String
  let tr: (String) -> String
  let back: () -> Void
  @State private var rows: [ProgressSession.ManagedSite] = []
  @State private var editingSite: ProgressSession.ManagedSite?
  @State private var busy = false
  @State private var failed = false
  @State private var confirm = false
  @State private var categories = false
  @State private var measuring = false
  @State private var selecting = false
  @State private var selected = Set<String>()
  @State private var removing = false
  @State private var updates: [ProgressSession.SiteUpdate] = []
  @State private var notice: String?
  @State private var adding = false
  @State private var address = ""
  @State private var repository: [ProgressSession.RepositorySite] = []
  @State private var review: ProgressSession.SiteReview?
  @State private var applyingUpdates = false
  @State private var autoCheck = false
  @State private var pendingUpdate: ProgressSession.SiteUpdate?

  private var chosen: [ProgressSession.ManagedSite] { rows.filter { selected.contains($0.id) } }
  private var removable: [ProgressSession.ManagedSite] { chosen.filter(\.thirdParty) }
  private var linkKeys: [String] { repository.filter { $0.linkVersion != nil }.compactMap(\.key) }

  @ViewBuilder private var actions: some View {
    if selecting {
      HStack {
        Button(tr("取消")) { selecting = false; selected.removeAll() }
        Button(tr(selected.count == rows.count ? "取消全选" : "全选")) {
          selected = selected.count == rows.count ? [] : Set(rows.map(\.id))
        }
        Menu(tr("批量操作") + " (\(selected.count))") {
          Button(tr("启用")) { edit("enable") }
          Button(tr("停用")) { edit("disable") }
          Button(tr("置顶")) { edit("first") }
          Button(tr("置底")) { edit("last") }
          Menu(tr("选择分类")) {
            Button(tr("默认")) { edit("category") }
            ForEach(discoveryDomains(order: [], dimension: "all", media: "all"), id: \.self) { id in
              Button(tr(appleCategoryOptions.first { $0.id == id }?.label ?? id)) { edit("category", id) }
            }
          }
          Button(tr("卸载"), role: .destructive) { removing = true }.disabled(removable.isEmpty)
        }.disabled(selected.isEmpty)
      }
    } else {
      HStack {
        Button(tr("批量操作")) { selecting = true }.disabled(rows.isEmpty)
        Button(tr("添加站点")) { adding = true }
        Button(tr("检查更新")) { Task { await checkUpdates() } }
      }
    }
    if let notice { Text(tr(notice)).font(.caption) }
    if !updates.isEmpty && !selecting {
      Button(tr("更新全部") + " (\(updates.count))") { applyingUpdates = true }
    }
  }

  @ViewBuilder private var updateList: some View {
    ForEach(updates) { item in
      Button { pendingUpdate = item } label: {
        VStack(alignment: .leading) {
          Text(item.name + " · " + item.version)
          Text(tr(item.thirdParty ? "第三方站点" : "官方站点仓库") + " · " + item.host).font(.caption)
        }
      }
    }
  }

  var body: some View {
    VStack(alignment: .leading) {
      HStack {
        ParkBack(tr("返回"), action: back)
        Text(tr("站点管理")).font(.headline)
        Spacer()
        if !selecting {
          Menu {
            Button(tr("分类顺序")) { categories = true }
            Button(tr("测速并自动排序")) { measuring = true }.disabled(rows.isEmpty)
            if displayOrder.measured { Button(tr("恢复原显示顺序")) { displayOrder.clear() } }
            Button(tr("恢复站点默认顺序")) { confirm = true }
          } label: { ParkControlIcon(symbol: "ellipsis") }
            .parkRoundButton().accessibilityLabel(tr("更多")).disabled(measuring)
        }
      }.parkHeader()
      ScrollView(.horizontal, showsIndicators: false) {
        VStack(alignment: .leading, spacing: 8) { actions }
          .parkSecondary().lineLimit(1).fixedSize().disabled(measuring)
          .padding(.horizontal, ParkGap.page).padding(.vertical, 4)
      }.fixedSize(horizontal: false, vertical: true)
      if measuring {
        HStack(spacing: 12) {
          ProgressView()
          Button(tr("取消探测")) { measuring = false }.parkSecondary()
        }.padding(.horizontal, ParkGap.page)
      }
      if failed { Button(tr("重试")) { Task { await update {} } }.padding(.horizontal, ParkGap.page) }
      if busy { ProgressView().frame(maxWidth: .infinity).padding(.vertical, 4) }
      List {
        if !selecting {
          Toggle(tr("自动检查"), isOn: Binding(get: { autoCheck }, set: { value in
            Task { await update {
              try await session.setPrivacyPreference("autoSourceUpdates", enabled: value)
              autoCheck = value
            } }
          }))
          .disabled(measuring)
          if !updates.isEmpty { Section(header: Text(tr("确认前请核对插件来源和版本。"))) { updateList } }
          if !repository.isEmpty {
            Section(header: Text(tr("添加站点"))) {
              if !linkKeys.isEmpty, let url = repository.first?.repositoryUrl {
                Text(linkKeys.joined(separator: " · ")).font(.caption)
                Button(tr("关联已安装站点并检查更新")) {
                  Task {
                    await update {
                      try await session.linkSites(library, address: url, keys: linkKeys)
                      repository = []
                    }
                    if !failed { await checkUpdates() }
                  }
                }
              }
              ForEach(repository) { site in
                Button(site.name + " " + (site.version ?? "")) {
                  Task { await update { review = try await session.previewSite(library, site: site) } }
                }
              }
              Button(tr("取消")) { repository = [] }
            }
          }
        }
        ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
          if selecting {
            Toggle(row.name, isOn: Binding(get: { selected.contains(row.id) }, set: { value in
              if value { selected.insert(row.id) } else { selected.remove(row.id) }
            }))
          } else {
            HStack(spacing: 12) {
              ParkSiteAvatar(key: row.id, name: row.name, brandColor: nil, size: 32)
              VStack(alignment: .leading, spacing: 4) {
                Text(row.name).font(.body.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                if let elapsed = displayOrder.elapsed[row.id] {
                  Text("\(Int((elapsed * 1000).rounded())) ms").font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                }
                if !row.enabled { Text(tr("未启用")).font(.footnote).foregroundStyle(.secondary) }
              }
              Spacer(minLength: 0)
              Toggle(tr("启用"), isOn: Binding(get: { row.enabled }, set: { enabled in
                Task { await update {
                  try await session.setSiteEnabled(library, key: row.id, enabled: enabled)
                  displayOrder.clear()
                  NotificationCenter.default.post(name: .parkSiteOrderChanged, object: nil)
                } }
              })).labelsHidden().accessibilityLabel(tr("启用") + " " + row.name)
                .accessibilityIdentifier("site-enabled:" + row.id)
              Menu {
                Button { editingSite = row } label: { Label(tr("站点设置"), systemImage: "gearshape") }
                  .accessibilityIdentifier("managed-options:" + row.id)
                Button { move(index, -1) } label: { Label(tr("上移"), systemImage: "arrow.up") }
                  .disabled(index == 0)
                Button { move(index, 1) } label: { Label(tr("下移"), systemImage: "arrow.down") }
                  .disabled(index + 1 == rows.count).accessibilityIdentifier("site-down:" + row.id)
              } label: {
                Image(systemName: "ellipsis.circle").font(.title3).frame(width: 44, height: 44)
                  .contentShape(Rectangle())
              }.buttonStyle(.borderless).accessibilityLabel(tr("更多") + " " + row.name)
            }.frame(minHeight: 48).disabled(measuring)
          }
        }
      }.parkInsetList()
    }.parkCanvas(ParkTone.iris).disabled(busy)
    .sheet(item: $editingSite) { site in
      SiteSettingsPage(session: session, library: library, managed: site, locale: locale, tr: tr)
        .id(site.id)
    }
    .sheet(isPresented: $categories) {
      CategoryOrderView(session: session, tr: tr) { categories = false }
    }
    .task {
      await update {}
      if let settings = try? await session.privacySettings() {
        autoCheck = settings.autoSourceUpdates == true
        if autoCheck { await checkUpdates() }
      }
    }
    .alert(tr("添加站点"), isPresented: $adding) {
      TextField("HTTPS URL", text: $address)
      Button(tr("取消"), role: .cancel) {}
      Button(tr("预览")) {
        let url = address.trimmingCharacters(in: .whitespacesAndNewlines)
        Task { await update {
          repository = try await session.repositorySites(library, address: url)
          if repository.isEmpty { throw CocoaError(.fileReadCorruptFile) }
        } }
      }
    }
    .alert(tr("安装"), isPresented: Binding(get: { review != nil }, set: { if !$0 { review = nil } }),
           presenting: review) { item in
      Button(tr("取消"), role: .cancel) {}
      Button(tr("安装")) {
        Task { await update {
          try await session.installSite(library, review: item)
          repository = []
          changed()
        } }
      }
    } message: { item in
      Text(([item.name + " " + item.version, item.id, item.host] + item.domains).joined(separator: "\n"))
    }
    .alert(tr("卸载所选第三方站点？"), isPresented: $removing) {
      Button(tr("取消"), role: .cancel) {}
      Button(tr("卸载"), role: .destructive) { edit("uninstall") }
    } message: { Text(removable.map(\.name).joined(separator: "\n")) }
    .alert(tr("更新全部"), isPresented: $applyingUpdates) {
      Button(tr("取消"), role: .cancel) {}
      Button(tr("更新全部")) { Task { await install(updates) } }
    } message: { Text(updates.map { $0.name + " " + $0.version + " · " + $0.host }.joined(separator: "\n")) }
    .alert(tr("更新"), isPresented: Binding(get: { pendingUpdate != nil }, set: { if !$0 { pendingUpdate = nil } }),
           presenting: pendingUpdate) { item in
      Button(tr("取消"), role: .cancel) {}
      Button(tr("更新")) { Task { await install([item]) } }
    } message: { item in Text(item.name + " " + item.version + " · " + item.host) }
    .task(id: measuring) {
      guard measuring else { return }
      do { try await displayOrder.measure(session, library: library) }
      catch { if !Task.isCancelled { failed = true } }
      if !Task.isCancelled { measuring = false }
    }
    .alert(tr("恢复站点默认顺序"), isPresented: $confirm) {
      Button(tr("取消"), role: .cancel) {}
      Button(tr("恢复")) { Task { await update {
        try await session.restoreSiteOrder(library)
        displayOrder.clear()
        NotificationCenter.default.post(name: .parkSiteOrderChanged, object: nil)
      } } }
    } message: { Text(tr("将替换当前手动排列的站点顺序，是否继续？")) }
  }

  private func changed() {
    displayOrder.clear()
    NotificationCenter.default.post(name: .parkSiteOrderChanged, object: nil)
    updates.removeAll()
    notice = nil
  }

  private func edit(_ action: String, _ category: String? = nil) {
    let sites = chosen
    Task { await update {
      defer { changed() }
      try await session.editSites(library, sites: sites, action: action, category: category)
      selecting = false
      selected.removeAll()
    } }
  }

  private func checkUpdates() async {
    await update {
      let result = try await session.siteUpdates(library)
      updates = result.0
      notice = result.1 ? "部分站点更新失败" : (updates.isEmpty ? "站点已是最新版本" : nil)
    }
  }

  private func install(_ items: [ProgressSession.SiteUpdate]) async {
    await update {
      notice = nil
      for item in items {
        try Task.checkCancellation()
        do {
          try await session.installUpdate(library, update: item)
          updates.removeAll { $0.id == item.id }
          displayOrder.clear()
          NotificationCenter.default.post(name: .parkSiteOrderChanged, object: nil)
        } catch { notice = "部分站点更新失败" }
      }
    }
  }

  private func move(_ index: Int, _ offset: Int) {
    guard rows.indices.contains(index + offset) else { return }
    let key = rows[index].id, anchor = rows[index + offset].id
    Task { await update {
      try await session.moveSite(library, key: key, anchor: anchor, after: offset > 0)
      displayOrder.clear()
      NotificationCenter.default.post(name: .parkSiteOrderChanged, object: nil)
    } }
  }

  private func update(_ change: () async throws -> Void) async {
    guard !busy else { return }
    busy = true
    defer { busy = false }
    do {
      try await change()
      rows = try await session.managedSites(library)
      failed = false
    } catch {
      if !Task.isCancelled {
        failed = true
        if let current = try? await session.managedSites(library) {
          rows = current
          selected.formIntersection(current.map(\.id))
        }
      }
    }
  }
}

@MainActor private struct CategoryOrderView: View {
  let session: ProgressSession
  let tr: (String) -> String
  let close: () -> Void
  @State private var rows: [String] = []
  @State private var confirm = false
  @State private var failed = false
  @State private var saving = false
  @State private var retry = 0

  var body: some View {
    VStack(alignment: .leading) {
      HStack {
        ParkBack(tr("返回"), action: close)
        Text(tr("分类顺序")).font(.headline)
        Spacer()
        Button(tr("恢复默认顺序")) { confirm = true }.parkSecondary()
      }.parkHeader()
      if failed { Button(tr("重试")) { retry += 1 }.parkSecondary().padding(.horizontal, ParkGap.page) }
      List(Array(rows.enumerated()), id: \.element) { index, id in
        let option = appleCategoryOptions.first { $0.id == id }
        let label = tr(option?.label ?? id)
        HStack(spacing: 8) {
          if let option { ParkGlyph(name: option.symbol, tint: option.tint, size: 32) }
          Text(label)
          Spacer()
          Button { move(index, -1) } label: { ParkControlIcon(symbol: "arrow.up") }
            .accessibilityLabel(Text(tr("上移") + " " + label)).disabled(index == 0)
          Button { move(index, 1) } label: { ParkControlIcon(symbol: "arrow.down") }
            .accessibilityLabel(Text(tr("下移") + " " + label)).disabled(index + 1 == rows.count)
        }.buttonStyle(.borderless)
      }.parkInsetList()
    }.parkCanvas(ParkTone.iris)
    .disabled(saving).interactiveDismissDisabled(saving)
    .task(id: retry) {
      do {
        let prefs = try await session.privacySettings()
        rows = discoveryDomains(order: prefs.domainOrder ?? [], dimension: "all", media: "all")
        failed = false
      } catch { if !Task.isCancelled { failed = true } }
    }
    .alert(tr("恢复默认顺序"), isPresented: $confirm) {
      Button(tr("取消"), role: .cancel) {}
      Button(tr("恢复")) { save(discoveryDomains(order: [], dimension: "all", media: "all")) }
    } message: { Text(tr("将替换当前手动排列的分类顺序，是否继续？")) }
  }

  private func move(_ index: Int, _ offset: Int) {
    guard rows.indices.contains(index + offset) else { return }
    var updated = rows
    updated.swapAt(index, index + offset)
    save(updated)
  }

  private func save(_ order: [String]) {
    guard !saving else { return }
    saving = true
    Task {
      defer { saving = false }
      do {
        let json = String(decoding: try JSONEncoder().encode(order), as: UTF8.self)
        try await session.setPreference("domainOrder", json: json)
        rows = order
        NotificationCenter.default.post(name: .parkSiteOrderChanged, object: nil)
        failed = false
      } catch { failed = true }
    }
  }
}

enum SourceResultsMerge {
  static func page<Item, ID: Hashable>(_ current: [Item], _ incoming: [Item], replace: Bool, id: (Item) -> ID) -> [Item] {
    let base = replace ? [] : current
    var seen = Set(base.map(id))
    return base + incoming.filter { seen.insert(id($0)).inserted }
  }
}

@MainActor struct BundledSiteUpdateButton: View {
  let session: ProgressSession
  let library: SourceLibrary
  let key: String
  let tr: (String) -> String
  let updated: () -> Void
  @State private var offer: ProgressSession.SiteReview?
  @State private var confirming = false
  @State private var installing = false
  @State private var failed = false

  var body: some View {
    VStack(spacing: 8) {
      if let offer {
        Button { confirming = true } label: {
          Label(tr("更新") + " · " + offer.name + " " + offer.version, systemImage: "arrow.down.circle")
            .multilineTextAlignment(.center)
        }.parkPrimary().disabled(installing).accessibilityIdentifier("site-bundled-update")
        .alert(tr("更新"), isPresented: $confirming) {
          Button(tr("取消"), role: .cancel) {}
          Button(tr("更新")) {
            installing = true
            failed = false
            Task {
              defer { installing = false }
              do {
                try await session.installSite(library, review: offer)
                HomePreviewCache.clear(site: key)
                NotificationCenter.default.post(name: .parkHomeSiteVisibilityChanged, object: key)
                self.offer = nil
                updated()
              } catch { failed = true }
            }
          }.accessibilityIdentifier("confirm-bundled-update")
        } message: {
          Text(([tr("内置站点") + " · " + offer.name + " " + offer.version] + offer.domains).joined(separator: "\n"))
        }
      }
      if installing { ProgressView() }
      if failed { Text(tr("官方站点更新失败")).font(.callout).foregroundStyle(.secondary) }
    }.task(id: key) {
      offer = try? await session.bundledSiteUpdate(library, key: key)
    }
  }
}

