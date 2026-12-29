import ParkCore
import SwiftUI
import Observation
import WebKit

@MainActor @Observable private final class SitePreferencesModel {
  var settings: SiteSettings?
  var options: SiteOptionState?
  var account: SiteAccount?
  var error: String?
  private(set) var busy = false
  @ObservationIgnored private var operation: Task<Void, Never>?

  func load(_ session: ProgressSession, library: SourceLibrary, key: String,
            locale: String, management: Bool) async {
    error = nil
    do {
      let loaded = try await session.siteSettings(library, source: key, locale: locale, management: management)
      try Task.checkCancellation()
      settings = loaded
      options = loaded.state
      account = nil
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
  let locale: String
  let tr: (String) -> String
  private var openLogin = false
  var changed: (() -> Void)? = nil
  var signedIn: (() -> Void)? = nil
  init(session: ProgressSession, library: SourceLibrary, site: InstalledSite, locale: String,
       tr: @escaping (String) -> String, openLogin: Bool = false, changed: (() -> Void)? = nil, signedIn: (() -> Void)? = nil) {
    self.session = session; self.library = library; self.site = (site.key, site.name)
    self.locale = locale; self.tr = tr; self.changed = changed; self.signedIn = signedIn
    self.openLogin = openLogin
    management = false
  }
  init(session: ProgressSession, library: SourceLibrary, managed: ProgressSession.ManagedSite,
       locale: String, tr: @escaping (String) -> String) {
    self.session = session; self.library = library; self.site = (managed.id, managed.name)
    self.locale = locale; self.tr = tr; management = true
  }
  @Environment(\.dismiss) private var dismiss
  @Environment(\.privacyObscured) private var obscured
  @State private var model = SitePreferencesModel()
  @State private var signingIn = false
  @State private var webLogin = false
  @State private var confirmingSignOut = false
  @State private var values = [String: String]()
  @State private var editing: PluginOption?
  @State private var draft = ""
  @State private var attempt = 0

  var body: some View {
    ZStack {
      if webLogin {
        WebLoginPanel(session: session, library: library, key: site.key, tr: tr, cancel: {
          webLogin = false
          if openLogin { dismiss() }
        }, complete: { account in
          model.account = account
          webLogin = false
          invalidateSite()
          signedIn?()
        })
      } else if openLogin, let settings = model.settings, let form = settings.login,
                !form.canOpenWebLogin, form.fields?.isEmpty == false {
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
      guard !Task.isCancelled, let loaded = model.settings, let form = loaded.login else { return }
      if openLogin, form.canOpenWebLogin { webLogin = true }
    }
    .onDisappear { model.cancel(); values = [:]; draft = "" }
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
            if let form = settings.login {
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
          }.frame(maxWidth: .infinity)
        }
      } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
    }.disabled(model.busy).interactiveDismissDisabled(model.busy)
    .alert(tr("退出登录"), isPresented: $confirmingSignOut) {
      Button(tr("取消"), role: .cancel) {}
      Button(tr("确定"), role: .destructive) {
        model.perform {
          if model.settings?.checksAccount == false, model.settings?.login?.canOpenWebLogin == true {
            try await session.clearCookies(library, source: site.key)
            NotificationCenter.default.post(name: .parkSiteAccountChanged, object: site.key)
          } else {
            try await session.signOut(library, source: site.key)
          }
          try Task.checkCancellation()
          model.account = nil; invalidateSite()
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
    ParkArtwork.shared.reset()
    HomePreviewCache.clear(site: site.key)
    NotificationCenter.default.post(name: .parkHomeSiteVisibilityChanged, object: site.key)
    changed?()
  }

  private func overview(_ settings: SiteSettings) -> some View {
    let options = settings.options.filter { !management || (!$0.isPrivate && $0.key != "managedAccount") }
    return List {
      if !management, let form = settings.login {
        Section(header: Text(tr("站点账号"))) {
          if let account = model.account, account.loggedIn {
            Label(account.name.isEmpty ? tr("已登录") : account.name, systemImage: "person.crop.circle.badge.checkmark")
              .font(.headline)
            Button(role: .destructive) { confirmingSignOut = true } label: {
              Label(tr("退出登录"), systemImage: "rectangle.portrait.and.arrow.right")
            }
          } else {
            if form.canOpenWebLogin {
              Button { model.error = nil; webLogin = true } label: {
                Label(tr("网页登录"), systemImage: "safari")
              }.accessibilityIdentifier("site-web-login")
              if !settings.checksAccount {
                Button(role: .destructive) { confirmingSignOut = true } label: {
                  Label(tr("退出登录"), systemImage: "rectangle.portrait.and.arrow.right")
                }
              }
            }
            if !(form.fields ?? []).isEmpty {
              Button { model.error = nil; values = [:]; signingIn = true } label: {
                Label(tr("登录"), systemImage: "person.crop.circle")
              }.accessibilityIdentifier("site-manual-login")
            }
          }
        }
      }
      if !options.isEmpty {
        Section(header: Text(tr("站点设置"))) {
          ForEach(options) { option in
            let label = settings.localized(option.label ?? option.key)
            let value = model.options?.values[option.key] ?? option.defaultValue
            if option.type == "switch" {
              Toggle(label, isOn: Binding(get: { value == .flag(true) }, set: { save(option, .flag($0)) }))
                .disabled(option.key == "managedAccount" && settings.login?.managedAccount == true)
            } else {
              Button {
                model.error = nil; draft = option.isPrivate ? "" : value?.fieldText ?? ""; editing = option
              } label: {
                HStack(spacing: 12) {
                  VStack(alignment: .leading, spacing: 5) {
                    Text(label).font(.body.weight(.medium))
                    if option.isPrivate {
                      Text(model.options?.configured.contains(option.key) == true ? "••••••" : tr("未设置")).font(.caption)
                    } else if let choice = option.values?.first(where: { $0.value == value }) {
                      Text(settings.localized(choice.label)).font(.caption)
                    } else if let text = value?.fieldText, !text.isEmpty { Text(text).font(.caption) }
                  }.multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                  Spacer(minLength: 6)
                  Image(systemName: option.isPrivate ? "lock.fill" : "chevron.forward")
                    .font(.footnote.bold()).foregroundStyle(.secondary)
                }.frame(minHeight: 48).contentShape(Rectangle())
              }.buttonStyle(.plain).parkListRow(.regular)
            }
          }
        }
      }
      if let version = settings.version, !version.isEmpty {
        LabeledContent(tr("版本"), value: version).font(.subheadline)
      }
      if site.key == "konachan" {
        BundledSiteUpdateButton(session: session, library: library, key: site.key, tr: tr, offerSwitch: true) {
          changed?()
          attempt += 1
        }
      }
    }.parkInsetList()
      .task(id: signingIn) {
        guard !signingIn, !openLogin, settings.checksAccount, !management, !model.busy,
              model.account?.loggedIn != true else { return }
        do {
          let account = try await session.currentSiteAccount(library, source: site.key)
          guard !Task.isCancelled, !model.busy, !webLogin, !signingIn,
                model.account?.loggedIn != true else { return }
          model.account = account
        } catch SourceFailure.LoginRequired {
          // Logged out is a normal initial state.
        } catch {
          guard !Task.isCancelled, !model.busy, !webLogin, !signingIn,
                model.account?.loggedIn != true else { return }
          model.error = siteMessage(error)
        }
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
          if field.secret == true || ["cookies","session"].contains(form.type ?? "") {
            SecureField("", text: binding).accessibilityLabel(name)
          } else { TextField("", text: binding).accessibilityLabel(name) }
        }
      }
      Button {
        guard form.accepts(values) else { return }
        let submitted = values
        values = [:]
        model.perform {
          let result = try await session.signIn(library, source: site.key, values: submitted)
          try Task.checkCancellation()
          model.account = result; signingIn = false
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
        Section {
          ForEach(option.values ?? [], id: \.value) { choice in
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
        } header: {
          #if os(macOS)
          Text(title)
          #endif
        }
      } else {
        if option.isPrivate {
          SecureField(title, text: $draft, prompt: Text("")).privacySensitive()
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
          Text(tr(message ?? "请在页面中登录；已看到账号或正常资源页时，可点击完成重新检查登录状态"))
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
