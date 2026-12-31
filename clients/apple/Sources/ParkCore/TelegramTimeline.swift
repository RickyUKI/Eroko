import Foundation
import WebKit

extension TelegramWeb {
    public struct TimelineMedia: Sendable {
        public let isVideo: Bool
        public let thumbnail: Data?

        public init(isVideo: Bool, thumbnail: Data?) {
            self.isVideo = isVideo
            self.thumbnail = thumbnail
        }
    }

    public struct TimelineMessage: Identifiable, Sendable {
        public let id: String
        public let text: String
        public let date: Date?
        public let media: [TimelineMedia]

        public init(id: String, text: String, date: Date?, media: [TimelineMedia]) {
            self.id = id
            self.text = text
            self.date = date
            self.media = media
        }
    }

    /// The caller must first match the settled Web K chat against the subscription.
    /// Only rendered content is sampled. No network, storage or playback is initiated.
    @MainActor public static func timeline(in view: WKWebView, chat: JoinedChat) async throws -> [TimelineMessage] {
        try await timeline(in: view, chat: chat, profileID: profile)
    }

    @MainActor static func timeline(in view: WKWebView, chat: JoinedChat, profileID: UUID?) async throws -> [TimelineMessage] {
        let json = try await sample(in: view, chat: chat, profileID: profileID, operation: "capture")
        let messages = try await Task.detached { try decodeTimeline(json) }.value
        try Task.checkCancellation()
        return messages
    }

    /// Probe only DOM readiness. A video can be playable without a poster.
    @MainActor public static func timelineReady(in view: WKWebView, chat: JoinedChat) async throws -> Bool {
        try await sample(in: view, chat: chat, profileID: profile, operation: "ready") == "yes"
    }

    @MainActor public static func hasAttachment(in view: WKWebView, chat: JoinedChat, mid: String,
                                                index: Int, isVideo: Bool) async throws -> Bool {
        try await sample(in: view, chat: chat, profileID: profile, operation: "attachment",
                         mid: mid, index: index, isVideo: isVideo) == "yes"
    }

    @MainActor static func sample(in view: WKWebView, chat: JoinedChat, profileID: UUID?, operation: String,
                                  mid: String = "", index: Int = 0, isVideo: Bool = false) async throws -> String {
        try Task.checkCancellation()
        guard !view.isLoading else { return "[]" }
        guard let url = view.url, allows(url), view.configuration.websiteDataStore.identifier == profileID,
              chatURL(id: chat.id) != nil, let fragment = url.fragment(percentEncoded: true),
              fragment == chat.id || (fragment.hasPrefix("@") && subscriptionUsername(fragment) != nil)
        else { throw SourceFailure.AccessDenied }
        let target = try await chatTarget(in: view, profileID: profileID, localOnly: true)
        if case .chat(let current) = target {
            guard current.id == chat.id, current.isGroup == chat.isGroup else { throw SourceFailure.AccessDenied }
        }
        try Task.checkCancellation()
        guard view.url == url, !view.isLoading else { return "[]" }
        let raw = try await view.callAsyncJavaScript(timelineDOM + "\n" + timelineRead, arguments: [
            "expectedID": chat.id, "expectedGroup": chat.isGroup, "fragment": fragment,
            "verified": target != .unavailable, "operation": operation,
            "mid": mid, "index": index, "isVideo": isVideo
        ], in: nil, contentWorld: .defaultClient)
        try Task.checkCancellation()
        guard view.url == url, !view.isLoading else { return "[]" }
        guard let json = raw as? String else { throw SiteReadError.malformed }
        if json == "denied" { throw SourceFailure.AccessDenied }
        return json
    }

    static func decodeTimeline(_ json: String) throws -> [TimelineMessage] {
        struct Media: Decodable {
            let isVideo: Bool
            let thumbnail: String?
        }
        struct Row: Decodable {
            let id: String
            let text: String
            let timestamp: Int64?
            let media: [Media]
        }
        guard json.utf8.count <= 2_000_000 else { throw SiteReadError.malformed }
        let rows = try JSONDecoder().decode([Row].self, from: Data(json.utf8))
        guard rows.count <= 15 else { throw SiteReadError.malformed }
        var remaining = 1_048_576
        var previous: UInt64 = 9_007_199_254_740_992
        return try rows.map { row in
            guard let mid = UInt64(row.id), mid > 0, mid < previous, String(mid) == row.id,
                  row.text.utf16.count <= 4096, row.media.count <= 10, !row.text.isEmpty || !row.media.isEmpty
            else { throw SiteReadError.malformed }
            previous = mid
            let media = try row.media.map { item -> TimelineMedia in
                guard let encoded = item.thumbnail else { return .init(isVideo: item.isVideo, thumbnail: nil) }
                guard encoded.utf8.count <= 87_384, let data = Data(base64Encoded: encoded),
                      data.count <= min(65_536, remaining), data.starts(with: [0xff, 0xd8, 0xff])
                else { throw SiteReadError.malformed }
                remaining -= data.count
                return .init(isVideo: item.isVideo, thumbnail: data)
            }
            let date = row.timestamp.flatMap { (1...9_999_999_999).contains($0) ? Date(timeIntervalSince1970: Double($0)) : nil }
            return TimelineMessage(id: row.id, text: row.text, date: date, media: media)
        }
    }

    /// Shared by the reader and foreground media actions. Arguments are the
    /// already verified expectedID, expectedGroup and exact URL fragment.
    static let timelineDOM = #"""
      function timelineShown(node) {
        return !!node && !node.closest('.hide,[hidden],[aria-hidden="true"]') &&
          node.getClientRects().length > 0 && getComputedStyle(node).visibility === 'visible';
      }
      function timelineVisible(node) {
        if (!timelineShown(node)) return false;
        const r = node.getBoundingClientRect();
        return r.width > 0 && r.height > 0 && r.left < innerWidth && r.right > 0 && r.top < innerHeight && r.bottom > 0;
      }
      function timelineMID(s) {
        return /^[1-9]\d{0,15}$/.test(s) && Number.isSafeInteger(Number(s));
      }
      function timelineRows(onlyMID) {
        if (location.origin !== 'https://web.telegram.org' || !/^\/k\/?$/.test(location.pathname) ||
            location.hash !== '#' + fragment || !/^-[1-9]\d{0,15}$/.test(expectedID) ||
            !(fragment === expectedID || /^@[a-z][a-z0-9_]{3,31}$/i.test(fragment)) ||
            document.body.classList.contains('has-auth-pages')) return null;
        const headers = Array.from(document.querySelectorAll(
          '#column-center .chat > .topbar .chat-info .user-title > .peer-title[data-peer-id]')).filter(timelineVisible);
        if (!headers.length) return {rows: []};
        const header = headers[0], chat = header.closest('.chat');
        const profiles = Array.from(document.querySelectorAll(
          '#column-right .profile-container .profile-content .profile-name > .peer-title[data-peer-id]')).filter(timelineVisible);
        if (headers.length !== 1 || profiles.length > 1 || [header, ...profiles].some(
              node => node.dataset.peerId !== expectedID || (node.dataset.threadId || '0') !== '0') ||
            (chat.dataset.peerId && chat.dataset.peerId !== expectedID) || chat.closest('.no-forwards') ||
            Array.from(chat.querySelectorAll('.chat-input-control .chat-input-control-button.btn-color-primary')).some(timelineShown) ||
            Array.from(document.querySelectorAll('.popup-join-chat-invite')).some(timelineShown)) return null;
        const status = [header.closest('.chat-info').querySelector('.bottom .info'),
          profiles[0]?.closest('.profile-content').querySelector('.profile-subtitle .profile-subtitle-status')]
          .filter(node => timelineVisible(node) && !node.querySelector('.peer-typing-container'))
          .map(node => node.textContent.slice(0,150).toLowerCase()).filter(s => /[0-9٠-٩۰-۹]/.test(s)).join(' ');
        const group = /成员|成員|メンバー|멤버|회원|\b(?:members?|miembros?)\b|участник|أعضاء/.test(status);
        const channel = /订阅者|訂閱者|订阅人数|訂閱人數|訂戶|订户|登録者|購読者|구독자|\b(?:subscribers?|suscriptor(?:es)?)\b|подписчик|مشترك/.test(status);
        if (!group && !channel) return {rows: []};
        if (group === channel || group !== expectedGroup) return null;
        const excluded = '.bubbles-remover,.is-date,.is-sponsored,.is-sending,.is-error,.service,.is-deleted,' +
          '.forwarded,.is-forwarded,.is-expired,.is-expired-story,.story,.is-unsupported,.is-ephemeral,.is-ephemeral-anchored';
        const protectedContent = '.no-forwards,.is-buy,.is-paid-media,.extended-media-buy,.is-spoiler-pending,.media-spoiler,' +
          '.media-spoiler-container,.spoiler-text,.spoiler-overlay,.is-blurred,.is-protected,.is-restricted';
        const seen = new Set(), rows = [];
        let blocked = false;
        // Streaming revalidates one selected bubble for each chunk.
        const query = '.bubbles .bubble[data-peer-id]' + (onlyMID ? '[data-mid="' + CSS.escape(onlyMID) + '"]' : '[data-mid]');
        for (const row of chat.querySelectorAll(query)) {
          const id = row.dataset.mid;
          if (row.dataset.peerId !== expectedID || !timelineMID(id) || row.closest('.chat') !== chat ||
              row.parentElement?.closest('.bubble') || row.closest(excluded) || !timelineShown(row)) continue;
          if (row.closest(protectedContent) || row.querySelector(protectedContent)) { blocked = true; continue; }
          if (seen.has(id)) return {rows: []};
          seen.add(id);
          const content = row.querySelector(':scope > .bubble-content-wrapper > .bubble-content');
          if (content) rows.push({row, content, id});
        }
        rows.sort((a,b) => Number(b.id) - Number(a.id));
        return {rows, blocked};
      }

      function timelineAttachments(entry) {
        const {row, content} = entry;
        if (!row.matches('.photo,.video,.is-album') || row.matches('.story,.sticker,.round,.has-webpage,.single-media')) return [];
        const attachment = content.querySelector(':scope > .attachment,:scope > .bubble__media-container');
        if (!timelineShown(attachment)) return [];
        const items = Array.from(attachment.querySelectorAll(':scope > .album-item'));
        if (items.length > 10 || (row.matches('.is-album') && !items.length)) return [];
        const boxes = items.length ? items.map(item => {
          if (item.dataset.peerId !== expectedID || !timelineMID(item.dataset.mid)) return null;
          return item.querySelector(':scope > .album-item-media');
        }) : [attachment];
        // Keep indices stable during partial album rendering.
        if (!boxes.every(timelineShown)) return [];
        return boxes.map(container => {
          const box = container.querySelector('.media-container-aspecter') || container;
          const reject = '.reply,.reply-media,.webpage,.webpage-preview,.quote-like,.name,.avatar,.thumbnail,' +
            '.document-thumb,.audio-thumb,.media-sticker-wrapper,.media-gif-wrapper,.media-round';
          const find = (root, selector) => Array.from(root.querySelectorAll(selector)).find(node =>
            node.closest('.bubble') === row && !node.closest(reject) && timelineShown(node));
          const video = find(box, 'video.media-video');
          const image = find(box, 'img.media-photo');
          const isVideo = !!video || !!find(container, '.video-time,.video-no-thumbnail,button.inline-video-play') ||
            (!items.length && row.matches('.video'));
          return {isVideo, image, video, box};
        });
      }
      function mediaFor(mid, index, isVideo, page) {
        if (!timelineMID(mid) || !Number.isInteger(index) || index < 0 || index >= 10) return null;
        const entry = (page || timelineRows(String(mid)))?.rows.find(item => item.id === String(mid));
        if (!entry) return null;
        const media = timelineAttachments(entry)[index];
        if (!media || media.isVideo !== isVideo) return null;
        return (isVideo ? media.video : media.image) || media.box;
      }
      """#

    private static let timelineRead = #"""
      const attachment = operation === 'attachment';
      if (attachment && !timelineMID(mid)) return '[]';
      const page = timelineRows(attachment ? String(mid) : undefined);
      if (!page || (page.blocked && !page.rows.length)) return 'denied';
      if (!verified) return '[]';
      if (attachment) return mediaFor(mid, index, isVideo, page) ? 'yes' : '[]';
      if (operation === 'ready') {
        const rows = page.rows.slice(0, 15);
        if (!rows.length) return '[]';
        for (const entry of rows) {
          const items = timelineAttachments(entry);
          if (!items.length && (entry.row.matches('.photo,.video,.is-album') || !textFor(entry.content))) return '[]';
          if (items.some(item => !item.isVideo && !item.image?.naturalWidth)) return '[]';
        }
        return 'yes';
      }
      function textFor(content) {
        const message = content.querySelector(':scope > .message');
        if (!timelineShown(message)) return '';
        const skip = '.time,.reply,.reply-summary,.quote-like,blockquote,.webpage,.name,.peer-title,.attachment,' +
          '.bubble,.avatar,.reactions,.replies,reactions-element,.forwarded,.code-header,button,script,style,svg,canvas';
        let value = '', visited = 0;
        function append(node, depth) {
          if (depth > 24 || ++visited > 2048 || value.length >= 4096) return;
          if (node.nodeType === Node.TEXT_NODE) { value += node.data.slice(0, 4096 - value.length); return; }
          if (node.nodeType !== Node.ELEMENT_NODE || node.matches(skip) || !timelineShown(node)) return;
          if (node.matches('br')) { value += '\n'; return; }
          for (const child of node.childNodes) {
            if (visited >= 2048 || value.length >= 4096) break;
            append(child, depth + 1);
          }
          if (node.matches('div,p,pre,li') && value && !value.endsWith('\n')) value += '\n';
        }
        append(message, 0);
        return value.slice(0, 4096).replace(/[\u0000-\u0008\u000b-\u001f\u007f\u202a-\u202e\u2066-\u2069]|[\ud800-\udbff]$/g, '').trim();
      }
      let bytesLeft = 1048576, attempts = 32;
      function preview({image, video}) {
        if (!bytesLeft || attempts <= 0) return null;
        const source = video?.readyState >= 2 ? video : image;
        if (!source) return null;
        const width = source.naturalWidth ?? source.videoWidth ?? source.width;
        const height = source.naturalHeight ?? source.videoHeight ?? source.height;
        if (!width || !height) return null;
        attempts--;
        const canvas = document.createElement('canvas');
        try {
          const scale = Math.min(1, 360 / Math.max(width,height));
          canvas.width = Math.max(1, Math.round(width * scale));
          canvas.height = Math.max(1, Math.round(height * scale));
          canvas.getContext('2d').drawImage(source, 0, 0, canvas.width, canvas.height);
          const data = canvas.toDataURL('image/jpeg', 0.68);
          if (!data.startsWith('data:image/jpeg;base64,')) return null;
          const encoded = data.slice(23), size = encoded.length * 3 / 4;
          if (size > 65536 || size > bytesLeft) return null;
          bytesLeft -= size;
          return encoded;
        } catch { return null; }
        finally { canvas.width = canvas.height = 0; }
      }
      const result = [];
      for (const entry of page.rows.slice(0, 30)) {
        const {id, content, row} = entry;
        const text = textFor(content);
        const media = timelineAttachments(entry).map(item => ({isVideo: item.isVideo, thumbnail: preview(item)}));
        if (!text && !media.length) continue;
        const timestamp = /^[1-9]\d{0,9}$/.test(row.dataset.timestamp) ? Number(row.dataset.timestamp) : null;
        result.push({id, text, timestamp, media});
        if (result.length >= 15) break;
      }
      return !result.length && page.blocked ? 'denied' : JSON.stringify(result);
      """#
}
