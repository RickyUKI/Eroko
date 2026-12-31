#if os(iOS) || os(macOS)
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
    private let key = UUID().uuidString
    private var stopped = false
    private var activePlayer: AVPlayer?
    private var jobs = [ObjectIdentifier: Task<Void, Never>]()
    private var length: Int64 = 0
    private var type: String?
    nonisolated static let chunkSize = 256 * 1024

    public init(view: WKWebView, chat: TelegramWeb.JoinedChat, mid: String, index: Int) {
        self.view = view
        self.chat = chat
        self.mid = mid
        self.index = index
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
    }

    private func abort(_ job: String?) {
        guard let view, view.configuration.websiteDataStore.identifier == TelegramWeb.profile,
              let url = view.url, TelegramWeb.allows(url) else { return }
        view.callAsyncJavaScript(#"""
            const sessions = globalThis.eroTimelineStreams;
            const session = sessions?.get(streamKey);
            if (!session) return;
            if (jobKey) { session.jobs.get(jobKey)?.abort(); return; }
            sessions.delete(streamKey);
            for (const controller of session.jobs.values()) controller.abort();
            """#, arguments: ["streamKey": key, "jobKey": job ?? ""], in: nil, in: .defaultClient,
            completionHandler: nil)
    }

    public func image() async throws -> Data {
        // Web K often inserts the attachment before its image finishes decoding.
        for _ in 0..<20 {
            let result = try await read(operation: "image")
            if result["waiting"] as? Bool == true {
                try await Task.sleep(for: .milliseconds(200))
                continue
            }
            guard let encoded = result["data"] as? String else { throw URLError(.cannotDecodeContentData) }
            let data = try await Task.detached {
                guard encoded.utf8.count <= 6_000_000, let data = Data(base64Encoded: encoded),
                      data.starts(with: [0xff, 0xd8, 0xff]) else { throw URLError(.cannotDecodeContentData) }
                return data
            }.value
            try Task.checkCancellation()
            guard !stopped else { throw CancellationError() }
            return data
        }
        throw URLError(.timedOut)
    }

    public func player() async throws -> AVPlayer {
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        if let activePlayer { return activePlayer }
        do {
            for attempt in 0..<40 {
                let info = try await read(operation: "open", allowPlay: attempt == 0, count: 32)
                if info["waiting"] as? Bool == true {
                    try await Task.sleep(for: .milliseconds(250))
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
                item.preferredForwardBufferDuration = 5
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
                    let result = try await read(operation: "range", start: offset, count: count)
                    let remaining = length - offset
                    guard result["size"] as? Int64 == length, result["start"] as? Int64 == offset,
                          let encoded = result["data"] as? String,
                          let bytes = await Task.detached(operation: {
                              Self.decodeChunk(encoded, count: count, remaining: remaining)
                          }).value else { throw URLError(.cannotDecodeContentData) }
                    try Task.checkCancellation()
                    guard !stopped, !request.isCancelled else { throw CancellationError() }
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

    private func read(operation: String, allowPlay: Bool = false, start: Int64 = 0, count: Int = 0)
        async throws -> [String: Any] {
        try Task.checkCancellation()
        guard !stopped, let view, !view.isLoading,
              view.configuration.websiteDataStore.identifier == TelegramWeb.profile,
              TelegramWeb.chatURL(id: chat.id) != nil, mid.wholeMatch(of: /[1-9][0-9]{0,15}/) != nil,
              (0..<10).contains(index), let url = view.url, TelegramWeb.allows(url) else {
            throw URLError(.userAuthenticationRequired)
        }
        let job = UUID().uuidString
        return try await withTaskCancellationHandler {
            let result = try await view.callAsyncJavaScript(TelegramWeb.timelineDOM + Self.mediaScript,
                arguments: ["expectedID": chat.id, "expectedGroup": chat.isGroup,
                            "fragment": url.fragment(percentEncoded: true) ?? "",
                            "mediaMid": mid, "mediaIndex": index, "operation": operation,
                            "allowPlay": allowPlay, "byteStart": start, "byteCount": count,
                            "streamKey": key, "jobKey": job], in: nil, contentWorld: .defaultClient)
            try Task.checkCancellation()
            guard !stopped, !view.isLoading, view.url == url,
                  let response = result as? [String: Any] else { throw URLError(.resourceUnavailable) }
            return response
        } onCancel: {
            Task { @MainActor [weak self] in self?.abort(job) }
        }
    }

    static let mediaScript = #"""

    {
      const isMovie = operation !== 'image';
      const pick = () => {
        const el = mediaFor(mediaMid, mediaIndex, isMovie);
        const bubble = el?.closest('.bubble');
        const excluded = '.no-forwards,.is-ephemeral,.is-buy,.is-paid-media,.extended-media-buy,.is-blurred,.media-spoiler,.media-spoiler-container,.is-spoiler-pending,.spoiler-overlay';
        if (!bubble || !el.isConnected || bubble.closest(excluded) || bubble.querySelector(excluded) ||
            el.closest('.webpage-preview,.story,.reply-media,.media-round,.media-sticker-wrapper,.media-gif-wrapper,.hide,[hidden]')) return null;
        return el;
      };
      const el = pick();
      if (!el) return null;
      if (!isMovie) {
        if (!(el instanceof HTMLImageElement) || !el.complete) return {waiting: true};
        if (!el.matches('img.media-photo') || el.matches('.thumbnail,.media-poster,.document-thumb,.audio-thumb') ||
            !el.naturalWidth || !el.naturalHeight) return null;
        const canvas = document.createElement('canvas');
        const scale = Math.min(1, 2560 / Math.max(el.naturalWidth, el.naturalHeight));
        canvas.width = Math.max(1, Math.round(el.naturalWidth * scale));
        canvas.height = Math.max(1, Math.round(el.naturalHeight * scale));
        try {
          canvas.getContext('2d').drawImage(el, 0, 0, canvas.width, canvas.height);
          const data = canvas.toDataURL('image/jpeg', 0.9);
          if (!data.startsWith('data:image/jpeg;base64,') || data.length > 6000023) return null;
          return {data: data.slice(23)};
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
      if (!el.matches('video.media-video') || el.error || el.mediaKeys || el.srcObject) return null;
      const address = source(el);
      let url;
      try { url = new URL(address); } catch { return null; }
      if (url.origin !== 'https://web.telegram.org' || url.username || url.password || url.hash ||
          !(url.protocol === 'blob:' && /^blob:https:\/\/web\.telegram\.org\/[0-9a-f-]{36}$/i.test(address) ||
            url.protocol === 'https:' && /^\/(?:k\/)?stream\/[^/]+$/.test(url.pathname))) return null;
      const sessions = globalThis.eroTimelineStreams ??= new Map();
      if (operation === 'open' && !sessions.has(streamKey))
        sessions.set(streamKey, {video: el, address, jobs: new Map()});
      const session = sessions.get(streamKey);
      if (!session || session.video !== el || session.address !== address ||
          !Number.isSafeInteger(byteStart) || byteStart < 0 || byteCount < 1 || byteCount > 262144) return null;
      const controller = new AbortController();
      session.jobs.set(jobKey, controller);
      const timeout = setTimeout(() => controller.abort(), 12000);
      try {
        const response = await fetch(address, {headers: {Range: 'bytes=' + byteStart + '-' + (byteStart + byteCount - 1)},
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
        return {size, start: byteStart, data: btoa(binary)};
      } catch { return null; }
      finally {
        clearTimeout(timeout);
        controller.abort();
        session.jobs.delete(jobKey);
      }
    }
    """#
}
#endif
