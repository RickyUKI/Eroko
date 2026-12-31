use base64::prelude::{Engine, BASE64_STANDARD};
use rquickjs::{Context, Ctx, Function, Persistent, Promise, Runtime};
use serde_json::{json, Value};
use std::cell::RefCell;
use std::rc::Rc;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tokio_util::sync::CancellationToken;

#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
pub enum Error {
    #[error("CANCELLED")]
    Cancelled,
    #[error("TIMEOUT")]
    Timeout,
    #[error("PARSE")]
    Script,
    #[error("CONFIG")]
    Config,
    #[error("UNSUPPORTED")]
    Unsupported,
    #[error("NETWORK")]
    Network,
    #[error("NETWORK")]
    Connection,
    #[error("NETWORK")]
    Dns,
    #[error("NETWORK")]
    ReceiveTimeout,
    #[error("LIMIT")]
    Limit,
    #[error("BLOCKED")]
    AddressRejected,
    #[error("NETWORK")]
    Proxy,
    #[error("BLOCKED")]
    Blocked,
    #[error("STORAGE")]
    Storage,
}

// Metadata authorized by the installed catalog and the actual Rust invocation.
// None of these fields are populated from the plugin's network request.
pub(crate) struct BrowserRead {
    pub site: url::Url,
    pub work: Mutex<Option<(&'static str, String)>>,
}

#[derive(Clone)]
pub struct Invocation {
    pub(crate) cancelled: CancellationToken,
    pub(crate) read_scope: Option<std::sync::Arc<park_net::ReadScope>>,
    pub(crate) installed_digest: Option<Arc<str>>,
    pub(crate) browser_read: Option<Arc<BrowserRead>>,
    pub(crate) refresh_listing: bool,
    deadline: Instant,
}
impl Invocation {
    pub fn child(timeout: Duration, parent: &CancellationToken) -> Self {
        Self {
            cancelled: parent.child_token(),
            read_scope: None,
            installed_digest: None,
            browser_read: None,
            refresh_listing: false,
            deadline: Instant::now() + timeout,
        }
    }
    pub fn new(timeout: Duration) -> Self {
        Self {
            cancelled: CancellationToken::new(),
            read_scope: None,
            installed_digest: None,
            browser_read: None,
            refresh_listing: false,
            deadline: Instant::now() + timeout,
        }
    }
    pub fn cancel(&self) {
        self.cancelled.cancel()
    }
    pub fn with_read_scope(mut self, scope: std::sync::Arc<park_net::ReadScope>) -> Self {
        self.read_scope = Some(scope);
        self
    }
    pub fn check(&self) -> Result<(), Error> {
        if self.cancelled.is_cancelled()
            || self
                .read_scope
                .as_ref()
                .is_some_and(|scope| !scope.active())
        {
            Err(Error::Cancelled)
        } else if Instant::now() >= self.deadline {
            Err(Error::Timeout)
        } else {
            Ok(())
        }
    }
    pub(crate) fn remaining(&self) -> Duration {
        self.deadline.saturating_duration_since(Instant::now())
    }
}

/// 由宿主实施能力授权和域限制。归属来自实例，调用者不能覆盖。
pub trait Capabilities: 'static {
    fn call(
        &self,
        source: &str,
        operation: &str,
        args: Value,
        invocation: &Invocation,
    ) -> Result<Value, Error>;
}

fn settle<'js>(
    ctx: &Ctx<'js>,
    promise: Promise<'js>,
    timers: &Function<'js>,
    budget: &Invocation,
    finish_invocation: bool,
) -> rquickjs::Result<String> {
    loop {
        if budget.check().is_err() {
            return Err(rquickjs::Error::WouldBlock);
        }
        if ctx.execute_pending_job() {
            continue;
        }
        if let Some(result) = promise.result() {
            if finish_invocation {
                timers.call::<_, i32>((true,))?;
            }
            return result;
        }
        let delay: i32 = timers.call((false,))?;
        if delay < 0 {
            return Err(rquickjs::Error::WouldBlock);
        }
        if delay > 0 {
            std::thread::sleep(Duration::from_millis(delay as u64));
        }
    }
}

fn decode_text(
    label: String,
    bytes: rquickjs::TypedArray<'_, u8>,
    fatal: bool,
    ignore_bom: bool,
) -> Option<String> {
    let encoding = encoding_rs::Encoding::for_label_no_replacement(label.as_bytes())?;
    // SAFETY: the QuickJS runtime runs on this thread alone. No JS calls or
    // callbacks occur until the decoder returns an owned String.
    let bytes = unsafe { bytes.as_bytes()? };
    let (text, invalid) = if ignore_bom {
        encoding.decode_without_bom_handling(bytes)
    } else {
        encoding.decode_with_bom_removal(bytes)
    };
    if fatal && invalid {
        None
    } else {
        Some(text.into_owned())
    }
}

fn base64_encode(text: String) -> Option<String> {
    let bytes = text
        .chars()
        .map(|v| u8::try_from(v as u32).ok())
        .collect::<Option<Vec<_>>>()?;
    Some(BASE64_STANDARD.encode(bytes))
}

pub struct SourceRuntime {
    timers: Persistent<Function<'static>>,
    invoke_fn: Persistent<Function<'static>>,
    flush_fn: Persistent<Function<'static>>,
    reusable: bool,
    context: Context,
    runtime: Runtime,
    active: Rc<RefCell<Invocation>>,
    key: String,
    manifest: Value,
    _lease: crate::pool::EngineLease,
}

impl SourceRuntime {
    fn browser_read(
        &self,
        method: &str,
        args: &[Value],
        call: &Invocation,
    ) -> Option<Arc<BrowserRead>> {
        let scope = call.read_scope.as_ref()?;
        if call.installed_digest.is_none()
            || (scope.is_replay() && (!scope.is_manual_replay() || scope.is_single_get()))
            || !matches!(method, "feed" | "search" | "detail" | "videos")
            || scope.is_single_get() != (method == "videos")
        {
            return None;
        }
        let network = &self.manifest["network"];
        let declared = match &network["origin"] {
            Value::String(raw) => {
                let origin = url::Url::parse(raw).ok()?;
                if origin.path() != "/" || origin.query().is_some() {
                    return None;
                }
                origin
            }
            Value::Null if matches!(network["mode"].as_str(), None | Some("browser" | "auto")) => {
                url::Url::parse(self.manifest["homepage"].as_str()?).ok()?
            }
            _ => return None,
        };
        if !park_net::public_https(&declared) {
            return None;
        }
        let work = if matches!(method, "videos" | "detail") {
            let id = args.first()?.as_str()?;
            if !park_net::ReadScope::browser_work_id(id) {
                return None;
            }
            let field = if method == "videos" {
                "playbackWork"
            } else {
                "detailWork"
            };
            Some((field, id.to_owned()))
        } else {
            None
        };
        Some(Arc::new(BrowserRead {
            site: declared,
            work: Mutex::new(work),
        }))
    }

    pub fn inspect(
        key: &str,
        script: &str,
        browser_apis: &str,
        call: Invocation,
    ) -> Result<Value, Error> {
        Self::inspect_script(Some(key), script, browser_apis, call)
    }
    pub fn inspect_script(
        expected: Option<&str>,
        script: &str,
        browser_apis: &str,
        call: Invocation,
    ) -> Result<Value, Error> {
        struct NoCapabilities;
        impl Capabilities for NoCapabilities {
            fn call(&self, _: &str, _: &str, _: Value, _: &Invocation) -> Result<Value, Error> {
                Err(Error::Blocked)
            }
        }
        Ok(Self::create(
            expected,
            script,
            browser_apis,
            &Value::Null,
            Rc::new(NoCapabilities),
            call,
            None,
        )?
        .manifest
        .clone())
    }
    pub fn open(
        key: &str,
        script: &str,
        browser_apis: &str,
        state: &Value,
        host: Rc<dyn Capabilities>,
        call: Invocation,
        install: bool,
    ) -> Result<Self, Error> {
        Self::create(
            Some(key),
            script,
            browser_apis,
            state,
            host,
            call,
            Some(install),
        )
    }
    fn create(
        expected: Option<&str>,
        script: &str,
        browser_apis: &str,
        state: &Value,
        host: Rc<dyn Capabilities>,
        call: Invocation,
        install: Option<bool>,
    ) -> Result<Self, Error> {
        if expected.is_some_and(|key| !crate::source_key(key))
            || (install.is_some() && expected.is_none())
        {
            return Err(Error::Config);
        }
        let key = expected.unwrap_or("");
        let lease = crate::pool::EngineLease::acquire(&call)?;
        let runtime = Runtime::new().map_err(|_| Error::Script)?;
        runtime.set_memory_limit(if install.is_some() {
            384 * 1024 * 1024
        } else {
            96 * 1024 * 1024
        });
        runtime.set_max_stack_size(2 * 1024 * 1024);
        let active = Rc::new(RefCell::new(call));
        let interrupt = active.clone();
        runtime.set_interrupt_handler(Some(Box::new(move || interrupt.borrow().check().is_err())));
        let context = Context::full(&runtime).map_err(|_| Error::Script)?;
        let owner = key.to_owned();
        let budget = active.clone();
        let result = context.with(|ctx| -> rquickjs::Result<_> {
            let global = ctx.globals();
            let dispatch = move |op: String, args: String| {
                let call = budget.borrow().clone();
                let response = call.check().and_then(|_| {
                    let input = serde_json::from_str(&args).map_err(|_| Error::Config)?;
                    let value = host.call(&owner, &op, input, &call)?;
                    call.check()?;
                    Ok(value)
                });
                match response {
                    Ok(value) => json!({"ok": true,"value":value}),
                    Err(error) => {
                        let reason = match error {
                            Error::Connection => Some("CONNECTION"),
                            Error::Dns => Some("DNS"),
                            Error::AddressRejected => Some("PRIVATE_ADDRESS"),
                            Error::Proxy => Some("PROXY"),
                            Error::ReceiveTimeout => Some("RECEIVE_TIMEOUT"),
                            _ => None,
                        };
                        json!({"ok":false,"code":error.to_string(),"diagnostics":reason.map(|reason| json!({"reason":reason}))})
                    }
                }.to_string()
            };
            global.set("parkHostCall",Function::new(ctx.clone(),dispatch)?)?;
            global.set("parkBase64Decode",Function::new(ctx.clone(),|s: String| -> Option<String> {
                Some(BASE64_STANDARD.decode(s).ok()?.into_iter().map(char::from).collect())
            })?)?;
            global.set("parkBase64Encode",Function::new(ctx.clone(),base64_encode)?)?;
            global.set("parkDecodeText",Function::new(ctx.clone(),decode_text)?)?;
            global.set("parkEncoding",Function::new(ctx.clone(),|label:String| {
                encoding_rs::Encoding::for_label_no_replacement(label.as_bytes()).map(|enc| enc.name().to_ascii_lowercase())
            })?)?;
            global.set("parkRandom",Function::new(ctx.clone(),|length:u32| -> Option<String> {
                if length > 65536 { return None; }
                let mut bytes=vec![0;length as usize];
                getrandom::fill(&mut bytes).ok()?;
                Some(BASE64_STANDARD.encode(bytes))
            })?)?;
            let start=Instant::now();
            global.set("parkMonotonic", Function::new(ctx.clone(),move || start.elapsed().as_secs_f64()*1000.0)?)?;
            let timers:Function = ctx.eval(include_str!("host.js"))?;
            ctx.eval::<(),_>(browser_apis)?;
            ctx.eval::<(),_>(include_str!("../../../assets/runtime/park_runtime.js"))?;
            ctx.eval::<(),_>(script)?;
            let value=if let Some(wait)=install {
                let setup:Function=ctx.eval("(key,state,install) => { if (Park.__pending?.key !== key) throw Error(); return Park.setup(key, JSON.parse(state), {waitForInit:install}).then(JSON.stringify) }")?;
                let promise:Promise=setup.call((key,state.to_string(),wait))?;
                settle(&ctx,promise,&timers,&active.borrow(),wait)?
            }else{
                let manifest:Function=ctx.eval("expected => {const key=Park.__pending?.key;if(!key||(expected && key!==expected))throw Error();return JSON.stringify(Park.manifest(key))}")?;
                manifest.call((key,))?
            };
            let invoke: Function = ctx.eval("(k,m,args) => Park.invoke(k,m,JSON.parse(args)).then(JSON.stringify)")?;
            let flush: Function = ctx.eval("() => Park.__pending.store.flush().then(() => 'ok')")?;
            Ok((value,Persistent::save(&ctx,timers),Persistent::save(&ctx,invoke),Persistent::save(&ctx,flush)))
        });
        active.borrow().check()?;
        let (value, timers, invoke_fn, flush_fn) = result.map_err(|_| Error::Script)?;
        let mut manifest: Value = serde_json::from_str(&value).map_err(|_| Error::Script)?;
        if manifest["domains"].as_array().is_some_and(Vec::is_empty) {
            manifest["domains"] = json!(park_storage::cookies::declared_domains(&manifest));
        }
        let key = manifest["key"]
            .as_str()
            .filter(|k| crate::source_key(k) && expected.is_none_or(|e| e == *k))
            .ok_or(Error::Config)?
            .to_owned();
        Ok(Self {
            timers,
            invoke_fn,
            flush_fn,
            reusable: true,
            context,
            runtime,
            active,
            key,
            manifest,
            _lease: lease,
        })
    }

    pub fn manifest(&self) -> &Value {
        &self.manifest
    }

    pub fn invoke(
        &mut self,
        method: &str,
        args: &[Value],
        mut call: Invocation,
    ) -> Result<Value, Error> {
        call.check()?;
        if !self.reusable {
            return Err(Error::Cancelled);
        }
        // A prerequisite account.status on the same budget gets no document grant.
        call.browser_read = self.browser_read(method, args, &call);
        // Scope cache revalidation to this explicit list read, never to the
        // account check, a later page or another call in a reused engine.
        call.refresh_listing =
            matches!(method, "feed" | "search" | "searchLink" | "metadataSearch")
                && args.last().is_some_and(|request| {
                    request["refresh"] == true && request["page"].as_u64().unwrap_or(1) == 1
                });
        *self.active.borrow_mut() = call.clone();
        let result = self.context.with(|ctx| -> rquickjs::Result<String> {
            let invoke = self.invoke_fn.clone().restore(&ctx)?;
            let promise: Promise = invoke.call((
                self.key.as_str(),
                method,
                serde_json::to_string(args).expect("JSON values are serializable"),
            ))?;
            settle(
                &ctx,
                promise,
                &self.timers.clone().restore(&ctx)?,
                &call,
                true,
            )
        });
        // 出错或中断后的 JS 队列不可移交给下一次调用。
        self.reusable = result.is_ok() && call.check().is_ok();
        call.check()?;
        serde_json::from_str(&result.map_err(|_| Error::Script)?).map_err(|_| Error::Script)
    }

    /// 正常卸载时确认插件的最后一次持久写入。中断实例仅释放，防止迟到状态覆盖磁盘。
    pub fn flush(&mut self, call: Invocation) -> Result<(), Error> {
        call.check()?;
        if !self.reusable {
            return Err(Error::Cancelled);
        }
        *self.active.borrow_mut() = call.clone();
        let outcome = self.context.with(|ctx| -> rquickjs::Result<String> {
            let flush = self.flush_fn.clone().restore(&ctx)?;
            settle(
                &ctx,
                flush.call(())?,
                &self.timers.clone().restore(&ctx)?,
                &call,
                true,
            )
        });
        self.reusable = outcome.is_ok() && call.check().is_ok();
        // 大页面 DOM（如超多空分片节点）解析后及时回收堆内存，避免常驻实例占满缓存。
        if self.reusable && self.runtime.memory_usage().malloc_size > 32 * 1024 * 1024 {
            self.runtime.run_gc();
        }
        call.check()?;
        outcome.map(|_| ()).map_err(|_| Error::Storage)
    }

    pub fn close(mut self, call: Invocation) -> Result<(), Error> {
        self.flush(call)
    }

    pub(crate) fn is_reusable(&self) -> bool {
        self.reusable
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn text_decoder_reads_the_view_not_the_whole_buffer() {
        let runtime = Runtime::new().unwrap();
        let context = Context::full(&runtime).unwrap();
        context.with(|ctx| {
            ctx.globals()
                .set(
                    "parkDecodeText",
                    Function::new(ctx.clone(), decode_text).unwrap(),
                )
                .unwrap();
            ctx.eval::<(), _>("globalThis.parkEncoding = s => s")
                .unwrap();
            ctx.eval::<(), _>(include_str!("host.js")).unwrap();
            let result: String = ctx
                .eval(
                    r#"
                const buf = new Uint8Array([255,239,187,191,228,184,173,255]);
                const decoder = new TextDecoder("utf-8",{fatal:true});
                let rejected = false;
                try { decoder.decode(buf); } catch (err) { rejected = err instanceof TypeError; }
                JSON.stringify([decoder.decode(buf.subarray(1,7)),decoder.decode(),rejected])
            "#,
                )
                .unwrap();
            assert_eq!(result, r#"["中","",true]"#);
        });
    }

    #[test]
    fn porn91_feed_detail_and_playback_in_apple_runtime() {
        struct Fixture;
        impl Capabilities for Fixture {
            fn call(
                &self,
                _: &str,
                op: &str,
                args: Value,
                call: &Invocation,
            ) -> Result<Value, Error> {
                match op {
                    "persist" => return Ok(Value::Null),
                    "crypto" if args["op"] == "sha256Hex" => {
                        return crate::crypto::run("sha256Hex", &args["args"], call)
                    }
                    "cookies" if args["op"] == "get" => return Ok(json!({"fixture":"demo"})),
                    "request" if args["method"] == "GET" => (),
                    _ => return Err(Error::Blocked),
                }
                let url = args["url"].as_str().unwrap();
                // The signed-in detail and playback requests must use the web session.
                if url.starts_with("https://91porn.com/view_video.php?")
                    && args["mode"] != "browser"
                {
                    return Err(Error::Blocked);
                }
                let body = match url {
                    "https://91porn.com/" if args["mode"] == "browser" => {
                        r#"<nav><a href="/logout.php">退出</a></nav>
                          <div>欢迎, Example</div><div>用户状态：正常</div>"#
                    }
                    "https://91porn.com/v.php?category=rf&viewtype=basic" => {
                        r#"
                        <div class="well"><a href="/view_video.php?viewkey=demo01">
                          <img src="https://media.example.org/thumb/101.jpg" alt="First"></a></div>
                        <div class="well"><a href="/view_video.php?viewkey=demo02">
                          <img src="https://media.example.org/thumb/102_1.jpg" alt="Second"></a></div>"#
                    }
                    "https://91porn.com/view_video.php?viewkey=demo01" => {
                        r#"
                        <div id="videodetails"><h4>First</h4>
                          <video poster="https://media.example.org/first.jpg">
                            <source src="https://media.example.org/demo01.mp4"></video></div>"#
                    }
                    "https://91porn.com/view_video.php?viewkey=demo02" => {
                        r#"
                        <div id="videodetails"><h4>Second</h4></div>
                        <div class="video-js"><video src="blob:https://91porn.com/demo">
                          <source data-src="https://media.example.org/demo02.m3u8?test=1"></video></div>"#
                    }
                    "https://91porn.com/view_video.php?viewkey=demo03" => {
                        r#"<div id="videodetails"><h4>Third</h4></div>
                        <div class="video-js vjs-error" id="vid">
                          <video style="visibility:hidden" src="https://media.example.org/file.php?v=3&amp;key=1" type="application/x-mpegURL"></video>
                        </div>"#
                    }
                    _ => return Err(Error::Blocked),
                };
                Ok(
                    json!({"status":200,"url":url,"headers":{"content-type":"text/html"},"body":body}),
                )
            }
        }
        let budget = || Invocation::new(Duration::from_secs(10));
        let mut runtime = SourceRuntime::open(
            "porn91",
            include_str!("../../../assets/sources/porn91.js"),
            &crate::test_polyfills(),
            &json!({"data":{},"settings":{}}),
            Rc::new(Fixture),
            budget(),
            false,
        )
        .unwrap();
        let mut call = |method: &str, args: &[Value]| {
            let output = runtime.invoke(method, args, budget()).unwrap();
            assert_eq!(output["ok"], true, "{method}: {output}");
            output["value"].clone()
        };
        let account = call("account.status", &[]);
        assert_eq!(account["loggedIn"], true);
        assert_eq!(account["name"], "Example");
        let feed = call("feed", &[json!("recommend"), json!({"page":1})]);
        for (index, id, cover) in [(0, "demo01", "first.jpg"), (1, "demo02", "thumb/102_1.jpg")] {
            let card = &feed["items"][index];
            assert_eq!(card["id"], id);
            let detail = call("detail", &[id.into(), card.clone()]);
            assert_eq!(detail["id"], id);
            assert_eq!(detail["title"], card["title"]);
            assert_eq!(
                detail["cover"],
                format!("https://media.example.org/{cover}")
            );
            let videos = call("videos", &[id.into(), "_".into()]);
            let suffix = if index == 0 { "mp4" } else { "m3u8?test=1" };
            if index == 1 {
                assert_eq!(videos[0]["format"], "hls");
            }
            assert_eq!(
                videos[0]["url"],
                format!("https://media.example.org/{id}.{suffix}")
            );
        }
        // The discovery cache does not carry a listing seed after relaunch.
        let direct = call("detail", &["demo02".into()]);
        assert_eq!(direct["title"], "Second");
        assert!(direct["cover"].is_null());
        let typed = call("videos", &["demo03".into(), "_".into()]);
        assert_eq!(typed[0]["format"], "hls");
        assert_eq!(
            typed[0]["url"],
            "https://media.example.org/file.php?v=3&key=1"
        );
    }

    #[test]
    fn site_network_failures_keep_their_non_secret_reason() {
        struct Offline(Error);
        impl Capabilities for Offline {
            fn call(&self, _: &str, op: &str, _: Value, _: &Invocation) -> Result<Value, Error> {
                if op == "persist" {
                    Ok(Value::Null)
                } else {
                    Err(self.0)
                }
            }
        }
        let script = r#"Park.register({
            key: 't', name: 't', version: '0.0.1', homepage: 'https://test.example/', domains: ['test.example'],
            feeds: [{key: 'latest', label: 'Latest'}],
            async feed() { await this.http.get('https://test.example/'); }
        });"#;
        let polyfills = crate::test_polyfills();
        let invocation = || Invocation::new(Duration::from_secs(10));
        for (error, code, reason) in [
            (Error::Proxy, "NETWORK", "PROXY"),
            (Error::AddressRejected, "BLOCKED", "PRIVATE_ADDRESS"),
        ] {
            let mut runtime = SourceRuntime::open(
                "t",
                script,
                &polyfills,
                &json!({"data":{},"settings":{}}),
                Rc::new(Offline(error)),
                invocation(),
                false,
            )
            .unwrap();
            let result = runtime
                .invoke("feed", &[json!("latest"), json!({})], invocation())
                .unwrap();
            assert_eq!(result["error"]["code"], code);
            assert_eq!(result["error"]["diagnostics"]["reason"], reason);
        }
    }

    #[test]
    fn parses_dense_html_without_oom() {
        let polyfills = crate::test_polyfills();
        let mut html = String::from("<!doctype html><html><body>");
        for i in 0..70000 {
            html.push_str(&format!(
                r#"<div class="pageList" data-pageNo="{i}"></div> "#
            ));
        }
        html.push_str(r#"<div class="product-list-title"><a href="/tora_r/ec/item/040031000001/">Title</a></div></body></html>"#);
        struct Cap(String);
        impl Capabilities for Cap {
            fn call(&self, _: &str, op: &str, _: Value, _: &Invocation) -> Result<Value, Error> {
                if op == "persist" {
                    return Ok(Value::Null);
                }
                Ok(
                    json!({"status":200,"url":"https://ec.toranoana.jp/","headers":{"content-type":"text/html"},"body":self.0}),
                )
            }
        }
        let script = r#"Park.register({
            key: 't', name: 't', version: '0.0.1', homepage: 'https://ec.toranoana.jp/', domains: ['toranoana.jp'],
            feeds: [{ key: 'a', label: 'a' }],
            async feed() {
                const res = await this.http.get('https://ec.toranoana.jp/');
                const doc = Park.html.parse(res.body);
                return { count: doc.querySelectorAll('.product-list-title a[href]').length };
            }
        });"#;
        let mut eng = SourceRuntime::open(
            "t",
            script,
            &polyfills,
            &json!({"data":{},"settings":{}}),
            Rc::new(Cap(html)),
            Invocation::new(Duration::from_secs(60)),
            false,
        )
        .unwrap();
        let out = eng
            .invoke(
                "feed",
                &[json!("a"), json!({})],
                Invocation::new(Duration::from_secs(60)),
            )
            .unwrap();
        assert_eq!(out["ok"], true, "unexpected failure: {out}");
        assert_eq!(out["value"]["count"], 1);
        eng.flush(Invocation::new(Duration::from_secs(10))).unwrap();
        assert!(eng.runtime.memory_usage().malloc_size < 32 * 1024 * 1024);
    }
}
