//! Device setting. A snapshot participates in the HTTP pool key. Never pass
//! site cookies, headers, paths or credentials to a DNS resolver.
use crate::{
    connect::{connect_addr, proxy_host_allowed, race_addresses, AddressPolicy, Socket},
    public_address,
    transport::pool::{ConnectionPool, PoolKey},
    Error, Transport,
};
use bytes::Bytes;
use http_body_util::{BodyExt, Full, Limited};
use simple_dns::{rdata::RData, Name, Packet, PacketFlag, Question, CLASS, RCODE, TYPE};
use std::{
    collections::HashMap,
    net::{IpAddr, SocketAddr},
    sync::{Arc, Mutex, RwLock, Weak},
    time::{Duration, SystemTime},
};
use tokio::sync::OnceCell;
use tokio_util::sync::CancellationToken;
use url::Url;

static ENDPOINT: RwLock<Option<Url>> = RwLock::new(None);

// Transport-local, so changing proxy or trust roots never reuses answers.
// Store only validated, positive responses. Account cookies do not enter DNS.
const MAX_ANSWERS: usize = 128;
type Key = (Url, String, TYPE);
struct Answer {
    received: SystemTime,
    ttl: Duration,
    addresses: Vec<SocketAddr>,
}
impl Answer {
    fn fresh(&self) -> bool {
        self.received.elapsed().is_ok_and(|age| age < self.ttl)
    }
}

type QueryResult = Result<Vec<SocketAddr>, Error>;
type Pending = OnceCell<QueryResult>;

#[derive(Default)]
pub(crate) struct AnswerCache {
    answers: Mutex<HashMap<Key, Answer>>,
    pending: Mutex<HashMap<Key, Weak<Pending>>>,
    // Resolver sockets never share a pool with application traffic.
    pool: ConnectionPool,
}

impl AnswerCache {
    async fn lookup<F: std::future::Future<Output = QueryResult>>(
        &self,
        key: &Key,
        query: impl FnOnce() -> F,
    ) -> QueryResult {
        if let Some(cached) = self.get(key) {
            return Ok(cached);
        }
        let cell = {
            let mut pending = self.pending.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(cell) = pending
                .get(key)
                .and_then(Weak::upgrade)
                .filter(|c| !c.initialized())
            {
                cell
            } else {
                if pending.len() >= MAX_ANSWERS {
                    pending.retain(|_, cell| cell.strong_count() != 0);
                }
                let cell = Arc::new(Pending::new());
                if pending.len() < MAX_ANSWERS {
                    pending.insert(key.clone(), Arc::downgrade(&cell));
                }
                cell
            }
        };
        // If the caller doing the lookup disappears, a waiting caller can
        // initialize the cell instead. No detached query or negative cache.
        let result = cell
            .get_or_init(|| async {
                if let Some(cached) = self.get(key) {
                    return Ok(cached);
                }
                query().await
            })
            .await
            .clone();
        let mut pending = self.pending.lock().unwrap_or_else(|e| e.into_inner());
        if pending
            .get(key)
            .is_some_and(|p| p.ptr_eq(&Arc::downgrade(&cell)))
        {
            pending.remove(key);
        }
        result
    }

    fn get(&self, key: &Key) -> Option<Vec<SocketAddr>> {
        let mut cache = self.answers.lock().unwrap_or_else(|e| e.into_inner());
        let answer = cache.get(key)?;
        if answer.fresh() {
            return Some(answer.addresses.clone());
        }
        cache.remove(key);
        None
    }

    fn put(&self, key: Key, received: SystemTime, ttl: Duration, addresses: &[SocketAddr]) {
        if addresses.is_empty() || ttl.is_zero() {
            return;
        }
        let mut cache = self.answers.lock().unwrap_or_else(|e| e.into_inner());
        if cache.len() >= MAX_ANSWERS {
            cache.retain(|_, value| value.fresh());
        }
        if cache.len() >= MAX_ANSWERS && !cache.contains_key(&key) {
            if let Some((oldest, _)) = cache.iter().min_by_key(|(_, v)| v.received) {
                let oldest = oldest.clone();
                cache.remove(&oldest);
            }
        }
        cache.insert(
            key,
            Answer {
                received,
                ttl,
                addresses: addresses.to_vec(),
            },
        );
    }
}

// The DNS TTL can only be shortened by the HTTP response or our local cap.
fn cache_ttl(headers: &http::HeaderMap, mut ttl: u32) -> Duration {
    use http::header::{AGE, CACHE_CONTROL};
    let mut age = 0;
    for raw in headers.get_all(AGE) {
        age = age.max(
            raw.to_str()
                .ok()
                .and_then(|s| s.parse().ok())
                .unwrap_or(u32::MAX),
        );
    }
    for raw in headers.get_all(CACHE_CONTROL) {
        let Ok(value) = raw.to_str() else {
            return Duration::ZERO;
        };
        for item in value.split(',') {
            let (name, value) = item.split_once('=').unwrap_or((item, ""));
            match name.trim().to_ascii_lowercase().as_str() {
                "no-store" | "no-cache" => return Duration::ZERO,
                "max-age" => ttl = ttl.min(value.trim().trim_matches('"').parse().unwrap_or(0)),
                _ => {}
            }
        }
    }
    Duration::from_secs(ttl.saturating_sub(age).min(60).into())
}

pub fn current() -> Option<Url> {
    ENDPOINT.read().unwrap_or_else(|e| e.into_inner()).clone()
}

// The system resolver may use a VPN's synthetic routing ranges. Never
// accept those ranges as a resolver endpoint or an answer from a remote DNS.
fn public_dns_address(address: IpAddr) -> bool {
    if !public_address(address) {
        return false;
    }
    match address {
        IpAddr::V4(v4) => !matches!(v4.octets(), [198, 18 | 19, _, _]),
        IpAddr::V6(v6) => {
            if let Some(mapped) = v6.to_ipv4_mapped() {
                return public_dns_address(mapped.into());
            }
            let b = v6.octets();
            if b[..12] == [0, 100, 255, 155, 0, 0, 0, 0, 0, 0, 0, 0] {
                return public_dns_address(
                    std::net::Ipv4Addr::new(b[12], b[13], b[14], b[15]).into(),
                );
            }
            b[..6] != [0, 100, 255, 155, 0, 1] && b[..6] != [32, 1, 0, 2, 0, 0]
        }
    }
}

fn endpoint(value: &str) -> Result<Option<Url>, Error> {
    if value.is_empty() {
        return Ok(None);
    }
    if value.len() > 1024
        || value.contains(['@', '\\', '?', '#'])
        || value.chars().any(|c| c.is_control() || c.is_whitespace())
    {
        return Err(Error::Dns);
    }
    if !value
        .get(..8)
        .is_some_and(|prefix| prefix.eq_ignore_ascii_case("https://"))
        || value[8..].starts_with('/')
    {
        return Err(Error::Dns);
    }
    let url = Url::parse(value).map_err(|_| Error::Dns)?;
    let host = url.host_str().ok_or(Error::Dns)?.trim_matches(['[', ']']);
    if url.scheme() != "https"
        || url.port() == Some(0)
        || host
            .parse::<IpAddr>()
            .is_ok_and(|ip| !public_dns_address(ip))
        || !proxy_host_allowed(host, &AddressPolicy::AllPublic)
    {
        return Err(Error::Dns);
    }
    Ok(Some(url))
}
pub fn valid_doh(value: &str) -> bool {
    endpoint(value).is_ok()
}
pub fn configure_doh(value: &str) -> bool {
    let Ok(next) = endpoint(value) else {
        return false;
    };
    *ENDPOINT.write().unwrap_or_else(|e| e.into_inner()) = next;
    true
}

fn packet(host: &str, kind: TYPE) -> Result<Packet<'_>, Error> {
    let mut query = Packet::new_query(0);
    query.set_flags(PacketFlag::RECURSION_DESIRED);
    query.questions.push(Question::new(
        Name::new(host).map_err(|_| Error::Dns)?,
        kind.into(),
        CLASS::IN.into(),
        false,
    ));
    Ok(query)
}

fn parse(query: &Packet<'_>, kind: TYPE, data: &[u8]) -> Result<(Vec<SocketAddr>, u32), Error> {
    let reply = Packet::parse(data).map_err(|_| Error::Dns)?;
    if reply.id() != query.id()
        || !reply.has_flags(PacketFlag::RESPONSE)
        || reply.has_flags(PacketFlag::TRUNCATION)
        || reply.rcode() != RCODE::NoError
        || reply.opcode() != query.opcode()
        || reply.questions.len() != 1
        || reply.questions[0].qname != query.questions[0].qname
        || reply.questions[0].qtype != query.questions[0].qtype
        || reply.questions[0].qclass != query.questions[0].qclass
    {
        return Err(Error::Dns);
    }
    let mut owner = &query.questions[0].qname;
    // A TTL with its high bit set is not cacheable (RFC 2181, section 8).
    let lifetime = |ttl: u32| if ttl > i32::MAX as u32 { 0 } else { ttl };
    let mut ttl = u32::MAX;
    for _ in 0..8 {
        let next = reply.answers.iter().find_map(|rr| match &rr.rdata {
            RData::CNAME(alias) if rr.class == CLASS::IN && rr.name == *owner => {
                Some((&alias.0, lifetime(rr.ttl)))
            }
            _ => None,
        });
        match next {
            Some((name, lifetime)) => {
                ttl = ttl.min(lifetime);
                owner = name;
            }
            None => break,
        }
    }
    let mut addresses = Vec::new();
    let mut rejected = false;
    for rr in &reply.answers {
        if rr.class != CLASS::IN || rr.name != *owner {
            continue;
        }
        let ip = match &rr.rdata {
            RData::A(a) if kind == TYPE::A => IpAddr::V4(a.address.into()),
            RData::AAAA(a) if kind == TYPE::AAAA => IpAddr::V6(a.address.into()),
            _ => continue,
        };
        let addr = SocketAddr::new(ip, 443);
        ttl = ttl.min(lifetime(rr.ttl));
        if !public_dns_address(ip) {
            rejected = true;
            continue;
        }
        if addresses.len() < 8 && !addresses.contains(&addr) {
            addresses.push(addr)
        }
    }
    if addresses.is_empty() && rejected {
        return Err(Error::AddressRejected);
    }
    Ok((addresses, ttl))
}

impl Transport {
    pub async fn resolve_doh(&self, url: &Url, host: &str) -> Result<Vec<SocketAddr>, Error> {
        if endpoint(url.as_str())?.is_none() {
            return Err(Error::Dns);
        }
        let host = host.trim_end_matches('.');
        if !proxy_host_allowed(host, &AddressPolicy::AllPublic) || host.parse::<IpAddr>().is_ok() {
            return Err(Error::Dns);
        }
        let (a, aaaa) = tokio::join!(
            self.doh_query(url, host, TYPE::A),
            self.doh_query(url, host, TYPE::AAAA)
        );
        let mut addresses = Vec::new();
        let mut failure = Error::Dns;
        for answer in [a, aaaa] {
            match answer {
                Ok(ip) => addresses.extend(ip),
                Err(Error::AddressRejected) => failure = Error::AddressRejected,
                Err(Error::Proxy) if failure != Error::AddressRejected => failure = Error::Proxy,
                Err(_) => {}
            }
        }
        if addresses.is_empty() {
            Err(failure)
        } else {
            Ok(addresses)
        }
    }

    async fn doh_query(&self, url: &Url, host: &str, kind: TYPE) -> QueryResult {
        let key = (url.clone(), host.to_ascii_lowercase(), kind);
        tokio::time::timeout(
            Duration::from_secs(5),
            self.dns_cache
                .lookup(&key, || self.doh_exchange(&key, || self.dial_resolver(url))),
        )
        .await
        .map_err(|_| Error::Dns)?
    }

    async fn dial_resolver(&self, url: &Url) -> Result<(Socket, bool), Error> {
        let server = url.host_str().ok_or(Error::Dns)?.trim_matches(['[', ']']);
        let port = url.port_or_known_default().ok_or(Error::Dns)?;
        // Only bootstrap the resolver itself via system DNS. Filter before
        // racing addresses and pin each TLS connection to the selected IP.
        let mut addresses = tokio::net::lookup_host((server, port))
            .await
            .map_err(|_| Error::Dns)?
            .filter(|addr| public_dns_address(addr.ip()))
            .take(8)
            .collect::<Vec<_>>();
        addresses.sort_by_key(|a| a.is_ipv6());
        if addresses.is_empty() {
            return Err(Error::AddressRejected);
        }
        race_addresses(addresses, |addr| {
            connect_addr(
                addr,
                server.to_owned(),
                self.proxy.clone(),
                true,
                self.tls.clone(),
            )
        })
        .await
    }

    async fn doh_exchange<F>(&self, key: &Key, dial: impl FnOnce() -> F) -> QueryResult
    where
        F: std::future::Future<Output = Result<(Socket, bool), Error>>,
    {
        let (url, host, kind) = key;
        let query = packet(host, *kind)?;
        let bytes = Bytes::from(query.build_bytes_vec().map_err(|_| Error::Dns)?);
        let pool_key = PoolKey {
            runtime: tokio::runtime::Handle::current().id(),
            partition: 0,
            scheme: url.scheme().to_owned(),
            host: url.host_str().ok_or(Error::Dns)?.to_owned(),
            port: url.port_or_known_default().ok_or(Error::Dns)?,
            pinned: None,
            resolver: Some(url.clone()),
        };
        let build = |h2| {
            let request = if h2 {
                http::Request::post(url.as_str())
            } else {
                http::Request::post(url.path()).header(
                    "Host",
                    &url[url::Position::BeforeHost..url::Position::AfterPort],
                )
            };
            request
                .header("Accept", "application/dns-message")
                .header("Content-Type", "application/dns-message")
                .body(Full::new(bytes.clone()))
                .map_err(|_| Error::Dns)
        };
        let (reply, _driver, recycle) = self
            .dns_cache
            .pool
            .exchange(
                pool_key,
                &CancellationToken::new(),
                true,
                false,
                build,
                dial,
            )
            .await
            .map_err(|err| match err {
                Error::AddressRejected | Error::Proxy => err,
                _ => Error::Dns,
            })?;
        if reply.status() != 200
            || !reply
                .headers()
                .get("content-type")
                .and_then(|v| v.to_str().ok())
                .is_some_and(|v| {
                    v.split(';')
                        .next()
                        .unwrap_or("")
                        .trim()
                        .eq_ignore_ascii_case("application/dns-message")
                })
        {
            return Err(Error::Dns);
        }
        let received = SystemTime::now();
        let (parts, body) = reply.into_parts();
        let body = Limited::new(body, 16384)
            .collect()
            .await
            .map_err(|_| Error::Dns)?
            .to_bytes();
        let (addresses, ttl) = parse(&query, *kind, &body)?;
        if let Some(lease) = recycle {
            lease.complete();
        }
        self.dns_cache.put(
            key.clone(),
            received,
            cache_ttl(&parts.headers, ttl),
            &addresses,
        );
        Ok(addresses)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use simple_dns::{rdata::A, ResourceRecord};

    #[tokio::test]
    async fn concurrent_misses_share_one_query_per_family_but_do_not_cache_errors() {
        let cache = AnswerCache::default();
        let endpoint = Url::parse("https://dns.example/dns-query").unwrap();
        let a = (endpoint.clone(), "demo.example".to_owned(), TYPE::A);
        let aaaa = (endpoint, "demo.example".to_owned(), TYPE::AAAA);
        let calls = std::cell::Cell::new(0);
        let address = SocketAddr::from(([8, 8, 8, 8], 443));
        let query = |result| {
            calls.set(calls.get() + 1);
            async move {
                tokio::task::yield_now().await;
                result
            }
        };
        let results = futures_util::future::join_all((0..6).map(|_| async {
            tokio::join!(
                cache.lookup(&a, || query(Ok(vec![address]))),
                cache.lookup(&aaaa, || query(Err(Error::Dns)))
            )
        }))
        .await;
        assert_eq!(results, vec![(Ok(vec![address]), Err(Error::Dns)); 6]);
        assert_eq!(calls.get(), 2);
        assert!(cache.pending.lock().unwrap().is_empty());
        assert_eq!(
            cache.lookup(&aaaa, || query(Err(Error::Dns))).await,
            Err(Error::Dns)
        );
        assert_eq!(calls.get(), 3);
    }

    #[tokio::test]
    async fn cancelled_resolver_leader_releases_waiter() {
        let cache = AnswerCache::default();
        let endpoint = Url::parse("https://dns.example/dns-query").unwrap();
        let key = (endpoint, "demo.example".to_owned(), TYPE::A);
        let address = SocketAddr::from(([8, 8, 8, 8], 443));
        let mut first = Box::pin(cache.lookup(&key, std::future::pending));
        assert!(futures_util::poll!(&mut first).is_pending());
        let mut next = Box::pin(cache.lookup(&key, || async { Ok(vec![address]) }));
        assert!(futures_util::poll!(&mut next).is_pending());
        drop(first);
        assert_eq!(
            tokio::time::timeout(Duration::from_secs(1), next)
                .await
                .unwrap(),
            Ok(vec![address])
        );
        assert!(cache.pending.lock().unwrap().is_empty());
    }

    #[tokio::test]
    async fn stalled_resolver_ip_does_not_exhaust_the_query_deadline() {
        let stalled = SocketAddr::from(([8, 8, 8, 8], 443));
        let backup = SocketAddr::from(([1, 1, 1, 1], 443));
        let dial = race_addresses(vec![stalled, backup], move |addr| async move {
            if addr == stalled {
                std::future::pending::<()>().await;
            }
            let (io, _) = tokio::io::duplex(128);
            Ok((Box::new(io) as Socket, false))
        });
        assert!(tokio::time::timeout(Duration::from_secs(2), dial)
            .await
            .unwrap()
            .is_ok());
    }

    #[tokio::test]
    async fn resolver_reuses_anonymous_http_connection_even_for_uncached_answers() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let net = Transport::new(None, rustls::RootCertStore::empty()).unwrap();
        let endpoint = Url::parse("https://dns.example/dns-query").unwrap();
        let key = (endpoint.clone(), "demo.example".to_owned(), TYPE::A);
        let query = packet(&key.1, key.2).unwrap();
        let expected = query.build_bytes_vec().unwrap();
        let mut answer = packet(&key.1, key.2).unwrap().into_reply();
        answer.answers.push(ResourceRecord::new(
            Name::new(&key.1).unwrap(),
            CLASS::IN,
            0,
            RData::A(A {
                address: 0x08080808,
            }),
        ));
        let body = answer.build_bytes_vec().unwrap();
        let (io, mut peer) = tokio::io::duplex(2048);
        let server = tokio::spawn(async move {
            for _ in 0..2 {
                let mut head = vec![];
                while !head.ends_with(b"\r\n\r\n") {
                    head.push(peer.read_u8().await.unwrap());
                }
                let head = String::from_utf8(head).unwrap().to_ascii_lowercase();
                assert!(head.starts_with("post /dns-query http/1.1\r\n"));
                assert!(head.contains("host: dns.example\r\n"));
                assert!(!head.contains("cookie:") && !head.contains("authorization:"));
                let mut received = vec![0; expected.len()];
                peer.read_exact(&mut received).await.unwrap();
                assert_eq!(received, expected);
                let headers = format!("HTTP/1.1 200 OK\r\nContent-Type: application/dns-message\r\nContent-Length: {}\r\n\r\n", body.len());
                peer.write_all(headers.as_bytes()).await.unwrap();
                peer.write_all(&body).await.unwrap();
            }
        });
        let mut client = Some(io);
        for _ in 0..2 {
            let dial = || {
                let socket = client.take().expect("unexpected second dial");
                async move { Ok((Box::new(socket) as Socket, false)) }
            };
            let response = net.doh_exchange(&key, dial);
            assert_eq!(
                tokio::time::timeout(Duration::from_secs(2), response)
                    .await
                    .unwrap()
                    .unwrap(),
                [SocketAddr::from(([8, 8, 8, 8], 443))]
            );
            assert!(net.dns_cache.get(&key).is_none());
        }
        server.await.unwrap();
        let other = (endpoint.join("/other").unwrap(), key.1.clone(), key.2);
        assert_eq!(
            net.doh_exchange(&other, || async { Err(Error::Proxy) })
                .await,
            Err(Error::Proxy)
        );
    }

    #[test]
    fn cname_and_http_freshness_bound_positive_cache() {
        use http::header::{AGE, CACHE_CONTROL};
        let query = packet("demo.example", TYPE::A).unwrap();
        let mut reply = packet("demo.example", TYPE::A).unwrap().into_reply();
        reply.answers.push(ResourceRecord::new(
            Name::new("demo.example").unwrap(),
            CLASS::IN,
            20,
            RData::CNAME(Name::new("cdn.example").unwrap().into()),
        ));
        reply.answers.push(ResourceRecord::new(
            Name::new("cdn.example").unwrap(),
            CLASS::IN,
            180,
            RData::A(A {
                address: 0x08080808,
            }),
        ));
        let (_, ttl) = parse(&query, TYPE::A, &reply.build_bytes_vec().unwrap()).unwrap();
        assert_eq!(ttl, 20);
        reply.answers[1].ttl = u32::MAX;
        let (_, invalid_ttl) = parse(&query, TYPE::A, &reply.build_bytes_vec().unwrap()).unwrap();
        assert_eq!(invalid_ttl, 0);
        let mut headers = http::HeaderMap::new();
        assert_eq!(cache_ttl(&headers, 120), Duration::from_secs(60));
        headers.insert(AGE, "9".parse().unwrap());
        assert_eq!(cache_ttl(&headers, ttl), Duration::from_secs(11));
        headers.insert(CACHE_CONTROL, "public, max-age=12".parse().unwrap());
        assert_eq!(cache_ttl(&headers, ttl), Duration::from_secs(3));
        assert_eq!(cache_ttl(&headers, 8), Duration::ZERO);
        headers.append(CACHE_CONTROL, "No-Store".parse().unwrap());
        assert_eq!(cache_ttl(&headers, ttl), Duration::ZERO);
    }

    #[test]
    fn dns_cache_is_bounded_and_scoped_to_resolver_family_and_transport() {
        let endpoint = Url::parse("https://dns.example/dns-query").unwrap();
        let key = (endpoint.clone(), "demo.example".to_string(), TYPE::A);
        let addresses = [SocketAddr::from(([8, 8, 8, 8], 443))];
        let cache = AnswerCache::default();
        let now = SystemTime::now();
        let ttl = Duration::from_secs(30);
        cache.put(key.clone(), now - ttl, ttl, &addresses);
        assert!(cache.get(&key).is_none());
        cache.put(key.clone(), now, Duration::ZERO, &addresses);
        cache.put(key.clone(), now, ttl, &[]);
        assert!(cache.get(&key).is_none());
        cache.put(key.clone(), now, ttl, &addresses);
        assert_eq!(cache.get(&key).unwrap(), addresses);
        assert!(AnswerCache::default().get(&key).is_none());
        assert!(cache
            .get(&(endpoint.clone(), key.1.clone(), TYPE::AAAA))
            .is_none());
        assert!(cache
            .get(&(endpoint.join("/other").unwrap(), key.1.clone(), TYPE::A))
            .is_none());
        for i in 0..MAX_ANSWERS {
            cache.put(
                (endpoint.clone(), format!("{i}.example"), TYPE::A),
                now,
                ttl,
                &addresses,
            );
        }
        assert_eq!(cache.answers.lock().unwrap().len(), MAX_ANSWERS);
    }

    #[test]
    fn only_public_https_resolvers() {
        for url in [
            "https://dns.example/dns-query",
            "https://1.1.1.1/dns-query",
            "",
        ] {
            assert!(valid_doh(url))
        }
        for url in [
            "http://dns.example/",
            "https://127.0.0.1/",
            "https://router.local/",
            "https://a@dns.example/",
            "https://dns.example/?key=x",
            "https://[::1]/",
            "https://198.18.0.1/",
            "https://[::ffff:198.19.0.1]/dns-query",
            "https://[2001:2::1]/",
            "https://[64:ff9b::c612:1]/",
            "https://router.local./",
            "https://[64:ff9b:1::80]/",
        ] {
            assert!(!valid_doh(url))
        }
    }
    #[test]
    fn private_answers_are_distinct_from_no_records() {
        let query = packet("test.example", TYPE::A).unwrap();
        let mut response = packet("test.example", TYPE::A).unwrap().into_reply();
        assert!(parse(&query, TYPE::A, &response.build_bytes_vec().unwrap())
            .unwrap()
            .0
            .is_empty());
        for address in [0x7f000001, 0xc6120001] {
            response.answers.push(ResourceRecord::new(
                Name::new("test.example").unwrap(),
                CLASS::IN,
                15,
                RData::A(A { address }),
            ));
        }
        assert_eq!(
            parse(&query, TYPE::A, &response.build_bytes_vec().unwrap()),
            Err(Error::AddressRejected)
        );
    }

    #[test]
    fn no_family_confusion_or_truncated_messages() {
        use simple_dns::rdata::AAAA;
        let query = packet("demo.example", TYPE::AAAA).unwrap();
        let mut reply = packet("demo.example", TYPE::AAAA).unwrap().into_reply();
        for ip in [
            "::1",
            "fdfe:dcba:9876::1",
            "2001:db8::1",
            "2606:4700:4700::1111",
        ] {
            let address = ip.parse::<std::net::Ipv6Addr>().unwrap().into();
            reply.answers.push(ResourceRecord::new(
                Name::new("demo.example").unwrap(),
                CLASS::IN,
                15,
                RData::AAAA(AAAA { address }),
            ));
        }
        let data = reply.build_bytes_vec_compressed().unwrap();
        assert_eq!(
            parse(&query, TYPE::AAAA, &data).unwrap().0,
            vec!["[2606:4700:4700::1111]:443".parse().unwrap()]
        );
        assert!(parse(&packet("demo.example", TYPE::A).unwrap(), TYPE::A, &data).is_err());
        reply.set_flags(PacketFlag::TRUNCATION);
        assert!(parse(&query, TYPE::AAAA, &reply.build_bytes_vec().unwrap()).is_err());
    }
    #[test]
    fn bound_to_question_and_only_public_records() {
        let query = packet("demo.example", TYPE::A).unwrap();
        let mut reply = packet("demo.example", TYPE::A).unwrap().into_reply();
        for (host, ip) in [
            ("other.example", 0x01010101),
            ("demo.example", 0x7f000001),
            ("demo.example", 0x08080808),
        ] {
            reply.answers.push(ResourceRecord::new(
                Name::new(host).unwrap(),
                CLASS::IN,
                15,
                RData::A(A { address: ip }),
            ));
        }
        let data = reply.build_bytes_vec_compressed().unwrap();
        assert_eq!(
            parse(&query, TYPE::A, &data).unwrap().0,
            vec![SocketAddr::from(([8, 8, 8, 8], 443))]
        );
        assert!(parse(&packet("other.example", TYPE::A).unwrap(), TYPE::A, &data).is_err());
        assert!(parse(&query, TYPE::A, &data[..8]).is_err());
    }
}
