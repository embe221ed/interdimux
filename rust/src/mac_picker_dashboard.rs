//! Native dashboard totals and its small, explicit backend action surface.
use super::{actions, health, Candidate, Picker};
use crate::jobs;
use crate::model::{Snapshot, Target};
use crate::rex::{self, RexContext};
use serde_json::{json, Value};
use std::collections::HashSet;

pub(super) fn counts(rows: &[Candidate], attention: usize) -> Value {
    let panes = rows
        .iter()
        .filter(|row| row.remote_session.is_none())
        .filter_map(|row| row.pane_id.as_deref())
        .collect::<HashSet<_>>()
        .len();
    json!({
        "sessions":rows.iter().filter(|row| row.kind == "session" && row.remote_session.is_none()).count(),
        "tabs":rows.iter().filter(|row| row.kind == "window" && row.remote_session.is_none()).count(),
        // Combined tab rows still retain the exact underlying pane ID.
        "panes":panes,"attention":attention,
        "projects":rows.iter().filter(|row| row.kind == "directory").count(),
    })
}

fn next_agent(
    context: &RexContext,
    snapshot: &Snapshot,
    activate: impl FnOnce(&Target) -> Result<(), String>,
) -> Result<Value, String> {
    let states = crate::native_agents::states(crate::native_agents::DEFAULT_ATTENTION)?;
    let agents = crate::native_agents::collect(snapshot, &states);
    if let Some(agent) = crate::native_agents::next(&agents, &context.block_id) {
        activate(&agent.target)?;
        return Ok(
            json!({"close_picker":true,"message":"Opened the next agent needing attention"}),
        );
    }
    Ok(json!({"message":"No agent needs attention"}))
}

/// Only fields used for display cross the app boundary. Worker identity,
/// connection details and the guarded delivery payload stay in the job store.
fn job(record: &Value) -> Value {
    json!({
        "id":record["id"], "status":record["status"], "when":record["when"],
        "label":record["label"], "command":record["command"], "error":record["error"],
        "backend":record["descriptor"]["backend"], "created":record["created"],
        "due":record["due"], "finished":record["finished"]
    })
}

fn job_list() -> Result<Value, String> {
    let mut list = Vec::new();
    let mut bytes = 0;
    for record in jobs::list()? {
        let row = job(&record);
        bytes += row.to_string().len() + 1;
        // Leave space for the envelope and optional cancelled job within
        // AppKit's 8 MiB line limit. Never let a large history break the pipe.
        if bytes > 7 * 1024 * 1024 {
            return Err(
                "The job history is too large to display. Review it with imux jobs list.".into(),
            );
        }
        list.push(row);
    }
    Ok(Value::Array(list))
}

fn job_id(request: &Value) -> Result<&str, String> {
    request["job_id"]
        .as_str()
        .ok_or_else(|| "Choose a scheduled command.".into())
}

fn schedule(picker: &Picker, context: &RexContext, request: &Value) -> Result<Value, String> {
    let selected = picker
        .action_selection(request.get("target_id"))?
        .ok_or("Choose a local terminal pane.")?;
    let target = actions::pane_target(&selected)?;
    let Target::Rex {
        session_id,
        block_id: Some(block_id),
        ..
    } = target
    else {
        return Err("Choose one terminal pane to schedule a command.".into());
    };
    // A window ID can survive a change of its sole pane while a form is open.
    if request["pane_id"] != *block_id {
        return Err("The selected pane changed. Choose the destination again.".into());
    }
    let command = actions::value(request, "a command or key", false)?;
    let when = request["when"].as_str().ok_or("Enter a time or delay.")?;
    jobs::resolve_time(when)?;
    // The existing Rex operation verifies the pane still belongs to the
    // selected session and tab, is a live terminal and isn't the picker.
    let descriptor = rex::action(context, "schedule-target", Some(target), &json!({}))?;
    if descriptor["backend"] != "rex"
        || descriptor["target"]["session_id"] != *session_id
        || descriptor["target"]["block_id"] != *block_id
        || !descriptor["guard"]["instance_id"]
            .as_str()
            .is_some_and(|id| !id.is_empty())
        || picker
            .local_host_id
            .as_ref()
            .is_some_and(|host| descriptor["guard"]["host_id"] != *host)
    {
        return Err(
            "Rex could not verify the selected terminal. Refresh and choose it again.".into(),
        );
    }
    let record = jobs::schedule(&descriptor, when, &command)?;
    Ok(json!({"job":job(&record),"message":"Command scheduled"}))
}

pub(super) fn run(picker: &Picker, id: u64, request: &Value) -> Result<Value, String> {
    let operation = request["operation"]
        .as_str()
        .ok_or("Choose a dashboard action")?;
    let mut response = match operation {
        "health" => {
            let context = picker.context.as_ref().unwrap_or(&picker.defaults);
            json!({"checks":health::checks(context, &request["context"]), "message":"Checks complete"})
        }
        "jobs" => json!({"jobs":job_list()?, "message":"Jobs updated"}),
        "job-output" => {
            let id = job_id(request)?;
            let (record, output) = jobs::detail(id)?;
            json!({"job_id":id, "job":job(&record), "output":output, "message":"Job updated"})
        }
        "cancel-job" => {
            let id = job_id(request)?;
            if request["confirmed"] != true {
                return Err("Confirm cancellation before continuing.".into());
            }
            let record = jobs::cancel(id)?;
            let mut answer =
                json!({"job_id":id, "job":job(&record), "message":"Scheduled command cancelled"});
            // A subsequent read failure cannot undo the committed cancellation.
            if let Ok(jobs) = job_list() {
                answer["jobs"] = jobs;
            }
            answer
        }
        "schedule" | "next-agent" => {
            if !picker.opened {
                return Err("Open the picker first".into());
            }
            let context = picker.context.as_ref().ok_or("Open the picker first")?;
            if operation == "schedule" {
                schedule(picker, context, request)?
            } else {
                let snapshot = picker.snapshot.as_ref().ok_or("Refresh the picker first")?;
                next_agent(context, snapshot, |target| rex::activate(context, target))?
            }
        }
        _ => return Err("Unknown dashboard action".into()),
    };
    response["id"] = json!(id);
    response["type"] = json!("action_done");
    response["operation"] = json!(operation);
    response["refresh"] = json!(false);
    if response["close_picker"] != true {
        response["close_picker"] = json!(false);
    }
    Ok(response)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::{Pane, PaneMetadata, ProgramStatus, Session, Window};

    fn fixture() -> (RexContext, Snapshot) {
        let mut context = super::super::empty_context();
        context.client_id = "client:app".into();
        context.session_id = "session:one".into();
        context.window_id = "window:one".into();
        context.block_id = "block:first".into();
        let mut snapshot = Snapshot::default();
        snapshot.sessions.push(Session {
            key: context.session_id.clone(),
            name: "work".into(),
            window_count: "1".into(),
            attached: true,
            last: 0,
            path: String::new(),
            target: Target::Rex {
                session_id: context.session_id.clone(),
                window_id: None,
                block_id: None,
            },
        });
        snapshot.windows.push(Window {
            key: context.window_id.clone(),
            session_key: context.session_id.clone(),
            ordinal: "1".into(),
            name: "terminal".into(),
            active: true,
            cmd: "bash".into(),
            path: String::new(),
            pane_count: 2,
            pid: 0,
            zoomed: false,
            bell: false,
            activity: false,
            target: Target::Rex {
                session_id: context.session_id.clone(),
                window_id: Some(context.window_id.clone()),
                block_id: None,
            },
        });
        for (id, state) in [
            ("block:first", "approve"),
            ("block:second", "input"),
            ("block:idle", "idle"),
        ] {
            snapshot.panes.push(Pane {
                key: id.into(),
                session_key: context.session_id.clone(),
                window_key: context.window_id.clone(),
                ordinal: "1".into(),
                name: "pane".into(),
                active: id == context.block_id,
                cmd: "bash".into(),
                path: String::new(),
                pid: 0,
                agent_id: id.into(),
                title: String::new(),
                opts: String::new(),
                target: Target::Rex {
                    session_id: context.session_id.clone(),
                    window_id: Some(context.window_id.clone()),
                    block_id: Some(id.into()),
                },
            });
            snapshot.pane_metadata.insert(
                id.into(),
                PaneMetadata {
                    program_status: Some(ProgramStatus {
                        state: state.into(),
                        app: "codex".into(),
                        ..ProgramStatus::default()
                    }),
                    ..PaneMetadata::default()
                },
            );
            snapshot.registry.insert(
                id.into(),
                crate::agent::Record {
                    sid: String::new(),
                    word: state.into(),
                    since: 0,
                },
            );
        }
        (context, snapshot)
    }

    #[test]
    fn dashboard_next_agent_uses_shared_attention_order_and_exact_pane() {
        let (context, snapshot) = fixture();
        let mut seen = Vec::new();
        let response = next_agent(&context, &snapshot, |target| {
            seen.push(target.clone());
            Ok(())
        })
        .unwrap();
        assert_eq!(response["close_picker"], true);
        assert_eq!(seen, vec![snapshot.panes[1].target.clone()]);
        let mut context = context;
        context.block_id = "block:second".into();
        next_agent(&context, &snapshot, |target| {
            assert_eq!(target, &snapshot.panes[0].target);
            Ok(())
        })
        .unwrap();
        let response = next_agent(&context, &Snapshot::default(), |_| {
            panic!("empty attention must never switch")
        })
        .unwrap();
        assert_eq!(response["message"], "No agent needs attention");
    }

    #[test]
    fn only_explicit_dashboard_operations_can_dispatch() {
        let picker = Picker::new(None, super::super::empty_context());
        for operation in [
            "interdimux_schedule",
            "client.action",
            "activate",
            "send",
            "close",
            "",
        ] {
            let error = run(&picker, 1, &json!({"operation":operation})).unwrap_err();
            assert!(error.contains("Unknown"), "{error}");
        }
        for operation in ["schedule", "next-agent"] {
            assert!(run(&picker, 1, &json!({"operation":operation}))
                .unwrap_err()
                .contains("Open"));
        }
        for operation in ["job-output", "cancel-job"] {
            assert!(run(
                &picker,
                1,
                &json!({"operation":operation,"job_id":"../bad","confirmed":true})
            )
            .is_err());
        }
        let (context, snapshot) = fixture();
        assert_eq!(
            next_agent(&context, &snapshot, |_| Err("disconnected".into())).unwrap_err(),
            "disconnected"
        );
    }

    #[test]
    fn only_exact_panes_and_combined_tabs_support_scheduling() {
        let (context, snapshot) = fixture();
        let mut picker = Picker::new(None, context);
        picker
            .replace(super::super::snapshot_rows(&snapshot))
            .unwrap();
        let mut request = json!({"type":"query","query":"","action_filter":"schedule","id":1});
        picker.opened = true;
        let result = picker.request(&request);
        assert_eq!(result["matched"], 3, "{result}");
        assert_eq!(result["rows"][0]["context_only"], true);
        assert_eq!(result["rows"][1]["context_only"], true);
        assert_eq!(result["rows"][2]["pane_id"], "block:first");
        assert!(result["rows"][2]["actions"]
            .as_array()
            .unwrap()
            .iter()
            .any(|op| op == "schedule"));
        request = json!({"operation":"schedule","target_id":"window:one","pane_id":"block:first",
                         "value":"echo content", "when":"5m"});
        let error = schedule(&picker, &picker.defaults, &request).unwrap_err();
        assert!(error.contains("one terminal"), "{error}");
        request["target_id"] = json!("block:second");
        let error = schedule(&picker, &picker.defaults, &request).unwrap_err();
        assert!(error.contains("changed"), "{error}");
    }
}
