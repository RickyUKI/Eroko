use std::sync::{Arc, Mutex};
use tokio::runtime::{Builder, Runtime};

/// Keep connection drivers alive between synchronous worker calls. Only the
/// scheduler is shared: session epochs, credentials and pools stay with their
/// owners. A construction failure leaves the next caller free to retry.
pub fn shared_runtime() -> std::io::Result<Arc<Runtime>> {
    static IO: Mutex<Option<Arc<Runtime>>> = Mutex::new(None);
    let mut slot = IO.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(io) = slot.as_ref() {
        return Ok(io.clone());
    }
    let runtime = Builder::new_multi_thread()
        .worker_threads(2)
        .thread_name("park-io")
        .enable_all()
        .build()?;
    let io = Arc::new(runtime);
    *slot = Some(io.clone());
    Ok(io)
}
