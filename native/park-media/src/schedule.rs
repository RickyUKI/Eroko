//! A single admission point for downloads, prefetch and on-screen images.
//! No file operations, callbacks or thread creation while holding the dispatcher lock.
use crate::{Error, ImageAsset};
use std::collections::{BTreeMap, HashMap, VecDeque};
use std::sync::{Arc, Condvar, Mutex};
use std::time::Duration;
use tokio_util::sync::CancellationToken;

#[derive(Clone, Hash, PartialEq, Eq)]
pub struct ImageKey {
    pub source: String,
    pub identity: String,
    pub strips: u32,
    pub crop: bool,
}

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum Priority {
    Visible,
    Preload,
    Background,
}

#[derive(Clone)]
pub struct Route {
    pub host: String,
    pub browser_session: Option<String>,
}

type Output = Result<Arc<ImageAsset>, Error>;
type Action = Box<dyn FnOnce(&CancellationToken) -> Result<ImageAsset, Error> + Send>;
const CACHE_ITEMS: usize = 64;
const CACHE_BYTES: u64 = 96 * 1024 * 1024;
const LANES: usize = 3;

#[derive(Default)]
struct Completion {
    result: Mutex<Option<Output>>,
    ready: Condvar,
}
impl Completion {
    fn publish(&self, value: Output) {
        *self.result.lock().unwrap_or_else(|e| e.into_inner()) = Some(value);
        self.ready.notify_all();
    }
}

struct Demand {
    id: u64,
    listeners: [usize; LANES],
    route: Route,
    token: CancellationToken,
    action: Option<Action>,
    signal: Arc<Completion>,
}
impl Demand {
    fn lane(&self) -> Option<usize> {
        self.listeners.iter().position(|&n| n != 0)
    }
}

// The running operation holds its own reservation even if the last listener
// cancels. A new request for the same key always receives a new completion.
struct Reservation {
    key: ImageKey,
    route: Route,
    token: CancellationToken,
    signal: Arc<Completion>,
}

#[derive(Default)]
struct Limits {
    per_host: usize,
    running: usize,
    web: usize,
    hosts: HashMap<String, usize>,
    sessions: HashMap<String, usize>,
}
impl Limits {
    fn permits(&self, route: &Route) -> bool {
        self.hosts.get(&route.host).copied().unwrap_or(0) < self.per_host
            && route
                .browser_session
                .as_ref()
                .is_none_or(|id| self.web < 4 && self.sessions.get(id).copied().unwrap_or(0) < 2)
    }
    fn acquire(&mut self, route: &Route) {
        self.running += 1;
        *self.hosts.entry(route.host.clone()).or_default() += 1;
        if let Some(session) = &route.browser_session {
            self.web += 1;
            *self.sessions.entry(session.clone()).or_default() += 1;
        }
    }
    fn release(&mut self, route: &Route) {
        fn decrement(counts: &mut HashMap<String, usize>, name: &str) {
            if let Some(count) = counts.get_mut(name) {
                *count -= 1;
                if *count == 0 {
                    counts.remove(name);
                }
            }
        }
        self.running -= 1;
        decrement(&mut self.hosts, &route.host);
        if let Some(session) = &route.browser_session {
            self.web -= 1;
            decrement(&mut self.sessions, session);
        }
    }
}

#[derive(Default)]
struct Recent {
    files: HashMap<ImageKey, Arc<ImageAsset>>,
    recency: VecDeque<ImageKey>,
    bytes: u64,
}
impl Recent {
    fn touch(&mut self, key: &ImageKey) -> Option<Arc<ImageAsset>> {
        let file = self.files.get(key)?.clone();
        self.recency.retain(|k| k != key);
        self.recency.push_back(key.clone());
        Some(file)
    }
    fn remove(&mut self, key: &ImageKey) -> Option<Arc<ImageAsset>> {
        let file = self.files.remove(key)?;
        self.bytes -= file.temporary_bytes();
        self.recency.retain(|k| k != key);
        Some(file)
    }
    fn keep(&mut self, key: ImageKey, asset: Arc<ImageAsset>) -> Vec<Arc<ImageAsset>> {
        let mut retired = Vec::new();
        if asset.temporary_bytes() > CACHE_BYTES {
            return retired;
        }
        if let Some(old) = self.remove(&key) {
            retired.push(old);
        }
        self.bytes += asset.temporary_bytes();
        self.recency.push_back(key.clone());
        self.files.insert(key, asset);
        while self.files.len() > CACHE_ITEMS || self.bytes > CACHE_BYTES {
            let Some(oldest) = self.recency.pop_front() else {
                break;
            };
            if let Some(removed) = self.files.remove(&oldest) {
                self.bytes = self.bytes.saturating_sub(removed.temporary_bytes());
                retired.push(removed);
            }
        }
        retired
    }
}

#[derive(Default)]
struct Dispatcher {
    next: u64,
    served: u8,
    limits: Limits,
    cache: Recent,
    pending: [BTreeMap<u64, ImageKey>; LANES],
    requests: HashMap<ImageKey, Demand>,
}

impl Dispatcher {
    fn candidate(&self) -> Option<(usize, u64)> {
        let eligible = self.pending.iter().enumerate().filter_map(|(lane, jobs)| {
            jobs.iter()
                .find(|(_, key)| self.limits.permits(&self.requests[*key].route))
                .map(|(&id, _)| (lane, id))
        });
        // Every ninth dispatch prefers the oldest eligible request, regardless of lane.
        if self.served == 8 {
            eligible.min_by_key(|&(_, id)| id)
        } else {
            eligible.into_iter().next()
        }
    }

    fn reserve(&mut self, max: usize) -> Option<(Reservation, Action)> {
        if self.limits.running >= max {
            return None;
        }
        let (lane, id) = self.candidate()?;
        let key = self.pending[lane].remove(&id)?;
        let job = self.requests.get_mut(&key)?;
        let action = job.action.take()?;
        self.served = (self.served + 1) % 9;
        self.limits.acquire(&job.route);
        Some((
            Reservation {
                key,
                route: job.route.clone(),
                token: job.token.clone(),
                signal: job.signal.clone(),
            },
            action,
        ))
    }

    fn subscribe(
        &mut self,
        key: &ImageKey,
        lane: usize,
        route: Route,
        action: &mut Option<Action>,
    ) -> Arc<Completion> {
        let demand = self.requests.entry(key.clone()).or_insert_with(|| {
            self.next += 1;
            Demand {
                id: self.next,
                listeners: [0; LANES],
                route,
                action: action.take(),
                token: CancellationToken::new(),
                signal: Arc::default(),
            }
        });
        let old = demand.lane();
        demand.listeners[lane] += 1;
        if demand.action.is_some() && old.is_none_or(|n| lane < n) {
            if let Some(was) = old {
                self.pending[was].remove(&demand.id);
            }
            self.pending[lane].insert(demand.id, key.clone());
        }
        demand.signal.clone()
    }

    fn unsubscribe(&mut self, ticket: &ImageTicket) -> Option<Demand> {
        let demand = self.requests.get_mut(&ticket.key)?;
        if !Arc::ptr_eq(&demand.signal, &ticket.signal) {
            return None;
        }
        let old = demand.lane()?;
        demand.listeners[ticket.lane] -= 1;
        let new = demand.lane();
        if demand.action.is_some() && new != Some(old) {
            self.pending[old].remove(&demand.id);
            if let Some(lane) = new {
                self.pending[lane].insert(demand.id, ticket.key.clone());
            }
        }
        if new.is_none() {
            self.requests.remove(&ticket.key)
        } else {
            None
        }
    }
}

pub struct ImagePool {
    max: usize,
    state: Mutex<Dispatcher>,
}
pub struct ImageTicket {
    pool: Arc<ImagePool>,
    key: ImageKey,
    lane: usize,
    signal: Arc<Completion>,
}

impl ImagePool {
    pub fn new(maximum: usize, per_host: usize) -> Arc<Self> {
        let mut state = Dispatcher::default();
        state.limits.per_host = per_host.max(1);
        Arc::new(Self {
            max: maximum.max(1),
            state: Mutex::new(state),
        })
    }
    fn lock_state(&self) -> std::sync::MutexGuard<'_, Dispatcher> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }
    pub fn set_per_host(self: &Arc<Self>, limit: usize) {
        self.lock_state().limits.per_host = limit.max(1);
        self.dispatch();
    }
    pub fn invalidate(&self, key: &ImageKey, asset: &Arc<ImageAsset>) {
        let mut state = self.lock_state();
        if state
            .cache
            .files
            .get(key)
            .is_some_and(|file| Arc::ptr_eq(file, asset))
        {
            state.cache.remove(key);
        }
    }
    pub fn request(
        self: &Arc<Self>,
        key: ImageKey,
        route: Route,
        priority: Priority,
        action: impl FnOnce(&CancellationToken) -> Result<ImageAsset, Error> + Send + 'static,
    ) -> ImageTicket {
        let lane = priority as usize;
        let mut action: Option<Action> = Some(Box::new(action));
        let signal = loop {
            let mut state = self.lock_state();
            let Some(asset) = state.cache.touch(&key) else {
                break state.subscribe(&key, lane, route, &mut action);
            };
            drop(state);
            if asset.file.path().is_file() {
                let signal = Arc::new(Completion::default());
                signal.publish(Ok(asset));
                return ImageTicket {
                    pool: self.clone(),
                    key,
                    lane,
                    signal,
                };
            }
            self.invalidate(&key, &asset);
        };
        self.dispatch();
        ImageTicket {
            pool: self.clone(),
            key,
            lane,
            signal,
        }
    }

    fn dispatch(self: &Arc<Self>) {
        loop {
            let job = self.lock_state().reserve(self.max);
            let Some((reservation, action)) = job else {
                return;
            };
            let pool = self.clone();
            let held = Arc::new(reservation);
            let guard = held.clone();
            if std::thread::Builder::new()
                .name("park.image".into())
                .spawn(move || {
                    let mut ticket = held;
                    let mut run = action;
                    loop {
                        let result = if ticket.token.is_cancelled() {
                            Err(Error::Cancelled)
                        } else {
                            std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                                run(&ticket.token)
                            }))
                            .unwrap_or(Err(Error::InvalidImage))
                            .map(Arc::new)
                        };
                        pool.finish(&ticket, result);
                        let Some((reservation, action)) = pool.lock_state().reserve(pool.max)
                        else {
                            return;
                        };
                        ticket = Arc::new(reservation);
                        run = action;
                    }
                })
                .is_err()
            {
                self.finish(&guard, Err(Error::Unavailable));
            }
        }
    }

    fn finish(&self, ticket: &Reservation, result: Output) {
        let mut state = self.lock_state();
        state.limits.release(&ticket.route);
        let current = state
            .requests
            .get(&ticket.key)
            .is_some_and(|d| Arc::ptr_eq(&d.signal, &ticket.signal));
        let mut retired = Vec::new();
        if current {
            state.requests.remove(&ticket.key);
            if let Ok(asset) = &result {
                retired = state.cache.keep(ticket.key.clone(), asset.clone());
            }
        }
        drop(state);
        ticket.signal.publish(if current {
            result
        } else {
            Err(Error::Cancelled)
        });
        drop(retired);
    }
}

impl ImageTicket {
    pub fn key(&self) -> &ImageKey {
        &self.key
    }
    pub fn wait(&self, cancelled: impl Fn() -> bool) -> Output {
        // Caller cancellation may reenter the image service. Never invoke it while holding a lock.
        loop {
            if cancelled() {
                return Err(Error::Cancelled);
            }
            let guard = self.signal.result.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(result) = guard.as_ref() {
                return result.clone();
            }
            drop(
                self.signal
                    .ready
                    .wait_timeout(guard, Duration::from_millis(12))
                    .unwrap_or_else(|e| e.into_inner()),
            );
        }
    }
}
impl Drop for ImageTicket {
    fn drop(&mut self) {
        let retired = self.pool.lock_state().unsubscribe(self);
        if let Some(demand) = retired {
            demand.token.cancel();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::mpsc::{channel, Sender};

    fn key(id: &str) -> ImageKey {
        ImageKey {
            source: "fixture".into(),
            identity: id.into(),
            strips: 0,
            crop: false,
        }
    }
    fn route(host: &str) -> Route {
        Route {
            host: host.into(),
            browser_session: None,
        }
    }
    fn trace(
        trace: &Sender<&'static str>,
        label: &'static str,
    ) -> impl FnOnce(&CancellationToken) -> Result<ImageAsset, Error> + Send + 'static {
        let trace = trace.clone();
        move |_| {
            trace.send(label).unwrap();
            Err(Error::Unavailable)
        }
    }
    #[test]
    fn promotion_merges_requests_and_skips_unobserved_work() {
        let pool = ImagePool::new(1, 1);
        let (tx, rx) = channel();
        let (release, start) = channel();
        let blocker = pool.request(key("busy"), route("host"), Priority::Visible, move |_| {
            start.recv_timeout(Duration::from_secs(5)).unwrap();
            Err(Error::Unavailable)
        });
        let first = pool.request(
            key("pre"),
            route("host"),
            Priority::Preload,
            trace(&tx, "pre"),
        );
        let later = pool.request(
            key("cover"),
            route("host"),
            Priority::Background,
            trace(&tx, "cover"),
        );
        let visible = pool.request(
            key("cover"),
            route("host"),
            Priority::Visible,
            trace(&tx, "duplicate"),
        );
        drop(pool.request(
            key("gone"),
            route("host"),
            Priority::Visible,
            trace(&tx, "gone"),
        ));
        drop(later);
        release.send(()).unwrap();
        for ticket in [&blocker, &first, &visible] {
            assert!(matches!(ticket.wait(|| false), Err(Error::Unavailable)));
        }
        assert_eq!(rx.try_iter().collect::<Vec<_>>(), vec!["cover", "pre"]);
    }

    #[test]
    fn cancelled_generation_cannot_satisfy_replacement() {
        let pool = ImagePool::new(2, 1);
        let (tx, rx) = channel();
        let (start, started) = channel();
        let (gate, wait) = channel();
        let busy = pool.request(key("retry"), route("a"), Priority::Visible, move |token| {
            start.send(()).unwrap();
            wait.recv_timeout(Duration::from_secs(4)).unwrap();
            assert!(token.is_cancelled());
            Err(Error::Cancelled)
        });
        started.recv_timeout(Duration::from_secs(4)).unwrap();
        drop(busy);
        let retry = pool.request(
            key("retry"),
            route("a"),
            Priority::Visible,
            trace(&tx, "retry"),
        );
        let other = pool.request(
            key("other"),
            route("b"),
            Priority::Background,
            trace(&tx, "other"),
        );
        assert_eq!(rx.recv_timeout(Duration::from_secs(4)).unwrap(), "other");
        gate.send(()).unwrap();
        assert!(matches!(retry.wait(|| false), Err(Error::Unavailable)));
        assert_eq!(rx.recv_timeout(Duration::from_secs(4)).unwrap(), "retry");
        drop(other);
    }

    #[test]
    fn web_and_host_budgets_do_not_leak() {
        let mut limits = Limits {
            per_host: 4,
            ..Default::default()
        };
        let a = Route {
            host: "a".into(),
            browser_session: Some("s".into()),
        };
        let b = Route {
            host: "b".into(),
            browser_session: Some("t".into()),
        };
        let c = Route {
            host: "c".into(),
            browser_session: Some("u".into()),
        };
        for r in [&a, &a, &b, &b] {
            assert!(limits.permits(r));
            limits.acquire(r);
        }
        assert!(!limits.permits(&c));
        assert!(limits.permits(&route("c")));
        limits.release(&b);
        assert!(!limits.permits(&a));
        assert!(limits.permits(&c));
        for r in [&a, &b, &a] {
            limits.release(r);
        }
        assert!(limits.hosts.is_empty() && limits.sessions.is_empty() && limits.running == 0);
    }
}
