//! Device setting. A snapshot participates in the HTTP pool key. Never pass
//! site cookies, headers, paths or credentials to a DNS resolver.
use crate::{
    connect::{connect_addr, http1_tls_config, proxy_host_allowed, AddressPolicy},
    public_address, Error, Transport,
};
use bytes::Bytes;
use http_body_util::{BodyExt, Full, Limited};
use hyper_util::rt::TokioIo;
use simple_dns::{rdata::RData, Name, Packet, PacketFlag, Question, CLASS, RCODE, TYPE};
use std::{
    collections::HashMap,
    net::{IpAddr, SocketAddr},
    sync::{Mutex, RwLock},
    time::{Duration, SystemTime},
};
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

#[derive(Default)]
pub(crate) struct AnswerCache(Mutex<HashMap<Key, Answer>>);

impl AnswerCache {
    fn get(&self, key: &Key) -> Option<Vec<SocketAddr>> {
        let mut cache = self.0.lock().unwrap_or_else(|e| e.into_inner());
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
        let mut cache = self.0.lock().unwrap_or_else(|e| e.into_inner());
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

    async fn doh_query(&self, url: &Url, host: &str, kind: TYPE) -> Result<Vec<SocketAddr>, Error> {
        tokio::time::timeout(Duration::from_secs(5), async {
            let query = packet(host, kind)?;
            let key = (url.clone(), host.to_ascii_lowercase(), kind);
            if let Some(addresses) = self.dns_cache.get(&key) {
                return Ok(addresses);
            }
            let bytes = query.build_bytes_vec().map_err(|_| Error::Dns)?;
            let server = url.host_str().ok_or(Error::Dns)?.trim_matches(['[', ']']);
            let port = url.port_or_known_default().ok_or(Error::Dns)?;
            let proxy = self.proxy.clone();
            // Bootstrap the endpoint without recursive DoH or accepting private DNS answers.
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
            let mut connected = Err(Error::Dns);
            for addr in addresses {
                match connect_addr(
                    addr,
                    server.to_owned(),
                    proxy.clone(),
                    true,
                    http1_tls_config(&self.tls),
                )
                .await
                {
                    Ok((io, _)) => {
                        connected = Ok(io);
                        break;
                    }
                    Err(Error::Proxy) => connected = Err(Error::Proxy),
                    _ => {}
                }
            }
            let (mut sender, connection) =
                hyper::client::conn::http1::handshake(TokioIo::new(connected?))
                    .await
                    .map_err(|_| Error::Dns)?;
            let request = http::Request::post(url.path())
                .header(
                    "Host",
                    &url[url::Position::BeforeHost..url::Position::AfterPort],
                )
                .header("Accept", "application/dns-message")
                .header("Content-Type", "application/dns-message")
                .body(Full::new(Bytes::from(bytes)))
                .map_err(|_| Error::Dns)?;
            let receive = async {
                let reply = sender.send_request(request).await.map_err(|_| Error::Dns)?;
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
                let (addresses, ttl) = parse(&query, kind, &body)?;
                self.dns_cache
                    .put(key, received, cache_ttl(&parts.headers, ttl), &addresses);
                Ok(addresses)
            };
            tokio::pin!(receive);
            tokio::select! { result=&mut receive=>result, _=connection=>receive.await }
        })
        .await
        .map_err(|_| Error::Dns)?
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use simple_dns::{rdata::A, ResourceRecord};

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
        assert_eq!(cache.0.lock().unwrap().len(), MAX_ANSWERS);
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
