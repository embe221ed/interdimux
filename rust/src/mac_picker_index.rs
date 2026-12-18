//! Local search columns survive remote publications. Physical row indices for
//! local sessions and projects stay stable until the next local refresh.
use super::{collapse_single_panes, Candidate, Hierarchy, Picker, SESSION_NAME_BONUS};
use nucleo::pattern::AtomKind;
use nucleo::{Config, Matcher, Nucleo};
use std::cmp::Reverse;
use std::collections::{BTreeSet, HashMap, HashSet};
use std::sync::Arc;

/// Bound the two independent search pools even on high-core-count Macs.
/// The local index also searches the potentially much larger project inventory.
pub(super) fn matcher(limit: usize) -> Nucleo<usize> {
    let workers = std::thread::available_parallelism().map_or(1, |n| n.get().min(limit));
    Nucleo::new(Config::DEFAULT, Arc::new(|| {}), Some(workers), 4)
}

#[derive(Default)]
struct RowSet {
    rows: Vec<Candidate>,
    ids: HashMap<String, usize>,
    tree: Hierarchy,
}

impl RowSet {
    fn prepare(mut rows: Vec<Candidate>) -> Result<Self, String> {
        let mut ids = HashMap::with_capacity(rows.len());
        for (index, row) in rows.iter().enumerate() {
            if row.id.is_empty() || ids.insert(row.id.clone(), index).is_some() {
                return Err("Picker records must have distinct, nonempty IDs".into());
            }
        }
        let mut tree = Hierarchy::build(&rows, &ids)?;
        if rows
            .iter()
            .enumerate()
            .any(|(index, row)| row.kind == "window" && tree.children[index].len() == 1)
        {
            rows = collapse_single_panes(rows, &tree);
            ids.clear();
            ids.extend(rows.iter().enumerate().map(|(i, row)| (row.id.clone(), i)));
            tree = Hierarchy::build(&rows, &ids)?;
        }
        for row in &mut rows {
            row.operations = row.available_operations();
        }
        Ok(Self { rows, ids, tree })
    }
}

// A matcher stores only the physical index and these four strings. The caller
// still installs fresh targets, host routes, stale flags and hierarchy even
// when a refresh or a reopen can reuse every completed match.
fn same_columns(old: &[Candidate], new: &[Candidate]) -> bool {
    old.len() == new.len()
        && old.iter().zip(new).all(|(a, b)| {
            a.search == b.search
                && a.name_search == b.name_search
                && a.path == b.path
                && a.command_search == b.command_search
        })
}

fn index_rows(matcher: &mut Nucleo<usize>, rows: &[Candidate], offset: usize) {
    matcher.restart(true);
    let injector = matcher.injector();
    for (index, row) in rows.iter().enumerate() {
        injector.push(offset + index, |_, columns| {
            columns[0] = row.search.as_str().into();
            columns[1] = row.name_search.as_str().into();
            columns[2] = row.path.as_str().into();
            columns[3] = row.command_search.as_str().into();
        });
    }
}

impl Picker {
    /// Validate the new local snapshot and history on every open. When both
    /// equal the previous rows, keep their tree, IDs and matcher columns. The
    /// remote catalog has its own lifecycle and must still be reconciled.
    pub(super) fn replace_open(
        &mut self,
        mut local: Vec<Candidate>,
        remote: Vec<Candidate>,
        recent: Vec<crate::projects::Directory>,
    ) -> Result<(), String> {
        let live = self.local_len - self.directory_count;
        if !recent.is_empty()
            && super::directories::same_recents(&self.rows[live..self.local_len], &recent)
        {
            local = RowSet::prepare(local)?.rows;
            // Switching sessions changes the current markers, not the
            // matching columns. Ignore just those flags on live rows.
            if local.len() == live
                && local.iter().zip(&self.rows).all(|(new, old)| {
                    if new.current == old.current {
                        return new == old;
                    }
                    let mut previous = old.clone();
                    previous.current = new.current;
                    *new == previous
                })
            {
                self.rows[..live].swap_with_slice(&mut local);
                return self.replace_remote_rows(remote);
            }
        }
        let mut projects = super::directories::candidates(recent);
        for row in &mut projects {
            row.main_recent = true;
        }
        local.extend(projects);
        self.replace_parts(local, remote)
    }

    pub(super) fn replace(&mut self, rows: Vec<Candidate>) -> Result<(), String> {
        let (mut local, remote) = if rows.iter().any(|row| row.remote_session.is_some()) {
            rows.into_iter()
                .partition(|row| row.remote_session.is_none())
        } else {
            (rows, Vec::new())
        };
        local.sort_by_key(|row| row.kind == "directory");
        self.replace_parts(local, remote)
    }

    fn replace_parts(
        &mut self,
        local: Vec<Candidate>,
        remote: Vec<Candidate>,
    ) -> Result<(), String> {
        let local = RowSet::prepare(local)?;
        let remote = RowSet::prepare(remote)?;
        if remote.ids.keys().any(|id| local.ids.contains_key(id)) {
            return Err("Picker records must have distinct, nonempty IDs".into());
        }

        if !same_columns(&self.rows[..self.local_len], &local.rows) {
            index_rows(&mut self.matcher, &local.rows, 0);
        }
        self.index_remote_rows(&remote.rows, local.rows.len());
        self.local_len = local.rows.len();
        self.directory_count = local
            .rows
            .iter()
            .rev()
            .take_while(|r| r.kind == "directory")
            .count();
        self.attention_count = local
            .rows
            .iter()
            .filter(|row| row.attention())
            .filter_map(|row| row.pane_id.as_deref())
            .collect::<HashSet<_>>()
            .len();
        self.dashboard = super::dashboard::counts(&local.rows, self.attention_count);
        self.rows = local.rows;
        self.by_id = local.ids;
        self.hierarchy = local.tree;
        self.install_remote_rows(remote);
        Ok(())
    }

    pub(super) fn replace_remote_rows(&mut self, rows: Vec<Candidate>) -> Result<(), String> {
        let remote = RowSet::prepare(rows)?;
        if remote
            .ids
            .keys()
            .any(|id| self.by_id.get(id).is_some_and(|&i| i < self.local_len))
        {
            return Err("Picker records must have distinct, nonempty IDs".into());
        }
        self.index_remote_rows(&remote.rows, self.local_len);
        self.install_remote_rows(remote);
        Ok(())
    }

    fn index_remote_rows(&mut self, remote: &[Candidate], offset: usize) {
        let hosts: BTreeSet<_> = remote
            .iter()
            .filter(|row| row.kind == "session")
            .filter_map(|row| row.remote_session.as_deref())
            .map(|session| session.host.as_str())
            .collect();
        self.remote_hosts = hosts.into_iter().map(str::to_owned).collect();
        // Even unchanged rows move when a local pane or project is added.
        if offset == self.local_len && same_columns(&self.rows[offset..], remote) {
            return;
        }
        if remote.is_empty() {
            self.remote_matcher = None;
        } else {
            let matcher = self.remote_matcher.get_or_insert_with(|| matcher(2));
            matcher.pattern.clone_from(&self.matcher.pattern);
            index_rows(matcher, remote, offset);
        }
    }

    fn install_remote_rows(&mut self, remote: RowSet) {
        let offset = self.local_len;
        if self.rows.len() == offset && remote.rows.is_empty() {
            return;
        }
        for row in self.rows.drain(offset..) {
            self.by_id.remove(&row.id);
        }
        self.rows.extend(remote.rows);
        self.by_id
            .extend(remote.ids.into_iter().map(|(id, i)| (id, offset + i)));

        let tree = &mut self.hierarchy;
        tree.parents.truncate(offset);
        tree.children.truncate(offset);
        tree.parents.extend(
            remote
                .tree
                .parents
                .into_iter()
                .map(|p| p.map(|i| i + offset)),
        );
        tree.children
            .extend(remote.tree.children.into_iter().map(|mut children| {
                for i in &mut children {
                    *i += offset;
                }
                children
            }));
        // The blank picker shows local sessions, remote sessions, then projects.
        // Both traversal vectors end in the same standalone directory roots.
        for (order, new) in [
            (&mut tree.roots, remote.tree.roots),
            (&mut tree.preorder, remote.tree.preorder),
        ] {
            let end = order.len() - self.directory_count;
            let start = order[..end].partition_point(|&index| index < offset);
            order.splice(start..end, new.into_iter().map(|i| offset + i));
        }
    }
}

#[derive(Clone, Copy)]
struct Hit<'a> {
    index: usize,
    columns: &'a [nucleo::Utf32String],
    bonus: bool,
}

// Both lists are already sorted. Find each insertion point from the last one,
// scoring only the candidates needed to bracket it. A single matching host
// among thousands of projects therefore costs logarithmically many scores.
fn merge<T: Copy, K: Ord>(left: Vec<T>, right: Vec<T>, key: &mut impl FnMut(&T) -> K) -> Vec<T> {
    if left.is_empty() {
        return right;
    }
    if right.is_empty() {
        return left;
    }
    let (short, long) = if left.len() < right.len() {
        (left, right)
    } else {
        (right, left)
    };
    let mut rest = long.as_slice();
    let mut merged = Vec::with_capacity(short.len() + rest.len());
    let mut short = short.as_slice();
    while !short.is_empty() && !rest.is_empty() {
        let hit = short[0];
        short = &short[1..];
        let needle = key(&hit);
        let mut end = 1;
        while end < rest.len() && key(&rest[end]) < needle {
            end *= 2;
        }
        let bracket = &rest[..rest.len().min(end + 1)];
        let split = bracket.partition_point(|item| key(item) < needle);
        merged.extend_from_slice(&rest[..split]);
        merged.push(hit);
        rest = &rest[split..];
    }
    merged.extend_from_slice(short);
    merged.extend_from_slice(rest);
    merged
}

pub(super) fn rank_matches(
    local: &Nucleo<usize>,
    remote: Option<&Nucleo<usize>>,
    rows: &[Candidate],
    scorer: &mut Matcher,
    prefer_session_names: bool,
    column: usize,
    in_scope: impl Fn(&Candidate) -> bool,
) -> Vec<usize> {
    let local = local.snapshot();
    let remote = remote.map(Nucleo::snapshot);
    let pattern = local.pattern();
    let has_projects = prefer_session_names
        && local
            .matched_items(..)
            .any(|item| rows[*item.data].kind == "directory" && in_scope(&rows[*item.data]));
    if !has_projects && remote.map_or(true, |s| s.matched_item_count() == 0) {
        return local
            .matched_items(..)
            .map(|item| *item.data)
            .filter(|&i| in_scope(&rows[i]))
            .collect();
    }
    let name = has_projects.then(|| {
        let mut name = pattern.column_pattern(column).clone();
        for atom in &mut name.atoms {
            if atom.kind == AtomKind::Fuzzy {
                atom.kind = AtomKind::Substring;
            }
        }
        name
    });

    // Nucleo already sorted each host index. A fixed bonus for contiguous
    // session names preserves order within each of these four runs.
    let mut runs: [[Vec<Hit>; 2]; 2] = Default::default();
    for (host, snapshot) in runs.iter_mut().zip(std::iter::once(local).chain(remote)) {
        for item in snapshot.matched_items(..) {
            let index = *item.data;
            let row = &rows[index];
            if !in_scope(row) {
                continue;
            }
            let bonus = row.kind == "session"
                && name.as_ref().is_some_and(|p| {
                    p.score(item.matcher_columns[1].slice(..), scorer)
                        .is_some_and(|s| s > 0)
                });
            host[usize::from(bonus)].push(Hit {
                index,
                columns: item.matcher_columns,
                bonus,
            });
        }
    }
    let mut key = |hit: &Hit<'_>| {
        let score = pattern.score(hit.columns, scorer).expect("completed match");
        let length: usize = hit.columns.iter().map(|col| col.len()).sum();
        // Original insertion order is local sessions, remote sessions, then projects.
        (
            Reverse(score + if hit.bonus { SESSION_NAME_BONUS } else { 0 }),
            !hit.bonus,
            length,
            rows[hit.index].kind == "directory",
            hit.index,
        )
    };
    let [[local, preferred_local], [remote, preferred_remote]] = runs;
    let ordinary = merge(local, remote, &mut key);
    let preferred = merge(preferred_local, preferred_remote, &mut key);
    merge(ordinary, preferred, &mut key)
        .into_iter()
        .map(|hit| hit.index)
        .collect()
}

#[cfg(test)]
mod tests {
    use super::super::{empty_context, remote};
    use super::{merge, Candidate, Picker};
    use crate::projects::Directory;
    use std::sync::Arc;

    #[test]
    fn reopen_reuses_unchanged_columns_but_reconciles_hosts_and_fresh_local_metadata() {
        let mut picker = Picker::new(None, empty_context());
        let mut local = vec![Candidate {
            id: "s".into(),
            kind: "session".into(),
            search: "original".into(),
            ..Candidate::default()
        }];
        let recent = vec![Directory {
            path: "/projects/example".into(),
            label: "example".into(),
            project: None,
            existing_session: None,
        }];
        let host = vec![Candidate {
            id: "remote:h:s".into(),
            kind: "session".into(),
            remote_session: Some(Arc::new(remote::RemoteSessionInfo {
                host: "host".into(),
                host_id: "h".into(),
                session_id: "s".into(),
                label: "remote".into(),
                tunnel: None,
            })),
            ..Candidate::default()
        }];
        picker
            .replace_open(local.clone(), host, recent.clone())
            .unwrap();
        let original = picker.matcher.injector();
        local[0].current = true;
        picker
            .replace_open(local.clone(), vec![], recent.clone())
            .unwrap();
        assert!(picker.rows[0].current);
        assert!(std::ptr::eq(
            original.get(1).unwrap().data,
            picker.matcher.injector().get(1).unwrap().data
        ));
        assert!(!picker.by_id.contains_key("remote:h:s"));
        assert_eq!(picker.hierarchy.preorder, [0, 1]);

        local[0].search = "renamed".into();
        picker.replace_open(local, vec![], recent).unwrap();
        assert!(!std::ptr::eq(
            original.get(0).unwrap().data,
            picker.matcher.injector().get(0).unwrap().data
        ));
        assert_eq!(picker.rows[0].search, "renamed");
    }

    #[test]
    fn refresh_reuses_search_columns_but_replaces_routes_and_reindexes_new_offsets() {
        let mut picker = Picker::new(None, empty_context());
        picker.opened = true;
        let local = Candidate {
            id: "local".into(),
            kind: "session".into(),
            search: "local".into(),
            ..Candidate::default()
        };
        let mut remote = Candidate {
            id: "remote:h:s".into(),
            kind: "session".into(),
            search: "target".into(),
            remote_session: Some(Arc::new(remote::RemoteSessionInfo {
                host: "builder".into(),
                host_id: "h".into(),
                session_id: "s".into(),
                label: "target".into(),
                tunnel: None,
            })),
            ..Candidate::default()
        };
        picker
            .replace_open(vec![local.clone()], vec![remote.clone()], vec![])
            .unwrap();
        let previous_local = picker.matcher.injector();
        let previous_remote = picker.remote_matcher.as_ref().unwrap().injector();
        let search = serde_json::json!({"id":2,"type":"query","query":"r:target"});
        assert_eq!(picker.request(&search)["preferred_id"], remote.id);

        remote.remote_stale = true;
        Arc::make_mut(remote.remote_session.as_mut().unwrap()).tunnel = Some("/new/socket".into());
        picker.replace(vec![local.clone(), remote.clone()]).unwrap();
        let current_remote = picker.remote_matcher.as_ref().unwrap().injector();
        assert!(std::ptr::eq(
            previous_local.get(0).unwrap().data,
            picker.matcher.injector().get(0).unwrap().data
        ));
        assert!(std::ptr::eq(
            previous_remote.get(0).unwrap().data,
            current_remote.get(0).unwrap().data
        ));
        assert_eq!(picker.request(&search)["rows"][0]["stale"], true);
        assert_eq!(picker.rows[1].remote_session, remote.remote_session);

        let mut second = local.clone();
        second.id = "second".into();
        picker.replace(vec![local, second, remote.clone()]).unwrap();
        let result = picker.request(&search);
        assert_eq!(result["preferred_id"], remote.id);
        assert_eq!(result["total"], 1);
        assert_eq!(picker.by_id[&remote.id], 2);

        remote.command_search = "reconnected".into();
        picker.replace_remote_rows(vec![remote]).unwrap();
        let result = picker.request(&serde_json::json!({
            "id":3,"type":"query","query":"r:reconnected","search_field":"command"
        }));
        assert_eq!(result["preferred_id"], "remote:h:s");
    }

    #[test]
    fn one_remote_hit_among_many_projects_needs_only_logarithmic_rescoring() {
        let projects = (0..24_000).step_by(2).collect();
        let mut scores = 0;
        let merged = merge(projects, vec![19_999], &mut |&n| {
            scores += 1;
            n
        });
        assert!(merged.windows(2).all(|pair| pair[0] < pair[1]));
        assert_eq!(merged[10_000], 19_999);
        assert!(scores < 40, "scored {scores} items for one remote hit");
    }
}
