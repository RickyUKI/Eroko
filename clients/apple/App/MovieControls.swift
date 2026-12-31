#if os(iOS)
import AVKit
import ParkCore
import UIKit

/// Both rails use the whole 44-point strip. Starting away from the thumb
/// seeks directly, even inside a scrolling article or a short-video feed.
@MainActor final class MovieRail: UIControl, UIGestureRecognizerDelegate {
  var value: Double = 0 { didSet { if oldValue != value { setNeedsDisplay() } } }
  var buffered: [ClosedRange<Double>] = [] { didSet { if oldValue != buffered { setNeedsDisplay() } } }
  var adjust: ((Int) -> Void)?
  var change: ((UIGestureRecognizer.State, Double) -> Void)?
  private(set) var dragging = false
  private let timeline: Bool
  // Coordinates are relative to the start of the drawn rail, inside the
  // nine-point thumb inset. Keep a single, adjustable accessibility element.
  var gap: ClosedRange<CGFloat>? {
    didSet { if gap != oldValue { setNeedsDisplay() } }
  }
  private var scale: MovieRailScale { MovieRailScale(width: bounds.width - 18, gap: gap) }

  init(timeline: Bool) {
    self.timeline = timeline
    super.init(frame: .zero)
    // Redraw the thumb at its original diameter when rotation changes the rail width.
    contentMode = .redraw
    isOpaque = false
    isAccessibilityElement = true
    accessibilityTraits = .adjustable
    accessibilityIdentifier = timeline ? "movie.timeline" : "movie.volume"
    let touch = UILongPressGestureRecognizer(target: self, action: #selector(track))
    touch.minimumPressDuration = 0
    touch.allowableMovement = .greatestFiniteMagnitude
    touch.delegate = self
    addGestureRecognizer(touch)
  }

  required init?(coder: NSCoder) { fatalError() }
  override func accessibilityIncrement() { adjust?(1) }
  override func accessibilityDecrement() { adjust?(-1) }

  override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
    if let gap, gap.contains(point.x - 9) { return false }
    return super.point(inside: point, with: event)
  }

  func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                         shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
    other is UIPanGestureRecognizer && other.view is UIScrollView
  }

  @objc private func track(_ sender: UILongPressGestureRecognizer) {
    dragging = sender.state == .began || sender.state == .changed
    change?(sender.state, scale.fraction(at: sender.location(in: self).x - 9))
    setNeedsDisplay()
  }

  override func draw(_ rect: CGRect) {
    let rail = scale
    let thickness: CGFloat = dragging ? 8 : (timeline ? 5 : 4)
    func segment(_ start: CGFloat, _ end: CGFloat) {
      guard end > start else { return }
      let area = CGRect(x: 9 + start, y: bounds.midY - thickness / 2, width: end - start, height: thickness)
      UIBezierPath(roundedRect: area, cornerRadius: thickness / 2).fill()
    }
    func line(_ start: Double, _ end: Double, _ color: UIColor) {
      let x1 = rail.position(start), x2 = rail.position(end)
      color.setFill()
      if let gap = rail.gap {
        segment(x1, min(x2, gap.lowerBound))
        segment(max(x1, gap.upperBound), x2)
      } else {
        segment(x1, x2)
      }
    }
    line(0, 1, .white.withAlphaComponent(0.23))
    for range in buffered { line(range.lowerBound, range.upperBound, .white.withAlphaComponent(0.35)) }
    line(0, value, timeline ? MovieControls.accent : .white)
    let diameter: CGFloat = dragging ? 18 : (timeline ? 13 : 11)
    UIColor.white.setFill()
    UIBezierPath(ovalIn: CGRect(x: 9 + rail.position(value) - diameter / 2, y: bounds.midY - diameter / 2,
                                width: diameter, height: diameter)).fill()
  }
}

@MainActor final class MovieControls: UIView {
  // A view-backed gradient follows the same UIKit animation as the transport controls.
  private final class ControlShade: UIView {
    override class var layerClass: AnyClass { CAGradientLayer.self }
  }

  static let accent = UIColor(red: 0.70, green: 0.65, blue: 1, alpha: 1)
  let backward = UIButton(type: .system)
  let forward = UIButton(type: .system)
  let play = UIButton(type: .system)
  let mute = UIButton(type: .custom)
  let speed = speedButton()
  let fullscreen = UIButton(type: .system)
  let collapse = UIButton(type: .custom)
  let fit = UIButton(type: .custom)
  let rotate = UIButton(type: .custom)
  let pip = UIButton(type: .custom)
  let tracks = UIButton(type: .custom)
  let live = liveButton()
  let clock = UILabel()
  let length = UILabel()
  let volume = MovieRail(timeline: false)
  let timeline = MovieRail(timeline: true)
  private let route = AVRoutePickerView()
  private let shade = ControlShade()
  private let tools = pill()
  private let audio = pill()
  private let transport = pill()
  private let screenButton = pill()
  private static let collapseDiameter: CGFloat = 44
  private let back = collapseBackground()
  private var tr: (String) -> String = { $0 }
  var overlayInsets: UIEdgeInsets = .zero {
    didSet { if overlayInsets != oldValue { setNeedsLayout() } }
  }
  var onInnerDisplay = false {
    didSet { if onInnerDisplay != oldValue { setNeedsLayout() } }
  }
  var bookLayout: MovieOverlayLayout? {
    didSet { if bookLayout != oldValue { setNeedsLayout() } }
  }
  var separated = false {
    didSet {
      shade.isHidden = separated
      backgroundColor = separated ? .secondarySystemBackground : .clear
      setNeedsLayout()
    }
  }

  private static func liveButton() -> UIButton {
    if #available(iOS 26, *) {
      var style = UIButton.Configuration.glass()
      style.cornerStyle = .capsule
      style.contentInsets = .zero
      style.baseForegroundColor = accent
      return UIButton(configuration: style)
    }
    let button = UIButton(type: .custom)
    button.setTitleColor(accent, for: .normal)
    return button
  }

  // Keep the menu source and its capsule on the same control. A separate
  // glass parent can lose its corners when the menu animates back into it.
  private static func speedButton() -> UIButton {
    var style: UIButton.Configuration
    if #available(iOS 26, *) {
      style = .glass()
    } else {
      style = .plain()
      style.background.visualEffect = UIBlurEffect(style: .systemThinMaterialDark)
    }
    style.cornerStyle = .capsule
    style.contentInsets = .zero
    style.baseForegroundColor = .white
    style.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
      var result = attributes
      result.font = .monospacedDigitSystemFont(ofSize: 15, weight: .semibold)
      return result
    }
    let button = UIButton(configuration: style)
    button.showsMenuAsPrimaryAction = true
    return button
  }

  static func pill() -> UIVisualEffectView {
    let effect: UIVisualEffect
    if #available(iOS 26, *) {
      effect = UIGlassEffect(style: .regular)
    } else {
      effect = UIBlurEffect(style: .systemThinMaterialDark)
    }
    let view = UIVisualEffectView(effect: effect)
    view.clipsToBounds = true
    if #available(iOS 26, *) {
      view.cornerConfiguration = .capsule()
    } else {
      view.layer.cornerRadius = 22
    }
    return view
  }

  private static func collapseBackground() -> UIVisualEffectView {
    let view = pill()
    view.layer.cornerCurve = .circular
    // Keep the circle legible where the picture meets a black letterbox.
    view.layer.borderWidth = 0.5
    view.layer.borderColor = UIColor.white.withAlphaComponent(0.24).cgColor
    return view
  }

  override init(frame: CGRect) {
    super.init(frame: frame)
    overrideUserInterfaceStyle = .dark
    semanticContentAttribute = .playback
    shade.isUserInteractionEnabled = false
    (shade.layer as! CAGradientLayer).colors = [UIColor.clear.cgColor, UIColor.black.withAlphaComponent(0.78).cgColor]
    addSubview(shade)
    for child in [tools, back, timeline, transport, audio, speed, screenButton, clock, length, live] {
      addSubview(child)
    }
    for child in [tracks, rotate, fit, pip, route] { tools.contentView.addSubview(child) }
    for child in [backward, play, forward] { transport.contentView.addSubview(child) }
    screenButton.contentView.addSubview(fullscreen)
    for child in [mute, volume] { audio.contentView.addSubview(child) }
    back.contentView.addSubview(collapse)
    route.prioritizesVideoDevices = true
    route.tintColor = .white
    route.activeTintColor = Self.accent
    tracks.isHidden = true
    pip.isHidden = true
    live.isHidden = true
    for (id, button) in [("play", play), ("backward", backward), ("forward", forward), ("mute", mute), ("speed", speed), ("fullscreen", fullscreen),
                         ("fit", fit), ("rotate", rotate), ("collapse", collapse), ("pip", pip),
                         ("tracks", tracks), ("live", live)] {
      button.accessibilityIdentifier = "movie." + id
      button.tintColor = .white
      button.titleLabel?.font = .monospacedDigitSystemFont(ofSize: 15, weight: .semibold)
      button.titleLabel?.adjustsFontSizeToFitWidth = true
    }
    for label in [clock, length] {
      label.textColor = .white
      label.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
      label.layer.shadowOpacity = 0.55
      label.layer.shadowOffset = CGSize(width: 0, height: 1)
      label.layer.shadowRadius = 3
    }
    length.textAlignment = .right
    tracks.showsMenuAsPrimaryAction = true
  }

  required init?(coder: NSCoder) { fatalError() }

  func configure(full: Bool, filled: Bool, tr: @escaping (String) -> String) {
    self.tr = tr
    back.isHidden = !full
    setIcon(collapse, "chevron.backward", "退出全屏")
    setIcon(rotate, "rotate.right", "切换横竖屏")
    setIcon(pip, "pip.enter", "画中画")
    setIcon(tracks, "captions.bubble", "音轨", size: 19)
    tracks.accessibilityLabel = tr("音轨") + " · " + tr("字幕")
    setIcon(fit, filled ? "rectangle.center.inset.filled" : "aspectratio",
            filled ? "适应屏幕" : "铺满屏幕", size: 19)
    let exitSymbol: String
    if #available(iOS 18, *) { exitSymbol = "arrow.down.right.and.arrow.up.left.rectangle" }
    else { exitSymbol = "arrow.down.right.and.arrow.up.left" }
    setIcon(fullscreen, full ? exitSymbol : "viewfinder.rectangular",
            full ? "退出全屏" : "全屏", size: 19)
    backward.setImage(UIImage(systemName: "gobackward.10"), for: .normal)
    forward.setImage(UIImage(systemName: "goforward.10"), for: .normal)
    backward.accessibilityLabel = tr("后退 10 秒")
    forward.accessibilityLabel = tr("前进 10 秒")
    speed.accessibilityLabel = tr("播放速度")
    volume.accessibilityLabel = tr("音量")
    timeline.accessibilityLabel = tr("播放进度")
    setNeedsLayout()
  }

  func updatePlay(_ playing: Bool) {
    play.setImage(UIImage(systemName: playing ? "pause.fill" : "play.fill"), for: .normal)
    play.accessibilityLabel = tr(playing ? "暂停" : "播放")
  }

  func updateVolume(_ level: Double, muted: Bool) {
    let quiet = muted || level == 0
    let wave = level < 0.33 ? 1 : level < 0.67 ? 2 : 3
    setIcon(mute, quiet ? "speaker.slash.fill" : "speaker.wave.\(wave).fill", quiet ? "取消静音" : "静音", size: 18)
    volume.value = quiet ? 0 : level
    volume.accessibilityValue = "\(Int((volume.value * 100).rounded()))%"
  }

  func showLive(_ active: Bool, canReturn: Bool) {
    live.isHidden = !active
    live.isUserInteractionEnabled = canReturn
    live.isEnabled = canReturn
    let title = canReturn ? tr("返回直播") : "● " + tr("直播")
    if active, live.currentTitle != title {
      if live.configuration != nil { live.configuration?.title = title }
      else { live.setTitle(title, for: .normal) }
    }
    length.isHidden = active
  }

  private func setIcon(_ button: UIButton, _ name: String, _ title: String, size: CGFloat = 18) {
    let config = UIImage.SymbolConfiguration(pointSize: size, weight: .semibold)
    let image = UIImage(systemName: name, withConfiguration: config)
    if button.configuration != nil { button.configuration?.image = image }
    else { button.setImage(image, for: .normal) }
    button.accessibilityLabel = tr(title)
  }

  // Decorative glass and empty space should behave exactly like the video.
  override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
    let hit = super.hitTest(point, with: event)
    var candidate = hit
    while let child = candidate, child !== self {
      if child is UIControl || child === route { return hit }
      candidate = child.superview
    }
    return nil
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    let visible = bookLayout?.area ?? bounds.inset(by: safeAreaInsets)
    let safe = separated ? visible : visible.inset(by: overlayInsets)
    let gap = bookLayout?.gap
    let pad: CGFloat = safe.width < 270 ? 4 : safe.width < 360 ? 14 : 22
    let width = gap == nil ? min(830, max(0, safe.width - 2 * pad)) : safe.width - 2 * pad
    let left = safe.midX - width / 2
    let right = left + width
    let compact = safe.height < 245
    let top = safe.minY + (compact ? 4 : 10)
    let row = safe.maxY - (compact ? 49 : 56)
    let trackY = row - (compact ? 44 : 46)
    shade.frame = CGRect(x: 0, y: max(0, row - 116), width: bounds.width, height: bounds.maxY - row + 116)
    // iPhone Duo's inner display only rotates with the device.
    rotate.isHidden = back.isHidden || onInnerDisplay
    let buttons = [tracks, rotate, fit, pip, route].filter { !$0.isHidden }
    let toolWidth = CGFloat(buttons.count) * 44 + 8
    tools.frame = CGRect(x: safe.maxX - pad - toolWidth, y: top, width: toolWidth, height: 44)
    for (i, button) in buttons.enumerated() {
      button.frame = CGRect(x: 4 + CGFloat(i) * 44, y: 0, width: 44, height: 44)
    }
    back.frame = CGRect(x: safe.minX + pad, y: top,
                        width: Self.collapseDiameter, height: Self.collapseDiameter)
    collapse.frame = back.bounds
    timeline.gap = gap.map { ($0.minX - left)...($0.maxX - left) }
    if separated {
      layoutPanel(in: safe, top: top + 44, width: min(width, 560))
      return
    }
    let labelY = trackY - 21
    let durationX = gap?.maxX ?? safe.midX
    clock.frame = CGRect(x: left, y: labelY, width: gap.map { $0.minX - left } ?? width * 0.48, height: 20)
    length.frame = CGRect(x: durationX, y: labelY, width: right - durationX, height: 20)
    live.frame = CGRect(x: right - min(132, width / 2), y: trackY - 44, width: min(132, width / 2), height: 44)
    live.contentHorizontalAlignment = live.configuration == nil ? .right : .center
    timeline.frame = CGRect(x: left - 9, y: trackY, width: width + 18, height: 44)
    layoutTransport(in: CGRect(x: left, y: row, width: width >= 510 ? 156 : 44, height: 44))
    // Keep transport on the left and volume, speed and fullscreen together
    // on the right. Flattening the display restores the original positions.
    layoutAccessories(row: row, start: gap?.maxX ?? transport.frame.maxX,
                      end: right, compact: gap.map { right - $0.maxX < 320 } ?? (width < 320))
  }

  // Use one glass surface with three independent targets. In narrow windows
  // the same surface shrinks to a circle and leaves space for the volume rail.
  private func layoutTransport(in frame: CGRect) {
    let expanded = frame.height > 44
    let solo = frame.width == frame.height
    if transport.bounds.size != frame.size {
      let skip = UIImage.SymbolConfiguration(pointSize: expanded ? 21 : 18, weight: .medium)
      let main = UIImage.SymbolConfiguration(pointSize: expanded ? 25 : 20, weight: .semibold)
      backward.setPreferredSymbolConfiguration(skip, forImageIn: .normal)
      forward.setPreferredSymbolConfiguration(skip, forImageIn: .normal)
      play.setPreferredSymbolConfiguration(main, forImageIn: .normal)
      if #unavailable(iOS 26) { transport.layer.cornerRadius = frame.height / 2 }
    }
    transport.frame = frame
    backward.isHidden = solo
    forward.isHidden = solo
    let third = frame.width / 3
    backward.frame = CGRect(x: 0, y: 0, width: third, height: frame.height)
    play.frame = solo ? transport.bounds : backward.frame.offsetBy(dx: third, dy: 0)
    forward.frame = backward.frame.offsetBy(dx: third * 2, dy: 0)
  }

  // In the second pane the controls stay visible. Bring the timeline and
  // transport buttons together on the lower half in tabletop pose.
  private func layoutPanel(in safe: CGRect, top: CGFloat, width: CGFloat) {
    let mid = safe.midX
    let left = mid - width / 2
    let right = left + width
    let available = safe.maxY - (safe.height < 245 ? 4 : 10) - top
    // Four 44pt rows including the tools. MoviePaneLayout already checked
    // the usable height, including the home indicator, before separating.
    if available < 192 {
      let start = top + max(0, (available - 132) / 2)
      clock.frame = CGRect(x: left, y: start + 12, width: width * 0.48, height: 20)
      length.frame = CGRect(x: mid, y: start + 12, width: width / 2, height: 20)
      let liveWidth = min(132, width / 2)
      live.frame = CGRect(x: right - liveWidth, y: start, width: liveWidth, height: 44)
      timeline.frame = CGRect(x: left - 9, y: start + 44, width: width + 18, height: 44)
      let row = start + 88
      layoutTransport(in: CGRect(x: left, y: row, width: width >= 430 ? 156 : 44, height: 44))
      layoutAccessories(row: row, start: transport.frame.maxX, end: right, compact: true)
      return
    }
    let gap = max(0, min(36, (available - 192) / 4))
    let start = top + (available - 192) / 2 - gap
    clock.frame = CGRect(x: left, y: start + 12, width: width * 0.48, height: 20)
    length.frame = CGRect(x: mid, y: start + 12, width: width / 2, height: 20)
    let liveWidth = min(132, width / 2)
    live.frame = CGRect(x: right - liveWidth, y: start, width: liveWidth, height: 44)
    timeline.frame = CGRect(x: left - 9, y: start + 44, width: width + 18, height: 44)
    let row = start + 88 + gap
    let transportWidth = min(222, width)
    layoutTransport(in: CGRect(x: mid - transportWidth / 2, y: row, width: transportWidth, height: 60))
    let span = min(440, width)
    layoutAccessories(row: row + 60 + gap, start: mid - span / 2, end: mid + span / 2,
                      compact: width < 320, panel: true)
  }

  private func layoutAccessories(row: CGFloat, start: CGFloat, end: CGFloat, compact: Bool, panel: Bool = false) {
    screenButton.frame = CGRect(x: end - 44, y: row, width: 44, height: 44)
    fullscreen.frame = screenButton.bounds
    let span = end - start
    let gap: CGFloat = span < 164 ? 3 : compact ? 6 : 12
    let speedWidth: CGFloat = span < 164 ? 44 : compact ? 58 : 68
    speed.frame = CGRect(x: screenButton.frame.minX - gap - speedWidth, y: row, width: speedWidth, height: 44)
    let audioX = start + (panel ? 0 : gap)
    let available = speed.frame.minX - gap - audioX
    // Never place a shrunken rail underneath a menu. On extremely narrow
    // embedded surfaces move mute above the bottom row.
    let stacked = available < 44
    let audioWidth = min(panel ? 304 : 210, max(44, available))
    let audioOrigin = stacked ? CGPoint(x: start - 44, y: tools.frame.minY) : CGPoint(x: audioX, y: row)
    audio.frame = CGRect(origin: audioOrigin, size: CGSize(width: audioWidth, height: 44))
    audio.isHidden = stacked && (audio.frame.intersects(tools.frame) || (!back.isHidden && audio.frame.intersects(back.frame)))
    mute.frame = CGRect(x: 0, y: 0, width: 44, height: 44)
    volume.frame = CGRect(x: 44, y: 0, width: max(0, audioWidth - 52), height: 44)
    volume.isHidden = volume.bounds.width < 30
  }
}
#endif
