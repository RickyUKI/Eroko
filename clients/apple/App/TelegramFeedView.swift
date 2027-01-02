import AVKit
import ImageIO
import Observation
import ParkCore
import Photos
import SwiftUI
import WebKit

// The reader and its decoded images belong to one visible subscription batch.
@MainActor @Observable final class TelegramFeed {
  typealias Target = TelegramWeb.FeedTarget
  struct Request: Identifiable {
    let id = UUID()
    let targets: [Target]
    let alsoCheckPublic: Bool
    let opened: Bool
  }
  struct Tile: Identifiable {
    let entry: TelegramWeb.FeedEntry
    let index: Int
    var id: String { entry.chat.id + "/" + (entry.message.media[index].attachmentID ?? "\(entry.message.id)-\(index)") }
  }

  struct Selection: Identifiable {
    let id = UUID()
    let entry: TelegramWeb.FeedEntry
    let index: Int
    var gallery: [Tile] = []
    var start: Int?
  }

  private(set) var reader = TelegramReader()
  @ObservationIgnored private(set) var previews = TelegramPreviews()
  var pending: Request?
  var selected: Selection?
  var loginMode: TelegramWebPanel.Mode?
  var loginTarget: Target?

  func signIn(_ mode: TelegramWebPanel.Mode, for target: Target) {
    loginTarget = target
    loginMode = mode
  }

  private(set) var buffer = TelegramWeb.FeedBuffer()
  private(set) var issues: [String: String] = [:]
  private(set) var sessionID = UUID()
  private(set) var targets: [Target] = []
  private(set) var position = 0
  private var opened = false
  var current: Target? { targets.indices.contains(position) ? targets[position] : nil }
  var active: Bool { !targets.isEmpty }

  func request(_ targets: [Target], alsoCheckPublic: Bool = false, opened: Bool = true) {
    guard !targets.isEmpty, current == nil else { return }
    pending = Request(targets: targets, alsoCheckPublic: alsoCheckPublic, opened: opened && targets.count == 1)
  }

  func start(_ request: Request) {
    clear()
    sessionID = request.id
    opened = request.opened
    var ids = Set<String>()
    targets = request.targets.filter { ids.insert($0.id).inserted }
  }

  func clear(keepingSignIn: Bool = false) {
    sessionID = UUID()
    reader.invalidate()
    reader = TelegramReader()
    selected = nil
    if !keepingSignIn { loginTarget = nil; loginMode = nil }
    pending = nil
    targets.removeAll()
    issues.removeAll()
    position = 0
    opened = false
    buffer = .init()
    previews = TelegramPreviews()
  }

  func received(_ batch: TelegramBatch, target: Target, request: UUID) {
    guard request == sessionID, current?.id == target.id else { return }
    defer { position += 1 }
    switch batch {
    case .failed(let key):
      issues[target.id] = key
      if key == "请先在站点设置中登录 Telegram。" { position = targets.count - 1 }
    case .ready(let chat, let messages, let address):
      if case .local(let item) = target {
        guard TelegramChatSubscriptions.shared.targets.contains(where: { $0.id == item.id }) else { return }
        // An explicit single-chat read may consume its marker, never a failed
        // read, an empty response or a check of multiple subscriptions.
        if let latest = messages.compactMap({ UInt64($0.id) }).max() {
          let seen = TelegramWeb.JoinedChat(id: chat.id, title: chat.title, isGroup: chat.isGroup, latestID: String(latest))
          _ = try? TelegramChatSubscriptions.shared.observe(seen, expected: item, opened: opened)
        }
      }
      buffer.include(messages, from: chat, at: address)
    }
  }
}

enum TelegramBatch {
  case ready(TelegramWeb.JoinedChat, [TelegramWeb.TimelineMessage], URL)
  case failed(String)
}

/// One foreground-only Web K page per approved batch. Keep the same document
/// mounted when opening a sheet, swiping an album or finishing the last chat.
@MainActor @Observable final class TelegramReader {
  var view: WKWebView?
  var initialAddress: URL?
  var loading = true
  var failed = false
  private(set) var requestingPhotoAccess = false
  private var permissionInterrupted = false
  private var invalidated = false
  private var previous: TelegramWeb.JoinedChat?
  private var previousAddress: URL?
  private var operation = UUID()

  func invalidate() {
    invalidated = true
    operation = UUID()
    view?.stopLoading()
    view?.setAllMediaPlaybackSuspended(true, completionHandler: nil)
    view = nil
    previous = nil
    previousAddress = nil
    initialAddress = nil
  }

  private func check(_ id: UUID) throws {
    try Task.checkCancellation()
    if invalidated || id != operation { throw CancellationError() }
  }

  // A cancelled selection can leave a pending overlay on the reusable page.
  // A retry can start fresh without closing an unrelated viewer.
  func discardIfCurrent(_ browser: WKWebView) {
    if view === browser { failed = true }
  }

  func observePhotoPrompt(_ phase: ScenePhase) {
    guard requestingPhotoAccess else { return }
    if phase == .inactive { permissionInterrupted = true }
    if phase == .active && permissionInterrupted { requestingPhotoAccess = false }
  }

  func authorizeSaving() async throws -> Bool {
    var status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
    if status == .notDetermined {
      requestingPhotoAccess = true
      permissionInterrupted = false
      defer { requestingPhotoAccess = false }
      status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
      // The Photos callback can precede SwiftUI's inactive → active update,
      // particularly with AVPlayer on screen. Some hosts never go inactive.
      let deadline = ContinuousClock.now.advanced(by: .seconds(2))
      while requestingPhotoAccess && !invalidated && (permissionInterrupted || .now < deadline) {
        try await Task.sleep(for: .milliseconds(50))
      }
    }
    try Task.checkCancellation()
    guard !invalidated else { throw CancellationError() }
    return status == .authorized || status == .limited
  }

  func resolve(_ address: URL, session: ProgressSession, known: TelegramWeb.JoinedChat? = nil,
               accepts: (TelegramWeb.JoinedChat, URL) -> Bool) async throws -> (WKWebView, TelegramWeb.JoinedChat) {
    try Task.checkCancellation()
    let id = UUID()
    operation = id
    try check(id)
    guard TelegramWeb.allows(address), let fragment = address.fragment(percentEncoded: true) else {
      throw SourceFailure.AccessDenied
    }
    let browser: WKWebView
    var stalePeer: String?
    if let existing = view, !failed, !loading, !existing.isLoading, let url = existing.url,
       TelegramWeb.allows(url), previousAddress == url, let previous {
      browser = existing
      if url != address && !(known?.id == previous.id && accepts(previous, url)) {
        if fragment.hasPrefix("@") { stalePeer = previous.id }
        _ = try await existing.callAsyncJavaScript("location.hash = next;", arguments: ["next": fragment],
                                                    in: nil, contentWorld: .defaultClient)
      }
    } else {
      let config = WKWebViewConfiguration()
      config.websiteDataStore = try TelegramWeb.store(proxy: await session.privacySettings().proxy)
      config.preferences.javaScriptCanOpenWindowsAutomatically = false
      config.mediaTypesRequiringUserActionForPlayback = .all
      config.allowsInlineMediaPlayback = true
      try check(id)
      browser = WKWebView(frame: .zero, configuration: config)
      loading = true
      failed = false
      previousAddress = nil
      previous = nil
      initialAddress = address
      view = browser
    }
    let deadline = ContinuousClock.now.advanced(by: .seconds(16))
    var signInSince: ContinuousClock.Instant?
    while ContinuousClock.now < deadline {
      try check(id)
      if failed { throw SourceFailure.Network }
      if !loading, !browser.isLoading, let url = browser.url, TelegramWeb.allows(url) {
        let login = try? await browser.callAsyncJavaScript(
          """
          return document.body?.classList.contains('has-auth-pages') === true &&
            Array.from(document.querySelectorAll('[class*="_card_"]')).some(c => c.getClientRects().length > 0);
          """,
          arguments: [:], in: nil, contentWorld: .defaultClient)
        try check(id)
        if login as? Bool == true {
          if let since = signInSince, since.duration(to: .now) >= .seconds(3) {
            throw SourceFailure.LoginRequired
          }
          if signInSince == nil { signInSince = .now }
        } else {
          signInSince = nil
          if let chat = try await TelegramWeb.currentJoinedChat(in: browser, previousPeer: stalePeer),
             browser.url == url, accepts(chat, url) {
            try check(id)
            previous = chat
            previousAddress = url
            return (browser, chat)
          }
        }
      }
      try await Task.sleep(for: .milliseconds(250))
    }
    failed = true
    throw URLError(loading ? .timedOut : .resourceUnavailable)
  }

  // Web K slides the chat header out of the viewport when its media panel
  // opens. Keep the resolved peer pinned and validate the panel at each read.
  func pinnedPage(_ expected: TelegramWeb.JoinedChat) throws -> (WKWebView, TelegramWeb.JoinedChat) {
    guard !invalidated, !failed, !loading, let view, !view.isLoading, let previous,
          let url = view.url, url == previousAddress,
          TelegramWeb.sameChat(previous, id: expected.id, isGroup: expected.isGroup, at: url)
    else { throw SourceFailure.AccessDenied }
    return (view, previous)
  }

  static func failure(_ error: Error) -> String {
    switch error {
    case SourceFailure.LoginRequired: "请先在站点设置中登录 Telegram。"
    case SourceFailure.AccessDenied: "该聊天限制内容访问。"
    case let issue as URLError where issue.code == .resourceUnavailable: "未能定位这条消息，请刷新后重试。"
    default: "暂时无法打开 Telegram，请检查网络或代理后重试。"
    }
  }

  func batch(_ target: TelegramWeb.FeedTarget, session: ProgressSession) async throws -> TelegramBatch {
    guard let address = target.url else { throw SourceFailure.AccessDenied }
    let (browser, chat) = try await resolve(address, session: session, accepts: target.matches)
    // Wait for the list, then bring missing images into view once. A stripped
    // thumbnail or a single pending video must not hold up every other chat.
    for attempt in 0..<12 {
      try await Task.sleep(for: .milliseconds(attempt == 0 ? 500 : 300))
      guard let url = browser.url, target.matches(chat, at: url) else { throw SourceFailure.AccessDenied }
      if try await TelegramWeb.timelineReady(in: browser, chat: chat) { break }
      if attempt == 2 { try await TelegramWeb.warmTimeline(in: browser, chat: chat) }
    }
    guard let url = browser.url, target.matches(chat, at: url) else { throw SourceFailure.AccessDenied }
    let messages = try await TelegramWeb.olderTimeline(in: browser, chat: chat, before: nil).messages
    guard browser.url == url else { throw SourceFailure.AccessDenied }
    try Task.checkCancellation()
    previousAddress = url
    let filtered = try await session.visibleTelegramMessages(messages, chat: chat)
    try Task.checkCancellation()
    return .ready(chat, filtered, url)
  }
}

@MainActor private struct TelegramReadSurface: View {
  @Bindable var reader: TelegramReader
  let suspended: Bool
  var body: some View {
    ZStack {
      if let view = reader.view, let address = reader.initialAddress {
        TelegramPage(view: view, url: address, mode: .browse, suspended: suspended,
                     loading: $reader.loading, failed: $reader.failed, manual: .constant(false))
          .id(ObjectIdentifier(view))
      }
      Color.black
    }.allowsHitTesting(false).accessibilityHidden(true).opacity(0.001)
  }
}

@MainActor struct TelegramFeedHost: ViewModifier {
  let feed: TelegramFeed
  let session: ProgressSession
  let tr: (String) -> String
  var checkPublic: (() -> Void)?
  @Environment(\.privacyObscured) private var obscured
  @Environment(\.scenePhase) private var scene

  func body(content: Content) -> some View {
    @Bindable var model = feed
    let request = feed.sessionID
    content
      .overlay {
        if feed.active {
          let reader = feed.reader
          TelegramReadSurface(reader: reader, suspended: obscured || scene != .active).id(request)
            .overlay {
              if let target = feed.current, feed.selected == nil, !obscured, scene == .active {
                Color.clear.allowsHitTesting(false).task(id: target.id) {
                  let batch: TelegramBatch
                  do { batch = try await reader.batch(target, session: session) }
                  catch is CancellationError { return }
                  catch { batch = .failed(TelegramReader.failure(error)) }
                  guard !Task.isCancelled, feed.selected == nil, !obscured, scene == .active else { return }
                  feed.received(batch, target: target, request: request)
                }
              }
            }
        }
      }
      .alert(tr("在 Eroko 中查看消息"), isPresented: Binding(get: { feed.pending != nil },
             set: { if !$0 { feed.pending = nil } }), presenting: feed.pending) { choice in
        Button(tr("取消"), role: .cancel) {}
        if choice.alsoCheckPublic, let checkPublic {
          Button(tr("仅检查公开订阅"), action: checkPublic)
        }
        Button(tr(choice.alsoCheckPublic ? "检查全部更新" : "读取消息")) {
          guard !obscured, scene == .active else { return }
          if choice.alsoCheckPublic { checkPublic?() }
          feed.start(choice)
        }
      } message: { choice in
        Text(verbatim: (choice.targets.count == 1 ? choice.targets[0].title + "\n\n" : "") +
             tr("将使用本机已登录的 Telegram 读取近期消息，可能标为已读。内容仅在本页临时显示，手动保存到相册的媒体会保留。"))
      }
      .sheet(item: $model.loginMode, onDismiss: {
        defer { feed.loginTarget = nil }
        // Closing Web K is not authentication or consent to read the chat.
        if let target = feed.loginTarget, !obscured, scene == .active { feed.request([target]) }
      }) { mode in
        TelegramWebPanel(mode: mode, channel: nil, session: session, tr: tr) { feed.loginMode = nil }
      }
      .sheet(item: $model.selected) { item in
        TelegramMediaSheet(item: item, reader: feed.reader, previews: feed.previews, session: session, tr: tr)
      }
      .onReceive(NotificationCenter.default.publisher(for: TelegramWeb.willClear)) { _ in feed.clear() }
      .onChange(of: scene) { _, next in
        feed.reader.observePhotoPrompt(next)
        if next == .background || (next == .active && obscured) { feed.clear(keepingSignIn: true) }
      }
      .onChange(of: obscured) { _, locked in
        // The add-only permission sheet temporarily makes the scene inactive.
        // Keep the privacy shield up and still tear down on background or capture.
        if locked && !(scene == .inactive && feed.reader.requestingPhotoAccess) {
          feed.clear(keepingSignIn: true)
        }
      }
      .onDisappear { feed.clear() }
  }
}

@MainActor struct TelegramFeedRows: View {
  let feed: TelegramFeed
  let tr: (String) -> String

  var body: some View {
    if feed.active {
      Section {
        if let current = feed.current {
          HStack(spacing: 12) {
            ProgressView()
            VStack(alignment: .leading, spacing: 3) {
              Text(tr("正在读取 Telegram 订阅…"))
              Text(verbatim: "\(feed.position + 1)/\(feed.targets.count)  " + current.title)
                .font(.footnote).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            Button(tr("取消")) { feed.clear() }.buttonStyle(.borderless)
          }.parkListRow(.large)
        }
        ForEach(feed.targets) { target in
          if let key = feed.issues[target.id] {
            VStack(alignment: .leading, spacing: 5) {
              Text(verbatim: target.title).font(.headline)
              Text(tr(key)).font(.subheadline).foregroundStyle(.secondary)
              if feed.current == nil {
                ParkAdaptiveActions {
                  if key == "请先在站点设置中登录 Telegram。" {
                    Button(tr("手机号登录")) { feed.signIn(.phone, for: target) }.frame(minHeight: 44)
                    Button(tr("扫码登录")) { feed.signIn(.qr, for: target) }.frame(minHeight: 44)
                  }
                  Button(tr("重新读取")) { feed.request([target]) }.frame(minHeight: 44)
                }.buttonStyle(.borderless)
              }
            }.parkListRow(.large)
          }
        }
        if feed.current == nil && feed.buffer.entries.isEmpty && feed.issues.isEmpty {
          Text(tr("没有可显示的近期消息")).foregroundStyle(.secondary)
        }
        ForEach(feed.buffer.entries) { entry in
          TelegramMessageCard(entry: entry, previews: feed.previews, tr: tr) { index in
            feed.selected = .init(entry: entry, index: index)
          }.parkListRow(.large)
        }
      } header: {
        HStack {
          Text(tr("最近消息"))
          Spacer()
          if feed.current == nil {
            Button(tr("收起消息")) { feed.clear() }.frame(minHeight: 44)
          }
        }.textCase(nil)
      }.privacySensitive()
    }
  }
}

@MainActor private struct TelegramMessageCard: View {
  let entry: TelegramWeb.FeedEntry
  let previews: TelegramPreviews
  let tr: (String) -> String
  let select: (Int) -> Void
  @State private var expanded = false

  var body: some View {
    let message = entry.message
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 8) {
        Image(systemName: entry.chat.isGroup ? "person.2.fill" : "megaphone.fill")
          .font(.subheadline).foregroundStyle(.tint)
        Text(verbatim: entry.chat.title).font(.subheadline.weight(.semibold)).lineLimit(2)
        Spacer(minLength: 0)
        if let date = message.date {
          Text(date.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
      }
      if !message.media.isEmpty {
        let columns = message.media.count == 1 ? 1 : message.media.count <= 4 ? 2 : 3
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: columns), spacing: 4) {
          ForEach(message.media.indices, id: \.self) { index in
            let media = message.media[index]
            Button { select(index) } label: {
              Color.secondary.opacity(0.12).aspectRatio(columns == 1 ? 1.55 : 1, contentMode: .fit)
                .overlay {
                  if let data = media.thumbnail {
                    TelegramPreview(data: data, previews: previews, fit: columns == 1).id(data)
                  } else if !media.isVideo {
                    Image(systemName: "photo").font(.title2).foregroundStyle(.secondary)
                  }
                }
                .overlay {
                  if media.isVideo {
                    Image(systemName: "play.circle.fill").font(.system(size: 38))
                      .foregroundStyle(.white).shadow(radius: 6)
                  }
                }
                .clipShape(RoundedRectangle(cornerRadius: 10)).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel(tr(media.isVideo ? "视频" : "图片") + " \(index + 1)")
              .accessibilityIdentifier("tg-media-\(index)")
          }
        }
      }
      if !message.text.isEmpty {
        let collapsible = message.text.count > 90 || message.text.filter({ $0 == "\n" }).count >= 5
        Text(verbatim: message.text).font(.body).lineLimit(expanded || !collapsible ? nil : 6)
          .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        if collapsible {
          Button(tr(expanded ? "收起" : "展开")) { expanded.toggle() }.buttonStyle(.borderless)
            .frame(minHeight: 44)
        }
      }
    }.padding(.vertical, 6)
  }
}

private func telegramImage(_ data: Data, limit: Int) async -> CGImage? {
  await Task.detached { () -> CGImage? in
    guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceThumbnailMaxPixelSize: limit,
      kCGImageSourceShouldCacheImmediately: true
    ]
    return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
  }.value
}

@MainActor final class TelegramPreviews {
  private let cache = NSCache<NSData, CGImage>()
  let photos = TelegramTimelineMedia.PhotoCache()
  init() {
    cache.countLimit = 48
    cache.totalCostLimit = 12 * 1024 * 1024
  }

  func image(_ data: Data) async -> CGImage? {
    if let cached = cache.object(forKey: data as NSData) { return cached }
    guard let image = await telegramImage(data, limit: 360), !Task.isCancelled else { return nil }
    cache.setObject(image, forKey: data as NSData, cost: image.bytesPerRow * image.height)
    return image
  }
}

@MainActor private struct TelegramPreview: View {
  let data: Data
  let previews: TelegramPreviews
  let fit: Bool
  @State private var pixels: CGImage?

  var body: some View {
    ZStack {
      Color.clear
      if let pixels {
        Image(decorative: pixels, scale: 1).resizable().aspectRatio(contentMode: fit ? .fit : .fill)
      }
    }.task(id: data) {
      let image = await previews.image(data)
      if !Task.isCancelled { pixels = image }
    }.onDisappear { pixels = nil }
  }
}

/// Only the selected attachment is requested, using its exact peer and
/// message, not the public channel's possibly changed username.
@MainActor private struct TelegramMediaSheet: View {
  let item: TelegramFeed.Selection
  let reader: TelegramReader
  let previews: TelegramPreviews
  let session: ProgressSession
  let tr: (String) -> String
  @Environment(\.dismiss) private var dismiss
  @State private var selectedIndex: Int?
  @State private var zoomed = false
  @Environment(\.privacyObscured) private var obscured

  var body: some View {
    let index = selectedIndex ?? item.start ?? item.index
    let count = item.gallery.isEmpty ? item.entry.message.media.count : item.gallery.count
    let current = item.gallery.isEmpty ? TelegramFeed.Tile(entry: item.entry, index: index) : item.gallery[index]
    ErokoSheet(title: item.entry.chat.title, closeTitle: tr("关闭"), close: { dismiss() }, edgeBackEnabled: !zoomed) {
      EmptyView()
    } content: {
      VStack(spacing: 0) {
        // Each attachment owns its loader and player. An outgoing web task
        // must never publish media into the newly selected attachment.
        TelegramAttachment(item: .init(entry: current.entry, index: current.index), reader: reader, previews: previews,
                           session: session, tr: tr, zoomed: $zoomed) { next in
          let position = index + next - current.index
          if (0..<count).contains(position) { selectedIndex = position }
        }.id(index).frame(maxWidth: .infinity, maxHeight: .infinity)
        if count > 1 {
          ErokoPager(position: index, count: count, tr: tr) { selectedIndex = $0 }
            .padding(.horizontal, ParkGap.page)
        }
      }.background(.black).environment(\.colorScheme, .dark).parkFoldSafePane()
    }
    .preferredColorScheme(.dark)
    .interactiveDismissDisabled(zoomed)
    .onChange(of: index) { zoomed = false }
    .privacySensitive().opacity(obscured ? 0 : 1).accessibilityHidden(obscured).allowsHitTesting(!obscured)
    .onReceive(NotificationCenter.default.publisher(for: TelegramWeb.willClear)) { _ in dismiss() }
  }
}

@MainActor private struct TelegramMovie: UIViewControllerRepresentable {
  let player: AVPlayer
  let poster: CGImage?
  let tr: (String) -> String
  let swipe: (CGFloat) -> Void
  let zoomed: (Bool) -> Void
  let enabled: Bool

  func makeUIViewController(context: Context) -> MoviePlayerController {
    let controller = MoviePlayerController()
    return controller
  }

  func updateUIViewController(_ controller: MoviePlayerController, context: Context) {
    controller.attachmentSwipe = swipe
    controller.zoomChanged = zoomed
    controller.configure(player: player, enabled: enabled, short: false, inMediaPager: true,
                         tr: tr, nowPlaying: false, fullScreenChanged: { _ in })
    controller.setStartupPoster(poster)
  }

  static func dismantleUIViewController(_ controller: MoviePlayerController, coordinator: ()) {
    controller.stop()
  }
}

@MainActor private struct TelegramAttachment: View {
  let item: TelegramFeed.Selection
  let reader: TelegramReader
  let previews: TelegramPreviews
  let session: ProgressSession
  let tr: (String) -> String
  @Binding var zoomed: Bool
  let jump: (Int) -> Void
  @State private var loginMode: TelegramWebPanel.Mode?
  @Environment(\.layoutDirection) private var direction
  @Environment(\.privacyObscured) private var obscured
  @Environment(\.scenePhase) private var scene
  @State private var source: TelegramTimelineMedia?
  @State private var player: AVPlayer?
  @State private var image: CGImage?
  @State private var photo: Data?
  @State private var preview: CGImage?
  @State private var saving = false
  @State private var committed = false
  @State private var saved = false
  @State private var progress = 0.0
  @State private var saveError: String?
  @State private var error: String?
  @State private var attempt = 0

  var body: some View {
      ZStack {
        Color.black
          // Loading and failed items still allow moving past the attachment.
          // Once media is visible, its own scroll view arbitrates swipes.
          .gesture(DragGesture(minimumDistance: 18).onEnded { value in
            let d = value.translation
            if abs(d.width) > 55, abs(d.width) > 2 * abs(d.height) { swipe(d.width) }
          })
        if let error, preview == nil || attachment.isVideo {
          VStack(spacing: 8) {
            ParkEmptyState(icon: "exclamationmark.triangle", title: tr(error), actionTitle: tr("重试"), action: retry)
              .padding()
            if error == "请先在站点设置中登录 Telegram。" {
              Button(tr("网页登录")) { loginMode = .phone }.parkSecondary()
            }
          }
        } else if let player {
          TelegramMovie(player: player, poster: preview, tr: tr, swipe: swipe, zoomed: { zoomed = $0 }, enabled: !obscured)
            .task {
              player.play()
              while !Task.isCancelled {
                if player.currentItem?.status == .failed || player.status == .failed {
                  stop()
                  error = "媒体播放失败"
                  return
                }
                try? await Task.sleep(for: .milliseconds(500))
              }
            }
        } else if let image = image ?? preview {
          ZoomablePhoto(pixels: image, label: item.entry.chat.title, swipe: swipe, zoomed: { zoomed = $0 })
          if imageIsPreview {
            VStack {
              Spacer()
              if let error {
                Button(action: retry) {
                  Label(tr("仅有预览，点按重试"), systemImage: "arrow.clockwise")
                }.accessibilityHint(tr(error))
              } else {
                HStack {
                  ProgressView().tint(.white)
                  Text(tr(attachment.isVideo ? "正在获取视频地址…" : "正在加载清晰图片…"))
                }
              }
            }.font(.subheadline).foregroundStyle(.white)
              .padding(.bottom, 16).frame(maxWidth: .infinity)
              .background(alignment: .bottom) {
                LinearGradient(colors: [.clear, .black.opacity(0.82)], startPoint: .top, endPoint: .bottom)
                  .frame(height: 96).allowsHitTesting(false)
              }
          }
        } else {
          ProgressView(tr(attachment.isVideo ? "正在获取视频地址…" : "正在加载媒体…")).foregroundStyle(.white).tint(.white)
        }
      }.privacySensitive().opacity(obscured ? 0 : 1)
      .toolbar {
        ToolbarItem(placement: .topBarTrailing) {
          if photo != nil || player != nil {
            saveControl
          }
        }
      }
      .task(id: attempt) {
        // A cold thumbnail decode must not delay opening the selected media.
        guard let data = attachment.thumbnail, let pixels = await previews.image(data),
              !Task.isCancelled, !obscured, image == nil, error == nil else { return }
        preview = pixels
      }
      .task(id: attempt) { await present() }
      .task(id: saving) { if saving { await save() } }
      .alert(tr("保存失败"), isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })) {
        Button(tr("完成")) {}
      } message: { Text(tr(saveError ?? "保存失败，请重试")) }
      .sheet(item: $loginMode, onDismiss: retry) { mode in
        TelegramWebPanel(mode: mode, channel: nil, session: session, tr: tr) { loginMode = nil }
      }
      .onChange(of: scene) { _, value in if value != .active { player?.pause() } }
      .onChange(of: obscured) { _, hidden in
        if hidden && !(scene == .inactive && reader.requestingPhotoAccess) { stop() }
      }
      .onDisappear { stop() }
  }

  private func swipe(_ distance: CGFloat) {
    jump(item.index + ((distance < 0) == (direction == .leftToRight) ? 1 : -1))
  }

  private var attachment: TelegramWeb.TimelineMedia { item.entry.message.media[item.index] }
  private var imageIsPreview: Bool { image == nil }

  private func retry() {
    stop()
    error = nil
    attempt += 1
  }

  private func present() async {
    let entry = item.entry
    let message = entry.message
    guard let address = entry.address else { error = "未能定位这条消息，请刷新后重试。"; return }
    do {
      let (view, chat): (WKWebView, TelegramWeb.JoinedChat)
      if entry.sharedMedia {
        (view, chat) = try reader.pinnedPage(entry.chat)
      } else {
        (view, chat) = try await reader.resolve(address, session: session, known: entry.chat) { chat, location in
          TelegramWeb.sameChat(chat, id: entry.chat.id, isGroup: entry.chat.isGroup, at: location)
        }
        guard try await TelegramWeb.locateTimeline(in: view, chat: chat, mid: message.id) else {
          throw URLError(.resourceUnavailable)
        }
      }
      try Task.checkCancellation()
      guard !obscured else { return }
      let media = TelegramTimelineMedia(view: view, chat: chat, mid: message.id, index: item.index,
                                        attachmentID: attachment.attachmentID, sharedMedia: entry.sharedMedia)
      source = media
      do {
        if attachment.isVideo {
          let result = try await media.player()
          try Task.checkCancellation()
          guard source === media, !obscured else { throw CancellationError() }
          zoomed = false
          player = result
        } else {
          let data = try await media.image(cache: previews.photos)
          let pixels = await telegramImage(data, limit: 4096)
          try Task.checkCancellation()
          guard source === media, !obscured else { throw CancellationError() }
          guard let pixels else { throw URLError(.cannotDecodeContentData) }
          media.stop()
          source = nil
          photo = data
          image = pixels
          preview = nil
        }
      } catch {
        media.stop()
        if source === media { source = nil }
        if !Task.isCancelled {
          if !entry.sharedMedia { reader.discardIfCurrent(view) }
          if case SourceFailure.AccessDenied = error {
            preview = nil
            self.error = "该聊天限制内容访问。"
          } else if (error as? URLError)?.code == .resourceUnavailable {
            self.error = "未能定位这条消息，请刷新后重试。"
          } else if attachment.isVideo, let issue = error as? URLError {
            self.error = switch issue.code {
            case .timedOut: "请求超时"
            case .cannotDecodeContentData: "媒体格式不支持"
            case .cannotLoadFromNetwork: "此影片暂无可用播放地址"
            default: "此媒体暂时无法加载，请刷新后重试。"
            }
          } else {
            self.error = "此媒体暂时无法加载，请刷新后重试。"
          }
        }
      }
    } catch {
      guard !Task.isCancelled else { return }
      let key = TelegramReader.failure(error)
      if key == "请先在站点设置中登录 Telegram。" || key == "该聊天限制内容访问。" { preview = nil }
      self.error = key
    }
  }

  @ViewBuilder private var saveControl: some View {
    if saved {
      Image(systemName: "checkmark").accessibilityLabel(tr("已保存到相册"))
        .accessibilityIdentifier("tg-media-saved")
    } else if saving {
      Button { saving = false } label: {
        if attachment.isVideo && progress > 0 {
          ProgressView(value: progress).progressViewStyle(.circular)
        } else {
          ProgressView()
        }
      }.disabled(committed).accessibilityLabel(tr(committed ? "正在导出…" : "取消"))
        .accessibilityValue(Text(progress, format: .percent.precision(.fractionLength(0))))
    } else {
      Menu {
        Button {
          progress = 0
          saving = true
        } label: {
          Label(tr("保存到相册"), systemImage: "photo.on.rectangle")
        }
      } label: {
        Label(tr("下载"), systemImage: "square.and.arrow.down")
      }.accessibilityIdentifier("tg-media-save")
    }
  }

  private func save() async {
    defer {
      if !Task.isCancelled { saving = false; committed = false }
    }
    do {
      guard try await reader.authorizeSaving() else {
        saveError = attachment.isVideo ? "需要存储权限才能保存视频" : "需要相册权限才能保存图片"
        return
      }
      guard !obscured, saving, UIApplication.shared.applicationState == .active else { return }
      if let photo {
        committed = true
        try await PHPhotoLibrary.shared().performChanges {
          PHAssetCreationRequest.forAsset().addResource(with: .photo, data: photo, options: nil)
        }
      } else if let source, player != nil {
        player?.pause()
        try await source.withMovieFile({ file in
          try Task.checkCancellation()
          guard !obscured, saving else { throw CancellationError() }
          committed = true
          try await PHPhotoLibrary.shared().performChanges {
            let options = PHAssetResourceCreationOptions()
            options.shouldMoveFile = true
            PHAssetCreationRequest.forAsset().addResource(with: .video, fileURL: file, options: options)
          }
        }, progress: { progress = $0 })
      } else { throw URLError(.resourceUnavailable) }
      guard !Task.isCancelled else { return }
      saved = true
      ParkToastCenter.shared.show(tr("已保存到相册"))
    } catch {
      if !Task.isCancelled { saveError = "下载失败，请检查网络或存储空间后重试" }
    }
  }

  private func stop() {
    zoomed = false
    player?.pause()
    player = nil
    source?.stop()
    source = nil
    image = nil
    photo = nil
    preview = nil
    saving = false
    committed = false
    saved = false
  }
}

// The batch inbox and the per-chat browser have different lifetimes. Only
// this browser follows history, and only while it is visible and approved.
@MainActor @Observable private final class TelegramLibraryModel {
  enum Section: String { case media = "媒体", messages = "消息" }
  enum Filter: String, CaseIterable { case all = "全部", images = "图片", videos = "视频" }
  typealias Entry = TelegramWeb.FeedEntry
  private(set) var section = Section.media
  var filter = Filter.all
  private(set) var reader = TelegramReader()
  private(set) var previews = TelegramPreviews()
  private(set) var entries = [Entry]()
  private(set) var durations = [String: String]()
  private(set) var peer: TelegramWeb.JoinedChat?
  private(set) var failure: String?
  private(set) var loading = false
  private(set) var fallback = false
  private(set) var active = false
  private(set) var more = true
  private(set) var window = UUID()
  private(set) var autoAdvance = false
  private var cursor: String?
  private var starts = [String]()
  private var bytes = 0
  @ObservationIgnored private var job: Task<Void, Never>?
  var selected: TelegramFeed.Selection?
  var loginMode: TelegramWebPanel.Mode?
  var hasNewer: Bool { !starts.isEmpty }
  var full: Bool { entries.count >= 180 || bytes >= 12 * 1024 * 1024 }
  var tiles: [TelegramFeed.Tile] {
    var seen = Set<String>()
    var result = [TelegramFeed.Tile]()
    for entry in entries {
      for (index, media) in entry.message.media.enumerated() {
        guard filter == .all || media.isVideo == (filter == .videos) else { continue }
        let tile = TelegramFeed.Tile(entry: entry, index: index)
        if seen.insert(tile.id).inserted { result.append(tile) }
      }
    }
    return result
  }

  func clear(keepLogin: Bool = false) {
    active = false
    job?.cancel()
    job = nil
    reader.invalidate()
    reader = TelegramReader()
    peer = nil
    starts = []
    fallback = false
    if !keepLogin { loginMode = nil }
    resetWindow()
  }

  private func resetWindow() {
    selected = nil
    loading = false
    failure = nil
    cursor = starts.last
    more = true
    autoAdvance = false
    bytes = 0
    previews = TelegramPreviews()
    entries = []
    durations = [:]
    window = UUID()
  }

  func start(_ section: Section, target: TelegramWeb.FeedTarget, session: ProgressSession) {
    clear()
    self.section = section
    active = true
    load(target, session: session)
  }

  func move(older: Bool, target: TelegramWeb.FeedTarget, session: ProgressSession) {
    guard !loading, selected == nil else { return }
    if older {
      guard let cursor else { return }
      starts.append(cursor)
    } else {
      guard starts.popLast() != nil else { return }
      if starts.isEmpty {
        start(section, target: target, session: session)
        return
      }
    }
    resetWindow()
    load(target, session: session)
  }

  func open(_ item: TelegramFeed.Selection) {
    // Do not let a pagination scroll move the viewer's target during a tap.
    job?.cancel()
    loading = false
    selected = item
  }

  func load(_ target: TelegramWeb.FeedTarget, session: ProgressSession) {
    guard active, !loading, selected == nil else { return }
    loading = true
    failure = nil
    autoAdvance = false
    job = Task {
      defer { if !Task.isCancelled { loading = false } }
      do {
        let oldCount = section == .media ? tiles.count : entries.count
        // Limit the amount of scanning even in text-only chats. Always
        // advance from the unfiltered cursor, including fully filtered pages.
        for _ in 0..<4 {
          try Task.checkCancellation()
          do {
            try await readPage(target, session: session)
          } catch let issue as URLError where section == .media && !fallback && cursor == nil &&
            (issue.code == .resourceUnavailable || issue.code == .timedOut) && peer != nil {
            try Task.checkCancellation()
            reader.invalidate()
            reader = TelegramReader()
            fallback = true
            continue
          }
          let count = section == .media ? tiles.count : entries.count
          if !more || full || count - oldCount >= (section == .media ? (fallback ? 6 : 15) : 1) {
            break
          }
        }
        let count = section == .media ? tiles.count : entries.count
        autoAdvance = more && !full && count > oldCount
      } catch {
        guard !Task.isCancelled else { return }
        if case SourceFailure.AccessDenied = error { clear(); active = true }
        if case SourceFailure.LoginRequired = error { clear(); active = true }
        if peer == nil, (error as? URLError)?.code == .resourceUnavailable {
          failure = "无法读取此聊天，请确认已加入且仍有访问权限。"
        } else { failure = TelegramReader.failure(error) }
      }
    }
  }

  private func readPage(_ target: TelegramWeb.FeedTarget, session: ProgressSession) async throws {
    guard let address = target.url else { throw SourceFailure.AccessDenied }
    let (view, chat): (WKWebView, TelegramWeb.JoinedChat)
    if let peer, reader.view != nil {
      (view, chat) = try reader.pinnedPage(peer)
    } else {
      (view, chat) = try await reader.resolve(address, session: session, accepts: target.matches)
      if let peer, peer.id != chat.id || peer.isGroup != chat.isGroup { throw SourceFailure.AccessDenied }
      self.peer = chat
    }
    guard let url = view.url, target.matches(chat, at: url) else { throw SourceFailure.AccessDenied }
    let grid = section == .media && !fallback
    let page: TelegramWeb.TimelinePage
    var times = [String: String]()
    if grid {
      let media = try await TelegramWeb.sharedMedia(in: view, chat: chat, before: cursor)
      page = (media.messages, media.cursor, media.more)
      times = media.durations
    } else {
      page = try await TelegramWeb.olderTimeline(in: view, chat: chat, before: cursor)
    }
    let messages = try await session.visibleTelegramMessages(page.messages, chat: chat)
    try Task.checkCancellation()
    guard view.url == url, reader.view === view, !view.isLoading else { throw SourceFailure.AccessDenied }
    if case .local(let item) = target {
      guard TelegramChatSubscriptions.shared.targets.contains(where: { $0.id == item.id }) else {
        throw SourceFailure.AccessDenied
      }
      if section == .messages, cursor == nil, let latest = messages.first?.id {
        let seen = TelegramWeb.JoinedChat(id: chat.id, title: chat.title, isGroup: chat.isGroup, latestID: latest)
        _ = try? TelegramChatSubscriptions.shared.observe(seen, expected: item, opened: true)
      }
    }
    var ids = Set(entries.map(\.id))
    for message in messages where section == .messages || !message.media.isEmpty {
      let entry = Entry(chat: chat, message: message, address: url, sharedMedia: grid)
      guard ids.insert(entry.id).inserted else { continue }
      entries.append(entry)
      durations[message.id] = times[message.id]
      bytes += message.text.utf8.count + message.media.reduce(0) { $0 + ($1.thumbnail?.count ?? 0) }
    }
    more = page.more && page.cursor != nil
    if let next = page.cursor { cursor = next }
  }
}

@MainActor struct TelegramChatLibrary: View {
  let target: TelegramWeb.FeedTarget
  let session: ProgressSession
  let tr: (String) -> String
  let close: () -> Void
  var publicPosts: (() -> Void)?
  @State private var library = TelegramLibraryModel()
  @Environment(\.privacyObscured) private var obscured
  @Environment(\.scenePhase) private var scene
  private var available: Bool { scene == .active && !obscured }

  var body: some View {
    @Bindable var model = library
    let tiles = library.tiles
    let media = library.section == .media
    VStack(spacing: 0) {
      header(count: media ? tiles.count : library.entries.count)
      if !library.active {
        introduction
      } else {
        Picker(tr("媒体与消息"), selection: Binding(get: { library.section }, set: { section in
          if section != library.section && available { library.start(section, target: target, session: session) }
        })) {
          Text(tr("媒体")).tag(TelegramLibraryModel.Section.media).accessibilityIdentifier("tg-library-media")
          Text(tr("消息")).tag(TelegramLibraryModel.Section.messages).accessibilityIdentifier("tg-library-messages")
        }.pickerStyle(.segmented).padding(.horizontal, ParkGap.page).padding(.bottom, 10)
        GeometryReader { frame in
          ScrollView {
            LazyVStack(spacing: 0) {
              if library.fallback {
                Text(tr(library.loading && library.entries.isEmpty ? "共享媒体暂不可用，正在从消息中查找。" : "从消息中查找媒体"))
                  .font(.footnote).foregroundStyle(.secondary).padding(.bottom, 10)
              }
              if library.hasNewer {
                Button(tr("查看较新内容")) {
                  library.move(older: false, target: target, session: session)
                }.frame(minHeight: 44).disabled(library.loading)
              }
              if media {
                grid(tiles, width: frame.size.width)
              } else {
                ForEach(library.entries) { entry in
                  TelegramMessageCard(entry: entry, previews: library.previews, tr: tr) { index in
                    library.open(.init(entry: entry, index: index))
                  }.padding(.horizontal, ParkGap.page).padding(.vertical, 6)
                  Divider().padding(.horizontal, ParkGap.page)
                }
              }
              footer(empty: media ? tiles.isEmpty : library.entries.isEmpty)
                .frame(maxWidth: .infinity).padding(.vertical, 20)
            }
          }.id(library.window)
        }
      }
    }
    .overlay {
      if library.active {
        TelegramReadSurface(reader: library.reader, suspended: !available)
          .id(ObjectIdentifier(library.reader))
      }
    }
    .privacySensitive().opacity(obscured ? 0 : 1).accessibilityHidden(obscured).allowsHitTesting(!obscured)
    .sheet(item: $model.selected) { selection in
      TelegramMediaSheet(item: selection, reader: library.reader, previews: library.previews, session: session, tr: tr)
    }
    .sheet(item: $model.loginMode, onDismiss: { library.clear() }) { mode in
      TelegramWebPanel(mode: mode, channel: nil, session: session, tr: tr) { library.loginMode = nil }
    }
    .onReceive(NotificationCenter.default.publisher(for: TelegramWeb.willClear)) { _ in library.clear() }
    .onChange(of: scene) { _, next in
      library.reader.observePhotoPrompt(next)
      if next == .background || (next == .active && obscured) { library.clear(keepLogin: true) }
    }
    .onChange(of: obscured) { _, locked in
      if locked && !(scene == .inactive && library.reader.requestingPhotoAccess) { library.clear(keepLogin: true) }
    }
    .onDisappear { library.clear() }
  }

  private func header(count: Int) -> some View {
    HStack(spacing: 8) {
      ParkBack(tr("返回"), action: close)
      VStack(spacing: 2) {
        Text(verbatim: library.peer?.title ?? target.title).font(.headline).lineLimit(1)
        if count > 0 {
          Text(verbatim: tr("已加载 {count} 项").replacingOccurrences(of: "{count}", with: String(count)))
            .font(.caption).foregroundStyle(.secondary)
        }
      }.frame(maxWidth: .infinity)
      if library.active {
        Menu {
          if library.section == .media {
            Picker(tr("筛选"), selection: $library.filter) {
              ForEach(TelegramLibraryModel.Filter.allCases, id: \.self) { filter in
                Text(tr(filter.rawValue)).tag(filter)
              }
            }.pickerStyle(.inline)
          }
          Button { start() } label: { Label(tr("刷新"), systemImage: "arrow.clockwise") }
        } label: {
          ParkControlIcon(symbol: library.section == .media && library.filter != .all ?
            "line.3.horizontal.decrease.circle.fill" : "ellipsis")
        }.parkRoundButton().accessibilityLabel(tr(library.section == .media ? "筛选" : "刷新"))
      } else { Color.clear.frame(width: 44, height: 44) }
    }.parkHeader()
  }

  private var introduction: some View {
    ScrollView {
      VStack(spacing: 16) {
        Image(systemName: "photo.on.rectangle.angled").font(.system(size: 46)).foregroundStyle(.secondary)
        Text(tr("媒体与消息")).font(.title2.bold())
        Text(tr("使用本机的 Telegram 登录读取此聊天的媒体和消息，可能会标为已读。未保存的内容仅在本页显示。"))
          .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
        Button(action: start) {
          Text(tr("查看媒体与消息")).frame(maxWidth: .infinity)
        }.parkPrimary().accessibilityIdentifier("tg-library-read").padding(.top, 8)
        if let publicPosts {
          Button(tr("查看公开帖子"), action: publicPosts).frame(minHeight: 44)
        }
      }.frame(maxWidth: 370).padding(.horizontal, 30).padding(.top, 80).frame(maxWidth: .infinity)
    }
  }

  private func grid(_ tiles: [TelegramFeed.Tile], width: CGFloat) -> some View {
    let columns = min(12, max(3, Int(width / 84)))
    return LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 1), spacing: 2), count: columns), spacing: 2) {
      ForEach(Array(tiles.enumerated()), id: \.element.id) { offset, tile in
        let media = tile.entry.message.media[tile.index]
        Button {
          library.open(.init(entry: tile.entry, index: tile.index, gallery: tiles, start: offset))
        } label: {
          Color.secondary.opacity(0.12).aspectRatio(1, contentMode: .fit)
            .overlay {
              if let data = media.thumbnail {
                TelegramPreview(data: data, previews: library.previews, fit: false).id(data)
              } else {
                Image(systemName: media.isVideo ? "film" : "photo").foregroundStyle(.secondary)
              }
            }.clipped()
            .overlay(alignment: .bottomTrailing) {
              if media.isVideo {
                HStack(spacing: 3) {
                  Image(systemName: "play.fill").imageScale(.small)
                  if let time = library.durations[tile.entry.message.id] { Text(verbatim: time).monospacedDigit() }
                }.font(.caption2.bold()).foregroundStyle(.white).padding(.horizontal, 5).padding(.vertical, 3)
                  .background(.black.opacity(0.55), in: Capsule()).padding(3)
              }
            }.contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(tr(media.isVideo ? "视频" : "图片") + " \(offset + 1)")
          .accessibilityIdentifier("tg-grid-\(offset)")
      }
    }
  }

  @ViewBuilder private func footer(empty: Bool) -> some View {
    if library.loading {
      ProgressView().accessibilityLabel(tr("正在读取 Telegram 订阅…"))
    } else if let failure = library.failure {
      VStack(spacing: 14) {
        Text(tr(failure)).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
        if failure == "请先在站点设置中登录 Telegram。" {
          Button(tr("手机号登录")) { library.loginMode = .phone }.parkPrimary()
          Button(tr("扫码登录")) { library.loginMode = .qr }.parkSecondary()
        } else {
          Button(tr("重试")) { if library.entries.isEmpty && !library.hasNewer { start() } else { more() } }.parkSecondary()
        }
        if let publicPosts {
          Button(tr("查看公开帖子"), action: publicPosts).frame(minHeight: 44)
        }
      }.padding(.horizontal, ParkGap.page)
    } else {
      VStack(spacing: 10) {
        if empty {
          Text(tr(library.section == .media ? "暂无可显示的媒体" : "没有可显示的近期消息"))
            .font(.subheadline).foregroundStyle(.secondary)
        }
        if library.more && library.full {
          Button(tr("查看较早内容")) {
            library.move(older: true, target: target, session: session)
          }.parkSecondary()
        } else if library.more {
          Button(tr("加载更多"), action: more).frame(minHeight: 44)
            .onAppear { if library.autoAdvance && !empty { more() } }
        } else if !empty {
          Text(tr("暂未读到更早的内容")).font(.footnote).foregroundStyle(.secondary)
          Button(tr("重试"), action: more).frame(minHeight: 44)
        } else {
          Button(tr("刷新"), action: start).frame(minHeight: 44)
        }
      }
    }
  }

  private func start() {
    if available { library.start(library.section, target: target, session: session) }
  }

  private func more() {
    if available { library.load(target, session: session) }
  }
}
