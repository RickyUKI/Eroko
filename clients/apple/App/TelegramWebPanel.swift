import ParkCore
import SwiftUI
import WebKit

/// Telegram owns the sign-in flow, including second factor and QR renewal.
/// Dismissing this window never authenticates a plugin or exports website data.
@MainActor struct TelegramWebPanel: View {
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
  private var subscribingLocally: Bool { mode == .browse && channel != nil }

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
    panel
    .sheet(item: $draft) { item in
      SubscriptionEditor(session: session, original: nil, locale: locale.identifier, tr: tr,
                         telegramOnly: true, telegramUsername: item.username) {
        draft = nil
        saved = true
        NotificationCenter.default.post(name: .erokoSubscriptionAdded, object: nil)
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
            NotificationCenter.default.post(name: .erokoSubscriptionAdded, object: nil)
          } else { notice = .duplicate }
        } catch { notice = .failure }
      }
    } message: { chat in
      Text(verbatim: chat.title + " · " + tr(chat.isGroup ? "讨论群" : "频道") + "\n\n" +
           (subscribingLocally ? tr("将当前聊天添加到本机订阅，之后可在 Eroko 中手动读取近期消息。") + "\n" : "") +
           tr("本机仅保存名称、聊天编号和最新消息编号。清除 Telegram 登录后将移除本机订阅。"))
    }
    .alert(item: $notice) { value in
      if value != .missing {
        return Alert(title: Text(tr(value == .duplicate ? "该订阅目标已存在" : "订阅保存失败，请重试")),
                     dismissButton: .default(Text(tr("完成"))))
      }
      if subscribingLocally {
        return Alert(title: Text(tr("未能识别当前群组或频道")),
                     message: Text(tr("请确认已加入此群组或频道，并在 Telegram 网页中登录。")),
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
        config.allowsInlineMediaPlayback = true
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

  private var panel: some View {
    ErokoSheet(title: listing ? tr("已加入的频道") : "web.telegram.org", closeTitle: tr("关闭"), close: close, utilityActions: true) {
      Button {
        if mode == .joined && !failed && (page == .opened || listing && !loading) {
          page = .loading
          reread += 1
        } else if mode == .joined && !failed && (page == .unavailable || page == .login) {
          reread += 1
        } else { attempt += 1 }
      } label: {
        if mode == .joined && page == .opened {
          Label(tr("已加入的频道"), systemImage: "list.bullet")
        } else {
          Label(tr("刷新"), systemImage: "arrow.clockwise")
        }
      }.labelStyle(.iconOnly).disabled(selection != nil || readingChat)
    } content: { panelContent }
  }

  private var panelContent: some View {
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
        TelegramPage(view: browser, url: TelegramWeb.page(channel: channel), mode: mode,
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
            let result: TelegramWeb.ChatTarget
            if subscribingLocally {
              // This public handle is already subscribed. Only offer to track a
              // verified, joined peer, and confirm the visible title before saving.
              let chat = try? await TelegramWeb.currentJoinedChat(in: browser)
              result = chat.map(TelegramWeb.ChatTarget.chat) ?? .unavailable
            } else {
              result = (try? await TelegramWeb.currentChat(in: browser)) ?? .unavailable
            }
            guard !Task.isCancelled, browser === self.browser, readingChat else { return }
            readingChat = false
            prepareDraft(result)
          }
        if mode == .browse || (mode == .joined && (page == .unavailable || page == .opened)) {
          channelActions
        }
      } else {
        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }
    .privacySensitive().opacity(obscured ? 0 : 1).accessibilityHidden(obscured)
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
          else { Label(tr(subscribingLocally ? "订阅当前聊天" : "添加订阅"), systemImage: "plus") }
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
          }.parkSettingsDisclosure()
          Button { draft = ChannelDraft(username: handle) } label: {
            Label(tr("手动添加"), systemImage: "plus")
          }.parkSettingsDisclosure()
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
                  Image(systemName: "megaphone.fill").foregroundStyle(.secondary).accessibilityHidden(true)
                  Text(verbatim: row.title).multilineTextAlignment(.leading)
                  Spacer(minLength: 0)
                }.frame(minHeight: 44).contentShape(Rectangle())
              }.buttonStyle(.plain)
              Button {
                if let name = row.username { draft = ChannelDraft(username: name) }
                else { adding = true; selection = row }
              } label: {
                Image(systemName: "plus.circle").font(.title2).foregroundStyle(.primary)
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

struct TelegramSubscriptionDetail: View {
  let kind: String
  let symbol: String
  let details: String?
  let updated: Bool

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 5) {
      Image(systemName: symbol).accessibilityHidden(true)
      Text(verbatim: kind + (details.map { " · " + $0 } ?? ""))
        .multilineTextAlignment(.leading)
      if updated {
        Circle().fill(.tint).frame(width: 7, height: 7).accessibilityHidden(true)
      }
    }.font(.footnote).foregroundStyle(.secondary)
  }
}

@MainActor struct TelegramLocalSubscriptionRow: View {
  typealias Target = TelegramChatSubscriptions.Target
  let target: Target
  let tr: (String) -> String
  let open: () -> Void
  let issue: Bool
  let reading: Bool
  @State private var removing = false
  @State private var failed = false

  var body: some View {
    HStack(spacing: 12) {
      Button(action: open) {
        HStack(spacing: 12) {
          ParkSiteAvatar(key: "telegram", name: "Telegram", brandColor: nil, size: 32)
          VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: target.title).lineLimit(2).fontWeight(target.updated ? .semibold : .regular)
            TelegramSubscriptionDetail(kind: tr(target.isGroup ? "讨论群" : "频道") + " · " + tr("本机订阅"),
              symbol: target.isGroup ? "person.2.fill" : "megaphone.fill",
              details: target.updated ? tr("有新消息") : issue ? tr("暂时无法检查") : nil, updated: target.updated)
          }.multilineTextAlignment(.leading)
          Spacer(minLength: 0)
          Image(systemName: "chevron.forward").font(.footnote.bold()).foregroundStyle(.secondary)
        }.frame(minHeight: 52).contentShape(Rectangle())
      }.buttonStyle(.plain).disabled(reading).accessibilityHint(tr("媒体与消息"))
      Menu {
        Button(role: .destructive) { removing = true } label: {
          Label(tr("移除订阅"), systemImage: "trash")
        }
      } label: { ParkControlIcon(symbol: "ellipsis") }
        .parkRoundButton().accessibilityLabel(tr("管理") + " · " + target.title).disabled(reading)
    }.parkListRow(.large).privacySensitive()
      .alert(tr("移除订阅"), isPresented: $removing) {
        Button(tr("取消"), role: .cancel) {}
        Button(tr("移除"), role: .destructive) {
          do {
            try TelegramChatSubscriptions.shared.remove(target)
          } catch { failed = true }
        }
      } message: { Text(verbatim: target.title) }
      .alert(tr("订阅保存失败，请重试"), isPresented: $failed) { Button(tr("完成")) {} }
  }
}

@MainActor struct TelegramPage: PlatformWebView {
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

  func makeUIView(context: Context) -> WKWebView { open(context.coordinator) }
  func updateUIView(_ view: WKWebView, context: Context) { context.coordinator.suspend(view, suspended) }
  static func dismantleUIView(_ view: WKWebView, coordinator: Delegate) { coordinator.stop(view) }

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
