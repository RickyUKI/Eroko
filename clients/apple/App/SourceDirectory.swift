import ParkCore
import SwiftUI
import ImageIO
import UIKit

extension Notification.Name {
  static let parkSiteOrderChanged = Notification.Name("ParkSiteOrderChanged")
}

@MainActor @Observable final class SiteDisplayOrder {
  private(set) var elapsed: [String: TimeInterval] = [:]
  private(set) var measured = false
  private(set) var revision = 0
  @ObservationIgnored private var generation = 0

  func ordered(_ sites: [InstalledSite]) -> [InstalledSite] {
    guard measured else { return sites }
    return sites.enumerated().sorted { first, second in
      let a = elapsed[first.element.id] ?? .infinity, b = elapsed[second.element.id] ?? .infinity
      return a == b ? first.offset < second.offset : a < b
    }.map(\.element)
  }

  func clear() {
    generation &+= 1
    guard measured else { return }
    elapsed = [:]
    measured = false
    revision &+= 1
  }

  func measure(_ session: ProgressSession, library: SourceLibrary) async throws {
    generation &+= 1
    let request = generation
    let sites = try await session.sites(library).filter { $0.unavailable != true && $0.entryFeed != nil }
    try Task.checkCancellation()
    guard request == generation else { return }
    var result: [String: TimeInterval] = [:]
    await withTaskGroup(of: (String, TimeInterval?).self) { group in
      var remaining = sites.makeIterator()
      func submit(_ site: InstalledSite) {
        _ = group.addTaskUnlessCancelled {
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
        guard request == generation, !Task.isCancelled else { group.cancelAll(); break }
        if let time { result[id] = time }
        if !Task.isCancelled, let site = remaining.next() { submit(site) }
      }
    }
    try Task.checkCancellation()
    guard request == generation else { return }
    elapsed = result
    measured = true
    revision &+= 1
  }
}

enum InstalledSources {
  static let library: SourceLibrary? = {
    guard let resources = Bundle.main.url(forResource: "ParkSources", withExtension: nil),
      let cache = try? FileManager.default.url(
        for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
    else { return nil }
    return SourceLibrary(resources: resources, cache: SourceLibrary.persistentCache ?? cache)
  }()
}

@MainActor struct SourceDirectory: View {
  @Environment(SiteDisplayOrder.self) private var displayOrder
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

  private var showingSite: Bool { (managing || chosen != nil) && InstalledSources.library != nil }

  private func closeSite() {
    if managing {
      managing = false
      retry += 1
    } else {
      chosen = nil
      searchOnly = false
    }
  }

  var body: some View {
    ParkPush(isPresented: showingSite, back: closeSite) {
      directory
    } destination: {
      if managing, let library = InstalledSources.library {
        SiteOrderView(session: session, library: library, locale: locale, tr: tr, back: closeSite)
      } else if chosen?.key == "telegram" {
        SubscriptionPage(session: session, locale: locale, incognito: incognito, tr: tr,
                         back: closeSite, telegramOnly: true)
      } else if let chosen, let library = InstalledSources.library {
        SourceResults(session: session, library: library, site: chosen, locale: locale, incognito: incognito,
                      tr: tr, startInSearch: searchOnly, replaceSite: { updated in
                        if self.chosen?.key == updated.key { self.chosen = updated }
                      }, close: closeSite).id(chosen.id)
      }
    }
  }

  private var directory: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 12) {
        ParkBack(tr("返回"), action: close)
        Text(tr(liveOnly ? "直播" : "全部站点")).font(.headline).lineLimit(2)
        Spacer(minLength: 0)
        Button { managing = true } label: { ParkControlIcon(symbol: "slider.horizontal.3") }
          .parkRoundButton().accessibilityLabel(Text(tr("站点管理")))
      }.parkHeader()
      ParkSearchField(title: tr("搜索"), text: $query, clearTitle: tr("清空"), submit: {})
        .padding(.horizontal, ParkGap.page).accessibilityIdentifier("site-name-filter")
      if let problem {
        Button { retry += 1 } label: {
          Label(tr(problem), systemImage: "arrow.clockwise").frame(maxWidth: .infinity)
        }.parkSecondary().controlSize(.large).padding(ParkGap.page)
      }
      if let sites {
        directoryContent(sites)
      } else if problem == nil {
        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top).nextCanvas()
      .onReceive(NotificationCenter.default.publisher(for: .parkHomeSiteVisibilityChanged)) { _ in retry += 1 }
      .onReceive(NotificationCenter.default.publisher(for: .parkSiteOrderChanged)) { _ in retry += 1 }
      .task(id: showingSite ? nil : retry) { [retry] in
        guard !showingSite else { return }
        do {
          guard let library = InstalledSources.library else { throw CocoaError(.fileNoSuchFile) }
          // Telegram has subscriptions but no global feed or search. Give it a
          // directory destination without requesting a discovery preview.
          let all = try await session.installedSites(library).filter {
            $0.isBrowsableSite || ($0.key == "telegram" && $0.subscriptionUpdates && $0.unavailable != true)
          }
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
          (site.key == "telegram" && tr("电报频道订阅").localizedCaseInsensitiveContains(term)) ||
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
          LazyVGrid(columns: [GridItem(size.isAccessibilityCategory ? .flexible(minimum: 0) : .adaptive(minimum: 255),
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
            Text(site.key == "telegram" ? "Telegram" : (site.name ?? site.key)).font(.headline).lineLimit(3)
            if site.unavailable == true {
              Text(tr("站点加载失败，请重试")).font(.footnote).foregroundStyle(.secondary)
            } else if site.key == "telegram" {
              Text(tr("电报频道订阅")).font(.footnote).foregroundStyle(.secondary)
            } else if let category = appleCategoryOptions.first(where: { $0.id == site.category }) {
              Text(tr(category.label)).font(.footnote).foregroundStyle(.secondary)
            }
          }.multilineTextAlignment(.leading)
          Spacer(minLength: 0)
        }.frame(maxWidth: .infinity, minHeight: 50, alignment: .leading).contentShape(Rectangle())
      }.buttonStyle(.plain).parkContextMenu { options(for: site) }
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
    if site.key != "telegram" {
      Toggle(isOn: Binding(get: { !hidden.contains(site.key) }, set: { value in
        guard !changingVisibility else { return }
        changingVisibility = true
        Task {
          defer { changingVisibility = false }
          do { hidden = Set(try await session.setHomeSite(site.key, visible: value)) }
          catch { problem = "保存失败，请重试" }
        }
      })) { Label(tr("显示该站点的作品并自动加载"), systemImage: "photo.on.rectangle") }
        .disabled(changingVisibility)
    }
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
        Capsule().fill(.tint).frame(height: 3).opacity(selected ? 1 : 0)
      }.fixedSize(horizontal: true, vertical: false).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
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

  private func closeResults() {
    keyword = nil
    source = nil
  }

  var body: some View {
    ParkPush(isPresented: keyword != nil || source != nil, back: closeResults) {
      VStack(alignment: .leading) {
        ParkTitleBar(backTitle: tr("返回"), title: tr("搜索作品资料"), back: back)
        HStack {
          ParkSearchField(title: tr(domain == "jav" ? "搜索番号、作品名或演员" : "搜索作品名、标签或作者"),
                          text: $input, clearTitle: tr("清空"), submit: submit)
            .accessibilityIdentifier("reference-keyword")
          ParkSearchSubmit(title: tr("搜索"), action: submit)
        }.padding(.horizontal, ParkGap.page)
        List(sites) { site in
          Button(site.name ?? site.key) { source = site }.parkSettingsDisclosure()
        }.parkInsetList()
      }.nextCanvas()
    } destination: {
      if let keyword {
        AggregateSearchPage(session: session, locale: locale, incognito: incognito, tr: tr,
            back: closeResults, initialKeyword: keyword, category: domain, metadataOnly: true)
      } else if let source {
        SourceResults(session: session, library: library, site: source, locale: locale, incognito: incognito,
                      tr: tr, referenceDomain: domain, close: closeResults)
      }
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
  @State private var prompt = SitePrompt()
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
          SiteAccessIssue(session: session, library: library, site: site, locale: locale, tr: tr,
                          message: failure, retry: { attempt += 1 }).padding(.horizontal, ParkGap.page)
        } else { ProgressView(tr("加载中…")).frame(maxWidth: .infinity, minHeight: 200) }
      }.parkScroll()
    }.nextCanvas().task(id: attempt) {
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
    VStack(alignment: .leading, spacing: 8) {
      if let board {
        HStack(spacing: 8) {
          Image(systemName: "trophy.fill").foregroundStyle(ParkTone.Symbol.tangerine).accessibilityHidden(true)
          Text(verbatim: board).foregroundStyle(.secondary)
          Spacer(minLength: 0)
          if let rank {
            Text(tr("第 {rank} 名").replacingOccurrences(of: "{rank}", with: String(rank)))
              .monospacedDigit().padding(.horizontal, 10).padding(.vertical, 5)
              .background(ParkTone.tangerine.opacity(0.14), in: Capsule())
          }
        }.font(.subheadline.weight(.semibold))
      }
      Text(verbatim: title).font(.system(.title2, design: .rounded).bold())
        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled).accessibilityAddTraits(.isHeader)
      if let subtitle, !subtitle.isEmpty, subtitle != title {
        Text(verbatim: subtitle).font(.subheadline).foregroundStyle(.secondary)
      }
    }.frame(maxWidth: .infinity, alignment: .leading)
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
  var listing: SiteWork? = nil

  var body: some View {
    let images = item.gallery(fallbackCover: listing?.cover)
    VStack(alignment: .leading, spacing: 14) {
      VStack(alignment: .leading, spacing: 14) {
        ReferenceHeading(title: item.title, subtitle: listing?.subtitle, board: board, rank: rank, tr: tr)
        if !images.isEmpty {
          ReferenceGallery(session: session, library: library, source: site.key, images: images,
                           masked: listing?.coverBlurred == true, tr: tr)
        }
        ReferenceActions(session: session, site: site, code: item.code, url: item.originalURL,
                         domain: domain, locale: locale, incognito: incognito, tr: tr)
      }.erokoPanel()
      if !item.formattedDescription.blocks.isEmpty {
        ReferenceDescription(content: item.formattedDescription).erokoPanel()
      } else if let text = listing?.description, !text.isEmpty {
        ReferenceDescription(content: ChartDescription(text)).erokoPanel()
      }
      if site.metadataMagnets {
        ReferenceResources(session: session, library: library, site: site, item: item, locale: locale, tr: tr)
      }
    }
  }
}

@MainActor private struct ReferenceGallery: View {
  let session: ProgressSession
  let library: SourceLibrary
  let source: String
  let images: [ChartReference.Preview]
  let masked: Bool
  let tr: (String) -> String
  @Environment(\.dataSavingMode) private var savingMode
  @State private var selection: Selection?
  private struct Selection: Identifiable { let id: Int }

  var body: some View {
    Group {
      if images.count == 1 {
        preview(0).frame(maxWidth: 440)
      } else {
        ScrollView(.horizontal, showsIndicators: false) {
          LazyHStack(spacing: 10) {
            ForEach(images.indices, id: \.self) { index in
              preview(index).frame(width: 204)
            }
          }.scrollTargetLayout()
        }.frame(height: 136).scrollTargetBehavior(.viewAligned)
      }
    }
    .sheet(item: $selection) { chosen in
      ReferencePhoto(session: session, library: library, site: source, urls: images.map(\.url),
                     start: chosen.id, tr: tr, close: { selection = nil })
    }
  }

  private func preview(_ index: Int) -> some View {
    let image = images[index]
    let small = savingMode != .off
    return Button { selection = Selection(id: index) } label: {
      ParkCoverImage(session: session, source: source, address: (small ? image.thumbnail : image.url).absoluteString,
                     aspect: 1.5, placeholder: "photo", coverBlurred: masked,
                     maxDecodeSize: images.count == 1 ? 1024 : 640, cornerRadius: 13,
                     fallbackAddress: small ? nil : image.thumbnail.absoluteString)
        .overlay(alignment: .bottomTrailing) {
          if index == 0 && images.count > 1 {
            Label(String(images.count), systemImage: "photo.on.rectangle")
              .font(.caption.weight(.semibold)).foregroundStyle(.white)
              .padding(.horizontal, 7).padding(.vertical, 4).background(.black.opacity(0.62), in: Capsule())
              .padding(7).allowsHitTesting(false)
          }
        }.contentShape(Rectangle())
    }.buttonStyle(.plain)
      .accessibilityLabel(tr("预览图 {index}").replacingOccurrences(of: "{index}", with: String(index + 1)))
      .accessibilityIdentifier("chart-preview-" + String(index))
  }
}

@MainActor private struct ReferenceDescription: View {
  let content: ChartDescription
  @Environment(\.colorScheme) private var scheme

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      ForEach(content.blocks.indices, id: \.self) { index in
        block(content.blocks[index])
      }
    }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
  }

  @ViewBuilder private func block(_ value: ChartDescription.Block) -> some View {
    switch value {
    case .heading(let text):
      Text(verbatim: text).font(.headline).lineSpacing(3).accessibilityAddTraits(.isHeader)
    case .tags(let tags):
      ParkFlowLayout(spacing: 6, lineSpacing: 7) {
        ForEach(tags.indices, id: \.self) { i in
          Text(verbatim: tags[i]).font(.footnote.weight(.medium)).foregroundStyle(NextTheme.tint(scheme))
            .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 9).padding(.vertical, 5)
            .background(NextTheme.tint(scheme).opacity(0.10), in: RoundedRectangle(cornerRadius: 9))
        }
      }
    case .paragraph(let text):
      Text(verbatim: text).font(.body).lineSpacing(6).fixedSize(horizontal: false, vertical: true)
    case .quote(let text):
      Text(verbatim: text).font(.body).lineSpacing(4).fixedSize(horizontal: false, vertical: true)
        .padding(.leading, 11)
        .overlay(alignment: .leading) { Capsule().fill(NextTheme.tint(scheme).opacity(0.45)).frame(width: 3) }
    case .note(let text):
      Text(verbatim: text).font(.footnote).foregroundStyle(.secondary).lineSpacing(3)
        .fixedSize(horizontal: false, vertical: true)
    }
  }
}

@MainActor private struct ReferenceActions: View {
  let session: ProgressSession
  let site: InstalledSite
  let code: String?
  let url: URL?
  let domain: String?
  let locale: String
  let incognito: Bool
  let tr: (String) -> String
  @State private var searching = false
  @State private var copied = false
  @State private var original = false

  var body: some View {
    let code = code?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if !code.isEmpty || url != nil {
      ParkAdaptiveActions(spacing: 8) {
        if !code.isEmpty {
          Button {
            UIPasteboard.general.string = code
            copied = true
          } label: {
            HStack(spacing: 7) {
              Text(verbatim: code).monospaced().foregroundStyle(.primary)
              Image(systemName: copied ? "checkmark" : "doc.on.doc").font(.footnote)
            }.frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
          }.accessibilityIdentifier("reference-copy-code")
            .accessibilityLabel(tr(copied ? "已复制" : "复制编号") + " " + code)
          Button { searching = true } label: {
            Label(tr("搜索"), systemImage: "magnifyingglass")
              .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
          }.accessibilityLabel(tr("跨站查找版本")).accessibilityIdentifier("reference-find-code")
            .sheet(isPresented: $searching) {
              AggregateSearchPage(session: session, locale: locale, incognito: incognito, tr: tr,
                                  back: { searching = false }, initialKeyword: code, category: domain, metadataOnly: false).parkModalRoot()
            }
        }
        if let url {
          Button { original = true } label: {
            Label(tr("打开原站"), systemImage: "arrow.up.forward.square")
              .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
          }.accessibilityLabel(tr("打开原站") + " " + (url.host ?? site.key))
            .accessibilityIdentifier("reference-open-original")
            .sheet(isPresented: $original) {
              RankedOriginalPage(url: url, site: site, incognito: incognito, tr: tr) { original = false }
            }
        }
      }.buttonStyle(.plain).font(.subheadline.weight(.semibold)).foregroundStyle(Color.accentColor)
    }
  }
}

@MainActor struct ReferenceResources:View {
  let session:ProgressSession
  let library:SourceLibrary
  let site:InstalledSite
  let item:ChartReference
  let locale:String
  let tr:(String)->String
  @Environment(\.openURL) private var openURL
  @State private var expanded=false
  @State private var attempt=0
  @State private var rows:[ChartReferenceMagnet]?
  @State private var failure:String?
  @State private var notice:String?
  @State private var copied:String?
  @State private var prompt=SitePrompt()

  var body:some View {
    Group {
      if site.metadataMagnets {
        DisclosureGroup(tr("磁链资源"),isExpanded:$expanded){
          if let failure {
            Text(tr(site.accessMessage(failure)))
            if site.offersLogin(for: failure) {
              SiteLoginAction(session: session, library: library, site: site, locale: locale, tr: tr) {
                self.failure = nil
                attempt += 1
              }
            } else {
              Button(tr("重试")){self.failure=nil;attempt+=1}.accessibilityIdentifier("reference-retry-magnets")
            }
          } else if let rows {
            if rows.isEmpty { Text(tr("暂无磁链资源")).foregroundStyle(.secondary) }
            ForEach(rows){row in
              VStack(alignment:.leading){
                Text(row.name).font(.headline)
                if !row.info.isEmpty { Text(row.info) }
                if !row.tags.isEmpty { Text(row.tags.joined(separator:" · ")).foregroundStyle(.secondary) }
                ParkAdaptiveActions {
                  Button {
                    UIPasteboard.general.string=row.url.absoluteString
                    notice=nil;copied=row.id
                  } label: { Text(tr(copied == row.id ? "已复制" : "复制磁链")).frame(maxWidth: .infinity) }
                  Button {
                    notice = nil
                    openURL(row.url) { ok in if !ok { notice = "无法打开磁链，请安装支持磁链的应用或复制链接" } }
                  } label: { Text(tr("打开磁链")).frame(maxWidth: .infinity) }
                }.parkSecondary().controlSize(.large)
              }.padding(.vertical, 10).frame(maxWidth: .infinity, alignment: .leading)
              Divider()
            }
          } else { ProgressView() }
        }.erokoPanel()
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

@MainActor private struct ReferencePhoto: View {
  let session: ProgressSession
  let library: SourceLibrary
  let site: String
  let urls: [URL]
  let tr: (String) -> String
  let close: () -> Void
  @State private var index: Int
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.dataSavingMode) private var savingMode

  init(session: ProgressSession, library: SourceLibrary, site: String, urls: [URL], start: Int,
       tr: @escaping (String) -> String, close: @escaping () -> Void) {
    self.session = session
    self.library = library
    self.site = site
    self.urls = urls
    self.tr = tr
    self.close = close
    _index = State(initialValue: min(max(0, start), max(0, urls.count - 1)))
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 12) {
        Button(action: close) { ParkControlIcon(symbol: "xmark") }
          .parkRoundButton().accessibilityLabel(tr("关闭")).keyboardShortcut(.cancelAction)
          .parkEdgeBack(close)
        Spacer(minLength: 0)
        if urls.count > 1 {
          HStack(spacing: 4) {
            Button { move(-1) } label: { ParkControlIcon(symbol: "chevron.backward") }
              .accessibilityLabel(tr("上一页")).accessibilityIdentifier("reference-previous")
              .keyboardShortcut(.leftArrow, modifiers: []).disabled(index == 0)
            Text("\(index + 1) / \(urls.count)").font(.subheadline.bold().monospacedDigit())
              .lineLimit(1).minimumScaleFactor(0.7).frame(minWidth: 52)
              .accessibilityIdentifier("reference-page-count")
              .accessibilityLabel(tr("预览图")).accessibilityValue("\(index + 1)/\(urls.count)")
              .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: move(1)
                case .decrement: move(-1)
                @unknown default: break
                }
              }
            Button { move(1) } label: { ParkControlIcon(symbol: "chevron.forward") }
              .accessibilityLabel(tr("下一页")).accessibilityIdentifier("reference-next")
              .keyboardShortcut(.rightArrow, modifiers: []).disabled(index + 1 == urls.count)
          }.buttonStyle(.plain).parkGlass(radius: 24)
        }
      }.parkHeader()
      if urls.isEmpty {
        ParkEmptyState(icon: "photo", title: tr("暂无内容"))
      } else {
        TabView(selection: $index) {
          ForEach(urls.indices, id: \.self) { position in
            page(position).tag(position)
          }
        }.tabViewStyle(.page(indexDisplayMode: .never))
      }
    }.nextCanvas()
  }

  private func page(_ position: Int) -> some View {
    let distance = abs(position - index)
    return ZStack {
      Color.clear
      if distance == 0 || (distance == 1 && savingMode == .off && !ErokoBudget.constrained) {
        ReferencePhotoPage(session: session, library: library, site: site, url: urls[position],
                           position: position, active: distance == 0, tr: tr)
          .id(urls[position])
      }
    }.contentShape(Rectangle())
  }

  private func move(_ offset: Int) {
    let next = index + offset
    guard urls.indices.contains(next) else { return }
    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.24)) { index = next }
  }
}

@MainActor private struct ReferencePhotoPage: View {
  let session: ProgressSession
  let library: SourceLibrary
  let site: String
  let url: URL
  let position: Int
  let active: Bool
  let tr: (String) -> String
  @State private var image: CGImage?
  @State private var decodedLimit = 0
  @State private var failed = false
  @State private var attempt = 0

  var body: some View {
    // Each page owns its request. Adjacent pages only retain a screen preview.
    let size = active ? 4096 : 1024
    ZStack {
      if let image {
        ErokoPicture(pixels: image, title: tr("预览图 {index}").replacingOccurrences(of: "{index}", with: String(position + 1)),
                     open: nil, maximumZoom: 6)
          .id(active)
      } else if failed {
        VStack(spacing: 12) {
          Text(tr("图片加载失败")).foregroundStyle(.secondary)
          Button { attempt += 1 } label: { Label(tr("重试"), systemImage: "arrow.clockwise") }
            .parkSecondary().controlSize(.large)
        }
      } else {
        ProgressView()
      }
    }.frame(maxWidth: .infinity, maxHeight: .infinity)
      .task(id: [size, attempt]) {
        failed = false
        // A small original has the same pixels at both decoding limits.
        if let image, decodedLimit == size || max(image.width, image.height) < min(size, decodedLimit) { return }
        do {
          if !active { try await Task.sleep(for: .milliseconds(180)) }
          let value = try await remoteImage(session, library: library, source: site, address: url.absoluteString, size: size)
          try Task.checkCancellation()
          image = value
          decodedLimit = size
        } catch {
          if !Task.isCancelled { failed = true }
        }
      }
  }
}

@MainActor struct SiteOrderView: View {
  @Environment(SiteDisplayOrder.self) private var displayOrder
  @Environment(\.colorScheme) private var scheme
  @Environment(\.dynamicTypeSize) private var typeSize
  let session: ProgressSession
  let library: SourceLibrary
  let locale: String
  let tr: (String) -> String
  let back: () -> Void
  @State private var rows: [ProgressSession.ManagedSite] = []
  @State private var removedSites: [ProgressSession.RemovedSite] = []
  @State private var pendingDeletion: ProgressSession.ManagedSite?
  @State private var pendingRestore: ProgressSession.RemovedSite?
  @State private var editingSite: ProgressSession.ManagedSite?
  @State private var busy = false
  @State private var failed = false
  @State private var confirm = false
  @State private var categories = false
  @State private var measuring = false
  @State private var selecting = false
  @State private var selected = Set<String>()
  @State private var removing = false
  private typealias Updates = SiteUpdateModel<ProgressSession.SiteUpdate>
  private var updater: Updates { library.siteUpdater }
  private var updates: [ProgressSession.SiteUpdate] { updater.updates }
  private var checking: Bool { updater.checking }
  @State private var adding = false
  @State private var address = ""
  @State private var repository: [ProgressSession.RepositorySite] = []
  @State private var review: ProgressSession.SiteReview?
  @State private var pendingBatch: [ProgressSession.SiteUpdate]?
  private var batchProgress: (current: Int, total: Int)? { updater.progress }
  @State private var autoCheck = false
  @State private var pendingUpdate: ProgressSession.SiteUpdate?

  private var chosen: [ProgressSession.ManagedSite] { rows.filter { selected.contains($0.id) } }
  private var selectionCount: String {
    tr("已选 {count}").replacingOccurrences(of: "{count}", with: String(selected.count))
  }
  private var removable: [ProgressSession.ManagedSite] { chosen.filter(\.thirdParty) }
  private var linkKeys: [String] { repository.filter { $0.linkVersion != nil }.compactMap(\.key) }

  private func actionLabel(_ title: String, symbol: String) -> some View {
    ViewThatFits(in: .horizontal) {
      if typeSize < .xxLarge {
        HStack(spacing: 5) {
          Image(systemName: symbol).foregroundStyle(.primary).accessibilityHidden(true)
          Text(title)
        }.fixedSize()
      }
      Text(title).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
    }.font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
      .padding(.horizontal, 8).padding(.vertical, 4)
      .frame(minWidth: 0, maxWidth: .infinity, minHeight: 44, maxHeight: .infinity)
      .contentShape(Capsule())
  }

  private var actions: some View {
    ParkAdaptiveActions(spacing: 9, maxColumns: typeSize.isAccessibilitySize ? 1 : 3) {
      if selecting {
        let all = selected.count == rows.count
        Button { selecting = false; selected.removeAll() } label: {
          actionLabel(tr("取消"), symbol: "xmark")
        }.parkFilterPill(active: false).accessibilityIdentifier("sites-batch-cancel")
        Button { selected = all ? [] : Set(rows.map(\.id)) } label: {
          actionLabel(tr(all ? "取消全选" : "全选"), symbol: all ? "circle" : "checkmark.circle")
        }.parkFilterPill(active: false).accessibilityIdentifier("sites-batch-all")
        Menu {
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
        } label: {
          actionLabel(tr("批量操作"), symbol: "checklist")
        }.menuStyle(.button).menuIndicator(.hidden)
          .parkFilterPill(active: false)
          .accessibilityValue(Text(selectionCount))
          .disabled(selected.isEmpty).accessibilityIdentifier("sites-batch-actions")
      } else {
        Button { selecting = true } label: { actionLabel(tr("批量操作"), symbol: "checklist") }
          .parkFilterPill(active: false).disabled(rows.isEmpty).accessibilityIdentifier("sites-batch-start")
        Button { adding = true } label: { actionLabel(tr("添加站点"), symbol: "plus") }
          .parkFilterPill(active: false)
        Button { checkUpdates() } label: {
          if case .unavailable? = updater.status {
            actionLabel(tr("重试"), symbol: "arrow.clockwise")
          } else {
            actionLabel(tr("检查更新"), symbol: "arrow.triangle.2.circlepath")
          }
        }.parkFilterPill(active: false).accessibilityIdentifier("sites-check-updates")
      }
    }.buttonStyle(.plain)
  }

  private func siteLabel(_ row: ProgressSession.ManagedSite) -> some View {
    let delay = displayOrder.elapsed[row.id].map { "\(Int(($0 * 1000).rounded())) ms" }
    let status = [delay, row.enabled ? nil : tr("未启用")].compactMap { $0 }.joined(separator: " · ")
    return HStack(spacing: 12) {
      ParkSiteAvatar(key: row.id, name: row.name, brandColor: nil, size: 32)
      VStack(alignment: .leading, spacing: 3) {
        Text(row.name)
        if !status.isEmpty {
          Text(status).font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
        }
      }.multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
    }.frame(maxWidth: .infinity, alignment: .leading)
  }

  private func selectionRow(_ row: ProgressSession.ManagedSite) -> some View {
    let included = selected.contains(row.id)
    return Button {
      if included { selected.remove(row.id) } else { selected.insert(row.id) }
    } label: {
      HStack(spacing: 8) {
        siteLabel(row)
        Image(systemName: included ? "checkmark.circle.fill" : "circle")
          .font(.title2).foregroundStyle(included ? NextTheme.tint(scheme) : Color.secondary)
          .frame(width: 44, height: 44).accessibilityHidden(true)
      }.frame(minHeight: 48).contentShape(Rectangle())
    }.buttonStyle(.plain).accessibilityAddTraits(included ? .isSelected : [])
      .accessibilityIdentifier("site-select:" + row.id)
  }

  private func managedRow(_ row: ProgressSession.ManagedSite, index: Int) -> some View {
    let layout = typeSize.isAccessibilitySize
      ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
      : AnyLayout(HStackLayout(spacing: 6))
    return layout {
      siteLabel(row)
      HStack(spacing: 4) {
        if typeSize.isAccessibilitySize {
          Text(tr("启用"))
          Spacer(minLength: 0)
        }
        Toggle(tr("启用"), isOn: Binding(get: { row.enabled }, set: { enabled in
          Task { await update {
            try await session.setSiteEnabled(library, key: row.id, enabled: enabled)
            updater.invalidate()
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
          Divider()
          Button(role: .destructive) { pendingDeletion = row } label: {
            Label(tr("删除"), systemImage: "trash")
          }
        } label: {
          Image(systemName: "ellipsis.circle").font(.title3).foregroundStyle(.secondary).frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(tr("更多") + " " + row.name)
      }
    }.frame(minHeight: 48)
    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
      // Keep the row in place until the user confirms deletion in the alert.
      Button { pendingDeletion = row } label: {
        Label(tr("删除"), systemImage: "trash").labelStyle(.iconOnly)
      }.tint(.red).accessibilityIdentifier("site-delete:" + row.id)
    }
    .disabled(measuring)
  }

  private func statusRow(_ status: Updates.Status) -> some View {
    HStack(spacing: 12) {
      Group {
        switch status {
        case .checking: ProgressView().controlSize(.small)
        case .current: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .partial, .unavailable: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
      }.font(.title2).frame(width: 32).accessibilityHidden(true)
      Group {
        switch status {
        case .checking: Text(tr("正在检查更新…"))
        case .current: Text(tr("站点已是最新版本"))
        case .partial: Text(tr("部分站点更新失败"))
        case .unavailable(let message): Text(tr(message))
        }
      }.fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("sites-update-status")
    }.accessibilityElement(children: .contain).parkListRow()
  }

  private var updateSummary: some View {
    let count = batchProgress?.total ?? updates.count
    return VStack(alignment: .leading, spacing: 4) {
      Text(tr("发现 {count} 个插件更新").replacingOccurrences(of: "{count}", with: String(count)))
        .font(.headline)
      Text(tr(batchProgress == nil ? "确认前请核对插件来源和版本。" : "正在更新站点插件"))
        .font(.footnote).foregroundStyle(.secondary)
    }
    .fixedSize(horizontal: false, vertical: true)
    .accessibilityElement(children: .combine)
  }

  @ViewBuilder private var updateAllAction: some View {
    if let progress = batchProgress {
      HStack(spacing: 8) {
        ProgressView().controlSize(.small).accessibilityHidden(true)
        Text("\(progress.current) / \(progress.total)").monospacedDigit()
      }
      .font(.subheadline.weight(.semibold)).frame(minWidth: 100, maxWidth: .infinity, minHeight: 50)
      .accessibilityIdentifier("sites-update-progress")
    } else {
      Button { pendingBatch = updates } label: {
        Text(tr("更新全部")).frame(maxWidth: .infinity).fixedSize(horizontal: false, vertical: true)
      }
      .parkPrimary().buttonBorderShape(.capsule)
      .disabled(measuring)
      .accessibilityIdentifier("sites-update-all")
    }
  }

  @ViewBuilder private var updateList: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: 0) {
        updateSummary
        Spacer(minLength: 12)
        updateAllAction.fixedSize()
      }
      VStack(alignment: .leading, spacing: 10) {
        updateSummary
        updateAllAction
      }
    }
    .padding(.vertical, 4)
    ForEach(updates) { item in
      Button { pendingUpdate = item } label: {
        VStack(alignment: .leading) {
          Text(item.name + " · " + item.versionChange).foregroundStyle(.primary)
          Text(tr(item.thirdParty ? "第三方站点" : "官方站点仓库") + " · " + item.host)
            .font(.footnote).foregroundStyle(.secondary)
        }
      }.parkSettingsDisclosure()
    }
  }

  var body: some View {
    VStack(alignment: .leading) {
      HStack {
        ParkBack(tr("返回"), action: back)
        Text(tr("站点管理")).font(.headline)
        Spacer()
        if selecting {
          Text(selectionCount).font(.subheadline.weight(.medium)).monospacedDigit()
            .foregroundStyle(.secondary).multilineTextAlignment(.trailing)
            .accessibilityIdentifier("sites-selected-count")
        } else {
          Menu {
            Button(tr("分类顺序"), systemImage: "list.bullet") { categories = true }
            Button(tr("测速并自动排序"), systemImage: "speedometer") { measuring = true }.disabled(rows.isEmpty)
            if displayOrder.measured { Button(tr("恢复原显示顺序"), systemImage: "arrow.uturn.backward") { displayOrder.clear() } }
            Button(tr("恢复站点默认顺序"), systemImage: "arrow.counterclockwise") { confirm = true }
            if !removedSites.isEmpty {
              Menu {
                ForEach(removedSites) { site in
                  Button(site.name) { pendingRestore = site }
                    .accessibilityIdentifier("site-restore:" + site.id)
                }
              } label: {
                Label(tr("恢复已删除的站点"), systemImage: "trash.slash")
              }
            }
          } label: { ParkControlIcon(symbol: "ellipsis") }
            .parkRoundButton().accessibilityLabel(tr("更多")).disabled(measuring || checking)
        }
      }.parkHeader()
      ParkGlassGroup {
        if checking {
          Button { updater.cancel() } label: {
            actionLabel(tr("取消"), symbol: "xmark.circle")
          }.buttonStyle(.plain).fixedSize(horizontal: false, vertical: true)
            .parkFilterPill(active: false).accessibilityIdentifier("sites-cancel-check")
        } else {
          actions.disabled(measuring)
        }
      }.tint(NextTheme.tint(scheme)).padding(.horizontal, ParkGap.page).padding(.vertical, 4)
      if measuring {
        HStack(spacing: 12) {
          ProgressView()
          Button(tr("取消探测")) { measuring = false }.parkSecondary().controlSize(.large)
        }.padding(.horizontal, ParkGap.page)
      }
      if failed {
        Button { Task { await update {} } } label: {
          Label(tr("重试"), systemImage: "arrow.clockwise").frame(maxWidth: .infinity)
        }.parkSecondary().controlSize(.large).padding(.horizontal, ParkGap.page)
      }
      if busy && !checking && batchProgress == nil {
        ProgressView().frame(maxWidth: .infinity).padding(.vertical, 4)
      }
      List {
        if !selecting {
          Section {
            if let status = updater.status { statusRow(status) }
            Toggle(isOn: Binding(get: { autoCheck }, set: { value in
              Task { await update {
                try await session.setPrivacyPreference("autoSourceUpdates", enabled: value)
                autoCheck = value
              } }
            })) {
              HStack(spacing: 12) {
                Image(systemName: "arrow.triangle.2.circlepath").font(.title3.weight(.medium))
                  .foregroundStyle(.secondary).frame(width: 32).accessibilityHidden(true)
                Text(tr("自动检查"))
              }
            }.disabled(measuring).parkListRow()
          }
          if !updates.isEmpty { Section { updateList } }
          if !repository.isEmpty {
            Section(header: Text(tr("添加站点"))) {
              if !linkKeys.isEmpty, let url = repository.first?.repositoryUrl {
                Text(linkKeys.joined(separator: " · ")).font(.caption)
                Button {
                  Task {
                    await update {
                      try await session.linkSites(library, address: url, keys: linkKeys)
                      updater.invalidate()
                      repository = []
                    }
                    if !failed { checkUpdates() }
                  }
                } label: {
                  Label(tr("关联已安装站点并检查更新"), systemImage: "link")
                }.parkNeutralRow()
              }
              ForEach(repository) { site in
                Button(site.name + " " + (site.version ?? "")) {
                  Task { await update { review = try await session.previewSite(library, site: site) } }
                }.parkSettingsDisclosure()
              }
              Button { repository = [] } label: { Label(tr("取消"), systemImage: "xmark") }.parkNeutralRow()
            }
          }
        }
        ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
          Group {
            if selecting { selectionRow(row) }
            else { managedRow(row, index: index) }
          }.alignmentGuide(.listRowSeparatorLeading) { _ in 44 }
            .parkListRow(.regular)
            .moveDisabled(selecting || measuring || checking || busy)
        }.onMove { indices, destination in
          guard !selecting, !measuring, !checking, !busy, indices.count == 1, let index = indices.first else { return }
          let target = destination > index ? destination - 1 : destination
          if target != index { move(index, target - index) }
        }
      }.parkInsetList().disabled(checking)
        .refreshable {
          guard !busy, !selecting, !measuring, !checking else { return }
          checkUpdates()
          await updater.waitForCheck()
        }
    }.nextCanvas().disabled(busy || !updater.installing.isEmpty)
    .onChange(of: updater.installing.isEmpty) { _, ready in
      if ready, !busy { Task { await update {} } }
    }
    .sheet(item: $editingSite, onDismiss: { Task { await update {} } }) { site in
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
        if autoCheck, !Task.isCancelled, !busy, !measuring, !selecting { checkUpdates() }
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
    .alert(tr("删除站点「{name}」？").replacingOccurrences(of: "{name}", with: pendingDeletion?.name ?? ""),
           isPresented: Binding(get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } }),
           presenting: pendingDeletion) { site in
      Button(tr("取消"), role: .cancel) {}
      Button(tr("删除"), role: .destructive) {
        Task { await update {
          defer { changed(sites: [site.id]) }
          try await session.deleteSite(library, site: site)
        } }
      }
    } message: { site in
      Text(tr("会清除该站点的设置、登录信息和标签词包。收藏、阅读进度和下载会保留。")
           + "\n" + tr(site.thirdParty ? "重新安装需要原站点插件地址。" : "可在右上角的「更多」菜单中恢复内置版本。"))
    }
    .alert(tr("恢复内置版本"),
           isPresented: Binding(get: { pendingRestore != nil }, set: { if !$0 { pendingRestore = nil } }),
           presenting: pendingRestore) { site in
      Button(tr("取消"), role: .cancel) {}
      Button(tr("恢复")) {
        Task { await update {
          try await session.restoreRemovedSite(library, site: site)
          changed(sites: [site.id])
        } }
      }
    } message: { site in Text(site.name) }
    .alert(tr("更新全部"), isPresented: Binding(get: { pendingBatch != nil }, set: { if !$0 { pendingBatch = nil } }),
           presenting: pendingBatch) { snapshot in
      Button(tr("取消"), role: .cancel) {}
      Button(tr("更新全部")) { Task { await install(snapshot) } }
    } message: { snapshot in Text(snapshot.map { $0.summary(tr) }.joined(separator: "\n\n")) }
    .alert(tr("更新"), isPresented: Binding(get: { pendingUpdate != nil }, set: { if !$0 { pendingUpdate = nil } }),
           presenting: pendingUpdate) { item in
      Button(tr("取消"), role: .cancel) {}
      Button(tr("更新")) { Task { await install([item]) } }
    } message: { item in Text(item.summary(tr)) }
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
        updater.invalidate()
        displayOrder.clear()
        NotificationCenter.default.post(name: .parkSiteOrderChanged, object: nil)
      } } }
    } message: { Text(tr("将替换当前手动排列的站点顺序，是否继续？")) }
  }

  private func changed(sites: [String] = []) {
    displayOrder.clear()
    if sites.isEmpty {
      NotificationCenter.default.post(name: .parkSiteOrderChanged, object: nil)
    } else {
      sites.forEach { HomePreviewCache.clear(site: $0) }
      NotificationCenter.default.post(name: .parkHomeSiteVisibilityChanged, object: sites)
    }
    updater.invalidate()
  }

  private func edit(_ action: String, _ category: String? = nil) {
    let sites = chosen
    Task { await update {
      defer { changed(sites: action == "uninstall" ? sites.filter(\.thirdParty).map(\.id) : []) }
      try await session.editSites(library, sites: sites, action: action, category: category)
      selecting = false
      selected.removeAll()
    } }
  }

  private func checkUpdates() {
    updater.check(load: { [session, library] in try await session.siteUpdates(library) }, message: siteMessage)
  }

  private func install(_ items: [ProgressSession.SiteUpdate]) async {
    guard !busy else { return }
    await update {
      do {
        _ = try await installSiteUpdates(items, session: session, library: library)
        displayOrder.clear()
      } catch Updates.InstallError.changed {
        ParkToastCenter.shared.show(tr("站点已变化，请重新检查更新"))
      }
    }
  }

  private func move(_ index: Int, _ offset: Int) {
    guard rows.indices.contains(index + offset) else { return }
    let key = rows[index].id, anchor = rows[index + offset].id
    Task { await update {
      try await session.moveSite(library, key: key, anchor: anchor, after: offset > 0)
      updater.invalidate()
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
      (rows, removedSites) = try await session.siteManagement(library)
      failed = false
    } catch {
      if !Task.isCancelled {
        failed = true
        if let current = try? await session.siteManagement(library) {
          (rows, removedSites) = current
          selected.formIntersection(rows.map(\.id))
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
        ViewThatFits(in: .horizontal) {
          Button(tr("恢复默认顺序")) { confirm = true }.parkSecondary().controlSize(.large).fixedSize()
          Button { confirm = true } label: { ParkControlIcon(symbol: "arrow.counterclockwise") }
            .parkRoundButton().accessibilityLabel(tr("恢复默认顺序"))
        }
      }.parkHeader()
      if failed {
        Button { retry += 1 } label: {
          Label(tr("重试"), systemImage: "arrow.clockwise").frame(maxWidth: .infinity)
        }.parkSecondary().controlSize(.large).padding(.horizontal, ParkGap.page)
      }
      List {
        ForEach(Array(rows.enumerated()), id: \.element) { index, id in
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
          }.buttonStyle(.borderless).parkListRow(.regular)
        }.onMove { offsets, destination in
          var updated = rows
          updated.move(fromOffsets: offsets, toOffset: destination)
          if rows != updated { save(updated) }
        }
      }.parkInsetList()
    }.nextCanvas()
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

/// A list row must only exist when a concrete update is available.
@MainActor struct BundledSiteUpdateAction: View {
  let session: ProgressSession
  let library: SourceLibrary
  let offer: ProgressSession.SiteReview
  let tr: (String) -> String
  @State private var confirming = false
  @State private var installing = false
  @State private var failed = false

  var body: some View {
    VStack(spacing: 8) {
      let action = tr(offer.replacesPersonalSite ? "改用内置版本" : "恢复内置版本")
      Button { confirming = true } label: {
        Label(action + " · " + offer.version, systemImage: "arrow.counterclockwise")
          .multilineTextAlignment(.center)
      }.parkNeutralRow().disabled(installing || !library.siteUpdater.installing.isEmpty || library.siteUpdater.checking(offer.id))
      .accessibilityIdentifier("site-bundled-update")
      .alert(action, isPresented: $confirming) {
        Button(tr("取消"), role: .cancel) {}
        Button(action) {
          installing = true
          failed = false
          Task {
            defer { installing = false }
            do {
              try await library.siteUpdater.installBundled(offer.id) {
                try await session.installSite(library, review: offer)
              }
              notifySiteUpdates([offer.id])
              ParkToastCenter.shared.show(tr("已恢复"))
            } catch { failed = true }
          }
        }.accessibilityIdentifier("confirm-bundled-update")
      } message: {
        let versions = (offer.existingVersion.map { $0 + " → " } ?? "") + offer.version
        let note = offer.replacesPersonalSite ? [tr("将替换当前插件，并改用内置站点的更新来源。")] :
          offer.isRollback ? [tr("将回退到内置的旧版插件。恢复后仍可检查在线更新。")] : []
        Text(([offer.name + " · " + versions] + note + offer.domains).joined(separator: "\n"))
      }
      if installing { ProgressView() }
      if failed { Text(tr("官方站点更新失败")).font(.callout).foregroundStyle(.secondary) }
    }
  }
}


private extension ProgressSession.SiteUpdate {
  var versionChange: String { existingVersion + " → " + version }
  func summary(_ tr: (String) -> String) -> String {
    name + " · " + versionChange + "\n" + tr(thirdParty ? "第三方站点" : "官方站点仓库") + " · " + host
  }
}

@MainActor private func notifySiteUpdates(_ keys: [String]) {
  keys.forEach { HomePreviewCache.clear(site: $0) }
  NotificationCenter.default.post(name: .parkHomeSiteVisibilityChanged, object: keys)
}

@MainActor private func installSiteUpdates(_ items: [ProgressSession.SiteUpdate], session: ProgressSession,
                                           library: SourceLibrary) async throws -> Set<String> {
  try await library.siteUpdater.install(items, apply: { item in
    try await session.installUpdate(library, update: item)
  }, changed: notifySiteUpdates)
}

/// Keep the menu reachable even when the site can't load its catalog.
@MainActor struct SitePluginMenu<Actions: View>: View {
  let session: ProgressSession
  let library: SourceLibrary
  let key: String
  let incognito: Bool
  let tr: (String) -> String
  @ViewBuilder let actions: () -> Actions
  @State private var pending: ProgressSession.SiteUpdate?
  @State private var visible = false

  private var updater: SiteUpdateModel<ProgressSession.SiteUpdate> { library.siteUpdater }
  private var offer: ProgressSession.SiteUpdate? { updater.offer(key) }
  private var installing: Bool { updater.installing.contains(key) }
  private var checking: Bool { updater.checking(key) }
  private var action: String {
    if installing { return tr("正在更新站点插件") }
    if checking { return tr("正在检查更新…") }
    if let offer { return tr("更新插件") + " · " + offer.version }
    return tr("检查插件更新")
  }

  var body: some View {
    Menu {
      if Actions.self != EmptyView.self {
        actions()
        Divider()
      }
      Button {
        if let offer { pending = offer } else { check(automatic: false) }
      } label: {
        Label(action, systemImage: offer == nil ? "arrow.triangle.2.circlepath" : "arrow.down.circle")
      }
      .accessibilityIdentifier("site-plugin-update")
      .disabled(checking || !updater.installing.isEmpty)
      if offer != nil, updater.failed(key), !installing, !checking {
        Button { check(automatic: false) } label: {
          Label(tr("重新检查插件更新"), systemImage: "arrow.triangle.2.circlepath")
        }.disabled(!updater.installing.isEmpty)
      }
    } label: {
      if checking || installing {
        ProgressView().controlSize(.small).tint(.primary)
      } else {
        ParkControlIcon(symbol: "ellipsis")
          .overlay(alignment: .topTrailing) {
            if offer != nil {
              Circle().fill(.tint).frame(width: 7, height: 7).padding(6)
                .accessibilityHidden(true).allowsHitTesting(false)
            }
          }
      }
    }
    .parkRoundButton()
    .accessibilityLabel(tr("更多"))
    .accessibilityValue(offer != nil || checking || installing ? action : "")
    .accessibilityHint(offer == nil ? "" : tr("有可用的插件更新"))
    .accessibilityIdentifier("site-more")
    .onAppear { visible = true }
    .onDisappear { visible = false; pending = nil }
    .task(id: key) {
      guard !incognito, updater.shouldCheck(key),
            let preferences = try? await session.privacySettings(), preferences.autoSourceUpdates == true,
            !Task.isCancelled, updater.shouldCheck(key) else { return }
      check(automatic: true)
    }
    .alert(tr("更新插件"), isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
           presenting: pending) { item in
      Button(tr("取消"), role: .cancel) {}
      Button(tr("更新")) { Task { await install(item) } }
    } message: { item in Text(item.summary(tr)) }
  }

  private func check(automatic: Bool) {
    updater.checkSite(key, load: { [session, library, key] in
      try await session.siteUpdates(library, key: key)
    }, message: { _ in "无法检查插件更新，请重试" }) { outcome in
      guard !automatic, visible else { return }
      switch outcome {
      case .available(let item): pending = item
      case .current: ParkToastCenter.shared.show(tr("站点已是最新版本"))
      case .failed(let message): ParkToastCenter.shared.show(tr(message))
      }
    }
  }

  private func install(_ item: ProgressSession.SiteUpdate) async {
    do {
      let changed = try await installSiteUpdates([item], session: session, library: library)
      ParkToastCenter.shared.show(tr(changed.contains(item.id) ? "已更新" : "插件更新失败，请重试"))
    } catch SiteUpdateModel<ProgressSession.SiteUpdate>.InstallError.changed {
      ParkToastCenter.shared.show(tr("站点已变化，请重新检查更新"))
    } catch {
      if !Task.isCancelled { ParkToastCenter.shared.show(tr("插件更新失败，请重试")) }
    }
  }
}

