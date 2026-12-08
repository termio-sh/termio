//! The host's view (`docs/design/20261025-termiod-owns-the-view.md`): which
//! projects exist on this machine, and how its sessions are arranged into
//! groups of panes.
//!
//! The view is the one place that answers "where does this session belong?".
//! Clients draw it and keep only their own viewport, so a session started from
//! a shell on this box lands in the same project row on every screen without
//! any client guessing from its cwd.
//!
//! Every change raises `revision` by one. The `view:host` resource (§C.10)
//! publishes the whole view at that revision, so a client replaces its copy and
//! never merges. Layout is control-plane state: nothing here runs on the byte
//! path.

use crate::resource::Registry;
use anyhow::{anyhow, Result};
use serde::{Deserialize, Serialize};
use std::collections::hash_map::RandomState;
use std::hash::{BuildHasher, Hasher};
use std::path::{Path, PathBuf};
use std::sync::Mutex;

/// The file the view is kept in, inside the durable state directory.
const VIEW_FILE: &str = "view.json";

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct View {
    pub revision: u64,
    #[serde(default)]
    pub projects: Vec<Project>,
    /// Groups that belong to no project: the terminals a client lists apart
    /// from any repository.
    #[serde(default)]
    pub loose: Vec<Group>,
    /// Whether a client has seeded the view with `view_import`. Only the first
    /// import is taken: a later client adopts what the host already has.
    #[serde(default, skip_serializing_if = "is_false")]
    pub seeded: bool,
    /// A fresh id for each seeding. A client that holds project ids from an
    /// earlier seed, before this view was lost and seeded again, knows by it
    /// that those ids say nothing about what was removed.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub seed: Option<String>,
    /// Whether a client has arranged panes here. Until one has, a client may
    /// push the whole arrangement it kept before hosts held arrangements; after,
    /// a client pushes only what it changes, so a second client never undoes
    /// what the first arranged.
    /// Always written, false included: a client reads its absence as a host
    /// from before the flag, which it never seeds.
    #[serde(default)]
    pub arranged: bool,
}

/// A directory registered on this host.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Project {
    pub id: String,
    /// Canonical absolute path. Two spellings of one directory are one project.
    pub path: String,
    pub label: String,
    #[serde(default, skip_serializing_if = "is_false")]
    pub pinned: bool,
    #[serde(default)]
    pub groups: Vec<Group>,
}

/// An arranged set of panes.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Group {
    pub id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    pub root: Node,
    /// The pane that receives typing. Always a pane of this group.
    pub focused: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub zoomed: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Node {
    Split(Split),
    Pane(Pane),
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Split {
    /// The divider's own name, so a client can say which one it moved. Absent
    /// from a view saved before arrangement; such a divider is matched by place.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub id: Option<String>,
    pub direction: Direction,
    /// The share of the split that `before` takes, between 0 and 1.
    pub ratio: f64,
    /// Whether the ratio was set on purpose, by a drag or by a spawn that asked
    /// for a share. A client that evens out a group leaves such a divider alone.
    #[serde(default, skip_serializing_if = "is_false")]
    pub pinned: bool,
    pub before: Box<Node>,
    pub after: Box<Node>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Direction {
    Right,
    Down,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Pane {
    pub id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    #[serde(flatten)]
    pub kind: PaneKind,
}

/// What a pane is. Its state names the thing it shows; what that thing
/// contains is read by the client when it draws, never stored here.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum PaneKind {
    /// A session's terminal. The pane outlives the process when it exits on
    /// its own, so a client can still say why it ended.
    Terminal { session: String },
}

/// Where `create` puts a new session's pane.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct Place {
    /// A project id. Without it, the project whose path holds the cwd.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub project: Option<String>,
    /// A loose group, whatever the cwd. A client that files a session apart
    /// from any project says so, or a shell opened inside a project's folder
    /// would land in that project.
    #[serde(default, skip_serializing_if = "is_false")]
    pub loose: bool,
}

/// A client's own tree, sent once by `view_import` to seed the view. Sessions
/// are named the way the client knows them: by daemon name, or by id.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct Import {
    #[serde(default)]
    pub projects: Vec<ImportProject>,
    #[serde(default)]
    pub loose: Vec<ImportGroup>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ImportProject {
    pub path: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    #[serde(default, skip_serializing_if = "is_false")]
    pub pinned: bool,
    #[serde(default)]
    pub groups: Vec<ImportGroup>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ImportGroup {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    #[serde(default)]
    pub sessions: Vec<String>,
}

fn is_false(value: &bool) -> bool {
    !*value
}

impl Node {
    fn panes<'a>(&'a self, out: &mut Vec<&'a Pane>) {
        match self {
            Node::Pane(pane) => out.push(pane),
            Node::Split(split) => {
                split.before.panes(out);
                split.after.panes(out);
            }
        }
    }

    /// The tree with the pane showing `session` removed, its sibling taking
    /// the split's place. `None` when the removed pane was the whole tree.
    fn without_session(self, session: &str) -> Option<Node> {
        match self {
            Node::Pane(pane) if pane.shows(session) => None,
            Node::Pane(pane) => Some(Node::Pane(pane)),
            Node::Split(split) => {
                let before = split.before.without_session(session);
                let after = split.after.without_session(session);
                match (before, after) {
                    (Some(before), Some(after)) => Some(Node::Split(Split {
                        before: Box::new(before),
                        after: Box::new(after),
                        ..split
                    })),
                    (Some(only), None) | (None, Some(only)) => Some(only),
                    (None, None) => None,
                }
            }
        }
    }
}

impl Pane {
    fn shows(&self, session: &str) -> bool {
        matches!(&self.kind, PaneKind::Terminal { session: shown } if shown == session)
    }
}

impl Project {
    /// Every session a terminal pane in this project shows.
    pub fn sessions(&self) -> Vec<String> {
        self.groups
            .iter()
            .flat_map(|group| group.panes())
            .filter_map(|pane| match &pane.kind {
                PaneKind::Terminal { session } => Some(session.clone()),
            })
            .collect()
    }
}

impl Group {
    pub fn panes(&self) -> Vec<&Pane> {
        let mut out = Vec::new();
        self.root.panes(&mut out);
        out
    }

    /// The group without `session`'s pane, or `None` when that was its last
    /// pane. Focus and zoom move off a removed pane.
    fn without_session(self, session: &str) -> Option<Group> {
        let root = self.root.without_session(session)?;
        let mut group = Group { root, ..self };
        let remaining: Vec<String> = group.panes().iter().map(|pane| pane.id.clone()).collect();
        if !remaining.contains(&group.focused) {
            group.focused = remaining.first().cloned().unwrap_or_default();
        }
        if group
            .zoomed
            .as_ref()
            .is_some_and(|zoomed| !remaining.contains(zoomed))
        {
            group.zoomed = None;
        }
        Some(group)
    }
}

impl View {
    fn groups(&self) -> impl Iterator<Item = &Group> {
        self.projects
            .iter()
            .flat_map(|project| project.groups.iter())
            .chain(self.loose.iter())
    }

    /// Every session a terminal pane shows.
    pub fn sessions(&self) -> Vec<String> {
        self.groups()
            .flat_map(|group| group.panes())
            .filter_map(|pane| match &pane.kind {
                PaneKind::Terminal { session } => Some(session.clone()),
            })
            .collect()
    }

    /// The group that holds the pane `pane`.
    pub fn group_of_mut(&mut self, pane: &str) -> Option<&mut Group> {
        self.projects
            .iter_mut()
            .flat_map(|project| project.groups.iter_mut())
            .chain(self.loose.iter_mut())
            .find(|group| group.panes().iter().any(|shown| shown.id == pane))
    }

    /// The session the terminal pane `pane` shows.
    pub fn session_of(&self, pane: &str) -> Option<String> {
        self.groups()
            .flat_map(|group| group.panes())
            .find(|shown| shown.id == pane)
            .map(|shown| match &shown.kind {
                PaneKind::Terminal { session } => session.clone(),
            })
    }

    fn has_id(&self, id: &str) -> bool {
        self.projects.iter().any(|project| project.id == id)
            || self.groups().any(|group| {
                let mut splits = Vec::new();
                group.root.split_ids(&mut splits);
                group.id == id || group.panes().iter().any(|pane| pane.id == id) || splits.contains(&id)
            })
    }

    /// Every id the view uses, outside the group `except`.
    fn ids_outside(&self, except: &str) -> std::collections::HashSet<String> {
        let mut ids: std::collections::HashSet<String> =
            self.projects.iter().map(|project| project.id.clone()).collect();
        for group in self.groups() {
            ids.insert(group.id.clone());
            if group.id == except {
                continue;
            }
            ids.extend(group.panes().iter().map(|pane| pane.id.clone()));
            let mut splits = Vec::new();
            group.root.split_ids(&mut splits);
            ids.extend(splits.into_iter().map(str::to_string));
        }
        ids
    }

    fn fresh_id(&self, prefix: &str) -> String {
        loop {
            let mut hasher = RandomState::new().build_hasher();
            hasher.write_u64(self.revision);
            let id = format!("{prefix}:{:012x}", hasher.finish() & 0xffff_ffff_ffff);
            if !self.has_id(&id) {
                return id;
            }
        }
    }

    /// Register `path`, which the caller has already canonicalised. Returns the
    /// project's id and whether the view changed: registering a directory that
    /// is already a project returns that project.
    pub fn add_project(&mut self, path: &str, label: Option<&str>) -> (String, bool) {
        if let Some(existing) = self.projects.iter().find(|project| project.path == path) {
            return (existing.id.clone(), false);
        }
        let id = self.fresh_id("project");
        let label = label
            .map(str::to_string)
            .or_else(|| {
                Path::new(path)
                    .file_name()
                    .map(|name| name.to_string_lossy().into_owned())
            })
            .unwrap_or_else(|| path.to_string());
        self.projects.push(Project {
            id: id.clone(),
            path: path.to_string(),
            label,
            pinned: false,
            groups: Vec::new(),
        });
        (id, true)
    }

    /// Remove a project row. Returns the sessions its panes showed, which the
    /// caller ends: removing a project closes its sessions, as Remove Project
    /// does.
    pub fn remove_project(&mut self, id: &str) -> Result<Vec<String>> {
        let index = self
            .projects
            .iter()
            .position(|project| project.id == id)
            .ok_or_else(|| anyhow!("no such project: {id}"))?;
        let project = self.projects.remove(index);
        let view = View {
            projects: vec![project],
            ..View::default()
        };
        Ok(view.sessions())
    }

    /// The project a session in `cwd` belongs to: the deepest registered path
    /// that contains it, by whole path components.
    fn project_for(&self, cwd: &str) -> Option<usize> {
        let cwd = Path::new(cwd);
        self.projects
            .iter()
            .enumerate()
            .filter(|(_, project)| cwd.starts_with(&project.path))
            .max_by_key(|(_, project)| project.path.len())
            .map(|(index, _)| index)
    }

    /// Give `session` a pane in a new group of its own and return the pane's
    /// id. `place.project` picks the project and `place.loose` picks none;
    /// without either, the project whose path holds `cwd`, else no project.
    pub fn place_terminal(&mut self, session: &str, cwd: &str, place: &Place) -> Result<String> {
        let project = match (&place.project, place.loose) {
            (Some(_), true) => return Err(anyhow!("a place names a project or loose, not both")),
            (Some(id), false) => Some(self.project_index(id)?),
            (None, true) => None,
            (None, false) => self.project_for(cwd),
        };
        Ok(self.push_group(project, &[session.to_string()], None).1)
    }

    /// A new group showing `session`, in `project` or loose, with `label`.
    /// Returns the group's id and the pane's.
    pub fn new_group(
        &mut self,
        session: &str,
        project: Option<&str>,
        label: Option<String>,
    ) -> Result<(String, String)> {
        let project = project.map(|id| self.project_index(id)).transpose()?;
        Ok(self.push_group(project, &[session.to_string()], label))
    }

    fn project_index(&self, id: &str) -> Result<usize> {
        self.projects
            .iter()
            .position(|project| project.id == id)
            .ok_or_else(|| anyhow!("no such project: {id}"))
    }

    /// Appends a group whose panes show `sessions`, side by side in equal
    /// shares, and returns its id and its first pane's. `sessions` is never
    /// empty.
    fn push_group(
        &mut self,
        project: Option<usize>,
        sessions: &[String],
        label: Option<String>,
    ) -> (String, String) {
        let mut panes: Vec<String> = Vec::new();
        for _ in sessions {
            loop {
                let id = self.fresh_id("pane");
                if !panes.contains(&id) {
                    panes.push(id);
                    break;
                }
            }
        }
        let mut nodes: Vec<Node> = panes
            .iter()
            .zip(sessions)
            .map(|(id, session)| {
                Node::Pane(Pane {
                    id: id.clone(),
                    label: None,
                    kind: PaneKind::Terminal {
                        session: session.clone(),
                    },
                })
            })
            .collect();
        let first = panes[0].clone();
        let mut root = nodes.pop().expect("a group shows at least one session");
        let mut inside = 1.0;
        while let Some(before) = nodes.pop() {
            inside += 1.0;
            root = Node::Split(Split {
                id: None,
                direction: Direction::Right,
                ratio: 1.0 / inside,
                pinned: false,
                before: Box::new(before),
                after: Box::new(root),
            });
        }
        let group_id = self.fresh_id("group");
        let group = Group {
            id: group_id.clone(),
            label,
            root,
            focused: first.clone(),
            zoomed: None,
        };
        match project {
            Some(index) => self.projects[index].groups.push(group),
            None => self.loose.push(group),
        }
        (group_id, first)
    }

    /// Seed the view from a client's tree. `paths` holds each imported
    /// project's path as this host spells it, in order, and `live` maps every
    /// name and id a live session answers to onto its id. Returns each
    /// imported project's id, in order.
    ///
    /// A merge, never a replacement: a project or a placement already here and
    /// absent from the import stays. Imported projects come first, in the
    /// client's order. A named session moves into its imported group; a name
    /// no live session answers to is skipped, because a pane shows a running
    /// session and the client places that row when it starts it.
    pub fn import(
        &mut self,
        import: &Import,
        paths: &[String],
        live: &std::collections::HashMap<String, String>,
    ) -> Vec<String> {
        let mut ids = Vec::new();
        for (entry, path) in import.projects.iter().zip(paths) {
            let (id, _) = self.add_project(path, entry.label.as_deref());
            if let Ok(index) = self.project_index(&id) {
                if let Some(label) = &entry.label {
                    self.projects[index].label = label.clone();
                }
                self.projects[index].pinned = entry.pinned;
            }
            ids.push(id);
        }
        let mut rest = std::mem::take(&mut self.projects);
        for id in &ids {
            if let Some(index) = rest.iter().position(|project| &project.id == id) {
                self.projects.push(rest.remove(index));
            }
        }
        self.projects.append(&mut rest);

        let mut claimed: Vec<String> = Vec::new();
        let mut targets: Vec<(Option<&String>, &ImportGroup)> = Vec::new();
        for (entry, id) in import.projects.iter().zip(&ids) {
            targets.extend(entry.groups.iter().map(|group| (Some(id), group)));
        }
        targets.extend(import.loose.iter().map(|group| (None, group)));
        for (project, group) in targets {
            let mut sessions = Vec::new();
            for name in &group.sessions {
                if let Some(session) = live.get(name) {
                    if !claimed.contains(session) {
                        claimed.push(session.clone());
                        sessions.push(session.clone());
                    }
                }
            }
            if sessions.is_empty() {
                continue;
            }
            for session in &sessions {
                self.remove_session(session);
            }
            let index = project.and_then(|id| self.project_index(id).ok());
            if project.is_some() && index.is_none() {
                continue;
            }
            self.push_group(index, &sessions, group.label.clone());
        }
        self.seeded = true;
        self.seed = Some(self.fresh_id("seed"));
        ids
    }

    /// Rename or pin a project. Returns whether anything changed.
    pub fn set_project(&mut self, id: &str, label: Option<&str>, pinned: Option<bool>) -> Result<bool> {
        let index = self.project_index(id)?;
        let project = &mut self.projects[index];
        let mut changed = false;
        if let Some(label) = label.filter(|label| *label != project.label) {
            project.label = label.to_string();
            changed = true;
        }
        if let Some(pinned) = pinned.filter(|pinned| *pinned != project.pinned) {
            project.pinned = pinned;
            changed = true;
        }
        Ok(changed)
    }

    /// Move a project to just before `before`, or to the end of the list
    /// without one. The list's order is the sidebar's: a project is added at
    /// the end, and stays where a person drags it. Returns whether the order
    /// changed.
    pub fn move_project(&mut self, id: &str, before: Option<&str>) -> Result<bool> {
        let from = self.project_index(id)?;
        if before == Some(id) {
            return Ok(false);
        }
        if let Some(before) = before {
            self.project_index(before)?;
        }
        let project = self.projects.remove(from);
        let to = match before {
            Some(before) => self
                .projects
                .iter()
                .position(|project| project.id == before)
                .unwrap_or(self.projects.len()),
            None => self.projects.len(),
        };
        self.projects.insert(to, project);
        Ok(to != from)
    }

    /// Point the pane that shows the ended session `old` at `new`, when that
    /// pane sits where `place` asks, or without a place, where `cwd` would
    /// put the session. Returns the pane. A name reopened after
    /// its session ended keeps its pane, so each relaunch or reboot does not
    /// leave one more ended pane behind.
    pub fn reuse_pane(&mut self, old: &str, new: &str, place: &Place, cwd: &str) -> Option<String> {
        let by_cwd = self.project_for(cwd).map(|index| self.projects[index].id.clone());
        let mut found: Option<(Option<String>, String)> = None;
        for project in &self.projects {
            for group in &project.groups {
                if let Some(pane) = group.panes().into_iter().find(|pane| pane.shows(old)) {
                    found = Some((Some(project.id.clone()), pane.id.clone()));
                }
            }
        }
        for group in &self.loose {
            if let Some(pane) = group.panes().into_iter().find(|pane| pane.shows(old)) {
                found = Some((None, pane.id.clone()));
            }
        }
        let (project, pane) = found?;
        let fits = match (&place.project, place.loose) {
            (Some(wanted), _) => project.as_ref() == Some(wanted),
            (None, true) => project.is_none(),
            (None, false) => project == by_cwd,
        };
        if !fits {
            return None;
        }
        fn repoint(node: &mut Node, pane: &str, new: &str) {
            match node {
                Node::Pane(shown) if shown.id == pane => {
                    shown.kind = PaneKind::Terminal {
                        session: new.to_string(),
                    };
                }
                Node::Pane(_) => {}
                Node::Split(split) => {
                    repoint(&mut split.before, pane, new);
                    repoint(&mut split.after, pane, new);
                }
            }
        }
        let group = self.group_of_mut(&pane)?;
        repoint(&mut group.root, &pane, new);
        Some(pane)
    }

    /// Remove the pane that shows `session`. Returns whether there was one.
    pub fn remove_session(&mut self, session: &str) -> bool {
        if !self.sessions().iter().any(|shown| shown == session) {
            return false;
        }
        for project in &mut self.projects {
            project.groups = std::mem::take(&mut project.groups)
                .into_iter()
                .filter_map(|group| group.without_session(session))
                .collect();
        }
        self.loose = std::mem::take(&mut self.loose)
            .into_iter()
            .filter_map(|group| group.without_session(session))
            .collect();
        true
    }

    /// Give every live session that has no pane a group of its own. This is
    /// how sessions that predate the view, or that crossed a handoff from a
    /// daemon without one, enter it. Each live session is `(id, cwd)`.
    pub fn place_unplaced(&mut self, live: &[(String, String)]) -> bool {
        let shown = self.sessions();
        let mut changed = false;
        for (session, cwd) in live {
            if shown.contains(session) {
                continue;
            }
            // Cannot fail: no project is named.
            if self.place_terminal(session, cwd, &Place::default()).is_ok() {
                changed = true;
            }
        }
        changed
    }
}

/// Where `pane_move` puts a pane.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "to", rename_all = "snake_case")]
pub enum MoveTarget {
    /// Beside the pane `anchor`, which may sit in another group: Group with, or
    /// a drop on a pane's edge.
    Beside {
        anchor: String,
        direction: Direction,
        /// The moved pane goes first: left of, or above, `anchor`.
        #[serde(default, skip_serializing_if = "is_false")]
        before: bool,
    },
    /// A group of its own, in the project its group was in: Ungroup.
    NewGroup,
}

/// A client's arrangement of a group's panes, for `group_arrange`: the shape
/// only, each pane named by its id. What each pane is stays the host's.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Arrangement {
    Pane(String),
    Split(ArrangedSplit),
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ArrangedSplit {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub id: Option<String>,
    pub direction: Direction,
    pub ratio: f64,
    #[serde(default, skip_serializing_if = "is_false")]
    pub pinned: bool,
    pub before: Box<Arrangement>,
    pub after: Box<Arrangement>,
}

/// What `group_arrange` takes: a tree of pane ids, or the view's own nodes
/// with each pane spelled out, as the first hosts with `arrange` read it. A
/// pane's kind and session are ignored either way.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(untagged)]
pub enum ArrangementInput {
    Ids(Arrangement),
    Nodes(Node),
}

impl ArrangementInput {
    pub fn into_arrangement(self) -> Arrangement {
        fn from_node(node: Node) -> Arrangement {
            match node {
                Node::Pane(pane) => Arrangement::Pane(pane.id),
                Node::Split(split) => Arrangement::Split(ArrangedSplit {
                    id: split.id,
                    direction: split.direction,
                    ratio: split.ratio,
                    pinned: split.pinned,
                    before: Box::new(from_node(*split.before)),
                    after: Box::new(from_node(*split.after)),
                }),
            }
        }
        match self {
            ArrangementInput::Ids(arrangement) => arrangement,
            ArrangementInput::Nodes(node) => from_node(node),
        }
    }
}

impl Arrangement {
    fn depth(&self) -> usize {
        match self {
            Arrangement::Pane(_) => 1,
            Arrangement::Split(split) => 1 + split.before.depth().max(split.after.depth()),
        }
    }

    /// The tree with the host's own record of each pane. Fails on a pane the
    /// group does not hold, a pane named twice, or a share that leaves a side
    /// nothing.
    fn build(self, held: &mut std::collections::HashMap<String, Pane>) -> Result<Node> {
        match self {
            Arrangement::Pane(id) => held
                .remove(&id)
                .map(Node::Pane)
                .ok_or_else(|| anyhow!("the group has no pane {id} to place, or it is named twice")),
            Arrangement::Split(split) => {
                // Only a share that leaves one side nothing is refused: the
                // host itself makes thin shares when it lays many panes out.
                if !(split.ratio > 0.0 && split.ratio < 1.0) {
                    return Err(anyhow!("a divider's ratio must be between 0 and 1"));
                }
                Ok(Node::Split(Split {
                    id: split.id,
                    direction: split.direction,
                    ratio: split.ratio,
                    pinned: split.pinned,
                    before: Box::new(split.before.build(held)?),
                    after: Box::new(split.after.build(held)?),
                }))
            }
        }
    }
}

/// The smallest share either side of a divider may hold.
const RATIO_FLOOR: f64 = 0.05;

/// The deepest a group's tree may nest. Far past any screen, and far inside
/// the parser's own recursion limit: a deeper tree would save a view.json the
/// next start could not read back.
const MAX_DEPTH: usize = 32;

impl Node {
    fn depth(&self) -> usize {
        match self {
            Node::Pane(_) => 1,
            Node::Split(split) => 1 + split.before.depth().max(split.after.depth()),
        }
    }

    fn split_ids<'a>(&'a self, out: &mut Vec<&'a str>) {
        if let Node::Split(split) = self {
            if let Some(id) = &split.id {
                out.push(id);
            }
            split.before.split_ids(out);
            split.after.split_ids(out);
        }
    }

    /// Give every divider without an id, or with one already `taken`, a fresh
    /// one from `fresh`, and add each id it keeps to `taken`.
    fn name_splits(&mut self, taken: &mut std::collections::HashSet<String>, fresh: &mut impl FnMut(&std::collections::HashSet<String>) -> String) {
        if let Node::Split(split) = self {
            let keep = split.id.as_ref().is_some_and(|id| !taken.contains(id));
            if !keep {
                split.id = Some(fresh(taken));
            }
            if let Some(id) = &split.id {
                taken.insert(id.clone());
            }
            split.before.name_splits(taken, fresh);
            split.after.name_splits(taken, fresh);
        }
    }

    /// Replace the pane `id` with `build(pane)`. Returns whether it was found.
    fn replace_pane(&mut self, id: &str, build: &mut Option<impl FnOnce(Pane) -> Node>) -> bool {
        match self {
            Node::Pane(pane) if pane.id == id => {
                let Some(build) = build.take() else { return false };
                let taken = std::mem::replace(
                    pane,
                    Pane {
                        id: String::new(),
                        label: None,
                        kind: PaneKind::Terminal {
                            session: String::new(),
                        },
                    },
                );
                *self = build(taken);
                true
            }
            Node::Pane(_) => false,
            Node::Split(split) => {
                split.before.replace_pane(id, build) || split.after.replace_pane(id, build)
            }
        }
    }

    /// The tree without the pane `id`, its sibling taking the split's place,
    /// and the pane taken out. The tree is `None` when the pane was all of it.
    fn take_pane(self, id: &str) -> (Option<Node>, Option<Pane>) {
        match self {
            Node::Pane(pane) if pane.id == id => (None, Some(pane)),
            Node::Pane(pane) => (Some(Node::Pane(pane)), None),
            Node::Split(split) => {
                let (before, from_before) = split.before.take_pane(id);
                let (after, from_after) = split.after.take_pane(id);
                let taken = from_before.or(from_after);
                let node = match (before, after) {
                    (Some(before), Some(after)) => Some(Node::Split(Split {
                        before: Box::new(before),
                        after: Box::new(after),
                        ..split
                    })),
                    (Some(only), None) | (None, Some(only)) => Some(only),
                    (None, None) => None,
                };
                (node, taken)
            }
        }
    }
}

impl Group {
    fn holds(&self, pane: &str) -> bool {
        self.panes().iter().any(|shown| shown.id == pane)
    }

    /// Focus `pane`. Zoom ends when focus moves to another pane, as in Rex.
    fn focus(&mut self, pane: &str) -> bool {
        let zoom_ends = self.zoomed.as_deref().is_some_and(|zoomed| zoomed != pane);
        let changed = self.focused != pane || zoom_ends;
        self.focused = pane.to_string();
        if zoom_ends {
            self.zoomed = None;
        }
        changed
    }
}

impl View {
    fn group_by_id_mut(&mut self, id: &str) -> Option<&mut Group> {
        self.projects
            .iter_mut()
            .flat_map(|project| project.groups.iter_mut())
            .chain(self.loose.iter_mut())
            .find(|group| group.id == id)
    }

    /// The project whose groups hold `pane`: `Some(Some(index))` in a project,
    /// `Some(None)` loose, `None` when no group holds it.
    fn home_of(&self, pane: &str) -> Option<Option<usize>> {
        if let Some(index) = self
            .projects
            .iter()
            .position(|project| project.groups.iter().any(|group| group.holds(pane)))
        {
            return Some(Some(index));
        }
        self.loose.iter().any(|group| group.holds(pane)).then_some(None)
    }

    /// Whether `pane` is in the view and its group may nest one level deeper.
    pub fn can_split(&self, pane: &str) -> Result<()> {
        let group = self
            .groups()
            .find(|group| group.holds(pane))
            .ok_or_else(|| anyhow!("no such pane: {pane}"))?;
        if group.root.depth() >= MAX_DEPTH {
            return Err(anyhow!("the group is split as deep as it may go"));
        }
        Ok(())
    }

    /// Split `pane` and put a new pane of `kind` beside it, taking `ratio` of
    /// the split's room. Focus moves to the new pane. Returns its id.
    pub fn split_pane(
        &mut self,
        pane: &str,
        direction: Direction,
        before: bool,
        ratio: Option<f64>,
        kind: PaneKind,
    ) -> Result<String> {
        let share = ratio.unwrap_or(0.5);
        if !(RATIO_FLOOR..=1.0 - RATIO_FLOOR).contains(&share) {
            return Err(anyhow!("a split's ratio must be between {RATIO_FLOOR} and {}", 1.0 - RATIO_FLOOR));
        }
        self.can_split(pane)?;
        let new_id = self.fresh_id("pane");
        let split_id = self.fresh_id("split");
        let group = self
            .group_of_mut(pane)
            .ok_or_else(|| anyhow!("no such pane: {pane}"))?;
        let new_pane = Node::Pane(Pane {
            id: new_id.clone(),
            label: None,
            kind,
        });
        let mut build = Some(|existing: Pane| {
            let existing = Node::Pane(existing);
            let (first, second, before_share) = if before {
                (new_pane, existing, share)
            } else {
                (existing, new_pane, 1.0 - share)
            };
            Node::Split(Split {
                id: Some(split_id),
                direction,
                ratio: before_share,
                pinned: ratio.is_some(),
                before: Box::new(first),
                after: Box::new(second),
            })
        });
        group.root.replace_pane(pane, &mut build);
        group.focus(&new_id);
        Ok(new_id)
    }

    /// Move `pane` out of its group to `target`. The group it leaves closes
    /// over the gap, and is removed when it had no other pane.
    pub fn move_pane(&mut self, pane: &str, target: &MoveTarget) -> Result<bool> {
        let home = self.home_of(pane).ok_or_else(|| anyhow!("no such pane: {pane}"))?;
        if let MoveTarget::Beside { anchor, .. } = target {
            if anchor == pane {
                return Err(anyhow!("a pane cannot move beside itself"));
            }
            if self.home_of(anchor).is_none() {
                return Err(anyhow!("no such pane: {anchor}"));
            }
        }
        if *target == MoveTarget::NewGroup {
            let alone = self
                .groups()
                .find(|group| group.holds(pane))
                .is_some_and(|group| group.panes().len() == 1);
            if alone {
                return Ok(false);
            }
        }
        // Taken out first: the anchor's group may be the same one.
        let mut taken = None;
        let groups = match home {
            Some(index) => &mut self.projects[index].groups,
            None => &mut self.loose,
        };
        *groups = std::mem::take(groups)
            .into_iter()
            .filter_map(|group| {
                if !group.holds(pane) {
                    return Some(group);
                }
                let (root, moved) = group.root.take_pane(pane);
                taken = moved;
                let mut group = Group { root: root?, ..group };
                let remaining: Vec<String> = group.panes().iter().map(|shown| shown.id.clone()).collect();
                if !remaining.contains(&group.focused) {
                    group.focused = remaining.first().cloned().unwrap_or_default();
                }
                if group.zoomed.as_deref() == Some(pane) {
                    group.zoomed = None;
                }
                Some(group)
            })
            .collect();
        let moved = taken.ok_or_else(|| anyhow!("no such pane: {pane}"))?;
        match target {
            MoveTarget::NewGroup => {
                let group_id = self.fresh_id("group");
                let group = Group {
                    id: group_id,
                    label: None,
                    focused: moved.id.clone(),
                    root: Node::Pane(moved),
                    zoomed: None,
                };
                match home {
                    Some(index) => self.projects[index].groups.push(group),
                    None => self.loose.push(group),
                }
            }
            MoveTarget::Beside {
                anchor,
                direction,
                before,
            } => {
                let split_id = self.fresh_id("split");
                let moved_id = moved.id.clone();
                let group = self
                    .group_of_mut(anchor)
                    .ok_or_else(|| anyhow!("no such pane: {anchor}"))?;
                let moved = Node::Pane(moved);
                let mut build = Some(|existing: Pane| {
                    let existing = Node::Pane(existing);
                    let (first, second) = if *before { (moved, existing) } else { (existing, moved) };
                    Node::Split(Split {
                        id: Some(split_id),
                        direction: *direction,
                        ratio: 0.5,
                        pinned: false,
                        before: Box::new(first),
                        after: Box::new(second),
                    })
                });
                group.root.replace_pane(anchor, &mut build);
                // Measured on the result: taking the pane out may have made
                // the room it now takes. A refusal leaves the view as it was.
                if group.root.depth() > MAX_DEPTH {
                    return Err(anyhow!("the group is split as deep as it may go"));
                }
                group.focus(&moved_id);
            }
        }
        Ok(true)
    }

    /// Focus `pane` in its group.
    pub fn focus_pane(&mut self, pane: &str) -> Result<bool> {
        let group = self
            .group_of_mut(pane)
            .ok_or_else(|| anyhow!("no such pane: {pane}"))?;
        Ok(group.focus(pane))
    }

    /// Zoom `pane` over the rest of its group, or end the group's zoom. A
    /// zoomed pane is the focused one.
    pub fn zoom_pane(&mut self, pane: &str, on: bool) -> Result<bool> {
        let group = self
            .group_of_mut(pane)
            .ok_or_else(|| anyhow!("no such pane: {pane}"))?;
        if on {
            let changed = group.zoomed.as_deref() != Some(pane) || group.focused != pane;
            group.focused = pane.to_string();
            group.zoomed = Some(pane.to_string());
            Ok(changed)
        } else {
            Ok(group.zoomed.take().is_some())
        }
    }

    /// Replace a group's arrangement with `root`, which must hold exactly the
    /// group's panes, each named once. A client moves dividers, swaps panes and
    /// evens out a group this way; what each pane is stays the host's.
    pub fn arrange_group(
        &mut self,
        group: &str,
        arrangement: Arrangement,
        focused: &str,
        zoomed: Option<&str>,
    ) -> Result<bool> {
        if arrangement.depth() > MAX_DEPTH {
            return Err(anyhow!("the arrangement nests deeper than a group may"));
        }
        // A divider keeps the id the client gave it unless that id is in use:
        // elsewhere in the view, or twice in this tree.
        let mut held: std::collections::HashMap<String, Pane> = self
            .groups()
            .find(|shown| shown.id == group)
            .ok_or_else(|| anyhow!("no such group: {group}"))?
            .panes()
            .into_iter()
            .map(|pane| (pane.id.clone(), pane.clone()))
            .collect();
        let mut root = arrangement.build(&mut held)?;
        if let Some(missing) = held.keys().next() {
            return Err(anyhow!("the arrangement leaves out pane {missing}"));
        }
        let mut taken = self.ids_outside(group);
        // This group's own panes and id too: a divider never shares one.
        if let Some(existing) = self.groups().find(|shown| shown.id == group) {
            taken.extend(existing.panes().iter().map(|pane| pane.id.clone()));
        }
        let revision = self.revision;
        let mut counter = 0u64;
        root.name_splits(&mut taken, &mut |taken| loop {
            counter += 1;
            let mut hasher = RandomState::new().build_hasher();
            hasher.write_u64(revision);
            hasher.write_u64(counter);
            let id = format!("split:{:012x}", hasher.finish() & 0xffff_ffff_ffff);
            if !taken.contains(&id) {
                return id;
            }
        });
        let existing = self
            .group_by_id_mut(group)
            .ok_or_else(|| anyhow!("no such group: {group}"))?;
        let ids: Vec<String> = {
            let mut out = Vec::new();
            root.panes(&mut out);
            out.iter().map(|pane| pane.id.clone()).collect()
        };
        if !ids.iter().any(|id| id == focused) {
            return Err(anyhow!("the focused pane {focused} is not in the group"));
        }
        if let Some(zoomed) = zoomed {
            if zoomed != focused {
                return Err(anyhow!("only the focused pane can be zoomed"));
            }
        }
        let changed = existing.root != root
            || existing.focused != focused
            || existing.zoomed.as_deref() != zoomed;
        existing.root = root;
        existing.focused = focused.to_string();
        existing.zoomed = zoomed.map(str::to_string);
        Ok(changed)
    }
}

/// The host's view and the file it is kept in.
///
/// A change is made on a copy and installed only if it succeeds, so a failed
/// mutation leaves the view as it was. The resource is published while the
/// view lock is held: two changes can never reach subscribers out of order.
pub struct ViewStore {
    view: Mutex<View>,
    /// Set while a handoff carries the view. A change after the snapshot
    /// would be lost, and the new image would issue its revision again.
    frozen: std::sync::atomic::AtomicBool,
    file: Option<PathBuf>,
    registry: Registry,
}

impl ViewStore {
    /// Load the view from `dir`, or start an empty one. A file that cannot be
    /// read is moved aside and reported, never silently replaced; one that
    /// cannot even be moved is left alone and this daemon keeps the view in
    /// memory only, which a handoff carries on.
    ///
    /// `carried` is the view a handoff brought across. It is the same view
    /// the old image held, so it keeps its revision and every client cursor
    /// stays exact; it is saved at once, which also catches up a write the
    /// old image failed.
    ///
    /// Without it the revision restarts at no less than the current time in
    /// milliseconds. A client's cursor names a revision, and a restarted daemon
    /// may have lost the file or a write that failed, so counting on from the
    /// file could hand out a revision a client already holds for a different
    /// view. A floor above every revision an earlier run issued makes such a
    /// cursor stale, and a stale cursor is a gap that is served the whole view.
    pub fn open(dir: Option<&Path>, registry: Registry, carried: Option<View>) -> ViewStore {
        let (saved, file) = match dir.map(|dir| dir.join(VIEW_FILE)) {
            Some(file) => match load(&file) {
                Some(view) => (view, Some(file)),
                None => (View::default(), None),
            },
            None => (View::default(), None),
        };
        let view = match carried {
            Some(view) => {
                if let Some(file) = &file {
                    if let Err(error) = crate::tombstone::write_json(file, &view) {
                        eprintln!(
                            "termiod: the view was not saved to {}: {error:#}",
                            file.display()
                        );
                    }
                }
                view
            }
            None => View {
                revision: saved.revision.max(revision_floor()),
                ..saved
            },
        };
        registry.install_view(view.clone());
        ViewStore {
            view: Mutex::new(view),
            frozen: std::sync::atomic::AtomicBool::new(false),
            file,
            registry,
        }
    }

    pub fn snapshot(&self) -> View {
        self.view.lock().unwrap().clone()
    }

    /// The view a handoff carries. Every change after it is refused with
    /// [`Frozen`] until [`ViewStore::thaw`], which an aborted handoff calls.
    pub fn freeze(&self) -> View {
        let guard = self.view.lock().unwrap();
        self.frozen.store(true, std::sync::atomic::Ordering::SeqCst);
        guard.clone()
    }

    pub fn is_frozen(&self) -> bool {
        self.frozen.load(std::sync::atomic::Ordering::SeqCst)
    }

    pub fn thaw(&self) {
        self.frozen
            .store(false, std::sync::atomic::Ordering::SeqCst);
    }

    /// Apply `change` to the view. `change` returns its result and whether it
    /// changed anything; an unchanged view keeps its revision and publishes
    /// nothing. Returns the result and the revision after the call.
    pub fn change<T>(
        &self,
        change: impl FnOnce(&mut View) -> Result<(T, bool)>,
    ) -> Result<(T, u64)> {
        let mut guard = self.view.lock().unwrap();
        if self.frozen.load(std::sync::atomic::Ordering::SeqCst) {
            return Err(Frozen.into());
        }
        let mut next = guard.clone();
        let (result, changed) = change(&mut next)?;
        if !changed {
            return Ok((result, guard.revision));
        }
        next.revision = guard.revision + 1;
        if let Some(file) = &self.file {
            // The view in memory stays authoritative for this daemon's life;
            // a write that fails costs only the next restart's copy.
            if let Err(error) = crate::tombstone::write_json(file, &next) {
                eprintln!(
                    "termiod: the view was not saved to {}: {error:#}",
                    file.display()
                );
                // The next restart may load an older file under this seed. A
                // new seed tells a client that ids it learns from now on may
                // be missing from that file without having been removed.
                if next.seeded {
                    next.seed = Some(next.fresh_id("seed"));
                }
            }
        }
        let revision = next.revision;
        *guard = next.clone();
        self.registry.publish_view(next);
        Ok((result, revision))
    }
}

/// A view change refused because a handoff is carrying the view.
#[derive(Debug)]
pub struct Frozen;

impl std::fmt::Display for Frozen {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("the view is being handed to a new daemon; reconnect and ask again")
    }
}

impl std::error::Error for Frozen {}

fn revision_floor() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|elapsed| elapsed.as_millis() as u64)
        .unwrap_or(0)
}

/// The saved view, an empty one, or `None` when the file must not be written:
/// it holds something that could not be read and could not be moved aside.
fn load(file: &Path) -> Option<View> {
    let problem = match std::fs::read_to_string(file) {
        Ok(text) => match serde_json::from_str(&text) {
            Ok(view) => return Some(view),
            Err(error) => format!("did not parse ({error})"),
        },
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Some(View::default()),
        Err(error) => format!("could not be read ({error})"),
    };
    // Named by the time, so a fault that recurs on every start never moves a
    // later, emptier file over the copy an earlier start set aside.
    let aside = file.with_extension(format!("json.unreadable-{}", revision_floor()));
    match std::fs::rename(file, &aside) {
        Ok(()) => {
            eprintln!(
                "termiod: the view at {} {problem}; moved to {} and starting empty",
                file.display(),
                aside.display()
            );
            Some(View::default())
        }
        Err(error) => {
            eprintln!(
                "termiod: the view at {} {problem} and could not be moved aside ({error}); \
                 this daemon will not save the view",
                file.display()
            );
            None
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn terminal(view: &View, session: &str) -> Option<String> {
        view.groups()
            .flat_map(|group| group.panes())
            .find(|pane| pane.shows(session))
            .map(|pane| pane.id.clone())
    }

    fn pane_ids(group: &Group) -> Vec<String> {
        group.panes().iter().map(|pane| pane.id.clone()).collect()
    }

    fn two_loose(view: &mut View) -> (String, String) {
        let a = view.place_terminal("a", "/tmp", &Place::default()).unwrap();
        let b = view.place_terminal("b", "/tmp", &Place::default()).unwrap();
        (a, b)
    }

    #[test]
    fn move_project_reorders_and_reports_change() {
        let mut view = View::default();
        let (a, _) = view.add_project("/a", None);
        let (b, _) = view.add_project("/b", None);
        let (c, _) = view.add_project("/c", None);
        let order = |view: &View| view.projects.iter().map(|p| p.id.clone()).collect::<Vec<_>>();
        assert!(view.move_project(&c, Some(&a)).unwrap());
        assert_eq!(order(&view), vec![c.clone(), a.clone(), b.clone()]);
        assert!(view.move_project(&c, None).unwrap());
        assert_eq!(order(&view), vec![a.clone(), b.clone(), c.clone()]);
        assert!(!view.move_project(&c, None).unwrap());
        assert!(!view.move_project(&a, Some(&b)).unwrap());
        assert!(!view.move_project(&b, Some(&b)).unwrap());
        assert!(view.move_project(&a, Some(&c)).unwrap());
        assert_eq!(order(&view), vec![b.clone(), a.clone(), c.clone()]);
        assert!(view.move_project("project:missing", None).is_err());
        assert!(view.move_project(&a, Some("project:missing")).is_err());
        assert_eq!(order(&view), vec![b, a, c]);
    }

    #[test]
    fn splitting_a_pane_puts_the_new_pane_beside_it_and_focuses_it() {
        let mut view = View::default();
        let a = view.place_terminal("a", "/tmp", &Place::default()).unwrap();
        let new = view
            .split_pane(&a, Direction::Right, false, None, PaneKind::Terminal { session: "n".into() })
            .unwrap();
        let group = &view.loose[0];
        assert_eq!(pane_ids(group), vec![a.clone(), new.clone()]);
        assert_eq!(group.focused, new);
        let Node::Split(split) = &group.root else { panic!("a split") };
        assert_eq!(split.direction, Direction::Right);
        assert!(split.id.is_some());
        assert!(!split.pinned);

        let first = view
            .split_pane(&a, Direction::Down, true, Some(0.3), PaneKind::Terminal { session: "m".into() })
            .unwrap();
        assert_eq!(pane_ids(&view.loose[0]), vec![first, a, new]);
    }

    #[test]
    fn a_split_ratio_out_of_range_is_refused() {
        let mut view = View::default();
        let a = view.place_terminal("a", "/tmp", &Place::default()).unwrap();
        let kind = PaneKind::Terminal { session: "n".into() };
        assert!(view.split_pane(&a, Direction::Right, false, Some(1.0), kind.clone()).is_err());
        assert!(view.split_pane("pane:missing", Direction::Right, false, None, kind).is_err());
    }

    #[test]
    fn moving_a_pane_beside_another_joins_their_groups() {
        let mut view = View::default();
        let (a, b) = two_loose(&mut view);
        let target = MoveTarget::Beside { anchor: a.clone(), direction: Direction::Right, before: false };
        assert!(view.move_pane(&b, &target).unwrap());
        assert_eq!(view.loose.len(), 1);
        assert_eq!(pane_ids(&view.loose[0]), vec![a, b.clone()]);
        assert_eq!(view.loose[0].focused, b);
    }

    #[test]
    fn ungrouping_gives_the_pane_a_group_in_the_same_project() {
        let mut view = View::default();
        let (project, _) = view.add_project("/work", None);
        let a = view.place_terminal("a", "/work", &Place::default()).unwrap();
        let b = view
            .split_pane(&a, Direction::Right, false, None, PaneKind::Terminal { session: "b".into() })
            .unwrap();
        assert!(view.move_pane(&b, &MoveTarget::NewGroup).unwrap());
        let groups = &view.projects.iter().find(|p| p.id == project).unwrap().groups;
        assert_eq!(groups.len(), 2);
        assert_eq!(pane_ids(&groups[0]), vec![a.clone()]);
        assert_eq!(groups[0].focused, a);
        assert_eq!(pane_ids(&groups[1]), vec![b]);
        // A pane alone in its group is already ungrouped.
        assert!(!view.move_pane(&a, &MoveTarget::NewGroup).unwrap());
    }

    #[test]
    fn a_pane_cannot_move_beside_itself_or_a_missing_pane() {
        let mut view = View::default();
        let (a, _) = two_loose(&mut view);
        let itself = MoveTarget::Beside { anchor: a.clone(), direction: Direction::Down, before: true };
        assert!(view.move_pane(&a, &itself).is_err());
        let missing = MoveTarget::Beside { anchor: "pane:x".into(), direction: Direction::Down, before: true };
        assert!(view.move_pane(&a, &missing).is_err());
        assert_eq!(view.loose.len(), 2);
    }

    #[test]
    fn focusing_another_pane_ends_the_zoom() {
        let mut view = View::default();
        let a = view.place_terminal("a", "/tmp", &Place::default()).unwrap();
        let b = view
            .split_pane(&a, Direction::Right, false, None, PaneKind::Terminal { session: "b".into() })
            .unwrap();
        assert!(view.zoom_pane(&a, true).unwrap());
        assert_eq!(view.loose[0].focused, a);
        assert!(!view.focus_pane(&a).unwrap());
        assert_eq!(view.loose[0].zoomed.as_deref(), Some(a.as_str()));
        assert!(view.focus_pane(&b).unwrap());
        assert_eq!(view.loose[0].zoomed, None);
        assert!(!view.zoom_pane(&b, false).unwrap());
    }

    #[test]
    fn arranging_keeps_the_panes_and_takes_the_new_shape() {
        let mut view = View::default();
        let a = view.place_terminal("a", "/tmp", &Place::default()).unwrap();
        let b = view
            .split_pane(&a, Direction::Right, false, None, PaneKind::Terminal { session: "b".into() })
            .unwrap();
        let group = view.loose[0].id.clone();
        // A client swaps the two and drags the divider.
        let root = Arrangement::Split(ArrangedSplit {
            id: Some("split:mine".into()),
            direction: Direction::Down,
            ratio: 0.7,
            pinned: true,
            before: Box::new(Arrangement::Pane(b.clone())),
            after: Box::new(Arrangement::Pane(a.clone())),
        });
        assert!(view.arrange_group(&group, root, &b, None).unwrap());
        let arranged = &view.loose[0];
        assert_eq!(pane_ids(arranged), vec![b.clone(), a.clone()]);
        assert!(arranged.panes()[0].shows("b"), "the host keeps what each pane is");
        let Node::Split(split) = &arranged.root else { panic!("a split") };
        assert_eq!((split.direction, split.ratio, split.pinned), (Direction::Down, 0.7, true));
    }

    #[test]
    fn a_group_never_nests_deeper_than_a_restart_can_read() {
        let mut view = View::default();
        let a = view.place_terminal("a", "/tmp", &Place::default()).unwrap();
        let mut refused = false;
        for index in 0..64 {
            let kind = PaneKind::Terminal { session: format!("s{index}") };
            if view.split_pane(&a, Direction::Right, false, None, kind).is_err() {
                refused = true;
                break;
            }
        }
        assert!(refused);
        assert!(view.loose[0].root.depth() <= MAX_DEPTH);
        let text = serde_json::to_string(&view).unwrap();
        let back: View = serde_json::from_str(&text).unwrap();
        assert_eq!(back, view);
    }

    #[test]
    fn an_arrangement_cannot_reuse_a_divider_id() {
        let mut view = View::default();
        let a = view.place_terminal("a", "/tmp", &Place::default()).unwrap();
        let b = view
            .split_pane(&a, Direction::Right, false, None, PaneKind::Terminal { session: "b".into() })
            .unwrap();
        let c = view
            .split_pane(&b, Direction::Down, false, None, PaneKind::Terminal { session: "c".into() })
            .unwrap();
        let group = view.loose[0].id.clone();
        let pane = |id: &str| Arrangement::Pane(id.into());
        let split = |before: Arrangement, after: Arrangement| Arrangement::Split(ArrangedSplit {
            id: Some("split:same".into()),
            direction: Direction::Right,
            ratio: 0.5,
            pinned: false,
            before: Box::new(before),
            after: Box::new(after),
        });
        let root = split(pane(&a), split(pane(&b), pane(&c)));
        assert!(view.arrange_group(&group, root, &a, None).unwrap());
        let mut ids = Vec::new();
        view.loose[0].root.split_ids(&mut ids);
        assert_eq!(ids.len(), 2);
        assert_ne!(ids[0], ids[1]);
        assert!(ids.contains(&"split:same"));
    }

    #[test]
    fn an_arrangement_must_hold_exactly_the_groups_panes() {
        let mut view = View::default();
        let (a, b) = two_loose(&mut view);
        let group = view.loose[0].id.clone();
        let pane = |id: &str| Arrangement::Pane(id.into());
        // A pane from another group.
        let stolen = Arrangement::Split(ArrangedSplit {
            id: None,
            direction: Direction::Right,
            ratio: 0.5,
            pinned: false,
            before: Box::new(pane(&a)),
            after: Box::new(pane(&b)),
        });
        assert!(view.arrange_group(&group, stolen, &a, None).is_err());
        // Named twice.
        let twice = Arrangement::Split(ArrangedSplit {
            id: None,
            direction: Direction::Right,
            ratio: 0.5,
            pinned: false,
            before: Box::new(pane(&a)),
            after: Box::new(pane(&a)),
        });
        assert!(view.arrange_group(&group, twice, &a, None).is_err());
        // Focus outside, and zoom off the focused pane.
        assert!(view.arrange_group(&group, pane(&a), &b, None).is_err());
        assert!(view.arrange_group(&group, pane(&a), &a, Some("pane:other")).is_err());
        assert!(!view.arrange_group(&group, pane(&a), &a, None).unwrap());
    }

    #[test]
    fn registering_a_directory_twice_returns_the_same_project() {
        let mut view = View::default();
        let (first, changed) = view.add_project("/work/termio", None);
        assert!(changed);
        let (second, changed) = view.add_project("/work/termio", Some("other"));
        assert!(!changed);
        assert_eq!(first, second);
        assert_eq!(view.projects.len(), 1);
        assert_eq!(view.projects[0].label, "termio");
    }

    #[test]
    fn a_session_lands_in_the_deepest_project_that_holds_its_cwd() {
        let mut view = View::default();
        let (outer, _) = view.add_project("/work", None);
        let (inner, _) = view.add_project("/work/termio", None);
        view.place_terminal("a", "/work/termio/src", &Place::default())
            .unwrap();
        view.place_terminal("b", "/work/other", &Place::default())
            .unwrap();
        view.place_terminal("c", "/tmp", &Place::default()).unwrap();
        let project = |id: &str| view.projects.iter().find(|p| p.id == id).unwrap();
        assert_eq!(project(&inner).groups.len(), 1);
        assert_eq!(project(&outer).groups.len(), 1);
        assert_eq!(view.loose.len(), 1);
    }

    #[test]
    fn a_path_prefix_is_not_a_parent_directory() {
        let mut view = View::default();
        view.add_project("/work/termio", None);
        view.place_terminal("a", "/work/termio-worktrees/x", &Place::default())
            .unwrap();
        assert_eq!(view.loose.len(), 1);
    }

    #[test]
    fn an_unknown_project_is_refused() {
        let mut view = View::default();
        let place = Place {
            project: Some("project:missing".to_string()),
            loose: false,
        };
        assert!(view.place_terminal("a", "/work", &place).is_err());
    }

    #[test]
    fn removing_a_pane_collapses_its_split_and_moves_focus() {
        let mut view = View::default();
        let first = view.place_terminal("a", "/tmp", &Place::default()).unwrap();
        view.place_terminal("b", "/tmp", &Place::default()).unwrap();
        // Join the two into one split by hand; phase 2 adds the op that does this.
        let second_group = view.loose.pop().unwrap();
        let group = &mut view.loose[0];
        let first_pane = std::mem::replace(
            &mut group.root,
            Node::Pane(Pane {
                id: String::new(),
                label: None,
                kind: PaneKind::Terminal {
                    session: String::new(),
                },
            }),
        );
        group.root = Node::Split(Split {
            id: None,
            direction: Direction::Right,
            ratio: 0.5,
            pinned: false,
            before: Box::new(first_pane),
            after: Box::new(second_group.root),
        });
        group.zoomed = Some(first.clone());

        assert!(view.remove_session("a"));
        let group = &view.loose[0];
        assert!(matches!(group.root, Node::Pane(_)));
        assert_eq!(Some(group.focused.clone()), terminal(&view, "b"));
        assert_eq!(group.zoomed, None);
    }

    #[test]
    fn removing_the_last_pane_removes_the_group() {
        let mut view = View::default();
        view.add_project("/work", None);
        view.place_terminal("a", "/work", &Place::default())
            .unwrap();
        assert!(view.remove_session("a"));
        assert!(view.projects[0].groups.is_empty());
        assert!(!view.remove_session("a"));
    }

    #[test]
    fn removing_a_project_returns_its_sessions() {
        let mut view = View::default();
        let (id, _) = view.add_project("/work", None);
        view.place_terminal("a", "/work", &Place::default())
            .unwrap();
        view.place_terminal("b", "/tmp", &Place::default()).unwrap();
        assert_eq!(view.remove_project(&id).unwrap(), vec!["a".to_string()]);
        assert_eq!(view.sessions(), vec!["b".to_string()]);
    }

    #[test]
    fn only_unplaced_sessions_are_placed() {
        let mut view = View::default();
        view.place_terminal("a", "/tmp", &Place::default()).unwrap();
        let live = vec![
            ("a".to_string(), "/tmp".to_string()),
            ("b".to_string(), "/tmp".to_string()),
        ];
        assert!(view.place_unplaced(&live));
        assert!(!view.place_unplaced(&live));
        assert_eq!(view.loose.len(), 2);
    }

    #[test]
    fn the_wire_shape_round_trips() {
        let mut view = View::default();
        view.add_project("/work", None);
        view.place_terminal("a", "/work", &Place::default())
            .unwrap();
        let text = serde_json::to_string(&view).unwrap();
        assert!(text.contains(r#""kind":"terminal""#), "{text}");
        assert!(text.contains(r#""pane":{"#), "{text}");
        assert_eq!(serde_json::from_str::<View>(&text).unwrap(), view);
    }

    #[test]
    fn a_change_bumps_the_revision_and_persists() {
        let dir = std::env::temp_dir().join(format!("termiod-view-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let store = ViewStore::open(Some(&dir), Registry::new(), None);
        let start = store.snapshot().revision;
        let ((), revision) = store
            .change(|view| Ok(((), view.add_project("/work", None).1)))
            .unwrap();
        assert_eq!(revision, start + 1);
        let ((), revision) = store
            .change(|view| Ok(((), view.add_project("/work", None).1)))
            .unwrap();
        assert_eq!(revision, start + 1, "an unchanged view keeps its revision");
        assert!(store
            .change(|_| -> Result<((), bool)> { Err(anyhow!("refused")) })
            .is_err());

        let reopened = ViewStore::open(Some(&dir), Registry::new(), None);
        assert_eq!(reopened.snapshot().projects, store.snapshot().projects);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_restart_never_reissues_a_revision_a_client_may_hold() {
        let dir = std::env::temp_dir().join(format!("termiod-view-floor-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        // A view saved at a low revision: a lost file or a failed write leaves
        // the daemon behind revisions its clients already saw.
        std::fs::write(
            dir.join(VIEW_FILE),
            r#"{"revision":5,"projects":[],"loose":[]}"#,
        )
        .unwrap();
        let store = ViewStore::open(Some(&dir), Registry::new(), None);
        assert!(store.snapshot().revision >= revision_floor() - 60_000);

        // A saved revision above the clock (the clock went back) still counts on.
        let ahead = revision_floor() + 1_000_000;
        std::fs::write(
            dir.join(VIEW_FILE),
            format!(r#"{{"revision":{ahead},"projects":[],"loose":[]}}"#),
        )
        .unwrap();
        assert_eq!(
            ViewStore::open(Some(&dir), Registry::new(), None)
                .snapshot()
                .revision,
            ahead
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn an_unparseable_file_is_moved_aside() {
        let dir = std::env::temp_dir().join(format!("termiod-view-bad-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join(VIEW_FILE), "{not json").unwrap();
        let store = ViewStore::open(Some(&dir), Registry::new(), None);
        assert_eq!(store.snapshot().projects, Vec::new());
        assert!(std::fs::read_dir(&dir).unwrap().any(|entry| entry
            .unwrap()
            .file_name()
            .to_string_lossy()
            .starts_with("view.json.unreadable-")));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_file_that_cannot_be_read_is_never_overwritten() {
        use std::os::unix::fs::PermissionsExt;
        let dir = std::env::temp_dir().join(format!("termiod-view-locked-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join(VIEW_FILE);
        let saved = r#"{"revision":4,"projects":[],"loose":[]}"#;
        std::fs::write(&file, saved).unwrap();
        std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o000)).unwrap();

        // Readable once moved aside: the good copy survives under a new name,
        // and the same fault on the next start never moves the newer, emptier
        // file over it.
        let asides = |dir: &Path| -> Vec<PathBuf> {
            let mut found: Vec<PathBuf> = std::fs::read_dir(dir)
                .unwrap()
                .map(|entry| entry.unwrap().path())
                .filter(|path| path.to_string_lossy().contains(".unreadable-"))
                .collect();
            found.sort();
            found
        };
        let store = ViewStore::open(Some(&dir), Registry::new(), None);
        store
            .change(|view| Ok(((), view.add_project("/work", None).1)))
            .unwrap();
        std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o000)).unwrap();
        std::thread::sleep(std::time::Duration::from_millis(2));
        let _store = ViewStore::open(Some(&dir), Registry::new(), None);
        let found = asides(&dir);
        assert_eq!(found.len(), 2, "{found:?}");
        std::fs::set_permissions(&found[0], std::fs::Permissions::from_mode(0o600)).unwrap();
        assert_eq!(std::fs::read_to_string(&found[0]).unwrap(), saved);
        let aside = found[0].clone();

        // Not even movable: the daemon keeps the view in memory and writes nothing.
        std::fs::rename(&aside, &file).unwrap();
        std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o000)).unwrap();
        std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o500)).unwrap();
        let store = ViewStore::open(Some(&dir), Registry::new(), None);
        store
            .change(|view| Ok(((), view.add_project("/work", None).1)))
            .unwrap();
        std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700)).unwrap();
        std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o600)).unwrap();
        assert_eq!(std::fs::read_to_string(&file).unwrap(), saved);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_carried_view_keeps_its_revision_and_is_saved() {
        let dir = std::env::temp_dir().join(format!("termiod-view-carried-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        // The file lags the carried view: the old image's last write failed.
        std::fs::write(
            dir.join(VIEW_FILE),
            r#"{"revision":5,"projects":[],"loose":[]}"#,
        )
        .unwrap();
        let mut carried = View::default();
        carried.add_project("/work", None);
        carried.revision = 9;
        let store = ViewStore::open(Some(&dir), Registry::new(), Some(carried.clone()));
        assert_eq!(store.snapshot(), carried);
        let saved: View =
            serde_json::from_str(&std::fs::read_to_string(dir.join(VIEW_FILE)).unwrap()).unwrap();
        assert_eq!(saved, carried);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_frozen_view_refuses_changes_until_thawed() {
        let store = ViewStore::open(None, Registry::new(), None);
        let carried = store.freeze();
        let refused = store
            .change(|view| Ok(((), view.add_project("/work", None).1)))
            .unwrap_err();
        assert!(refused.is::<Frozen>(), "{refused:#}");
        assert_eq!(store.snapshot(), carried);
        store.thaw();
        let ((), revision) = store
            .change(|view| Ok(((), view.add_project("/work", None).1)))
            .unwrap();
        assert_eq!(revision, carried.revision + 1);
    }

    fn live(names: &[(&str, &str)]) -> std::collections::HashMap<String, String> {
        let mut map = std::collections::HashMap::new();
        for (name, id) in names {
            map.insert(name.to_string(), id.to_string());
            map.insert(id.to_string(), id.to_string());
        }
        map
    }

    #[test]
    fn an_import_merges_and_moves_named_sessions() {
        let mut view = View::default();
        let (kept, _) = view.add_project("/work/kept", None);
        view.place_terminal("s1", "/tmp", &Place::default()).unwrap();
        view.place_terminal("s2", "/tmp", &Place::default()).unwrap();
        let import = Import {
            projects: vec![ImportProject {
                path: "/work/termio".into(),
                label: Some("Termio".into()),
                pinned: true,
                groups: vec![ImportGroup {
                    label: None,
                    sessions: vec!["one".into(), "two".into(), "ghost".into()],
                }],
            }],
            loose: vec![ImportGroup {
                label: None,
                sessions: vec!["one".into()],
            }],
        };
        let ids = view.import(
            &import,
            &["/work/termio".to_string()],
            &live(&[("one", "s1"), ("two", "s2")]),
        );
        assert!(view.seeded);
        assert!(view.seed.is_some());
        assert_eq!(view.projects.len(), 2);
        assert_eq!(view.projects[0].id, ids[0], "imported projects come first");
        assert_eq!(view.projects[1].id, kept, "a project the import omits stays");
        assert_eq!(view.projects[0].label, "Termio");
        assert!(view.projects[0].pinned);
        assert_eq!(view.projects[0].groups.len(), 1);
        assert_eq!(view.projects[0].sessions(), vec!["s1".to_string(), "s2".to_string()]);
        assert!(view.loose.is_empty(), "a session is claimed by its first group only");
        let Node::Split(split) = &view.projects[0].groups[0].root else {
            panic!("two sessions share a split");
        };
        assert_eq!(split.ratio, 0.5);
    }

    #[test]
    fn three_panes_share_a_group_equally() {
        let mut view = View::default();
        let sessions = vec!["a".to_string(), "b".to_string(), "c".to_string()];
        view.push_group(None, &sessions, Some("three".into()));
        let group = &view.loose[0];
        assert_eq!(group.label.as_deref(), Some("three"));
        assert_eq!(group.panes().len(), 3);
        assert_eq!(Some(group.focused.clone()), terminal(&view, "a"));
        let Node::Split(outer) = &group.root else { panic!("a split") };
        assert!((outer.ratio - 1.0 / 3.0).abs() < 1e-9);
        let Node::Split(inner) = outer.after.as_ref() else { panic!("a nested split") };
        assert_eq!(inner.ratio, 0.5);
    }

    #[test]
    fn a_reopened_name_keeps_its_pane_where_it_was_asked_for() {
        let mut view = View::default();
        let (project, _) = view.add_project("/work", None);
        let pane = view.place_terminal("old", "/work", &Place::default()).unwrap();
        let loose = Place {
            project: None,
            loose: true,
        };
        assert_eq!(view.reuse_pane("old", "new", &loose, "/work"), None, "not where it was asked for");
        assert_eq!(
            view.reuse_pane("old", "new", &Place::default(), "/elsewhere"),
            None,
            "not where its cwd puts it"
        );
        let here = Place {
            project: Some(project),
            loose: false,
        };
        assert_eq!(view.reuse_pane("old", "new", &here, "/"), Some(pane.clone()));
        assert_eq!(view.session_of(&pane).as_deref(), Some("new"));
        assert_eq!(view.projects[0].groups.len(), 1);
    }

    #[test]
    fn a_loose_place_ignores_the_cwd() {
        let mut view = View::default();
        let (project, _) = view.add_project("/work", None);
        let loose = Place {
            project: None,
            loose: true,
        };
        view.place_terminal("a", "/work/src", &loose).unwrap();
        assert_eq!(view.loose.len(), 1);
        let both = Place {
            project: Some(project),
            loose: true,
        };
        assert!(view.place_terminal("b", "/work", &both).is_err());
    }

    #[test]
    fn a_pane_names_its_session() {
        let mut view = View::default();
        let pane = view.place_terminal("a", "/", &Place::default()).unwrap();
        assert_eq!(view.session_of(&pane).as_deref(), Some("a"));
        assert_eq!(view.session_of("pane:missing"), None);
    }
}
