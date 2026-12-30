import ParkCore
import SwiftUI
import WebKit

/// Telegram owns the sign-in flow, including second factor and QR renewal.
/// Dismissing this window never authenticates a plugin or exports website data.
@MainActor struct TelegramWebPanel: View {
  static let subscriptionAdded = Notification.Name("Eroko.telegramSubscriptionAdded")
  private struct ChannelDraft: Identifiable {
    let id = UUID()
    let username: String?
  }
  private enum ChatNotice: Int, Identifiable {
    case missing, duplicate, failure
    var id: Int { rawValue }
  }
  enum Mode: String, Identifiable {
    case phone, qr, browse, joined
    var id: String { rawValue }
  }
  let mode: Mode
  let channel: String?
  let session: ProgressSession
  let tr: (String) -> String
  let close: () -> Void
  var localTarget: TelegramChatSubscriptions.Target? = nil

  @Environment(\.privacyObscured) private var obscured
  @Environment(\.locale) private var locale
  @State private var browser: WKWebView?
  @State private var loading = true
  @State private var failed = false
  @State private var manual = false
  @State private var attempt = 0
  @State private var page: TelegramWeb.ChannelPage = .loading
  @State private var selection: TelegramWeb.JoinedChannel?
  @State private var readingChat = false
  @State private var notice: ChatNotice?
  @State private var adding = false
  @State private var draft: ChannelDraft?
  @State private var pendingChat: TelegramWeb.JoinedChat?
  @State private var saved = false
  @State private var reread = 0
  @State private var query = ""
  @Environment(\.scenePhase) private var scene

  private var listing: Bool {
    guard mode == .joined else { return false }
    switch page {
    case .list, .loading: return true
    default: return false
    }
  }

  var body: some View {
    ErokoSheet(title: listing ? tr("已加入的频道") : "web.telegram.org", closeTitle: tr("关闭"), close: close) {
      Button {
        if mode == .joined && !failed && (page == .unavailable || page == .login) {
          reread += 1
        } else { attempt += 1 }
      } label: {
        if mode == .joined && page == .opened {
          Label(tr("已加入的频道"), systemImage: "list.bullet")
        } else {
          Label(tr("刷新"), systemImage: "arrow.clockwise")
        }
      }.labelStyle(.iconOnly).disabled(selection != nil || readingChat)
    } content: {
      VStack(spacing: 0) {
        if !failed && mode == .joined && (page == .login || page == .unavailable) {
          Text(tr(page == .login ? "请先在 Telegram 网页中登录，再点刷新。" :
                    "请在 Telegram 网页打开搜索，留空并选择「频道」，然后点「重新读取频道」。"))
            .font(.footnote).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, ParkGap.page).padding(.vertical, 8)
        }
        if !failed && (mode == .phone || mode == .qr) {
          Label {
            Text(tr(manual ? "如果没有自动切换，请在网页中选择登录方式。" :
                    (mode == .phone ? "仅在 Telegram 官方网页输入验证码和两步验证密码。验证码可能发到已登录的 Telegram 设备。" :
                      "用另一台已登录 Telegram 的设备，前往「设置 → 设备 → 连接桌面设备」扫码确认。")))
          } icon: {
            Image(systemName: mode == .qr ? "qrcode" : "lock.shield")
          }
          .font(.footnote).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
          .padding(.horizontal, ParkGap.page).padding(.vertical, 8)
        }
        if failed {
          ParkEmptyState(icon: "wifi.exclamationmark",
                         title: tr("暂时无法打开 Telegram，请检查网络或代理后重试。"),
                         actionTitle: tr("重试"), action: { attempt += 1 })
        } else if let browser {
          TelegramPage(view: browser, url: localTarget.flatMap { TelegramWeb.chatURL(id: $0.id) } ?? TelegramWeb.page(channel: channel), mode: mode,
                       suspended: obscured, loading: $loading, failed: $failed, manual: $manual)
            .id(ObjectIdentifier(browser)).accessibilityIdentifier("telegram-official-web")
            .allowsHitTesting(!listing && !readingChat).accessibilityHidden(listing)
            .overlay {
              if listing {
                // Keep Web K in the view hierarchy while its tabs finish rendering.
                ZStack {
                  if case let .list(rows) = page {
                    channelList(rows)
                  } else {
                    ProgressView(tr("正在读取已加入的频道…"))
                  }
                }.frame(maxWidth: .infinity, maxHeight: .infinity).nextCanvas()
              } else if loading { ProgressView().allowsHitTesting(false) }
            }
            .task(id: mode == .joined && !loading && !obscured && scene == .active && draft == nil ? reread : nil) {
              guard mode == .joined, !loading, !obscured, scene == .active, draft == nil else { return }
              await readChannels(browser)
            }
            .task(id: !obscured && scene == .active ? selection?.id : nil) {
              guard let selection, !obscured, scene == .active else { return }
              await selectChannel(selection, in: browser)
            }
            .task(id: readingChat && !obscured && scene == .active) {
              guard readingChat, !obscured, scene == .active else { return }
              let result = (try? await TelegramWeb.currentChat(in: browser)) ?? .unavailable
              guard !Task.isCancelled, browser === self.browser, readingChat else { return }
              readingChat = false
              prepareDraft(result)
            }
            .task(id: localTarget != nil && !loading && !obscured && scene == .active) {
              guard let localTarget, !loading, !obscured, scene == .active else { return }
              _ = await observeTelegramChat(localTarget, in: browser, opened: true)
            }
          if (mode == .browse && localTarget == nil) || (mode == .joined && (page == .unavailable || page == .opened)) {
            channelActions
          }
        } else {
          ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
      }
      .privacySensitive().opacity(obscured ? 0 : 1).accessibilityHidden(obscured)
    }
    .sheet(item: $draft) { item in
      SubscriptionEditor(session: session, original: nil, locale: locale.identifier, tr: tr,
                         telegramOnly: true, telegramUsername: item.username) {
        draft = nil
        saved = true
        NotificationCenter.default.post(name: Self.subscriptionAdded, object: nil)
      }
    }
    .alert(tr("已添加订阅"), isPresented: $saved) { Button(tr("完成")) {} }
    .alert(tr("添加订阅"), isPresented: Binding(get: { pendingChat != nil },
           set: { if !$0 { pendingChat = nil } }), presenting: pendingChat) { chat in
      Button(tr("取消"), role: .cancel) {}
      Button(tr("保存")) {
        guard !obscured, scene == .active, browser != nil else { return }
        do {
          if try TelegramChatSubscriptions.shared.add(chat) {
            saved = true
            NotificationCenter.default.post(name: Self.subscriptionAdded, object: nil)
          } else { notice = .duplicate }
        } catch { notice = .failure }
      }
    } message: { chat in
      Text(verbatim: chat.title + " · " + tr(chat.isGroup ? "讨论群" : "频道") + "\n\n" +
           tr("仅保存名称、聊天编号和最新消息编号。内容留在 Telegram 内，清除网页登录时移除本机订阅。"))
    }
    .alert(item: $notice) { value in
      if value != .missing {
        return Alert(title: Text(tr(value == .duplicate ? "该订阅目标已存在" : "订阅保存失败，请重试")),
                     dismissButton: .default(Text(tr("完成"))))
      }
      return Alert(title: Text(tr("未能识别当前群组或频道")),
                   message: Text(tr("请先打开已加入的群组或频道，等聊天加载后重试。公开频道也可以手动添加链接。")),
                   primaryButton: .default(Text(tr("手动添加"))) { draft = ChannelDraft(username: nil) },
                   secondaryButton: .cancel(Text(tr("取消"))))
    }
    .task(id: attempt) {
      browser = nil
      page = .loading
      selection = nil
      readingChat = false
      notice = nil
      adding = false
      query = ""
      loading = true
      failed = false
      manual = false
      do {
        let proxy = try await session.privacySettings().proxy
        try Task.checkCancellation()
        let config = WKWebViewConfiguration()
        config.websiteDataStore = try TelegramWeb.store(proxy: proxy)
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        #if os(iOS)
        config.allowsInlineMediaPlayback = true
        #endif
        browser = WKWebView(frame: .zero, configuration: config)
      } catch {
        if !Task.isCancelled { failed = true }
      }
    }
    .onChange(of: scene) { _, next in
      if next != .active { readingChat = false }
      guard mode == .joined, next == .background, listing else { return }
      selection = nil
      query = ""
      page = .loading
    }
    .onReceive(NotificationCenter.default.publisher(for: TelegramWeb.willClear)) { _ in
      pendingChat = nil
      browser?.stopLoading()
      browser = nil
      close()
    }
  }

  private func prepareDraft(_ result: TelegramWeb.ChatTarget) {
    switch result {
    case .channel(let name): draft = ChannelDraft(username: name)
    case .chat(let chat): pendingChat = chat
    case .unavailable: notice = .missing
    }
  }

  private func readChannels(_ view: WKWebView) async {
    if page == .loading || page == .login {
      let result = try? await TelegramWeb.joinedChannels(in: view)
      guard !Task.isCancelled, browser === view else { return }
      page = result ?? .unavailable
    }
    // The user may navigate to Channels after the initial search timed out.
    // Observe only the visible tab, never reset the search field or reload it.
    for _ in 0..<60 {
      guard page == .unavailable, !readingChat, !Task.isCancelled, browser === view else { return }
      let result = try? await TelegramWeb.visibleJoinedChannels(in: view)
      guard !Task.isCancelled, browser === view, page == .unavailable, !readingChat else { return }
      if let result {
        switch result {
        case .list, .login: page = result; return
        default: break
        }
      }
      try? await Task.sleep(for: .seconds(1))
    }
  }

  private func selectChannel(_ row: TelegramWeb.JoinedChannel, in view: WKWebView) async {
    let opened = (try? await TelegramWeb.open(row, in: view)) == true
    guard !Task.isCancelled, browser === view else { return }
    page = opened ? .opened : .unavailable
    if adding {
      let result = opened ? (try? await TelegramWeb.currentChat(for: row, in: view)) : nil
      guard !Task.isCancelled, browser === view else { return }
      prepareDraft(result ?? .unavailable)
    }
    adding = false
    selection = nil
    query = ""
  }

  private var channelActions: some View {
    ParkAdaptiveActions {
      if page == .unavailable {
        Button { reread += 1 } label: {
          Label(tr("重新读取频道"), systemImage: "arrow.clockwise").frame(maxWidth: .infinity)
        }.parkSecondary()
      }
      Button { readingChat = true } label: {
        Group {
          if readingChat { ProgressView() }
          else { Label(tr("添加订阅"), systemImage: "plus") }
        }.frame(maxWidth: .infinity)
      }.parkPrimary()
    }.disabled(loading || readingChat || selection != nil).controlSize(.large).padding(.horizontal, ParkGap.page).padding(.vertical, 8)
  }

  private func channelList(_ rows: [TelegramWeb.JoinedChannel]) -> some View {
    let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
    let handle = term.hasPrefix("@") || term.contains("://") ? TelegramWeb.subscriptionUsername(term) : nil
    let filtered = term.isEmpty ? rows : rows.filter {
      $0.title.localizedCaseInsensitiveContains(term) || $0.username?.localizedCaseInsensitiveContains(handle ?? term) == true
    }
    return VStack(spacing: 8) {
      ParkSearchField(title: tr("搜索"), text: $query, clearTitle: tr("清空"), submit: {})
        .padding(.horizontal, ParkGap.page)
      List {
        Section {
          Button { query = ""; page = .opened } label: {
            Label(tr("在 Telegram 中查找"), systemImage: "magnifyingglass")
          }
          Button { draft = ChannelDraft(username: handle) } label: {
            Label(tr("手动添加"), systemImage: "plus")
          }
        } footer: {
          if filtered.isEmpty {
            Text(tr("这里只搜索已加载的频道。你也可以打开 Telegram 查找，或直接添加公开链接。"))
          }
        }
        Section {
          if filtered.isEmpty { Text(tr("没有匹配的频道或作者")).foregroundStyle(.secondary) }
          ForEach(filtered) { row in
            HStack(spacing: 8) {
              Button { adding = false; selection = row } label: {
                HStack(spacing: 12) {
                  Image(systemName: "megaphone.fill").foregroundStyle(.tint).accessibilityHidden(true)
                  Text(verbatim: row.title).multilineTextAlignment(.leading)
                  Spacer(minLength: 0)
                }.frame(minHeight: 44).contentShape(Rectangle())
              }.buttonStyle(.plain)
              Button {
                if let name = row.username { draft = ChannelDraft(username: name) }
                else { adding = true; selection = row }
              } label: {
                Image(systemName: "plus.circle").font(.title2).foregroundStyle(.tint)
                  .frame(width: 44, height: 44).contentShape(Rectangle())
              }.buttonStyle(.plain).accessibilityLabel(Text(tr("添加订阅") + " " + row.title))
            }.parkListRow()
          }
        } footer: {
          Text(tr("仅在本机显示 Telegram 网页已加载的频道，列表可能不完整。关闭后不保留名单。"))
        }
      }.parkInsetList().scrollDismissesKeyboard(.immediately)
    }.disabled(selection != nil)
  }
}

// Wait for the expected header and its own rendered message markers. The URL
// alone is not proof Web K has switched conversations yet.
@MainActor private func observeTelegramChat(
  _ target: TelegramChatSubscriptions.Target, in view: WKWebView, opened: Bool
) async -> Bool {
  let end = ContinuousClock.now.advanced(by: .seconds(12))
  // Web K can paint cached bubbles before refreshing the conversation.
  let refresh = ContinuousClock.now.advanced(by: .seconds(2))
  while !Task.isCancelled && ContinuousClock.now < end {
    if let chat = try? await TelegramWeb.currentJoinedChat(in: view),
       !Task.isCancelled, chat.id == target.id, chat.isGroup == target.isGroup, let marker = chat.latestID,
       opened || ContinuousClock.now >= refresh || (target.latest != nil && (UInt64(marker) ?? 0) > (target.latest ?? 0)),
       (try? TelegramChatSubscriptions.shared.observe(chat, expected: target, opened: opened)) == true {
      return true
    }
    do { try await Task.sleep(for: .milliseconds(400)) } catch { return false }
  }
  return false
}

@MainActor struct TelegramLocalSubscriptions: View {
  typealias Target = TelegramChatSubscriptions.Target
  let session: ProgressSession
  let tr: (String) -> String
  private let store = TelegramChatSubscriptions.shared
  @State private var opened: Target?
  @State private var removing: Target?
  @State private var confirm = false
  @State private var checking = false
  @State private var issues = Set<String>()
  @State private var failed = false

  var body: some View {
    if !store.targets.isEmpty {
      Section {
        Button { confirm = true } label: {
          Label(tr("检查本机订阅"), systemImage: "arrow.clockwise")
        }
        ForEach(store.targets) { target in
          HStack {
            Button { opened = target } label: {
              HStack(spacing: 12) {
                Image(systemName: target.isGroup ? "person.2.fill" : "megaphone.fill")
                  .foregroundStyle(.tint).frame(width: 28).accessibilityLabel(tr(target.isGroup ? "讨论群" : "频道"))
                VStack(alignment: .leading, spacing: 4) {
                  Text(verbatim: target.title).lineLimit(2)
                  if target.updated {
                    Label(tr("有新消息"), systemImage: "circle.fill").foregroundStyle(.tint).font(.footnote)
                  } else {
                    Text(tr(issues.contains(target.id) ? "暂时无法检查" : (target.latest == nil ? "打开聊天后更新" : "已检查")))
                      .font(.footnote).foregroundStyle(.secondary)
                  }
                }
                Spacer(minLength: 0)
              }.frame(minHeight: 52).contentShape(Rectangle())
            }.buttonStyle(.plain)
            Menu {
              Button(role: .destructive) { removing = target } label: {
                Label(tr("移除订阅"), systemImage: "trash")
              }
            } label: { ParkControlIcon(symbol: "ellipsis") }
              .parkRoundButton().accessibilityLabel(tr("管理") + " · " + target.title)
          }.parkListRow(.large)
        }
      } header: {
        Text("Telegram · " + tr("本机订阅")).textCase(nil)
      } footer: {
        Text(tr("仅保存名称、聊天编号和最新消息编号。内容留在 Telegram 内，清除网页登录时移除本机订阅。"))
      }
      .privacySensitive()
      .sheet(item: $opened) { target in
        TelegramWebPanel(mode: .browse, channel: nil, session: session, tr: tr,
                         close: { opened = nil }, localTarget: target)
      }
      .sheet(isPresented: $checking) {
        TelegramChatCheck(session: session, tr: tr, issues: $issues)
      }
      .alert(tr("检查本机订阅"), isPresented: $confirm) {
        Button(tr("取消"), role: .cancel) {}
        Button(tr("开始检查")) { checking = true }
      } message: {
        Text(tr("将通过已登录的 Telegram 依次打开这些聊天，可能会将消息标为已读。只比较消息编号，不保存聊天内容。"))
      }
      .alert(tr("移除订阅"), isPresented: Binding(get: { removing != nil },
             set: { if !$0 { removing = nil } }), presenting: removing) { target in
        Button(tr("取消"), role: .cancel) {}
        Button(tr("移除"), role: .destructive) {
          do { try store.remove(target); issues.remove(target.id) } catch { failed = true }
        }
      } message: { target in Text(verbatim: target.title) }
      .alert(tr("订阅保存失败，请重试"), isPresented: $failed) { Button(tr("完成")) {} }
    }
  }
}

/// A visible, opt-in check. Never drive Web K from background notifications or
/// a scheduled refresh. Cancel on lock, logout or loss of the foreground.
@MainActor private struct TelegramChatCheck: View {
  let session: ProgressSession
  let tr: (String) -> String
  @Binding var issues: Set<String>
  @Environment(\.dismiss) private var dismiss
  @Environment(\.privacyObscured) private var obscured
  @Environment(\.scenePhase) private var phase
  @State private var browser: WKWebView?
  @State private var targets = TelegramChatSubscriptions.shared.targets
  @State private var index = 0
  @State private var loading = true
  @State private var failed = false

  private var active: Bool { !obscured && phase == .active }
  private var done: Bool { index >= targets.count }
  var body: some View {
    ErokoSheet(title: tr(done ? "已完成检查" : "检查本机订阅"),
               closeTitle: tr(done ? "完成" : "取消"), close: { dismiss() }) {
      EmptyView()
    } content: {
      VStack(spacing: 10) {
        if done || failed {
          let count = failed ? targets.count - index + issues.count : issues.count
          if count > 0 {
            Label(tr("暂时无法检查") + " · \(count)", systemImage: "exclamationmark.triangle")
            Text(tr("请确认已加入此群组或频道，并在 Telegram 网页中登录。"))
              .font(.footnote).foregroundStyle(.secondary)
          } else {
            Image(systemName: "checkmark.circle.fill").font(.largeTitle).foregroundStyle(.green)
          }
          Text(tr("有新消息") + " · \(TelegramChatSubscriptions.shared.targets.filter(\.updated).count)")
          Button(tr("完成")) { dismiss() }.parkPrimary()
        } else if let browser, let first = targets.first, let url = TelegramWeb.chatURL(id: first.id) {
          Text(verbatim: "\(index + 1) / \(targets.count)  " + targets[index].title)
            .lineLimit(1).font(.subheadline)
          TelegramPage(view: browser, url: url, mode: .browse, suspended: !active,
                       loading: $loading, failed: $failed, manual: .constant(false))
            .allowsHitTesting(false)
            .task(id: active && !loading) {
              guard active, !loading else { return }
              for (offset, target) in targets.enumerated() {
                guard active, !Task.isCancelled, !failed,
                      let address = TelegramWeb.chatURL(id: target.id) else { return }
                index = offset
                if offset > 0 { browser.load(URLRequest(url: address, timeoutInterval: 20)) }
                let success = await observeTelegramChat(target, in: browser, opened: false)
                guard active, !Task.isCancelled, !failed else { return }
                if !success { issues.insert(target.id) }
              }
              index = targets.count
            }
        } else { ProgressView() }
      }.padding(.horizontal, done || failed ? ParkGap.page : 0)
        .privacySensitive().opacity(active ? 1 : 0).accessibilityHidden(!active)
    }
    .task {
      issues.removeAll()
      do {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = try TelegramWeb.store(proxy: await session.privacySettings().proxy)
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.mediaTypesRequiringUserActionForPlayback = .all
        try Task.checkCancellation()
        browser = WKWebView(frame: .zero, configuration: config)
      } catch { if !Task.isCancelled { failed = true } }
    }
    .onChange(of: active) { _, visible in if !visible { dismiss() } }
    .onReceive(NotificationCenter.default.publisher(for: TelegramWeb.willClear)) { _ in dismiss() }
  }
}

@MainActor private struct TelegramPage: PlatformWebView {
  let view: WKWebView
  let url: URL
  let mode: TelegramWebPanel.Mode
  let suspended: Bool
  @Binding var loading: Bool
  @Binding var failed: Bool
  @Binding var manual: Bool

  func makeCoordinator() -> Delegate {
    Delegate(mode: mode, loaded: { loading = false }, failure: { failed = true }, fallback: { manual = true })
  }

  private func open(_ delegate: Delegate) -> WKWebView {
    view.navigationDelegate = delegate
    view.load(URLRequest(url: url, timeoutInterval: 30))
    return view
  }

  #if os(iOS)
  func makeUIView(context: Context) -> WKWebView { open(context.coordinator) }
  func updateUIView(_ view: WKWebView, context: Context) { context.coordinator.suspend(view, suspended) }
  static func dismantleUIView(_ view: WKWebView, coordinator: Delegate) { coordinator.stop(view) }
  #else
  func makeNSView(context: Context) -> WKWebView { open(context.coordinator) }
  func updateNSView(_ view: WKWebView, context: Context) { context.coordinator.suspend(view, suspended) }
  static func dismantleNSView(_ view: WKWebView, coordinator: Delegate) { coordinator.stop(view) }
  #endif

  @MainActor final class Delegate: NSObject, WKNavigationDelegate {
    let mode: TelegramWebPanel.Mode
    let loaded, failure, fallback: () -> Void
    private var selection: Task<Void, Never>?
    private var attemptedSelection = false
    private var suspended = false

    init(mode: TelegramWebPanel.Mode, loaded: @escaping () -> Void,
         failure: @escaping () -> Void, fallback: @escaping () -> Void) {
      self.mode = mode
      self.loaded = loaded
      self.failure = failure
      self.fallback = fallback
    }

    func stop(_ view: WKWebView) {
      selection?.cancel()
      view.navigationDelegate = nil
      view.stopLoading()
      view.setAllMediaPlaybackSuspended(true, completionHandler: nil)
    }

    func suspend(_ view: WKWebView, _ value: Bool) {
      guard suspended != value else { return }
      suspended = value
      view.setAllMediaPlaybackSuspended(value, completionHandler: nil)
    }

    func webView(_ view: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
      guard let frame = action.targetFrame, !action.shouldPerformDownload, let url = action.request.url else {
        decisionHandler(.cancel)
        return
      }
      let inline = !frame.isMainFrame &&
        (url.absoluteString == "about:blank" || url.absoluteString.hasPrefix("blob:https://web.telegram.org/"))
      decisionHandler(TelegramWeb.allows(url) || inline ? .allow : .cancel)
    }

    func webView(_ view: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void) {
      let allowed = !response.isForMainFrame || response.response.url.map(TelegramWeb.allows) == true
      decisionHandler(allowed && response.canShowMIMEType ? .allow : .cancel)
    }

    func webView(_ view: WKWebView, didFinish navigation: WKNavigation!) {
      loaded()
      guard mode == .phone || mode == .qr, !attemptedSelection else { return }
      attemptedSelection = true
      // Only select the requested mode once. Do not inspect fields, QR content,
      // messages or storage. If WebK changes, leave the official controls usable.
      selection = Task { [weak self, weak view] in
        guard let self, let view else { return }
        for _ in 0..<40 {
          guard !Task.isCancelled, let url = view.url, TelegramWeb.allows(url) else { return }
          if !suspended {
            let result = try? await view.callAsyncJavaScript(
              Self.selectMode, arguments: ["wantQR": mode == .qr], in: nil, contentWorld: .defaultClient)
            if result as? Bool == true { return }
          }
          do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
        }
        if !Task.isCancelled { fallback() }
      }
    }

    private static let selectMode = #"""
      if (location.origin !== 'https://web.telegram.org' || !/^\/k\/?$/.test(location.pathname)) return false;
      if (!document.body.classList.contains('has-auth-pages')) {
        return !!document.querySelector('#page-chats .chatlist');
      }
      const cards = document.querySelectorAll('[class*="_card_"]');
      for (const card of cards) {
        if (!card.getClientRects().length) continue;
        const qr = !!card.querySelector('[class*="_qrContainer_"]');
        const phone = !!card.querySelector('.input-field-phone');
        if (qr === phone) continue;
        if (wantQR === qr) return true;
        // Nested buttons can be unrelated options, such as a language change.
        const switches = card.querySelectorAll(':scope > button.btn-primary.btn-secondary.btn-primary-transparent.primary');
        if (switches.length !== 1 || switches[0].disabled || switches[0].form ||
            !switches[0].getClientRects().length) continue;
        switches[0].click();
        return true;
      }
      return false;
      """#

    func webView(_ view: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { fail(error) }
    func webView(_ view: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { fail(error) }
    func webViewWebContentProcessDidTerminate(_ view: WKWebView) { failure() }
    private func fail(_ error: Error) {
      if (error as? URLError)?.code != .cancelled { failure() }
    }
  }
}
