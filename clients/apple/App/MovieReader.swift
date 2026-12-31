import AVKit
import Observation
import ParkCore
import SwiftUI
import Combine
import MediaPlayer
#if os(macOS)
import AppKit
#endif

/// Command Center may deliver a queued event after its OS target has been removed.
/// Revoke before removal; validate the same lease again after hopping to the UI actor.
private final class VoiceCommandTicket: @unchecked Sendable {
  private let lock=NSLock()
  private var valid=true
  var live:Bool{lock.lock();defer{lock.unlock()};return valid}
  func revoke(){lock.lock();valid=false;lock.unlock()}
}

@MainActor private final class VoiceRemoteControls {
  static let shared=VoiceRemoteControls()
  static let preferenceChanged = Notification.Name("park.voice.background.preference")
  private weak var owner:MoviePlayback?
  private var ticket:VoiceCommandTicket?
  private var targets:[(MPRemoteCommand,Any)]=[]
  private var label=""
  func owns(_ candidate:MoviePlayback)->Bool{owner === candidate && ticket?.live==true}
  func activate(_ candidate:MoviePlayback,label:String){
    guard let player=candidate.player else{return}
    if owns(candidate){refresh(candidate);return}
    guard player.timeControlStatus != .paused else{return}
    clear()
    let key=VoiceCommandTicket()
    owner=candidate;ticket=key;self.label=label
    let commands=MPRemoteCommandCenter.shared()
    func add(_ command:MPRemoteCommand,play:Bool?){
      let handle=command.addTarget{[weak self,weak candidate] _ in
        guard key.live else{return .commandFailed}
        Task{@MainActor in
          guard key.live,let self,let candidate,self.owns(candidate),let player=candidate.player else{return}
          if play ?? (player.timeControlStatus == .paused){player.play()}
          else{player.pause();candidate.checkpoint()}
          self.refresh(candidate)
        }
        return .success
      }
      targets.append((command,handle))
    }
    add(commands.playCommand,play:true);add(commands.pauseCommand,play:false);add(commands.togglePlayPauseCommand,play:nil)
    refresh(candidate)
  }
  func refresh(_ candidate:MoviePlayback){
    guard owns(candidate),let player=candidate.player else{return}
    // Deliberately no author, work title, cover, URL, track identifier or protocol headers on the lock screen.
    MPNowPlayingInfoCenter.default().nowPlayingInfo=[MPMediaItemPropertyTitle:label,MPNowPlayingInfoPropertyPlaybackRate:NSNumber(value:player.rate)]
    #if os(macOS)
    MPNowPlayingInfoCenter.default().playbackState=player.timeControlStatus == .paused ? .paused:.playing
    #endif
  }
  func end(_ candidate:MoviePlayback){if owner === candidate {clear()}}
  private func clear(){
    ticket?.revoke();ticket=nil
    for (command,token) in targets{command.removeTarget(token)}
    targets=[];label=""
    if owner != nil{MPNowPlayingInfoCenter.default().nowPlayingInfo=nil
      #if os(macOS)
      MPNowPlayingInfoCenter.default().playbackState = .stopped
      #endif
    }
    owner=nil
  }
}

@MainActor @Observable
private final class MoviePlayback: PlaybackOwner {
  /// AVPlayer retains its URL, but the Rust owner is what keeps that URL
  /// usable. A post can own either a local proxy or a temporary chunk file.
  private enum Media {
    case stream(PlaybackSession)
    case post(PostVideo)

    var streamSession: PlaybackSession? {
      if case .stream(let session) = self { return session }
      return nil
    }

    func location() throws -> URL {
      let address: String
      switch self {
      case .stream(let session): address = session.localUrl()
      case .post(let video): address = try video.location()
      }
      guard let url = URL(string: address), url.user == nil, url.password == nil else {
        throw CocoaError(.fileReadCorruptFile)
      }
      if case .post = self, url.isFileURL, (url.host ?? "").isEmpty, url.path.hasPrefix("/"),
         url.port == nil, url.query == nil, url.fragment == nil {
        return url
      }
      guard url.scheme == "http", url.host == "127.0.0.1", url.port != nil else {
        throw CocoaError(.fileReadCorruptFile)
      }
      return url
    }
  }
  // Presenting the player above the reader must not end the media session.
  @ObservationIgnored var presentingFullScreen = false
  private(set) var player: AVPlayer?
  private(set) var web: WebPlayback?
  private(set) var originalPlayer: VideoLines?
  private(set) var original91Work: String?
  private(set) var loginSite: InstalledSite?
  private(set) var loginLocale = "en"
  @ObservationIgnored private var webAlternative: VideoLines?
  private(set) var webPaused = true
  private(set) var failed = false
  private(set) var confirmation: PlaybackConfirmation?
  private(set) var failureMessage: String?
  @ObservationIgnored private var playbackLibrary: SourceLibrary?
  private(set) var saveFailed = false
  private(set) var options: [VideoLine] = []
  private(set) var selectedLine: Int?
  private(set) var session: ProgressSession?
  @ObservationIgnored private var media: Media?
  @ObservationIgnored private var preparingAsset: AVURLAsset?
  @ObservationIgnored private var preparingPlayer: AVPlayer?
  @ObservationIgnored private var readiness: AsyncStream<Void>.Continuation?
  #if os(iOS)
  @ObservationIgnored private(set) var start91: MovieStart91?
  #endif
  @ObservationIgnored private var confirmationTask: Task<Void, Never>?
  @ObservationIgnored private var standby = false
  @ObservationIgnored private var statusObservation: NSKeyValueObservation?
  @ObservationIgnored private var itemObservation: NSKeyValueObservation?
  @ObservationIgnored private var waitingSince: TimeInterval?
  private(set) var buffering = false
  @ObservationIgnored private(set) var identity = UUID()
  @ObservationIgnored private var bundleKey: ChapterKey?
  @ObservationIgnored private var key: ChapterKey?
  @ObservationIgnored private var title = ""
  @ObservationIgnored private var incognito = false
  @ObservationIgnored private var playlistPermission: AuthorPlaylistPermission?
  private(set) var temporarySpeed = false
  @ObservationIgnored private var priorRate: Float = 1
  @ObservationIgnored private var stamp: Int64 = 0
  @ObservationIgnored private var lastPosition: Int64?
  @ObservationIgnored private var duration: Int64?
  @ObservationIgnored private var savedDuration: Int64?
  @ObservationIgnored private var pending: Task<Bool, Never>?
  @ObservationIgnored private var draining: Task<Void, Never>?

  func load(key: ChapterKey, title: String, incognito: Bool, library: SourceLibrary?, postAttachment: Data? = nil,
            bundle: ChapterKey?,
            recording: RecordingVolume?, line: MovieLines.Choice?, playlistPermission: AuthorPlaylistPermission?, initialOffsetMS:Int64?=nil,
            liveStream: Bool = false, startedOnDetail91: Bool = false, playbackStore: ProgressSession? = nil)
    async
  {
    guard !Task.isCancelled else { return }
    let closed = close()
    let generation = identity
    self.incognito = incognito
    self.playlistPermission = playlistPermission
    failed = false
    confirmation = nil
    failureMessage = nil
    playbackLibrary = library
    saveFailed = false
    var opened: ProgressSession?
    var acquired: Media?
    do {
      await closed?.value
      try Task.checkCancellation()
      guard generation == identity else { throw CancellationError() }
      let session: ProgressSession
      if let playbackStore {
        session = try await playbackStore.playbackSession()
      } else {
        session = try await ProgressSession.openApplicationLibrary()
      }
      opened = session
      // Attachments have no independent library chapter. Don't restore or
      // write a position against a synthetic episode identifier.
      let tracksPosition = !liveStream && recording == nil && postAttachment == nil
      try Task.checkCancellation()
      guard identity == generation else { throw CancellationError() }
      // The detail document has already received the user's Play tap.
      // Don't re-request the work while its opening clip is in progress.
      if startedOnDetail91, key.source == "porn91", library != nil, tracksPosition, bundle == nil {
        self.session = session
        original91Work = key.workId
        return
      }
      let previous = tracksPosition ? try await session.read(key) : nil
      try Task.checkCancellation()
      guard identity == generation else { throw CancellationError() }
      let source: Media
      if let postAttachment {
        guard let library, recording == nil, bundle == nil else { throw SourceFailure.Unsupported }
        source = .post(try await session.openPostVideo(library, key: key, attachment: postAttachment))
      } else if let recording {
        source = .stream(try await session.recordingMedia(recording))
      } else if let bundle {
        source = .stream(try await session.bundleMedia(bundle, node: key.chapterId))
      } else if let library {
        let choices = try await session.videoChoices(library, key: key)
        if let web = choices.webPlayback() {
          try Task.checkCancellation()
          guard identity == generation else { throw CancellationError() }
          self.session = session
          self.web = web
          return
        }
        let lines = choices.options()
        guard let index = MovieLines.resolve(line, in: lines) else { throw SourceFailure.Unsupported }
        try Task.checkCancellation()
        guard identity == generation else { throw CancellationError() }
        options = lines
        selectedLine = index
        if choices.hasOriginalPlayer() { webAlternative = choices }
        source = .stream(try await session.stream(choices, index: Int32(index)))
      } else {
        source = .stream(try await session.offlineVideo(key))
      }
      acquired = source
      try Task.checkCancellation()
      guard identity == generation else { throw CancellationError() }
      let url = try source.location()
      let policy: AVAssetReferenceRestrictions =
        !url.isFileURL && url.pathExtension == "m3u8"
        ? [.forbidCrossSiteReference, .forbidRemoteReferenceToLocal, .forbidLocalReferenceToRemote]
        : .forbidAll
      let asset = AVURLAsset(
        url: url, options: [AVURLAssetReferenceRestrictionsKey: NSNumber(value: policy.rawValue)])
      preparingAsset = asset
      let item = AVPlayerItem(asset: asset, automaticallyLoadedAssetKeys: ["playable"])
      // Leave local files and recordings to AVFoundation. Warm slots need only a small head start.
      if recording == nil && library != nil && !url.isFileURL {
        item.preferredForwardBufferDuration = standby ? 1 : 3
        item.canUseNetworkResourcesForLiveStreamingWhilePaused = false
      }
      let player = AVPlayer(playerItem: item)
      player.automaticallyWaitsToMinimizeStalling = true
      preparingPlayer = player
      // HLS/live media can have no finite duration. The item, not duration metadata,
      // determines readiness. Closing or switching lines cancels this wait.
      try await awaitReady(item)
      try Task.checkCancellation()
      guard identity == generation else { throw CancellationError() }
      let end = NextEngine.playbackSeconds(item.duration.seconds).flatMap { $0 > 0 ? $0 : nil }
      // Each live playlist has a moving window. An offset from the old rendition
      // can be outside that window even when the new stream is playable.
      let seekTime = liveStream ? .zero : Self.resumeTime(
        duration: end, saved: previous?.positionSeconds, exactMS: initialOffsetMS)
      if seekTime > .zero {
        let tolerance: CMTime = initialOffsetMS == nil ? CMTime(seconds: 0.5, preferredTimescale: 600) : .zero
        let timeout = Task { @MainActor [weak item] in
          do { try await Task.sleep(nanoseconds: 10_000_000_000) } catch { return }
          item?.cancelPendingSeeks()
        }
        defer { timeout.cancel() }
        let reached = await player.seek(to: seekTime, toleranceBefore: tolerance, toleranceAfter: tolerance)
        try Task.checkCancellation()
        guard identity == generation else { throw CancellationError() }
        if !reached && initialOffsetMS != nil { throw SourceFailure.Timeout }
        if item.status == .failed { throw item.error ?? SourceFailure.Network }
      }
      let start = NextEngine.playbackSeconds(player.currentTime().seconds, duration: end) ?? 0
      self.session = session
      self.media = source
      self.key = tracksPosition ? key : nil
      self.bundleKey = bundle
      self.title = title
      self.duration = end
      self.savedDuration = previous.flatMap { $0.durationSeconds > 0 ? $0.durationSeconds : nil }
      self.stamp = previous?.positionUpdatedMs ?? 0
      self.lastPosition = start
      #if os(iOS)
      if key.source == "porn91", library != nil, tracksPosition, bundle == nil {
        start91 = MovieStart91()
      }
      #endif
      self.player = player
      itemObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] current, _ in
        guard current.status == .failed else { return }
        Task { @MainActor [weak self, weak current] in
          guard let self, let current, self.player?.currentItem === current else { return }
          self.streamFailed()
        }
      }
      statusObservation = player.observe(\.timeControlStatus, options: [.new]) {
        [weak self] player, _ in
        Task { @MainActor [weak self, weak player] in
          guard let self, let player, self.player === player else { return }
          let waiting = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
          if player.timeControlStatus == .playing, !self.standby, !ErokoBudget.constrained,
             let item = player.currentItem, item.preferredForwardBufferDuration > 0,
             item.preferredForwardBufferDuration < 12, item.duration.seconds.isFinite, item.duration.seconds > 0 {
            item.preferredForwardBufferDuration = 12
          }
          self.buffering = waiting
          self.waitingSince = waiting ? (self.waitingSince ?? ProcessInfo.processInfo.systemUptime) : nil
          if player.timeControlStatus == .paused {
            PlaybackFocus.shared.release(self)
            VoiceRemoteControls.shared.refresh(self)
          } else {
            do { try PlaybackFocus.shared.claim(self, spoken: false) } catch {
              self.stopFailedItem()
              self.failed = true
            }
          }
        }
      }
      preparingAsset = nil
      preparingPlayer = nil
    } catch {
      if identity == generation { cancelPreparation() }
      var reason = error
      do { try acquired?.streamSession?.checkStream() } catch { reason = error }
      acquired?.streamSession?.revoke()
      acquired = nil
      if identity == generation && !Task.isCancelled, let failure = reason as? SourceFailure {
        switch failure {
        case .AccessDenied:
          originalPlayer = webAlternative
          failureMessage = siteMessage(failure)
        case .LoginRequired:
          if let opened, let library,
             let site = try? await opened.installedSites(library).first(where: { $0.key == key.source }),
             site.canSignIn {
            let language = try? await opened.privacySettings().language
            guard identity == generation, !Task.isCancelled else { await opened.close(); return }
            loginLocale = language.flatMap { $0.isEmpty || $0 == "system" ? nil : $0 } ?? Locale.preferredLanguages.first ?? "en"
            loginSite = site
            failureMessage = siteMessage(failure)
          } else if identity == generation {
            failureMessage = siteMessage(SourceFailure.LoginUnavailable)
          }
        case .Unsupported where library != nil && postAttachment == nil && bundle == nil && recording == nil:
          failureMessage = liveStream ? "直播间暂无可用播放地址" : "此影片暂无可用播放地址"
          if key.source == "porn91", !liveStream, opened != nil { original91Work = key.workId }
        case .Unavailable where selectedLine != nil:
          failureMessage = "媒体播放失败"
        default:
          failureMessage = siteMessage(failure)
        }
      }
      if let failure = error as? PlaybackPageError, identity == generation, !Task.isCancelled {
        confirmation = failure.page
      } else if case SourceFailure.ConfirmationRequired = reason, let opened, let library,
         identity == generation, !Task.isCancelled {
        let page = try? await opened.playbackConfirmation(library, source: key.source)
        if identity == generation && !Task.isCancelled { confirmation = page }
      }
      if identity == generation && !Task.isCancelled && (originalPlayer != nil || original91Work != nil || loginSite != nil) {
        session = opened
      } else {
        await opened?.close()
      }
      if identity == generation && !Task.isCancelled { failed = true }
    }
  }

  // The initial observation closes the race with an item that became ready while attaching.
  // Finishing the stream is idempotent even if timeout, cancellation and KVO arrive together.
  private func awaitReady(_ item: AVPlayerItem) async throws {
    if item.status == .unknown {
      let (events, signal) = AsyncStream<Void>.makeStream()
      readiness = signal
      // Some AVFoundation versions notify without a bridged newValue for the status enum.
      let observer = item.observe(\.status, options: [.initial, .new]) { current, _ in
        if current.status != .unknown { signal.finish() }
      }
      let timer = Task {
        try await Task.sleep(for: .seconds(30))
        signal.finish()
      }
      defer {
        timer.cancel()
        observer.invalidate()
        if preparingPlayer?.currentItem === item { readiness = nil }
      }
      for await _ in events {}
      try Task.checkCancellation()
      guard preparingPlayer?.currentItem === item else { throw CancellationError() }
      if item.status == .unknown { throw SourceFailure.Timeout }
    }
    guard item.status == .readyToPlay else { throw item.error ?? SourceFailure.Network }
  }

  func setStandby(_ value: Bool) {
    guard standby != value else { return }
    standby = value
    if let item = player?.currentItem ?? preparingPlayer?.currentItem, item.preferredForwardBufferDuration > 0 {
      item.preferredForwardBufferDuration = value ? 1 : 3
    }
  }

  static func resumeTime(duration: Int64?, saved: Int64?, exactMS: Int64?) -> CMTime {
    CMTime(value: NextEngine.resumeMilliseconds(duration: duration, saved: saved, exactMS: exactMS),
           timescale: 1000)
  }

  @discardableResult
  func checkpoint() -> Task<Bool, Never>? {
    guard let player, let session, let key, !incognito else { return nil }
    if let current = player.currentItem, let measured = NextEngine.playbackSeconds(current.duration.seconds), measured > 0 {
      duration = measured
    }
    guard let seconds = NextEngine.playbackSeconds(player.currentTime().seconds, duration: duration) else { return pending }
    if seconds == lastPosition && (duration == nil || duration == savedDuration) { return pending }
    stamp = max(stamp + 1, Int64(Date().timeIntervalSince1970 * 1000))
    let value = MediaPosition(
      key: key, chapterTitle: title, seconds: seconds, durationSeconds: duration, updatedMs: stamp)
    let earlier = pending
    let bundle = bundleKey
    let permission = playlistPermission
    let generation = identity
    lastPosition = seconds
    savedDuration = duration ?? savedDuration
    let save = Task { [weak self] in
      _ = await earlier?.value
      do {
        if let permission { try await session.saveAuthorVideoPosition(value, permission: permission) }
        else { _ = try await session.savePosition(value, bundle: bundle) }
        if self?.identity == generation { self?.saveFailed = false }
        return true
      } catch {
        if self?.identity == generation && self?.stamp == value.updatedMs {
          self?.lastPosition = nil
          self?.savedDuration = nil
          self?.saveFailed = true
        }
        return false
      }
    }
    pending = save
    return save
  }

  func holdSpeed(_ pressed: Bool) {
    if pressed {
      guard !temporarySpeed, let player, player.timeControlStatus == .playing, player.rate > 0 else { return }
      priorRate = player.rate
      player.rate = 2
      temporarySpeed = true
    } else if temporarySpeed {
      temporarySpeed = false
      if let player, player.rate == 2 { player.rate = priorRate }
    }
  }

  func interrupt() {
    #if os(iOS)
    start91?.cancel()
    #endif
    VoiceRemoteControls.shared.end(self)
    holdSpeed(false)
    webPaused = true
    player?.pause()
    PlaybackFocus.shared.release(self)
    checkpoint()
  }

  func startWeb() {
    guard web != nil else { return }
    do {
      try PlaybackFocus.shared.claim(self, spoken: false)
      webPaused = false
    } catch { failed = true }
  }

  func setIncognito(_ enabled: Bool) {
    incognito = enabled
    if let time = player?.currentTime().seconds {
      lastPosition = NextEngine.playbackSeconds(time, duration: duration)
      savedDuration = duration
    }
  }

  func tick() {
    guard !failed else { return }
    if player?.currentItem?.status == .failed || player?.status == .failed { streamFailed() }
    else if let waitingSince, ProcessInfo.processInfo.systemUptime - waitingSince > 40,
            player?.timeControlStatus == .waitingToPlayAtSpecifiedRate {
      failureMessage = siteMessage(SourceFailure.Timeout)
      streamFailed()
    } else { checkpoint() }
  }

  private func stopFailedItem() {
    if case .post? = media {
      // A retry must acquire a fresh route. Detach the failed player before
      // allowing PostVideo's destructor to remove its temporary file.
      close()
    } else {
      interrupt()
    }
  }

  func streamFailed() {
      guard !failed else { return }
      stopFailedItem()
      do { try media?.streamSession?.checkStream() }
      catch {
        failureMessage = siteMessage(error)
        if case SourceFailure.AccessDenied = error { originalPlayer = webAlternative }
        if case SourceFailure.ConfirmationRequired = error,
           let session, let playbackLibrary, let key {
          let generation = identity
          confirmationTask?.cancel()
          confirmationTask = Task { [weak self] in
            let page = try? await session.playbackConfirmation(playbackLibrary, source: key.source)
            if !Task.isCancelled, self?.identity == generation { self?.confirmation = page }
          }
        }
      }
      failed = true
  }

  @discardableResult func close() -> Task<Void, Never>? {
    interrupt()
    #if os(iOS)
    start91 = nil
    #endif
    let saved = pending
    let opened = session
    identity = UUID()
    statusObservation?.invalidate()
    statusObservation = nil
    itemObservation?.invalidate()
    itemObservation = nil
    buffering = false
    waitingSince = nil
    confirmationTask?.cancel()
    confirmationTask = nil
    cancelPreparation()
    player?.currentItem?.cancelPendingSeeks()
    player?.replaceCurrentItem(with: nil)
    player = nil
    web = nil
    webAlternative = nil
    originalPlayer = nil
    original91Work = nil
    loginSite = nil
    media?.streamSession?.revoke()
    media = nil
    session = nil
    pending = nil
    lastPosition = nil
    options = []
    selectedLine = nil
    if saved != nil || opened != nil {
      let earlier = draining
      draining = Task {
        await earlier?.value
        _ = await saved?.value
        await opened?.close()
      }
    }
    return draining
  }

  private func cancelPreparation() {
    readiness?.finish()
    readiness = nil
    preparingPlayer?.currentItem?.cancelPendingSeeks()
    preparingPlayer?.replaceCurrentItem(with: nil)
    preparingAsset?.cancelLoading()
    preparingPlayer = nil
    preparingAsset = nil
  }
}

// Cache ownership is per visible sequence. Inactive assets must neither play nor save progress.
enum ShortCachePlan {
  // Selection from a specific result must never silently play a different work.
  static func initial(_ order:[String], requested:String?)->String? {
    guard let requested else{return order.first}
    return order.contains(requested) ? requested:nil
  }
}

@MainActor @Observable private final class ShortMovieDeck {
  private(set) var current: MoviePlayback?
  private(set) var registerFailed = false
  private(set) var registered = false
  private(set) var currentID: String?
  @ObservationIgnored private var recent = [String]()
  @ObservationIgnored private var upcoming = [SiteWork]()
  @ObservationIgnored private var slots = [String: MoviePlayback]()
  @ObservationIgnored private var loads = [String: Task<Void, Never>]()
  @ObservationIgnored private var work: Task<Void, Never>?
  @ObservationIgnored private var warmup: Task<Void, Never>?
  @ObservationIgnored private var observation: NSKeyValueObservation?
  @ObservationIgnored private var generation = UUID()

  private func discard(_ id: String) {
    loads.removeValue(forKey: id)?.cancel()
    slots.removeValue(forKey: id)?.close()
  }

  private func stopWarmup() {
    warmup?.cancel()
    warmup = nil
    for id in Array(loads.keys) where id != currentID { discard(id) }
  }

  func trim() {
    stopWarmup()
    upcoming = []
    for id in Array(slots.keys) where id != currentID { discard(id) }
  }

  func reset() {
    generation = UUID()
    observation?.invalidate()
    observation = nil
    work?.cancel()
    work = nil
    currentID = nil
    trim()
    current = nil
    recent = []
    registered = false
    registerFailed = false
  }

  // A warm slot is promoted in place, even if its request is still in progress.
  // Only focus() can register history or take a slot out of private mode.
  private func prepare(_ row: SiteWork, slot: MoviePlayback, site: InstalledSite, library: SourceLibrary, session: ProgressSession) async {
    if let pending = loads[row.id] { await pending.value }
    else if slot.player == nil && slot.web == nil && !slot.failed {
      let episode = row.singleChapterId.flatMap { $0.isEmpty ? nil : $0 } ?? "_"
      let pending = Task {
        await slot.load(key: ChapterKey(source: site.key, workId: row.id, chapterId: episode),
                        title: row.title, incognito: true, library: library, bundle: nil,
                        recording: nil, line: nil, playlistPermission: nil, playbackStore: session)
      }
      loads[row.id] = pending
      await pending.value
    }
    if !Task.isCancelled, slots[row.id] === slot { loads[row.id] = nil }
  }

  private func scheduleWarmup(_ player: AVPlayer, site: InstalledSite, library: SourceLibrary, session: ProgressSession) {
    guard !ErokoBudget.constrained else { trim(); return }
    guard player.timeControlStatus == .playing else { stopWarmup(); return }
    guard warmup == nil, upcoming.contains(where: { slots[$0.id] == nil }) else { return }
    warmup = Task { [weak self, weak player] in
      // Fast flicks should not start new streams. Never compete with a buffering foreground player.
      do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
      guard let self, let player else { return }
      defer { if !Task.isCancelled { self.warmup = nil } }
      while !Task.isCancelled, self.current?.player === player, player.timeControlStatus == .playing,
            !ErokoBudget.constrained, let row = self.upcoming.first(where: { self.slots[$0.id] == nil }) {
        let slot = MoviePlayback()
        slot.setStandby(true)
        self.slots[row.id] = slot
        await self.prepare(row, slot: slot, site: site, library: library, session: session)
        guard !Task.isCancelled, self.slots[row.id] === slot else { return }
        if slot.failed || slot.web != nil { self.discard(row.id); return }
      }
    }
  }

  func focus(_ rows: [SiteWork], id: String, preload: Int, retained: Int, session: ProgressSession,
             library: SourceLibrary, site: InstalledSite, incognito: Bool, play: Bool, force: Bool = false) {
    guard let plan = ShortMoviePlan(rows: rows, focus: id, recent: recent, preload: preload,
                                   retained: retained, constrained: ErokoBudget.constrained) else { return }
    let changed = currentID != id || force || registerFailed
    if changed {
      observation?.invalidate()
      observation = nil
      current?.interrupt()
      current?.setIncognito(true)
      current?.setStandby(true)
      work?.cancel()
      currentID = id
      stopWarmup()
      if force || slots[id]?.failed == true { discard(id) }
    }
    recent.removeAll { $0 == id }
    recent.insert(id, at: 0)
    recent = Array(recent.prefix(6))
    upcoming = plan.upcoming
    for key in Array(slots.keys) where !plan.keep.contains(key) { discard(key) }
    // Pagination/settings changes only adjust the window. Preserve play/pause intent,
    // the in-flight registration and the active progress checkpoint.
    guard changed else {
      if registered, let player = current?.player { scheduleWarmup(player, site: site, library: library, session: session) }
      return
    }
    let ticket = UUID()
    generation = ticket
    let slot = slots[id] ?? MoviePlayback()
    slots[id] = slot
    slot.setStandby(false)
    current = slot
    registerFailed = false
    registered = false
    let chosen = plan.selected
    work = Task { [weak self] in
      guard !Task.isCancelled, let self, self.generation == ticket else { return }
      do { _ = try await session.openSiteWork(library, site: site, item: chosen, incognito: incognito) }
      catch {
        if !Task.isCancelled, self.generation == ticket {
          self.discard(id)
          self.registerFailed = true
        }
        return
      }
      guard !Task.isCancelled, self.generation == ticket else { return }
      self.registered = true
      await self.prepare(chosen, slot: slot, site: site, library: library, session: session)
      guard !Task.isCancelled, self.generation == ticket else { return }
      slot.setIncognito(incognito)
      guard let player = slot.player, !slot.failed else { return }
      self.observation = player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] player, _ in
        Task { @MainActor [weak self, weak player] in
          guard let self, let player, self.generation == ticket, self.current?.player === player else { return }
          self.scheduleWarmup(player, site: site, library: library, session: session)
        }
      }
      if play {
        #if os(iOS)
        MovieAudioMix.apply(to: player)
        #endif
        player.play()
      }
    }
  }
}

@MainActor private struct MovieConfirmationButton: View {
  let page: PlaybackConfirmation
  @Binding var autoPrompted: Bool
  let tr: (String) -> String
  let retry: () -> Void
  @State private var visiting = false
  @State private var resumeAfterDismiss = false
  @Environment(\.scenePhase) private var scene
  @Environment(\.privacyObscured) private var obscured
  var body: some View {
    Button(tr("去确认")) { visiting = true }
      .onAppear {
        guard !autoPrompted, !obscured, scene == .active, page.session.active() else { return }
        autoPrompted = true
        visiting = true
      }
      .sheet(isPresented: $visiting, onDismiss: {
        defer { resumeAfterDismiss = false }
        if resumeAfterDismiss && !obscured && scene == .active { retry() }
      }) {
        SiteVisit(playback: page, tr: tr) { resume in
          resumeAfterDismiss = resume
          visiting = false
        }
        .opacity(obscured ? 0 : 1).accessibilityHidden(obscured)
      }
      .onChange(of: obscured) { _, hidden in if hidden { visiting = false } }
  }
}

@MainActor private struct ShortMovieSurface:View {
  let playback: MoviePlayback
  let registered: Bool
  let topInset: CGFloat
  let bottomInset: CGFloat
  @Binding var autoPrompted: Bool
  let tr:(String)->String
  let retry:()->Void
  @Environment(\.scenePhase) private var phase
  @Environment(\.privacyObscured) private var obscured
  @ViewBuilder private func surface(_ player: AVPlayer) -> some View {
    #if os(iOS)
    MovieTouchPlayer(player: player, enabled: phase == .active && !obscured,
                     automaticNowPlaying: false, chat: nil, tr: tr, short: true,
                     inlineInsets: UIEdgeInsets(top: topInset, left: 0, bottom: bottomInset, right: 0),
                     fullScreenChanged: { [weak playback] in playback?.presentingFullScreen = $0 })
    #else
    VideoPlayer(player: player).padding(.bottom, bottomInset)
      .background(MovieKeyboard(player: player, enabled: !obscured && phase == .active, pager: false))
    #endif
  }
  var body:some View {
    Group {
      if !registered { ProgressView() }
      else if let player=playback.player,!playback.failed {
        // Only the visible slot owns interactive controls.
        surface(player).accessibilityIdentifier("short-native-player")
          #if os(macOS)
          .overlay { if playback.buffering { ProgressView().padding(14).parkGlass().allowsHitTesting(false) } }
          #endif
          .onReceive(NotificationCenter.default.publisher(for: .AVPlayerItemFailedToPlayToEndTime, object: player.currentItem)) { event in
            guard playback.player === player, let item = event.object as? AVPlayerItem, player.currentItem === item else { return }
            playback.streamFailed()
          }
          .task(id: ObjectIdentifier(player)) {
            while !Task.isCancelled {
              do { try await Task.sleep(for: .seconds(2)) } catch { return }
              guard playback.player === player else { return }
              playback.tick()
            }
          }
          .onReceive(NotificationCenter.default.publisher(for:.AVPlayerItemDidPlayToEndTime)){event in
            guard let item=event.object as? AVPlayerItem,item===player.currentItem else{return}
            playback.checkpoint()
          }
      } else if playback.failed || playback.web != nil {
        VStack(spacing: 14) {
          Image(systemName: "play.slash.fill").font(.title2).foregroundStyle(NextTheme.tint(.dark))
          if let page = playback.confirmation {
            Text(tr("站点需要在浏览器中确认后访问"))
            MovieConfirmationButton(page: page, autoPrompted: $autoPrompted, tr: tr, retry: retry)
          } else { Text(tr(playback.failureMessage ?? "短视频播放失败")) }
          Button(action: retry) { Label(tr("重试"), systemImage: "arrow.clockwise") }
            .parkPrimary().tint(NextTheme.accent)
        }.padding(20).multilineTextAlignment(.center).nextTransportPanel().padding(ParkGap.page)
      } else {ProgressView()}
    }
  }
}

@MainActor struct ShortVideoSequence:View {
  let session:ProgressSession
  let library:SourceLibrary
  let site:InstalledSite
  let initialID:String?
  let incognito:Bool
  let tr:(String)->String
  let close:()->Void
  let load:(Int,String?,Bool,ManualRead?) async throws->SiteWorkPage
  @Environment(\.scenePhase) private var phase
  @Environment(\.privacyObscured) private var obscured
  @State private var deck=ShortMovieDeck()
  @State private var prompt=SitePrompt()
  @State private var rows:[SiteWork]=[]
  @State private var focus:String?
  @State private var wanted:String?
  @State private var page=1
  @State private var cursor:String?
  @State private var cursors=Set<String>()
  @State private var next=true
  @State private var job:Task<Void,Never>?
  @State private var advanceFrom: String?
  @State private var epoch=UUID()
  @State private var message:String?
  @State private var limited=false
  @State private var reveal=false
  @State private var confirmReveal=false
  @State private var pure=false
  @State private var details=false
  @State private var setup=false
  @State private var preload=2
  @State private var autoPrompted = false
  @State private var retained=2
  @State private var ready=false
  @State private var wasPlaying=true
  @State private var visible=false
  private var index:Int? {rows.firstIndex{$0.id==focus}}
  private var active:Bool {visible && phase == .active && !obscured}
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @GestureState(resetTransaction: Transaction(animation: .easeOut(duration: 0.18))) private var pull: CGFloat = 0
  @State private var topHeight: CGFloat = 56
  @State private var bottomHeight: CGFloat = 100

  private func shortHeader(compact: Bool) -> some View {
    HStack {
      ParkBack(tr("返回"),action:close).keyboardShortcut(.cancelAction)
      if !pure {
        Text(site.name ?? site.key).font(.headline).lineLimit(1).accessibilityAddTraits(.isHeader)
      }
      Spacer(minLength: 0)
      Menu {
        if compact, let i = index, !pure {
          Section(rows[i].title) {
            Button(tr("上一集")) { move(-1) }.disabled(i == 0)
            Button(tr("下一集")) { move(1) }.disabled(i + 1 == rows.count && !next)
            if rows[i].description?.isEmpty == false {
              Button(tr("展开简介")) { details = true }
            }
          }
        }
        Button(tr("刷新")){restart()}
        Button(tr(reveal ? "隐藏已屏蔽内容" : "显示已屏蔽内容")){if reveal{reveal=false;restart()}else{confirmReveal=true}}
        Button(tr("短视频设置")){setup=true}
      } label: { TransportIcon(symbol: "ellipsis") }.parkRoundButton().accessibilityLabel(tr("更多"))
      Button { pure.toggle() } label: {
        TransportIcon(symbol: pure ? "eye.slash" : "eye", active: pure)
      }.parkRoundButton().accessibilityLabel(tr("短视频模式")).accessibilityValue(pure ? tr("启用") : tr("关闭"))
    }.padding(.horizontal, ParkGap.page).padding(.vertical, 6)
      .background(LinearGradient(colors: [.black.opacity(0.7), .clear], startPoint: .top, endPoint: .bottom))
      .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { topHeight = $0 }
  }

  @ViewBuilder private func shortFooter(_ i: Int) -> some View {
    VStack(spacing: 6) {
      Text(verbatim: rows[i].title).font(.headline).lineLimit(2)
        .frame(maxWidth: .infinity, alignment: .leading)
      HStack(spacing: 8) {
        Button { move(-1) } label: { TransportIcon(symbol: "chevron.up") }
          .accessibilityLabel(tr("上一集")).disabled(i == 0)
        Text(String(i + 1) + " / " + String(rows.count))
          .font(.subheadline.bold().monospacedDigit()).lineLimit(1).minimumScaleFactor(0.75)
        Button { move(1) } label: { TransportIcon(symbol: "chevron.down") }
          .accessibilityLabel(tr("下一集")).disabled(i + 1 == rows.count && !next)
        if rows[i].description?.isEmpty == false {
          Spacer(minLength: 0)
          Button { details = true } label: { TransportIcon(symbol: "info.circle") }
            .accessibilityLabel(tr("展开简介"))
        }
      }.buttonStyle(.plain).padding(.horizontal, 10).frame(minHeight: 48)
        .parkGlass().frame(maxWidth: 580)
    }.padding(.horizontal, ParkGap.page).padding(.vertical, 6)
      .background(LinearGradient(colors: [.clear, .black.opacity(0.85)], startPoint: .top, endPoint: .bottom))
      .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { bottomHeight = $0 }
  }

  private func shortDrag(_ panes: MoviePaneLayout, bottom: CGFloat) -> some Gesture {
    func canMove(_ drag: DragGesture.Value) -> Bool {
      let delta = drag.translation
      return panes.picture.contains(drag.startLocation)
        && (panes.isSeparated || drag.startLocation.y < panes.picture.maxY - 112 - bottom)
        && abs(delta.height) > 1.6 * abs(delta.width)
    }
    return DragGesture(minimumDistance: 16)
      .updating($pull) { value, state, _ in
        guard !reduceMotion, !panes.isSeparated, canMove(value) else { return }
        let limit = panes.picture.height * 0.42
        state = min(limit, max(-limit, value.translation.height))
      }
      .onEnded { value in
        guard canMove(value), abs(value.translation.height) >= 56 else { return }
        move(value.translation.height < 0 ? 1 : -1)
      }
  }

  @ViewBuilder private func shortContent(_ area: GeometryProxy) -> some View {
    let bounds = CGRect(origin: .zero, size: area.size)
    let fold = DisplayFold.read(in: area)
    let panes = MoviePaneLayout(bounds: bounds, fold: fold)
    let overlay = panes.verticalGap.map { MovieOverlayLayout(safe: bounds, verticalGap: $0).feedbackArea }
      ?? panes.picture
    let compact = panes.isSeparated || overlay.height < 390 || overlay.width < 245
    let bottom = !pure && !compact ? bottomHeight : 0
    ZStack {
      if let i = index, !deck.registerFailed, let slot = deck.current {
        if pull != 0, rows.indices.contains(i + (pull < 0 ? 1 : -1)) {
          Text(verbatim: rows[i + (pull < 0 ? 1 : -1)].title).font(.headline).lineLimit(2)
            .padding().frame(width: overlay.width, height: abs(pull))
            .position(x: overlay.midX, y: pull < 0 ? overlay.maxY + pull / 2 : overlay.minY + pull / 2)
            .accessibilityHidden(true)
        }
        ShortMovieSurface(playback: slot, registered: deck.registered,
                          topInset: topHeight, bottomInset: bottom,
                          autoPrompted: $autoPrompted, tr: tr, retry: { updateDeck(force: true) })
          .id(focus)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .ignoresSafeArea()
          .offset(y: pull)
          .contentShape(Rectangle())
          .simultaneousGesture(shortDrag(panes, bottom: bottom))
          .accessibilityAction(named: Text(tr("下一集"))) { move(1) }
          .accessibilityAction(named: Text(tr("上一集"))) { move(-1) }
      }
      VStack(spacing: 0) {
        shortHeader(compact: compact)
        Spacer(minLength: 0)
        if index != nil, deck.registerFailed {
          Button(tr("重试")) { updateDeck(force: true) }.parkPrimary()
        } else if index != nil, deck.current == nil {
          ProgressView()
        } else if index == nil, job == nil, message == nil {
          if wanted != nil && !next { Text(tr("没有找到相关作品")) }
          else { Text(tr(next ? "当前页没有可显示的短视频，可继续加载" : "暂时没有更多短视频")) }
        }
        if job != nil { ProgressView() }
        if let message {
          Text(tr(message)).lineLimit(3)
          Button(tr("重试")) { if limited || !next { restart() } else { fetch() } }.parkSecondary()
        } else if next && job == nil && (rows.isEmpty || limited) {
          Button(tr("加载更多")) { limited = false; fetch() }.parkSecondary()
        }
        Spacer(minLength: 0)
        if let i = index, !pure && !compact { shortFooter(i) }
      }.frame(width: overlay.width, height: overlay.height)
        .position(x: overlay.midX, y: overlay.midY)
    }
  }

  var body:some View {
    GeometryReader { area in shortContent(area) }
      .background(Color.black.ignoresSafeArea())
      .background {
        HStack {
          Button(tr("上一集")) { move(-1) }.keyboardShortcut(.upArrow, modifiers: [])
          Button(tr("下一集")) { move(1) }.keyboardShortcut(.downArrow, modifiers: [])
        }.hidden().accessibilityHidden(true).disabled(!active || deck.current?.presentingFullScreen == true)
      }
      .sheet(isPresented: $details) {
        if let i = index {
          ErokoSheet(title: rows[i].title, closeTitle: tr("关闭"), close: { details = false }, actions: {}) {
            ScrollView { Text(verbatim: rows[i].description ?? "").padding(ParkGap.page).textSelection(.enabled) }
          }.parkFoldSafePane()
        }
      }
      .environment(\.colorScheme, .dark).siteConfirmation(prompt,tr:tr)
      .onChange(of: focus) { _, _ in autoPrompted = false }
    .sheet(isPresented:$setup){ShortVideoSettings(session:session,tr:tr,close:{setup=false},changed:{p,r in preload=p;retained=r;updateDeck(play:deck.current?.player?.timeControlStatus != .paused)})}
    .alert(tr("内容已屏蔽"),isPresented:$confirmReveal){Button(tr("取消"),role:.cancel){};Button(tr("继续")){reveal=true;restart()}}
    .task{
      guard !visible else { return }
      visible=true;wanted=initialID
      do {let limits=try await session.shortVideoLimits();try Task.checkCancellation();preload=limits.preload;retained=limits.retained;ready=true;fetch()}
      catch{if !Task.isCancelled{ready=true;message=siteMessage(error)}}
    }
    .onChange(of:phase){ visibilityChanged()}
    .onChange(of:obscured){ visibilityChanged()}
    #if os(iOS)
    .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
      deck.trim()
    }
    #endif
    .onChange(of:incognito){ let play=deck.current?.player?.timeControlStatus != .paused;deck.reset();updateDeck(play:play)}
    .onDisappear {
      guard deck.current?.presentingFullScreen != true else { return }
      visible=false;epoch=UUID();job?.cancel();job=nil;deck.reset()
    }
  }
  private func visibilityChanged(){
    if active {updateDeck(play:wasPlaying);if rows.isEmpty && job==nil && next {fetch()}}
    else {if let player=deck.current?.player{wasPlaying=player.timeControlStatus != .paused};job?.cancel();job=nil;epoch=UUID();deck.reset()}
  }
  private func restart(){
    advanceFrom = nil
    let selection=focus ?? wanted ?? initialID
    epoch=UUID();job?.cancel();job=nil;deck.reset();rows=[];focus=nil;wanted=selection;page=1;cursor=nil;cursors=[];next=true;message=nil;limited=false;details=false;fetch()
  }
  private func fetch(advance:Bool=false){
    guard active,ready,next else{return}
    if advance { advanceFrom = focus }
    guard job == nil else { return }
    let stamp=epoch;message=nil
    job=Task{
      defer{if epoch==stamp{job=nil}}
      do{
        for _ in 0..<3{
          let number=page,token=cursor
          let result=try await prompt.perform{ticket in try await load(number,token,reveal,ticket)}
          try Task.checkCancellation();guard epoch==stamp else{return}
          let old=rows.count
          rows=SourceResultsMerge.page(rows,result.items,replace:false,id:\.id)
          let nextCursor=result.cursor.flatMap{$0.isEmpty ? nil : $0}
          let cycle=nextCursor.map{!cursors.insert($0).inserted} ?? false
          next=result.hasNext && !cycle && !(nextCursor==nil && rows.count==old && result.receivedCount==0)
          cursor=nextCursor;page+=1
          if cycle && result.hasNext {message="短视频分页数据无效";limited=true}
          if focus==nil,let resolved=ShortCachePlan.initial(rows.map(\.id),requested:wanted){focus=resolved;wanted=nil}
          if let origin = advanceFrom, focus == origin, rows.count > old {
            focus = rows[old].id
            advanceFrom = nil
            details = false
          }
          if !next || (rows.count>old && wanted==nil) {limited=false;break}
          limited=true
        }
        if !next { advanceFrom = nil }
        updateDeck(play: deck.current?.player?.timeControlStatus != .paused || deck.currentID != focus)
      }catch{if !Task.isCancelled && epoch==stamp {message=siteMessage(error)}}
    }
  }
  private func move(_ distance:Int){
    guard let i=index else{return}
    if rows.indices.contains(i+distance){
      advanceFrom = nil
      focus=rows[i+distance].id
      details=false
      ParkHaptics.selection()
      updateDeck()
      if distance>0 && i+distance>=rows.count-max(1,preload){fetch()}
    }
    else if distance>0 && next{fetch(advance:true)}
  }
  private func updateDeck(force:Bool=false,play:Bool=true){
    guard active,let focus else{return}
    deck.focus(rows,id:focus,preload:preload,retained:retained,session:session,library:library,site:site,incognito:incognito,play:play,force:force)
  }
}

@MainActor struct ShortVideoSettings:View {
  let session:ProgressSession
  let tr:(String)->String
  let close:()->Void
  var changed:((Int,Int)->Void)?=nil
  @State private var preload=2
  @State private var retained=2
  @State private var ready=false
  @State private var saving=false
  @State private var failed=false
  @State private var attempt=0
  var body:some View {
    ErokoSheet(title: tr("短视频设置"), closeTitle: tr("关闭"), close: close) {
      if saving { ProgressView() }
    } content: {
      Form {
        if failed {
          Button { attempt += 1 } label: { Label(tr("重试"), systemImage: "arrow.clockwise") }.parkListRow()
        }
        if ready {
          Section {
            ParkCountPicker(title: tr("预加载视频数"), value: preload, range: 0...20) { set(true, $0) }
              .accessibilityIdentifier("short-video-preload")
            ParkCountPicker(title: tr("保留已看视频数"), value: retained, range: 0...5) { set(false, $0) }
              .accessibilityIdentifier("short-video-retained")
          } footer: {
            Text(tr("提前加载后续视频，保留最近看过的视频及缓冲。仅在当前页面有效；设为 0 可关闭，数量越多占用的内存和流量越多。"))
              .fixedSize(horizontal: false, vertical: true)
          }
        } else if !failed { ProgressView().frame(maxWidth: .infinity) }
      }.formStyle(.grouped).parkListSpacing().scrollContentBackground(.hidden)
    }.parkCompactSheet().disabled(saving).interactiveDismissDisabled(saving).task(id:attempt){
      do {let v=try await session.shortVideoLimits();try Task.checkCancellation();preload=v.preload;retained=v.retained;failed=false;ready=true;changed?(preload,retained)}
      catch{if !Task.isCancelled{failed=true}}
    }
  }
  private func set(_ ahead:Bool,_ value:Int){
    guard !saving else{return};saving=true
    Task{defer{saving=false};do{try await session.setShortVideoLimit(preload:ahead,value:value);if ahead{preload=value}else{retained=value};failed=false;changed?(preload,retained)}catch{failed=true}}
  }
}

/// Resolves the plugin's work page only after a tap. The isolated player gets
/// neither the rejected media URL nor native session cookies.
@MainActor private struct OriginalMoviePlayer: View {
  let session: ProgressSession
  let library: SourceLibrary
  let choices: VideoLines
  let tr: (String) -> String
  let close: () -> Void
  @Environment(\.scenePhase) private var phase
  @Environment(\.privacyObscured) private var obscured
  @Environment(\.openURL) private var openURL
  @State private var page: WebPlayback?
  @State private var ready = false
  @State private var failed = false
  @State private var externalFailure = false
  @State private var attempt = 0

  var body: some View {
    ErokoSheet(title: page.flatMap { URL(string: $0.url())?.host } ?? tr("原站"),
               closeTitle: tr("关闭"), close: close) {
      if let page, let url = URL(string: page.url()) {
        Button { openURL(url) { externalFailure = !$0 } } label: {
          Label(tr("在浏览器中打开"), systemImage: "safari")
        }.labelStyle(.iconOnly)
      }
    } content: {
      ZStack {
        if failed {
          ParkEmptyState(icon: "wifi.exclamationmark", title: tr("无法打开原站"),
                         actionTitle: tr("重试"), action: {
                           page = nil
                           ready = false
                           failed = false
                           externalFailure = false
                           attempt += 1
                         })
        } else {
          if let page {
            IsolatedSitePage(policy: .video(page), suspended: obscured || phase != .active,
                             ready: $ready, failed: $failed)
              .allowsHitTesting(!obscured && phase == .active)
          }
          if !ready { ProgressView().allowsHitTesting(false) }
        }
      }.frame(maxWidth: .infinity, maxHeight: .infinity)
      if externalFailure { Text(tr("无法打开原站，请稍后重试")).font(.footnote) }
    }.task(id: attempt) {
      guard page == nil else { return }
      do {
        let result = try await session.originalVideoPlayer(library, choices: choices)
        if !Task.isCancelled { page = result }
      } catch { if !Task.isCancelled { failed = true } }
    }
  }
}

@MainActor @Observable private final class MovieChat {
  struct Configuration: Equatable {
    let player: ObjectIdentifier
    let key: ChapterKey
  }
  struct Connection: Equatable {
    let player: ObjectIdentifier
    let key: ChapterKey
    let active: Bool
    let retry: Int
  }
  enum Status { case idle, connecting, connected, failed }
  private(set) var area: DanmakuArea?
  private(set) var configuredKey: ChapterKey?
  private(set) var status = Status.idle
  private(set) var saving = false
  private(set) var saveFailed = false
  private(set) var revision = 0
  @ObservationIgnored private var generation = UUID()
  @ObservationIgnored var queue = DanmakuQueue()

  func configure(_ library: SourceLibrary, session: ProgressSession, key: ChapterKey) async {
    if configuredKey != key {
      stop()
      area = nil
      configuredKey = nil
      saveFailed = false
    }
    let stored = try? await session.liveChatArea(library, source: key.source)
    guard !Task.isCancelled else { return }
    configuredKey = key
    area = stored
  }

  func changeArea(_ value: DanmakuArea, session: ProgressSession) {
    guard !saving, area != value else { return }
    saving = true
    saveFailed = false
    let key = configuredKey
    Task {
      defer { saving = false }
      do {
        try await session.saveDanmakuArea(value)
        guard key == configuredKey else { return }
        area = value
      } catch { saveFailed = true }
    }
  }

  func stop() {
    generation = UUID()
    queue = DanmakuQueue()
    status = .idle
  }

  func listen(_ library: SourceLibrary, session: ProgressSession, key: ChapterKey) async {
    stop()
    let id = generation
    var reconnect = LiveChatReconnect()
    var delay = 0
    while true {
      guard !Task.isCancelled, id == generation else { return }
      status = .connecting
      queue = DanmakuQueue()
      revision &+= 1
      var connectedAt: TimeInterval?
      var failure: SourceFailure?
      do {
        if delay > 0 { try await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000_000) }
        guard !Task.isCancelled, id == generation else { return }
        for try await event in await session.liveChat(library, key: key) {
          guard !Task.isCancelled, id == generation else { return }
          if status != .connected {
            status = .connected
            connectedAt = ProcessInfo.processInfo.systemUptime
          }
          if case .messages(let rows) = event {
            let idle = queue.isEmpty
            queue.append(rows, at: ProcessInfo.processInfo.systemUptime)
            if idle { revision &+= 1 }
          }
        }
      } catch is CancellationError { return }
      catch { failure = error as? SourceFailure }
      let uptime = connectedAt.map { ProcessInfo.processInfo.systemUptime - $0 } ?? 0
      guard let next = reconnect.nextDelay(connectedFor: uptime, failure: failure) else { break }
      delay = next
    }
    if id == generation && !Task.isCancelled { status = .failed }
  }
}

@MainActor private struct MovieChatControls: View {
  let chat: MovieChat
  let session: ProgressSession
  @Binding var enabled: Bool
  let tr: (String) -> String
  let retry: () -> Void

  private func label(_ area: DanmakuArea) -> String {
    switch area {
    case .topQuarter: return tr("上方四分之一")
    case .topHalf: return tr("上半屏")
    case .bottomHalf: return tr("下半屏")
    case .full: return tr("全屏")
    }
  }

  var body: some View {
    Menu {
      Toggle(tr("直播弹幕"), isOn: $enabled)
      if enabled {
        switch chat.status {
        case .connecting: Text(tr("弹幕连接中"))
        case .connected: Text(tr("弹幕已连接"))
        case .failed:
          Text(tr("弹幕连接失败"))
          Button(action: retry) { Label(tr("重试弹幕"), systemImage: "arrow.clockwise") }
        case .idle: EmptyView()
        }
        if let area = chat.area {
          Picker(tr("弹幕显示区域"), selection: Binding(
            get: { area }, set: { chat.changeArea($0, session: session) }
          )) {
            ForEach(DanmakuArea.allCases, id: \.self) { choice in Text(label(choice)).tag(choice) }
          }.disabled(chat.saving)
        }
        if chat.saveFailed { Text(tr("保存失败，请重试")) }
      }
    } label: {
      if enabled && chat.status == .connecting { ProgressView().controlSize(.small).frame(width: 44, height: 44) }
      else if enabled && (chat.status == .failed || chat.saveFailed) { ParkControlIcon(symbol: "exclamationmark.bubble") }
      else { ParkControlIcon(symbol: enabled ? "bubble.left.fill" : "bubble.left") }
    }.parkRoundButton()
    .accessibilityLabel(Text(tr("直播弹幕")))
    .accessibilityValue(Text(tr(statusLabel)))
  }

  private var statusLabel: String {
    guard enabled else { return "开启弹幕" }
    switch chat.status {
    case .connecting: return "弹幕连接中"
    case .connected: return "弹幕已连接"
    case .failed: return "弹幕连接失败"
    case .idle: return "关闭弹幕"
    }
  }
}

@MainActor private struct MovieChatCanvas: View {
  let chat: MovieChat
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @ScaledMetric private var fontSize: CGFloat = 15
  @State private var flights: [DanmakuQueue.Flight] = []
  @State private var current: Layout?

  var body: some View {
    GeometryReader { space in
      if let area = chat.area {
        let height = space.size.height * area.fraction
        let step = fontSize * 1.5
        let width = space.size.width
        let layout = Layout(width: width, height: height, area: area, scale: fontSize, reduce: reduceMotion)
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: flights.isEmpty || reduceMotion)) { _ in
          let now = ProcessInfo.processInfo.systemUptime
          Canvas { context, _ in
            for flight in flights {
              let point = CGPoint(x: flight.x(at: now, viewport: width, reduceMotion: reduceMotion),
                                  y: step * CGFloat(flight.lane))
              var text = context.resolve(Text(verbatim: flight.text).font(.system(size: fontSize)))
              text.shading = .color(.black)
              context.draw(text, at: CGPoint(x: point.x + 1, y: point.y + 1), anchor: .topLeading)
              text.shading = .color(.white)
              context.draw(text, at: point, anchor: .topLeading)
            }
          }.frame(width: width, height: height).clipped()
        }
        .accessibilityHidden(true)
        .frame(maxHeight: .infinity, alignment: area == .bottomHalf ? .bottom : .top)
        .task(id: Drawing(layout: layout, revision: chat.revision)) {
          guard width > 0, height > 0 else { return }
          // A change in video bounds alone should not clear messages in flight.
          if let current, current.area != area || current.scale != fontSize || current.reduce != reduceMotion {
            chat.queue.resetLanes()
          }
          current = layout
          while !Task.isCancelled {
            chat.queue.advance(at: ProcessInfo.processInfo.systemUptime, viewport: width,
                               lanes: max(1, Int(height / step)), gap: fontSize * 2, reduceMotion: reduceMotion) { text in
              #if os(iOS)
              let font = UIFont.systemFont(ofSize: fontSize)
              #else
              let font = NSFont.systemFont(ofSize: fontSize)
              #endif
              return (text as NSString).size(withAttributes: [.font: font]).width.rounded(.up)
            }
            flights = chat.queue.flights
            if chat.queue.isEmpty { break }
            do { try await Task.sleep(nanoseconds: 100_000_000) } catch { break }
          }
        }
      }
    }
  }

  private struct Drawing: Equatable {
    let layout: Layout
    let revision: Int
  }

  private struct Layout: Equatable {
    let width: CGFloat
    let height: CGFloat
    let area: DanmakuArea
    let scale: CGFloat
    let reduce: Bool
  }
}

@MainActor
struct MovieReader: View {
  @Environment(\.colorScheme) private var scheme
  @Environment(\.sizeCategory) private var textSize
  let key: ChapterKey
  let title: String
  let incognito: Bool
  let showBack: Bool
  let tr: (String) -> String
  let back: () -> Void
  var library: SourceLibrary? = nil
  var liveStream = false
  var launched91: Detail91Player? = nil
  var playbackStore: ProgressSession? = nil
  var postAttachment: Data? = nil
  var inMediaPager = false
  var bundle: ChapterKey? = nil
  var recording: RecordingVolume? = nil
  var captions: [VoiceNode] = []
  var tracks: [VoiceNode] = []
  var playOnOpen = true
  var voiceInfo: VoiceWorkInformation? = nil
  var voiceTimeline: VoiceSequenceState? = nil
  var voiceCaptions: ((VoiceNode)->[VoiceNode])? = nil
  var playlistPermission: AuthorPlaylistPermission? = nil
  var playlistPrevious: (() -> Void)? = nil
  var playlistNext: (() -> Void)? = nil
  var playlistItems: [AuthorVideoItem] = []
  var choosePlaylistItem: ((String) -> Void)? = nil
  var selectTrack: ((VoiceNode, Bool) -> Void)? = nil
  @State private var transitioned = false
  @State private var caption: VoiceNode?
  @State private var syncedCaption: (id: String, cues: [VoiceCue])?
  @State private var captionsOff = false
  @State private var showingQueue = false
  @State private var showingVoiceInfo = false
  @State private var showingOriginalPlayer = false
  @State private var showingVoiceTimeline = false
  @State private var voiceBackground = false
  @State private var savingVoiceBackground = false
  @State private var voiceBackgroundError = false
  @State private var autoPrompted = false
  @State private var playback = MoviePlayback()
  @State private var chat = MovieChat()
  @State private var chatEnabled = true
  @State private var chatRetry = 0
  @State private var retry = 0
  @State private var line: MovieLines.Choice?
  @State private var changing = false
  @State private var resumeAfterSwitch: Bool?
  @State private var switchOffset: Int64?
  @State private var webReady = false
  @State private var webFailed = false
  @Environment(\.scenePhase) private var phase
  @Environment(\.privacyObscured) private var obscured
  private struct LoadRequest: Equatable {
    let key: ChapterKey
    let attachment: Data?
    let retry: Int
  }
  @State private var loadedRequest: LoadRequest?
  private var request: LoadRequest { LoadRequest(key: key, attachment: postAttachment, retry: retry) }
  private var voiceAudio: Bool { tracks.first(where: { $0.id == key.chapterId })?.type == "audio" }
  private var playing91Work: String? {
    guard key.source == "porn91", loadedRequest == request, library != nil,
          !liveStream, !inMediaPager, postAttachment == nil, recording == nil, bundle == nil,
          playback.session != nil, playback.player != nil, !playback.failed,
          playback.confirmation == nil, playback.loginSite == nil,
          key.workId.wholeMatch(of: /[a-zA-Z0-9]{5,64}/) != nil else { return nil }
    return key.workId
  }
  private var inline91Work: String? {
    guard key.source == "porn91", loadedRequest == request, key.workId == playback.original91Work,
          playback.failed || (retry == 0 && launched91?.started == true),
          playback.loginSite == nil, playback.confirmation == nil, !liveStream,
          !inMediaPager, postAttachment == nil, recording == nil, bundle == nil else { return nil }
    return key.workId
  }

  // The real Play tap has already started this clip. Match its playhead
  // instead of replaying it, and keep the work slot private until the site
  // confirms the exact same feature after its natural transition.
  private func runningLead91(_ selection: VerifiedSiteSession.Selection91, window: VerificationWindow,
                             library: SourceLibrary, next: MoviePlayback,
                             current: @escaping @MainActor () -> Bool,
                             play: @MainActor (AVPlayer, Bool) async -> Bool) async -> Bool {
    let clip = MoviePlayback()
    defer { clip.close() }
    let deadline = Task { @MainActor in
      do { try await Task.sleep(for: .seconds(2)) } catch { return }
      clip.close()
    }
    defer { deadline.cancel() }
    await clip.load(key: key, title: title, incognito: true, library: library, bundle: nil,
                    recording: nil, line: nil, playlistPermission: nil, initialOffsetMS: 0, playbackStore: playback.session)
    guard current(), selection.wasResolved, !clip.failed, let player = clip.player,
          let item = player.currentItem, item.status == .readyToPlay,
          item.duration.seconds > 0, item.duration.seconds <= 30,
          abs(item.duration.seconds - selection.duration) < 1,
          let ms = await window.position91(selection), current(),
          Double(ms) < (selection.duration - 1) * 1000,
          await player.seek(to: CMTime(value: ms, timescale: 1000), toleranceBefore: .zero, toleranceAfter: .zero),
          let now = await window.position91(selection), abs(now - ms) < 500, current(),
          clip.player === player else { return false }
    deadline.cancel()

    // Do not request the detail page again. Poll only this player's public
    // declaration while the lead is on screen. Some sites supply it late.
    var buffered: VerifiedSiteSession.Selection91?
    let warmup = Task { @MainActor in
      while current(), !Task.isCancelled {
        if let feature = await window.upcoming91(selection) {
          defer { feature.cancel() }
          guard current(), !Task.isCancelled else { return }
          await next.load(key: key, title: title, incognito: true, library: library, bundle: nil,
                          recording: nil, line: nil, playlistPermission: playlistPermission, playbackStore: playback.session)
          guard current(), !Task.isCancelled, feature.wasResolved, !next.failed,
                let movie = next.player, let asset = movie.currentItem, asset.status == .readyToPlay,
                abs(asset.duration.seconds - feature.duration) <= 2 else { return }
          buffered = feature
          movie.preroll(atRate: 1) { _ in }
          return
        }
        do { try await Task.sleep(for: .milliseconds(450)) } catch { return }
      }
    }
    let completed = await play(player, true)
    warmup.cancel()
    await warmup.value
    next.player?.cancelPendingPrerolls()
    guard completed, current(), let buffered, !next.failed else { return false }
    for _ in 0..<6 {
      if await window.matchesStart91(buffered), current(),
         !next.failed, next.player?.currentItem?.status == .readyToPlay { return true }
      guard current() else { break }
      try? await Task.sleep(for: .milliseconds(80))
    }
    return false
  }

  private func original91(session: ProgressSession, library: SourceLibrary, work: String, inline: Bool) -> some View {
    Original91Page(session: session, library: library, work: work, tr: tr,
                   inline: inline, autoSwitch: inline && playOnOpen,
                   launched91: inline && retry == 0 ? launched91 : nil) { selection, window, playOpening in
      let previous = playback
      let generation = previous.identity
      @MainActor func current() -> Bool {
        !Task.isCancelled && previous === playback && previous.identity == generation &&
        previous.session === session && loadedRequest == request && key.source == "porn91" &&
        key.workId == work && (inline ? inline91Work == work : showingOriginalPlayer) &&
        !obscured && phase == .active && window.canResume
      }
      guard current() else { return false }
      let next = MoviePlayback()
      defer { if playback !== next { next.close() } }
      @MainActor func install() {
        if inline && !selection.fromBeginning { window.pauseForNative91() }
        previous.close()
        next.setIncognito(incognito)
        line = nil
        resumeAfterSwitch = true
        showingOriginalPlayer = false
        playback = next
      }
      if selection.runningOpening {
        guard inline, await runningLead91(selection, window: window, library: library, next: next,
                                          current: current, play: playOpening), current() else { return false }
        install()
        return true
      }
      // Do not dismiss the playing page or save any probe progress until
      // AVFoundation actually accepts the matching movie.
      await next.load(key: key, title: title, incognito: true, library: library, bundle: nil,
                      recording: nil, line: nil, playlistPermission: playlistPermission,
                      initialOffsetMS: selection.fromBeginning ? nil : 0, playbackStore: session)
      guard current(), !next.failed, let player = next.player, let item = player.currentItem,
            item.status == .readyToPlay, let ms = await window.position91(selection), current() else { return false }
      let duration = item.duration.seconds
      if selection.fromBeginning {
        guard duration.isFinite, abs(duration - selection.duration) <= 2 else { return false }
      }
      if duration.isFinite && duration > 0 {
        guard (!selection.automatic || duration > 30), Double(ms) < duration * 1000 else { return false }
      }
      if let seconds = selection.openingDuration {
        // Resolve both items independently. Never start a native lead-in if
        // the movie is missing, or use the lead-in as progress for the work.
        guard inline, selection.prepared, let opening = await window.opening91(selection) else { return false }
        defer { opening.cancel() }
        guard current() else { return false }
        let clip = MoviePlayback()
        defer { clip.close() }
        await clip.load(key: key, title: title, incognito: true, library: library, bundle: nil,
                        recording: nil, line: nil, playlistPermission: nil, initialOffsetMS: 0, playbackStore: session)
        guard current(), opening.wasResolved, !clip.failed, let lead = clip.player,
              let leadItem = lead.currentItem, leadItem.status == .readyToPlay,
              leadItem.duration.seconds > 0, leadItem.duration.seconds <= 30,
              abs(leadItem.duration.seconds - seconds) <= 1, !next.failed,
              await window.position91(selection) == 0, current() else { return false }
        // Prebuffer the paused movie during actual foreground playback.
        // Only the lead-in has an audio route until its end notification.
        player.preroll(atRate: 1) { _ in }
        defer { player.cancelPendingPrerolls() }
        guard await playOpening(lead, false), current(), !next.failed else { return false }
      }
      if ms > 0 {
        let timeout = Task { @MainActor [weak item] in
          do { try await Task.sleep(for: .seconds(8)) } catch { return }
          item?.cancelPendingSeeks()
        }
        defer { timeout.cancel() }
        guard await player.seek(to: CMTime(value: ms, timescale: 1000),
                                toleranceBefore: .zero, toleranceAfter: .zero) else { return false }
      }
      guard current(), !next.failed, item.status == .readyToPlay,
            let now = await window.position91(selection), abs(now - ms) < 3000, current() else { return false }
      install()
      return true
    }.id(work)
  }
  private var allowsBackground: Bool { voiceAudio && voiceBackground && !incognito && !obscured }
  private var chatActive: Bool {
    phase == .active && !obscured && !changing && chatEnabled && chat.area != nil &&
      chat.configuredKey == key && library != nil && recording == nil && bundle == nil &&
      postAttachment == nil && !playback.failed
  }
  private func syncVoiceControls() {
    let center = VoiceRemoteControls.shared
    guard allowsBackground else { center.end(playback); return }
    if center.owns(playback) { center.refresh(playback) }
    else if phase == .active { center.activate(playback, label: tr("音声")) }
  }
  private func leavingForeground() {
    if !allowsBackground || !VoiceRemoteControls.shared.owns(playback) { playback.interrupt() }
    else { playback.holdSpeed(false); playback.checkpoint() }
  }
  private func setVoiceBackground(_ value: Bool) {
    guard let session=playback.session, !savingVoiceBackground, !incognito, !obscured else {return}
    savingVoiceBackground=true
    Task {
      defer {savingVoiceBackground=false}
      do {
        try await session.setVoiceBackgroundEnabled(value)
        NotificationCenter.default.post(name:VoiceRemoteControls.preferenceChanged, object:NSNumber(value:value))
        voiceBackgroundError=false
      } catch {voiceBackgroundError=true}
    }
  }
  /// Keep navigation and episode selection on separate rows so line and
  /// chat menus cannot push the title or the back action out of bounds.
  private var playlistStrip: some View {
    HStack(spacing: 8) {
      Button { leaveForPlaylistItem(playlistPrevious) } label: {
        TransportIcon(symbol: "backward.end.fill")
      }.accessibilityLabel(Text(tr("上一集"))).disabled(playlistPrevious == nil)
      Menu {
        ForEach(playlistItems) { item in
          Button { leaveForPlaylistItem { choosePlaylistItem?(item.id) } } label: {
            if item.id == key.workId { Label(item.title, systemImage: "checkmark") }
            else { Text(item.title) }
          }.disabled(item.id == key.workId)
        }
      } label: {
        HStack(spacing: 8) {
          Image(systemName: "list.bullet").foregroundStyle(NextTheme.tint(scheme))
          Text(tr("播放列表")).lineLimit(1)
          if let current = playlistItems.firstIndex(where: { $0.id == key.workId }) {
            Text(String(current + 1) + " / " + String(playlistItems.count))
              .foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
          }
          Image(systemName: "chevron.down").font(.caption2.bold())
        }.font(.subheadline.weight(.semibold))
          .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
      }.accessibilityLabel(Text(tr("播放列表")))
      Button { leaveForPlaylistItem(playlistNext) } label: {
        TransportIcon(symbol: "forward.end.fill")
      }.accessibilityLabel(Text(tr("下一集"))).disabled(playlistNext == nil)
    }.buttonStyle(.plain).disabled(transitioned)
      .padding(.horizontal, 6).parkGlass(radius: 22)
      .frame(maxWidth: 660).padding(.horizontal, ParkGap.page).padding(.bottom, 8)
  }

  private var header: some View {
      HStack(spacing: 6) {
        if showBack {
          ParkBack(tr("返回"), allowsSwipe: !playback.saveFailed) {
            playback.interrupt()
            Task { if await playback.checkpoint()?.value != false { back() } }
          }.keyboardShortcut(.cancelAction)
        }
        if voiceAudio {
          Text(tr(bundle == nil ? "音声" : "离线播放")).font(.headline).frame(maxWidth: .infinity)
        } else {
          Text(title).font(.headline).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
        }
        if voiceInfo != nil && !tracks.isEmpty {
          Button { showingVoiceInfo = true } label: { ParkControlIcon(symbol: "info.circle") }
            .parkRoundButton().accessibilityLabel(Text(tr("作品详情")))
        }
        if playing91Work != nil {
          Button {
            guard playing91Work != nil, !playback.presentingFullScreen else { return }
            playback.interrupt()
            showingOriginalPlayer = true
          } label: { ParkControlIcon(symbol: "globe") }
            .parkRoundButton().accessibilityLabel(Text(tr("在应用内查看原页")))
            .accessibilityIdentifier("movie-open-original")
            .disabled(changing || transitioned || obscured || phase != .active)
        }
        if postAttachment == nil, chat.area != nil, chat.configuredKey == key,
           let session = playback.session, playback.player != nil, !playback.failed {
          MovieChatControls(chat: chat, session: session, enabled: $chatEnabled, tr: tr, retry: { chatRetry += 1 })
        }
        let lines = playback.options
        let rows = MovieLines.menuIndices(in: lines, selected: playback.selectedLine, live: liveStream)
        if rows.count > 1, let selected = playback.selectedLine, lines.indices.contains(selected) {
          Menu {
            ForEach(rows, id: \.self) { index in
              Button(lines[index].label) {
                guard selected != index, !changing, playback.options.indices.contains(index),
                      playback.options[index].label == lines[index].label else { return }
                let choice = MovieLines.Choice(index: index, label: lines[index].label)
                changing = true
                let shouldPlay = playback.failed || playback.player?.timeControlStatus != .paused
                let seconds = liveStream ? nil : playback.player?.currentTime().seconds
                let generation = playback.identity
                playback.interrupt()
                let saved = playback.checkpoint()
                Task {
                  defer { changing = false }
                  if await saved?.value != false, generation == playback.identity {
                    resumeAfterSwitch = shouldPlay
                    switchOffset = seconds.flatMap { $0.isFinite && $0 > 0 && $0 < 315576000 ? Int64($0 * 1000) : nil }
                    line = choice
                    retry += 1
                  }
                }
              }
            }
          } label: {
            HStack(spacing: 6) {
              Image(systemName: "slider.horizontal.3").font(.system(size: 17, weight: .semibold))
              if !textSize.isAccessibilityCategory && !lines[selected].label.isEmpty {
                Text(lines[selected].label).font(.subheadline.weight(.semibold)).lineLimit(1)
              }
            }.padding(.horizontal, 12)
              .frame(minWidth: 44, maxWidth: textSize.isAccessibilityCategory ? 44 : 124, minHeight: 44)
              .foregroundStyle(NextTheme.tint(scheme)).contentShape(Capsule())
          }.buttonStyle(.plain).parkFilterPill(active: false)
            .accessibilityLabel(Text(lines[selected].label.isEmpty ? tr("更多") : lines[selected].label))
            .disabled(changing)
        }
      }.parkHeader()
  }

  var body: some View {
    VStack(spacing: 0) {
      header
      if playlistPermission != nil { playlistStrip }
      if let work = inline91Work, let library, let session = playback.session {
        original91(session: session, library: library, work: work, inline: true)
      } else if playback.failed {
        ScrollView {
          VStack(spacing: 18) {
            ParkGlyph(name: voiceAudio ? "headphones" : "play.slash.fill", tint: NextTheme.tint(scheme), size: 64)
            if let page = playback.confirmation {
              Text(tr("站点需要在浏览器中确认后访问")).font(.headline)
              MovieConfirmationButton(page: page, autoPrompted: $autoPrompted, tr: tr) { retry += 1 }
            } else {
              Text(tr(playback.failureMessage ?? "媒体播放失败")).font(.headline)
            }
            if let site = playback.loginSite, let session = playback.session, let library {
              ParkAdaptiveActions {
                SiteLoginAction(session: session, library: library, site: site, locale: playback.loginLocale,
                                tr: tr, resume: { retry += 1 })
                Button(action: retryPlayback) {
                  Label(tr("重试"), systemImage: "arrow.clockwise").frame(maxWidth: .infinity)
                }.parkSecondary().controlSize(.large)
              }
            } else if (playback.originalPlayer != nil || playback.original91Work != nil) && playback.confirmation == nil {
              ParkAdaptiveActions {
                Button { showingOriginalPlayer = true } label: {
                  Label(tr(playback.original91Work == nil ? "打开原站" : "在应用内查看原页"),
                        systemImage: "globe").frame(maxWidth: .infinity)
                }.parkPrimary().accessibilityIdentifier("movie-open-original")
                Button(action: retryPlayback) {
                  Label(tr("重试"), systemImage: "arrow.clockwise").frame(maxWidth: .infinity)
                }.parkSecondary().controlSize(.large)
              }
            } else {
              Button(action: retryPlayback) { Label(tr("重试"), systemImage: "arrow.clockwise") }.parkPrimary()
            }
          }.multilineTextAlignment(.center).padding(28).frame(maxWidth: 480).nextTransportPanel()
            .padding().padding(.top, 30).frame(maxWidth: .infinity)
        }
      } else if let web = playback.web {
        IsolatedSitePage(
          policy: .video(web), suspended: playback.webPaused || obscured || phase != .active,
          ready: $webReady, failed: $webFailed
        )
        .allowsHitTesting(
          webReady && !webFailed && !playback.webPaused && !obscured && phase == .active)
        if webFailed {
          Button { retry += 1 } label: { Label(tr("媒体播放失败") + " · " + tr("重试"), systemImage: "arrow.clockwise") }.parkSecondary()
        } else if !webReady {
          ProgressView()
        } else if playback.webPaused {
          Button { playback.startWeb() } label: { Label(tr("播放"), systemImage: "play.fill") }.parkPrimary().disabled(obscured || phase != .active)
        }
      } else if let player = playback.player {
        playerContent(player)
        if playback.saveFailed {
          Button { playback.checkpoint() } label: {
            Label(tr("保存失败，请重试"), systemImage: "arrow.clockwise")
          }.parkSecondary()
        }
      } else {
        ProgressView(tr("加载中…")).frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }
    .nextCanvas().tint(NextTheme.tint(scheme))
    .sheet(isPresented: $showingOriginalPlayer) {
      if let library, let session = playback.session, let choices = playback.originalPlayer {
        OriginalMoviePlayer(session: session, library: library, choices: choices, tr: tr) { showingOriginalPlayer = false }
      } else if let library, let session = playback.session, let work = playback.original91Work ?? playing91Work {
        original91(session: session, library: library, work: work, inline: false)
      }
    }
    .onChange(of: playing91Work) { previous, current in
      if previous != nil && previous != current { showingOriginalPlayer = false }
    }
    .sheet(isPresented: $showingVoiceInfo) {
      if let voiceInfo {
        VoiceInformationPage(info: voiceInfo, key: key, session: incognito ? nil : playback.session, track: title,
          offline: bundle != nil, tr: tr, close: { showingVoiceInfo = false })
      }
    }
    .onChange(of: key) { _, _ in autoPrompted = false }
    .task(id: request) {
      guard !Task.isCancelled else { return }
      if loadedRequest == request, playback.player != nil || playback.originalPlayer != nil || playback.original91Work != nil { return }
      loadedRequest = request
      webReady = false
      webFailed = false
      let requestedMS = switchOffset ?? (tracks.isEmpty ? nil : voiceTimeline?.requestedOffset(key.chapterId))
      switchOffset = nil
      await playback.load(
        key: key, title: title, incognito: incognito, library: library, postAttachment: postAttachment,
        bundle: bundle, recording: recording, line: line,
        playlistPermission: playlistPermission, initialOffsetMS: requestedMS, liveStream: liveStream,
        startedOnDetail91: retry == 0 && playOnOpen && launched91?.started == true && launched91?.work == key.workId,
        playbackStore: playbackStore)
      guard !Task.isCancelled else{return}
      if let state=voiceTimeline, !tracks.isEmpty, let player=playback.player {
        if let seconds=player.currentItem?.duration.seconds {state.length(key.chapterId,seconds)}
        if let requestedMS {state.acknowledge(key.chapterId,ms:requestedMS)}
      }
      if voiceAudio, let opened=playback.session {
        let value=(try? await opened.voiceBackgroundEnabled()) ?? false
        guard !Task.isCancelled, playback.session === opened else{return}
        voiceBackground=value;syncVoiceControls()
      }
    }
    .task(id: playback.player) {
      guard let active = playback.player else { return }
      while !Task.isCancelled && !playback.failed {
        do { try await Task.sleep(for: .seconds(3)) } catch { return }
        guard playback.player === active else { return }
        playback.tick()
      }
    }
    .onChange(of: playback.player) { _, player in
      guard let player else { return }
      let shouldPlay = resumeAfterSwitch ?? playOnOpen
      resumeAfterSwitch = nil
      if voiceAudio, let voiceTimeline, #available(iOS 16.0, macOS 13.0, *) {
        player.defaultRate = voiceTimeline.rate
      }
      #if os(iOS)
      if !voiceAudio { MovieAudioMix.apply(to: player) }
      if playing91Work != nil, let start = playback.start91 {
        if shouldPlay && !obscured && phase == .active { start.start(player) }
        return
      }
      #endif
      if shouldPlay && !obscured && phase == .active { player.play() }
    }
    .onChange(of: phase) { _, value in if value != .active { leavingForeground() } else {syncVoiceControls()} }
    .onReceive(NotificationCenter.default.publisher(for:.parkPlaybackFocusClaimed)) { event in
      if let owner=event.object as? MoviePlayback, owner === playback { syncVoiceControls() }
      else { VoiceRemoteControls.shared.end(playback) }
    }
    .onReceive(NotificationCenter.default.publisher(for:VoiceRemoteControls.preferenceChanged)) { event in
      guard voiceAudio,let value=event.object as? NSNumber else{return}
      voiceBackground=value.boolValue;syncVoiceControls()
      if !voiceBackground && phase != .active { playback.interrupt() }
    }
    .onReceive(NotificationCenter.default.publisher(for: .AVPlayerItemDidPlayToEndTime)) { event in
      guard playlistPermission != nil, phase == .active, !obscured, !showingOriginalPlayer,
            let item = event.object as? AVPlayerItem, playback.player?.currentItem === item else { return }
      leaveForPlaylistItem(playlistNext)
    }
    #if os(macOS)
      .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in leavingForeground() }
    #endif
    .onChange(of: obscured) { _, value in
      if value {
        playback.interrupt()
        caption = nil
        showingVoiceTimeline = false
      }
    }
    .onChange(of: incognito) { _, enabled in
      playback.setIncognito(enabled)
      voiceTimeline?.clear();showingQueue=false;showingVoiceTimeline=false;showingVoiceInfo=false;caption=nil
      if enabled && VoiceRemoteControls.shared.owns(playback) { playback.interrupt() } else {syncVoiceControls()}
    }
    #if os(iOS)
      .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification))
      { event in
        if (event.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue
          == AVAudioSession.InterruptionType.began.rawValue
        {
          playback.interrupt()
        }
      }
    #endif
    .onDisappear {
      // A sheet can cover the reader in compact height. Returning from the
      // original player must not reissue a denied native media request.
      guard !playback.presentingFullScreen, !showingOriginalPlayer else { return }
      chat.stop()
      playback.close()
    }
  }

  private func playerContent(_ player: AVPlayer) -> some View {
    VStack(spacing: 0) {
      if voiceAudio {
        audioSurface(player)
          .background {
            if let state = voiceTimeline, let item = player.currentItem, !tracks.isEmpty {
              // The player can become ready before the duration is known.
              // Observe the active item instead of trusting one initial sample.
              Color.clear.onReceive(item.publisher(for: \.duration, options: [.initial, .new])
                .map(\.seconds).filter { $0.isFinite && $0 > 0 }
                .removeDuplicates().receive(on: DispatchQueue.main)) { length in
                  guard playback.player === player, player.currentItem === item else { return }
                  state.length(key.chapterId, length)
                }.id(ObjectIdentifier(item))
            }
          }
      } else {
        movieSurface(player)
          #if os(macOS)
          .overlay { if playback.buffering { ProgressView().padding(14).parkGlass().allowsHitTesting(false) } }
          #endif
        if !tracks.isEmpty || !captions.isEmpty {
          ScrollView(.horizontal, showsIndicators: false) {
            audioActions(player).padding(.horizontal, ParkGap.page).padding(.vertical, 6)
          }.fixedSize(horizontal: false, vertical: true)
        }
      }
    }
    .onReceive(NotificationCenter.default.publisher(for: .AVPlayerItemFailedToPlayToEndTime, object: player.currentItem)) { event in
      guard playback.player === player, let item = event.object as? AVPlayerItem, player.currentItem === item else { return }
      playback.streamFailed()
    }
    .task(id: MovieChat.Configuration(player: ObjectIdentifier(player), key: key)) {
      guard !voiceAudio, postAttachment == nil, let library, let session = playback.session,
            bundle == nil, recording == nil else { return }
      await chat.configure(library, session: session, key: key)
    }
    .task(id: MovieChat.Connection(player: ObjectIdentifier(player), key: key, active: chatActive, retry: chatRetry)) {
      guard chatActive, let library, let session = playback.session else { chat.stop(); return }
      await chat.listen(library, session: session, key: key)
    }
    .overlay(alignment: .topTrailing) {
      if playback.temporarySpeed {
        Text("2×").monospacedDigit().padding(10).parkGlass()
          .padding().allowsHitTesting(false)
      }
    }
    .onReceive(NotificationCenter.default.publisher(for: .AVPlayerItemDidPlayToEndTime)) { event in
      guard !obscured, phase == .active, let item = event.object as? AVPlayerItem,
        item === player.currentItem, let index = tracks.firstIndex(where: { $0.id == key.chapterId }),
        index + 1 < tracks.count else { return }
      changeTrack(tracks[index + 1], play: true, offset:0)
    }
    .sheet(isPresented: $showingQueue) {
      ErokoSheet(title: tr("播放列表"), closeTitle: tr("关闭"), close: { showingQueue = false }) {
        EmptyView()
      } content: {
        ScrollViewReader { proxy in
          List(tracks) { track in
            Button {
              showingQueue = false
              if track.id != key.chapterId { changeTrack(track, offset: 0) }
            } label: {
              MediaFileLabel(name: track.name, kind: track.type, tr: tr, current: track.id == key.chapterId)
                .padding(.vertical, 5)
            }.buttonStyle(.plain).parkListRow().accessibilityAddTraits(track.id == key.chapterId ? .isSelected : []).id(track.id)
          }.parkInsetList().onAppear { proxy.scrollTo(key.chapterId, anchor: .center) }
        }
      }
    }
    .sheet(isPresented: $showingVoiceTimeline) {
      if let state = voiceTimeline, let choices = voiceCaptions, let session = playback.session {
        VoiceSequencePanel(state:state,tracks:tracks,current:key.chapterId,choices:choices,
          read:{ node in
            if let syncedCaption, syncedCaption.id == node.id { return syncedCaption.cues }
            return try await session.voiceCues(library, key: bundle ?? key, node: node.id)
          },
          now:{
            let t=player.currentTime().seconds
            return NextEngine.milliseconds(t) ?? 0
          },select:{id,ms in
            guard ms>=0,let target=tracks.first(where:{$0.id==id}) else{return}
            if id==key.chapterId { player.seek(to:CMTime(value:ms,timescale:1000),toleranceBefore:.zero,toleranceAfter:.zero) }
            else { showingVoiceTimeline = false; changeTrack(target,offset:ms) }
          },tr:tr,close:{showingVoiceTimeline=false})
      }
    }
    .sheet(item: $caption) { node in
      if let session = playback.session {
        VoiceCaptionPage(session: session, library: library, key: bundle ?? key, node: node, tr: tr,
          dismiss: { caption = nil }, seek: { milliseconds in
            player.seek(to: CMTime(value: milliseconds, timescale: 1000), toleranceBefore: .zero, toleranceAfter: .zero)
          }, now: { NextEngine.milliseconds(player.currentTime().seconds) ?? 0 },
          preloaded: syncedCaption?.id == node.id ? syncedCaption?.cues : nil,
          loaded: { cues in
            guard !obscured, playback.player === player else { return }
            syncedCaption = (node.id, cues)
          })
      }
    }
  }

  private var audioTitle: some View {
    VStack(alignment: .leading, spacing: 6) {
      if let index = tracks.firstIndex(where: { $0.id == key.chapterId }), tracks.count > 1 {
        Label(tr("当前曲目") + "   " + String(index + 1) + " / " + String(tracks.count), systemImage: "waveform")
          .font(.footnote.bold().monospacedDigit()).foregroundStyle(NextTheme.tint(scheme))
      }
      Text(mediaDisplayName(title)).font(.title2.bold()).lineLimit(3).truncationMode(.middle)
        .accessibilityAddTraits(.isHeader)
      let credit = [voiceInfo?.title == title ? nil : voiceInfo?.title,
                    voiceInfo?.authors.joined(separator: " · ")].compactMap { $0 }.filter { !$0.isEmpty }
      if !credit.isEmpty {
        Text(credit.joined(separator: "  ·  ")).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
      }
    }.multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
  }

  @ViewBuilder private func audioCaption(_ player: AVPlayer) -> some View {
    if !captionsOff, let syncedCaption, !syncedCaption.cues.isEmpty {
      TimelineView(.periodic(from: .now, by: 0.25)) { _ in
        let time = NextEngine.milliseconds(player.currentTime().seconds) ?? 0
        let text = syncedCaption.cues.voiceCueIndex(at: time).map { syncedCaption.cues[$0].text } ?? ""
        Text(verbatim: text).font(.body.weight(.medium)).multilineTextAlignment(.center)
          .lineLimit(2, reservesSpace: true).frame(maxWidth: .infinity)
          .accessibilityHidden(text.isEmpty)
      }
    }
  }

  private func audioPanel(_ player: AVPlayer, showCaption: Bool) -> some View {
    VStack(spacing: 12) {
      VStack(spacing: 6) {
        if showCaption { audioCaption(player) }
        VoiceTransport(player: player, buffering: playback.buffering, tr: tr,
                       previous: neighbor(-1), next: neighbor(1))
          .disabled(transitioned || phase != .active || obscured)
      }.padding(12).nextTransportPanel(24)
      VStack(spacing: 0) {
        audioActions(player).padding(.horizontal, 10).parkGlass(radius: 22)
        Divider().padding(.vertical, 5)
        Toggle(isOn: Binding(get: { voiceBackground && !incognito }, set: { setVoiceBackground($0) })) {
          Label(tr("后台播放"), systemImage: "headphones").font(.subheadline.weight(.medium))
        }.frame(minHeight: 46).toggleStyle(.switch)
          .disabled(incognito || obscured || savingVoiceBackground || playback.session == nil)
        if voiceBackgroundError { Text(tr("后台播放不可用")).font(.footnote) }
      }.padding(.horizontal, 14).padding(.vertical, 6).nextTransportPanel(20)
    }.frame(maxWidth: 520)
  }

  private func audioArtwork(in size: CGSize) -> some View {
    let side = max(0, min(406, size.width * 0.78, max(96, size.height * 0.4)))
    return VStack(spacing: 12) {
      VoiceArtwork(image: voiceInfo?.artwork, masked: voiceInfo?.masked == true, size: side)
      audioTitle
    }.frame(maxWidth: 520)
  }

  private func audioSurface(_ player: AVPlayer) -> some View {
    GeometryReader { geometry in
      let bounds = CGRect(origin: .zero, size: geometry.size)
      let fold = DisplayFold.read(in: geometry).flatMap { $0.isActive ? $0 : nil }
      let wide = bounds.width >= 680 && (bounds.width > bounds.height || bounds.width >= 860)
      let vertical = fold?.isVertical ?? wide
      let first = vertical ? CGRect(x: 0, y: 0, width: fold?.frame.minX ?? bounds.midX, height: bounds.height)
        : CGRect(x: 0, y: 0, width: bounds.width, height: fold?.frame.minY ?? 0)
      let start = vertical ? (fold?.frame.maxX ?? bounds.midX) : (fold?.frame.maxY ?? 0)
      let second = vertical ? CGRect(x: start, y: 0, width: bounds.width - start, height: bounds.height)
        : CGRect(x: 0, y: start, width: bounds.width, height: bounds.height - start)
      if (wide || fold != nil) && first.width >= 220 && second.width >= 304
          && first.height >= 148 && second.height >= 148 {
        ScrollView {
          VStack(spacing: 8) {
            audioArtwork(in: first.size)
            if !vertical { audioCaption(player) }
          }.padding(ParkGap.page).frame(maxWidth: .infinity, minHeight: first.height)
        }.parkScroll().frame(width: first.width, height: first.height)
          .position(x: first.midX, y: first.midY)
        ScrollView {
          audioPanel(player, showCaption: vertical).padding(ParkGap.page)
            .frame(maxWidth: .infinity, minHeight: second.height)
        }.parkScroll().frame(width: second.width, height: second.height)
          .position(x: second.midX, y: second.midY)
      } else {
        let pane = fold?.preferredPane(in: bounds) ?? bounds
        ScrollView {
          VStack(spacing: 14) {
            audioArtwork(in: pane.size)
            audioPanel(player, showCaption: true)
          }.padding(.horizontal, pane.width < 304 ? 6 : ParkGap.page).padding(.vertical, 14)
            .frame(maxWidth: .infinity, minHeight: pane.height)
        }.parkScroll().frame(width: pane.width, height: pane.height)
          .position(x: pane.midX, y: pane.midY)
      }
    }.tint(NextTheme.tint(scheme))
      .task(id: ObjectIdentifier(player)) {
        guard let node = captions.first, let session = playback.session, !obscured, !captionsOff,
              syncedCaption == nil else { return }
        // Use the same checked (or offline bundle) path as the transcript.
        guard let cues = try? await session.voiceCues(library, key: bundle ?? key, node: node.id),
              !Task.isCancelled, !obscured, syncedCaption == nil, playback.player === player else { return }
        syncedCaption = (node.id, cues)
      }
  }

  private func retryPlayback() {
    if liveStream, playback.confirmation == nil, let selected = playback.selectedLine,
       let mirror = MovieLines.nextMirror(in: playback.options, after: selected) {
      line = mirror
    }
    retry += 1
  }

  private func neighbor(_ step: Int) -> (() -> Void)? {
    guard let index = tracks.firstIndex(where: { $0.id == key.chapterId }), tracks.indices.contains(index + step),
          selectTrack != nil else { return nil }
    return { changeTrack(tracks[index + step], offset: 0) }
  }

  private func audioActions(_ player: AVPlayer) -> some View {
    HStack(spacing: 8) {
      if voiceAudio, #available(iOS 16.0, macOS 13.0, *) {
        VoiceRateMenu(player: player, title: tr("播放速度"), sequence: voiceTimeline)
        Spacer(minLength: 0)
      }
      if voiceTimeline != nil && voiceCaptions != nil && !tracks.isEmpty {
        Button { showingVoiceTimeline = true } label: { TransportIcon(symbol: "text.alignleft") }
          .accessibilityLabel(Text(tr("合并曲目时间轴与字幕")))
      }
      if !captions.isEmpty {
        Menu {
          ForEach(captions) { node in
            Button { captionsOff = false; caption = node } label: {
              if voiceAudio && !captionsOff && syncedCaption?.id == node.id {
                Label(node.name, systemImage: "checkmark")
              } else { Text(verbatim: node.name) }
            }
          }
          if voiceAudio {
            Button(tr("关闭")) { captionsOff = true }
          }
        } label: { TransportIcon(symbol: "captions.bubble") }.accessibilityLabel(Text(tr("字幕")))
      }
      if !tracks.isEmpty {
        Button { showingQueue = true } label: { TransportIcon(symbol: "music.note.list", active: true) }
          .accessibilityLabel(Text(tr("播放列表"))).disabled(transitioned)
      }
    }.buttonStyle(.plain).foregroundStyle(.primary)
  }

  @ViewBuilder private func movieSurface(_ player: AVPlayer) -> some View {
    #if os(iOS)
      MovieTouchPlayer(player: player, enabled: phase == .active && !obscured && !changing && !transitioned && !showingOriginalPlayer,
        automaticNowPlaying: !voiceAudio && !incognito && !obscured && !showingOriginalPlayer,
        chat: chatActive ? chat : nil, tr: tr, inMediaPager: inMediaPager, startup: playback.start91,
        fullScreenChanged: { [weak playback] in playback?.presentingFullScreen = $0 })
        .accessibilityIdentifier("movie-player")
    #else
      VideoPlayer(player: player)
        .overlay { if chatActive { MovieChatCanvas(chat: chat).allowsHitTesting(false) } }
        .accessibilityIdentifier("movie-player")
        .background(MovieMouseHold(enabled: phase == .active && !obscured, change: playback.holdSpeed))
        .background(MovieKeyboard(player: player, enabled: phase == .active && !obscured && !transitioned && !changing,
                                  pager: inMediaPager))
    #endif
  }

  private func leaveForPlaylistItem(_ action: (() -> Void)?) {
    guard !transitioned, let action else { return }
    transitioned = true
    playback.interrupt()
    Task {
      if await playback.checkpoint()?.value != false { action() }
      else { transitioned = false }
    }
  }

  private func changeTrack(_ track: VoiceNode, play: Bool? = nil, offset:Int64?=nil) {
    guard !transitioned, let selectTrack else { return }
    let resume = play ?? (playback.player?.timeControlStatus != .paused && playback.player != nil)
    transitioned = true
    playback.interrupt()
    Task {
      defer { transitioned = false }
      if await playback.checkpoint()?.value != false {
        voiceTimeline?.cancel();if let offset{voiceTimeline?.request(track.id,offset)}
        selectTrack(track, resume)
      }
    }
  }

}

#if os(iOS)
@MainActor private struct MovieTouchPlayer: UIViewControllerRepresentable {
  let player: AVPlayer
  let enabled: Bool
  let automaticNowPlaying: Bool
  let chat: MovieChat?
  var tr: (String) -> String = { $0 }
  var short = false
  var inMediaPager = false
  var startup: MovieStart91? = nil
  var inlineInsets: UIEdgeInsets = .zero
  let fullScreenChanged: (Bool) -> Void

  func makeUIViewController(context: Context) -> MoviePlayerController {
    MoviePlayerController()
  }

  func updateUIViewController(_ controller: MoviePlayerController, context: Context) {
    controller.configure(player: player, enabled: enabled, short: short, inMediaPager: inMediaPager, tr: tr,
                         nowPlaying: automaticNowPlaying, startup: startup, inlineInsets: inlineInsets, fullScreenChanged: fullScreenChanged)
    if let chat {
      if (controller.overlay as? UIHostingController<MovieChatCanvas>)?.rootView.chat !== chat {
        let canvas = UIHostingController(rootView: MovieChatCanvas(chat: chat))
        // MovieViewport already frames the canvas to the video, including its midpoint.
        canvas.safeAreaRegions = []
        controller.overlay = canvas
      }
    } else if controller.overlay != nil {
      controller.overlay = nil
    }
  }

  static func dismantleUIViewController(_ controller: MoviePlayerController, coordinator: ()) {
    controller.stop()
  }
}
#endif

#if os(macOS)
@MainActor private struct MovieKeyboard: View {
  let player: AVPlayer
  let enabled: Bool
  let pager: Bool

  var body: some View {
    ReaderKeyboard { code in
      guard enabled, let item = player.currentItem, item.status == .readyToPlay else { return false }
      let time = player.currentTime().seconds
      if code == 49 {
        if player.timeControlStatus == .paused {
          if item.duration.seconds.isFinite && time >= item.duration.seconds { player.seek(to: .zero) }
          player.play()
        } else { player.pause() }
        return true
      }
      guard !pager, code == 123 || code == 124, time.isFinite, item.duration.seconds.isFinite,
            item.duration.seconds > 0 else { return false }
      let next = max(0, min(item.duration.seconds, time + (code == 123 ? -10 : 10)))
      player.seek(to: CMTime(seconds: next, preferredTimescale: 600))
      return true
    }
  }
}

@MainActor private struct MovieMouseHold: NSViewRepresentable {
  let enabled: Bool
  let change: (Bool) -> Void

  func makeNSView(context: Context) -> Monitor { Monitor() }
  func updateNSView(_ view: Monitor, context: Context) {
    view.change = change
    view.enabled = enabled
    if !enabled { view.endHold() }
  }
  static func dismantleNSView(_ view: Monitor, coordinator: ()) { view.stop() }

  final class Monitor: NSView {
    var change: ((Bool) -> Void)?
    var enabled = false
    private var events: Any?
    private var timer: Timer?
    private var start: CGPoint?
    private var held = false

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      stop()
      guard let window else { return }
      NotificationCenter.default.addObserver(self, selector: #selector(resigned(_:)), name: NSWindow.didResignKeyNotification, object: window)
      events = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] event in
        self?.handle(event)
        return event
      }
    }

    private func handle(_ event: NSEvent) {
      if event.type == .leftMouseUp { endHold(); return }
      guard enabled, let window, event.window === window, window.isKeyWindow, window.attachedSheet == nil else { endHold(); return }
      let point = convert(event.locationInWindow, from: nil)
      guard visibleRect.contains(point) else { endHold(); return }
      if event.type == .leftMouseDragged {
        if let start, hypot(point.x - start.x, point.y - start.y) > 10 { endHold() }
        return
      }
      endHold()
      guard event.clickCount == 1, let content = window.contentView else { return }
      var hit = content.hitTest(content.convert(event.locationInWindow, from: nil))
      while let view = hit {
        if view is NSControl { return }
        hit = view.superview
      }
      start = point
      let wait = Timer(timeInterval: 0.45, target: self, selector: #selector(beginHold(_:)), userInfo: nil, repeats: false)
      timer = wait
      RunLoop.main.add(wait, forMode: .common)
    }

    @objc private func beginHold(_ sender: Timer) {
      guard sender === timer, start != nil, enabled, window?.isKeyWindow == true, NSEvent.pressedMouseButtons & 1 != 0 else { return }
      held = true
      change?(true)
    }

    @objc private func resigned(_ note: Notification) { endHold() }

    func endHold() {
      timer?.invalidate()
      timer = nil
      start = nil
      if held { held = false; change?(false) }
    }

    func stop() {
      endHold()
      NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
      if let events { NSEvent.removeMonitor(events); self.events = nil }
    }
  }
}
#endif

@available(iOS 16.0, macOS 13.0, *)
@MainActor private struct VoiceRateMenu: View {
  let player: AVPlayer
  let title: String
  let sequence: VoiceSequenceState?
  @State private var rate: Float = 1

  var body: some View {
    Menu {
      Picker(title, selection: $rate) {
        ForEach([0.5, 0.75, 1, 1.25, 1.5, 1.75, 2] as [Float], id: \.self) { speed in
          Text(String(format: "%g×", speed)).tag(speed)
        }
      }
    } label: {
      HStack(spacing: 6) {
        Image(systemName: "speedometer")
        Text(String(format: "%g×", rate)).font(.subheadline.bold()).monospacedDigit()
      }.frame(minWidth: 64, minHeight: 44).contentShape(Rectangle())
    }.accessibilityLabel(Text(title)).accessibilityValue(Text(String(format: "%g×", rate)))
      .onAppear { rate = player.defaultRate }
      .onChange(of: rate) { _, value in
        sequence?.rate = value
        player.defaultRate = value
        if player.timeControlStatus != .paused { player.rate = value }
      }
  }
}

/// Keep the playback clock isolated from artwork, metadata and the rest of the reader.
@MainActor private struct VoiceTransport: View {
  let player: AVPlayer
  let buffering: Bool
  let tr: (String) -> String
  let previous: (() -> Void)?
  let next: (() -> Void)?
  @State private var current: Double = 0
  @State private var paused = true

  private static let intervalDescription: String = {
    let formatter = DateComponentsFormatter()
    formatter.allowedUnits = [.second]
    formatter.unitsStyle = .full
    return formatter.string(from: 15) ?? "00:15"
  }()

  private func seek(_ value: Double, limit: Double) {
    guard value.isFinite, limit > 0 else { return }
    player.seek(to: CMTime(seconds: min(limit, max(0, value)), preferredTimescale: 1000),
                toleranceBefore: .zero, toleranceAfter: .zero)
  }

  var body: some View {
    let length = player.currentItem?.duration.seconds ?? 0
    let limit = length.isFinite && length > 0 && length < 315576000 ? length : 0
    VStack(spacing: 10) {
        NextTimeRail(current: current, duration: limit, title: tr("当前曲目"), remaining: true) { target in
          seek(target, limit: limit)
        }
        HStack(spacing: 0) {
          Button { previous?() } label: { ParkControlIcon(symbol: "backward.end.fill") }
            .parkRoundButton().disabled(previous == nil).accessibilityLabel(Text(tr("上一集")))
          Spacer(minLength: 0)
          Button { seek(player.currentTime().seconds - 15, limit: limit) } label: { ParkControlIcon(symbol: "gobackward.15") }
            .parkRoundButton().disabled(limit == 0).accessibilityLabel(Text("− " + Self.intervalDescription)).accessibilityIdentifier("voice-rewind")
          Spacer(minLength: 0)
          Button {
            if player.timeControlStatus == .paused {
              if limit > 0, player.currentTime().seconds >= limit - 0.05 { seek(0, limit: limit) }
              player.play()
            } else { player.pause() }
          } label: {
            ZStack {
              if buffering { ProgressView().tint(.white) }
              else {
                Image(systemName: paused ? "play.fill" : "pause.fill").font(.system(size: 27, weight: .bold))
                  .foregroundStyle(.white).offset(x: paused ? 1.5 : 0)
              }
            }.frame(width: 68, height: 68).contentShape(Circle())
              .parkGlass(in: Circle(), interactive: true, tint: NextTheme.accent)
          }.accessibilityLabel(Text(tr(paused ? "播放" : "暂停"))).accessibilityIdentifier("voice-toggle")
            .keyboardShortcut(.space, modifiers: [])
          Spacer(minLength: 0)
          Button { seek(player.currentTime().seconds + 15, limit: limit) } label: { ParkControlIcon(symbol: "goforward.15") }
            .parkRoundButton().disabled(limit == 0).accessibilityLabel(Text("+ " + Self.intervalDescription)).accessibilityIdentifier("voice-forward")
          Spacer(minLength: 0)
          Button { next?() } label: { ParkControlIcon(symbol: "forward.end.fill") }
            .parkRoundButton().disabled(next == nil).accessibilityLabel(Text(tr("下一集")))
        }.buttonStyle(.plain)
    }
    .background {
      HStack {
        Button(tr("后退 10 秒")) { seek(player.currentTime().seconds - 10, limit: limit) }
          .keyboardShortcut(.leftArrow, modifiers: [])
        Button(tr("前进 10 秒")) { seek(player.currentTime().seconds + 10, limit: limit) }
          .keyboardShortcut(.rightArrow, modifiers: [])
      }.hidden().accessibilityHidden(true)
    }
    .onReceive(player.publisher(for: \.timeControlStatus).receive(on: DispatchQueue.main)) { status in
      paused = status == .paused
    }
    .task(id: ObjectIdentifier(player)) {
      // Follow media time, including seeks while paused, without a wall-clock timer.
      current = player.currentTime().seconds
      let (changes, sink) = AsyncStream<Double>.makeStream(bufferingPolicy: .bufferingNewest(1))
      let observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 3), queue: .main) {
        sink.yield($0.seconds)
      }
      defer { player.removeTimeObserver(observer) }
      for await position in changes {
        guard !Task.isCancelled else { return }
        current = position
      }
    }
  }
}
