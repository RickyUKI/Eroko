#if os(iOS)
import AVKit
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

  func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                         shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
    other is UIPanGestureRecognizer && other.view is UIScrollView
  }

  @objc private func track(_ sender: UILongPressGestureRecognizer) {
    dragging = sender.state == .began || sender.state == .changed
    let progress = (sender.location(in: self).x - 9) / max(1, bounds.width - 18)
    change?(sender.state, min(1, max(0, progress)))
    setNeedsDisplay()
  }

  override func draw(_ rect: CGRect) {
    let width = max(0, bounds.width - 18)
    let thickness: CGFloat = dragging ? 8 : (timeline ? 5 : 4)
    func line(_ start: Double, _ end: Double, _ color: UIColor) {
      guard end > start else { return }
      let area = CGRect(x: 9 + width * start, y: bounds.midY - thickness / 2,
                        width: width * (end - start), height: thickness)
      color.setFill()
      UIBezierPath(roundedRect: area, cornerRadius: thickness / 2).fill()
    }
    line(0, 1, .white.withAlphaComponent(0.23))
    for range in buffered { line(range.lowerBound, range.upperBound, .white.withAlphaComponent(0.35)) }
    line(0, value, timeline ? MovieControls.accent : .white)
    let diameter: CGFloat = dragging ? 18 : (timeline ? 13 : 11)
    UIColor.white.setFill()
    UIBezierPath(ovalIn: CGRect(x: 9 + value * width - diameter / 2, y: bounds.midY - diameter / 2,
                                width: diameter, height: diameter)).fill()
  }
}

@MainActor final class MovieControls: UIView {
  final class CollapseButton: UIButton {
    var symbolOffset: CGFloat = 0 {
      didSet { if symbolOffset != oldValue { setNeedsLayout() } }
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      // UIButton lays out its image again when the playback controls refresh.
      imageView?.center.y = bounds.midY + symbolOffset
    }
  }

  static let accent = UIColor(red: 0.70, green: 0.65, blue: 1, alpha: 1)
  let backward = transportButton()
  let forward = transportButton()
  let play = transportButton(prominent: true)
  let mute = UIButton(type: .custom)
  let speed = speedButton()
  let fullscreen = transportButton()
  let collapse = CollapseButton(type: .custom)
  let fit = UIButton(type: .custom)
  let rotate = UIButton(type: .custom)
  let pip = UIButton(type: .custom)
  let tracks = UIButton(type: .custom)
  let live = transportButton()
  let clock = UILabel()
  let length = UILabel()
  let volume = MovieRail(timeline: false)
  let timeline = MovieRail(timeline: true)
  private let route = AVRoutePickerView()
  private let shade = CAGradientLayer()
  private let tools = pill()
  private let audio = pill()
  private static let collapseDiameter: CGFloat = 44
  private let back = collapseBackground()
  private var full = false
  private var tr: (String) -> String = { $0 }

  // Only standalone controls need their own surface. The tool and volume
  // groups already share one glass capsule each.
  private static func transportButton(prominent: Bool = false) -> UIButton {
    if #available(iOS 26, *) {
      var style: UIButton.Configuration = prominent ? .prominentGlass() : .glass()
      style.cornerStyle = .capsule
      style.contentInsets = .zero
      style.baseForegroundColor = prominent ? .black : .white
      if prominent { style.baseBackgroundColor = .white }
      return UIButton(configuration: style)
    }
    let button = UIButton(type: .custom)
    if prominent {
      button.backgroundColor = .white
      button.layer.cornerRadius = 22
    }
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

  private static func pill() -> UIVisualEffectView {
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
    shade.colors = [UIColor.clear.cgColor, UIColor.black.withAlphaComponent(0.78).cgColor]
    layer.addSublayer(shade)
    for child in [tools, audio, speed, back, timeline, backward, play, forward, fullscreen, clock, length, live] {
      addSubview(child)
    }
    for child in [tracks, rotate, fit, pip, route] { tools.contentView.addSubview(child) }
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
    play.tintColor = .black
    if live.configuration != nil { live.configuration?.baseForegroundColor = Self.accent }
    else { live.setTitleColor(Self.accent, for: .normal) }
    tracks.showsMenuAsPrimaryAction = true
  }

  required init?(coder: NSCoder) { fatalError() }

  func configure(full: Bool, filled: Bool, tr: @escaping (String) -> String) {
    self.tr = tr
    self.full = full
    back.isHidden = !full
    rotate.isHidden = !full
    setIcon(collapse, "chevron.down", "退出全屏")
    setIcon(rotate, "rotate.right", "切换横竖屏")
    setIcon(pip, "pip.enter", "画中画")
    setIcon(tracks, "captions.bubble", "音轨", size: 19)
    tracks.accessibilityLabel = tr("音轨") + " · " + tr("字幕")
    setIcon(fit, filled ? "rectangle.center.inset.filled" : "aspectratio",
            filled ? "适应屏幕" : "铺满屏幕", size: 19)
    setIcon(fullscreen, full ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
            full ? "退出全屏" : "全屏", size: 21)
    setIcon(backward, "gobackward.10", "后退 10 秒", size: 22)
    setIcon(forward, "goforward.10", "前进 10 秒", size: 22)
    speed.accessibilityLabel = tr("播放速度")
    volume.accessibilityLabel = tr("音量")
    timeline.accessibilityLabel = tr("播放进度")
    setNeedsLayout()
  }

  func updatePlay(_ playing: Bool) {
    setIcon(play, playing ? "pause.fill" : "play.fill", playing ? "暂停" : "播放", size: 19)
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
    let safe = bounds.inset(by: safeAreaInsets)
    let pad: CGFloat = safe.width < 360 ? 14 : 22
    let width = min(830, max(0, safe.width - 2 * pad))
    let left = safe.midX - width / 2
    let right = left + width
    let compact = safe.height < 245
    let top = safe.minY + (compact ? 4 : 10)
    let row = safe.maxY - (compact ? 49 : 56)
    let trackY = row - (compact ? 44 : 46)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    shade.frame = CGRect(x: 0, y: max(0, row - 116), width: bounds.width, height: bounds.maxY - row + 116)
    CATransaction.commit()
    let buttons = [tracks, rotate, fit, pip, route].filter { !$0.isHidden }
    let toolWidth = CGFloat(buttons.count) * 44 + 8
    tools.frame = CGRect(x: safe.maxX - pad - toolWidth, y: top, width: toolWidth, height: 44)
    for (i, button) in buttons.enumerated() {
      button.frame = CGRect(x: 4 + CGFloat(i) * 44, y: 0, width: 44, height: 44)
    }
    back.frame = CGRect(x: safe.minX + pad, y: top,
                        width: Self.collapseDiameter, height: Self.collapseDiameter)
    collapse.frame = back.bounds
    // Lower only the chevron by one physical pixel in landscape.
    collapse.symbolOffset = full && bounds.width > bounds.height ? 1 / max(traitCollection.displayScale, 1) : 0
    let labelY = trackY - (compact ? 6 : 11)
    clock.frame = CGRect(x: left, y: labelY, width: width * 0.48, height: 20)
    length.frame = CGRect(x: safe.midX, y: labelY, width: width / 2, height: 20)
    live.frame = CGRect(x: right - min(132, width / 2), y: trackY - 44, width: min(132, width / 2), height: 44)
    live.contentHorizontalAlignment = live.configuration == nil ? .right : .center
    timeline.frame = CGRect(x: left - 9, y: trackY, width: width + 18, height: 44)
    let wide = width >= 510
    let step: CGFloat = wide ? 54 : 0
    backward.isHidden = !wide
    forward.isHidden = !wide
    backward.frame = CGRect(x: left, y: row, width: 44, height: 44)
    play.frame = CGRect(x: left + step, y: row, width: 44, height: 44)
    forward.frame = CGRect(x: left + 2 * step, y: row, width: 44, height: 44)
    fullscreen.frame = CGRect(x: right - 42, y: row, width: 44, height: 44)
    let gap: CGFloat = width < 320 ? 6 : 12
    let speedWidth: CGFloat = width < 320 ? 58 : 68
    speed.frame = CGRect(x: fullscreen.frame.minX - gap - speedWidth, y: row, width: speedWidth, height: 44)
    let audioX = play.frame.maxX + step + gap
    let audioWidth = min(210, max(44, speed.frame.minX - gap - audioX))
    audio.frame = CGRect(x: audioX, y: row, width: audioWidth, height: 44)
    mute.frame = CGRect(x: 0, y: 0, width: 44, height: 44)
    volume.frame = CGRect(x: 44, y: 0, width: max(0, audioWidth - 52), height: 44)
    volume.isHidden = volume.bounds.width < 30
  }
}
#endif
