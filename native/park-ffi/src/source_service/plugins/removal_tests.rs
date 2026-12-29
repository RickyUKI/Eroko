use super::*;
use std::{fs, path::Path};

const APP: &str = "1.0.0";

fn script(key: &str) -> Vec<u8> {
    let manifest = json!({
        "key":key, "name":key, "version":"0.0.1", "minAppVersion":"0.1.0",
        "homepage":"https://example.org/", "domains":["example.org"]
    });
    format!("Park.register({manifest});").into_bytes()
}

struct Bundle;
impl BundledScripts for Bundle {
    fn asset(&self, name: String) -> Option<Vec<u8>> {
        match name.as_str() {
            "demo.js" => Some(script("demo")),
            "other.js" => Some(script("other")),
            // A mismatched script must not install a different, unrequested key.
            "personal.js" => Some(script("wrong")),
            _ => None,
        }
    }
}

struct BrowserStub;
impl RecoveryBrowser for BrowserStub {
    fn set_cookie(&self, _: String, _: String, _: String) -> bool {
        panic!("fixture has no cookies")
    }
    fn flush(&self) -> bool {
        true
    }
}

fn open(root: &Path) -> SourceService {
    park_storage::privacy::install(vec![7; 32]).unwrap();
    let sessions = Arc::new(Sessions::new(root));
    let routes = RouteHost::open(
        root.display().to_string(),
        sessions.clone(),
        String::new(),
        vec![],
    )
    .unwrap();
    let service = SourceService {
        catalog: Arc::new(SourceCatalog::new(
            root,
            String::new(),
            sessions,
            routes.transport.clone(),
        )),
        routes,
        translations: Default::default(),
    };
    let index = json!({"apiVersion":api(),"sources":[
        {"key":"demo","file":"demo.js","version":"0.0.1"},
        {"key":"other","file":"other.js","version":"0.0.1"}
    ]});
    service
        .sync_bundled_plugins(
            index.to_string(),
            Box::new(Bundle),
            APP.into(),
            Request::new(),
        )
        .unwrap();
    service
}

fn registry(service: &SourceService) -> Value {
    serde_json::from_str(&service.plugin_registry(Request::new()).unwrap()).unwrap()
}

fn uninstall(service: &SourceService, row: &Value) -> Result<Arc<PluginOffer>> {
    service.preview_installed_plugin(
        row.to_string(),
        "uninstall".into(),
        None,
        APP.into(),
        Request::new(),
    )
}

fn confirm(service: &SourceService, offer: Arc<PluginOffer>) -> Result<()> {
    service.confirm_plugin(offer, Box::new(BrowserStub), Request::new())
}

#[test]
fn disabled_builtin_stays_removed_across_sync_until_explicit_restore() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let service = open(root);
    let before = registry(&service);
    let stale = uninstall(&service, &before["sources"][0]).unwrap();
    service
        .set_plugin_enabled("demo".into(), false, Request::new())
        .unwrap();
    assert!(uninstall(&service, &before["sources"][0]).is_err());
    assert!(confirm(&service, stale).is_err());

    for key in ["demo", "other"] {
        fs::write(
            root.join(format!("source_state_{key}.json")),
            br#"{"settings":{},"data":{}}"#,
        )
        .unwrap();
    }
    let disabled = &registry(&service)["sources"][0];
    assert_eq!(disabled["enabled"], false);
    confirm(&service, uninstall(&service, disabled).unwrap()).unwrap();
    drop(service);

    let service = open(root);
    let removed = registry(&service);
    assert_eq!(removed["removedOfficial"], json!(["demo"]));
    assert_eq!(removed["sources"], json!([before["sources"][1]]));
    assert!(!root.join("sources/demo.js").exists());
    assert!(!root.join("source_state_demo.json").exists());
    assert!(root.join("source_state_other.json").exists());
    assert_eq!(
        fs::read(root.join("sources/other.js")).unwrap(),
        script("other")
    );

    let restore = |key: &str| {
        service.preview_removed_builtin(key.into(), Box::new(Bundle), APP.into(), Request::new())
    };
    assert!(restore("other").is_err());
    let offer = restore("demo").unwrap();
    confirm(&service, offer.clone()).unwrap();
    assert!(confirm(&service, offer).is_err());
    assert!(restore("demo").is_err());
    let restored = registry(&service);
    assert_eq!(restored["removedOfficial"], json!([]));
    assert_eq!(restored["sources"][1]["key"], "demo");
    assert_eq!(restored["sources"][1]["origin"], "builtin");
    assert_eq!(restored["sources"][1]["order"], 2);
    assert_eq!(
        fs::read(root.join("sources/demo.js")).unwrap(),
        script("demo")
    );
}

#[test]
fn removing_a_personal_plugin_does_not_make_it_a_builtin() {
    let dir = tempfile::tempdir().unwrap();
    let service = open(dir.path());
    let before = registry(&service);
    let personal = service
        .preview_plugin_file(script("personal"), APP.into(), Request::new())
        .unwrap();
    confirm(&service, personal).unwrap();
    let row = &registry(&service)["sources"][2];
    assert_eq!(row["origin"], "url");
    confirm(&service, uninstall(&service, row).unwrap()).unwrap();
    assert_eq!(registry(&service)["sources"], before["sources"]);
    assert!(service
        .preview_removed_builtin(
            "personal".into(),
            Box::new(Bundle),
            APP.into(),
            Request::new()
        )
        .is_err());
}
