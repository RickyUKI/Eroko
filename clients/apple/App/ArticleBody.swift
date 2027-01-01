import SwiftUI
import ParkCore

@MainActor struct ArticleBody: View {
  let session: ProgressSession
  let library: SourceLibrary
  let site: String
  let title: String
  let blocks: [SiteArticleBlock]
  let tr: (String) -> String
  let select: (Int) -> Void

  var body: some View {
    ForEach(blocks.indices, id: \.self) { index in
      switch blocks[index] {
      case .text(let text):
        Text(verbatim: text).font(.body).lineSpacing(5).textSelection(.enabled)
          .frame(maxWidth: 720, alignment: .leading).frame(maxWidth: .infinity)
      case .image(let address):
        ArticlePicture(session: session, library: library, site: site, address: address,
          title: title, maximum: 1200, tr: tr, open: { select(index) })
      case .video(_, let preview):
        if let preview, !preview.isEmpty {
          ArticlePicture(session: session, library: library, site: site, address: preview,
            title: title, maximum: 1200, tr: tr, open: { select(index) }, video: true)
            .accessibilityIdentifier("article-video-" + String(index))
        } else {
          Button { select(index) } label: {
            Label(tr("播放"), systemImage: "play.fill").frame(maxWidth: .infinity)
          }.parkPrimary().tint(NextTheme.accent).accessibilityIdentifier("article-video-" + String(index))
        }
      }
    }
  }
}

@MainActor struct ArticleGallery: View {
  let session: ProgressSession
  let library: SourceLibrary
  let site: String
  let work: SiteWork
  let blocks: [SiteArticleBlock]
  let selection: Int
  let tr: (String) -> String
  let select: (Int?) -> Void
  var body: some View {
    let media = blocks.indices.filter { blocks[$0].isMedia }
    VStack(spacing: 0) {
      ParkTitleBar(backTitle: tr("返回"), title: work.title, back: { select(nil) })
        .keyboardShortcut(.cancelAction)
      if let position = media.firstIndex(of: selection) {
        TabView(selection: Binding(get: { selection }, set: { select($0) })) {
          ForEach(media.indices, id: \.self) { page in
            let index = media[page]
            Group {
              if page == position || (abs(page - position) == 1 && isPicture(index)) {
                // Keep the image view's identity when it becomes current.
                // Only the selected page may ever own a player.
                content(index, paged: media.count > 1)
              } else if abs(page - position) == 1, case .video(_, let preview) = blocks[index] {
                ZStack {
                  Color.black
                  if let preview, !preview.isEmpty {
                    ArticlePicture(session: session, library: library, site: site, address: preview,
                      title: work.title, maximum: 1200, tr: tr, previewOnly: true)
                  }
                  Image(systemName: "play.circle.fill").font(.largeTitle).foregroundStyle(.white)
                }.allowsHitTesting(false).accessibilityHidden(true)
              } else { Color.clear }
            }.tag(index)
          }
        }.tabViewStyle(.page(indexDisplayMode: .never))
        if media.count > 1 {
          ErokoPager(position: position, count: media.count, tr: tr) { select(media[$0]) }
            .background {
              if isPicture(selection), position + 1 < media.count {
                Button(tr("下一页")) { select(media[position + 1]) }
                  .keyboardShortcut(.space, modifiers: []).hidden().accessibilityHidden(true)
              }
            }
        }
      } else {
        ParkEmptyState(icon: "photo", title: tr("暂无内容"))
      }
    }.parkFoldSafePane().nextCanvas()
  }

  private func isPicture(_ index: Int) -> Bool {
    if case .image = blocks[index] { return true }
    return false
  }

  @ViewBuilder private func content(_ index: Int, paged: Bool = false) -> some View {
    switch blocks[index] {
    case .image(let address):
      ArticlePicture(session: session, library: library, site: site, address: address,
        title: work.title, maximum: 4096, tr: tr, active: index == selection).id(index)
    case .video(let id, _):
      MovieReader(key: ChapterKey(source: site, workId: work.id, chapterId: id),
        title: work.title, incognito: true, showBack: false, tr: tr, back: { select(nil) },
        library: library, postAttachment: work.videoAttachment(id), inMediaPager: paged).id(index)
    case .text: EmptyView()
    }
  }
}

@MainActor struct ArticlePicture: View {
  let session: ProgressSession
  let library: SourceLibrary
  let site: String
  let address: String
  let title: String
  let maximum: Int
  let tr: (String) -> String
  var open: (() -> Void)? = nil
  var openFailedImage: (() -> Void)? = nil
  var video = false
  var previewOnly = false
  var active = true
  @State private var pixels: CGImage?
  @State private var failed = false
  @State private var retry = 0
  private struct Request: Equatable {
    let key: ParkImageKey
    let retry: Int
    let verification: Int
  }

  var body: some View {
    let artwork = ParkArtwork.shared
    let key = ParkImageKey(session: session.artworkID, source: site, address: address,
                           size: maximum, revision: artwork.revision(for: site))
    Group {
      if let pixels {
        if previewOnly {
          Image(decorative: pixels, scale: 1).resizable().scaledToFit()
        } else if video, let open {
          ErokoPicture(pixels: pixels, title: title, open: open).id(address)
            .overlay(alignment: .bottomTrailing) {
              Image(systemName: "play.fill").font(.headline).foregroundStyle(.white)
                .frame(width: 44, height: 44).background(.black.opacity(0.72), in: Circle())
                .padding(10).accessibilityHidden(true).allowsHitTesting(false)
            }.accessibilityLabel(Text(tr("播放") + " · " + title))
        } else if open == nil && maximum < 4096 {
          ErokoInlinePicture(pixels: pixels, title: title.isEmpty ? tr("预览图") : title, tr: tr).id(address)
        } else {
          // Keep the decoded image, but reset the viewport on page changes.
          ErokoPicture(pixels: pixels, title: title, open: open).id(address).id(active)
        }
      } else if failed {
        ParkAdaptiveActions {
          Button { retry += 1 } label: {
            Label(tr("重试"), systemImage: "arrow.clockwise").frame(maxWidth: .infinity)
          }.parkSecondary()
          if video, let open {
            Button(action: open) {
              Label(tr("播放"), systemImage: "play.fill").frame(maxWidth: .infinity)
            }.parkPrimary()
          }
          if let openFailedImage {
            Button(action: openFailedImage) {
              Label(tr("查看图片"), systemImage: "photo").frame(maxWidth: .infinity)
            }.parkSecondary()
          }
        }.controlSize(.large).frame(maxWidth: .infinity, minHeight: 96)
      } else if video, let open {
        Button(action: open) { Label(tr("播放"), systemImage: "play.fill").frame(minHeight: 44) }
          .parkPrimary().frame(maxWidth: .infinity, minHeight: 96)
      } else { ProgressView().frame(maxWidth: .infinity, minHeight: 96) }
    }.task(id: Request(key: key, retry: retry, verification: artwork.verificationID(site))) {
      pixels = nil
      do {
        failed = false
        let image = try await artwork.image(for: key) {
          try await remoteImage(session, library: library, source: site, address: address, size: maximum)
        }
        try Task.checkCancellation()
        pixels = image
      } catch { if !Task.isCancelled { failed = true } }
    }
    .onDisappear { pixels = nil }
  }
}
