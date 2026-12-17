mod catalog;
mod crypto;
mod engine;
pub use catalog::{installed_manifest, release, Installed, PluginPreview, SourceCatalog};
mod native_host;
mod pool;
mod state;
pub use engine::{Capabilities, Error, Invocation, SourceRuntime};
pub use native_host::NativeHost;
use serde_json::Value;
pub use state::SourceState;
use std::sync::Arc;

/// 由目标平台提供真实浏览器会话，供声明 `network.mode = "browser"` 的插件使用。
/// 实现必须自行维持平台浏览器的 Cookie 分区，返回的响应仍由宿主校验最终地址和大小。
pub trait BrowserTransport: Send + Sync {
    fn close_session(&self, _source: &str, _session: &str) {}
    fn request(&self, source: &str, request: Value, call: &Invocation) -> Result<Value, Error>;
}

pub type SharedBrowserTransport = Arc<dyn BrowserTransport>;
pub(crate) fn source_key(key: &str) -> bool {
    !key.is_empty()
        && key.len() <= 100
        && key != "_app"
        && key
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-'))
}

#[cfg(test)]
fn test_polyfills() -> String {
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../clients");
    let web = root.join("web/assets/runtime/polyfills.js");
    let apple = root.join("apple/Generated/ParkSources/park_polyfills.js");
    std::fs::read_to_string(web)
        .or_else(|e| {
            if e.kind() == std::io::ErrorKind::NotFound {
                std::fs::read_to_string(apple)
            } else {
                Err(e)
            }
        })
        .expect("build the Web polyfills or generate the Apple resource bundle")
}
