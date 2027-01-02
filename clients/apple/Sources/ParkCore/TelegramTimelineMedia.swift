import AVFoundation
import Foundation
import UniformTypeIdentifiers
import WebKit

/// A short-lived reader for one user-selected attachment. The Web K media
/// address never leaves the isolated content world, even for AVPlayer seeks.
@MainActor public final class TelegramTimelineMedia: NSObject, @preconcurrency AVAssetResourceLoaderDelegate {
    private weak var view: WKWebView?
    private let chat: TelegramWeb.JoinedChat
    private let mid: String
    private let index: Int
    private let attachmentID: String?
    private let sharedMedia: Bool
    private var requestedViewer = false
    private var viewerBound = false
    private var restrictionSince: ContinuousClock.Instant?
    private let key = UUID().uuidString
    private var stopped = false
    private var activePlayer: AVPlayer?
    private var jobs = [ObjectIdentifier: Task<Void, Never>]()
    private var length: Int64 = 0
    private var type: String?
    nonisolated static let chunkSize = 256 * 1024
    // Only the current, user-approved page window owns these JPEGs. A hit
    // still needs a live, unrestricted viewer of exactly the same blob.
    @MainActor public final class PhotoCache {
        fileprivate final class Photo {
            let token: String
            let bytes: Data
            init(token: String, bytes: Data) { self.token = token; self.bytes = bytes }
        }
        fileprivate let entries = NSCache<NSString, Photo>()
        public init() {
            entries.countLimit = 8
            entries.totalCostLimit = 8 * 1024 * 1024
        }
    }

    public init(view: WKWebView, chat: TelegramWeb.JoinedChat, mid: String, index: Int, attachmentID: String? = nil,
                sharedMedia: Bool = false) {
        self.view = view
        self.chat = chat
        self.mid = mid
        self.index = index
        self.attachmentID = attachmentID
        self.sharedMedia = sharedMedia
        super.init()
    }

    public func stop() {
        guard !stopped else { return }
        stopped = true
        activePlayer?.pause()
        activePlayer?.replaceCurrentItem(with: nil)
        activePlayer = nil
        for job in jobs.values { job.cancel() }
        jobs.removeAll()
        abort(nil)
        closeViewer()
    }

    private func closeViewer() {
        if requestedViewer, let view, view.configuration.websiteDataStore.identifier == TelegramWeb.profile,
           let url = view.url, TelegramWeb.allows(url) {
            view.callAsyncJavaScript(Self.viewerScript,
                arguments: ["expectedID": chat.id, "member": attachmentID ?? mid, "closing": true],
                in: nil, in: .page, completionHandler: nil)
        }
    }

    private func abort(_ job: String?) {
        guard let view, view.configuration.websiteDataStore.identifier == TelegramWeb.profile,
              let url = view.url, TelegramWeb.allows(url) else { return }
        view.callAsyncJavaScript(#"""
            if (!jobKey) globalThis.eroTimelineViewers?.delete(streamKey);
            const sessions = globalThis.eroTimelineStreams;
            const session = sessions?.get(streamKey);
            if (!session) return;
            if (jobKey) { session.jobs.get(jobKey)?.abort(); return; }
            sessions.delete(streamKey);
            for (const controller of session.jobs.values()) controller.abort();
            """#, arguments: ["streamKey": key, "jobKey": job ?? ""], in: nil, in: .defaultClient,
            completionHandler: nil)
    }

    // Most state changes arrive in the first few frames. Back off when Web K
    // is downloading a file, without shortening the slow-network deadlines.
    private func wait(since start: ContinuousClock.Instant, downloading: Bool = false) async throws {
        let elapsed = start.duration(to: .now)
        let delay = elapsed < .milliseconds(300) ? 50 : elapsed < .seconds(1) ? 100 :
            downloading && elapsed >= .seconds(3) ? 500 : 200
        try await Task.sleep(for: .milliseconds(delay))
    }

    // Resolve the exact member before requesting its viewer. A web album
    // can change order while a new message is added or an older one removed.
    private func prepare(movie: Bool) async throws {
        let started = ContinuousClock.now
        var deadline = started.advanced(by: .seconds(5))
        while ContinuousClock.now < deadline {
            let result = try await read(operation: movie ? "prepareMovie" : "preparePhoto", allowPlay: true)
            if result["waiting"] as? Bool != true { return }
            let downloading = movie && result["preloading"] as? Bool == true
            if downloading { deadline = started.advanced(by: .seconds(30)) }
            try await wait(since: started, downloading: downloading)
        }
        throw URLError(.resourceUnavailable)
    }

    public func image(cache: PhotoCache? = nil) async throws -> Data {
        try await prepare(movie: false)
        let identity = "\(chat.id)/\(mid)/\(attachmentID ?? String(index))" as NSString
        let cached = cache?.entries.object(forKey: identity)
        // Web K often inserts the attachment before its image finishes decoding.
        let started = ContinuousClock.now
        while started.duration(to: .now) < .seconds(8) {
            let result = try await read(operation: "image", allowPlay: started.duration(to: .now) >= .milliseconds(1400),
                                        photoToken: cached?.token ?? "")
            if result["waiting"] as? Bool == true {
                try await wait(since: started)
                continue
            }
            if let cached, viewerBound, result["reuse"] as? Bool == true { return cached.bytes }
            guard let encoded = result["data"] as? String else { throw URLError(.cannotDecodeContentData) }
            let data = try await Task.detached {
                guard encoded.utf8.count <= 6_000_000, let data = Data(base64Encoded: encoded),
                      data.starts(with: [0xff, 0xd8, 0xff]) else { throw URLError(.cannotDecodeContentData) }
                return data
            }.value
            try Task.checkCancellation()
            guard !stopped else { throw CancellationError() }
            if viewerBound, result["cacheable"] as? Bool == true {
                cache?.entries.setObject(.init(token: key, bytes: data), forKey: identity, cost: data.count)
            }
            return data
        }
        throw URLError(.timedOut)
    }

    public func player() async throws -> AVPlayer {
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        if let activePlayer { return activePlayer }
        do {
            try await prepare(movie: true)
            // When Web K cannot stream, it only assigns the blob after the
            // download completes. Give that step time, but don't wait a minute
            // for a missing viewer or a tap that never reached its target.
            let started = ContinuousClock.now
            var deadline = started.advanced(by: .seconds(10))
            var firstAttempt = true
            while ContinuousClock.now < deadline {
                // Fetch one useful startup block. Only the 32-byte format
                // probe crosses into Swift before AVPlayer asks for data.
                let info = try await read(operation: "open", allowPlay: firstAttempt, count: 64 * 1024)
                firstAttempt = false
                if info["waiting"] as? Bool == true {
                    if info["awaitingSource"] as? Bool == true && viewerBound {
                        deadline = started.advanced(by: .seconds(60))
                    }
                    try await wait(since: started, downloading: true)
                    continue
                }
                guard let size = info["size"] as? Int64, size > 0, size <= 4_294_967_296,
                      let bytes = Self.decode(info, start: 0, count: 32, length: size),
                      let identifier = Self.movieType(bytes) else { throw URLError(.cannotDecodeContentData) }
                length = size
                type = identifier
                let asset = AVURLAsset(url: URL(string: "eroko-telegram://media/" + key + "/item.mp4")!)
                asset.resourceLoader.setDelegate(self, queue: .main)
                let item = AVPlayerItem(asset: asset)
                item.preferredForwardBufferDuration = 3
                let player = AVPlayer(playerItem: item)
                player.allowsExternalPlayback = false
                activePlayer = player
                return player
            }
            throw URLError(.timedOut)
        } catch {
            abort(nil)
            throw error
        }
    }

    static func movieType(_ data: Data) -> String? {
        guard data.count >= 12, data[4..<8].elementsEqual("ftyp".utf8) else { return nil }
        let brand = String(decoding: data[8..<12], as: UTF8.self)
        switch brand {
        case "qt  ": return UTType.quickTimeMovie.identifier
        case "M4V ", "M4VH", "M4VP": return UTType.mpeg4Movie.identifier
        case "isom", "avc1", "mp41", "mp42", "dash", "MSNV", "hvc1", "hev1": return UTType.mpeg4Movie.identifier
        default: return brand.wholeMatch(of: /iso[2-9]/) != nil ? UTType.mpeg4Movie.identifier : nil
        }
    }

    static func decode(_ result: [String: Any], start: Int64, count: Int, length: Int64) -> Data? {
        guard start >= 0, start < length, (1...chunkSize).contains(count),
              result["size"] as? Int64 == length, result["start"] as? Int64 == start,
              let encoded = result["data"] as? String else { return nil }
        return decodeChunk(encoded, count: count, remaining: length - start)
    }

    nonisolated static func decodeChunk(_ encoded: String, count: Int, remaining: Int64) -> Data? {
        guard (1...chunkSize).contains(count), encoded.utf8.count <= (count + 2) / 3 * 4,
              let bytes = Data(base64Encoded: encoded), !bytes.isEmpty, bytes.count <= count,
              Int64(bytes.count) <= remaining else { return nil }
        return bytes
    }

    private func movieChunk(start: Int64, count: Int) async throws -> Data {
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        guard start >= 0, start < length, (1...Self.chunkSize).contains(count) else { throw URLError(.badURL) }
        let result: [String: Any]
        do {
            result = try await read(operation: "range", start: start, count: count)
        } catch {
            if stopped || Task.isCancelled { throw CancellationError() }
            throw error
        }
        let remaining = length - start
        guard result["size"] as? Int64 == length, result["start"] as? Int64 == start,
              let encoded = result["data"] as? String,
              let bytes = await Task.detached(operation: {
                  Self.decodeChunk(encoded, count: count, remaining: remaining)
              }).value else { throw URLError(.cannotDecodeContentData) }
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        return bytes
    }

    /// The selected movie must already be open. Finish importing the local
    /// file inside the callback, as it is removed immediately afterwards.
    public func withMovieFile(_ use: @MainActor (URL) async throws -> Void,
                              progress: @MainActor (Double) -> Void) async throws {
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        guard activePlayer != nil, let type, length > 0 else { throw URLError(.resourceUnavailable) }
        let suffix = type == UTType.quickTimeMovie.identifier ? "mov" : "mp4"
        try await MovieFile().write(length: length, suffix: suffix, next: { start, count in
            try await self.movieChunk(start: start, count: count)
        }, progress: { fraction in
            try Task.checkCancellation()
            guard !self.stopped else { throw CancellationError() }
            progress(fraction)
        }, use: { file in
            try Task.checkCancellation()
            guard !self.stopped else { throw CancellationError() }
            try await use(file)
        })
    }

    // Keep disk access off the main actor. Only one bounded range is in flight
    // per export, and neither its path nor its name contains chat information.
    actor MovieFile {
        func write(length: Int64, suffix: String, next: @MainActor (Int64, Int) async throws -> Data,
                   progress: @MainActor (Double) throws -> Void,
                   use: @MainActor (URL) async throws -> Void) async throws {
            try Task.checkCancellation()
            guard (1...4_294_967_296).contains(length), suffix == "mp4" || suffix == "mov" else {
                throw URLError(.badURL)
            }
            let files = FileManager.default
            let root = files.temporaryDirectory
            let space = try root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey,
                                                          .volumeAvailableCapacityKey])
            let available = space.volumeAvailableCapacityForImportantUsage ?? space.volumeAvailableCapacity.map { Int64($0) }
            if let available, available < length { throw CocoaError(.fileWriteOutOfSpace) }
            let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try files.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? files.removeItem(at: folder) }
            let partial = folder.appendingPathComponent("video.part")
            let movie = folder.appendingPathComponent("video").appendingPathExtension(suffix)
            try Data().write(to: partial, options: [.atomic, .completeFileProtection])
            let writer = try FileHandle(forWritingTo: partial)
            do {
                var offset: Int64 = 0, reported: Int64 = 0
                try await progress(0)
                while offset < length {
                    try Task.checkCancellation()
                    let count = Int(min(Int64(TelegramTimelineMedia.chunkSize), length - offset))
                    let bytes = try await next(offset, count)
                    try Task.checkCancellation()
                    guard !bytes.isEmpty, bytes.count <= count else { throw URLError(.cannotDecodeContentData) }
                    try writer.write(contentsOf: bytes)
                    offset += Int64(bytes.count)
                    if offset - reported >= length / 100 || offset == length {
                        try await progress(Double(offset) / Double(length))
                        reported = offset
                    }
                }
                guard try writer.offset() == UInt64(length) else { throw CocoaError(.fileWriteUnknown) }
                try writer.close()
            } catch {
                try? writer.close()
                throw error
            }
            try Task.checkCancellation()
            try files.moveItem(at: partial, to: movie)
            try await use(movie)
        }
    }

    public func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                               shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        guard !stopped, let type, request.request.url == URL(string: "eroko-telegram://media/" + key + "/item.mp4")
        else { return false }
        if let info = request.contentInformationRequest {
            info.contentType = type
            info.contentLength = length
            info.isByteRangeAccessSupported = true
        }
        guard let range = request.dataRequest else { request.finishLoading(); return true }
        let id = ObjectIdentifier(request)
        jobs[id] = Task { @MainActor [weak self] in
            guard let self else { request.finishLoading(with: CancellationError()); return }
            defer { jobs[id] = nil }
            do {
                let start = range.requestedOffset
                guard start >= 0, start <= length, range.requestedLength >= 0 else { throw URLError(.badURL) }
                let end = range.requestsAllDataToEndOfResource ? length :
                    start + min(Int64(range.requestedLength), length - start)
                var offset = max(start, range.currentOffset)
                while offset < end {
                    try Task.checkCancellation()
                    guard !stopped, !request.isCancelled else { throw CancellationError() }
                    let count = Int(min(Int64(Self.chunkSize), end - offset))
                    let bytes = try await movieChunk(start: offset, count: count)
                    guard !request.isCancelled else { throw CancellationError() }
                    range.respond(with: bytes)
                    offset += Int64(bytes.count)
                }
                if !request.isCancelled { request.finishLoading() }
            } catch {
                if !request.isCancelled { request.finishLoading(with: error) }
            }
        }
        return true
    }

    public func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel request: AVAssetResourceLoadingRequest) {
        jobs.removeValue(forKey: ObjectIdentifier(request))?.cancel()
    }

    private func read(operation: String, allowPlay: Bool = false, start: Int64 = 0, count: Int = 0,
                      photoToken: String = "")
        async throws -> [String: Any] {
        try Task.checkCancellation()
        guard !stopped, let view, !view.isLoading,
              view.configuration.websiteDataStore.identifier == TelegramWeb.profile,
              TelegramWeb.chatURL(id: chat.id) != nil, mid.wholeMatch(of: /[1-9][0-9]{0,15}/) != nil,
              (0..<10).contains(index), let url = view.url, TelegramWeb.allows(url) else {
            throw URLError(.userAuthenticationRequired)
        }
        let job = UUID().uuidString
        var approved = false
        if requestedViewer {
            // The page may only confirm which selected media viewer is open.
            // Addresses, pixels and transport stay in the isolated world.
            let state = try await view.callAsyncJavaScript(Self.viewerScript,
                arguments: ["expectedID": chat.id, "member": attachmentID ?? mid, "closing": false],
                in: nil, contentWorld: .page) as? String
            try Task.checkCancellation()
            guard view.url == url, !stopped else { throw CancellationError() }
            // Web K initially disables saving while it checks the selected post.
            // No bytes may leave the page during that interval.
            if state == "restricted" {
                let since = restrictionSince ?? .now
                restrictionSince = since
                if viewerBound || since.duration(to: .now) >= .seconds(3) { throw SourceFailure.AccessDenied }
                return ["waiting": true]
            }
            if state == "mismatch" || (viewerBound && state != "matched") { throw URLError(.resourceUnavailable) }
            approved = state == "matched"
        }
        let viewerApproved = approved
        return try await withTaskCancellationHandler {
            let script = TelegramWeb.timelineDOM + (sharedMedia ? TelegramWeb.gridDOM : "") + Self.mediaScript
            let result = try await view.callAsyncJavaScript(script,
                arguments: ["expectedID": chat.id, "expectedGroup": chat.isGroup,
                            "fragment": url.fragment(percentEncoded: true) ?? "",
                            "mediaMid": mid, "mediaIndex": index, "operation": operation, "isGrid": sharedMedia,
                            "selectedMember": attachmentID ?? "", "viewerApproved": viewerApproved,
                            "requestedViewer": requestedViewer, "viewerBound": viewerBound,
                            "allowPlay": allowPlay, "byteStart": start, "byteCount": count, "photoToken": photoToken,
                            "streamKey": key, "jobKey": job], in: nil, contentWorld: .defaultClient)
            // A swipe may have stopped this item while Web K handled the tap.
            if (result as? [String: Any])?["requested"] as? Bool == true {
                requestedViewer = true
                if stopped { closeViewer() }
            }
            try Task.checkCancellation()
            guard !stopped, !view.isLoading, view.url == url else { throw URLError(.resourceUnavailable) }
            guard let response = result as? [String: Any] else {
                throw URLError(operation == "open" ? .cannotLoadFromNetwork : .resourceUnavailable)
            }
            if response["restricted"] as? Bool == true { throw SourceFailure.AccessDenied }
            if response["timedOut"] as? Bool == true { throw URLError(.timedOut) }
            if response["bound"] as? Bool == true { viewerBound = true }
            return response
        } onCancel: {
            Task { @MainActor [weak self] in self?.abort(job) }
        }
    }

    static let viewerScript = #"""
      if (location.origin !== 'https://web.telegram.org' || !/^\/k\/?$/.test(location.pathname)) return 'mismatch';
      const viewer = window.appMediaViewer;
      const target = viewer?.target;
      if (!target?.mid || !target.peerId) return 'pending';
      if (String(target.peerId) !== expectedID || String(target.mid) !== member) return 'mismatch';
      if (closing) {
        if (typeof viewer.close === 'function') await viewer.close();
        return 'closed';
      }
      const whole = viewer.wholeDiv;
      if (!whole?.isConnected || !whole.matches('.media-viewer-whole.active')) return 'pending';
      if (whole.classList.contains('no-forwards')) return 'restricted';
      const container = target.element?.closest?.('.album-item,.bubble,.grid-item.search-super-item');
      if (!container?.isConnected || container.dataset.peerId !== expectedID || container.dataset.mid !== member) return 'mismatch';
      return 'matched';
      """#

    static let mediaScript = #"""

    {
      const isMovie = operation !== 'image' && operation !== 'preparePhoto';
      const member = typeof selectedMember === 'string' ? selectedMember : '';
      const preparing = operation === 'prepareMovie' || operation === 'preparePhoto';
      const shared = typeof isGrid !== 'undefined' && isGrid;
      const locate = () => shared ? locateGridItem(mediaMid, isMovie) : timelineItem(mediaMid, mediaIndex, isMovie, undefined, member);
      const item = locate();
      if (!item) {
        if (shared) return {restricted:true};
        // A photo can become protected while its viewer is still loading.
        // Signal denial so the native view clears its preview as well.
        if (!preparing && !(operation === 'image' && typeof requestedViewer !== 'undefined' && requestedViewer)) return null;
        const page = timelineRows(mediaMid);
        if (!page || page.blocked) return {restricted:true};
        return preparing ? {waiting:true} : null;
      }
      const excluded = '.no-forwards,.is-ephemeral,.is-buy,.is-paid-media,.extended-media-buy,.is-blurred,.media-spoiler,.media-spoiler-container,.is-spoiler-pending,.spoiler-overlay,.is-protected,.is-restricted';
      const active = () => Array.from(document.querySelectorAll('.media-viewer-whole.active'));
      const viewers = globalThis.eroTimelineViewers ??= new Map();
      const target = item.container;
      if (preparing) {
        if (!timelineVisible(target) || !allowPlay) {
          target.scrollIntoView({block:'center', inline:'nearest', behavior:'instant'});
          return {waiting:true};
        }
        const pressed = globalThis.eroTimelinePressed ??= new WeakMap();
        if (active().length) {
          // A manual preloader may open the viewer before the next poll.
          return pressed.get(target)?.key === streamKey ? {requested:true} : {waiting:true};
        }
        if (!shared && isMovie && (item.video?.currentSrc || item.video?.getAttribute('src') ||
                         target.querySelector('video.media-video > source[src],button.inline-video-play'))) return {};
        const trigger = shared || target.matches('.album-item-media,.video-no-thumbnail') ? target :
          (item.image || item.video || target.querySelector('.video-no-thumbnail'));
        if (!trigger || trigger.closest('a,button,form,.webpage-preview,.reply,.hide,[hidden]') ||
            !timelineShown(trigger) || !target.contains(trigger)) return {waiting:true};
        const progress = target.querySelector('.preloader-container');
        if (progress && !progress.matches('.manual')) return {waiting:true, preloading:true};
        if (progress) {
          const previous = pressed.get(target);
          if (previous?.key === streamKey && previous.progress === progress) return {waiting:true, preloading:true};
          pressed.set(target, {key:streamKey, progress});
        }
        const tap = 'ontouchstart' in window ? 'mousedown' : 'click';
        trigger.dispatchEvent(new MouseEvent(tap, {button:0, bubbles:true, cancelable:true, view:window}));
        return progress ? {waiting:true, preloading:true} : {requested:true};
      }
      const overlays = active();
      let binding = viewers.get(streamKey);
      if (typeof viewerApproved !== 'undefined' && viewerApproved && !binding) {
        const mover = overlays[0]?.querySelectorAll('.media-viewer-mover.center');
        if (overlays.length !== 1 || mover.length !== 1) return {waiting:true};
        binding = {root:overlays[0], mover:mover[0], target};
        viewers.set(streamKey, binding);
      }
      if (!binding && (shared || overlays.length || (typeof viewerBound !== 'undefined' && viewerBound)))
        return operation === 'range' ? null : {waiting:true};
      const fromViewer = () => {
        if (!binding || binding.target !== target || !binding.mover.isConnected ||
            binding.mover.closest('.media-viewer-whole.active') !== binding.root ||
            !binding.mover.classList.contains('center') || binding.mover.closest(excluded) ||
            binding.mover.querySelector(excluded) || active().length !== 1) return null;
        const selector = isMovie ? 'video' : ':scope > img.thumbnail';
        const rendered = binding.mover.querySelectorAll(selector);
        return rendered.length === 1 ? rendered[0] : null;
      };
      const pick = () => {
        const media = locate();
        if (!media || media.container !== target || !target.isConnected ||
            target.closest('.webpage-preview,.story,.reply-media,.media-round,.media-sticker-wrapper,.media-gif-wrapper,.hide,[hidden]')) return null;
        if (binding) return fromViewer();
        if (active().length) return null;
        return (isMovie ? media.video : media.image) || media.box;
      };
      const el = pick();
      if (!el) return binding && operation !== 'range' ? {waiting:true, bound:true} : null;
      if (!isMovie) {
        if (!(el instanceof HTMLImageElement) || !el.complete || !el.naturalWidth || !el.naturalHeight)
          return {waiting:true, bound:!!binding};
        if (!binding && (!el.matches('img.media-photo') || el.matches('.thumbnail,.media-poster,.document-thumb,.audio-thumb'))) return null;
        const src = el.currentSrc || el.src;
        const cacheable = !!binding && /^blob:https:\/\/web\.telegram\.org\/[0-9a-f-]{36}$/i.test(src);
        const photos = globalThis.eroTimelinePhotos ??= new WeakMap();
        if (cacheable && typeof photoToken === 'string' && photoToken) {
          const known = photos.get(target);
          if (known?.token === photoToken && known.src === src && known.mid === item.id && known.peer === expectedID)
            return {reuse:true, bound:true};
        }
        if (typeof requestedViewer !== 'undefined' && requestedViewer) {
          // Accept a resolved medium photo when the viewer replaces its
          // tiny clone. Keep the conservative delay for ambiguous sources.
          const edge = Math.max(el.naturalWidth, el.naturalHeight);
          if (edge <= 360) {
            if (binding) binding.previewEdge = edge;
            return {waiting:true, bound:!!binding};
          }
          const replaced = binding?.previewEdge && edge >= Math.max(720, 2 * binding.previewEdge) &&
            !binding.mover.querySelector('.preloader-container');
          if (!allowPlay && (!binding || (edge < 1200 && !replaced))) return {waiting:true, bound:!!binding};
        }
        const canvas = document.createElement('canvas');
        try {
          for (const limit of [4096, 2560, 1600]) {
            const scale = Math.min(1, limit / Math.max(el.naturalWidth, el.naturalHeight));
            canvas.width = Math.max(1, Math.round(el.naturalWidth * scale));
            canvas.height = Math.max(1, Math.round(el.naturalHeight * scale));
            canvas.getContext('2d').drawImage(el, 0, 0, canvas.width, canvas.height);
            const data = canvas.toDataURL('image/jpeg', 0.92);
            if (data.startsWith('data:image/jpeg;base64,') && data.length <= 6000023 && pick() === el) {
              if (cacheable) photos.set(target, {token:streamKey, src, mid:item.id, peer:expectedID});
              return {data: data.slice(23), bound:!!binding, cacheable};
            }
          }
          return null;
        } catch { return null; }
        finally { canvas.width = canvas.height = 0; }
      }
      // On iOS WebKit can defer selecting a source until a user gesture. A
      // concrete src can already be readable without starting web playback.
      const source = node => {
        if (node.currentSrc) return node.currentSrc;
        if (node.getAttribute('src')?.trim()) return node.src;
        // Web K sometimes offers separate codec variants as child sources.
        for (const child of node.querySelectorAll(':scope > source[src]')) {
          if (child.getAttribute('src')?.trim() && (!child.type || node.canPlayType(child.type))) return child.src;
        }
        return '';
      };
      if (!(el instanceof HTMLVideoElement) || !source(el)) {
        if (operation !== 'open') return null;
        // Web K inserts an empty <video> in a separate overlay first. It
        // never has an inline bubble ancestor. Recheck the same attachment
        // and mover on every poll until the source arrives.
        if (binding) return {waiting:true, bound:true, awaitingSource:true};
        const owner = '.album-item-media,.attachment,.bubble__media-container';
        const box = el.closest(owner);
        if (!box) return null;
        const buttons = box.querySelectorAll('button.inline-video-play');
        if (allowPlay && buttons.length === 1) {
          const button = buttons[0];
          if (button.form || button.disabled || button.closest('a,.is-buy,.hide,[hidden]') ||
              button.closest(owner) !== box || !timelineShown(button)) return null;
          if (button.ariaBusy !== 'true') button.click();
        }
        return {waiting: true};
      }
      if ((!binding && !el.matches('video.media-video')) || el.error || el.mediaKeys || el.srcObject) return null;
      if (binding) { el.muted = true; el.pause(); }
      const address = source(el);
      let url;
      try { url = new URL(address); } catch { return null; }
      if (url.origin !== 'https://web.telegram.org' || url.username || url.password || url.hash) return null;
      let transportURL = address;
      if (url.protocol === 'blob:') {
        if (!/^blob:https:\/\/web\.telegram\.org\/[0-9a-f-]{36}$/i.test(address)) return null;
      } else if (url.protocol === 'https:' && /^\/(?:k\/)?hls\/%7B[^/]+%7D$/i.test(url.pathname)) {
        // Web K's getDocumentURL uses the same opaque document options for
        // adaptive playback and the seekable file. Never pass a playlist to
        // AVPlayer's MP4 loader or follow any addresses from the playlist.
        if (url.search) return null;
        url.pathname = url.pathname.replace('/hls/', '/stream/');
        transportURL = url.href;
      } else if (url.protocol !== 'https:' || !/^\/(?:k\/)?stream\/[^/]+$/.test(url.pathname)) return null;
      const sessions = globalThis.eroTimelineStreams ??= new Map();
      if (operation === 'open' && !sessions.has(streamKey))
        sessions.set(streamKey, {video: el, address, jobs: new Map()});
      const session = sessions.get(streamKey);
      if (!session || session.video !== el || session.address !== address ||
          !Number.isSafeInteger(byteStart) || byteStart < 0 || byteCount < 1 || byteCount > 262144) return null;
      // Keep the opening range in this viewer only. AVPlayer's probe and
      // first reads still pass the same access and source checks as a seek.
      if (operation === 'range' && byteStart < session.prefix?.length) {
        const part = session.prefix.slice(byteStart, byteStart + byteCount);
        return {size:session.size, start:byteStart, data:btoa(part), bound:!!binding};
      }
      const controller = new AbortController();
      session.jobs.set(jobKey, controller);
      let timedOut = false;
      const timeout = setTimeout(() => { timedOut = true; controller.abort(); }, 20000);
      try {
        const response = await fetch(transportURL, {headers: {Range: 'bytes=' + byteStart + '-' + (byteStart + byteCount - 1)},
          credentials: 'omit', cache: 'no-store', redirect: 'error', signal: controller.signal});
        const match = /^bytes (\d+)-(\d+)\/(\d+)$/.exec(response.headers.get('Content-Range') || '');
        if (response.status !== 206 || !match || Number(match[1]) !== byteStart) return null;
        const size = Number(match[3]), expected = Number(match[2]) - byteStart + 1;
        if (!Number.isSafeInteger(size) || size > 4294967296 || expected < 1 ||
            expected > byteCount || byteStart + expected > size || !response.body) return null;
        const reader = response.body.getReader();
        const buffer = new Uint8Array(expected);
        let used = 0;
        while (used < expected) {
          const {done, value} = await reader.read();
          if (done || !value?.length || value.length > expected - used) return null;
          buffer.set(value, used);
          used += value.length;
        }
        if (controller.signal.aborted || sessions.get(streamKey) !== session || pick() !== el ||
            source(el) !== address || location.hash.slice(1) !== fragment) return null;
        let binary = '';
        for (let i = 0; i < used; i += 8192) binary += String.fromCharCode(...buffer.subarray(i, i + 8192));
        if (operation === 'open' && byteStart === 0) {
          session.prefix = binary;
          session.size = size;
          binary = binary.slice(0, 32);
        }
        return {size, start: byteStart, data: btoa(binary), bound:!!binding};
      } catch { return timedOut ? {timedOut:true} : null; }
      finally {
        clearTimeout(timeout);
        controller.abort();
        session.jobs.delete(jobKey);
      }
    }
    """#
}
