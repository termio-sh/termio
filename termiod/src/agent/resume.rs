//! Agent launch and conversation resume, owned by the box that holds the files.
//!
//! Previously this lived on the Mac in `TermioStore.resolveLaunch` and
//! `AgentSessionStore`, which read only the Mac's disk and forced every remote
//! launch to be plain. Moving it beside the manifest schema lets both local and
//! remote hosts resolve create-vs-resume flags, seed session files, and
//! discover agent-minted conversation ids against their own filesystems.

use std::collections::hash_map::RandomState;
use std::fs::{self, File};
use std::hash::{BuildHasher, Hasher};
use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

use super::machine;
use super::manifest::{
    AgentDefinition, ConfigHome, DiscoverFormat, ResumeDiscover, ResumeSpec, ResumeStore,
};

/// The launch command line to run inside the session's login shell, plus the
/// conversation id to persist on the session and roster.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ResolvedLaunch {
    pub command: String,
    pub resume_id: Option<String>,
}

/// One discovered conversation record on disk.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DiscoveredSession {
    pub id: String,
    pub path: PathBuf,
}

/// Tolerance for matching an agent-written record against the session's spawn
/// timestamp: the agent writes its file right after launch, allowing for
/// filesystem timestamp granularity.
const DISCOVER_TOLERANCE_SECS: u64 = 2;

/// Maximum prefix read from a JSONL transcript when searching for its header.
const JSONL_HEADER_PREFIX_BYTES: usize = 64 * 1024;

/// Maximum leading lines inspected in a JSONL file (omp writes a title record
/// ahead of its session header).
const JSONL_HEADER_MAX_LINES: usize = 4;

/// Resolve the shell command line and conversation id for an agent launch.
///
/// When `fresh` is true, any previous `resume_id` is ignored: pinned-id agents
/// mint a brand-new UUID and start with `create`, while discovered-id agents
/// launch plain without resume flags.
pub fn resolve_launch(
    definition: &AgentDefinition,
    base_command: &str,
    cwd: &str,
    resume_id: Option<&str>,
    launched_unix: Option<u64>,
    fresh: bool,
) -> ResolvedLaunch {
    resolve_launch_in(
        &definition.resume,
        definition.config_home.as_ref(),
        base_command,
        cwd,
        resume_id,
        launched_unix,
        fresh,
        None,
        None,
    )
}

#[allow(clippy::too_many_arguments)]
fn resolve_launch_in(
    spec: &ResumeSpec,
    config_home: Option<&ConfigHome>,
    base_command: &str,
    cwd: &str,
    resume_id: Option<&str>,
    launched_unix: Option<u64>,
    fresh: bool,
    store_root_override: Option<&Path>,
    discover_root_override: Option<&Path>,
) -> ResolvedLaunch {
    let base = base_command.trim();
    let existing_id = if fresh {
        None
    } else {
        resume_id.map(str::trim).filter(|id| !id.is_empty())
    };

    if spec.create.is_some() {
        let id = existing_id.map(str::to_string).unwrap_or_else(new_uuid_v4);
        let conversation_exists = if fresh {
            false
        } else if let Some(store) = &spec.store {
            let root = store_root_override
                .map(PathBuf::from)
                .unwrap_or_else(|| resolve_path(&store.root, config_home));
            store_locate_in(&root, store, &id).is_some()
        } else {
            false
        };

        let template = if conversation_exists {
            spec.resume.as_deref().or(spec.create.as_deref())
        } else {
            if spec.seed.as_deref() == Some("session-file") {
                let seed_root = store_root_override
                    .map(PathBuf::from)
                    .unwrap_or_else(|| resolve_path("~/.pi/agent/sessions", config_home));
                seed_session_file_in(&seed_root, &id, cwd);
            }
            spec.create.as_deref()
        };

        let command = match template {
            Some(template) => format!("{base} {}", template.replace("{id}", &id)),
            None => base.to_string(),
        };
        return ResolvedLaunch {
            command,
            resume_id: Some(id),
        };
    }

    if let Some(discover_spec) = &spec.discover {
        let id = if fresh {
            None
        } else if let Some(id) = existing_id {
            Some(id.to_string())
        } else if let Some(after) = launched_unix {
            let root = discover_root_override
                .map(PathBuf::from)
                .unwrap_or_else(|| resolve_path(&discover_spec.root, config_home));
            discover_in(&root, discover_spec, cwd, after, false).map(|found| found.id)
        } else {
            None
        };

        if let (Some(id), Some(template)) = (&id, spec.resume.as_deref()) {
            return ResolvedLaunch {
                command: format!("{base} {}", template.replace("{id}", id)),
                resume_id: Some(id.clone()),
            };
        }
        return ResolvedLaunch {
            command: base.to_string(),
            resume_id: id,
        };
    }

    if let (Some(id), Some(template)) = (existing_id, spec.resume.as_deref()) {
        return ResolvedLaunch {
            command: format!("{base} {}", template.replace("{id}", id)),
            resume_id: Some(id.to_string()),
        };
    }

    ResolvedLaunch {
        command: base.to_string(),
        resume_id: existing_id.map(str::to_string),
    }
}

/// Whether `raw` is a safe conversation identifier token suitable for
/// substitution into a shell command line without quoting hazards.
pub fn is_valid_conversation_token(raw: &str) -> bool {
    !raw.is_empty()
        && raw.len() <= 128
        && raw
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'.' | b'_' | b'-'))
}

/// Locate an existing conversation entry in an agent's declared store.
pub fn store_locate(
    store: &ResumeStore,
    id: &str,
    config_home: Option<&ConfigHome>,
) -> Option<PathBuf> {
    let root = resolve_path(&store.root, config_home);
    store_locate_in(&root, store, id)
}

pub fn store_exists(store: &ResumeStore, id: &str, config_home: Option<&ConfigHome>) -> bool {
    store_locate(store, id, config_home).is_some()
}

fn store_locate_in(root: &Path, store: &ResumeStore, id: &str) -> Option<PathBuf> {
    let buckets = fs::read_dir(root).ok()?;
    let target = store.name.replace("{id}", id);
    let has_glob = target.contains('*');
    for bucket in buckets.flatten() {
        let bucket_path = bucket.path();
        if !has_glob {
            let candidate = bucket_path.join(&target);
            if let Ok(meta) = fs::metadata(&candidate) {
                if meta.is_dir() == store.is_directory {
                    return Some(candidate);
                }
            }
        } else if let Ok(entries) = fs::read_dir(&bucket_path) {
            for entry in entries.flatten() {
                let name = entry.file_name();
                let Some(name) = name.to_str() else {
                    continue;
                };
                if !glob_matches(&target, name) {
                    continue;
                }
                let candidate = entry.path();
                if let Ok(meta) = fs::metadata(&candidate) {
                    if meta.is_dir() == store.is_directory {
                        return Some(candidate);
                    }
                }
            }
        }
    }
    None
}

/// Recover `{id}` from a transcript path for file-per-conversation stores
/// (e.g. Claude Code's `/clear` rotation to a new `<uuid>.jsonl`).
pub fn conversation_id_from_transcript_path(
    spec: &ResumeSpec,
    transcript_path: &str,
) -> Option<String> {
    let store = spec.store.as_ref()?;
    if store.is_directory {
        return None;
    }
    let name = Path::new(transcript_path).file_name()?.to_str()?;
    id_from_entry_name(name, &store.name)
}

/// Recover `{id}` from a concrete filename given a `{id}` / `*` pattern.
pub fn id_from_entry_name(name: &str, pattern: &str) -> Option<String> {
    let (raw_prefix, raw_suffix) = pattern.split_once("{id}")?;
    let prefix = raw_prefix.replace('*', "");
    let suffix = raw_suffix.replace('*', "");
    let mut core = name;
    if !suffix.is_empty() {
        core = core.strip_suffix(&suffix)?;
    }
    if !prefix.is_empty() {
        if let Some(position) = core.find(&prefix) {
            core = &core[position + prefix.len()..];
        }
    }
    (!core.is_empty()).then(|| core.to_string())
}

/// Minimal `*`-only glob matching non-empty fragments in order, anchored at both ends.
fn glob_matches(pattern: &str, name: &str) -> bool {
    let fragments: Vec<&str> = pattern.split('*').collect();
    let mut cursor = 0usize;
    for (index, fragment) in fragments.iter().enumerate() {
        if fragment.is_empty() {
            continue;
        }
        let Some(offset) = name[cursor..].find(fragment) else {
            return false;
        };
        if index == 0 && offset != 0 {
            return false;
        }
        cursor += offset + fragment.len();
    }
    if let Some(last) = fragments.last().filter(|last| !last.is_empty()) {
        return name.ends_with(last);
    }
    true
}

/// Discover an agent-minted conversation record matching `directory` created at
/// or after `after_unix` (within `DISCOVER_TOLERANCE_SECS`).
pub fn discover(
    spec: &ResumeDiscover,
    config_home: Option<&ConfigHome>,
    directory: &str,
    after_unix: u64,
    newest: bool,
) -> Option<DiscoveredSession> {
    let root = resolve_path(&spec.root, config_home);
    discover_in(&root, spec, directory, after_unix, newest)
}

fn discover_in(
    root: &Path,
    spec: &ResumeDiscover,
    directory: &str,
    after_unix: u64,
    newest: bool,
) -> Option<DiscoveredSession> {
    let target = canonical_path(directory);
    let threshold = after_unix.saturating_sub(DISCOVER_TOLERANCE_SECS);
    let ext = spec.format.as_str();
    let mut files = Vec::new();
    collect_files_with_extension(root, ext, &mut files);

    let mut best: Option<(DiscoveredSession, u64)> = None;
    for path in files {
        let Ok(meta) = fs::metadata(&path) else {
            continue;
        };
        if !meta.is_file() {
            continue;
        }
        let created = meta
            .created()
            .or_else(|_| meta.modified())
            .ok()
            .and_then(|time| time.duration_since(UNIX_EPOCH).ok())
            .map(|duration| duration.as_secs())
            .unwrap_or(0);
        if created < threshold {
            continue;
        }
        if let Some((_, best_created)) = &best {
            if newest {
                if created <= *best_created {
                    continue;
                }
            } else if created >= *best_created {
                continue;
            }
        }
        let Some(record) = read_record(&path, spec) else {
            continue;
        };
        if spec.exclude.iter().any(|rule| {
            json_value_at(&record, &rule.path).is_some_and(|value| match rule.equals.as_deref() {
                Some(expected) => value.as_str() == Some(expected),
                None => !value.is_null(),
            })
        }) {
            continue;
        }
        let Some(id) = json_string_at(&record, &spec.id) else {
            continue;
        };
        let Some(cwd) = json_string_at(&record, &spec.cwd) else {
            continue;
        };
        if canonical_path(cwd) != target {
            continue;
        }
        best = Some((
            DiscoveredSession {
                id: id.to_string(),
                path,
            },
            created,
        ));
    }
    best.map(|(found, _)| found)
}

/// Locate a session's transcript path on this box from the agent's manifest.
pub fn resolve_transcript_path(
    definition: &AgentDefinition,
    resume_id: Option<&str>,
    cwd: &str,
    launched_unix: Option<u64>,
) -> Option<String> {
    let config_home = definition.config_home.as_ref();
    if let (Some(store), Some(id)) = (&definition.resume.store, resume_id) {
        if let Some(found) = store_locate(store, id, config_home) {
            if !store.is_directory {
                return Some(found.to_string_lossy().into_owned());
            }
            if let Some(name) = &store.transcript_name {
                let candidate = found.join(name);
                if candidate.is_file() {
                    return Some(candidate.to_string_lossy().into_owned());
                }
                return None;
            }
            return sole_jsonl_file(&found).map(|p| p.to_string_lossy().into_owned());
        }
    }
    if let Some(discover_spec) = &definition.resume.discover {
        if discover_spec.format != DiscoverFormat::Jsonl {
            return None;
        }
        if let Some(id) = resume_id {
            let root = resolve_path(&discover_spec.root, config_home);
            if let Some(path) = discover_transcript_by_id_in(&root, discover_spec, id) {
                return Some(path.to_string_lossy().into_owned());
            }
        }
        if let Some(after) = launched_unix {
            if let Some(found) = discover(discover_spec, config_home, cwd, after, false) {
                return Some(found.path.to_string_lossy().into_owned());
            }
        }
    }
    None
}

fn discover_transcript_by_id_in(root: &Path, spec: &ResumeDiscover, id: &str) -> Option<PathBuf> {
    let mut files = Vec::new();
    collect_files_with_extension(root, spec.format.as_str(), &mut files);
    for path in files {
        let Some(record) = read_record(&path, spec) else {
            continue;
        };
        if json_string_at(&record, &spec.id) == Some(id) {
            return Some(path);
        }
    }
    None
}

fn sole_jsonl_file(directory: &Path) -> Option<PathBuf> {
    let mut found: Option<PathBuf> = None;
    for entry in fs::read_dir(directory).ok()?.flatten() {
        let path = entry.path();
        if path
            .extension()
            .and_then(|ext| ext.to_str())
            .is_some_and(|ext| ext.eq_ignore_ascii_case("jsonl"))
            && path.is_file()
        {
            if found.is_some() {
                return None;
            }
            found = Some(path);
        }
    }
    found
}

fn collect_files_with_extension(dir: &Path, ext: &str, out: &mut Vec<PathBuf>) {
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        let Ok(file_type) = entry.file_type() else {
            continue;
        };
        if file_type.is_dir() {
            collect_files_with_extension(&path, ext, out);
        } else if file_type.is_file()
            && path
                .extension()
                .and_then(|value| value.to_str())
                .is_some_and(|value| value.eq_ignore_ascii_case(ext))
        {
            out.push(path);
        }
    }
}

fn read_record(path: &Path, spec: &ResumeDiscover) -> Option<serde_json::Value> {
    match spec.format {
        DiscoverFormat::Jsonl => {
            for line in leading_lines(path) {
                let Ok(value) = serde_json::from_str::<serde_json::Value>(&line) else {
                    continue;
                };
                if json_string_at(&value, &spec.id).is_some() {
                    return Some(value);
                }
            }
            None
        }
        DiscoverFormat::Json => {
            let bytes = fs::read(path).ok()?;
            serde_json::from_slice(&bytes).ok()
        }
    }
}

fn leading_lines(path: &Path) -> Vec<String> {
    let Ok(mut file) = File::open(path) else {
        return Vec::new();
    };
    let mut buffer = vec![0u8; JSONL_HEADER_PREFIX_BYTES];
    let Ok(read) = file.read(&mut buffer) else {
        return Vec::new();
    };
    buffer.truncate(read);
    buffer
        .split(|byte| *byte == b'\n')
        .take(JSONL_HEADER_MAX_LINES)
        .filter_map(|slice| std::str::from_utf8(slice).ok())
        .map(str::to_string)
        .collect()
}

fn json_string_at<'a>(value: &'a serde_json::Value, key_path: &str) -> Option<&'a str> {
    json_value_at(value, key_path)?.as_str()
}

fn json_value_at<'a>(
    value: &'a serde_json::Value,
    key_path: &str,
) -> Option<&'a serde_json::Value> {
    let mut current = value;
    for segment in key_path.split('.') {
        current = current.as_object()?.get(segment)?;
    }
    Some(current)
}

fn canonical_path(path: &str) -> PathBuf {
    fs::canonicalize(path).unwrap_or_else(|_| PathBuf::from(path))
}

fn resolve_path(path: &str, config_home: Option<&ConfigHome>) -> PathBuf {
    machine::resolve(path, config_home).unwrap_or_else(|_| machine::expand(path))
}

/// Pre-create Pi's on-disk session file for a pinned id so `--session-id`
/// resolves silently on first launch. Never overwrites an existing file.
fn seed_session_file_in(sessions_root: &Path, id: &str, cwd: &str) {
    let resolved = canonical_path(cwd).to_string_lossy().into_owned();
    let stripped = resolved.strip_prefix('/').unwrap_or(&resolved);
    let encoded: String = stripped
        .chars()
        .map(|c| {
            if matches!(c, '/' | '\\' | ':') {
                '-'
            } else {
                c
            }
        })
        .collect();
    let dir = sessions_root.join(format!("--{encoded}--"));

    let suffix = format!("_{id}.jsonl");
    if let Ok(entries) = fs::read_dir(&dir) {
        for entry in entries.flatten() {
            if entry
                .file_name()
                .to_str()
                .is_some_and(|name| name.ends_with(&suffix))
            {
                return;
            }
        }
    }

    let timestamp = utc_iso8601_now();
    let header = serde_json::json!({
        "type": "session",
        "version": 3,
        "id": id,
        "timestamp": timestamp,
        "cwd": resolved,
    });
    let Ok(mut line) = serde_json::to_vec(&header) else {
        return;
    };
    line.push(b'\n');
    let file_ts: String = timestamp
        .chars()
        .map(|c| if matches!(c, ':' | '.') { '-' } else { c })
        .collect();
    let name = format!("{file_ts}_{id}.jsonl");
    if fs::create_dir_all(&dir).is_err() {
        return;
    }
    let destination = dir.join(name);
    let temporary = dir.join(format!(".seed-{}-{id}.tmp", std::process::id()));
    if fs::write(&temporary, &line).is_ok() {
        if fs::rename(&temporary, &destination).is_err() {
            let _ = fs::remove_file(&temporary);
        }
    }
}

/// RFC 3339 UTC timestamp with millisecond precision (`2026-10-18T15:06:40.095Z`),
/// formatted with `libc::gmtime_r` so no extra time crate is required.
fn utc_iso8601_now() -> String {
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default();
    let secs = now.as_secs() as libc::time_t;
    let millis = now.subsec_millis();
    // SAFETY: `tm` is zero-initialized and owned for the duration of `gmtime_r`.
    let tm = unsafe {
        let mut tm: libc::tm = std::mem::zeroed();
        libc::gmtime_r(&secs, &mut tm);
        tm
    };
    format!(
        "{:04}-{:02}-{:02}T{:02}:{:02}:{:02}.{:03}Z",
        tm.tm_year + 1900,
        tm.tm_mon + 1,
        tm.tm_mday,
        tm.tm_hour,
        tm.tm_min,
        tm.tm_sec,
        millis
    )
}

/// Mint a lowercase RFC 4122 UUID v4 using the OS random device without adding
/// any crypto dependency.
pub fn new_uuid_v4() -> String {
    let mut bytes = [0u8; 16];
    let filled = File::open("/dev/urandom")
        .and_then(|mut f| f.read_exact(&mut bytes))
        .is_ok();
    if !filled {
        static COUNTER: AtomicU64 = AtomicU64::new(1);
        let mut h1 = RandomState::new().build_hasher();
        let mut h2 = RandomState::new().build_hasher();
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_nanos() as u64)
            .unwrap_or(0);
        let tick = COUNTER.fetch_add(1, Ordering::Relaxed);
        h1.write_u64(nanos ^ tick);
        h1.write_u32(std::process::id());
        h2.write_u64(nanos.wrapping_mul(6364136223846793005) ^ tick);
        bytes[0..8].copy_from_slice(&h1.finish().to_le_bytes());
        bytes[8..16].copy_from_slice(&h2.finish().to_le_bytes());
    }
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    format!(
        "{:02x}{:02x}{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}{:02x}{:02x}{:02x}{:02x}",
        bytes[0], bytes[1], bytes[2], bytes[3],
        bytes[4], bytes[5],
        bytes[6], bytes[7],
        bytes[8], bytes[9],
        bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::agent::manifest::{AgentManifest, DiscoverFormat};

    fn temp_dir(label: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "termiod-resume-{label}-{}-{}",
            std::process::id(),
            new_uuid_v4()
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn claude_spec() -> ResumeSpec {
        ResumeSpec {
            create: Some("--session-id {id}".into()),
            resume: Some("--resume {id}".into()),
            store: Some(ResumeStore {
                root: "~/.claude/projects".into(),
                is_directory: false,
                name: "{id}.jsonl".into(),
                transcript_name: None,
            }),
            discover: None,
            seed: None,
        }
    }

    #[test]
    fn uuid_v4_has_valid_shape_and_is_unique() {
        let a = new_uuid_v4();
        let b = new_uuid_v4();
        assert_eq!(a.len(), 36);
        assert_ne!(a, b);
        assert_eq!(&a[14..15], "4");
        assert!(matches!(&a[19..20], "8" | "9" | "a" | "b"));
        assert!(is_valid_conversation_token(&a));
    }

    #[test]
    fn pinned_agent_uses_create_then_switches_to_resume_once_stored() {
        let root = temp_dir("pinned");
        let spec = claude_spec();

        let first = resolve_launch_in(
            &spec,
            None,
            "claude --model opus",
            "/work",
            None,
            None,
            false,
            Some(&root),
            None,
        );
        let id = first.resume_id.expect("mints a pinned id");
        assert_eq!(
            first.command,
            format!("claude --model opus --session-id {id}")
        );

        // Before the agent writes its file, relaunching still uses `create`.
        let again = resolve_launch_in(
            &spec,
            None,
            "claude --model opus",
            "/work",
            Some(&id),
            None,
            false,
            Some(&root),
            None,
        );
        assert_eq!(
            again.command,
            format!("claude --model opus --session-id {id}")
        );

        // Once the conversation file exists on disk, termiod switches to `resume`.
        let bucket = root.join("-work");
        fs::create_dir_all(&bucket).unwrap();
        fs::write(bucket.join(format!("{id}.jsonl")), "{}\n").unwrap();

        let resumed = resolve_launch_in(
            &spec,
            None,
            "claude --model opus",
            "/work",
            Some(&id),
            None,
            false,
            Some(&root),
            None,
        );
        assert_eq!(resumed.resume_id.as_deref(), Some(id.as_str()));
        assert_eq!(
            resumed.command,
            format!("claude --model opus --resume {id}")
        );

        // Start Fresh mints a new id and uses `create`, ignoring the stored one.
        let fresh = resolve_launch_in(
            &spec,
            None,
            "claude --model opus",
            "/work",
            Some(&id),
            None,
            true,
            Some(&root),
            None,
        );
        let fresh_id = fresh.resume_id.expect("mints a fresh id");
        assert_ne!(fresh_id, id);
        assert_eq!(
            fresh.command,
            format!("claude --model opus --session-id {fresh_id}")
        );

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn pi_session_file_seed_creates_header_without_overwriting() {
        let root = temp_dir("pi-seed");
        let project = temp_dir("pi-cwd");
        let spec = ResumeSpec {
            create: Some("--session-id {id}".into()),
            resume: Some("--session-id {id}".into()),
            store: Some(ResumeStore {
                root: root.to_string_lossy().into_owned(),
                is_directory: false,
                name: "*_{id}.jsonl".into(),
                transcript_name: None,
            }),
            discover: None,
            seed: Some("session-file".into()),
        };

        let first = resolve_launch_in(
            &spec,
            None,
            "pi",
            project.to_str().unwrap(),
            Some("abc-123"),
            None,
            false,
            Some(&root),
            None,
        );
        assert_eq!(first.command, "pi --session-id abc-123");
        let seeded = store_locate_in(&root, spec.store.as_ref().unwrap(), "abc-123")
            .expect("seeded file exists");
        let content = fs::read_to_string(&seeded).unwrap();
        let header: serde_json::Value = serde_json::from_str(content.trim()).unwrap();
        assert_eq!(header["type"], "session");
        assert_eq!(header["version"], 3);
        assert_eq!(header["id"], "abc-123");

        // Writing conversation lines and launching again must never overwrite it.
        fs::write(&seeded, format!("{content}{{\"type\":\"message\"}}\n")).unwrap();
        let _ = resolve_launch_in(
            &spec,
            None,
            "pi",
            project.to_str().unwrap(),
            Some("abc-123"),
            None,
            false,
            Some(&root),
            None,
        );
        assert!(fs::read_to_string(&seeded).unwrap().contains("\"message\""));

        let _ = fs::remove_dir_all(&root);
        let _ = fs::remove_dir_all(&project);
    }

    fn codex_spec() -> ResumeSpec {
        let source = include_bytes!("../../../Sources/termio/Resources/agents/codex.json");
        AgentManifest::parse(source)
            .unwrap()
            .definition()
            .unwrap()
            .resume
    }

    #[test]
    fn codex_launch_skips_reviews_and_subagents_unless_already_pinned() {
        let codex = codex_spec();
        let root = temp_dir("codex-reviews");
        let cwd = root.to_str().unwrap();
        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_secs();
        let launch = |id| {
            resolve_launch_in(
                &codex,
                None,
                "codex",
                cwd,
                id,
                Some(now),
                false,
                None,
                Some(&root),
            )
        };
        let write_rollout = |name: &str, payload: serde_json::Value| {
            let header = serde_json::json!({"type": "session_meta", "payload": payload});
            fs::write(root.join(name), format!("{header}\n")).unwrap();
        };
        for payload in [
            serde_json::json!({"id": "review", "cwd": cwd, "thread_source": "guardian_review"}),
            serde_json::json!({"id": "review", "cwd": cwd, "source": {"subagent": {"review": {}}}}),
        ] {
            write_rollout("review.jsonl", payload);
            let plain = launch(None);
            assert_eq!(plain.command, "codex");
            assert_eq!(plain.resume_id, None);
            assert_eq!(launch(Some("review")).command, "codex resume review");
        }

        write_rollout(
            "user.jsonl",
            serde_json::json!({
                "id": "user", "cwd": cwd, "thread_source": "user", "source": {"subagent": null}
            }),
        );
        let resumed = launch(None);
        assert_eq!(resumed.command, "codex resume user");
        assert_eq!(resumed.resume_id.as_deref(), Some("user"));
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn discovered_agent_finds_header_on_first_or_second_line_and_supports_fresh() {
        let root = temp_dir("discover");
        let work = temp_dir("discover-cwd");
        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_secs();

        // Codex shape: header on line 1, nested payload.id / payload.cwd.
        let codex_dir = root.join("2026/12/10");
        fs::create_dir_all(&codex_dir).unwrap();
        fs::write(
            codex_dir.join("rollout-1.jsonl"),
            format!(
                "{{\"type\":\"session_meta\",\"payload\":{{\"id\":\"rollout-1\",\"cwd\":\"{}\"}}}}\n",
                work.display()
            ),
        )
        .unwrap();

        let codex = codex_spec();

        let resumed = resolve_launch_in(
            &codex,
            None,
            "codex",
            work.to_str().unwrap(),
            None,
            Some(now),
            false,
            None,
            Some(&root),
        );
        assert_eq!(resumed.resume_id.as_deref(), Some("rollout-1"));
        assert_eq!(resumed.command, "codex resume rollout-1");

        // Fresh ignores discovered records and launches plain.
        let fresh = resolve_launch_in(
            &codex,
            None,
            "codex",
            work.to_str().unwrap(),
            Some("rollout-1"),
            Some(now),
            true,
            None,
            Some(&root),
        );
        assert_eq!(fresh.resume_id, None);
        assert_eq!(fresh.command, "codex");

        // Omp shape: title record on line 1, session header on line 2.
        let omp_root = temp_dir("discover-omp");
        let bucket = omp_root.join("--project--");
        fs::create_dir_all(&bucket).unwrap();
        fs::write(
            bucket.join("2026-10-18_01a14f8c.jsonl"),
            format!(
                "{{\"type\":\"title\",\"title\":\"Search\"}}\n{{\"type\":\"session\",\"id\":\"01a14f8c\",\"cwd\":\"{}\"}}\n",
                work.display()
            ),
        )
        .unwrap();
        let omp = ResumeDiscover {
            root: omp_root.to_string_lossy().into_owned(),
            format: DiscoverFormat::Jsonl,
            id: "id".into(),
            cwd: "cwd".into(),
            exclude: Vec::new(),
        };
        let found = discover_in(&omp_root, &omp, work.to_str().unwrap(), now, false)
            .expect("discovers line-2 header");
        assert_eq!(found.id, "01a14f8c");

        let _ = fs::remove_dir_all(&root);
        let _ = fs::remove_dir_all(&omp_root);
        let _ = fs::remove_dir_all(&work);
    }

    #[test]
    fn conversation_id_is_extracted_from_transcript_filenames() {
        let claude = claude_spec();
        assert_eq!(
            conversation_id_from_transcript_path(&claude, "/tmp/-work/abc-123.jsonl").as_deref(),
            Some("abc-123")
        );
        assert_eq!(
            id_from_entry_name("2026-10-18_xyz-999.jsonl", "*_{id}.jsonl").as_deref(),
            Some("xyz-999")
        );
        assert_eq!(id_from_entry_name("wrong.txt", "{id}.jsonl"), None);
    }

    #[test]
    fn bundled_claude_manifest_resolves_launch_through_resume_module() {
        let source = include_str!("../../../Sources/termio/Resources/agents/claude.json");
        let def = AgentManifest::parse(source.as_bytes())
            .unwrap()
            .definition()
            .unwrap();
        let root = temp_dir("bundled-claude");
        let launch = resolve_launch_in(
            &def.resume,
            def.config_home.as_ref(),
            "claude",
            "/tmp",
            None,
            None,
            false,
            Some(&root),
            None,
        );
        let id = launch.resume_id.expect("mints id");
        assert_eq!(launch.command, format!("claude --session-id {id}"));
        let _ = fs::remove_dir_all(&root);
    }
}
