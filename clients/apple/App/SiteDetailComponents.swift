import ParkCore
import SwiftUI

@MainActor struct StoredSiteDetails: View {
  let session: ProgressSession
  let source: String
  let workId: String
  let title: String
  let locale: String
  let incognito: Bool
  let tr: (String) -> String
  let back: () -> Void
  @State private var site: InstalledSite?
  @State private var failed = false
  @State private var retry = 0

  var body: some View {
    Group {
      if let site, let library = InstalledSources.library {
        SiteDetails(
          session: session, library: library, site: site, workId: workId, preview: nil,
          locale: locale, incognito: incognito, tr: tr, close: back)
      } else {
        VStack(spacing: 8) {
          HStack(spacing: 10) {
            ParkBack(tr("返回"), action: back)
            Text(title).font(.headline).lineLimit(2)
            Spacer(minLength: 0)
            if failed, let library = InstalledSources.library {
              SitePluginMenu(session: session, library: library, key: source, incognito: incognito, tr: tr) { EmptyView() }
                .onChange(of: library.siteUpdater.revision(source)) { retry += 1 }
            }
          }.parkHeader()
          if failed {
            ParkEmptyState(icon: "arrow.clockwise", title: tr("站点加载失败，请重试"), actionTitle: tr("重试"), action: { retry += 1 })
          } else { ProgressView().frame(maxHeight: .infinity) }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
      }
    }.task(id: retry) {
      if site != nil { return }
      failed = false
      do {
        guard let library = InstalledSources.library,
          let found = try await session.sites(library).first(where: {
            $0.key == source && $0.detail
          })
        else { throw SiteReadError.malformed }
        site = found
      } catch { if !Task.isCancelled { failed = true } }
    }
  }
}

struct SiteActionLabel: View {
  let title: String
  let symbol: String
  let tint: Color
  var body: some View {
    HStack(spacing: 7) {
      Image(systemName: symbol).foregroundStyle(tint).frame(width: 20)
      Text(title).foregroundStyle(.primary).multilineTextAlignment(.leading)
    }.font(.subheadline.weight(.semibold)).padding(.horizontal, 14).frame(minHeight: 46)
     .contentShape(Capsule()).parkGlass(in: Capsule(), interactive: true)
  }
}

struct DetailDisclosure: View {
  let title: String
  let symbol: String
  @Binding var expanded: Bool

  var body: some View {
    Button { expanded.toggle() } label: {
      HStack(spacing: 12) {
        Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 24)
        Text(title).font(.headline).multilineTextAlignment(.leading)
        Spacer(minLength: 0)
        Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.footnote.bold()).foregroundStyle(.secondary)
      }.frame(minHeight: 44).contentShape(Rectangle())
    }.buttonStyle(.plain).accessibilityAddTraits(expanded ? .isSelected : [])
  }
}

struct DetailSection<Content: View>: View {
  let title: String
  @Binding var expanded: Bool
  var symbol: String = "tag.fill"
  @ViewBuilder let content: () -> Content
  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      DetailDisclosure(title: title, symbol: symbol, expanded: $expanded)
      if expanded { Divider(); content() }
    }.padding(.horizontal, 8).erokoPanel(6)
  }
}

struct FavoriteFolder: Identifiable, Hashable {
  let id: Int64
  let name: String
}

struct FavoriteFolderSelection: View {
  let folders: [FavoriteFolder]
  let saving: Bool
  let failed: Bool
  let tr: (String) -> String
  let cancel: () -> Void
  let save: ([Int64]) -> Void
  @State private var selected = Set<Int64>()

  var body: some View {
    ErokoSheet(title: tr("收藏到"), closeTitle: tr("取消"), close: { if !saving { cancel() } }) {
      if saving { ProgressView() }
      else { Button(tr("确定")) { save(selected.sorted()) } }
    } content: {
      List {
        if failed { Text(tr("保存失败，请重试")).foregroundStyle(.secondary) }
        ForEach(folders) { folder in
          Toggle(isOn: Binding(get: { selected.contains(folder.id) }, set: { enabled in
            if enabled { selected.insert(folder.id) } else { selected.remove(folder.id) }
          })) { Label(folder.name, systemImage: "folder").foregroundStyle(.primary, .secondary) }
        }
      }.parkInsetList()
    }.parkCompactSheet().disabled(saving).interactiveDismissDisabled(saving)
  }
}

enum DetailLink {
  case author(String, String)
  case search(DetailSearchTag)
  case editions(String)
  case related(SiteWork)
}

enum DetailDestination: Hashable, Identifiable {
  case similar(source: String, id: String, title: String)
  case existing(source: String, id: String, title: String)
  case category([FavoriteFolder])
  var id: Self { self }
}
