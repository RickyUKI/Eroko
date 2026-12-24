use super::accounts::SiteDocumentSession;
use super::*;
use serde_json::Value;
use std::sync::Mutex;

pub(super) fn confirmation_page(manifest: &Value, raw: &Value) -> Option<Url> {
    let text = raw
        .as_str()
        .filter(|s| s.len() <= 8192 && !s.chars().any(char::is_control))?;
    let page = Url::parse(text).ok()?;
    let domains = SourceService::declared_domains(manifest);
    (park_net::public_https(&page) && park_net::authorize(&page, &domains).is_ok()).then_some(page)
}

#[derive(Record)]
pub struct BrowseResult {
    pub content: Option<String>,
    pub confirmation: Option<Arc<ManualRead>>,
}

impl BrowseResult {
    pub(super) fn from_response(
        catalog: &Arc<SourceCatalog>,
        source: &str,
        method: &'static str,
        args: &[Value],
        trace: &park_net::ReadScope,
        (manifest, response, digest): (Value, Value, String),
    ) -> Result<Self> {
        if response["ok"] == false
            && matches!(
                response["error"]["code"].as_str(),
                Some("CONFIRM_REQUIRED" | "VERIFICATION_REQUIRED" | "CLOUDFLARE")
            )
        {
            if let Some(page) = confirmation_page(&manifest, &response["error"]["url"]) {
                let scope = trace.replay(&page).map(Arc::new);
                return Ok(Self {
                    content: None,
                    confirmation: Some(Arc::new(ManualRead {
                        page,
                        source: source.to_owned(),
                        digest,
                        method,
                        args: args.to_vec(),
                        catalog: catalog.clone(),
                        scope,
                        consumed: Mutex::new(false),
                    })),
                });
            }
        }
        Ok(Self {
            content: Some(downloads::checked(response)?.to_string()),
            confirmation: None,
        })
    }
}

#[derive(Record)]
pub struct PlaybackConfirmation {
    pub url: String,
    pub session: Arc<SiteDocumentSession>,
    pub source_key: Option<String>,
    pub verified_work: Option<String>,
}

impl SourceService {
    pub(super) fn playback_value(
        &self,
        source: &str,
        manifest: &Value,
        digest: &str,
        output: Value,
        request: &Request,
        playback: Option<(&str, &Arc<park_net::ReadScope>)>,
    ) -> Result<Value> {
        let target = confirmation_page(manifest, &output["error"]["url"]);
        let result = downloads::checked(output);
        if let (Err(SourceFailure::ConfirmationRequired), Some(page)) = (&result, target) {
            let window = self.catalog.manual_read_window(
                source,
                digest,
                &page,
                &plugins::budget(request),
            )?;
            let (window, verified_work) = if let Some((work, trace)) = playback {
                let window = window.with_browser_partition(digest, trace);
                let work = window
                    .browser_partition()
                    .filter(|_| park_net::ReadScope::browser_work_id(work))
                    .map(|_| work.to_owned());
                (window, work)
            } else {
                (window, None)
            };
            *request
                .playback_page
                .lock()
                .map_err(|_| SourceFailure::Storage)? = Some(PlaybackConfirmation {
                url: page.to_string(),
                session: Arc::new(SiteDocumentSession(window)),
                source_key: verified_work.as_ref().map(|_| source.to_owned()),
                verified_work,
            });
        }
        result
    }
}

#[uniffi::export]
impl SourceService {
    pub fn playback_confirmation(
        &self,
        source: String,
        request: Arc<Request>,
    ) -> Result<PlaybackConfirmation> {
        let budget = plugins::budget(&request);
        let (manifest, digest) = self.catalog.manifest_with_digest(&source, budget.clone())?;
        let page = [
            &manifest["media"]["origin"],
            &manifest["network"]["origin"],
            &manifest["homepage"],
        ]
        .into_iter()
        .find_map(|raw| confirmation_page(&manifest, raw))
        .ok_or(SourceFailure::Configuration)?;
        let window = self
            .catalog
            .manual_read_window(&source, &digest, &page, &budget)?;
        Ok(PlaybackConfirmation {
            url: page.to_string(),
            session: Arc::new(SiteDocumentSession(window)),
            source_key: None,
            verified_work: None,
        })
    }
}

#[derive(Object)]
pub struct ManualRead {
    pub(super) page: Url,
    pub(super) source: String,
    pub(super) digest: String,
    pub(super) method: &'static str,
    pub(super) args: Vec<Value>,
    pub(super) catalog: Arc<SourceCatalog>,
    pub(super) scope: Option<Arc<park_net::ReadScope>>,
    // Staging and consuming the ticket must be mutually exclusive.
    consumed: Mutex<bool>,
}

impl ManualRead {
    fn matches_detail(&self, work: &str) -> bool {
        self.method == "detail"
            && park_net::ReadScope::browser_work_id(work)
            && self.args.first().and_then(Value::as_str) == Some(work)
    }

    fn accepts_projection(&self) -> bool {
        self.can_read_again()
            && self
                .scope
                .as_ref()
                .is_some_and(|scope| scope.can_stage_verified_listing(&self.page))
    }

    fn stage_projection(&self, address: &str, html: String) -> bool {
        address == self.page.as_str()
            && self.consumed.lock().is_ok_and(|used| {
                !*used
                    && self
                        .scope
                        .as_ref()
                        .is_some_and(|scope| scope.stage_verified_listing(&self.page, html))
            })
    }
}

#[uniffi::export]
impl ManualRead {
    pub fn source_key(&self) -> String {
        self.source.clone()
    }

    pub fn url(&self) -> String {
        self.page.to_string()
    }

    pub fn can_read_again(&self) -> bool {
        self.scope.as_ref().is_some_and(|scope| scope.active())
            && self.consumed.lock().is_ok_and(|used| !*used)
    }

    pub fn session(&self, request: Arc<Request>) -> Result<Arc<SiteDocumentSession>> {
        if !self.can_read_again() {
            return Err(SourceFailure::Cancelled);
        }
        let window = self.catalog.manual_read_window(
            &self.source,
            &self.digest,
            &self.page,
            &plugins::budget(&request),
        )?;
        let window = match (self.method, self.scope.as_ref()) {
            ("feed" | "search" | "detail", Some(scope)) => {
                window.with_browser_partition(&self.digest, scope)
            }
            _ => window,
        };
        Ok(Arc::new(SiteDocumentSession(window)))
    }

    pub fn can_stage_verified_listing(&self) -> bool {
        matches!(self.method, "feed" | "search") && self.accepts_projection()
    }

    /// The trusted UI may supply a minimal public card projection of the exact
    /// document the user just verified. Never pass window HTML or form data.
    pub fn stage_verified_listing(&self, address: String, html: String) -> bool {
        matches!(self.method, "feed" | "search") && self.stage_projection(&address, html)
    }

    pub fn can_stage_verified_detail(&self, work: String) -> bool {
        self.matches_detail(&work) && self.accepts_projection()
    }

    /// Details must also match the original work, independent of any preview.
    pub fn stage_verified_detail(&self, address: String, work: String, html: String) -> bool {
        self.matches_detail(&work) && self.stage_projection(&address, html)
    }

    /// 只对原来真实发过同源 GET/HEAD 或已声明只读且内容相同的文本查询提供一次恢复。用户关闭页面不触发调用。
    pub fn read_again(&self, request: Arc<Request>) -> Result<String> {
        let scope = self.scope.as_ref().ok_or(SourceFailure::Unsupported)?;
        {
            let mut used = self.consumed.lock().map_err(|_| SourceFailure::Cancelled)?;
            if *used || !scope.active() {
                return Err(SourceFailure::Cancelled);
            }
            *used = true;
        }
        let (_, output) = self.catalog.invoke_installed(
            &self.source,
            self.method,
            &self.args,
            plugins::browse_budget(self.method, &request).with_read_scope(scope.clone()),
            Some(&self.digest),
        )?;
        Ok(downloads::checked(output)?.to_string())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn detail_projection_matches_only_the_original_string_work_id() {
        let root = tempfile::tempdir().unwrap();
        let sessions = Arc::new(Sessions::new(root.path()));
        let session = sessions.partition("demo", Purpose::Source).unwrap();
        let page = Url::parse("https://example.com/demo/42").unwrap();
        let trace = park_net::ReadScope::observe();
        trace
            .browser_read(&page, &http::Method::GET, false, &session)
            .unwrap();
        trace.note_listing_challenge(&page, None);
        let mut ticket = ManualRead {
            source: "demo".into(),
            method: "detail",
            digest: "a".repeat(64),
            args: vec![Value::from(42), Value::from("42")],
            catalog: Arc::new(SourceCatalog::new(
                root.path(),
                String::new(),
                sessions,
                Arc::new(Transport::new(None, Transport::public_roots()).unwrap()),
            )),
            scope: trace.replay(&page).map(Arc::new),
            page: page.clone(),
            consumed: Mutex::new(false),
        };
        assert!(!ticket.can_stage_verified_detail("42".into()));
        ticket.args[0] = Value::from("42");
        assert!(!ticket.can_stage_verified_listing());
        assert!(!ticket.stage_verified_listing(page.to_string(), "demo".into()));
        assert!(!ticket.stage_verified_detail(page.to_string(), "042".into(), "demo".into()));
        assert!(!ticket.stage_verified_detail(format!("{page}?other"), "42".into(), "demo".into()));
        assert!(ticket.can_stage_verified_detail("42".into()));
        assert!(ticket.stage_verified_detail(page.to_string(), "42".into(), "demo".into()));
        assert!(!ticket.can_stage_verified_detail("42".into()));
        assert!(!ticket.stage_verified_detail(page.to_string(), "42".into(), "demo".into()));
    }
}
