pub mod chat;
mod connect;
mod doh;
pub use doh::{configure_doh, current as current_doh, valid_doh};
mod jar;
mod model;
mod policy;
mod read_scope;
mod runtime;
mod session;
mod transport;
mod web_player;
pub use policy::{authorize, public_address};
pub use read_scope::ReadScope;
pub use runtime::shared_runtime;
pub use session::{Purpose, Session, Sessions, SiteWindow};
pub use transport::{public_https, public_image_https, Request, Response, Transport, WireResponse};
pub use web_player::{GameNavigation, WebNavigation};

pub fn is_public_suffix(host: &str) -> bool {
    psl::suffix_str(host) == Some(host)
}

/// Restrict browser session continuity to the declared site's own domain.
/// This is an additional filter, never a substitute for URL authorization.
pub fn same_site(left: &url::Url, right: &url::Url) -> bool {
    left.host_str()
        .and_then(psl::domain_str)
        .is_some_and(|name| right.host_str().and_then(psl::domain_str) == Some(name))
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
pub enum Error {
    #[error("ADDRESS_REJECTED")]
    AddressRejected,
    #[error("PROXY")]
    Proxy,
    #[error("BLOCKED")]
    Blocked,
    #[error("FIREWALL_BLOCKED")]
    FirewallBlocked,
    #[error("CONFIRM_REQUIRED")]
    ConfirmationRequired,
    #[error("TLS")]
    Tls,
    #[error("NETWORK")]
    Network,
    #[error("CONNECTION")]
    Connection,
    #[error("DNS")]
    Dns,
    #[error("TIMEOUT")]
    Timeout,
    #[error("CANCELLED")]
    Cancelled,
    #[error("LIMIT")]
    Limit,
    #[error("STORAGE")]
    Storage,
}
