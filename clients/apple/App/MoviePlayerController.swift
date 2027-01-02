import AVKit
import Combine
import MediaPlayer
import ParkCore
import UIKit

/// Hinge status is only an orientation guard. Geometry always comes from
/// reserved regions in each viewport, including when the screen is flat.
@MainActor final class DisplayHingeMonitor {
  private static let openWindows = NSMapTable<UIWindow, NSNumber>.weakToStrongObjects()
  private weak var observed: UIView?
  private var lastOpen: Bool?
  private(set) var hasHinge = false
  private(set) var awaitingSample = false

  func observe(in view: UIView, changed: @escaping () -> Void) {
    guard observed !== view else { return }
    observed = view
    #if canImport(SwiftUI, _version: 8.1)
    if #available(iOS 27.1, *) {
      awaitingSample = true
      view.addInteraction(UIHingeInteraction { [weak self, weak view] _, update in
        guard let self, let window = view?.window else { return }
        let first = self.awaitingSample
        self.awaitingSample = false
        guard let hinge = update.hinge else {
          if first { changed() }
          return
        }
        let detected = !self.hasHinge
        self.hasHinge = true
        let open = hinge.status == .partiallyOpen || hinge.status == .fullyOpen
        let previous = self.lastOpen
        if hinge.status != .unknown {
          self.lastOpen = open
          Self.openWindows.setObject(NSNumber(value: open), forKey: window)
        }
        // All observers of a window need the transition, even if another
        // observer has already updated the shared window state.
        if detected || previous != self.lastOpen { changed() }
      })
    }
    #endif
  }

  static func isInner(in window: UIWindow) -> Bool {
    guard window.windowScene?.traitCollection.userInterfaceIdiom == .phone else { return false }
    if DisplayFold.read(in: window) != nil { return true }
    if let open = openWindows.object(forKey: window) { return open.boolValue }
    // A cold-start split window can receive its first hinge event after
    // presentation. A phone scene narrower than its display cannot rotate it.
    guard let scene = window.windowScene else { return false }
    let screen = scene.screen.bounds
    let sceneBounds = scene.coordinateSpace.bounds
    return sceneBounds.width + 1 < screen.width || sceneBounds.height + 1 < screen.height
  }

  func isInner(in view: UIView) -> Bool {
    guard let window = view.window else { return false }
    return Self.isInner(in: window)
  }
}

/// A mute should not be lost when a preloaded clip becomes the active one.
/// This mix lasts for this app process and never changes device or voice volume.
@MainActor enum MovieAudioMix {
  private static var level: Float = 1
  private static var muted = false
  private(set) static var audible: Float = 1

  static func apply(to player: AVPlayer) {
    player.volume = level
    player.isMuted = muted
  }

  static func set(_ value: Float, muted: Bool, on player: AVPlayer) {
    level = min(1, max(0, value))
    if level > 0 { audible = level }
    self.muted = muted || level == 0
    apply(to: player)
  }
}

/// SwiftUI can deliver the autoplay request before the actual display layer
/// is mounted. Keep the player paused until both ends of the handoff exist.
@MainActor final class MovieStart91 {
  private weak var requested: AVPlayer?
  private weak var layer: AVPlayerLayer?
  private var deadlineTask: Task<Void, Never>?
  private var displayObservation: NSKeyValueObservation?
  private var rangesObservation: NSKeyValueObservation?
  private var keepUpObservation: NSKeyValueObservation?
  private var bufferFullObservation: NSKeyValueObservation?
  private var startInstant: ContinuousClock.Instant?
  private var priming = false
  private var update: (() -> Void)?
  private var finished = false
  var pending: Bool { requested != nil && !finished }

  func bind(_ layer: AVPlayerLayer, update: @escaping () -> Void) {
    guard !finished else { return }
    self.layer = layer
    self.update = update
    prepare()
  }

  func start(_ player: AVPlayer) {
    guard !finished else { return }
    requested = player
    prepare()
  }

  func cancel() {
    guard !finished else { return }
    finished = true
    deadlineTask?.cancel()
    deadlineTask = nil
    displayObservation = nil
    rangesObservation = nil
    keepUpObservation = nil
    bufferFullObservation = nil
    requested?.cancelPendingPrerolls()
    requested = nil
    update?()
    update = nil
  }

  private func prepare() {
    guard deadlineTask == nil, let player = requested, let layer, layer.player === player,
          let item = player.currentItem else { return }
    startInstant = .now
    update?()
    let evaluate: @MainActor () -> Void = { [weak self] in self?.checkReadiness() }
    displayObservation = layer.observe(\.isReadyForDisplay, options: [.new]) { _, _ in
      Task { @MainActor in evaluate() }
    }
    rangesObservation = item.observe(\.loadedTimeRanges, options: [.new]) { _, _ in
      Task { @MainActor in evaluate() }
    }
    keepUpObservation = item.observe(\.isPlaybackLikelyToKeepUp, options: [.new]) { _, _ in
      Task { @MainActor in evaluate() }
    }
    bufferFullObservation = item.observe(\.isPlaybackBufferFull, options: [.new]) { _, _ in
      Task { @MainActor in evaluate() }
    }
    checkReadiness()
    guard !finished else { return }
    deadlineTask = Task { @MainActor [weak self] in
      do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
      self?.checkReadiness()
      guard let self, !self.finished else { return }
      do { try await Task.sleep(for: .milliseconds(1100)) } catch { return }
      self.checkReadiness(force: true)
    }
  }

  private func checkReadiness(force: Bool = false) {
    guard !finished, let player = requested, let layer, layer.player === player,
          let item = player.currentItem else {
      cancel()
      return
    }
    guard item.status == .readyToPlay && player.timeControlStatus == .paused else {
      cancel()
      return
    }
    let elapsed = startInstant.map { ContinuousClock.now - $0 } ?? .zero
    let position = player.currentTime().seconds
    let ahead = item.loadedTimeRanges.reduce(0.0) { seconds, value in
      let range = value.timeRangeValue
      guard range.start.seconds <= position + 0.02 else { return seconds }
      return max(seconds, range.end.seconds - position)
    }
    let displayed = layer.isReadyForDisplay
    let buffered = ahead >= 1 || item.isPlaybackBufferFull || item.isPlaybackLikelyToKeepUp
    if force || (displayed && (buffered || elapsed >= .milliseconds(400))) || elapsed >= .milliseconds(1500) {
      if priming { player.cancelPendingPrerolls() }
      if displayed && ahead >= 1 && !item.isPlaybackBufferEmpty {
        player.playImmediately(atRate: player.defaultRate)
      } else {
        player.play()
      }
      cancel()
      return
    }
    if !priming && player.status == .readyToPlay && player.rate == 0 {
      priming = true
      player.preroll(atRate: player.defaultRate) { _ in }
    }
  }
}

@MainActor private final class MoviePicture: UIView {
  override class var layerClass: AnyClass { AVPlayerLayer.self }
  var video: AVPlayerLayer { layer as! AVPlayerLayer }
}

/// The video, chat, feedback and controls move together between player hosts.
/// Keep overlays out of AVPlayerLayer's private sublayer hierarchy.
@MainActor private final class MovieViewport: UIView {
  let picture = MoviePicture()
  lazy var zoom = AttachmentZoomView(surface: picture)
  let feedback = MovieFeedback()
  let controls = MovieControls()
  var separationChanged: (() -> Void)?
  let hinge = DisplayHingeMonitor()
  var keyboard: ((String) -> Void)?
  var pager = false
  var fullscreen = false
  override var canBecomeFirstResponder: Bool { keyboard != nil && !isHidden }
  override var keyCommands: [UIKeyCommand]? {
    var keys = [" "]
    if !pager || fullscreen { keys += [UIKeyCommand.inputLeftArrow, UIKeyCommand.inputRightArrow] }
    if fullscreen { keys.append(UIKeyCommand.inputEscape) }
    return keys.map { UIKeyCommand(input: $0, modifierFlags: [], action: #selector(handleKey(_:))) }
  }

  @objc private func handleKey(_ command: UIKeyCommand) {
    if let input = command.input { keyboard?(input) }
  }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    if window != nil && canBecomeFirstResponder { becomeFirstResponder() }
  }
  private var videoRectObservation: AnyCancellable?
  var chatView: UIView? {
    didSet {
      zoom.visibleAreaChanged = nil
      videoRectObservation = nil
      oldValue?.removeFromSuperview()
      guard let chatView else { return }
      chatView.backgroundColor = .clear
      chatView.isOpaque = false
      chatView.isUserInteractionEnabled = false
      chatView.accessibilityElementsHidden = true
      chatView.clipsToBounds = true
      insertSubview(chatView, belowSubview: feedback)
      zoom.visibleAreaChanged = { [weak self] in self?.layoutChat() }
      // The first frame and stream size changes can arrive without a view resize.
      videoRectObservation = picture.video.publisher(for: \.videoRect)
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in self?.setNeedsLayout() }
      setNeedsLayout()
    }
  }

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .black
    addSubview(zoom)
    addSubview(feedback)
    addSubview(controls)
  }

  required init?(coder: NSCoder) { fatalError() }

  private func layoutChat() {
    guard let chatView else { return }
    let video = picture.convert(picture.video.videoRect, to: self).intersection(zoom.frame)
    chatView.frame = video.isEmpty ? .zero : video
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    // UIKit observes reserved-region changes here even if bounds stay fixed.
    let fold = DisplayFold.read(in: self)
    let layout = MoviePaneLayout(bounds: bounds, fold: fold, safe: bounds.inset(by: safeAreaInsets))
    zoom.frame = layout.picture
    zoom.layoutIfNeeded()
    layoutChat()
    controls.frame = layout.controls
    controls.onInnerDisplay = fold != nil || hinge.isInner(in: self)
    let book = layout.verticalGap.map {
      MovieOverlayLayout(safe: controls.bounds.inset(by: safeAreaInsets),
                         verticalGap: convert($0, to: controls))
    }
    controls.bookLayout = book
    feedback.frame = layout.picture
    feedback.bookLayout = book
    if controls.separated != layout.isSeparated {
      controls.separated = layout.isSeparated
      separationChanged?()
    }
  }
}

@MainActor private final class MovieFeedback: UIView {
  enum Action: String {
    case backward = "gobackward.10"
    case forward = "goforward.10"
    case play = "play.fill"
    case pause = "pause.fill"
  }

  let spinner = UIActivityIndicatorView(style: .large)
  private let surface = MovieControls.pill()
  private let label = UILabel()
  private let icon = UIImageView()
  private var action: Action?
  private var atTop = false
  var bookLayout: MovieOverlayLayout? {
    didSet { if bookLayout != oldValue { setNeedsLayout() } }
  }

  override init(frame: CGRect) {
    super.init(frame: frame)
    isUserInteractionEnabled = false
    overrideUserInterfaceStyle = .dark
    spinner.color = .white
    addSubview(spinner)
    surface.alpha = 0
    addSubview(surface)
    surface.contentView.addSubview(label)
    surface.contentView.addSubview(icon)
    label.accessibilityIdentifier = "movie.feedback"
    label.textAlignment = .center
    label.textColor = .white
    label.font = .monospacedDigitSystemFont(ofSize: 16, weight: .semibold)
    label.adjustsFontSizeToFitWidth = true
    label.minimumScaleFactor = 0.7
    icon.tintColor = .white
    icon.contentMode = .center
  }

  required init?(coder: NSCoder) { fatalError() }

  func show(_ text: String, action: Action?, atTop: Bool) {
    self.atTop = atTop
    self.action = action
    label.isHidden = action != nil
    icon.isHidden = action == nil
    label.text = action == nil ? text : nil
    if let action {
      let skip = action == .backward || action == .forward
      let config = UIImage.SymbolConfiguration(pointSize: skip ? 28 : 23, weight: .semibold)
      icon.image = UIImage(systemName: action.rawValue, withConfiguration: config)
      icon.accessibilityLabel = text
      if !UIAccessibility.isReduceMotionEnabled {
        icon.addSymbolEffect(.bounce, options: .nonRepeating)
      }
    }
    surface.alpha = 1
    spinner.alpha = 0
    setNeedsLayout()
  }

  func hide(animated: Bool = false) {
    UIView.animate(withDuration: animated && !UIAccessibility.isReduceMotionEnabled ? 0.16 : 0,
                   delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
      self.surface.alpha = 0
      self.spinner.alpha = 1
    }
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    let area = bookLayout?.feedbackArea ?? bounds
    spinner.center = CGPoint(x: area.midX, y: area.midY)
    var center = spinner.center
    if action == .backward || action == .forward {
      let left = action == .backward
      if let gap = bookLayout?.gap {
        center.x = left ? (bounds.minX + gap.minX) / 2 : (gap.maxX + bounds.maxX) / 2
      } else {
        center.x = area.minX + area.width * (left ? 0.2 : 0.8)
      }
    }
    let size = action == nil
      ? CGSize(width: min(max(0, area.width - 24), ceil(label.intrinsicContentSize.width) + 24),
               height: ceil(label.font.lineHeight) + 14)
      : CGSize(width: 56, height: 56)
    if atTop {
      center.y = min(area.midY, max(area.minY, safeAreaInsets.top) + 60 + size.height / 2)
      center.x = max(area.midX, min(area.maxX, bounds.maxX - safeAreaInsets.right) - 18 - size.width / 2)
    }
    surface.bounds.size = size
    surface.center = center
    if #unavailable(iOS 26) { surface.layer.cornerRadius = size.height / 2 }
    label.frame = surface.bounds.insetBy(dx: 12, dy: 7)
    icon.frame = surface.bounds
  }
}

@MainActor private final class MovieScreen: UIViewController {
  override var prefersStatusBarHidden: Bool { true }
  override var prefersHomeIndicatorAutoHidden: Bool { true }
  private let orientation = ReaderSceneOrientation.Monitor()
  // A scene geometry request can pin the inner display after unfolding.
  // Scope an outer-display rotation to this controller and clear it on handoff.
  private var coverOrientation: UIInterfaceOrientationMask? {
    didSet { if coverOrientation != oldValue { setNeedsUpdateOfSupportedInterfaceOrientations() } }
  }
  override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
    coverOrientation ?? super.supportedInterfaceOrientations
  }
  private var initialOrientation: UIInterfaceOrientationMask?
  private var inner = false
  private let hinge: DisplayHingeMonitor
  init(hinge: DisplayHingeMonitor) {
    self.hinge = hinge
    super.init(nibName: nil, bundle: nil)
  }
  required init?(coder: NSCoder) { fatalError() }
  private var pendingResize: ((UIViewControllerTransitionCoordinator?) -> Void)?
  private var resizeTimeout: Task<Void, Never>?

  override func viewDidLoad() {
    super.viewDidLoad()
    // The inline video remains visible through this host until it is in the same window.
    view.backgroundColor = .clear
    view.isOpaque = false
    orientation.isUserInteractionEnabled = false
    orientation.report = { [weak self] denied in
      guard let self, denied else { return }
      // A later tap must be able to request the same orientation again.
      self.orientation.preferred = "auto"
      self.orientation.release(restoring: nil)
      self.resolveResize(nil)
    }
    view.addSubview(orientation)
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    // An explicit rotation on one display must not lock the next display
    // into that orientation, or rotate it back when the user exits full screen.
    updateDisplay()
  }

  func updateDisplay() {
    let active = hinge.isInner(in: view)
    guard active != inner || (hinge.hasHinge && orientation.requestedOrientations != nil) else { return }
    inner = active
    coverOrientation = nil
    initialOrientation = nil
    orientation.preferred = "auto"
    orientation.release(restoring: nil)
  }

  override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
    super.viewWillTransition(to: size, with: coordinator)
    resolveResize(coordinator)
  }

  private func resolveResize(_ coordinator: UIViewControllerTransitionCoordinator?) {
    resizeTimeout?.cancel()
    resizeTimeout = nil
    let action = pendingResize
    pendingResize = nil
    action?(coordinator)
  }

  private func currentOrientation(in scene: UIWindowScene) -> UIInterfaceOrientationMask {
    let current = scene.effectiveGeometry.interfaceOrientation
    if current == .unknown { return view.bounds.width > view.bounds.height ? .landscape : .portrait }
    return current.isLandscape ? .landscape : .portrait
  }

  func align(entering: Bool, animate: @escaping (UIViewControllerTransitionCoordinator?) -> Void) {
    guard let scene = view.window?.windowScene else { animate(nil); return }
    let current = currentOrientation(in: scene)
    let needsRotation: Bool
    if entering {
      inner = hinge.isInner(in: view)
      // The outer display follows iPhone conventions. Even a flat inner
      // display reports a division and keeps its current window orientation.
      needsRotation = scene.traitCollection.userInterfaceIdiom == .phone && current == .portrait
        && !inner
      initialOrientation = needsRotation ? current : nil
    } else {
      needsRotation = initialOrientation != nil && initialOrientation != current
    }
    if needsRotation {
      pendingResize = animate
      // Geometry requests may be ignored in a constrained window. Never wait for
      // a rotation that doesn't start. A real transition takes over immediately.
      resizeTimeout = Task { [weak self] in
        do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
        self?.resolveResize(nil)
      }
    }
    if !entering { restoreOrientation() }
    else if needsRotation { request(.landscape) }
    if !needsRotation { animate(nil) }
  }

  private func restoreOrientation() {
    let restore = initialOrientation
    initialOrientation = nil
    // A cover-only request has no entry in ReaderSceneOrientation. Restore
    // its original mask before dismissal instead of releasing a missing owner.
    if coverOrientation != nil, let restore, !inner {
      coverOrientation = restore
      view.window?.windowScene?.requestGeometryUpdate(.iOS(interfaceOrientations: restore)) { _ in }
    } else {
      coverOrientation = nil
    }
    orientation.preferred = "auto"
    orientation.release(restoring: restore)
  }

  func cancelTransition() {
    pendingResize = nil
    resolveResize(nil)
    restoreOrientation()
  }

  func rotate() {
    guard !hinge.isInner(in: view), let scene = view.window?.windowScene else { return }
    let current = currentOrientation(in: scene)
    if initialOrientation == nil { initialOrientation = current }
    request(current == .landscape ? .portrait : .landscape)
  }

  private func request(_ next: UIInterfaceOrientationMask) {
    guard !hinge.isInner(in: view) else { return }
    if hinge.hasHinge || hinge.awaitingSample {
      coverOrientation = next
      return
    }
    orientation.preferred = next == .landscape ? "landscape" : "portrait"
    orientation.apply()
  }
}

/// MovieReader owns the media/session. Moving this ONE stage between parents
/// keeps the AVPlayerLayer, video pipeline, captions, chat and controls intact.
@MainActor final class MoviePlayerController: UIViewController, UIGestureRecognizerDelegate {
  private let stage = UIViewController()
  private let viewport = MovieViewport()
  private var picture: MoviePicture { viewport.picture }
  private var controls: MovieControls { viewport.controls }
  private var feedback: MovieFeedback { viewport.feedback }
  private var screen: MovieScreen?
  private var inlineInsets: UIEdgeInsets = .zero
  private var switching = false
  private var fullScreenChanged: ((Bool) -> Void)?
  private var tr: (String) -> String = { $0 }
  private var enabled = false
  private var short = false
  private var inMediaPager = false
  private var player: AVPlayer? { picture.video.player }
  private var pip: AVPictureInPictureController?
  private var nowPlaying: MPNowPlayingSession?
  private var subscriptions = Set<AnyCancellable>()
  private weak var posterItem: AVPlayerItem?
  private var startupPoster: UIImageView?
  private var posterObservation: AnyCancellable?
  private var attachmentSize: AnyCancellable?
  private var itemStatus: AnyCancellable?
  private var timeToken: Any?
  private var hideJob: Task<Void, Never>?
  private var feedbackJob: Task<Void, Never>?
  private var jumpFeedback: (time: Double, seconds: Int)?
  private var trackJob: Task<Void, Never>?
  private var restoreRate: Float?
  private var scrub: MovieTimeline?
  private var target: Double?
  private var seekID = 0
  private var shown = true
  private var speed: Float = 0
  private var startup: MovieStart91?
  private var playing: Bool { startup?.pending == true || player.map { $0.timeControlStatus != .paused } == true }
  private var full: Bool { screen != nil }
  private let pan = UIPanGestureRecognizer()
  private var panStart: (time: Double, volume: Double)?
  private var horizontal = false
  private var adjustingVolume = false

  var overlay: UIViewController? {
    didSet {
      oldValue?.willMove(toParent: nil)
      viewport.chatView = nil
      oldValue?.removeFromParent()
      guard let overlay else { return }
      stage.addChild(overlay)
      viewport.chatView = overlay.view
      overlay.didMove(toParent: stage)
    }
  }

  // A gallery may own swipes on the letterbox. Playback and paging must
  // decide from the same touch-down position and never both handle a drag.
  var attachmentSwipe: ((CGFloat) -> Void)?
  var zoomChanged: ((Bool) -> Void)?
  private var turningPage = false

  override func viewDidLoad() {
    super.viewDidLoad()
    viewport.hinge.observe(in: view) { [weak self] in
      self?.viewport.setNeedsLayout()
      self?.screen?.updateDisplay()
    }
    viewport.keyboard = { [weak self] input in
      guard let self, self.enabled, !self.switching, self.scrub == nil else { return }
      switch input {
      case " ": self.toggle()
      case UIKeyCommand.inputLeftArrow: self.jump(-1)
      case UIKeyCommand.inputRightArrow: self.jump(1)
      case UIKeyCommand.inputEscape where self.full: self.toggleScreen()
      default: break
      }
    }
    view.backgroundColor = .black
    picture.backgroundColor = .black
    viewport.zoom.onZoom = { [weak self] active in
      self?.relabel()
      self?.zoomChanged?(active)
    }
    stage.view = viewport
    viewport.separationChanged = { [weak self] in
      guard let self, self.enabled, !self.switching else { return }
      self.setShown(true)
    }
    moveStage(to: self)
    controls.backward.addAction(UIAction { [weak self] _ in self?.jump(-1) }, for: .touchUpInside)
    controls.forward.addAction(UIAction { [weak self] _ in self?.jump(1) }, for: .touchUpInside)
    controls.play.addTarget(self, action: #selector(toggle), for: .touchUpInside)
    controls.mute.addTarget(self, action: #selector(toggleMute), for: .touchUpInside)
    controls.fit.addTarget(self, action: #selector(toggleFit), for: .touchUpInside)
    controls.pip.addTarget(self, action: #selector(togglePiP), for: .touchUpInside)
    controls.rotate.addTarget(self, action: #selector(rotate), for: .touchUpInside)
    controls.fullscreen.addTarget(self, action: #selector(toggleScreen), for: .touchUpInside)
    controls.collapse.addTarget(self, action: #selector(toggleScreen), for: .touchUpInside)
    controls.live.addTarget(self, action: #selector(goLive), for: .touchUpInside)
    controls.timeline.change = { [weak self] state, fraction in self?.dragTime(state, fraction) }
    controls.timeline.adjust = { [weak self] step in self?.jump(step) }
    controls.volume.change = { [weak self] state, fraction in
      guard let self else { return }
      if state != .cancelled { self.changeVolume(fraction) }
      self.scheduleHide()
    }
    controls.volume.adjust = { [weak self] step in
      guard let self else { return }
      self.changeVolume(self.controls.volume.value + Double(step) * 0.05)
    }
    let tap = UITapGestureRecognizer(target: self, action: #selector(reveal))
    let twice = UITapGestureRecognizer(target: self, action: #selector(doubleTap))
    twice.numberOfTapsRequired = 2
    tap.require(toFail: twice)
    let hold = UILongPressGestureRecognizer(target: self, action: #selector(holdSpeed))
    hold.minimumPressDuration = 0.4
    pan.maximumNumberOfTouches = 1
    pan.addTarget(self, action: #selector(swipe))
    for gesture in [tap, twice, hold, pan] {
      gesture.delegate = self
      viewport.zoom.addGestureRecognizer(gesture)
    }
  }

  func configure(player: AVPlayer, enabled: Bool, short: Bool, inMediaPager: Bool, tr: @escaping (String) -> String,
                 nowPlaying: Bool, startup: MovieStart91? = nil, inlineInsets: UIEdgeInsets = .zero, fullScreenChanged: @escaping (Bool) -> Void) {
    loadViewIfNeeded()
    self.fullScreenChanged = fullScreenChanged
    self.short = short
    self.inlineInsets = inlineInsets
    viewport.pager = inMediaPager
    controls.overlayInsets = full ? .zero : inlineInsets
    self.inMediaPager = inMediaPager
    self.tr = tr
    let changed = self.player !== player
    let reactivated = enabled && !self.enabled
    self.enabled = enabled
    if changed {
      unbind()
      picture.video.player = player
      picture.video.videoGravity = .resizeAspect
      MovieAudioMix.apply(to: player)
      observe(player)
      self.startup = startup
      startup?.bind(picture.video) { [weak self] in self?.refreshStatus() }
    }
    if nowPlaying, self.nowPlaying == nil {
      let session = MPNowPlayingSession(players: [player])
      session.automaticallyPublishesNowPlayingInfo = true
      self.nowPlaying = session
    } else if !nowPlaying { clearSession() }

    if !enabled {
      self.startup?.cancel()
      clearStartupPoster()
      cancelInteraction()
      if pip?.isPictureInPictureActive == true { pip?.stopPictureInPicture() }
    }
    // This surface can be presented above SwiftUI's privacy cover.
    viewport.isHidden = !enabled
    if changed || reactivated {
      if enabled, viewport.window != nil { viewport.becomeFirstResponder() }
      relabel()
      refreshStatus()
      setShown(true)
    }
  }

  // Only show the preview before the first frame, never again during a seek.
  func setStartupPoster(_ image: CGImage?) {
    guard enabled, let image, let item = player?.currentItem else {
      clearStartupPoster()
      return
    }
    guard item !== posterItem else { return }
    clearStartupPoster()
    posterItem = item
    guard !picture.video.isReadyForDisplay else { return }
    let poster = UIImageView(frame: feedback.bounds)
    poster.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    poster.contentMode = .scaleAspectFit
    poster.image = UIImage(cgImage: image)
    feedback.insertSubview(poster, at: 0)
    startupPoster = poster
    posterObservation = picture.video.publisher(for: \.isReadyForDisplay)
      .first(where: { $0 }).receive(on: DispatchQueue.main)
      .sink { [weak self, weak poster] _ in
        guard let self, let poster, self.startupPoster === poster else { return }
        self.clearStartupPoster()
      }
  }

  private func clearStartupPoster() {
    posterObservation = nil
    startupPoster?.removeFromSuperview()
    startupPoster = nil
  }

  private func observe(_ player: AVPlayer) {
    if AVPictureInPictureController.isPictureInPictureSupported() {
      pip = AVPictureInPictureController(playerLayer: picture.video)
      pip?.canStartPictureInPictureAutomaticallyFromInline = attachmentSwipe == nil
      pip?.publisher(for: \.isPictureInPicturePossible).receive(on: DispatchQueue.main)
        .sink { [weak self, weak player] available in
          guard let self, let player, self.player === player else { return }
          self.controls.pip.isHidden = !available
          self.controls.setNeedsLayout()
        }.store(in: &subscriptions)
    }
    player.publisher(for: \.currentItem).receive(on: DispatchQueue.main)
      .sink { [weak self, weak player] item in
        guard let self, let player, self.player === player, player.currentItem === item else { return }
        if item == nil || self.posterItem !== item { self.clearStartupPoster() }
        self.cancelInteraction()
        self.loadTracks(item)
        let zoom = self.viewport.zoom
        zoom.resetZoom()
        self.attachmentSize = item?.publisher(for: \.presentationSize)
          .receive(on: DispatchQueue.main)
          .sink { [weak zoom] size in zoom?.mediaSize = size }
        // A paused item can become seekable without a rate or playhead change.
        self.itemStatus = item?.publisher(for: \.status, options: [.new])
          .receive(on: DispatchQueue.main)
          .sink { [weak self, weak player, weak item] _ in
            guard let self, let player, let item, self.player === player, player.currentItem === item else { return }
            self.refreshStatus()
          }
        self.refreshStatus()
      }.store(in: &subscriptions)
    player.publisher(for: \.timeControlStatus).combineLatest(player.publisher(for: \.rate))
      .receive(on: DispatchQueue.main)
      .sink { [weak self, weak player] _ in
        guard let self, let player, self.player === player else { return }
        self.refreshStatus()
        if !self.playing && self.restoreRate == nil { self.setShown(true) }
        else { self.scheduleHide() }
      }.store(in: &subscriptions)
    NotificationCenter.default.publisher(for: UIAccessibility.voiceOverStatusDidChangeNotification)
      .sink { [weak self] _ in self?.setShown(true) }.store(in: &subscriptions)
    timeToken = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 4), queue: .main) { [weak self, weak player] _ in
      MainActor.assumeIsolated {
        guard let self, let player, self.player === player, self.shown && self.enabled else { return }
        self.updateTime()
      }
    }
  }

  private func clearSession() {
    nowPlaying?.automaticallyPublishesNowPlayingInfo = false
    nowPlaying?.nowPlayingInfoCenter.nowPlayingInfo = nil
    nowPlaying = nil
  }

  private func unbind() {
    startup?.cancel()
    startup = nil
    clearStartupPoster()
    posterItem = nil
    subscriptions.removeAll()
    itemStatus = nil
    attachmentSize = nil
    cancelInteraction()
    trackJob?.cancel()
    trackJob = nil
    controls.tracks.menu = nil
    controls.tracks.isHidden = true
    feedback.spinner.stopAnimating()
    if let timeToken { player?.removeTimeObserver(timeToken) }
    timeToken = nil
    clearSession()
    if pip?.isPictureInPictureActive == true { pip?.stopPictureInPicture() }
    pip = nil
    controls.pip.isHidden = true
    picture.video.player = nil
    speed = 0
  }

  private func cancelInteraction() {
    seekID &+= 1
    scrub = nil
    target = nil
    panStart = nil
    viewport.transform = .identity
    jumpFeedback = nil
    endHold()
    hideJob?.cancel()
    feedbackJob?.cancel()
    feedback.hide()
  }

  func stop() {
    enabled = false
    unbind()
    overlay = nil
    viewport.isHidden = true
    if let screen {
      self.screen = nil
      switching = false
      screen.cancelTransition()
      screen.dismiss(animated: false)
      fullScreenChanged?(false)
    }
    fullScreenChanged = nil
  }

  private func moveStage(to owner: UIViewController, frame: CGRect? = nil) {
    if stage.parent != nil {
      stage.willMove(toParent: nil)
      viewport.removeFromSuperview()
      stage.removeFromParent()
    }
    owner.addChild(stage)
    viewport.frame = frame ?? owner.view.bounds
    viewport.autoresizingMask = frame == nil ? [.flexibleWidth, .flexibleHeight] : []
    owner.view.addSubview(viewport)
    stage.didMove(toParent: owner)
  }

  @objc private func toggleScreen() {
    guard !switching, enabled, player != nil, scrub == nil else { return }
    if let screen {
      guard screen.transitionCoordinator == nil else { return }
      beginSwitch()
      resizeStage(in: screen, entering: false)
    } else {
      guard view.window != nil, presentedViewController == nil, !isBeingDismissed,
            transitionCoordinator == nil, pip?.isPictureInPictureActive != true else { return }
      let destination = MovieScreen(hinge: viewport.hinge)
      destination.modalPresentationStyle = .overFullScreen
      destination.modalPresentationCapturesStatusBarAppearance = true
      beginSwitch()
      screen = destination
      fullScreenChanged?(true)
      present(destination, animated: false) { [weak self, weak destination] in
        guard let self, let destination, self.screen === destination else { return }
        guard let window = self.view.window, destination.view.window === window else {
          destination.dismiss(animated: false)
          self.finishSwitch(fullscreen: false)
          return
        }
        UIView.performWithoutAnimation {
          let origin = self.viewport.convert(self.viewport.bounds, to: destination.view)
          self.moveStage(to: destination, frame: origin)
          self.relabel()
          self.viewport.layoutIfNeeded()
        }
        self.resizeStage(in: destination, entering: true)
      }
      if destination.presentingViewController == nil, screen === destination {
        finishSwitch(fullscreen: false)
      }
    }
  }

  private func beginSwitch() {
    switching = true
    hideJob?.cancel()
    viewport.isUserInteractionEnabled = false
  }

  private func resizeStage(in host: MovieScreen, entering: Bool) {
    viewport.autoresizingMask = []
    host.align(entering: entering) {
      [weak self, weak host] coordinator in
      guard let self, let host, self.screen === host else { return }
      // Only the backdrop fades. The live layer stays opaque and moves with UIKit's rotation.
      let resize = {
        host.view.backgroundColor = entering ? .black : .clear
        self.viewport.frame = entering ? host.view.bounds : self.view.convert(self.view.bounds, to: host.view)
        self.viewport.layoutIfNeeded()
      }
      let finish = { [weak self, weak host] in
        guard let self, let host, self.screen === host, self.switching else { return }
        if entering {
          self.viewport.frame = host.view.bounds
          self.viewport.autoresizingMask = [.flexibleWidth, .flexibleHeight]
          self.finishSwitch(fullscreen: true)
        } else {
          // Restore the live image before removing the now transparent host.
          UIView.performWithoutAnimation { self.moveStage(to: self) }
          host.dismiss(animated: false) { [weak self, weak host] in
            guard let self, let host, self.screen === host else { return }
            self.finishSwitch(fullscreen: false)
          }
        }
      }
      if let coordinator, coordinator.animate(alongsideTransition: { _ in resize() },
                                              completion: { _ in finish() }) { return }
      UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.28,
                     delay: 0, options: [.beginFromCurrentState, .curveEaseInOut],
                     animations: resize, completion: { _ in finish() })
    }
  }

  private func finishSwitch(fullscreen: Bool) {
    if !fullscreen {
      screen = nil
      fullScreenChanged?(false)
      relabel()
    }
    switching = false
    viewport.isUserInteractionEnabled = true
    if enabled { setShown(true) }
  }

  @objc private func rotate() {
    guard !switching, screen?.transitionCoordinator == nil else { return }
    screen?.rotate()
    scheduleHide()
  }

  @objc private func toggleFit() {
    viewport.zoom.toggleZoom()
    scheduleHide()
  }

  @objc private func togglePiP() {
    if pip?.isPictureInPictureActive == true { pip?.stopPictureInPicture() }
    else if pip?.isPictureInPicturePossible == true { pip?.startPictureInPicture() }
    scheduleHide()
  }

  private func relabel() {
    viewport.fullscreen = full
    controls.overlayInsets = full ? .zero : inlineInsets
    let filled = viewport.zoom.magnified
    controls.configure(full: full, filled: filled, tr: tr)
    controls.play.accessibilityCustomActions = [
      UIAccessibilityCustomAction(name: tr("后退 10 秒")) { [weak self] _ in self?.jump(-1); return true },
      UIAccessibilityCustomAction(name: tr("前进 10 秒")) { [weak self] _ in self?.jump(1); return true }
    ]
  }

  // MARK: - Playback and feedback

  private func refreshStatus() {
    guard let player else { return }
    controls.updatePlay(playing)
    controls.updateVolume(Double(player.volume), muted: player.isMuted)
    if startup?.pending == true || player.timeControlStatus == .waitingToPlayAtSpecifiedRate { feedback.spinner.startAnimating() }
    else { feedback.spinner.stopAnimating() }
    if speed != player.defaultRate {
      speed = player.defaultRate
      let title = Self.rateText(speed)
      controls.speed.configuration?.title = title
      controls.speed.accessibilityValue = title
      let rates: [Float] = [0.5, 0.75, 1, 1.25, 1.5, 1.75, 2]
      controls.speed.menu = UIMenu(title: tr("播放速度"), children: rates.map { rate in
        UIAction(title: Self.rateText(rate), state: rate == speed ? .on : .off) { [weak self] _ in
          guard let self, self.enabled, let player = self.player else { return }
          self.endHold()
          player.defaultRate = rate
          if self.playing && self.startup?.pending != true { player.rate = rate }
          self.refreshStatus()
          self.setShown(true)
        }
      })
    }
    updateTime()
  }

  private static func rateText(_ value: Float) -> String {
    String(format: "%g×", Double(value))
  }

  @objc private func toggle() {
    guard let player, let item = player.currentItem, item.status == .readyToPlay else { return }
    endHold()
    if startup?.pending == true { startup?.cancel() }
    else if playing { player.pause() }
    else {
      if item.duration.seconds.isFinite && player.currentTime() >= item.duration { seek(to: 0) }
      player.play()
    }
    setShown(true)
  }

  @objc private func toggleMute() {
    guard let player else { return }
    let muted = player.isMuted || player.volume == 0
    MovieAudioMix.set(muted ? MovieAudioMix.audible : player.volume, muted: !muted, on: player)
    controls.updateVolume(Double(player.volume), muted: player.isMuted)
    toast(controls.volume.accessibilityValue ?? "")
    scheduleHide()
  }

  private func changeVolume(_ fraction: Double) {
    guard enabled, let player else { return }
    let volume = Float(min(1, max(0, fraction)))
    MovieAudioMix.set(volume, muted: volume == 0, on: player)
    controls.updateVolume(Double(volume), muted: player.isMuted)
    toast(tr("音量 {percent}%").replacingOccurrences(of: "{percent}", with: String(Int((volume * 100).rounded()))))
  }

  private func setShown(_ visible: Bool) {
    shown = visible || controls.separated || UIAccessibility.isVoiceOverRunning
    if shown { updateTime() }
    controls.isUserInteractionEnabled = shown
    controls.accessibilityElementsHidden = !shown
    UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.18, delay: 0,
                   options: [.beginFromCurrentState, .allowUserInteraction]) {
      self.controls.alpha = self.shown ? 1 : 0
    }
    scheduleHide()
  }

  private func scheduleHide() {
    hideJob?.cancel()
    guard enabled, shown, playing, !controls.separated, !UIAccessibility.isVoiceOverRunning,
          scrub == nil, panStart == nil, !controls.volume.dragging else { return }
    hideJob = Task { [weak self] in
      do { try await Task.sleep(for: .milliseconds(3500)) } catch { return }
      self?.setShown(false)
    }
  }

  private func toast(_ value: String, action: MovieFeedback.Action? = nil, sticky: Bool = false,
                     atTop: Bool = false, skipping: Bool = false) {
    if !skipping { jumpFeedback = nil }
    feedbackJob?.cancel()
    feedback.show(value, action: action, atTop: atTop)
    guard !sticky else { return }
    feedbackJob = Task { [weak self] in
      do { try await Task.sleep(for: .milliseconds(750)) } catch { return }
      self?.feedback.hide(animated: true)
    }
  }

  // MARK: - Timeline

  private static func seconds(_ raw: NSValue) -> ClosedRange<Double>? {
    let range = raw.timeRangeValue
    let start = range.start.seconds, end = range.end.seconds
    return start.isFinite && end.isFinite && end > start ? start...end : nil
  }

  private var window: MovieTimeline? {
    guard let player, let item = player.currentItem else { return nil }
    return MovieTimeline(now: player.currentTime().seconds, duration: item.duration.seconds,
                         seekable: item.seekableTimeRanges.compactMap { Self.seconds($0) })
  }

  private static func timeText(_ seconds: Double) -> String {
    guard seconds.isFinite && abs(seconds) < Double(Int32.max) else { return "--:--" }
    let n = Int(abs(seconds))
    let text = n >= 3600
      ? String(format: "%d:%02d:%02d", n / 3600, n / 60 % 60, n % 60)
      : String(format: "%02d:%02d", n / 60, n % 60)
    return seconds < -1 ? "−" + text : text
  }

  private func updateTime() {
    guard let player, let item = player.currentItem else { return }
    let ready = item.status == .readyToPlay
    let time = target ?? player.currentTime().seconds
    guard ready, let span = scrub ?? window else {
      controls.backward.isEnabled = false
      controls.forward.isEnabled = false
      controls.timeline.isHidden = true
      controls.clock.text = nil
      controls.length.text = nil
      controls.showLive(ready && item.duration.isIndefinite, canReturn: false)
      controls.speed.isEnabled = false
      return
    }
    controls.speed.isEnabled = !span.live
    controls.backward.isEnabled = time > span.bounds.lowerBound
    controls.forward.isEnabled = time < span.bounds.upperBound
    controls.timeline.isHidden = false
    let end = span.bounds.upperBound
    let position = Self.timeText(span.live ? time - end : time)
    let duration = Self.timeText(end)
    if controls.clock.text != position { controls.clock.text = position }
    if controls.length.text != duration { controls.length.text = duration }
    controls.showLive(span.live, canReturn: time + 3 < end)
    let description = span.live ? position : position + " / " + duration
    if controls.timeline.accessibilityValue != description { controls.timeline.accessibilityValue = description }
    controls.timeline.value = span.fraction(time)
    controls.timeline.buffered = item.loadedTimeRanges.compactMap { raw in
      guard let range = Self.seconds(raw) else { return nil }
      return span.fraction(range.lowerBound)...span.fraction(range.upperBound)
    }
  }

  private func dragTime(_ state: UIGestureRecognizer.State, _ fraction: Double) {
    guard enabled else { return }
    if state == .began { beginScrub() }
    guard let scrub else { return }
    preview(scrub.time(fraction))
    if state != .began && state != .changed { finishScrub(commit: state == .ended) }
  }

  private func beginScrub() {
    endHold()
    hideJob?.cancel()
    scrub = window
    seekID &+= 1
    target = nil
  }

  private func preview(_ time: Double) {
    guard let scrub else { return }
    target = scrub.clamped(time)
    let end = scrub.bounds.upperBound
    let text = scrub.live ? Self.timeText(time - end) : Self.timeText(time) + " / " + Self.timeText(end)
    toast(text, sticky: true)
    updateTime()
  }

  private func finishScrub(commit: Bool) {
    guard scrub != nil else { return }
    let destination = target
    scrub = nil
    target = nil
    feedback.hide()
    if commit, let destination { seek(to: destination) }
    else { updateTime() }
    scheduleHide()
  }

  @objc private func goLive() {
    if let span = window, span.live { seek(to: span.bounds.upperBound) }
  }

  private func jump(_ step: Int) {
    guard let player, let span = window else { return }
    let time = target ?? player.currentTime().seconds
    let next = span.clamped(time + Double(step * 10))
    guard time.isFinite, time != next else { return }
    seek(to: next)
    let now = ProcessInfo.processInfo.systemUptime
    let previous = jumpFeedback.flatMap { now - $0.time < 0.75 && $0.seconds.signum() == step ? $0.seconds : nil } ?? 0
    let seconds = previous + step * 10
    jumpFeedback = (now, seconds)
    if previous == 0 {
      toast(step > 0 ? tr("前进 10 秒") : tr("后退 10 秒"), action: step > 0 ? .forward : .backward, skipping: true)
    } else {
      toast((seconds > 0 ? "+" : "−") + String(abs(seconds)) + "s", skipping: true)
    }
  }

  /// Commit once on touch-up. Keep the user's chosen position on screen while
  /// the player completes the seek. An older completion cannot undo a new drag.
  private func seek(to seconds: Double) {
    guard enabled, let player, let span = window else { return }
    startup?.cancel()
    let next = span.clamped(seconds)
    target = next
    seekID &+= 1
    let currentID = seekID
    updateTime()
    let tolerance = span.live ? CMTime(seconds: 0.5, preferredTimescale: 600) : CMTime.zero
    player.seek(to: CMTime(seconds: next, preferredTimescale: 600),
                toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] _ in
      Task { @MainActor in
        guard let self, currentID == self.seekID else { return }
        self.target = nil
        self.updateTime()
      }
    }
    scheduleHide()
  }

  // MARK: - Picture gestures

  func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
    enabled && touch.view === viewport.zoom && !switching
  }

  func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
    let zoom = viewport.zoom
    if zoom.isZooming || zoom.isZoomBouncing { return false }
    if gestureRecognizer is UILongPressGestureRecognizer && zoom.magnified { return false }
    guard gestureRecognizer === pan else { return true }
    guard !zoom.magnified, pan.numberOfTouches == 1 else { return false }
    let velocity = pan.velocity(in: zoom)
    horizontal = abs(velocity.x) > abs(velocity.y)
    let point = pan.location(in: zoom)
    let translation = pan.translation(in: zoom)
    let start = CGPoint(x: point.x - translation.x, y: point.y - translation.y)
    turningPage = false
    if horizontal {
      let region: MovieTimeline.PanRegion = attachmentSwipe != nil
        ? .attachment(insidePicture: picture.frame.contains(start))
        : (inMediaPager ? .gallery : .standalone)
      switch MovieTimeline.horizontalPan(startX: start.x, width: zoom.bounds.width, fullscreen: full, region: region) {
      case .page:
        turningPage = true
        return abs(velocity.x) > 2 * abs(velocity.y)
      case .seek: return player?.currentItem?.status == .readyToPlay && window != nil
      case nil: return false
      }
    }
    adjustingVolume = start.x > zoom.bounds.width * 0.67
    return adjustingVolume ? (full || !short) : full && velocity.y > 0
  }

  @objc private func reveal() { setShown(!shown) }

  @objc private func doubleTap(_ sender: UITapGestureRecognizer) {
    endHold()
    if viewport.zoom.magnified {
      viewport.zoom.toggleZoom()
      return
    }
    let step = MovieOverlayLayout.skipDirection(at: sender.location(in: viewport.zoom).x, in: viewport.zoom.bounds,
                                                gap: feedback.bookLayout?.gap)
    if step != 0 { jump(step) }
    else {
      guard player?.currentItem?.status == .readyToPlay else { return }
      let pause = playing
      toggle()
      toast(pause ? tr("暂停") : tr("播放"), action: pause ? .pause : .play)
    }
  }

  @objc private func holdSpeed(_ sender: UILongPressGestureRecognizer) {
    switch sender.state {
    case .began:
      guard let player, let item = player.currentItem, item.status == .readyToPlay,
            item.duration.seconds.isFinite, item.duration > player.currentTime(), restoreRate == nil else { return }
      restoreRate = playing ? player.rate : 0
      startup?.cancel()
      player.rate = 2
      toast("2×", sticky: true, atTop: true)
    case .ended, .cancelled, .failed: endHold()
    default: break
    }
  }

  private func endHold() {
    guard let rate = restoreRate else { return }
    restoreRate = nil
    feedback.hide()
    guard let player, player.rate == 2, playing else { return }
    if rate == 0 { player.pause() } else { player.rate = rate }
  }

  @objc private func swipe() {
    guard let player else { return }
    let delta = pan.translation(in: screen?.view ?? viewport.zoom)
    if turningPage {
      if pan.state == .ended, abs(delta.x) > 55, abs(delta.x) > 2 * abs(delta.y) {
        attachmentSwipe?(delta.x)
      }
      return
    }
    if pan.state == .began {
      panStart = (target ?? player.currentTime().seconds, controls.volume.value)
      if horizontal { beginScrub() }
      hideJob?.cancel()
    }
    guard let origin = panStart else { return }
    let finished = pan.state != .began && pan.state != .changed
    if horizontal {
      if let span = scrub {
        preview(span.panTarget(from: origin.time, translation: delta.x, width: viewport.zoom.bounds.width))
        if finished { finishScrub(commit: pan.state == .ended) }
      }
    } else if adjustingVolume && (full || !short) {
      changeVolume(origin.volume - delta.y / max(100, min(300, viewport.zoom.bounds.height * 0.65)))
    } else if full {
      if finished {
        // A transformed view cannot safely be assigned a frame during the
        // rotation handoff. Restore its model geometry before resizing.
        let commit = pan.state == .ended && delta.y > 70
        UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.16,
                       delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
          self.viewport.transform = .identity
        }
        if commit { toggleScreen() }
      } else if !UIAccessibility.isReduceMotionEnabled && !controls.separated {
        let progress = min(1, max(0, delta.y / max(1, viewport.bounds.height * 0.4)))
        let scale = 1 - progress * 0.18
        viewport.transform = CGAffineTransform(translationX: 0, y: progress * 72).scaledBy(x: scale, y: scale)
      }
    }
    if finished { panStart = nil; scheduleHide() }
  }

  // Native subtitle rendering remains on AVPlayerLayer. Populate the menu
  // asynchronously and ignore results belonging to a previous item.
  private func loadTracks(_ item: AVPlayerItem?) {
    trackJob?.cancel()
    controls.tracks.isHidden = true
    controls.tracks.menu = nil
    controls.setNeedsLayout()
    guard let item else { return }
    trackJob = Task { [weak self, weak item] in
      guard let item else { return }
      var groups: [(String, AVMediaSelectionGroup)] = []
      for kind in [AVMediaCharacteristic.audible, .legible] {
        if let group = try? await item.asset.loadMediaSelectionGroup(for: kind),
           group.options.count > (kind == .audible ? 1 : 0) {
          groups.append((kind == .audible ? "音轨" : "字幕", group))
        }
        if Task.isCancelled { return }
      }
      guard let self, item === self.player?.currentItem, !groups.isEmpty else { return }
      self.controls.tracks.menu = UIMenu(children: groups.map { title, group in
        var options = group.options.map(Optional.some)
        if group.allowsEmptySelection { options.insert(nil, at: 0) }
        let selected = item.currentMediaSelection.selectedMediaOption(in: group)
        return UIMenu(title: self.tr(title), options: [.displayInline, .singleSelection],
                      children: options.map { option in
          UIAction(title: option?.displayName ?? self.tr("关闭"), state: option == selected ? .on : .off) {
            [weak self, weak item] _ in
            guard let self, let item, self.player?.currentItem === item else { return }
            item.select(option, in: group)
            self.setShown(true)
          }
        })
      })
      self.controls.tracks.isHidden = false
      self.controls.setNeedsLayout()
    }
  }
}
