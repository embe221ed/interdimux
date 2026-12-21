//! Experimental, UI-neutral JSON-lines service for the native macOS picker.
//!
//! Open/refresh collect the local workspace and start remote session discovery
//! in the background. A separate remote search index keeps local sessions and
//! projects indexed across host updates. Fixture mode cannot activate real targets.
//! A typed miss may request one bounded background zoxide inventory; queries
//! only poll its channel and match cached paths, never wait on that process.

use crate::model::{Snapshot, Target};
use crate::rex::{self, RexContext};
use nucleo::pattern::{CaseMatching, Normalization};
use nucleo::{Config, Nucleo};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::fs;
use std::io::{self, BufRead, Write};
use std::path::PathBuf;
use std::sync::mpsc::{self, Receiver, TryRecvError};
use std::thread::JoinHandle;
use std::sync::Arc;
use std::time::{Duration, Instant};

#[path = "mac_picker_actions.rs"]
mod actions;
#[path = "mac_picker_dashboard.rs"]
mod dashboard;
#[path = "mac_picker_directories.rs"]
mod directories;
#[path = "mac_picker_health.rs"]
mod health;
#[path = "mac_picker_index.rs"]
mod index;
#[path = "mac_picker_matches.rs"]
mod matches;
use matches::{Field::{Detail, Hidden, Name, Path as RowPath, Subtitle, Title}, Mapping};
#[path = "mac_picker_remote.rs"]
mod remote;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
enum SearchField {
    #[default]
    All,
    Name,
    Path,
    Command,
}

impl SearchField {
    fn requested(request: &Value, current: Self) -> Result<Self, String> {
        request
            .get("search_field")
            .map(|value| {
                value
                    .as_str()
                    .ok_or_else(|| "search_field must be a string".to_owned())
                    .and_then(Self::parse)
            })
            .transpose()
            .map(|field| field.unwrap_or(current))
    }
    fn parse(value: &str) -> Result<Self, String> {
        match value {
            "all" => Ok(Self::All),
            "name" => Ok(Self::Name),
            "path" => Ok(Self::Path),
            "command" => Ok(Self::Command),
            _ => Err("search_field must be all, name, path, or command".into()),
        }
    }
    fn column(self) -> usize {
        self as usize
    }
    fn label(self) -> &'static str {
        ["all", "name", "path", "command"][self.column()]
    }
}

// Keep the typed query intact for the UI. Only the part after a leading host
// selector goes to the matcher, independent of the selected search field.
#[derive(Clone, Copy, PartialEq, Eq)]
enum HostFilter<'a> {
    Any,
    Local,
    Remote(&'a str), // A bare r: or h: accepts every remote label.
}

impl<'a> HostFilter<'a> {
    fn parse(query: &'a str, scope: &str) -> (Self, &'a str) {
        let literal = (Self::Any, query);
        if scope == "directory" {
            return literal;
        }
        let start = query.trim_start();
        let Some(prefix @ ("l:" | "r:" | "h:")) = start.get(..2) else {
            return literal;
        };
        let rest = &start[2..];
        // A drive path such as r:\src is a normal search.
        if rest.starts_with(['/', '\\']) {
            return literal;
        }
        match prefix {
            "l:" => (Self::Local, rest.trim_start()),
            "r:" => (Self::Remote(""), rest.trim_start()),
            _ => {
                let (name, query) = match rest.chars().next() {
                    Some(quote @ ('"' | '\'')) => {
                        let quoted = &rest[1..];
                        quoted.split_once(quote).unwrap_or((quoted, ""))
                    }
                    _ => rest.split_once(char::is_whitespace).unwrap_or((rest, "")),
                };
                (Self::Remote(name), query.trim_start())
            }
        }
    }

    fn matches(self, row: &Candidate) -> bool {
        match self {
            Self::Any => true,
            Self::Local => row.remote_session.is_none(),
            Self::Remote(name) => row.remote_session.as_ref().is_some_and(|session| {
                name.is_empty() || session.host.eq_ignore_ascii_case(name)
                    || (!name.is_ascii() && session.host.chars().flat_map(char::to_lowercase)
                        .eq(name.chars().flat_map(char::to_lowercase)))
            }),
        }
    }
}

const MAX_ROWS: usize = 100;
const MAX_REQUEST: usize = 64 * 1024;
const MAX_QUERY: usize = 4096;
// Enough to bridge a prefix vs word-boundary match (6 points for `hu` in
// `hudi` vs `sui-hunt`), without overwhelming a substantially better match.
const SESSION_NAME_BONUS: u32 = 8;
const DISCOVER_CLIENTS: &str = r#"
local identity, identity_error = rex.call('server.whoami', {})
if not identity then error(identity_error, 0) end
local peer = identity.principal
-- run_script supplies the actual child identity. A forwarded Unix principal
-- alone does not prove that this companion and the app are on the same Mac.
if not peer or peer.kind ~= 'peer' or peer.transport ~= 'unix'
    or peer.pid ~= imux_collector_pid or peer.uid ~= imux_collector_uid
    or (peer.path ~= nil and (type(peer.path) ~= 'table' or next(peer.path) ~= nil)) then
  error('The native picker currently requires a direct local Rex server', 0)
end
local result, err = rex.call('client.list', { kinds = { 'app' } })
if not result then error(err, 0) end
return result, identity
"#;

#[derive(Clone, Debug, Default, PartialEq)]
struct Candidate {
    id: String,
    parent_id: Option<String>,
    kind: String,
    title: String,
    name: String,
    subtitle: String,
    detail: String,
    // Keep path identity literal through actions and directory resolution.
    // Only value()/preview output renders a safe display copy.
    path: String,
    current: bool,
    mapping: Mapping,
    search: String,
    name_search: String,
    command_search: String,
    target: Option<Target>,
    pane_target: Option<Target>,
    pane_id: Option<String>,
    combined: bool,
    agent_state: Option<String>,
    agent_name: Option<String>,
    operations: Vec<&'static str>,
    // Keep the warm main-list recents independent of explicit project browsing.
    main_recent: bool,
    directory_visible: bool,
    remote_session: Option<Arc<remote::RemoteSessionInfo>>,
    remote_stale: bool,
}

impl Candidate {
    fn attention(&self) -> bool {
        matches!(self.agent_state.as_deref(), Some("approve" | "input"))
    }

    fn in_scope(&self, scope: &str) -> bool {
        (scope == "all" && (self.kind != "directory" || self.main_recent))
            || (scope == self.kind && (self.kind != "directory" || self.directory_visible))
            || (scope == "pane" && self.combined)
            || (scope == "attention" && self.attention())
    }

    fn activation_target(&self) -> Option<&Target> {
        self.pane_target.as_ref().or(self.target.as_ref())
    }

    fn action_selection(&self) -> Option<actions::ActionSelection> {
        if self.remote_session.is_some() {
            return None;
        }
        Some(actions::ActionSelection {
            target: self.target.clone()?,
            pane_target: self.pane_target.clone(),
            title: self.title.clone(),
            name: self.name.clone(),
            path: self.path.clone(),
        })
    }

    fn available_operations(&self) -> Vec<&'static str> {
        if self.remote_session.is_some() {
            return Vec::new();
        }
        if self.kind == "directory" {
            return vec!["preview"];
        }
        // Fixture menus exercise the same capability rules, but these synthetic
        // identities never enter activation or dispatch: fixture requests are
        // rejected before resolving any action selection.
        let target = self.target.clone().unwrap_or_else(|| Target::Rex {
            session_id: if self.kind == "session" {
                self.id.clone()
            } else {
                "fixture:session".into()
            },
            window_id: match self.kind.as_str() {
                "window" => Some(self.id.clone()),
                "pane" => Some(
                    self.parent_id
                        .clone()
                        .unwrap_or_else(|| "fixture:window".into()),
                ),
                _ => None,
            },
            block_id: (self.kind == "pane").then(|| self.id.clone()),
        });
        let mut pane_target = self.pane_target.clone();
        if self.target.is_none() && self.combined {
            if let Target::Rex {
                session_id,
                window_id,
                ..
            } = &target
            {
                pane_target = self.pane_id.as_ref().map(|id| Target::Rex {
                    session_id: session_id.clone(),
                    window_id: window_id.clone(),
                    block_id: Some(id.clone()),
                });
            }
        }
        actions::available(&actions::ActionSelection {
            target,
            pane_target,
            title: String::new(),
            name: String::new(),
            path: String::new(),
        })
    }

    fn preview_target(&self, request: &Value) -> Result<Target, String> {
        let shown_id = |key: &str| match request.get(key) {
            None | Some(Value::Null) => Ok(None),
            Some(value) => value
                .as_str()
                .filter(|id| !id.is_empty())
                .map(Some)
                .ok_or("The preview row contains an invalid ID"),
        };
        if self.remote_session.is_some() || self.parent_id.as_deref() != shown_id("parent_id")? {
            return Err("The selected preview target moved; refresh the picker".into());
        }
        let mut target = self.target.clone().ok_or("Select a Rex target")?;
        if let Target::Rex { block_id, .. } = &mut target {
            let shown_pane = shown_id("pane_id")?;
            if self.kind == "window" {
                // A split can change the catalog before this request arrives.
                // Preserve the pane shown on the original combined row.
                *block_id = shown_pane.map(str::to_owned);
            } else if block_id.as_deref() != shown_pane {
                return Err("The selected preview pane changed; refresh the picker".into());
            }
        }
        Ok(target)
    }

    fn value(&self, context_only: bool) -> Value {
        let operations = if context_only {
            &[][..]
        } else {
            self.operations.as_slice()
        };
        let mut value = json!({"id":self.id,"kind":self.kind,"title":self.title,"name":self.name,
            "subtitle":self.subtitle,"path":display_path(&self.path),"current":self.current,
            "parent_id":self.parent_id,"context_only":context_only,
            "pane_id":self.pane_id,"combined":self.combined,"detail":self.detail,
            "agent_state":self.agent_state,"agent_name":self.agent_name,"attention":self.attention(),
            "actions":operations});
        if let Some(session) = &self.remote_session {
            value["host"] = json!(session.host);
            if self.kind == "session" {
                value["host_id"] = json!(session.host_id);
            }
            value["session_id"] = json!(session.session_id);
            value["stale"] = json!(self.remote_stale);
            if let Some(Target::Rex { window_id, block_id, .. }) = self.activation_target() {
                value["window_id"] = json!(window_id);
                value["block_id"] = json!(block_id);
            }
        }
        value
    }
}

#[derive(Default)]
struct Hierarchy {
    parents: Vec<Option<usize>>,
    children: Vec<Vec<usize>>,
    roots: Vec<usize>,
    preorder: Vec<usize>,
}

impl Hierarchy {
    fn build(rows: &[Candidate], ids: &HashMap<String, usize>) -> Result<Self, String> {
        let mut tree = Self {
            parents: vec![None; rows.len()],
            children: vec![Vec::new(); rows.len()],
            roots: Vec::new(),
            preorder: Vec::with_capacity(rows.len()),
        };
        for (index, row) in rows.iter().enumerate() {
            if let Some(parent_id) = &row.parent_id {
                let parent = *ids
                    .get(parent_id)
                    .ok_or_else(|| format!("Picker parent {parent_id} does not exist"))?;
                tree.parents[index] = Some(parent);
                tree.children[parent].push(index);
            } else {
                tree.roots.push(index);
            }
        }
        // Every edge must descend exactly one level. This also rules out cycles.
        for (index, parent) in tree.parents.iter().enumerate() {
            if let Some(parent) = parent {
                if !matches!(
                    (rows[*parent].kind.as_str(), rows[index].kind.as_str()),
                    ("session", "window") | ("window", "pane")
                ) {
                    return Err("Picker parents must follow session → window → pane".into());
                }
            }
        }
        let mut stack: Vec<usize> = tree.roots.iter().rev().copied().collect();
        while let Some(index) = stack.pop() {
            tree.preorder.push(index);
            stack.extend(tree.children[index].iter().rev().copied());
        }
        Ok(tree)
    }
}

#[derive(Default)]
struct LazyProjects {
    paths: Option<Vec<String>>,
    receiver: Option<Receiver<Vec<String>>>,
    worker: Option<JoinHandle<()>>,
}

impl LazyProjects {
    fn start(&mut self) {
        if self.paths.is_some() || self.receiver.is_some() {
            return;
        }
        let (sender, receiver) = mpsc::channel();
        match std::thread::Builder::new()
            .name("imux-zoxide-inventory".into())
            .spawn(move || { let _ = sender.send(crate::projects::zoxide_inventory()); })
        {
            Ok(worker) => {
                self.receiver = Some(receiver);
                self.worker = Some(worker);
            }
            Err(_) => self.paths = Some(Vec::new()),
        }
    }

    fn poll(&mut self) -> bool {
        let completed = self.receiver.as_ref().and_then(|receiver| match receiver.try_recv() {
            Ok(paths) => Some(paths),
            Err(TryRecvError::Disconnected) => Some(Vec::new()),
            Err(TryRecvError::Empty) => None,
        });
        if let Some(paths) = completed {
            self.paths = Some(paths);
            self.receiver = None;
            if let Some(worker) = self.worker.take() { let _ = worker.join(); }
            return true;
        }
        false
    }
}

impl Drop for LazyProjects {
    fn drop(&mut self) {
        // The optional worker has its own bounded child deadline. Join on
        // normal shutdown so its process group is killed/reaped before exit.
        if let Some(worker) = self.worker.take() { let _ = worker.join(); }
    }
}

struct RemoteOrigin {
    host: String,
    host_id: Option<String>,
    session_id: String,
    window_id: Option<String>,
    block_id: Option<String>,
}

#[derive(Clone, PartialEq)]
enum SessionVisit {
    Row(String),
    // The Mac can use a private server name. Keep that name with the ID
    // until host discovery can resolve them to a stable catalog row.
    FromServer { server: String, session_id: String },
}

impl SessionVisit {
    fn origin(context: &RexContext, remote: Option<&RemoteOrigin>) -> Option<Self> {
        if let Some(origin) = remote {
            if let Some(host_id) = &origin.host_id {
                return Some(Self::Row(remote::session_row_id(host_id, &origin.session_id)));
            }
            Some(Self::FromServer {
                server: origin.host.to_ascii_lowercase(),
                session_id: origin.session_id.clone(),
            })
        } else {
            (!context.session_id.is_empty()).then(|| Self::Row(context.session_id.clone()))
        }
    }

    fn remote(&self) -> bool {
        match self {
            Self::Row(id) => id.starts_with("remote:"),
            Self::FromServer { .. } => true,
        }
    }

    fn resolve(&mut self, catalog: &remote::RemoteCatalog) {
        let Self::FromServer { server, session_id } = self else { return };
        if let Some(session) = catalog.origin_session(server, session_id) {
            *self = Self::Row(session.row_id());
        }
    }
}

struct Picker {
    fixture: Option<PathBuf>,
    defaults: RexContext,
    context: Option<RexContext>,
    preview_connection: rex::PreviewConnection,
    // One resident Rex connection for open and Cmd+R collection (M-813).
    local: crate::rex_local::LocalRex,
    // How the last Cmd+R collection was served.
    refresh_timing_ms: Value,
    local_host_id: Option<String>,
    local_app: Option<remote::LocalApp>,
    pending_remote_reveal: Option<(u64, Arc<remote::RemoteSessionInfo>)>,
    // An Enter waiting for the resident picker's lookup (M-796): its activate
    // id, the row, and the Enter itself.
    pending_remote_identify: Option<(u64, String, Box<remote::PendingIdentify>)>,
    remote_catalog: remote::RemoteCatalog,
    remote_origin: Option<RemoteOrigin>,
    include_remote: bool,
    native_catalog: bool,
    // The resident picker runs client lookups itself (`open.native_lookup`, M-796).
    native_lookup: bool,
    snapshot: Option<Snapshot>,
    lazy_projects: LazyProjects,
    projects_indexed: bool,
    preferred_session_id: Option<String>,
    // The on-host MRU cannot represent a transition between Rex servers.
    // Keep the native app's observed origins and confirmed switches per client.
    visits: HashMap<String, Vec<SessionVisit>>,
    rows: Vec<Candidate>,
    by_id: HashMap<String, usize>,
    hierarchy: Hierarchy,
    attention_count: usize,
    directories: directories::Browser,
    matcher: Nucleo<usize>,
    remote_matcher: Option<Nucleo<usize>>,
    // Independent of the selected host, search text, scope and row limit.
    remote_hosts: Vec<String>,
    local_len: usize,
    directory_count: usize,
    ranking_matcher: nucleo::Matcher,
    matcher_query: String,
    matcher_field: SearchField,
    search_field: SearchField,
    query: String,
    scope: String,
    opened: bool,
    allow_create: bool,
    create_generation: u64,
    pending_create: Option<(String, String)>,
    open_timing_ms: Value,
    // True until this process has served its first successful open (cold helper).
    first_open: bool,
    dashboard: Value,
    action_filter: String,
}

fn empty_context() -> RexContext {
    RexContext {
        server: None,
        client_id: String::new(),
        session_id: String::new(),
        window_id: String::new(),
        block_id: String::new(),
        picker_block_id: None,
        origin_zoomed_block_id: None,
        snapshot_file: None,
        result_file: None,
    }
}

impl Picker {
    fn new(fixture: Option<PathBuf>, defaults: RexContext) -> Self {
        Self {
            fixture,
            defaults,
            context: None,
            preview_connection: Default::default(),
            local: crate::rex_local::LocalRex::from_env(),
            refresh_timing_ms: json!({}),
            local_host_id: None,
            local_app: None,
            pending_remote_reveal: None,
            pending_remote_identify: None,
            remote_catalog: remote::RemoteCatalog::default(),
            remote_origin: None,
            include_remote: false,
            native_catalog: false,
            native_lookup: false,
            snapshot: None,
            lazy_projects: LazyProjects::default(),
            projects_indexed: false,
            preferred_session_id: None,
            visits: HashMap::new(),
            rows: Vec::new(),
            by_id: HashMap::new(),
            hierarchy: Hierarchy::default(),
            attention_count: 0,
            directories: directories::Browser::default(),
            matcher: index::matcher(4),
            remote_matcher: None,
            remote_hosts: Vec::new(),
            local_len: 0,
            directory_count: 0,
            ranking_matcher: nucleo::Matcher::new(Config::DEFAULT),
            matcher_query: String::new(),
            matcher_field: SearchField::All,
            search_field: SearchField::All,
            query: String::new(),
            scope: "all".into(),
            opened: false,
            allow_create: true,
            create_generation: 0,
            pending_create: None,
            open_timing_ms: json!({}),
            first_open: true,
            dashboard: dashboard::counts(&[], 0),
            action_filter: String::new(),
        }
    }

    fn open(&mut self, request: &Value) -> Result<(), String> {
        let started = Instant::now();
        // A failed reopen must not leave activation pointed at the previous
        // app client, even if its old rows remain visible in the frontend.
        self.opened = false;
        self.preview_connection = rex::PreviewConnection::Closed;
        self.context = None;
        self.local_app = None;
        self.pending_remote_reveal = None;
        self.pending_remote_identify = None;
        self.remote_origin = None;
        self.include_remote = self.fixture.is_none() && request["preview_only"] != true;
        self.native_catalog = self.include_remote && request["native_catalog"] == true;
        self.native_lookup = false;
        self.snapshot = None;
        self.projects_indexed = false;
        self.preferred_session_id = None;
        self.query.clear();
        self.scope = "all".into();
        self.search_field = SearchField::All;
        self.action_filter.clear();
        self.directories = directories::Browser::default();
        self.allow_create = true;
        self.pending_create = None;
        self.open_timing_ms = json!({});
        if let Some(path) = &self.fixture {
            let rows = read_fixture(path)?;
            self.directories.fixture_catalog = rows
                .iter()
                .filter(|row| row.kind == "directory")
                .cloned()
                .collect();
            let index_started = Instant::now();
            self.replace(rows)?;
            self.open_timing_ms["index"] = json!(millis(index_started));
        } else {
            let mut context = self.defaults.clone();
            if let Some(value) = request.get("context") {
                if !value.is_object() {
                    return Err("open.context must be an object".into());
                }
                for (key, dest) in [
                    ("client_id", &mut context.client_id),
                    ("session_id", &mut context.session_id),
                    ("window_id", &mut context.window_id),
                    ("block_id", &mut context.block_id),
                ] {
                    if let Some(value) = value.get(key) {
                        *dest = value.as_str().ok_or("Context IDs must be strings")?.into();
                    }
                }
                if let Some(origin_server) = value["origin_server"].as_str().filter(|s| !s.is_empty()) {
                    let session_id = value["origin_session_id"].as_str()
                        .filter(|s| !s.is_empty()).ok_or("The remote origin requires a session ID")?;
                    let origin_id = |key| value[key].as_str().filter(|s| !s.is_empty()).map(str::to_owned);
                    self.remote_origin = Some(RemoteOrigin {
                        host: origin_server.into(),
                        host_id: None,
                        session_id: session_id.into(),
                        window_id: origin_id("origin_window_id"),
                        block_id: origin_id("origin_block_id"),
                    });
                    // Origin IDs from another host must never scope local controls.
                    context.session_id.clear();
                    context.window_id.clear();
                    context.block_id.clear();
                }
            }
            let collect_started = Instant::now();
            // The resident connection, or today's one-shot CLI as the fallback.
            let (collected, connection) = self
                .local
                .collect_native(&context, || rex::collect_native(&context, DISCOVER_CLIENTS));
            connection.record(&mut self.open_timing_ms);
            let (clients, snapshot, host_id) = collected?;
            // Validated on every open: a client that left since is rejected.
            context.client_id = choose_client(&clients, &context.client_id)?;
            self.open_timing_ms["client_snapshot"] = json!(millis(collect_started));
            self.local_app = clients["clients"].as_array().and_then(|clients| {
                clients.iter().find(|client| client["client_id"] == context.client_id)
            }).and_then(remote::LocalApp::from_client);
            // Client ids survive reopening, but only for this app and home client.
            self.remote_catalog.set_app_context(self.local_app.as_ref(), &context,
                                                request["context"]["app_servers"].as_str());
            // Only the bundled helper of a resident picker grants it lookups; a
            // standalone helper keeps the process path.
            self.native_lookup = self.remote_catalog
                .set_native_lookup(self.include_remote && request["native_lookup"] == true);
            self.local_host_id = host_id;
            self.refresh_remote_catalog(false);
            let rows = snapshot_rows_timed(&snapshot, &mut self.open_timing_ms);
            let remote = self.remote_rows();
            let projects_started = Instant::now();
            // Fold a completed inventory into this opening's index. A worker
            // still in flight will be picked up by update_lazy_projects().
            self.lazy_projects.poll();
            let inventory = self.lazy_projects.paths.as_deref().unwrap_or_default();
            let recent = crate::projects::cached_directories_with_inventory(&snapshot, inventory);
            self.open_timing_ms["projects"] = json!(millis(projects_started));
            let index_started = Instant::now();
            self.replace_open(rows, remote, recent)?;
            self.projects_indexed = self.lazy_projects.paths.is_some();
            self.open_timing_ms["index"] = json!(millis(index_started));
            self.preferred_session_id = previous_session(&snapshot);
            self.snapshot = Some(snapshot);
            if self.include_remote {
                if let Some(visit) = SessionVisit::origin(&context, self.remote_origin.as_ref()) {
                    self.observe_visit(&context.client_id, visit);
                }
            }
            self.context = Some(context);
            self.prefill_clients();
        }
        self.opened = true;
        // Time inside open() only. `total` is stamped after the results are
        // built (handle), so compare `open` across builds, not `total`.
        self.open_timing_ms["open"] = json!(millis(started));
        Ok(())
    }

    fn refresh(&mut self) -> Result<(), String> {
        if let Some(path) = &self.fixture {
            let rows = read_fixture(path)?;
            let catalog = rows
                .iter()
                .filter(|row| row.kind == "directory")
                .cloned()
                .collect();
            self.replace(rows)?;
            self.directories.fixture_catalog = catalog;
        } else {
            let context = self.context.as_ref().ok_or("Open the picker first")?;
            let collect_started = Instant::now();
            let (collected, connection) = self.local.collect(context, || rex::collect(context));
            self.refresh_timing_ms = json!({});
            connection.record(&mut self.refresh_timing_ms);
            let snapshot = collected?;
            self.refresh_timing_ms["client_snapshot"] = json!(millis(collect_started));
            self.refresh_remote_catalog(true);
            let mut rows = snapshot_rows(&snapshot);
            rows.extend(self.remote_rows());
            // The lazy inventory already contains normalized absolute paths.
            // Its former rows can be removed without rebuilding their labels,
            // session associations and encoded IDs against the new snapshot.
            let old_inventory: HashSet<_> = self.lazy_projects.paths.iter().flatten()
                .map(String::as_str).collect();
            let mut recents = directories::candidates(crate::projects::cached_directories(&snapshot));
            for row in &mut recents {
                row.main_recent = true;
                row.directory_visible = self.by_id.get(&row.id)
                    .map(|&index| self.rows[index].directory_visible)
                    .unwrap_or(self.directories.base.is_none() && !self.directories.deep);
            }
            let recent_ids: HashSet<_> = recents.iter().map(|row| row.id.clone()).collect();
            rows.extend(
                self.rows
                    .iter()
                    .filter(|row| row.kind == "directory"
                        && !old_inventory.contains(row.path.as_str()) && !recent_ids.contains(&row.id))
                    .cloned(),
            );
            rows.extend(recents);
            self.replace(rows)?;
            // A deliberate refresh retries unavailable zoxide and discovers
            // database changes on the next miss. Keep a running load shared;
            // never wait for it or launch a second worker while refreshing.
            self.lazy_projects.paths = None;
            self.projects_indexed = false;
            self.directories.loaded = false;
            self.preferred_session_id = previous_session(&snapshot);
            self.snapshot = Some(snapshot);
        }
        Ok(())
    }

    fn refresh_remote_catalog(&mut self, explicit: bool) {
        // Proven client ids survive Cmd+R; a changed forward or app replaces them.
        if self.include_remote {
            self.remote_catalog.poll();
            self.resolve_visits();
            self.remote_catalog.refresh(self.local_host_id.clone(), self.local_app.as_ref(), explicit,
                                        self.native_catalog);
        }
    }

    /// Have this Mac's client id ready for each host whose inventory just answered.
    fn prefill_clients(&mut self) {
        let (true, Some(app), Some(context)) = (self.include_remote, &self.local_app, &self.context) else {
            return;
        };
        let catalog = &mut self.remote_catalog;
        let origin = self.remote_origin.as_ref().and_then(|origin| {
            let host_id = origin.host_id.clone()
                .or_else(|| catalog.origin_session(&origin.host, &origin.session_id).map(|s| s.host_id.clone()))?;
            Some(remote::session_row_id(&host_id, &origin.session_id))
        });
        let recent: Vec<&str> = self.visits.get(&context.client_id).into_iter().flatten()
            .filter_map(|visit| match visit {
                SessionVisit::Row(id) if id.starts_with("remote:") => Some(id.as_str()),
                _ => None,
            })
            .collect();
        catalog.prefill_clients(app, context, origin.as_deref(), &recent);
    }

    fn observe_visit(&mut self, client_id: &str, visit: SessionVisit) {
        let recent = self.visits.entry(client_id.to_owned()).or_default();
        if recent.first() != Some(&visit) {
            recent.insert(0, visit);
            // A successful switch and the next URL can denote the same remote
            // session via different names. Keep its predecessor until resolved.
            recent.truncate(3);
        }
    }

    fn resolve_visits(&mut self) -> bool {
        for visits in self.visits.values_mut() {
            for visit in visits.iter_mut() {
                visit.resolve(&self.remote_catalog);
            }
            visits.dedup();
        }
        let Some(origin) = self.remote_origin.as_mut().filter(|origin| origin.host_id.is_none()) else {
            return false;
        };
        // Pin an app-private name to its verified host through refreshes.
        origin.host_id = self.remote_catalog.origin_session(&origin.host, &origin.session_id)
            .map(|session| session.host_id.clone());
        origin.host_id.is_some()
    }

    fn cross_host_previous(&self) -> Option<&SessionVisit> {
        let context = self.context.as_ref()?;
        if !self.include_remote || (self.remote_origin.is_none() && context.session_id.is_empty()) {
            return None;
        }
        let [current, previous, ..] = self.visits.get(&context.client_id)?.as_slice() else {
            return None;
        };
        (current.remote() || previous.remote()).then_some(previous)
    }

    fn previous_visit(&self) -> (Option<usize>, bool) {
        let Some(previous) = self.cross_host_previous() else { return (None, false) };
        let index = match previous {
            SessionVisit::Row(id) => self.by_id.get(id).copied().filter(|&i| {
                let row = &self.rows[i];
                // An unconfirmed app alias may denote the session we just
                // activated. Do not offer that same session as its own previous.
                let possibly_current = self.remote_origin.as_ref().is_some_and(|origin| {
                    origin.host_id.is_none() && row.remote_session.as_ref()
                        .is_some_and(|session| session.session_id == origin.session_id)
                });
                !row.current && !possibly_current
            }),
            SessionVisit::FromServer { .. } => None,
        };
        let pending = index.is_none() && previous.remote() && self.remote_catalog.discovering_sessions();
        (index, pending)
    }

    fn remote_rows(&self) -> Vec<Candidate> {
        if !self.include_remote {
            return Vec::new();
        }
        let mut rows = Vec::new();
        for session in self.remote_catalog.sessions() {
            let origin = self.remote_origin.as_ref().filter(|origin| {
                origin.session_id == session.info.session_id
                    && origin.host_id.as_ref() == Some(&session.info.host_id)
            });
            append_remote_rows(&mut rows, session, origin);
        }
        rows
    }

    fn update_remote_sessions(&mut self, native_reply: Option<(u64, &Value)>) -> Result<bool, String> {
        if !self.include_remote {
            return Ok(false);
        }
        let discovering = self.remote_catalog.discovering_sessions();
        let awaiting_previous = self.query.is_empty() && self.previous_visit().1;
        // Drain authoritative server replies before accepting a speculative app list.
        let mut catalog_changed = self.remote_catalog.poll();
        // Before the early returns: a quick reopen with no catalog change still prefills.
        self.prefill_clients();
        if let Some((token, records)) = native_reply.filter(|_| self.native_catalog) {
            catalog_changed |= self.remote_catalog.accept_catalog(token, records, self.local_app.as_ref(),
                                                                   self.local_host_id.as_deref());
        }
        if !catalog_changed && discovering == self.remote_catalog.discovering_sessions() {
            return Ok(false);
        }
        let current_changed = self.resolve_visits();
        if !catalog_changed && !current_changed {
            // Finish a delayed selection without rebuilding an unchanged index.
            return Ok(awaiting_previous && !self.previous_visit().1);
        }
        self.replace_remote_rows(self.remote_rows())?;
        // The old no-match result may now match a remote target. Invalidate
        // its create token before the frontend can send Enter or re-query.
        self.pending_create = None;
        Ok(true)
    }

    fn update_lazy_projects(&mut self) -> Result<(), String> {
        if self.lazy_projects.poll() { self.projects_indexed = false; }
        if self.projects_indexed { return Ok(()); }
        let (Some(paths), Some(snapshot)) = (&self.lazy_projects.paths, &self.snapshot) else {
            return Ok(());
        };
        if paths.is_empty() {
            self.projects_indexed = true;
            return Ok(());
        }
        let mut additions = Vec::new();
        let mut promote = Vec::new();
        let visible = self.directories.base.is_none() && !self.directories.deep;
        for mut row in directories::candidates(crate::projects::cached_paths(snapshot, paths)) {
            if let Some(&index) = self.by_id.get(&row.id) {
                if !self.rows[index].main_recent {
                    promote.push(index);
                }
            } else {
                row.main_recent = true;
                row.directory_visible = visible;
                additions.push(row);
            }
        }
        // Scope visibility is read directly from the row. An overlapping
        // inventory can expose browsed projects without replacing the index.
        if additions.is_empty() {
            for i in promote {
                self.rows[i].main_recent = true;
            }
        } else {
            let mut rows = self.rows.clone();
            for i in promote {
                rows[i].main_recent = true;
            }
            rows.extend(additions);
            self.replace(rows)?;
        }
        self.projects_indexed = true;
        Ok(())
    }

    fn results(&mut self, id: u64, started: Instant) -> Result<Value, String> {
        self.update_lazy_projects()?;
        self.pending_create = None;
        let (host, query) = HostFilter::parse(&self.query, &self.scope);
        let remote_only = matches!(host, HostFilter::Remote(_));
        // Scope-only changes and repeated queries reuse the completed match.
        // Plain ASCII fuzzy input can narrow prior results. Syntax can change
        // earlier atoms (foo$ -> foo$b, or a trailing escape), so byte-prefix
        // growth alone cannot justify excluding previous nonmatches.
        if query != self.matcher_query || self.search_field != self.matcher_field {
            let append = self.search_field == self.matcher_field
                && query.starts_with(&self.matcher_query)
                && query.bytes().all(|byte| {
                    byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.' | b'/' | b':')
                });
            // A filtered query may leave one index unticked. Let each pattern
            // remember independently whether its next tick needs a full rescore.
            for matcher in std::iter::once(&mut self.matcher).chain(self.remote_matcher.as_mut()) {
                if self.search_field != self.matcher_field {
                    matcher.pattern.reparse(
                        self.matcher_field.column(), "", CaseMatching::Smart, Normalization::Smart, false,
                    );
                }
                matcher.pattern.reparse(
                    self.search_field.column(), query, CaseMatching::Smart, Normalization::Smart, append,
                );
            }
            query.clone_into(&mut self.matcher_query);
            self.matcher_field = self.search_field;
        }
        let empty_query = self.matcher.pattern.is_empty();
        let in_scope = |row: &Candidate| {
            host.matches(row) && row.in_scope(&self.scope)
                && (self.action_filter.is_empty() || row.operations.contains(&self.action_filter.as_str()))
        };
        // The traversal lists have separate contiguous runs of local targets,
        // remote targets and standalone projects. Host-specific searches can
        // skip the other run, including when counting and ranking ancestors.
        let tree = &self.hierarchy;
        let (live, projects) = tree.preorder.split_at(self.rows.len() - self.directory_count);
        let local = self.local_len - self.directory_count;
        let live = match host {
            _ if self.scope == "directory" => &[][..],
            HostFilter::Any => live,
            HostFilter::Local => &live[..local],
            HostFilter::Remote(_) => &live[local..],
        };
        let projects = if !remote_only && matches!(self.scope.as_str(), "all" | "directory") {
            projects
        } else {
            &[]
        };
        let live_roots = &tree.roots[..tree.roots.len() - self.directory_count];
        let roots = if projects.is_empty() { live_roots } else { &tree.roots };
        let eligible = |&i: &usize| in_scope(&self.rows[i]);
        let (ranked, total) = if empty_query {
            // The catalog already defines the blank picker's order. First paint
            // doesn't need to wake the fuzzy workers or wait for their snapshots.
            // Browsed children and explicit deep results are not suggestions,
            // even when a path is also present in recent history.
            let browsing = self.scope == "directory"
                && (self.directories.base.is_some() || self.directories.deep);
            let mut visible: Vec<_> = live.iter().copied().filter(eligible).collect();
            let mut suggestions = crate::projects::suggestion_limit();
            let entries = projects.iter().copied().filter(eligible);
            if self.scope == "all" {
                // Every eligible project is a recent. Stop at the cap even if
                // an earlier search loaded thousands more from zoxide.
                visible.extend(entries.take(suggestions));
            } else {
                visible.extend(entries.filter(|&i| {
                    if browsing || !self.rows[i].main_recent { return true; }
                    if suggestions == 0 { return false; }
                    suggestions -= 1;
                    true
                }));
            }
            let total = visible.len();
            (visible, total)
        } else {
            let deadline = Instant::now() + Duration::from_secs(5);
            let (mut first, mut second) = match host {
                HostFilter::Any => (Some(&mut self.matcher), self.remote_matcher.as_mut()),
                HostFilter::Local => (Some(&mut self.matcher), None),
                HostFilter::Remote(_) => (self.remote_matcher.as_mut(), None),
            };
            // Both indexes have their own workers. Start the remote one before
            // waiting on the local one, then collect both completed snapshots.
            if let Some(remote) = &mut second {
                remote.tick(0);
            }
            for matcher in first.iter_mut().chain(second.iter_mut()) {
                while matcher.tick(5).running {
                    if Instant::now() > deadline {
                        return Err("Matching timed out; shorten the query".into());
                    }
                }
            }
            let total = if self.scope == "all" && self.action_filter.is_empty()
                && !matches!(host, HostFilter::Remote(label) if !label.is_empty())
            {
                live.len() + projects.iter().filter(|&&i| self.rows[i].main_recent).count()
            } else {
                live.iter().chain(projects).copied().filter(eligible).count()
            };
            let ranked = first.map_or_else(Vec::new, |matcher| index::rank_matches(
                matcher, second.as_deref(), &self.rows, &mut self.ranking_matcher,
                !projects.is_empty() && self.scope == "all"
                    && matches!(self.search_field, SearchField::All | SearchField::Name),
                self.search_field.column(), in_scope,
            ));
            (ranked, total)
        };
        let mut ranks = vec![usize::MAX; self.rows.len()];
        for (rank, &index) in ranked.iter().enumerate() {
            ranks[index] = rank;
        }
        let matched = ranked.len();
        // Only a typed miss asks the frontend to start optional enrichment.
        // Opening and cached hits never spawn zoxide, probe paths, or scan roots.
        let project_miss = !remote_only && self.fixture.is_none() && self.snapshot.is_some()
            && matched == 0 && !empty_query && self.scope == "all"
            && self.action_filter.is_empty()
            && matches!(self.search_field, SearchField::All | SearchField::Name | SearchField::Path)
            && creation_label(query).is_some()
            && crate::env_text("INTERDIMUX_USE_ZOXIDE") != "off"
            && crate::env_text("INTERDIMUX_SHOW_DIRS") != "off";
        let projects_needed = project_miss && self.lazy_projects.paths.is_none()
            && self.lazy_projects.receiver.is_none();
        let projects_loading = project_miss && self.lazy_projects.receiver.is_some();
        let mut included = vec![false; self.rows.len()];
        let mut remaining = MAX_ROWS;
        let session_scope = empty_query && host == HostFilter::Any
            && matches!(self.scope.as_str(), "all" | "session")
            && self.action_filter.is_empty();
        let (visited_session, previous_pending) = if session_scope { self.previous_visit() } else { (None, false) };
        let preferred_session = visited_session.or_else(|| self.preferred_session_id.as_ref()
            .filter(|_| session_scope)
            .and_then(|id| self.by_id.get(id))
            .copied()
            .filter(|&index| ranks[index] != usize::MAX));
        // Keep the previous session selectable even when its catalog position
        // falls beyond the response limit. Inclusion never changes row order.
        if let Some(index) = preferred_session {
            included[index] = true;
            remaining -= 1;
        }
        if empty_query && self.scope == "all" && self.action_filter.is_empty()
            && self.remote_matcher.is_some()
        {
            // Leave room for session names even in a workspace with many panes.
            for &index in live_roots.iter().filter(|&&index| {
                self.rows[index].kind == "session" && ranks[index] != usize::MAX
                    && Some(index) != preferred_session
            }).take(remaining) {
                included[index] = true;
                remaining -= 1;
            }
        }
        let mut chain = Vec::with_capacity(3);
        for &index in &ranked {
            chain.clear();
            let mut next = Some(index);
            while let Some(index) = next {
                if included[index] {
                    break;
                }
                chain.push(index);
                next = self.hierarchy.parents[index];
            }
            if chain.len() <= remaining {
                remaining -= chain.len();
                for &index in &chain {
                    included[index] = true;
                }
            }
            if remaining == 0 {
                break;
            }
        }
        let mut preferred_id = preferred_session
            .or_else(|| ranked
                .iter()
                .copied()
                .find(|&index| included[index] && ranks[index] != usize::MAX))
            .map(|index| self.rows[index].id.clone());
        // Rank a group by its best descendant match. Sorting only the included
        // siblings keeps response work bounded while preserving contiguous trees.
        let best = (!empty_query).then(|| {
            let mut best = ranks.clone();
            for &index in live.iter().rev() {
                if let Some(parent) = self.hierarchy.parents[index] {
                    best[parent] = best[parent].min(best[index]);
                }
            }
            best
        });
        let siblings = |indices: &[usize]| {
            let mut indices: Vec<usize> =
                indices.iter().copied().filter(|&i| included[i]).collect();
            if let Some(best) = &best {
                indices.sort_by_key(|&i| best[i]);
            }
            indices.reverse();
            indices
        };
        let mut stack = siblings(roots);
        let mut rows = Vec::with_capacity(MAX_ROWS - remaining);
        let mut shown_matches = 0;
        let mut highlights = matches::Highlights::new(&mut self.ranking_matcher, self.search_field);
        while let Some(index) = stack.pop() {
            let context_only = ranks[index] == usize::MAX;
            if !context_only {
                shown_matches += 1;
            }
            let row = &self.rows[index];
            let mut value = row.value(context_only);
            if !context_only && !empty_query {
                let (matcher, offset) = if index < self.local_len {
                    (&self.matcher, 0)
                } else {
                    (self.remote_matcher.as_ref().expect("indexed remote row"), self.local_len)
                };
                highlights.apply(index, offset, matcher, row, &mut value);
            }
            rows.push(value);
            stack.extend(siblings(&self.hierarchy.children[index]));
        }
        if matched == 0 && host == HostFilter::Any
            && !projects_needed && !projects_loading
            && self.allow_create
            && self.scope == "all"
            && self.action_filter.is_empty()
            && matches!(self.search_field, SearchField::All | SearchField::Name)
        {
            if let Some(label) = creation_label(&self.query) {
                self.create_generation = self
                    .create_generation
                    .checked_add(1)
                    .ok_or("Restart the picker before creating a session")?;
                let target_id = format!("create:{}", self.create_generation);
                rows.push(
                    Candidate {
                        id: target_id.clone(),
                        kind: "create".into(),
                        title: format!("Create “{label}”"),
                        name: label,
                        detail: "New session · Enter to create or reuse this project".into(),
                        ..Candidate::default()
                    }
                    .value(false),
                );
                preferred_id = Some(target_id.clone());
                self.pending_create = Some((target_id, self.query.clone()));
            }
        }
        let mut response = json!({"id":id,"type":"results","total":total,
            "matched":matched,"shown_matches":shown_matches,"preferred_id":preferred_id,
            "attention_count":self.attention_count,
            "query":self.query,"scope":self.scope,"search_field":self.search_field.label(),
            "local_only":host == HostFilter::Local,
            "action_filter":self.action_filter,
            "directories_base":self.directories.base,"directories_loaded":self.directories.loaded,
            "directories_deep":self.directories.deep,
            "projects_needed":projects_needed,"projects_loading":projects_loading,
            "remote_pending":self.include_remote && self.remote_catalog.pending(),
            "can_create":self.pending_create.is_some(),"open_timing_ms":self.open_timing_ms,
            "elapsed_ms":started.elapsed().as_secs_f64()*1000.0});
        // Move the assembled row objects into the envelope without copying their fields.
        response["rows"] = Value::Array(rows);
        response["dashboard"] = self.dashboard.clone();
        if !self.remote_hosts.is_empty() {
            response["remote_hosts"] = json!(self.remote_hosts);
        }
        if let Some(index) = visited_session {
            response["previous_session_id"] = json!(self.rows[index].id);
        }
        if previous_pending {
            response["previous_session_pending"] = json!(true);
        }
        Ok(response)
    }

    fn request(&mut self, request: &Value) -> Value {
        let id = request["id"].as_u64();
        let result = id
            .ok_or_else(|| "Request id must be an unsigned integer".into())
            .and_then(|id| self.handle(id, request));
        let mut response = result.unwrap_or_else(|message: String| json!({"id":id,"type":"error","message":message}));
        // Typing can supersede an ordinary query before its reply is displayed.
        // Deliver the one-shot offer through opening or the dedicated remote poll.
        if self.opened && self.native_catalog
            && matches!((request["type"].as_str(), response["type"].as_str()),
                        (Some("open"), Some("results")) | (Some("remote_update"), Some("remote_update")))
        {
            if let Some(offer) = self.remote_catalog.take_catalog_offer(self.local_app.as_ref()) {
                response["native_catalog"] = offer;
            }
        }
        // What happened after an earlier Enter's reply, shown once by this opening.
        if self.opened && request["type"] == "open" && response["type"] == "results" {
            if let Some(notice) = self.remote_catalog.take_notice() {
                response["notice"] = json!(notice);
            }
        }
        let opening = request["type"] == "open" && response["type"] == "results";
        if opening && request["native_lookup"] == true {
            // Whether this helper runs lookups through the picker: only a bundled one does.
            response["native_lookups"] = json!(self.native_lookup);
        }
        // One background lookup grant at a time for the resident picker (M-796),
        // on replies it reads as they arrive: the opening, a remote poll, the
        // benchmark's preparation, or the answer to the previous grant.
        if self.opened && self.native_lookup
            && (opening || matches!((request["type"].as_str(), response["type"].as_str()),
                        (Some("remote_update"), Some("remote_update"))
                        | (Some("prepare_remote_focus"), Some("remote_focus_prepared"))
                        | (Some("native_lookup_done"), Some("native_lookup_done"))))
        {
            if let Some(context) = &self.context {
                if let Some(grant) = self.remote_catalog.next_native_grant(&self.local, context, opening) {
                    response["native_lookup"] = grant;
                }
            }
        }
        response
    }

    /// The reply to an Enter on a remote row, or to its completed lookup: the
    /// switch (recorded as a visit), its classified failure, or the resident
    /// picker's lookup to run first.
    fn finish_remote_activation(&mut self, id: u64, target_id: &str, session_row: String,
                                activation: remote::Activation) -> Result<Value, String> {
        match activation {
            remote::Activation::Done(Ok(fields)) => {
                let mut response = json!({"id":id,"type":"activated"});
                if let Value::Object(fields) = fields {
                    response.as_object_mut().unwrap().extend(fields);
                }
                let client = self.context.as_ref().ok_or("Open the picker first")?.client_id.clone();
                self.observe_visit(&client, SessionVisit::Row(session_row));
                Ok(response)
            }
            // No visit is recorded: the Mac stayed, or may have switched.
            remote::Activation::Done(Err(failure)) => Ok(failure.reply(id)),
            remote::Activation::Identify(pending) => {
                let reply = pending.reply(id);
                self.pending_remote_identify = Some((id, target_id.to_owned(), pending));
                Ok(reply)
            }
        }
    }

    fn action_selection(
        &self,
        id: Option<&Value>,
    ) -> Result<Option<actions::ActionSelection>, String> {
        let id = match id {
            None | Some(Value::Null) => return Ok(None),
            Some(Value::String(id)) => id,
            _ => return Err("Action target IDs must be strings".into()),
        };
        self.by_id
            .get(id)
            .and_then(|&index| self.rows[index].action_selection())
            .map(Some)
            .ok_or_else(|| "The selected target is no longer available; refresh the picker".into())
    }

    fn handle(&mut self, id: u64, request: &Value) -> Result<Value, String> {
        let started = Instant::now();
        let operation = request["type"]
            .as_str()
            .ok_or("Request type must be a string")?;
        if operation == "open" {
            // Only an open that succeeds is served: after a failed first open
            // (Rex unreachable, no app client yet) the next one is still cold.
            let first_open = self.first_open;
            self.open(request)?;
            self.first_open = false;
            self.open_timing_ms["helper_first_open"] = json!(first_open);
            let mut response = self.results(id, started)?;
            // The local app this open chose. The config-load prewarm (M-809)
            // sends no client, so the app learns which client its cached rows
            // belong to. Fixture opens have no context, so their replies are unchanged.
            if let Some(context) = &self.context {
                response["client_id"] = json!(context.client_id);
            }
            // Covers results building too, unlike `open` (M-802, M-728).
            let total = json!(millis(started));
            self.open_timing_ms["total"] = total.clone();
            response["open_timing_ms"]["total"] = total;
            return Ok(response);
        }
        if operation == "open_preview" {
            // The capture worker has a separate Rex connection. Validate its
            // local app, then let the search worker supply one exact row at a time.
            self.opened = false;
            self.preview_connection = rex::PreviewConnection::Closed;
            self.context = None;
            if self.fixture.is_none() {
                let mut context = self.defaults.clone();
                let supplied = &request["context"];
                if !supplied.is_null() && !supplied.is_object() {
                    return Err("open_preview.context must be an object".into());
                }
                if let Some(client) = supplied.get("client_id") {
                    context.client_id =
                        client.as_str().ok_or("Context IDs must be strings")?.into();
                }
                if supplied["origin_server"]
                    .as_str()
                    .is_some_and(|s| !s.is_empty())
                {
                    context.block_id.clear();
                } else if let Some(block) = supplied.get("block_id") {
                    context.block_id = block.as_str().ok_or("Context IDs must be strings")?.into();
                }
                let (clients, connection) =
                    rex::PreviewConnection::open(&context, DISCOVER_CLIENTS)?;
                context.client_id = choose_client(&clients, &context.client_id)?;
                self.preview_connection = connection;
                self.context = Some(context);
            }
            return Ok(json!({"id":id, "type":"preview_ready"}));
        }
        if operation == "capture_preview" {
            if self.fixture.is_some() || self.opened {
                return Err("Only a dedicated local preview worker can capture a terminal.".into());
            }
            let context = self
                .context
                .as_ref()
                .ok_or("Open the preview worker first")?;
            let lines = actions::preview_lines(request)?;
            let target = actions::decode_preview_target(request)?;
            let data = self.preview_connection.capture(context, &target, lines)?;
            let text = data["text"]
                .as_str()
                .ok_or("The terminal returned no preview text")?;
            return Ok(
                json!({"id":id,"type":"preview","target_id":request["target_id"],
                "text":text.lines().take(lines as usize).collect::<Vec<_>>().join("\n")}),
            );
        }
        // Health and the local job store must work even when opening the
        // workspace failed. Schedule and navigation still require a live catalog.
        if operation == "dashboard_action" {
            self.pending_create = None;
            if self.fixture.is_some() {
                return Err("Fixture mode never performs Rex dashboard actions".into());
            }
            return dashboard::run(self, id, request);
        }
        if !self.opened {
            return Err("Open the picker first".into());
        }
        if matches!(
            operation,
            "query" | "load_projects" | "refresh" | "directories" | "action"
        ) {
            // Even a rejected new query invalidates the prior create choice.
            self.pending_create = None;
        }
        match operation {
            // Benchmark-only hooks. The picker fills client ids at open and poll and
            // never cancels them; the benchmark's older UI emulation still sends both.
            "cancel_remote_focus" => Ok(json!({"id":id,"type":"remote_focus_cancelled"})),
            "prepare_remote_focus" => {
                let row = request["target_id"].as_str().and_then(|key| self.by_id.get(key))
                    .map(|&index| &self.rows[index]);
                let mut response = json!({"id":id,"type":"remote_focus_prepared"});
                let mut state = ("none", None);
                if let (Some(row), Some(app), Some(context)) = (row, &self.local_app, &self.context) {
                    if let Some(session) = row.remote_session.as_ref().filter(|_| self.include_remote && !row.remote_stale) {
                        // Host-level: ensure this row's host. `fresh` forgets its id first;
                        // `queue: false` then leaves the lookup to the next Enter (B10).
                        let queue = request["queue"] != false;
                        response["queued"] = json!(self.remote_catalog.ensure_for_row(
                            session, app, context, request["fresh"] == true, queue));
                        if request["wait"] == true {
                            state = self.remote_catalog.wait_client(session, app, context);
                        }
                    }
                }
                if request["wait"] == true {
                    response["client_state"] = json!(state.0);
                    response["lookup_ms"] = json!(state.1);
                }
                Ok(response)
            }
            "native_lookup_done" => {
                // A wrong or old token is ignored; the grant that is out stays out.
                let token = request["token"].as_str().ok_or("Missing native lookup token")?;
                let context = self.context.as_ref().ok_or("Open the picker first")?;
                let (state, lookup_ms) =
                    self.remote_catalog.native_lookup_done(&self.local, context, token, &request["result"]);
                Ok(json!({"id":id, "type":"native_lookup_done", "client_state":state, "lookup_ms":lookup_ms}))
            }
            "complete_remote_identify" => {
                let activation_id = request["activation_id"].as_u64();
                let token = request["token"].as_str();
                if !self.pending_remote_identify.as_ref().is_some_and(|(pending_id, _, pending)| {
                    activation_id == Some(*pending_id) && token == Some(pending.token())
                }) {
                    return Err("This remote switch is no longer pending.".into());
                }
                let (_, target_id, pending) = self.pending_remote_identify.take().unwrap();
                // The row can be gone or point elsewhere since the first step: the
                // proof is still kept, and nothing is committed.
                let current = self.by_id.get(&target_id).and_then(|&index| self.rows[index].remote_session.clone());
                let row_gone = current.as_deref() != Some(pending.session());
                let session_row = pending.session().row_id();
                let context = self.context.as_ref().ok_or("Open the picker first")?;
                let activation = remote::complete_identify(pending, &request["result"], row_gone, context,
                                                           &mut self.remote_catalog, &self.local);
                self.finish_remote_activation(id, &target_id, session_row, activation)
            }
            "remote_update" | "native_catalog" => {
                let reply = if operation == "native_catalog" {
                    Some((request["token"].as_u64().ok_or("Missing native catalog token")?, &request["catalog"]))
                } else { None };
                let changed = self.update_remote_sessions(reply)?;
                Ok(json!({"id":id,"type":operation,"pending":self.include_remote && self.remote_catalog.pending(),"changed":changed}))
            }
            "query" | "load_projects" => {
                let query = request["query"].as_str().ok_or("query must be a string")?;
                if query.len() > MAX_QUERY {
                    return Err("Query exceeds 4096 bytes".into());
                }
                let scope = match request.get("scope") {
                    Some(value) => value.as_str().ok_or("scope must be a string")?,
                    None => "all",
                };
                if !matches!(
                    scope,
                    "all" | "session" | "window" | "pane" | "attention" | "directory"
                ) {
                    return Err(
                        "scope must be all, session, window, pane, attention, or directory".into(),
                    );
                }
                let field = SearchField::requested(request, self.search_field)?;
                let action_filter = request
                    .get("action_filter")
                    .map(|value| value.as_str().ok_or("action_filter must be a string"))
                    .transpose()?
                    .unwrap_or("");
                if !matches!(
                    action_filter,
                    "" | "rename" | "close" | "swap" | "zoom" | "send" | "schedule"
                ) {
                    return Err(
                        "action_filter must be empty, rename, close, swap, zoom, send, or schedule".into(),
                    );
                }
                let allow_create = request
                    .get("allow_create")
                    .map(|value| value.as_bool().ok_or("allow_create must be a boolean"))
                    .transpose()?
                    .unwrap_or(true);
                self.query = query.into();
                self.scope = scope.into();
                self.search_field = field;
                self.allow_create = allow_create;
                self.action_filter = action_filter.into();
                let response = self.results(id, started)?;
                if operation == "load_projects" && response["projects_needed"] == true {
                    self.lazy_projects.start();
                    self.results(id, started)
                } else { Ok(response) }
            }
            "refresh" => {
                self.refresh()?;
                let mut response = self.results(id, started)?;
                if self.fixture.is_none() {
                    response["refresh_timing_ms"] = self.refresh_timing_ms.clone();
                }
                Ok(response)
            }
            "directories" => {
                let field = SearchField::requested(request, self.search_field)?;
                let query = request
                    .get("query")
                    .map(|v| v.as_str().ok_or("query must be a string"))
                    .transpose()?
                    .unwrap_or(&self.query);
                if query.len() > MAX_QUERY {
                    return Err("Query exceeds 4096 bytes".into());
                }
                let query = query.to_owned();
                let (browser, entries) = self.directories.load(
                    self.snapshot.as_ref(),
                    &self.rows,
                    request,
                    &query,
                    self.fixture.is_some(),
                )?;
                let mut rows: Vec<_> = self
                    .rows
                    .iter()
                    .filter(|row| row.kind != "directory")
                    .cloned()
                    .collect();
                // Browsing/deep scans replace only the Projects view. Keep
                // cached recents available in All without exposing every scan
                // descendant there or losing roots after entering a child.
                let recents: HashMap<_, _> = self
                    .rows
                    .iter()
                    .filter(|row| row.kind == "directory" && row.main_recent)
                    .map(|row| (row.id.as_str(), row))
                    .collect();
                let mut entries = entries;
                let mut visible = HashSet::with_capacity(entries.len());
                for row in &mut entries {
                    visible.insert(row.id.clone());
                    row.directory_visible = true;
                    row.main_recent = recents.contains_key(row.id.as_str());
                }
                rows.extend(entries);
                rows.extend(
                    self.rows
                        .iter()
                        .filter(|row| {
                            row.kind == "directory" && row.main_recent && !visible.contains(&row.id)
                        })
                        .cloned()
                        .map(|mut row| {
                            row.directory_visible = false;
                            row
                        }),
                );
                self.replace(rows)?;
                self.directories = browser;
                self.scope = "directory".into();
                self.action_filter.clear();
                self.search_field = field;
                self.query = if request.get("query").is_none()
                    && (request["reset"] == true
                        || request["parent"] == true
                        || request.get("base_id").is_some())
                {
                    String::new()
                } else {
                    query
                };
                self.results(id, started)
            }
            "preview" => {
                let target_id = request["target_id"]
                    .as_str()
                    .ok_or("target_id must be a string")?;
                let lines = actions::preview_lines(request)?;
                let row = self
                    .by_id
                    .get(target_id)
                    .map(|&i| &self.rows[i])
                    .ok_or("The selected target is no longer available; refresh the picker")?;
                let text = if self.fixture.is_some() || row.kind == "directory" {
                    format!(
                        "{}\n{}\n{}\n{}",
                        row.title,
                        display_path(&row.path),
                        row.detail,
                        if self.fixture.is_some() {
                            "Fixture preview — no Rex connection or filesystem reads"
                        } else {
                            "Enter opens or reuses a project session"
                        }
                    )
                } else {
                    if request["prepare"] == true {
                        let target = row.preview_target(request)?;
                        return Ok(json!({"id":id, "type":"preview_target", "target_id":target_id,
                            "target":crate::interactive::target_json(&target), "lines":lines}));
                    }
                    let selected = row.action_selection().ok_or("Select a Rex target")?;
                    let data = actions::run(
                        self.context.as_ref().ok_or("Open the picker first")?,
                        self.snapshot.as_ref().ok_or("Refresh the picker first")?,
                        Some(&selected),
                        None,
                        &json!({"operation":"preview","lines":lines}),
                    )?;
                    data["text"]
                        .as_str()
                        .ok_or("No preview text was returned")?
                        .to_owned()
                };
                Ok(
                    json!({"id":id,"type":"preview","target_id":target_id,"text":text.lines().take(lines as usize).collect::<Vec<_>>().join("\n")}),
                )
            }
            "complete_remote_reveal" => {
                let activation_id = request["activation_id"].as_u64();
                if activation_id.is_none() || self.pending_remote_reveal.as_ref().map(|p| p.0) != activation_id {
                    return Err("This remote switch is no longer pending.".into());
                }
                let (_, session) = self.pending_remote_reveal.take().unwrap();
                let result = &request["result"];
                if result == &json!({"needs_remote_check":true}) {
                    remote::reveal_after_remote_check(&session, self.local_app.as_ref().ok_or("Reopen the picker from Rex")?)?;
                } else if result != &json!({"shown":true}) {
                    return Err(result["error"].as_str().unwrap_or("Rex did not show the selected session.").into());
                }
                let client = self.context.as_ref().ok_or("Open the picker first")?.client_id.clone();
                self.observe_visit(&client, SessionVisit::Row(session.row_id()));
                Ok(json!({"id":id,"type":"activated"}))
            }
            "activate" => {
                self.pending_remote_reveal = None;
                self.pending_remote_identify = None;
                let target_id = request["target_id"]
                    .as_str()
                    .ok_or("target_id must be a string")?;
                if let Some((pending_id, query)) = &self.pending_create {
                    if pending_id == target_id {
                        if self.fixture.is_some() {
                            return Err("Fixture mode never activates Rex targets".into());
                        }
                        let query = query.clone();
                        // Consume before dispatch: a repeated Enter cannot
                        // submit the same create choice a second time.
                        self.pending_create = None;
                        actions::run(
                            self.context.as_ref().ok_or("Open the picker first")?,
                            self.snapshot.as_ref().ok_or("Refresh the picker first")?,
                            None,
                            None,
                            &json!({"operation":"create-session","value":query}),
                        )?;
                        return Ok(json!({"id":id,"type":"activated"}));
                    }
                }
                let row = self
                    .by_id
                    .get(target_id)
                    .map(|index| &self.rows[*index])
                    .ok_or("The selected target is no longer available; refresh the picker")?;
                if self.fixture.is_some() {
                    return Err("Fixture mode never activates Rex targets".into());
                }
                let context = self.context.as_ref().ok_or("Open the picker first")?;
                if row.kind == "directory" {
                    actions::open_directory(
                        context,
                        self.snapshot.as_ref().ok_or("Refresh the picker first")?,
                        &row.path,
                    )?;
                    return Ok(json!({"id":id,"type":"activated"}));
                }
                let target = row.activation_target().ok_or("The selected target is no longer available")?;
                let Target::Rex { session_id, window_id, block_id } = target else {
                    return Err("The selected target is not a Rex target".into());
                };
                // Both paths recheck membership before focus. Only successful
                // switches should affect the next opening's selection.
                let response = json!({"id":id,"type":"activated"});
                let session_row = if let Some(session) = &row.remote_session {
                    // The resident Mac picker can drive Apple Events itself. Only
                    // its single matching completion may record or retry this visit.
                    if window_id.is_none() && block_id.is_none() && request["native_reveal"] == true {
                        let response = self.local_app.as_ref().ok_or("Reopen the picker from Rex")?
                            .reveal_request(id, session)?;
                        self.pending_remote_reveal = Some((id, session.clone()));
                        return Ok(response);
                    }
                    // A combined row is a tab with one pane, bound to that pane's id. The
                    // resident picker runs a lookup this Enter needs (M-796).
                    let session_row = session.row_id();
                    let activation = remote::activate(session, window_id.as_deref(), block_id.as_deref(),
                        row.combined, &row.title, self.local_app.as_ref(), context, &mut self.remote_catalog,
                        self.native_lookup.then_some(&self.local));
                    return self.finish_remote_activation(id, target_id, session_row, activation);
                } else {
                    if let Err(failure) = self.local.activate(context, target) {
                        use crate::rex_local::JumpError;
                        let (outcome, message) = match failure {
                            JumpError::NotRun(message) => ("none", message),
                            JumpError::Unknown(message) => ("unknown", message),
                        };
                        return Ok(json!({"id":id, "type":"error", "outcome":outcome, "message":message}));
                    }
                    session_id.clone()
                };
                let client = context.client_id.clone();
                self.observe_visit(&client, SessionVisit::Row(session_row));
                Ok(response)
            }
            "action" => {
                if self.fixture.is_some() {
                    return Err("Fixture mode never performs Rex actions".into());
                }
                if request["operation"] == "preview"
                    && request["target_id"]
                        .as_str()
                        .and_then(|id| self.by_id.get(id))
                        .is_some_and(|&index| self.rows[index].kind == "directory")
                {
                    let mut preview = json!({"type":"preview","target_id":request["target_id"]});
                    if let Some(lines) = request.get("lines") {
                        preview["lines"] = lines.clone();
                    }
                    let data = self.handle(id, &preview)?;
                    return Ok(
                        json!({"id":id,"type":"action_done","operation":"preview", "text":data["text"],"close_picker":false,"refresh":false}),
                    );
                }
                let selected = self.action_selection(request.get("target_id"))?;
                let secondary = self.action_selection(request.get("destination_id"))?;
                let mut response = actions::run(
                    self.context.as_ref().ok_or("Open the picker first")?,
                    self.snapshot
                        .as_ref()
                        .ok_or("Refresh the picker before using actions")?,
                    selected.as_ref(),
                    secondary.as_ref(),
                    request,
                )?;
                let response_object = response.as_object_mut().ok_or("Invalid action response")?;
                response_object.insert("id".into(), json!(id));
                response_object.insert("type".into(), json!("action_done"));
                response_object.insert("operation".into(), request["operation"].clone());
                Ok(response)
            }
            _ => Err(format!("Unknown picker request: {operation}")),
        }
    }
}

fn choose_client(clients: &Value, requested: &str) -> Result<String, String> {
    let clients = clients["clients"]
        .as_array()
        .ok_or("Rex client list is missing its clients array")?;
    let connected: Vec<&str> = clients
        .iter()
        .filter(|client| client["connection_state"] != "lost")
        // The companion is local-only. A crafted URL must not bypass the
        // launcher's checks and route focus to an iOS app or another Mac.
        .filter(|client| {
            client["info"]["kind"] == "app"
                && client["info"]["platform"] == "macos"
                && client["principal"]["kind"] == "peer"
                && client["principal"]["transport"] == "unix"
                && match client["principal"].get("path") {
                    None | Some(Value::Null) => true,
                    Some(Value::Array(path)) => path.is_empty(),
                    _ => false,
                }
        })
        .filter_map(|client| client["client_id"].as_str())
        .filter(|id| !id.is_empty())
        .collect();
    if !requested.is_empty() {
        return connected
            .iter()
            .find(|id| **id == requested)
            .map(|id| (*id).to_owned())
            .ok_or_else(|| "The requested client must be a connected local macOS Rex app".into());
    }
    match connected.as_slice() {
        [client] => Ok((*client).into()),
        [] => Err("No local macOS Rex app client is connected".into()),
        _ => Err("Multiple Rex apps are connected; launch the picker from the intended app".into()),
    }
}

fn clean(text: &str) -> String {
    text.replace(char::is_control, " ")
}

// Snapshot rows already own their strings. In the common case of printable
// text, keep the same allocation through indexing and result rendering.
fn clean_in_place(text: &mut String) {
    if text.contains(char::is_control) {
        *text = clean(text);
    }
}

fn display_path(path: &str) -> String {
    let mut display = String::with_capacity(path.len());
    for c in path.chars() {
        if c.is_control() {
            display.extend(c.escape_default());
        } else {
            display.push(c);
        }
    }
    display
}

fn collapse_single_panes(mut rows: Vec<Candidate>, tree: &Hierarchy) -> Vec<Candidate> {
    let mut removed = vec![false; rows.len()];
    for index in 0..rows.len() {
        if rows[index].kind != "window" || tree.children[index].len() != 1 {
            continue;
        }
        let child = tree.children[index][0];
        if rows[child].kind != "pane" {
            continue;
        }
        // Move the pane's metadata into its tab without changing the tab's
        // identity or semantic target used by rename/close/swap operations.
        let (window, pane) = if index < child {
            let (before, after) = rows.split_at_mut(child);
            (&mut before[index], &mut after[0])
        } else {
            let (before, after) = rows.split_at_mut(index);
            (&mut after[0], &mut before[child])
        };
        window.combined = true;
        if window.remote_session.is_some() {
            // Remote layouts can refresh while the old row is still visible.
            // Keep an in-flight choice bound to the combined pane's exact ID.
            window.id.clone_from(&pane.id);
        }
        window.pane_id = pane.pane_id.take().or_else(|| Some(pane.id.clone()));
        window.pane_target = pane.target.take();
        window.agent_state = pane.agent_state.take();
        window.agent_name = pane.agent_name.take();
        window.current |= pane.current;
        if !pane.path.is_empty() {
            window.path = std::mem::take(&mut pane.path);
        }
        let mut detail = Vec::with_capacity(2);
        for value in [pane.title.as_str(), pane.detail.as_str()] {
            if !value.is_empty() && value != window.title && !detail.contains(&value) {
                detail.push(value);
            }
        }
        Mapping::combine(window, pane, &detail);
        window.detail = detail.join(" · ");
        window.search.push(' ');
        window.search.push_str(&pane.search);
        window.name_search.push(' ');
        window.name_search.push_str(&pane.name_search);
        window.command_search = std::mem::take(&mut pane.command_search);
        removed[child] = true;
    }
    rows.into_iter()
        .enumerate()
        .filter_map(|(i, row)| (!removed[i]).then_some(row))
        .collect()
}

/// Only lexical work on keystrokes. Resolution/stat/zoxide happens after Enter
/// through the same shared create-session path used by the terminal picker.
fn creation_label(query: &str) -> Option<String> {
    let pattern = nucleo::pattern::Pattern::parse(query, CaseMatching::Smart, Normalization::Smart);
    if pattern.atoms.is_empty() || pattern.atoms.iter().any(|atom| atom.negative) {
        return None;
    }
    let label = crate::projects::words(query).ok()?;
    let name = if label.contains('/') {
        std::path::Path::new(&label).file_name()?.to_str()?
    } else {
        &label
    };
    (!name.is_empty() && name.len() <= 160).then_some(label)
}

fn millis(started: Instant) -> f64 {
    started.elapsed().as_secs_f64() * 1000.0
}

/// CLOCK_UPTIME_RAW in nanoseconds: the clock the app stamps `sent_ns` with.
#[cfg(target_os = "macos")]
fn uptime_ns() -> Option<u64> {
    const CLOCK_UPTIME_RAW: u32 = 8;
    extern "C" {
        fn clock_gettime_nsec_np(clock_id: u32) -> u64;
    }
    // SAFETY: a pure libc clock read; it returns 0 only for an invalid id.
    Some(unsafe { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }).filter(|&now| now > 0)
}

#[cfg(not(target_os = "macos"))]
fn uptime_ns() -> Option<u64> {
    None
}

/// How long a request waited between the app's write and this read, in ms
/// rounded to 0.01. Omitted without a `sent_ns`, or with one in the future.
fn queued_ms(request: &Value, received_ns: Option<u64>) -> Option<f64> {
    let sent = request.get("sent_ns")?.as_u64()?;
    let waited = received_ns?.checked_sub(sent)?;
    Some((waited as f64 / 10_000.0).round() / 100.0)
}

fn snapshot_rows(snapshot: &Snapshot) -> Vec<Candidate> {
    snapshot_rows_timed(snapshot, &mut json!({}))
}

fn remote_pane_text(pane: &remote::RemotePane) -> (&str, &str, &str) {
    let Some(runtime) = &pane.runtime else {
        return ("", &pane.title, &pane.cwd);
    };
    let path = if runtime.cwd.is_empty() { &pane.cwd } else { &runtime.cwd };
    (&runtime.command, &runtime.title, path)
}

fn append_remote_rows(rows: &mut Vec<Candidate>, session: &remote::RemoteSession, origin: Option<&RemoteOrigin>) {
    let route = Arc::new(session.info.clone());
    let host = clean(&session.info.host);
    let label = clean(&session.info.label);
    let root_id = session.info.row_id();
    let mut mapping = Mapping::default();
    rows.push(Candidate {
        id: root_id.clone(),
        kind: "session".into(),
        title: label.clone(),
        name: label.clone(),
        subtitle: host.clone(),
        current: origin.is_some(),
        search: mapping.join(SearchField::All, &[(Title, &label), (Subtitle, &host)]),
        name_search: mapping.join(SearchField::Name, &[(Title, &label)]),
        mapping,
        target: Some(Target::Rex { session_id: session.info.session_id.clone(), window_id: None, block_id: None }),
        remote_session: Some(route.clone()),
        remote_stale: session.stale,
        ..Candidate::default()
    });
    let origin_block = origin.and_then(|origin| origin.block_id.as_deref());
    for (window_index, window) in session.windows.iter().enumerate() {
        let window_id = format!("{root_id}:{}", window.window_id);
        let origin_pane = origin_block.and_then(|id| window.panes.iter().find(|pane| pane.block_id == id));
        let active_pane = origin_pane
            .or_else(|| window.panes.iter().find(|pane| pane.focused))
            .or_else(|| window.panes.first());
        let (command, active_title, path) = active_pane.map(remote_pane_text).unwrap_or_default();
        let raw_label = clean(&window.label);
        let generated_label = rex::default_window_name(&raw_label)
            && window.window_id.get(window.window_id.len().saturating_sub(8)..).is_some_and(|suffix| {
                suffix.eq_ignore_ascii_case(&raw_label["Window ".len()..])
            });
        let title = if !command.is_empty() && (raw_label.trim().is_empty() || generated_label) {
            clean(command)
        } else if raw_label.trim().is_empty() {
            format!("Tab {}", window_index + 1)
        } else {
            raw_label.clone()
        };
        let current = origin.is_some_and(|origin| {
            if origin_block.is_some() {
                return origin_pane.is_some();
            }
            origin.window_id.as_ref().map_or(window.active, |id| &window.window_id == id)
        });
        let command = clean(command);
        let detail = clean(if active_title.trim().is_empty() { &command } else { active_title });
        let mut mapping = Mapping::default();
        let command_field = if command == title { Title } else if command == detail { Detail } else { Hidden };
        rows.push(Candidate {
            id: window_id.clone(),
            parent_id: Some(root_id.clone()),
            kind: "window".into(),
            title: title.clone(),
            name: title.clone(),
            subtitle: host.clone(),
            detail: detail.clone(),
            path: path.to_owned(),
            current,
            search: mapping.join(SearchField::All, &[(Title, &title), (Detail, &detail), (Hidden, &raw_label),
                (Hidden, &label), (Hidden, &host), (command_field, &command), (RowPath, &clean(path))]),
            name_search: mapping.join(SearchField::Name, &[(Title, &title), (Detail, &detail),
                (Hidden, &raw_label), (Hidden, &label)]),
            command_search: mapping.join(SearchField::Command, &[(command_field, &command)]),
            mapping,
            target: Some(Target::Rex {
                session_id: session.info.session_id.clone(), window_id: Some(window.window_id.clone()), block_id: None,
            }),
            remote_session: Some(route.clone()),
            remote_stale: session.stale || session.layout_stale,
            ..Candidate::default()
        });
        for (pane_index, pane) in window.panes.iter().enumerate() {
            let pane_id = format!("{window_id}:{}", pane.block_id);
            let (command, active_title, path) = remote_pane_text(pane);
            let command = clean(command);
            let raw_label = clean(&pane.label);
            let name = if !command.is_empty()
                && (raw_label.trim().is_empty()
                    || raw_label.eq_ignore_ascii_case("shell")
                    || raw_label.eq_ignore_ascii_case("terminal"))
            {
                command.clone()
            } else if raw_label.trim().is_empty() {
                format!("Pane {}", pane_index + 1)
            } else {
                raw_label.clone()
            };
            let pane_title = if active_title.trim().is_empty() { name.clone() } else { clean(active_title) };
            let focused = current && origin_block.map_or(pane.focused, |id| id == pane.block_id);
            let mut mapping = Mapping::default();
            let command_field = if command == name { Name } else if command == pane_title { Title } else { Detail };
            rows.push(Candidate {
                id: pane_id.clone(),
                parent_id: Some(window_id.clone()),
                kind: "pane".into(),
                title: pane_title.clone(),
                name: name.clone(),
                subtitle: host.clone(),
                detail: command.clone(),
                path: path.to_owned(),
                current: focused,
                search: mapping.join(SearchField::All, &[(Title, &pane_title), (Name, &name), (Hidden, &raw_label),
                    (Hidden, &title), (Hidden, &label), (Hidden, &host), (command_field, &command), (RowPath, &clean(path))]),
                name_search: mapping.join(SearchField::Name, &[(Title, &pane_title), (Name, &name),
                    (Hidden, &raw_label), (Hidden, &title), (Hidden, &label)]),
                command_search: mapping.join(SearchField::Command, &[(command_field, &command), (Title, &pane_title)]),
                mapping,
                target: Some(Target::Rex {
                    session_id: session.info.session_id.clone(),
                    window_id: Some(window.window_id.clone()),
                    block_id: Some(pane.block_id.clone()),
                }),
                pane_id: Some(pane_id),
                remote_session: Some(route.clone()),
                remote_stale: session.stale || session.layout_stale,
                ..Candidate::default()
            });
        }
    }
}

fn previous_session(snapshot: &Snapshot) -> Option<String> {
    if snapshot.current.session_key.is_empty() {
        return None;
    }
    // Last Session breaks equal/unknown MRU stamps by catalog order.
    let mut previous = None;
    for session in &snapshot.sessions {
        if session.key != snapshot.current.session_key
            && previous.map_or(true, |selected: &crate::model::Session| session.last > selected.last)
        {
            previous = Some(session);
        }
    }
    previous.map(|session| session.key.clone())
}

fn row_context(parts: &[&str]) -> String {
    const SEPARATOR: &str = " · ";
    let mut text = String::with_capacity(parts.iter().map(|part| part.len() + SEPARATOR.len()).sum());
    for part in parts.iter().map(|s| s.trim()).filter(|s| !s.is_empty()) {
        if !text.is_empty() {
            text.push_str(SEPARATOR);
        }
        text.push_str(part);
    }
    text
}

fn snapshot_rows_timed(snapshot: &Snapshot, timing: &mut Value) -> Vec<Candidate> {
    let agents_started = Instant::now();
    let agents: HashMap<_, _> = crate::native_agents::collect(snapshot, &[])
        .into_iter()
        .map(|agent| (agent.key.clone(), agent))
        .collect();
    timing["agents"] = json!(millis(agents_started));
    let rows_started = Instant::now();
    // Session history affects initial selection only. Keep catalog order so
    // cached lists do not move when the origin or its previous session changes.
    let sessions: HashMap<_, _> = snapshot.sessions.iter().enumerate()
        .map(|(i, s)| (s.key.as_str(), (i, s.name.as_str())))
        .collect();
    let windows: HashMap<_, _> = snapshot
        .windows
        .iter()
        .map(|w| (w.key.as_str(), w))
        .collect();
    let mut rows =
        Vec::with_capacity(snapshot.sessions.len() + snapshot.windows.len() + snapshot.panes.len());
    for (rank, session) in snapshot.sessions.iter().enumerate() {
        let mut mapping = Mapping::default();
        rows.push((
            rank,
            Candidate {
                id: session.key.clone(),
                parent_id: None,
                kind: "session".into(),
                title: session.name.clone(),
                name: session.name.clone(),
                subtitle: if session.window_count == "1" {
                    "1 tab".into()
                } else {
                    format!("{} tabs", session.window_count)
                },
                detail: String::new(),
                path: session.path.clone(),
                current: snapshot.current.session_key == session.key,
                search: mapping.join(SearchField::All, &[(Title, &session.name), (RowPath, &session.path)]),
                name_search: mapping.join(SearchField::Name, &[(Title, &session.name)]),
                mapping,
                command_search: String::new(),
                target: Some(session.target.clone()),
                pane_target: None,
                pane_id: None,
                combined: false,
                agent_state: None,
                agent_name: None,
                operations: Vec::new(),
                ..Candidate::default()
            },
        ));
    }
    for window in &snapshot.windows {
        let (rank, session) = sessions
            .get(window.session_key.as_str())
            .copied().unwrap_or((usize::MAX, ""));
        let mut mapping = Mapping::default();
        rows.push((
            rank,
            Candidate {
                id: window.key.clone(),
                parent_id: Some(window.session_key.clone()),
                kind: "window".into(),
                title: window.name.clone(),
                name: window.name.clone(),
                subtitle: row_context(&[session, &window.cmd]),
                detail: String::new(),
                path: window.path.clone(),
                current: snapshot.current.window_key == window.key,
                search: mapping.join(SearchField::All, &[(Title, &window.name), (Hidden, session),
                    (Detail, &window.cmd), (RowPath, &window.path)]),
                name_search: mapping.join(SearchField::Name, &[(Title, &window.name), (Hidden, session)]),
                command_search: window.cmd.clone(),
                mapping,
                target: Some(window.target.clone()),
                pane_target: None,
                pane_id: None,
                combined: false,
                agent_state: None,
                agent_name: None,
                operations: Vec::new(),
                ..Candidate::default()
            },
        ));
    }
    for pane in &snapshot.panes {
        let (rank, session) = sessions
            .get(pane.session_key.as_str())
            .copied().unwrap_or((usize::MAX, ""));
        let window = windows
            .get(pane.window_key.as_str())
            .map_or("", |w| w.name.as_str());
        let metadata = snapshot.pane_metadata.get(&pane.key);
        let command = metadata
            .map(|m| m.command_line.as_str())
            .filter(|s| !s.is_empty())
            .unwrap_or(&pane.cmd);
        let title = if !pane.title.is_empty() {
            &pane.title
        } else if !pane.name.is_empty() {
            &pane.name
        } else {
            &pane.cmd
        };
        let agent = agents.get(&pane.key);
        let mut mapping = Mapping::default();
        let agent_name = agent.map_or("", |a| a.name.as_str());
        let state = agent.map_or("", |a| a.state.as_str());
        let command_field = if command == pane.name { Name } else if command == title { Title } else { Detail };
        rows.push((
            rank,
            Candidate {
                id: pane.key.clone(),
                parent_id: Some(pane.window_key.clone()),
                kind: "pane".into(),
                title: title.clone(),
                name: pane.name.clone(),
                subtitle: row_context(&[session, window, command]),
                detail: command.to_owned(),
                path: pane.path.clone(),
                current: snapshot.current.pane_key == pane.key,
                search: mapping.join(SearchField::All, &[(Title, title), (Name, &pane.name), (Hidden, session),
                    (Hidden, window), (command_field, command), (RowPath, &pane.path), (Hidden, agent_name), (Hidden, state)]),
                target: Some(pane.target.clone()),
                name_search: mapping.join(SearchField::Name, &[(Title, title), (Name, &pane.name), (Hidden, session), (Hidden, window)]),
                command_search: mapping.join(SearchField::Command, &[(command_field, command), (Title, title),
                    (Hidden, agent_name), (Hidden, state)]),
                mapping,
                pane_target: None,
                pane_id: Some(pane.key.clone()),
                combined: false,
                agent_state: agent.map(|a| a.state.clone()).filter(|s| !s.is_empty()),
                agent_name: agent.map(|a| a.name.clone()),
                operations: Vec::new(),
                ..Candidate::default()
            },
        ));
    }
    rows.sort_by_key(|(rank, _)| *rank);
    let rows = rows
        .into_iter()
        .map(|(_, mut row)| {
            clean_in_place(&mut row.title);
            clean_in_place(&mut row.subtitle);
            clean_in_place(&mut row.detail);
            row.mapping.clean_column(SearchField::All, &mut row.search);
            row.mapping.clean_column(SearchField::Name, &mut row.name_search);
            row.mapping.clean_column(SearchField::Command, &mut row.command_search);
            row
        })
        .collect();
    timing["rows"] = json!(millis(rows_started));
    rows
}

fn read_fixture(path: &PathBuf) -> Result<Vec<Candidate>, String> {
    let bytes = fs::read(path)
        .map_err(|error| format!("Cannot read fixture {}: {error}", path.display()))?;
    let value: Value =
        serde_json::from_slice(&bytes).map_err(|error| format!("Invalid fixture JSON: {error}"))?;
    let values = value["rows"]
        .as_array()
        .ok_or("Fixture must contain a rows array")?;
    let mut rows = Vec::with_capacity(values.len());
    let mut ids = HashSet::new();
    for value in values {
        let id = value["id"]
            .as_str()
            .filter(|s| !s.is_empty())
            .ok_or("Fixture row requires an id")?;
        if !ids.insert(id) {
            return Err(format!("Duplicate fixture ID: {id}"));
        }
        let kind = value["kind"]
            .as_str()
            .ok_or("Fixture row requires a kind")?;
        if !matches!(kind, "session" | "window" | "pane" | "directory") {
            return Err(format!("Invalid fixture kind: {kind}"));
        }
        let parent_id = match value.get("parent_id") {
            None | Some(Value::Null) => None,
            Some(Value::String(parent)) if !parent.is_empty() => Some(parent.clone()),
            _ => return Err("Fixture parent_id must be a nonempty string or null".into()),
        };
        let title = clean(
            value["title"]
                .as_str()
                .ok_or("Fixture row requires a title")?,
        );
        let subtitle = clean(value["subtitle"].as_str().unwrap_or(""));
        let detail = clean(value["detail"].as_str().unwrap_or(""));
        let path = clean(value["path"].as_str().unwrap_or(""));
        let agent_state = match value.get("agent_state") {
            None | Some(Value::Null) => None,
            Some(Value::String(state))
                if matches!(
                    state.as_str(),
                    "approve" | "input" | "working" | "idle" | "done" | "error"
                ) =>
            {
                Some(state.clone())
            }
            _ => return Err("Fixture agent_state must be a known state or null".into()),
        };
        let agent_name = value["agent_name"].as_str().map(clean);
        let mut mapping = Mapping::default();
        let name = clean(value["name"].as_str().unwrap_or(""));
        let explicit = |text: &str| {
            if text == title { Title } else if text == name { Name }
            else if text == detail { Detail } else if text == path { RowPath } else { Hidden }
        };
        let command = clean(value["command"].as_str().unwrap_or(""));
        let search = if let Some(text) = value["search"].as_str() {
            mapping.join(SearchField::All, &[(explicit(text), &clean(text))])
        } else {
            mapping.join(SearchField::All, &[(Title, &title), (Name, value["name"].as_str().unwrap_or("")),
                (Hidden, &subtitle), (Detail, &detail), (RowPath, &path), (explicit(&command), value["command"].as_str().unwrap_or("")),
                (Hidden, agent_name.as_deref().unwrap_or("")), (Hidden, agent_state.as_deref().unwrap_or(""))])
        };
        let name_search = if let Some(text) = value["search_name"].as_str() {
            mapping.join(SearchField::Name, &[(explicit(text), &clean(text))])
        } else {
            mapping.join(SearchField::Name, &[(Title, value["title"].as_str().unwrap_or("")), (Name, value["name"].as_str().unwrap_or(""))])
        };
        let cmd = if value["command"].is_string() { &command } else if detail.is_empty() { &subtitle } else { &detail };
        let command_search = mapping.join(SearchField::Command, &[(explicit(cmd), cmd)]);
        rows.push(Candidate {
            id: id.into(),
            parent_id,
            kind: kind.into(),
            name: if value["name"].is_string() { name } else { title.clone() },
            title,
            subtitle,
            detail,
            path,
            current: value["current"].as_bool().unwrap_or(false),
            search,
            name_search,
            command_search,
            mapping,
            target: None,
            pane_target: None,
            pane_id: (kind == "pane").then(|| id.to_owned()),
            combined: false,
            agent_state,
            agent_name,
            operations: Vec::new(),
            main_recent: kind == "directory" && value["recent"] != false,
            directory_visible: kind == "directory",
            remote_session: None,
            remote_stale: false,
        });
    }
    Ok(rows)
}

pub(crate) fn serve(args: &[String]) -> Result<(), String> {
    if let [mode, pid, birth, host, session, client, host_id, local_server] = args {
        if mode == "--identify-remote-client" {
            return remote::identify_client_from_cli(pid, birth, host, session, client, host_id, local_server);
        }
    }
    if let [mode, pid, birth, host, session] = args {
        if mode == "--show-session" {
            return remote::reveal_from_cli(pid, birth, host, session);
        }
    }
    let mut defaults = empty_context();
    let mut fixture = None;
    let mut arguments = args.iter();
    while let Some(argument) = arguments.next() {
        let value = arguments
            .next()
            .ok_or_else(|| format!("Missing value for {argument}"))?;
        match argument.as_str() {
            "--fixture" => fixture = Some(PathBuf::from(value)),
            "--client" => defaults.client_id = value.clone(),
            "--session" => defaults.session_id = value.clone(),
            "--window" => defaults.window_id = value.clone(),
            "--block" => defaults.block_id = value.clone(),
            "--server" => defaults.server = Some(value.clone()),
            _ => return Err(format!("Unknown macos-serve option: {argument}")),
        }
    }
    let mut picker = Picker::new(fixture, defaults);
    let stdin = io::stdin();
    let stdout = io::stdout();
    run_protocol(&mut picker, &mut stdin.lock(), &mut stdout.lock())
}

fn run_protocol(
    picker: &mut Picker,
    input: &mut impl BufRead,
    output: &mut impl Write,
) -> Result<(), String> {
    let mut line = Vec::new();
    loop {
        line.clear();
        // Bound a malformed sender before allocating an unbounded line. Once
        // over the limit close the stream rather than parse a truncated action.
        let mut bounded = io::Read::take(&mut *input, (MAX_REQUEST + 1) as u64);
        let count = bounded
            .read_until(b'\n', &mut line)
            .map_err(|e| format!("Cannot read picker request: {e}"))?;
        let received_ns = uptime_ns();
        if count == 0 {
            return Ok(());
        }
        let response = if count > MAX_REQUEST {
            json!({"id":null,"type":"error","message":"Picker request exceeds 64 KiB"})
        } else {
            match serde_json::from_slice::<Value>(&line) {
                Ok(request) => {
                    let mut response = picker.request(&request);
                    if let Some(queued) = queued_ms(&request, received_ns) {
                        response["queued_ms"] = json!(queued);
                    }
                    response
                }
                Err(error) => {
                    json!({"id":null,"type":"error","message":format!("Invalid request JSON: {error}")})
                }
            }
        };
        serde_json::to_writer(&mut *output, &response)
            .map_err(|e| format!("Cannot write picker response: {e}"))?;
        output
            .write_all(b"\n")
            .and_then(|_| output.flush())
            .map_err(|e| format!("Cannot flush picker response: {e}"))?;
        // Only now may a collection's resident child start: its ~45 ms
        // overlaps the app's rendering, not the reply (M-813).
        picker.local.after_reply();
        if count > MAX_REQUEST {
            return Ok(());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicU64, Ordering};

    static NEXT_FIXTURE: AtomicU64 = AtomicU64::new(1);

    struct Fixture(PathBuf);

    impl Fixture {
        fn new(rows: Value) -> Self {
            let path = std::env::temp_dir().join(format!(
                "imux-native-picker-{}-{}.json",
                std::process::id(),
                NEXT_FIXTURE.fetch_add(1, Ordering::Relaxed)
            ));
            let fixture = Self(path);
            fixture.write(rows);
            fixture
        }

        fn write(&self, rows: Value) {
            fs::write(&self.0, json!({"rows":rows}).to_string()).unwrap();
        }

        fn picker(&self) -> Picker {
            Picker::new(Some(self.0.clone()), empty_context())
        }
    }

    impl Drop for Fixture {
        fn drop(&mut self) {
            let _ = fs::remove_file(&self.0);
        }
    }

    fn query(picker: &mut Picker, text: &str, scope: &str) -> Value {
        picker.request(&json!({"id":2,"type":"query","query":text,"scope":scope}))
    }

    fn result_ids(result: &Value) -> Vec<&str> {
        result["rows"]
            .as_array()
            .unwrap()
            .iter()
            .map(|row| row["id"].as_str().unwrap())
            .collect()
    }

    #[test]
    fn mac_picker_match_positions_follow_the_ranked_field_and_query() {
        let fixture = Fixture::new(json!([
            {"id":"s","kind":"session","title":"Release"},
            {"id":"w","kind":"window","parent_id":"s","title":"Publish packages",
                "command":"unlisted","path":"/srv/publish"},
        ]));
        let mut picker = fixture.picker();
        picker.request(&json!({"id":1,"type":"open"}));
        let search = |picker: &mut Picker, query: &str, field: &str| picker.request(
            &json!({"id":2,"type":"query","query":query,"scope":"window","search_field":field})
        );
        for (text, field, expected) in [
            ("l: pblsh", "name", json!({"title":[0,1,2,2,5,2]})),
            ("'bl 'ubl", "name", json!({"title":[1,3]})),
            ("publish", "path", json!({"path":[5,7]})),
            ("srv packages", "all", json!({"title":[8,8],"path":[1,3]})),
            ("unlisted", "command", Value::Null),
            ("unlisted", "all", Value::Null),
            ("!absent", "name", Value::Null),
            ("l:", "all", Value::Null),
            ("", "all", Value::Null),
        ] {
            let result = search(&mut picker, text, field);
            assert_eq!(result_ids(&result), ["s","w"], "{text}");
            assert_eq!(result["preferred_id"], "w", "{text}");
            assert!(result["rows"][0].get("matches").is_none());
            assert_eq!(result["rows"][1]["matches"], expected, "{text}");
        }
    }

    #[test]
    fn mac_picker_match_positions_use_whole_graphemes_in_utf16() {
        let fixture = Fixture::new(json!([
            {"id":"s","kind":"session","title":"👩🏽‍💻 東京 e\u{301}clair"},
            {"id":"d","kind":"directory","title":"東京","name":"東京","path":"/src/東京"}
        ]));
        let mut picker = fixture.picker();
        picker.request(&json!({"id":1,"type":"open"}));
        for (text, expected) in [
            ("東京", json!([8,2])), ("ecl", json!([11,4])), ("👩", json!([0,7])),
        ] {
            let result = query(&mut picker, text, "session");
            assert_eq!(result["rows"][0]["matches"]["title"], expected, "{text}");
        }
        let project = query(&mut picker, "東京", "directory");
        assert_eq!(project["rows"][0]["matches"], json!({"title":[0,2]}));
    }

    #[test]
    fn mac_picker_match_positions_follow_escaped_paths_in_both_columns() {
        let mut picker = Picker::new(None, empty_context());
        let mut row = Candidate {
            id: "s".into(), kind: "session".into(), title: "Work".into(),
            path: "/src/\n\u{85}/東京".into(), ..Candidate::default()
        };
        row.search = row.mapping.join(SearchField::All, &[(Hidden, "a\u{85}b"), (RowPath, &row.path)]);
        row.mapping.clean_column(SearchField::All, &mut row.search);
        picker.replace(vec![row]).unwrap();
        picker.opened = true;
        for field in ["all", "path"] {
            let result = picker.request(&json!({"id":2,"type":"query","query":"東京","search_field":field}));
            let row = &result["rows"][0];
            assert_eq!(row["path"], r"/src/\n\u{85}/東京");
            assert_eq!(row["matches"], json!({"path":[14,2]}), "{field}");
        }
    }

    #[test]
    fn preview_prepares_the_rendered_pane_even_if_the_catalog_has_since_split_its_tab() {
        let mut picker = Picker::new(None, empty_context());
        picker.opened = true;
        let target = |window: Option<&str>, block: Option<&str>| Target::Rex {
            session_id: "s".into(),
            window_id: window.map(str::to_owned),
            block_id: block.map(str::to_owned),
        };
        // The visible row was tab W combined with sole pane A. The matching
        // catalog already knows that W split and that the newer pane B exists.
        let rows = vec![
            Candidate {
                id: "s".into(),
                kind: "session".into(),
                target: Some(target(None, None)),
                ..Default::default()
            },
            Candidate {
                id: "w".into(),
                kind: "window".into(),
                parent_id: Some("s".into()),
                target: Some(target(Some("w"), None)),
                ..Default::default()
            },
            Candidate {
                id: "a".into(),
                kind: "pane".into(),
                parent_id: Some("w".into()),
                target: Some(target(Some("w"), Some("a"))),
                ..Default::default()
            },
            Candidate {
                id: "b".into(),
                kind: "pane".into(),
                parent_id: Some("w".into()),
                target: Some(target(Some("w"), Some("b"))),
                ..Default::default()
            },
        ];
        picker.replace(rows).unwrap();
        let mut prepare = |id, parent, pane| {
            picker.request(&json!({"id":1,"type":"preview",
            "prepare":true,"target_id":id,"parent_id":parent,"pane_id":pane}))
        };
        let combined = prepare("w", Some("s"), Some("a"));
        assert_eq!(
            actions::decode_preview_target(&combined).unwrap(),
            target(Some("w"), Some("a"))
        );
        let expanded = prepare("w", Some("s"), None);
        assert_eq!(
            actions::decode_preview_target(&expanded).unwrap(),
            target(Some("w"), None)
        );
        let new_pane = prepare("b", Some("w"), Some("b"));
        assert_eq!(
            actions::decode_preview_target(&new_pane).unwrap(),
            target(Some("w"), Some("b"))
        );
        assert_eq!(
            actions::decode_preview_target(&prepare("s", None, None)).unwrap(),
            target(None, None)
        );
        assert_eq!(prepare("a", Some("other"), Some("a"))["type"], "error");
        assert_eq!(
            prepare("missing", Some("w"), Some("missing"))["type"],
            "error"
        );
        for invalid in [
            json!({"session_id":"s","window_id":""}),
            json!({"session_id":"s","block_id":"a"}),
            json!({"session_id":"s","window_id":"w","block_id":false}),
            json!({"session_id":"s","window_id":"other"}),
        ] {
            assert!(
                actions::decode_preview_target(&json!({"target_id":"w","target":invalid})).is_err()
            );
        }
    }

    #[test]
    fn cross_host_visits_stay_with_the_client_and_do_not_replace_local_mru() {
        let mut picker = Picker::new(None, empty_context());
        picker.include_remote = true;
        let mut context = empty_context();
        context.client_id = "client:a".into();
        context.session_id = "session:one".into();
        picker.context = Some(context);
        let local = SessionVisit::Row("session:one".into());
        let remote = SessionVisit::Row("remote:peer:session:one".into());
        picker.observe_visit("client:a", remote.clone());
        picker.observe_visit("client:a", local.clone());
        picker.observe_visit("client:a", local);
        assert!(picker.cross_host_previous() == Some(&remote));
        picker.context.as_mut().unwrap().client_id = "client:b".into();
        assert!(picker.cross_host_previous().is_none());
        picker.context.as_mut().unwrap().client_id = "client:a".into();
        picker.observe_visit("client:a", SessionVisit::Row("session:two".into()));
        assert!(picker.cross_host_previous().is_none());
        picker.observe_visit("client:a", remote);
        picker.context.as_mut().unwrap().session_id.clear();
        assert!(picker.cross_host_previous().is_none(), "A context-free open must not inherit an origin");
    }

    #[test]
    fn remote_publications_reuse_local_columns_and_preserve_single_index_order() {
        let fixture = Fixture::new(json!([
            {"id":"s","kind":"session","title":"delta"},
            {"id":"w","kind":"window","parent_id":"s","title":"delta"},
            {"id":"d","kind":"directory","title":"delta","path":"/delta"},
            {"id":"d2","kind":"directory","title":"delta projects","path":"/projects"}
        ]));
        let mut picker = fixture.picker();
        picker.open(&json!({})).unwrap();
        let local_index = picker.matcher.injector();
        let mut session = remote::RemoteSession {
            info: remote::RemoteSessionInfo {
                host: "host".into(), host_id: "h".into(), session_id: "s".into(),
                label: "delta".into(), tunnel: None,
            },
            windows: vec![remote::RemoteWindow {
                window_id: "w".into(), label: "delta".into(), active: true, panes: Vec::new(),
            }],
            stale: false, layout_stale: false,
        };

        for stage in 0..3 {
            let mut remote = Vec::new();
            if stage < 2 {
                if stage == 1 {
                    session.info.host = "renamed-host".into();
                    session.stale = true;
                    session.windows.clear();
                }
                append_remote_rows(&mut remote, &session, None);
            }
            // A single ordinary matcher is the ranking oracle, including exact
            // score ties between a local tab, a remote tab and a project.
            if let Some(tab) = remote.get_mut(1) {
                let local_tab = &picker.rows[picker.by_id["w"]];
                tab.search.clone_from(&local_tab.search);
                tab.name_search.clone_from(&local_tab.name_search);
                tab.command_search.clone_from(&local_tab.command_search);
                tab.path.clone_from(&local_tab.path);
            }
            let mut expected = read_fixture(&fixture.0).unwrap();
            expected.extend(remote.iter().cloned().map(|mut row| {
                row.remote_session = None;
                row
            }));
            let mut oracle = fixture.picker();
            oracle.replace(expected).unwrap();
            oracle.opened = true;
            picker.replace_remote_rows(remote).unwrap();
            assert!(std::ptr::eq(local_index.get(0).unwrap().data,
                                 picker.matcher.injector().get(0).unwrap().data));
            for (text, field) in [
                ("", "all"), ("de", "all"), ("delta", "name"), ("host", "all"),
                ("delta", "path"), ("", "command"), ("de", "command"), ("delta", "all"),
            ] {
                let request = json!({"id":4,"type":"query","query":text,"search_field":field,
                                     "scope":"all","allow_create":false});
                let indexed = picker.request(&request);
                let expected = oracle.request(&request);
                assert_eq!(result_ids(&indexed), result_ids(&expected), "{stage} {field} {text}");
                assert_eq!(indexed["matched"], expected["matched"]);
                assert_eq!(indexed["preferred_id"], expected["preferred_id"]);
            }
            assert_eq!(picker.by_id.contains_key("remote:h:s:w"), stage == 0);
            assert_eq!(picker.by_id.contains_key("remote:h:s"), stage < 2);
            if stage == 1 {
                let renamed = query(&mut picker, "renamed-host", "session");
                assert_eq!(renamed["rows"][0]["id"], "remote:h:s");
                assert_eq!(renamed["rows"][0]["matches"], json!({"subtitle":[0,12]}));
                assert_eq!(renamed["rows"][0]["stale"], true);
            }
        }
    }

    #[test]
    fn mac_picker_host_list_survives_filters_and_tracks_renames_and_removals() {
        let mut picker = Picker::new(None, empty_context());
        picker.opened = true;
        let hosts = |names: &[&str]| {
            let mut rows = Vec::new();
            for (i, &name) in names.iter().enumerate() {
                let session = remote::RemoteSession {
                    info: remote::RemoteSessionInfo {
                        host: name.into(), host_id: name.into(), session_id: i.to_string(),
                        label: "Test".into(), tunnel: None,
                    },
                    windows: Vec::new(), stale: i == 0, layout_stale: false,
                };
                append_remote_rows(&mut rows, &session, None);
            }
            rows
        };
        let mut labels = vec!["Zulu"; MAX_ROWS + 1];
        labels.push("Build Mac");
        picker.replace_remote_rows(hosts(&labels)).unwrap();
        let all = query(&mut picker, "", "all");
        assert_eq!(all["rows"].as_array().unwrap().len(), MAX_ROWS);
        assert_eq!(all["remote_hosts"], json!(["Build Mac", "Zulu"]));
        for (text, scope) in [("l:", "all"), ("h:Zulu", "window"), ("missing", "session")] {
            let filtered = query(&mut picker, text, scope);
            assert_eq!(filtered["matched"], 0);
            assert_eq!(filtered["remote_hosts"], all["remote_hosts"]);
        }
        picker.replace_remote_rows(hosts(&["New name"])).unwrap();
        let renamed = query(&mut picker, "r:", "all");
        assert_eq!(renamed["remote_hosts"], json!(["New name"]));
        picker.replace_remote_rows(vec![]).unwrap();
        assert!(query(&mut picker, "", "all").get("remote_hosts").is_none());
    }

    #[test]
    fn mac_picker_host_filters_preserve_the_query_and_scope_matches_before_ranking() {
        let fixture = Fixture::new(json!([
            {"id":"local","kind":"session","title":"Needle"},
            {"id":"project","kind":"directory","title":"r:project","path":"/r:project"}
        ]));
        let mut picker = fixture.picker();
        picker.open(&json!({})).unwrap();
        let mut rows = Vec::new();
        for (host, id) in [("Build Mac", "a"), ("Build", "b"), ("Łódź", "c")] {
            let session = remote::RemoteSession {
                info: remote::RemoteSessionInfo {
                    host: host.into(), host_id: id.into(), session_id: "s".into(),
                    label: "Needle".into(), tunnel: None,
                },
                windows: vec![remote::RemoteWindow {
                    window_id: "w".into(), label: "Editor".into(), active: true,
                    panes: vec![remote::RemotePane {
                        block_id: "b".into(), title: "Build log".into(), label: "Shell".into(),
                        cwd: "/src/demo".into(), focused: true, is_terminal: true, runtime: None,
                    }],
                }],
                stale: false, layout_stale: false,
            };
            append_remote_rows(&mut rows, &session, None);
        }
        picker.replace_remote_rows(rows).unwrap();
        picker.include_remote = true;
        let mut context = empty_context();
        context.session_id = "local".into();
        picker.context = Some(context);
        picker.observe_visit("", SessionVisit::Row("remote:b:s".into()));
        picker.observe_visit("", SessionVisit::Row("local".into()));
        let remote = ["remote:a:s", "remote:b:s", "remote:c:s"];
        for (text, expected) in [
            ("r:", &remote[..]), ("h:", &remote[..]), ("l:", &["local"][..]),
            ("h:BUILD", &["remote:b:s"][..]), ("h:łÓDŹ", &["remote:c:s"][..]),
            ("h:\"build mac\" needle", &["remote:a:s"][..]), ("h:'Build Mac'", &["remote:a:s"][..]),
            ("r:absent", &[][..]), ("l: n", &["local"][..]), ("r:ne", &remote[..]),
            ("l:nee", &["local"][..]), ("r: needle", &remote[..]),
        ] {
            let result = query(&mut picker, text, "session");
            let mut ids = result_ids(&result);
            ids.sort_unstable();
            assert_eq!(ids, expected, "{text}");
            assert_eq!(result["query"], text);
            assert_eq!(result["local_only"], text.starts_with("l:"));
            assert!(result["previous_session_id"].is_null());
        }
        let pane = picker.request(&json!({"id":3,"type":"query","query":"h:\"Build Mac\" demo",
                                           "search_field":"path","scope":"pane"}));
        assert_eq!(pane["query"], "h:\"Build Mac\" demo");
        assert_eq!(pane["total"], 1);
        assert_eq!(pane["matched"], 1);
        assert_eq!(result_ids(&pane), ["remote:a:s", "remote:a:s:w:b"]);
        assert_eq!(pane["rows"][0]["context_only"], true);
        assert_eq!(pane["preferred_id"], "remote:a:s:w:b");
        assert_eq!(query(&mut picker, "r:Needle", "pane")["matched"], 0, "path field stays active");
        assert_eq!(result_ids(&query(&mut picker, "r:project", "directory")), ["project"]);
        assert_eq!(query(&mut picker, "r:project", "all")["matched"], 0);
    }

    #[test]
    fn mac_picker_host_filters_never_create_or_start_remote_project_lookups() {
        let mut picker = Picker::new(None, empty_context());
        picker.opened = true;
        let created = query(&mut picker, "new project", "all");
        assert_eq!(created["can_create"], true);
        for text in ["l: new", "r:", "h:", "h:\"Build", "h:unknown", "r: new"] {
            let result = query(&mut picker, text, "all");
            assert_eq!(result["can_create"], false, "{text}");
            assert!(picker.pending_create.is_none());
            assert!(result_ids(&result).is_empty());
        }
        picker.snapshot = Some(Snapshot::default());
        for text in ["r: nohit", "h:unknown nohit"] {
            let result = picker.request(&json!({"id":3,"type":"load_projects","query":text}));
            assert_eq!(result["projects_needed"], false);
            assert_eq!(result["projects_loading"], false);
            assert!(picker.lazy_projects.worker.is_none());
        }
        for text in ["http://host", "main:1", "log h:build", "'r:literal", "r:/src", "l:\\src", "🍎:dev"] {
            let (host, plain) = HostFilter::parse(text, "all");
            assert!(host == HostFilter::Any);
            assert_eq!(plain, text);
        }
    }

    #[test]
    fn remote_sessions_share_the_search_index_without_local_actions() {
        let session = remote::RemoteSession {
            info: remote::RemoteSessionInfo {
                host: "vps".into(), host_id: "host:remote".into(), session_id: "session:same".into(),
                label: "dusty-sierra".into(), tunnel: None,
            },
            stale: true,
            windows: Vec::new(),
            layout_stale: false,
        };
        let mut picker = Picker::new(None, empty_context());
        picker.opened = true;
        let mut rows = vec![Candidate {
            id: session.info.session_id.clone(),
            kind: "session".into(),
            title: "local-project".into(),
            search: "local-project".into(),
            ..Candidate::default()
        }];
        rows.extend((0..MAX_ROWS).map(|i| Candidate {
            id: format!("window:{i}"),
            parent_id: Some(session.info.session_id.clone()),
            kind: "window".into(),
            ..Candidate::default()
        }));
        let origin = RemoteOrigin {
            host: "app-server-key".into(),
            host_id: None,
            session_id: session.info.session_id.clone(),
            window_id: None,
            block_id: None,
        };
        append_remote_rows(&mut rows, &session, Some(&origin));
        picker.replace(rows).unwrap();

        let all = query(&mut picker, "", "all");
        let ids = result_ids(&all);
        assert_eq!(ids.len(), MAX_ROWS);
        assert!(ids.contains(&"session:same"));
        assert!(ids.contains(&"remote:host:remote:session:same"));
        assert_eq!(result_ids(&query(&mut picker, "", "session")),
            ["session:same", "remote:host:remote:session:same"]);
        let remote = query(&mut picker, "vps dusty", "all");
        let row = &remote["rows"][0];
        assert_eq!(row["title"], "dusty-sierra");
        assert_eq!(row["host"], "vps");
        assert_eq!(row["host_id"], "host:remote");
        assert_eq!(row["session_id"], "session:same");
        assert_eq!(row["current"], true);
        assert_eq!(row["stale"], true);
        assert_eq!(row["actions"], json!([]));
        assert_eq!(query(&mut picker, "vps", "window")["matched"], 0);
    }

    #[test]
    fn remote_tabs_and_panes_keep_their_tree_and_exact_ids() {
        let pane = |id: &str, label: &str| remote::RemotePane {
            block_id: id.into(), label: label.into(), title: String::new(),
            cwd: String::new(), focused: false, is_terminal: true, runtime: None,
        };
        let session = remote::RemoteSession {
            info: remote::RemoteSessionInfo {
                host: "krootabulon".into(), host_id: "vps".into(), session_id: "session:remote".into(),
                label: "dusty-sierra".into(), tunnel: None,
            },
            stale: false, layout_stale: true,
            windows: vec![
                remote::RemoteWindow {
                    window_id: "window:editor".into(), label: "Editor".into(), active: false,
                    panes: vec![pane("block:editor", "nvim")],
                },
                remote::RemoteWindow {
                    window_id: "window:work".into(), label: "Workspace".into(), active: true,
                    panes: vec![pane("block:build", "Build"), pane("block:logs", "Logs")],
                },
            ],
        };
        let origin = RemoteOrigin {
            host: session.info.host.clone(), session_id: session.info.session_id.clone(),
            host_id: Some(session.info.host_id.clone()),
            window_id: None, block_id: Some("block:logs".into()),
        };
        let mut picker = Picker::new(None, empty_context());
        picker.opened = true;
        let mut rows = Vec::new();
        append_remote_rows(&mut rows, &session, Some(&origin));
        picker.replace(rows).unwrap();

        let result = query(&mut picker, "krootabulon", "pane");
        assert_eq!(result["matched"], 3);
        let rows = result["rows"].as_array().unwrap();
        let combined = rows.iter().find(|row| row["combined"] == true).unwrap();
        assert_eq!(combined["window_id"], "window:editor");
        assert_eq!(combined["block_id"], "block:editor");
        assert_eq!(combined["stale"], true);
        assert_eq!(combined["actions"], json!([]));
        let logs = rows.iter().find(|row| row["block_id"] == "block:logs").unwrap();
        assert_eq!(logs["current"], true);
        let parent = rows.iter().find(|row| row["id"] == logs["parent_id"]).unwrap();
        assert_eq!(parent["window_id"], "window:work");
        assert_eq!(parent["context_only"], true);
        assert_eq!(query(&mut picker, "Workspace", "window")["matched"], 1);
        assert_eq!(query(&mut picker, "", "session")["rows"][0]["stale"], false);

        let previous_id = combined["id"].as_str().unwrap();
        let mut changed = session;
        changed.windows[0].panes = vec![pane("block:new", "New")];
        let mut rows = Vec::new();
        append_remote_rows(&mut rows, &changed, None);
        picker.replace(rows).unwrap();
        assert!(!picker.by_id.contains_key(previous_id));
    }

    #[test]
    fn remote_terminal_names_enrich_the_same_rows_and_keep_custom_labels() {
        let mut session = remote::RemoteSession {
            info: remote::RemoteSessionInfo {
                host: "devbox".into(), host_id: "host:devbox".into(), session_id: "session:project".into(),
                label: "project".into(), tunnel: None,
            },
            stale: false,
            layout_stale: false,
            windows: vec![
                remote::RemoteWindow {
                    window_id: "window:1234abcd".into(),
                    label: "Window 1234abcd".into(),
                    active: true,
                    panes: vec![remote::RemotePane {
                        block_id: "block:editor".into(),
                        label: "shell".into(),
                        title: String::new(),
                        cwd: String::new(),
                        focused: true,
                        is_terminal: true,
                        runtime: None,
                    }],
                },
                remote::RemoteWindow {
                    window_id: "window:4567abcd".into(),
                    label: "Window deadbeef".into(),
                    active: false,
                    panes: vec![remote::RemotePane {
                        block_id: "block:logs".into(),
                        label: "Build logs".into(),
                        title: "Previous process title".into(),
                        cwd: String::new(),
                        focused: true,
                        is_terminal: true,
                        runtime: None,
                    }],
                },
            ],
        };
        let mut picker = Picker::new(None, empty_context());
        picker.opened = true;
        let mut rows = Vec::new();
        append_remote_rows(&mut rows, &session, None);
        picker.replace(rows).unwrap();
        let initial = query(&mut picker, "1234abcd", "window");
        assert_eq!(initial["rows"][1]["title"], "Window 1234abcd");
        assert_eq!(initial["rows"][1]["detail"], "shell");

        session.windows[0].panes[0].runtime = Some(remote::RemotePaneRuntime {
            command: "nvim".into(),
            title: "Editing project\nmetadata".into(),
            cwd: "/home/dev/project".into(),
        });
        session.windows[1].panes[0].runtime = Some(remote::RemotePaneRuntime {
            command: "tail".into(),
            title: String::new(),
            cwd: String::new(),
        });
        let mut rows = Vec::new();
        append_remote_rows(&mut rows, &session, None);
        let custom_pane = rows.iter().find(|row| row.kind == "pane" && row.name == "Build logs").unwrap();
        assert_eq!(custom_pane.detail, "tail");
        assert_eq!(custom_pane.title, "Build logs");
        picker.replace(rows).unwrap();
        let enriched = query(&mut picker, "1234abcd", "window");
        let editor = &enriched["rows"][1];
        assert_eq!(editor["id"], initial["rows"][1]["id"]);
        assert_eq!(editor["block_id"], "block:editor");
        assert_eq!(editor["title"], "nvim");
        assert_eq!(editor["detail"], "Editing project metadata");
        assert_eq!(editor["path"], "/home/dev/project");
        assert_eq!(editor["host"], "devbox");
        assert!(editor.get("matches").is_none(), "only the old window label matched");
        assert_eq!(query(&mut picker, "deadbeef", "window")["rows"][1]["title"], "Window deadbeef");

        let command = picker.request(&json!({"id":3,"type":"query","query":"nvim","scope":"pane","search_field":"command"}));
        assert_eq!(command["matched"], 1);
        assert_eq!(command["rows"][1]["block_id"], "block:editor");
        assert_eq!(command["rows"][1]["matches"], json!({"title":[0,4]}));
    }

    #[test]
    fn mac_picker_dashboard_totals_cover_full_tree_and_combined_panes() {
        let mut rows = vec![json!({"id":"s","kind":"session","title":"workspace"})];
        for index in 0..150 {
            rows.push(json!({"id":format!("w{index}"),"kind":"window","parent_id":"s","title":format!("tab {index}")}));
            rows.push(json!({"id":format!("p{index}"),"kind":"pane","parent_id":format!("w{index}"),"title":format!("pane {index}"),
                "agent_state":if index < 30 {"approve"} else {"working"}}));
        }
        rows.push(
            json!({"id":"project","kind":"directory","title":"project","path":"/Network/no-probe"}),
        );
        let fixture = Fixture::new(json!(rows));
        let mut picker = fixture.picker();
        let opened = picker.request(&json!({"id":1,"type":"open"}));
        assert_eq!(opened["rows"].as_array().unwrap().len(), MAX_ROWS);
        let expected = json!({"sessions":1,"tabs":150,"panes":150,"attention":30,"projects":1});
        assert_eq!(opened["dashboard"], expected);
        let filtered = query(&mut picker, "^no-match$", "attention");
        assert_eq!(filtered["matched"], 0);
        assert_eq!(filtered["dashboard"], expected);
        for operation in ["next-agent", "schedule", "jobs", "job-output", "cancel-job", "health"] {
            let denied =
                picker.request(&json!({"id":3,"type":"dashboard_action","operation":operation}));
            assert_eq!(denied["type"], "error");
            assert!(denied["message"].as_str().unwrap().contains("Fixture mode"));
        }
        fixture.write(json!([]));
        let refreshed = picker.request(&json!({"id":4,"type":"refresh"}));
        assert_eq!(
            refreshed["dashboard"],
            json!({"sessions":0,"tabs":0,"panes":0,"attention":0,"projects":0})
        );
    }

    #[test]
    fn mac_picker_action_filters_keep_context_exclude_projects_and_survive_refresh() {
        let fixture = Fixture::new(json!([
            {"id":"s","kind":"session","title":"work"},
            {"id":"w","kind":"window","parent_id":"s","title":"terminal"},
            {"id":"p","kind":"pane","parent_id":"w","title":"needle"},
            {"id":"dir","kind":"directory","title":"needle project","path":"/Network/no-probe"}
        ]));
        let mut picker = fixture.picker();
        picker.request(&json!({"id":1,"type":"open"}));
        for action in ["rename", "close", "swap", "zoom", "schedule", "send"] {
            let result = picker.request(&json!({"id":2,"type":"query","query":"needle","scope":"all","action_filter":action}));
            assert_eq!(result["action_filter"], action);
            assert_eq!(result["matched"], 1);
            assert_eq!(result_ids(&result), ["s", "w"]);
            assert_eq!(result["rows"][0]["context_only"], true);
            assert_eq!(result["rows"][1]["combined"], true);
            assert_eq!(result["dashboard"]["projects"], 1);
        }
        for invalid in [json!("delete"), json!(false)] {
            let response = picker
                .request(&json!({"id":3,"type":"query","query":"needle","action_filter":invalid}));
            assert_eq!(response["type"], "error");
            assert_eq!(picker.action_filter, "send");
        }
        let refresh = picker.request(&json!({"id":4,"type":"refresh"}));
        assert_eq!(refresh["action_filter"], "send");
        assert_eq!(result_ids(&refresh), ["s", "w"]);
        let suppressed = picker
            .request(&json!({"id":5,"type":"query","query":"brand new","action_filter":"rename"}));
        assert_eq!(suppressed["can_create"], false);
        assert!(result_ids(&suppressed).is_empty());
        let cleared = query(&mut picker, "needle", "all");
        assert_eq!(cleared["action_filter"], "");
        assert!(result_ids(&cleared).contains(&"dir"));
        picker.request(&json!({"id":6,"type":"query","query":"","action_filter":"swap"}));
        let reopen = picker.request(&json!({"id":7,"type":"open"}));
        assert_eq!(reopen["action_filter"], "");
    }

    #[test]
    fn mac_picker_main_search_ranks_relevance_and_keeps_warm_recents() {
        let fixture = Fixture::new(json!([
            {"id":"recent","kind":"directory","title":"needle","path":"/Network/no-probe/needle"},
            {"id":"live","kind":"pane","title":"xxneedle"},
            {"id":"child","kind":"directory","title":"child","path":"/Network/no-probe/needle/child","recent":false}
        ]));
        let mut picker = fixture.picker();
        let opened = picker.request(&json!({"id":1,"type":"open"}));
        assert_eq!(result_ids(&opened), ["live", "recent"]);
        assert_eq!(opened["total"], 2);
        let matched = query(&mut picker, "needle", "all");
        assert_eq!(matched["preferred_id"], "recent");
        assert_eq!(result_ids(&matched), ["recent", "live"]);
        assert_eq!(matched["can_create"], false);
        fs::remove_file(&fixture.0).unwrap();
        let browsed =
            picker.request(&json!({"id":3,"type":"directories","base_id":"child","query":""}));
        assert_eq!(result_ids(&browsed), ["child"]);
        assert_eq!(
            result_ids(&query(&mut picker, "", "all")),
            ["live", "recent"]
        );
        assert_eq!(result_ids(&query(&mut picker, "", "directory")), ["child"]);
        // Exact cached project identity remains available even after browsing
        // into its child, without re-reading the removed fixture or history.
        let recent = query(&mut picker, "'Network/no-probe/needle", "all");
        assert_eq!(recent["preferred_id"], "recent");
        assert_eq!(recent["can_create"], false);
    }

    #[test]
    fn mac_picker_strong_project_matches_outrank_weak_live_matches() {
        let fixture = Fixture::new(json!([
            {"id":"weak-name","kind":"pane","title":"frontend logs utilities index diagnostics"},
            {"id":"weak-command","kind":"pane","title":"build","command":"find logs under integration directory"},
            {"id":"fluid-project","kind":"directory","title":"fluid-packages-sui","path":"/workspace/fluid-packages-sui"},
            {"id":"unicode-weak","kind":"pane","title":"c a f e · 開 notes 発"},
            {"id":"unicode-project","kind":"directory","title":"café-開発","path":"/workspace/café-開発"}
        ]));
        let mut picker = fixture.picker();
        picker.request(&json!({"id":1,"type":"open"}));
        fs::remove_file(&fixture.0).unwrap();
        for text in ["flui", "fluid", "'fluid", "^fluid", "fluid-packages-sui"] {
            let result = query(&mut picker, text, "all");
            assert_eq!(result["preferred_id"], "fluid-project", "{text}");
            assert_eq!(result_ids(&result)[0], "fluid-project");
        }
        for field in ["all", "name", "path"] {
            let result = picker.request(
                &json!({"id":2,"type":"query","query":"fluid","scope":"all","search_field":field}),
            );
            assert_eq!(result["preferred_id"], "fluid-project", "{field}");
        }
        let panes = picker.request(
            &json!({"id":3,"type":"query","query":"fluid","scope":"pane","search_field":"all"}),
        );
        assert!(panes["matched"].as_u64().unwrap() > 0);
        assert!(panes["rows"]
            .as_array()
            .unwrap()
            .iter()
            .all(|row| row["kind"] == "pane"));
        let directories = query(&mut picker, "fluid", "directory");
        assert_eq!(directories["matched"], 1);
        assert_eq!(directories["preferred_id"], "fluid-project");
        for text in ["cafe", "'cafe", "開発"] {
            let result = query(&mut picker, text, "all");
            assert_eq!(result["preferred_id"], "unicode-project", "{text}");
        }
        let excluded = query(&mut picker, "!fluid", "all");
        assert!(!result_ids(&excluded).contains(&"fluid-project"));
        let smart_case = query(&mut picker, "Fluid", "all");
        assert!(!result_ids(&smart_case).contains(&"fluid-project"));
    }

    #[test]
    fn mac_picker_equal_quality_live_matches_keep_stable_preference() {
        let fixture = Fixture::new(json!([
            {"id":"project","kind":"directory","title":"fluid","path":"/workspace/fluid","search":"fluid","search_name":"fluid"},
            {"id":"live","kind":"session","title":"fluid","path":"/workspace/fluid","search":"fluid","search_name":"fluid"},
            {"id":"prefix","kind":"pane","title":"fluid-packages-sui","path":"/workspace/fluid-packages-sui"}
        ]));
        let mut picker = fixture.picker();
        picker.request(&json!({"id":1,"type":"open"}));
        for text in ["fluid", "'fluid", "^fluid$", "fluid$"] {
            let result = query(&mut picker, text, "all");
            assert_eq!(result["preferred_id"], "live", "{text}");
            let ids = result_ids(&result);
            assert!(
                ids.iter().position(|id| *id == "live")
                    < ids.iter().position(|id| *id == "project")
            );
        }
        let scoped = query(&mut picker, "fluid", "directory");
        assert_eq!(scoped["preferred_id"], "project");
        let scoped = query(&mut picker, "fluid", "pane");
        assert_eq!(scoped["preferred_id"], "prefix");
    }

    #[test]
    fn mac_picker_create_choices_are_lexical_scoped_and_generation_bound() {
        let fixture = Fixture::new(json!([]));
        let mut picker = fixture.picker();
        picker.request(&json!({"id":1,"type":"open"}));
        fs::remove_file(&fixture.0).unwrap();
        let created = query(&mut picker, "'new\\ project$", "all");
        assert_eq!(created["type"], "results");
        assert_eq!(created["matched"], 0);
        assert_eq!(created["shown_matches"], 0);
        assert_eq!(created["can_create"], true);
        assert_eq!(created["rows"][0]["kind"], "create");
        assert_eq!(created["rows"][0]["name"], "new project");
        let first = created["preferred_id"].as_str().unwrap().to_owned();
        assert_eq!(picker.pending_create.as_ref().unwrap().1, "'new\\ project$");
        let denied = picker.request(&json!({"id":3,"type":"activate","target_id":first}));
        assert!(denied["message"]
            .as_str()
            .unwrap()
            .contains("never activates"));
        let second = query(&mut picker, "new project", "all");
        assert_ne!(second["preferred_id"], first);
        let stale = picker.request(&json!({"id":4,"type":"activate","target_id":first}));
        assert!(stale["message"]
            .as_str()
            .unwrap()
            .contains("no longer available"));
        for text in [
            "",
            " ",
            "'",
            "^",
            "$",
            "!",
            "!excluded",
            "wanted !excluded",
            "a | b",
            "bad\nname",
        ] {
            let result = query(&mut picker, text, "all");
            assert_eq!(result["can_create"], false, "{text:?}");
            assert!(result_ids(&result).is_empty(), "{text:?}");
        }
        for scope in ["session", "window", "pane", "attention", "directory"] {
            assert_eq!(
                query(&mut picker, "new project", scope)["can_create"],
                false
            );
        }
        for field in ["path", "command"] {
            let result = picker.request(&json!({"id":5,"type":"query","query":"new project","scope":"all","search_field":field}));
            assert_eq!(result["can_create"], false);
        }
        let suppressed = picker.request(&json!({"id":6,"type":"query","query":"new project","search_field":"name","allow_create":false}));
        assert_eq!(suppressed["can_create"], false);
        let allowed = picker
            .request(&json!({"id":7,"type":"query","query":"new project","search_field":"name"}));
        assert_eq!(allowed["can_create"], true);
        assert_eq!(
            picker.request(
                &json!({"id":8,"type":"query","query":"new project","allow_create":"false"})
            )["type"],
            "error"
        );
        assert!(picker.pending_create.is_none());
        assert!(creation_label(&"x".repeat(161)).is_none());
        // Long path hints are still cheap lexical work; nonexistent paths and
        // network-looking input do not trigger filesystem probes while typing.
        assert!(creation_label(&format!("/Network/{}/project", "x".repeat(200))).is_some());
    }

    #[test]
    fn mac_picker_matcher_exact_unicode_suffix_and_literal_whitespace_regression() {
        use nucleo::pattern::Pattern;
        let mut matcher = nucleo::Matcher::new(Config::DEFAULT);
        let mut buffer = Vec::new();
        for (haystack, query, expected) in [
            ("/workspace/開発/4999", "'開発/4999", true),
            ("/workspace/開発/4999", "'4999", true),
            ("/workspace/開発/4999", "4999$", true),
            ("/workspace/開発/4999", "^/workspace/開発/4999$", true),
            ("/workspace/開発/4999", "!'4999", false),
            ("/workspace/開発/4999", "'4999\\ ", false),
            ("/workspace/開発/4999", "4999\\ $", false),
            ("/workspace/開発/4999 ", "4999\\ $", true),
            ("/workspace/4999", "'4999", true),
            ("/workspace/東京/9", "'9", true),
            ("/workspace/東京/other", "'4999", false),
        ] {
            let pattern = Pattern::parse(query, CaseMatching::Smart, Normalization::Smart);
            let haystack = nucleo::Utf32Str::new(haystack, &mut buffer);
            assert_eq!(
                pattern.score(haystack, &mut matcher).is_some(),
                expected,
                "query {query:?}"
            );
        }
    }

    #[test]
    fn mac_picker_exact_substrings_keep_digit_and_punctuation_prefixes() {
        let fixture = Fixture::new(json!([
            {"id":"equal","kind":"session","title":"12AB","search_name":"12AB"},
            {"id":"suffix","kind":"session","title":"prefix12ab","search_name":"prefix12ab"},
            {"id":"window-name","kind":"session","title":"12AB origin","search_name":"12AB origin"},
            {"id":"punctuation","kind":"session","title":"./SomePath origin","search_name":"./SomePath origin"},
            {"id":"single-prefix","kind":"session","title":"x1AB","search_name":"x1AB"},
            {"id":"unicode","kind":"session","title":"東京12AB","search_name":"東京12AB"}
        ]));
        for (text, expected) in [
            ("'12ab", vec!["equal", "suffix", "unicode", "window-name"]),
            ("'./somepath", vec!["punctuation"]),
            ("'1ab", vec!["single-prefix"]),
            ("'12AB", vec!["equal", "unicode", "window-name"]),
            ("!'12ab", vec!["punctuation", "single-prefix"]),
        ] {
            let mut picker = fixture.picker();
            picker.request(&json!({"id":1,"type":"open"}));
            let result =
                picker.request(&json!({"id":2,"type":"query","query":text,"search_field":"name"}));
            let mut ids = result_ids(&result);
            ids.sort_unstable();
            assert_eq!(ids, expected, "{text:?}");
            assert_eq!(result["can_create"], false, "{text:?}");
        }
    }

    #[test]
    fn mac_picker_case_sensitive_anchors_use_only_the_requested_slice() {
        let fixture = Fixture::new(json!([
            {"id":"prefix","kind":"session","title":"Alpha beta","search_name":"Alpha beta"},
            {"id":"lowercase","kind":"session","title":"alpha beta","search_name":"alpha beta"},
            {"id":"single","kind":"session","title":"AB","search_name":"AB"},
            {"id":"suffix","kind":"session","title":"12AB","search_name":"12AB"},
            {"id":"unicode","kind":"session","title":"東京AB","search_name":"東京AB"},
            {"id":"whitespace","kind":"session","title":" Alpha beta ","search_name":" Alpha beta "}
        ]));
        for (text, expected) in [
            ("^Alpha", vec!["prefix", "whitespace"]),
            ("^A", vec!["prefix", "single", "whitespace"]),
            ("AB$", vec!["single", "suffix", "unicode"]),
            ("!^Alpha", vec!["lowercase", "single", "suffix", "unicode"]),
        ] {
            let mut picker = fixture.picker();
            picker.request(&json!({"id":1,"type":"open"}));
            let result =
                picker.request(&json!({"id":2,"type":"query","query":text,"search_field":"name"}));
            let mut ids = result_ids(&result);
            ids.sort_unstable();
            assert_eq!(ids, expected, "{text:?}");
            assert_eq!(result["can_create"], false, "{text:?}");
        }
    }

    #[test]
    fn mac_picker_unicode_escaping_selects_the_literal_name() {
        for prefix in ["foo", "東京"] {
            let fixture = Fixture::new(json!([
                {"id":"space","kind":"session","title":format!("{prefix} x"),"search_name":format!("{prefix} x")},
                {"id":"slash-space","kind":"session","title":format!("{prefix}\\ x"),"search_name":format!("{prefix}\\ x")},
                {"id":"slash","kind":"session","title":format!("{prefix}\\foo"),"search_name":format!("{prefix}\\foo")},
                {"id":"double-slash","kind":"session","title":format!("{prefix}\\\\foo"),"search_name":format!("{prefix}\\\\foo")},
                {"id":"trailing","kind":"session","title":format!("{prefix}\\"),"search_name":format!("{prefix}\\")}
            ]));
            for (text, expected) in [
                (format!("'{prefix}\\ x"), vec!["space"]),
                (format!("^{prefix}\\ x$"), vec!["space"]),
                (
                    format!("!^{prefix}\\ x$"),
                    vec!["double-slash", "slash", "slash-space", "trailing"],
                ),
                (format!("'{prefix}\\foo"), vec!["slash"]),
                (format!("^{prefix}\\$"), vec![]),
            ] {
                let mut picker = fixture.picker();
                picker.request(&json!({"id":1,"type":"open"}));
                let result = picker.request(&json!({"id":2,"type":"query","query":text,"search_field":"name","allow_create":false}));
                let mut ids = result_ids(&result);
                ids.sort_unstable();
                assert_eq!(ids, expected, "{text:?}");
            }
        }
    }

    #[test]
    fn mac_picker_incremental_queries_match_fresh_submission() {
        let fixture = Fixture::new(json!([
            {"id":"space","kind":"session","title":"foo bar","search_name":"foo bar"},
            {"id":"dollar","kind":"session","title":"foo$","search_name":"foo$"},
            {"id":"dollar-word","kind":"session","title":"foo$bar","search_name":"foo$bar"},
            {"id":"backslash","kind":"session","title":"foo\\bar","search_name":"foo\\bar"},
            {"id":"plain","kind":"session","title":"foobar","search_name":"foobar"}
        ]));
        let mut incremental = fixture.picker();
        incremental.request(&json!({"id":1,"type":"open"}));
        for text in [
            "foo\\", "foo\\ ", "foo$", "foo$b", "foo\\", "foo\\$", "!foo", "!foo$", "", "foo",
            "foob", "foo", "^foo", "^foo$", "^foo$b", "missing", "",
        ] {
            let request = json!({"id":2,"type":"query","query":text,"search_field":"name"});
            let mut fresh = fixture.picker();
            fresh.request(&json!({"id":1,"type":"open"}));
            let expected = fresh.request(&request);
            let actual = incremental.request(&request);
            for key in ["matched", "can_create", "preferred_id"] {
                // Create IDs include a generation token; compare their content below.
                if key != "preferred_id" || actual["can_create"] != true {
                    assert_eq!(actual[key], expected[key], "{text:?}: {key}");
                }
            }
            if actual["can_create"] == true {
                assert_eq!(actual["rows"][0]["name"], expected["rows"][0]["name"]);
            } else {
                assert_eq!(result_ids(&actual), result_ids(&expected), "{text:?}");
            }
        }
    }

    #[test]
    fn mac_picker_field_switching_uses_independent_cached_columns() {
        let fixture = Fixture::new(json!([
            {"id":"name","kind":"pane","title":"needle","path":"/other","command":"other"},
            {"id":"path","kind":"pane","title":"other","path":"/needle","command":"other"},
            {"id":"command","kind":"pane","title":"other","path":"/other","command":"needle","search":"other needle"}
        ]));
        let mut picker = fixture.picker();
        picker.request(&json!({"id":1,"type":"open"}));
        fs::remove_file(&fixture.0).unwrap();
        for (field, expected) in [
            ("name", "name"),
            ("path", "path"),
            ("command", "command"),
            ("path", "path"),
            ("name", "name"),
        ] {
            let result = picker.request(&json!({"id":2,"type":"query","query":"needle","scope":"pane","search_field":field}));
            assert_eq!(result["search_field"], field);
            assert_eq!(result["matched"], 1);
            assert_eq!(result["preferred_id"], expected);
        }
        let all =
            picker.request(&json!({"id":3,"type":"query","query":"needle","search_field":"all"}));
        assert_eq!(all["matched"], 3);
        assert_eq!(
            picker
                .request(&json!({"id":4,"type":"query","query":"needle","search_field":"invalid"}))
                ["type"],
            "error"
        );
    }

    #[test]
    fn mac_picker_fixture_projects_browse_and_preview_never_touch_filesystem_or_rex() {
        let fixture = Fixture::new(json!([
            {"id":"pane","kind":"pane","title":"terminal"},
            {"id":"root","kind":"directory","title":"workspace","path":"/Network/never-probe/workspace"},
            {"id":"child","kind":"directory","title":"東京","path":"/Network/never-probe/workspace/東京"},
            {"id":"nested","kind":"directory","title":"nested","path":"/Network/never-probe/workspace/東京/nested"},
            {"id":"other","kind":"directory","title":"other","path":"/Network/never-probe/other"}
        ]));
        let mut picker = fixture.picker();
        let opened = picker.request(&json!({"id":1,"type":"open"}));
        assert_eq!(opened["total"], 5);
        assert_eq!(opened["directories_loaded"], false);
        assert_eq!(query(&mut picker, "", "directory")["matched"], 4);
        assert!(
            !picker.directories.loaded,
            "queries must never initiate discovery"
        );
        fs::remove_file(&fixture.0).unwrap();
        let root = picker
            .request(&json!({"id":2,"type":"directories","reset":true,"search_field":"name"}));
        assert_eq!(root["directories_loaded"], true);
        assert_eq!(root["search_field"], "name");
        let child = picker
            .request(&json!({"id":3,"type":"directories","base_id":"root","search_field":"path"}));
        assert_eq!(result_ids(&child), ["root", "child"]);
        assert_eq!(child["directories_base"], "/Network/never-probe/workspace");
        assert_eq!(child["search_field"], "path");
        let deep =
            picker.request(&json!({"id":4,"type":"directories","deep":true,"query":"nested"}));
        assert_eq!(deep["directories_deep"], true);
        assert_eq!(result_ids(&deep), ["nested"]);
        let parent = picker.request(&json!({"id":5,"type":"directories","parent":true}));
        assert_eq!(parent["directories_base"], "/Network/never-probe");
        assert_eq!(result_ids(&parent), ["root", "other"]);
        assert_eq!(parent["query"], "");
        let preview =
            picker.request(&json!({"id":6,"type":"preview","target_id":"root","lines":80}));
        assert_eq!(preview["type"], "preview");
        assert!(preview["text"]
            .as_str()
            .unwrap()
            .contains("no Rex connection or filesystem reads"));
        assert_eq!(
            picker.request(&json!({"id":7,"type":"activate","target_id":"root"}))["type"],
            "error"
        );
        assert_eq!(
            picker.request(&json!({"id":8,"type":"preview","target_id":"stale"}))["type"],
            "error"
        );
        assert_eq!(
            picker.request(&json!({"id":9,"type":"preview","target_id":"root","lines":201}))
                ["type"],
            "error"
        );
        assert_eq!(
            picker.request(&json!({"id":10,"type":"directories","reset":true,"parent":true}))
                ["type"],
            "error"
        );
        assert_eq!(
            picker.request(&json!({"id":11,"type":"directories","search_field":"invalid"}))["type"],
            "error"
        );
    }

    fn tree_rows() -> Value {
        // Source deliberately lists every tab before every pane. Duplicate
        // display names must never merge groups or become selection keys.
        json!([
            {"id":"s1","kind":"session","title":"same project"},
            {"id":"s2","kind":"session","title":"same project"},
            {"id":"w1","kind":"window","parent_id":"s1","title":"same tab"},
            {"id":"w2","kind":"window","parent_id":"s1","title":"same tab"},
            {"id":"w3","kind":"window","parent_id":"s2","title":"same tab"},
            {"id":"p1","kind":"pane","parent_id":"w1","title":"xxneedle"},
            {"id":"p2","kind":"pane","parent_id":"w2","title":"xneedle"},
            {"id":"p3","kind":"pane","parent_id":"w3","title":"needle"},
            {"id":"spare1","kind":"pane","parent_id":"w1","title":"other"},
            {"id":"spare2","kind":"pane","parent_id":"w2","title":"other"},
            {"id":"spare3","kind":"pane","parent_id":"w3","title":"other"}
        ])
    }

    #[test]
    fn mac_picker_combined_rows_keep_pane_search_scopes_and_attention_once() {
        let fixture = Fixture::new(json!([
            {"id":"s","kind":"session","title":"work"},
            {"id":"w","kind":"window","parent_id":"s","title":"editor"},
            {"id":"p","kind":"pane","parent_id":"w","title":"Refactor 日本語 parser",
                "detail":"codex --resume task-42","path":"/workspace/deep/review","agent_state":"approve","agent_name":"Codex"}
        ]));
        let mut picker = fixture.picker();
        let result = picker.request(&json!({"id":1,"type":"open"}));
        assert_eq!(result_ids(&result), ["s", "w"]);
        assert_eq!(result["attention_count"], 1);
        let row = &result["rows"][1];
        assert_eq!(row["kind"], "window");
        assert_eq!(row["pane_id"], "p");
        assert_eq!(row["combined"], true);
        assert_eq!(row["name"], "editor");
        assert!(row["actions"].as_array().unwrap().contains(&json!("send")));
        assert!(row["actions"]
            .as_array()
            .unwrap()
            .contains(&json!("rename")));
        assert!(row["detail"].as_str().unwrap().contains("日本語"));
        assert!(row["detail"].as_str().unwrap().contains("codex --resume"));
        assert_eq!(row["path"], "/workspace/deep/review");
        for scope in ["window", "pane", "attention"] {
            let scoped = query(&mut picker, "", scope);
            assert_eq!(scoped["total"], 1, "scope {scope}");
            assert_eq!(scoped["matched"], 1);
            assert_eq!(scoped["shown_matches"], 1);
            assert_eq!(scoped["preferred_id"], "w");
            assert_eq!(scoped["rows"][1]["context_only"], false);
        }
        for (needle, expected) in [
            ("日本語", json!({"detail":[9,3]})),
            ("task-42", json!({"detail":[37,7]})),
            ("deep/review", json!({"path":[11,11]})),
            ("approve", Value::Null),
        ] {
            let result = query(&mut picker, needle, "pane");
            assert_eq!(result["preferred_id"], "w");
            assert_eq!(result["rows"][1]["matches"], expected, "{needle}");
        }
        for operation in ["close", "send", "create-session", "preview"] {
            let denied = picker.request(&json!({"id":9,"type":"action","operation":operation,
                "target_id":"w","value":"literal input","confirmed":true}));
            assert_eq!(denied["id"], 9);
            assert_eq!(denied["type"], "error");
            assert!(denied["message"]
                .as_str()
                .unwrap()
                .contains("never performs Rex actions"));
        }
    }

    #[test]
    fn mac_picker_attention_uses_verified_states_and_counts_combined_and_split_once() {
        let fixture = Fixture::new(json!([]));
        let mut windows = Vec::new();
        let mut metadata = serde_json::Map::new();
        for (id, state, kind, owner_pid, owner_name) in [
            ("approve", "blocked", "permission", 42, "bash"),
            ("question", "blocked", "question", 42, "bash"),
            ("idle", "idle", "", 42, "bash"),
            ("done", "done", "", 42, "bash"),
            ("error", "error", "", 42, "bash"),
            ("working", "working", "", 42, "bash"),
            ("old-pid", "blocked", "permission", 99, "bash"),
            ("old-name", "blocked", "permission", 42, "other"),
        ] {
            let block = format!("block:{id}");
            let mut blocks =
                vec![json!({"block_id":block,"label":"approve input misleading label"})];
            if id == "question" {
                blocks.push(json!({"block_id":"block:spare","label":"idle shell"}));
            }
            windows.push(
                json!({"window_id":format!("window:{id}"),"label":format!("tab {id}"),
                "layers":[{"blocks":blocks}]}),
            );
            metadata.insert(
                block,
                json!({
                    "foreground":{"pid":42,"name":"bash","argv0":"bash"},
                    "program_status":{"records":[{"state":state,"kind":kind,"title":"Task status",
                        "app":if id == "question" {"custom-agent"} else {"codex"},
                        "owner":{"pid":owner_pid,"name":owner_name}}]}
                }),
            );
        }
        fs::write(
            &fixture.0,
            json!({"version":1,
                "sessions":[{"session_id":"session:tasks","label":"tasks"}],
                "views":{"session:tasks":{"windows":windows}},"metadata":metadata
            })
            .to_string(),
        )
        .unwrap();
        let mut context = empty_context();
        context.snapshot_file = Some(fixture.0.clone());
        let snapshot = rex::collect(&context).unwrap();
        let mut picker = Picker::new(None, empty_context());
        picker.replace(snapshot_rows(&snapshot)).unwrap();
        picker.opened = true;
        let attention = query(&mut picker, "", "attention");
        assert_eq!(attention["total"], 2);
        assert_eq!(attention["matched"], 2);
        assert_eq!(attention["shown_matches"], 2);
        assert_eq!(attention["attention_count"], 2);
        assert_eq!(
            result_ids(&attention),
            [
                "session:tasks",
                "window:approve",
                "window:question",
                "block:question"
            ]
        );
        assert_eq!(attention["rows"][1]["agent_state"], "approve");
        assert_eq!(attention["rows"][1]["combined"], true);
        assert_eq!(attention["rows"][2]["context_only"], true);
        assert_eq!(attention["rows"][3]["agent_state"], "input");
        for id in ["idle", "done", "error", "working", "old-pid", "old-name"] {
            assert!(!picker.rows[picker.by_id[&format!("window:{id}")]].attention());
        }
        for id in ["old-pid", "old-name"] {
            assert!(picker.rows[picker.by_id[&format!("window:{id}")]]
                .agent_state
                .is_none());
        }
        assert_eq!(
            query(&mut picker, "no-such-task", "attention")["attention_count"],
            2
        );
    }

    #[test]
    fn mac_picker_tree_preorder_and_scopes_keep_contextual_ancestors() {
        let fixture = Fixture::new(tree_rows());
        let mut picker = fixture.picker();
        let opened = picker.request(&json!({"id":1,"type":"open"}));
        assert_eq!(
            result_ids(&opened),
            ["s1", "w1", "p1", "spare1", "w2", "p2", "spare2", "s2", "w3", "p3", "spare3"]
        );
        assert_eq!(opened["shown_matches"], 11);
        assert_eq!(opened["preferred_id"], "s1");
        assert!(opened["rows"]
            .as_array()
            .unwrap()
            .iter()
            .all(|row| row["context_only"] == false));

        let panes = query(&mut picker, "", "pane");
        assert_eq!(result_ids(&panes), result_ids(&opened));
        assert_eq!(panes["total"], 6);
        assert_eq!(panes["matched"], 6);
        assert_eq!(panes["shown_matches"], 6);
        assert_eq!(panes["preferred_id"], "p1");
        for row in panes["rows"].as_array().unwrap() {
            assert_eq!(row["context_only"], row["kind"] != "pane");
        }

        let tabs = query(&mut picker, "", "window");
        assert_eq!(result_ids(&tabs), ["s1", "w1", "w2", "s2", "w3"]);
        assert_eq!(tabs["shown_matches"], 3);
        assert_eq!(tabs["preferred_id"], "w1");
        assert_eq!(tabs["rows"][1]["parent_id"], "s1");
        assert_eq!(result_ids(&query(&mut picker, "", "session")), ["s1", "s2"]);
    }

    #[test]
    fn mac_picker_tree_groups_follow_best_descendant_and_prefer_actual_match() {
        let fixture = Fixture::new(tree_rows());
        let mut picker = fixture.picker();
        picker.request(&json!({"id":1,"type":"open"}));
        let result = query(&mut picker, "needle", "pane");
        assert_eq!(
            result_ids(&result),
            ["s2", "w3", "p3", "s1", "w2", "p2", "w1", "p1"]
        );
        assert_eq!(result["preferred_id"], "p3");
        assert_eq!(result["matched"], 3);
        assert_eq!(result["shown_matches"], 3);
        assert_eq!(result["rows"][0]["context_only"], true);
        assert_eq!(result["rows"][2]["context_only"], false);
        let only = query(&mut picker, "^needle$", "all");
        assert_eq!(result_ids(&only), ["s2", "w3", "p3"]);
        assert_eq!(only["preferred_id"], "p3");
        assert_eq!(only["matched"], 1);
        let empty = picker.request(&json!({"id":9,"type":"query","query":"no-such-match","scope":"all","allow_create":false}));
        assert!(result_ids(&empty).is_empty());
        assert_eq!(empty["matched"], 0);
        assert_eq!(empty["shown_matches"], 0);
        assert_eq!(empty["preferred_id"], Value::Null);
    }

    #[test]
    fn mac_picker_tree_cap_never_orphans_matches_or_miscounts_context() {
        let mut rows = Vec::new();
        for index in 0..40 {
            rows.extend([
                json!({"id":format!("s{index}"),"kind":"session","title":"project"}),
                json!({"id":format!("w{index}"),"parent_id":format!("s{index}"),"kind":"window","title":"tab"}),
                json!({"id":format!("p{index}"),"parent_id":format!("w{index}"),"kind":"pane","title":"needle"}),
                json!({"id":format!("spare{index}"),"parent_id":format!("w{index}"),"kind":"pane","title":"other"}),
            ]);
        }
        let fixture = Fixture::new(json!(rows));
        let mut picker = fixture.picker();
        let opened = picker.request(&json!({"id":1,"type":"open"}));
        assert_eq!(opened["rows"].as_array().unwrap().len(), MAX_ROWS);
        assert_eq!(opened["shown_matches"], MAX_ROWS);
        assert_eq!(opened["matched"], 160);
        let result = query(&mut picker, "needle", "pane");
        assert_eq!(result["matched"], 40);
        assert_eq!(result["shown_matches"], 33);
        assert_eq!(result["preferred_id"], "p0");
        assert_eq!(result["rows"].as_array().unwrap().len(), 99);
        let mut preceding = HashSet::new();
        for row in result["rows"].as_array().unwrap() {
            if let Some(parent) = row["parent_id"].as_str() {
                assert!(preceding.contains(parent), "orphan row: {row}");
            }
            preceding.insert(row["id"].as_str().unwrap());
        }
    }

    #[test]
    fn mac_picker_tree_rejects_cycles_missing_parents_and_wrong_levels() {
        for invalid in [
            json!([{"id":"p","kind":"pane","title":"pane","parent_id":"missing"}]),
            json!([{"id":"s","kind":"session","title":"session","parent_id":"s"}]),
            json!([{"id":"s","kind":"session","title":"session","parent_id":"w"},
                   {"id":"w","kind":"window","title":"tab","parent_id":"s"}]),
            json!([{"id":"s","kind":"session","title":"session"},
                   {"id":"p","kind":"pane","title":"pane","parent_id":"s"}]),
            json!([{"id":"s","kind":"session","title":"session","parent_id":42}]),
        ] {
            let fixture = Fixture::new(invalid);
            let mut picker = fixture.picker();
            assert_eq!(
                picker.request(&json!({"id":1,"type":"open"}))["type"],
                "error"
            );
        }
        let fixture = Fixture::new(json!([
            {"id":"tab","kind":"window","title":"flat tab"},
            {"id":"pane","kind":"pane","title":"flat pane","parent_id":null}
        ]));
        let mut picker = fixture.picker();
        let result = picker.request(&json!({"id":1,"type":"open"}));
        assert_eq!(result_ids(&result), ["tab", "pane"]);
        assert!(result["rows"]
            .as_array()
            .unwrap()
            .iter()
            .all(|r| r["parent_id"].is_null()));
    }

    #[test]
    fn overlapping_inventory_exposes_browsed_projects_without_rebuilding_rows() {
        let mut picker = Picker::new(None, empty_context());
        let snapshot = Snapshot::default();
        let paths = vec!["/example/overlap".to_owned()];
        let rows = directories::candidates(crate::projects::cached_paths(&snapshot, &paths));
        picker.replace(rows).unwrap();
        picker.opened = true;
        picker.snapshot = Some(snapshot);
        let catalog = picker.rows.as_ptr();
        assert_eq!(query(&mut picker, "overlap", "all")["matched"], 0);
        picker.lazy_projects.paths = Some(paths);
        assert_eq!(query(&mut picker, "overlap", "all")["matched"], 1);
        assert_eq!(picker.rows.as_ptr(), catalog);
        assert_eq!(query(&mut picker, "overlap", "directory")["matched"], 1);
        assert_eq!(picker.rows.len(), 1);
    }

    #[test]
    fn retained_project_names_search_beyond_blank_suggestions_after_scope_changes() {
        let mut picker = Picker::new(None, empty_context());
        let mut rows: Vec<_> = (0..30)
            .map(|i| Candidate {
                id: format!("history:{i}"),
                kind: "directory".into(),
                title: format!("older-project-{i:02}"),
                name: format!("older-project-{i:02}"),
                name_search: format!("older-project-{i:02}"),
                search: format!("older-project-{i:02} /Network/do-not-probe/{i}"),
                path: format!("/Network/do-not-probe/{i}"),
                main_recent: true,
                directory_visible: true,
                ..Candidate::default()
            })
            .collect();
        rows.push(Candidate {
            id: "live".into(),
            kind: "session".into(),
            title: "Live".into(),
            search: "Live".into(),
            ..Candidate::default()
        });
        picker.replace(rows).unwrap();
        picker.search_field = SearchField::Name;
        for scope in ["all", "directory", "all"] {
            picker.scope = scope.into();
            picker.query.clear();
            let blank = picker.results(1, Instant::now()).unwrap();
            assert_eq!(
                blank["rows"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .filter(|row| row["kind"] == "directory")
                    .count(),
                crate::projects::suggestion_limit().min(30)
            );
            for query in ["oldprj29", "^older-project-29$"] {
                picker.query = query.into();
                let found = picker.results(2, Instant::now()).unwrap();
                assert_eq!(found["preferred_id"], "history:29", "{scope}/{query}");
                assert_eq!(found["rows"][0]["path"], "/Network/do-not-probe/29");
            }
        }
    }

    #[test]
    fn mac_picker_open_selects_the_last_other_session_without_reordering() {
        let fixture = Fixture::new(json!([]));
        let sessions = ["current", "old", "previous"];
        let views: serde_json::Map<_, _> = sessions.iter().map(|name| {
            (format!("session:{name}"), json!({"windows":[{
                "window_id":format!("window:{name}"),"label":"tab","layers":[{
                    "kind":"tiled","blocks":[{"block_id":format!("block:{name}"),"label":"pane"}]
                }]
            }]}))
        }).collect();
        fs::write(&fixture.0, json!({"version":1,
            "sessions":sessions.iter().map(|name| json!({"session_id":format!("session:{name}"),"label":name})).collect::<Vec<_>>(),
            "views":views,"metadata":{},
            "mru":{"session:current":300,"session:previous":200,"session:old":100,"session:closed":400}
        }).to_string()).unwrap();
        // These are the same highest-stamped surviving non-origin targets
        // selected by the Last Session shortcut, independent of catalog order.
        for (origin, previous) in [
            ("current", "previous"),
            ("previous", "current"),
            ("old", "current"),
        ] {
            let mut context = empty_context();
            context.session_id = format!("session:{origin}");
            context.snapshot_file = Some(fixture.0.clone());
            let snapshot = rex::collect(&context).unwrap();
            let mut picker = Picker::new(None, context);
            picker.replace(snapshot_rows(&snapshot)).unwrap();
            picker.preferred_session_id = previous_session(&snapshot);
            for scope in ["all", "session"] {
                picker.scope = scope.into();
                let result = picker.results(1, Instant::now()).unwrap();
                let rows = result["rows"].as_array().unwrap();
                assert_eq!(result["preferred_id"], format!("session:{previous}"));
                let roots: Vec<_> = rows.iter().filter(|row| row["kind"] == "session").collect();
                assert_eq!(roots.len(), 3);
                assert_eq!(roots.iter().map(|row| row["id"].as_str().unwrap()).collect::<Vec<_>>(),
                    ["session:current", "session:old", "session:previous"]);
                let current = roots.iter().find(|row| row["id"] == format!("session:{origin}")).unwrap();
                assert_eq!(current["current"], true);
            }
            picker.query = "old".into();
            picker.scope = "all".into();
            let searched = picker.results(2, Instant::now()).unwrap();
            assert_eq!(searched["preferred_id"], "session:old");
        }
    }

    #[test]
    fn mac_picker_previous_session_survives_the_result_limit_without_reordering() {
        let mut snapshot = Snapshot::default();
        snapshot.current.session_key = "session:0".into();
        snapshot.sessions = (0..125).map(|i| crate::model::Session {
            key: format!("session:{i}"), name: format!("Session {i}"),
            window_count: "0".into(), attached: false, last: i,
            path: String::new(),
            target: Target::Rex { session_id: format!("session:{i}"), window_id: None, block_id: None },
        }).collect();
        let mut picker = Picker::new(None, empty_context());
        picker.replace(snapshot_rows(&snapshot)).unwrap();
        picker.preferred_session_id = previous_session(&snapshot);
        for scope in ["all", "session"] {
            picker.scope = scope.into();
            let result = picker.results(1, Instant::now()).unwrap();
            assert_eq!(result["preferred_id"], "session:124");
            assert_eq!(result["rows"].as_array().unwrap().len(), MAX_ROWS);
            let mut expected: Vec<_> = (0..99).map(|i| format!("session:{i}")).collect();
            expected.push("session:124".into());
            assert_eq!(result_ids(&result), expected);
        }
        picker.action_filter = "rename".into();
        let action = picker.results(2, Instant::now()).unwrap();
        assert_eq!(action["preferred_id"], "session:0");

        // Equal or missing history uses the same first surviving catalog
        // session as prefix+L rather than reversing the tie.
        for session in &mut snapshot.sessions { session.last = 0; }
        assert_eq!(previous_session(&snapshot).as_deref(), Some("session:1"));
        snapshot.current.session_key.clear();
        assert_eq!(previous_session(&snapshot), None);
    }

    #[test]
    fn mac_picker_context_skips_missing_fields_and_keeps_printable_text() {
        let mut text = row_context(&["work", " 東京 λ ", "", "  "]);
        let original = text.as_ptr();
        clean_in_place(&mut text);
        assert_eq!(text, "work · 東京 λ");
        assert_eq!(text.as_ptr(), original);
        let mut text = row_context(&["", "東京\nλ", "", "codex\u{0085}run"]);
        clean_in_place(&mut text);
        assert_eq!(text, "東京 λ · codex run");
        assert_eq!(row_context(&["", "", ""]), "");
    }

    #[test]
    fn mac_picker_real_snapshot_preserves_catalog_then_tab_pane_preorder() {
        let fixture = Fixture::new(json!([]));
        let window = |id: &str, pane: &str| {
            json!({"window_id":id,"label":"tab","layers":[
            {"kind":"tiled","blocks":[{"block_id":pane,"label":"pane"}]}]})
        };
        let mut split = window("window:a", "block:a");
        split["layers"][0]["blocks"]
            .as_array_mut()
            .unwrap()
            .push(json!({"block_id":"block:a2","label":"second pane"}));
        fs::write(&fixture.0, json!({"version":1,
            "sessions":[{"session_id":"session:old","label":"old"},{"session_id":"session:new","label":"new"}],
            "views":{
                "session:old":{"windows":[split,window("window:b","block:b")]},
                "session:new":{"windows":[window("window:c","block:c")]}
            },"metadata":{},"mru":{"session:old":1,"session:new":2}
        }).to_string()).unwrap();
        let mut context = empty_context();
        context.snapshot_file = Some(fixture.0.clone());
        let snapshot = rex::collect(&context).unwrap();
        let mut picker = Picker::new(None, empty_context());
        picker.replace(snapshot_rows(&snapshot)).unwrap();
        let result = picker.results(1, Instant::now()).unwrap();
        assert_eq!(
            result_ids(&result),
            [
                "session:old",
                "window:a",
                "block:a",
                "block:a2",
                "window:b",
                "session:new",
                "window:c",
            ]
        );
        assert_eq!(result["rows"][6]["pane_id"], "block:c");
        assert_eq!(result["rows"][6]["combined"], true);
        assert_eq!(result["rows"][2]["parent_id"], "window:a");
        assert_eq!(result["rows"][0]["subtitle"], "2 tabs");
        assert_eq!(result["rows"][5]["subtitle"], "1 tab");
        assert!(result["rows"]
            .as_array()
            .unwrap()
            .iter()
            .all(|r| r["current"] == false));
        let combined = &picker.rows[picker.by_id["window:b"]];
        let selected = combined.activation_target();
        assert_eq!(
            selected,
            Some(&Target::Rex {
                session_id: "session:old".into(),
                window_id: Some("window:b".into()),
                block_id: Some("block:b".into())
            })
        );
        assert_eq!(
            combined.target,
            Some(Target::Rex {
                session_id: "session:old".into(),
                window_id: Some("window:b".into()),
                block_id: None
            })
        );
        assert!(!picker.by_id.contains_key("block:b"));
        let action = combined.action_selection().unwrap();
        assert_eq!(Some(action.target), combined.target);
        assert_eq!(action.pane_target.as_ref(), combined.activation_target());
        picker.opened = true;
        let split = query(&mut picker, "second", "pane");
        assert_eq!(split["preferred_id"], "block:a2");
        assert_eq!(split["rows"][2]["matches"], json!({"name":[0,6]}));
        let parent = query(&mut picker, "old", "window");
        assert!(parent["rows"].as_array().unwrap().iter().all(|row| row.get("matches").is_none()));
    }

    #[test]
    fn mac_picker_strong_session_names_beat_close_project_suggestions() {
        let fixture = Fixture::new(json!([
            {"id":"hunt","kind":"session","title":"sui-hunt","path":"/Users/dev/projects/sui-hunt",
             "search":"sui-hunt /Users/dev/projects/sui-hunt","search_name":"sui-hunt"},
            {"id":"hudi","kind":"directory","title":"hudi","path":"/opt/hudi","search_name":"hudi"},
            {"id":"sui","kind":"directory","title":"sui","path":"/opt/sui","search_name":"sui"}
        ]));
        let mut picker = fixture.picker();
        let opened = picker.request(&json!({"id":1,"type":"open"}));
        assert_eq!(result_ids(&opened), ["hunt", "hudi", "sui"]);
        fs::remove_file(&fixture.0).unwrap();
        for field in ["all", "name"] {
            // Include narrowing, backspacing, and explicit exact/prefix syntax.
            for text in ["hu", "sui", "hd", "hu", "'hu", "^sui", "'sui", "hd"] {
                let result = picker.request(&json!({"id":2,"type":"query",
                    "query":text,"scope":"all","search_field":field}));
                let expected = if text == "hd" { "hudi" } else { "hunt" };
                assert_eq!(result["preferred_id"], expected, "{field}: {text}");
                assert_eq!(result_ids(&result)[0], expected, "{field}: {text}");
                assert_eq!(result["can_create"], false);
                if text == "hd" && field == "all" {
                    // Both match: the session's weak path hit must not get a bonus.
                    assert!(result_ids(&result).contains(&"hunt"));
                }
            }
        }
        let projects = query(&mut picker, "hu", "directory");
        assert_eq!(projects["preferred_id"], "hudi");
        let cleared = query(&mut picker, "", "all");
        assert_eq!(result_ids(&cleared), result_ids(&opened));
    }

    #[test]
    fn mac_picker_session_preference_preserves_stronger_projects_and_query_rules() {
        let fixture = Fixture::new(json!([
            {"id":"weak","kind":"session","title":"c a f e · 開 notes 発","search_name":"c a f e · 開 notes 発"},
            {"id":"unicode","kind":"directory","title":"café-開発","path":"/opt/café-開発","search_name":"café-開発"},
            {"id":"inside","kind":"session","title":"xxneedle","search_name":"xxneedle"},
            {"id":"needle","kind":"directory","title":"needle","path":"/opt/needle","search_name":"needle"},
            {"id":"case","kind":"session","title":"HUNT","search_name":"HUNT"},
            {"id":"lower","kind":"directory","title":"hunt","path":"/opt/hunt","search_name":"hunt"}
        ]));
        let mut picker = fixture.picker();
        picker.request(&json!({"id":1,"type":"open"}));
        for (text, expected) in [
            ("cafe", "unicode"), ("開発", "unicode"), ("needle", "needle"),
            ("^hunt$", "case"), ("^HUNT$", "case"),
            ("^hunt$ !HUNT", "lower"), ("hunt !HUNT", "lower"),
        ] {
            let result = picker.request(&json!({"id":2,"type":"query",
                "query":text,"scope":"all","search_field":"name"}));
            assert_eq!(result["preferred_id"], expected, "{text}");
            assert_eq!(result_ids(&result)[0], expected, "{text}");
        }
    }

    #[test]
    fn mac_picker_protocol_waits_for_open_and_recovers_after_invalid_json() {
        let fixture =
            Fixture::new(json!([{"id":"one","kind":"pane","title":"quoted \"title\"\n"}]));
        let mut picker = fixture.picker();
        let mut output = Vec::new();
        run_protocol(&mut picker, &mut io::Cursor::new(b""), &mut output).unwrap();
        assert!(
            output.is_empty(),
            "there must be no unsolicited initialization response"
        );
        let input = b"{\"id\":1,\"type\":\"query\",\"query\":\"\"}\ninvalid\n{\"id\":3,\"type\":\"open\"}\n{\"id\":4,\"type\":\"query\",\"query\":\"title\"}\n";
        run_protocol(&mut picker, &mut io::Cursor::new(input), &mut output).unwrap();
        let responses: Vec<Value> = String::from_utf8(output)
            .unwrap()
            .lines()
            .map(|line| serde_json::from_str(line).unwrap())
            .collect();
        assert_eq!(responses.len(), 4);
        assert_eq!(responses[0]["id"], 1);
        assert_eq!(responses[0]["type"], "error");
        assert_eq!(responses[1]["id"], Value::Null);
        assert_eq!(responses[2]["id"], 3);
        assert_eq!(responses[2]["rows"][0]["title"], "quoted \"title\" ");
        assert_eq!(responses[3]["matched"], 1);
    }

    #[test]
    fn mac_picker_ranks_matches_and_searches_full_unicode_metadata() {
        let fixture = Fixture::new(json!([
            {"id":"other","kind":"pane","title":"xalpha"},
            {"id":"exact","kind":"pane","title":"alpha"},
            {"id":"unicode","kind":"window","title":"Café 開発 👩‍💻","path":"/very/long/path/unique-suffix"},
            {"id":"hidden","kind":"session","title":"display","search":"full untruncated metadata"}
        ]));
        let mut picker = fixture.picker();
        assert_eq!(picker.request(&json!({"id":1,"type":"open"}))["matched"], 4);
        assert_eq!(query(&mut picker, "alpha", "all")["rows"][0]["id"], "exact");
        assert_eq!(query(&mut picker, "alphabet", "all")["matched"], 0);
        assert_eq!(query(&mut picker, "alpha", "all")["matched"], 2);
        assert_eq!(query(&mut picker, "", "all")["matched"], 4);
        for text in ["cafe", "開発", "👩‍💻", "unique-suffix"] {
            let result = query(&mut picker, text, "all");
            assert_eq!(result["matched"], 1, "query: {text}");
            assert_eq!(result["rows"][0]["id"], "unicode");
        }
        assert_eq!(
            query(&mut picker, "untruncated", "all")["rows"][0]["id"],
            "hidden"
        );
        let scoped = query(&mut picker, "alpha", "window");
        assert_eq!(scoped["total"], 1);
        assert_eq!(scoped["matched"], 0);
    }

    #[test]
    fn mac_picker_caps_results_without_losing_total_or_matches() {
        let rows: Vec<Value> = (0..5000)
            .map(|index| {
                json!({"id":format!("id-{index}"),
            "kind":"pane","title":format!("project-{index:04}")})
            })
            .collect();
        let fixture = Fixture::new(json!(rows));
        let mut picker = fixture.picker();
        let result = picker.request(&json!({"id":55,"type":"open"}));
        assert_eq!(result["id"], 55);
        assert_eq!(result["total"], 5000);
        assert_eq!(result["matched"], 5000);
        assert_eq!(result["rows"].as_array().unwrap().len(), MAX_ROWS);
        assert_eq!(result["rows"][0]["id"], "id-0");
        assert_eq!(
            query(&mut picker, "project-4999", "pane")["rows"][0]["id"],
            "id-4999"
        );
        // Querying never rereads the fixture or performs a Rex request.
        fs::remove_file(&fixture.0).unwrap();
        assert_eq!(query(&mut picker, "project-4999", "pane")["matched"], 1);
    }

    #[test]
    fn mac_picker_refresh_removes_stale_targets_and_fixture_never_activates() {
        let fixture = Fixture::new(json!([{"id":"old","kind":"pane","title":"old"}]));
        let mut picker = fixture.picker();
        picker.request(&json!({"id":1,"type":"open"}));
        let response = picker.request(&json!({"id":2,"type":"activate","target_id":"old"}));
        assert!(response["message"]
            .as_str()
            .unwrap()
            .contains("never activates"));
        fixture.write(json!([{"id":"new","kind":"pane","title":"new"}]));
        let refreshed = picker.request(&json!({"id":3,"type":"refresh"}));
        assert_eq!(refreshed["rows"][0]["id"], "new");
        let stale = picker.request(&json!({"id":4,"type":"activate","target_id":"old"}));
        assert!(stale["message"]
            .as_str()
            .unwrap()
            .contains("no longer available"));
        fs::write(&fixture.0, b"invalid").unwrap();
        assert_eq!(
            picker.request(&json!({"id":5,"type":"open"}))["type"],
            "error"
        );
        assert_eq!(
            query(&mut picker, "", "all")["message"],
            "Open the picker first"
        );
    }

    #[test]
    fn mac_picker_rejects_ambiguous_or_disconnected_clients() {
        let local = |id: &str| {
            json!({"client_id":id,"info":{"kind":"app","platform":"macos"},
            "principal":{"kind":"peer","transport":"unix"}})
        };
        let mut old = local("old");
        old["connection_state"] = json!("lost");
        let clients = json!({"clients":[local("one"),local("two"),old]});
        assert!(choose_client(&clients, "")
            .unwrap_err()
            .contains("Multiple"));
        assert_eq!(choose_client(&clients, "two").unwrap(), "two");
        assert!(choose_client(&clients, "old").is_err());
        assert!(choose_client(&clients, "unknown").is_err());
        assert_eq!(
            choose_client(&json!({"clients":[local("one")]}), "").unwrap(),
            "one"
        );
        assert!(choose_client(&json!({"clients":[]}), "").is_err());
        let mut nonlocal = Vec::new();
        let mut ios = local("ios");
        ios["info"]["platform"] = json!("ios");
        nonlocal.push(ios);
        let mut remote = local("remote");
        remote["principal"]["transport"] = json!("tcp");
        nonlocal.push(remote);
        let mut forwarded = local("forwarded");
        forwarded["principal"]["path"] = json!(["login-server"]);
        nonlocal.push(forwarded);
        let mut cli = local("cli");
        cli["info"]["kind"] = json!("cli");
        nonlocal.push(cli);
        for client in nonlocal {
            let clients = json!({"clients":[local("one"),client]});
            assert_eq!(choose_client(&clients, "").unwrap(), "one");
            assert!(choose_client(&clients, client["client_id"].as_str().unwrap()).is_err());
        }
        let mut direct = local("direct");
        direct["principal"]["path"] = json!([]);
        assert_eq!(
            choose_client(&json!({"clients":[direct]}), "").unwrap(),
            "direct"
        );
    }

    #[test]
    fn mac_picker_rejects_invalid_scope_duplicate_ids_and_oversized_requests() {
        let fixture = Fixture::new(json!([{"id":"one","kind":"pane","title":"one"}]));
        let mut picker = fixture.picker();
        picker.request(&json!({"id":1,"type":"open"}));
        assert_eq!(query(&mut picker, "", "invalid")["type"], "error");
        assert_eq!(
            picker.request(&json!({"id":2,"type":"query","query":"","scope":1}))["type"],
            "error"
        );
        assert_eq!(
            query(&mut picker, &"x".repeat(MAX_QUERY + 1), "all")["type"],
            "error"
        );
        assert_eq!(
            picker.request(&json!({"id":-1,"type":"refresh"}))["type"],
            "error"
        );
        fixture.write(json!([{"id":"one","kind":"pane","title":"one"},{"id":"one","kind":"pane","title":"two"}]));
        assert_eq!(
            picker.request(&json!({"id":3,"type":"refresh"}))["type"],
            "error"
        );
        let mut output = Vec::new();
        run_protocol(
            &mut picker,
            &mut io::Cursor::new(vec![b'x'; MAX_REQUEST + 500]),
            &mut output,
        )
        .unwrap();
        let response: Value = serde_json::from_slice(&output).unwrap();
        assert!(response["message"].as_str().unwrap().contains("64 KiB"));
    }
}
