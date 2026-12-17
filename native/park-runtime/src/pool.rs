use crate::{Error, Invocation};
use std::collections::VecDeque;
use std::sync::{Condvar, LazyLock, Mutex};
use std::time::Duration;

const CAPACITY: usize = 6;
static ENGINES: LazyLock<Admission> = LazyLock::new(Admission::default);

#[derive(Default)]
struct Waiters {
    issued: u64,
    live: usize,
    order: VecDeque<u64>,
}
#[derive(Default)]
struct Admission {
    queue: Mutex<Waiters>,
    changed: Condvar,
}

impl Admission {
    fn enter(&self, call: &Invocation) -> Result<(), Error> {
        call.check()?;
        let mut queue = self.queue.lock().map_err(|_| Error::Storage)?;
        let id = queue.issued;
        queue.issued = id.wrapping_add(1);
        queue.order.push_back(id);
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
