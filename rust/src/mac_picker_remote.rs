//! Discover and refresh Rex host catalogs independently of the local picker.

use crate::dirs::{bounded_command_output, BoundedCommand};
use crate::rex;
use serde_json::{json, Value};
use std::collections::{BTreeMap, HashMap, HashSet, VecDeque};
use std::path::{Path, PathBuf};
use std::process::{Command, Output};

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, Receiver, Sender, TryRecvError};
use std::sync::{Arc, Mutex, OnceLock};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

#[path = "mac_picker_connection.rs"]
mod connection;
use connection::{socket_identity, EnterConnections, EnterRoute, FocusNotice};
#[path = "mac_picker_focus.rs"]
mod focus;
use focus::{ClientIds, ClientKey, ClientLookup, Exchange, Fallback, Found, Home, Miss, Source};
use crate::rex_local::LocalRex;

const HOST_WORKERS: usize = 4;
const METADATA_BATCH_SIZE: usize = 4;
// Bound both the bootstrap reply and the session IDs passed as a CLI argument.
const LAYOUT_BATCH_SIZE: usize = 32;
const OUTPUT_LIMIT: usize = 4 * 1024 * 1024;
const REFRESH_TIMEOUT: Duration = Duration::from_secs(8);
const ACTIVATE_TIMEOUT: Duration = Duration::from_secs(12);
// The CLI's own per-request limit. A focus commit waits for the Mac app, which
// takes about 5 s to answer for a session it cannot find (M-800).
const CLI_TIMEOUT: &str = "--timeout=5s";
const FOCUS_CLI_TIMEOUT: &str = "--timeout=10s";
// Waiting for a background lookup on behalf of the benchmark.
const CLIENT_WAIT: Duration = Duration::from_secs(8);
const NOTICE_LIMIT: usize = 3;
const NOTICE_LIFETIME: Duration = Duration::from_secs(600);
const TUNNEL_PROBE_TIMEOUT: Duration = Duration::from_secs(2);

const SNAPSHOT: &str = r#"
local status, status_error = rex.call("server.status", {})
if not status then error(status_error, 0) end
local listed, list_error = rex.call("session.list", {})
if not listed then error(list_error, 0) end
return { host_id = status.host_id, sessions = listed.sessions or {} }
"#;
const LAYOUTS: &str = include_str!("rex_remote_layouts.lua");
const METADATA: &str = include_str!("rex_remote_metadata.lua");

// The Rex Mac scripting dictionary exposes each connected host and its
// host-scoped session objects. Always address the exact local app process.
const SHOW_SESSION: &str = include_str!("rex_show_session.js");
const FOCUS_REMOTE: &str = include_str!("rex_focus_remote.lua");

#[derive(Clone, Debug, Eq, PartialEq)]
pub(super) struct RemoteSessionInfo {
    pub host: String,
    pub host_id: String,
    pub session_id: String,
    pub label: String,
    pub tunnel: Option<PathBuf>,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub(super) struct RemoteSession {
    pub info: RemoteSessionInfo,
    pub stale: bool,
    pub windows: Vec<RemoteWindow>,
    pub layout_stale: bool,
}

impl RemoteSessionInfo {
    pub fn row_id(&self) -> String {
        session_row_id(&self.host_id, &self.session_id)
    }

    fn endpoint(&self) -> &str {
        self.tunnel.as_deref().filter(|path| is_ssh_tunnel(path))
            .and_then(Path::to_str).unwrap_or(&self.host)
    }
}

pub(super) fn session_row_id(host_id: &str, session_id: &str) -> String {
    format!("remote:{host_id}:{session_id}")
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub(super) struct RemoteWindow {
    pub window_id: String,
    pub label: String,
    pub active: bool,
    pub panes: Vec<RemotePane>,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub(super) struct RemotePane {
    pub block_id: String,
    pub label: String,
    pub title: String,
    pub cwd: String,
    pub focused: bool,
    pub is_terminal: bool,
    pub runtime: Option<RemotePaneRuntime>,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub(super) struct RemotePaneRuntime {
    pub command: String,
    pub title: String,
    pub cwd: String,
}

// Include the declaration and endpoints in the cache key. An edited label
// must not inherit the old endpoint's rows while the new endpoint is pending.
#[derive(Clone, Debug, Eq, Ord, PartialEq, PartialOrd)]
struct Host {
    label: String,
    id: String,
    host_id: String,
    endpoints: Vec<String>,
}

impl Host {
    fn uses_ssh(&self) -> bool {
        self.endpoints
            .iter()
            .any(|endpoint| endpoint.starts_with("ssh://"))
    }
}

struct HostList {
    hosts: Vec<Host>,
    complete: bool,
}

type RuntimeBySession = BTreeMap<String, BTreeMap<String, RemotePaneRuntime>>;
type Layouts = BTreeMap<String, Vec<RemoteWindow>>;

/// Hints for the next bootstrap, never authoritative. Keep only the first
/// batch. A changed declaration or replaced socket must start cold.
#[derive(Clone)]
struct InventoryHint {
    ids: Vec<String>,
    tunnel: Option<PathBuf>,
    socket: Option<(u64, u64)>,
}

type Hints = BTreeMap<Host, InventoryHint>;

struct Inventory {
    rows: Vec<RemoteSession>,
    layouts: Layouts,
}

#[derive(Debug)]
enum InventoryError {
    Unavailable,
    Changed,
}

enum Update {
    Hosts(HostList),
    Sessions(Host, Option<Vec<RemoteSession>>),
    HostChanged(Host),
    AppSessions(Vec<(Host, Vec<RemoteSession>)>),
    SessionsReady,
    Layouts(LayoutJob, Layouts),
    Metadata(LayoutJob, RuntimeBySession),
    DiscoveryFailed,
}

#[derive(Clone)]
struct LayoutJob {
    host: Host,
    aliases: Vec<Host>,
    host_id: String,
    tunnel: Option<PathBuf>,
}

impl LayoutJob {
    fn endpoint(&self) -> &str {
        self.tunnel
            .as_deref()
            .and_then(Path::to_str)
            .unwrap_or(&self.host.label)
    }

    fn applies_to(&self, session: &RemoteSession) -> bool {
        !session.stale && session.info.host_id == self.host_id && session.info.tunnel == self.tunnel
    }

    /// Deliver independent cache updates for registrations verified by the
    /// same tunnel reply. The common single-registration route moves its data.
    fn publish<T: Clone>(
        &self,
        sender: &Sender<Update>,
        data: T,
        update: fn(LayoutJob, T) -> Update,
    ) -> bool {
        let route = |host: &Host| LayoutJob {
            host: host.clone(),
            aliases: Vec::new(),
            host_id: self.host_id.clone(),
            tunnel: self.tunnel.clone(),
        };
        for alias in &self.aliases {
            if sender.send(update(route(alias), data.clone())).is_err() {
                return false;
            }
        }
        sender.send(update(route(&self.host), data)).is_ok()
    }
}

struct MetadataJob {
    route: LayoutJob,
    panes: Vec<MetadataPane>,
}

struct MetadataPane {
    session_id: String,
    block_id: String,
    focused: bool,
}

struct Worker {
    receiver: Receiver<Update>,
    explicit: bool,
    discovering_sessions: bool,
    answered_before_app: Option<HashSet<String>>,
    native_catalog: Option<NativeCatalog>,
    cancelled: Arc<AtomicBool>,
    thread: JoinHandle<()>,
}

struct NativeCatalog {
    token: u64,
    app: LocalApp,
    declarations: Vec<Host>,
    offered: bool,
}

/// One bound for everything an Enter does, so its keys are swallowed for at most
/// `total` (M-725 owns the request thread's own deadline around it).
#[derive(Clone, Copy, Debug)]
pub(super) struct EnterBudget {
    pub total: Duration,
    /// The perform's 7 s `timeout_ms`, plus the CLI connect, the check and the reply.
    pub commit_min: Duration,
    /// The deadline of one commit.
    pub commit_cap: Duration,
    /// A lookup whose permission is already granted, before a recommit.
    pub retry_extra: Duration,
}

impl Default for EnterBudget {
    fn default() -> Self {
        Self {
            total: Duration::from_secs(25),
            commit_min: Duration::from_secs(9),
            commit_cap: Duration::from_secs(15),
            retry_extra: Duration::from_secs(3),
        }
    }
}

struct Notice {
    text: String,
    at: Instant,
}

/// What happened after an Enter's reply, held for the next open. Shared with
/// the Enter connections, whose focus phase can end after the reply (M-799).
#[derive(Clone, Default)]
pub(super) struct Notices(Arc<Mutex<VecDeque<Notice>>>);

impl Notices {
    pub fn push(&self, text: String) {
        let mut notices = self.0.lock().unwrap();
        notices.push_back(Notice { text, at: Instant::now() });
        while notices.len() > NOTICE_LIMIT {
            notices.pop_front();
        }
    }

    /// Delivered once; a notice older than its lifetime is dropped unseen.
    pub fn take(&self) -> Option<String> {
        let notices: Vec<_> = self.0.lock().unwrap().drain(..)
            .filter(|notice| notice.at.elapsed() < NOTICE_LIFETIME)
            .map(|notice| notice.text)
            .collect();
        (!notices.is_empty()).then(|| notices.join(" · "))
    }
}

#[derive(Default)]
pub(super) struct RemoteCatalog {
    sessions: BTreeMap<Host, Vec<RemoteSession>>,
    hints: Hints,
    worker: Option<Worker>,
    complete_inventory: bool,
    /// One kept connection per remote host, for Enter only (M-798).
    connections: EnterConnections,
    /// The CLI and the app the Enter connections were last kept for.
    enter_owner: Option<(PathBuf, LocalApp)>,
    clients: ClientIds,
    /// Labels available to the app action that opened the picker. CLI opens
    /// and older integrations have no hint; an empty list means no connections.
    app_servers: Option<HashSet<String>>,
    /// The refresh generation in which each host label's inventory last answered.
    confirmed: HashMap<String, u64>,
    refresh_generation: u64,
    notices: Notices,
    enter_budget: EnterBudget,
    tried_app_catalog: bool,
    next_catalog_token: u64,
}

impl RemoteCatalog {
    pub fn refresh(&mut self, local_host_id: Option<String>, app: Option<&LocalApp>, explicit: bool,
                   native_catalog: bool) {
        // Before the early return: every open, a quick reopen included, touches them.
        self.keep_enter_connections(app);
        // Opens from the same connections share work. A deliberate refresh
        // needs a fresh inventory, and repeated refreshes can share it.
        if self.worker.as_ref().is_some_and(|w| !w.cancelled.load(Ordering::Relaxed)
            && (!explicit || (w.explicit && w.discovering_sessions))) {
            return;
        }
        let retiring = self.worker.take().map(|worker| {
            worker.cancelled.store(true, Ordering::Relaxed);
            worker.thread
        });
        let (sender, receiver) = mpsc::channel();
        let hints = self.hints.clone();
        let app_servers = self.app_servers.clone();
        let cancelled = Arc::new(AtomicBool::new(false));
        let worker_cancelled = cancelled.clone();
        let mut cold_app = app.filter(|_| !self.tried_app_catalog && self.sessions.values().all(Vec::is_empty)).cloned();
        let use_app = cold_app.is_some();
        let native_catalog = if native_catalog {
            self.next_catalog_token.checked_add(1).and_then(|token| {
                let app = cold_app.take()?;
                self.next_catalog_token = token;
                Some(NativeCatalog { token, app, declarations: Vec::new(), offered: false })
            })
        } else { None };
        if let Ok(thread) = thread::Builder::new()
            .name("imux-rex-hosts".into())
            .spawn(move || {
                // Only the replacement worker waits for the old children. The
                // picker can render immediately and only reads the new receiver.
                if let Some(thread) = retiring {
                    let _ = thread.join();
                }
                if !worker_cancelled.load(Ordering::Relaxed) {
                    run_refresh(sender, local_host_id.as_deref(), &worker_cancelled, cold_app,
                                app_servers.as_ref(), &hints);
                }
            })
        {
            self.tried_app_catalog |= use_app;
            self.refresh_generation += 1;
            self.worker = Some(Worker {
                receiver,
                explicit,
                answered_before_app: use_app.then(HashSet::new),
                native_catalog,
                discovering_sessions: true,
                cancelled,
                thread,
            });
        }
    }

    /// At every open and refresh with a known app: a connection of another app
    /// process goes, each host with cached rows keeps its own, and one with
    /// live rows starts it.
    fn keep_enter_connections(&mut self, app: Option<&LocalApp>) {
        // Without the app no remote tab can be switched, so there is nothing to keep warm.
        let Some(app) = app else {
            self.enter_owner = None;
            self.connections.retain_routes([]);
            return;
        };
        self.connections.retain_app(app);
        self.enter_owner = rex::resolve_binary().ok().map(|binary| (binary, app.clone()));
        self.ensure_enter_connections();
    }

    fn ensure_enter_connections(&self) {
        if let Some((binary, app)) = &self.enter_owner {
            self.connections.ensure(binary, app, &self.enter_routes());
        }
    }

    /// One route per physical host and endpoint with cached rows; declarations
    /// that share both share it. Only live rows let a connection start: rows
    /// that went stale (a failed inventory) just keep the one the host has. A
    /// host declared over SSH needs the forward the app already holds: without
    /// one, `--server=<label>` would open an SSH connection of its own.
    fn enter_routes(&self) -> Vec<EnterRoute> {
        let mut routes: Vec<EnterRoute> = Vec::new();
        for (host, rows) in &self.sessions {
            // Reserve the bounded pool for routes this Mac can switch to.
            if self.app_servers.as_ref().is_some_and(|names| !names.contains(&host.label)) {
                continue;
            }
            let live = rows.iter().find(|row| !row.stale && !row.info.host_id.is_empty());
            let Some(row) = live.or_else(|| rows.iter().find(|row| !row.info.host_id.is_empty())) else { continue };
            let tunnel = row.info.tunnel.clone().filter(|path| is_ssh_tunnel(path));
            if host.uses_ssh() && tunnel.is_none() {
                continue;
            }
            let endpoint = row.info.endpoint();
            match routes.iter_mut().find(|route| route.host_id == row.info.host_id && route.endpoint == endpoint) {
                Some(route) => {
                    route.hosts.push(host.clone());
                    route.live |= live.is_some();
                }
                None => routes.push(EnterRoute {
                    host_id: row.info.host_id.clone(),
                    endpoint: endpoint.to_owned(),
                    tunnel,
                    hosts: vec![host.clone()],
                    live: live.is_some(),
                }),
            }
        }
        routes
    }

    /// Replace the previous opening's hints, including when a CLI launch omits them.
    pub fn set_app_context(&mut self, app: Option<&LocalApp>, context: &rex::RexContext, servers: Option<&str>) {
        let servers = servers.and_then(|names| serde_json::from_str(names).ok());
        if self.app_servers != servers || self.enter_owner.as_ref().is_some_and(|(_, old)| Some(old) != app) {
            // A disconnect/reconnect can happen while an old inventory is
            // stalled. Don't let it block rediscovery or publish late answers.
            if let Some(worker) = &self.worker {
                worker.cancelled.store(true, Ordering::Relaxed);
            }
            self.tried_app_catalog = false;
        }
        self.app_servers = servers;
        self.clients.retain(app, &context.client_id, &focus::home_server(context), self.app_servers.as_ref());
    }

    /// One background lookup per host whose inventory answered in the current
    /// refresh, unless its id is known or pending. The lookup attaches the origin
    /// session when the picker opened from that host, else the host's most
    /// recently visited session, else its first row. Cached rows alone never
    /// start one, so a host that stopped answering holds no app action.
    pub fn prefill_clients(&mut self, app: &LocalApp, context: &rex::RexContext, origin: Option<&str>,
                           recent: &[&str]) {
        for (host, rows) in &self.sessions {
            if self.confirmed.get(&host.label) != Some(&self.refresh_generation)
                || self.app_servers.as_ref().is_some_and(|names| !names.contains(&host.label))
            {
                continue;
            }
            let live: Vec<_> = rows.iter().filter(|row| !row.stale && !row.info.host_id.is_empty()).collect();
            let Some(&first) = live.first() else { continue };
            let row = |id: &str| live.iter().copied().find(|row| row.info.row_id() == id);
            let chosen = origin.and_then(row).or_else(|| recent.iter().find_map(|id| row(id))).unwrap_or(first);
            let lookup = ClientLookup {
                key: ClientKey::new(app, &chosen.info, context),
                session_id: chosen.info.session_id.clone(),
            };
            self.clients.ensure(lookup, socket_identity(chosen.info.tunnel.as_deref()));
        }
    }

    /// Benchmark hook for `prepare_remote_focus`: ensure this row's host, after
    /// forgetting its id with `fresh`. Without `queue` nothing is started, so the
    /// next Enter runs its own lookup. Returns whether a lookup was queued.
    pub fn ensure_for_row(&mut self, session: &RemoteSessionInfo, app: &LocalApp, context: &rex::RexContext,
                          fresh: bool, queue: bool) -> bool {
        let key = ClientKey::new(app, session, context);
        if fresh {
            self.clients.forget(&key);
        }
        if !queue {
            return false;
        }
        let socket = socket_identity(session.tunnel.as_deref());
        self.clients.ensure(ClientLookup { key, session_id: session.session_id.clone() }, socket)
    }

    /// Benchmark hook: wait for the row host's background lookup.
    pub fn wait_client(&mut self, session: &RemoteSessionInfo, app: &LocalApp, context: &rex::RexContext)
                       -> (&'static str, Option<f64>) {
        self.clients.wait(&ClientKey::new(app, session, context), Instant::now() + CLIENT_WAIT)
    }

    /// At open: whether the resident picker runs this opening's lookups (M-796).
    /// Returns the effective value: only a bundled helper can grant them.
    pub fn set_native_lookup(&mut self, native: bool) -> bool {
        self.clients.set_native(native)
    }

    /// The next background lookup grant for the resident picker, staged over the
    /// resident home connection (M-813), or the CLI when it is unavailable (never
    /// on an `opening` reply, whose own collection spent the connection).
    pub fn next_native_grant(&mut self, local: &LocalRex, context: &rex::RexContext, opening: bool)
                             -> Option<Value> {
        let mut home = |action: &str, args: Value, bound: Duration, fallback: Fallback| {
            focus::home_action(local, context, action, args, bound, fallback)
        };
        self.clients.next_grant(&mut home, opening)
    }

    /// The resident picker's answer to a background grant: `client_state` and `lookup_ms`.
    pub fn native_lookup_done(&mut self, local: &LocalRex, context: &rex::RexContext, token: &str, result: &Value)
                              -> (&'static str, Option<f64>) {
        let mut home = |action: &str, args: Value, bound: Duration, fallback: Fallback| {
            focus::home_action(local, context, action, args, bound, fallback)
        };
        self.clients.native_done(token, result, &mut home)
    }

    fn push_notice(&mut self, text: String) {
        self.notices.push(text);
    }

    /// What happened after an earlier reply, delivered once at the next open.
    pub fn take_notice(&mut self) -> Option<String> {
        self.notices.take()
    }

    pub fn take_catalog_offer(&mut self, app: Option<&LocalApp>) -> Option<Value> {
        let worker = self.worker.as_mut()?;
        let request = worker.native_catalog.as_mut()?;
        let answered = worker.answered_before_app.as_ref()?;
        if request.offered || app != Some(&request.app)
            || !request.declarations.iter().any(|h| !answered.contains(&h.label))
        {
            return None;
        }
        request.offered = true;
        request.app.check_process().ok()?;
        Some(json!({"token":request.token,"pid":request.app.pid,"birth":request.app.birth}))
    }

    pub fn accept_catalog(&mut self, token: u64, records: &Value, app: Option<&LocalApp>,
                          local_host_id: Option<&str>) -> bool {
        let Some(worker) = self.worker.as_mut() else { return false };
        if !worker.native_catalog.as_ref().is_some_and(|request|
            request.offered && request.token == token && app == Some(&request.app)) {
            return false;
        }
        let request = worker.native_catalog.take().unwrap();
        if request.app.check_process().is_err() || !records.is_array() {
            return false;
        }
        self.apply(Update::AppSessions(app_session_rows(&request.declarations, records, local_host_id)))
    }

    pub fn pending(&self) -> bool {
        self.worker.is_some()
    }

    pub fn discovering_sessions(&self) -> bool {
        self.worker.as_ref().is_some_and(|worker| worker.discovering_sessions)
    }

    /// Apply every result that is ready now. SSH is never waited on here.
    pub fn poll(&mut self) -> bool {
        self.clients.drain();
        let mut changed = false;
        while let Some(worker) = &self.worker {
            if worker.cancelled.load(Ordering::Relaxed) {
                // refresh() takes the handle and joins it off the picker thread.
                break;
            }
            match worker.receiver.try_recv() {
                Ok(update) => changed |= self.apply(update),
                Err(TryRecvError::Empty) => break,
                Err(TryRecvError::Disconnected) => {
                    self.worker = None;
                    break;
                }
            }
        }
        changed
    }

    fn apply(&mut self, update: Update) -> bool {
        if let Update::Sessions(host, _) | Update::HostChanged(host) = &update {
            if let Some(answered) = self.worker.as_mut().and_then(|w| w.answered_before_app.as_mut()) {
                answered.insert(host.label.clone());
            }
        }
        match update {
            Update::AppSessions(hosts) => {
                let Some(answered) = self.worker.as_mut().filter(|w| w.discovering_sessions)
                    .and_then(|w| w.answered_before_app.take()) else { return false };
                let mut changed = false;
                for (host, rows) in hosts {
                    if let Some(cached) = self.sessions.get_mut(&host) {
                        if cached.is_empty() && !answered.contains(&host.label) && !rows.is_empty() {
                            *cached = rows;
                            changed = true;
                        }
                    }
                }
                changed
            }
            Update::SessionsReady => {
                if let Some(worker) = &mut self.worker {
                    worker.discovering_sessions = false;
                    worker.native_catalog = None;
                }
                false
            }
            Update::Hosts(list) => {
                if let Some(request) = self.worker.as_mut().and_then(|w| w.native_catalog.as_mut()) {
                    request.declarations = list.hosts.iter().filter(|h| !h.host_id.is_empty()).cloned().collect();
                }
                self.complete_inventory = list.complete;
                let listed: BTreeMap<_, _> = list
                    .hosts
                    .iter()
                    .map(|host| (host.label.as_str(), host))
                    .collect();
                let mut changed = false;
                self.sessions
                    .retain(|host, sessions| match listed.get(host.label.as_str()) {
                        Some(current) if *current == host => true,
                        None if !list.complete => {
                            self.hints.remove(host);
                            changed |= mark_stale(sessions.iter_mut());
                            true
                        }
                        _ => {
                            changed |= !sessions.is_empty();
                            self.clients.forget_host(&host.label);
                            self.hints.remove(host);
                            self.confirmed.remove(&host.label);
                            false
                        }
                    });
                // Retain the registration even for a new, empty, or offline
                // host so its name cannot resolve a same-ID session elsewhere.
                for host in list.hosts {
                    self.sessions.entry(host).or_default();
                }
                // A connection whose declaration is gone or was edited goes.
                self.connections.retain_routes(self.sessions.keys());
                changed
            }
            Update::Sessions(host, Some(sessions)) => {
                if let Some(first) = sessions.first() {
                    if self.sessions.get(&host).and_then(|rows| rows.first()).is_some_and(|old|
                            old.info.host_id != first.info.host_id || old.info.tunnel != first.info.tunnel) {
                        self.clients.forget_host(&host.label);
                    }
                    self.hints.insert(host.clone(), InventoryHint {
                        ids: sessions.iter().take(LAYOUT_BATCH_SIZE).map(|s| s.info.session_id.clone()).collect(),
                        tunnel: first.info.tunnel.clone(),
                        socket: socket_identity(first.info.tunnel.as_deref()),
                    });
                    self.confirmed.insert(host.label.clone(), self.refresh_generation);
                } else {
                    self.forget_route(&host);
                }
                let changed = self.store_sessions(host, sessions);
                // A fresh inventory starts the host's Enter connection on a fresh
                // helper's first open. An empty one frees the slot immediately.
                self.ensure_enter_connections();
                changed
            }
            Update::HostChanged(host) => {
                // This is a positive identity mismatch. Unlike a timeout,
                // neither stale rows nor a live connection are safe to reuse.
                self.complete_inventory = false;
                self.forget_route(&host);
                let changed = self.store_sessions(host, Vec::new());
                self.ensure_enter_connections();
                changed
            }
            Update::Sessions(host, None) => {
                self.complete_inventory = false;
                self.hints.remove(&host);
                mark_stale(self.sessions.get_mut(&host).into_iter().flatten())
            }
            Update::Layouts(job, mut layouts) => {
                let mut changed = false;
                for session in self.sessions.get_mut(&job.host).into_iter().flatten() {
                    if !job.applies_to(session) {
                        continue;
                    }
                    if let Some(mut windows) = layouts.remove(&session.info.session_id) {
                        retain_runtime(&session.windows, &mut windows);
                        changed |= session.layout_stale || session.windows != windows;
                        session.windows = windows;
                        session.layout_stale = false;
                    } else if !session.layout_stale && !session.windows.is_empty() {
                        session.layout_stale = true;
                        changed = true;
                    }
                }
                changed
            }
            Update::Metadata(job, mut runtime) => {
                let mut changed = false;
                for session in self.sessions.get_mut(&job.host).into_iter().flatten() {
                    if !job.applies_to(session) {
                        continue;
                    }
                    let Some(mut blocks) = runtime.remove(&session.info.session_id) else {
                        continue;
                    };
                    for pane in session
                        .windows
                        .iter_mut()
                        .flat_map(|window| &mut window.panes)
                        .filter(|pane| pane.is_terminal)
                    {
                        if let Some(details) = blocks.remove(&pane.block_id) {
                            changed |= pane.runtime.as_ref() != Some(&details);
                            pane.runtime = Some(details);
                        }
                    }
                }
                changed
            }
            Update::DiscoveryFailed => {
                self.complete_inventory = false;
                self.hints.clear();
                mark_stale(self.sessions.values_mut().flatten())
            }
        }
    }

    fn forget_route(&mut self, host: &Host) {
        self.clients.forget_host(&host.label);
        self.hints.remove(host);
        self.confirmed.remove(&host.label);
    }

    fn store_sessions(&mut self, host: Host, mut sessions: Vec<RemoteSession>) -> bool {
        let previous = self.sessions.entry(host).or_default();
        if previous.len() == sessions.len() && previous.iter().zip(&sessions)
            .all(|(old, new)| !old.stale && old.info == new.info) {
            return false;
        }
        // Session inventory does not change the cached layout. Move
        // it across a rename, reordering, or reconnection by identity.
        let mut cached: BTreeMap<_, _> = previous.drain(..).map(|old| {
            ((old.info.host_id, old.info.session_id), (old.windows, old.stale, old.layout_stale))
        }).collect();
        for session in &mut sessions {
            if let Some((windows, stale, layout_stale)) =
                cached.remove(&(session.info.host_id.clone(), session.info.session_id.clone())) {
                session.layout_stale = layout_stale || (stale && !windows.is_empty());
                session.windows = windows;
            }
        }
        *previous = sessions;
        true
    }

    pub fn sessions(&self) -> impl Iterator<Item = &RemoteSession> {
        // Multiple CLI labels can return the same physical session. Prefer a
        // label the Mac actually supplied, without hiding CLI-only sessions or
        // letting a cached alias displace a live row.
        let group = |listed| self.sessions.iter().filter(move |(host, _)| {
            self.app_servers.as_ref().is_some_and(|names| names.contains(&host.label)) == listed
        }).flat_map(|(_, rows)| rows);
        let all = group(true).chain(group(false));
        let mut seen = HashSet::new();
        all.clone()
            .filter(|row| !row.stale)
            .chain(all.filter(|row| row.stale))
            .filter(move |row| seen.insert((&row.info.host_id, &row.info.session_id)))
    }

    pub fn origin_session(&self, server: &str, session_id: &str) -> Option<&RemoteSessionInfo> {
        let mut registered = None;
        for (host, sessions) in &self.sessions {
            if server.eq_ignore_ascii_case(&host.label) || server.eq_ignore_ascii_case(&host.host_id)
                || sessions.first().is_some_and(|s| server.eq_ignore_ascii_case(&s.info.host_id))
            {
                registered = Some(sessions.first().map_or(host.host_id.as_str(), |s| s.info.host_id.as_str()));
                if let Some(row) = sessions.iter().find(|s| s.info.session_id == session_id) {
                    return Some(&row.info);
                }
            }
        }
        if let Some(id) = registered {
            // Another declaration of the same Rex host can supply its rows.
            return self.sessions.values().flatten()
                .find(|row| row.info.host_id == id && row.info.session_id == session_id)
                .map(|row| &row.info);
        }
        // An app-private name can be recovered from a globally unique session
        // ID. A partial inventory cannot establish uniqueness.
        if self.discovering_sessions() || !self.complete_inventory {
            return None;
        }
        let mut matches = self.sessions().filter(|row| row.info.session_id == session_id);
        let first = matches.next()?;
        matches.next().is_none().then_some(&first.info)
    }
}

fn retain_runtime(previous: &[RemoteWindow], windows: &mut [RemoteWindow]) {
    let runtime: BTreeMap<_, _> = previous
        .iter()
        .flat_map(|window| &window.panes)
        .filter_map(|pane| Some((pane.block_id.as_str(), pane.runtime.as_ref()?)))
        .collect();
    for pane in windows
        .iter_mut()
        .flat_map(|window| &mut window.panes)
        .filter(|pane| pane.is_terminal)
    {
        pane.runtime = runtime
            .get(pane.block_id.as_str())
            .map(|details| (*details).clone());
    }
}

fn mark_stale<'a>(sessions: impl Iterator<Item = &'a mut RemoteSession>) -> bool {
    let mut changed = false;
    for session in sessions {
        changed |= !session.stale;
        session.stale = true;
    }
    changed
}

impl Drop for RemoteCatalog {
    fn drop(&mut self) {
        if let Some(worker) = self.worker.take() {
            worker.cancelled.store(true, Ordering::Relaxed);
            let _ = worker.thread.join();
        }
    }
}

fn run_refresh(sender: Sender<Update>, local_host_id: Option<&str>, cancelled: &AtomicBool,
               cold_app: Option<LocalApp>, app_servers: Option<&HashSet<String>>, hints: &Hints) {
    let work = rex::resolve_binary().and_then(|binary| {
        let data = request(
            &binary,
            None,
            &["hosts", "list", "--json"],
            REFRESH_TIMEOUT,
            || cancelled.load(Ordering::Relaxed),
        )?;
        host_list(&data, local_host_id).map(|list| (binary, list))
    });
    let Ok((binary, list)) = work else {
        let _ = sender.send(Update::DiscoveryFailed);
        return;
    };
    let mut hosts = list.hosts.clone();
    // First serve the labels the Mac can actually switch to, then known
    // responsive hosts. A few offline registrations needn't occupy every slot.
    hosts.sort_by_key(|host| (
        app_servers.is_some_and(|names| !names.contains(&host.label)),
        !hints.contains_key(host),
    ));
    if sender.send(Update::Hosts(list)).is_err() {
        return;
    }
    let layout_workers = hosts.len().min(HOST_WORKERS);
    let (layout_sender, layout_receiver) = mpsc::channel();
    let layout_receiver = Mutex::new(layout_receiver);
    let (metadata_sender, metadata_receiver) = mpsc::channel();
    let metadata_receiver = Mutex::new(metadata_receiver);
    // The session jobs have their own bounded worker pool. Once one host has
    // published its sessions, its layout can start without delaying the next
    // host's session discovery or waiting for an unrelated SSH connection.
    let sessions_ready = AtomicBool::new(false);
    thread::scope(|scope| {
        if let Some(app) = cold_app.filter(|_| hosts.iter().any(|h| !h.host_id.is_empty())) {
            let declarations = hosts.clone();
            let sender = &sender;
            let ready = &sessions_ready;
            let _ = thread::Builder::new().name("imux-rex-app-sessions".into()).spawn_scoped(scope, move || {
                let stop = || cancelled.load(Ordering::Relaxed) || ready.load(Ordering::Relaxed);
                if let Some(records) = app.cached_sessions(stop) {
                    let _ = sender.send(Update::AppSessions(app_session_rows(&declarations, &records["hosts"], local_host_id)));
                }
            });
        }
        for _ in 0..layout_workers {
            let metadata_sender = metadata_sender.clone();
            let layout_receiver = &layout_receiver;
            let metadata_receiver = &metadata_receiver;
            let binary = &binary;
            let sender = &sender;
            let _ = thread::Builder::new().spawn_scoped(scope, move || loop {
                let next = layout_receiver.lock().unwrap().recv();
                let Ok((job, sessions, available)) = next else { break };
                if cancelled.load(Ordering::Relaxed) {
                    break;
                }
                if let Some(metadata) = collect_layout(binary, sender, job, sessions, available, cancelled) {
                    let _ = metadata_sender.send(metadata);
                }
            });
            let _ = thread::Builder::new().spawn_scoped(scope, move || loop {
                let next = metadata_receiver.lock().unwrap().recv();
                let Ok(job) = next else { break };
                if cancelled.load(Ordering::Relaxed) {
                    break;
                }
                collect_metadata(binary, sender, job, cancelled);
            });
        }
        drop(metadata_sender);
        refresh_sessions(
            &binary,
            hosts,
            local_host_id,
            cancelled,
            hints,
            ssh_tunnels,
            |host, aliases, sessions| {
                if let Some(layout) = publish_sessions(&sender, host, aliases, sessions) {
                    let _ = layout_sender.send(layout);
                }
            },
        );
        sessions_ready.store(true, Ordering::Relaxed);
        let _ = sender.send(Update::SessionsReady);
        drop(layout_sender);
    });
}

fn publish_sessions(
    sender: &Sender<Update>,
    host: Host,
    aliases: Vec<Host>,
    inventory: Result<Inventory, InventoryError>,
) -> Option<(LayoutJob, Vec<String>, Layouts)> {
    let Inventory { rows, layouts } = match inventory {
        Ok(inventory) => inventory,
        Err(error) => {
            let _ = sender.send(match error {
                InventoryError::Changed => Update::HostChanged(host),
                InventoryError::Unavailable => Update::Sessions(host, None),
            });
            return None;
        }
    };
    // Queue each alias's inventory before layout or metadata can arrive.
    for alias in &aliases {
        let mut aliased = rows.clone();
        for row in &mut aliased {
            row.info.host.clone_from(&alias.label);
        }
        sender.send(Update::Sessions(alias.clone(), Some(aliased))).ok()?;
    }
    let layout = rows.first().map(|first| {
        let route = LayoutJob {
            host: host.clone(),
            aliases,
            host_id: first.info.host_id.clone(),
            tunnel: first.info.tunnel.clone(),
        };
        let ids = rows.iter().filter(|row| !layouts.contains_key(&row.info.session_id))
            .map(|row| row.info.session_id.clone()).collect();
        (route, ids, layouts)
    });
    sender.send(Update::Sessions(host, Some(rows))).ok()?;
    layout
}

// Bootstrap always returns identity and the complete session inventory.
// On a repeat visit, ask for the known sessions' views in that same RPC.
// Cold probes and session-only checks attach nothing. The short-lived CLI
// exits before any Enter or metadata work and leaves no subscription.
fn session_inventory(
    binary: &Path,
    endpoint: &str,
    ids: &[String],
    timeout: Duration,
    cancelled: impl Fn() -> bool,
) -> Result<Value, String> {
    let start = Instant::now();
    let args = json!({"event_scope":"session","attach_session_ids":ids}).to_string();
    let result = request(
        binary,
        Some(endpoint),
        &[
            "api",
            "call",
            "session.bootstrap",
            &args,
        ],
        timeout,
        &cancelled,
    );
    let mut bootstrap = match result {
        Ok(value) => value,
        Err(error)
            if error.contains("code=method_not_found")
                || error.contains("unknown field \"attach_session_ids\"")
                // A raw view includes layout geometry. The compact Lua reader
                // can still handle a catalog too large for this optimization.
                || (!ids.is_empty() && error.contains("command output exceeded its limit")) =>
        {
            let remaining = timeout.saturating_sub(start.elapsed());
            if remaining.is_zero() || cancelled() {
                return Err(error);
            }
            return request(
                binary,
                Some(endpoint),
                &["do", "-e", SNAPSHOT],
                remaining,
                cancelled,
            );
        }
        Err(error) => return Err(error),
    };
    let host_id = bootstrap
        .pointer_mut("/server_status/host_id")
        .ok_or("Rex bootstrap omitted its host ID")?
        .take();
    let mut list = bootstrap
        .get_mut("attach_all")
        .ok_or("Rex bootstrap omitted the session list")?
        .take();
    let sessions = list
        .get_mut("sessions")
        .ok_or("Rex bootstrap omitted the session list")?;
    if sessions.is_null() {
        *sessions = Value::Array(Vec::new());
    }
    list["host_id"] = host_id;
    if !ids.is_empty() {
        list["attached_sessions"] = bootstrap["attached_sessions"].take();
    }
    Ok(list)
}

fn refresh_sessions(
    binary: &Path,
    hosts: Vec<Host>,
    local_host_id: Option<&str>,
    cancelled: &AtomicBool,
    hints: &Hints,
    list_tunnels: impl FnOnce() -> Vec<PathBuf>,
    publish: impl Fn(Host, Vec<Host>, Result<Inventory, InventoryError>) + Sync,
) {
    let collect_host = |host: Host| {
        let ids = hints.get(&host).filter(|hint| hint.tunnel.is_none())
            .map_or(&[][..], |hint| hint.ids.as_slice());
        let inventory = session_inventory(binary, &host.label, ids, REFRESH_TIMEOUT, || {
            cancelled.load(Ordering::Relaxed)
        })
        .map_err(|_| InventoryError::Unavailable)
        .and_then(|data| read_inventory(&host, &data, local_host_id, ids));
        publish(host, Vec::new(), inventory);
    };
    let via_tunnel = |host: &Host| host.uses_ssh() && !host.host_id.is_empty();
    let mut sockets = if hosts.iter().any(via_tunnel) {
        list_tunnels()
    } else {
        Vec::new()
    };
    if sockets.is_empty() {
        collect_in_parallel(hosts, HOST_WORKERS, cancelled, collect_host);
        return;
    }
    let (tunneled, direct): (Vec<_>, Vec<_>) = hosts.into_iter().partition(via_tunnel);
    // Probe previously verified forwards first. The same filename can be
    // reused by another SSH process, so both device and inode must still match.
    let known: HashMap<_, _> = tunneled.iter().filter_map(|host| {
        let (host, hint) = hints.get_key_value(host)?;
        let socket = hint.tunnel.as_deref()?;
        (hint.socket.is_some() && socket_identity(Some(socket)) == hint.socket)
            .then_some((socket, (host, hint.ids.as_slice())))
    }).collect();
    sockets.sort_by_key(|socket| !known.contains_key(socket.as_path()));
    // A stale forward can take its entire probe timeout. Hosts which don't
    // need an SSH tunnel should publish while that probe is still running.
    let direct_workers = direct.len().min(HOST_WORKERS / 2);
    let tunnel_workers = HOST_WORKERS - direct_workers;
    thread::scope(|scope| {
        if direct_workers > 0 {
            scope.spawn(|| collect_in_parallel(direct, direct_workers, cancelled, &collect_host));
        }
        let resolved = Mutex::new(HashSet::new());
        let all_resolved = AtomicBool::new(false);
        collect_in_parallel(sockets, tunnel_workers, cancelled, |socket| {
            let stop = || cancelled.load(Ordering::Relaxed) || all_resolved.load(Ordering::Relaxed);
            if stop() {
                return;
            }
            let Some(endpoint) = socket.to_str() else {
                return;
            };
            let hint = known.get(socket.as_path());
            let ids = hint.map_or(&[][..], |(_, ids)| *ids);
            let Ok(data) = session_inventory(binary, endpoint, ids, TUNNEL_PROBE_TIMEOUT, stop) else {
                return;
            };
            let host_id = string(&data["host_id"]);
            if host_id.is_empty() {
                return;
            }
            let mut matching = tunneled.iter().filter(|host| host.host_id == host_id);
            let Some(host) = matching.next() else { return };
            let ids = if hint.is_some_and(|(h, _)| h.host_id == host_id) { ids } else { &[] };
            let Ok(mut inventory) = read_inventory(host, &data, local_host_id, ids) else {
                return;
            };
            for session in &mut inventory.rows {
                session.info.tunnel = Some(socket.clone());
            }
            let mut seen = resolved.lock().unwrap();
            if !seen.insert(host.label.clone()) {
                return;
            }
            // A single verified response satisfies every matching SSH declaration.
            let aliases: Vec<_> = matching.cloned().collect();
            seen.extend(aliases.iter().map(|alias| alias.label.clone()));
            if seen.len() == tunneled.len() {
                all_resolved.store(true, Ordering::Relaxed);
            }
            drop(seen);
            publish(host.clone(), aliases, Ok(inventory));
        });
        let resolved = resolved.into_inner().unwrap();
        let remaining = tunneled
            .into_iter()
            .filter(|host| !resolved.contains(&host.label))
            .collect();
        collect_in_parallel(remaining, tunnel_workers, cancelled, collect_host);
    });
}

/// Always a one-shot read (M-798): a layout read never keeps a connection, so a
/// slow one can never sit ahead of an Enter, and no session subscription
/// outlives it.
fn collect_layout(
    binary: &Path,
    sender: &Sender<Update>,
    job: LayoutJob,
    session_ids: Vec<String>,
    mut layouts: Layouts,
    cancelled: &AtomicBool,
) -> Option<MetadataJob> {
    let deadline = Instant::now() + REFRESH_TIMEOUT;
    for ids in session_ids.chunks(LAYOUT_BATCH_SIZE) {
        let remaining = deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() || cancelled.load(Ordering::Relaxed) {
            break;
        }
        let args = json!({"host_id":job.host_id, "session_ids":ids}).to_string();
        let data = request(
            binary, Some(job.endpoint()), &["do", "-e", LAYOUTS, "--args", &args],
            remaining, || cancelled.load(Ordering::Relaxed),
        );
        let Ok(data) = data else {
            break;
        };
        if data["host_id"] != job.host_id {
            break;
        }
        layouts.extend(read_layouts(&job.host_id, &data).into_iter().filter(|(id, _)| ids.contains(id)));
    }
    let panes = metadata_panes(&layouts);
    if !job.publish(sender, layouts, Update::Layouts) {
        return None;
    }
    (!panes.is_empty()).then_some(MetadataJob { route: job, panes })
}

fn metadata_panes(layouts: &BTreeMap<String, Vec<RemoteWindow>>) -> Vec<MetadataPane> {
    let mut panes = Vec::new();
    for (session_id, windows) in layouts {
        for pane in windows
            .iter()
            .flat_map(|window| &window.panes)
            .filter(|pane| pane.is_terminal)
        {
            panes.push(MetadataPane {
                session_id: session_id.clone(),
                block_id: pane.block_id.clone(),
                focused: pane.focused,
            });
        }
    }
    // Names from focused panes can also name their tabs, so fetch them first.
    panes.sort_by_key(|pane| !pane.focused);
    panes
}

fn collect_metadata(
    binary: &Path,
    sender: &Sender<Update>,
    job: MetadataJob,
    cancelled: &AtomicBool,
) {
    let mut connection: Option<BoundedCommand> = None;
    let stopped = || cancelled.load(Ordering::Relaxed);
    for (i, batch) in job.panes.chunks(METADATA_BATCH_SIZE).enumerate() {
        if stopped() {
            break;
        }
        let panes = Value::Array(batch
            .iter()
            .map(|pane| json!({"session_id": pane.session_id, "block_id": pane.block_id}))
            .collect());
        let deadline = Instant::now() + REFRESH_TIMEOUT;
        let streamed = if let Some(process) = &mut connection {
            let line = format!("{panes}\n");
            process.exchange_line(line.as_bytes(), deadline, stopped)
                .and_then(Result::ok).and_then(|bytes| serde_json::from_slice(&bytes).ok())
        } else if i == 0 && job.panes.len() > METADATA_BATCH_SIZE {
            let args = json!({"host_id": job.route.host_id, "panes": panes, "more": true}).to_string();
            let mut cli = command(binary, Some(job.route.endpoint()));
            cli.args(["do", "-e", METADATA, "--args", &args]);
            let Ok(mut process) = BoundedCommand::interactive(cli, deadline, OUTPUT_LIMIT) else { break };
            let first = process.first_line(stopped).ok()
                .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok());
            if first.as_ref().is_some_and(|r| r["imux_metadata_stream"] == true) {
                connection = Some(process);
            }
            first
        } else {
            None
        };
        // Single batches and older CLIs use a one-shot read. A broken stream
        // can retry this read against a freshly verified host in the same budget.
        let data = streamed.or_else(|| {
            connection = None;
            let remaining = deadline.saturating_duration_since(Instant::now());
            if stopped() || remaining.is_zero() { return None; }
            let args = json!({"host_id": job.route.host_id, "panes": panes}).to_string();
            request(binary, Some(job.route.endpoint()), &["do", "-e", METADATA, "--args", &args],
                    remaining, stopped).ok()
        });
        let Some(data) = data else { break };
        if data["host_id"].as_str() != Some(job.route.host_id.as_str()) {
            break;
        }
        let runtime = read_metadata(batch, &data["metadata"]);
        if !runtime.is_empty() && !job.route.publish(sender, runtime, Update::Metadata) {
            break;
        }
    }
}

fn read_metadata(batch: &[MetadataPane], metadata: &Value) -> RuntimeBySession {
    let mut runtime = RuntimeBySession::new();
    for pane in batch {
        let Some(data) = metadata
            .get(&pane.block_id)
            .filter(|value| value.is_object())
        else {
            continue;
        };
        let (command, cwd) = rex::terminal_process_metadata(data);
        let title = if rex::title_owned_by_foreground(data) {
            string(&data["title"]).trim().to_owned()
        } else {
            String::new()
        };
        runtime.entry(pane.session_id.clone()).or_default().insert(
            pane.block_id.clone(),
            RemotePaneRuntime {
                command,
                title,
                cwd,
            },
        );
    }
    runtime
}

fn collect_in_parallel<T: Send>(
    jobs: Vec<T>,
    max_workers: usize,
    cancelled: &AtomicBool,
    collect: impl Fn(T) + Sync,
) {
    let workers = jobs.len().min(max_workers);
    let jobs = Mutex::new(jobs.into_iter());
    thread::scope(|scope| {
        for _ in 0..workers {
            let _ = thread::Builder::new().spawn_scoped(scope, || {
                while !cancelled.load(Ordering::Relaxed) {
                    let next = jobs.lock().unwrap().next();
                    let Some(job) = next else { break };
                    collect(job);
                }
            });
        }
    });
}

#[cfg(target_os = "macos")]
fn ssh_tunnels() -> Vec<PathBuf> {
    let Some(home) = std::env::var_os("HOME").filter(|home| !home.is_empty()) else {
        return Vec::new();
    };
    let directory = PathBuf::from(home).join("Library/Application Support/rex/ssh");
    std::fs::read_dir(directory)
        .into_iter()
        .flatten()
        .flatten()
        .map(|entry| entry.path())
        .filter(|path| is_ssh_tunnel(path))
        .collect()
}

#[cfg(not(target_os = "macos"))]
fn ssh_tunnels() -> Vec<PathBuf> {
    Vec::new()
}

#[cfg(target_os = "macos")]
fn is_ssh_tunnel(path: &Path) -> bool {
    use std::os::unix::fs::{FileTypeExt, MetadataExt};
    extern "C" {
        fn getuid() -> u32;
    }

    // Rex's private forwarding directory also contains askpass sockets.
    // Accept only its forwarding filenames and user-owned private sockets.
    path.is_absolute()
        && path
            .extension()
            .is_some_and(|extension| extension == "sock")
        && path
            .file_stem()
            .and_then(|stem| stem.to_str())
            .is_some_and(|stem| {
                stem.len() == 16 && stem.bytes().all(|byte| byte.is_ascii_hexdigit())
            })
        && std::fs::symlink_metadata(path).is_ok_and(|metadata| {
            metadata.file_type().is_socket()
                && metadata.uid() == unsafe { getuid() }
                && metadata.mode() & 0o077 == 0
        })
}

#[cfg(not(target_os = "macos"))]
fn is_ssh_tunnel(_: &Path) -> bool {
    false
}

fn string(value: &Value) -> &str {
    value.as_str().unwrap_or("")
}

fn host_list(value: &Value, local_host_id: Option<&str>) -> Result<HostList, String> {
    // Rex can encode an empty list as null. Require an explicit home status
    // before treating that as a successful answer about the last host.
    let entries: &[Value] = match value.get("hosts").unwrap_or(value) {
        Value::Array(entries) => entries,
        Value::Null if value["home"]["reached"].is_boolean() => &[],
        _ => return Err("Rex host list is missing its hosts array".into()),
    };
    // A disconnected home can return cached registrations. They are usable,
    // but their absence doesn't prove that a previously known host was removed.
    let mut complete = value["home"]["reached"] != false;
    let mut labels = HashSet::new();
    let mut hosts = Vec::new();
    for entry in entries {
        let entry = entry.get("host").unwrap_or(entry);
        let label = string(&entry["label"]);
        let host_id = string(&entry["host_id"]);
        if label.is_empty() || !labels.insert(label) {
            complete = false;
            continue;
        }
        if local_host_id == Some(host_id) {
            continue;
        }
        let endpoints = entry["endpoints"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(Value::as_str)
            .chain(entry["endpoint"].as_str())
            .map(str::to_owned)
            .collect();
        hosts.push(Host {
            label: label.to_owned(),
            id: string(&entry["id"]).to_owned(),
            host_id: host_id.to_owned(),
            endpoints,
        });
    }
    Ok(HostList { hosts, complete })
}

// The Mac app exposes session roots immediately. Only use entries that match
// a unique connected registry record and a current, physically identified CLI
// declaration. The normal server inventory still owns removals and layouts.
fn app_session_rows(hosts: &[Host], records: &Value, local_host_id: Option<&str>) -> Vec<(Host, Vec<RemoteSession>)> {
    let mut by_label = BTreeMap::new();
    for row in records.as_array().into_iter().flatten() {
        if let Some(label) = row["label"].as_str() {
            by_label.entry(label).and_modify(|entry| *entry = None).or_insert(Some(row));
        }
    }
    hosts.iter().filter(|host| !host.host_id.is_empty()).filter_map(|host| {
        let record = (*by_label.get(host.label.as_str())?)?;
        let rows = read_sessions(host, record, local_host_id).ok()?;
        (!rows.is_empty()).then(|| (host.clone(), rows))
    }).collect()
}

fn read_sessions(
    host: &Host,
    value: &Value,
    local_host_id: Option<&str>,
) -> Result<Vec<RemoteSession>, InventoryError> {
    let host_id = string(&value["host_id"]);
    if host_id.is_empty() {
        return Err(InventoryError::Unavailable);
    }
    if local_host_id == Some(host_id) {
        return Ok(Vec::new());
    }
    if !host.host_id.is_empty() && host.host_id != host_id {
        return Err(InventoryError::Changed);
    }
    let sessions = match &value["sessions"] {
        Value::Array(sessions) => sessions,
        // Rex serializes an empty table returned by rex do as an object.
        Value::Object(sessions) if sessions.is_empty() => return Ok(Vec::new()),
        _ => return Err(InventoryError::Unavailable),
    };
    // A partial or duplicated response isn't authoritative for removals.
    let mut seen = HashSet::new();
    sessions
        .iter()
        .map(|session| {
            let session_id = string(&session["session_id"]);
            if !session_id.starts_with("session:") || session_id == "session:" || !seen.insert(session_id) {
                return Err(InventoryError::Unavailable);
            }
            let label = string(&session["label"]);
            Ok(RemoteSession {
                info: RemoteSessionInfo {
                    host: host.label.clone(),
                    host_id: host_id.to_owned(),
                    session_id: session_id.to_owned(),
                    label: if label.is_empty() { session_id } else { label }.to_owned(),
                    tunnel: None,
                },
                stale: false,
                windows: Vec::new(),
                layout_stale: false,
            })
        })
        .collect()
}

fn read_inventory(host: &Host, data: &Value, local_host_id: Option<&str>, ids: &[String])
                  -> Result<Inventory, InventoryError> {
    let rows = read_sessions(host, data, local_host_id)?;
    let mut layouts = Layouts::new();
    // Bootstrap skips unknown IDs. Never resurrect a closed session from a
    // view or accept a view addressed to a different session.
    if !ids.is_empty() {
        for attached in data["attached_sessions"].as_array().into_iter().flatten() {
            let id = string(&attached["session"]["session_id"]);
            let view = &attached["view"];
            if view["session_id"] != id || !ids.iter().any(|known| known == id)
                || !rows.iter().any(|row| row.info.session_id == id) {
                continue;
            }
            if let Some(windows) = read_session_layout(&view["windows"], Some(view)) {
                layouts.insert(id.to_owned(), windows);
            }
        }
    }
    Ok(Inventory { rows, layouts })
}

fn read_layouts(host_id: &str, data: &Value) -> Layouts {
    if data["host_id"].as_str() != Some(host_id) {
        return BTreeMap::new();
    }
    data["layouts"]
        .as_object()
        .into_iter()
        .flatten()
        .filter_map(|(session, windows)| Some((session.clone(), read_session_layout(windows, None)?)))
        .collect()
}

fn layout_array(value: &Value) -> Option<&[Value]> {
    match value {
        Value::Array(values) => Some(values),
        // An empty Lua table appears as an object in the CLI response.
        Value::Object(values) if values.is_empty() => Some(&[]),
        _ => None,
    }
}

// A bootstrap view nests blocks in layers. The compact Lua reader already
// flattens those layers and verifies possible picker blocks. A malformed
// view or possible picker falls through to that reader for just this session.
fn read_session_layout<'a>(windows: &'a Value, view: Option<&Value>) -> Option<Vec<RemoteWindow>> {
    let mut window_ids = HashSet::new();
    let mut block_ids = HashSet::new();
    layout_array(windows)?
        .iter()
        .map(|window| {
            let window_id = string(&window["window_id"]);
            if !window_id.starts_with("window:") || !window_ids.insert(window_id) {
                return None;
            }
            let label = string(&window["label"]).to_owned();
            let mut panes = Vec::new();
            let mut add = |pane: &'a Value| {
                let block_id = string(&pane["block_id"]);
                if !block_id.starts_with("block:") || !block_ids.insert(block_id) {
                    return None;
                }
                let label = string(&pane["label"]);
                let terminal = if view.is_some() {
                    pane["creator_name"] == "com.superlogical.terminal"
                } else {
                    pane["terminal"] == true
                };
                if view.is_some() && terminal && label == "interdimux" {
                    return None;
                }
                panes.push(RemotePane {
                    block_id: block_id.into(),
                    label: label.into(),
                    title: string(&pane["title"]).into(),
                    cwd: string(&pane["cwd"]).into(),
                    focused: if view.is_some() { window["focused_block_id"] == block_id } else { pane["focused"] == true },
                    is_terminal: terminal,
                    runtime: None,
                });
                Some(())
            };
            if view.is_some() {
                for layer in window["layers"].as_array()? {
                    for pane in layer["blocks"].as_array()? {
                        add(pane)?;
                    }
                }
            } else {
                for pane in layout_array(&window["panes"])? {
                    add(pane)?;
                }
            }
            if !panes.iter().any(|pane| pane.focused) {
                if let Some(first) = panes.first_mut() {
                    first.focused = true;
                }
            }
            Some(RemoteWindow {
                window_id: window_id.into(),
                label,
                active: view.map_or_else(|| window["active"] == true, |view| view["active_window_id"] == window_id),
                panes,
            })
        })
        .collect()
}

#[derive(Clone, Debug, Hash, PartialEq, Eq)]
pub(super) struct LocalApp {
    pid: u32,
    birth: String,
}

impl LocalApp {
    pub fn from_client(client: &Value) -> Option<Self> {
        let pid = u32::try_from(client["principal"]["pid"].as_u64()?).ok()?;
        Some(Self {
            pid,
            birth: crate::worker_identity::get(pid)?,
        })
    }

    fn cached_sessions(&self, cancelled: impl Fn() -> bool) -> Option<Value> {
        let mut command = Command::new(bundled_picker()?);
        self.check_process().ok()?;
        command.arg("--remote-session-catalog").arg(self.pid.to_string()).arg(&self.birth);
        let output = bounded_command_output(command, Duration::from_secs(2), OUTPUT_LIMIT, cancelled).ok()?;
        if !output.status.success() { return None; }
        serde_json::from_slice(&output.stdout).ok()
    }

    fn check_process(&self) -> Result<(), String> {
        if crate::worker_identity::get(self.pid).as_ref() != Some(&self.birth) {
            return Err("The original Rex app closed. Reopen the picker from the intended app.".into());
        }
        Ok(())
    }

    pub fn reveal_request(&self, id: u64, session: &RemoteSessionInfo) -> Result<Value, String> {
        self.check_process()?;
        Ok(json!({"id":id, "type":"reveal_remote", "pid":self.pid, "birth":self.birth,
            "host":session.host, "host_id":session.host_id, "session_id":session.session_id}))
    }
}

pub(super) fn reveal_after_remote_check(session: &RemoteSessionInfo, app: &LocalApp) -> Result<(), String> {
    let binary = rex::resolve_binary()?;
    let inventory = session_inventory(&binary, session.endpoint(), &[], REFRESH_TIMEOUT, || false)
        .map_err(|error| format!("{}: {error}", session.host))?;
    if inventory["host_id"] != session.host_id {
        return Err("The Rex host changed. Refresh the picker before switching.".into());
    }
    if !inventory["sessions"].as_array().is_some_and(|sessions| {
        sessions.iter().any(|entry| entry["session_id"] == session.session_id)
    }) {
        return Err("The selected Rex session no longer exists. Refresh the picker.".into());
    }
    automate_session(app, &session.host, &session.session_id, AppAction::Show).map(|_| ())
}

/// An activation that did not switch, or may have. `outcome` is `none` (nothing
/// changed in the app) or `unknown` (the Mac may have switched); it is absent
/// for session rows, whose Show path keeps its own rules.
#[derive(Debug)]
pub(super) struct ActivationFailure {
    pub message: String,
    pub outcome: Option<&'static str>,
}

impl ActivationFailure {
    fn plain(message: String) -> Self {
        Self { message, outcome: None }
    }

    fn none(message: String) -> Self {
        Self { message, outcome: Some("none") }
    }

    fn unknown(message: String) -> Self {
        let stop = if message.ends_with(['.', '!', '?']) { "" } else { "." };
        Self { message: format!("{message}{stop} The switch may still happen."), outcome: Some("unknown") }
    }

    pub fn reply(&self, id: u64) -> Value {
        let mut reply = json!({"id":id, "type":"error", "message":self.message});
        if let Some(outcome) = self.outcome {
            reply["outcome"] = json!(outcome);
        }
        reply
    }
}

/// The one-shot commit: the focus body as a function, called with `--args`.
fn one_shot_focus() -> &'static str {
    static SCRIPT: OnceLock<String> = OnceLock::new();
    SCRIPT.get_or_init(|| format!("local function focus(target, conn)\n{FOCUS_REMOTE}\nend\nreturn focus(rex.args, nil)\n"))
}

/// The SSH forward was replaced while the picker identified this Mac's
/// connection, so the id it proved belongs to the app's previous connection.
const FORWARD_REPLACED: &str = "The connection to this host changed while the switch started. Press Enter again.";

/// The previous Enter's focus phase held the host's Enter connection until too
/// little of this Enter was left. Nothing was sent.
const STILL_FOCUSING: &str = "Rex was still finishing the previous switch to this host. Press Enter again.";

/// A commit's reply, read the same way from the Enter connection and the one-shot CLI.
struct Commit {
    reply: Value,
    parked: bool,
}

impl Commit {
    /// The Mac switched: focused, or, on the Enter connection, focusing after this reply.
    fn success(&self) -> bool {
        self.reply["focused"] == true || self.focus_pending()
    }

    /// The early line of a tab or single-pane row (M-799). The connection reads
    /// the final line itself and leaves a failure for the next open.
    fn focus_pending(&self) -> bool {
        self.reply["selected"] == true && self.reply["focus_pending"] == true
    }

    /// For a failure: `none`, `switched`, or `unknown` (also when absent).
    fn outcome(&self) -> &'static str {
        match self.reply["outcome"].as_str() {
            Some("none") => "none",
            Some("switched") => "switched",
            _ => "unknown",
        }
    }

    fn code(&self) -> Option<&str> {
        self.reply["code"].as_str()
    }

    fn stale_client(&self) -> bool {
        self.reply["stale_client"] == true
    }

    fn not_attached(&self) -> bool {
        self.reply["not_attached"] == true
    }

    /// `not_found` from `client.perform`: the id may be stale, and nothing was delivered.
    fn retryable(&self) -> bool {
        self.stale_client() && self.outcome() == "none" && self.code() == Some("not_found")
    }

    /// The only `internal` answer known to leave the Mac where it was (M-800).
    fn session_missing(&self) -> bool {
        self.code() == Some("internal")
            && self.reply["error"].as_str().is_some_and(|error| error.contains("SessionNotFoundOnServerError"))
    }

    fn error(&self) -> &str {
        self.reply["error"].as_str().unwrap_or("Rex did not acknowledge the selected tab or pane.")
    }

    fn failure(&self, host: &str) -> ActivationFailure {
        let message = format!("{host}: {}", self.error());
        if self.outcome() == "none" { ActivationFailure::none(message) } else { ActivationFailure::unknown(message) }
    }
}

/// The Enter connection found its own server link gone (`connection_lost`) and
/// the commit failed before `client.perform`: outcome none with no perform
/// code. Nothing was sent, so the one-shot CLI may serve this Enter (M-716,
/// 2.1(5)). A failed attachment check keeps its own path, the inline lookup.
fn lost_before_dispatch(reply: &Value) -> bool {
    reply["connection_lost"] == true
        && reply["outcome"] == "none"
        && reply["code"].is_null()
        && reply["not_attached"] != true
}

#[derive(Default)]
struct EnterTiming {
    wait: Duration,
    lookup: Duration,
    check_and_perform: Duration,
}

fn millis(duration: Duration) -> f64 {
    (duration.as_secs_f64() * 100_000.0).round() / 100.0
}

/// How an Enter on a remote row ended, or that the resident picker must run
/// its client lookup first (M-796).
pub(super) enum Activation {
    Done(Result<Value, ActivationFailure>),
    /// Reply `identify_remote`; `complete_identify` resumes the Enter.
    Identify(Box<PendingIdentify>),
}

/// `single_pane`: the row is a tab with one pane, activated with that pane's id.
/// With `native` (the resident picker, M-796) a lookup the Enter needs is
/// staged over the resident home connection and run by the picker itself, in
/// two steps; without it, the helper runs it inline, starting processes.
#[allow(clippy::too_many_arguments)]
pub(super) fn activate(
    session: &RemoteSessionInfo,
    window_id: Option<&str>,
    block_id: Option<&str>,
    single_pane: bool,
    label: &str,
    app: Option<&LocalApp>,
    context: &rex::RexContext,
    catalog: &mut RemoteCatalog,
    native: Option<&LocalRex>,
) -> Activation {
    let Some(app) = app else {
        return Activation::Done(Err(ActivationFailure::plain(
            "Reopen the picker from a running local Rex app to switch remote sessions.".into())));
    };
    if block_id.is_some() && window_id.is_none() {
        return Activation::Done(Err(ActivationFailure::plain("A remote Rex pane must identify its tab.".into())));
    }
    let Some(window_id) = window_id else {
        let shown = automate_session(app, &session.host, &session.session_id, AppAction::ShowVerified(&session.host_id))
            .and_then(|reply| match reply {
                AppReply::Done => Ok(()),
                AppReply::NeedsRemoteCheck => reveal_after_remote_check(session, app),
            });
        return Activation::Done(shown.map(|()| json!({})).map_err(ActivationFailure::plain));
    };
    let binary = match rex::resolve_binary() {
        Ok(binary) => binary,
        Err(error) => return Activation::Done(Err(ActivationFailure::none(error))),
    };
    let Some(local) = native else {
        return activate_tab_with(&binary, session, window_id, block_id, single_pane, label, app, context, catalog, None);
    };
    let mut home = |action: &str, args: Value, bound: Duration, fallback: Fallback| {
        focus::home_action(local, context, action, args, bound, fallback)
    };
    activate_tab_with(&binary, session, window_id, block_id, single_pane, label, app, context, catalog, Some(&mut home))
}

/// The second step of a resident picker's lookup (M-796): its Apple Event's
/// `result`, then `take` over the resident home connection, which keeps the
/// proof, and the commit, within the budget the Enter started with. With
/// `row_gone` (the row left or changed since the first step) nothing is
/// committed.
pub(super) fn complete_identify(pending: Box<PendingIdentify>, result: &Value, row_gone: bool,
                                context: &rex::RexContext, catalog: &mut RemoteCatalog, local: &LocalRex)
                                -> Activation {
    let mut home = |action: &str, args: Value, bound: Duration, fallback: Fallback| {
        focus::home_action(local, context, action, args, bound, fallback)
    };
    complete_identify_with(pending, result, row_gone, catalog, &mut home)
}

fn complete_identify_with(pending: Box<PendingIdentify>, result: &Value, row_gone: bool, catalog: &mut RemoteCatalog,
                          home: &mut Home) -> Activation {
    let PendingIdentify { mut enter, purpose, token, staged, socket } = *pending;
    let found = enter.collect(catalog, &token, result, socket, home);
    enter.timing.lookup += staged.elapsed();
    if row_gone {
        let gone = || ActivationFailure::none("The selected target is no longer available; refresh the picker".into());
        return Activation::Done(Err(match purpose {
            // The first `client.perform` was delivered and answered `not_found`:
            // only a fresh proof of another id shows it was stale (R3, 2.1(5)).
            LookupFor::Retry { error } => match found {
                Ok(id) if id != enter.client => gone(),
                _ => ActivationFailure::unknown(format!("{}: {error}", enter.host())),
            },
            // Nothing was sent yet.
            LookupFor::Inline | LookupFor::AttachMiss => gone(),
        }));
    }
    let step = enter.after_lookup(catalog, purpose, found);
    enter.drive(catalog, step, Some(home))
}

/// The process path, as before M-796. Tests drive the commit rules through it.
#[cfg(test)]
#[allow(clippy::too_many_arguments)]
fn activate_tab(
    binary: &Path,
    session: &RemoteSessionInfo,
    window_id: &str,
    block_id: Option<&str>,
    single_pane: bool,
    label: &str,
    app: &LocalApp,
    context: &rex::RexContext,
    catalog: &mut RemoteCatalog,
) -> Result<Value, ActivationFailure> {
    match activate_tab_with(binary, session, window_id, block_id, single_pane, label, app, context, catalog, None) {
        Activation::Done(result) => result,
        Activation::Identify(_) => unreachable!("only the resident picker looks an id up in two steps"),
    }
}

/// Switch the Mac to an exact remote tab or pane, through this Mac's own client
/// on the destination. The id comes from the cache, a running background
/// lookup, or one lookup in this Enter; every successful lookup is kept. A second
/// `client.perform` is sent only when nothing can have been delivered (M-716).
/// On the host's Enter connection (M-798) a tab or single-pane row replies once the Mac switched;
/// focus follows on that connection, and a failure there is a notice.
#[allow(clippy::too_many_arguments)]
fn activate_tab_with(
    binary: &Path,
    session: &RemoteSessionInfo,
    window_id: &str,
    block_id: Option<&str>,
    single_pane: bool,
    label: &str,
    app: &LocalApp,
    context: &rex::RexContext,
    catalog: &mut RemoteCatalog,
    home: Option<&mut Home>,
) -> Activation {
    let mut enter = TabEnter::new(binary, session, window_id, block_id, single_pane, label, app, context,
                               catalog.enter_budget);
    if let Err(error) = app.check_process() {
        return Activation::Done(Err(ActivationFailure::none(error)));
    }
    let socket = socket_identity(session.tunnel.as_deref());
    let found = catalog.clients.get(&enter.key, socket, &session.session_id, enter.lookups_until);
    enter.timing.wait = enter.started.elapsed();
    let step = match found {
        Found::Cache(id) => enter.first_commit(catalog, id, Source::Cache, false),
        Found::Joined(id) => enter.first_commit(catalog, id, Source::Joined, false),
        // The attachment check runs in the commit (R9).
        Found::Miss(Miss::NotAttached(id, source)) => enter.first_commit(catalog, id, source, true),
        Found::Miss(_) => Step::Lookup(LookupFor::Inline),
    };
    enter.drive(catalog, step, home)
}

/// What an Enter needs a lookup for, and what follows it.
enum LookupFor {
    /// No usable id: the first commit follows.
    Inline,
    /// The attachment check failed and nothing was sent: one more commit follows.
    AttachMiss,
    /// `not_found` for a prepared id: only a different id is committed (R3).
    Retry { error: String },
}

enum Step {
    Done(Result<Value, ActivationFailure>),
    Lookup(LookupFor),
}

/// One Enter on a remote tab or pane. It outlives a request only while the
/// resident picker runs its lookup (M-796).
struct TabEnter {
    binary: PathBuf,
    session: RemoteSessionInfo,
    window_id: String,
    block_id: Option<String>,
    single_pane: bool,
    /// The row's name for a notice; Rust keeps it, it never reaches Lua.
    late: String,
    app: LocalApp,
    key: ClientKey,
    lookup: ClientLookup,
    budget: EnterBudget,
    started: Instant,
    end: Instant,
    lookups_until: Instant,
    timing: EnterTiming,
    client: String,
    source: Source,
}

/// A staged lookup: its token, when staging began, and the forward socket then.
type Staged = (String, Instant, Option<(u64, u64)>);

/// An Enter waiting for the resident picker's Apple Event (M-796).
pub(super) struct PendingIdentify {
    enter: TabEnter,
    purpose: LookupFor,
    token: String,
    staged: Instant,
    /// The forward socket when the lookup was staged: the proof belongs to the
    /// app's connection through that forward.
    socket: Option<(u64, u64)>,
}

impl PendingIdentify {
    pub fn token(&self) -> &str {
        &self.token
    }

    pub fn session(&self) -> &RemoteSessionInfo {
        &self.enter.session
    }

    /// The `identify_remote` reply: which app to ask, and how long the Apple
    /// Event may take within this Enter's budget.
    pub fn reply(&self, id: u64) -> Value {
        let left = self.enter.lookups_until.saturating_duration_since(Instant::now()).min(focus::EVENT);
        json!({"id":id, "type":"identify_remote", "token":self.token, "pid":self.enter.app.pid,
               "birth":self.enter.app.birth, "timeout_ms":u64::try_from(left.as_millis()).unwrap_or(u64::MAX)})
    }
}

impl TabEnter {
    #[allow(clippy::too_many_arguments)]
    fn new(binary: &Path, session: &RemoteSessionInfo, window_id: &str, block_id: Option<&str>, single_pane: bool,
           label: &str, app: &LocalApp, context: &rex::RexContext, budget: EnterBudget) -> Self {
        let started = Instant::now();
        let end = started + budget.total;
        let key = ClientKey::new(app, session, context);
        Self {
            binary: binary.to_owned(),
            session: session.clone(),
            window_id: window_id.to_owned(),
            block_id: block_id.map(str::to_owned),
            single_pane,
            late: format!("{label} on {}", session.host),
            app: app.clone(),
            lookup: ClientLookup { key: key.clone(), session_id: session.session_id.clone() },
            key,
            budget,
            started,
            end,
            lookups_until: end.checked_sub(budget.commit_min).unwrap_or(started),
            timing: EnterTiming::default(),
            client: String::new(),
            source: Source::Inline,
        }
    }

    fn host(&self) -> &str {
        &self.session.host
    }

    /// Runs the Enter until it ends, or until the resident picker must run its lookup.
    fn drive(mut self, catalog: &mut RemoteCatalog, mut step: Step, mut home: Option<&mut Home>) -> Activation {
        loop {
            step = match step {
                Step::Done(result) => return Activation::Done(result),
                Step::Lookup(purpose) => match home.as_deref_mut() {
                    Some(home) => match self.stage(home) {
                        Ok((token, staged, socket)) => {
                            return Activation::Identify(Box::new(PendingIdentify {
                                enter: self, purpose, token, staged, socket,
                            }));
                        }
                        Err(error) => self.after_lookup(catalog, purpose, Err(error)),
                    },
                    None => {
                        let found = self.inline(catalog);
                        self.after_lookup(catalog, purpose, found)
                    }
                },
            };
        }
    }

    /// The process path: the helper runs the lookup now, and keeps its id.
    fn inline(&mut self, catalog: &mut RemoteCatalog) -> Result<String, String> {
        let started = Instant::now();
        // The forward as it is now: it can be replaced while Enter joins a job.
        let socket = socket_identity(self.session.tunnel.as_deref());
        let found = catalog.clients.inline(&self.lookup, socket, self.lookups_until);
        self.timing.lookup += started.elapsed();
        found.map_err(|error| format!("{}: {error}", self.host()))
    }

    /// The first step of a resident picker's lookup: stage the explicit action's
    /// request on the home server. The token comes back with the picker's result;
    /// the forward socket as it is now scopes the proof (as `inline` does).
    fn stage(&mut self, home: &mut Home) -> Result<Staged, String> {
        let started = Instant::now();
        let socket = socket_identity(self.session.tunnel.as_deref());
        let left = self.lookups_until.saturating_duration_since(started);
        let staged = if left.is_zero() {
            Err(focus::TOO_SLOW.to_owned())
        } else {
            focus::new_token().and_then(|token| {
                match home(focus::IDENTIFY_ACTION, self.lookup.prepare_args(&token), focus::EXCHANGE.min(left),
                           Fallback::Cli) {
                    Exchange::Done(_) => Ok(token),
                    Exchange::Failed(error) => Err(error),
                    Exchange::Later => Err("The local Rex connection was busy.".into()),
                }
            })
        };
        match staged {
            Ok(token) => Ok((token, started, socket)),
            Err(error) => {
                self.timing.lookup += started.elapsed();
                Err(format!("{}: {error}", self.host()))
            }
        }
    }

    /// The second step: the picker's result, then `take`, which returns the
    /// proof or the action's own failure. Every proven id is kept (R8), under the
    /// forward it was staged through; if that forward was replaced meanwhile,
    /// the app reconnected and the id is dropped (3.1).
    fn collect(&mut self, catalog: &mut RemoteCatalog, token: &str, result: &Value, socket: Option<(u64, u64)>,
               home: &mut Home) -> Result<String, String> {
        let proof = self.app.check_process().and_then(|()| {
            let left = self.lookups_until.saturating_duration_since(Instant::now());
            if left.is_zero() {
                return Err(focus::TOO_SLOW.to_owned());
            }
            let taken = match home(focus::IDENTIFY_ACTION, self.lookup.take_args(token), focus::EXCHANGE.min(left),
                                   Fallback::Cli) {
                Exchange::Done(reply) => Ok(reply),
                Exchange::Failed(error) => Err(error),
                Exchange::Later => Err("The local Rex connection was busy.".to_owned()),
            };
            if result["identified"] == true {
                return taken.and_then(|reply| focus::taken(&reply));
            }
            // A failed Apple Event: the action's own failure says more, when it ran.
            let event = result["error"].as_str().unwrap_or("Rex did not identify the originating app's connection.");
            match taken {
                Ok(reply) if reply["result"]["error"].is_string() => Err(focus::taken(&reply).unwrap_err()),
                _ => Err(event.to_owned()),
            }
        });
        match proof {
            Ok(id) if socket == socket_identity(self.session.tunnel.as_deref()) => {
                catalog.clients.seed(&self.key, socket, &id, &self.session.session_id);
                Ok(id)
            }
            Ok(_) => Err(format!("{}: {FORWARD_REPLACED}", self.host())),
            Err(error) => Err(format!("{}: {error}", self.host())),
        }
    }

    fn commit(&mut self, catalog: &mut RemoteCatalog, check: bool) -> Result<Commit, ActivationFailure> {
        let args = json!({
            "host_id": self.session.host_id,
            "session_id": self.session.session_id,
            "window_id": self.window_id,
            "block_id": self.block_id,
            "single_pane": self.single_pane && self.block_id.is_some(),
            "client_id": self.client,
            "check_attached": check,
        }).to_string();
        catalog.commit_within(&self.binary, &self.session, &self.app, &args, &self.late, self.end, &mut self.timing)
    }

    fn first_commit(&mut self, catalog: &mut RemoteCatalog, client: String, source: Source, check: bool) -> Step {
        self.client = client;
        self.source = source;
        let commit = match self.commit(catalog, check) {
            Ok(commit) => commit,
            Err(failure) => return Step::Done(Err(failure)),
        };
        if commit.not_attached() {
            // Nothing was sent. The lookup attaches the session through the app's own action.
            return Step::Lookup(LookupFor::AttachMiss);
        }
        self.after_commit(catalog, commit, true)
    }

    fn after_commit(&mut self, catalog: &mut RemoteCatalog, commit: Commit, may_retry: bool) -> Step {
        catalog.apply_flags(&self.key, &self.session.session_id, &commit);
        if may_retry && commit.retryable() {
            // The server says no connected client has this id, unless the app itself
            // answered. Only a fresh proof showing another id tells them apart.
            let left = self.end.saturating_duration_since(Instant::now());
            if !self.source.prepared() || left < self.budget.commit_min + self.budget.retry_extra {
                return Step::Done(Err(ActivationFailure::unknown(format!("{}: {}", self.host(), commit.error()))));
            }
            return Step::Lookup(LookupFor::Retry { error: commit.error().to_owned() });
        }
        self.finish(catalog, commit)
    }

    fn after_lookup(&mut self, catalog: &mut RemoteCatalog, purpose: LookupFor, found: Result<String, String>) -> Step {
        match purpose {
            LookupFor::Inline => match found {
                Ok(id) => self.first_commit(catalog, id, Source::Inline, false),
                Err(error) => Step::Done(Err(ActivationFailure::none(error))),
            },
            LookupFor::AttachMiss => match found {
                Ok(id) => {
                    self.client = id;
                    self.source = Source::AttachMiss;
                    match self.commit(catalog, false) {
                        Ok(commit) => self.after_commit(catalog, commit, true),
                        Err(failure) => Step::Done(Err(failure)),
                    }
                }
                Err(error) => Step::Done(Err(ActivationFailure::none(error))),
            },
            LookupFor::Retry { error } => {
                let stale = || ActivationFailure::unknown(format!("{}: {error}", self.session.host));
                let fresh = match found {
                    Ok(fresh) if fresh != self.client => fresh,
                    _ => return Step::Done(Err(stale())),
                };
                if self.end.saturating_duration_since(Instant::now()) < self.budget.commit_min {
                    // The old id is proven stale, so nothing was delivered.
                    return Step::Done(Err(ActivationFailure::none(focus::TOO_SLOW.into())));
                }
                self.client = fresh;
                self.source = Source::Retry;
                match self.commit(catalog, false) {
                    Ok(commit) => self.after_commit(catalog, commit, false),
                    Err(failure) => Step::Done(Err(failure)),
                }
            }
        }
    }

    fn finish(&mut self, catalog: &mut RemoteCatalog, commit: Commit) -> Step {
        if !commit.success() && commit.outcome() != "switched" {
            return Step::Done(Err(commit.failure(self.host())));
        }
        if !commit.success() {
            // The Mac switched; never replay it. Say so when the picker opens next.
            catalog.push_notice(format!("{}: {}", self.late, commit.error()));
        }
        let timing = &self.timing;
        Step::Done(Ok(json!({
            "prepared_client_used": self.source.prepared(),
            "client_source": self.source.name(),
            "served_by_parked_connection": commit.parked,
            "focus_pending": commit.focus_pending(),
            "timing_ms": {
                "wait": millis(timing.wait),
                "lookup": millis(timing.lookup),
                "check_and_perform": millis(timing.check_and_perform),
            },
        })))
    }
}

impl RemoteCatalog {
    /// One commit, on the host's Enter connection when it is ready (or becomes
    /// ready within 1 s), else the one-shot CLI. The one-shot CLI also serves a
    /// commit the connection never wrote, or one that failed there before
    /// dispatch because the connection itself was lost. It never starts with
    /// less than `commit_min` of the Enter left. `late` names the row in a
    /// notice for a focus failure after an early reply.
    #[allow(clippy::too_many_arguments)]
    fn commit_within(&mut self, binary: &Path, session: &RemoteSessionInfo, app: &LocalApp, args: &str, late: &str,
                     end: Instant, timing: &mut EnterTiming) -> Result<Commit, ActivationFailure> {
        let started = Instant::now();
        let budget = self.enter_budget;
        if end.saturating_duration_since(started) < budget.commit_min {
            return Err(ActivationFailure::none(focus::TOO_SLOW.into()));
        }
        let deadline = (started + budget.commit_cap).min(end);
        let endpoint = session.endpoint();
        let notice = FocusNotice { notices: self.notices.clone(), label: late.to_owned() };
        let warm = self.sessions.keys().find(|host| host.label == session.host).and_then(|host| {
            self.connections.activate(binary, host, app, &session.host_id, endpoint, args, deadline,
                                      budget.commit_min, notice)
        }).filter(|reply| !reply.as_ref().is_ok_and(lost_before_dispatch));
        let parked = warm.is_some();
        let reply = match warm {
            Some(reply) => reply,
            None => {
                // Nothing was written, but the commit may have waited behind an
                // earlier Enter's focus phase on that connection, or for it to
                // start: it starts afresh only with `commit_min` of the Enter left.
                let now = Instant::now();
                if end.saturating_duration_since(now) < budget.commit_min {
                    timing.check_and_perform += started.elapsed();
                    return Err(ActivationFailure::none(format!("{}: {STILL_FOCUSING}", session.host)));
                }
                let deadline = (now + budget.commit_cap).min(end);
                request_with(
                    binary, Some(endpoint), &["do", "-e", one_shot_focus(), "--args", args],
                    deadline.saturating_duration_since(now), || false, FOCUS_CLI_TIMEOUT,
                )
            }
        };
        timing.check_and_perform += started.elapsed();
        match reply {
            Ok(reply) if reply.is_object() => Ok(Commit { reply, parked }),
            Ok(_) => Err(ActivationFailure::unknown(format!("{}: Rex returned an invalid switch reply.", session.host))),
            Err(error) => Err(ActivationFailure::unknown(format!("{}: {error}", session.host))),
        }
    }

    fn apply_flags(&mut self, key: &ClientKey, session: &str, commit: &Commit) {
        if commit.reply["attached_checked"] == true || commit.success() || commit.outcome() == "switched" {
            self.clients.mark_attached(key, session);
        }
        if commit.session_missing() {
            // The next Enter to it runs the per-session lookup first.
            self.clients.mark_needs_lookup(key, session);
        }
        if commit.stale_client() {
            self.clients.forget(key);
        }
    }
}

pub(super) fn reveal_from_cli(
    pid: &str,
    birth: &str,
    host: &str,
    session: &str,
) -> Result<(), String> {
    let pid = pid.parse().map_err(|_| "Invalid Rex app process ID")?;
    let app = LocalApp { pid, birth: birth.to_owned() };
    automate_session(&app, host, session, AppAction::Show).map(|_| ())
}

/// Kept for helpers built before M-804: their commit script starts this binary
/// for inline lookups, and `build.sh` replaces the bundle under a running helper.
pub(super) fn identify_client_from_cli(
    pid: &str, birth: &str, host: &str, session: &str, local_client: &str,
    host_id: &str, local_server: &str,
) -> Result<(), String> {
    let pid = pid.parse().map_err(|_| "Invalid Rex app process ID")?;
    let lookup = ClientLookup {
        key: ClientKey {
            app: LocalApp { pid, birth: birth.to_owned() },
            local_client: local_client.to_owned(), local_server: local_server.to_owned(),
            host: host.to_owned(), host_id: host_id.to_owned(), tunnel: None,
        },
        session_id: session.to_owned(),
    };
    let client = lookup.identify(false, Instant::now() + focus::IDENTIFY_BOUND, &|| false)?;
    println!("{}", json!({"client_id": client}));
    Ok(())
}

#[derive(Clone, Copy)]
enum AppAction<'a> {
    Show,
    ShowVerified(&'a str),
    IdentifyClient,
    PrepareClient,
}

enum AppReply {
    Done,
    NeedsRemoteCheck,
}

fn bundled_picker() -> Option<PathBuf> {
    let helper = std::env::current_exe().ok()?;
    let contents = helper.parent()?.parent()?;
    helper.ends_with("Contents/Helpers/imux").then(|| contents.join("MacOS/InterdimuxPicker"))
}

fn automate_session(app: &LocalApp, host: &str, session_id: &str, action: AppAction<'_>) -> Result<AppReply, String> {
    automate_session_until(app, host, session_id, action, None, &|| false)
}

/// `limit` shortens the action's own timeout, never lengthens it.
fn automate_session_until(app: &LocalApp, host: &str, session_id: &str, action: AppAction<'_>,
                          limit: Option<Duration>, cancelled: &dyn Fn() -> bool) -> Result<AppReply, String> {
    let picker = bundled_picker();
    let mut command = if let Some(picker) = &picker {
        let mut command = Command::new(picker);
        let option = match action {
            AppAction::IdentifyClient => "--identify-remote-client",
            AppAction::PrepareClient => "--prepare-remote-client",
            _ => "--show-remote-session",
        };
        command.arg(option).arg(app.pid.to_string()).arg(&app.birth);
        command
    } else {
        // Standalone macos-serve builds have no bundled AppKit executable.
        if matches!(action, AppAction::PrepareClient) { return Err("Background automation requires the native picker.".into()); }
        if matches!(action, AppAction::ShowVerified(_)) {
            return Ok(AppReply::NeedsRemoteCheck);
        }
        let mut command = Command::new("/usr/bin/osascript");
        command.args(["-l", "JavaScript", "-e", SHOW_SESSION, "--"]).arg(app.pid.to_string());
        command
    };
    app.check_process()?;
    command.arg(host).arg(session_id);
    match action {
        AppAction::ShowVerified(id) => { command.arg(id); }
        AppAction::IdentifyClient if picker.is_none() => { command.arg("--identify-client"); }
        _ => {}
    }
    let timeout = if matches!(action, AppAction::PrepareClient) { Duration::from_secs(3) } else { ACTIVATE_TIMEOUT };
    let timeout = limit.map_or(timeout, |limit| limit.min(timeout));
    let output = bounded_command_output(command, timeout, OUTPUT_LIMIT, cancelled)
        .map_err(|error| format!("Cannot reach the originating Rex app: {error}"))?;
    if !output.status.success() {
        return Err(String::from_utf8_lossy(&output.stderr).trim().to_owned());
    }
    let reply: Value = serde_json::from_slice(&output.stdout)
        .map_err(|error| format!("Invalid response from Rex automation: {error}"))?;
    // Only this explicit pre-Show result can start a second attempt. A timeout
    // or an error from Show may mean the app already switched sessions.
    if matches!(action, AppAction::ShowVerified(_)) && reply == json!({"needs_remote_check": true}) {
        return Ok(AppReply::NeedsRemoteCheck);
    }
    let (expected, missing) = match action {
        AppAction::IdentifyClient | AppAction::PrepareClient => ("identified", "Rex did not identify the originating app's connection."),
        _ => ("shown", "Rex did not show the selected session."),
    };
    if reply[expected] != true {
        return Err(reply["error"].as_str().unwrap_or(missing).into());
    }
    Ok(AppReply::Done)
}

fn request(
    binary: &Path,
    host: Option<&str>,
    args: &[&str],
    timeout: Duration,
    cancelled: impl Fn() -> bool,
) -> Result<Value, String> {
    request_with(binary, host, args, timeout, cancelled, CLI_TIMEOUT)
}

fn request_with(
    binary: &Path,
    host: Option<&str>,
    args: &[&str],
    timeout: Duration,
    cancelled: impl Fn() -> bool,
    cli_timeout: &str,
) -> Result<Value, String> {
    let mut command = command_with(binary, host, cli_timeout);
    command.args(args);
    let output = bounded_command_output(command, timeout, OUTPUT_LIMIT, cancelled)
        .map_err(|error| format!("Rex CLI: {error}"))?;
    parse_reply(output)
}

fn command(binary: &Path, host: Option<&str>) -> Command {
    command_with(binary, host, CLI_TIMEOUT)
}

/// Keep the CLI timeout third: test doubles read `--server=` as the fourth argument.
fn command_with(binary: &Path, host: Option<&str>, cli_timeout: &str) -> Command {
    let mut command = Command::new(binary);
    for key in [
        "REX_SESSION",
        "REX_BLOCK",
        "REX_CLIENT",
        "REX_WINDOW",
        "REX_SERVER",
    ] {
        command.env_remove(key);
    }
    command.env("SSH_ASKPASS_REQUIRE", "never");
    command.args(["--autostart=false", "--color=never", cli_timeout]);
    if let Some(host) = host {
        command.arg(format!("--server={host}"));
    }
    command
}

fn parse_reply(output: Output) -> Result<Value, String> {
    if !output.status.success() {
        let detail = String::from_utf8_lossy(&output.stderr);
        return Err(if detail.trim().is_empty() {
            format!("Rex CLI exited with {}", output.status)
        } else {
            detail.trim().to_owned()
        });
    }
    serde_json::from_slice(&output.stdout).map_err(|e| format!("Invalid Rex reply: {e}"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(unix)]
    #[test]
    fn a_warm_bootstrap_refreshes_layouts_and_only_fetches_missing_sessions() {
        use std::fs;
        use std::os::unix::fs::PermissionsExt;

        let root = std::env::temp_dir().join(format!("imux-remote-bootstrap-{}", std::process::id()));
        fs::create_dir(&root).unwrap();
        let cli = root.join("rex");
        fs::write(&cli, r#"#!/bin/sh
root=${0%/*}
case "$7" in
    session.bootstrap) echo "$8" >> "$root/calls"; cat "$root/response" ;;
    *picker_block*) echo "$9" >> "$root/calls"; echo '{"host_id":"remote","layouts":{"session:new":[]}}' ;;
    *) exit 2 ;;
esac
"#).unwrap();
        fs::set_permissions(&cli, fs::Permissions::from_mode(0o700)).unwrap();
        let list = host_list(&json!({"hosts":[{"label":"dev","host_id":"remote"}]}), None).unwrap();
        let hosts = list.hosts.clone();
        let mut catalog = RemoteCatalog::default();
        catalog.apply(Update::Hosts(list));
        let cancelled = AtomicBool::new(false);
        let refresh = |catalog: &mut RemoteCatalog, sessions: Vec<&str>, views: Value| {
            let response = json!({
                "server_status":{"host_id":"remote"},
                "attach_all":{"sessions":sessions.iter().map(|id| json!({"session_id":id})).collect::<Vec<_>>()},
                "attached_sessions":views
            });
            fs::write(root.join("response"), response.to_string()).unwrap();
            let (sender, updates) = mpsc::channel();
            refresh_sessions(&cli, hosts.clone(), None, &cancelled, &catalog.hints, Vec::new,
                |host, aliases, result| {
                    let (job, ids, available) = publish_sessions(&sender, host, aliases, result).unwrap();
                    let _ = collect_layout(&cli, &sender, job, ids, available, &cancelled);
                });
            for update in updates.try_iter() {
                catalog.apply(update);
            }
        };
        let attached = json!({
            "session":{"session_id":"session:a"},
            "view":{"session_id":"session:a","active_window_id":"window:editor","windows":[{
                "window_id":"window:editor","label":"Editor","focused_block_id":"block:two",
                "layers":[
                    {"blocks":[{"block_id":"block:one","label":"first"}]},
                    {"blocks":[{"block_id":"block:two","creator_name":"com.superlogical.terminal"}]}
                ]
            }]}
        });
        refresh(&mut catalog, vec!["session:a", "session:closed"], json!([]));
        refresh(&mut catalog, vec!["session:a"], json!([attached]));
        let rows = &catalog.sessions[&hosts[0]];
        assert_eq!(rows.len(), 1);
        let window = &rows[0].windows[0];
        assert!(window.active && !rows[0].layout_stale);
        assert_eq!(window.label, "Editor");
        assert_eq!(window.panes[0].label, "first");
        assert!(!window.panes[0].is_terminal && !window.panes[0].focused);
        assert!(window.panes[1].is_terminal && window.panes[1].focused);
        refresh(&mut catalog, vec!["session:new", "session:a"], json!([attached]));
        let rows = &catalog.sessions[&hosts[0]];
        assert_eq!(rows[0].info.session_id, "session:new");
        assert_eq!(rows[1].windows[0].label, "Editor");
        // Cold inventory and layout, just one warm bootstrap, then one
        // supplemental read for the newly created session.
        let calls: Vec<Value> = fs::read_to_string(root.join("calls")).unwrap().lines()
            .map(|s| serde_json::from_str(s).unwrap()).collect();
        assert_eq!(calls.len(), 5, "{calls:?}");
        assert_eq!(calls[0]["attach_session_ids"], json!([]));
        assert_eq!(calls[1]["session_ids"], json!(["session:a", "session:closed"]));
        assert_eq!(calls[2]["attach_session_ids"], calls[1]["session_ids"]);
        assert_eq!(calls[3]["attach_session_ids"], json!(["session:a"]));
        assert_eq!(calls[4]["session_ids"], json!(["session:new"]));
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn invalid_bootstrap_views_do_not_replace_layouts_or_revive_closed_sessions() {
        let host = host_list(&json!({"hosts":[{"label":"dev"}]}), None).unwrap().hosts.remove(0);
        let ids = ["session:closed", "session:moved", "session:picker"].map(String::from);
        let data = json!({
            "host_id":"remote",
            "sessions":[{"session_id":"session:moved"},{"session_id":"session:picker"}],
            "attached_sessions":[
                {"session":{"session_id":"session:closed"},"view":{"session_id":"session:closed","windows":[]}},
                {"session":{"session_id":"session:moved"},"view":{"session_id":"session:other","windows":[]}},
                {"session":{"session_id":"session:picker"},"view":{"session_id":"session:picker","windows":[
                    {"window_id":"window:1","layers":[{"blocks":[{"block_id":"block:1",
                        "creator_name":"com.superlogical.terminal","label":"interdimux"}]}]}
                ]}}
            ]
        });
        let result = read_inventory(&host, &data, None, &ids).unwrap();
        assert!(result.layouts.is_empty());
        assert_eq!(result.rows.len(), 2);
        for bad in [json!({"session_id":"session:a"}), json!({"label":"missing ID"})] {
            let malformed = json!({"host_id":"remote","sessions":[{"session_id":"session:a"},bad]});
            assert!(matches!(read_inventory(&host, &malformed, None, &ids), Err(InventoryError::Unavailable)));
        }
    }

    #[cfg(unix)]
    #[test]
    fn metadata_batches_share_one_connection_and_release_it_on_cancellation() {
        use std::fs;
        use std::os::unix::fs::PermissionsExt;

        let root = std::env::temp_dir().join(format!("imux-meta-{}", std::process::id()));
        fs::create_dir(&root).unwrap();
        let cli = root.join("rex");
        fs::write(&cli, r#"#!/bin/sh
root=${0%/*}
mode=${4#--server=}
echo "$$" >> "$root/$mode.pids"
respond() {
    case "$1" in
        *\"block:8\"*) block=8 ;;
        *\"block:4\"*) block=4 ;;
        *\"block:0\"*) block=0 ;;
        *) exit 2 ;;
    esac
    printf '{"host_id":"%s",%s"metadata":{"block:%s":{"child":{"name":"term"}}}}\n' "$2" "$3" "$block"
}
case "$9" in
    *'"more":true'*) ;;
    *) respond "$9" remote ""; exit ;;
esac
if [ "$mode" = legacy ]; then respond "$9" remote ""; exit; fi
respond "$9" remote '"imux_metadata_stream":true,'
while IFS= read -r batch; do
    case "$mode" in
        broken) exit 1 ;;
        changed) respond "$batch" replacement ""; exit ;;
        stalled) echo ready > "$root/stalled"; exec sleep 30 ;;
    esac
    respond "$batch" remote ""
done
"#).unwrap();
        fs::set_permissions(&cli, fs::Permissions::from_mode(0o700)).unwrap();
        let job = |name: &str| MetadataJob {
            route: LayoutJob {
                host: Host { label: name.into(), id: name.into(), host_id: "remote".into(), endpoints: vec![] },
                aliases: Vec::new(), host_id: "remote".into(), tunnel: None,
            },
            panes: (0..9).map(|i| MetadataPane {
                session_id: "session:one".into(), block_id: format!("block:{i}"), focused: false,
            }).collect(),
        };
        for (name, processes, batches) in [("current", 1, 3), ("legacy", 3, 3),
                                            ("broken", 3, 3), ("changed", 1, 1)] {
            let (sender, updates) = mpsc::channel();
            collect_metadata(&cli, &sender, job(name), &AtomicBool::new(false));
            let keys: Vec<_> = updates.try_iter().flat_map(|update| {
                let Update::Metadata(_, rows) = update else { panic!("unexpected update") };
                rows.into_values().flat_map(|panes| panes.into_keys())
            }).collect();
            assert_eq!(keys, ["block:0", "block:4", "block:8"][..batches], "{name}");
            assert_eq!(fs::read_to_string(root.join(format!("{name}.pids"))).unwrap().lines().count(), processes, "{name}");
        }
        let cancelled = AtomicBool::new(false);
        let (sender, updates) = mpsc::channel();
        thread::scope(|scope| {
            let task = scope.spawn(|| collect_metadata(&cli, &sender, job("stalled"), &cancelled));
            let limit = Instant::now() + Duration::from_secs(3);
            while !root.join("stalled").exists() {
                assert!(Instant::now() < limit, "fixture did not enter second read");
                thread::sleep(Duration::from_millis(5));
            }
            assert_eq!(updates.try_iter().count(), 1, "first batch was withheld");
            cancelled.store(true, Ordering::Relaxed);
            let start = Instant::now();
            task.join().unwrap();
            assert!(start.elapsed() < Duration::from_secs(2), "cancel waited for the eight second timeout");
        });
        let pid = fs::read_to_string(root.join("stalled.pids")).unwrap();
        extern "C" { fn kill(pid: i32, signal: i32) -> i32; }
        assert_ne!(unsafe { kill(pid.trim().parse().unwrap(), 0) }, 0, "metadata client survived shutdown");
        fs::remove_dir_all(root).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn shares_enrichment_only_for_aliases_from_one_verified_forward() {
        use std::fs;
        use std::os::unix::fs::PermissionsExt;

        let root = std::env::temp_dir().join(format!("imux-tunnel-review-{}", std::process::id()));
        fs::create_dir(&root).unwrap();
        assert!(Command::new("/usr/bin/mkfifo")
            .arg(root.join("probe-started"))
            .arg(root.join("hold-probe"))
            .status().unwrap().success());
        let rex = root.join("rex");
        fs::write(&rex, r#"#!/bin/sh
[ "$1" = --version ] && exit 0
root=${0%/*}
route=${4#--server=}
case "$route" in
    ready)
        if [ "$7" = session.bootstrap ]; then IFS= read -r started < "$root/probe-started"; fi ;;
    stale-*)
        echo "$$" >> "$root/stalled"
        if [ "$route" = stale-0 ]; then echo started > "$root/probe-started"; fi
        # The fixture never releases this FIFO. The worker must reap the probe.
        IFS= read -r release < "$root/hold-probe"
        exit 1 ;;
    office) ;;
    *) exit 2 ;;
esac
case "$7" in
    session.bootstrap)
        echo "$route inventory" >> "$root/calls"
        echo '{"server_status":{"host_id":"remote"},"attach_all":{"sessions":[{"session_id":"session:1"}]}}' ;;
    *com.superlogical.terminal.title*)
        echo "$route metadata" >> "$root/calls"
        printf '{"host_id":"remote","metadata":{"block:1":{"child":{"name":"%s"}}}}\n' "$route" ;;
    *picker_block*)
        echo "$route layout" >> "$root/calls"
        echo '{"host_id":"remote","layouts":{"session:1":[{"window_id":"window:1","panes":[{"block_id":"block:1","terminal":true}]}]}}' ;;
    *) exit 3 ;;
esac
"#).unwrap();
        fs::set_permissions(&rex, fs::Permissions::from_mode(0o700)).unwrap();
        // Start the new fixture once before exercising the two-second probe deadline.
        assert!(Command::new(&rex).arg("--version").status().unwrap().success());
        let registration = json!({"hosts": [
            {"label":"build", "host_id":"remote", "endpoints":["ssh://build"]},
            {"label":"alias", "host_id":"remote", "endpoints":["ssh://build"]},
            {"label":"office", "host_id":"remote", "endpoints":["tcp://office"]}
        ]});
        let hosts = host_list(&registration, None).unwrap().hosts;
        let (sender, updates) = mpsc::channel();
        let cancelled = AtomicBool::new(false);
        let mut sockets = vec![PathBuf::from("ready")];
        sockets.extend((0..HOST_WORKERS * 2).map(|index| PathBuf::from(format!("stale-{index}"))));
        let (layouts, jobs) = mpsc::channel();
        refresh_sessions(
            &rex,
            hosts.clone(),
            None,
            &cancelled,
            &Hints::new(),
            || sockets,
            |host, aliases, rows| {
                let job = publish_sessions(&sender, host, aliases, rows).unwrap();
                layouts.send(job).unwrap();
            },
        );
        let stalled = fs::read_to_string(root.join("stalled")).unwrap();
        assert!(!stalled.is_empty() && stalled.lines().count() < HOST_WORKERS);
        extern "C" {
            fn kill(pid: i32, signal: i32) -> i32;
        }
        for pid in stalled.lines().map(|pid| pid.parse::<i32>().unwrap()) {
            assert_ne!(unsafe { kill(pid, 0) }, 0, "probe {pid} survived discovery");
        }
        for (job, ids, available) in jobs.try_iter() {
            let meta = collect_layout(&rex, &sender, job, ids, available, &cancelled).unwrap();
            collect_metadata(&rex, &sender, meta, &cancelled);
        }
        let calls = fs::read_to_string(root.join("calls")).unwrap();
        let mut calls: Vec<_> = calls.lines().collect();
        calls.sort();
        assert_eq!(
            calls,
            [
                "office inventory",
                "office layout",
                "office metadata",
                "ready inventory",
                "ready layout",
                "ready metadata"
            ]
        );
        fs::remove_dir_all(root).unwrap();

        let mut catalog = RemoteCatalog::default();
        for update in updates.try_iter() {
            catalog.apply(update);
        }
        let [build, alias, office] = hosts.as_slice() else {
            unreachable!()
        };
        for host in &hosts {
            let row = &catalog.sessions[host][0];
            assert_eq!(row.info.host, host.label);
            let runtime = row.windows[0].panes[0].runtime.as_ref().unwrap();
            assert_eq!(
                runtime.command,
                if host == office { "office" } else { "ready" }
            );
        }

        // A late forward result cannot alter a stale or reconnected declaration.
        let delayed = LayoutJob {
            host: build.clone(),
            aliases: Vec::new(),
            host_id: "remote".into(),
            tunnel: Some(PathBuf::from("ready")),
        };
        let empty = BTreeMap::from([("session:1".into(), Vec::new())]);
        catalog.apply(Update::Sessions(build.clone(), None));
        assert!(!catalog.apply(Update::Layouts(delayed.clone(), empty.clone())));
        assert!(!catalog.sessions[alias][0].stale);
        let mut reconnected = catalog.sessions[build].clone();
        reconnected[0].info.tunnel = Some(PathBuf::from("new-forward"));
        reconnected[0].stale = false;
        catalog.apply(Update::Sessions(build.clone(), Some(reconnected)));
        assert!(!catalog.apply(Update::Layouts(delayed.clone(), empty)));
        let stale_meta = read_metadata(
            &metadata_panes(&BTreeMap::from([(
                "session:1".into(),
                catalog.sessions[build][0].windows.clone(),
            )])),
            &json!({"block:1":{"child":{"name":"late"}}}),
        );
        assert!(!catalog.apply(Update::Metadata(delayed, stale_meta)));
        assert_eq!(
            catalog.sessions[build][0].windows[0].panes[0]
                .runtime
                .as_ref()
                .unwrap()
                .command,
            "ready"
        );
        catalog.apply(Update::Hosts(HostList {
            hosts: vec![alias.clone()],
            complete: true,
        }));
        assert_eq!(catalog.sessions().next().unwrap().info.host, "alias");
        assert!(catalog.sessions[alias][0].windows[0].panes[0]
            .runtime
            .is_some());
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn activation_addresses_the_originating_app_and_its_exact_connected_host() {
        // Execute the real dispatch script in the platform's JavaScript engine
        // with two synthetic Macs. The second app has an identically named host
        // and session. A disconnected first app must never redirect the action.
        let script = format!(
            "const open = (function(Application) {{ {SHOW_SESSION} return run; }})(resolve);"
        ) + r#"
function run() {
    let connected = true, copies = 1, remote = true, hostName = "build", denied = false;
    let available = true, registered = true, reads = [], shown = [], identified = [];
    function app(pid) {
        return {
            id: () => "com.superlogical.rex",
            hosts: {whose: ({name}) => () => {
                reads.push("hosts");
                if (name !== "build") return [];
                return Array.from({length: copies}, () => ({properties() {
                    reads.push("host properties");
                    return {connected: connected || pid === 2, id: "server-key", name: "build"};
                }}));
            }},
            sessions: {byId: id => ({properties() {
                reads.push("session properties");
                if (denied) throw Object.assign(Error("Denied"), {errorNumber: -1743});
                if (!available || id !== "server-key/session:same") {
                    throw Object.assign(Error("Missing object"), {errorNumber: -1728});
                }
                return {id, remote, hostName};
            }})},
            show: () => shown.push(pid),
            perform: action => {
                if (!registered) throw Object.assign(Error("Missing action"), {errorNumber: -1728});
                if (action !== "interdimux_macos_remote_client" || shown.length) {
                    throw Error("Identifying the app connection must leave the current tab visible");
                }
                identified.push(pid);
            }
        };
    }
    makeApp = app;
    const pick = () => JSON.parse(open(["1", "build", "session:same"]));
    if (!pick().shown) throw Error("Failed to activate exact remote session");
    if (reads.join(",") !== "hosts,host properties,session properties") throw Error("Repeated property lookups");
    connected = false;
    if (!pick().error) throw Error("Did not report disconnected origin");
    connected = true; available = false;
    if (!pick().error.includes("no longer available")) throw Error("Did not report vanished session");
    available = true; copies = 2;
    if (!pick().error) throw Error("Accepted duplicate host names");
    copies = 1; remote = false;
    if (!pick().error) throw Error("Accepted local session");
    remote = true; hostName = "BUILD";
    if (!pick().error) throw Error("Accepted another host");
    hostName = "build"; denied = true;
    if (!pick().error.includes("Automation")) throw Error("Lost the permission error");
    if (shown.join(",") !== "1") throw Error("Wrong app or stale session selected");
    if (identified.length) throw Error("A session-only selection requested a remote client");
    denied = false;
    shown.length = 0;
    const pickTab = () => JSON.parse(open(["1", "build", "session:same", "--identify-client"]));
    if (!pickTab().identified || identified.join(",") !== "1") throw Error("Missing exact origin connection");
    registered = false;
    if (!pickTab().error.includes("Reload Configuration")) throw Error("Missing integration error");
    if (shown.length) throw Error("Failed tab selection changed the visible session");
}
var makeApp;
function resolve(pid) { return makeApp(pid); }
"#;
        let result = Command::new("/usr/bin/osascript")
            .args(["-l", "JavaScript", "-e", &script])
            .output()
            .unwrap();
        assert!(
            result.status.success(),
            "{}",
            String::from_utf8_lossy(&result.stderr)
        );
    }

    #[test]
    fn ignores_local_aliases_and_verifies_the_actual_remote_server() {
        let list = host_list(
            &json!({ "hosts": [
            { "host": { "label": "local alias", "host_id": "local" } },
            { "host": { "label": "build", "host_id": "remote" } },
            { "label": "flat host", "endpoint": "ssh://flat" }
        ] }),
            Some("local"),
        )
        .unwrap();
        let [remote, flat] = &list.hosts[..] else {
            panic!("local alias was not removed")
        };
        let data = json!({ "host_id": "remote", "sessions": [
            { "session_id": "session:1", "label": "Build" }
        ] });
        assert_eq!(
            read_sessions(remote, &data, Some("local")).unwrap()[0].info.host,
            "build"
        );
        assert!(read_sessions(remote, &json!({"host_id": "replaced"}), Some("local")).is_err());
        assert!(read_sessions(flat, &data, Some("remote"))
            .unwrap()
            .is_empty());
        assert!(
            read_sessions(remote, &json!({"host_id":"remote","sessions":{}}), None)
                .unwrap()
                .is_empty()
        );
    }

    #[test]
    fn origin_uses_registered_host_identity_before_a_unique_session_fallback() {
        let mut cache = RemoteCatalog::default();
        let list = host_list(&json!({"hosts": [
            {"label":"build","host_id":"one"}, {"label":"ci","host_id":"one"},
            {"label":"other","host_id":"two"}, {"label":"offline","host_id":"three"}
        ]}), None).unwrap();
        let hosts = list.hosts.clone();
        cache.apply(Update::Hosts(list));
        let populate = |catalog: &mut RemoteCatalog, host: &Host, sessions: Value| {
            let rows = read_sessions(host, &json!({"host_id":host.host_id,"sessions":sessions}), None).unwrap();
            catalog.apply(Update::Sessions(host.clone(), Some(rows)));
        };
        let shared = json!([{"session_id":"session:shared"}]);
        populate(&mut cache, &hosts[0], shared.clone());
        assert_eq!(cache.origin_session("ci", "session:shared").unwrap().host_id, "one");
        populate(&mut cache, &hosts[1], shared.clone());
        assert_eq!(cache.origin_session("private-key", "session:shared").unwrap().host_id, "one");
        // A registered host without a catalog cannot inherit another host's session.
        assert!(cache.origin_session("offline", "session:shared").is_none());
        assert!(cache.origin_session("three", "session:shared").is_none());
        populate(&mut cache, &hosts[2], shared);
        assert!(cache.origin_session("private-key", "session:shared").is_none());
        assert_eq!(cache.origin_session("CI", "session:shared").unwrap().host_id, "one");
        assert_eq!(cache.origin_session("two", "session:shared").unwrap().host, "other");
        populate(&mut cache, &hosts[2], json!([]));
        cache.apply(Update::Sessions(hosts[3].clone(), None));
        assert!(cache.origin_session("private-key", "session:shared").is_none());
        assert_eq!(cache.origin_session("CI", "session:shared").unwrap().host_id, "one");
    }

    #[test]
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    fn resident_catalog_offer_waits_for_an_unanswered_physical_declaration() {
        let pid = std::process::id();
        let app = LocalApp { pid, birth: crate::worker_identity::get(pid).unwrap() };
        let mut catalog = RemoteCatalog::default();
        let (_sender, receiver) = mpsc::channel();
        catalog.worker = Some(Worker {
            receiver, explicit: false, discovering_sessions: true,
            answered_before_app: Some(HashSet::new()), cancelled: Arc::default(),
            native_catalog: Some(NativeCatalog {
                token: 7, app: app.clone(), declarations: Vec::new(), offered: false,
            }),
            thread: thread::spawn(|| {}),
        });
        assert!(catalog.take_catalog_offer(Some(&app)).is_none());
        let list = |entries: Value| host_list(&json!({"hosts":entries}), None).unwrap();
        catalog.apply(Update::Hosts(list(json!([{"label":"unverified"}]))));
        assert!(catalog.take_catalog_offer(Some(&app)).is_none());
        let declarations = list(json!([{"label":"ready","host_id":"r"},{"label":"waiting","host_id":"w"}]));
        let ready = declarations.hosts[0].clone();
        catalog.apply(Update::Hosts(declarations));
        catalog.apply(Update::Sessions(ready, Some(Vec::new())));
        let records = json!([
            {"label":"ready","host_id":"r","sessions":[{"session_id":"session:removed"}]},
            {"label":"waiting","host_id":"w","sessions":[{"session_id":"session:early"}]}
        ]);
        assert!(!catalog.accept_catalog(7, &records, Some(&app), None), "a token is usable only after it was offered");
        assert!(catalog.take_catalog_offer(None).is_none());
        assert_eq!(catalog.take_catalog_offer(Some(&app)).unwrap(), json!({"token":7,"pid":pid,"birth":app.birth}));
        assert!(catalog.take_catalog_offer(Some(&app)).is_none());
        assert!(catalog.accept_catalog(7, &records, Some(&app), None));
        assert_eq!(catalog.sessions().map(|s| s.info.session_id.as_str()).collect::<Vec<_>>(), ["session:early"]);
        assert!(catalog.worker.as_ref().unwrap().native_catalog.is_none());
    }

    #[test]
    fn early_app_sessions_require_exact_declarations_and_yield_to_every_server_result() {
        let declarations = json!({"hosts":[
            {"label":"build","host_id":"r"}, {"label":"empty","host_id":"e"},
            {"label":"down","host_id":"d"}, {"label":"changed","host_id":"before"},
            {"label":"case","host_id":"c"}, {"label":"unknown"}, {"label":"duplicate","host_id":"x"}
        ]});
        let list = host_list(&declarations, None).unwrap();
        let hosts = list.hosts.clone();
        let record = |label: &str, host_id: &str| json!({"label":label,"host_id":host_id,
            "sessions":[{"session_id":"session:one","label":"early"}]});
        let app = json!({"hosts":[record("build","r"),record("empty","e"),record("down","d"),
            record("changed","after"),record("CASE","c"),record("unknown","u"),record("other","o"),
            record("duplicate","x"),record("duplicate","x")]});
        let early = || Update::AppSessions(app_session_rows(&hosts, &app["hosts"], None));
        let (_, receiver) = mpsc::channel();
        let mut cache = RemoteCatalog::default();
        cache.worker = Some(Worker {
            receiver, explicit: false, discovering_sessions: true, answered_before_app: Some(HashSet::new()),
            native_catalog: None, cancelled: Arc::default(), thread: thread::spawn(|| {}),
        });
        cache.apply(Update::Hosts(list));
        cache.apply(Update::Sessions(hosts[1].clone(), Some(Vec::new())));
        cache.apply(Update::Sessions(hosts[2].clone(), None));
        assert!(cache.apply(early()));
        let first = cache.sessions().next().unwrap();
        assert_eq!(first.info.host, "build");
        assert!(first.windows.is_empty());
        assert_eq!(cache.sessions().count(), 1);
        cache.apply(Update::Sessions(hosts[0].clone(), Some(Vec::new())));
        cache.apply(Update::SessionsReady);
        assert!(!cache.apply(early()));
        assert_eq!(cache.sessions().count(), 0);
    }

    #[test]
    fn publishes_one_host_at_a_time_and_preserves_failed_rows_as_stale() {
        let mut cache = RemoteCatalog::default();
        let list = host_list(
            &json!({"hosts": [{"label":"build"}, {"label":"slow"}]}),
            None,
        )
        .unwrap();
        let [build, slow] = &list.hosts[..] else {
            unreachable!()
        };
        let snapshot =
            |host: &Host| {
                read_sessions(host, &json!({
            "host_id":host.label, "sessions":[{"session_id":"session:1","label":host.label}]
        }), None).unwrap()
            };
        cache.apply(Update::Sessions(build.clone(), Some(snapshot(build))));
        cache.apply(Update::Sessions(slow.clone(), Some(snapshot(slow))));
        // A partial listing can omit a cached host even when its declaration
        // still exists. Its old rows must leave the fresh part of the catalog.
        assert!(cache.apply(Update::Hosts(HostList {
            hosts: vec![build.clone()],
            complete: false
        })));
        assert!(!cache.apply(Update::Sessions(slow.clone(), None)));
        assert!(!cache.apply(Update::Sessions(slow.clone(), None)));
        assert_eq!(
            cache
                .sessions()
                .map(|s| (s.info.host.as_str(), s.stale))
                .collect::<Vec<_>>(),
            [("build", false), ("slow", true)]
        );
        assert!(cache.apply(Update::Sessions(slow.clone(), Some(Vec::new()))));
        assert_eq!(cache.sessions().count(), 1);
        assert!(cache.apply(Update::Hosts(HostList {
            hosts: vec![slow.clone()],
            complete: true
        })));
        assert_eq!(cache.sessions().count(), 0);
    }

    #[test]
    fn a_missing_home_or_incomplete_list_does_not_remove_the_last_registration() {
        let mut catalog = RemoteCatalog::default();
        let list = host_list(&json!({"hosts":[{"label":"dev"}]}), None).unwrap();
        let host = list.hosts[0].clone();
        catalog.apply(Update::Hosts(list));
        let rows = read_sessions(&host, &json!({"host_id":"remote",
            "sessions":[{"session_id":"session:a"}]}), None).unwrap();
        catalog.apply(Update::Sessions(host, Some(rows)));
        assert!(host_list(&json!({"hosts":null}), None).is_err());
        for reply in [json!({"hosts":null,"home":{"reached":false}}),
                      json!({"hosts":[{"host":{}}],"home":{"reached":true}})] {
            catalog.apply(Update::Hosts(host_list(&reply, None).unwrap()));
            assert!(catalog.sessions().next().unwrap().stale);
            assert!(catalog.hints.is_empty());
        }
        let empty = json!({"hosts":null,"home":{"reached":true}});
        catalog.apply(Update::Hosts(host_list(&empty, None).unwrap()));
        assert_eq!(catalog.sessions().count(), 0);
    }

    #[test]
    fn changed_app_connections_supersede_a_stalled_discovery_and_ignore_queued_rows() {
        let mut catalog = RemoteCatalog::default();
        let context = super::super::empty_context();
        let (sender, receiver) = mpsc::channel();
        let cancelled = Arc::new(AtomicBool::new(false));
        catalog.set_app_context(None, &context, Some(r#"["dev","ci"]"#));
        catalog.worker = Some(Worker {
            receiver, explicit: false, discovering_sessions: true,
            answered_before_app: None, native_catalog: None, cancelled: cancelled.clone(),
            thread: thread::spawn(|| {}),
        });
        catalog.set_app_context(None, &context, Some(r#"["ci","dev"]"#));
        assert!(!cancelled.load(Ordering::Relaxed));
        let late = host_list(&json!({"hosts":[{"label":"dev"}]}), None).unwrap();
        sender.send(Update::Hosts(late)).unwrap();
        catalog.set_app_context(None, &context, Some(r#"["ci"]"#));
        assert!(cancelled.load(Ordering::Relaxed));
        assert!(!catalog.poll());
        assert!(catalog.sessions.is_empty());
    }

    #[test]
    fn preserves_cached_layouts_for_missing_sessions_and_replaces_complete_branches() {
        let host = host_list(&json!({"hosts": [{"label":"build"}]}), None)
            .unwrap()
            .hosts
            .pop()
            .unwrap();
        let snapshot = || {
            read_sessions(
                &host,
                &json!({"host_id":"remote", "sessions":[
                    {"session_id":"session:complete","label":"Build"},
                    {"session_id":"session:missing","label":"Other"}
                ]}),
                None,
            )
            .unwrap()
        };
        let job = || LayoutJob {
            aliases: Vec::new(),
            host: host.clone(),
            host_id: "remote".into(),
            tunnel: None,
        };
        let mut cache = RemoteCatalog::default();
        assert!(cache.apply(Update::Sessions(host.clone(), Some(snapshot()))));
        let window = json!({"window_id":"window:one","active":true,"panes":[
            {"block_id":"block:first","label":"editor","focused":true},
            {"block_id":"block:second","label":"logs"}
        ]});
        let layouts = read_layouts(
            "remote",
            &json!({"host_id":"remote","layouts":{
                "session:complete":[window.clone()], "session:missing":[window.clone()]
            }}),
        );
        assert!(cache.apply(Update::Layouts(job(), layouts)));
        let first = cache.sessions().next().unwrap();
        assert!(first.windows[0].active && first.windows[0].panes[0].focused);
        assert!(first.windows[0].label.is_empty());
        assert_eq!(first.windows[0].panes[1].label, "logs");
        assert!(!cache.apply(Update::Sessions(host.clone(), Some(snapshot()))));

        // The first session is authoritatively empty. The second view is
        // incomplete, so its existing branch stays available as stale data.
        let partial = read_layouts(
            "remote",
            &json!({"host_id":"remote","layouts":{
                "session:complete":{},
                "session:missing":[{"window_id":"window:one","panes":[{"label":"broken"}]}]
            }}),
        );
        assert!(cache.apply(Update::Layouts(job(), partial)));
        let rows: Vec<_> = cache.sessions().collect();
        assert!(rows[0].windows.is_empty() && !rows[0].layout_stale);
        assert_eq!(rows[1].windows.len(), 1);
        assert!(rows[1].layout_stale && !rows[1].stale);
        assert!(cache.apply(Update::Sessions(host.clone(), None)));
        assert!(cache.sessions().all(|session| session.stale));
        let mut renamed = snapshot();
        renamed[1].info.label = "Renamed".into();
        renamed.reverse();
        assert!(cache.apply(Update::Sessions(host, Some(renamed))));
        let restored = cache.sessions().next().unwrap();
        assert_eq!(restored.info.label, "Renamed");
        assert_eq!(restored.windows[0].panes[1].label, "logs");
        assert!(restored.layout_stale && !restored.stale);
    }

    #[test]
    fn remote_names_survive_layout_refresh_and_discard_stale_titles() {
        let host = host_list(&json!({"hosts":[{"label":"build"}]}), None)
            .unwrap()
            .hosts
            .pop()
            .unwrap();
        let job = LayoutJob {
            aliases: Vec::new(),
            host: host.clone(),
            host_id: "remote".into(),
            tunnel: None,
        };
        let sessions = read_sessions(
            &host,
            &json!({"host_id":"remote", "sessions":[
                {"session_id":"session:one", "label":"Workspace"}
            ]}),
            None,
        )
        .unwrap();
        let layouts = read_layouts(
            "remote",
            &json!({"host_id":"remote", "layouts":{
                "session:one":[{"window_id":"window:one", "panes":[
                    {"block_id":"block:terminal", "terminal":true, "focused":true},
                    {"block_id":"block:application"}
                ]}]
            }}),
        );
        let batch = metadata_panes(&layouts);
        assert_eq!(batch.len(), 1);
        assert_eq!(batch[0].block_id, "block:terminal");

        let mut cache = RemoteCatalog::default();
        cache.apply(Update::Sessions(host, Some(sessions)));
        cache.apply(Update::Layouts(job.clone(), layouts.clone()));
        let runtime = read_metadata(
            &batch,
            &json!({
                "block:terminal": {
                    "foreground":{"pid":42,"name":"zsh","argv0":"-zsh","cwd":"/remote/work"},
                    "title":"Workspace title", "title_owner":{"pid":42,"name":"zsh"}
                },
                "block:application":{"foreground":{"pid":13,"name":"unrequested"}}
            }),
        );
        assert!(cache.apply(Update::Metadata(job.clone(), runtime)));
        assert!(!cache.apply(Update::Layouts(job.clone(), layouts)));
        let panes = &cache.sessions().next().unwrap().windows[0].panes;
        assert_eq!(
            panes[0].runtime.as_ref().unwrap(),
            &RemotePaneRuntime {
                command: "zsh".into(),
                title: "Workspace title".into(),
                cwd: "/remote/work".into()
            }
        );
        assert!(panes[1].runtime.is_none());

        let runtime = read_metadata(
            &batch,
            &json!({"block:terminal":{
                "foreground":{"pid":43,"name":"nvim"},
                "title":"Workspace title", "title_owner":{"pid":42,"name":"zsh"}
            }}),
        );
        assert!(cache.apply(Update::Metadata(job, runtime)));
        let details = cache.sessions().next().unwrap().windows[0].panes[0]
            .runtime
            .as_ref()
            .unwrap();
        assert_eq!(details.command, "nvim");
        assert!(details.title.is_empty());
    }

    /// An Enter against a fake destination `rex` and a counting lookup runner.
    /// Commits are logged in order, with the route that served each (`parked`
    /// for the Enter connection, or `oneshot`); each answer comes from `reply.N`
    /// or `reply`. `ready-delay` delays the Enter connection's ready line,
    /// `legacy` makes it an older CLI, `die.N` ends it after commit N's
    /// first line, after a pause, and `exit.N` once commit N is done.
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    struct Enter {
        dir: PathBuf,
        rex: PathBuf,
        catalog: RemoteCatalog,
        app: LocalApp,
        context: rex::RexContext,
        session: RemoteSessionInfo,
        lookups: Arc<Mutex<Vec<(String, bool)>>>,
        /// The deadline each lookup was given.
        deadlines: Arc<Mutex<Vec<Instant>>>,
        ids: Arc<Mutex<VecDeque<String>>>,
        lookup_delay: Arc<Mutex<Duration>>,
    }

    #[cfg(any(target_os = "macos", target_os = "linux"))]
    impl Enter {
        fn new(name: &str) -> Self {
            use std::os::unix::fs::PermissionsExt;
            let dir = std::env::temp_dir().join(format!("imux-enter-{name}-{}", std::process::id()));
            let _ = std::fs::remove_dir_all(&dir);
            std::fs::create_dir(&dir).unwrap();
            let rex = dir.join("rex");
            std::fs::write(&rex, r#"#!/bin/sh
[ "$1" = --version ] && exit 0
root=${0%/*}
reply() {
    n=$(wc -l < "$root/commits" | tr -d ' ')
    file="$root/reply"
    [ -f "$root/reply.$n" ] && file="$root/reply.$n"
    if [ -f "$root/slow.$n" ]; then
        # The first line, then the rest after a pause: a slow focus phase.
        head -n 1 "$file"; sleep "$(cat "$root/slow.$n")"; tail -n +2 "$file"
    else
        cat "$file"
    fi
    echo
}
printf '%s %s %s\n' "$3" "$5" "$6" >> "$root/argv"
case "$7" in
    "-- imux:enter-connection v1"*)
        # The Enter connection: its ready line, then one commit per input line,
        # each followed by its done line.
        echo "$$" >> "$root/enter-pids"
        [ -f "$root/legacy" ] && { echo '{"imux_enter_legacy":true}'; exit 0; }
        [ -f "$root/ready-delay" ] && sleep "$(cat "$root/ready-delay")"
        printf '%s\n' '{"imux_enter_connection":true,"host_id":"host:build"}'
        while IFS= read -r line; do
            [ "$line" = '{"op":"ping"}' ] && { echo '{"pong":true}'; continue; }
            printf '%s\n' "$line" >> "$root/commits"
            echo parked >> "$root/routes"
            n=$(wc -l < "$root/commits" | tr -d ' ')
            if [ -f "$root/die.$n" ]; then
                head -n 1 "$root/reply.$n"; echo; sleep "$(cat "$root/die.$n")"; exit 1
            fi
            reply
            echo '{"done":true,"detached":true}'
            [ -f "$root/exit.$n" ] && exit 0
        done
        exit 0 ;;
    "local function focus(target, conn)"*) ;;
    *) exit 3 ;;
esac
for payload do :; done
printf '%s\n' "$payload" >> "$root/commits"
echo oneshot >> "$root/routes"
reply
"#).unwrap();
            std::fs::set_permissions(&rex, std::fs::Permissions::from_mode(0o700)).unwrap();
            // The first start of a new executable can be slow; keep it out of short budgets.
            assert!(Command::new(&rex).arg("--version").status().unwrap().success());
            std::fs::write(dir.join("reply"), r#"{"focused":true}"#).unwrap();
            let pid = std::process::id();
            let app = LocalApp { pid, birth: crate::worker_identity::get(pid).unwrap() };
            let lookups = Arc::new(Mutex::new(Vec::new()));
            let deadlines = Arc::new(Mutex::new(Vec::new()));
            let ids = Arc::new(Mutex::new(VecDeque::new()));
            let lookup_delay = Arc::new(Mutex::new(Duration::ZERO));
            let runner: focus::Runner = {
                let (lookups, deadlines, ids, delay) =
                    (lookups.clone(), deadlines.clone(), ids.clone(), lookup_delay.clone());
                // It ignores its deadline, so only the Enter's own bounds can end a wait.
                Arc::new(move |lookup: &ClientLookup, background: bool, deadline: Instant, _: &dyn Fn() -> bool| {
                    lookups.lock().unwrap().push((lookup.session_id.clone(), background));
                    deadlines.lock().unwrap().push(deadline);
                    thread::sleep(*delay.lock().unwrap());
                    ids.lock().unwrap().pop_front().ok_or_else(|| "No proof".to_owned())
                })
            };
            let mut catalog = RemoteCatalog::default();
            catalog.clients = ClientIds::new(runner, true, Duration::from_secs(3));
            let context = rex::RexContext {
                server: Some("home".into()), client_id: "client:mac".into(), session_id: String::new(),
                window_id: String::new(), block_id: String::new(), picker_block_id: None,
                origin_zoomed_block_id: None, snapshot_file: None, result_file: None,
            };
            let session = RemoteSessionInfo {
                host: "build".into(), host_id: "host:build".into(), session_id: "session:a".into(),
                label: "A".into(), tunnel: None,
            };
            Self { dir, rex, catalog, app, context, session, lookups, deadlines, ids, lookup_delay }
        }

        fn key(&self) -> ClientKey {
            ClientKey::new(&self.app, &self.session, &self.context)
        }

        /// Start the host's Enter connection, as an open would; `park` also waits
        /// until it is ready.
        fn start_connection(&mut self) {
            let host = Host { label: "build".into(), id: "build".into(), host_id: "host:build".into(),
                              endpoints: vec!["build".into()] };
            self.catalog.sessions.insert(host.clone(), Vec::new());
            let route = EnterRoute { host_id: "host:build".into(), endpoint: "build".into(), tunnel: None,
                                     hosts: vec![host], live: true };
            self.catalog.connections.ensure(&self.rex, &self.app, &[route]);
        }

        fn park(&mut self) {
            self.start_connection();
            assert!(self.catalog.connections.wait_ready("host:build"), "the Enter connection did not start");
        }

        fn routes(&self) -> Vec<String> {
            std::fs::read_to_string(self.dir.join("routes")).unwrap_or_default().lines().map(str::to_owned).collect()
        }

        /// Start a background lookup for the Enter's session; return once it runs.
        fn background(&mut self) {
            let key = self.key();
            let session_id = self.session.session_id.clone();
            assert!(self.catalog.clients.ensure(ClientLookup { key, session_id }, None));
            let limit = Instant::now() + Duration::from_secs(3);
            while self.lookups().is_empty() {
                assert!(Instant::now() < limit, "the background lookup never started");
                thread::sleep(Duration::from_millis(2));
            }
        }

        /// Store a proven id, as a finished background lookup would.
        fn cached(&mut self, id: &str) {
            let key = self.key();
            self.catalog.clients.seed(&key, None, id, &self.session.session_id);
        }

        fn reply(&self, n: usize, reply: Value) {
            std::fs::write(self.dir.join(format!("reply.{n}")), reply.to_string()).unwrap();
        }

        /// Several lines for commit `n`, written by the fake in one write.
        fn replies(&self, n: usize, lines: &[Value]) {
            let text: Vec<_> = lines.iter().map(Value::to_string).collect();
            std::fs::write(self.dir.join(format!("reply.{n}")), text.join("\n")).unwrap();
        }

        /// Commit `n` answers its first line at once and the rest after `pause`.
        fn slow(&self, n: usize, pause: Duration) {
            std::fs::write(self.dir.join(format!("slow.{n}")), format!("{:.3}", pause.as_secs_f64())).unwrap();
        }

        fn enter(&mut self) -> Result<Value, ActivationFailure> {
            self.enter_row(None, false)
        }

        /// A pane row, or with `single_pane` a tab whose only pane is `block`.
        fn enter_row(&mut self, block: Option<&str>, single_pane: bool) -> Result<Value, ActivationFailure> {
            activate_tab(&self.rex, &self.session, "window:tab", block, single_pane, "Build tab", &self.app,
                         &self.context, &mut self.catalog)
        }

        /// The resident picker's route (M-796): a lookup is staged on the home
        /// server through `home` and suspends the Enter.
        fn enter_native(&mut self, home: &mut Home) -> Activation {
            activate_tab_with(&self.rex, &self.session, "window:tab", None, false, "Build tab", &self.app,
                              &self.context, &mut self.catalog, Some(home))
        }

        fn commits(&self) -> Vec<Value> {
            std::fs::read_to_string(self.dir.join("commits")).unwrap_or_default().lines()
                .map(|line| serde_json::from_str(line).unwrap()).collect()
        }

        fn lookups(&self) -> Vec<(String, bool)> {
            self.lookups.lock().unwrap().clone()
        }

        fn found(&mut self) -> Found {
            let key = self.key();
            self.catalog.clients.get(&key, None, &self.session.session_id, Instant::now())
        }
    }

    #[cfg(any(target_os = "macos", target_os = "linux"))]
    impl Drop for Enter {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.dir);
        }
    }

    #[cfg(any(target_os = "macos", target_os = "linux"))]
    #[test]
    fn a_cached_id_commits_once_and_reports_its_source() {
        let mut enter = Enter::new("cached");
        enter.ids.lock().unwrap().push_back("client:proven".into());
        let first = enter.enter().unwrap();
        assert_eq!((first["client_source"].as_str(), first["prepared_client_used"].as_bool()), (Some("inline"), Some(false)));
        assert_eq!(first["served_by_parked_connection"], false);
        assert!(first["timing_ms"]["check_and_perform"].as_f64().unwrap() > 0.0, "{first}");
        let second = enter.enter().unwrap();
        assert_eq!((second["client_source"].as_str(), second["prepared_client_used"].as_bool()), (Some("cache"), Some(true)));
        let commits = enter.commits();
        assert_eq!(commits.len(), 2);
        for commit in &commits {
            assert_eq!((commit["client_id"].as_str(), commit["check_attached"].as_bool()), (Some("client:proven"), Some(false)));
            assert_eq!((commit["session_id"].as_str(), commit["window_id"].as_str()), (Some("session:a"), Some("window:tab")));
            assert!(commit.get("identify").is_none() && commit.get("prepared_client_id").is_none());
        }
        assert_eq!(enter.lookups(), [("session:a".to_owned(), false)]);
        // Focus commits get the longer CLI request timeout.
        let argv = std::fs::read_to_string(enter.dir.join("argv")).unwrap();
        assert!(argv.lines().all(|line| line == "--timeout=10s do -e"), "{argv}");
    }

    #[cfg(any(target_os = "macos", target_os = "linux"))]
    #[test]
    fn not_found_relooks_up_once_and_recommits_only_with_a_different_id() {
        let not_found = json!({"error":"Rex RPC code=not_found: no client", "code":"not_found",
                               "stale_client":true, "outcome":"none"});
        let mut enter = Enter::new("not-found-new");
        enter.cached("client:old");
        enter.reply(1, not_found.clone());
        enter.ids.lock().unwrap().push_back("client:new".into());
        let switched = enter.enter().unwrap();
        assert_eq!(switched["client_source"], "retry");
        assert_eq!(switched["prepared_client_used"], false);
        let commits = enter.commits();
        assert_eq!(commits.iter().map(|c| c["client_id"].as_str().unwrap()).collect::<Vec<_>>(), ["client:old", "client:new"]);
        assert_eq!(commits[1]["check_attached"], false);
        assert_eq!(enter.lookups(), [("session:a".to_owned(), false)]);
        assert_eq!(enter.found(), Found::Cache("client:new".into()));

        // The same id means its connection is live, so the app answered itself.
        let mut enter = Enter::new("not-found-same");
        enter.cached("client:old");
        enter.reply(1, not_found.clone());
        enter.ids.lock().unwrap().push_back("client:old".into());
        let failure = enter.enter().unwrap_err();
        assert_eq!(failure.outcome, Some("unknown"));
        assert!(failure.message.contains("may still happen"), "{}", failure.message);
        assert_eq!(enter.commits().len(), 1);
        assert_eq!(enter.lookups().len(), 1);
        // The re-proven id is kept.
        assert_eq!(enter.found(), Found::Cache("client:old".into()));

        // An id this Enter just looked up gets no retry lookup.
        let mut enter = Enter::new("not-found-inline");
        enter.reply(1, not_found.clone());
        enter.ids.lock().unwrap().extend(["client:inline".to_owned(), "client:other".to_owned()]);
        assert_eq!(enter.enter().unwrap_err().outcome, Some("unknown"));
        assert_eq!((enter.commits().len(), enter.lookups().len()), (1, 1));
        assert_eq!(enter.found(), Found::Miss(Miss::NoEntry));

        // Nor does an id from the attachment-miss lookup: its second commit is the last.
        let mut enter = Enter::new("not-found-attach-miss");
        let key = enter.key();
        enter.catalog.clients.seed(&key, None, "client:old", "session:other");
        enter.reply(1, json!({"error":"not attached", "not_attached":true, "outcome":"none"}));
        enter.reply(2, not_found);
        enter.ids.lock().unwrap().extend(["client:old".to_owned(), "client:new".to_owned()]);
        let failure = enter.enter().unwrap_err();
        assert_eq!(failure.outcome, Some("unknown"));
        assert!(failure.message.contains("may still happen"), "{}", failure.message);
        let commits = enter.commits();
        assert_eq!(commits.iter().map(|c| c["client_id"].as_str().unwrap()).collect::<Vec<_>>(), ["client:old", "client:old"]);
        assert_eq!(enter.lookups(), [("session:a".to_owned(), false)]);
    }

    #[cfg(any(target_os = "macos", target_os = "linux"))]
    #[test]
    fn timeout_unavailable_and_lookalike_answers_are_never_retried() {
        for (reply, kept) in [
            (json!({"error":"Rex RPC code=timeout", "code":"timeout", "outcome":"unknown"}), true),
            (json!({"error":"Rex RPC code=client_unavailable", "code":"client_unavailable",
                    "stale_client":true, "outcome":"unknown"}), false),
            (json!({"error":"The originating Rex app did not confirm the selected tab.",
                    "stale_client":true, "outcome":"unknown"}), false),
        ] {
            let mut enter = Enter::new("no-retry");
            enter.cached("client:old");
            enter.reply(1, reply.clone());
            enter.ids.lock().unwrap().push_back("client:new".into());
            let failure = enter.enter().unwrap_err();
            assert_eq!(failure.outcome, Some("unknown"), "{reply}");
            assert!(failure.message.starts_with("build: ") && failure.message.contains("may still happen"));
            assert_eq!((enter.commits().len(), enter.lookups().len()), (1, 0), "{reply}");
            let expected = if kept { Found::Cache("client:old".into()) } else { Found::Miss(Miss::NoEntry) };
            assert_eq!(enter.found(), expected, "{reply}");
        }
        // A refusal changed nothing in the app.
        let mut enter = Enter::new("refused");
        enter.cached("client:old");
        enter.reply(1, json!({"error":"Rex RPC code=refused", "code":"refused", "outcome":"none"}));
        assert_eq!(enter.enter().unwrap_err().outcome, Some("none"));
        assert_eq!((enter.commits().len(), enter.lookups().len()), (1, 0));
        // A transport failure or an uncaught script error may have switched.
        std::fs::write(enter.dir.join("reply.2"), "not json").unwrap();
        assert_eq!(enter.enter().unwrap_err().outcome, Some("unknown"));
        enter.reply(3, json!({"error":"attempt to index a nil value", "outcome":"unknown", "uncaught":true}));
        assert_eq!(enter.enter().unwrap_err().outcome, Some("unknown"));
        assert_eq!(enter.lookups().len(), 0);
    }

    #[cfg(any(target_os = "macos", target_os = "linux"))]
    #[test]
    fn a_focus_failure_after_the_select_activates_and_leaves_one_notice() {
        let mut enter = Enter::new("switched");
        enter.cached("client:old");
        enter.reply(1, json!({"error":"The session opened, but Rex could not focus the selection: Rex RPC code=not_found",
                              "outcome":"switched"}));
        let activated = enter.enter().unwrap();
        assert_eq!(activated["client_source"], "cache");
        assert_eq!((enter.commits().len(), enter.lookups().len()), (1, 0));
        // Not a stale id: the key and its session stay.
        assert_eq!(enter.found(), Found::Cache("client:old".into()));
        let notice = enter.catalog.take_notice().unwrap();
        assert!(notice.starts_with("Build tab on build: The session opened"), "{notice}");
        assert_eq!(enter.catalog.take_notice(), None);
    }

    #[cfg(any(target_os = "macos", target_os = "linux"))]
    #[test]
    fn unattached_sessions_are_checked_once_then_looked_up_when_the_check_fails() {
        let mut enter = Enter::new("attach");
        let key = enter.key();
        enter.catalog.clients.seed(&key, None, "client:old", "session:other");
        // A passed check: one commit carrying the check, and the session joins the set.
        enter.reply(1, json!({"focused":true, "attached_checked":true}));
        assert_eq!(enter.enter().unwrap()["client_source"], "cache");
        assert_eq!(enter.found(), Found::Cache("client:old".into()));
        // A failed check sent nothing: one lookup, then one commit without the check.
        enter.session.session_id = "session:new".into();
        enter.reply(2, json!({"error":"not attached", "not_attached":true, "outcome":"none"}));
        enter.ids.lock().unwrap().push_back("client:old".into());
        let activated = enter.enter().unwrap();
        assert_eq!((activated["client_source"].as_str(), activated["prepared_client_used"].as_bool()),
                   (Some("attach_miss"), Some(false)));
        let commits = enter.commits();
        assert_eq!(commits.iter().map(|c| c["check_attached"].as_bool().unwrap()).collect::<Vec<_>>(), [true, true, false]);
        assert_eq!(enter.lookups(), [("session:new".to_owned(), false)]);
        // The lookup kept the earlier sessions of the same id.
        enter.session.session_id = "session:a".into();
        assert_eq!(enter.found(), Found::Cache("client:old".into()));
    }

    #[cfg(any(target_os = "macos", target_os = "linux"))]
    #[test]
    fn a_passed_check_or_a_select_attaches_the_session_even_when_the_enter_fails() {
        // A perform failure after a passed check: nothing switched, but the check holds.
        let mut enter = Enter::new("checked-failure");
        let key = enter.key();
        enter.catalog.clients.seed(&key, None, "client:old", "session:other");
        enter.reply(1, json!({"error":"Rex RPC code=refused", "code":"refused", "outcome":"none",
                              "attached_checked":true}));
        assert_eq!(enter.enter().unwrap_err().outcome, Some("none"));
        assert_eq!(enter.commits()[0]["check_attached"], true);
        assert_eq!(enter.found(), Found::Cache("client:old".into()));
        // A select that landed attached the session, whatever the reply says about a check.
        enter.session.session_id = "session:new".into();
        assert_eq!(enter.found(), Found::Miss(Miss::NotAttached("client:old".into(), Source::Cache)));
        enter.reply(2, json!({"error":"The session opened, but Rex could not focus the selection: code=not_found",
                              "outcome":"switched", "attached_checked":false}));
        assert_eq!(enter.enter().unwrap()["client_source"], "cache");
        assert_eq!(enter.found(), Found::Cache("client:old".into()));
        assert_eq!((enter.commits().len(), enter.lookups().len()), (2, 0));
    }

    #[cfg(any(target_os = "macos", target_os = "linux"))]
    #[test]
    fn an_enter_joins_a_started_background_lookup_and_reports_it_as_prepared() {
        let mut enter = Enter::new("joined");
        *enter.lookup_delay.lock().unwrap() = Duration::from_millis(300);
        enter.ids.lock().unwrap().push_back("client:joined".into());
        enter.background();
        let activated = enter.enter().unwrap();
        assert_eq!((activated["client_source"].as_str(), activated["prepared_client_used"].as_bool()),
                   (Some("joined"), Some(true)), "{activated}");
        assert!(activated["timing_ms"]["wait"].as_f64().unwrap() > 0.0, "{activated}");
        assert_eq!(activated["timing_ms"]["lookup"], 0.0);
        // Only the background lookup ran, and one commit used its id without a check.
        assert_eq!(enter.lookups(), [("session:a".to_owned(), true)]);
        let commits = enter.commits();
        assert_eq!(commits.len(), 1);
        assert_eq!((commits[0]["client_id"].as_str(), commits[0]["check_attached"].as_bool()),
                   (Some("client:joined"), Some(false)));
        assert_eq!(enter.found(), Found::Cache("client:joined".into()));
    }

    #[cfg(any(target_os = "macos", target_os = "linux"))]
    #[test]
    fn lookups_and_joins_end_where_the_commit_minimum_begins() {
        // An inline lookup is given the Enter's end less the commit minimum.
        let mut enter = Enter::new("lookup-deadline");
        enter.ids.lock().unwrap().push_back("client:proven".into());
        let budget = enter.catalog.enter_budget;
        let before = Instant::now();
        enter.enter().unwrap();
        let after = Instant::now();
        let deadline = enter.deadlines.lock().unwrap()[0];
        let share = budget.total - budget.commit_min;
        assert!(deadline >= before + share && deadline <= after + share,
                "the inline lookup was not bounded by the commit minimum: {:?} after the Enter",
                deadline.saturating_duration_since(before));
        // A join of a started job that would outlast that share ends there, and the
        // Enter fails without a commit; the job's own 3 s bound is later.
        let mut enter = Enter::new("join-deadline");
        enter.catalog.enter_budget = EnterBudget {
            total: Duration::from_millis(2000), commit_min: Duration::from_millis(1000),
            commit_cap: Duration::from_millis(1500), retry_extra: Duration::from_millis(3000),
        };
        *enter.lookup_delay.lock().unwrap() = Duration::from_millis(2500);
        enter.ids.lock().unwrap().push_back("client:late".into());
        enter.background();
        let started = Instant::now();
        let failure = enter.enter().unwrap_err();
        let waited = started.elapsed();
        assert_eq!(failure.outcome, Some("none"));
        assert!(failure.message.ends_with(focus::TOO_SLOW), "{}", failure.message);
        assert!(waited >= Duration::from_millis(900) && waited < Duration::from_millis(1600),
                "the join did not end at the commit minimum: {waited:?}");
        assert_eq!((enter.commits().len(), enter.lookups().len()), (0, 1));
    }

    /// M-799: a commit that waited behind the previous Enter's focus phase on the
    /// Enter connection is not written there with too little time left. It starts
    /// afresh on the one-shot CLI only with `commit_min` of the Enter left;
    /// otherwise the Enter fails with outcome none, and nothing was sent.
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    #[test]
    fn a_commit_queued_behind_a_focus_phase_rechecks_the_enter_budget() {
        let early = json!({"selected":true, "focus_pending":true});
        let focused = json!({"selected":true, "focused":true});
        let mut enter = Enter::new("behind");
        enter.park();
        enter.cached("client:old");
        enter.catalog.enter_budget = EnterBudget {
            total: Duration::from_millis(2000), commit_min: Duration::from_millis(1000),
            commit_cap: Duration::from_millis(1500), retry_extra: Duration::from_millis(500),
        };
        // The first Enter's focus phase holds the connection for 1.2 s after its reply.
        enter.replies(1, &[early.clone(), focused.clone()]);
        enter.slow(1, Duration::from_millis(1200));
        assert_eq!(enter.enter().unwrap()["focus_pending"], true);
        // The second waited behind it: 300 ms of its commit and 800 ms of the Enter left.
        let started = Instant::now();
        let failure = enter.enter().unwrap_err();
        assert!(started.elapsed() >= Duration::from_millis(1000), "the commit did not wait");
        assert_eq!(failure.outcome, Some("none"));
        assert_eq!(failure.message, format!("build: {STILL_FOCUSING}"));
        assert_eq!((enter.commits().len(), enter.routes()), (1, vec!["parked".to_owned()]));

        // The connection was fine. With enough of the Enter left, the commit that
        // waited starts afresh on the one-shot CLI, with its own commit deadline.
        enter.catalog.enter_budget.total = Duration::from_millis(3000);
        enter.replies(2, &[early.clone(), focused.clone()]);
        enter.slow(2, Duration::from_millis(1200));
        assert_eq!(enter.enter().unwrap()["served_by_parked_connection"], true);
        let behind = enter.enter().unwrap();
        assert_eq!((behind["served_by_parked_connection"].as_bool(), behind["focus_pending"].as_bool()),
                   (Some(false), Some(false)), "{behind}");
        assert_eq!(enter.routes(), ["parked", "parked", "oneshot"]);
        assert_eq!(enter.catalog.take_notice(), None);
    }

    #[cfg(any(target_os = "macos", target_os = "linux"))]
    #[test]
    fn a_kept_connection_serves_enter_and_keeps_serving_after_an_attach_miss() {
        let mut enter = Enter::new("parked");
        enter.park();
        enter.cached("client:old");
        let activated = enter.enter().unwrap();
        assert_eq!(activated["served_by_parked_connection"], true, "{activated}");
        assert_eq!((activated["client_source"].as_str(), activated["focus_pending"].as_bool()),
                   (Some("cache"), Some(false)));
        // A failed attachment check is a classified answer about the app's
        // client, so the connection stays: after the lookup it serves the
        // second commit too (M-799 slot rule).
        enter.session.session_id = "session:new".into();
        enter.reply(2, json!({"error":"not attached", "not_attached":true, "outcome":"none"}));
        *enter.lookup_delay.lock().unwrap() = Duration::from_millis(100);
        enter.ids.lock().unwrap().push_back("client:old".into());
        let recovered = enter.enter().unwrap();
        assert_eq!((recovered["client_source"].as_str(), recovered["served_by_parked_connection"].as_bool()),
                   (Some("attach_miss"), Some(true)), "{recovered}");
        assert_eq!(enter.routes(), ["parked", "parked", "parked"]);
        let commits = enter.commits();
        assert_eq!(commits.iter().map(|c| c["check_attached"].as_bool().unwrap()).collect::<Vec<_>>(),
                   [false, true, false]);
        assert_eq!(enter.lookups(), [("session:new".to_owned(), false)]);
        let argv = std::fs::read_to_string(enter.dir.join("argv")).unwrap();
        assert!(argv.lines().all(|line| line == "--timeout=10s do -e"), "{argv}");
        // A script error may have switched the Mac: unknown, and the connection
        // ends before that reply, so the next Enter goes one-shot at once.
        enter.reply(4, json!({"error":"attempt to index a nil value", "outcome":"unknown", "uncaught":true}));
        assert_eq!(enter.enter().unwrap_err().outcome, Some("unknown"));
        assert_eq!(enter.enter().unwrap()["served_by_parked_connection"], false);
        assert_eq!(enter.routes(), ["parked", "parked", "parked", "parked", "oneshot"]);
    }

    /// M-799: on the Enter connection a tab or single-pane row is answered once the
    /// Mac switched; focus follows there, and a failure is the next open's notice.
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    #[test]
    fn an_early_reply_activates_at_once_and_a_late_focus_failure_waits_for_the_next_open() {
        let early = json!({"selected":true, "focus_pending":true});
        let mut enter = Enter::new("early");
        enter.park();
        enter.cached("client:old");
        // Both lines arrive in one write; the Enter is answered by the first.
        enter.replies(1, &[early.clone(), json!({"error":"The session opened, but Rex could not focus the selection: \
                                                         Rex RPC code=not_found", "outcome":"switched"})]);
        let activated = enter.enter().unwrap();
        assert_eq!((activated["focus_pending"].as_bool(), activated["served_by_parked_connection"].as_bool()),
                   (Some(true), Some(true)), "{activated}");
        assert_eq!(activated["client_source"], "cache");
        // The notice comes from the connection's own read of the final line.
        let until = Instant::now() + Duration::from_secs(3);
        let notice = loop {
            if let Some(notice) = enter.catalog.take_notice() {
                break notice;
            }
            assert!(Instant::now() < until, "the late focus failure left no notice");
            thread::sleep(Duration::from_millis(5));
        };
        assert!(notice.starts_with("Build tab on build: The session opened, but"), "{notice}");
        assert_eq!(enter.catalog.take_notice(), None);
        // One commit, no lookup, and the id and its session stay.
        assert_eq!((enter.commits().len(), enter.lookups().len()), (1, 0));
        assert_eq!(enter.found(), Found::Cache("client:old".into()));

        // A single-pane tab is dispatched as a tab, bound to its exact pane.
        enter.replies(2, &[early.clone(), json!({"selected":true, "focused":true})]);
        let single = enter.enter_row(Some("block:solo"), true).unwrap();
        assert_eq!(single["focus_pending"], true, "{single}");
        // A pane of a split tab waits for its focus: one final line.
        enter.reply(3, json!({"selected":true, "focused":true}));
        let pane = enter.enter_row(Some("block:split"), false).unwrap();
        assert_eq!(pane["focus_pending"], false, "{pane}");
        let commits = enter.commits();
        let rows: Vec<_> = commits.iter().map(|c| (c["block_id"].clone(), c["single_pane"].clone())).collect();
        assert_eq!(rows, [(Value::Null, json!(false)), (json!("block:solo"), json!(true)),
                          (json!("block:split"), json!(false))]);
        assert_eq!(enter.routes(), ["parked"; 3]);
        assert_eq!(enter.catalog.take_notice(), None);

        // The one-shot path never answers early: its single reply waited for focus.
        let mut enter = Enter::new("oneshot-single");
        enter.cached("client:old");
        let single = enter.enter_row(Some("block:solo"), true).unwrap();
        assert_eq!((single["focus_pending"].as_bool(), single["served_by_parked_connection"].as_bool()),
                   (Some(false), Some(false)));
        assert_eq!(enter.commits()[0]["single_pane"], true);
    }

    /// M-798: an Enter that finds the host's connection still starting waits for
    /// it on its condition, at most 1 s, and is served by it. One that is still
    /// starting after that goes one-shot, and the connection never receives that
    /// commit: exactly one commit across both routes.
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    #[test]
    fn an_enter_waits_at_most_a_second_for_a_starting_connection() {
        let mut enter = Enter::new("starting");
        enter.cached("client:old");
        std::fs::write(enter.dir.join("ready-delay"), "0.3").unwrap();
        enter.start_connection();
        let activated = enter.enter().unwrap();
        assert_eq!(activated["served_by_parked_connection"], true, "{activated}");
        assert_eq!((enter.commits().len(), enter.routes()), (1, vec!["parked".to_owned()]));

        let mut enter = Enter::new("ready-too-late");
        enter.cached("client:old");
        std::fs::write(enter.dir.join("ready-delay"), "1.4").unwrap();
        enter.start_connection();
        let started = Instant::now();
        let activated = enter.enter().unwrap();
        let waited = started.elapsed();
        assert_eq!(activated["served_by_parked_connection"], false, "{activated}");
        assert!(waited >= Duration::from_millis(900), "the Enter did not wait for the connection: {waited:?}");
        assert!(enter.catalog.connections.wait_ready("host:build"));
        // Ready now, and it never saw the commit the one-shot CLI sent.
        assert_eq!((enter.commits().len(), enter.routes()), (1, vec!["oneshot".to_owned()]));
        assert_eq!(enter.enter().unwrap()["served_by_parked_connection"], true);
        assert_eq!(enter.routes(), ["oneshot", "parked"]);
        assert_eq!(std::fs::read_to_string(enter.dir.join("enter-pids")).unwrap().lines().count(), 1);
    }

    /// M-798: a commit queued behind a focus phase when the connection ends was
    /// never written, so it runs once on the one-shot CLI; nothing is resent.
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    #[test]
    fn a_commit_queued_when_the_connection_ends_runs_once_on_the_one_shot_cli() {
        let mut enter = Enter::new("queued-died");
        enter.park();
        enter.cached("client:old");
        enter.replies(1, &[json!({"selected":true, "focus_pending":true})]);
        std::fs::write(enter.dir.join("die.1"), "0.3").unwrap();
        let first = enter.enter().unwrap();
        assert_eq!((first["focus_pending"].as_bool(), first["served_by_parked_connection"].as_bool()),
                   (Some(true), Some(true)), "{first}");
        // Queued while the first focus phase runs; the connection then ends.
        let second = enter.enter().unwrap();
        assert_eq!(second["served_by_parked_connection"], false, "{second}");
        assert_eq!(enter.routes(), ["parked", "oneshot"]);
        assert_eq!(enter.commits().len(), 2);
        let until = Instant::now() + Duration::from_secs(3);
        let notice = loop {
            if let Some(notice) = enter.catalog.take_notice() {
                break notice;
            }
            assert!(Instant::now() < until, "the lost focus phase left no notice");
            thread::sleep(Duration::from_millis(5));
        };
        assert!(notice.starts_with("Build tab on build: The session opened, but Rex did not confirm"), "{notice}");
    }

    /// M-798: an older CLI that cannot stream lines keeps no connection, now or
    /// at the next open, and Enter goes one-shot.
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    #[test]
    fn a_legacy_cli_keeps_no_connection_and_enter_goes_one_shot() {
        let mut enter = Enter::new("legacy");
        enter.cached("client:old");
        std::fs::write(enter.dir.join("legacy"), "").unwrap();
        enter.start_connection();
        assert!(!enter.catalog.connections.wait_ready("host:build"));
        assert_eq!(enter.enter().unwrap()["served_by_parked_connection"], false);
        enter.start_connection();
        assert!(!enter.catalog.connections.wait_ready("host:build"));
        assert_eq!(enter.routes(), ["oneshot"]);
        assert_eq!(std::fs::read_to_string(enter.dir.join("enter-pids")).unwrap().lines().count(), 1);
    }

    /// M-798: the catalog keeps a connection for each host with live rows, from
    /// a fresh inventory on; a host listing without its declaration closes it.
    /// Rows of a host declared over SSH need the app's forward.
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    #[test]
    fn inventories_start_enter_connections_and_host_listings_close_them() {
        let mut enter = Enter::new("catalog");
        enter.cached("client:old");
        let list = host_list(&json!({"hosts":[
            {"label":"build","host_id":"host:build"},
            {"label":"over-ssh","host_id":"host:ssh","endpoints":["ssh://elsewhere"]},
            {"label":"quiet","host_id":"host:quiet"}
        ]}), None).unwrap();
        let hosts = list.hosts.clone();
        enter.catalog.apply(Update::Hosts(list));
        let rows = |host: &Host| read_sessions(host, &json!({"host_id":host.host_id, "sessions":[
            {"session_id":"session:a"}]}), None).unwrap();
        // An SSH host without the app's forward gets no route; one with stale
        // rows only gets one that can keep a connection but never start one.
        enter.catalog.apply(Update::Sessions(hosts[1].clone(), Some(rows(&hosts[1]))));
        enter.catalog.apply(Update::Sessions(hosts[2].clone(), Some(rows(&hosts[2]))));
        enter.catalog.apply(Update::Sessions(hosts[2].clone(), None));
        let quiet = EnterRoute { host_id: "host:quiet".into(), endpoint: "quiet".into(), tunnel: None,
                                 hosts: vec![hosts[2].clone()], live: false };
        assert_eq!(enter.catalog.enter_routes(), [quiet.clone()]);
        // The app becomes known; the next fresh inventory keeps connections from here on.
        enter.catalog.enter_owner = Some((enter.rex.clone(), enter.app.clone()));
        enter.catalog.apply(Update::Sessions(hosts[0].clone(), Some(rows(&hosts[0]))));
        let routes = enter.catalog.enter_routes();
        assert_eq!(routes, [EnterRoute { host_id: "host:build".into(), endpoint: "build".into(), tunnel: None,
                                         hosts: vec![hosts[0].clone()], live: true }, quiet]);
        assert!(enter.catalog.connections.wait_ready("host:build"));
        assert!(!enter.catalog.connections.wait_ready("host:quiet"));
        // The same inventory again only touches it.
        enter.catalog.apply(Update::Sessions(hosts[0].clone(), Some(rows(&hosts[0]))));
        assert_eq!(enter.enter().unwrap()["served_by_parked_connection"], true);
        assert_eq!(std::fs::read_to_string(enter.dir.join("enter-pids")).unwrap().lines().count(), 1);
        // A complete listing that no longer declares the host closes it.
        enter.catalog.apply(Update::Hosts(host_list(&json!({"hosts":[{"label":"quiet","host_id":"host:quiet"}]}),
                                                    None).unwrap()));
        assert!(!enter.catalog.connections.wait_ready("host:build"));
    }

    #[cfg(any(target_os = "macos", target_os = "linux"))]
    #[test]
    fn changed_and_empty_hosts_release_cached_rows_proofs_and_enter_connections() {
        let mut enter = Enter::new("declaration");
        enter.catalog.enter_owner = Some((enter.rex.clone(), enter.app.clone()));
        let list = |endpoint: &str| host_list(&json!({"hosts":[
            {"label":"build", "host_id":"host:build", "endpoints":[endpoint]}
        ]}), None).unwrap();
        let host = list("tcp://a").hosts.remove(0);
        let live = json!({"host_id":"host:build","sessions":[{"session_id":"session:a"}]});
        for scenario in ["identity", "empty", "endpoint", "removed"] {
            enter.catalog.apply(Update::Hosts(list("tcp://a")));
            let rows = read_sessions(&host, &live, None).unwrap();
            enter.catalog.apply(Update::Sessions(host.clone(), Some(rows)));
            enter.cached("client:old");
            assert!(enter.catalog.connections.wait_ready("host:build"));
            assert!(enter.catalog.hints.contains_key(&host));
            let change = match scenario {
                "identity" => {
                    let other = json!({"host_id":"host:replacement","sessions":[{"session_id":"session:a"}]});
                    let (sender, updates) = mpsc::channel();
                    let inventory = read_inventory(&host, &other, None, &[]);
                    assert!(publish_sessions(&sender, host.clone(), vec![], inventory).is_none());
                    updates.try_recv().unwrap()
                }
                "empty" => Update::Sessions(host.clone(), Some(vec![])),
                "endpoint" => Update::Hosts(list("tcp://b")),
                _ => Update::Hosts(HostList { hosts: vec![], complete: true }),
            };
            assert!(enter.catalog.apply(change), "{scenario}");
            assert_eq!(enter.catalog.sessions().count(), 0, "{scenario}");
            assert!(!enter.catalog.hints.contains_key(&host), "{scenario}");
            assert!(!enter.catalog.connections.wait_ready("host:build"), "{scenario}");
            assert_eq!(enter.found(), Found::Miss(Miss::NoEntry), "{scenario}");
        }
    }

    /// M-798: one failed inventory never closes a working Enter connection. A
    /// host's own timeout, then a failed discovery, leave its rows stale; the
    /// next opens touch the same process, and it still serves Enter.
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    #[test]
    fn a_failed_inventory_keeps_the_hosts_enter_connection() {
        let mut enter = Enter::new("stale-rows");
        enter.cached("client:old");
        enter.catalog.enter_owner = Some((enter.rex.clone(), enter.app.clone()));
        let list = host_list(&json!({"hosts":[{"label":"build","host_id":"host:build"}]}), None).unwrap();
        let host = list.hosts[0].clone();
        enter.catalog.apply(Update::Hosts(list));
        let rows = read_sessions(&host, &json!({"host_id":"host:build", "sessions":[{"session_id":"session:a"}]}),
                                 None).unwrap();
        enter.catalog.apply(Update::Sessions(host.clone(), Some(rows.clone())));
        assert!(enter.catalog.connections.wait_ready("host:build"));
        for failure in [Update::Sessions(host.clone(), None), Update::DiscoveryFailed] {
            enter.catalog.apply(failure);
            assert!(enter.catalog.sessions().all(|row| row.stale));
            // What the next open's refresh does first.
            enter.catalog.ensure_enter_connections();
            assert!(enter.catalog.connections.wait_ready("host:build"), "stale rows closed the connection");
        }
        assert_eq!(enter.enter().unwrap()["served_by_parked_connection"], true);
        enter.catalog.apply(Update::Sessions(host, Some(rows)));
        assert_eq!(enter.enter().unwrap()["served_by_parked_connection"], true);
        assert_eq!(enter.routes(), ["parked", "parked"]);
        assert_eq!(std::fs::read_to_string(enter.dir.join("enter-pids")).unwrap().lines().count(), 1);
    }

    /// M-798: when the Enter connection's own server link is gone, the commit
    /// fails before `client.perform`, and the same Enter is served once on the
    /// one-shot CLI (2.1(5)). After the perform, a lost link stays terminal.
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    #[test]
    fn a_connection_lost_before_dispatch_is_served_one_shot_in_the_same_enter() {
        let mut enter = Enter::new("lost");
        enter.park();
        enter.cached("client:old");
        enter.reply(1, json!({"error":"reading API control: failed to read frame header: EOF", "outcome":"none",
                              "connection_lost":true}));
        let activated = enter.enter().unwrap();
        assert_eq!((activated["served_by_parked_connection"].as_bool(), activated["client_source"].as_str()),
                   (Some(false), Some("cache")), "{activated}");
        assert_eq!(enter.routes(), ["parked", "oneshot"]);
        let commits = enter.commits();
        assert_eq!(commits.len(), 2);
        assert_eq!(commits[0], commits[1], "the resend is the same commit");
        assert!(enter.lookups().is_empty());

        // The perform may have reached the Mac: unknown, and nothing is resent.
        enter.park();
        enter.reply(3, json!({"error":"reading API control: EOF", "outcome":"unknown", "connection_lost":true}));
        assert_eq!(enter.enter().unwrap_err().outcome, Some("unknown"));
        // A classified perform answer with a code is the server's own: never resent either.
        enter.park();
        enter.reply(4, json!({"error":"Rex RPC code=refused", "code":"refused", "outcome":"none",
                              "connection_lost":true}));
        assert_eq!(enter.enter().unwrap_err().outcome, Some("none"));
        assert_eq!(enter.routes(), ["parked", "oneshot", "parked", "parked"]);
        assert_eq!(enter.catalog.take_notice(), None);
    }

    /// M-798: a connection whose process ended while idle takes no byte of the
    /// next commit, so that Enter goes one-shot: one commit per Enter.
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    #[test]
    fn an_enter_connection_that_exited_while_idle_sends_the_next_enter_one_shot() {
        let mut enter = Enter::new("exited");
        enter.park();
        enter.cached("client:old");
        std::fs::write(enter.dir.join("exit.1"), "").unwrap();
        assert_eq!(enter.enter().unwrap()["served_by_parked_connection"], true);
        thread::sleep(Duration::from_millis(200));
        assert_eq!(enter.enter().unwrap()["served_by_parked_connection"], false);
        assert_eq!(enter.routes(), ["parked", "oneshot"]);
        assert_eq!(enter.commits().len(), 2);
    }

    /// Two declarations of one host through one forward share its route.
    #[cfg(target_os = "macos")]
    #[test]
    fn declarations_sharing_a_forward_share_one_enter_route() {
        use std::os::unix::fs::PermissionsExt;
        let dir = std::env::temp_dir().join(format!("imux-fwd-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir(&dir).unwrap();
        let socket = dir.join("0123456789abcdef.sock");
        let _listener = std::os::unix::net::UnixListener::bind(&socket).unwrap();
        std::fs::set_permissions(&socket, std::fs::Permissions::from_mode(0o600)).unwrap();
        let list = host_list(&json!({"hosts":[
            {"label":"krootabulon","host_id":"host:k","endpoints":["ssh://k"]},
            {"label":"k-alias","host_id":"host:k","endpoints":["ssh://k"]}
        ]}), None).unwrap();
        let hosts = list.hosts.clone();
        let mut catalog = RemoteCatalog::default();
        catalog.apply(Update::Hosts(list));
        for host in &hosts {
            let mut rows = read_sessions(host, &json!({"host_id":"host:k","sessions":[{"session_id":"session:a"}]}),
                                         None).unwrap();
            rows[0].info.tunnel = Some(socket.clone());
            catalog.apply(Update::Sessions(host.clone(), Some(rows)));
        }
        let routes = catalog.enter_routes();
        assert_eq!(routes.len(), 1, "{routes:?}");
        assert_eq!((routes[0].endpoint.as_str(), routes[0].tunnel.as_deref()), (socket.to_str().unwrap(), Some(&*socket)));
        let mut labels: Vec<_> = routes[0].hosts.iter().map(|host| host.label.as_str()).collect();
        labels.sort_unstable();
        assert_eq!(labels, ["k-alias", "krootabulon"]);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn at_most_three_recent_notices_reach_the_next_open() {
        let mut catalog = RemoteCatalog::default();
        for n in 1..=5 {
            catalog.push_notice(format!("notice {n}"));
        }
        assert_eq!(catalog.take_notice().as_deref(), Some("notice 3 · notice 4 · notice 5"));
        assert_eq!(catalog.take_notice(), None);
        // A notice older than its lifetime is dropped unseen.
        if let Some(at) = Instant::now().checked_sub(NOTICE_LIFETIME + Duration::from_secs(1)) {
            catalog.notices.0.lock().unwrap().push_back(Notice { text: "stale".into(), at });
            catalog.push_notice("fresh".into());
            assert_eq!(catalog.take_notice().as_deref(), Some("fresh"));
            catalog.notices.0.lock().unwrap().push_back(Notice { text: "stale".into(), at });
            assert_eq!(catalog.take_notice(), None);
        }
    }

    /// The home server's lookup action for the two-step tests: records each
    /// exchange; `take` answers `taken` (the proof, or the action's own failure).
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    struct Staging {
        calls: Vec<(String, Value)>,
        taken: Value,
    }

    #[cfg(any(target_os = "macos", target_os = "linux"))]
    impl Staging {
        fn new(id: &str) -> Self {
            Self { calls: Vec::new(), taken: json!({"result":{"client_id":id}}) }
        }

        fn exchange(&mut self, action: &str, args: Value) -> Exchange {
            let take = args["phase"] == "take";
            self.calls.push((action.to_owned(), args));
            if take { Exchange::Done(self.taken.clone()) } else { Exchange::Done(json!({"client_actions":[]})) }
        }

        fn phases(&self) -> Vec<(String, String)> {
            self.calls.iter().map(|(action, args)| (action.clone(), args["phase"].as_str().unwrap().to_owned())).collect()
        }
    }

    #[cfg(any(target_os = "macos", target_os = "linux"))]
    fn identify(pending: Activation) -> Box<PendingIdentify> {
        match pending {
            Activation::Identify(pending) => pending,
            Activation::Done(result) => panic!("expected the resident picker's lookup, got {result:?}"),
        }
    }

    #[cfg(any(target_os = "macos", target_os = "linux"))]
    fn done(activation: Activation) -> Result<Value, ActivationFailure> {
        match activation {
            Activation::Done(result) => result,
            Activation::Identify(_) => panic!("a second lookup in one Enter"),
        }
    }

    /// M-796: with the resident picker, an Enter that needs a lookup starts no
    /// process. It stages the explicit action, replies `identify_remote`, and the
    /// picker's result resumes it: `take`, seed, then the commit.
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    #[test]
    fn the_resident_picker_runs_an_enter_time_lookup_in_two_steps() {
        let mut enter = Enter::new("native-inline");
        let mut staging = Staging::new("client:proven");
        let mut home = |action: &str, args: Value, _: Duration, fallback: Fallback| {
            assert_eq!(fallback, Fallback::Cli, "an Enter never defers its staging");
            staging.exchange(action, args)
        };
        let pending = identify(enter.enter_native(&mut home));
        let token = pending.token().to_owned();
        let reply = pending.reply(9);
        assert_eq!((&reply["type"], &reply["token"], &reply["pid"], &reply["birth"]),
                   (&json!("identify_remote"), &json!(token), &json!(enter.app.pid), &json!(enter.app.birth)));
        // The picker's Apple Event may take what is left before the commit minimum, at most 12 s.
        let timeout = reply["timeout_ms"].as_u64().unwrap();
        assert!(timeout > 11_000 && timeout <= 12_000, "{reply}");
        assert_eq!(pending.session(), &enter.session);
        // Nothing was committed and no lookup process ran.
        assert!(enter.commits().is_empty() && enter.lookups().is_empty());
        let activated = done(complete_identify_with(pending, &json!({"identified":true}), false, &mut enter.catalog, &mut home))
            .unwrap();
        assert_eq!((activated["client_source"].as_str(), activated["prepared_client_used"].as_bool()),
                   (Some("inline"), Some(false)));
        assert!(activated["timing_ms"]["lookup"].as_f64().unwrap() > 0.0, "{activated}");
        let commits = enter.commits();
        assert_eq!(commits.len(), 1);
        assert_eq!((commits[0]["client_id"].as_str(), commits[0]["check_attached"].as_bool()),
                   (Some("client:proven"), Some(false)));
        assert_eq!(staging.phases(), [(focus::IDENTIFY_ACTION.to_owned(), "prepare".to_owned()),
                                      (focus::IDENTIFY_ACTION.to_owned(), "take".to_owned())]);
        assert_eq!((&staging.calls[0].1["token"], &staging.calls[1].1["token"]), (&json!(token), &json!(token)));
        assert_eq!(staging.calls[0].1["session_id"], "session:a");
        // The proof is kept: the next Enter uses it with no lookup.
        let mut home = |_: &str, _: Value, _: Duration, _: Fallback| -> Exchange { panic!("a cached Enter staged a lookup") };
        assert_eq!(done(enter.enter_native(&mut home)).unwrap()["client_source"], "cache");
        assert!(enter.lookups().is_empty());
        // A row gone since the first step commits nothing, and still keeps the proof.
        let mut enter = Enter::new("native-gone");
        let mut staging = Staging::new("client:kept");
        let mut home = |action: &str, args: Value, _: Duration, _: Fallback| staging.exchange(action, args);
        let pending = identify(enter.enter_native(&mut home));
        let failure = done(complete_identify_with(pending, &json!({"identified":true}), true, &mut enter.catalog,
                                                  &mut home)).unwrap_err();
        assert_eq!(failure.outcome, Some("none"));
        assert!(enter.commits().is_empty());
        assert_eq!(enter.found(), Found::Cache("client:kept".into()));
    }

    #[cfg(any(target_os = "macos", target_os = "linux"))]
    #[test]
    fn a_failed_two_step_lookup_commits_nothing_and_keeps_the_actions_own_message() {
        let mut enter = Enter::new("native-failed");
        // The Apple Event failed after the action ran: take returns the action's own failure.
        let mut staging = Staging::new("unused");
        staging.taken = json!({"result":{"error":"The Rex host changed. Refresh the picker."}});
        let mut home = |action: &str, args: Value, _: Duration, _: Fallback| staging.exchange(action, args);
        let pending = identify(enter.enter_native(&mut home));
        let failure = done(complete_identify_with(pending, &json!({"error":"Rex automation failed (-10000)."}),
                                                  false, &mut enter.catalog, &mut home)).unwrap_err();
        assert_eq!((failure.message.as_str(), failure.outcome), ("build: The Rex host changed. Refresh the picker.", Some("none")));
        // The action never ran (take fails): the Apple Event's own error.
        let mut home = |_: &str, args: Value, _: Duration, _: Fallback| {
            if args["phase"] == "take" { Exchange::Failed("The remote picker request changed. Reopen the picker.".into()) }
            else { Exchange::Done(json!({"client_actions":[]})) }
        };
        let pending = identify(enter.enter_native(&mut home));
        let failure = done(complete_identify_with(pending,
            &json!({"error":"Allow Automation access to Rex in System Settings → Privacy & Security → Automation."}),
            false, &mut enter.catalog, &mut home)).unwrap_err();
        assert!(failure.message.starts_with("build: Allow Automation access"), "{}", failure.message);
        assert_eq!(failure.outcome, Some("none"));
        // A staging that fails ends the Enter before the picker is asked.
        let mut home = |_: &str, _: Value, _: Duration, _: Fallback| Exchange::Failed("Rex CLI: no such action".into());
        let failure = done(enter.enter_native(&mut home)).unwrap_err();
        assert_eq!((failure.message.as_str(), failure.outcome), ("build: Rex CLI: no such action", Some("none")));
        assert!(enter.commits().is_empty() && enter.lookups().is_empty());
    }

    #[cfg(any(target_os = "macos", target_os = "linux"))]
    #[test]
    fn attachment_misses_and_stale_ids_go_through_the_same_two_steps() {
        // A failed attachment check sent nothing: the lookup runs in the picker, then one commit.
        let mut enter = Enter::new("native-attach");
        let key = enter.key();
        enter.catalog.clients.seed(&key, None, "client:old", "session:other");
        enter.reply(1, json!({"error":"not attached", "not_attached":true, "outcome":"none"}));
        let mut staging = Staging::new("client:old");
        let mut home = |action: &str, args: Value, _: Duration, _: Fallback| staging.exchange(action, args);
        let pending = identify(enter.enter_native(&mut home));
        let activated = done(complete_identify_with(pending, &json!({"identified":true}), false, &mut enter.catalog, &mut home))
            .unwrap();
        assert_eq!(activated["client_source"], "attach_miss");
        assert_eq!(enter.commits().iter().map(|c| c["check_attached"].as_bool().unwrap()).collect::<Vec<_>>(), [true, false]);

        // `not_found` for a cached id: a fresh proof with another id, then one recommit.
        let not_found = json!({"error":"Rex RPC code=not_found: no client", "code":"not_found",
                               "stale_client":true, "outcome":"none"});
        for (fresh, recommitted) in [("client:new", true), ("client:old", false)] {
            let mut enter = Enter::new(if recommitted { "native-retry-new" } else { "native-retry-same" });
            enter.cached("client:old");
            enter.reply(1, not_found.clone());
            let mut staging = Staging::new(fresh);
            let mut home = |action: &str, args: Value, _: Duration, _: Fallback| staging.exchange(action, args);
            let pending = identify(enter.enter_native(&mut home));
            let result = done(complete_identify_with(pending, &json!({"identified":true}), false, &mut enter.catalog, &mut home));
            let commits = enter.commits();
            if recommitted {
                assert_eq!(result.unwrap()["client_source"], "retry");
                assert_eq!(commits.iter().map(|c| c["client_id"].as_str().unwrap()).collect::<Vec<_>>(),
                           ["client:old", "client:new"]);
            } else {
                // The same id answered: the app itself said not_found, and nothing more is sent.
                let failure = result.unwrap_err();
                assert_eq!(failure.outcome, Some("unknown"));
                assert_eq!(commits.len(), 1);
            }
            assert!(enter.lookups().is_empty());
        }
    }

    /// A retry's first `client.perform` was delivered: a row gone by the second
    /// step still says the switch may happen, unless the fresh proof shows the
    /// old id was stale (R3, 2.1(5)). Nothing more is sent either way.
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    #[test]
    fn a_retry_whose_row_is_gone_is_unknown_unless_the_old_id_is_proven_stale() {
        let not_found = json!({"error":"Rex RPC code=not_found: no client", "code":"not_found",
                               "stale_client":true, "outcome":"none"});
        for (fresh, outcome) in [("client:old", "unknown"), ("client:new", "none")] {
            let mut enter = Enter::new(&format!("native-retry-gone-{outcome}"));
            enter.cached("client:old");
            enter.reply(1, not_found.clone());
            let mut staging = Staging::new(fresh);
            let mut home = |action: &str, args: Value, _: Duration, _: Fallback| staging.exchange(action, args);
            let pending = identify(enter.enter_native(&mut home));
            let failure = done(complete_identify_with(pending, &json!({"identified":true}), true, &mut enter.catalog,
                                                      &mut home)).unwrap_err();
            assert_eq!(failure.outcome, Some(outcome), "{}", failure.message);
            assert_eq!(enter.commits().len(), 1);
            // The fresh proof is kept either way.
            assert_eq!(enter.found(), Found::Cache(fresh.into()));
        }
    }

    /// The forward replaced while the picker ran the lookup: the proof belongs to
    /// the app's previous connection, so nothing is kept or committed, as on the
    /// process path and for a background answer.
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    #[test]
    fn a_forward_replaced_between_the_two_steps_keeps_and_commits_nothing() {
        let mut enter = Enter::new("native-forward");
        let forward = enter.dir.join("forward.sock");
        std::fs::write(&forward, "").unwrap();
        enter.session.tunnel = Some(forward.clone());
        let mut staging = Staging::new("client:old-connection");
        let mut home = |action: &str, args: Value, _: Duration, _: Fallback| staging.exchange(action, args);
        let pending = identify(enter.enter_native(&mut home));
        std::fs::write(enter.dir.join("spare"), "").unwrap();
        std::fs::remove_file(&forward).unwrap();
        std::fs::rename(enter.dir.join("spare"), &forward).unwrap();
        let failure = done(complete_identify_with(pending, &json!({"identified":true}), false, &mut enter.catalog,
                                                  &mut home)).unwrap_err();
        assert_eq!((failure.message.as_str(), failure.outcome), (format!("build: {FORWARD_REPLACED}").as_str(), Some("none")));
        assert!(enter.commits().is_empty());
        let key = enter.key();
        assert_eq!(enter.catalog.clients.get(&key, socket_identity(Some(&forward)), "session:a", Instant::now()),
                   Found::Miss(Miss::NoEntry));
        // An unchanged forward keeps the proof under it.
        let pending = identify(enter.enter_native(&mut home));
        assert!(done(complete_identify_with(pending, &json!({"identified":true}), false, &mut enter.catalog,
                                            &mut home)).is_ok());
        assert_eq!(enter.catalog.clients.get(&key, socket_identity(Some(&forward)), "session:a", Instant::now()),
                   Found::Cache("client:old-connection".into()));
    }

    #[cfg(any(target_os = "macos", target_os = "linux"))]
    #[test]
    fn the_second_step_keeps_the_enter_budget_it_started_with() {
        let mut enter = Enter::new("native-budget");
        enter.catalog.enter_budget = EnterBudget {
            total: Duration::from_millis(400),
            commit_min: Duration::from_millis(100),
            commit_cap: Duration::from_millis(400),
            retry_extra: Duration::from_millis(50),
        };
        let staging = std::cell::RefCell::new(Staging::new("client:late"));
        let mut home = |action: &str, args: Value, _: Duration, _: Fallback| staging.borrow_mut().exchange(action, args);
        let pending = identify(enter.enter_native(&mut home));
        assert!(pending.reply(1)["timeout_ms"].as_u64().unwrap() <= 300);
        // The picker answered after the lookups' share of the budget: no take, no commit.
        thread::sleep(Duration::from_millis(320));
        let failure = done(complete_identify_with(pending, &json!({"identified":true}), false, &mut enter.catalog, &mut home))
            .unwrap_err();
        assert_eq!((failure.message.as_str(), failure.outcome), (format!("build: {}", focus::TOO_SLOW).as_str(), Some("none")));
        assert_eq!(staging.borrow().phases().len(), 1);
        assert!(enter.commits().is_empty());
        // Too little left to stage: the Enter ends before the picker is asked.
        enter.catalog.enter_budget.total = Duration::from_millis(90);
        let failure = done(enter.enter_native(&mut home)).unwrap_err();
        assert_eq!(failure.outcome, Some("none"));
        assert_eq!(staging.borrow().phases().len(), 1);
    }

    #[cfg(any(target_os = "macos", target_os = "linux"))]
    #[test]
    fn a_session_the_app_cannot_find_is_looked_up_before_the_next_commit() {
        let mut enter = Enter::new("missing");
        enter.cached("client:old");
        enter.reply(1, json!({"error":"Rex RPC code=internal: SessionNotFoundOnServerError", "code":"internal",
                              "outcome":"none"}));
        assert_eq!(enter.enter().unwrap_err().outcome, Some("none"));
        assert_eq!(enter.lookups().len(), 0);
        assert_eq!(enter.found(), Found::Miss(Miss::NeedsLookup));
        enter.ids.lock().unwrap().push_back("client:old".into());
        assert_eq!(enter.enter().unwrap()["client_source"], "inline");
        assert_eq!((enter.commits().len(), enter.lookups().len()), (2, 1));
        assert_eq!(enter.found(), Found::Cache("client:old".into()));
        // Any other internal failure happened inside the app and may have acted.
        enter.reply(3, json!({"error":"Rex RPC code=internal: crashed", "code":"internal", "outcome":"unknown"}));
        assert_eq!(enter.enter().unwrap_err().outcome, Some("unknown"));
        assert_eq!(enter.found(), Found::Cache("client:old".into()));
    }

    #[cfg(any(target_os = "macos", target_os = "linux"))]
    #[test]
    fn one_budget_bounds_the_lookups_and_commits_of_an_enter() {
        // Short, but long enough to start a shell on a loaded machine.
        let budget = EnterBudget {
            total: Duration::from_millis(2000), commit_min: Duration::from_millis(1000),
            commit_cap: Duration::from_millis(1500), retry_extra: Duration::from_millis(3000),
        };
        // A lookup that outlasts its share leaves too little time to commit.
        let mut enter = Enter::new("budget-lookup");
        enter.catalog.enter_budget = budget;
        *enter.lookup_delay.lock().unwrap() = Duration::from_millis(1200);
        enter.ids.lock().unwrap().push_back("client:slow".into());
        let started = Instant::now();
        let failure = enter.enter().unwrap_err();
        assert_eq!((failure.outcome, failure.message.as_str()), (Some("none"), focus::TOO_SLOW));
        assert!(started.elapsed() < Duration::from_secs(3));
        assert_eq!(enter.commits().len(), 0);
        // The id is cached, so the next Enter is quick.
        assert_eq!(enter.found(), Found::Cache("client:slow".into()));
        // not_found with too little time left for a lookup and a recommit.
        let mut enter = Enter::new("budget-retry");
        enter.catalog.enter_budget = budget;
        enter.cached("client:old");
        enter.reply(1, json!({"error":"Rex RPC code=not_found", "code":"not_found", "stale_client":true, "outcome":"none"}));
        enter.ids.lock().unwrap().push_back("client:new".into());
        let failure = enter.enter().unwrap_err();
        assert_eq!(failure.outcome, Some("unknown"));
        assert_eq!((enter.commits().len(), enter.lookups().len()), (1, 0), "{}", failure.message);
    }

    #[cfg(any(target_os = "macos", target_os = "linux"))]
    #[test]
    fn app_labels_choose_the_live_alias_and_limit_background_lookups() {
        let mut enter = Enter::new("app-labels");
        let (app, context) = (enter.app.clone(), enter.context.clone());
        let list = host_list(&json!({"hosts":[{"label":"build"}, {"label":"build-app"}, {"label":"other"}]}), None).unwrap();
        let [cli, connected, other] = &list.hosts[..] else { unreachable!() };
        let inventory = |host: &Host, id: &str| Update::Sessions(host.clone(), Some(read_sessions(
            host, &json!({"host_id":id, "sessions":[{"session_id":"session:a"}]}), None).unwrap()));
        // Even when the CLI alias answers first, only request a lookup for
        // the name in this Mac's action. An unrelated host keeps its own row.
        let catalog = &mut enter.catalog;
        catalog.set_app_context(Some(&app), &context, Some(r#"["build-app"]"#));
        catalog.apply(inventory(cli, "host:build"));
        catalog.apply(inventory(other, "host:other"));
        catalog.prefill_clients(&app, &context, None, &[]);
        catalog.apply(inventory(connected, "host:build"));
        let labels = |catalog: &RemoteCatalog| catalog.sessions().map(|s| s.info.host.clone()).collect::<Vec<_>>();
        assert_eq!(labels(catalog), ["build-app", "other"]);
        let key = |host: &Host| ClientKey { host: host.label.clone(), ..ClientKey::new(&app, &enter.session, &context) };
        enter.ids.lock().unwrap().push_back("client:on-build".into());
        catalog.prefill_clients(&app, &context, None, &[]);
        let until = Instant::now() + Duration::from_secs(3);
        assert_eq!(catalog.clients.wait(&key(cli), until).0, "none");
        assert_eq!(catalog.clients.wait(&key(connected), until).0, "ready");
        assert_eq!(enter.lookups.lock().unwrap().len(), 1);
        // An explicitly empty list suppresses preparation, while older
        // triggers without the hint keep their ordinary CLI behavior.
        catalog.set_app_context(Some(&app), &context, Some("[]"));
        catalog.prefill_clients(&app, &context, None, &[]);
        assert_eq!(catalog.clients.wait(&key(cli), until).0, "none");
        assert_eq!(catalog.clients.wait(&key(connected), until).0, "none");
        assert_eq!(labels(catalog), ["build", "other"]);
        catalog.set_app_context(Some(&app), &context, Some(r#"["build-app"]"#));
        catalog.apply(Update::Sessions(connected.clone(), None));
        assert_eq!(labels(catalog), ["build", "other"]);
        catalog.apply(inventory(connected, "host:build"));
        for absent in [None, Some("invalid")] {
            catalog.set_app_context(Some(&app), &context, absent);
            assert_eq!(labels(catalog), ["build", "other"]);
        }
    }

    #[cfg(any(target_os = "macos", target_os = "linux"))]
    #[test]
    fn prefill_follows_fresh_inventories_and_prefers_the_origin_then_recent_sessions() {
        let mut enter = Enter::new("prefill");
        let list = host_list(&json!({"hosts":[{"label":"build","host_id":"host:build"},
                                               {"label":"quiet","host_id":"host:quiet"}]}), None).unwrap();
        let hosts = list.hosts.clone();
        enter.catalog.apply(Update::Hosts(list));
        let rows = |host: &Host| read_sessions(host, &json!({"host_id":host.host_id, "sessions":[
            {"session_id":"session:a"}, {"session_id":"session:b"}, {"session_id":"session:c"}]}), None).unwrap();
        // Rows of an earlier refresh, or of the app's own catalog, prefill nothing.
        enter.catalog.refresh_generation = 1;
        enter.catalog.apply(Update::Sessions(hosts[0].clone(), Some(rows(&hosts[0]))));
        enter.catalog.apply(Update::Sessions(hosts[1].clone(), Some(rows(&hosts[1]))));
        enter.catalog.refresh_generation = 2;
        let (app, context) = (enter.app.clone(), enter.context.clone());
        enter.catalog.prefill_clients(&app, &context, None, &[]);
        assert_eq!(enter.lookups().len(), 0);
        // Only the host that answered in this refresh; the origin row wins.
        enter.catalog.apply(Update::Sessions(hosts[0].clone(), Some(rows(&hosts[0]))));
        enter.ids.lock().unwrap().push_back("client:mac-on-build".into());
        let origin = session_row_id("host:build", "session:c");
        let recent = session_row_id("host:build", "session:b");
        enter.catalog.prefill_clients(&app, &context, Some(&origin), &[&recent]);
        let key = enter.key();
        assert_eq!(enter.catalog.clients.wait(&key, Instant::now() + Duration::from_secs(3)).0, "ready");
        assert_eq!(enter.lookups(), [("session:c".to_owned(), true)]);
        // Once per key: no second lookup at the next poll or open.
        enter.catalog.prefill_clients(&app, &context, None, &[&recent]);
        assert_eq!(enter.lookups().len(), 1);
        // A recent visit beats the first row; the first row is the fallback.
        for (recent, expected) in [(vec![recent.as_str()], "session:b"), (vec![], "session:a")] {
            enter.catalog.clients.forget(&key);
            enter.ids.lock().unwrap().push_back("client:mac-on-build".into());
            enter.catalog.prefill_clients(&app, &context, None, &recent);
            assert_eq!(enter.catalog.clients.wait(&key, Instant::now() + Duration::from_secs(3)).0, "ready");
            assert_eq!(enter.lookups().last().unwrap().0, expected);
        }
    }
}
