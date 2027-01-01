import Foundation
import WebKit

extension TelegramWeb {
    /// Each grid cell is a separate message in Web K, even for albums.
    public struct MediaPage: Sendable {
        public let messages: [TimelineMessage]
        public let durations: [String: String]
        public let cursor: String?
        public let more: Bool
    }

    @MainActor public static func sharedMedia(in view: WKWebView, chat: JoinedChat, before: String?) async throws -> MediaPage {
        try await sharedMedia(in: view, chat: chat, before: before, profileID: profile)
    }

    @MainActor static func sharedMedia(in view: WKWebView, chat: JoinedChat, before: String?,
                                        profileID: UUID?) async throws -> MediaPage {
        guard let url = view.url, sameChat(chat, id: chat.id, isGroup: chat.isGroup, at: url),
              let fragment = url.fragment(percentEncoded: true),
              view.configuration.websiteDataStore.identifier == profileID,
              before.map(validTimelineID) ?? true else {
            throw SourceFailure.AccessDenied
        }
        // Opening the profile is an explicit foreground action. On a phone
        // the chat header slides out of view, so pin it before the transition.
        if before == nil {
            let target = try await chatTarget(in: view, profileID: profileID, localOnly: true)
            guard case .chat(let current) = target, current.id == chat.id, current.isGroup == chat.isGroup
            else { throw SourceFailure.AccessDenied }
        }
        for attempt in 0..<24 {
            try Task.checkCancellation()
            guard view.url == url, !view.isLoading else { throw SourceFailure.AccessDenied }
            let raw = try await view.callAsyncJavaScript(timelineDOM + gridDOM + gridRead,
                arguments: ["expectedID": chat.id, "expectedGroup": chat.isGroup, "fragment": fragment,
                            "before": before ?? "", "attempt": attempt], in: nil, contentWorld: .defaultClient)
            try Task.checkCancellation()
            guard view.url == url, !view.isLoading else { throw SourceFailure.AccessDenied }
            guard let value = raw as? String else { throw SiteReadError.malformed }
            switch value {
            case "denied": throw SourceFailure.AccessDenied
            case "wait": try await Task.sleep(for: .milliseconds(200))
            case "end": return MediaPage(messages: [], durations: [:], cursor: nil, more: false)
            case "unavailable": throw URLError(.resourceUnavailable)
            default:
                let page = try await Task.detached { try decodeGrid(value, before: before) }.value
                try Task.checkCancellation()
                return page
            }
        }
        throw URLError(.timedOut)
    }

    static func decodeGrid(_ value: String, before: String?) throws -> MediaPage {
        struct Batch: Decodable {
            let rows: String
            let cursor: String
            let durations: [String: String]
        }
        guard value.utf8.count <= 2_000_000, before.map(validTimelineID) ?? true else { throw SiteReadError.malformed }
        let data = try JSONDecoder().decode(Batch.self, from: Data(value.utf8))
        let messages = try decodeTimeline(data.rows)
        let upper = before.flatMap(UInt64.init) ?? 9_007_199_254_740_992
        guard let cursor = UInt64(data.cursor), cursor > 0, cursor < upper, String(cursor) == data.cursor,
              data.durations.count <= messages.count, messages.allSatisfy({ row in
                  guard let mid = UInt64(row.id), mid < upper, mid >= cursor, row.text.isEmpty,
                        row.media.count == 1, row.media.first?.attachmentID == row.id else { return false }
                  return true
              }) else { throw SiteReadError.malformed }
        var times = [String: String]()
        for message in messages where message.media.first?.isVideo == true {
            if let time = data.durations[message.id], time.wholeMatch(of: /[0-9]{1,3}(:[0-5][0-9]){1,2}/) != nil {
                times[message.id] = time
            }
        }
        return MediaPage(messages: messages, durations: times, cursor: data.cursor, more: true)
    }

    // Isolated-world references bind the profile to the exact chat opened
    // by the user. Never search the global results, related chats or avatars.
    static let gridDOM = #"""

      const gridBlocked = '.no-forwards,.is-protected,.is-restricted,.is-ephemeral,.is-expired,.is-deleted,' +
        '.is-buy,.is-paid-media,.extended-media-buy,.is-blurred,.media-spoiler,.media-spoiler-container,' +
        '.is-spoiler-pending,.spoiler-overlay,.spoiler-text,.is-sponsored,.story,.media-sticker-wrapper';
      function gridContext() {
        const pin = globalThis.eroGrid;
        if (!pin || pin.id !== expectedID || pin.group !== expectedGroup || pin.route !== fragment ||
            location.origin !== 'https://web.telegram.org' || !/^\/k\/?$/.test(location.pathname) ||
            location.hash !== '#' + fragment || document.body.classList.contains('has-auth-pages') ||
            !pin.chat.isConnected || !pin.chat.contains(pin.header) || pin.header.dataset.peerId !== expectedID ||
            (pin.header.dataset.threadId || '0') !== '0' || pin.chat.closest(gridBlocked) ||
            (pin.chat.dataset.peerId && pin.chat.dataset.peerId !== expectedID) ||
            Array.from(pin.chat.querySelectorAll('.chat-input-control .chat-input-control-button.btn-color-primary')).some(timelineShown) ||
            Array.from(document.querySelectorAll('.popup-join-chat-invite')).some(timelineShown)) return null;
        const active = Array.from(document.querySelectorAll('#column-center .chat > .topbar .chat-info .user-title > .peer-title[data-peer-id]')).filter(timelineVisible);
        if (active.some(header => header !== pin.header)) return null;
        const right = document.querySelector('#column-right');
        if (!right || right.inert) return {};
        const profiles = Array.from(right.querySelectorAll('.profile-container .profile-content .profile-name > .peer-title[data-peer-id]'))
          .filter(node => node.getClientRects().length && !node.closest('[inert],.hide,[hidden]'));
        if (!profiles.length) return {};
        const name = profiles[0];
        if (profiles.length !== 1 || name.dataset.peerId !== expectedID ||
            (name.dataset.threadId || '0') !== '0' || name.closest(gridBlocked)) return null;
        const owner = name.closest('.profile-container');
        const root = owner.querySelector('.search-super');
        if (!root || root.closest('[inert]')) return {};
        const pane = root.querySelector('.search-super-container-media');
        if (pane?.closest(gridBlocked)) return null;
        if (!pane) return {};
        const index = Array.from(root.querySelector('.search-super-tabs-container')?.children || []).indexOf(pane);
        const tab = root.querySelector('.search-super-tabs')?.children[index];
        return {root, pane, tab, grid: pane.querySelector('.search-super-content-media')};
      }
      function gridItem(node) {
        if (!node || node.dataset.peerId !== expectedID || !timelineMID(node.dataset.mid) ||
            (node.dataset.threadId || '0') !== '0' || node.closest(gridBlocked) || node.querySelector(gridBlocked) ||
            node.closest('.search-super-ghost,[hidden],.hide')) return null;
        const time = node.querySelector('.video-time')?.textContent?.trim() || '';
        if (/^gif$/i.test(time)) return null;
        const image = Array.from(node.querySelectorAll('img.grid-item-media,img.media-photo,canvas.grid-item-media,canvas.media-photo'))
          .sort((a,b) => (b.naturalWidth ?? b.width) - (a.naturalWidth ?? a.width))[0];
        const isVideo = !!node.querySelector('.video-time,.video-play,.video-no-thumbnail,video');
        return {id:node.dataset.mid, container:node, box:node, image, video:null, isVideo, time};
      }
      function locateGridItem(mid, isVideo) {
        if (!timelineMID(mid)) return null;
        const ctx = gridContext();
        if (!ctx?.grid || ctx.grid !== globalThis.eroGrid.grid) return null;
        const nodes = ctx.grid.querySelectorAll('.search-super-item.grid-item[data-mid="' + CSS.escape(mid) + '"]');
        if (nodes.length !== 1) return null;
        const item = gridItem(nodes[0]);
        return item?.isVideo === isVideo ? item : null;
      }

      """#

    private static let gridRead = #"""
      function tap(node) {
        node.dispatchEvent(new MouseEvent('ontouchstart' in window ? 'mousedown' : 'click',
          {bubbles:true, cancelable:true, button:0, detail:1, view:window}));
      }
      if (!attempt && !before) {
        const header = Array.from(document.querySelectorAll(
          '#column-center .chat > .topbar .chat-info .user-title > .peer-title[data-peer-id]')).filter(timelineVisible);
        if (header.length !== 1 || header[0].dataset.peerId !== expectedID || !timelineRows()) return 'denied';
        globalThis.eroGrid = {id:expectedID, group:expectedGroup, route:fragment, header:header[0],
          chat:header[0].closest('.chat')};
        tap(header[0].closest('.chat-info'));
        return 'wait';
      }
      const ctx = gridContext();
      if (!ctx) return 'denied';
      const pin = globalThis.eroGrid;
      const {pane, tab, grid} = ctx;
      if (!pane || !grid) return attempt >= 14 ? 'unavailable' : 'wait';
      if (pin.grid && pin.grid !== grid) return 'denied';
      if (!timelineShown(grid) || (tab && !tab.classList.contains('active') && !pane.classList.contains('active'))) {
        if (tab && !pin.chosen && timelineShown(tab)) {
          pin.chosen = true;
          tap(tab);
        }
        return attempt >= 14 ? 'unavailable' : 'wait';
      }
      pin.grid = grid;
      const border = before ? Number(before) : Infinity;
      const candidates = [];
      const ids = new Set();
      for (const node of grid.querySelectorAll('.grid-item.search-super-item[data-mid][data-peer-id]')) {
        if (node.dataset.peerId !== expectedID) return 'denied';
        const id = node.dataset.mid;
        if (timelineMID(id) && Number(id) < border && !ids.has(id)) {
          ids.add(id);
          candidates.push(node);
        }
      }
      candidates.sort((a,b) => Number(b.dataset.mid) - Number(a.dataset.mid));
      if (!candidates.length) {
        if (pane.querySelector('.content-empty') || before === '1') return before ? 'end' : 'unavailable';
        const scroll = grid.closest('.scrollable-y,.scrollable');
        if (scroll && (attempt === 0 || attempt === 6 || attempt === 14)) {
          scroll.scrollTop = scroll.scrollHeight;
          scroll.dispatchEvent(new Event('scroll'));
        }
        if (before && attempt >= 17 && !pane.querySelector('.preloader-container,.search-super-ghost')) return 'end';
        return 'wait';
      }
      const page = candidates.slice(0, 15);
      const media = page.map(gridItem).filter(Boolean);
      const cursor = page[page.length-1].dataset.mid;
      // Web K only resolves thumbnails in or near the scroll viewport.
      if (pin.warming !== cursor) {
        pin.warming = cursor;
        pin.waits = 0;
        page[Math.floor(page.length / 2)].scrollIntoView({block:'center',behavior:'instant'});
      }
      if (pin.waits++ < 5 && media.some(t => !(t.image?.naturalWidth || t.image?.width && t.image instanceof HTMLCanvasElement))) return 'wait';
      const durations = {}, rows = [];
      for (const {id, container, isVideo, time, image} of media) {
        let thumbnail = null;
        const w = image?.naturalWidth || image?.width, h = image?.naturalHeight || image?.height;
        if (w && h) {
          const canvas = document.createElement('canvas');
          try {
            const ratio = Math.min(1, 240 / Math.max(w,h));
            canvas.width = Math.max(1,Math.round(w*ratio)); canvas.height = Math.max(1,Math.round(h*ratio));
            canvas.getContext('2d').drawImage(image,0,0,canvas.width,canvas.height);
            const url = canvas.toDataURL('image/jpeg',0.72);
            if (url.startsWith('data:image/jpeg;base64,') && url.length <= 65559) thumbnail = url.slice(23);
          } catch {} finally { canvas.width = canvas.height = 0; }
        }
        if (isVideo && /^[0-9]{1,3}(:[0-5][0-9]){1,2}$/.test(time)) durations[id] = time;
        const timestamp = /^\d{1,10}$/.test(container.dataset.timestamp) ? Number(container.dataset.timestamp) : null;
        rows.push({id, text:'', timestamp, media:[{isVideo, thumbnail, attachmentID:id}]});
      }
      return JSON.stringify({rows:JSON.stringify(rows), durations, cursor});
      """#
}
