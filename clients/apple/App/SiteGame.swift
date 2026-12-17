import ParkCore
import SwiftUI

@MainActor struct SiteGame: View {
  let session: ProgressSession
  let library: SourceLibrary
  let site: String
  let work: String
  let tr: (String) -> String
  let back: () -> Void
  @Environment(\.privacyObscured) private var obscured
  @Environment(\.scenePhase) private var phase
  @StateObject private var controls = GamePageControls()
  @State private var target: OnlineGame?
  @State private var problem: String?
  @State private var retry = 0
  @State private var ready = false
  @State private var failed = false
  @State private var keysVisible = false

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 10) {
        ParkBack(tr("返回"), action: back)
        Text(tr("在线游戏")).font(.headline).lineLimit(1).accessibilityAddTraits(.isHeader)
        Spacer(minLength: 0)
        if let target {
          HStack(spacing: 8) {
          GameSaveMenu(controls: controls, session: session, source: site, target: target, tr: tr)
          Button {
            if keysVisible { controls.releaseKeys() }
            keysVisible.toggle()
          } label: { TransportIcon(symbol: keysVisible ? "gamecontroller.fill" : "gamecontroller", active: keysVisible) }
            .parkRoundButton().accessibilityLabel(Text(tr(keysVisible ? "隐藏虚拟按键" : "显示虚拟按键")))
          }.disabled(!ready || failed || obscured || phase != .active)
        }
      }.parkHeader()
      if let problem {
        ParkEmptyState(icon: "gamecontroller", title: tr(problem),
          actionTitle: problem == "游戏加载失败" ? tr("重试") : nil, action: reload)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else if let target {
        IsolatedSitePage(
          policy: .game(target), controls: controls, suspended: obscured || phase != .active,
          ready: $ready, failed: $failed
        )
        .allowsHitTesting(!obscured && phase == .active && !failed)
        .overlay {
          if failed {
            ParkEmptyState(icon: "gamecontroller", title: tr("游戏加载失败"), actionTitle: tr("重试"), action: reload)
              .erokoPanel().frame(maxWidth: 400).padding(ParkGap.page)
          } else if !ready {
            ProgressView(tr("加载中…")).padding(18).parkGlass(radius: 20).allowsHitTesting(false)
          }
        }
        if keysVisible && ready && !failed && !obscured && phase == .active {
          GameControllerDeck(controls: controls, tr: tr)
        }
      } else {
        ProgressView(tr("加载中…")).frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }.nextCanvas().task(id: retry) {
      do {
        let game = try await session.htmlGame(library, source: site, work: work)
        try Task.checkCancellation()
        guard game.websiteDataIdentifier != nil, URL(string: game.url()) != nil else {
          throw SiteReadError.malformed
        }
        target = game
      } catch SourceFailure.Unsupported {
        if !Task.isCancelled { problem = "当前设备暂不支持在线游戏" }
      } catch {
        if !Task.isCancelled { problem = "游戏加载失败" }
      }
    }
  }

  private func reload() {
    controls.releaseKeys()
    target = nil
    problem = nil
    ready = false
    failed = false
    retry += 1
  }
}

/// Keep the direction pad in a fixed spatial arrangement and separate it
/// from action keys. Narrow split windows fall back to two rows of five.
@MainActor private struct GameControllerDeck: View {
  let controls: GamePageControls
  let tr: (String) -> String

  var body: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: 28) {
        Grid(horizontalSpacing: 4, verticalSpacing: 4) {
          GridRow { key(.up).gridCellColumns(3) }
          GridRow { key(.left); key(.down); key(.right) }
        }
        Grid(horizontalSpacing: 6, verticalSpacing: 4) {
          GridRow { key(.z); key(.x); key(.enter) }
          GridRow { key(.escape); key(.control); key(.space) }
        }
      }.fixedSize()
      LazyVGrid(columns: [GridItem(.adaptive(minimum: 46), spacing: 6)], spacing: 6) {
        ForEach(GameKey.allCases, id: \.self) { key($0) }
      }
    }.padding(10).parkGlass(radius: 24).padding(8)
      .onDisappear { controls.releaseKeys() }
  }

  private func key(_ value: GameKey) -> some View {
    GameKeyButton(key: value, label: tr(value.label)) { controls.press(value, down: $0) }
  }
}

private struct GameKeyButton: View {
  let key: GameKey
  let label: String
  let press: (Bool) -> Void
  @GestureState private var held = false
  @Environment(\.colorScheme) private var scheme
  private var symbol: String? {
    switch key {
    case .left: "arrow.left"
    case .right: "arrow.right"
    case .up: "arrow.up"
    case .down: "arrow.down"
    default: nil
    }
  }

  var body: some View {
    Group {
      if let symbol { Image(systemName: symbol).font(.headline) }
      else { Text(label).font(.subheadline.bold()).lineLimit(1).minimumScaleFactor(0.7) }
    }
    .frame(minWidth: 44, minHeight: 44).padding(.horizontal, 2)
    .foregroundStyle(held ? Color.white : NextTheme.tint(scheme))
    .background(held ? NextTheme.accent : NextTheme.tint(scheme).opacity(0.12), in: RoundedRectangle(cornerRadius: 13))
    .contentShape(Rectangle())
    .gesture(DragGesture(minimumDistance: 0)
      .updating($held) { _, value, _ in value = true }
      .onChanged { _ in press(true) }.onEnded { _ in press(false) })
    .onChange(of: held) { if !held { press(false) } }
    .accessibilityAddTraits(.isButton).accessibilityLabel(label)
    .accessibilityAction { press(true); press(false) }
  }
}
