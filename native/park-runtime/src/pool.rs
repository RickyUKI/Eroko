use crate::{Error, Invocation};
use std::collections::VecDeque;
use std::sync::{Arc, Condvar, LazyLock, Mutex, Weak};
use std::time::Duration;

const CAPACITY: usize = 6;
static ENGINES: LazyLock<Admission> = LazyLock::new(Admission::default);

/// Signal an idle worker to stop. Never wait for its thread here: the worker
/// returns its lease only after destroying the entire QuickJS context.
pub(crate) trait IdleEngines: Send + Sync {
    fn retire_one(&self) -> bool;
}

#[derive(Default)]
struct Waiters {
    issued: u64,
    live: usize,
    order: VecDeque<u64>,
    pools: Vec<Weak<dyn IdleEngines>>,
}
#[derive(Default)]
struct Admission {
    queue: Mutex<Waiters>,
    changed: Condvar,
}

impl Admission {
    fn register(&self, pool: Arc<dyn IdleEngines>) {
        let mut queue = self.queue.lock().unwrap_or_else(|e| e.into_inner());
        queue.pools.retain(|p| p.strong_count() != 0);
        queue.pools.push(Arc::downgrade(&pool));
    }

    fn enter(&self, call: &Invocation) -> Result<(), Error> {
        call.check()?;
        let mut queue = self.queue.lock().map_err(|_| Error::Storage)?;
        let id = queue.issued;
        queue.issued = id.wrapping_add(1);
        queue.order.push_back(id);
        let mut retiring = false;
        loop {
            if let Err(error) = call.check() {
                queue.order.retain(|&waiter| waiter != id);
                self.changed.notify_all();
                return Err(error);
            }
            if queue.live < CAPACITY && queue.order.front() == Some(&id) {
                queue.live += 1;
                queue.order.pop_front();
                if queue.live < CAPACITY {
                    self.changed.notify_all();
                }
                return Ok(());
            }
            // Only the first waiter asks for one slot. Recheck on wakeup in
            // case a busy worker became idle without relinquishing its lease.
            if !retiring && queue.live == CAPACITY && queue.order.front() == Some(&id) {
                retiring = queue
                    .pools
                    .iter()
                    .filter_map(Weak::upgrade)
                    .any(|pool| pool.retire_one());
            }
            // Wake promptly for host cancellation as well as the invocation deadline.
            let delay = call.remaining().min(Duration::from_millis(10));
            queue = self
                .changed
                .wait_timeout(queue, delay)
                .map_err(|_| Error::Storage)?
                .0;
        }
    }

    fn leave(&self) {
        let mut queue = self.queue.lock().unwrap_or_else(|e| e.into_inner());
        queue.live -= 1;
        self.changed.notify_all();
    }
}

// A lease owns one isolated JS environment. No context is shared between requests.
pub(crate) struct EngineLease;
impl EngineLease {
    pub(crate) fn register_pool(pool: Arc<dyn IdleEngines>) {
        ENGINES.register(pool);
    }

    pub(crate) fn acquire(call: &Invocation) -> Result<Self, Error> {
        ENGINES.enter(call)?;
        Ok(Self)
    }
}
impl Drop for EngineLease {
    fn drop(&mut self) {
        ENGINES.leave();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn pressure_requests_one_idle_shutdown_and_waits_for_actual_release() {
        struct Idle(std::sync::mpsc::Sender<()>);
        impl IdleEngines for Idle {
            fn retire_one(&self) -> bool {
                self.0.send(()).unwrap();
                true
            }
        }
        let pool = Admission::default();
        let (tx, rx) = std::sync::mpsc::channel();
        let idle = Arc::new(Idle(tx));
        pool.register(idle.clone());
        let call = Invocation::new(Duration::from_secs(3));
        for _ in 0..CAPACITY {
            pool.enter(&call).unwrap();
        }
        assert!(rx.try_recv().is_err());
        std::thread::scope(|scope| {
            let waiter = scope.spawn(|| pool.enter(&call));
            rx.recv_timeout(Duration::from_secs(2)).unwrap();
            assert!(!waiter.is_finished());
            pool.leave();
            waiter.join().unwrap().unwrap();
        });
        assert!(rx.try_recv().is_err());
        assert_eq!(pool.queue.lock().unwrap().live, CAPACITY);
    }

    #[test]
    fn timeout_does_not_block_successor() {
        let pool = Admission::default();
        for _ in 0..CAPACITY {
            pool.enter(&Invocation::new(Duration::from_secs(1)))
                .unwrap();
        }
        assert!(matches!(
            pool.enter(&Invocation::new(Duration::from_millis(15))),
            Err(Error::Timeout)
        ));
        pool.leave();
        pool.enter(&Invocation::new(Duration::from_secs(1)))
            .unwrap();
        let q = pool.queue.lock().unwrap();
        assert!(q.order.is_empty());
        assert_eq!(q.live, CAPACITY);
    }
}
