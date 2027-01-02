import ParkCore
import SwiftUI
import Observation
import WebKit

/// Retry the interrupted operation only after successful sign-in and dismissal.
@MainActor struct SiteLoginAction: View {
  let session: ProgressSession
  let library: SourceLibrary
  let site: InstalledSite
  let locale: String
  let tr: (String) -> String
  let resume: () -> Void
  @State private var showing = false
  @State private var authenticated = false

  var body: some View {
    Button {
      authenticated = false
      showing = true
    } label: {
      Label(tr("去登录"), systemImage: "person.crop.circle").frame(maxWidth: .infinity)
    }.parkPrimary()
      .sheet(isPresented: $showing, onDismiss: {
        if authenticated { authenticated = false; resume() }
      }) {
        SiteSettingsPage(session: session, library: library, site: site, locale: locale, tr: tr,
                         openLogin: true, signedIn: { authenticated = true; showing = false })
      }
  }
}

@MainActor struct SiteAccessIssue: View {
  let session: ProgressSession
  let library: SourceLibrary
  let site: InstalledSite
  let locale: String
  let tr: (String) -> String
  let message: String
  let retry: () -> Void

  var body: some View {
    if site.offersLogin(for: message) {
      VStack(spacing: 12) {
        ParkEmptyState(icon: "person.crop.circle", title: tr(message))
        SiteLoginAction(session: session, library: library, site: site, locale: locale, tr: tr, resume: retry)
      }
    } else {
      ParkEmptyState(icon: "exclamationmark.triangle", title: tr(site.accessMessage(message)),
                     actionTitle: tr("重试"), action: retry)
    }
  }
}

private extension SiteAccountState {
  var label: String {
    switch self {
    case .unchecked: "尚未检查"
    case .signedIn: "已登录"
    case .signedOut: "未登录"
    case .expired: "登录已失效"
    case .checkFailed: "暂时无法确认登录状态"
    case .unverified: "网页会话已保存，站点未提供账号验证"
    }
  }

  var symbol: String {
    switch self {
    case .signedIn: "checkmark.circle.fill"
    case .expired, .checkFailed: "exclamationmark.circle"
    case .signedOut: "person.crop.circle"
    case .unchecked, .unverified: "questionmark.circle"
    }
  }

  var tint: Color {
    switch self {
    case .signedIn: .green
    case .expired, .checkFailed: .orange
    default: .secondary
    }
  }
}

@MainActor struct SiteAccountDirectory: View {
  let session: ProgressSession
  let library: SourceLibrary
  let locale: String
  let tr: (String) -> String
  let back: () -> Void
  @State private var sites: [InstalledSite]?
  @State private var selection: InstalledSite?
  @State private var states = [String: SiteAccountState]()
  @State private var error: String?
  @State private var revision = 0
  @State private var checking = false
  @Environment(\.privacyObscured) private var obscured

  var body: some View {
    VStack(spacing: 0) {
      ParkTitleBar(backTitle: tr("返回"), title: tr("站点账号管理"), back: back)
      if let sites, !sites.isEmpty {
        List {
          Section {
            Button {
              checking.toggle()
            } label: {
              HStack {
                Label(tr(checking ? "取消" : "检查登录状态"), systemImage: checking ? "xmark" : "arrow.clockwise")
                Spacer()
                if checking { ProgressView() }
              }
            }.parkNeutralRow().parkListRow()
          } footer: {
            Text(tr("仅显示已启用且支持账号的站点"))
          }
          Section {
            ForEach(sites) { site in accountRow(site) }
          }
        }.parkInsetList()
      } else if let error {
        ParkEmptyState(icon: "exclamationmark.circle", title: tr(error),
                       actionTitle: tr("重试"), action: { revision += 1 })
      } else if sites != nil {
        ParkEmptyState(icon: "person.crop.circle", title: tr("已启用的站点中没有可登录的账号"))
      } else {
        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }.nextCanvas()
      .task(id: revision) {
        error = nil
        do {
          let sources = try await session.installedSites(library).filter { $0.loginMethod != nil }
          for site in sources {
            let state = await session.accountState(site.key)
            try Task.checkCancellation()
            states[site.key] = state
          }
          sites = sources
        } catch { if !Task.isCancelled { self.error = siteMessage(error) } }
      }
      .task(id: checking) {
        guard checking, let sites else { return }
        // Avoid contacting all of the user's sites on every visit. Check only
        // on request, with at most two independent account checks in flight.
        await withTaskGroup(of: (String, SiteAccountState).self) { group in
          var remaining = sites.filter { $0.checksAccount == true && $0.canSignIn }.makeIterator()
          func enqueue(_ key: String) {
            _ = group.addTaskUnlessCancelled { [session, library] in
              _ = try? await session.currentSiteAccount(library, source: key)
              return (key, await session.accountState(key))
            }
          }
          for _ in 0..<2 { if let site = remaining.next() { enqueue(site.key) } }
          for await (key, state) in group {
            guard !Task.isCancelled, checking else { group.cancelAll(); break }
            states[key] = state
            if let site = remaining.next() { enqueue(site.key) }
          }
        }
        if !Task.isCancelled { checking = false }
      }
      .onChange(of: obscured) { if obscured { checking = false } }
      .sheet(item: $selection, onDismiss: { revision += 1 }) { site in
        SiteSettingsPage(session: session, library: library, site: site, locale: locale, tr: tr, accountOnly: true)
      }
  }

  private func accountRow(_ site: InstalledSite) -> some View {
    let status = states[site.key] ?? .unchecked
    let uncheckedWeb = site.loginMethod == .web && site.checksAccount != true && status == .unchecked
    let telegram = site.key == "telegram" && status != .signedIn
    let display = telegram ? "Telegram 网页登录" :
      (!site.canSignIn ? "暂不支持此登录方式" : (uncheckedWeb ? "网页登录" : status.label))
    return Button {
      checking = false
      selection = site
    } label: {
      HStack(spacing: 12) {
        ParkSiteAvatar(key: site.key, name: site.name ?? site.key, brandColor: site.brandColor, size: 32)
        VStack(alignment: .leading, spacing: 3) {
          Text(site.name ?? site.key).font(.body).foregroundStyle(.primary)
          Label(tr(display), systemImage: telegram ? "paperplane" :
                  (!site.canSignIn ? "info.circle" : (uncheckedWeb ? "safari" : status.symbol)))
            .font(.subheadline).foregroundStyle(telegram ? Color.secondary : status.tint)
        }.fixedSize(horizontal: false, vertical: true)
        Spacer(minLength: 4)
        Image(systemName: "chevron.forward").font(.footnote.bold()).foregroundStyle(.tertiary).accessibilityHidden(true)
      }.contentShape(Rectangle())
    }.buttonStyle(.plain).parkListRow(.large).accessibilityIdentifier("site-account-" + site.key)
  }
}

@MainActor @Observable private final class SitePreferencesModel {
  var settings: SiteSettings?
  var options: SiteOptionState?
  var account: SiteAccount?
  var savedWebName: String?
  var state: SiteAccountState = .unchecked
  var checking = false
  var error: String?
  private(set) var busy = false
  @ObservationIgnored private var operation: Task<Void, Never>?

  func load(_ session: ProgressSession, library: SourceLibrary, key: String,
            locale: String, management: Bool) async {
    error = nil
    do {
      let loaded = try await session.siteSettings(library, source: key, locale: locale, management: management)
      try Task.checkCancellation()
      state = await session.accountState(key)
      try Task.checkCancellation()
      settings = loaded
      options = loaded.state
      account = nil
      savedWebName = nil
    } catch { if !Task.isCancelled { self.error = siteMessage(error) } }
  }

  func perform(_ action: @escaping @MainActor () async throws -> Void) {
    guard !busy else { return }
    error = nil
    busy = true
    operation = Task {
      defer { operation = nil; busy = false }
      do { try await action() }
      catch { if !Task.isCancelled { self.error = siteMessage(error) } }
    }
  }

  func cancel() { operation?.cancel() }
}


@MainActor struct SiteSettingsPage: View {
  let session: ProgressSession
  let library: SourceLibrary
  let site: (key: String, name: String?)
  let management: Bool
  private var enabled = true
  private var accountOnly = false
  let locale: String
  let tr: (String) -> String
  private var openLogin = false
  var changed: (() -> Void)? = nil
  var signedIn: (() -> Void)? = nil
  init(session: ProgressSession, library: SourceLibrary, site: InstalledSite, locale: String,
       tr: @escaping (String) -> String, openLogin: Bool = false, accountOnly: Bool = false, changed: (() -> Void)? = nil, signedIn: (() -> Void)? = nil) {
    self.session = session; self.library = library; self.site = (site.key, site.name)
    self.locale = locale; self.tr = tr; self.changed = changed; self.signedIn = signedIn
    self.openLogin = openLogin
    self.accountOnly = accountOnly
    management = false
  }
  init(session: ProgressSession, library: SourceLibrary, managed: ProgressSession.ManagedSite,
       locale: String, tr: @escaping (String) -> String) {
    self.session = session; self.library = library; self.site = (managed.id, managed.name)
    self.locale = locale; self.tr = tr; management = true
    enabled = managed.enabled
  }
  @Environment(\.dismiss) private var dismiss
  @Environment(\.privacyObscured) private var obscured
  @State private var model = SitePreferencesModel()
  @State private var signingIn = false
  @State private var webLogin = false
  @State private var telegramMode: TelegramWebPanel.Mode?
  @State private var hasTelegramData = false
  @State private var clearingTelegram = false
  @State private var confirmingSignOut = false
  @State private var values = [String: String]()
  @State private var bundledUpdate: ProgressSession.SiteReview?
  @State private var editing: PluginOption?
  @State private var draft = ""
  @State private var attempt = 0

  var body: some View {
    ZStack {
      if let telegramMode {
        TelegramWebPanel(mode: telegramMode, channel: nil, session: session, tr: tr) {
          self.telegramMode = nil
          if openLogin { dismiss() }
        }
      } else if webLogin {
        WebLoginPanel(session: session, library: library, key: site.key, tr: tr, cancel: {
          webLogin = false
          if openLogin { dismiss() }
        }, complete: { account in
          model.account = account
          model.savedWebName = nil
          model.state = account == nil ? .unverified : .signedIn
          webLogin = false
          invalidateSite()
          signedIn?()
        })
      } else if openLogin, site.key != "telegram", let settings = model.settings, let form = settings.login,
                form.method.usesForm {
        ErokoSheet(title: settings.name, closeTitle: tr("取消"), close: { dismiss() }) {
          if model.busy { ProgressView() }
        } content: {
          login(form, settings).safeAreaInset(edge: .top) { warning }
        }.disabled(model.busy).interactiveDismissDisabled(model.busy)
      } else {
        preferences
      }
    }
    .opacity(obscured ? 0 : 1).accessibilityHidden(obscured)
    .task(id: attempt) {
      await model.load(session, library: library, key: site.key, locale: locale, management: management)
      guard !Task.isCancelled else { return }
      if openLogin, site.key != "telegram", model.settings?.login?.canOpenWebLogin == true { webLogin = true }
      if !accountOnly, !openLogin {
        let update = try? await session.bundledSiteUpdate(library, key: site.key, allowPersonalKonachan: true)
        guard !Task.isCancelled else { return }
        bundledUpdate = update
      }
    }
    .onDisappear { model.cancel(); values = [:]; draft = "" }
    .onChange(of: library.siteUpdater.revision(site.key)) {
      bundledUpdate = nil
      attempt += 1
    }
  }

  @ViewBuilder private var recoveryAction: some View {
    if let bundledUpdate, bundledUpdate.id == site.key {
      BundledSiteUpdateAction(session: session, library: library, offer: bundledUpdate, tr: tr)
    }
  }

  private var preferences: some View {
    ErokoSheet(title: model.settings?.name ?? site.name ?? site.key, closeTitle: tr("关闭"),
               close: { dismiss() }) {
      if model.busy { ProgressView() }
    } content: {
      if let settings = model.settings {
        overview(settings)
          .safeAreaInset(edge: .top) { warning }
          .navigationDestination(isPresented: $signingIn) {
            if site.key != "telegram", let form = settings.login, form.method.usesForm {
              login(form, settings).navigationTitle(tr("登录"))
                .safeAreaInset(edge: .top) { warning }
                .onDisappear { values.removeAll() }
            }
          }
          .navigationDestination(isPresented: Binding(
            get: { editing != nil },
            set: { if !$0 { editing = nil; draft = "" } }
          )) {
            if let editing {
              editor(editing, settings).navigationTitle(settings.localized(editing.label ?? editing.key))
                .safeAreaInset(edge: .top) { warning }
            }
          }
      } else if model.error != nil {
        ScrollView {
          VStack(spacing: 16) {
            warning
            Button { attempt += 1 } label: { Label(tr("重试"), systemImage: "arrow.clockwise") }
              .parkSecondary().controlSize(.large)
            recoveryAction
          }.frame(maxWidth: .infinity)
        }
      } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
    }.disabled(model.busy).interactiveDismissDisabled(model.busy)
    .alert(tr("退出登录"), isPresented: $confirmingSignOut) {
      Button(tr("取消"), role: .cancel) {}
      Button(tr("确定"), role: .destructive) {
        model.perform {
          if model.settings?.checksAccount == false, model.settings?.login?.canOpenWebLogin == true {
            try await session.clearCookies(library, source: site.key, signingOut: true)
          } else {
            try await session.signOut(library, source: site.key)
          }
          try Task.checkCancellation()
          model.account = nil; model.savedWebName = nil; model.state = .signedOut; invalidateSite()
        }
      }
    } message: {
      if model.settings?.checksAccount == false {
        Text(tr("会退出该站点基于 Cookie 的登录，Cloudflare 验证也需要重新通过"))
      }
    }
  }

  @ViewBuilder private var warning: some View {
    if let error = model.error {
      Label(tr(error), systemImage: "exclamationmark.circle")
        .font(.callout).foregroundStyle(.secondary).padding(ParkGap.page)
    }
  }

  private func invalidateSite() {
    ParkArtwork.shared.reset(source: site.key)
    HomePreviewCache.clear(site: site.key)
    NotificationCenter.default.post(name: .parkHomeSiteVisibilityChanged, object: site.key)
    changed?()
  }

  private var telegramAccount: some View {
    Section {
      Button { telegramMode = .phone } label: {
        Label(tr("手机号登录"), systemImage: "phone").frame(maxWidth: .infinity, alignment: .leading)
      }.parkSettingsDisclosure().accessibilityIdentifier("telegram-phone")
      Button { telegramMode = .qr } label: {
        Label(tr("扫码登录"), systemImage: "qrcode").frame(maxWidth: .infinity, alignment: .leading)
      }.parkSettingsDisclosure().accessibilityIdentifier("telegram-qr")
      if hasTelegramData {
        Button { telegramMode = .joined } label: {
          Label(tr("已加入的频道"), systemImage: "list.bullet")
        }.parkSettingsDisclosure()
        Button { telegramMode = .browse } label: {
          Label(tr("打开 Telegram"), systemImage: "paperplane")
        }.parkSettingsDisclosure()
        Button(role: .destructive) { clearingTelegram = true } label: {
          Label(tr("清除此设备的网页登录"), systemImage: "rectangle.portrait.and.arrow.right")
        }.parkDestructiveRow().parkListRow()
      }
    } header: {
      Text(tr("Telegram 网页登录")).textCase(nil)
    } footer: {
      Text(tr("在 Telegram 中打开已加入的群或频道，点「添加订阅」。公开频道可在后台检查，其他订阅在本机手动检查。"))
    }
    .task { hasTelegramData = await TelegramWeb.hasWebsiteData() }
    .alert(tr("清除此设备的网页登录"), isPresented: $clearingTelegram) {
      Button(tr("取消"), role: .cancel) {}
      Button(tr("确定"), role: .destructive) {
        model.perform {
          try await TelegramWeb.clear()
          hasTelegramData = await TelegramWeb.hasWebsiteData()
        }
      }
    } message: {
      Text(tr("清除网页登录也会移除此设备上的 Telegram 本机订阅，不影响公开频道订阅。"))
    }
  }

  @ViewBuilder private func accountSection(_ settings: SiteSettings, _ form: SiteLoginForm) -> some View {
    Section(header: Text(tr("站点账号"))) {
      if !enabled {
        Text(tr("在站点管理中启用后即可管理账号")).foregroundStyle(.secondary).parkListRow()
      } else {
        if model.state == .signedIn {
          HStack {
            Label(tr("已登录"), systemImage: "person.crop.circle.badge.checkmark")
              .foregroundStyle(.primary, .green)
            if let name = model.account?.name, !name.isEmpty {
              Spacer(minLength: 8)
              Text(verbatim: name).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
            }
          }.privacySensitive().parkListRow()
        } else {
          if form.method == .unavailable {
            Label(tr("此站点暂不支持在应用内登录，请在原站查看受限内容"), systemImage: "info.circle")
              .foregroundStyle(.secondary).parkListRow()
          } else {
            if model.checking {
              HStack {
                Text(tr("正在核对登录状态…")).foregroundStyle(.secondary)
                Spacer()
                ProgressView()
              }.parkListRow()
            } else if model.state == .checkFailed, let name = model.savedWebName {
              Label {
                VStack(alignment: .leading, spacing: 3) {
                  if !name.isEmpty { Text(verbatim: name) }
                  Text(tr("登录会话已保存，暂时无法核对")).foregroundStyle(.secondary)
                }
              } icon: { Image(systemName: "clock.badge.exclamationmark").foregroundStyle(.orange) }
              .privacySensitive().parkListRow()
            } else if model.state != .unchecked {
              Label(tr(model.state.label), systemImage: model.state.symbol)
                .foregroundStyle(.primary, model.state.tint).parkListRow()
            }
            Button {
              model.error = nil
              if form.canOpenWebLogin {
                webLogin = true
              } else {
                values = [:]
                signingIn = true
              }
            } label: {
              Label(tr(model.state == .expired ? "重新登录" : (form.canOpenWebLogin ? "网页登录" : "登录")),
                    systemImage: form.canOpenWebLogin ? "safari" : "person.crop.circle")
            }
            .parkSettingsDisclosure()
            .accessibilityIdentifier(form.canOpenWebLogin ? "site-web-login" : "site-special-login")
          }
        }
        if model.state == .signedIn || model.state == .expired || model.state == .checkFailed ||
            (!settings.checksAccount && form.canOpenWebLogin && model.state != .signedOut) {
          Button(role: .destructive) { confirmingSignOut = true } label: {
            Label(tr("退出登录"), systemImage: "rectangle.portrait.and.arrow.right")
          }.parkDestructiveRow().parkListRow()
        }
      }
    }
  }

  private func overview(_ settings: SiteSettings) -> some View {
    let options = settings.options
    return List {
      if let form = settings.login {
        if site.key == "telegram", enabled {
          telegramAccount
          // Old installations may have a separate read-only subscription session.
          if model.state == .signedIn { accountSection(settings, form) }
        } else {
          accountSection(settings, form)
        }
      } else if accountOnly || openLogin {
        Text(tr("此站点暂不支持在应用内登录，请在原站查看受限内容")).parkListRow()
      }
      if !accountOnly && (!options.isEmpty || settings.version?.isEmpty == false) {
        Section(header: Text(tr("站点设置"))) {
          ForEach(options) { option in
            let label = settings.localized(option.label ?? option.key)
            let value = model.options?.values[option.key] ?? option.defaultValue
            if option.type == "switch" {
              Toggle(label, isOn: Binding(get: { value == .flag(true) }, set: { save(option, .flag($0)) }))
            } else {
              Button {
                model.error = nil; draft = option.isPrivate ? "" : value?.fieldText ?? ""; editing = option
              } label: {
                LabeledContent(label) {
                  HStack(spacing: 8) {
                    if option.isPrivate {
                      Text(model.options?.configured.contains(option.key) == true ? "••••••" : tr("未设置"))
                    } else if let choice = option.values?.first(where: { $0.value == value }) {
                      Text(settings.localized(choice.label))
                    } else if let text = value?.fieldText, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                      Text(verbatim: text)
                    } else {
                      Text(tr("未设置"))
                    }
                    Image(systemName: option.isPrivate ? "lock.fill" : "chevron.forward")
                      .font(.footnote.bold()).accessibilityHidden(true)
                  }.foregroundStyle(.secondary).multilineTextAlignment(.trailing)
                }.fixedSize(horizontal: false, vertical: true).frame(minHeight: 44).contentShape(Rectangle())
              }.buttonStyle(.plain).parkListRow()
            }
          }
          if let version = settings.version, !version.isEmpty {
            LabeledContent(tr("版本"), value: version).parkListRow()
          }
        }
      }
      recoveryAction
    }.parkInsetList()
      .task(id: signingIn) {
        guard enabled, !signingIn, !openLogin, settings.login != nil, settings.checksAccount,
              !model.busy, model.account?.loggedIn != true else { return }
        model.checking = true
        defer { model.checking = false }
        do {
          let account = try await session.currentSiteAccount(library, source: site.key, automatic: true)
          guard !Task.isCancelled, !model.busy, !webLogin, !signingIn else { return }
          model.account = account
          model.savedWebName = nil
        } catch {
          guard !Task.isCancelled, !model.busy, !webLogin, !signingIn else { return }
          model.account = nil
          model.savedWebName = await session.savedWebAccountName(site.key)
        }
        model.state = await session.accountState(site.key)
      }
  }

  private func login(_ form: SiteLoginForm, _ settings: SiteSettings) -> some View {
    Form {
      Label(tr("登录信息会发送给原站，登录会话会保存在本机。"), systemImage: "lock.shield").font(.callout)
      if let hint = form.hint, !hint.isEmpty { Text(settings.localized(hint)) }
      ForEach(form.fields ?? []) { field in
        let binding = Binding<String>(get: { values[field.key] ?? "" }, set: { values[field.key] = $0 })
        let name = settings.localized(field.label ?? field.key)
        Section(header: Text(name).textCase(nil)) {
          if field.secret == true || form.method == .session {
            SecureField("", text: binding).accessibilityLabel(name)
          } else { TextField("", text: binding).accessibilityLabel(name) }
        }
        .privacySensitive()
        .textInputAutocapitalization(.never)
      }
      Button {
        guard form.accepts(values) else { return }
        let submitted = values
        values = form.retryValues(submitted)
        model.perform {
          let result = try await session.signIn(library, source: site.key, values: submitted)
          try Task.checkCancellation()
          values = [:]; model.account = result; model.state = .signedIn; signingIn = false
          if result.loggedIn { invalidateSite(); signedIn?() }
        }
      } label: {
        Text(settings.localized(form.title ?? "登录")).frame(maxWidth: .infinity)
      }.parkPrimary().disabled(!form.accepts(values))
    }.formStyle(.grouped).parkListSpacing().parkScroll().autocorrectionDisabled()
  }

  private func editor(_ option: PluginOption, _ settings: SiteSettings) -> some View {
    let title = settings.localized(option.label ?? option.key)
    return Form {
      if option.type == "select" {
        if let choices = option.values, !choices.isEmpty {
          ForEach(choices, id: \.value) { choice in
            Button { save(option, choice.value) } label: {
              HStack {
                Text(settings.localized(choice.label))
                Spacer()
                if (model.options?.values[option.key] ?? option.defaultValue) == choice.value {
                  Image(systemName: "checkmark").foregroundStyle(.tint)
                }
              }.frame(minHeight: 44).contentShape(Rectangle())
            }.buttonStyle(.plain).parkListRow()
          }
        } else {
          Text(tr("暂无内容")).foregroundStyle(.secondary)
        }
      } else {
        if option.isPrivate {
          SecureField(title, text: $draft).privacySensitive()
        } else {
          TextField(title, text: $draft, prompt: Text(tr("未设置")))
        }
      }
    }.formStyle(.grouped).parkListSpacing().parkScroll()
    .toolbar {
      if option.type != "select" {
        ToolbarItem(placement: .confirmationAction) {
          Button(tr("保存")) {
            if option.type == "number" {
              guard let n = Decimal(string: draft, locale: Locale(identifier: "en_US_POSIX")) else { model.error = "保存失败，请重试"; return }
              save(option, .number(n))
            } else { save(option, .text(draft)) }
          }.disabled(model.busy).accessibilityIdentifier("site-option-save")
        }
      }
    }
  }

  private func save(_ option: PluginOption, _ value: PluginOptionValue) {
    model.perform {
      let state = try await session.changeSiteOption(library, source: site.key, key: option.key, value: value, management: management)
      try Task.checkCancellation()
      model.options = state
      editing = nil; draft = ""; invalidateSite()
    }
  }

}

private extension PluginOption {
  var isPrivate: Bool { secret == true || type == "password" }
}
private extension PluginOptionValue {
  var fieldText: String? {
    switch self {
    case .text(let v): return v
    case .number(let v): return NSDecimalNumber(decimal: v).stringValue
    case .flag, .list, .none: return nil
    }
  }
}

/// The existing sheet hosts the login directly, so closing it never leaves a
/// second modal on top of the page that requested authentication.
@MainActor private struct WebLoginPanel: View {
  let session: ProgressSession
  let library: SourceLibrary
  let key: String
  let tr: (String) -> String
  let cancel: () -> Void
  let complete: (SiteAccount?) -> Void
  @Environment(\.privacyObscured) private var obscured
  @State private var navigation = OriginalNavigation()
  @State private var window: SiteLoginWindow?
  @State private var ready = false
  @State private var failed = false
  @State private var retry = 0
  @State private var submitting = false
  @State private var message: String?

  private var canSubmit: Bool {
    guard ready, !failed, !obscured, navigation.loginDocumentReady, let window, let url = navigation.page?.url else { return false }
    return window.canFinish(at: url)
  }

  var body: some View {
    ErokoSheet(title: tr("网页登录"), closeTitle: tr("取消"), close: cancel, closeID: "login-close",
               edgeBack: {
                 if navigation.back { navigation.page?.goBack() } else { cancel() }
               }) {
      if submitting {
        ProgressView()
      } else {
        Button(tr("完成")) {
          message = nil
          submitting = true
        }
        .disabled(!canSubmit)
        .accessibilityIdentifier("login-done")
      }
    } content: {
      VStack(spacing: 0) {
        if let window {
          HStack(spacing: 8) {
            Button { navigation.page?.goBack() } label: { ParkControlIcon(symbol: "chevron.backward") }
              .buttonStyle(.plain).disabled(!navigation.back).accessibilityLabel(tr("返回"))
            Label(navigation.host ?? window.start.host ?? "", systemImage: "lock.fill")
              .font(.subheadline.weight(.medium)).lineLimit(2).truncationMode(.middle)
              .frame(maxWidth: .infinity)
            Button { navigation.page?.reload() } label: { ParkControlIcon(symbol: "arrow.clockwise") }
              .buttonStyle(.plain).disabled(navigation.page == nil).accessibilityLabel(tr("刷新"))
          }.padding(.horizontal, 10)
          if !ready && !failed { ProgressView().progressViewStyle(.linear) }
          IsolatedSitePage(policy: .login(window), navigation: navigation, suspended: obscured,
                           ready: $ready, failed: $failed)
            .id(retry).accessibilityIdentifier("site-login-web")
        } else if !failed {
          ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        if failed {
          VStack(spacing: 8) {
            Text(tr(message ?? "站点加载失败，请重试")).font(.callout)
            Button { retry += 1 } label: {
              Label(tr("重试"), systemImage: "arrow.clockwise")
            }.parkSecondary().controlSize(.large)
          }.frame(maxWidth: .infinity).padding()
        } else if submitting {
          Text(tr("正在核对登录状态…"))
            .font(.footnote).foregroundStyle(.secondary).padding(.vertical, 10)
        } else if window != nil {
          Text(tr(message ?? "登录后轻点「完成」，仅将此站点的登录状态保存在本机。"))
            .font(.footnote).foregroundStyle(message == nil ? Color.secondary : Color.primary)
            .multilineTextAlignment(.center).padding(.horizontal, 16).padding(.vertical, 10)
        }
      }
    }
    .interactiveDismissDisabled(submitting).disabled(submitting)
    .task(id: retry) {
      window = nil
      ready = false
      failed = false
      message = nil
      navigation.reset()
      do {
        let next = try await session.siteLoginWindow(library, source: key)
        try Task.checkCancellation()
        window = next
      } catch {
        if !Task.isCancelled { failed = true; message = siteMessage(error) }
      }
    }
    .task(id: submitting) {
      guard submitting else { return }
      defer {
        submitting = false
        // Some adapters clear a rejected session. A revoked window cannot
        // submit again, so offer to reopen it with a fresh, isolated grant.
        if !Task.isCancelled, message != nil, let window, !window.canFinish(at: window.start) {
          failed = true
        }
      }
      do {
        guard canSubmit, let window, let page = navigation.page else { throw WebLoginIssue.pageChanged }
        let result = try await window.finish(in: page, session: session, library: library)
        try Task.checkCancellation()
        complete(result)
      } catch WebLoginIssue.pageChanged {
        message = "请等网页加载完成后再点「完成」"
      } catch WebLoginIssue.incompleteSession {
        message = "未读取到完整的登录信息，请确认已登录并刷新网页"
      } catch SourceFailure.ConfirmationRequired {
        message = "站点验证暂未完成"
      } catch SourceFailure.LoginRequired {
        message = "站点未确认当前账号，请在网页中重新登录"
      } catch SourceFailure.Parse {
        message = "无法识别站点返回的账号信息，请检查站点更新"
      } catch {
        if !Task.isCancelled {
          message = siteMessage(error)
          if case SourceFailure.Unavailable = error { failed = true }
        }
      }
    }
  }
}
