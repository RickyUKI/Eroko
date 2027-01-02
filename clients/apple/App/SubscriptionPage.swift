import ParkCore
import SwiftUI
import Observation

/// Keep the visible page and its keyset cursor together. Reading a work does
/// not re-query subscriptions until the work actually closes.
@MainActor @Observable private final class SubscriptionInbox {
  var data: SubscriptionUpdates?
  var pageStarts: [SubscriptionUpdates.Event] = []
  var status: String?
  private(set) var progressTitle: String?
  var waiting: Bool { progressTitle != nil }
  @ObservationIgnored private var job: Task<Void, Never>?
  @ObservationIgnored private var revision = UUID()

  func load(_ session: ProgressSession) async {
    let token = UUID()
    revision = token
    status = nil
    do {
      let updates = try await session.subscriptionUpdates(after: pageStarts.last)
      guard token == revision, !Task.isCancelled else { return }
      data = updates
    } catch { if !Task.isCancelled && token == revision { status = "加载失败" } }
  }

  func run(_ session: ProgressSession, page: [SubscriptionUpdates.Event]? = nil, reload: Bool = true,
           progressTitle: String = "加载中…",
           action: @escaping @MainActor () async throws -> Void) {
    guard !waiting else { return }
    self.progressTitle = progressTitle
    status = nil
    let token = UUID()
    revision = token
    job = Task {
      defer { self.progressTitle = nil; job = nil }
      do {
        try await action()
        try Task.checkCancellation()
        guard reload, token == revision else { return }
        var requested = page ?? pageStarts
        var updates = try await session.subscriptionUpdates(after: requested.last)
        while updates.events.isEmpty, !requested.isEmpty {
          try Task.checkCancellation()
          requested.removeLast()
          updates = try await session.subscriptionUpdates(after: requested.last)
        }
        guard !Task.isCancelled, token == revision else { return }
        if status == "部分订阅检查失败，请查看订阅状态", updates.onlyTelegramPreviewFailures { status = nil }
        data = updates
        pageStarts = requested
      } catch {
        if !Task.isCancelled && token == revision { status = siteMessage(error) }
      }
    }
  }

  func cancel() { job?.cancel() }
}


extension Notification.Name {
  static let erokoSubscriptionAdded = Notification.Name("Eroko.subscriptionAdded")
}

@MainActor struct SubscriptionPage: View {
  private enum Tab { case updates, subscriptions }
  @State private var tab: Tab = .subscriptions
  @State private var filter = ""
  @State private var sites: [SubscriptionSite] = []
  let session: ProgressSession
  let locale: String
  let incognito: Bool
  let tr: (String) -> String
  let back: () -> Void
  var telegramOnly = false
  @State private var inbox = SubscriptionInbox()
  private let local = TelegramChatSubscriptions.shared
  @State private var feed = TelegramFeed()
  private var telegramTargets: [TelegramWeb.FeedTarget] {
    let handles = (data?.targets ?? []).filter(\.enabled).compactMap { TelegramWeb.FeedTarget(subscription: $0) }
    return local.targets.map(TelegramWeb.FeedTarget.local) + handles
  }
  private var checksPublic: Bool { !telegramOnly && data?.targets.contains(where: \.enabled) == true }
  private var data: SubscriptionUpdates? { inbox.data }
  private var pageStarts: [SubscriptionUpdates.Event] { inbox.pageStarts }
  private struct OpenedUpdate {
    let event: SubscriptionUpdates.Event
    let site: InstalledSite
    let work: SiteWork
  }
  @State private var destination: OpenedUpdate?
  @State private var content:SubscriptionUpdates.Target?
  @State private var chat: TelegramWeb.FeedTarget?
  @State private var telegramPanel: TelegramWebPanel.Mode?
  @State private var expandedMessages = false
  @State private var joined=false
  @State private var prompt = SitePrompt()
  @State private var editor: SubscriptionDraft?
  @State private var removing: SubscriptionUpdates.Target?
  @State private var deletingEvent: SubscriptionUpdates.Event?
  @State private var clearingEvents = false
  @State private var retry = 0
  @State private var loadedRetry: Int?

  private var showingContent: Bool {
    chat != nil || ((content != nil || joined || destination != nil) && InstalledSources.library != nil)
  }

  private func closeContent() {
    if destination != nil {
      destination = nil
      retry += 1
    }
    content = nil
    chat = nil
    joined = false
  }

  var body: some View {
    ParkPush(isPresented: showingContent, back: closeContent) {
      inboxList
    } destination: {
      if let chat {
        TelegramChatLibrary(target: chat, session: session, tr: tr, close: closeContent,
                            publicPosts: publicPosts(for: chat)).id(chat.id)
      } else if let target = content, let library = InstalledSources.library {
        SubscriptionContentDestination(session: session, library: library, source: target.source,
          dimension: target.dimension, value: target.target, label: target.label, locale: locale,
          incognito: incognito, tr: tr, close: closeContent).id([target.source, target.dimension, target.target])
      } else if joined, let library = InstalledSources.library {
        AppleJoinedTargets(session: session, library: library, locale: locale,
                           incognito: incognito, tr: tr, close: closeContent)
      } else if let opened = destination, let library = InstalledSources.library {
        SiteDetails(session: session, library: library, site: opened.site,
                    workId: opened.work.id,
                    preview: nil, locale: locale, incognito: incognito, tr: tr,
                    startChapter: opened.event.route.kind == "chapter" ? opened.event.route.chapterId : nil,
                    openedDetail: opened.work, openedEvent: opened.event.unread ? opened.event.key : nil,
                    close: closeContent).id(opened.event.key)
      }
    }.task(id: retry) { [retry] in
      guard loadedRetry != retry else { return }
      await inbox.load(session)
      guard !Task.isCancelled else { return }
      if loadedRetry == nil, data?.events.isEmpty == false || !local.updates.isEmpty { tab = .updates }
      loadedRetry = retry
    }.task {
      guard !telegramOnly, let library = InstalledSources.library else { return }
      if let result = try? await session.subscriptionSites(library, locale: locale), !Task.isCancelled {
        sites = result
      }
    }.onReceive(NotificationCenter.default.publisher(for: .erokoSubscriptionAdded)) { _ in
      showSaved()
    }.sheet(item: $telegramPanel) { mode in
      TelegramWebPanel(mode: mode, channel: nil, session: session, tr: tr) { telegramPanel = nil }
    }.sheet(item: $editor) { draft in
      SubscriptionEditor(session: session, original: draft.original, locale: locale, tr: tr,
                         telegramOnly: telegramOnly) {
        editor = nil
        showSaved()
      }
    }.alert(tr("移除订阅"), isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
             presenting: removing) { target in
      Button(tr("取消"), role: .cancel) {}
      Button(tr("移除"), role: .destructive) { run { try await session.removeSubscription(target.id) } }
    } message: { target in Text(target.label) }
    .alert(tr("删除订阅更新"), isPresented: Binding(get: { deletingEvent != nil }, set: { if !$0 { deletingEvent=nil } }),
           presenting: deletingEvent) { event in
      Button(tr("取消"), role: .cancel) {}
      Button(tr("删除"), role: .destructive) {
        run {
          try await session.removeSubscriptionEvents(event.key)
        }
      }
    } message: { Text($0.title) }
    .alert(tr("清空订阅更新"), isPresented: $clearingEvents) {
      Button(tr("取消"), role: .cancel) {}
      Button(tr("清空"), role: .destructive) {
        run(page: []) { try await session.removeSubscriptionEvents(nil) }
      }
    } message: { Text(tr("仅删除更新记录，保留订阅和已检查状态，不会重复推送已发现的内容。")) }
    .siteConfirmation(prompt, tr: tr).onDisappear { inbox.cancel() }
  }

  private func showSaved() {
    tab = .subscriptions
    filter = ""
    retry += 1
  }

  private func publicPosts(for channel: TelegramWeb.FeedTarget) -> (() -> Void)? {
    guard case .channel = channel, let target = data?.targets.first(where: {
      TelegramWeb.FeedTarget(subscription: $0)?.id == channel.id
    }) else { return nil }
    return {
      content = target
      chat = nil
    }
  }

  private var inboxList: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 8) {
        ParkBack(tr("返回"), action: back)
        Text(telegramOnly ? "Telegram" : tr("订阅")).font(.headline)
        Spacer()
        if checksPublic || !telegramTargets.isEmpty {
          Button(action: requestCheck) {
            ParkControlIcon(symbol: "arrow.clockwise")
          }
          .parkRoundButton().accessibilityLabel(tr("检查订阅更新"))
          .disabled(inbox.waiting || feed.current != nil)
        }
        if data != nil { addMenu }
        if telegramOnly, let library = InstalledSources.library {
          SitePluginMenu(session: session, library: library, key: "telegram", incognito: incognito, tr: tr) { EmptyView() }
            .onChange(of: library.siteUpdater.revision("telegram")) { Task { await inbox.load(session) } }
        }
      }.parkHeader()
      if !telegramOnly {
        Picker(tr("订阅"), selection: $tab) {
          Text(tr("更新")).tag(Tab.updates)
          Text(tr("我的订阅")).tag(Tab.subscriptions)
        }.pickerStyle(.segmented).padding(.horizontal).padding(.bottom, 8)
      }
      ScrollViewReader { scroll in
        List {
          if let status = inbox.status, !inbox.waiting { Text(tr(status)) }
          if let data {
            if let current = feed.current {
              progressRow(tr("正在读取 Telegram 订阅…"),
                          detail: "\(feed.position + 1)/\(feed.targets.count)  " + current.title) {
                inbox.cancel()
                feed.clear()
              }.privacySensitive().id("telegram-batch")
            } else if let title = inbox.progressTitle {
              progressRow(tr(title)) { inbox.cancel() }
            }
            if telegramOnly || tab == .subscriptions {
              if feed.active && feed.current == nil { recentMessages }
              subscriptionRows(data)
            } else {
              if !local.updates.isEmpty && pageStarts.isEmpty {
                Section("Telegram") {
                  ForEach(local.updates) { target in localRow(target) }
                }
              }
              updateRows(data)
            }
          } else if inbox.status != nil {
            Button(tr("重试")) { retry += 1 }
          } else { ProgressView() }
        }.parkInsetList()
          .refreshable {
            guard !inbox.waiting else { return }
            if checksPublic || !telegramTargets.isEmpty { requestCheck() }
            else { await inbox.load(session) }
          }
          .onChange(of: feed.sessionID) { _, _ in
            expandedMessages = false
            if feed.active && (telegramOnly || tab == .subscriptions) { scroll.scrollTo("telegram-batch", anchor: .top) }
          }
          .onChange(of: pageStarts.last?.key) { _, _ in
            if !telegramOnly, tab == .updates, let first = data?.events.first {
              scroll.scrollTo(first.id, anchor: .top)
            }
          }
      }
      .modifier(TelegramFeedHost(feed: feed, session: session, tr: tr, checkPublic: checkPublic))
      .onChange(of: telegramTargets.map(\.id).sorted()) { _, _ in feed.clear() }
      .onChange(of: showingContent) { _, showing in if showing { feed.clear() } }
    }.nextCanvas()
  }

  private var addMenu: some View {
    Menu {
      Button { editor = SubscriptionDraft(original: nil) } label: {
        Label(tr("手动添加"), systemImage: "plus")
      }
      if !telegramOnly {
        Button { joined = true } label: {
          Label(tr("已加入或已关注"), systemImage: "person.2.fill")
        }.accessibilityIdentifier("sub-joined")
      } else {
        Button { telegramPanel = .joined } label: {
          Label(tr("已加入的频道"), systemImage: "list.bullet")
        }.accessibilityIdentifier("telegram-joined-channels")
        Button { telegramPanel = .browse } label: {
          Label(tr("打开 Telegram"), systemImage: "paperplane")
        }.accessibilityIdentifier("telegram-open-channel")
      }
    } label: { ParkControlIcon(symbol: "plus") }
      .parkRoundButton().accessibilityLabel(tr("添加订阅")).accessibilityIdentifier("sub-add")
      .disabled(inbox.waiting || feed.current != nil)
  }

  private func progressRow(_ title: String, detail: String? = nil, cancel: @escaping () -> Void) -> some View {
    HStack(spacing: 12) {
      ProgressView().controlSize(.small).tint(.secondary).accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 3) {
        Text(title).fixedSize(horizontal: false, vertical: true)
        if let detail {
          Text(verbatim: detail).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
        }
      }
      Spacer(minLength: 0)
      Button(action: cancel) {
        Text(tr("取消")).frame(minWidth: 44, minHeight: 44, alignment: .trailing).contentShape(Rectangle())
      }.buttonStyle(.borderless).layoutPriority(1)
    }.parkListRow(detail == nil ? .compact : .large)
  }

  // A bulk check is a temporary preview, not a replacement for the chat list.
  // Keep actions and all subscriptions reachable while each chat is read.
  @ViewBuilder private var recentMessages: some View {
    if expandedMessages || (feed.buffer.entries.isEmpty && feed.issues.count <= 1) {
      TelegramFeedRows(feed: feed, tr: tr)
    } else {
      HStack(spacing: 8) {
        Button { expandedMessages = true } label: {
          HStack(spacing: 12) {
            Image(systemName: "text.bubble").foregroundStyle(.secondary).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
              Text(tr("最近消息") + " · " + String(feed.buffer.entries.count))
              if !feed.issues.isEmpty {
                Text(tr("暂时无法检查") + " · " + String(feed.issues.count))
                  .font(.footnote).foregroundStyle(.secondary)
              }
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.down").font(.footnote.bold()).foregroundStyle(.secondary)
          }.frame(minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityHint(tr("展开消息"))
        Button { feed.clear() } label: { ParkControlIcon(symbol: "xmark") }
          .buttonStyle(.plain).accessibilityLabel(tr("收起消息"))
      }.parkListRow(.regular).privacySensitive().id("telegram-batch")
    }
  }

  private func requestCheck() {
    guard !inbox.waiting, feed.current == nil else { return }
    if checksPublic { checkPublic() }
    else if !telegramTargets.isEmpty { readTelegram() }
  }

  private func readTelegram() {
    tab = .subscriptions
    feed.request(telegramTargets, opened: false)
  }

  private func checkPublic() {
    inbox.run(session, page: [], progressTitle: "正在检查更新…") {
      guard let library = InstalledSources.library else { throw SiteReadError.malformed }
      let succeeded = try await session.checkSubscriptions(library, force: true)
      try Task.checkCancellation()
      if !succeeded {
        inbox.status = "部分订阅检查失败，请查看订阅状态"
      } else if !feed.active {
        inbox.status = "订阅更新检查完成"
      }
      try await SubscriptionNotifications.shared.deliver(session)
    }
  }

  private func localRow(_ target: TelegramChatSubscriptions.Target) -> some View {
    TelegramLocalSubscriptionRow(target: target, tr: tr, open: { chat = .local(target) },
                                 issue: feed.issues[target.id] != nil, reading: feed.current != nil)
  }

  private func siteName(_ key: String) -> String {
    sites.first { $0.key == key }?.name ?? (key == "telegram" ? "Telegram" : key)
  }

  private func subscriptionStatus(_ target: SubscriptionUpdates.Target) -> String {
    let status = tr(target.checkStatus)
    if target.source == "x", target.dimension == "posts" {
      return tr(target.target.hasPrefix("community:") ? "社群" : "账号") + " · " + status
    }
    guard let category = sites.first(where: { $0.key == target.source })?.dimensions.first(where: {
      $0.key == target.dimension
    })?.label else { return status }
    return category + " · " + status
  }

  @ViewBuilder private func subscriptionRows(_ data: SubscriptionUpdates) -> some View {
    let term = filter.trimmingCharacters(in: .whitespacesAndNewlines)
    let targets = data.targets.filter {
      (!telegramOnly || $0.source == "telegram") && (term.isEmpty || $0.label.localizedCaseInsensitiveContains(term)
        || $0.target.localizedCaseInsensitiveContains(term) || siteName($0.source).localizedCaseInsensitiveContains(term))
    }
    let groups = Dictionary(grouping: targets, by: \.source)
    let chats = local.targets.filter { term.isEmpty || $0.title.localizedCaseInsensitiveContains(term)
      || "Telegram".localizedCaseInsensitiveContains(term) }
    let keys = Set(groups.keys).union(chats.isEmpty ? [] : ["telegram"]).sorted {
      siteName($0).localizedStandardCompare(siteName($1)) == .orderedAscending
    }
    if !telegramOnly && (data.targets.count + local.targets.count > 5 || !filter.isEmpty) {
      ParkSearchField(title: tr("搜索订阅"), text: $filter, clearTitle: tr("清空"), embedded: true, submit: {})
        .parkListRow(.regular)
    }
    if !term.isEmpty && keys.isEmpty {
      Text(tr("没有匹配的记录")).foregroundStyle(.secondary)
    } else if keys.isEmpty {
      if telegramOnly {
        TelegramChannelAccess(session: session, channel: nil, tr: tr).parkListRow(.large)
      } else {
        Section {
          Button { joined = true } label: {
            Label(tr("已加入或已关注"), systemImage: "person.2.fill")
          }.parkSettingsDisclosure()
          Button { editor = SubscriptionDraft(original: nil) } label: {
            Label(tr("手动添加"), systemImage: "plus.circle")
          }.parkSettingsDisclosure()
        } header: { Text(tr("还没有订阅")) }
      }
    }
    ForEach(keys, id: \.self) { key in
      Section {
        if key == "telegram" {
          ForEach(chats) { target in localRow(target) }
        }
        ForEach(groups[key] ?? []) { target in targetRow(target) }
      } header: {
        HStack {
          Text(telegramOnly ? tr("频道与讨论群") : siteName(key))
          Spacer()
          if key == "telegram", !telegramOnly, checksPublic, !telegramTargets.isEmpty {
            Button(tr("读取消息"), action: readTelegram).disabled(feed.current != nil)
          }
        }.textCase(nil)
      } footer: {
        if key == "telegram", !chats.isEmpty {
          Text(tr("本机仅保存名称、聊天编号和最新消息编号。清除 Telegram 登录后将移除本机订阅。"))
        }
      }.disabled(inbox.waiting)
    }
  }

  @ViewBuilder private func updateRows(_ data: SubscriptionUpdates) -> some View {
    // Local unread state belongs to its chat, never to the portable event cursor.
    if !data.events.isEmpty {
      Section {
        ForEach(data.events.prefix(100)) { event in eventRow(event) }
      } header: {
        HStack {
          Text(tr("订阅更新"))
          Spacer()
          if !pageStarts.isEmpty {
            Button { run(page: Array(pageStarts.dropLast())) {} } label: {
              ReaderStep(title: tr("上一页"), next: false)
            }.buttonStyle(.plain).disabled(inbox.waiting)
          }
          Menu {
            Button(tr("全部标为已读")) { run { try await session.readAllSubscriptionEvents() } }
            Button(tr("清空订阅更新"), role: .destructive) { clearingEvents = true }
          } label: { ParkControlIcon(symbol: "ellipsis") }
            .accessibilityLabel(tr("管理") + " · " + tr("订阅更新"))
            .disabled(inbox.waiting)
        }
      }
      if !pageStarts.isEmpty || data.events.count > 100 {
        HStack {
          if !pageStarts.isEmpty {
            Button { run(page: Array(pageStarts.dropLast())) {} } label: {
              ReaderStep(title: tr("上一页"), next: false)
            }
          }
          Spacer()
          if data.events.count > 100 {
            Button { run(page: pageStarts + [data.events[99]]) {} } label: {
              ReaderStep(title: tr("下一页"), next: true)
            }
          }
        }.buttonStyle(.plain).disabled(inbox.waiting).parkListRow()
      }
    } else if local.updates.isEmpty && !inbox.waiting && feed.current == nil {
      Section {
        Label(tr("暂无订阅更新"), systemImage: "tray").foregroundStyle(.secondary)
      } footer: { Text(tr("首次检查会记录当前位置。点按订阅可查看历史内容。")) }
    }
  }

  private func open(_ event: SubscriptionUpdates.Event) async throws {
    guard let library = InstalledSources.library,
          let site = try await session.installedSites(library).first(where: { $0.key == event.source })
    else { throw SiteReadError.malformed }
    let work: SiteWork
    if event.route.kind == "post" {
      let target = try await session.subscriptionPostTarget(event: event.key, source: site.key)
      var visited = Set<String>()
      var cursor: String?
      while true {
        let page = try await prompt.perform {
          try await session.subscriptionPostPage(library, source: site.key, target: target, id: event.route.id,
                                                  cursor: cursor, confirmation: $0)
        }
        if let found = page.work { work = found; break }
        guard let next = page.next, visited.insert(next).inserted else { throw SiteReadError.malformed }
        cursor = next
      }
    } else {
      let id = event.route.kind == "chapter" ? event.route.workId : event.route.id
      guard site.detail, !id.isEmpty else { throw SiteReadError.malformed }
      work = try await prompt.perform { try await session.siteDetail(library, site: site.key, id: id, confirmation: $0) }
    }
    try Task.checkCancellation()
    destination = OpenedUpdate(event: event, site: site, work: work)
  }

  private func run(page: [SubscriptionUpdates.Event]? = nil, _ action: @escaping @MainActor () async throws -> Void) {
    inbox.run(session, page: page, action: action)
  }

  private func eventRow(_ event: SubscriptionUpdates.Event) -> some View {
    Button {
      inbox.run(session, reload: false, progressTitle: "正在加载详情…") { try await open(event) }
    } label: {
      HStack(spacing: 12) {
        ParkSiteAvatar(key: event.source, name: event.source, brandColor: nil, size: 34)
        VStack(alignment: .leading, spacing: 6) {
          Text(event.title).font(.body.weight(event.unread ? .semibold : .regular))
            .lineLimit(3).multilineTextAlignment(.leading)
          HStack(spacing: 6) {
            if event.unread { Circle().fill(.tint).frame(width: 7, height: 7) }
            Text(verbatim: siteName(event.source)).lineLimit(1)
            Text(verbatim: "·")
            Text(tr(event.unread ? "未读" : "已读"))
            if event.createdAt > 0 {
              Text(Date(timeIntervalSince1970: Double(event.createdAt) / 1000), style: .relative)
            }
          }.font(.footnote).foregroundStyle(.secondary)
        }
        Spacer(minLength: 4)
        Image(systemName: "chevron.forward").font(.footnote.bold()).foregroundStyle(.secondary)
      }.frame(minHeight: 56).contentShape(Rectangle())
    }.buttonStyle(.plain).parkListRow(.large).disabled(inbox.waiting)
      .swipeActions(edge: .trailing, allowsFullSwipe: false) { removeEvent(event) }
      .parkContextMenu { removeEvent(event) }
      .accessibilityAction(named: Text(tr("删除订阅更新"))) { deletingEvent = event }
  }

  private func removeEvent(_ event: SubscriptionUpdates.Event) -> some View {
    Button(role: .destructive) { deletingEvent = event } label: {
      Label(tr("删除订阅更新"), systemImage: "trash")
    }.disabled(inbox.waiting)
  }

  private func targetRow(_ target: SubscriptionUpdates.Target) -> some View {
    let channel = TelegramWeb.FeedTarget(subscription: target)
    return HStack(spacing: 12) {
      Button {
        if let channel { chat = channel }
        else { content = target }
      } label: {
        HStack(spacing: 12) {
          ParkSiteAvatar(key: target.source, name: target.source, brandColor: nil, size: 32)
          VStack(alignment: .leading, spacing: 5) {
            Text(target.label).multilineTextAlignment(.leading)
            if let channel {
              let status: String? = feed.issues[channel.id] != nil ? "暂时无法检查"
                : target.telegramPreviewUnavailable ? "公开预览不可用"
                : !target.enabled || !target.error.isEmpty ? target.checkStatus : nil
              TelegramSubscriptionDetail(kind: tr("公开频道"), symbol: "megaphone.fill",
                  details: status.map(tr), updated: false)
            } else {
              HStack(alignment: .firstTextBaseline, spacing: 5) {
                Image(systemName: !target.enabled ? "pause.circle" : target.error.isEmpty ? "checkmark.circle" : "exclamationmark.circle")
                  .accessibilityHidden(true)
                Text(subscriptionStatus(target)).multilineTextAlignment(.leading)
              }.font(.footnote).foregroundStyle(.secondary)
            }
          }
          Spacer(minLength: 0)
          Image(systemName: "chevron.forward").font(.footnote.bold()).foregroundStyle(.secondary)
        }.frame(minHeight: 52).contentShape(Rectangle())
      }.buttonStyle(.plain).disabled(feed.current != nil)
        .accessibilityHint(channel == nil ? "" : tr("媒体与消息"))
        .accessibilityIdentifier("sub-target-\(target.target)")
      Menu {
        if channel != nil {
          Button { content = target } label: {
            Label(tr(target.telegramPreviewUnavailable ? "重试公开预览" : "查看公开帖子"),
                  systemImage: target.telegramPreviewUnavailable ? "arrow.clockwise" : "globe")
          }.disabled(feed.current != nil)
          Divider()
        }
        Button { editor = SubscriptionDraft(original: target) } label: { Label(tr("编辑订阅"), systemImage: "pencil") }
        Button { run { try await session.setSubscriptionOption(target.id, check: !target.enabled) } } label: {
          Label(tr(target.enabled ? "暂停检查" : "恢复检查"), systemImage: target.enabled ? "pause" : "play")
        }
        Button { run { try await session.setSubscriptionOption(target.id, notify: !target.notify) } } label: {
          Label(tr(target.notify ? "关闭此订阅通知" : "开启此订阅通知"), systemImage: target.notify ? "bell.slash" : "bell")
        }
        Button(role: .destructive) { removing = target } label: { Label(tr("移除订阅"), systemImage: "trash") }
      } label: { ParkControlIcon(symbol: "ellipsis") }
        .parkRoundButton().accessibilityLabel(tr("管理") + " · " + target.label).disabled(feed.current != nil)
    }.parkListRow(.large)
  }
}

private struct SubscriptionList<Rows: View>: View {
  let title: String
  let backTitle: String
  let close: () -> Void
  @ViewBuilder let rows: () -> Rows

  var body: some View {
    VStack(spacing: 0) {
      ParkTitleBar(backTitle: backTitle, title: title, back: close).lineLimit(2)
      List(content: rows).parkInsetList()
    }.nextCanvas()
  }
}

@MainActor private struct AppleJoinedTargets: View {
  let session: ProgressSession
  let library: SourceLibrary
  let locale: String
  let incognito: Bool
  let tr: (String) -> String
  let close: () -> Void
  private func joinedKinds(_ source: SubscriptionJoinedSource) -> String {
    if source.creators {
      return tr("已关注博主") + (source.communities ? " · " + tr("已加入社群") : "")
    }
    return tr(source.communities ? "已加入社群" : "频道与讨论群")
  }

  @State private var sources: [SubscriptionJoinedSource]?
  @State private var selected: SubscriptionJoinedSource?
  @State private var error: String?
  @State private var retry = 0

  var body: some View {
    ParkPush(isPresented: selected != nil, back: { selected = nil }) {
      SubscriptionList(title: tr("已加入或已关注"), backTitle: tr("返回"), close: close) {
        if let sources {
          ForEach(sources) { source in
            Button { selected = source } label: {
              HStack(spacing: 12) {
                ParkSiteAvatar(key: source.id, name: source.name, brandColor: nil, size: 32)
                VStack(alignment: .leading, spacing: 3) {
                  Text(source.name)
                  Text(joinedKinds(source)).font(.footnote).foregroundStyle(.secondary)
                }.multilineTextAlignment(.leading)
                Spacer()
                Image(systemName: "chevron.forward").font(.footnote.bold()).foregroundStyle(.secondary)
                  .accessibilityHidden(true)
              }.frame(minHeight: 48).contentShape(Rectangle())
            }.buttonStyle(.plain).parkListRow(.regular)
              .accessibilityIdentifier("sub-site-\(source.id)")
          }
          if sources.isEmpty { Text(tr("暂无内容")) }
        } else if let error {
          Text(tr(error))
          Button(tr("重试")) { retry += 1 }
        } else { ProgressView() }
      }
    } destination: {
      if let selected {
        JoinedSourceTargets(session: session, library: library, site: selected, locale: locale,
                            incognito: incognito, tr: tr, close: { self.selected = nil }).id(selected.id)
      }
    }.task(id: retry) {
      guard sources == nil else { return }
      error = nil
      do {
        let list = try await session.joinedSources(library)
        try Task.checkCancellation()
        sources = list
      } catch { if !Task.isCancelled { self.error = siteMessage(error) } }
    }
  }
}

/// The official web window is independent of the native subscription reader.
/// Closing it must not re-run a private request with the same public access.
@MainActor private struct TelegramChannelAccess: View {
  let session: ProgressSession
  let channel: String?
  let tr: (String) -> String
  @State private var mode: TelegramWebPanel.Mode?

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      ParkAdaptiveActions {
        if channel == nil {
          Button { mode = .joined } label: {
            Label(tr("已加入的频道"), systemImage: "list.bullet").frame(maxWidth: .infinity)
          }.parkPrimary().accessibilityIdentifier("telegram-joined-channels")
        }
        Button { mode = .browse } label: {
          Label(tr(channel == nil ? "打开 Telegram" : "在 Telegram 中查看"), systemImage: "paperplane.fill")
            .frame(maxWidth: .infinity)
        }.parkSecondary().accessibilityIdentifier("telegram-open-channel")
      }.controlSize(.large)
      Text(tr(channel == nil ? "在 Telegram 中打开已加入的群或频道，点「添加订阅」。公开频道可在后台检查，其他订阅在本机手动检查。" :
                "可在 Eroko 中使用已登录的 Telegram 读取近期消息。后台仅检查公开内容。"))
        .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
    .sheet(item: $mode) { selected in
      TelegramWebPanel(mode: selected, channel: channel, session: session, tr: tr, close: { mode = nil })
    }
  }
}

private func telegramWebRequired(_ message: String) -> Bool {
  message == siteMessage(SourceFailure.LoginRequired) || message == siteMessage(SourceFailure.LoginUnavailable)
    || message == siteMessage(SourceFailure.AccessDenied)
}

/// Shared by the followed list and the post browser for one source.
/// A quick add only creates a local update target. It never follows a remote account.
@MainActor @Observable private final class JoinedSubscriptions {
  private var keys = Set<String>()
  private(set) var saving: String?
  var error: String?

  func contains(_ id: String) -> Bool { keys.contains(id) }

  func load(_ session: ProgressSession, source: String) async {
    do {
      let targets = try await session.subscriptionUpdates().targets
      try Task.checkCancellation()
      keys.formUnion(targets.filter { $0.source == source && $0.dimension == "posts" }.map(\.target))
    } catch {
      if !Task.isCancelled { self.error = "订阅记录读取失败" }
    }
  }

  func add(_ session: ProgressSession, _ library: SourceLibrary, source: String, id: String, label: String) {
    guard saving == nil, !keys.contains(id) else { return }
    saving = id
    error = nil
    Task {
      defer { saving = nil }
      do {
        // An existing target is also success. Keep its label, cursor and notification settings.
        _ = try await session.saveSubscription(library, original: nil, source: source, dimension: "posts",
                                               input: id, label: label)
        keys.insert(id)
        NotificationCenter.default.post(name: .erokoSubscriptionAdded, object: nil)
      } catch { self.error = siteMessage(error) }
    }
  }
}

@MainActor private struct JoinedSourceTargets: View {
  let session: ProgressSession
  let library: SourceLibrary
  let site: SubscriptionJoinedSource
  let locale: String
  let incognito: Bool
  let tr: (String) -> String
  let close: () -> Void
  @State private var communities = false
  @State private var target: SubscriptionJoinedRow?
  @State private var rows: [SubscriptionJoinedRow] = []
  @State private var input = ""
  @State private var query = ""
  @State private var cursor: String?
  @State private var next: String?
  @State private var visited = Set<String>()
  @State private var loading = true
  @State private var error: String?
  @State private var revision = 0
  @State private var loadedRevision: Int?
  @State private var prompt = SitePrompt()
  @State private var nativeTelegram = false
  @State private var subscriptions = JoinedSubscriptions()
  @State private var manual = false
  @State private var savedRevision = 0

  var body: some View {
    ParkPush(isPresented: target != nil, back: { target = nil }) {
      SubscriptionList(title: site.name, backTitle: tr("返回"), close: close) {
        if site.id == "telegram" {
          TelegramChannelAccess(session: session, channel: nil, tr: tr).parkListRow(.large)
        }
        if site.id != "telegram" || nativeTelegram {
          if site.creators && site.communities {
            Picker(tr("已加入或已关注"), selection: Binding(get: { communities }, set: {
              communities = $0
              input = ""
              search()
            })) {
              Text(tr("已关注博主")).tag(false)
              Text(tr("已加入社群")).tag(true)
            }.pickerStyle(.segmented)
          }
          HStack(spacing: 8) {
            ParkSearchField(title: tr(site.creators && !communities ? "搜索用户名或昵称" : "搜索"), text: $input,
                            clearTitle: tr("清空"), embedded: true, submit: search)
            ParkSearchSubmit(title: tr("搜索"), action: search)
          }.parkListRow(.regular)
          .onChange(of: input) { _, text in if text.isEmpty && !query.isEmpty { search() } }
          if let problem = subscriptions.error { Text(tr(problem)).foregroundStyle(.secondary) }
          ForEach(rows) { row in joinedRow(row) }
          if let next, !loading, error == nil {
            Button(tr(query.isEmpty ? "加载更多" : "继续查找")) {
              cursor = next
              revision += 1
            }
          }
          if !loading, error == nil, rows.isEmpty {
            Text(tr(next != nil ? "本页没有匹配的内容，可继续加载" :
                      query.isEmpty ? "账号暂无已加入或已关注的目标" : "没有匹配的频道或作者"))
              .foregroundStyle(.secondary)
          }
        }
        if let error { Text(tr(error)); Button(tr("重试")) { revision += 1 } }
        if loading { ProgressView() }
        if site.id != "telegram" {
          Section {
            Button { manual = true } label: {
              Label(tr("手动添加"), systemImage: "plus.circle")
            }.parkSettingsDisclosure()
          } footer: { Text(tr("仅添加到 Eroko 订阅，不会在原站关注或加入。")) }
        }
      }
    } destination: {
      if let target {
        SubscriptionContentDestination(session: session, library: library, source: site.id,
          dimension: "posts", value: target.id, label: target.label ?? target.id, locale: locale,
          incognito: incognito, tr: tr, close: { self.target = nil }, subscriptions: subscriptions)
      }
    }.sheet(isPresented: $manual) {
      SubscriptionEditor(session: session, original: nil, locale: locale, tr: tr, telegramOnly: false,
                         presetSource: site.id, presetTarget: input) {
        manual = false
        savedRevision += 1
        NotificationCenter.default.post(name: .erokoSubscriptionAdded, object: nil)
      }
    }.task(id: savedRevision) {
      await subscriptions.load(session, source: site.id)
    }.task(id: target == nil ? revision : nil) { [revision] in
      guard target == nil, loadedRevision != revision else { return }
      loading = true
      error = nil
      defer { if !Task.isCancelled { loading = false; loadedRevision = revision } }
      do {
        if site.id == "telegram" {
          let account = try await session.currentSiteAccount(library, source: site.id)
          try Task.checkCancellation()
          nativeTelegram = account.loggedIn
          guard nativeTelegram else { return }
        }
        // Some sources can only filter one following page at a time. Bound each
        // search and retain the cursor so a large account can continue on demand.
        let start = cursor, term = query, groups = communities || (site.communities && !site.creators)
        var token = start
        var tested = start == nil ? Set<String>() : visited
        for _ in 0..<(term.isEmpty ? 1 : 5) {
          let current = token
          let result = try await prompt.perform {
            try await session.joinedTargets(library, site: site, communities: groups,
                                            query: term, cursor: current, confirmation: $0)
          }
          try Task.checkCancellation()
          guard revision == self.revision else { return }
          if let n = result.next, !tested.insert(n).inserted { throw SiteReadError.malformed }
          token = result.next
          if !result.rows.isEmpty || token == nil {
            rows = SourceResultsMerge.page(rows, result.rows, replace: start == nil, id: \.id)
            break
          }
        }
        visited = tested
        next = token
      } catch {
        guard !Task.isCancelled else { return }
        let message = siteMessage(error)
        if site.id == "telegram", telegramWebRequired(message) { nativeTelegram = false }
        else { self.error = message }
      }
    }.siteConfirmation(prompt, tr: tr)
  }

  private func joinedRow(_ row: SubscriptionJoinedRow) -> some View {
    let added = subscriptions.contains(row.id)
    return HStack(spacing: 8) {
      Button { target = row } label: {
        HStack {
          Text(verbatim: row.label ?? row.id).multilineTextAlignment(.leading)
          Spacer(minLength: 0)
          Image(systemName: "chevron.forward").font(.footnote.bold()).foregroundStyle(.secondary)
        }.frame(minHeight: 44).contentShape(Rectangle())
      }.buttonStyle(.plain).accessibilityIdentifier("sub-open-\(row.id)")
      Button {
        subscriptions.add(session, library, source: site.id, id: row.id, label: row.label ?? "")
      } label: {
        Group {
          if subscriptions.saving == row.id { ProgressView() }
          else { Image(systemName: added ? "checkmark.circle.fill" : "plus.circle").font(.title3) }
        }.frame(width: 44, height: 44).contentShape(Rectangle())
      }.buttonStyle(.borderless).disabled(added || subscriptions.saving != nil)
        .accessibilityLabel(tr(added ? "已订阅" : "添加订阅") + " · " + (row.label ?? row.id))
        .accessibilityIdentifier("sub-subscribe-\(row.id)")
    }.parkListRow(.regular)
  }

  private func reset() { cursor = nil; next = nil; visited = []; rows = []; revision += 1 }
  private func search() { query = input.trimmingCharacters(in: .whitespacesAndNewlines); reset() }
}

@MainActor private struct SubscriptionContentDestination:View{
  let session:ProgressSession
  let library:SourceLibrary
  let source,dimension,value,label,locale:String
  let incognito:Bool
  let tr:(String)->String
  let close:()->Void
  var subscriptions: JoinedSubscriptions? = nil
  @State private var site:InstalledSite?
  @State private var query:DetailSearchTag?
  @State private var error:String?
  @State private var retry=0
  @State private var prompt=SitePrompt()
  var body:some View{
    Group{
      if let site,dimension=="work"{
        SiteDetails(session:session,library:library,site:site,workId:value,preview:nil,locale:locale,incognito:incognito,tr:tr,close:close)
      }else if let site,dimension=="posts"{
        AppleSubscriptionPosts(session:session,library:library,site:site,value:value,label:label,locale:locale,incognito:incognito,tr:tr,close:close,subscriptions:subscriptions)
      }else if let site,let query {
        SourceResults(session:session,library:library,site:site,locale:locale,incognito:incognito,tr:tr,startingTag:query,close:close)
      } else {
        VStack(spacing: 0) {
          ParkTitleBar(backTitle: tr("返回"), title: tr("订阅"), back: close)
          ScrollView {
            if let error {
              ParkEmptyState(icon: "exclamationmark.circle", title: tr(error), actionTitle: tr("重试"), action: { retry += 1 })
            } else { ProgressView().frame(maxWidth: .infinity, minHeight: 120) }
          }
        }.nextCanvas()
      }
    }.task(id:retry){
      guard site == nil else { return }
      error=nil
      do {
        guard let found=try await session.installedSites(library).first(where:{$0.key==source})else{throw SiteReadError.malformed}
        let resolved:DetailSearchTag?
        if dimension=="work" || dimension=="posts"{resolved=nil}
        else{resolved=try await prompt.perform{try await session.subscriptionSearch(library,site:found,dimension:dimension,target:value,confirmation:$0)}}
        try Task.checkCancellation();query=resolved;site=found
      }catch{if !Task.isCancelled{self.error=siteMessage(error)}}
    }.siteConfirmation(prompt,tr:tr)
  }
}

@MainActor private struct AppleSubscriptionPosts:View{
  let session:ProgressSession
  let library:SourceLibrary
  let site:InstalledSite
  let value,label,locale:String
  let incognito:Bool
  let tr:(String)->String
  let close:()->Void
  let subscriptions: JoinedSubscriptions?
  @State private var prompt=SitePrompt()
  @State private var rows:[SubscriptionPostSummary]=[]
  @State private var repostsUnavailable = false
  @State private var cursor:String?
  @State private var visited=Set<String>()
  @State private var more=false
  @State private var replacement=true
  @State private var loading=true
  @State private var error:String?
  @State private var retry=0
  @State private var filter="all"
  @State private var reveal=false
  @State private var hidePreview=false
  @State private var confirm=false
  @State private var album:Data?
  @State private var shorts=false
  @State private var offersShorts: Bool?
  @State private var clipIndex=0
  @State private var post:SiteWork?
  @State private var opening:String?
  @State private var failedOpen:String?
  private let modes=[("all","全部"),("image","图片"),("video","视频"),("text","纯文本"),("media","仅有媒体")]
  private var visible:[SubscriptionPostSummary]{rows.filter{$0.matches(filter) && (!hidePreview || !$0.onlyPreview)}}
  private struct Clip{let owner,title,id:String; let attachment:Data?}
  private var clips:[Clip]{rows.filter{!hidePreview || !$0.onlyPreview}.flatMap{r in r.videoIDs.map{Clip(owner:r.id,title:r.title,id:$0,attachment:r.videoAttachments[$0])}}}
  @State private var loadedRetry: Int?
  @State private var clipPrompt = SitePrompt()
  @State private var chat: TelegramWeb.FeedTarget?
  private var showingContent: Bool { post != nil || shorts || album != nil || chat != nil }

  private func closeContent() {
    chat = nil
    post = nil
    shorts = false
    album = nil
  }

  var body: some View {
    ParkPush(isPresented: showingContent, back: closeContent) {
      posts
        .task(id: showingContent ? nil : retry) {
          guard !showingContent else { return }
          await loadPosts(prompt)
        }
        .siteConfirmation(prompt, tr: tr)
    } destination: {
      if let chat {
        TelegramChatLibrary(target: chat, session: session, tr: tr, close: closeContent).id(chat.id)
      } else if let post {
        SiteDetails(session: session, library: library, site: site, workId: post.id, preview: nil,
                    locale: locale, incognito: incognito, tr: tr, openedDetail: post, close: closeContent)
      } else if shorts {
        shortVideos
          .task(id: retry) { await loadPosts(clipPrompt) }
          .siteConfirmation(clipPrompt, tr: tr)
      } else if let album {
        SiteAlbumPage(session: session, library: library, site: site, scope: album,
                      locale: locale, incognito: incognito, tr: tr, close: closeContent)
      }
    }
    .task(id: site.key) {
      guard offersShorts == nil else { return }
      do {
        let offered = try await session.hasSubscriptionShorts(library, source: site.key)
        try Task.checkCancellation()
        offersShorts = offered
      } catch {}
    }.task(id: opening) {
      guard let id = opening, let row = rows.first(where: { $0.id == id }) else { return }
      do {
        let work = try await session.openSubscriptionPost(row, site: site.key)
        try Task.checkCancellation()
        guard opening == id, !showingContent else { return }
        post = work
        opening = nil
      } catch {
        if !Task.isCancelled { self.error = siteMessage(error); failedOpen = id; opening = nil }
      }
    }.alert(tr("内容已屏蔽"), isPresented: $confirm) {
      Button(tr("取消"), role: .cancel) {}
      Button(tr("继续")) { toggle(true) }
    }
  }

  private var channel: String? {
    site.key == "telegram" ? TelegramWeb.subscriptionUsername(value) : nil
  }

  private var needsTelegramWeb: Bool {
    guard site.key == "telegram", let error else { return false }
    return telegramWebRequired(error)
  }

  private func refresh() {
    opening = nil
    failedOpen = nil
    error = nil
    loading = true
    replacement = true
    retry += 1
  }

  private var posts: some View {
    VStack(spacing: 0) {
      HStack(spacing: 8) {
        ParkBack(tr("返回"), action: close)
        Text(verbatim: label).font(.headline).lineLimit(2).multilineTextAlignment(.center)
          .frame(maxWidth: .infinity).accessibilityAddTraits(.isHeader)
        if let subscriptions {
          let added = subscriptions.contains(value)
          Button {
            subscriptions.add(session, library, source: site.key, id: value, label: label)
          } label: {
            if subscriptions.saving == value { ProgressView() }
            else { ParkControlIcon(symbol: added ? "checkmark" : "plus") }
          }.parkRoundButton().disabled(added || subscriptions.saving != nil)
            .accessibilityLabel(tr(added ? "已订阅" : "添加订阅"))
            .accessibilityIdentifier("sub-post-subscribe")
        }
        if !rows.isEmpty || channel != nil || (error == nil && !loading) {
          postMenu
        } else {
          Color.clear.frame(width: 44, height: 1).accessibilityHidden(true)
        }
      }.parkHeader()
      if let error = subscriptions?.error {
        Text(tr(error)).font(.footnote).foregroundStyle(.secondary).padding(.horizontal)
      }
      if loading && rows.isEmpty {
        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        List { postRows }.parkInsetList()
      }
    }.nextCanvas()
  }

  private func readChannel() {
    guard let channel else { return }
    opening = nil
    chat = .channel(channel)
  }

  private var postMenu: some View {
    Menu {
      Button(action: refresh) { Label(tr("刷新"), systemImage: "arrow.clockwise") }.disabled(loading)
      if channel != nil {
        Button(action: readChannel) { Label(tr("媒体与消息"), systemImage: "photo.on.rectangle") }
      }
      if !rows.isEmpty {
        if site.album {
          Button {
            opening = nil
            album = try? JSONEncoder().encode(["target": value])
          } label: { Label(tr("相册"), systemImage: "photo.on.rectangle") }
        }
        if offersShorts == true && (!clips.isEmpty || more) {
          Button { opening = nil; clipIndex = 0; shorts = true } label: {
            Label(tr("短视频模式"), systemImage: "play.rectangle")
          }
        }
        Divider()
        Picker(selection: $filter) {
          ForEach(modes.indices, id: \.self) { i in Text(tr(modes[i].1)).tag(modes[i].0) }
        } label: { Label(tr("筛选"), systemImage: "line.3.horizontal.decrease") }
          .pickerStyle(.menu)
        if hidePreview || rows.contains(where: \.onlyPreview) {
          Button(tr(hidePreview ? "显示预览内容" : "隐藏预览内容"), systemImage: "photo") { hidePreview.toggle() }
        }
      }
      Button(tr(reveal ? "隐藏被过滤内容" : "显示被过滤内容"), systemImage: reveal ? "eye.slash" : "eye") {
        if reveal { toggle(false) } else { confirm = true }
      }.disabled(loading)
    } label: { ParkControlIcon(symbol: "ellipsis") }
      .parkRoundButton().accessibilityLabel(tr("更多")).accessibilityIdentifier("sub-post-menu")
  }

  private func postPreview(_ item: SubscriptionPostSummary) -> some View {
    let info = item.preview
    let kind = item.matches("video") ? (item.matches("image") ? "媒体" : "视频") : item.hasMedia ? "图片" : "纯文本"
    let detail = tr(kind) + (info.mediaCount > 1 ? " × \(info.mediaCount)" : "")
    let useType = info.excerpt.isEmpty && (site.key == "x" || item.title.isEmpty)
    let title = useType ? detail : (info.excerpt.isEmpty ? item.title : info.excerpt)
    return HStack(spacing: 12) {
      if let address = info.thumbnail {
        ParkCoverImage(session: session, source: site.key, address: address, aspect: 1,
                       placeholder: "photo", maxDecodeSize: 220, cornerRadius: 8)
          .frame(width: 64, height: 64).accessibilityHidden(true)
      }
      VStack(alignment: .leading, spacing: 5) {
        if site.key == "x", let author = info.repostAuthor {
          HStack(spacing: 5) {
            Image(systemName: "arrow.2.squarepath")
            Text(verbatim: "@" + author)
          }.font(.footnote).foregroundStyle(.secondary)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(tr("转帖") + " · @" + author)
        }
        Text(verbatim: title).lineLimit(3)
        HStack(spacing: 6) {
          Image(systemName: item.matches("video") ? "play.rectangle" : item.hasMedia ? "photo" : "text.alignleft")
            .accessibilityHidden(true)
          if !useType { Text(verbatim: detail) }
          if let date = info.date {
            if !useType { Text(verbatim: "·") }
            Text(date, format: .dateTime.year().month().day().hour().minute())
          } else if useType {
            Text(verbatim: "#" + item.id)
          }
        }.font(.footnote).foregroundStyle(.secondary)
      }.multilineTextAlignment(.leading)
    }
  }

  @ViewBuilder private var postRows: some View {
    if repostsUnavailable && error == nil {
      HStack(spacing: 8) {
        Text(tr("转帖暂时无法加载，刷新后重试。")).font(.footnote).foregroundStyle(.secondary)
        Spacer(minLength: 0)
        Button(action: refresh) { Image(systemName: "arrow.clockwise").frame(width: 44, height: 44) }
          .buttonStyle(.borderless).accessibilityLabel(tr("刷新")).disabled(loading)
      }.parkListRow(.regular)
    }
    if filter != "all" || hidePreview {
      Button {
        filter = "all"
        hidePreview = false
      } label: {
        Label(tr("清除筛选"), systemImage: "line.3.horizontal.decrease.circle")
      }.parkNeutralRow()
    }
    ForEach(visible) { item in
      Button { error = nil; failedOpen = nil; opening = item.id } label: {
        HStack(spacing: 12) {
          postPreview(item)
          Spacer(minLength: 0)
          if opening == item.id { ProgressView() }
          else { Image(systemName: "chevron.forward").font(.footnote.bold()).foregroundStyle(.secondary) }
        }.frame(minHeight: 52).contentShape(Rectangle())
      }.buttonStyle(.plain).parkListRow(.large)
    }
    if let error {
      if needsTelegramWeb {
        if channel != nil {
          Text(tr("公开预览不可用")).foregroundStyle(.secondary)
          Button(action: readChannel) {
            Label(tr("媒体与消息"), systemImage: "photo.on.rectangle")
          }.parkSettingsDisclosure()
        } else {
          Text(tr("公开预览不可用，请从已加入的频道中查找。"))
          TelegramChannelAccess(session: session, channel: nil, tr: tr).parkListRow(.large)
        }
      } else {
        Text(tr(site.accessMessage(error)))
        if site.offersLogin(for: error) {
          SiteLoginAction(session: session, library: library, site: site, locale: locale, tr: tr) {
            if let failedOpen { opening = failedOpen; self.failedOpen = nil; self.error = nil }
            else { refresh() }
          }
        }
      }
      Button(tr("重试")) {
        if let failedOpen { opening = failedOpen; self.failedOpen = nil; self.error = nil }
        else { retry += 1 }
      }
    } else if loading {
      ProgressView().frame(maxWidth: .infinity)
    } else {
      if visible.isEmpty && !more && !repostsUnavailable { Text(tr("暂无内容")).foregroundStyle(.secondary) }
      if more { Button(tr("加载更多")) { replacement = false; retry += 1 } }
    }
    if rows.isEmpty && !loading && channel != nil && !needsTelegramWeb {
      Button(action: readChannel) { Label(tr("媒体与消息"), systemImage: "photo.on.rectangle") }
        .parkSettingsDisclosure()
    }
  }

  private var shortVideos: some View {
    VStack {
      HStack(spacing: 0) {
        ParkBack(tr("返回"), action: closeContent).padding(.leading, ParkGap.page)
        if clips.indices.contains(clipIndex) {
          ErokoPager(position: clipIndex, count: clips.count, tr: tr) { clipIndex = $0 }
        }
        Spacer(minLength: 0)
      }.padding(.vertical, 8)
      if clips.indices.contains(clipIndex) {
        let clip = clips[clipIndex]
        MovieReader(key: ChapterKey(source: site.key, workId: clip.owner, chapterId: clip.id),
                    title: clip.title, incognito: true, showBack: false, tr: tr, back: closeContent,
                    library: library, postAttachment: clip.attachment).id([site.key, clip.owner, clip.id])
      } else if !loading && !needsTelegramWeb { Text(tr("暂无内容")) }
      if needsTelegramWeb {
        TelegramChannelAccess(session: session, channel: value, tr: tr).padding(.horizontal, ParkGap.page)
      } else if let error {
        Text(tr(site.accessMessage(error)))
        if site.offersLogin(for: error) {
          SiteLoginAction(session: session, library: library, site: site, locale: locale, tr: tr) {
            replacement = true
            retry += 1
          }
        }
        Button(tr("重试")) { retry += 1 }
      }
      else if loading { ProgressView() }
      else if more { Button(tr("加载更多")) { replacement = false; retry += 1 } }
    }
  }

  // The list and clip browser share a cursor. Popping must not fetch its next page.
  private func loadPosts(_ confirmation: SitePrompt) async {
    let request = retry
    guard loadedRetry != request, !Task.isCancelled else { return }
    let replace = replacement
    let token = replace ? nil : cursor
    loading = true
    error = nil
    defer { if !Task.isCancelled && request == retry { loading = false; loadedRetry = request } }
    do {
      let batch = try await confirmation.perform {
        try await session.subscriptionPosts(library, site: site, target: value, cursor: token,
                                            reveal: reveal, confirmation: $0)
      }
      try Task.checkCancellation()
      guard request == retry else { return }
      var progress = replace ? Set<String>() : visited
      if let next = batch.next, !progress.insert(next).inserted { throw SiteReadError.malformed }
      rows = SourceResultsMerge.page(rows, batch.rows, replace: replace, id: \.id)
      // Later pages cannot fill a missing lane on an earlier page. Clear on a successful refresh.
      repostsUnavailable = batch.repostsUnavailable || (!replace && repostsUnavailable)
      visited = progress
      cursor = batch.next
      more = batch.next != nil
    } catch { if !Task.isCancelled && request == retry { self.error = siteMessage(error) } }
  }

  private func toggle(_ value:Bool){opening=nil;failedOpen=nil;post=nil;rows=[];visited=[];cursor=nil;more=false;reveal=value;replacement=true;retry+=1}
}

private struct SubscriptionDraft: Identifiable {
  let original: SubscriptionUpdates.Target?
  var id: String { original?.id ?? "" }
}

@MainActor struct SubscriptionEditor: View {
  let session: ProgressSession
  let original: SubscriptionUpdates.Target?
  let locale: String
  let tr: (String) -> String
  let saved: () -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var sites: [SubscriptionSite]?
  @State private var source: String
  @State private var dimension: String
  @State private var input: String
  @State private var label: String
  @State private var busy = false
  @State private var error: String?
  @State private var attempt = 0

  let telegramOnly: Bool

  init(session: ProgressSession, original: SubscriptionUpdates.Target?, locale: String, tr: @escaping (String) -> String,
       telegramOnly: Bool, telegramUsername: String? = nil,
       presetSource: String? = nil, presetTarget: String? = nil,
       saved: @escaping () -> Void) {
    self.session = session
    self.telegramOnly = telegramOnly
    self.original = original
    self.locale = locale
    self.tr = tr
    self.saved = saved
    _source = State(initialValue: original?.source ?? presetSource ?? "")
    _dimension = State(initialValue: original?.dimension ?? (presetSource == nil ? "" : "posts"))
    _input = State(initialValue: original?.target ?? telegramUsername.map { "@" + $0 } ?? presetTarget ?? "")
    _label = State(initialValue: original?.label ?? "")
  }

  var body: some View {
    ErokoSheet(title: tr(original == nil ? "添加订阅" : "编辑订阅"), closeTitle: tr("取消"),
               close: { dismiss() }) {
      Button(tr("保存"), action: save)
        .disabled((original == nil && sites == nil) || source.isEmpty || dimension.isEmpty
                  || input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    } content: {
      Form {
        if original == nil {
          if let sites {
            if sites.isEmpty { Text(tr("不支持此订阅维度")) }
            else if telegramOnly {
              Label("Telegram", systemImage: "paperplane.fill")
            } else {
              Picker(tr("订阅站点"), selection: Binding(get: { source }, set: { value in
                source = value
                dimension = sites.first { $0.key == value }?.dimensions.first?.key ?? ""
              })) {
                ForEach(sites, id: \.key) { site in Text(site.name).tag(site.key) }
              }.parkSettingPicker()
              if let site = sites.first(where: { $0.key == source }) {
                Picker(tr("订阅维度"), selection: $dimension) {
                  ForEach(site.dimensions, id: \.key) { item in Text(item.label).tag(item.key) }
                }.parkSettingPicker()
              }
            }
          } else if error != nil { Button(tr("重试")) { attempt += 1 } }
          else { ProgressView() }
        }
        Section {
          TextField("", text: $input, axis: .vertical)
            .lineLimit(1...4).autocorrectionDisabled().textInputAutocapitalization(.never)
            .accessibilityLabel(tr("订阅目标"))
        } header: {
          Text(tr("订阅目标"))
        } footer: {
          if source == "telegram" {
            Text(tr("输入公开频道的用户名或链接，例如 @channel 或 https://t.me/channel。"))
          } else if source == "x", dimension == "posts" {
            Text(tr("输入用户名或主页链接，也可粘贴社群链接。") + " " + tr("仅添加到 Eroko 订阅，不会在原站关注或加入。"))
          }
        }
        Section(tr("备注名称（可选）")) {
          TextField("", text: $label, axis: .vertical)
            .lineLimit(1...3).accessibilityLabel(tr("备注名称（可选）"))
        }
        if let error { Text(tr(error)) }
      }.formStyle(.grouped).parkListSpacing().parkScroll().scrollContentBackground(.hidden)
    }
    .parkCompactSheet().disabled(busy).interactiveDismissDisabled(busy)
    .task(id: attempt) {
      guard original == nil else { return }
      error = nil
      do {
        guard let library = InstalledSources.library else { throw SiteReadError.malformed }
        let found = try await session.subscriptionSites(library, locale: locale)
          .filter { !telegramOnly || $0.key == "telegram" }
        try Task.checkCancellation()
        sites = found
        if source.isEmpty {
          source = found.first?.key ?? ""
          dimension = found.first?.dimensions.first?.key ?? ""
        } else if found.first(where: { $0.key == source })?.dimensions.contains(where: { $0.key == dimension }) != true {
          source = ""
          dimension = ""
          error = "不支持此订阅维度"
        }
      } catch { if !Task.isCancelled { self.error = "站点加载失败，请重试" } }
    }
  }

  private func save() {
    guard !busy else { return }
    error = nil
    var target = input
    if source == "telegram", original == nil || input != original?.target {
      guard let username = TelegramWeb.subscriptionUsername(input) else {
        error = "订阅目标无效"
        return
      }
      target = "@" + username
    }
    busy = true
    Task {
      defer { busy = false }
      do {
        guard let library = InstalledSources.library else { throw SiteReadError.malformed }
        if try await session.saveSubscription(library, original: original?.id, source: source, dimension: dimension,
                                              input: target, label: label) { saved() }
        else { error = "该订阅目标已存在" }
      } catch SourceFailure.Configuration { self.error = "订阅目标无效" }
      catch { self.error = siteMessage(error) }
    }
  }
}
