//! Read-only checks for the native Health panel. They run only on request,
//! including when the server or app that normally opens the picker is down.
use super::choose_client;
use crate::{dirs, interactive, rex};
use serde_json::{json, Value};
use std::process::Command;
use std::time::Duration;

// No attach, focus change, session creation, or request to the Mac app. The
// CLI may be pointing at a server that has no sessions or connected clients.
const HEALTH: &str = r#"
local status = assert(rex.call("server.status", {}))
local clients, client_error = rex.call("client.list", {kinds = {"app"}})
local list, list_error = rex.call("session.list", {})
local count, origin = 0, false
for _, session in ipairs(list and list.sessions or {}) do
  count = count + 1
  if session.session_id == rex.args.session_id then origin = true end
end
return {
  instance_id = status.instance_id, api_revision = status.api_revision,
  clients = clients, client_error = client_error, list_error = list_error,
  sessions = count, origin = origin
}
"#;

fn check(status: &str, title: &str, detail: &str) -> Value {
    json!({"status":status, "title":title, "detail":detail})
}

fn finding(title: &str, line: &str) -> Value {
    let (level, detail) = line.split_once(' ').unwrap_or(("", line));
    let status = match level.trim_end_matches(':') {
        "OK" => "ok",
        "WARN" => "warning",
        "ERROR" => "error",
        _ => "info",
    };
    check(status, title, detail)
}

fn probe(context: &rex::RexContext, session: &str) -> Result<Value, String> {
    let mut command = rex::script_command_for(rex::resolve_binary()?, context);
    let args = json!({"session_id":session}).to_string();
    command.args(["do", "-e", HEALTH, "--args", &args]);
    let output =
        dirs::bounded_command_output(command, Duration::from_secs(2), 512 * 1024, || false)
            .map_err(|error| format!("Could not reach Rex. {error}"))?;
    if !output.status.success() {
        let detail = String::from_utf8_lossy(&output.stderr);
        return Err(detail
            .lines()
            .find(|line| !line.is_empty())
            .unwrap_or("Open Rex and refresh this report.")
            .into());
    }
    let report: Value = serde_json::from_slice(&output.stdout)
        .map_err(|_| "Rex returned an unreadable status report.")?;
    if !report["instance_id"]
        .as_str()
        .is_some_and(|id| !id.is_empty())
    {
        return Err("Rex could not confirm the server instance.".into());
    }
    Ok(report)
}

fn server_checks(context: &rex::RexContext, supplied: &Value) -> Vec<Value> {
    let session = if supplied["origin_server"]
        .as_str()
        .is_some_and(|id| !id.is_empty())
    {
        ""
    } else {
        supplied["session_id"]
            .as_str()
            .unwrap_or(&context.session_id)
    };
    let mut report = match probe(context, session) {
        Ok(report) => report,
        Err(message) => return vec![check("error", "Rex server", &message)],
    };
    let detail = match report["api_revision"].as_u64() {
        Some(revision) => format!("Connected · API revision {revision}"),
        None => "Connected".to_owned(),
    };
    let mut checks = vec![check("ok", "Rex server", &detail)];
    let client = supplied["client_id"].as_str().unwrap_or(&context.client_id);
    // Rex's empty Lua table may serialize as {} instead of [].
    if report["clients"]["clients"]
        .as_object()
        .is_some_and(|map| map.is_empty())
    {
        report["clients"]["clients"] = json!([]);
    }
    checks.push(match choose_client(&report["clients"], client) {
        Ok(_) => check("ok", "Mac app", "Connected to the local Rex server"),
        Err(error) => check(
            "warning",
            "Mac app",
            report["client_error"].as_str().unwrap_or(&error),
        ),
    });
    let count = report["sessions"].as_u64().unwrap_or_default();
    checks.push(if let Some(error) = report["list_error"].as_str() {
        check("warning", "Workspace", error)
    } else if !session.is_empty() && report["origin"] != true {
        check(
            "warning",
            "Workspace",
            "The original session is no longer available.",
        )
    } else {
        let suffix = if count == 1 { "" } else { "s" };
        check("ok", "Workspace", &format!("{count} local session{suffix}"))
    });
    checks
}

fn terminal_picker() -> Value {
    let fzf = std::env::var("INTERDIMUX_FZF_BIN").unwrap_or_else(|_| "fzf".into());
    let mut command = Command::new(fzf);
    command.arg("--version");
    let output = dirs::bounded_command_output(command, Duration::from_millis(500), 8192, || false);
    let title = "Terminal picker";
    match output {
        Ok(output) if output.status.success() => {
            let version = String::from_utf8_lossy(&output.stdout);
            if interactive::supported_fzf(&version) {
                check("ok", title, &format!("fzf {}", version.trim()))
            } else {
                check(
                    "warning",
                    title,
                    "The terminal picker needs fzf 0.74 or newer.",
                )
            }
        }
        _ => check(
            "info",
            title,
            "fzf unavailable to this app. Native search works independently.",
        ),
    }
}

pub(super) fn checks(context: &rex::RexContext, supplied: &Value) -> Vec<Value> {
    let mut checks = server_checks(context, supplied);
    checks.push(match interactive::check_temporary_files() {
        Ok(()) => check("ok", "Temporary files", "Created and removed a test file"),
        Err(error) => check("error", "Temporary files", &error.to_string()),
    });
    let issues = interactive::configuration_issues();
    if issues.is_empty() {
        checks.push(check(
            "ok",
            "Picker settings",
            "No configuration issues found",
        ));
    }
    checks.extend(issues.iter().map(|line| finding("Picker settings", line)));
    checks.extend(
        crate::diagnostics::report()
            .iter()
            .map(|line| finding("Error history", line)),
    );
    checks.push(terminal_picker());
    checks
}
