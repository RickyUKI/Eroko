import ParkCore
import SwiftUI
import ImageIO
#if os(macOS)
import AppKit
#else
import UIKit
#endif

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
          ParkTitleBar(backTitle: tr("返回"), title: title, back: back)
          if failed {
            ParkEmptyState(icon: "arrow.clockwise", title: tr("站点加载失败，请重试"), actionTitle: tr("重试"), action: { retry += 1 })
            if let library = InstalledSources.library {
              BundledSiteUpdateButton(session: session, library: library, key: source, tr: tr) {
                failed = false
                retry += 1
              }
            }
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

private struct DetailDisclosure: View {
  let title: String
  let symbol: String
  @Binding var expanded: Bool
  @Environment(\.colorScheme) private var scheme

  var body: some View {
    Button { expanded.toggle() } label: {
      HStack(spacing: 12) {
        Image(systemName: symbol).foregroundStyle(NextTheme.tint(scheme)).frame(width: 24)
        Text(title).font(.headline).multilineTextAlignment(.leading)
        Spacer(minLength: 0)
        Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.footnote.bold()).foregroundStyle(.secondary)
      }.frame(minHeight: 44).contentShape(Rectangle())
    }.buttonStyle(.plain).accessibilityAddTraits(expanded ? .isSelected : [])
  }
}

private struct DetailSection<Content: View>: View {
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

private struct FavoriteFolder: Identifiable, Hashable {
  let id: Int64
  let name: String
}

private struct FavoriteFolderSelection: View {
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
          })) { Label(folder.name, systemImage: "folder") }
        }
      }.parkInsetList()
    }.parkCompactSheet().disabled(saving).interactiveDismissDisabled(saving)
  }
}

private enum DetailLink {
  case author(String, String)
  case search(DetailSearchTag)
  case editions(String)
  case related(SiteWork)
}

private enum DetailDestination: Hashable, Identifiable {
  case similar(source: String, id: String, title: String)
  case existing(source: String, id: String, title: String)
  case category([FavoriteFolder])
  var id: Self { self }
}

@MainActor struct SiteDetails: View {
  @Environment(BroadcastRecorder.self) private var recorder
  @Environment(\.blurCovers) private var blurCovers
  let session: ProgressSession
  let library: SourceLibrary
  let site: InstalledSite
  let workId: String
  let preview: SiteWork?
  let locale: String
  let incognito: Bool
  let tr: (String) -> String
  var startChapter: String? = nil
  var openedDetail: SiteWork? = nil
  var openedEvent: String? = nil
  let close: () -> Void
  @State private var detail: SiteWork?
  @State private var work: LibraryWork?
  @State private var chapter: ChapterKey?
  @State private var detail91: Detail91Player?
  @State private var novelAnchor: NovelReaderAnchor?
  @State private var previewPage: Int?
  @State private var previewsExpanded = false
  @State private var previewPager = PreviewPager()
  @State private var previewAttempt = 0
  @State private var lastPreviewAttempt = 0
  @State private var translationPage = TranslationPage()
  @Environment(\.autoTranslateContent) private var automaticTranslation
  @Environment(\.privacyObscured) private var translationObscured
  @State private var previewBusy = false
  @State private var previewError: String?
  @State private var resumedChapter: String?
  @State private var progressReady = false
  @State private var progressFailed = false
  @State private var progressAttempt = 0
  @State private var article: [SiteArticleBlock] = []
  @State private var selectedBlock: Int?
  @State private var link: DetailLink?
  @State private var titleScrolledAway = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var destination: DetailDestination?
  @State private var dictionary: SearchDictionary?
  @State private var dictionaryRevision = 0
  @State private var tagsExpanded = false
  @State private var playingGame = false
  @State private var browsingGameResources = false
  @State private var browsingVoice = false
  @State private var downloadSheet = false
  @State private var saving = false
  @State private var saveFailed = false
  @State private var favoriteRevision = 0
  @State private var showInteractions = false
  @State private var favoriteReadFailed = false
  private struct CoverRequest: Equatable {
    let work: String
    let keys: [ParkImageKey]
    let attempt: Int
    let verification: Int
  }
  @State private var coverPixels: CGImage?
  @State private var deliveredCover: CoverRequest?
  @State private var coverComplete = false
  @State private var imageGate: SiteImageVerification?
  private struct ImageSheet: Identifiable {
    let id = UUID()
    let verification: SiteImageVerification
  }
  @State private var imageSheet: ImageSheet?
  @State private var imageIssue: String?
  @State private var imageFailed = false
  @State private var problem: String?
  @State private var inspectOriginal = false
  @State private var attempt = 0
  @State private var imageAttempt = 0
  @State private var prompt = SitePrompt()

  private var showingContent: Bool {
    link != nil || (detail != nil && (selectedBlock != nil || browsingVoice)) || playingGame ||
      (work != nil && (browsingGameResources || chapter != nil))
  }

  private func closeContent() {
    if link != nil { link = nil }
    else if selectedBlock != nil { selectedBlock = nil }
    else if browsingVoice { browsingVoice = false }
    else if browsingGameResources { browsingGameResources = false }
    else if playingGame { playingGame = false }
    else if chapter != nil {
      if detail91?.started == true {
        detail91?.close()
        detail91 = nil
      }
      chapter = nil
      previewPage = nil
      progressAttempt += 1
    }
  }

  var body: some View {
    ParkPush(isPresented: showingContent, back: closeContent) {
      details
    } destination: {
      content
    }
    .onDisappear {
      // A successful handoff belongs to the reader until closeContent().
      if detail91?.started != true || !showingContent {
        detail91?.close()
        detail91 = nil
      }
    }
    .onReceive(NotificationCenter.default.publisher(for: .parkFavoritesChanged)) { event in
      guard let ids = event.object as? Set<LibraryWorkID>, !ids.isEmpty else { return }
      if work.map({ ids.contains($0.libraryID) }) ?? true { favoriteRevision += 1 }
    }
  }

  @ViewBuilder private var content: some View {
    if let link {
      switch link {
      case .author(let address, let label):
        AnyView(ContentLinkDestination(session: session, library: library, site: site, address: address, locale: locale,
          incognito: incognito, tr: tr, authorLabel: label, close: closeContent))
      case .search(let tag):
        AnyView(SourceResults(session: session, library: library, site: site, locale: locale, incognito: incognito,
          tr: tr, startingTag: tag, close: closeContent))
      case .editions(let code):
        AnyView(AggregateSearchPage(session: session, locale: locale, incognito: incognito, tr: tr,
          back: closeContent, initialKeyword: code, category: site.category))
      case .related(let selected):
        AnyView(SiteDetails(session: session, library: library, site: site, workId: selected.id, preview: selected,
          locale: locale, incognito: incognito, tr: tr, close: closeContent).id(selected.id))
      }
    } else if let index = selectedBlock, let detail {
      ArticleGallery(session: session, library: library, site: site.key, work: detail,
        blocks: article, selection: index, tr: tr, select: { selectedBlock = $0 })
    } else if browsingVoice, let detail {
      VoiceDirectoryPage(session: session, library: library, site: site.key, work: detail,
        folder: detail.voiceRoot, incognito: incognito, tr: tr, back: closeContent,
        artwork: cover, masked: detail.coverBlurred == true || preview?.coverBlurred == true,
        playSingle: detail.voiceRoot?.type != "directory")
    } else if browsingGameResources, let work {
      GameResourcePage(session: session, library: library, work: work, tr: tr, back: closeContent)
    } else if playingGame {
      SiteGame(session: session, library: library, site: site.key, work: workId, tr: tr, back: closeContent)
    } else if let chapter, let work {
      if work.media == "novel" {
        NovelReader(
          session: session, key: chapter, work: work, incognito: incognito, locale: locale,
          showBack: true, tr: tr,
          back: closeContent, library: library, changeChapter: { self.chapter = $0 }, navigationAnchor: $novelAnchor
        ).id(chapter)
      } else if work.media == "video" {
        MovieReader(
          key: chapter,
          title: work.chapters.first { $0.id == chapter.chapterId }?.title ?? work.title,
          incognito: incognito,
          showBack: true, tr: tr, back: closeContent, library: library, liveStream: liveKey != nil,
          launched91: detail91?.started == true ? detail91 : nil,
          playbackStore: session
        ).id(chapter)
      } else {
        PageReader(
          incognito: incognito, tr: tr, session: session, key: chapter, work: work, showBack: true,
          back: closeContent, library: library, initialPage: previewPage,
          imagePreviews: work.chapters.count == 1 ? detail?.thumbnails ?? [] : [],
          changeChapter: { next in previewPage = nil; self.chapter = next }
        ).id(chapter)
      }
    }
  }

  private func changeFavorite(to favorite: Bool, checkSimilar: Bool, categories: [Int64]? = nil) {
    guard let detail, !saving else { return }
    saving = true
    saveFailed = false
    Task { @MainActor in
      defer { saving = false }
      do {
        if favorite, checkSimilar,
          let match = try await session.similarFavorite(source: site.key, id: detail.id, title: detail.title) {
          destination = .similar(source: match.source, id: match.id, title: match.title)
          return
        }
        if favorite, categories == nil, try await session.favoritePreferences().askCategoryOnFavorite == true {
          let folders = try await session.shelfCategories().map { FavoriteFolder(id: $0.id, name: $0.name) }
          if !folders.isEmpty { destination = .category(folders); return }
        }
        self.work = try await session.openSiteWork(library, site: site, item: detail, incognito: incognito,
          favorite: favorite, categories: categories)
        destination = nil
      } catch { if !Task.isCancelled { saveFailed = true } }
    }
  }

  private func searchDetail(_ tag: DetailSearchTag) {
    link = .search(tag)
  }

  private func tagRow(_ tag: DetailSearchTag, link: String? = nil, isAuthor: Bool = false) -> some View {
    DetailTagRow(session: session, library: library, site: site, tag: tag, locale: locale,
      localText: dictionary?.translation(name: tag.name, namespace: tag.namespace), tr: tr, translationPage: translationPage,
      isAuthor: isAuthor, canOpen: link != nil || site.search == true) {
        if let link { self.link = .author(link, tag.name) } else { searchDetail(tag) }
      }
  }

  private var coverRequest: CoverRequest {
    let cache = ParkArtwork.shared
    let urls = detail?.coverAddresses(source: site.key, preview: preview) ?? []
    let keys = urls.map {
      ParkImageKey(session: session.artworkID, source: site.key, address: $0, size: 1200, revision: cache.revision(for: site.key))
    }
    return CoverRequest(work: workId, keys: keys, attempt: imageAttempt, verification: cache.verificationID(site.key))
  }

  private var cover: CGImage? {
    guard deliveredCover?.work == workId, deliveredCover?.keys == coverRequest.keys else { return nil }
    return coverPixels
  }

  private func loadCover(_ request: CoverRequest) async {
    if coverComplete, cover != nil { return }
    let cache = ParkArtwork.shared
    let placeholder = cover ?? request.keys.lazy.compactMap { cache.preview(for: $0) }.first
    deliveredCover = request
    coverPixels = placeholder
    coverComplete = false
    imageFailed = false
    imageGate = nil
    imageIssue = nil
    guard !request.keys.isEmpty else { return }
    var challenged: String?
    var blocked = Set<String>()
    for key in request.keys {
      let host = URL(string: key.address)?.host?.lowercased() ?? ""
      guard !blocked.contains(host) else { continue }
      do {
        let pixels = try await cache.image(for: key) { [session, library] in
          try await remoteImage(session, library: library, source: key.source, address: key.address, size: key.size)
        }
        guard !Task.isCancelled, request == coverRequest else { return }
        coverPixels = pixels
        coverComplete = true
        return
      } catch {
        guard !Task.isCancelled, request == coverRequest else { return }
        switch error {
        case SourceFailure.ConfirmationRequired:
          if challenged == nil { challenged = key.address }
          blocked.insert(host)
        case SourceFailure.FirewallBlocked, SourceFailure.AddressRejected, SourceFailure.Proxy, SourceFailure.Dns:
          imageIssue = siteMessage(error)
          blocked.insert(host)
        default: break
        }
      }
    }
    if let challenged {
      let gate = try? await session.imageVerification(library, source: site.key, address: challenged)
      guard !Task.isCancelled, request == coverRequest else { return }
      imageGate = gate
      imageIssue = siteMessage(SourceFailure.ConfirmationRequired)
    }
    imageFailed = true
  }

  private func openImageVisit(_ gate: SiteImageVerification) {
    if case .external(let visit) = gate, !visit.active {
      imageAttempt += 1
      return
    }
    imageSheet = ImageSheet(verification: gate)
  }

  private func finishImageVisit(_ success: Bool) {
    imageSheet = nil
    if success { ParkArtwork.shared.verified(source: site.key) }
  }

  @State private var showRecordings = false

  @State private var fullDescription = false
  private var category: AppleCategoryOption? { appleCategoryOptions.first { $0.id == site.category } }

  @Environment(\.sizeCategory) private var textSize
  @Environment(\.colorScheme) private var scheme
  @State private var presentingArtwork = false

  private func masked(_ item: SiteWork) -> Bool {
    blurCovers || item.coverBlurred == true || preview?.coverBlurred == true
  }

  private var liveKey: ChapterKey? {
    guard let work, work.contentDomain == "live", work.media == "video", site.nativeVideo else { return nil }
    return ChapterKey(source: site.key, workId: work.workId, chapterId: "_")
  }

  private func artwork(_ item: SiteWork, ratio: CGFloat) -> some View {
    Color.clear.aspectRatio(ratio, contentMode: .fit)
      .background(NextTheme.muted(scheme).opacity(0.08))
      .overlay {
        if let cover {
          Button {
            if let liveKey { chapter = liveKey } else { presentingArtwork = true }
          } label: {
            Image(decorative: cover, scale: 1).resizable().scaledToFit()
              .blur(radius: masked(item) ? 22 : 0)
              .frame(maxWidth: .infinity, maxHeight: .infinity)
              .contentShape(Rectangle())
              .overlay {
                if liveKey != nil {
                  Image(systemName: "play.circle.fill").font(.largeTitle)
                    .foregroundStyle(.white).shadow(radius: 4).allowsHitTesting(false)
                }
              }
          }.buttonStyle(.plain).accessibilityLabel(Text(tr(liveKey == nil ? "查看图片" : "播放直播")))
        } else if imageFailed {
          if let imageGate {
            Button { openImageVisit(imageGate) } label: {
              VStack(spacing: 6) {
                Image(systemName: "checkmark.shield").font(.title2)
                Text(tr("去确认")).font(.footnote.weight(.medium))
              }.padding(8).frame(minWidth: 44, minHeight: 44)
            }.buttonStyle(.plain).accessibilityIdentifier("cover-verify")
          } else {
            Button { imageAttempt += 1 } label: { ParkControlIcon(symbol: "arrow.clockwise") }
              .parkRoundButton().accessibilityLabel(Text(tr("重试")))
          }
        } else if !coverRequest.keys.isEmpty {
          ProgressView()
        } else {
          let icon = ParkAspect.placeholderSymbol(mediaType: item.mediaKind ?? site.mediaType, category: site.category)
          Image(systemName: icon).font(.largeTitle).foregroundStyle(NextTheme.tint(scheme)).accessibilityHidden(true)
        }
      }
      .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
      .overlay(alignment: .bottomTrailing) {
        if cover != nil, let imageGate {
          Button { openImageVisit(imageGate) } label: { ParkControlIcon(symbol: "checkmark.shield") }
            .parkRoundButton().accessibilityLabel(Text(tr("去确认"))).padding(6)
        }
      }
      .sheet(item: $imageSheet) { selection in
        Group {
          switch selection.verification {
          case .site(let page): SiteVisit(playback: page, tr: tr, finish: finishImageVisit)
          case .external(let visit): SiteVisit(image: visit, tr: tr, finish: finishImageVisit)
          }
        }.opacity(translationObscured ? 0 : 1).accessibilityHidden(translationObscured)
      }
      .onChange(of: translationObscured) { _, hidden in if hidden { imageSheet = nil } }
      .onChange(of: ParkArtwork.shared.revision(for: site.key)) { imageSheet = nil }
      .sheet(isPresented: $presentingArtwork) {
        VStack(spacing: 0) {
          HStack {
            ParkBack(tr("返回")) { presentingArtwork = false }
            Text(item.title).font(.headline).lineLimit(2)
            Spacer(minLength: 0)
          }.parkHeader()
          if let cover {
            if masked(item) {
              Image(decorative: cover, scale: 1).resizable().scaledToFit().blur(radius: 32)
                .frame(maxWidth: .infinity, maxHeight: .infinity).accessibilityLabel(Text(item.title))
            } else {
              ErokoPicture(pixels: cover, title: item.title, open: nil)
            }
          }
        }.nextCanvas()
      }
  }

  private func workHeading(_ item: SiteWork, compact: Bool) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      if let category {
        Label(tr(category.label), systemImage: category.symbol)
          .font(.subheadline.weight(.semibold)).foregroundStyle(NextTheme.tint(scheme))
      }
      remote(item.title).font(compact ? .title2.bold() : .title.bold())
        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        .accessibilityAddTraits(.isHeader)
        .onGeometryChange(for: Bool.self) { proxy in
          proxy.frame(in: .scrollView).maxY <= 0
        } action: { titleScrolledAway = $0 }
      if let subtitle = item.subtitle, !subtitle.isEmpty, subtitle != item.title {
        remote(subtitle).font(.subheadline).foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
      }
      let metadata = ParkWorkMetadata.items(for: item, mediaType: item.mediaKind ?? site.mediaType, tr: tr)
      if !metadata.isEmpty {
        Text(metadata.joined(separator: "  ·  ")).font(.footnote.weight(.medium)).foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      if site.category != "live", let duration = ParkAspect.formatDuration(item.duration) {
        Label(duration, systemImage: "clock").font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
      }
      if let code = item.workCode, !code.isEmpty {
        Text(verbatim: code).font(.system(.footnote, design: .monospaced))
          .foregroundStyle(NextTheme.muted(scheme)).textSelection(.enabled)
      }
    }.frame(maxWidth: .infinity, alignment: .leading)
  }

  @ViewBuilder private func detailHeader(_ item: SiteWork) -> some View {
    let base = ParkAspect.defaultAspect(mediaType: item.mediaKind ?? site.mediaType, category: site.category)
    let raw = item.coverAspect ?? preview?.coverAspect
    let ratio = raw.map(ParkAspect.clamped) ?? (site.mediaType == "voice" ? 1 : base)
    let portrait = ratio <= 1.1
    if portrait && !textSize.isAccessibilityCategory && item.title.count < 62 {
      HStack(alignment: .top, spacing: 16) {
        artwork(item, ratio: ratio).frame(width: 116)
        workHeading(item, compact: true)
      }.frame(maxWidth: .infinity, alignment: .leading)
    } else {
      VStack(alignment: .leading, spacing: 16) {
        if !coverRequest.keys.isEmpty {
          artwork(item, ratio: ratio).frame(maxWidth: portrait ? 168 : 660)
            .frame(maxWidth: .infinity)
        }
        workHeading(item, compact: false)
      }
    }
    if imageFailed, cover == nil, let imageIssue {
      Label(tr(imageIssue), systemImage: imageGate == nil ? "info.circle" : "checkmark.shield")
        .font(.footnote).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  @ViewBuilder private func quickButtons(_ work: LibraryWork) -> some View {
    Button { changeFavorite(to: !work.favorite, checkSimilar: true) } label: {
      Label(tr(work.favorite ? "取消应用内收藏" : "应用内收藏"), systemImage: work.favorite ? "heart.fill" : "heart")
        .frame(maxWidth: .infinity)
    }.parkSecondary().controlSize(.large).foregroundStyle(work.favorite ? ParkTone.rose : Color.primary)
      .disabled(saving || favoriteReadFailed).accessibilityIdentifier("detail-favorite")
    if !work.chapters.isEmpty && (work.media == "comic" || work.media == "novel" || (work.media == "video" && site.nativeVideo)) {
      Button { downloadSheet = true } label: {
        Label(tr("下载"), systemImage: "arrow.down.circle").frame(maxWidth: .infinity)
      }.parkSecondary().controlSize(.large).accessibilityIdentifier("detail-download")
    }
    if site.interaction, detail?.interactionAvailable != false {
      Button { showInteractions = true } label: {
        Label(tr("原站互动"), systemImage: "bubble.left.and.bubble.right").frame(maxWidth: .infinity)
      }.parkSecondary().controlSize(.large)
    }
  }

  private func quickActions(_ work: LibraryWork, _ detail: SiteWork) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      if let liveKey {
        LiveCapturePanel(active: recorder.contains(work.libraryID), stopping: recorder.isStopping(work.libraryID),
          failed: recorder.failures.contains(work.libraryID), tr: tr, play: { chapter = liveKey }, toggle: {
            if recorder.contains(work.libraryID) { recorder.stop(work.libraryID) }
            else { recorder.start(library, work: work) }
          }, manage: { showRecordings = true }) {
            quickButtons(work)
          }
          .sheet(isPresented: $showRecordings) {
            BroadcastRecordings(session: session, tr: tr, back: { showRecordings = false }).parkModalRoot()
          }
      } else {
        ParkAdaptiveActions { quickButtons(work) }
      }
      if favoriteReadFailed {
        Button { favoriteRevision += 1 } label: { Label(tr("重试"), systemImage: "arrow.clockwise") }.parkSecondary()
      }
      if saveFailed { Label(tr("保存失败，请重试"), systemImage: "exclamationmark.circle").foregroundStyle(.secondary) }
    }.sheet(isPresented: $downloadSheet) {
      SiteDownload(session: session, library: library, detail: detail, work: work, tr: tr)
    }.sheet(isPresented: $showInteractions) {
      HistorySiteInteractions(work: work, session: session, library: library, tr: tr)
    }.task(id: favoriteRevision) {
      guard favoriteRevision > 0 else { return }
      do {
        let saved = try await session.isFavorite(source: work.source, work: work.workId)
        try Task.checkCancellation()
        self.work?.favorite = saved
        favoriteReadFailed = false
      } catch { if !Task.isCancelled { favoriteReadFailed = true } }
    }
  }

  @ViewBuilder private func specialActions(_ work: LibraryWork, _ detail: SiteWork) -> some View {
    if work.media == "tavern" {
      TavernResourceActions(session: session, library: library, site: site.key, item: detail, tr: tr).id(work.libraryID)
    }
    if work.media == "voice" {
      let folder = detail.voiceRoot?.type == "directory"
      Button { browsingVoice = true } label: {
        Label(tr(folder ? "打开目录" : "播放"), systemImage: folder ? "folder.fill" : "headphones")
          .frame(maxWidth: .infinity)
      }.parkPrimary()
    }
    if work.contentDomain == "onlineGame" && work.media == "game" {
      Button { playingGame = true } label: { Label(tr("开始游戏"), systemImage: "gamecontroller.fill").frame(maxWidth: .infinity) }.parkPrimary()
    }
    if site.gameResources {
      Button { browsingGameResources = true } label: {
        Label(tr("查看游戏资源"), systemImage: "shippingbox.fill").frame(maxWidth: .infinity)
      }.parkSecondary().controlSize(.large)
    }
  }

  @ViewBuilder private func descriptionPanel(_ item: SiteWork) -> some View {
    if let description = item.description, !description.isEmpty {
      let long = description.utf8.count > 320 || description.prefix(320).filter { $0 == "\n" }.count > 4
      VStack(alignment: .leading, spacing: 10) {
        HStack(spacing: 8) {
          Text(tr("描述")).font(.title3.bold()).accessibilityAddTraits(.isHeader)
          Spacer()
          if long {
            Button { fullDescription.toggle() } label: {
              Label(tr(fullDescription ? "收起" : "展开"), systemImage: fullDescription ? "chevron.up" : "chevron.down")
                .font(.subheadline.weight(.semibold)).frame(minHeight: 44)
            }
          }
        }
        remote(description).font(.body).lineSpacing(5).lineLimit(long && !fullDescription ? 5 : nil)
          .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
      }.frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  private var navigationBar: some View {
    HStack(spacing: 12) {
      ParkBack(tr("返回"), action: close)
      HStack(spacing: 8) {
        ParkSiteAvatar(key: site.key, name: site.name ?? site.key, brandColor: site.brandColor, size: 26)
        Text(titleScrolledAway ? (detail?.title ?? site.name ?? site.key) : (site.name ?? site.key))
          .font(.headline).lineLimit(1).truncationMode(.tail)
          .contentTransition(.opacity).animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: titleScrolledAway)
      }.frame(maxWidth: .infinity)
      TranslationControls(page: translationPage, tr: tr, compact: true).parkRoundButton()
    }.parkHeader()
  }

  @ViewBuilder private func launchActions(_ work: LibraryWork, detail: SiteWork) -> some View {
    if liveKey == nil, ["video", "comic", "novel"].contains(work.media), let first = work.chapters.first {
      let resume = work.chapters.first { $0.id == resumedChapter }
      let video = work.media == "video"
      let label = video ? (resume == nil ? "播放" : "继续播放") : (resume == nil ? "开始阅读" : "继续阅读")
      let open = {
        chapter = ChapterKey(source: site.key, workId: work.workId, chapterId: (resume ?? first).id)
      }
      let regular = Button(action: open) {
        Label(tr(label), systemImage: video ? "play.fill" : "book.fill").frame(maxWidth: .infinity)
      }.parkPrimary()
      Group {
        #if os(iOS)
        if let ticket = detail91, ticket.valid {
          Detail91Button(ticket: ticket, onPlay: { [weak ticket] in
            guard let ticket, detail91 === ticket else { return }
            guard !showingContent, progressReady, !translationObscured else {
              ticket.close()
              detail91 = nil
              return
            }
            open()
          }, onFailure: { [weak ticket] in
            if detail91 === ticket { detail91 = nil }
          })
          .id(ObjectIdentifier(ticket))
          .frame(maxWidth: .infinity).frame(height: 50).clipShape(Capsule())
          .disabled(translationObscured || showingContent)
        } else { regular }
        #else
        regular
        #endif
      }.disabled(!progressReady).accessibilityIdentifier("detail-open")
        .task(id: showingContent ? nil : progressAttempt) {
          guard !showingContent else { return }
          progressReady = false
          progressFailed = false
          do {
            let saved = try await session.lastReadChapter(source: site.key, work: work.workId)
            try Task.checkCancellation()
            resumedChapter = saved
            progressReady = true
          } catch { if !Task.isCancelled { progressFailed = true } }
        }
      if progressFailed {
        Button { progressAttempt += 1 } label: { Label(tr("重试"), systemImage: "arrow.clockwise") }.parkSecondary()
      }
    }
    specialActions(work, detail)
    quickActions(work, detail)
  }

  private var details: some View {
    VStack(alignment: .leading, spacing: 0) {
      navigationBar
      if let detail {
        ScrollView {
          VStack(alignment: .leading, spacing: 20) {
            detailHeader(detail)
            if let work {
              VStack(alignment: .leading, spacing: 10) { launchActions(work, detail: detail) }
                .multilineTextAlignment(.center)
            }
            descriptionPanel(detail)
            if detail.postLocked || detail.hasPostPreviews {
              Label(tr(detail.postLocked ? "受限内容，仅展示原站公开预览" : "公开预览，完整内容请到原站查看"),
                    systemImage: detail.postLocked ? "lock.fill" : "info.circle")
                .font(.subheadline).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("post-availability")
            }
            if !article.isEmpty {
              ArticleBody(session: session, library: library, site: site.key, title: detail.title,
                blocks: article, tr: tr, select: { selectedBlock = $0 })
            }
            if let work {
              SiteChapterDirectory(session: session, library: library, detail: detail, work: work, tr: tr,
                                   canDownload: work.media == "comic" || work.media == "novel" || work.media == "video" && site.nativeVideo,
                                   resumeID: resumedChapter) { row in
                  chapter = ChapterKey(source: site.key, workId: work.workId, chapterId: row.id)
              }
              if work.media == "comic", let first = work.chapters.first, !previewPager.items.isEmpty || previewPager.hasNext {
                DetailSection(title: tr("预览"), expanded: $previewsExpanded, symbol: "photo.stack.fill") {
                  let tiles = ForEach(Array(previewPager.items.enumerated()), id: \.offset) { ordinal, item in
                    let page = item.index.flatMap { $0 >= 0 ? $0 : nil } ?? ordinal
                    Button {
                      let target = work.chapters.first { $0.id == resumedChapter } ?? first
                      previewPage = page
                      chapter = ChapterKey(source: site.key, workId: work.workId, chapterId: target.id)
                    } label: {
                      VStack {
                        DetailThumbnail(session: session, library: library, source: site.key, item: item)
                        Text(String(UInt(page) + 1))
                      }
                    }.disabled(!progressReady)
                    .accessibilityLabel(tr("第 {value0} 页").replacingOccurrences(of: "{value0}", with: String(UInt(page) + 1)))
                    .onAppear {
                      if ordinal == previewPager.items.count - 1 && previewPager.automatic && previewPager.hasNext && !previewBusy && previewError == nil {
                        previewAttempt += 1
                      }
                    }
                  }
                  #if os(macOS)
                  ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: 8) { tiles }
                  }.frame(height: 124)
                  #else
                  LazyVGrid(columns: [GridItem(.adaptive(minimum: 82, maximum: 140))]) { tiles }
                  #endif
                  if previewPager.hasNext {
                    if let previewError { Text(tr(previewError)) }
                    else if previewPager.nextRemotePage > 1 && !previewPager.automatic {
                      Text(tr("本页没有新增预览，可继续加载")).font(.caption).foregroundColor(.secondary)
                    }
                    Button {
                      previewPager.startManually()
                      previewAttempt += 1
                    } label: { Label(tr(previewError == nil ? "加载更多预览" : "重试"), systemImage: "photo.badge.plus") }.parkSecondary().disabled(previewBusy)
                  }
                }.task(id: previewAttempt) {
                  guard previewAttempt != lastPreviewAttempt && previewsExpanded else { return }
                  lastPreviewAttempt = previewAttempt
                  await morePreviews()
                }
              }
            }
            if !detail.variants.isEmpty || detail.workCode?.isEmpty == false {
              Label(tr("其他版本"), systemImage: "square.stack.3d.up.fill").font(.headline)
              ForEach(detail.variants) { variant in
                Button { link = .related(variant) } label: {
                  Label(variant.editions?.isEmpty == false ? variant.editions!.joined(separator: " · ") : variant.title,
                        systemImage: "square.on.square").frame(maxWidth: .infinity)
                }.parkSecondary().controlSize(.large)
              }
              if let code = detail.workCode, !code.isEmpty {
                ParkAdaptiveActions {
                  if site.search == true {
                    Button { searchDetail(DetailSearchTag(name: code)) } label: {
                      Label(tr("站内查找版本"), systemImage: "magnifyingglass").frame(maxWidth: .infinity)
                    }.parkSecondary().controlSize(.large)
                  }
                  if site.category != nil {
                    Button { link = .editions(code) } label: {
                      Label(tr("跨站查找版本"), systemImage: "globe").frame(maxWidth: .infinity)
                    }.parkSecondary().controlSize(.large)
                  }
                }
              }
            }
            if let authors = detail.authors, !authors.isEmpty, !detail.searchTags.contains(where: { authors.contains($0.name) }) {
              Label(tr("作者"), systemImage: "person.circle.fill").font(.headline)
              ForEach(Array(authors.enumerated()), id: \.offset) { _, name in
                let tag = DetailSearchTag(name: name, keyword: detail.authorSearch?.keyword,
                  filters: detail.authorSearch?.filters ?? [:])
                tagRow(tag, link: detail.authorSearch?.url, isAuthor: true)
              }
            }
            if !detail.searchTags.isEmpty {
              DetailSection(title: tr("标签"), expanded: $tagsExpanded) {
                if (translationPage.override ?? automaticTranslation) && !translationObscured {
                  TagPackGuide(session: session, library: library, key: TagPackKey(source: site.key, locale: locale),
                               name: site.name ?? site.key, tr: tr)
                }
                ForEach(Array(detail.searchTags.enumerated()), id: \.offset) { _, tag in
                  tagRow(tag)
                }
              }
            }
            if site.comments && detail.allowsComments {
              DetailEntriesPanel(session: session, library: library, site: site, work: detail, kind: .comments,
                locale: locale, incognito: incognito, tr: tr, prompt: prompt, select: { link = .related($0) })
            }
            if (site.related && detail.relatedAvailable != false) || !detail.recommendations.isEmpty {
              DetailEntriesPanel(session: session, library: library, site: site, work: detail, kind: .related,
                locale: locale, incognito: incognito, tr: tr, prompt: prompt, select: { link = .related($0) })
            }
          }.frame(maxWidth: 760, alignment: .leading).frame(maxWidth: .infinity)
            .padding(.horizontal, ParkGap.page).padding(.top, 14).padding(.bottom, 32)
        }.parkScroll()
        .task(id: "\(site.key)/\(locale)/\(dictionaryRevision)") {
          let result = try? await session.tagDictionary(source: site.key, locale: locale)
          if !Task.isCancelled { dictionary = result }
        }
        .onReceive(NotificationCenter.default.publisher(for: .tagPackChanged)) { notification in
          if notification.object as? TagPackKey == TagPackKey(source: site.key, locale: locale) { dictionaryRevision += 1 }
        }
        .task(id: coverRequest) { [coverRequest] in await loadCover(coverRequest) }
      } else if let problem, site.key == "porn91", problem == siteMessage(SourceFailure.Parse),
                workId.wholeMatch(of: /[a-zA-Z0-9]{5,64}/) != nil {
        VStack(spacing: 12) {
          ParkEmptyState(icon: "exclamationmark.triangle", title: tr("没有读到这条视频的详情，请在站点网页中检查。"),
                         actionTitle: tr("重试"), action: { attempt += 1 })
          Button { inspectOriginal = true } label: {
            Label(tr("在应用内查看原页"), systemImage: "safari")
          }.parkSecondary().sheet(isPresented: $inspectOriginal) {
            Original91Page(session: session, library: library, work: workId, tr: tr)
          }
        }.padding(.horizontal, ParkGap.page)
      } else if let problem {
        SiteAccessIssue(session: session, library: library, site: site, locale: locale, tr: tr,
                        message: problem, retry: { attempt += 1 }).padding(.horizontal, ParkGap.page)
      } else {
        ProgressView(tr("加载中…")).frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
     .nextCanvas()
     .sheet(item: $destination) { target in
      switch target {
      case .similar(let source, let id, let title):
        VStack(spacing: 0) {
          ParkTitleBar(backTitle: tr("取消"), title: tr("书库中已有相似作品"), back: { destination = nil })
          ScrollView {
            VStack(spacing: 16) {
              ParkGlyph(name: "square.stack.3d.up.fill", tint: ParkTone.rose, size: 56)
              Text(title).font(.title3.bold()).multilineTextAlignment(.center)
              Text(source).font(.subheadline).foregroundStyle(.secondary)
              Button { destination = .existing(source: source, id: id, title: title) } label: {
                Label(tr("打开已有"), systemImage: "books.vertical").frame(maxWidth: .infinity)
              }.parkPrimary()
              Button { changeFavorite(to: true, checkSimilar: false) } label: {
                Label(tr("仍然收藏"), systemImage: "heart").frame(maxWidth: .infinity)
              }.parkSecondary().controlSize(.large)
              if saving { ProgressView() }
              if saveFailed { Text(tr("保存失败，请重试")) }
            }.erokoPanel(20).frame(maxWidth: 500).padding(ParkGap.page).frame(maxWidth: .infinity)
          }
        }.parkCanvas(ParkTone.rose).disabled(saving)
      case .existing(let source, let id, let title):
        AnyView(StoredSiteDetails(session: session, source: source, workId: id, title: title, locale: locale,
          incognito: incognito, tr: tr, back: { destination = nil })).parkModalRoot()
      case .category(let folders):
        FavoriteFolderSelection(folders: folders, saving: saving, failed: saveFailed, tr: tr,
          cancel: { destination = nil }, save: { changeFavorite(to: true, checkSimilar: false, categories: $0) })
      }
    }.task(id: attempt) {
      guard detail == nil else { return }
      problem = nil
      do {
        var ticket: Detail91Player?
        #if os(iOS)
        if site.key == "porn91", site.detail, site.nativeVideo, openedDetail == nil, startChapter == nil,
           let document = try? await session.original91Page(library, work: workId) {
          ticket = try? await Detail91Player.reserve(document, work: workId)
        }
        #endif
        defer { ticket?.close() }
        try Task.checkCancellation()
        let found: SiteWork
        if let openedDetail { found = openedDetail }
        else {
          found = try await prompt.perform(userRetry: attempt > 0) {
            try await session.siteDetail(library, site: site.key, id: workId, preview: preview, useListingPost: !site.detail, confirmation: $0)
          }
        }
        let opened = try await session.openSiteWork(
          library, site: site, item: found, incognito: incognito)
        if opened.media == "article" { article = try found.articleBlocks() }
        try Task.checkCancellation()
        if let openedEvent, startChapter == nil || opened.chapters.contains(where: { $0.id == startChapter }) {
          try await session.readSubscriptionEvent(openedEvent)
        }
        if let candidate = ticket, opened.media == "video", opened.workId == candidate.work,
           opened.chapters.count == 1, await candidate.prepareButton(label: tr("播放")) {
          try Task.checkCancellation()
          candidate.stopWaiting()
          detail91 = candidate
          ticket = nil
        }
        try Task.checkCancellation()
        work = opened
        previewPager = PreviewPager(local: found.thumbnails ?? [], remote: site.thumbnails, total: found.thumbnailsTotal)
        previewError = nil
        detail = found
        if let startChapter, work?.chapters.contains(where: { $0.id == startChapter }) == true {
          chapter = ChapterKey(source: site.key, workId: workId, chapterId: startChapter)
        }
      } catch { if !Task.isCancelled { problem = siteMessage(error) } }
    }.siteConfirmation(prompt, tr: tr)
  }

  private func remote(_ text: String) -> some View {
    RemoteText(original: text, dictionary: nil, session: session, library: library, locale: locale, page: translationPage)
  }

  private func morePreviews() async {
    previewBusy = true
    defer { previewBusy = false }
    previewError = nil
    if previewPager.appendLocal() { return }
    do {
      let batch = try await prompt.perform {
        try await session.siteThumbnails(library, site: site.key, work: workId, page: previewPager.nextRemotePage, confirmation: $0)
      }
      try Task.checkCancellation()
      previewPager.append(batch)
    } catch {
      if !Task.isCancelled { previewPager.stopAutomatic(); previewError = siteMessage(error) }
    }
  }
}

@MainActor private struct DetailTagRow: View {
  let session: ProgressSession
  let library: SourceLibrary
  let site: InstalledSite
  let tag: DetailSearchTag
  let locale: String
  let localText: String?
  let tr: (String) -> String
  let translationPage: TranslationPage
  let isAuthor: Bool
  let canOpen: Bool
  let open: () -> Void
  @State private var translating = false
  @State private var checkingSubscription = false
  @State private var checkFailed = false
  @State private var result: String?
  @State private var failed = false
  @State private var attempt = 0
  @State private var saving = false
  @State private var status: String?

  var body: some View {
    VStack(alignment: .leading) {
      HStack {
        let label = Group {
          if isAuthor { Text(tag.name) }
          else { RemoteText(original: tag.name, dictionary: localText, session: session, library: library, locale: locale, page: translationPage) }
        }
        if canOpen {
          Button(action: open) {
            HStack(spacing: 8) {
              Image(systemName: isAuthor ? "person.crop.circle.fill" : "number").foregroundStyle(ParkTone.iris)
              label.multilineTextAlignment(.leading)
              Spacer(minLength: 3)
              Image(systemName: "chevron.forward").font(.caption.bold()).foregroundStyle(.secondary)
            }.frame(minHeight: 44).contentShape(Rectangle())
          }.buttonStyle(.plain)
        } else { label; Spacer() }
        Menu { actions } label: { ParkControlIcon(symbol: "ellipsis") }
          .parkRoundButton().accessibilityLabel(tr("更多") + " · " + tag.name)
      }.contextMenu { actions }.disabled(saving)
      if saving { ProgressView() }
      if let status { Text(status).font(.caption) }
      if checkFailed {
        Text(tr("部分订阅检查失败，请查看订阅状态")).font(.caption)
        Button(tr("重试")) { checkSubscription(automatic: false) }
      }
    }.sheet(isPresented: $translating) {
      VStack(spacing: 0) {
        ParkTitleBar(backTitle: tr("关闭"), title: tr("划词翻译"), back: { translating = false })
          .keyboardShortcut(.cancelAction)
        ScrollView {
          VStack(alignment: .leading, spacing: 16) {
            Label(tag.name, systemImage: "tag.fill").font(.headline).textSelection(.enabled)
            Divider()
            if localText != nil { Text(tr("词库译文")).font(.caption).foregroundStyle(.secondary) }
            if let text = localText ?? result {
              Text(text).font(.title3).textSelection(.enabled)
              Button { copy(text) } label: {
                Label(tr("复制译文"), systemImage: "doc.on.doc").frame(maxWidth: .infinity)
              }.parkSecondary().controlSize(.large)
            } else if failed {
              Text(tr("翻译失败，请重试"))
              Button(tr("重试")) { attempt += 1 }.parkSecondary()
            } else { ProgressView() }
          }.erokoPanel(20).frame(maxWidth: 560, alignment: .leading).padding(ParkGap.page)
        }
      }.parkCanvas().task(id: attempt) {
        guard localText == nil else { return }
        failed = false
        do {
          let text = try await session.translateTag(tag.name, locale: locale, library: library)
          try Task.checkCancellation()
          result = text
        } catch { if !Task.isCancelled { failed = true } }
      }
    }
  }

  @ViewBuilder private var actions: some View {
    Button(tr("复制")) {
      copy(tag.name)
      status = tr("已复制「{label}」").replacingOccurrences(of: "{label}", with: tag.name)
    }
    Button(tr("翻译")) { result = nil; failed = false; translating = true }
    if site.subscriptionUpdates {
      Button(tr("订阅此标签更新")) {
        save {
          try await session.subscribeToTag(tag, source: site.key, library: library)
          status = tr("已添加更新订阅")
          checkSubscription(automatic: true)
        }
      }
    }
    blockButton(tag.name, prompt: "屏蔽「{label}」")
    if !tag.namespace.isEmpty {
      blockButton(tag.namespace + ":" + tag.name, prompt: "仅屏蔽「{label}」")
    }
  }

  private func blockButton(_ entry: String, prompt: String) -> some View {
    Button(tr(prompt).replacingOccurrences(of: "{label}", with: entry)) {
      save {
        try await session.blockTag(entry)
        status = tr("已屏蔽「{label}」，列表中将隐藏带有该标签的作品").replacingOccurrences(of: "{label}", with: entry)
      }
    }
  }

  private func checkSubscription(automatic: Bool) {
    guard !checkingSubscription else { return }
    checkingSubscription = true
    checkFailed = false
    Task {
      defer { checkingSubscription = false }
      do {
        // 订阅已保存，仅跳过自动基线检查，手动重试不受限制。
        if automatic, try await session.privacySettings().incognito == true { return }
        checkFailed = try await !session.checkSubscriptions(library, force: true)
      }
      catch { if !Task.isCancelled { checkFailed = true } }
    }
  }

  private func save(_ operation: @escaping @MainActor () async throws -> Void) {
    saving = true
    status = nil
    Task {
      defer { saving = false }
      do { try await operation() }
      catch { if !Task.isCancelled { status = tr("保存失败，请重试") } }
    }
  }

  private func copy(_ value: String) {
    #if os(macOS)
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(value, forType: .string)
    #else
    UIPasteboard.general.string = value
    #endif
  }
}

@MainActor private struct DetailThumbnail: View {
  let session: ProgressSession
  let library: SourceLibrary
  let source: String
  let item: SiteThumbnail
  @State private var image: CGImage?
  private struct Request: Equatable {
    let key: ParkImageKey
    let item: SiteThumbnail
    let verification: Int
  }

  var body: some View {
    let artwork = ParkArtwork.shared
    let key = ParkImageKey(session: session.artworkID, source: source, address: item.url,
                           size: 320, revision: artwork.revision(for: source))
    Group {
      if let image { Image(decorative: image, scale: 1).resizable().scaledToFit() }
      else { Image(systemName: "photo").foregroundStyle(.secondary) }
    }.frame(height: 90).accessibilityHidden(true)
    .id(item)
    .task(id: Request(key: key, item: item, verification: artwork.verificationID(source))) {
      image = nil
      do {
        let result: CGImage
        if let width = item.width, let height = item.height, width > 0, height > 0,
          item.offsetX != nil || item.offsetY != nil {
          let box = CGRect(x: item.offsetX ?? 0, y: item.offsetY ?? 0, width: width, height: height)
          result = try await artwork.tile(for: key, box: box) {
            try await session.siteImage(library, site: source, address: item.url)
          }
        } else {
          result = try await artwork.image(for: key) {
            try await remoteImage(session, library: library, source: source, address: item.url, size: key.size)
          }
        }
        try Task.checkCancellation()
        image = result
      } catch { }
    }
    .onDisappear { image = nil }
  }
}

@MainActor private struct ContentLinkDestination: View {
  @Environment(\.openURL) private var openURL
  let session: ProgressSession
  let library: SourceLibrary
  let site: InstalledSite
  let address: String
  let locale: String
  let incognito: Bool
  let tr: (String) -> String
  var authorLabel: String? = nil
  let close: () -> Void
  @State private var target: SiteLinkTarget?
  @State private var problem: String?
  @State private var attempt = 0
  @State private var prompt = SitePrompt()

  var body: some View {
    Group {
      switch target {
      case .work(let source, let id):
        SiteDetails(session: session, library: library, site: source, workId: id, preview: nil,
          locale: locale, incognito: incognito, tr: tr, close: close)
      case .search(let source, let url):
        SourceResults(session: session, library: library, site: source, locale: locale,
          incognito: incognito, tr: tr, startingLink: url, close: close)
      case .authorPlaylist(let source, let url):
        AuthorVideoDestination(session: session, library: library, site: source, url: url,
          author: authorLabel ?? url.lastPathComponent, locale: locale, incognito: incognito, tr: tr, close: close)
      default:
        VStack(spacing: 0) {
          ParkTitleBar(backTitle: tr("返回"), title: tr("详情"), back: close)
          ScrollView {
            if let problem {
              ParkEmptyState(icon: "link", title: tr(problem), actionTitle: tr("重试"), action: { attempt += 1 })
            } else { ProgressView().frame(maxWidth: .infinity, minHeight: 120) }
          }
        }.nextCanvas()
      }
    }.task(id: attempt) {
      guard target == nil else { return }
      problem = nil
      do {
        let result = try await prompt.perform {
          try await session.contentLink(library, source: site, address: address, confirmation: $0)
        }
        try Task.checkCancellation()
        if case .external(let url) = result {
          openURL(url) { opened in if opened { close() } else { problem = "无法打开原站" } }
        } else { target = result }
      } catch { if !Task.isCancelled { problem = siteMessage(error) } }
    }.siteConfirmation(prompt, tr: tr)
  }
}

// Queue display and native playback use distinct identities: a saved cursor is never a media timestamp.
private struct AuthorPlayRequest: Identifiable {
  let id = UUID()
  let list: AuthorVideoList
  let permission: AuthorPlaylistPermission
}

@MainActor private struct AuthorCurrentItem: View {
  let session: ProgressSession
  let list: AuthorVideoList
  @State private var seconds: Int64?
  var body: some View {
    VStack(alignment: .leading) {
      Text(list.author).font(.headline)
      if list.items.indices.contains(list.index) {
        Text(list.items[list.index].title)
        HStack {
          Text("\(list.index + 1) / \(list.items.count)")
          if let seconds { Text(verbatim: String(format: "%lld:%02lld", seconds / 60, seconds % 60)) }
        }.font(.caption.monospacedDigit())
      }
    }.task(id: list.current) {
      seconds = nil
      let progress = try? await session.authorVideoResume(source: list.source, id: list.current)
      if !Task.isCancelled { seconds = progress?.position }
    }
  }
}

@MainActor struct SavedAuthorVideoLists: View {
  let session: ProgressSession
  let library: SourceLibrary
  let incognito: Bool
  let tr: (String) -> String
  let back: () -> Void
  @State private var lists: [AuthorVideoList]?
  @State private var play: AuthorPlayRequest?
  @State private var attempt = 0
  @State private var problem = false
  @State private var opening: Task<Void, Never>?

  private func closePlayback() {
    guard play != nil else { return }
    play = nil
    attempt += 1
  }

  var body: some View {
    ParkPush(isPresented: play != nil, back: closePlayback) {
      VStack(spacing: 0) {
        ParkTitleBar(backTitle: tr("返回"), title: tr("播放列表"), back: back)
        List {
          if problem { Button(tr("重试")) { attempt += 1 } }
          if let lists {
            if lists.isEmpty && !problem { ParkEmptyState(icon: "play.square.stack", title: tr("没有播放列表")) }
            ForEach(Array(lists.enumerated()), id: \.offset) { _, row in
              Button { open(row) } label: {
                AuthorCurrentItem(session: session, list: row).multilineTextAlignment(.leading)
                  .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
              }.buttonStyle(.plain).parkListRow(.regular).disabled(opening != nil)
            }
          } else if !problem {
            ProgressView().frame(maxWidth: .infinity)
          }
        }.parkInsetList()
      }.nextCanvas()
    } destination: {
      if let play {
        AuthorVideoPlayback(session: session, library: library, request: play, incognito: incognito,
                            tr: tr, close: closePlayback).id(play.id)
      }
    }.task(id: play == nil ? attempt : nil) {
      guard play == nil else { return }
      do { let rows = try await session.authorPlaylists(); try Task.checkCancellation(); lists = rows; problem = false }
      catch { if !Task.isCancelled { problem = true } }
    }.onDisappear { opening?.cancel(); opening = nil }
  }
  private func open(_ list: AuthorVideoList) {
    guard opening == nil else { return }
    opening = Task {
      defer { opening = nil }
      do {
        let permission = try await session.authorPlaylistPermission()
        try Task.checkCancellation()
        play = .init(list: list, permission: permission)
      } catch { if !Task.isCancelled { problem = true } }
    }
  }
}

@MainActor private struct AuthorVideoDestination: View {
  let session: ProgressSession
  let library: SourceLibrary
  let site: InstalledSite
  let url: URL
  let author, locale: String
  let incognito: Bool
  let tr: (String) -> String
  let close: () -> Void
  @State private var play: AuthorPlayRequest?
  @State private var previous: AuthorVideoList?
  @State private var loaded = false
  @State private var attempt = 0
  @State private var readFailed = false
  @State private var task: Task<Void, Never>?
  @State private var collector = AuthorPlaylistCollector()
  @State private var permission: AuthorPlaylistPermission?
  @State private var shouldPlay = true
  @State private var failure: String?
  @State private var empty = false
  @State private var prompt = SitePrompt()
  private func closePlayback() {
    guard play != nil else { return }
    play = nil
    attempt += 1
  }

  var body: some View {
    ParkPush(isPresented: play != nil, back: closePlayback) {
      VStack(alignment: .leading) {
        Text(author).font(.headline)
        if let previous { AuthorCurrentItem(session: session, list: previous) }
        if task != nil {
          HStack { ProgressView(); Text(verbatim: String(collector.count)); Button(tr("取消")) { task?.cancel() } }
        } else if readFailed {
          Button(tr("重试")) { attempt += 1 }
        } else if loaded {
          ParkAdaptiveActions {
            if let previous {
              Button { resume(previous) } label: {
                Label(tr("继续播放"), systemImage: "play.fill").frame(maxWidth: .infinity)
              }.parkPrimary()
              Button { collect(playWhenReady: false) } label: {
                Label(tr("更新列表"), systemImage: "arrow.clockwise").frame(maxWidth: .infinity)
              }.parkSecondary().controlSize(.large).disabled(incognito)
            } else {
              Button { collect(playWhenReady: true) } label: {
                Label(tr("播放全部"), systemImage: "play.fill").frame(maxWidth: .infinity)
              }.parkPrimary()
            }
          }.padding(.horizontal, ParkGap.page)
        }
        if let failure {
          Text(tr(failure))
          if task == nil { Button(tr("重试")) { collect(playWhenReady: shouldPlay, retry: true) } }
        }
        if empty { Text(tr("暂无内容")) }
        SourceResults(session: session, library: library, site: site, locale: locale, incognito: incognito,
                      tr: tr, startingLink: url, close: close)
      }
    } destination: {
      if let play {
        AuthorVideoPlayback(session: session, library: library, request: play, incognito: incognito,
                            tr: tr, close: closePlayback).id(play.id)
      }
    }.siteConfirmation(prompt, tr: tr)
    .task(id: play == nil ? attempt : nil) {
      guard play == nil else { return }
      do {
        let list = try await session.authorPlaylists().first { $0.source == site.key && $0.url == url.absoluteString }
        try Task.checkCancellation(); previous = list; loaded = true; readFailed = false
      } catch { if !Task.isCancelled { readFailed = true; loaded = false } }
    }.onDisappear { task?.cancel() }
  }
  private func resume(_ list: AuthorVideoList) {
    guard task == nil else { return }
    task = Task {
      defer { task = nil }
      do {
        let p = try await session.authorPlaylistPermission()
        try Task.checkCancellation(); play = .init(list: list, permission: p)
      } catch { if !Task.isCancelled { readFailed = true } }
    }
  }
  private func collect(playWhenReady: Bool, retry: Bool = false) {
    guard task == nil else { return }
    if !retry { collector = .init(); permission = nil; shouldPlay = playWhenReady }
    failure = nil; empty = false
    task = Task {
      defer { task = nil }
      do {
        if permission == nil { permission = try await session.authorPlaylistPermission() }
        guard let permission else { throw CancellationError() }
        while !collector.complete {
          try Task.checkCancellation()
          let page = collector.page, cursor = collector.cursor
          let part = try await prompt.perform { ticket in
            try await session.authorPlaylistPage(library, site: site, url: url, page: page, cursor: cursor, confirmation: ticket)
          }
          try Task.checkCancellation()
          try collector.append(part)
        }
        let finished = try await session.finishAuthorPlaylist(collector, source: site.key, url: url, author: author, permission: permission)
        try Task.checkCancellation()
        if let finished {
          if shouldPlay { play = .init(list: finished, permission: permission) }
          else { attempt += 1 }
        } else { empty = true }
      } catch { if !Task.isCancelled { failure = siteMessage(error) } }
    }
  }
}

@MainActor private struct AuthorVideoPlayback: View {
  let session: ProgressSession
  let library: SourceLibrary
  let request: AuthorPlayRequest
  let incognito: Bool
  let tr: (String) -> String
  let close: () -> Void
  @State private var choice: String?
  @State private var list: AuthorVideoList?
  @State private var key: ChapterKey?
  @State private var retry = 0
  @State private var error: String?
  @State private var prompt = SitePrompt()

  var body: some View {
    Group {
      if let key, let list, list.items.indices.contains(list.index) {
        let i = list.index
        MovieReader(key: key, title: list.items[i].title, incognito: incognito, showBack: true, tr: tr, back: close,
                    library: library, playlistPermission: request.permission,
                    playlistPrevious: i > 0 ? { choose(list.items[i-1].id) } : nil,
                    playlistNext: i+1 < list.items.count ? { choose(list.items[i+1].id) } : nil,
                    playlistItems: list.items, choosePlaylistItem: choose).id(key)
      } else {
        VStack(spacing: 0) {
          ParkTitleBar(backTitle: tr("返回"), title: tr("播放列表"), back: close)
          if let error {
            ParkEmptyState(icon: "play.slash", title: tr(error), actionTitle: tr("重试"), action: { retry += 1 })
          } else { ProgressView(tr("加载中…")).frame(maxWidth: .infinity, maxHeight: .infinity) }
        }.frame(maxHeight: .infinity, alignment: .top).parkCanvas(ParkTone.slate)
      }
    }.siteConfirmation(prompt, tr: tr)
    .task(id: retry) {
      error = nil
      let wanted = choice ?? request.list.current
      do {
        let resolved = try await prompt.perform(userRetry: retry > 0) { ticket in
          try await session.siteDetail(library, site: request.list.source, id: wanted, confirmation: ticket)
        }
        try Task.checkCancellation()
        guard resolved.id == wanted else { throw SiteReadError.malformed }
        let resume = try await session.authorVideoResume(source: request.list.source, id: wanted)
        let chapters = (resolved.chapters ?? []).map(\.id).filter { !$0.isEmpty }
        let fallback = resolved.singleChapterId.flatMap { $0.isEmpty ? nil : $0 } ?? "_"
        let chapter = resume?.chapterId.flatMap { (chapters.isEmpty ? [fallback] : chapters).contains($0) ? $0 : nil }
          ?? chapters.first ?? fallback
        let updated = try await session.selectAuthorVideo(request.list, id: wanted, permission: request.permission)
        try Task.checkCancellation()
        list = updated; key = ChapterKey(source: updated.source, workId: wanted, chapterId: chapter)
      } catch { if !Task.isCancelled { self.error = siteMessage(error) } }
    }
  }
  private func choose(_ id: String) { key = nil; choice = id; retry += 1 }
}

@MainActor private struct SiteCommentBody: View {
  let row: SiteComment
  let session: ProgressSession
  let library: SourceLibrary
  let site: InstalledSite
  let locale: String
  let incognito: Bool
  let tr: (String) -> String
  @State private var revealed = false
  @State private var expanded = false
  @State private var link: String?

  private var long: Bool { row.body.reduce(0) { $0 + ($1.text?.count ?? 0) } > 800 }
  private var parts: [(index: Int, text: String)] {
    var remaining = 800
    return row.body.enumerated().compactMap { index, part in
      let text = part.text ?? ""
      if expanded { return (index,text) }
      guard remaining > 0 else { return nil }
      let preview = String(text.prefix(remaining))
      remaining -= preview.count
      return (index,preview)
    }
  }
  var body: some View {
    VStack(alignment: .leading) {
      if row.spoiler == true && !revealed {
        Button { revealed = true } label: { Label(tr("显示剧透评论"), systemImage: "eye") }.parkSecondary()
      } else {
        ForEach(parts, id: \.index) { element in
          let part = row.body[element.index]
          if part.type == "image", let address = part.url {
            ArticlePicture(session: session, library: library, site: site.key, address: address,
              title: element.text, maximum: 1000, tr: tr, openFailedImage: { link = address })
          } else if part.type == "link", let address = part.url {
            Button(element.text.isEmpty ? address : element.text) { link = address }
          } else if !element.text.isEmpty { Text(element.text) }
        }
        if long {
          Button { expanded.toggle() } label: {
            Label(tr(expanded ? "收起" : "展开全文"), systemImage: expanded ? "chevron.up" : "chevron.down")
          }.parkSecondary()
        }
      }
    }.sheet(isPresented: Binding(get: { link != nil },set: { if !$0 { link = nil } })) {
      if let address = link {
        ContentLinkDestination(session: session, library: library, site: site, address: address, locale: locale,
          incognito: incognito, tr: tr, close: { link = nil }).parkModalRoot()
      }
    }
  }
}

@MainActor private struct DetailEntriesPanel: View {
  let session: ProgressSession
  let library: SourceLibrary
  let site: InstalledSite
  let work: SiteWork
  let kind: DetailSectionKind
  let locale: String
  let incognito: Bool
  let tr: (String) -> String
  // Comments, related items and thumbnails share this page's verification queue.
  let prompt: SitePrompt
  let select: (SiteWork) -> Void
  var parent: SiteComment? = nil
  @State private var selectedReply: SiteComment?
  @State private var sort = "default"
  @State private var orders: [SiteCommentOrder] = []
  @State private var open = false
  @State private var entries: [DetailEntry] = []
  @State private var nextPage: Int? = 1
  @State private var cursor: PluginOptionValue?
  @State private var attempt = 0
  @State private var delivered: Int?
  @State private var loading = false
  @State private var refreshing = false
  @State private var problem: String?
  @State private var replyPrompt = SitePrompt()

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      if parent == nil {
        DetailDisclosure(title: tr(kind == .comments ? "评论" : "相关作品"),
                         symbol: kind == .comments ? "bubble.left.and.bubble.right.fill" : "square.grid.2x2.fill",
                         expanded: $open)
          .padding(.horizontal, 8).erokoPanel(6)
      }
      if open || parent != nil {
        VStack(alignment: .leading, spacing: 8) {
          if parent == nil && !orders.isEmpty {
            LabeledContent(tr("排序")) {
              Picker(tr("排序"), selection: Binding(get: {
                sort == "default" ? orders[0].value : sort
              }, set: { value in
                sort = value
                entries.removeAll()
                nextPage = 1
                cursor = nil
                refreshing = false
                delivered = nil
                attempt += 1
              })) {
                ForEach(orders) { order in Text(tr(order.label)).tag(order.value) }
              }.pickerStyle(.menu).labelsHidden()
            }
          }
          LazyVStack(alignment: .leading, spacing: 12) {
            ForEach(entries) { entry in
              switch entry {
              case .work(let row):
                Button { select(row) } label: {
                  HStack(spacing: 12) {
                    if let url = row.cover, !url.isEmpty {
                      ParkCoverImage(session: session, source: site.key, address: url,
                        aspect: ParkAspect.itemAspect(for: row, mediaType: site.mediaType, category: site.category),
                        coverBlurred: row.coverBlurred == true, maxDecodeSize: 200).frame(width: 72)
                    } else { ParkGlyph(name: "doc.text", tint: ParkTone.iris) }
                    Text(row.title).font(.body.weight(.medium)).lineLimit(3).multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.forward").font(.caption.bold()).foregroundStyle(.secondary)
                  }.frame(minHeight: 48).erokoPanel(14)
                   .contentShape(Rectangle())
                }.buttonStyle(.plain)
              case .comment(let row):
                VStack(alignment: .leading, spacing: 9) {
                  if let name = row.author?.name, !name.isEmpty {
                    Label(name, systemImage: "person.crop.circle.fill").font(.subheadline.bold())
                  }
                  SiteCommentBody(row: row, session: session, library: library, site: site, locale: locale, incognito: incognito, tr: tr)
                  if row.repliesAvailable == true || row.replies?.isEmpty == false {
                    Button { selectedReply = row } label: {
                      Label(tr("查看回复"), systemImage: "arrowshape.turn.up.left")
                    }.parkSecondary().accessibilityHint(row.author?.name ?? "")
                  }
                }.erokoPanel(15)
              }
            }
          }
          if loading { ProgressView().frame(maxWidth: .infinity, minHeight: 56) }
          else if let problem {
            Text(tr(problem)).foregroundStyle(.secondary)
            Button { attempt += 1 } label: { Label(tr("重试"), systemImage: "arrow.clockwise") }.parkSecondary()
          } else if delivered != nil {
            if entries.isEmpty {
              Label(tr(kind == .comments ? "暂无评论" : "暂无内容"), systemImage: "tray")
                .foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 52)
            }
            ParkAdaptiveActions {
              if nextPage != nil {
                Button { attempt += 1 } label: {
                  Label(tr("加载更多"), systemImage: "plus.circle").frame(maxWidth: .infinity)
                }.parkSecondary().controlSize(.large)
              }
              if kind == .comments && (parent == nil || parent?.repliesAvailable == true) {
                Button { refreshing = true; attempt += 1 } label: {
                  Label(tr("刷新"), systemImage: "arrow.clockwise").frame(maxWidth: .infinity)
                }.parkSecondary().controlSize(.large)
              }
            }
          }
        }.task(id: attempt) { await load() }
      }
    }.sheet(item: $selectedReply) { row in
      VStack(alignment: .leading) {
        ParkTitleBar(backTitle: tr("返回"), title: tr("查看回复"), back: { selectedReply = nil })
        ScrollView {
          DetailEntriesPanel(session: session, library: library, site: site, work: work, kind: .comments,
            locale: locale, incognito: incognito, tr: tr, prompt: replyPrompt, select: select, parent: row)
            .padding(.horizontal, ParkGap.page)
        }
      }.parkCanvas(ParkTone.ocean).siteConfirmation(replyPrompt, tr: tr)
    }
  }

  private func load() async {
    guard delivered != attempt, let page = (refreshing ? 1 : nextPage) else { return }
    if let parent, delivered == nil && entries.isEmpty {
      entries = (parent.replies ?? []).map(DetailEntry.comment)
      if parent.repliesAvailable != true { nextPage = nil; delivered = attempt; return }
    }
    if kind == .related && delivered == nil {
      var seen = Set<String>()
      entries = work.recommendations.filter { seen.insert($0.id).inserted }.map(DetailEntry.work)
      if !site.related || work.relatedAvailable == false { nextPage = nil; delivered = attempt; return }
    }
    loading = true
    problem = nil
    do {
      let result = try await prompt.perform { consent in
        try await session.detailEntries(library, site: site, work: work, section: kind, page: page,
          cursor: refreshing ? nil : cursor, confirmation: consent, sort: sort, parent: parent?.id)
      }
      try Task.checkCancellation()
      if result.reset || refreshing { entries.removeAll() }
      if !result.orders.isEmpty { orders = result.orders }
      var seen = Set(entries.map(\.id))
      let fresh = result.entries.filter { seen.insert($0.id).inserted }
      entries.append(contentsOf: fresh)
      nextPage = page > 1 && fresh.isEmpty && !result.entries.isEmpty ? nil : result.nextPage
      cursor = result.cursor
      delivered = attempt
      refreshing = false
    } catch { if !Task.isCancelled { problem = siteMessage(error) } }
    if !Task.isCancelled { loading = false }
  }
}
