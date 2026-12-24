use crate::{public_https, Error, Request};
use http::Method;
use std::sync::Mutex;
use tokio_util::sync::CancellationToken;
use url::Url;

enum Observed {
    Empty,
    One(Url, CancellationToken),
    // A secondary same-origin playback GET disqualifies automatic replay,
    // but does not invalidate the first page's visible confirmation window.
    PlaybackGroup(Url, CancellationToken),
    Ineligible,
}

// Only the challenged document itself can supply a projection. This is not
// a cache: one manual continuation owns it, even for concurrent identical URLs.
#[derive(Default)]
enum Listing {
    #[default]
    Closed,
    Offered(Option<String>),
    Confirmed(String),
    Staged(String),
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{Purpose, Sessions};

    // 这些测试要写入 Cookie 分区，按宿主的顺序先安装同一个演示密钥。
    fn test_sessions(root: &std::path::Path) -> Sessions {
        park_storage::privacy::install(vec![7; 32]).unwrap();
        Sessions::new(root)
    }

    #[test]
    fn work_ids_exclude_urls_traversal_and_nested_encodings() {
        for id in [
            "123",
            "DEMO-01",
            "12abc/demo+name",
            "abc/%E4%B8%AD%20demo",
            "%ED%95%9C%EA%B8%80~demo_01",
            "demo-%E4%B8%AD",
            &"z".repeat(240),
        ] {
            assert!(ReadScope::browser_work_id(id));
        }
        for id in [
            "",
            "https://example.com",
            "/test",
            "a/../b",
            "a/a%2Fb",
            "a/%252f",
            "a/%00",
            "a/%20",
            "a/%2E",
            "a/name?x",
            "a/#x",
            "A/name",
            "1234567890123/name",
            "%ff",
            "%41",
            "%ED%95%9C%2E",
            "%ED%95%9C%252f",
            "%ED%95%9C%2Ffoo",
            "%ED%95%9C%5C",
            "%ED%95%9C%3Fquery",
            "%ED%95%9C%23fragment",
            "%ED%95%9C%0A",
            "%ED%95%9C%3Apass%40host",
            "%ED%95%9C%40host",
            &"z".repeat(241),
        ] {
            assert!(!ReadScope::browser_work_id(id));
        }
    }

    #[test]
    fn playback_optional_get_keeps_the_first_challenge_but_never_allows_replay() {
        let root = tempfile::tempdir().unwrap();
        let session = test_sessions(root.path())
            .partition("demo", Purpose::Source)
            .unwrap();
        let first = Url::parse("https://example.com/watch?v=1").unwrap();
        let extra = first.join("/download?v=1").unwrap();
        let other = Url::parse("https://other.example.com/watch?v=1").unwrap();
        let trace = ReadScope::observe_single_get();
        for page in [&first, &extra] {
            trace
                .browser_read(page, &Method::GET, false, &session)
                .unwrap();
            trace.note_listing_challenge(page, Some("key"));
        }
        assert!(trace.offered_partition(&first, "key"));
        assert!(!trace.offered_partition(&extra, "key"));
        assert!(trace.replay(&first).is_none());
        trace
            .browser_read(&other, &Method::GET, false, &session)
            .unwrap();
        assert!(!trace.offered_partition(&first, "key"));
    }

    #[test]
    fn read_only_query_is_bound_to_one_original_request() {
        let root = tempfile::tempdir().unwrap();
        let session = Sessions::new(root.path())
            .partition("demo", Purpose::Source)
            .unwrap();
        let page = Url::parse("https://demo.example.org/search").unwrap();
        let scope = ReadScope::observe();
        scope.browser_query(&page, "q=demo", &session).unwrap();
        let replay = scope.replay(&page).unwrap();
        replay.browser_query(&page, "q=demo", &session).unwrap();
        assert!(replay.browser_query(&page, "q=demo", &session).is_err());
        let replay = scope.replay(&page).unwrap();
        assert!(replay.browser_query(&page, "q=changed", &session).is_err());
        let replay = scope.replay(&page).unwrap();
        assert!(replay
            .browser_query(&page.join("/other").unwrap(), "q=demo", &session)
            .is_err());
        let replay = scope.replay(&page).unwrap();
        assert!(replay
            .browser_read(&page, &Method::POST, true, &session)
            .is_err());
        let refresh = ReadScope::observe_single_get();
        refresh.browser_query(&page, "q=demo", &session).unwrap();
        assert!(refresh.replay(&page).is_none());
    }

    #[test]
    fn browser_reads_require_same_origin_and_live_session_for_replay() {
        let root = tempfile::tempdir().unwrap();
        let sessions = test_sessions(root.path());
        let session = sessions.partition("demo", Purpose::Source).unwrap();
        let page = Url::parse("https://demo.example.org/item").unwrap();
        let other = Url::parse("https://other.example.org/item").unwrap();
        let observed = ReadScope::observe();
        observed
            .browser_read(&page, &Method::GET, false, &session)
            .unwrap();
        let replay = observed.replay(&page).unwrap();
        assert!(replay.is_replay());
        replay
            .browser_read(&page, &Method::HEAD, false, &session)
            .unwrap();
        assert!(replay
            .browser_read(&other, &Method::GET, false, &session)
            .is_err());

        let observed = ReadScope::observe();
        observed
            .browser_read(&page, &Method::POST, true, &session)
            .unwrap();
        assert!(observed.replay(&page).is_none());

        let observed = ReadScope::observe();
        observed
            .browser_read(&page, &Method::GET, false, &session)
            .unwrap();
        session.clear().unwrap();
        assert!(observed.replay(&page).is_none());
    }

    #[test]
    fn verified_listing_is_scoped_to_a_single_manual_ticket_and_session() {
        let root = tempfile::tempdir().unwrap();
        let session = test_sessions(root.path())
            .partition("demo", Purpose::Source)
            .unwrap();
        let page = Url::parse("https://example.com/list?sort=week").unwrap();
        let offer = |scope: ReadScope| {
            scope
                .browser_read(&page, &Method::GET, false, &session)
                .unwrap();
            scope.note_listing_challenge(&page, None);
            scope
        };
        let trace = offer(ReadScope::observe_home_feed());
        let retry = trace.feed_retry().unwrap();
        let refresh = offer(ReadScope::observe_single_get())
            .replay(&page)
            .unwrap();
        for scope in [&trace, &retry, &refresh] {
            assert!(!scope.stage_verified_listing(&page, "demo".into()));
        }
        let other = page.join("?sort=day").unwrap();
        let wrong = trace.replay(&other).unwrap();
        assert!(!wrong.stage_verified_listing(&page, "demo".into()));
        let ticket = trace.replay(&page).unwrap();
        assert!(ticket.can_stage_verified_listing(&page));
        assert!(!ticket.can_stage_verified_listing(&other));
        assert!(!ticket.stage_verified_listing(&other, "demo".into()));
        assert!(!ticket.stage_verified_listing(&page, " ".into()));
        assert!(!ticket.stage_verified_listing(&page, "x".repeat(512 * 1024 + 1)));
        assert!(ticket.stage_verified_listing(&page, "demo".into()));
        assert!(!ticket.can_stage_verified_listing(&page));
        assert!(!ticket.stage_verified_listing(&page, "replace".into()));
        assert!(ticket.take_verified_listing(&other).is_none());
        assert!(trace
            .replay(&page)
            .unwrap()
            .take_verified_listing(&page)
            .is_none());
        assert_eq!(ticket.take_verified_listing(&page).as_deref(), Some("demo"));
        assert!(!ticket.stage_verified_listing(&page, "reuse".into()));
        let revoked = offer(ReadScope::observe()).replay(&page).unwrap();
        assert!(revoked.stage_verified_listing(&page, "demo".into()));
        session.clear().unwrap();
        assert!(revoked.take_verified_listing(&page).is_none());
    }

    #[test]
    fn document_headers_follow_session_generation() {
        let root = tempfile::tempdir().unwrap();
        let sessions = test_sessions(root.path());
        let mut headers = http::HeaderMap::new();
        headers.insert("x-demo", http::HeaderValue::from_static("sample"));
        headers.insert(
            http::header::USER_AGENT,
            http::HeaderValue::from_static("demo-agent"),
        );
        let session = sessions
            .partition("demo", Purpose::Source)
            .unwrap()
            .with_request_headers(headers);
        let window = session
            .site_window(vec!["example.org".into()], true)
            .unwrap();
        let exported = window.request_headers().unwrap();
        assert_eq!(exported.get("x-demo").map(String::as_str), Some("sample"));
        assert!(!exported.contains_key("user-agent"));
        session.clear().unwrap();
        assert!(window.request_headers().is_err());
    }

    #[test]
    fn manual_verification_commits_cookie_and_agent_to_same_partition() {
        let root = tempfile::tempdir().unwrap();
        let sessions = test_sessions(root.path());
        let session = sessions.partition("demo", Purpose::Source).unwrap();
        let other = sessions.partition("other", Purpose::Source).unwrap();
        let url = Url::parse("https://example.com/demo").unwrap();
        let domains = vec!["example.com".to_owned()];
        let scope = ReadScope::observe();
        scope
            .browser_read(&url, &Method::GET, false, &session)
            .unwrap();
        let replay = scope.replay(&url).unwrap();
        let window = session.site_window(domains.clone(), true).unwrap();
        window
            .finish_verification(&url, &["demo=sample; Path=/; Secure".to_owned()], "Demo-UA")
            .unwrap();
        assert_eq!(
            session
                .cookies(&url, &domains)
                .unwrap()
                .get("demo")
                .map(String::as_str),
            Some("sample")
        );
        assert_eq!(session.verified_agent(&url).unwrap().unwrap(), "Demo-UA");
        assert!(!other.cookies(&url, &domains).unwrap().contains_key("demo"));
        assert!(other.verified_agent(&url).unwrap().is_none());
        replay
            .browser_read(&url, &Method::GET, false, &session)
            .unwrap();
        session.clear().unwrap();
        assert!(!replay.active());
    }

    #[test]
    fn verification_allows_matching_declared_cookie_domains_but_pins_navigation() {
        let root = tempfile::tempdir().unwrap();
        let sessions = test_sessions(root.path());
        let session = sessions.partition("demo", Purpose::Source).unwrap();
        let parent = Url::parse("https://example.org/").unwrap();
        let target = Url::parse("https://www.example.org/page").unwrap();
        let sibling = Url::parse("https://api.example.org/").unwrap();
        let domains = vec!["example.org".to_owned()];
        for url in [&parent, &sibling] {
            session
                .sync_browser_verification(
                    url,
                    &domains,
                    &["private=demo; Path=/; Secure".into()],
                    "",
                )
                .unwrap();
        }
        let window = session
            .verification_window(&target, domains.clone())
            .unwrap();
        assert!(window.allowed(&target));
        assert!(!window.allowed(&parent));
        assert!(!window.allowed(&sibling));
        assert!(window.seed().unwrap().is_empty());
        assert!(window
            .finish_verification(&sibling, &[], "Demo-UA")
            .is_err());
        for domain in ["org", "other.org", "api.example.org"] {
            let invalid = format!("example=no; Path=/; Secure; Domain={domain}");
            assert!(window
                .finish_verification(&target, &[invalid], "Demo-UA")
                .is_err());
        }
        let cookie = "example=yes; Path=/; Secure; HttpOnly; Domain=.example.org".to_owned();
        window
            .finish_verification(&target, &[cookie], "Demo-UA")
            .unwrap();
        let next = session
            .verification_window(&target, domains.clone())
            .unwrap();
        let rows = next.seed().unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].0, "https://www.example.org/");
        assert!(rows[0].1.contains("Domain=example.org"));
        assert!(rows[0].1.contains("HttpOnly"));
        assert_eq!(
            session.cookies(&target, &domains).unwrap()["example"],
            "yes"
        );
        next.finish_verification(&target, &[], "Demo-UA").unwrap();
        assert!(session.cookies(&target, &domains).unwrap().is_empty());
        assert_eq!(
            session.cookies(&parent, &domains).unwrap()["private"],
            "demo"
        );
    }

    #[test]
    fn authorized_window_narrows_only_valid_undeclared_parent_cookies() {
        let root = tempfile::tempdir().unwrap();
        let sessions = test_sessions(root.path());
        let session = sessions.partition("demo", Purpose::Source).unwrap();
        let target = Url::parse("https://www.example.co.uk/").unwrap();
        let domains = vec!["www.example.co.uk".to_owned()];
        let window = session.site_window(domains.clone(), true).unwrap();
        let parent = "example=yes; Domain=.example.co.uk; Secure; Path=/".to_owned();
        for invalid in [
            "bad=no; Domain=.co.uk; Secure; Path=/",
            "bad=no; Domain=.ample.co.uk; Secure; Path=/",
            "bad=no; Domain=api.example.co.uk; Secure; Path=/",
            "__Host-bad=no; Domain=.example.co.uk; Secure; Path=/",
            "__Secure-bad=no; Domain=.example.co.uk; Path=/",
        ] {
            assert!(window
                .finish_login(&target, &[parent.clone(), invalid.into()])
                .is_err());
            assert!(session.cookies(&target, &domains).unwrap().is_empty());
        }
        window.finish_login(&target, &[parent]).unwrap();
        let verification = session
            .verification_window(&target, domains.clone())
            .unwrap();
        let rows = verification.seed().unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].0, target.as_str());
        assert!(!rows[0].1.contains("Domain="));
        assert_eq!(
            session.cookies(&target, &domains).unwrap()["example"],
            "yes"
        );
        for host in [
            "example.co.uk",
            "api.example.co.uk",
            "sub.www.example.co.uk",
        ] {
            let url = Url::parse(&format!("https://{host}/")).unwrap();
            assert!(session
                .header(&url, &session.token().unwrap())
                .unwrap()
                .is_empty());
        }
    }

    #[test]
    fn login_rotates_grants_and_keeps_only_the_matching_origins_browser_identity() {
        let root = tempfile::tempdir().unwrap();
        let sessions = test_sessions(root.path());
        let session = sessions.partition("demo", Purpose::Source).unwrap();
        let url = Url::parse("https://www.example.org/").unwrap();
        let other = Url::parse("https://api.example.org/").unwrap();
        let domains = vec!["example.org".to_owned()];
        let window = session.site_window(domains.clone(), true).unwrap();
        window
            .finish_verification(&url, &["demo=sample; Secure; Path=/".into()], "Demo-UA")
            .unwrap();
        session.login_completed().unwrap();
        assert!(!window.active());
        assert!(window.finish_login(&url, &[]).is_err());
        assert_eq!(session.cookies(&url, &domains).unwrap()["demo"], "sample");
        assert_eq!(
            session.browser_user_agent(&url).unwrap().as_deref(),
            Some("Demo-UA")
        );
        assert!(session.browser_user_agent(&other).unwrap().is_none());
        let custom = session
            .clone()
            .with_user_agent(http::HeaderValue::from_static("Custom-UA"));
        assert_eq!(
            custom.browser_user_agent(&url).unwrap().as_deref(),
            Some("Custom-UA")
        );
        session.clear().unwrap();
        assert!(session.browser_user_agent(&url).unwrap().is_none());
        assert!(session.cookies(&url, &domains).unwrap().is_empty());
    }

    #[test]
    fn only_active_web_windows_receive_credential_free_proxy_endpoints() {
        let root = tempfile::tempdir().unwrap();
        let sessions = test_sessions(root.path());
        let session = sessions.partition("demo", Purpose::Source).unwrap();
        let window = |url: &str| {
            let transport = crate::Transport::new(
                Some(Url::parse(url).unwrap()),
                crate::Transport::public_roots(),
            )
            .unwrap();
            session
                .site_window(vec!["example.org".into()], true)
                .unwrap()
                .with_transport(&transport)
        };
        let grant = window("http://proxy.example.org:8080");
        assert_eq!(grant.proxy_url(), Some("http://proxy.example.org:8080/"));
        assert!(window("http://demo:demo@proxy.example.org")
            .proxy_url()
            .is_none());
        session.clear().unwrap();
        assert!(grant.proxy_url().is_none());
    }
}

/// 首次读取只记录网络操作的来源。手动确认后的读取在发出每一跳前执行同一约束。
pub struct ReadScope {
    observed: Mutex<Observed>,
    required: Option<(Url, CancellationToken)>,
    single_get: bool,
    home_feed: bool,
    // Only an explicitly read-only query may be resumed. Never retain its raw body.
    query: Mutex<Option<[u8; 32]>>,
    expected_query: Option<[u8; 32]>,
    listing: Mutex<Listing>,
}

impl ReadScope {
    pub fn observe() -> Self {
        Self {
            observed: Mutex::new(Observed::Empty),
            required: None,
            single_get: false,
            home_feed: false,
            query: Mutex::new(None),
            expected_query: None,
            listing: Mutex::default(),
        }
    }

    /// 自动刷新播放地址只允许重新读取首次调用中唯一一次 GET 的原地址。
    pub fn observe_single_get() -> Self {
        Self {
            single_get: true,
            ..Self::observe()
        }
    }

    pub fn observe_home_feed() -> Self {
        Self {
            home_feed: true,
            ..Self::observe()
        }
    }

    pub fn is_single_get(&self) -> bool {
        self.single_get
    }

    pub fn replay(&self, page: &Url) -> Option<Self> {
        self.continuation(Some(page))
    }

    /// 首页瞬时失败后的下一次读取。沿用原分区、同源和只读查询约束，
    /// 不允许把一次人工确认再次转换成自动重放。
    pub fn feed_retry(&self) -> Option<Self> {
        self.continuation(None)
    }

    // Only a feed can retry automatically. A subsequent manual confirmation
    // always ends the retry chain, even if its own read fails.
    fn continuation(&self, confirmation: Option<&Url>) -> Option<Self> {
        if !self.home_feed && (confirmation.is_none() || self.is_replay()) {
            return None;
        }
        if !self.active() {
            return None;
        }
        let state = self.observed.lock().ok()?;
        let Observed::One(url, generation) = &*state else {
            return None;
        };
        if generation.is_cancelled()
            || confirmation.is_some_and(|page| page.origin() != url.origin())
        {
            return None;
        }
        let expected_query = *self.query.lock().ok()?;
        let listing = if !self.single_get
            && !self.is_replay()
            && confirmation == Some(url)
            && expected_query.is_none()
        {
            std::mem::take(&mut *self.listing.lock().ok()?)
        } else {
            Listing::Closed
        };
        Some(Self {
            required: Some((url.clone(), generation.clone())),
            home_feed: confirmation.is_none(),
            single_get: self.single_get,
            expected_query,
            listing: Mutex::new(listing),
            ..Self::observe()
        })
    }

    pub fn active(&self) -> bool {
        self.required.as_ref().is_none_or(|(_, token)| {
            !token.is_cancelled()
                && self
                    .observed
                    .lock()
                    .is_ok_and(|state| !matches!(*state, Observed::Ineligible))
        })
    }

    /// Browser replay cannot inspect individual redirects, so it must reject them.
    pub fn is_replay(&self) -> bool {
        self.required.is_some()
    }

    pub fn is_manual_replay(&self) -> bool {
        self.is_replay() && !self.home_feed
    }

    /// Only a short public identifier may accompany a document callback.
    /// In particular, reject URLs and structured or signed request data.
    pub fn browser_work_id(work: &str) -> bool {
        if let Some((key, slug)) = work.split_once('/') {
            if !(1..=12).contains(&key.len())
                || !key
                    .bytes()
                    .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit())
                || !(1..=240).contains(&slug.len())
                || slug.contains(char::is_whitespace)
            {
                return false;
            }
            return percent_encoding::percent_decode_str(slug)
                .decode_utf8()
                .is_ok_and(|text| {
                    !text.trim().is_empty()
                        && text
                            .chars()
                            .all(|c| c.is_alphanumeric() || matches!(c, '+' | '_' | '-' | ' '))
                });
        }
        if !(1..=240).contains(&work.len()) || !work.is_ascii() {
            return false;
        }
        // Validate the decoded letters, never rewrite the opaque ID. A bare
        // percent, a second encoding, or any path/URL delimiter fails closed.
        percent_encoding::percent_decode_str(work)
            .decode_utf8()
            .is_ok_and(|text| {
                (!work.contains('%') || !text.is_ascii())
                    && text
                        .chars()
                        .all(|c| c.is_alphanumeric() || matches!(c, '_' | '-' | '~'))
            })
    }

    /// Called only for a plain browser GET that actually requested confirmation.
    /// Unlike the ordinary replay policy, an origin match alone is insufficient.
    pub fn note_listing_challenge(&self, url: &Url, partition: Option<&str>) {
        if self.is_replay() || !public_https(url) {
            return;
        }
        if let Ok(state) = self.observed.lock() {
            if matches!(&*state, Observed::One(first, _) | Observed::PlaybackGroup(first, _) if first == url)
            {
                if let Ok(mut slot) = self.listing.lock() {
                    *slot = Listing::Offered(partition.map(str::to_owned));
                }
            }
        }
    }

    /// A playback request can identify its own verification window, but
    /// cannot stage a document or turn a line refresh into another grant.
    pub fn playback_challenge(&self, url: &Url) -> bool {
        self.single_get && !self.is_replay()
            && self.observed.lock().is_ok_and(|state| {
                matches!(&*state, Observed::One(first, token) | Observed::PlaybackGroup(first, token) if first == url && !token.is_cancelled())
            })
            && self.listing.lock().is_ok_and(|slot| matches!(*slot, Listing::Offered(_)))
    }

    fn listing_matches(&self, url: &Url) -> bool {
        self.is_manual_replay()
            && self.required.as_ref().is_some_and(|(page, _)| page == url)
            && self.active()
    }

    pub(crate) fn offered_partition(&self, url: &Url, key: &str) -> bool {
        (self.listing_matches(url) || self.playback_challenge(url))
            && self
                .listing
                .lock()
                .is_ok_and(|slot| matches!(&*slot, Listing::Offered(Some(id)) if id == key))
    }

    // Only the matching visible window may authorize its ticket, and only
    // after the session has accepted the user's verification.
    pub(crate) fn confirm_partition(&self, url: &Url, key: &str) {
        if !self.listing_matches(url) {
            return;
        }
        if let Ok(mut slot) = self.listing.lock() {
            if matches!(&*slot, Listing::Offered(Some(id)) if id == key) {
                *slot = Listing::Confirmed(key.to_owned());
            }
        }
    }

    pub fn take_verified_partition(&self, url: &Url, key: &str) -> bool {
        if !self.listing_matches(url) {
            return false;
        }
        let Ok(mut slot) = self.listing.lock() else {
            return false;
        };
        if !matches!(&*slot, Listing::Confirmed(id) if id == key) {
            return false;
        }
        *slot = Listing::Closed;
        true
    }

    pub fn has_verified_read(&self, url: &Url, key: &str) -> bool {
        self.listing_matches(url)
            && self.listing.lock().is_ok_and(|slot| match &*slot {
                Listing::Confirmed(id) => id == key,
                Listing::Staged(_) => true,
                _ => false,
            })
    }

    pub fn can_stage_verified_listing(&self, url: &Url) -> bool {
        self.listing_matches(url)
            && self
                .listing
                .lock()
                .is_ok_and(|slot| matches!(*slot, Listing::Offered(_) | Listing::Confirmed(_)))
    }

    pub fn stage_verified_listing(&self, url: &Url, html: String) -> bool {
        if html.len() > 512 * 1024 || html.trim().is_empty() || !self.listing_matches(url) {
            return false;
        }
        let Ok(mut slot) = self.listing.lock() else {
            return false;
        };
        if !matches!(*slot, Listing::Offered(_) | Listing::Confirmed(_)) {
            return false;
        }
        *slot = Listing::Staged(html);
        true
    }

    pub fn take_verified_listing(&self, url: &Url) -> Option<String> {
        if !self.listing_matches(url) {
            return None;
        }
        let mut slot = self.listing.lock().ok()?;
        if !matches!(*slot, Listing::Staged(_)) {
            return None;
        }
        let Listing::Staged(html) = std::mem::take(&mut *slot) else {
            return None;
        };
        Some(html)
    }

    pub fn browser_read(
        &self,
        url: &Url,
        method: &Method,
        has_body: bool,
        session: &crate::Session,
    ) -> Result<(), Error> {
        let request = Request {
            url: url.clone(),
            method: method.clone(),
            body: has_body.then(|| Vec::new().into()),
            headers: Default::default(),
            connect_address: None,
            follow_redirects: true,
        };
        self.hop(&request, &session.token()?)
    }

    pub fn browser_query(
        &self,
        url: &Url,
        body: &str,
        session: &crate::Session,
    ) -> Result<(), Error> {
        self.record_query(url, body.as_bytes(), &session.token()?)
    }

    pub(crate) fn record_query(
        &self,
        url: &Url,
        body: &[u8],
        epoch: &CancellationToken,
    ) -> Result<(), Error> {
        use sha2::{Digest, Sha256};
        if self.single_get || body.len() > 2_097_152 || !public_https(url) {
            return self.side_effect();
        }
        let mut hash = Sha256::new();
        hash.update(url.as_str().as_bytes());
        hash.update([0]);
        hash.update(body);
        let fingerprint: [u8; 32] = hash.finalize().into();
        {
            let mut query = self.query.lock().map_err(|_| Error::Blocked)?;
            if (self.is_replay() && (self.expected_query != Some(fingerprint) || query.is_some()))
                || query.is_some_and(|previous| previous != fingerprint)
            {
                drop(query);
                return self.side_effect();
            }
            *query = Some(fingerprint);
        }
        self.record_origin(url, epoch)
    }

    pub fn side_effect(&self) -> Result<(), Error> {
        *self.observed.lock().map_err(|_| Error::Blocked)? = Observed::Ineligible;
        if self.required.is_some() {
            Err(Error::Blocked)
        } else {
            Ok(())
        }
    }

    pub(crate) fn hop(
        &self,
        request: &Request,
        generation: &CancellationToken,
    ) -> Result<(), Error> {
        if !self.active() {
            return Err(Error::Cancelled);
        }
        if !matches!(request.method, Method::GET | Method::HEAD)
            || (self.single_get && request.method != Method::GET)
            || request.body.is_some()
            || !public_https(&request.url)
        {
            return self.side_effect();
        }
        self.record_origin(&request.url, generation)
    }

    fn record_origin(&self, url: &Url, generation: &CancellationToken) -> Result<(), Error> {
        if !self.active() || generation.is_cancelled() {
            return Err(Error::Cancelled);
        }
        if self.required.as_ref().is_some_and(|(expected, _)| {
            if self.single_get {
                expected != url
            } else {
                expected.origin() != url.origin()
            }
        }) {
            return self.side_effect();
        }
        let mut state = self.observed.lock().map_err(|_| Error::Blocked)?;
        match &*state {
            Observed::Empty => *state = Observed::One(url.clone(), generation.clone()),
            Observed::One(previous, token) | Observed::PlaybackGroup(previous, token)
                if previous.origin() != url.origin()
                    || token.is_cancelled()
                    || (self.single_get && self.is_replay()) =>
            {
                *state = Observed::Ineligible;
                if self.is_replay() {
                    return Err(Error::Blocked);
                }
            }
            Observed::One(previous, token) if self.single_get => {
                *state = Observed::PlaybackGroup(previous.clone(), token.clone());
            }
            _ => {}
        }
        Ok(())
    }
}
