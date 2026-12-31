import AVKit
import ImageIO
import Observation
import ParkCore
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
  struct Selection: Identifiable {
    let id = UUID()
    let entry: TelegramWeb.FeedEntry
    let index: Int
  }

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
    case .ready(let chat, let messages):
      if case .local(let item) = target {
        guard TelegramChatSubscriptions.shared.targets.contains(where: { $0.id == item.id }) else { return }
        // An explicit single-chat read may consume its marker, never a failed
        // read, an empty response or a check of multiple subscriptions.
        if let latest = messages.compactMap({ UInt64($0.id) }).max() {
          let seen = TelegramWeb.JoinedChat(id: chat.id, title: chat.title, isGroup: chat.isGroup, latestID: String(latest))
          _ = try? TelegramChatSubscriptions.shared.observe(seen, expected: item, opened: opened)
        }
      }
      buffer.include(messages, from: chat)
    }
  }
}

enum TelegramBatch {
  case ready(TelegramWeb.JoinedChat, [TelegramWeb.TimelineMessage])
  case failed(String)
}

/// No window, editable fields or navigation are exposed here. Only the
/// official Telegram origin may handle a read, in the existing profile.
@MainActor private struct TelegramReadSurface: View {
  let session: ProgressSession
  let address: URL
  let accepts: (TelegramWeb.JoinedChat, URL) -> Bool
  let read: (WKWebView, TelegramWeb.JoinedChat) async throws -> Void
  let fail: (String) -> Void
  @State private var browser: WKWebView?
  @State private var loading = true
  @State private var failed = false
  private struct ReadID: Equatable {
    let address: URL
    let scene: ScenePhase
    let obscured: Bool
  }
  @State private var finished: URL?
  @State private var previousPeer: String?
  @Environment(\.scenePhase) private var scene
  @Environment(\.privacyObscured) private var obscured

  var body: some View {
    ZStack {
      if let browser {
        TelegramPage(view: browser, url: address, mode: .browse, suspended: obscured || scene != .active,
                     loading: $loading, failed: $failed, manual: .constant(false))
          .id(ObjectIdentifier(browser))
      }
      // Web K renders lazily. Leave it laid out behind an opaque shield rather
      // than shrinking its viewport, including during navigation and failures.
      Color.black
    }
    .allowsHitTesting(false).accessibilityHidden(true).opacity(0.001)
    .task(id: ReadID(address: address, scene: scene, obscured: obscured)) {
      guard !obscured, scene == .active, finished != address else { return }
      do {
        let view: WKWebView
        var stalePeer: String?
        if let browser, let previousPeer, let finished, browser.url == finished,
           !failed, !loading, !browser.isLoading, TelegramWeb.allows(finished), TelegramWeb.allows(address),
           let fragment = address.fragment(percentEncoded: true) {
          // Public handles do not encode a peer ID. The old header and bubbles
          // can remain visible after the hash changes. Never accept that peer.
          if fragment.hasPrefix("@") { stalePeer = previousPeer }
          view = browser
          _ = try await view.callAsyncJavaScript("location.hash = next;", arguments: ["next": fragment],
                                                  in: nil, contentWorld: .defaultClient)
          try Task.checkCancellation()
        } else {
          let config = WKWebViewConfiguration()
          config.websiteDataStore = try TelegramWeb.store(proxy: await session.privacySettings().proxy)
          config.preferences.javaScriptCanOpenWindowsAutomatically = false
          config.mediaTypesRequiringUserActionForPlayback = .all
          #if os(iOS)
          config.allowsInlineMediaPlayback = true
          #endif
          try Task.checkCancellation()
          loading = true
          failed = false
          view = WKWebView(frame: .zero, configuration: config)
          browser = view
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(18))
        var signInSince: ContinuousClock.Instant?
        while ContinuousClock.now < deadline {
          try Task.checkCancellation()
          guard !obscured, scene == .active else { return }
          if failed { throw SourceFailure.Network }
          if !loading, !view.isLoading, let url = view.url, TelegramWeb.allows(url) {
            let login = try? await view.callAsyncJavaScript(
              "return document.body?.classList.contains('has-auth-pages') === true;",
              arguments: [:], in: nil, contentWorld: .defaultClient)
            try Task.checkCancellation()
            // Web K briefly renders sign-in markup while restoring a session.
            if login as? Bool == true {
              if let since = signInSince, since.duration(to: .now) >= .seconds(3) {
                throw SourceFailure.LoginRequired
              }
              if signInSince == nil { signInSince = .now }
            } else {
              signInSince = nil
            }
            if signInSince == nil, let chat = try await TelegramWeb.currentJoinedChat(in: view, previousPeer: stalePeer),
               view.url == url, accepts(chat, url) {
              try Task.checkCancellation()
              try await read(view, chat)
              try Task.checkCancellation()
              previousPeer = chat.id
              finished = address
              return
            }
          }
          try await Task.sleep(for: .milliseconds(300))
        }
        reject(loading ? "暂时无法打开 Telegram，请检查网络或代理后重试。" : "无法读取此聊天，请确认已加入且仍有访问权限。")
      } catch SourceFailure.LoginRequired {
        reject("请先在站点设置中登录 Telegram。")
      } catch SourceFailure.AccessDenied {
        reject("该聊天限制内容访问。")
      } catch {
        reject("暂时无法打开 Telegram，请检查网络或代理后重试。")
      }
    }
    .onChange(of: failed) { _, failed in
      if failed && finished != address { reject("暂时无法打开 Telegram，请检查网络或代理后重试。") }
    }
  }

  private func reject(_ key: String) {
    guard !Task.isCancelled, finished != address, !obscured, scene == .active else { return }
    previousPeer = nil
    finished = address
    fail(key)
  }
}

@MainActor private struct TelegramFeedReader: View {
  let session: ProgressSession
  let target: TelegramWeb.FeedTarget
  let complete: (TelegramBatch) -> Void

  var body: some View {
    if let url = target.url {
      TelegramReadSurface(session: session, address: url, accepts: target.matches) { view, chat in
        // The header is often available before the message list and image previews.
        for attempt in 0..<7 {
          try await Task.sleep(for: .milliseconds(attempt == 0 ? 650 : 400))
          guard let url = view.url, target.matches(chat, at: url) else { throw SourceFailure.AccessDenied }
          if attempt == 6 { break }
          if try await TelegramWeb.timelineReady(in: view, chat: chat) { break }
        }
        guard let url = view.url, target.matches(chat, at: url) else { throw SourceFailure.AccessDenied }
        let messages = try await TelegramWeb.timeline(in: view, chat: chat)
        guard view.url == url else { throw SourceFailure.AccessDenied }
        let filtered = try await session.visibleTelegramMessages(messages, chat: chat)
        try Task.checkCancellation()
        complete(.ready(chat, filtered))
      } fail: { complete(.failed($0)) }
    } else {
      Color.clear.task { complete(.failed("无法读取此聊天，请确认已加入且仍有访问权限。")) }
    }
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
        if let target = feed.current, feed.selected == nil, !obscured, scene == .active {
          TelegramFeedReader(session: session, target: target) { batch in
            feed.received(batch, target: target, request: request)
          }.id(request).allowsHitTesting(false)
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
             tr("将使用此设备已登录的 Telegram 读取所选订阅的近期消息，可能会将消息标为已读。图片、视频和文字仅在本页临时显示，离开后清除。"))
      }
      .sheet(item: $model.loginMode, onDismiss: {
        defer { feed.loginTarget = nil }
        // Closing Web K is not authentication or consent to read the chat.
        if let target = feed.loginTarget, !obscured, scene == .active { feed.request([target]) }
      }) { mode in
        TelegramWebPanel(mode: mode, channel: nil, session: session, tr: tr) { feed.loginMode = nil }
      }
      .sheet(item: $model.selected) { item in
        TelegramMediaSheet(item: item, session: session, tr: tr)
      }
      .onReceive(NotificationCenter.default.publisher(for: TelegramWeb.willClear)) { _ in feed.clear() }
      .onChange(of: scene) { _, next in if next == .background { feed.clear(keepingSignIn: true) } }
      .onChange(of: obscured) { _, locked in if locked { feed.clear(keepingSignIn: true) } }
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
          Text(date, style: .relative).font(.caption).foregroundStyle(.secondary).lineLimit(1)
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
  let session: ProgressSession
  let tr: (String) -> String
  @Environment(\.dismiss) private var dismiss
  @State private var selectedIndex: Int?
  @Environment(\.privacyObscured) private var obscured

  var body: some View {
    let index = selectedIndex ?? item.index
    let count = item.entry.message.media.count
    ErokoSheet(title: item.entry.chat.title, closeTitle: tr("关闭"), close: { dismiss() }) {
      EmptyView()
    } content: {
      VStack(spacing: 0) {
        // Each attachment owns its loader and player. An outgoing web task
        // must never publish media into the newly selected attachment.
        TelegramAttachment(item: .init(entry: item.entry, index: index), session: session, tr: tr) { next in
          if (0..<count).contains(next) { selectedIndex = next }
        }.id(index).frame(maxWidth: .infinity, maxHeight: .infinity)
        if count > 1 {
          ErokoPager(position: index, count: count, tr: tr) { selectedIndex = $0 }
            .padding(.horizontal, ParkGap.page)
        }
      }.background(.black).environment(\.colorScheme, .dark).parkFoldSafePane()
    }
    .privacySensitive().opacity(obscured ? 0 : 1).accessibilityHidden(obscured).allowsHitTesting(!obscured)
    .onReceive(NotificationCenter.default.publisher(for: TelegramWeb.willClear)) { _ in dismiss() }
  }
}

@MainActor private struct TelegramAttachment: View {
  let item: TelegramFeed.Selection
  let session: ProgressSession
  let tr: (String) -> String
  let jump: (Int) -> Void
  @State private var scale: CGFloat = 1
  @State private var origin: CGSize = .zero
  @State private var loginMode: TelegramWebPanel.Mode?
  @State private var pinching = false
  @GestureState private var magnification: CGFloat = 1
  @GestureState private var drag: CGSize = .zero
  @Environment(\.layoutDirection) private var direction
  @Environment(\.privacyObscured) private var obscured
  @Environment(\.scenePhase) private var scene
  @State private var source: TelegramTimelineMedia?
  @State private var player: AVPlayer?
  @State private var image: Image?
  @State private var error: String?
  @State private var attempt = 0

  var body: some View {
      ZStack {
        if image == nil, error == nil, let url = TelegramWeb.chatURL(id: item.entry.chat.id) {
          TelegramReadSurface(session: session, address: url, accepts: { chat, location in
            chat.id == item.entry.chat.id && chat.isGroup == item.entry.chat.isGroup
              && location.fragment == chat.id
          }, read: present, fail: { error = $0 }).id(attempt)
        }
        Color.black
        if let error {
          VStack(spacing: 8) {
            ParkEmptyState(icon: "exclamationmark.triangle", title: tr(error), actionTitle: tr("重试")) {
              stop()
              attempt += 1
              self.error = nil
            }.padding()
            if error == "请先在站点设置中登录 Telegram。" {
              Button(tr("网页登录")) { loginMode = .phone }.parkSecondary()
            }
          }
        } else if let player {
          VideoPlayer(player: player)
            .task {
              player.play()
              while !Task.isCancelled {
                if player.currentItem?.status == .failed || player.status == .failed {
                  stop()
                  error = "此媒体暂时无法加载，请刷新后重试。"
                  return
                }
                try? await Task.sleep(for: .milliseconds(500))
              }
            }
        } else if let image {
          GeometryReader { proxy in
            let factor = min(5, max(1, scale * magnification))
            image.resizable().scaledToFit().frame(width: proxy.size.width, height: proxy.size.height)
              .scaleEffect(factor).offset(clamped(drag, at: factor, size: proxy.size))
              .contentShape(Rectangle())
              .gesture(MagnifyGesture().updating($magnification) { value, state, _ in state = value.magnification }
                .onChanged { _ in pinching = true }
                .onEnded { value in
                  scale = min(5, max(1, scale * value.magnification))
                  origin = clamped(.zero, at: scale, size: proxy.size)
                })
              .onTapGesture(count: 2) { scale = scale > 1 ? 1 : 2; origin = .zero }
          }.clipped()
        } else {
          ProgressView(tr("正在加载媒体…")).foregroundStyle(.white).tint(.white)
        }
      }.privacySensitive().opacity(obscured ? 0 : 1)
      .contentShape(Rectangle())
      .simultaneousGesture(DragGesture(minimumDistance: 18)
        .updating($drag) { value, state, _ in if scale > 1 { state = value.translation } }
        .onEnded { value in
          guard !pinching else { return }
          let delta = value.translation
          if scale > 1 {
            origin = clamped(delta, at: scale, size: canvas)
          } else if magnification == 1, abs(delta.width) > 55, abs(delta.width) > 2 * abs(delta.height),
                    player == nil || value.startLocation.y < canvas.height - 80 {
            jump(item.index + ((delta.width < 0) == (direction == .leftToRight) ? 1 : -1))
          }
        })
      .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
        canvas = size
        origin = clamped(.zero, at: scale, size: size)
      }
      .task(id: magnification == 1) {
        if magnification == 1 {
          try? await Task.sleep(for: .milliseconds(180))
          if !Task.isCancelled { pinching = false }
        }
      }
      .sheet(item: $loginMode) { mode in
        TelegramWebPanel(mode: mode, channel: nil, session: session, tr: tr) { loginMode = nil }
      }
      .onChange(of: scene) { _, value in if value != .active { player?.pause() } }
      .onChange(of: obscured) { _, hidden in if hidden { stop() } }
      .onDisappear { stop() }
  }

  @State private var canvas: CGSize = .zero
  @State private var aspect: CGFloat = 1
  private func clamped(_ delta: CGSize, at factor: CGFloat, size: CGSize) -> CGSize {
    let x = max(0, (min(size.width, size.height * aspect) * factor - size.width) / 2)
    let y = max(0, (min(size.height, size.width / aspect) * factor - size.height) / 2)
    return CGSize(width: min(x, max(-x, origin.width + delta.width)),
                  height: min(y, max(-y, origin.height + delta.height)))
  }

  private func present(_ view: WKWebView, chat: TelegramWeb.JoinedChat) async throws {
    let message = item.entry.message
    for i in 0...6 {
      let isVideo = message.media[item.index].isVideo
      if try await TelegramWeb.hasAttachment(in: view, chat: chat, mid: message.id,
                                             index: item.index, isVideo: isVideo) {
        try Task.checkCancellation()
        source?.stop()
        let media = TelegramTimelineMedia(view: view, chat: chat, mid: message.id, index: item.index)
        source = media
        do {
          if isVideo {
            let result = try await media.player()
            try Task.checkCancellation()
            player = result
          } else {
            let data = try await media.image()
            try Task.checkCancellation()
            let pixels = await telegramImage(data, limit: 2560)
            try Task.checkCancellation()
            guard let pixels else { throw URLError(.cannotDecodeContentData) }
            media.stop()
            source = nil
            aspect = CGFloat(pixels.width) / CGFloat(pixels.height)
            image = Image(decorative: pixels, scale: 1)
          }
        } catch {
          media.stop()
          if source === media { source = nil }
          if !Task.isCancelled { self.error = "此媒体暂时无法加载，请刷新后重试。" }
        }
        return
      }
      if i < 6 { try await Task.sleep(for: .milliseconds(400)) }
    }
    error = "此消息已不在近期列表中。"
  }

  private func stop() {
    player?.pause()
    player = nil
    source?.stop()
    source = nil
    image = nil
  }
}
