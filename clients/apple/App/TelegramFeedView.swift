import AVKit
import Observation
import ParkCore
import SwiftUI
import WebKit

// Lifetime is scoped to one visible subscription page. A fresh view per peer
// prevents a fast hash change from picking up the previous chat's bubbles.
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

  var pending: Request?
  var selected: Selection?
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
    targets = request.targets
  }

  func clear() {
    sessionID = UUID()
    selected = nil
    pending = nil
    targets.removeAll()
    issues.removeAll()
    position = 0
    opened = false
    buffer = .init()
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
  @State private var finished = false
  @Environment(\.scenePhase) private var scene
  @Environment(\.privacyObscured) private var obscured

  var body: some View {
    ZStack {
      if let browser {
        TelegramPage(view: browser, url: address, mode: .browse, suspended: obscured || scene != .active,
                     loading: $loading, failed: $failed, manual: .constant(false))
      }
      // Web K renders lazily. Leave it laid out behind an opaque shield rather
      // than shrinking its viewport, including during navigation and failures.
      Color.black
    }
    .allowsHitTesting(false).accessibilityHidden(true).opacity(0.001)
    .task(id: scene) {
      guard !obscured, scene == .active, !finished else { return }
      do {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = try TelegramWeb.store(proxy: await session.privacySettings().proxy)
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.mediaTypesRequiringUserActionForPlayback = .all
        #if os(iOS)
        config.allowsInlineMediaPlayback = true
        #endif
        try Task.checkCancellation()
        let view = browser ?? WKWebView(frame: .zero, configuration: config)
        if browser == nil { browser = view }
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
            if signInSince == nil, let chat = try await TelegramWeb.currentJoinedChat(in: view),
               view.url == url, accepts(chat, url) {
              try Task.checkCancellation()
              try await read(view, chat)
              try Task.checkCancellation()
              finished = true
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
      if failed && !finished { reject("暂时无法打开 Telegram，请检查网络或代理后重试。") }
    }
  }

  private func reject(_ key: String) {
    guard !Task.isCancelled, !finished, !obscured, scene == .active else { return }
    finished = true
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
        var messages: [TelegramWeb.TimelineMessage] = []
        for attempt in 0..<7 {
          try await Task.sleep(for: .milliseconds(attempt == 0 ? 650 : 400))
          guard let url = view.url, target.matches(chat, at: url) else { throw SourceFailure.AccessDenied }
          messages = try await TelegramWeb.timeline(in: view, chat: chat)
          if attempt >= 2, !messages.isEmpty,
             !messages.contains(where: { $0.media.contains(where: { $0.thumbnail == nil }) }) { break }
        }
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
          }.id([request.uuidString, target.id]).allowsHitTesting(false)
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
      .sheet(item: $model.selected) { item in
        TelegramMediaSheet(item: item, session: session, tr: tr)
      }
      .onReceive(NotificationCenter.default.publisher(for: TelegramWeb.willClear)) { _ in feed.clear() }
      .onChange(of: scene) { _, next in if next == .background { feed.clear() } }
      .onChange(of: obscured) { _, locked in if locked { feed.clear() } }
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
                Button(tr("重新读取")) { feed.request([target]) }.buttonStyle(.borderless).frame(minHeight: 44)
              }
            }.parkListRow(.large)
          }
        }
        if feed.current == nil && feed.buffer.entries.isEmpty && feed.issues.isEmpty {
          Text(tr("没有可显示的近期消息")).foregroundStyle(.secondary)
        }
        ForEach(feed.buffer.entries) { entry in
          TelegramMessageCard(entry: entry, tr: tr) { index in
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
                  if let data = media.thumbnail, let image = telegramImage(data) {
                    image.resizable().aspectRatio(contentMode: columns == 1 ? .fit : .fill)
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

private func telegramImage(_ data: Data) -> Image? {
  #if os(iOS)
  guard let image = UIImage(data: data) else { return nil }
  return Image(uiImage: image)
  #else
  guard let image = NSImage(data: data) else { return nil }
  return Image(nsImage: image)
  #endif
}

/// Only the selected attachment is requested, using its exact peer and
/// message, not the public channel's possibly changed username.
@MainActor private struct TelegramMediaSheet: View {
  let item: TelegramFeed.Selection
  let session: ProgressSession
  let tr: (String) -> String
  @Environment(\.dismiss) private var dismiss
  @Environment(\.privacyObscured) private var obscured
  @Environment(\.scenePhase) private var scene
  @State private var source: TelegramTimelineMedia?
  @State private var player: AVPlayer?
  @State private var image: Image?
  @State private var error: String?
  @State private var attempt = 0

  var body: some View {
    ErokoSheet(title: item.entry.chat.title, closeTitle: tr("关闭"), close: { dismiss() }) {
      EmptyView()
    } content: {
      ZStack {
        if error == nil, let url = TelegramWeb.chatURL(id: item.entry.chat.id) {
          TelegramReadSurface(session: session, address: url, accepts: { chat, location in
            chat.id == item.entry.chat.id && chat.isGroup == item.entry.chat.isGroup
              && location.fragment == chat.id
          }, read: present, fail: { error = $0 }).id(attempt)
        }
        Color.black
        if let error {
          ParkEmptyState(icon: "exclamationmark.triangle", title: tr(error), actionTitle: tr("重试")) {
            stop()
            attempt += 1
            self.error = nil
          }.padding().foregroundStyle(.white)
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
          image.resizable().scaledToFit()
        } else {
          ProgressView(tr("正在加载媒体…")).foregroundStyle(.white).tint(.white)
        }
      }.privacySensitive().opacity(obscured ? 0 : 1)
    }
    .onChange(of: scene) { _, value in if value != .active { player?.pause() } }
    .onReceive(NotificationCenter.default.publisher(for: TelegramWeb.willClear)) { _ in stop(); dismiss() }
    .onDisappear { stop() }
  }

  private func present(_ view: WKWebView, chat: TelegramWeb.JoinedChat) async throws {
    let message = item.entry.message
    for i in 0...6 {
      let rows = try await TelegramWeb.timeline(in: view, chat: chat)
      if let row = rows.first(where: { $0.id == message.id }), row.media.indices.contains(item.index),
         row.media[item.index].isVideo == message.media[item.index].isVideo {
        source?.stop()
        let media = TelegramTimelineMedia(view: view, chat: chat, mid: message.id, index: item.index)
        source = media
        do {
          if row.media[item.index].isVideo {
            let result = try await media.player()
            try Task.checkCancellation()
            player = result
          } else {
            let data = try await media.image()
            try Task.checkCancellation()
            image = telegramImage(data)
            if image == nil { error = "此媒体暂时无法加载，请刷新后重试。" }
          }
        } catch {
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
