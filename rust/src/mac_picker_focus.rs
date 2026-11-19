//! Prepare the originating Mac's destination client without navigating the app.
use super::{
    automate_session_until, bundled_picker, connection::socket_identity, request, AppAction,
    LocalApp, RemoteSessionInfo,
};
use crate::rex::{self, RexContext};
use serde_json::{json, Value};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{mpsc, Arc};
use std::thread::{self, JoinHandle};
use std::time::Duration;

#[derive(Clone, Eq, PartialEq)]
pub(super) struct ClientLookup {
    pub app: LocalApp,
    pub host: String,
    pub session: String,
    pub local_client: String,
    pub host_id: String,
    pub local_server: String,
}

impl ClientLookup {
    pub fn new(app: &LocalApp, session: &RemoteSessionInfo, context: &RexContext) -> Self {
        Self {
            app: app.clone(),
            host: session.host.clone(),
            session: session.session_id.clone(),
            local_client: context.client_id.clone(),
            host_id: session.host_id.clone(),
            local_server: context
                .server
                .clone()
                .or_else(|| std::env::var("REX_SERVER").ok())
                .unwrap_or_default(),
        }
    }

    pub fn command(&self) -> Result<Value, String> {
        let helper =
            std::env::current_exe().map_err(|e| format!("Cannot locate the picker helper: {e}"))?;
        let helper = helper
            .to_str()
            .ok_or("The picker helper path is not valid UTF-8.")?;
        Ok(json!([
            helper,
            "macos-serve",
            "--identify-remote-client",
            self.app.pid.to_string(),
            self.app.birth,
            self.host,
            self.session,
            self.local_client,
            self.host_id,
            self.local_server
        ]))
    }

    pub fn identify(
        &self,
        background: bool,
        cancelled: impl Fn() -> bool,
    ) -> Result<String, String> {
        self.app.check_process()?;
        static SEQUENCE: AtomicU64 = AtomicU64::new(0);
        let pid = std::process::id();
        let birth =
            crate::worker_identity::get(pid).ok_or("Could not identify this picker request.")?;
        let token = format!("{pid}:{birth}:{}", SEQUENCE.fetch_add(1, Ordering::Relaxed));
        let binary = rex::resolve_binary()?;
        // An unrelated explicit Enter can proceed while a speculative lookup unwinds.
        let action_name = if background {
            "interdimux_macos_prepare_remote_client"
        } else {
            "interdimux_macos_remote_client"
        };
        let exchange = |args: Value| {
            let body = json!({"action":action_name, "args":args}).to_string();
            request(
                &binary,
                (!self.local_server.is_empty()).then_some(self.local_server.as_str()),
                &["api", "call", "client.action", &body],
                Duration::from_secs(if background { 2 } else { 5 }),
                || false,
            )
        };
        if cancelled() {
            return Err("Preparation superseded".into());
        }
        // Let each home-server request finish. Otherwise a late prepare could replace
        // a newer request in the same app's configuration action.
        exchange(
            json!({"phase":"prepare", "token":token, "client_id":self.local_client,
            "host":self.host, "host_id":self.host_id, "session_id":self.session}),
        )?;
        if cancelled() {
            return Err("Preparation superseded".into());
        }
        let action = if background {
            AppAction::PrepareClient
        } else {
            AppAction::IdentifyClient
        };
        automate_session_until(&self.app, &self.host, &self.session, action, &cancelled)?;
        if cancelled() {
            return Err("Preparation superseded".into());
        }
        let response =
            exchange(json!({"phase":"take", "token":token, "client_id":self.local_client}))?;
        response["result"]["client_id"]
            .as_str()
            .filter(|id| {
                id.strip_prefix("client:")
                    .is_some_and(|suffix| !suffix.is_empty())
            })
            .map(str::to_owned)
            .ok_or_else(|| {
                "The originating Rex app did not identify its connection to the selected session."
                    .into()
            })
    }
}

struct Request {
    lookup: ClientLookup,
    cancelled: Arc<AtomicBool>,
    started: Arc<AtomicBool>,
    reply: mpsc::Sender<Option<String>>,
}

struct Job {
    target_id: String,
    lookup: ClientLookup,
    tunnel: Option<PathBuf>,
    socket: Option<(u64, u64)>,
    cancelled: Arc<AtomicBool>,
    started: Arc<AtomicBool>,
    result: mpsc::Receiver<Option<String>>,
}

impl Job {
    fn matches(&self, lookup: &ClientLookup, session: &RemoteSessionInfo) -> bool {
        !self.cancelled.load(Ordering::Relaxed)
            && self.lookup == *lookup
            && self.tunnel == session.tunnel
            && self.socket == socket_identity(session.tunnel.as_deref())
    }
}

#[derive(Default)]
pub(super) struct FocusPreparation {
    job: Option<Job>,
    worker: Option<(mpsc::Sender<Request>, JoinHandle<()>)>,
}

impl FocusPreparation {
    pub fn invalidate(&mut self) {
        if let Some(job) = self.job.take() {
            job.cancelled.store(true, Ordering::Relaxed);
        }
    }

    pub fn cancel(&mut self, target_id: &str) {
        if self
            .job
            .as_ref()
            .is_some_and(|job| job.target_id == target_id)
        {
            self.invalidate();
        }
    }

    fn worker(&mut self) -> Option<&mpsc::Sender<Request>> {
        if self.worker.is_none() {
            let (send, receive) = mpsc::channel::<Request>();
            let thread = thread::Builder::new()
                .name("imux-rex-focus".into())
                .spawn(move || {
                    for request in receive {
                        if request.cancelled.load(Ordering::Relaxed) {
                            continue;
                        }
                        request.started.store(true, Ordering::Release);
                        let proof = request
                            .lookup
                            .identify(true, || request.cancelled.load(Ordering::Relaxed))
                            .ok();
                        if proof.is_none() {
                            request.cancelled.store(true, Ordering::Relaxed);
                        }
                        let _ = request.reply.send(proof);
                    }
                })
                .ok()?;
            self.worker = Some((send, thread));
        }
        self.worker.as_ref().map(|(send, _)| send)
    }

    pub fn start(&mut self, target_id: &str, lookup: ClientLookup, session: &RemoteSessionInfo) {
        // Standalone JXA automation has no non-prompting permission check.
        if bundled_picker().is_none() {
            return;
        }
        if let Some(job) = self
            .job
            .as_mut()
            .filter(|job| job.matches(&lookup, session))
        {
            job.target_id = target_id.to_owned();
            return;
        }
        self.invalidate();
        let cancelled = Arc::new(AtomicBool::new(false));
        let started = Arc::new(AtomicBool::new(false));
        let (reply, result) = mpsc::channel();
        let request = Request {
            lookup: lookup.clone(),
            cancelled: cancelled.clone(),
            started: started.clone(),
            reply,
        };
        if self
            .worker()
            .is_some_and(|worker| worker.send(request).is_ok())
        {
            self.job = Some(Job {
                target_id: target_id.to_owned(),
                lookup,
                tunnel: session.tunnel.clone(),
                socket: socket_identity(session.tunnel.as_deref()),
                cancelled,
                started,
                result,
            });
        }
    }

    pub fn take(&mut self, lookup: &ClientLookup, session: &RemoteSessionInfo) -> Option<String> {
        let job = self.job.take()?;
        // Enter never queues behind another session's proof. The explicit cold
        // action has its own slot in Rex and can proceed immediately.
        if !job.matches(lookup, session) || !job.started.load(Ordering::Acquire) {
            job.cancelled.store(true, Ordering::Relaxed);
            return None;
        }
        let result = job.result.recv().ok().flatten();
        // The tunnel can be replaced while Enter waits for an in-flight lookup.
        if job.socket != socket_identity(session.tunnel.as_deref()) {
            return None;
        }
        result
    }
}

impl Drop for FocusPreparation {
    fn drop(&mut self) {
        self.invalidate();
        if let Some((sender, thread)) = self.worker.take() {
            drop(sender);
            let _ = thread.join();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn target(session_id: &str) -> (RemoteSessionInfo, ClientLookup) {
        let session = RemoteSessionInfo {
            host: "build".into(),
            host_id: "host:build".into(),
            session_id: session_id.into(),
            label: "Build".into(),
            tunnel: None,
        };
        let lookup = ClientLookup {
            app: LocalApp {
                pid: 1,
                birth: "test".into(),
            },
            host: session.host.clone(),
            session: session.session_id.clone(),
            local_client: "client:mac".into(),
            host_id: session.host_id.clone(),
            local_server: "home".into(),
        };
        (session, lookup)
    }

    fn pending(lookup: &ClientLookup) -> (FocusPreparation, mpsc::Sender<Option<String>>) {
        let (reply, result) = mpsc::channel();
        let job = Job {
            target_id: "pane:highlighted".into(),
            lookup: lookup.clone(),
            tunnel: None,
            socket: None,
            cancelled: Arc::new(AtomicBool::new(false)),
            started: Arc::new(AtomicBool::new(true)),
            result,
        };
        (
            FocusPreparation {
                job: Some(job),
                worker: None,
            },
            reply,
        )
    }

    #[test]
    fn cancel_applies_only_to_the_current_row() {
        let (session, lookup) = target("session:build");
        let (mut preparation, reply) = pending(&lookup);
        preparation.cancel("window:previous");
        reply.send(Some("client:build".into())).unwrap();
        assert_eq!(
            preparation.take(&lookup, &session).as_deref(),
            Some("client:build")
        );

        let (mut preparation, reply) = pending(&lookup);
        let cancelled = preparation.job.as_ref().unwrap().cancelled.clone();
        reply.send(Some("client:build".into())).unwrap();
        preparation.cancel("pane:highlighted");
        assert!(cancelled.load(Ordering::Relaxed));
        assert_eq!(preparation.take(&lookup, &session), None);
    }

    #[test]
    fn enter_on_another_session_returns_before_its_sibling_lookup_finishes() {
        let (_, highlighted) = target("session:highlighted");
        let (session, selected) = target("session:selected");
        let (mut preparation, blocked_reply) = pending(&highlighted);
        let cancelled = preparation.job.as_ref().unwrap().cancelled.clone();
        let (done, result) = mpsc::channel();
        let foreground = thread::spawn(move || {
            let _ = done.send(preparation.take(&selected, &session));
        });
        // The worker's reply stays open and empty until after Enter returns.
        // Close it even on timeout so a regressed foreground can still exit.
        let observed = result.recv_timeout(Duration::from_secs(3));
        drop(blocked_reply);
        foreground.join().unwrap();
        assert_eq!(observed, Ok(None));
        assert!(cancelled.load(Ordering::Relaxed));
    }
}
