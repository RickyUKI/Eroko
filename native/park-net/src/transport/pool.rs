//! Session-scoped transport cache. HTTP/1 sockets are exclusive until body EOF;
//! HTTP/2 multiplexes streams, so pending streams keep their own driver reference.
use super::{ConnectionTask, Error};
use crate::connect::Socket;
use bytes::Bytes;
use http::{header, Version};
use http_body_util::Full;
use hyper::client::conn::{http1, http2};
use hyper_util::rt::{TokioExecutor, TokioIo};
use std::{
    collections::HashMap,
    future::Future,
    net::IpAddr,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
use tokio_util::sync::CancellationToken;

const POOL_IDLE_TTL: Duration = Duration::from_secs(45);
const MAX_H1_PER_KEY: usize = 6;
const MAX_POOL_KEYS: usize = 64;

type H1 = http1::SendRequest<Full<Bytes>>;
type H2 = http2::SendRequest<Full<Bytes>>;
type Driver = Arc<ConnectionTask>;
type Request = http::Request<Full<Bytes>>;
type Response = http::Response<hyper::body::Incoming>;

#[derive(Clone, Eq, PartialEq, Hash)]
pub(super) struct PoolKey {
    // A socket driver belongs to its runtime even if callers share a Transport.
    pub runtime: tokio::runtime::Id,
    pub partition: u64,
    pub scheme: String,
    pub host: String,
    pub port: u16,
    pub pinned: Option<IpAddr>,
    pub resolver: Option<url::Url>,
}

struct Entry<S> {
    sender: S,
    task: Driver,
    idle_since: Instant,
    epoch: CancellationToken,
}

impl<S> Entry<S> {
    fn current(&self, now: Instant) -> bool {
        !self.epoch.is_cancelled() && now.duration_since(self.idle_since) <= POOL_IDLE_TTL
    }
}

#[derive(Default)]
struct Index {
    h1: HashMap<PoolKey, Vec<Entry<H1>>>,
    h2: HashMap<PoolKey, Entry<H2>>,
    swept: Option<Instant>,
    opening: HashMap<PoolKey, CancellationToken>,
}

enum Sender {
    H1(H1),
    H2(H2),
}

struct Connection {
    sender: Sender,
    task: Driver,
}

// The signal is scoped to a TLS handshake. It never carries request data.
// Dropping the guard on cancellation, error or success releases all waiters.
struct Negotiating(CancellationToken);

impl Drop for Negotiating {
    fn drop(&mut self) {
        self.0.cancel();
    }
}

enum Checkout {
    Ready(Connection),
    Open(Option<Negotiating>),
    Wait(CancellationToken),
}

impl Index {
    // Only inspect the requested bucket on the hot path. Expiry is still strict
    // on checkout, even between sweeps and after the app resumes from sleep.
    fn sweep(&mut self, now: Instant) {
        if self
            .swept
            .is_some_and(|last| now.duration_since(last) < Duration::from_secs(5))
        {
            return;
        }
        self.swept = Some(now);
        self.h2
            .retain(|_, e| e.current(now) && !e.sender.is_closed());
        self.h1.retain(|_, list| {
            list.retain(|e| e.current(now) && !e.sender.is_closed());
            !list.is_empty()
        });
    }

    fn checkout(
        &mut self,
        key: &PoolKey,
        epoch: &CancellationToken,
        allow_h2: bool,
    ) -> Option<Connection> {
        if epoch.is_cancelled() {
            return None;
        }
        let now = Instant::now();
        self.sweep(now);
        if allow_h2 {
            if let Some(e) = self.h2.get_mut(key) {
                if e.current(now) && !e.sender.is_closed() {
                    e.idle_since = now;
                    return Some(Connection {
                        sender: Sender::H2(e.sender.clone()),
                        task: e.task.clone(),
                    });
                }
                self.h2.remove(key);
            }
        }
        let list = self.h1.get_mut(key)?;
        let entry =
            std::iter::from_fn(|| list.pop()).find(|e| e.current(now) && !e.sender.is_closed());
        if list.is_empty() {
            self.h1.remove(key);
        }
        entry.map(|e| Connection {
            sender: Sender::H1(e.sender),
            task: e.task,
        })
    }

    fn start(&mut self, key: &PoolKey, epoch: &CancellationToken, allow_h2: bool) -> Checkout {
        if let Some(connection) = self.checkout(key, epoch, allow_h2) {
            return Checkout::Ready(connection);
        }
        if !allow_h2 || key.scheme != "https" || epoch.is_cancelled() {
            return Checkout::Open(None);
        }
        if let Some(signal) = self.opening.get(key).filter(|token| !token.is_cancelled()) {
            return Checkout::Wait(signal.clone());
        }
        if self.opening.len() >= MAX_POOL_KEYS {
            self.opening.retain(|_, signal| !signal.is_cancelled());
            if self.opening.len() >= MAX_POOL_KEYS {
                return Checkout::Open(None);
            }
        }
        let signal = CancellationToken::new();
        self.opening.insert(key.clone(), signal.clone());
        Checkout::Open(Some(Negotiating(signal)))
    }

    fn checkin_h1(&mut self, key: PoolKey, mut entry: Entry<H1>) {
        if entry.epoch.is_cancelled() || entry.sender.is_closed() {
            return;
        }
        let now = Instant::now();
        self.sweep(now);
        if !self.h1.contains_key(&key) && self.h1.len() >= MAX_POOL_KEYS {
            if let Some(oldest) = self
                .h1
                .iter()
                .min_by_key(|(_, v)| v.last().map(|e| e.idle_since))
                .map(|(k, _)| k.clone())
            {
                self.h1.remove(&oldest);
            }
        }
        let list = self.h1.entry(key).or_default();
        if list.len() >= MAX_H1_PER_KEY {
            list.remove(0);
        }
        entry.idle_since = now;
        list.push(entry);
    }

    fn insert_h2(&mut self, key: PoolKey, entry: Entry<H2>) {
        if entry.epoch.is_cancelled() || entry.sender.is_closed() {
            return;
        }
        self.sweep(Instant::now());
        if !self.h2.contains_key(&key) && self.h2.len() >= MAX_POOL_KEYS {
            if let Some(oldest) = self
                .h2
                .iter()
                .min_by_key(|(_, e)| e.idle_since)
                .map(|(k, _)| k.clone())
            {
                self.h2.remove(&oldest);
            }
        }
        self.h2.insert(key, entry);
    }

    fn evict_h2(&mut self, key: &PoolKey, failed: &Driver) {
        // A second handshake may already have installed a healthy connection.
        if self
            .h2
            .get(key)
            .is_some_and(|entry| Arc::ptr_eq(failed, &entry.task))
        {
            self.h2.remove(key);
        }
    }
}

#[derive(Default, Clone)]
pub(super) struct ConnectionPool(Arc<Mutex<Index>>);

pub(super) struct RecycleH1 {
    pool: ConnectionPool,
    key: PoolKey,
    entry: Entry<H1>,
}

impl RecycleH1 {
    pub(super) fn complete(self) {
        if let Ok(mut index) = self.pool.0.lock() {
            index.checkin_h1(self.key, self.entry);
        }
    }
}

fn reusable(response: &Response) -> bool {
    response.version() == Version::HTTP_11
        && response.status() != http::StatusCode::SWITCHING_PROTOCOLS
        && response
            .headers()
            .get_all(header::CONNECTION)
            .iter()
            .all(|raw| {
                raw.to_str().is_ok_and(|value| {
                    !value
                        .split(',')
                        .any(|token| token.trim().eq_ignore_ascii_case("close"))
                })
            })
}

// Only an unsubmitted request is recoverable regardless of its method.
// Uncertain writes must never be replayed just because the socket was pooled.
#[derive(Debug, PartialEq, Eq)]
enum DispatchFailure {
    Unsent,
    Ambiguous,
}

impl DispatchFailure {
    fn recoverable(&self, bodyless_read: bool) -> bool {
        *self == Self::Unsent || bodyless_read
    }
}

impl Sender {
    async fn dispatch(&mut self, request: Request) -> Result<Response, DispatchFailure> {
        let sent = match self {
            Self::H1(sender) => {
                sender.ready().await.map_err(|_| DispatchFailure::Unsent)?;
                sender.try_send_request(request).await
            }
            Self::H2(sender) => {
                sender.ready().await.map_err(|_| DispatchFailure::Unsent)?;
                sender.try_send_request(request).await
            }
        };
        sent.map_err(|e| {
            if e.message().is_some() {
                DispatchFailure::Unsent
            } else {
                DispatchFailure::Ambiguous
            }
        })
    }
}

impl ConnectionPool {
    async fn handshake(
        &self,
        key: &PoolKey,
        epoch: &CancellationToken,
        socket: Socket,
        h2: bool,
    ) -> Result<Connection, Error> {
        let socket = TokioIo::new(socket);
        if h2 {
            let (sender, connection) = http2::Builder::new(TokioExecutor::new())
                .handshake(socket)
                .await
                .map_err(|_| Error::Network)?;
            let task = Arc::new(ConnectionTask(tokio::spawn(async move {
                let _ = connection.await;
            })));
            if let Ok(mut index) = self.0.lock() {
                index.insert_h2(
                    key.clone(),
                    Entry {
                        sender: sender.clone(),
                        task: task.clone(),
                        epoch: epoch.clone(),
                        idle_since: Instant::now(),
                    },
                );
            }
            Ok(Connection {
                sender: Sender::H2(sender),
                task,
            })
        } else {
            let (sender, connection) =
                http1::handshake(socket).await.map_err(|_| Error::Network)?;
            let task = Arc::new(ConnectionTask(tokio::spawn(async move {
                let _ = connection.await;
            })));
            Ok(Connection {
                sender: Sender::H1(sender),
                task,
            })
        }
    }

    /// Concurrent cold requests may share a newly negotiated HTTP/2 driver.
    /// Do not wait for any response or consume another request's retry budget.
    /// A slow handshake or HTTP/1 fallback must not serialize the whole host.
    async fn acquire(
        &self,
        key: &PoolKey,
        epoch: &CancellationToken,
        allow_h2: bool,
    ) -> Result<(Option<Connection>, Option<Negotiating>), Error> {
        let state = self
            .0
            .lock()
            .map(|mut pool| pool.start(key, epoch, allow_h2))
            .unwrap_or(Checkout::Open(None));
        match state {
            Checkout::Ready(connection) => Ok((Some(connection), None)),
            Checkout::Open(guard) => Ok((None, guard)),
            Checkout::Wait(done) => {
                tokio::select! {
                    biased;
                    _=epoch.cancelled()=>return Err(Error::Cancelled),
                    _=done.cancelled()=>{},
                    _=tokio::time::sleep(Duration::from_millis(150))=>{},
                }
                let ready = self
                    .0
                    .lock()
                    .ok()
                    .and_then(|mut pool| pool.checkout(key, epoch, allow_h2));
                Ok((ready, None))
            }
        }
    }

    // Do not construct a dial future on a cache hit. The caller owns the
    // deadline and cancellation for dial, handshake, dispatch and body.
    pub(super) async fn exchange<F: Future<Output = Result<(Socket, bool), Error>>>(
        &self,
        key: PoolKey,
        epoch: &CancellationToken,
        allow_h2: bool,
        bodyless_read: bool,
        build: impl Fn(bool) -> Result<Request, Error>,
        dial: impl FnOnce() -> F,
    ) -> Result<(Response, Driver, Option<RecycleH1>), Error> {
        let (mut cached, mut opening) = self.acquire(&key, epoch, allow_h2).await?;
        let mut dial = Some(dial);
        loop {
            if epoch.is_cancelled() {
                return Err(Error::Cancelled);
            }
            let reused = cached.is_some();
            let Connection { mut sender, task } = match cached.take() {
                Some(connection) => connection,
                None => {
                    let (socket, h2) = dial.take().ok_or(Error::Network)?().await?;
                    self.handshake(&key, epoch, socket, h2).await?
                }
            };
            drop(opening.take());
            if epoch.is_cancelled() {
                return Err(Error::Cancelled);
            }
            let h2 = matches!(sender, Sender::H2(_));
            let request = build(h2)?;
            match sender.dispatch(request).await {
                Ok(response) => {
                    let recycle = match sender {
                        Sender::H1(sender) if reusable(&response) => Some(RecycleH1 {
                            key,
                            pool: self.clone(),
                            entry: Entry {
                                sender,
                                task: task.clone(),
                                epoch: epoch.clone(),
                                idle_since: Instant::now(),
                            },
                        }),
                        _ => None,
                    };
                    return Ok((response, task, recycle));
                }
                Err(error) => {
                    if h2 {
                        if let Ok(mut index) = self.0.lock() {
                            index.evict_h2(&key, &task);
                        }
                    }
                    if !reused || !error.recoverable(bodyless_read) {
                        return Err(Error::Network);
                    }
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn connection_pool_isolates_partitions_and_invalidates_cancelled_epoch() {
        let (a, _b) = tokio::io::duplex(64);
        let (sender1, conn1) = hyper::client::conn::http1::handshake(TokioIo::new(a))
            .await
            .unwrap();
        let task1 = Arc::new(ConnectionTask(tokio::spawn(async move {
            let _ = conn1.await;
        })));
        let epoch1 = CancellationToken::new();
        let key1 = PoolKey {
            runtime: tokio::runtime::Handle::current().id(),
            partition: 1,
            scheme: "https".to_owned(),
            host: "example.com".to_owned(),
            port: 443,
            pinned: None,
            resolver: None,
        };
        let key2 = PoolKey {
            partition: 2,
            ..key1.clone()
        };
        let mut pool = Index::default();
        pool.checkin_h1(
            key1.clone(),
            Entry {
                sender: sender1,
                task: task1,
                idle_since: Instant::now(),
                epoch: epoch1.clone(),
            },
        );
        assert!(pool.checkout(&key2, &epoch1, true).is_none());
        let changed_resolver = PoolKey {
            resolver: Some(url::Url::parse("https://dns.example/dns-query").unwrap()),
            ..key1.clone()
        };
        assert!(pool.checkout(&changed_resolver, &epoch1, true).is_none());
        let other_runtime = std::thread::spawn(|| {
            tokio::runtime::Builder::new_current_thread()
                .build()
                .unwrap()
                .handle()
                .id()
        })
        .join()
        .unwrap();
        assert!(pool
            .checkout(
                &PoolKey {
                    runtime: other_runtime,
                    ..key1.clone()
                },
                &epoch1,
                true,
            )
            .is_none());
        let checked = pool.checkout(&key1, &epoch1, true);
        assert!(matches!(
            checked,
            Some(Connection {
                sender: Sender::H1(_),
                ..
            })
        ));

        let (a2, _b2) = tokio::io::duplex(64);
        let (sender2, conn2) = hyper::client::conn::http1::handshake(TokioIo::new(a2))
            .await
            .unwrap();
        let task2 = Arc::new(ConnectionTask(tokio::spawn(async move {
            let _ = conn2.await;
        })));
        pool.checkin_h1(
            key1.clone(),
            Entry {
                sender: sender2,
                task: task2,
                idle_since: Instant::now(),
                epoch: epoch1.clone(),
            },
        );
        epoch1.cancel();
        assert!(pool.checkout(&key1, &epoch1, true).is_none());
    }

    fn key() -> PoolKey {
        PoolKey {
            runtime: tokio::runtime::Handle::current().id(),
            partition: 7,
            scheme: "https".into(),
            host: "pool.invalid".into(),
            port: 443,
            pinned: None,
            resolver: None,
        }
    }

    #[tokio::test]
    async fn simultaneous_tls_requests_reuse_one_negotiated_http2_driver() {
        let pool = ConnectionPool::default();
        let epoch = CancellationToken::new();
        let k = key();
        let (cached, leader) = pool.acquire(&k, &epoch, true).await.unwrap();
        assert!(cached.is_none() && leader.is_some());
        let other = PoolKey {
            partition: 88,
            ..k.clone()
        };
        assert!(pool
            .acquire(&other, &epoch, true)
            .await
            .unwrap()
            .1
            .is_some());
        let (socket, _peer) = tokio::io::duplex(2048);
        let follower = pool.acquire(&k, &epoch, true);
        let publish = async {
            tokio::task::yield_now().await;
            let connection = pool
                .handshake(&k, &epoch, Box::new(socket), true)
                .await
                .unwrap();
            drop(leader);
            connection
        };
        let (borrowed, connection) = tokio::join!(follower, publish);
        let (cached, guard) = borrowed.unwrap();
        assert!(guard.is_none());
        assert!(Arc::ptr_eq(&cached.unwrap().task, &connection.task));
    }

    #[tokio::test]
    async fn failed_handshake_and_cancelled_waiter_release_independently() {
        let pool = ConnectionPool::default();
        let epoch = CancellationToken::new();
        let k = key();
        let (_, leader) = pool.acquire(&k, &epoch, true).await.unwrap();
        let waiting = CancellationToken::new();
        let (result, ()) = tokio::join!(pool.acquire(&k, &waiting, true), async {
            tokio::task::yield_now().await;
            waiting.cancel();
        });
        assert!(matches!(result, Err(Error::Cancelled)));
        let (result, ()) = tokio::join!(pool.acquire(&k, &epoch, true), async {
            tokio::task::yield_now().await;
            drop(leader);
        });
        let (cached, guard) = result.unwrap();
        assert!(cached.is_none() && guard.is_none());
        assert!(pool.acquire(&k, &epoch, true).await.unwrap().1.is_some());
        assert!(pool.acquire(&k, &epoch, false).await.unwrap().1.is_none());
    }

    async fn seed_h1(pool: &ConnectionPool, epoch: &CancellationToken) -> tokio::io::DuplexStream {
        let (socket, peer) = tokio::io::duplex(2048);
        let Connection {
            sender: Sender::H1(sender),
            task,
        } = pool
            .handshake(&key(), epoch, Box::new(socket), false)
            .await
            .unwrap()
        else {
            panic!("wrong negotiated protocol")
        };
        pool.0.lock().unwrap().checkin_h1(
            key(),
            Entry {
                sender,
                task,
                epoch: epoch.clone(),
                idle_since: Instant::now(),
            },
        );
        peer
    }

    #[test]
    fn a_later_worker_can_send_on_the_first_workers_connection() {
        use tokio::io::AsyncWriteExt;
        let (pool, epoch, mut peer) = std::thread::spawn(|| {
            let pool = ConnectionPool::default();
            let epoch = CancellationToken::new();
            let io = crate::shared_runtime().unwrap();
            let peer = io.block_on(seed_h1(&pool, &epoch));
            (pool, epoch, peer)
        })
        .join()
        .unwrap();
        crate::shared_runtime().unwrap().block_on(async {
            let server = tokio::spawn(async move {
                receive(&mut peer).await;
                peer.write_all(b"HTTP/1.1 204 No Content\r\n\r\n")
                    .await
                    .unwrap();
            });
            let (response, _, _) = pool
                .exchange(
                    key(),
                    &epoch,
                    true,
                    true,
                    |_| Ok(http::Request::new(Full::new(Bytes::new()))),
                    || async { panic!("same runtime, origin and epoch should reuse the socket") },
                )
                .await
                .unwrap();
            assert_eq!(response.status(), 204);
            server.await.unwrap();
        });
    }

    #[tokio::test]
    async fn h1_limit_expiry_and_epoch_are_enforced_between_sweeps() {
        let pool = ConnectionPool::default();
        let epoch = CancellationToken::new();
        let mut peers = Vec::new();
        for _ in 0..MAX_H1_PER_KEY + 1 {
            peers.push(seed_h1(&pool, &epoch).await);
        }
        let mut index = pool.0.lock().unwrap();
        let list = index.h1.get_mut(&key()).unwrap();
        assert_eq!(list.len(), MAX_H1_PER_KEY);
        list.last_mut().unwrap().idle_since =
            Instant::now() - POOL_IDLE_TTL - Duration::from_secs(1);
        assert!(index.checkout(&key(), &epoch, true).is_some());
        assert_eq!(index.h1[&key()].len(), MAX_H1_PER_KEY - 2);
        epoch.cancel();
        assert!(index
            .checkout(&key(), &CancellationToken::new(), true)
            .is_none());
        assert!(!index.h1.contains_key(&key()));
    }

    #[tokio::test]
    async fn h2_late_stream_failure_cannot_evict_new_handshake() {
        let pool = ConnectionPool::default();
        let epoch = CancellationToken::new();
        let (first, _peer1) = tokio::io::duplex(2048);
        let (second, _peer2) = tokio::io::duplex(2048);
        let old = pool
            .handshake(&key(), &epoch, Box::new(first), true)
            .await
            .unwrap();
        let new = pool
            .handshake(&key(), &epoch, Box::new(second), true)
            .await
            .unwrap();
        let mut index = pool.0.lock().unwrap();
        index.evict_h2(&key(), &old.task);
        assert!(index.checkout(&key(), &epoch, false).is_none());
        for _ in 0..2 {
            let stream = index.checkout(&key(), &epoch, true).unwrap();
            assert!(Arc::ptr_eq(&stream.task, &new.task));
        }
        index.evict_h2(&key(), &new.task);
        assert!(index.checkout(&key(), &epoch, true).is_none());
    }

    async fn receive(peer: &mut tokio::io::DuplexStream) -> Vec<u8> {
        use tokio::io::AsyncReadExt;
        let mut request = Vec::new();
        while !request.ends_with(b"\r\n\r\n") {
            request.push(peer.read_u8().await.unwrap());
            assert!(request.len() < 2048);
        }
        request
    }

    #[tokio::test]
    async fn stale_h1_redials_only_when_request_can_be_resubmitted() {
        use tokio::io::AsyncReadExt;
        assert!(DispatchFailure::Unsent.recoverable(false));
        let epoch = CancellationToken::new();
        for method in ["GET", "POST", "PATCH", "DELETE", "PUT"] {
            let pool = ConnectionPool::default();
            let mut peer = seed_h1(&pool, &epoch).await;
            let read = method == "GET";
            let server = tokio::spawn(async move {
                assert!(receive(&mut peer).await.starts_with(method.as_bytes()));
                if !read {
                    let mut body = [0; 3];
                    peer.read_exact(&mut body).await.unwrap();
                    assert_eq!(&body, b"abc");
                }
                // Drop after accepting the request but before any response.
            });
            let mut attempts = 0;
            let result = pool
                .exchange(
                    key(),
                    &epoch,
                    true,
                    read,
                    |_| {
                        let body = if read {
                            Bytes::new()
                        } else {
                            Bytes::from_static(b"abc")
                        };
                        Ok(http::Request::builder()
                            .method(method)
                            .uri("/")
                            .body(Full::new(body))
                            .unwrap())
                    },
                    || async {
                        attempts += 1;
                        Err(Error::Connection)
                    },
                )
                .await;
            server.await.unwrap();
            assert_eq!(attempts, usize::from(read));
            assert_eq!(
                result.err(),
                Some(if read {
                    Error::Connection
                } else {
                    Error::Network
                })
            );
        }
    }

    #[tokio::test]
    async fn h1_is_leased_until_eof_and_respects_connection_close() {
        use tokio::io::AsyncWriteExt;
        let epoch = CancellationToken::new();
        let pool = ConnectionPool::default();
        let mut peer = seed_h1(&pool, &epoch).await;
        let server = tokio::spawn(async move {
            receive(&mut peer).await;
            peer.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")
                .await
                .unwrap();
            receive(&mut peer).await;
            peer.write_all(
                b"HTTP/1.1 200 OK\r\nConnection: keep-alive, CloSe\r\nContent-Length: 0\r\n\r\n",
            )
            .await
            .unwrap();
        });
        for reusable in [true, false] {
            let (response, task, recycle) = pool
                .exchange(
                    key(),
                    &epoch,
                    true,
                    true,
                    |_| Ok(http::Request::new(Full::new(Bytes::new()))),
                    || async { panic!("cache hit must not poll dial future") },
                )
                .await
                .unwrap();
            assert!(!pool.0.lock().unwrap().h1.contains_key(&key()));
            assert_eq!(recycle.is_some(), reusable);
            let mut stream = super::super::WireResponse {
                status: response.status(),
                headers: response.headers().clone(),
                url: "https://pool.invalid/".parse().unwrap(),
                body: response.into_body(),
                _connection: task,
                recycle,
                budget: super::super::RequestBudget {
                    epoch: epoch.clone(),
                    cancel: CancellationToken::new(),
                    deadline: tokio::time::Instant::now() + Duration::from_secs(2),
                },
            };
            if reusable {
                assert_eq!(stream.next_chunk().await.unwrap().unwrap(), "ok");
                assert!(!pool.0.lock().unwrap().h1.contains_key(&key()));
            }
            assert!(stream.next_chunk().await.unwrap().is_none());
            assert_eq!(pool.0.lock().unwrap().h1.contains_key(&key()), reusable);
        }
        server.await.unwrap();
    }
}
