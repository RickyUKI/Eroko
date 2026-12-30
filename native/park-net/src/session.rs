use crate::Error;
use cookie_store::CookieStore;
use http::{HeaderMap, HeaderValue};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard};
use tokio_util::sync::CancellationToken;
use url::Url;

#[derive(Clone, Copy, Hash, PartialEq, Eq)]
pub enum Purpose {
    Source,
    Media,
    ExternalImage,
    Repository,
    Translation,
}
impl Purpose {
    pub(crate) fn credentials(self) -> bool {
        matches!(self, Self::Source)
    }
}

struct Partition {
    checkpoint: Option<String>,
    verified_agents: HashMap<url::Origin, http::HeaderValue>,
    jar: CookieStore,
    generation: CancellationToken,
    browser_epoch: u64,
    directory: Option<PathBuf>,
    reload: bool,
}
impl Partition {
    fn renew_generation(&mut self) {
        self.generation.cancel();
        self.generation = CancellationToken::new();
        self.browser_epoch += 1;
    }

    fn commit(&mut self, jar: CookieStore) -> Result<(), Error> {
        if let Some(directory) = &self.directory {
            self.reload = true;
            crate::jar::save(directory, &jar)?;
        }
        self.jar = jar;
        self.reload = false;
        Ok(())
    }
}

fn seed_entries(
    store: &CookieStore,
    domains: &[String],
    verification: Option<&Url>,
) -> Vec<(String, String)> {
    let mut rows = Vec::new();
    for c in store.iter_unexpired() {
        let host = match &c.domain {
            cookie_store::CookieDomain::HostOnly(h) | cookie_store::CookieDomain::Suffix(h) => h,
            _ => continue,
        };
        let Ok(mut url) = Url::parse(&format!("https://{host}/")) else {
            continue;
        };
        if !crate::public_https(&url) || crate::authorize(&url, domains).is_err() {
            continue;
        }
        if let Some(target) = verification {
            // Seed only cookies applicable to this host. A declared parent-domain
            // cookie may apply, a parent host-only cookie or sibling cookie cannot.
            if !c.domain.matches(target) || url.set_host(target.host_str()).is_err() {
                continue;
            }
        }
        url.set_path(c.path.as_ref());
        let mut raw = cookie::Cookie::from(c.clone());
        raw.set_path(c.path.as_ref().to_string());
        if let Some(value) = c.secure() {
            raw.set_secure(value);
        }
        if let Some(value) = c.http_only() {
            raw.set_http_only(value);
        }
        if let Some(value) = c.same_site() {
            raw.set_same_site(value);
        }
        rows.push((url.to_string(), raw.to_string()));
    }
    rows
}

fn parse_webview_cookie<'a>(
    url: &Url,
    domains: &[String],
    line: &'a str,
    narrow_parent: bool,
) -> Result<cookie::Cookie<'a>, Error> {
    if line.len() > 16384 {
        return Err(Error::Limit);
    }
    let mut raw = cookie::Cookie::parse(line).map_err(|_| Error::Blocked)?;
    // Check the original attributes before narrowing a Domain cookie to host-only.
    if url.scheme() != "https"
        || (raw.name().starts_with("__Secure-") && raw.secure() != Some(true))
        || (raw.name().starts_with("__Host-")
            && (raw.secure() != Some(true) || raw.path() != Some("/") || raw.domain().is_some()))
    {
        return Err(Error::Blocked);
    }
    if let Some(host) = raw.domain() {
        let origin = Url::parse(&format!("https://{host}/")).map_err(|_| Error::Blocked)?;
        let domain = origin.host_str().ok_or(Error::Blocked)?;
        if !crate::public_https(&origin)
            || !domain.eq_ignore_ascii_case(host)
            || domain.ends_with('.')
            || psl::domain_str(domain).is_none()
        {
            return Err(Error::Blocked);
        }
        if crate::authorize(&origin, domains).is_err() {
            // A site may set Domain=example.org when only www.example.org is
            // declared. Import for this authorized host alone, never its siblings.
            let parent_matches = url
                .host_str()
                .and_then(|host| host.strip_suffix(domain))
                .is_some_and(|prefix| prefix.ends_with('.') && prefix.len() > 1);
            if !narrow_parent || !parent_matches || crate::authorize(url, domains).is_err() {
                return Err(Error::Blocked);
            }
            raw.unset_domain();
        }
    }
    Ok(raw)
}

/// 只授予当前可见站点窗口其分区内的 HTTPS 会话；注销或恢复会立即撤回授权。
pub struct SiteWindow {
    session: Session,
    domains: Vec<String>,
    verification: Option<Url>,
    browser_partition: Option<String>,
    manual_read: std::sync::Weak<crate::ReadScope>,
    proxy: Option<String>,
    epoch: CancellationToken,
    login: bool,
    snapshot: Mutex<CookieStore>,
}
impl SiteWindow {
    /// Match a user-opened work to a later playback read. This is only an
    /// identity, never a verification target or a manual-read capability.
    pub fn with_original_91_partition(mut self, address: &Url, digest: &str) -> Self {
        if !self.login
            && self.verification.is_none()
            && self.session.owner.as_ref() == "porn91"
            && address
                .as_str()
                .strip_prefix("https://91porn.com/view_video.php?viewkey=")
                .is_some_and(|id| {
                    (5..=64).contains(&id.len()) && id.bytes().all(|b| b.is_ascii_alphanumeric())
                })
            && self.allowed(address)
        {
            self.browser_partition = self.session.browser_partition(digest, address);
        }
        self
    }

    pub fn with_browser_partition(mut self, digest: &str, scope: &Arc<crate::ReadScope>) -> Self {
        self.browser_partition = self.verification.as_ref().and_then(|url| {
            self.session
                .browser_partition(digest, url)
                .filter(|key| scope.offered_partition(url, key))
        });
        if self.browser_partition.is_some() {
            self.manual_read = Arc::downgrade(scope);
        }
        self
    }

    pub fn browser_partition(&self) -> Option<&str> {
        self.browser_partition.as_deref().filter(|_| self.active())
    }

    /// Only a credential-free HTTP(S) endpoint can be represented by the web view.
    pub fn with_transport(mut self, transport: &crate::Transport) -> Self {
        self.proxy = transport
            .proxy
            .as_ref()
            .filter(|proxy| proxy.username().is_empty() && proxy.password().is_none())
            .map(Url::to_string);
        self
    }

    pub fn proxy_url(&self) -> Option<&str> {
        self.proxy.as_deref().filter(|_| self.active())
    }

    /// Headers apply to the initial authorized document only.
    pub fn request_headers(&self) -> Result<std::collections::HashMap<String, String>, Error> {
        if !self.active() {
            return Err(Error::Cancelled);
        }
        self.session
            .request_headers
            .iter()
            .filter(|(name, _)| *name != http::header::USER_AGENT)
            .map(|(name, value)| {
                Ok((
                    name.as_str().to_owned(),
                    value.to_str().map_err(|_| Error::Blocked)?.to_owned(),
                ))
            })
            .collect()
    }
    pub fn user_agent(&self) -> Option<String> {
        self.session
            .request_headers
            .get(http::header::USER_AGENT)?
            .to_str()
            .ok()
            .map(str::to_owned)
    }
    pub fn active(&self) -> bool {
        !self.epoch.is_cancelled()
    }
    pub fn allowed(&self, url: &Url) -> bool {
        let mut url = url.clone();
        url.set_fragment(None);
        self.active()
            && crate::public_https(&url)
            && self
                .verification
                .as_ref()
                .is_none_or(|target| target.origin() == url.origin())
            && crate::authorize(&url, &self.domains).is_ok()
    }
    pub fn seed(&self) -> Result<Vec<(String, String)>, Error> {
        let snapshot = self.snapshot.lock().map_err(|_| Error::Storage)?;
        if !self.active() {
            return Err(Error::Cancelled);
        }
        Ok(seed_entries(
            &snapshot,
            &self.domains,
            self.verification.as_ref(),
        ))
    }
    pub fn finish_login(&self, url: &Url, cookies: &[String]) -> Result<(), Error> {
        self.finish(url, cookies, None)
    }

    pub fn finish_verification(
        &self,
        url: &Url,
        cookies: &[String],
        user_agent: &str,
    ) -> Result<(), Error> {
        if user_agent.is_empty()
            || user_agent.len() > 1024
            || !user_agent.bytes().all(|b| (32..127).contains(&b))
        {
            return Err(Error::Blocked);
        }
        let ua = http::HeaderValue::from_str(user_agent).map_err(|_| Error::Blocked)?;
        self.finish(url, cookies, Some(ua))?;
        if let (Some(scope), Some(key)) = (self.manual_read.upgrade(), self.browser_partition()) {
            scope.confirm_partition(url, key);
        }
        Ok(())
    }

    fn finish(
        &self,
        url: &Url,
        cookies: &[String],
        agent: Option<http::HeaderValue>,
    ) -> Result<(), Error> {
        if !self.login || !self.allowed(url) || cookies.len() > 1024 {
            return Err(Error::Blocked);
        }
        let mut snapshot = self.snapshot.lock().map_err(|_| Error::Storage)?;
        let mut state = self.session.lock()?;
        if !self.active() {
            return Err(Error::Cancelled);
        }
        let mut incoming = CookieStore::default();
        for line in cookies {
            let raw = parse_webview_cookie(url, &self.domains, line.as_str(), true)?;
            incoming.insert_raw(&raw, url).map_err(|_| Error::Blocked)?;
        }
        let mut next = state.jar.clone();
        let mut seen = snapshot.clone();
        // 当前地址可见的旧条目才可删除；另一网络请求已改动的条目不能被旧窗口覆盖。
        for old in snapshot
            .matches(url)
            .into_iter()
            .chain(incoming.matches(url))
        {
            let domain = String::from(&old.domain);
            // The host is pinned for verification navigation. The cookies in this
            // loop already match that URL, but can be scoped to a declared parent.
            if !Url::parse(&format!("https://{domain}/")).is_ok_and(|u| {
                crate::public_https(&u) && crate::authorize(&u, &self.domains).is_ok()
            }) {
                continue;
            }
            let path = old.path.as_ref();
            let name = old.name();
            if snapshot.get(&domain, path, name) != state.jar.get(&domain, path, name) {
                return Err(Error::Cancelled);
            }
            next.remove(&domain, path, name);
            seen.remove(&domain, path, name);
        }
        for updated in incoming.iter_unexpired() {
            if !updated.matches(url) {
                return Err(Error::Blocked);
            }
            next.insert(updated.clone(), url)
                .map_err(|_| Error::Blocked)?;
            seen.insert(updated.clone(), url)
                .map_err(|_| Error::Blocked)?;
        }
        state.commit(next)?;
        if let Some(agent) = agent {
            state.verified_agents.insert(url.origin(), agent);
        }
        *snapshot = seen;
        Ok(())
    }
}

static NEXT_SESSION_ID: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);

#[derive(Clone)]
pub struct Session {
    pub(crate) id: u64,
    owner: Arc<str>,
    part: Arc<Mutex<Partition>>,
    pub(crate) purpose: Purpose,
    pub(crate) request_headers: HeaderMap,
    pub(crate) user_agent: Option<http::HeaderValue>,
}
impl Session {
    /// An in-process key for a temporary WebKit store. Never derive it from
    /// cookies, account data, a URL path, or filesystem locations.
    pub fn browser_partition(&self, digest: &str, target: &Url) -> Option<String> {
        use sha2::{Digest, Sha256};
        if self.purpose != Purpose::Source
            || !self.request_headers.is_empty()
            || self.user_agent.is_some()
            || digest.len() != 64
            || !digest.bytes().all(|b| b.is_ascii_hexdigit())
            || !crate::public_https(target)
        {
            return None;
        }
        let epoch = self.part.lock().ok()?.browser_epoch;
        let key = format!(
            "{}:{epoch}:{digest}:{}",
            self.id,
            target.origin().ascii_serialization()
        );
        Some(format!("{:x}", Sha256::digest(key)))
    }

    /// Keep the same explicit override and per-origin fallback as native requests.
    pub fn browser_user_agent(&self, url: &Url) -> Result<Option<String>, Error> {
        let agent = match &self.user_agent {
            Some(value) => Some(value.clone()),
            None => self.verified_agent(url)?,
        };
        Ok(agent
            .as_ref()
            .and_then(|v| v.to_str().ok())
            .map(str::to_owned))
    }

    pub fn browser_seed(&self, domains: &[String]) -> Result<Vec<(String, String)>, Error> {
        if !self.purpose.credentials() {
            return Ok(Vec::new());
        }
        let state = self.lock()?;
        Ok(seed_entries(&state.jar, domains, None))
    }

    /// Limit a credentialed image web view to cookies applicable to its origin.
    pub fn browser_seed_for_origin(
        &self,
        domains: &[String],
        origin: &Url,
    ) -> Result<Vec<(String, String)>, Error> {
        crate::authorize(origin, domains)?;
        if !self.purpose.credentials() || !crate::public_https(origin) {
            return Err(Error::Blocked);
        }
        Ok(seed_entries(&self.lock()?.jar, domains, Some(origin)))
    }

    /// 把无界面浏览器获得的站点 Cookie 与 UA 同步回隔离分区，供原生请求与会话驱逐后的复用。
    pub fn sync_browser_verification(
        &self,
        url: &Url,
        domains: &[String],
        cookies: &[String],
        user_agent: &str,
    ) -> Result<(), Error> {
        crate::policy::authorize(url, domains)?;
        if !self.purpose.credentials() || !crate::public_https(url) || cookies.len() > 1024 {
            return Err(Error::Blocked);
        }
        let agent = if !user_agent.is_empty()
            && user_agent.len() <= 1024
            && user_agent.bytes().all(|b| (32..127).contains(&b))
        {
            http::HeaderValue::from_str(user_agent).ok()
        } else {
            None
        };
        let mut state = self.lock()?;
        let mut next = state.jar.clone();
        let mut changed = false;
        for line in cookies {
            let Ok(raw) = parse_webview_cookie(url, domains, line, false) else {
                continue;
            };
            let owned = cookie::Cookie::parse(raw.to_string()).map_err(|_| Error::Blocked)?;
            let same = state.jar.matches(url).into_iter().any(|existing| {
                existing.name() == owned.name() && existing.value() == owned.value()
            });
            if next.insert_raw(&owned, url).is_ok() && !same {
                changed = true;
            }
        }
        if changed {
            state.commit(next)?;
        }
        if let Some(ua) = agent {
            state.verified_agents.insert(url.origin(), ua);
        }
        Ok(())
    }

    pub fn site_window(&self, domains: Vec<String>, login: bool) -> Result<SiteWindow, Error> {
        if !self.purpose.credentials() {
            return Err(Error::Blocked);
        }
        let state = self.lock()?;
        Ok(SiteWindow {
            session: self.clone(),
            domains,
            verification: None,
            browser_partition: None,
            manual_read: std::sync::Weak::new(),
            proxy: None,
            epoch: state.generation.clone(),
            login,
            snapshot: Mutex::new(state.jar.clone()),
        })
    }

    pub fn verification_window(
        &self,
        target: &Url,
        domains: Vec<String>,
    ) -> Result<SiteWindow, Error> {
        let mut window = self.site_window(domains, true)?;
        if !window.allowed(target) {
            return Err(Error::Blocked);
        }
        window.verification = Some(target.clone());
        Ok(window)
    }

    pub(crate) fn verified_agent(&self, url: &Url) -> Result<Option<http::HeaderValue>, Error> {
        Ok(self.lock()?.verified_agents.get(&url.origin()).cloned())
    }
    pub fn with_request_headers(mut self, headers: HeaderMap) -> Self {
        if let Some(ua) = headers.get(http::header::USER_AGENT) {
            self.user_agent = Some(ua.clone());
        }
        self.request_headers = headers;
        self
    }
    pub fn with_user_agent(mut self, user_agent: http::HeaderValue) -> Self {
        self.user_agent = Some(user_agent);
        self
    }

    /// 用户粘贴的是 Cookie 请求头。只合并当前 HTTPS 主机的根路径条目。
    pub fn import_cookie_header(
        &self,
        url: &Url,
        domains: &[String],
        text: &str,
    ) -> Result<(), Error> {
        crate::authorize(url, domains)?;
        if !self.purpose.credentials()
            || !crate::public_https(url)
            || text.len() > 16384
            || text.chars().any(char::is_control)
        {
            return Err(Error::Blocked);
        }
        let mut state = self.lock()?;
        let mut next = state.jar.clone();
        let mut names = std::collections::HashSet::new();
        let text = text.trim();
        let text = text
            .get(..7)
            .filter(|p| p.eq_ignore_ascii_case("cookie:"))
            .map_or(text, |_| &text[7..]);
        for pair in text.split(';') {
            let (name, value) = pair.trim().split_once('=').ok_or(Error::Blocked)?;
            if http::HeaderName::from_bytes(name.as_bytes()).is_err()
                || !names.insert(name)
                || names.len() > 128
                || value
                    .bytes()
                    .any(|b| !(0x21..=0x7e).contains(&b) || matches!(b, b'"' | b',' | b'\\'))
            {
                return Err(Error::Blocked);
            }
            let cookie = cookie::Cookie::build((name.to_owned(), value.to_owned()))
                .secure(true)
                .path("/")
                .build();
            next.insert_raw(&cookie, url).map_err(|_| Error::Blocked)?;
        }
        state.commit(next)
    }

    pub fn purpose(&self) -> Purpose {
        self.purpose
    }
    /// 订阅检查只需比较账号上下文，凭据值始终留在分区内部。
    pub fn subscription_context(
        &self,
        names: &[String],
        version: &serde_json::Value,
        settings: &serde_json::Value,
        account: &serde_json::Value,
        proxy: &str,
    ) -> Result<String, Error> {
        use sha2::{Digest, Sha256};
        if !self.purpose.credentials() {
            return Err(Error::Blocked);
        }
        let state = self.lock()?;
        let mut auth = std::collections::BTreeMap::new();
        for cookie in state
            .jar
            .iter_unexpired()
            .filter(|c| names.iter().any(|name| name == c.name()))
        {
            let domain = match &cookie.domain {
                cookie_store::CookieDomain::HostOnly(d) | cookie_store::CookieDomain::Suffix(d) => {
                    d
                }
                _ => return Err(Error::Storage),
            };
            auth.insert(
                format!(
                    "{}\n{}\n{}",
                    domain.to_lowercase(),
                    cookie.path.as_ref(),
                    cookie.name()
                ),
                cookie.value(),
            );
        }
        let serialized = serde_json::to_vec(&(version, settings, account, auth, proxy))
            .map_err(|_| Error::Storage)?;
        Ok(format!("{:x}", Sha256::digest(serialized)))
    }
    fn lock(&self) -> Result<MutexGuard<'_, Partition>, Error> {
        let mut state = self.part.lock().map_err(|_| Error::Storage)?;
        if state.reload {
            state.jar = crate::jar::load(state.directory.as_ref().ok_or(Error::Storage)?)?;
            state.reload = false;
        }
        Ok(state)
    }
    pub(crate) fn token(&self) -> Result<CancellationToken, Error> {
        Ok(self.lock()?.generation.clone())
    }

    pub fn clear(&self) -> Result<(), Error> {
        let mut state = self.lock()?;
        state.verified_agents.clear();
        state.renew_generation();
        state.commit(CookieStore::default())
    }

    /// Retire pre-login grants without discarding the cookies and browser identity
    /// established by the login just completed in this partition.
    pub fn login_completed(&self) -> Result<(), Error> {
        let mut state = self.lock()?;
        state.renew_generation();
        Ok(())
    }

    pub fn invalidate(&self) -> Result<(), Error> {
        let mut state = self.part.lock().map_err(|_| Error::Storage)?;
        state.verified_agents.clear();
        state.renew_generation();
        state.reload = state.directory.is_some();
        Ok(())
    }
    pub fn restored(&self, checkpoint: Option<String>) -> Result<(), Error> {
        let mut state = self.lock()?;
        if state.checkpoint != checkpoint {
            state.verified_agents.clear();
            state.renew_generation();
            state.reload = state.directory.is_some();
            state.checkpoint = checkpoint;
        }
        Ok(())
    }

    pub fn cookies(
        &self,
        url: &Url,
        domains: &[String],
    ) -> Result<std::collections::BTreeMap<String, String>, Error> {
        crate::policy::authorize(url, domains)?;
        let state = self.lock()?;
        if !self.purpose.credentials() {
            return Err(Error::Blocked);
        }
        Ok(state
            .jar
            .get_request_values(url)
            .map(|(k, v)| (k.to_owned(), v.to_owned()))
            .collect())
    }

    pub fn set_cookies(
        &self,
        url: &Url,
        domains: &[String],
        values: &std::collections::BTreeMap<String, String>,
    ) -> Result<(), Error> {
        crate::policy::authorize(url, domains)?;
        if !self.purpose.credentials() {
            return Err(Error::Blocked);
        }
        let host = url.host_str().ok_or(Error::Blocked)?;
        let mut state = self.lock()?;
        let mut next = state.jar.clone();
        for (name, value) in values {
            if name.is_empty()
                || !name
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"!#$%&'*+-.^_`|~".contains(&b))
                || value
                    .bytes()
                    .any(|b| b <= 0x20 || b >= 0x7f || matches!(b, b'"' | b',' | b';' | b'\\'))
            {
                return Err(Error::Blocked);
            }
            if next
                .get_request_values(url)
                .any(|(k, v)| k == name && v == value)
            {
                continue;
            }
            if name.starts_with("__Host-")
                || name.starts_with("__Secure-")
                || psl::suffix_str(host) == Some(host)
            {
                return Err(Error::Blocked);
            }
            let raw = cookie::Cookie::build((name.clone(), value.clone()))
                .domain(host.to_owned())
                .path("/")
                .expires(
                    cookie::time::OffsetDateTime::now_utc() + cookie::time::Duration::days(365),
                )
                .build();
            next.insert_raw(&raw, url).map_err(|_| Error::Blocked)?;
        }
        state.commit(next)
    }

    pub fn clear_host(&self, url: &Url, domains: &[String]) -> Result<(), Error> {
        crate::policy::authorize(url, domains)?;
        if !self.purpose.credentials() {
            return Err(Error::Blocked);
        }
        let mut state = self.lock()?;
        state.verified_agents.remove(&url.origin());
        state.renew_generation();
        let keep = state
            .jar
            .iter_unexpired()
            .filter(|c| !c.domain.matches(url))
            .cloned()
            .map(Ok::<_, Error>);
        let next = CookieStore::from_cookies(keep, false)?;
        state.commit(next)
    }

    pub(crate) fn header(&self, url: &Url, epoch: &CancellationToken) -> Result<String, Error> {
        let state = self.lock()?;
        if epoch.is_cancelled() {
            return Err(Error::Cancelled);
        }
        if !self.purpose.credentials() {
            return Ok(String::new());
        }
        let mut values = state.jar.matches(url);
        values.sort_by_key(|cookie| std::cmp::Reverse(cookie.path.as_ref().len()));
        let mut header = String::new();
        for cookie in values {
            if !header.is_empty() {
                header.push_str("; ");
            }
            header.push_str(cookie.name());
            header.push('=');
            header.push_str(cookie.value());
        }
        Ok(header)
    }
    pub(crate) fn accept(
        &self,
        url: &Url,
        cookies: &[HeaderValue],
        check: impl Fn() -> Result<(), Error>,
    ) -> Result<(), Error> {
        if !self.purpose.credentials() || cookies.is_empty() {
            return Ok(());
        }
        let mut state = self.lock()?;
        check()?;
        let mut next = None;
        let mut changed = false;
        for raw in cookies {
            let Some(cookie) = raw
                .to_str()
                .ok()
                .and_then(|v| cookie::Cookie::parse(v).ok())
            else {
                continue;
            };
            if cookie
                .domain()
                .is_some_and(|d| psl::suffix_str(d) == Some(d))
            {
                continue;
            }
            let secure = url.scheme() == "https" && cookie.secure() == Some(true);
            if (cookie.secure() == Some(true) && !secure)
                || (cookie.name().starts_with("__Secure-") && !secure)
                || (cookie.name().starts_with("__Host-")
                    && (!secure || cookie.path() != Some("/") || cookie.domain().is_some()))
            {
                continue;
            }
            let Ok(candidate) = cookie_store::Cookie::try_from_raw_cookie(&cookie, url) else {
                continue;
            };
            let Some(domain) = candidate.domain.as_cow() else {
                continue;
            };
            // Compare effective path, domain and absolute expiration,
            // including renewed Max-Age. Raw cookie equality omits SameSite.
            let jar = next.as_ref().unwrap_or(&state.jar);
            let old = jar.get(&domain, candidate.path.as_ref(), candidate.name());
            if old.is_some_and(|c| c == &candidate && c.same_site() == candidate.same_site()) {
                continue;
            }
            let pending = next.get_or_insert_with(|| state.jar.clone());
            if pending.insert(candidate.into_owned(), url).is_ok() {
                changed = true;
            }
        }
        if let Some(next) = next.filter(|_| changed) {
            check()?;
            state.commit(next)?;
        }
        Ok(())
    }
}

/// A slow or damaged cookie jar must not hold up another site's image or
/// media requests. A failed initialization can be retried on the next call.
#[derive(Default)]
struct SessionSlot {
    value: std::sync::OnceLock<Session>,
    load: Mutex<()>,
}

pub struct Sessions {
    root: PathBuf,
    entries: Mutex<HashMap<(String, Purpose), Arc<SessionSlot>>>,
}

impl Sessions {
    pub fn new(root: &Path) -> Self {
        Self {
            root: root.to_owned(),
            entries: Mutex::default(),
        }
    }

    fn slot(&self, owner: &str, purpose: Purpose) -> Result<Arc<SessionSlot>, Error> {
        if owner.is_empty()
            || owner.len() > 100
            || !owner
                .bytes()
                .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'_' | b'-'))
        {
            return Err(Error::Blocked);
        }
        let mut entries = self.entries.lock().map_err(|_| Error::Storage)?;
        Ok(entries
            .entry((owner.to_owned(), purpose))
            .or_default()
            .clone())
    }

    pub fn partition(&self, owner: &str, purpose: Purpose) -> Result<Session, Error> {
        let slot = self.slot(owner, purpose)?;
        if let Some(ready) = slot.value.get() {
            return Ok(ready.clone());
        }
        let _load = slot.load.lock().map_err(|_| Error::Storage)?;
        if let Some(ready) = slot.value.get() {
            return Ok(ready.clone());
        }
        let directory = purpose.credentials().then(|| {
            use std::fmt::Write;
            let mut encoded = String::with_capacity(owner.len() * 2);
            for byte in owner.bytes() {
                write!(encoded, "{byte:02x}").unwrap();
            }
            self.root.join("cookie_jars").join(encoded)
        });
        let jar = match &directory {
            Some(dir) => crate::jar::load(dir)?,
            None => CookieStore::default(),
        };
        let session = Session {
            id: NEXT_SESSION_ID.fetch_add(1, std::sync::atomic::Ordering::Relaxed),
            owner: Arc::from(owner),
            request_headers: HeaderMap::new(),
            user_agent: None,
            part: Arc::new(Mutex::new(Partition {
                verified_agents: HashMap::new(),
                checkpoint: None,
                jar,
                generation: CancellationToken::new(),
                browser_epoch: 0,
                directory,
                reload: false,
            })),
            purpose,
        };
        let _ = slot.value.set(session.clone());
        Ok(session)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn repeated_cookie_skips_persistence_but_preserves_changes_and_deletion() {
        park_storage::privacy::install(vec![7; 32]).unwrap();
        let root = tempfile::tempdir().unwrap();
        let session = Sessions::new(root.path())
            .partition("demo", Purpose::Source)
            .unwrap();
        let url = Url::parse("https://demo.example/").unwrap();
        let token = session.token().unwrap();
        let add = |s| session.accept(&url, &[HeaderValue::from_static(s)], || Ok(()));
        let initial = "sid=demo; Path=/; Secure; HttpOnly; SameSite=Strict";
        add(initial).unwrap();
        // A duplicate must succeed even with no writable storage.
        let file = tempfile::NamedTempFile::new_in(root.path()).unwrap();
        let dir = session
            .lock()
            .unwrap()
            .directory
            .replace(file.path().into());
        add(initial).unwrap();
        session.lock().unwrap().directory = dir;
        add("sid=demo; Path=/; Secure; HttpOnly; SameSite=Lax").unwrap();
        assert_eq!(
            session
                .lock()
                .unwrap()
                .jar
                .get("demo.example", "/", "sid")
                .unwrap()
                .same_site(),
            Some(cookie::SameSite::Lax)
        );
        session
            .accept(
                &url,
                &[
                    HeaderValue::from_static("sid=changed; Path=/"),
                    HeaderValue::from_static(initial),
                ],
                || Ok(()),
            )
            .unwrap();
        assert_eq!(session.header(&url, &token).unwrap(), "sid=demo");
        let subdomain = Url::parse("https://sub.demo.example/").unwrap();
        assert_eq!(session.header(&subdomain, &token).unwrap(), "");
        add("sid=demo; Domain=demo.example; Path=/; Secure; HttpOnly; SameSite=Strict").unwrap();
        assert_eq!(session.header(&subdomain, &token).unwrap(), "sid=demo");
        add("sid=demo; Path=/; Max-Age=0").unwrap();
        assert_eq!(session.header(&url, &token).unwrap(), "");
    }

    #[test]
    fn original_91_matches_playback_but_cannot_finish_or_survive_account_changes() {
        park_storage::privacy::install(vec![7; 32]).unwrap();
        let root = tempfile::tempdir().unwrap();
        let sessions = Sessions::new(root.path());
        let session = sessions.partition("porn91", Purpose::Source).unwrap();
        let page = Url::parse("https://91porn.com/view_video.php?viewkey=Abc12").unwrap();
        let digest = "a".repeat(64);
        let open = || {
            session
                .site_window(vec!["91porn.com".into()], false)
                .unwrap()
                .with_original_91_partition(&page, &digest)
        };
        let grant = open();
        let expected = session.browser_partition(&digest, &page).unwrap();
        assert_eq!(grant.browser_partition(), Some(expected.as_str()));
        assert_ne!(
            session.browser_partition(&"b".repeat(64), &page).unwrap(),
            expected
        );
        assert!(grant.verification.is_none() && grant.manual_read.upgrade().is_none());
        assert!(grant.finish_login(&page, &[]).is_err());
        assert!(grant.finish_verification(&page, &[], "Demo-UA").is_err());
        session.login_completed().unwrap();
        assert!(grant.browser_partition().is_none());
        let logged_in = open();
        assert_ne!(logged_in.browser_partition().unwrap(), expected);
        session.clear().unwrap();
        assert!(logged_in.browser_partition().is_none());
    }

    #[test]
    fn original_91_requires_its_own_read_only_window_and_exact_work_route() {
        park_storage::privacy::install(vec![7; 32]).unwrap();
        let root = tempfile::tempdir().unwrap();
        let sessions = Sessions::new(root.path());
        let session = sessions.partition("porn91", Purpose::Source).unwrap();
        let domains = vec!["91porn.com".into(), "example.org".into()];
        let page = Url::parse("https://91porn.com/view_video.php?viewkey=Abc12").unwrap();
        let digest = "a".repeat(64);
        for window in [
            session.site_window(domains.clone(), true).unwrap(),
            session.verification_window(&page, domains.clone()).unwrap(),
            session
                .site_window(vec!["example.org".into()], false)
                .unwrap(),
            sessions
                .partition("other", Purpose::Source)
                .unwrap()
                .site_window(domains.clone(), false)
                .unwrap(),
        ] {
            assert!(window
                .with_original_91_partition(&page, &digest)
                .browser_partition()
                .is_none());
        }
        for relative in [
            "https://example.org/view_video.php?viewkey=Abc12",
            "https://sub.91porn.com/view_video.php?viewkey=Abc12",
            "/",
            "/v.php?viewkey=Abc12",
            "?viewkey=Abc1",
            "?viewkey=Abc12_",
            "?viewkey=Abc12&other=1",
            "?viewkey=Abc%31%32",
            "#other",
            &format!("?viewkey={}", "a".repeat(65)),
        ] {
            let url = page.join(relative).unwrap();
            assert!(session
                .site_window(domains.clone(), false)
                .unwrap()
                .with_original_91_partition(&url, &digest)
                .browser_partition()
                .is_none());
        }
    }

    #[test]
    fn browser_partition_is_bound_to_owner_origin_installation_and_epoch() {
        park_storage::privacy::install(vec![7; 32]).unwrap();
        let root = tempfile::tempdir().unwrap();
        let sessions = Sessions::new(root.path());
        let session = sessions.partition("demo", Purpose::Source).unwrap();
        let page = Url::parse("https://example.com/demo").unwrap();
        let digest = "a".repeat(64);
        let key = session.browser_partition(&digest, &page).unwrap();
        let domains = vec!["example.com".to_owned()];
        let trace = crate::ReadScope::observe();
        trace
            .browser_read(&page, &http::Method::GET, false, &session)
            .unwrap();
        trace.note_listing_challenge(&page, Some(&key));
        let ticket = Arc::new(trace.replay(&page).unwrap());
        let login = session
            .site_window(domains.clone(), true)
            .unwrap()
            .with_browser_partition(&digest, &ticket);
        let wrong = page.join("?other").unwrap();
        for (url, hash) in [(&wrong, digest.clone()), (&page, "b".repeat(64))] {
            assert!(session
                .verification_window(url, domains.clone())
                .unwrap()
                .with_browser_partition(&hash, &ticket)
                .browser_partition()
                .is_none());
        }
        let grant = session
            .verification_window(&page, domains)
            .unwrap()
            .with_browser_partition(&digest, &ticket);
        assert!(login.browser_partition().is_none());
        assert_eq!(grant.browser_partition(), Some(key.as_str()));
        assert!(grant.finish_verification(&page, &[], "").is_err());
        assert!(!ticket.take_verified_partition(&page, &key));
        grant.finish_verification(&page, &[], "Demo-UA").unwrap();
        assert!(!ticket.take_verified_partition(&wrong, &key));
        assert!(!ticket.take_verified_partition(&page, "other"));
        assert!(ticket.take_verified_partition(&page, &key));
        assert!(!ticket.take_verified_partition(&page, &key));
        assert!(!ticket.stage_verified_listing(&page, "duplicate".into()));
        assert_eq!(
            session
                .browser_partition(&digest, &page.join("/42").unwrap())
                .unwrap(),
            key
        );
        let sibling = Url::parse("https://www.example.com/demo").unwrap();
        assert_ne!(session.browser_partition(&digest, &sibling).unwrap(), key);
        assert_ne!(
            session.browser_partition(&"b".repeat(64), &page).unwrap(),
            key
        );
        assert_ne!(
            sessions
                .partition("other", Purpose::Source)
                .unwrap()
                .browser_partition(&digest, &page)
                .unwrap(),
            key
        );
        assert!(sessions
            .partition("demo", Purpose::Media)
            .unwrap()
            .browser_partition(&digest, &page)
            .is_none());
        let mut headers = HeaderMap::new();
        headers.insert("x-demo", http::HeaderValue::from_static("demo"));
        assert!(session
            .clone()
            .with_request_headers(headers)
            .browser_partition(&digest, &page)
            .is_none());
        session.login_completed().unwrap();
        assert!(grant.browser_partition().is_none());
        assert_ne!(session.browser_partition(&digest, &page).unwrap(), key);
    }

    #[test]
    fn one_owner_shares_a_partition_across_competing_first_requests() {
        let root = tempfile::tempdir().unwrap();
        let sessions = Sessions::new(root.path());
        let ready = std::sync::Barrier::new(8);
        let ids = std::thread::scope(|scope| {
            let workers: Vec<_> = (0..8)
                .map(|_| {
                    scope.spawn(|| {
                        ready.wait();
                        sessions.partition("demo", Purpose::Source).unwrap().id
                    })
                })
                .collect();
            workers
                .into_iter()
                .map(|worker| worker.join().unwrap())
                .collect::<Vec<_>>()
        });
        assert!(ids.iter().all(|id| *id == ids[0]));
        assert_ne!(
            sessions
                .partition("demo", Purpose::ExternalImage)
                .unwrap()
                .id,
            ids[0]
        );
        assert_ne!(
            sessions.partition("other", Purpose::Source).unwrap().id,
            ids[0]
        );
    }

    #[test]
    fn a_blocked_jar_does_not_serialize_other_owners_or_media() {
        let root = tempfile::tempdir().unwrap();
        let sessions = Sessions::new(root.path());
        let slot = sessions.slot("demo", Purpose::Source).unwrap();
        let _blocked = slot.load.lock().unwrap();
        assert!(sessions.partition("other", Purpose::Source).is_ok());
        let media = sessions.partition("demo", Purpose::Media).unwrap();
        let previous = media.token().unwrap();
        media.restored(Some("test".into())).unwrap();
        assert!(previous.is_cancelled());
        assert!(!media.token().unwrap().is_cancelled());
        assert!(sessions.partition("../demo", Purpose::Source).is_err());
    }
}
