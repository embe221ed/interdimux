#![cfg(feature = "macos-picker")]

use serde_json::{json, Value};
use std::fs;
use std::io::{BufRead, BufReader, Write};
use std::path::Path;
use std::process::{Command, Stdio};

#[cfg(unix)]
#[test]
fn native_picker_publishes_fast_hosts_while_slow_hosts_are_pending() {
    use std::os::unix::fs::PermissionsExt;
    use std::time::{Duration, Instant};

    let temp = std::env::temp_dir().join(format!("imux-remote-picker-{}", std::process::id()));
    fs::create_dir(&temp).unwrap();
    let rex = temp.join("rex");
    let release = temp.join("release-slow-host");
    let release_layout = temp.join("release-fast-layout");
    let release_metadata = temp.join("release-fast-metadata");
    let rejected_switch = temp.join("rejected-switch");
    fs::write(&rex, r#"#!/bin/sh
case " $* " in
    *' hosts list --json '*)
        printf '%s\n' '{"hosts":[{"host":{"label":"slow-vps","host_id":"slow","endpoints":["ssh://slow"]}},{"host":{"label":"fast-vps","host_id":"fast"}}]}' ;;
    # No Enter connection (M-798): every remote Enter here is a one-shot commit.
    *'imux:enter-connection'*) exit 3 ;;
    *' --server=slow-vps api call session.bootstrap '*)
        echo 'Rex RPC code=method_not_found' >&2; exit 1 ;;
    *' --server=slow-vps '*)
        until [ -e "$IMUX_TEST_RELEASE_HOST" ]; do sleep 0.02; done
        printf '%s\n' '{"host_id":"slow","sessions":[{"session_id":"session:local","label":"Slow workspace"}]}' ;;
    *' --server=fast-vps '*'com.superlogical.terminal.title'*)
        until [ -e "$IMUX_TEST_RELEASE_METADATA" ]; do sleep 0.02; done
        printf '%s\n' '{"host_id":"fast","metadata":{"block:fast":{"foreground":{"pid":1,"name":"nvim","cwd":"/remote/editor"},"title":"Editor project","title_owner":{"pid":1,"name":"nvim"}}}}' ;;
    *' --server=fast-vps '*'session.attach_all'*)
        until [ -e "$IMUX_TEST_RELEASE_LAYOUT" ]; do sleep 0.02; done
        printf '%s\n' '{"host_id":"fast","layouts":{"session:fast":[{"window_id":"window:1234abcd","label":"Window 1234abcd","panes":[{"block_id":"block:fast","label":"shell","terminal":true,"focused":true},{"block_id":"block:log","label":"Fast log","terminal":true}]}]}}' ;;
    *' --server=fast-vps api call session.bootstrap '*)
        if [ -f "$IMUX_TEST_SWITCH_LOG.reply" ]; then
            printf '%s\n' bootstrap >>"$IMUX_TEST_SWITCH_LOG"
            cat "$IMUX_TEST_SWITCH_LOG.reply"
        else
            printf '%s\n' '{"server_status":{"host_id":"fast"},"attach_all":{"sessions":[{"session_id":"session:fast","label":"Fast workspace"}]}}'
        fi ;;
    *' --server=fast-vps '*'session.focus_window'*)
        for payload do :; done
        python3 - "$payload" "$IMUX_TEST_SWITCH_LOG.targets" <<'PY'
import json, sys
target = json.loads(sys.argv[1])
# The helper always names the proven id; the script never looks one up.
assert target["client_id"] == "client:on-fast", target
assert "identify" not in target and "prepared_client_id" not in target, target
with open(sys.argv[2], "a") as log:
    print(json.dumps([target["window_id"], target["block_id"]]), file=log)
reply = {"focused": True}
if target["check_attached"]:
    reply["attached_checked"] = True
print(json.dumps(reply))
PY
        ;;
    *' --server=picker-home api call client.action '*)
        for payload do :; done
        printf '%s\n' "$payload" >> "$IMUX_TEST_SWITCH_LOG.lookup"
        case "$payload" in
            *'"action":"interdimux_macos_remote_client"'*|*'"action":"interdimux_macos_prepare_remote_client"'*) ;;
            *) exit 2 ;;
        esac
        case "$payload" in
            *'"phase":"prepare"'*) echo '{"result":{}}' ;;
            *'"phase":"take"'*) echo '{"result":{"client_id":"client:on-fast"}}' ;;
            *) exit 2 ;;
        esac ;;
    *' --server=fast-vps '*)
        printf '%s\n' '{"host_id":"fast","sessions":[{"session_id":"session:fast","label":"Fast workspace"}]}' ;;
    *)
        cat >/dev/null
        printf '{"clients":{"clients":[{"client_id":"client:mac","info":{"kind":"app","platform":"macos"},"principal":{"kind":"peer","transport":"unix","pid":%s}}]},"snapshot":{"version":1,"local_host_id":"local","sessions":[{"session_id":"session:local","label":"Local workspace"}],"views":{"session:local":{"windows":[]}}}}\n' "$IMUX_TEST_APP_PID" ;;
esac
"#).unwrap();
    fs::set_permissions(&rex, fs::Permissions::from_mode(0o700)).unwrap();

    let contents = temp.join("Test Picker.app/Contents");
    fs::create_dir_all(contents.join("MacOS")).unwrap();
    fs::create_dir_all(contents.join("Helpers")).unwrap();
    let helper = contents.join("Helpers/imux");
    fs::copy(env!("CARGO_BIN_EXE_imux"), &helper).unwrap();
    let app = contents.join("MacOS/InterdimuxPicker");
    fs::write(&app, r#"#!/bin/sh
[ "$2" = "$IMUX_TEST_APP_PID" ] &&
  [ "$4" = fast-vps ] && [ "$5" = session:fast ] || exit 2
case "$3" in macos:*:*|linux:*:*) ;; *) exit 2 ;; esac
if [ "$1" = --prepare-remote-client ] && [ "$#" -eq 5 ]; then
    echo '"background"' >> "$IMUX_TEST_SWITCH_LOG.lookup"
    if [ -f "$IMUX_TEST_SWITCH_LOG.deny" ]; then
        echo '{"error":"Background Automation unavailable"}'
    else
        echo '{"identified":true}'
    fi
    exit
fi
if [ "$1" = --identify-remote-client ] && [ "$#" -eq 5 ]; then
    echo '"identify"' >> "$IMUX_TEST_SWITCH_LOG.lookup"
    echo '{"identified":true}'
    exit
fi
[ "$1" = --show-remote-session ] || exit 2
echo '"show"' >> "$IMUX_TEST_SWITCH_LOG.lookup"
if [ "$#" -eq 5 ]; then
    echo '{"shown":true}'
elif [ "$6" != fast ]; then
    exit 2
elif [ -f "$IMUX_TEST_SWITCH_LOG.native" ]; then
    cat "$IMUX_TEST_SWITCH_LOG.native"
else
    echo '{"needs_remote_check":true}'
fi
"#).unwrap();
    fs::set_permissions(&app, fs::Permissions::from_mode(0o700)).unwrap();
    let mut child = Command::new(&helper)
        // M-813: the resident connection is off unless a test exercises it.
        .env("INTERDIMUX_LOCAL_CONNECTION", "off")
        .args(["macos-serve"])
        .env("HOME", &temp)
        .env("INTERDIMUX_REX_BIN", &rex)
        .env("REX_SERVER", "picker-home")
        .env("IMUX_TEST_RELEASE_HOST", &release)
        .env("IMUX_TEST_RELEASE_LAYOUT", &release_layout)
        .env("IMUX_TEST_RELEASE_METADATA", &release_metadata)
        .env("IMUX_TEST_APP_PID", std::process::id().to_string())
        .env("IMUX_TEST_SWITCH_LOG", &rejected_switch)
        .env("INTERDIMUX_SHOW_DIRS", "off")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    let mut input = child.stdin.take().unwrap();
    let mut output = BufReader::new(child.stdout.take().unwrap());
    let mut serial = 0;
    let mut exchange = |mut request: Value| -> Value {
        serial += 1;
        request["id"] = json!(serial);
        writeln!(input, "{request}").unwrap();
        input.flush().unwrap();
        let mut line = String::new();
        assert!(output.read_line(&mut line).unwrap() > 0);
        let response: Value = serde_json::from_str(&line).unwrap();
        assert_eq!(response["id"], serial);
        if request["type"] != "activate" && request["type"] != "complete_remote_reveal" {
            assert_ne!(response["type"], "error", "{response}");
        }
        response
    };

    let local_open = json!({"type":"open","context":{"client_id":"client:mac","session_id":"session:local"}});
    let open = exchange(local_open.clone());
    assert_eq!(open["remote_pending"], true);
    assert_eq!(open["rows"][0]["id"], "session:local");
    let from_remote = exchange(json!({"type":"open","context":{
        "client_id":"client:mac","origin_server":"slow-vps","origin_session_id":"session:local"
    }}));
    assert_eq!(from_remote["previous_session_id"], "session:local");
    assert_eq!(from_remote["preferred_id"], "session:local");
    let back_local = exchange(local_open.clone());
    assert_eq!(back_local["previous_session_pending"], true);
    assert!(back_local["previous_session_id"].is_null());
    let query = exchange(json!({"type":"query","query":"Local workspace","scope":"session"}));
    assert_eq!(query["rows"][0]["id"], "session:local");
    let wait_for_update = |exchange: &mut dyn FnMut(Value) -> Value| {
        let deadline = Instant::now() + Duration::from_secs(5);
        loop {
            let update = exchange(json!({"type":"remote_update"}));
            if update["changed"] == true || update["pending"] == false {
                return update;
            }
            assert!(Instant::now() < deadline, "No host published a result");
            std::thread::sleep(Duration::from_millis(15));
        }
    };
    // Fast discovery may have completed while reopening from the other host.
    if !back_local["rows"].as_array().unwrap().iter().any(|row| row["host"] == "fast-vps") {
        assert_eq!(wait_for_update(&mut exchange)["pending"], true);
    }
    let warm = exchange(local_open.clone());
    assert_eq!(warm["previous_session_pending"], true);
    assert_eq!(warm["remote_pending"], true);
    assert!(warm["rows"].as_array().unwrap().iter().any(|row| row["host"] == "fast-vps"));
    assert!(!warm["rows"].as_array().unwrap().iter().any(|row| row["kind"] == "window"));
    fs::write(&release_layout, "").unwrap();
    assert_eq!(wait_for_update(&mut exchange)["pending"], true);
    let fast_layout = exchange(json!({"type":"query","query":"","scope":"window"}));
    assert_eq!(fast_layout["matched"], 1);
    assert_eq!(fast_layout["rows"][1]["title"], "Window 1234abcd");
    let fast_pane = exchange(json!({"type":"query","query":"Fast log","scope":"pane"}));
    assert_eq!(fast_pane["matched"], 1);
    assert_eq!(fast_pane["rows"][2]["title"], "Fast log");
    let fallback = exchange(json!({"type":"query","query":"shell","scope":"pane"}));
    assert_eq!(fallback["matched"], 1);
    assert_eq!(fallback["rows"][2]["name"], "shell");
    let local = exchange(json!({"type":"query","query":"Local workspace","scope":"session"}));
    assert_eq!(local["rows"][0]["id"], "session:local");
    fs::write(&release_metadata, "").unwrap();
    assert_eq!(wait_for_update(&mut exchange)["pending"], true);
    let named_tab = exchange(json!({"type":"query","query":"nvim","scope":"window"}));
    assert_eq!(named_tab["matched"], 1);
    assert_eq!(named_tab["rows"][1]["id"], fast_layout["rows"][1]["id"]);
    assert_eq!(named_tab["rows"][1]["title"], "nvim");
    let named_pane = exchange(json!({"type":"query","query":"nvim","scope":"pane","search_field":"command"}));
    assert_eq!(named_pane["matched"], 1);
    assert_eq!(named_pane["rows"][2]["id"], fallback["rows"][2]["id"]);
    assert_eq!(named_pane["rows"][2]["name"], "nvim");
    assert_eq!(named_pane["rows"][2]["title"], "Editor project");
    assert_eq!(named_pane["rows"][2]["path"], "/remote/editor");
    let miss = exchange(json!({"type":"query","query":"Slow workspace","scope":"all","search_field":"all"}));
    assert_eq!(miss["can_create"], true);
    fs::write(&release, "").unwrap();
    wait_for_update(&mut exchange);
    let stale = exchange(json!({"type":"activate","target_id":miss["preferred_id"]}));
    assert_eq!(stale["type"], "error");
    assert!(stale["message"].as_str().unwrap().contains("no longer available"));
    let combined = exchange(json!({"type":"query","query":"","scope":"session"}));
    assert_eq!(combined["matched"], 3);
    let previous = "remote:slow:session:local";
    assert_eq!(combined["preferred_id"], previous);
    assert_eq!(combined["previous_session_id"], previous);
    assert!(combined["previous_session_pending"].is_null());
    // Check the host and session have survived discovery in a single RPC.
    // Neither stale case should ever reach the local app's reveal command.
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    {
        let reply = rejected_switch.with_extension("reply");
        fs::write(&reply, r#"{"server_status":{"host_id":"replacement"},"attach_all":{"sessions":[{"session_id":"session:fast"}]}}"#).unwrap();
        let rejected = exchange(json!({"type":"activate","target_id":"remote:fast:session:fast"}));
        assert_eq!(rejected["type"], "error");
        assert!(rejected["message"].as_str().unwrap().contains("host changed"), "{rejected}");
        fs::write(&reply, r#"{"server_status":{"host_id":"fast"},"attach_all":{"sessions":[]}}"#).unwrap();
        let missing = exchange(json!({"type":"activate","target_id":"remote:fast:session:fast"}));
        assert_eq!(missing["type"], "error");
        assert!(missing["message"].as_str().unwrap().contains("session no longer exists"), "{missing}");
        assert_eq!(fs::read_to_string(&rejected_switch).unwrap(), "bootstrap\nbootstrap\n");
        fs::remove_file(reply).unwrap();
    }
    assert_eq!(exchange(local_open.clone())["preferred_id"], previous);
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    {
        let activate = json!({"type":"activate","target_id":"remote:fast:session:fast"});
        // Reopening starts another inventory refresh. Drain it before counting
        // remote requests caused by Enter.
        while wait_for_update(&mut exchange)["pending"] == true {}
        let native = rejected_switch.with_extension("native");
        let inventory = rejected_switch.with_extension("reply");
        fs::write(&inventory, r#"{"server_status":{"host_id":"fast"},"attach_all":{"sessions":[{"session_id":"session:fast"}]}}"#).unwrap();
        fs::write(&rejected_switch, "").unwrap();
        fs::write(&native, r#"{"shown":true}"#).unwrap();
        assert_eq!(exchange(activate.clone())["type"], "activated");
        // A replaced route or an uncertain Show result never retries through SSH.
        for response in [r#"{"error":"replaced host"}"#, r#"{"error":"Show timed out"}"#, "broken reply"] {
            fs::write(&native, response).unwrap();
            assert_eq!(exchange(activate.clone())["type"], "error");
        }
        assert_eq!(fs::read_to_string(&rejected_switch).unwrap(), "");
        fs::write(&native, r#"{"needs_remote_check":true}"#).unwrap();
        assert_eq!(exchange(activate.clone())["type"], "activated");
        assert_eq!(fs::read_to_string(&rejected_switch).unwrap(), "bootstrap\n");
        fs::write(&rejected_switch, "").unwrap();
        let mut resident = activate;
        resident["native_reveal"] = true.into();
        let grant = exchange(resident.clone());
        assert_eq!(grant["type"], "reveal_remote");
        assert_eq!(grant["pid"], std::process::id());
        assert!(grant["birth"].as_str().is_some_and(|v| !v.is_empty()));
        assert_eq!(grant["session_id"], "session:fast");
        assert_eq!(grant["host_id"], "fast");
        let complete = |grant: &Value, result: Value| json!({"type":"complete_remote_reveal",
            "activation_id":grant["id"], "result":result});
        let confirmed = complete(&grant, json!({"shown":true}));
        let mut wrong = confirmed.clone();
        wrong["activation_id"] = 0.into();
        assert_eq!(exchange(wrong)["type"], "error");
        assert_eq!(exchange(confirmed.clone())["type"], "activated");
        assert_eq!(exchange(confirmed)["type"], "error");
        let grant = exchange(resident.clone());
        assert_eq!(exchange(complete(&grant, json!({"error":"Show timed out"})))["type"], "error");
        assert_eq!(fs::read_to_string(&rejected_switch).unwrap(), "");
        let grant = exchange(resident.clone());
        assert_eq!(exchange(complete(&grant, json!({"needs_remote_check":true})))["type"], "activated");
        assert_eq!(fs::read_to_string(&rejected_switch).unwrap(), "bootstrap\n");
        let grant = exchange(resident);
        assert_eq!(exchange(local_open.clone())["preferred_id"], "remote:fast:session:fast");
        assert_eq!(exchange(complete(&grant, json!({"shown":true})))["type"], "error");
    }
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    {
        // The fresh fast-vps inventory prefilled this Mac's id on that host with
        // the non-prompting background action; Enter on its tab and pane uses it.
        let lookup_log = rejected_switch.with_extension("lookup");
        let targets = rejected_switch.with_extension("targets");
        // The slow host's session is unknown to the fake app, so its background
        // lookups fail after their prepare phase; leave them out.
        let fast_events = || -> Vec<Value> {
            fs::read_to_string(&lookup_log).unwrap_or_default().lines()
                .map(|line| serde_json::from_str::<Value>(line).unwrap())
                .filter(|event| event["args"]["host"] != "slow-vps")
                .collect()
        };
        let window = &fast_layout["rows"][1]["id"];
        let pane = &fast_pane["rows"][2]["id"];
        let ready = exchange(json!({"type":"prepare_remote_focus","target_id":window,"wait":true}));
        assert_eq!(ready["client_state"], "ready", "{ready}");
        let events = fast_events();
        let take = events.iter().position(|event| event["args"]["phase"] == "take").unwrap();
        assert_eq!(events[take - 1], "background");
        assert_eq!(events[take - 2]["action"], "interdimux_macos_prepare_remote_client");
        assert_eq!(events[take - 2]["args"]["session_id"], "session:fast");
        fs::write(&lookup_log, "").unwrap();
        fs::write(&targets, "").unwrap();
        for row in [window, pane] {
            let response = exchange(json!({"type":"activate","native_reveal":true,"target_id":row}));
            assert_eq!(response["type"], "activated", "{response}");
            assert_eq!(response["prepared_client_used"], true, "{response}");
            assert_eq!(response["client_source"], "cache", "{response}");
        }
        assert_eq!(fast_events(), Vec::<Value>::new());
        let selected: Vec<Value> = fs::read_to_string(&targets).unwrap().lines()
            .map(|line| serde_json::from_str(line).unwrap()).collect();
        assert_eq!(selected, [json!(["window:1234abcd", null]), json!(["window:1234abcd", "block:log"])]);

        // A denied background Apple Event leaves the explicit lookup to Enter,
        // with one selection of the exact requested window.
        fs::write(rejected_switch.with_extension("deny"), "").unwrap();
        let denied = exchange(json!({"type":"prepare_remote_focus","target_id":window,"fresh":true,"wait":true}));
        assert_eq!(denied["client_state"], "failed", "{denied}");
        fs::write(&lookup_log, "").unwrap();
        fs::write(&targets, "").unwrap();
        let response = exchange(json!({"type":"activate","target_id":window}));
        assert_eq!(response["type"], "activated", "{response}");
        assert_eq!((&response["prepared_client_used"], &response["client_source"]), (&json!(false), &json!("inline")));
        let events = fast_events();
        assert_eq!(events.len(), 3, "Expected prepare, Apple Event, and take: {events:?}");
        let token = events[0]["args"]["token"].as_str().unwrap();
        assert_eq!(events[0], json!({"action":"interdimux_macos_remote_client","args":{
            "phase":"prepare", "token":token, "client_id":"client:mac",
            "host":"fast-vps", "host_id":"fast", "session_id":"session:fast"
        }}));
        assert_eq!(events[1], "identify");
        assert_eq!(events[2], json!({"action":"interdimux_macos_remote_client","args":{
            "phase":"take", "token":token, "client_id":"client:mac"
        }}));
        let log = fs::read_to_string(&targets).unwrap();
        assert_eq!(serde_json::from_str::<Value>(log.trim()).unwrap(), json!(["window:1234abcd", null]));
        fs::remove_file(rejected_switch.with_extension("deny")).unwrap();
    }
    let preview = exchange(json!({"type":"open","preview_only":true}));
    assert_eq!(preview["remote_pending"], false);
    assert!(preview["rows"].as_array().unwrap().iter().all(|row| row["host"].is_null()));

    drop(exchange);
    drop(input);
    assert!(child.wait().unwrap().success());
    fs::remove_dir_all(temp).unwrap();
}

/// One `macos-serve` process with a request counter.
#[cfg(unix)]
struct Serve {
    child: std::process::Child,
    input: std::process::ChildStdin,
    output: BufReader<std::process::ChildStdout>,
    serial: u64,
}

#[cfg(unix)]
impl Serve {
    fn spawn(mut command: Command) -> Self {
        let mut child = command.arg("macos-serve").stdin(Stdio::piped()).stdout(Stdio::piped()).spawn().unwrap();
        let input = child.stdin.take().unwrap();
        let output = BufReader::new(child.stdout.take().unwrap());
        Self { child, input, output, serial: 0 }
    }

    fn exchange(&mut self, mut request: Value) -> Value {
        self.serial += 1;
        request["id"] = json!(self.serial);
        writeln!(self.input, "{request}").unwrap();
        self.input.flush().unwrap();
        let mut line = String::new();
        assert!(self.output.read_line(&mut line).unwrap() > 0, "helper closed before replying to {request}");
        let response: Value = serde_json::from_str(&line).unwrap();
        assert_eq!(response["id"], self.serial);
        assert_ne!(response["type"], "error", "{request} -> {response}");
        response
    }

    /// Like `exchange`, but an error reply is returned, not asserted.
    fn raw(&mut self, mut request: Value) -> Value {
        self.serial += 1;
        request["id"] = json!(self.serial);
        writeln!(self.input, "{request}").unwrap();
        self.input.flush().unwrap();
        let mut line = String::new();
        assert!(self.output.read_line(&mut line).unwrap() > 0, "helper closed before replying to {request}");
        serde_json::from_str(&line).unwrap()
    }

    fn close(self) {
        let Self { mut child, input, .. } = self;
        drop(input);
        assert!(child.wait().unwrap().success());
    }
}

/// M-804: this Mac's client id on a host is kept for every session there, is
/// filled from a fresh inventory before Enter, and survives reopening.
#[cfg(any(target_os = "linux", target_os = "macos"))]
#[test]
fn remote_client_ids_are_ready_before_enter_and_kept_per_host() {
    use std::os::unix::fs::PermissionsExt;
    use std::time::{Duration, Instant};

    let temp = std::env::temp_dir().join(format!("imux-client-ids-{}", std::process::id()));
    let _ = fs::remove_dir_all(&temp);
    fs::create_dir(&temp).unwrap();
    let rex = temp.join("rex");
    fs::write(&rex, r#"#!/bin/sh
root=$IMUX_TEST_ROOT
for payload do :; done
case " $* " in
    *' hosts list --json '*)
        echo '{"hosts":[{"label":"fast-vps","host_id":"fast"}]}' ;;
    *' --server=fast-vps api call session.bootstrap '*)
        echo '{"server_status":{"host_id":"fast"},"attach_all":{"sessions":[{"session_id":"session:a","label":"Alpha"},{"session_id":"session:b","label":"Beta"}]}}' ;;
    *' --server=fast-vps '*'com.superlogical.terminal.title'*)
        echo '{"host_id":"fast","metadata":{}}' ;;
    # No Enter connection (M-798): these Enters are one-shot commits.
    *'imux:enter-connection'*) exit 3 ;;
    *' --server=fast-vps '*'session.attach_all'*)
        echo '{"host_id":"fast","layouts":{"session:a":[{"window_id":"window:a","label":"Alpha tab","panes":[{"block_id":"block:a1","label":"one","terminal":true,"focused":true},{"block_id":"block:a2","label":"two","terminal":true}]}],"session:b":[{"window_id":"window:b","label":"Beta tab","panes":[{"block_id":"block:b1","label":"one","terminal":true,"focused":true},{"block_id":"block:b2","label":"two","terminal":true}]}]}}' ;;
    *' --server=fast-vps '*'session.focus_window'*)
        # Stands in for the destination running the focus script.
        python3 - "$payload" "$root" <<'PY'
import json, os, sys
target, root = json.loads(sys.argv[1]), sys.argv[2]
with open(root + "/commits", "a") as log:
    print(json.dumps(target), file=log)
with open(root + "/calls", "a") as log:
    if target["check_attached"]:
        print("client.list", file=log)
    print("client.perform " + target["client_id"], file=log)
reply = {"focused": True}
if os.path.exists(root + "/switched"):
    # The select landed, then focusing the tab failed.
    reply = {"error": "The session opened, but Rex could not focus the selection: code=not_found",
             "outcome": "switched"}
if target["check_attached"]:
    reply["attached_checked"] = True
print(json.dumps(reply))
PY
        ;;
    *' --server=picker-home api call client.action '*)
        printf '%s\n' "$payload" >> "$root/lookup"
        case "$payload" in
            *'"phase":"prepare"'*) echo '{"result":{}}' ;;
            *'"phase":"take"'*) echo '{"result":{"client_id":"client:on-fast"}}' ;;
            *) exit 2 ;;
        esac ;;
    *' --server=fast-vps '*) exit 3 ;;
    *)
        source=$(cat)
        snapshot='{"version":1,"local_host_id":"local","sessions":[{"session_id":"session:local","label":"Local workspace"}],"views":{"session:local":{"windows":[]}}}'
        case "$source" in
            *'return {clients=clients,snapshot='*)
                printf '{"clients":{"clients":[{"client_id":"client:mac","info":{"kind":"app","platform":"macos"},"principal":{"kind":"peer","transport":"unix","pid":%s}}]},"snapshot":%s}\n' "$IMUX_TEST_APP_PID" "$snapshot" ;;
            # The snapshot alone, for an explicit refresh.
            *) echo "$snapshot" ;;
        esac ;;
esac
"#).unwrap();
    fs::set_permissions(&rex, fs::Permissions::from_mode(0o700)).unwrap();
    let contents = temp.join("Test Picker.app/Contents");
    fs::create_dir_all(contents.join("MacOS")).unwrap();
    fs::create_dir_all(contents.join("Helpers")).unwrap();
    let helper = contents.join("Helpers/imux");
    fs::copy(env!("CARGO_BIN_EXE_imux"), &helper).unwrap();
    let app = contents.join("MacOS/InterdimuxPicker");
    fs::write(&app, r#"#!/bin/sh
[ "$#" -eq 5 ] && [ "$2" = "$IMUX_TEST_APP_PID" ] && [ "$4" = fast-vps ] || exit 2
case "$3" in macos:*:*|linux:*:*) ;; *) exit 2 ;; esac
case "$5" in session:a|session:b) ;; *) exit 2 ;; esac
case "$1" in
    --prepare-remote-client)
        printf '"background %s"\n' "$5" >> "$IMUX_TEST_ROOT/lookup"
        if [ -f "$IMUX_TEST_ROOT/deny" ]; then
            echo '{"error":"Background Automation unavailable"}'
        else
            echo '{"identified":true}'
        fi ;;
    --identify-remote-client)
        printf '"identify %s"\n' "$5" >> "$IMUX_TEST_ROOT/lookup"
        echo '{"identified":true}' ;;
    *) exit 2 ;;
esac
"#).unwrap();
    fs::set_permissions(&app, fs::Permissions::from_mode(0o700)).unwrap();
    let command = || {
        let mut command = Command::new(&helper);
        // M-813: the resident connection is off unless a test exercises it.
        command.env("INTERDIMUX_LOCAL_CONNECTION", "off")
            .env("HOME", &temp)
            .env("INTERDIMUX_REX_BIN", &rex)
            .env("REX_SERVER", "picker-home")
            .env("IMUX_TEST_ROOT", &temp)
            .env("IMUX_TEST_APP_PID", std::process::id().to_string())
            .env("INTERDIMUX_SHOW_DIRS", "off");
        command
    };
    let read = |name: &str| fs::read_to_string(temp.join(name)).unwrap_or_default();
    let events = || -> Vec<Value> { read("lookup").lines().map(|line| serde_json::from_str(line).unwrap()).collect() };
    let reset = || for name in ["lookup", "commits", "calls"] { fs::write(temp.join(name), "").unwrap(); };
    let until = |what: &str, done: &mut dyn FnMut() -> bool| {
        let deadline = Instant::now() + Duration::from_secs(10);
        while !done() {
            assert!(Instant::now() < deadline, "timed out waiting for {what}");
            std::thread::sleep(Duration::from_millis(10));
        }
    };
    let local = json!({"type":"open","context":{"client_id":"client:mac","session_id":"session:local"}});
    // The two tab rows, once the layout arrived.
    let tabs = |serve: &mut Serve| -> (Value, Value) {
        let mut found = None;
        until("both remote tabs", &mut || {
            serve.exchange(json!({"type":"remote_update"}));
            let rows = serve.exchange(json!({"type":"query","query":"","scope":"window"}))["rows"].clone();
            let tab = |session: &str| rows.as_array().unwrap().iter()
                .find(|row| row["kind"] == "window" && row["host"] == "fast-vps" && row["session_id"] == session)
                .map(|row| row["id"].clone());
            found = tab("session:a").zip(tab("session:b"));
            found.is_some()
        });
        found.unwrap()
    };
    let activate = |serve: &mut Serve, row: &Value| {
        let response = serve.exchange(json!({"type":"activate","target_id":row}));
        assert_eq!(response["type"], "activated", "{response}");
        response
    };
    let source = |response: &Value| (response["client_source"].as_str().unwrap().to_owned(),
                                     response["prepared_client_used"].as_bool().unwrap());
    let commits = || -> Vec<Value> { read("commits").lines().map(|line| serde_json::from_str(line).unwrap()).collect() };

    let poll = |serve: &mut Serve| serve.exchange(json!({"type":"remote_update"}));
    let backgrounds = || read("lookup").matches("background session:a").count();
    let settle = |serve: &mut Serve| {
        until("the inventory", &mut || poll(serve)["pending"] == false);
        for _ in 0..5 {
            poll(serve);
            std::thread::sleep(Duration::from_millis(20));
        }
    };
    // The background lookup is denied, so the first Enter looks the id up inline.
    fs::write(temp.join("deny"), "").unwrap();
    let mut serve = Serve::spawn(command());
    serve.exchange(local.clone());
    let (alpha, beta) = tabs(&mut serve);
    until("a denied background lookup", &mut || read("lookup").contains("background session:a"));
    // A failure waits for the next open: polling this one retries nothing.
    settle(&mut serve);
    assert_eq!(backgrounds(), 1);
    // The next open retries it exactly once, after its own inventory answers.
    serve.exchange(local.clone());
    until("the retry at the next open", &mut || { poll(&mut serve); backgrounds() == 2 });
    settle(&mut serve);
    assert_eq!(backgrounds(), 2);
    fs::remove_file(temp.join("deny")).unwrap();
    reset();
    assert_eq!(source(&activate(&mut serve, &alpha)), ("inline".into(), false));
    let lookup = events();
    assert_eq!(lookup.len(), 3, "Expected prepare, Apple Event, and take: {lookup:?}");
    assert_eq!(lookup[0]["action"], "interdimux_macos_remote_client");
    assert_eq!((&lookup[0]["args"]["phase"], &lookup[0]["args"]["session_id"]), (&json!("prepare"), &json!("session:a")));
    assert_eq!(lookup[1], "identify session:a");
    assert_eq!(lookup[2]["args"]["phase"], "take");
    assert_eq!(read("calls"), "client.perform client:on-fast\n");

    // A zero-dwell Enter on another session of the same host: no lookup process,
    // one attachment check before the perform, and the same exact id.
    reset();
    let second = activate(&mut serve, &beta);
    assert_eq!(source(&second), ("cache".into(), true));
    assert_eq!(events(), Vec::<Value>::new());
    let commit = &commits()[0];
    assert_eq!((commit["client_id"].as_str(), commit["check_attached"].as_bool()), (Some("client:on-fast"), Some(true)));
    assert_eq!((commit["session_id"].as_str(), commit["window_id"].as_str()), (Some("session:b"), Some("window:b")));
    assert_eq!(read("calls"), "client.list\nclient.perform client:on-fast\n");
    // The passed check is remembered for that id.
    reset();
    assert_eq!(source(&activate(&mut serve, &beta)), ("cache".into(), true));
    assert_eq!(commits()[0]["check_attached"], false);
    assert_eq!(read("calls"), "client.perform client:on-fast\n");

    // Ids and their attachment sets survive Cmd+R and its fresh inventory.
    reset();
    serve.exchange(json!({"type":"refresh"}));
    settle(&mut serve);
    assert_eq!(source(&activate(&mut serve, &beta)), ("cache".into(), true));
    assert_eq!(events(), Vec::<Value>::new());
    assert_eq!(read("calls"), "client.perform client:on-fast\n");

    // Reopen, type a query, press Enter at once.
    reset();
    serve.exchange(local.clone());
    let typed = serve.exchange(json!({"type":"query","query":"Beta tab","scope":"all"}));
    assert!(typed["rows"].as_array().unwrap().iter().any(|row| row["id"] == beta), "{typed}");
    assert_eq!(source(&activate(&mut serve, &beta)), ("cache".into(), true));
    // The old cancellation is a no-op that keeps the id.
    let cancelled = serve.exchange(json!({"type":"cancel_remote_focus","target_id":alpha}));
    assert_eq!(cancelled["type"], "remote_focus_cancelled");
    assert_eq!(source(&activate(&mut serve, &alpha)), ("cache".into(), true));
    assert_eq!(events(), Vec::<Value>::new());

    // A focus failure after the select: activated, never retried, and reported
    // once by the next opening.
    reset();
    fs::write(temp.join("switched"), "").unwrap();
    assert_eq!(source(&activate(&mut serve, &alpha)), ("cache".into(), true));
    fs::remove_file(temp.join("switched")).unwrap();
    assert_eq!((commits().len(), events().len()), (1, 0));
    let reopened = serve.exchange(local.clone());
    let notice = reopened["notice"].as_str().unwrap_or_default();
    assert!(notice.starts_with("Alpha tab on fast-vps: The session opened"), "{reopened}");
    assert!(serve.exchange(local.clone()).get("notice").is_none());

    // The benchmark's host-level hooks: waiting on a known id runs nothing,
    // `fresh` forgets it and runs exactly one background lookup.
    let known = serve.exchange(json!({"type":"prepare_remote_focus","target_id":alpha,"wait":true}));
    assert_eq!((&known["type"], &known["client_state"], &known["lookup_ms"]),
               (&json!("remote_focus_prepared"), &json!("ready"), &Value::Null));
    assert_eq!(events(), Vec::<Value>::new());
    let fresh = serve.exchange(json!({"type":"prepare_remote_focus","target_id":alpha,"fresh":true,"wait":true}));
    assert_eq!(fresh["client_state"], "ready", "{fresh}");
    assert!(fresh["lookup_ms"].as_f64().is_some(), "{fresh}");
    let lookup = events();
    assert_eq!(lookup.len(), 3, "{lookup:?}");
    assert_eq!(lookup[0]["action"], "interdimux_macos_prepare_remote_client");
    assert_eq!(lookup[1], "background session:a");
    reset();
    assert_eq!(source(&activate(&mut serve, &beta)), ("cache".into(), true));
    assert_eq!(read("calls"), "client.list\nclient.perform client:on-fast\n");

    // Helpers built before M-804 start this binary for their inline lookups.
    let grant = serve.exchange(json!({"type":"activate","native_reveal":true,"target_id":"remote:fast:session:a"}));
    assert_eq!(grant["type"], "reveal_remote");
    reset();
    let output = command()
        .args(["macos-serve", "--identify-remote-client", &std::process::id().to_string(),
               grant["birth"].as_str().unwrap(), "fast-vps", "session:b", "client:mac", "fast", "picker-home"])
        .output().unwrap();
    assert!(output.status.success(), "{}", String::from_utf8_lossy(&output.stderr));
    assert_eq!(serde_json::from_slice::<Value>(&output.stdout).unwrap(), json!({"client_id":"client:on-fast"}));
    assert_eq!(events().len(), 3);
    assert_eq!(events()[1], "identify session:b");
    serve.close();

    // The stub logs "take" before it writes its answer. Wait for the helper
    // to cache that answer without starting a lookup on behalf of the test.
    let prefilled = |serve: &mut Serve, row: &Value| {
        let reply = serve.exchange(json!({"type":"prepare_remote_focus","target_id":row,
                                          "queue":false,"wait":true}));
        assert_eq!(reply["queued"], false, "{reply}");
        assert_eq!(reply["client_state"], "ready", "{reply}");
        let lookup = events();
        assert_eq!(lookup.len(), 3, "{lookup:?}");
        assert_eq!(lookup[2]["args"]["phase"], "take");
        lookup
    };
    // A fresh helper fills the id from the fresh inventory alone, before any Enter.
    reset();
    let mut serve = Serve::spawn(command());
    serve.exchange(local.clone());
    let (alpha, _) = tabs(&mut serve);
    let lookup = prefilled(&mut serve, &alpha);
    assert_eq!(lookup[0]["action"], "interdimux_macos_prepare_remote_client");
    assert_eq!(lookup[1], "background session:a");
    reset();
    serve.exchange(local.clone());
    serve.exchange(json!({"type":"query","query":"Alpha tab","scope":"all"}));
    assert_eq!(source(&activate(&mut serve, &alpha)), ("cache".into(), true));
    assert_eq!(events(), Vec::<Value>::new());
    assert_eq!(read("calls"), "client.perform client:on-fast\n");
    serve.close();

    // Opened from session B of that host: the prefill attaches the session on screen.
    reset();
    let mut serve = Serve::spawn(command());
    serve.exchange(json!({"type":"open","context":{"client_id":"client:mac","origin_server":"fast-vps",
                                                   "origin_session_id":"session:b"}}));
    let (_, beta) = tabs(&mut serve);
    let lookup = prefilled(&mut serve, &beta);
    assert_eq!(lookup[0]["args"]["session_id"], "session:b");
    assert_eq!(lookup[1], "background session:b");
    serve.close();
    fs::remove_dir_all(temp).unwrap();
}

/// M-796: with the resident picker (`open.native_lookup`), a client lookup,
/// background or at Enter, starts no `rex` and no picker process. The helper
/// stages and collects over its resident local connection (M-813), and the
/// test plays the picker's part: it answers each grant and `identify_remote`.
/// A helper without the flag, or without the app bundle, keeps today's path.
#[cfg(any(target_os = "linux", target_os = "macos"))]
#[test]
fn native_lookups_start_no_rex_or_picker_process() {
    use std::os::unix::fs::PermissionsExt;
    use std::time::{Duration, Instant};
    let shim = LocalShim::new("native-lookup");
    let root = shim.root.clone();
    // The resident child and the local one-shot collection are the counting stub;
    // the SSH hosts and the lookup's CLI fallback are this shell, which logs its
    // starts. `gone` empties the fast host's tab; `two_hosts` adds a second host.
    fs::rename(root.join("rex"), root.join("local_stub.py")).unwrap();
    fs::write(root.join("rex"), r#"#!/bin/sh
root=$IMUX_TEST_ROOT
for payload do :; done
case " $* " in
    *'imux-local-connection'*|*' do - '*) exec python3 "$root/local_stub.py" "$@" ;;
    *' hosts list --json '*)
        if [ -f "$root/two_hosts" ]; then
            echo '{"hosts":[{"label":"fast-vps","host_id":"fast"},{"label":"second-vps","host_id":"second"}]}'
        else
            echo '{"hosts":[{"label":"fast-vps","host_id":"fast"}]}'
        fi ;;
    *' --server=fast-vps api call session.bootstrap '*)
        echo '{"server_status":{"host_id":"fast"},"attach_all":{"sessions":[{"session_id":"session:a","label":"Alpha"}]}}' ;;
    *' --server=second-vps api call session.bootstrap '*)
        echo '{"server_status":{"host_id":"second"},"attach_all":{"sessions":[{"session_id":"session:z","label":"Zulu"}]}}' ;;
    *' --server=fast-vps '*'com.superlogical.terminal.title'*)
        echo '{"host_id":"fast","metadata":{}}' ;;
    *' --server=second-vps '*'com.superlogical.terminal.title'*)
        echo '{"host_id":"second","metadata":{}}' ;;
    *'imux:enter-connection'*) exit 3 ;;
    *' --server=fast-vps '*'session.attach_all'*)
        if [ -f "$root/gone" ]; then
            echo '{"host_id":"fast","layouts":{"session:a":[]}}'
        else
            echo '{"host_id":"fast","layouts":{"session:a":[{"window_id":"window:a","label":"Alpha tab","panes":[{"block_id":"block:a1","label":"one","terminal":true,"focused":true},{"block_id":"block:a2","label":"two","terminal":true}]}]}}'
        fi ;;
    *' --server=second-vps '*'session.attach_all'*)
        echo '{"host_id":"second","layouts":{"session:z":[{"window_id":"window:z","label":"Zulu tab","panes":[{"block_id":"block:z1","label":"one","terminal":true,"focused":true}]}]}}' ;;
    *' --server=fast-vps '*'session.focus_window'*)
        printf '%s\n' "$payload" >> "$root/commits"
        echo '{"focused":true}' ;;
    *' api call client.action '*)
        echo "action $$" >> "$root/spawns"
        printf '%s\n' "$payload" >> "$root/cli_actions"
        case "$payload" in
            *'"phase":"prepare"'*) echo '{"client_actions":[]}' ;;
            *'"phase":"take"'*) echo '{"client_actions":[],"result":{"client_id":"client:on-fast"}}' ;;
            *) exit 2 ;;
        esac ;;
    *) exit 3 ;;
esac
"#).unwrap();
    fs::set_permissions(root.join("rex"), fs::Permissions::from_mode(0o700)).unwrap();
    // The bundle: the helper finds its picker next to it, and the picker logs any
    // start. `picker_fail_prepare` makes its background lookup fail.
    let contents = root.join("Test Picker.app/Contents");
    fs::create_dir_all(contents.join("MacOS")).unwrap();
    fs::create_dir_all(contents.join("Helpers")).unwrap();
    let bundled = contents.join("Helpers/imux");
    fs::copy(env!("CARGO_BIN_EXE_imux"), &bundled).unwrap();
    fs::write(contents.join("MacOS/InterdimuxPicker"), r#"#!/bin/sh
echo "$1 $5" >> "$IMUX_TEST_ROOT/picker"
if [ "$1" = --prepare-remote-client ] && [ -f "$IMUX_TEST_ROOT/picker_fail_prepare" ]; then
    echo 'Background Automation unavailable' >&2
    exit 1
fi
echo '{"identified":true}'
"#).unwrap();
    fs::set_permissions(contents.join("MacOS/InterdimuxPicker"), fs::Permissions::from_mode(0o700)).unwrap();
    let command = |binary: &Path| {
        let mut command = shim.command_for(binary);
        command.env("IMUX_TEST_APP_PID", std::process::id().to_string());
        command
    };
    let until = |what: &str, done: &mut dyn FnMut() -> bool| {
        let deadline = Instant::now() + Duration::from_secs(10);
        while !done() {
            assert!(Instant::now() < deadline, "timed out waiting for {what}");
            std::thread::sleep(Duration::from_millis(10));
        }
    };
    // As the app opens: it reads the cold catalog itself (M-741), so no picker starts for it.
    let open = |native: bool| {
        let mut open = json!({"type":"open","native_catalog":true,
                              "context":{"client_id":"client:mac","session_id":"session:local"}});
        if native {
            open["native_lookup"] = json!(true);
        }
        open
    };
    let row = |serve: &mut Serve, scope: &str, host: &str, block: Option<&str>| -> Value {
        serve.exchange(json!({"type":"query","query":"","scope":scope}))["rows"].as_array().unwrap().iter()
            .find(|row| row["kind"] == scope && row["host"] == host
                  && block.map_or(true, |block| row["block_id"] == block))
            .map(|row| row["id"].clone()).unwrap_or(Value::Null)
    };
    let tab = |serve: &mut Serve| row(serve, "window", "fast-vps", None);
    let lookup_starts = || (shim.spawned("action").len(),
                            shim.lines("picker").iter().filter(|line| line.contains("-remote-client")).count());
    let actions = || shim.lines("actions");
    let commits = || shim.lines("commits").len();
    // The host of the lookup request the resident child read for `token`.
    let staged_host = |token: &str| -> Value {
        let needle = format!(r#""token":"{token}""#);
        let line = shim.lines("requests").into_iter().find(|line| line.contains(&needle) && line.contains("prepare"))
            .unwrap_or_else(|| panic!("no staged prepare for {token}"));
        let request: Value = serde_json::from_str(line.split_once(' ').unwrap().1).unwrap();
        request["params"]["args"]["host"].clone()
    };

    // Background: the first grant comes on a remote poll once the host answered.
    let mut serve = Serve::spawn(command(&bundled));
    let opened = serve.exchange(open(true));
    assert!(opened.get("native_lookup").is_none(), "{opened}");
    assert_eq!(opened["native_lookups"], true, "the bundled helper did not take native lookups");
    let resident = shim.wait_resident(1);
    shim.wait_ready(resident);
    let mut grant = Value::Null;
    until("a background lookup grant", &mut || {
        grant = serve.exchange(json!({"type":"remote_update"}))["native_lookup"].clone();
        grant.is_object()
    });
    let token = grant["token"].as_str().unwrap().to_owned();
    assert_eq!((grant["pid"].as_u64(), grant["birth"].is_string()), (Some(std::process::id() as u64), true), "{grant}");
    // Staged with that token on the resident child before the grant went out.
    assert_eq!(actions(), [format!("{resident} interdimux_macos_prepare_remote_client prepare {token}")]);
    // A wrong token is ignored; the grant stays out.
    let ignored = serve.exchange(json!({"type":"native_lookup_done","token":"wrong","result":{"identified":true}}));
    assert_eq!((&ignored["client_state"], &ignored["lookup_ms"]), (&json!("ignored"), &Value::Null), "{ignored}");
    let done = serve.exchange(json!({"type":"native_lookup_done","token":token,"result":{"identified":true}}));
    assert_eq!(done["client_state"], "ready", "{done}");
    assert!(done["lookup_ms"].as_f64().is_some(), "{done}");
    assert_eq!(actions().last().unwrap(), &format!("{resident} interdimux_macos_prepare_remote_client take {token}"));
    let mut alpha = Value::Null;
    until("the remote tab", &mut || { serve.exchange(json!({"type":"remote_update"})); alpha = tab(&mut serve); !alpha.is_null() });
    let activated = serve.exchange(json!({"type":"activate","target_id":alpha}));
    assert_eq!((&activated["type"], &activated["client_source"], &activated["prepared_client_used"]),
               (&json!("activated"), &json!("cache"), &json!(true)), "{activated}");

    // At Enter: a denied background lookup leaves the id to the Enter, which the
    // picker runs in two steps through `identify_remote`.
    let deny = |serve: &mut Serve| {
        let prepared = serve.exchange(json!({"type":"prepare_remote_focus","target_id":alpha,"fresh":true,"wait":true}));
        assert_eq!(prepared["client_state"], "pending", "{prepared}");
        let token = prepared["native_lookup"]["token"].as_str()
            .unwrap_or_else(|| panic!("no grant for the fresh lookup: {prepared}")).to_owned();
        let denied = serve.exchange(json!({"type":"native_lookup_done","token":token,
                                           "result":{"error":"Background Automation unavailable"}}));
        assert_eq!(denied["client_state"], "failed", "{denied}");
    };
    deny(&mut serve);
    let identify = serve.exchange(json!({"type":"activate","target_id":alpha}));
    assert_eq!(identify["type"], "identify_remote", "{identify}");
    let (activation, token) = (identify["id"].clone(), identify["token"].as_str().unwrap().to_owned());
    assert_eq!(identify["pid"], grant["pid"]);
    assert!(identify["timeout_ms"].as_u64().is_some_and(|ms| ms > 0 && ms <= 12_000), "{identify}");
    assert_eq!(actions().last().unwrap(), &format!("{resident} interdimux_macos_remote_client prepare {token}"));
    // A stale activation id or token is an error, and the Enter stays pending.
    for (id, wrong) in [(json!(1), token.clone()), (activation.clone(), "stale".to_owned())] {
        let stale = serve.raw(json!({"type":"complete_remote_identify","activation_id":id,"token":wrong,
                                     "result":{"identified":true}}));
        assert_eq!((&stale["type"], &stale["message"]), (&json!("error"), &json!("This remote switch is no longer pending.")));
    }
    let before = commits();
    let completed = serve.exchange(json!({"type":"complete_remote_identify","activation_id":activation,"token":token,
                                          "result":{"identified":true}}));
    assert_eq!((&completed["type"], &completed["client_source"], &completed["prepared_client_used"]),
               (&json!("activated"), &json!("inline"), &json!(false)), "{completed}");
    assert!(completed["timing_ms"]["lookup"].as_f64().is_some_and(|ms| ms > 0.0), "{completed}");
    assert_eq!(commits(), before + 1);
    assert_eq!(actions().last().unwrap(), &format!("{resident} interdimux_macos_remote_client take {token}"));

    // The action's own failure, returned by `take` over the resident connection:
    // the background lookup fails, and the Enter's error names it.
    shim.set("take_error", "The Rex host changed. Refresh the picker.");
    let prepared = serve.exchange(json!({"type":"prepare_remote_focus","target_id":alpha,"fresh":true,"wait":true}));
    let token = prepared["native_lookup"]["token"].as_str().expect("no grant for the fresh lookup").to_owned();
    let failed = serve.exchange(json!({"type":"native_lookup_done","token":token,"result":{"identified":true}}));
    assert_eq!(failed["client_state"], "failed", "{failed}");
    let identify = serve.exchange(json!({"type":"activate","target_id":alpha}));
    assert_eq!(identify["type"], "identify_remote", "{identify}");
    let before = commits();
    let refused = serve.raw(json!({"type":"complete_remote_identify","activation_id":identify["id"],
                                   "token":identify["token"],"result":{"identified":true}}));
    assert_eq!((&refused["type"], &refused["message"], &refused["outcome"]),
               (&json!("error"), &json!("fast-vps: The Rex host changed. Refresh the picker."), &json!("none")),
               "{refused}");
    assert_eq!(commits(), before);
    shim.clear("take_error");

    // Another Enter while the picker runs the first one's lookup replaces it:
    // the first completion is refused and commits nothing.
    deny(&mut serve);
    let first = serve.exchange(json!({"type":"activate","target_id":alpha}));
    assert_eq!(first["type"], "identify_remote", "{first}");
    let pane = row(&mut serve, "pane", "fast-vps", Some("block:a2"));
    assert!(!pane.is_null(), "no pane row");
    let second = serve.exchange(json!({"type":"activate","target_id":pane}));
    assert_eq!(second["type"], "identify_remote", "{second}");
    let before = commits();
    let superseded = serve.raw(json!({"type":"complete_remote_identify","activation_id":first["id"],
                                      "token":first["token"],"result":{"identified":true}}));
    assert_eq!(superseded["message"], "This remote switch is no longer pending.", "{superseded}");
    assert_eq!(commits(), before);
    let completed = serve.exchange(json!({"type":"complete_remote_identify","activation_id":second["id"],
                                          "token":second["token"],"result":{"identified":true}}));
    assert_eq!((&completed["type"], &completed["client_source"]), (&json!("activated"), &json!("inline")), "{completed}");
    assert_eq!(commits(), before + 1);
    // So does an Enter that needs no lookup, here a local session.
    deny(&mut serve);
    let first = serve.exchange(json!({"type":"activate","target_id":alpha}));
    assert_eq!(first["type"], "identify_remote", "{first}");
    let local = serve.exchange(json!({"type":"query","query":"","scope":"session"}))["rows"].as_array().unwrap().iter()
        .find(|row| row["kind"] == "session" && row["host"].is_null()).map(|row| row["id"].clone()).expect("no local row");
    assert_eq!(shim.spawned("resident"), [resident], "a lookup started another resident child");
    assert_eq!(serve.exchange(json!({"type":"activate","target_id":local}))["type"], "activated");
    // The local switch itself spends the spare (session.attach subscribes it).
    assert_eq!(shim.requests("activate"), 1);
    let spare = shim.wait_resident(2);
    shim.wait_ready(spare);
    let before = commits();
    let superseded = serve.raw(json!({"type":"complete_remote_identify","activation_id":first["id"],
                                      "token":first["token"],"result":{"identified":true}}));
    assert_eq!(superseded["message"], "This remote switch is no longer pending.", "{superseded}");
    assert_eq!(commits(), before);
    // Every lookup so far ran with no `rex` process of its own and no picker process.
    assert_eq!(lookup_starts(), (0, 0), "{:?} {:?}", shim.lines("spawns"), shim.lines("picker"));
    assert_eq!(shim.spawned("resident"), [resident, spare], "a lookup started another resident child");

    // A row gone by the second step commits nothing, and the proof is kept.
    deny(&mut serve);
    let identify = serve.exchange(json!({"type":"activate","target_id":alpha}));
    assert_eq!(identify["type"], "identify_remote", "{identify}");
    shim.set("gone", "");
    // Cmd+R spends the resident child; its spare serves the second step.
    serve.exchange(json!({"type":"refresh"}));
    shim.wait_ready(shim.wait_resident(3));
    until("the tab to leave", &mut || {
        let reply = serve.exchange(json!({"type":"remote_update"}));
        reply["pending"] == false && tab(&mut serve).is_null()
    });
    let before = commits();
    let gone = serve.raw(json!({"type":"complete_remote_identify","activation_id":identify["id"],
                                "token":identify["token"],"result":{"identified":true}}));
    assert_eq!((&gone["type"], &gone["outcome"]), (&json!("error"), &json!("none")), "{gone}");
    assert_eq!(commits(), before);
    shim.clear("gone");
    serve.exchange(json!({"type":"refresh"}));
    shim.wait_ready(shim.wait_resident(4));
    let mut back = Value::Null;
    until("the tab to return", &mut || { serve.exchange(json!({"type":"remote_update"})); back = tab(&mut serve); !back.is_null() });
    let activated = serve.exchange(json!({"type":"activate","target_id":back}));
    assert_eq!((&activated["type"], &activated["client_source"]), (&json!("activated"), &json!("cache")), "{activated}");
    assert_eq!(lookup_starts(), (0, 0), "{:?} {:?}", shim.lines("spawns"), shim.lines("picker"));

    // An open between the two steps clears the pending Enter.
    deny(&mut serve);
    let identify = serve.exchange(json!({"type":"activate","target_id":alpha}));
    assert_eq!(identify["type"], "identify_remote", "{identify}");
    serve.exchange(open(true));
    let cleared = serve.raw(json!({"type":"complete_remote_identify","activation_id":identify["id"],
                                   "token":identify["token"],"result":{"identified":true}}));
    assert_eq!(cleared["message"], "This remote switch is no longer pending.", "{cleared}");

    // The process-path Enter, after a failed background lookup: `--identify-remote-client`
    // and the CLI, never `identify_remote`.
    let process_enter = |serve: &mut Serve, target: &Value| {
        shim.set("picker_fail_prepare", "");
        let prepared = serve.exchange(json!({"type":"prepare_remote_focus","target_id":target,"fresh":true,"wait":true}));
        assert_eq!(prepared["client_state"], "failed", "{prepared}");
        assert!(prepared.get("native_lookup").is_none(), "{prepared}");
        shim.clear("picker_fail_prepare");
        let (cli_before, before) = (shim.spawned("action").len(), commits());
        let activated = serve.exchange(json!({"type":"activate","target_id":target}));
        assert_eq!((&activated["type"], &activated["client_source"]), (&json!("activated"), &json!("inline")),
                   "{activated}");
        assert_eq!(shim.lines("picker").last().map(String::as_str), Some("--identify-remote-client session:a"));
        assert_eq!(shim.spawned("action").len(), cli_before + 2, "the Enter's lookup did not stage and take by CLI");
        assert_eq!(commits(), before + 1);
    };
    // An open without the flag on the same helper: the process path, at Enter too.
    let reopened = serve.exchange(open(false));
    assert!(reopened.get("native_lookups").is_none() && reopened.get("native_lookup").is_none(), "{reopened}");
    let mut target = Value::Null;
    until("the reopened remote tab", &mut || { serve.exchange(json!({"type":"remote_update"})); target = tab(&mut serve); !target.is_null() });
    process_enter(&mut serve, &target);
    serve.close();

    // Without the flag, the bundled helper keeps the process path: no grant, and the
    // background lookup starts the picker and the CLI as before.
    for log in ["actions", "picker", "cli_actions"] {
        fs::write(root.join(log), "").unwrap();
    }
    let mut serve = Serve::spawn(command(&bundled));
    let opened = serve.exchange(open(false));
    assert!(opened.get("native_lookup").is_none() && opened.get("native_lookups").is_none(), "{opened}");
    until("the process-path background lookup", &mut || {
        let reply = serve.exchange(json!({"type":"remote_update"}));
        assert!(reply.get("native_lookup").is_none(), "{reply}");
        shim.lines("cli_actions").iter().any(|line| line.contains(r#""phase":"take""#))
    });
    assert_eq!(shim.lines("picker").first().map(String::as_str), Some("--prepare-remote-client session:a"));
    let mut target = Value::Null;
    until("the process-path remote tab", &mut || { serve.exchange(json!({"type":"remote_update"})); target = tab(&mut serve); !target.is_null() });
    process_enter(&mut serve, &target);
    assert!(actions().is_empty(), "{:?}", actions());
    serve.close();

    // Two hosts: one grant at a time, and the answer to one carries the next.
    shim.set("two_hosts", "");
    let residents = shim.spawned("resident").len();
    let mut serve = Serve::spawn(command(&bundled));
    assert_eq!(serve.exchange(open(true))["native_lookups"], true);
    let resident = shim.wait_resident(residents + 1);
    shim.wait_ready(resident);
    let mut first = Value::Null;
    until("the first host's grant", &mut || {
        first = serve.exchange(json!({"type":"remote_update"}))["native_lookup"].clone();
        first.is_object()
    });
    // While it is out, no reply carries another, even once both hosts answered.
    until("both hosts' tabs", &mut || {
        let reply = serve.exchange(json!({"type":"remote_update"}));
        assert!(reply.get("native_lookup").is_none(), "a second grant while one was out: {reply}");
        reply["pending"] == false && !tab(&mut serve).is_null()
            && !row(&mut serve, "window", "second-vps", None).is_null()
    });
    let first_token = first["token"].as_str().unwrap().to_owned();
    let chained = serve.exchange(json!({"type":"native_lookup_done","token":first_token,"result":{"identified":true}}));
    assert_eq!(chained["client_state"], "ready", "{chained}");
    let next_token = chained["native_lookup"]["token"].as_str()
        .unwrap_or_else(|| panic!("the answer did not carry the next host's grant: {chained}")).to_owned();
    assert_ne!(next_token, first_token);
    // Staged on the resident child before it went out, for the other host.
    let hosts = [staged_host(&first_token), staged_host(&next_token)];
    assert!(hosts.contains(&json!("fast-vps")) && hosts.contains(&json!("second-vps")), "{hosts:?}");
    assert_eq!(actions().last().unwrap(), &format!("{resident} interdimux_macos_prepare_remote_client prepare {next_token}"));
    let last = serve.exchange(json!({"type":"native_lookup_done","token":next_token,"result":{"identified":true}}));
    assert_eq!(last["client_state"], "ready", "{last}");
    assert!(last.get("native_lookup").is_none(), "{last}");
    serve.close();
    shim.clear("two_hosts");

    // Without the app bundle, `native_lookup` grants nothing and runs no lookup.
    let (starts, staged) = (lookup_starts(), actions().len());
    let mut serve = Serve::spawn(command(Path::new(env!("CARGO_BIN_EXE_imux"))));
    let opened = serve.exchange(open(true));
    assert!(opened.get("native_lookup").is_none(), "{opened}");
    assert_eq!(opened["native_lookups"], false, "a standalone helper took native lookups");
    let mut rows = Value::Null;
    until("the standalone helper's remote tab", &mut || {
        let reply = serve.exchange(json!({"type":"remote_update"}));
        assert!(reply.get("native_lookup").is_none(), "{reply}");
        rows = tab(&mut serve);
        !rows.is_null() && reply["pending"] == false
    });
    shim.settle();
    assert_eq!((lookup_starts(), actions().len()), (starts, staged));
    serve.close();
}

/// M-799: on the host's Enter connection (M-798), a tab row and a single-pane
/// row are answered as soon as the Mac switched. Focus follows on that
/// connection; a failure there reaches the next open once, and is never resent.
#[cfg(any(target_os = "linux", target_os = "macos"))]
#[test]
fn an_early_remote_reply_leaves_a_late_focus_failure_to_the_next_open() {
    use std::os::unix::fs::PermissionsExt;
    use std::time::{Duration, Instant};

    let temp = std::env::temp_dir().join(format!("imux-early-reply-{}", std::process::id()));
    let _ = fs::remove_dir_all(&temp);
    fs::create_dir(&temp).unwrap();
    let rex = temp.join("rex");
    fs::write(&rex, r#"#!/bin/sh
root=$IMUX_TEST_ROOT
for payload do :; done
layout='{"host_id":"fast","layouts":{"session:a":[{"window_id":"window:split","label":"Split tab","panes":[{"block_id":"block:s1","label":"one","terminal":true,"focused":true},{"block_id":"block:s2","label":"two","terminal":true}]},{"window_id":"window:solo","label":"Solo tab","panes":[{"block_id":"block:solo","label":"solo","terminal":true,"focused":true}]}]}}'
case " $* " in
    *' hosts list --json '*)
        echo '{"hosts":[{"label":"fast-vps","host_id":"fast"}]}' ;;
    *' --server=fast-vps api call session.bootstrap '*)
        echo '{"server_status":{"host_id":"fast"},"attach_all":{"sessions":[{"session_id":"session:a","label":"Alpha"}]}}' ;;
    *' --server=fast-vps '*'com.superlogical.terminal.title'*)
        echo '{"host_id":"fast","metadata":{}}' ;;
    *' --server=fast-vps '*'imux:enter-connection'*)
        # The Enter connection: its ready line, then the answer's lines for each
        # commit in one write, and the commit's done line.
        printf '%s\n' '{"imux_enter_connection":true,"host_id":"fast"}'
        while IFS= read -r line; do
            [ "$line" = '{"op":"ping"}' ] && { echo '{"pong":true}'; continue; }
            printf '%s\n' "$line" >> "$root/commits"
            cat "$root/answer"
            echo '{"done":true,"detached":true}'
        done ;;
    *' --server=fast-vps '*'session.attach_all'*)
        printf '%s\n' "$layout" ;;
    *' --server=picker-home api call client.action '*)
        printf '%s\n' "$payload" >> "$root/lookup"
        case "$payload" in
            *'"phase":"prepare"'*) echo '{"result":{}}' ;;
            *'"phase":"take"'*) echo '{"result":{"client_id":"client:on-fast"}}' ;;
            *) exit 2 ;;
        esac ;;
    # Any other remote call, such as a one-shot focus commit, fails.
    *' --server=fast-vps '*) exit 3 ;;
    *)
        source=$(cat)
        snapshot='{"version":1,"local_host_id":"local","sessions":[{"session_id":"session:local","label":"Local workspace"}],"views":{"session:local":{"windows":[]}}}'
        case "$source" in
            *'return {clients=clients,snapshot='*)
                printf '{"clients":{"clients":[{"client_id":"client:mac","info":{"kind":"app","platform":"macos"},"principal":{"kind":"peer","transport":"unix","pid":%s}}]},"snapshot":%s}\n' "$IMUX_TEST_APP_PID" "$snapshot" ;;
            *) echo "$snapshot" ;;
        esac ;;
esac
"#).unwrap();
    fs::set_permissions(&rex, fs::Permissions::from_mode(0o700)).unwrap();
    let contents = temp.join("Test Picker.app/Contents");
    fs::create_dir_all(contents.join("MacOS")).unwrap();
    fs::create_dir_all(contents.join("Helpers")).unwrap();
    let helper = contents.join("Helpers/imux");
    fs::copy(env!("CARGO_BIN_EXE_imux"), &helper).unwrap();
    let app = contents.join("MacOS/InterdimuxPicker");
    fs::write(&app, r#"#!/bin/sh
[ "$#" -eq 5 ] && [ "$2" = "$IMUX_TEST_APP_PID" ] && [ "$4" = fast-vps ] && [ "$5" = session:a ] || exit 2
case "$1" in
    --prepare-remote-client|--identify-remote-client)
        printf '"%s"\n' "$1" >> "$IMUX_TEST_ROOT/lookup"
        echo '{"identified":true}' ;;
    *) exit 2 ;;
esac
"#).unwrap();
    fs::set_permissions(&app, fs::Permissions::from_mode(0o700)).unwrap();
    let mut command = Command::new(&helper);
    command.env("INTERDIMUX_LOCAL_CONNECTION", "off")
        .env("HOME", &temp)
        .env("INTERDIMUX_REX_BIN", &rex)
        .env("REX_SERVER", "picker-home")
        .env("IMUX_TEST_ROOT", &temp)
        .env("IMUX_TEST_APP_PID", std::process::id().to_string())
        .env("INTERDIMUX_SHOW_DIRS", "off");
    let read = |name: &str| fs::read_to_string(temp.join(name)).unwrap_or_default();
    let answer = |lines: &[Value]| {
        let text: String = lines.iter().map(|line| format!("{line}\n")).collect();
        fs::write(temp.join("answer"), text).unwrap();
    };
    let commits = || -> Vec<Value> { read("commits").lines().map(|line| serde_json::from_str(line).unwrap()).collect() };
    let until = |what: &str, done: &mut dyn FnMut() -> bool| {
        let deadline = Instant::now() + Duration::from_secs(10);
        while !done() {
            assert!(Instant::now() < deadline, "timed out waiting for {what}");
            std::thread::sleep(Duration::from_millis(10));
        }
    };
    let local = json!({"type":"open","context":{"client_id":"client:mac","session_id":"session:local"}});
    let mut serve = Serve::spawn(command);
    serve.exchange(local.clone());
    // The layout's rows, and the id the fresh inventory prefilled.
    let mut rows = Vec::new();
    until("the remote layout and the prefilled id", &mut || {
        serve.exchange(json!({"type":"remote_update"}));
        rows = serve.exchange(json!({"type":"query","query":"","scope":"all"}))["rows"].as_array().unwrap().clone();
        rows.iter().any(|row| row["host"] == "fast-vps" && row["kind"] == "pane")
            && read("lookup").contains(r#""phase":"take""#)
    });
    let row = |kind: &str, field: &str, value: &str| rows.iter()
        .find(|row| row["host"] == "fast-vps" && row["kind"] == kind && row[field] == value)
        .unwrap_or_else(|| panic!("no {kind} row with {field} {value}: {rows:?}"))["id"].clone();
    let split = row("window", "window_id", "window:split");
    let solo = row("window", "window_id", "window:solo");
    let pane = row("pane", "block_id", "block:s2");
    assert!(rows.iter().any(|r| r["id"] == solo && r["combined"] == true), "{rows:?}");
    let activate = |serve: &mut Serve, target: &Value| {
        let response = serve.exchange(json!({"type":"activate","target_id":target}));
        assert_eq!(response["type"], "activated", "{response}");
        assert_eq!(response["served_by_parked_connection"], true, "{response}");
        response["focus_pending"].as_bool().unwrap()
    };
    let early = json!({"selected":true,"focus_pending":true});
    let focused = json!({"selected":true,"focused":true});

    // A tab row and a single-pane row: answered by the early line.
    answer(&[early.clone(), focused.clone()]);
    assert!(activate(&mut serve, &split));
    assert!(activate(&mut serve, &solo));
    // A pane of a split tab: one reply, after its exact focus.
    answer(std::slice::from_ref(&focused));
    assert!(!activate(&mut serve, &pane));
    let sent: Vec<_> = commits().iter()
        .map(|c| (c["window_id"].clone(), c["block_id"].clone(), c["single_pane"].clone(), c["client_id"].clone()))
        .collect();
    assert_eq!(sent, [
        (json!("window:split"), Value::Null, json!(false), json!("client:on-fast")),
        (json!("window:solo"), json!("block:solo"), json!(true), json!("client:on-fast")),
        (json!("window:split"), json!("block:s2"), json!(false), json!("client:on-fast")),
    ]);
    assert!(serve.exchange(local.clone()).get("notice").is_none());

    // Focus fails after the early line: activated now, reported by one later open.
    answer(&[early, json!({"error":"The session opened, but Rex could not focus the selection: code=not_found",
                           "outcome":"switched"})]);
    assert!(activate(&mut serve, &split));
    let mut notice = None;
    until("the late focus notice", &mut || {
        notice = serve.exchange(local.clone()).get("notice").cloned();
        notice.is_some()
    });
    let notice = notice.unwrap();
    assert!(notice.as_str().unwrap().starts_with("Split tab on fast-vps: The session opened"), "{notice}");
    assert!(serve.exchange(local.clone()).get("notice").is_none());
    // Nothing was resent, and the Enter connection still serves Enter.
    assert_eq!(commits().len(), 4);
    answer(&[focused]);
    assert!(!activate(&mut serve, &pane));
    assert_eq!(commits().len(), 5);
    serve.close();
    fs::remove_dir_all(temp).unwrap();
}

/// M-798: a fresh inventory starts one Enter connection per host; an Enter
/// while it is still starting waits for it and is served by it; reopening only
/// touches it; and a layout read, now always a one-shot process, never sits
/// ahead of an Enter: one blocked in a reopen's refresh does not delay it.
/// Every open keeps it, even one that shares a refresh still running: a
/// connection that ended meanwhile is started again by that open.
#[cfg(any(target_os = "linux", target_os = "macos"))]
#[test]
fn the_enter_connection_serves_enter_while_starting_and_while_a_layout_read_blocks() {
    use std::os::unix::fs::PermissionsExt;
    use std::time::{Duration, Instant};

    let temp = std::env::temp_dir().join(format!("imux-enter-connection-{}", std::process::id()));
    let _ = fs::remove_dir_all(&temp);
    fs::create_dir(&temp).unwrap();
    let rex = temp.join("rex");
    fs::write(&rex, r#"#!/bin/sh
root=$IMUX_TEST_ROOT
for payload do :; done
case " $* " in
    *' hosts list --json '*)
        echo '{"hosts":[{"label":"fast-vps","host_id":"fast"}]}' ;;
    *' --server=fast-vps api call session.bootstrap '*)
        echo '{"server_status":{"host_id":"fast"},"attach_all":{"sessions":[{"session_id":"session:a","label":"Alpha"}]}}' ;;
    *' --server=fast-vps '*'com.superlogical.terminal.title'*)
        echo '{"host_id":"fast","metadata":{}}' ;;
    *' --server=fast-vps '*'imux:enter-connection'*)
        echo "$$" >> "$root/enter-pids"
        while [ -e "$root/enter-hold" ]; do sleep 0.02; done
        echo '{"imux_enter_connection":true,"host_id":"fast"}'
        while IFS= read -r line; do
            [ "$line" = '{"op":"ping"}' ] && { echo '{"pong":true}'; continue; }
            printf '%s\n' "$line" >> "$root/commits"
            echo '{"selected":true,"focused":true}'
            # enter-drop: the session stayed attached, so the helper ends this connection.
            if [ -e "$root/enter-drop" ]; then
                echo '{"done":true,"detached":false}'
            else
                echo '{"done":true,"detached":true}'
            fi
        done ;;
    *' --server=fast-vps '*'session.attach_all'*)
        # A layout read: one-shot, and held while layout-hold exists.
        echo "$$" >> "$root/layout-pids"
        if [ -e "$root/layout-hold" ]; then
            : > "$root/layout-blocked"
            while [ -e "$root/layout-hold" ]; do sleep 0.02; done
        fi
        echo '{"host_id":"fast","layouts":{"session:a":[{"window_id":"window:a","label":"Alpha tab","panes":[{"block_id":"block:a1","label":"one","terminal":true,"focused":true},{"block_id":"block:a2","label":"two","terminal":true}]}]}}' ;;
    *' --server=fast-vps '*'return focus(rex.args, nil)'*)
        echo oneshot >> "$root/oneshot"
        echo '{"selected":true,"focused":true}' ;;
    *' --server=picker-home api call client.action '*)
        printf '%s\n' "$payload" >> "$root/lookup"
        case "$payload" in
            *'"phase":"prepare"'*) echo '{"result":{}}' ;;
            *'"phase":"take"'*) echo '{"result":{"client_id":"client:on-fast"}}' ;;
            *) exit 2 ;;
        esac ;;
    *' --server=fast-vps '*) exit 3 ;;
    *)
        source=$(cat)
        snapshot='{"version":1,"local_host_id":"local","sessions":[{"session_id":"session:local","label":"Local workspace"}],"views":{"session:local":{"windows":[]}}}'
        case "$source" in
            *'return {clients=clients,snapshot='*)
                printf '{"clients":{"clients":[{"client_id":"client:mac","info":{"kind":"app","platform":"macos"},"principal":{"kind":"peer","transport":"unix","pid":%s}}]},"snapshot":%s}\n' "$IMUX_TEST_APP_PID" "$snapshot" ;;
            *) echo "$snapshot" ;;
        esac ;;
esac
"#).unwrap();
    fs::set_permissions(&rex, fs::Permissions::from_mode(0o700)).unwrap();
    let contents = temp.join("Test Picker.app/Contents");
    fs::create_dir_all(contents.join("MacOS")).unwrap();
    fs::create_dir_all(contents.join("Helpers")).unwrap();
    let helper = contents.join("Helpers/imux");
    fs::copy(env!("CARGO_BIN_EXE_imux"), &helper).unwrap();
    let app = contents.join("MacOS/InterdimuxPicker");
    fs::write(&app, r#"#!/bin/sh
[ "$#" -eq 5 ] && [ "$2" = "$IMUX_TEST_APP_PID" ] && [ "$4" = fast-vps ] && [ "$5" = session:a ] || exit 2
case "$1" in
    --prepare-remote-client|--identify-remote-client) echo '{"identified":true}' ;;
    *) exit 2 ;;
esac
"#).unwrap();
    fs::set_permissions(&app, fs::Permissions::from_mode(0o700)).unwrap();
    let mut command = Command::new(&helper);
    command.env("INTERDIMUX_LOCAL_CONNECTION", "off")
        .env("HOME", &temp)
        .env("INTERDIMUX_REX_BIN", &rex)
        .env("REX_SERVER", "picker-home")
        .env("IMUX_TEST_ROOT", &temp)
        .env("IMUX_TEST_APP_PID", std::process::id().to_string())
        .env("INTERDIMUX_SHOW_DIRS", "off");
    let read = |name: &str| fs::read_to_string(temp.join(name)).unwrap_or_default();
    let count = |name: &str| read(name).lines().count();
    let until = |what: &str, done: &mut dyn FnMut() -> bool| {
        let deadline = Instant::now() + Duration::from_secs(10);
        while !done() {
            assert!(Instant::now() < deadline, "timed out waiting for {what}");
            std::thread::sleep(Duration::from_millis(10));
        }
    };
    extern "C" {
        fn kill(pid: i32, signal: i32) -> i32;
    }
    let alive = |pid: i32| unsafe { kill(pid, 0) } == 0;
    let local = json!({"type":"open","context":{"client_id":"client:mac","session_id":"session:local"}});
    let hold = temp.join("enter-hold");
    fs::write(&hold, "").unwrap();
    let mut serve = Serve::spawn(command);
    serve.exchange(local.clone());
    let mut tab = Value::Null;
    until("the remote tab and the prefilled id", &mut || {
        serve.exchange(json!({"type":"remote_update"}));
        let rows = serve.exchange(json!({"type":"query","query":"","scope":"window"}))["rows"].clone();
        if let Some(row) = rows.as_array().unwrap().iter().find(|row| row["host"] == "fast-vps" && row["kind"] == "window") {
            tab = row["id"].clone();
        }
        !tab.is_null() && read("lookup").contains(r#""phase":"take""#)
    });
    // The inventory started the Enter connection; it is still connecting.
    assert_eq!(count("enter-pids"), 1);
    let release = {
        let hold = hold.clone();
        std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(300));
            fs::remove_file(hold).unwrap();
        })
    };
    let started = Instant::now();
    let activated = serve.exchange(json!({"type":"activate","target_id":tab}));
    release.join().unwrap();
    assert_eq!(activated["type"], "activated", "{activated}");
    assert_eq!(activated["served_by_parked_connection"], true, "{activated}");
    assert!(started.elapsed() >= Duration::from_millis(250), "the Enter did not wait for the connection");
    assert_eq!((count("commits"), count("oneshot")), (1, 0));

    // Let this open's refresh finish, so the reopen starts its own layout read.
    until("the first refresh", &mut || serve.exchange(json!({"type":"remote_update"}))["pending"] == false);
    fs::write(temp.join("layout-hold"), "").unwrap();
    serve.exchange(local.clone());
    until("the reopen's blocked layout read", &mut || {
        serve.exchange(json!({"type":"remote_update"}));
        temp.join("layout-blocked").exists()
    });
    let started = Instant::now();
    let activated = serve.exchange(json!({"type":"activate","target_id":tab}));
    let waited = started.elapsed();
    assert_eq!(activated["type"], "activated", "{activated}");
    assert_eq!(activated["served_by_parked_connection"], true, "{activated}");
    assert!(waited < Duration::from_secs(1), "the blocked layout read delayed Enter: {waited:?}");
    assert_eq!((count("commits"), count("oneshot")), (2, 0));
    // One process so far: the reopen only touched it.
    assert_eq!(count("enter-pids"), 1);

    // The connection ends after this Enter (its session stayed attached), while
    // the reopen's refresh is still blocked. The next open shares that refresh,
    // yet it starts a new connection before the refresh's early return.
    fs::write(temp.join("enter-drop"), "").unwrap();
    let activated = serve.exchange(json!({"type":"activate","target_id":tab}));
    assert_eq!(activated["served_by_parked_connection"], true, "{activated}");
    let first: i32 = read("enter-pids").trim().parse().unwrap();
    until("the ended Enter connection to exit", &mut || !alive(first));
    fs::remove_file(temp.join("enter-drop")).unwrap();
    assert!(temp.join("layout-hold").exists());
    serve.exchange(local.clone());
    until("the open to start a new Enter connection", &mut || count("enter-pids") == 2);
    let activated = serve.exchange(json!({"type":"activate","target_id":tab}));
    assert_eq!(activated["served_by_parked_connection"], true, "{activated}");
    assert_eq!((count("commits"), count("oneshot")), (4, 0));
    fs::remove_file(temp.join("layout-hold")).unwrap();
    until("the second refresh", &mut || serve.exchange(json!({"type":"remote_update"}))["pending"] == false);
    // Each layout read was its own process; the new Enter connection serves on.
    serve.exchange(local.clone());
    assert_eq!(serve.exchange(json!({"type":"activate","target_id":tab}))["served_by_parked_connection"], true);
    assert!(count("layout-pids") >= 2);
    let layouts: Vec<_> = read("layout-pids").lines().map(str::to_owned).collect();
    let enter = read("enter-pids");
    assert_eq!(enter.lines().count(), 2, "{enter}");
    assert!(!layouts.iter().any(|pid| enter.lines().any(|line| line == pid)));
    serve.close();
    // The helper's exit ends its Enter connection.
    let pid: i32 = enter.lines().last().unwrap().parse().unwrap();
    let deadline = Instant::now() + Duration::from_secs(5);
    while alive(pid) {
        assert!(Instant::now() < deadline, "the Enter connection outlived the helper");
        std::thread::sleep(Duration::from_millis(10));
    }
    fs::remove_dir_all(temp).unwrap();
}

#[test]
fn reveal_callback_rejects_replaced_local_process_before_automation() {
    let output = Command::new(env!("CARGO_BIN_EXE_imux"))
        // M-813: the resident connection is off unless a test exercises it.
        .env("INTERDIMUX_LOCAL_CONNECTION", "off")
        .args(["macos-serve", "--show-session", &std::process::id().to_string(),
            "old-birth", "remote", "session:remote"])
        .output()
        .unwrap();
    assert!(!output.status.success());
    assert!(String::from_utf8_lossy(&output.stderr).contains("original Rex app closed"));
}

#[cfg(unix)]
#[test]
fn explicit_refresh_rediscovers_sessions_while_old_metadata_stalls() {
    use std::os::unix::fs::PermissionsExt;
    use std::time::{Duration, Instant};

    let temp = std::env::temp_dir().join(format!("imux-remote-refresh-{}", std::process::id()));
    fs::create_dir(&temp).unwrap();
    let rex = temp.join("rex");
    fs::write(&rex, r#"#!/bin/sh
root=${0%/*}
case " $* " in
    *' hosts list --json '*)
        echo '{"hosts":[{"label":"dev","host_id":"remote"}]}' ;;
    *' --server=dev api call session.bootstrap '*)
        echo inventory >>"$root/inventories"
        session=old
        if [ -f "$root/new-session" ]; then
            touch "$root/new-inventory-started"
            until [ -f "$root/release-inventory" ]; do sleep 0.02; done
            session=new
        fi
        printf '{"server_status":{"host_id":"remote"},"attach_all":{"sessions":[{"session_id":"session:%s","label":"%s"}]}}\n' "$session" "$session" ;;
    *' --server=dev '*'com.superlogical.terminal.title'*)
        echo "$$" >"$root/metadata-pid"
        exec sleep 30 ;;
    *' --server=dev '*'session.attach_all'*)
        case "$*" in
            *'session:new'*) echo '{"host_id":"remote","layouts":{"session:new":[]}}' ;;
            *) echo '{"host_id":"remote","layouts":{"session:old":[{"window_id":"window:old","panes":[{"block_id":"block:old","terminal":true}]}]}}' ;;
        esac ;;
    *' do - '*)
        source=$(cat)
        snapshot='{"version":1,"local_host_id":"local","sessions":[{"session_id":"session:local","label":"Local"}],"views":{"session:local":{"windows":[]}}}'
        case "$source" in
            *'return {clients=clients,snapshot='*)
                printf '{"clients":{"clients":[{"client_id":"client:mac","info":{"kind":"app","platform":"macos"},"principal":{"kind":"peer","transport":"unix"}}]},"snapshot":%s}\n' "$snapshot" ;;
            *) echo "$snapshot" ;;
        esac ;;
    *) exit 1 ;;
esac
"#).unwrap();
    fs::set_permissions(&rex, fs::Permissions::from_mode(0o700)).unwrap();
    let mut child = Command::new(env!("CARGO_BIN_EXE_imux"))
        // M-813: the resident connection is off unless a test exercises it.
        .env("INTERDIMUX_LOCAL_CONNECTION", "off")
        .arg("macos-serve")
        .env("HOME", &temp)
        .env("INTERDIMUX_REX_BIN", &rex)
        .env("INTERDIMUX_SHOW_DIRS", "off")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn().unwrap();
    let mut input = child.stdin.take().unwrap();
    let mut output = BufReader::new(child.stdout.take().unwrap());
    let mut exchange = |mut request: Value| -> Value {
        request["id"] = json!(1);
        writeln!(input, "{request}").unwrap();
        input.flush().unwrap();
        let mut line = String::new();
        assert!(output.read_line(&mut line).unwrap() > 0);
        let response: Value = serde_json::from_str(&line).unwrap();
        assert_ne!(response["type"], "error", "{response}");
        response
    };
    let open = json!({"type":"open","context":{"client_id":"client:mac","session_id":"session:local"}});
    let has = |response: &Value, id: &str| response["rows"].as_array().unwrap().iter().any(|r| r["id"] == id);
    let wait = |marker: &str| {
        let deadline = Instant::now() + Duration::from_secs(4);
        while !temp.join(marker).exists() {
            assert!(Instant::now() < deadline, "Timed out waiting for {marker}");
            std::thread::sleep(Duration::from_millis(10));
        }
    };
    assert!(has(&exchange(open.clone()), "session:local"));
    wait("metadata-pid");
    assert!(has(&exchange(open.clone()), "remote:remote:session:old"));
    assert_eq!(fs::read_to_string(temp.join("inventories")).unwrap().lines().count(), 1);
    fs::write(temp.join("new-session"), "").unwrap();
    let start = Instant::now();
    let refreshed = exchange(json!({"type":"refresh"}));
    assert!(has(&refreshed, "session:local"));
    assert!(start.elapsed() < Duration::from_secs(3), "Local results waited for remote enrichment");
    wait("new-inventory-started");
    let pid = fs::read_to_string(temp.join("metadata-pid")).unwrap();
    assert!(!Command::new("kill").args(["-0", pid.trim()]).stderr(Stdio::null()).status().unwrap().success());

    // The old session stays visible until its replacement inventory arrives.
    for request in [json!({"type":"refresh"}), open, json!({"type":"refresh"})] {
        assert!(has(&exchange(request), "remote:remote:session:old"));
    }
    fs::write(temp.join("release-inventory"), "").unwrap();
    let deadline = Instant::now() + Duration::from_secs(4);
    while exchange(json!({"type":"remote_update"}))["pending"] == true {
        assert!(Instant::now() < deadline);
        std::thread::sleep(Duration::from_millis(10));
    }
    let result = exchange(json!({"type":"query","scope":"session","query":""}));
    assert!(has(&result, "remote:remote:session:new"));
    assert!(!has(&result, "remote:remote:session:old"));
    assert_eq!(fs::read_to_string(temp.join("inventories")).unwrap().lines().count(), 2);
    drop(exchange);
    drop(input);
    assert!(child.wait().unwrap().success());
    fs::remove_dir_all(temp).unwrap();
}

#[test]
fn native_picker_normalization_uses_declared_letters_without_false_matches() {
    let cases = [
        ("extended-latin", "ḃeta", "beta", "eeta"),
        ("vietnamese", "ỏrb", "orb", "srb"),
        ("vietnamese-boundary", "ỷard", "yard", "aard"),
        ("superscript", "ⁱtem", "item", "atem"),
        ("subscript", "ₕello", "hello", "aello"),
        ("accent-control", "écho", "echo", "acho"),
        ("umlaut-control", "ömega", "omega", "amega"),
    ];
    let path = std::env::temp_dir().join(format!(
        "imux-native-picker-normalization-{}.json",
        std::process::id()
    ));
    let rows: Vec<_> = cases
        .iter()
        .map(|(id, name, _, _)| json!({"id":id,"kind":"session","title":name,"search_name":name}))
        .collect();
    fs::write(&path, json!({"rows":rows}).to_string()).unwrap();
    let mut child = Command::new(env!("CARGO_BIN_EXE_imux"))
        // M-813: the resident connection is off unless a test exercises it.
        .env("INTERDIMUX_LOCAL_CONNECTION", "off")
        .args(["macos-serve", "--fixture"])
        .arg(&path)
        .env("INTERDIMUX_REX_BIN", "/imux-test-do-not-connect-to-rex")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let mut input = child.stdin.take().unwrap();
    let mut output = BufReader::new(child.stdout.take().unwrap());
    let mut exchange = |request: Value| -> Value {
        writeln!(input, "{request}").unwrap();
        input.flush().unwrap();
        let mut line = String::new();
        assert!(output.read_line(&mut line).unwrap() > 0);
        let response: Value = serde_json::from_str(&line).unwrap();
        assert_eq!(response["id"], request["id"]);
        response
    };
    exchange(json!({"id":1,"type":"open"}));
    fs::remove_file(&path).unwrap();
    for (id, literal, normalized, wrong) in cases {
        for (query, expected) in [
            (normalized.to_owned(), vec![id]),
            (format!("'{normalized}"), vec![id]),
            (literal.to_owned(), vec![id]),
            (format!("'{literal}"), vec![id]),
            (wrong.to_owned(), vec![]),
            (format!("'{wrong}"), vec![]),
            (
                format!("!{normalized}"),
                cases
                    .iter()
                    .map(|case| case.0)
                    .filter(|key| *key != id)
                    .collect(),
            ),
        ] {
            let response = exchange(
                json!({"id":2,"type":"query","query":query,"search_field":"name","allow_create":false}),
            );
            assert_eq!(response["type"], "results", "{query:?}");
            let mut ids: Vec<_> = response["rows"]
                .as_array()
                .unwrap()
                .iter()
                .map(|row| row["id"].as_str().unwrap())
                .collect();
            let mut expected = expected;
            ids.sort_unstable();
            expected.sort_unstable();
            assert_eq!(ids, expected, "{query:?}");
            assert_eq!(response["matched"], expected.len(), "{query:?}");
            assert_eq!(response["can_create"], false, "{query:?}");
        }
    }
    drop(exchange);
    drop(input);
    assert!(child.wait().unwrap().success());
}

/// Exercises the actual persistent process: request IDs, capped full counts,
/// cached filtering, refresh invalidation, and fixture activation isolation.
#[test]
fn native_picker_json_lines_process_keeps_queries_local_and_ids_stable() {
    let path = std::env::temp_dir().join(format!(
        "imux-native-picker-ipc-{}.json",
        std::process::id()
    ));
    let mut rows: Vec<Value> = (0..5000)
        .map(|index| {
            json!({
                "id":format!("pane-{index}"),"kind":"pane","title":format!("project-{index:04}"),
                "path":format!("/workspace/開発/{index:04}")
                ,"command":format!("runner --job task-{index:04}")
            })
        })
        .collect();
    rows.extend([
        json!({"id":"directory:root","kind":"directory","title":"projects","path":"/Network/no-probe/projects"}),
        json!({"id":"directory:child","kind":"directory","title":"東京","path":"/Network/no-probe/projects/東京"}),
    ]);
    fs::write(&path, json!({"rows":rows}).to_string()).unwrap();
    let mut child = Command::new(env!("CARGO_BIN_EXE_imux"))
        // M-813: the resident connection is off unless a test exercises it.
        .env("INTERDIMUX_LOCAL_CONNECTION", "off")
        .args(["macos-serve", "--fixture"])
        .arg(&path)
        // Any accidental fallback to Rex must fail without reaching an app.
        .env("INTERDIMUX_REX_BIN", "/imux-test-do-not-connect-to-rex")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let mut input = child.stdin.take().unwrap();
    let mut output = BufReader::new(child.stdout.take().unwrap());
    let mut exchange = |request: Value| -> Value {
        writeln!(input, "{request}").unwrap();
        input.flush().unwrap();
        let mut line = String::new();
        assert!(
            output.read_line(&mut line).unwrap() > 0,
            "helper closed before response"
        );
        let response: Value = serde_json::from_str(&line).unwrap();
        assert_eq!(response["id"], request["id"]);
        response
    };
    let opened = exchange(json!({"id":1,"type":"open"}));
    assert_eq!(opened["total"], 5002);
    assert_eq!(opened["matched"], 5002);
    assert_eq!(opened["shown_matches"], 100);
    assert_eq!(opened["preferred_id"], "pane-0");
    assert_eq!(opened["rows"].as_array().unwrap().len(), 100);
    assert_eq!(
        opened["dashboard"],
        json!({"sessions":0,"tabs":0,"panes":5000,"attention":0,"projects":2})
    );
    for operation in ["next-agent", "schedule", "jobs", "job-output", "cancel-job", "health"] {
        let denied = exchange(json!({"id":104,"type":"dashboard_action","operation":operation}));
        assert!(denied["message"].as_str().unwrap().contains("Fixture mode"));
    }
    fs::remove_file(&path).unwrap();
    let create = exchange(json!({"id":100,"type":"query","query":"unmatched new project"}));
    assert_eq!(create["can_create"], true);
    assert_eq!(create["rows"][0]["kind"], "create");
    let denied_create =
        exchange(json!({"id":101,"type":"activate","target_id":create["preferred_id"]}));
    assert!(denied_create["message"]
        .as_str()
        .unwrap()
        .contains("never activates"));
    let blocked_create = exchange(
        json!({"id":102,"type":"query","query":"unmatched new project","allow_create":false}),
    );
    assert_eq!(blocked_create["can_create"], false);
    let stale_create =
        exchange(json!({"id":103,"type":"activate","target_id":create["preferred_id"]}));
    assert!(stale_create["message"]
        .as_str()
        .unwrap()
        .contains("no longer available"));
    for id in 2..12 {
        let response =
            exchange(json!({"id":id,"type":"query","query":"'project-4999","scope":"pane"}));
        assert_eq!(response["type"], "results");
        assert_eq!(response["matched"], 1);
        assert_eq!(response["rows"][0]["id"], "pane-4999");
    }
    for (id, field, query, matched) in [
        (20, "path", "'開発/4999", 1),
        (21, "name", "'開発/4999", 0),
        (22, "command", "'task-4999", 1),
    ] {
        let result = exchange(
            json!({"id":id,"type":"query","query":query,"scope":"pane","search_field":field}),
        );
        assert_eq!(result["search_field"], field);
        assert_eq!(result["matched"], matched, "field={field} query={query}");
    }
    let projects = exchange(
        json!({"id":23,"type":"directories","reset":true,"query":"","search_field":"path"}),
    );
    assert_eq!(projects["matched"], 2);
    assert_eq!(projects["directories_loaded"], true);
    let browsed = exchange(json!({"id":24,"type":"directories","base_id":"directory:root"}));
    assert_eq!(browsed["directories_base"], "/Network/no-probe/projects");
    let preview = exchange(json!({"id":25,"type":"preview","target_id":"directory:child"}));
    assert_eq!(preview["type"], "preview");
    assert!(preview["text"]
        .as_str()
        .unwrap()
        .contains("no Rex connection or filesystem reads"));
    let denied_directory =
        exchange(json!({"id":26,"type":"activate","target_id":"directory:child"}));
    assert_eq!(denied_directory["type"], "error");
    exchange(
        json!({"id":27,"type":"query","query":"'project-4999","scope":"pane","search_field":"all"}),
    );
    let forbidden = exchange(json!({"id":12,"type":"activate","target_id":"pane-4999"}));
    assert_eq!(forbidden["type"], "error");
    assert!(forbidden["message"]
        .as_str()
        .unwrap()
        .contains("never activates"));
    fs::write(
        &path,
        json!({"rows":[
            {"id":"session","kind":"session","title":"context"},
            {"id":"window","kind":"window","parent_id":"session","title":"context"},
            {"id":"pane-4999","kind":"pane","parent_id":"window","title":"project-4999"}
        ]})
        .to_string(),
    )
    .unwrap();
    let tree = exchange(json!({"id":13,"type":"refresh"}));
    assert_eq!(tree["matched"], 1);
    assert_eq!(tree["shown_matches"], 1);
    assert_eq!(tree["preferred_id"], "window");
    assert_eq!(tree["rows"].as_array().unwrap().len(), 2);
    assert_eq!(tree["rows"][0]["context_only"], true);
    assert_eq!(tree["rows"][1]["parent_id"], "session");
    assert_eq!(tree["rows"][1]["context_only"], false);
    assert_eq!(tree["rows"][1]["combined"], true);
    assert_eq!(tree["rows"][1]["pane_id"], "pane-4999");
    let denied = exchange(
        json!({"id":131,"type":"action","operation":"close","target_id":"window","confirmed":true}),
    );
    assert_eq!(denied["type"], "error");
    assert!(denied["message"]
        .as_str()
        .unwrap()
        .contains("never performs Rex actions"));
    fs::write(&path, json!({"rows":[]}).to_string()).unwrap();
    assert_eq!(exchange(json!({"id":14,"type":"refresh"}))["total"], 0);
    let stale = exchange(json!({"id":15,"type":"activate","target_id":"pane-4999"}));
    assert!(stale["message"]
        .as_str()
        .unwrap()
        .contains("no longer available"));
    fs::write(&path,json!({"rows":[
        {"id":"weak-live","kind":"pane","title":"frontend logs utilities index diagnostics"},
        {"id":"fluid-project","kind":"directory","title":"fluid-packages-sui","path":"/Network/no-probe/fluid-packages-sui"}
    ]}).to_string()).unwrap();
    exchange(json!({"id":200,"type":"refresh"}));
    fs::remove_file(&path).unwrap();
    for query in ["flui", "fluid", "'fluid", "^fluid"] {
        let ranked = exchange(
            json!({"id":201,"type":"query","query":query,"scope":"all","search_field":"all"}),
        );
        assert_eq!(ranked["preferred_id"], "fluid-project");
        assert_eq!(ranked["rows"][0]["id"], "fluid-project");
    }
    let scoped = exchange(json!({"id":202,"type":"query","query":"fluid","scope":"pane"}));
    assert_eq!(scoped["preferred_id"], "weak-live");
    fs::write(
        &path,
        json!({"rows":[
            {"id":"digits","kind":"session","title":"12AB origin","search_name":"12AB origin"},
            {"id":"uppercase","kind":"session","title":"Alpha beta","search_name":"Alpha beta"},
            {"id":"unicode-space","kind":"session","title":"東京 x","search_name":"東京 x"},
            {"id":"unicode-backslash","kind":"session","title":"東京\\ x","search_name":"東京\\ x"},
            {"id":"space","kind":"session","title":"foo bar","search_name":"foo bar"},
            {"id":"dollar","kind":"session","title":"foo$bar","search_name":"foo$bar"}
        ]})
        .to_string(),
    )
    .unwrap();
    exchange(json!({"id":203,"type":"refresh"}));
    fs::remove_file(&path).unwrap();
    for (query, expected) in [
        ("'12ab", "digits"),
        ("^Alpha", "uppercase"),
        ("'東京\\ x", "unicode-space"),
        ("^東京\\ x$", "unicode-space"),
        ("foo\\", ""),
        ("foo\\ ", "space"),
        ("foo$", ""),
        ("foo$b", "dollar"),
    ] {
        let result = exchange(
            json!({"id":204,"type":"query","query":query,"scope":"all","search_field":"name","allow_create":false}),
        );
        assert_eq!(
            result["matched"],
            u64::from(!expected.is_empty()),
            "{query:?}"
        );
        if !expected.is_empty() {
            assert_eq!(result["preferred_id"], expected, "{query:?}");
            assert_eq!(result["rows"][0]["id"], expected, "{query:?}");
        }
        assert_eq!(result["can_create"], false);
    }
    drop(exchange);
    drop(input);
    assert!(child.wait().unwrap().success());
}

#[cfg(unix)]
#[test]
fn preview_worker_opens_without_collecting_a_second_catalog() {
    use std::os::unix::fs::PermissionsExt;

    let temp = std::env::temp_dir().join(format!("imux-preview-worker-{}", std::process::id()));
    fs::create_dir(&temp).unwrap();
    let rex = temp.join("rex");
    fs::write(&rex, r#"#!/bin/sh
clients='{"clients":[{"client_id":"app","info":{"kind":"app","platform":"macos"},"principal":{"kind":"peer","transport":"unix"}}]}'
case "$*" in
    *' do -e '*)
        IFS= read -r handshake
        if [ "$IMUX_TEST_PREVIEW" = legacy ]; then echo '"imux-preview-oneshot"'; exit 0; fi
        echo "$clients"
        while IFS= read -r request; do
            case "$request" in
                *closed*) echo '{"error":"pane closed"}' ;;
                *broken*) echo malformed; exit 1 ;;
                *) echo '{"text":"exact pane output"}' ;;
            esac
        done
        exit 0 ;;
esac
source=$(cat)
case "$source" in
    *"session.attach_all"*) echo 'unexpected full collection' >&2; exit 1 ;;
    *"client.list"*) echo "$clients" ;;
    *'rex.call("session.attach", {session_id=request.target.session_id})'*) echo '{"text":"exact pane output"}' ;;
    *) exit 1 ;;
esac
"#).unwrap();
    fs::set_permissions(&rex, fs::Permissions::from_mode(0o700)).unwrap();
    for mode in ["stream", "legacy"] {
        let mut child = Command::new(env!("CARGO_BIN_EXE_imux"))
            // M-813: the resident connection is off unless a test exercises it.
            .env("INTERDIMUX_LOCAL_CONNECTION", "off")
            .arg("macos-serve")
            .env("INTERDIMUX_REX_BIN", &rex)
            .env("IMUX_TEST_PREVIEW", mode)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let mut input = child.stdin.take().unwrap();
        let capture = |pane| {
            json!({"id":4,"type":"capture_preview","target_id":"w",
            "target":{"session_id":"s","window_id":"w","block_id":pane},"lines":20})
        };
        let mut requests = vec![
            capture("a"),
            json!({"id":2,"type":"open_preview","context":{"client_id":"wrong"}}),
            json!({"id":3,"type":"open_preview","context":{"client_id":"app"}}),
            capture("a"),
            json!({"id":5,"type":"query","query":""}),
        ];
        if mode == "stream" {
            requests.extend([
                capture("closed"),
                capture("a"),
                capture("broken"),
                capture("a"),
            ]);
        }
        requests.extend([
            json!({"id":6,"type":"open_preview","context":{"client_id":"wrong"}}),
            capture("a"),
        ]);
        for request in requests {
            writeln!(input, "{request}").unwrap();
        }
        drop(input);
        let responses: Vec<Value> = BufReader::new(child.stdout.take().unwrap())
            .lines()
            .map(|line| serde_json::from_str(&line.unwrap()).unwrap())
            .collect();
        assert!(child.wait().unwrap().success());
        let mut expected = vec!["error", "error", "preview_ready", "preview", "error"];
        if mode == "stream" {
            expected.extend(["error", "preview", "error", "error"]);
        }
        expected.extend(["error", "error"]);
        assert_eq!(
            responses
                .iter()
                .map(|r| r["type"].as_str().unwrap())
                .collect::<Vec<_>>(),
            expected,
            "{responses:?}"
        );
        assert_eq!(responses[3]["target_id"], "w");
        assert_eq!(responses[3]["text"], "exact pane output");
    }
    fs::remove_dir_all(&temp).unwrap();
}

/// CLOCK_UPTIME_RAW, the clock the native app stamps `sent_ns` with.
#[cfg(target_os = "macos")]
fn uptime_ns() -> u64 {
    extern "C" {
        fn clock_gettime_nsec_np(clock_id: u32) -> u64;
    }
    // SAFETY: a pure libc clock read; 8 is CLOCK_UPTIME_RAW.
    unsafe { clock_gettime_nsec_np(8) }
}

#[cfg(target_os = "macos")]
#[test]
fn native_picker_reports_queue_time_and_open_stamps() {
    let path = std::env::temp_dir().join(format!(
        "imux-native-picker-stamps-{}.json",
        std::process::id()
    ));
    // The fixture is read at every open. It starts invalid, so the first
    // open fails the way an unreachable Rex would.
    fs::write(&path, "{}").unwrap();
    let mut child = Command::new(env!("CARGO_BIN_EXE_imux"))
        // M-813: the resident connection is off unless a test exercises it.
        .env("INTERDIMUX_LOCAL_CONNECTION", "off")
        .args(["macos-serve", "--fixture"])
        .arg(&path)
        // Any accidental fallback to Rex must fail without reaching an app.
        .env("INTERDIMUX_REX_BIN", "/imux-test-do-not-connect-to-rex")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let mut input = child.stdin.take().unwrap();
    let mut output = BufReader::new(child.stdout.take().unwrap());
    let mut exchange = |request: Value| -> Value {
        writeln!(input, "{request}").unwrap();
        input.flush().unwrap();
        let mut line = String::new();
        assert!(output.read_line(&mut line).unwrap() > 0, "helper closed before response");
        let response: Value = serde_json::from_str(&line).unwrap();
        assert_eq!(response["id"], request["id"]);
        response
    };

    // The first request also waits for the helper's own startup. Let it
    // reach its read loop first; this request is not an open.
    assert_eq!(exchange(json!({"id":0,"type":"query","query":""}))["id"], 0);

    // A failed open is not served: the next open is still the helper's first.
    let failed = exchange(json!({"id":9,"type":"open"}));
    assert_eq!(failed["type"], "error", "{failed}");
    assert!(failed.get("open_timing_ms").is_none(), "{failed}");
    fs::write(
        &path,
        json!({"rows":[
            {"id":"session","kind":"session","title":"context"},
            {"id":"window","kind":"window","parent_id":"session","title":"context"},
            {"id":"pane","kind":"pane","parent_id":"window","title":"project"}
        ]})
        .to_string(),
    )
    .unwrap();

    // (a) A send stamp one second old reads as about one second of queueing.
    let sent = uptime_ns() - 1_000_000_000;
    let opened = exchange(json!({"id":1,"type":"open","sent_ns":sent}));
    assert_eq!(opened["type"], "results", "{opened}");
    let queued = opened["queued_ms"].as_f64().expect("queued_ms for a past sent_ns");
    assert!((1000.0..=1050.0).contains(&queued), "queued_ms={queued}");
    assert_eq!((queued * 100.0).round() / 100.0, queued, "rounded to 0.01 ms");

    // (d) `total` is stamped after results are built: it covers `elapsed_ms`,
    // which results() takes. `open` keeps the old meaning (inside open() only).
    // A fixture open has no Rex context, so its reply names no client (M-809).
    assert!(opened.get("client_id").is_none(), "{opened}");
    let timing = &opened["open_timing_ms"];
    let (open, total) = (timing["open"].as_f64().unwrap(), timing["total"].as_f64().unwrap());
    assert!(total >= open, "{timing}");
    assert!(total >= opened["elapsed_ms"].as_f64().unwrap(), "{opened}");
    assert_eq!(timing["helper_first_open"], true, "{timing}");

    // (b) Without a send stamp nothing is added, so digests stay comparable.
    let plain = exchange(json!({"id":2,"type":"query","query":"project"}));
    assert_eq!(plain["type"], "results");
    assert!(plain.get("queued_ms").is_none(), "{plain}");
    let reopened = exchange(json!({"id":3,"type":"open"}));
    assert!(reopened.get("queued_ms").is_none(), "{reopened}");
    assert_eq!(reopened["open_timing_ms"]["helper_first_open"], false);
    let total = reopened["open_timing_ms"]["total"].as_f64().unwrap();
    assert!(total >= reopened["open_timing_ms"]["open"].as_f64().unwrap(), "{reopened}");
    assert!(total >= reopened["elapsed_ms"].as_f64().unwrap(), "{reopened}");

    // (c) A stamp in the future (another clock, a bad sender) is ignored.
    let future = exchange(json!({"id":4,"type":"query","query":"","sent_ns":uptime_ns() + 1_000_000_000}));
    assert!(future.get("queued_ms").is_none(), "{future}");
    for bad in [json!(-5), json!("12"), json!(1.5)] {
        let reply = exchange(json!({"id":5,"type":"query","query":"","sent_ns":bad}));
        assert!(reply.get("queued_ms").is_none(), "{reply}");
    }
    // Every reply kind carries the stamp, including errors.
    let error = exchange(json!({"id":6,"type":"no-such-request","sent_ns":uptime_ns()}));
    assert_eq!(error["type"], "error");
    assert!(error["queued_ms"].as_f64().unwrap() >= 0.0, "{error}");
    drop(input);
    assert!(child.wait().unwrap().success());
    fs::remove_file(&path).unwrap();
}

/// M-813: a counting `rex` stand-in (rust/tests/rex_local_stub.py) for the
/// helper's resident local connection. The helper's environment is cleared,
/// `rex` is the stub, and REX_SERVER names a socket that does not exist, so a
/// stub-resolution bug can never reach a live Rex server.
#[cfg(unix)]
struct LocalShim {
    root: std::path::PathBuf,
}

#[cfg(unix)]
impl LocalShim {
    fn new(name: &str) -> Self {
        use std::os::unix::fs::PermissionsExt;
        let root = std::env::temp_dir().join(format!("imux-local-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(&root).unwrap();
        let rex = root.join("rex");
        fs::write(&rex, include_str!("rex_local_stub.py")).unwrap();
        fs::set_permissions(&rex, fs::Permissions::from_mode(0o700)).unwrap();
        Self { root }
    }

    fn command(&self) -> Command {
        self.command_for(Path::new(env!("CARGO_BIN_EXE_imux")))
    }

    /// The same isolated environment for another helper binary (a bundle's copy).
    fn command_for(&self, binary: &Path) -> Command {
        let mut command = Command::new(binary);
        command
            .env_clear()
            .env("PATH", "/usr/bin:/bin")
            .env("HOME", &self.root)
            .env("XDG_STATE_HOME", self.root.join("state"))
            .env("XDG_DATA_HOME", self.root.join("data"))
            .env("XDG_CONFIG_HOME", self.root.join("config"))
            .env("INTERDIMUX_REX_BIN", self.root.join("rex"))
            .env("REX_SERVER", "unix:///nonexistent")
            .env("IMUX_TEST_ROOT", &self.root)
            .env("INTERDIMUX_SHOW_DIRS", "off")
            .env("INTERDIMUX_USE_ZOXIDE", "off")
            .env("INTERDIMUX_HYDRATE", "off");
        command
    }

    fn set(&self, name: &str, value: &str) {
        fs::write(self.root.join(name), value).unwrap();
    }

    fn clear(&self, name: &str) {
        let _ = fs::remove_file(self.root.join(name));
    }

    fn lines(&self, name: &str) -> Vec<String> {
        fs::read_to_string(self.root.join(name)).unwrap_or_default().lines().map(str::to_owned).collect()
    }

    fn spawned(&self, kind: &str) -> Vec<u32> {
        let prefix = format!("{kind} ");
        self.lines("spawns").iter().filter_map(|line| line.strip_prefix(&prefix)).map(|pid| pid.parse().unwrap()).collect()
    }

    /// Requests the resident children read, by `op`.
    fn requests(&self, op: &str) -> usize {
        let needle = format!(r#""op":"{op}""#);
        self.lines("requests").iter().filter(|line| line.contains(&needle)).count()
    }

    /// A child starts after the reply; the stub logs itself once running.
    fn wait_resident(&self, count: usize) -> u32 {
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
        while self.spawned("resident").len() < count {
            assert!(std::time::Instant::now() < deadline, "no resident child #{count}: {:?}", self.lines("spawns"));
            std::thread::sleep(std::time::Duration::from_millis(10));
        }
        *self.spawned("resident").last().unwrap()
    }

    /// Until child `pid` has answered ready=true.
    fn wait_ready(&self, pid: u32) {
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
        while !self.lines("readies").contains(&pid.to_string()) {
            assert!(std::time::Instant::now() < deadline, "child {pid} never answered ready");
            std::thread::sleep(std::time::Duration::from_millis(10));
        }
    }

    /// Long enough for any spawn the helper wrongly started to log itself.
    fn settle(&self) {
        std::thread::sleep(std::time::Duration::from_millis(400));
    }
}

#[cfg(unix)]
impl Drop for LocalShim {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.root);
    }
}

#[cfg(unix)]
fn alive(pid: u32) -> bool {
    Command::new("kill").args(["-0", &pid.to_string()]).stderr(Stdio::null()).status().unwrap().success()
}

#[cfg(unix)]
fn local_open() -> Value {
    // preview_only: no remote discovery, so the only `rex` spawns are local.
    json!({"type":"open","preview_only":true,"context":{"client_id":"client:mac"}})
}

#[cfg(unix)]
fn connection(reply: &Value) -> (String, Option<String>) {
    let timing = if reply["open_timing_ms"].is_object() && reply.get("refresh_timing_ms").is_none() {
        &reply["open_timing_ms"]
    } else {
        &reply["refresh_timing_ms"]
    };
    (
        timing["connection"].as_str().unwrap_or_default().to_owned(),
        timing["connection_fallback"].as_str().map(str::to_owned),
    )
}

/// The pid of the child that read each collection request, in order.
#[cfg(unix)]
fn served_by(shim: &LocalShim) -> Vec<u32> {
    shim.lines("requests")
        .iter()
        .filter(|line| line.contains(r#""op":"collect"#))
        .map(|line| line.split(' ').next().unwrap().parse().unwrap())
        .collect()
}

#[cfg(unix)]
fn served(kind: &str, fallback: Option<&str>) -> (String, Option<String>) {
    (kind.to_owned(), fallback.map(str::to_owned))
}

/// M-809: the config-load prewarm is an ordinary `open` with an empty context
/// and `preview_only`. The helper picks the sole local macOS app and names it,
/// so the app can reuse the rows for a press from that client. It discovers no
/// remote host (no `rex hosts list`, no SSH) and offers nothing that would
/// read the Rex app. Several local apps refuse it, and the helper stays usable.
#[cfg(unix)]
#[test]
fn a_prewarm_open_names_the_chosen_client_and_discovers_no_host() {
    let shim = LocalShim::new("prewarm");
    let mut serve = Serve::spawn(shim.command());
    let prewarm = json!({"type":"open","context":{},"preview_only":true});

    let reply = serve.exchange(prewarm.clone());
    assert_eq!(reply["type"], "results", "{reply}");
    assert_eq!(reply["client_id"], "client:mac", "{reply}");
    assert_eq!(reply["rows"][0]["id"], "session:local", "{reply}");
    assert_eq!(reply["remote_pending"], false, "{reply}");
    // Asserted now so that M-796 never grants a lookup to this open later.
    assert!(reply.get("native_catalog").is_none() && reply.get("native_lookup").is_none(), "{reply}");
    // The stub logs every invocation that is not a collection as `other`.
    shim.settle();
    assert!(shim.spawned("other").is_empty(), "the prewarm started another rex: {:?}", shim.lines("spawns"));

    // Every open names its client, including one that supplied it.
    assert_eq!(serve.exchange(local_open())["client_id"], "client:mac");

    shim.set("two_apps", "");
    let refused = serve.raw(prewarm.clone());
    assert_eq!(refused["type"], "error", "{refused}");
    assert!(refused["message"].as_str().unwrap_or_default().contains("Multiple Rex apps"), "{refused}");
    assert!(refused.get("client_id").is_none(), "{refused}");
    shim.clear("two_apps");
    let recovered = serve.exchange(prewarm);
    assert_eq!(recovered["client_id"], "client:mac", "{recovered}");
    shim.settle();
    assert!(shim.spawned("other").is_empty(), "{:?}", shim.lines("spawns"));
    serve.close();
}

#[cfg(unix)]
#[test]
fn local_enter_spends_a_ready_spare_and_never_replays_a_lost_acknowledgment() {
    let shim = LocalShim::new("activate");
    shim.set("local_tab", "");
    let mut serve = Serve::spawn(shim.command());
    let mut open = local_open();
    open["context"]["session_id"] = json!("session:origin");
    serve.exchange(open);
    for (i, target) in ["session:local", "window:tab", "block:right"].iter().enumerate() {
        let spare = shim.wait_resident(i + 1);
        shim.wait_ready(spare);
        let reply = serve.exchange(json!({"type":"activate","target_id":target}));
        assert_eq!(reply["type"], "activated");
        let line = shim.lines("requests").pop().unwrap();
        let (pid, request) = line.split_once(' ').unwrap();
        let request: Value = serde_json::from_str(request).unwrap();
        assert_eq!(pid, spare.to_string());
        assert_eq!(request["op"], "activate");
        assert_eq!(request["last"], true);
        let args = &request["args"];
        assert_eq!(args["client_id"], "client:mac");
        assert_eq!(args["check_client"], true);
        assert_eq!(args["history_origin_session"], "session:origin");
        assert_eq!(args["session_id"], "session:local");
        assert_eq!(args["window_id"].as_str(), (i > 0).then_some("window:tab"));
        assert_eq!(args["block_id"].as_str(), (i > 1).then_some("block:right"));
    }
    let activate = json!({"type":"activate","target_id":"window:tab"});
    shim.wait_ready(shim.wait_resident(4));
    shim.set("mode", "error");
    let failed = serve.raw(activate.clone());
    assert_eq!(failed["type"], "error", "{failed}");
    shim.wait_ready(shim.wait_resident(5));
    shim.set("mode", "eof");
    let lost = serve.raw(activate);
    assert_eq!(lost["type"], "error", "{lost}");
    assert_eq!(lost["outcome"], "unknown", "{lost}");
    assert!(lost["message"].as_str().unwrap().contains("confirm"), "{lost}");
    assert_eq!(shim.requests("activate"), 5);
    assert_eq!(shim.spawned("oneshot").len(), 1, "only the cold open may go one-shot");
    serve.close();

    // The fallback still performs its preflight inside the script, so a
    // disappeared target is distinguishable from a lost acknowledgement.
    let mut command = shim.command();
    command.env("INTERDIMUX_LOCAL_CONNECTION", "off");
    let mut fallback = Serve::spawn(command);
    fallback.exchange(local_open());
    let activate = json!({"type":"activate","target_id":"window:tab"});
    assert_eq!(fallback.raw(activate.clone())["outcome"], "unknown");
    shim.clear("mode");
    shim.set("no_app", "");
    assert_eq!(fallback.raw(activate.clone())["outcome"], "none");
    shim.clear("no_app");
    assert_eq!(fallback.exchange(activate)["type"], "activated");
    fallback.close();
}

/// M-813: warm opens and Cmd+R start no `rex` process while the user waits:
/// each is served by a spare started after an earlier reply, which serves
/// that one collection and exits (its subscription with it). Any failure
/// falls back to the one-shot CLI and starts a new child.
#[cfg(unix)]
#[test]
fn warm_spares_serve_warm_opens_and_recover_from_each_failure() {
    use std::time::{Duration, Instant};
    let shim = LocalShim::new("warm");
    let mut serve = Serve::spawn(shim.command());

    // 1. The first open is one-shot; its reply starts the resident child.
    let first = serve.exchange(local_open());
    assert_eq!(first["rows"][0]["id"], "session:local");
    assert_eq!(connection(&first), served("oneshot", Some("first_open")));
    shim.wait_resident(1);
    assert_eq!(shim.spawned("oneshot").len(), 1);

    // 2. 10 opens and 6 refreshes: no one-shot, each served by the spare an
    // earlier reply started, and each spare serves exactly one collection.
    let mut resident_refresh = Value::Null;
    let mut collections = 0;
    let check = |reply: &Value, timing: &str, collections: &mut usize| {
        assert_eq!(connection(reply), served("spare", None));
        assert_eq!(reply[timing]["connection_uses"], 1);
        *collections += 1;
        // Served by the k-th child: the spare the previous reply started.
        // (That it starts only after the reply, never while the user waits,
        // is pinned by the rex_local.rs unit tests: this shim cannot see the
        // order of a spawn and the reply.)
        let spawned = shim.spawned("resident");
        assert_eq!(served_by(&shim).len(), *collections);
        assert_eq!(*served_by(&shim).last().unwrap(), spawned[*collections - 1]);
    };
    for index in 0..10 {
        let open = serve.exchange(local_open());
        assert_eq!(open["rows"][0]["id"], "session:local");
        check(&open, "open_timing_ms", &mut collections);
        if index == 0 {
            // The stub's one-shot and resident replies carry the same data, so
            // the real one-shot route (rex::collect_native) and the resident
            // route must build the same rows.
            assert_eq!(open["rows"], first["rows"]);
            assert_eq!(open["preferred_id"], first["preferred_id"]);
        }
        if index % 2 == 0 {
            let refresh = serve.exchange(json!({"type":"refresh"}));
            check(&refresh, "refresh_timing_ms", &mut collections);
            assert!(refresh["refresh_timing_ms"]["client_snapshot"].is_number());
            resident_refresh = refresh["rows"].clone();
        }
    }
    let last = serve.exchange(json!({"type":"refresh"}));
    check(&last, "refresh_timing_ms", &mut collections);
    let spare = shim.wait_resident(collections + 1);
    shim.settle();
    assert_eq!((shim.spawned("oneshot").len(), shim.spawned("resident").len()), (1, 17));
    assert!(shim.spawned("other").is_empty());
    // One fresh client.list per open, none per refresh.
    assert_eq!((shim.requests("collect_native"), shim.requests("collect")), (10, 6));
    // Every request was its child's last; only the newest spare is left.
    assert!(shim.lines("requests").iter().all(|line| line.contains(r#""last":true"#)));
    let used = shim.spawned("resident");
    assert!(used[..16].iter().all(|pid| !alive(*pid)), "a used child kept running");
    assert!(alive(spare));

    // A client that left between opens is rejected, as today.
    shim.set("no_app", "");
    let rejected = serve.raw(local_open());
    assert_eq!(rejected["type"], "error");
    assert!(rejected["message"].as_str().unwrap().contains("connected local macOS"), "{rejected}");
    shim.clear("no_app");
    assert_eq!(connection(&serve.exchange(local_open())), served("spare", None));
    // 17 spares so far, plus one per open since: the 19th is waiting.
    let mut spares = 19;
    let waiting = shim.wait_resident(spares);

    // 3. A restarted server (new instance id): one-shot, then a new child.
    // The waiting spare's handshake has reported the old instance.
    shim.wait_ready(waiting);
    shim.set("instance", "instance:2");
    assert_eq!(connection(&serve.exchange(local_open())), served("oneshot", Some("instance_changed")));
    spares += 1;
    shim.wait_resident(spares);
    for _ in 0..3 {
        assert_eq!(connection(&serve.exchange(local_open())), served("spare", None));
        spares += 1;
        shim.wait_resident(spares);
    }
    shim.settle();
    assert_eq!((shim.spawned("oneshot").len(), shim.spawned("resident").len()), (2, spares));

    // 4-6. EOF, junk and an in-band error (a CLI whose server restarted
    // stays alive and reports a transport error): one-shot, then a new child.
    for (mode, reason) in [("eof", "eof"), ("bad", "bad_reply"), ("error", "script")] {
        shim.set("mode", mode);
        let open = serve.exchange(local_open());
        assert_eq!(open["rows"][0]["id"], "session:local");
        assert_eq!(connection(&open), served("oneshot", Some(reason)));
        shim.set("mode", "ok");
        spares += 1;
        shim.wait_resident(spares);
        assert_eq!(connection(&serve.exchange(local_open())), served("spare", None));
        spares += 1;
        shim.wait_resident(spares);
    }

    // A Cmd+R the one-shot route answers (rex::collect) builds the rows a
    // resident Cmd+R built.
    shim.set("mode", "eof");
    let refresh = serve.exchange(json!({"type":"refresh"}));
    assert_eq!(connection(&refresh), served("oneshot", Some("eof")));
    assert_eq!(refresh["rows"], resident_refresh);
    shim.set("mode", "ok");
    spares += 1;
    shim.wait_resident(spares);
    assert_eq!(connection(&serve.exchange(local_open())), served("spare", None));
    spares += 1;
    shim.wait_resident(spares);

    // 5. A stalled child: the deadline kills it and the one-shot answers.
    let stalled = *shim.spawned("resident").last().unwrap();
    shim.set("mode", "stall");
    let started = Instant::now();
    let open = serve.exchange(local_open());
    let elapsed = started.elapsed();
    assert_eq!(connection(&open), served("oneshot", Some("timeout")));
    assert!(elapsed >= Duration::from_millis(1900) && elapsed < Duration::from_secs(5), "{elapsed:?}");
    assert!(!alive(stalled), "the stalled child survived its deadline");
    shim.set("mode", "ok");
    spares += 1;
    shim.wait_resident(spares);
    assert_eq!(connection(&serve.exchange(local_open())), served("spare", None));
    let resident = shim.wait_resident(spares + 1);
    assert_eq!(shim.spawned("oneshot").len(), 7);

    // 7. A killed helper takes its child with it (stdin EOF).
    assert!(alive(resident));
    serve.child.kill().unwrap();
    serve.child.wait().unwrap();
    let deadline = Instant::now() + Duration::from_secs(2);
    while alive(resident) {
        assert!(Instant::now() < deadline, "the resident child outlived its helper");
        std::thread::sleep(Duration::from_millis(20));
    }
}

/// M-813 shim 8: a server still starting answers ready=false. That is an
/// ordinary drop: one respawn, then a spare. Never `Disabled`.
#[cfg(unix)]
#[test]
fn a_failed_handshake_respawns_once_and_never_disables() {
    let shim = LocalShim::new("handshake");
    shim.set("ready_fails", "1");
    let mut serve = Serve::spawn(shim.command());
    assert_eq!(connection(&serve.exchange(local_open())), served("oneshot", Some("first_open")));
    shim.wait_resident(1);
    assert_eq!(connection(&serve.exchange(local_open())), served("oneshot", Some("handshake")));
    shim.wait_resident(2);
    assert_eq!(connection(&serve.exchange(local_open())), served("spare", None));
    shim.wait_resident(3);
    assert_eq!(connection(&serve.exchange(local_open())), served("spare", None));
    shim.wait_resident(4);
    shim.settle();
    assert_eq!((shim.spawned("oneshot").len(), shim.spawned("resident").len()), (2, 4));
    serve.close();
}

/// M-813 shim 9: only the capability marker disables the connection.
#[cfg(unix)]
#[test]
fn a_cli_without_line_streaming_disables_the_connection() {
    let shim = LocalShim::new("legacy");
    shim.set("oneshot", "");
    let mut serve = Serve::spawn(shim.command());
    for index in 0..5 {
        let open = serve.exchange(local_open());
        assert_eq!(open["rows"][0]["id"], "session:local");
        assert_eq!(connection(&open), served("oneshot", Some(if index == 0 { "first_open" } else { "disabled" })));
        if index == 0 {
            shim.wait_resident(1);
        }
    }
    shim.settle();
    assert_eq!((shim.spawned("oneshot").len(), shim.spawned("resident").len()), (5, 1));
    serve.close();
}

/// M-813 shim 10: the kill switch starts no resident child at all.
#[cfg(unix)]
#[test]
fn the_kill_switch_keeps_every_collection_oneshot() {
    let shim = LocalShim::new("off");
    let mut command = shim.command();
    command.env("INTERDIMUX_LOCAL_CONNECTION", "off");
    let mut serve = Serve::spawn(command);
    for _ in 0..3 {
        assert_eq!(connection(&serve.exchange(local_open())), served("oneshot", Some("off")));
    }
    assert_eq!(connection(&serve.exchange(json!({"type":"refresh"}))), served("oneshot", Some("off")));
    shim.settle();
    assert_eq!((shim.spawned("oneshot").len(), shim.spawned("resident").len()), (4, 0));
    serve.close();
}

/// M-813 shim 11: three failed handshakes in a row stop spawning for the
/// backoff window (60 s), so a permanent cause adds no process per open.
#[cfg(unix)]
#[test]
fn repeated_handshake_failures_back_off() {
    let shim = LocalShim::new("backoff");
    shim.set("ready_fails", "10");
    let mut serve = Serve::spawn(shim.command());
    for count in 1..=3 {
        serve.exchange(local_open());
        shim.wait_resident(count);
    }
    for _ in 0..2 {
        let open = serve.exchange(local_open());
        assert_eq!(connection(&open).0, "oneshot");
    }
    shim.settle();
    assert_eq!((shim.spawned("oneshot").len(), shim.spawned("resident").len()), (5, 3));
    serve.close();
}

/// M-813: a child that is ready but fails every first collection (here an
/// in-band script error) is a permanent cause like a failed handshake: three
/// such children, then the backoff, not one more `rex` on every open.
#[cfg(unix)]
#[test]
fn a_child_that_fails_every_collection_backs_off() {
    let shim = LocalShim::new("fail-backoff");
    let mut serve = Serve::spawn(shim.command());
    assert_eq!(connection(&serve.exchange(local_open())), served("oneshot", Some("first_open")));
    shim.wait_resident(1);
    shim.set("mode", "error");
    let mut fallbacks = Vec::new();
    for _ in 0..6 {
        let open = serve.exchange(local_open());
        assert_eq!(open["rows"][0]["id"], "session:local");
        fallbacks.push(connection(&open));
    }
    let script = served("oneshot", Some("script"));
    let backoff = served("oneshot", Some("backoff"));
    assert_eq!(fallbacks, [script.clone(), script.clone(), script, backoff.clone(), backoff.clone(), backoff]);
    shim.settle();
    assert_eq!((shim.spawned("oneshot").len(), shim.spawned("resident").len()), (7, 3));
    serve.close();
}

/// M-813: a served collection ends a run of failures, so failures spread
/// over a helper's life (one per server restart, say) never add up to a
/// backoff. Every collection is on a fresh spare, so each failure counts.
#[cfg(unix)]
#[test]
fn a_served_collection_resets_the_spawn_backoff() {
    let shim = LocalShim::new("backoff-reset");
    let mut serve = Serve::spawn(shim.command());
    assert_eq!(connection(&serve.exchange(local_open())), served("oneshot", Some("first_open")));
    shim.wait_resident(1);
    // Two spares in a row die on their collection.
    shim.set("mode", "eof");
    for count in 2..=3 {
        assert_eq!(connection(&serve.exchange(local_open())), served("oneshot", Some("eof")));
        shim.wait_resident(count);
    }
    // This spare's collection resets the count.
    shim.set("mode", "ok");
    assert_eq!(connection(&serve.exchange(local_open())), served("spare", None));
    shim.wait_resident(4);
    // Two more failures. Without the reset the first would be the third in
    // a row, and the second open would find no child (`backoff`).
    shim.set("mode", "eof");
    for count in 5..=6 {
        assert_eq!(connection(&serve.exchange(local_open())), served("oneshot", Some("eof")));
        shim.wait_resident(count);
    }
    shim.set("mode", "ok");
    assert_eq!(connection(&serve.exchange(local_open())), served("spare", None));
    serve.close();
}

/// M-813: the warm-spare rule needs no idle timer. A used child is gone as
/// soon as its reply is out, the spare that replaces it is kept however
/// long it idles (it holds no subscription), and the next open is warm.
#[cfg(unix)]
#[test]
fn a_used_child_is_replaced_at_once_and_an_idle_spare_is_kept() {
    use std::time::Duration;
    let shim = LocalShim::new("spare-kept");
    let mut serve = Serve::spawn(shim.command());
    serve.exchange(local_open());
    let used = shim.wait_resident(1);
    assert_eq!(connection(&serve.exchange(local_open())), served("spare", None));
    // Reaped by the after-reply step, not left as a zombie. That step runs
    // before the helper reads its next request, so once a query has been
    // answered the used child must be gone: well inside the janitor's 1 s
    // grace, which therefore cannot be what reaped it.
    let started = std::time::Instant::now();
    assert_eq!(serve.exchange(json!({"type":"query","query":""}))["type"], "results");
    assert!(!alive(used), "the used child survived its reply");
    assert!(started.elapsed() < Duration::from_millis(500), "{:?}", started.elapsed());
    let spare = shim.wait_resident(2);
    // Past the janitor's grace for a used child, twice over.
    std::thread::sleep(Duration::from_millis(2500));
    assert_eq!(shim.spawned("resident").len(), 2, "an idle spare was replaced: {:?}", shim.lines("spawns"));
    assert!(alive(spare));
    let open = serve.exchange(local_open());
    assert_eq!(connection(&open), served("spare", None));
    assert_eq!(open["open_timing_ms"]["connection_uses"], 1);
    assert!(open["open_timing_ms"]["connection_age_s"].as_f64().unwrap() >= 2.5);
    assert_eq!(shim.spawned("oneshot").len(), 1);
    serve.close();
}

/// M-813 lifetime policy. Debug builds read INTERDIMUX_LOCAL_POLICY; release
/// ignores it, so these skip themselves under --release. CI runs them in a
/// debug build (`--test mac_picker local_policy`, docs/CI.md).
#[cfg(unix)]
mod local_policy {
    use super::*;
    use std::thread::sleep;
    use std::time::{Duration, Instant};

    fn policy_serve(shim: &LocalShim, policy: &str) -> Option<Serve> {
        if !cfg!(debug_assertions) {
            eprintln!("skipped: a release imux ignores INTERDIMUX_LOCAL_POLICY");
            return None;
        }
        let mut command = shim.command();
        command.env("INTERDIMUX_LOCAL_POLICY", policy);
        Some(Serve::spawn(command))
    }

    fn wait_dead(pid: u32, what: &str) {
        let deadline = Instant::now() + Duration::from_secs(2);
        while alive(pid) {
            assert!(Instant::now() < deadline, "{what}");
            sleep(Duration::from_millis(20));
        }
    }

    /// The lazy check alone (no janitor) retires a child older than `max_age`.
    #[test]
    fn an_old_child_is_retired_by_the_lazy_check() {
        let shim = LocalShim::new("max-age");
        let Some(mut serve) = policy_serve(&shim, "max_age_ms=200,janitor=off") else { return };
        serve.exchange(local_open());
        let old = shim.wait_resident(1);
        sleep(Duration::from_millis(300));
        assert_eq!(connection(&serve.exchange(local_open())), served("oneshot", Some("expired")));
        assert!(!alive(old));
        assert_ne!(shim.wait_resident(2), old);
        assert_eq!(shim.spawned("oneshot").len(), 2);
        serve.close();
    }

    /// On an exit-on-empty server, the spare that replaces a used child
    /// lingers no longer than any other child, and nothing replaces it.
    #[test]
    fn an_exit_on_empty_server_keeps_no_spare_after_an_open() {
        let shim = LocalShim::new("exit-empty-open");
        shim.set("exit_empty", "");
        let Some(mut serve) = policy_serve(&shim, "linger_ms=1500") else { return };
        serve.exchange(local_open());
        shim.wait_resident(1);
        assert_eq!(connection(&serve.exchange(local_open())), served("spare", None));
        let spare = shim.wait_resident(2);
        let deadline = Instant::now() + Duration::from_secs(5);
        while alive(spare) {
            assert!(Instant::now() < deadline, "the spare kept an exit-on-empty server alive");
            sleep(Duration::from_millis(20));
        }
        shim.settle();
        assert_eq!(shim.spawned("resident").len(), 2, "a spare replaced the lingering one");
        assert_eq!(connection(&serve.exchange(local_open())), served("oneshot", Some("expired")));
        serve.close();
    }

    /// A server that exits when empty keeps no idle child and no spare.
    #[test]
    fn an_exit_on_empty_server_keeps_no_idle_child() {
        let shim = LocalShim::new("exit-empty");
        shim.set("exit_empty", "");
        let Some(mut serve) = policy_serve(&shim, "linger_ms=200") else { return };
        serve.exchange(local_open());
        let child = shim.wait_resident(1);
        let deadline = Instant::now() + Duration::from_secs(3);
        while alive(child) {
            assert!(Instant::now() < deadline, "the idle child kept the server alive");
            sleep(Duration::from_millis(20));
        }
        shim.settle();
        assert_eq!(shim.spawned("resident").len(), 1, "a spare appeared for an exit-on-empty server");
        assert_eq!(connection(&serve.exchange(local_open())), served("oneshot", Some("expired")));
        shim.wait_resident(2);
        shim.settle();
        assert_eq!(shim.spawned("resident").len(), 2);
        serve.close();
    }

    /// The lazy check alone (no janitor) drops a child of an exit-on-empty
    /// server once it has been idle past `linger`. With no janitor only an
    /// exchange reads a handshake, so the child must outlive one collection
    /// (`max_uses=2`, a debug-only setting) to have reported exit_empty.
    #[test]
    fn an_exit_on_empty_child_is_dropped_by_the_lazy_check() {
        let shim = LocalShim::new("lazy-linger");
        shim.set("exit_empty", "");
        let Some(mut serve) = policy_serve(&shim, "linger_ms=200,janitor=off,max_uses=2") else { return };
        serve.exchange(local_open());
        let child = shim.wait_resident(1);
        // This exchange reads the handshake, which reports exit_empty.
        assert_eq!(connection(&serve.exchange(local_open())), served("spare", None));
        sleep(Duration::from_millis(300));
        assert!(alive(child), "no janitor runs here");
        assert_eq!(connection(&serve.exchange(local_open())), served("oneshot", Some("expired")));
        wait_dead(child, "the lingering child survived the lazy check");
        assert_ne!(shim.wait_resident(2), child);
        serve.close();
    }
}

#[cfg(unix)]
#[test]
fn native_dashboard_health_and_jobs_work_without_a_live_open() {
    let shim = LocalShim::new("dashboard-offline");
    // macOS serializes checks on newly written executables. Verify the
    // fixture before the two-second Health deadline starts, so other tests
    // launching their own temporary shims cannot exhaust it.
    assert!(shim.command_for(&shim.root.join("rex"))
        .arg("--version")
        .stdout(Stdio::null())
        .status()
        .unwrap()
        .success());
    let mut command = shim.command();
    command
        .env("INTERDIMUX_RAW", "invalid")
        .env("INTERDIMUX_LOCAL_CONNECTION", "off");
    let mut serve = Serve::spawn(command);
    let jobs = json!({"type":"dashboard_action","operation":"jobs"});
    let health = json!({"type":"dashboard_action","operation":"health",
        "context":{"client_id":"client:mac","session_id":"session:local"}});
    assert_eq!(serve.exchange(jobs.clone())["jobs"], json!([]));
    assert!(shim.lines("spawns").is_empty());
    let response = serve.exchange(health.clone());
    assert_eq!(response["type"], "action_done");
    assert_eq!(response["operation"], "health");
    assert_eq!(response["close_picker"], false);
    assert_eq!(response["checks"][0]["status"], "ok", "{response}");
    assert_eq!(response["checks"][1]["status"], "ok", "{response}");
    assert_eq!(response["checks"][2]["status"], "ok", "{response}");
    assert!(response["checks"]
        .as_array()
        .unwrap()
        .iter()
        .any(|check| check["status"] == "error"
            && check["detail"].as_str().unwrap().contains("INTERDIMUX_RAW")));
    shim.set("no_app", "");
    assert_eq!(serve.raw(local_open())["type"], "error");
    assert_eq!(
        serve.exchange(health.clone())["checks"][1]["status"],
        "warning"
    );
    shim.set("mode", "eof");
    let offline = serve.exchange(health);
    assert_eq!(offline["checks"][0]["status"], "error");
    assert_eq!(offline["checks"][0]["detail"], "Rex disconnected");
    assert!(offline["checks"].as_array().unwrap().len() >= 4);
    assert_eq!(serve.exchange(jobs)["jobs"], json!([]));
    assert_eq!(shim.spawned("health").len(), 3);
    assert_eq!(shim.spawned("oneshot").len(), 1);
    assert!(shim.spawned("other").is_empty());
    assert!(shim.lines("actions").is_empty());
    serve.close();
}

#[cfg(unix)]
#[test]
fn native_dashboard_schedule_pins_the_pane_and_cancels_only_confirmed_jobs() {
    let shim = LocalShim::new("dashboard-jobs");
    shim.set("job_tab", "");
    let mut command = shim.command();
    command.env("INTERDIMUX_LOCAL_CONNECTION", "off");
    let mut serve = Serve::spawn(command);
    let jobs = json!({"type":"dashboard_action","operation":"jobs"});
    let mut schedule = json!({"type":"dashboard_action","operation":"schedule",
        "target_id":"window:job","pane_id":"block:job","value":"echo $literal","when":"5m"});
    assert_eq!(serve.raw(schedule.clone())["type"], "error");
    serve.exchange(local_open());
    let targets =
        serve.exchange(json!({"type":"query","query":"Build","action_filter":"schedule"}));
    assert_eq!(targets["matched"], 1, "{targets}");
    assert_eq!(targets["preferred_id"], "window:job");
    assert_eq!(targets["rows"][1]["pane_id"], "block:job");
    for (field, invalid) in [
        ("target_id", "session:local"),
        ("target_id", "stale"),
        ("value", ""),
        ("when", "a while"),
        ("pane_id", "block:replaced"),
    ] {
        let mut bad = schedule.clone();
        bad[field] = json!(invalid);
        assert_eq!(serve.raw(bad)["type"], "error");
    }
    assert!(shim.lines("job-requests").is_empty());
    shim.set("new_host", "");
    assert_eq!(serve.raw(schedule.clone())["type"], "error");
    shim.clear("new_host");
    assert_eq!(serve.exchange(jobs.clone())["jobs"], json!([]));
    let created = serve.exchange(schedule.clone());
    let job = &created["job"];
    assert_eq!(created["close_picker"], false);
    assert_eq!(job["status"], "scheduled");
    assert_eq!(job["command"], "echo $literal");
    assert_eq!(job["backend"], "rex");
    assert!(job.get("descriptor").is_none());
    assert!(job.get("worker_pid").is_none());
    assert_eq!(serve.exchange(jobs.clone())["jobs"], json!([job]));
    let output = json!({"type":"dashboard_action","operation":"job-output","job_id":job["id"]});
    let detail = serve.exchange(output.clone());
    assert_eq!(detail["job"], *job);
    assert_eq!(detail["job_id"], job["id"]);
    assert!(detail["output"].as_str().unwrap().contains("scheduled"));
    let mut cancel = json!({"type":"dashboard_action","operation":"cancel-job","job_id":job["id"]});
    assert_eq!(serve.raw(cancel.clone())["type"], "error");
    assert_eq!(serve.exchange(jobs)["jobs"][0]["status"], "scheduled");
    cancel["confirmed"] = json!(true);
    let cancelled = serve.exchange(cancel.clone());
    assert_eq!(cancelled["job"]["status"], "cancelled");
    assert_eq!(cancelled["jobs"][0]["status"], "cancelled");
    assert_eq!(serve.raw(cancel)["type"], "error");
    let detail = serve.exchange(output);
    assert_eq!(detail["job"]["status"], "cancelled");
    assert!(detail["output"]
        .as_str()
        .unwrap()
        .contains("cancelled before delivery"));

    // A real worker on the private job store delivers a single key to
    // the stub exactly once, with the original session, pane and guard.
    schedule["when"] = json!("1s");
    schedule["value"] = json!("C-c");
    let job = serve.exchange(schedule);
    let output =
        json!({"type":"dashboard_action","operation":"job-output","job_id":job["job"]["id"]});
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(8);
    loop {
        let detail = serve.exchange(output.clone());
        if detail["job"]["status"] == "sent" {
            break;
        }
        assert!(std::time::Instant::now() < deadline, "{detail}");
        std::thread::sleep(std::time::Duration::from_millis(50));
    }
    let sends: Vec<Value> = shim
        .lines("job-requests")
        .iter()
        .map(|line| serde_json::from_str::<Value>(line).unwrap())
        .filter(|request| request["operation"] == "job-send")
        .collect();
    assert_eq!(sends.len(), 1);
    assert_eq!(
        sends[0]["target"],
        json!({"session_id":"session:local","block_id":"block:job"})
    );
    assert_eq!(
        sends[0]["args"],
        json!({"enter":false,"key":"ctrl+c",
        "guard":{"host_id":"local","instance_id":"instance:1"}})
    );
    assert!(shim.spawned("other").is_empty());
    assert!(shim.lines("actions").is_empty());
    serve.close();
}
