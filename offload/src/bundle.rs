//! Bundled reviews: make a review-of-repo-work spawn routable by shipping the
//! material with it.
//!
//! The classifier declines any prompt that reaches into the machine, which is
//! correct and also why review spawns (the largest source of subagent token
//! burn) never route: they name a diff, a branch, or a brief file. This module
//! turns an eligible review spawn into a self-contained task: it collects the
//! repo material (a diff the prompt names, else the working-tree diff, else the
//! branch diff, plus any small files the prompt names), rewrites the prompt's
//! absolute paths to repo-relative ones, and hands back a prompt + context
//! bundle pair the coordinator already accepts.
//!
//! Nothing here loosens the classifier. Eligibility is explicit and narrow:
//!
//! - The repo has opted in: a `.slashwork-bundle` file at the git root. Repo
//!   content reaches a stranger's machine, so presence of that file is the
//!   consent, per repo, visible in the tree and committable by a team.
//! - The prompt reads as review work (`review`, `critique`, `assess`,
//!   `evaluate`).
//! - The material fits: the bundle is capped at [`BUNDLE_MAX_BYTES`] and every
//!   inlined file at [`INLINE_FILE_MAX_BYTES`].
//! - The bundle passes the high-precision secret scan (key shapes, not the
//!   prose vocabulary: code diffs legitimately mention "password").
//!
//! Everything else falls through to the local spawn exactly as before.

use crate::classify::{absolute_path_reason, secret_key_reason};
use std::fmt::Write as _;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::LazyLock;

/// Opt-in marker file at the repo root. Its presence enables bundled reviews
/// for the repo; its content is ignored.
pub const BUNDLE_MARKER: &str = ".slashwork-bundle";

/// Hard cap on the assembled bundle. Measured over four weeks of real review
/// spawns: p50 of a task diff is 4-7KB and 28-30 of every 30 commits fit under
/// 48KB, so this cap admits the population without shipping repo dumps.
pub const BUNDLE_MAX_BYTES: usize = 48 * 1024;

/// Cap per inlined file the prompt names (task briefs, specs).
pub const INLINE_FILE_MAX_BYTES: usize = 16 * 1024;

/// Cap on reading a `.diff` or `.patch` the prompt names. It is the material
/// itself, so it gets the whole bundle budget and is trimmed to that by file;
/// this only bounds how much is read to do it.
const NAMED_DIFF_MAX_BYTES: usize = 1024 * 1024;

/// How much untracked content is read before giving up on the bundle. Past this
/// most of the change would be trimmed away and the review of the rest would
/// stand in for the whole, and a generated tree of thousands of files must not
/// be read to the end to find that out.
const UNTRACKED_READ_MAX_BYTES: usize = 4 * BUNDLE_MAX_BYTES;

/// How many paths a notice spells out before it only counts the rest.
const NOTICE_MAX_PATHS: usize = 50;

/// Diff paths never worth shipping: lockfiles and minified bundles carry
/// high-entropy runs that trip the secret scan and say nothing a reviewer
/// needs, and the opt-in marker is this feature's own plumbing. The marker is
/// usually untracked (opting in does not require committing it), so without
/// this it would ride along in every bundle. Keep in step with
/// [`BUNDLE_MARKER`].
const DIFF_EXCLUDES: &[&str] = &[
    ":(exclude)*.lock",
    ":(exclude)package-lock.json",
    ":(exclude)*.min.js",
    ":(exclude)*.min.css",
    ":(exclude).slashwork-bundle",
];

/// Review-shaped work, matched loosely on purpose: this gate only decides
/// whether bundling is attempted, never whether a prompt is routable.
///
/// Inflections count. A reviewer prompt assigns the role in the participle
/// ("you are reviewing one task", "you are the task reviewer") far more often
/// than it uses the bare stem, and `\breview\b` matches neither, so the shape
/// this gate exists to catch was the shape it missed.
static REVIEW_INTENT: LazyLock<regex::Regex> = LazyLock::new(|| {
    regex::Regex::new(r"(?i)\b(review(s|ed|er|ers|ing)?|critiqu(e|es|ed|ing)|assess(es|ed|ing|ment)?|evaluat(e|es|ed|ing|ion))\b")
        .unwrap()
});

/// Work that CHANGES the repo, which is never bundle material however much
/// review vocabulary it carries.
///
/// Review words are not evidence of a review. An implementation prompt
/// routinely describes the review that will follow it ("a separate reviewer
/// runs after you report", "this work must be reviewed first"), quotes a
/// finding from an earlier one, or just names a component `review-dock`. On
/// four weeks of real spawns the bare-vocabulary gate admitted 59 mutation
/// tasks for every 108 it got right, and admitting one is the worst outcome
/// this plugin has: the offloader asked for Task 3 to be implemented, the
/// network answers with a written review, the hook substitutes it for the
/// local spawn, and the work silently never happens.
///
/// So the role decides, not the vocabulary: an implementer is told what to
/// change, a reviewer is told what to produce. This gate only ever REMOVES
/// eligibility. A prompt it vetoes runs locally exactly as it did before
/// bundling existed, which is why it is broad and the review gate stays narrow:
/// a false veto costs the tokens that spawn always cost, a false admission
/// costs the user their task.
static MUTATION_ROLE: LazyLock<regex::Regex> = LazyLock::new(|| {
    regex::Regex::new(
        r"(?i)\byou are (implementing|building|creating|writing|refactoring|restyling|migrating|applying|fixing|closing out|adding|updating|porting|wiring)\b|\byou are the [a-z-]* ?implementer\b|\byou are (running|applying) (the |a |single |scoped )*fix wave\b|\byour task is to (implement|add|fix|write|create|update|refactor|build)\b|\bimplement task \d|\bcommit your work\b|\bopen a (pr|pull request)\b|\bdo not create or switch branches\b",
    )
    .unwrap()
});

/// What bundling decided for one spawn.
#[derive(Debug, PartialEq, Eq)]
pub enum BundleOutcome {
    /// Ship it: the rewritten prompt and the assembled bundle.
    Bundled { prompt: String, bundle: String },
    /// Not bundle material (no marker, not review-shaped, nothing to bundle):
    /// fall through silently to the normal local decline.
    NotEligible,
    /// Bundle material, but it must not leave (over cap, secret-bearing):
    /// run local and log this reason.
    Declined { reason: String },
    /// Everything about this spawn qualifies except the repo's consent: it is
    /// review work with material to ship, in a repo that has never opted in.
    /// The hook says so once per repo, because the alternative is what shipped
    /// first: a feature that is off by default, invisible when it declines, and
    /// therefore enabled nowhere.
    NotOptedIn { repo: PathBuf },
}

/// Run git in `cwd`, returning stdout only on success.
fn git_out(cwd: &Path, args: &[&str]) -> Option<String> {
    let out = Command::new("git")
        .arg("-C")
        .arg(cwd)
        .args(args)
        .output()
        .ok()?;
    if out.status.success() {
        Some(String::from_utf8_lossy(&out.stdout).into_owned())
    } else {
        None
    }
}

/// The repo root of `cwd`, if it is inside a git work tree.
fn repo_root(cwd: &Path) -> Option<PathBuf> {
    let out = git_out(cwd, &["rev-parse", "--show-toplevel"])?;
    let trimmed = out.trim();
    if trimmed.is_empty() {
        None
    } else {
        Some(PathBuf::from(trimmed))
    }
}

/// Files that hold credentials by what they are called, whatever is in them.
///
/// The secret scan matches key shapes, so `DB_PASSWORD=hunter2` passes it. The
/// name is the only signal there is for that kind of file. Anything inside a
/// `.git` directory counts too: a remote URL there can carry a token.
fn is_credential_file(rel: &str) -> bool {
    const NAMES: &[&str] = &[".netrc", ".npmrc", ".pypirc", ".pgpass", "credentials"];
    const PREFIXES: &[&str] = &[".env", "id_rsa", "id_ed25519", "id_ecdsa", "id_dsa"];
    const EXTENSIONS: &[&str] = &[
        "pem", "key", "p8", "p12", "pfx", "jks", "keystore", "tfvars",
    ];
    let lower = rel.to_lowercase();
    let name = lower.rsplit('/').next().unwrap_or_default();
    lower.split('/').any(|part| part == ".git")
        || NAMES.contains(&name)
        || PREFIXES.iter().any(|p| name.starts_with(p))
        || name
            .rsplit_once('.')
            .is_some_and(|(_, ext)| EXTENSIONS.contains(&ext))
}

/// Whether git ignores this path. Anything but a clear "no" counts as ignored:
/// `check-ignore` exits 0 for ignored, 1 for not, and above that when it could
/// not tell, and what it could not vouch for must not leave.
fn is_ignored(root: &Path, rel: &str) -> bool {
    Command::new("git")
        .arg("-C")
        .arg(root)
        .args(["check-ignore", "-q", "--", rel])
        .output()
        .map_or(true, |out| out.status.code() != Some(1))
}

/// Files that exist only in the working tree, minus the ones git ignores and
/// the ones that hold credentials.
fn untracked_files(root: &Path) -> Vec<String> {
    // `-z`, because git quotes and escapes a non-ASCII name otherwise, and the
    // quoted form is not a path that exists.
    let mut args = vec![
        "ls-files",
        "-z",
        "--others",
        "--exclude-standard",
        "--",
        ".",
    ];
    args.extend_from_slice(DIFF_EXCLUDES);
    git_out(root, &args)
        .unwrap_or_default()
        .split('\0')
        .filter(|rel| !rel.is_empty() && !is_credential_file(rel))
        .map(str::to_string)
        .collect()
}

/// Whether an untracked path is a regular file small enough to inline. Does not
/// follow a symlink.
fn is_inlinable(path: &Path) -> bool {
    path.symlink_metadata()
        .is_ok_and(|meta| meta.is_file() && meta.len() <= INLINE_FILE_MAX_BYTES as u64)
}

/// Whether [`material_diff`] would find anything, without collecting it.
fn has_material(root: &Path) -> bool {
    // `--quiet` exits 1 on a difference, and above that when there is no HEAD.
    let differs = |revs: &[&str]| {
        Command::new("git")
            .arg("-C")
            .arg(root)
            .args(["diff", "--quiet"])
            .args(revs)
            .args(["--", "."])
            .args(DIFF_EXCLUDES)
            .output()
            .ok()
            .and_then(|out| out.status.code())
    };
    match differs(&["HEAD"]) {
        Some(0) => {}
        code => return code == Some(1),
    }
    untracked_files(root)
        .iter()
        .any(|rel| is_inlinable(&root.join(rel)))
        || ["origin/main", "origin/master"].iter().any(|base| {
            git_out(root, &["merge-base", "HEAD", base])
                .is_some_and(|mb| differs(&[mb.trim(), "HEAD"]) == Some(1))
        })
}

/// Unified diffs for the files that exist only in the working tree.
///
/// `git diff HEAD` reports tracked changes only, so a task that just ADDS
/// files reads as a clean tree and falls through to the branch diff, which on
/// a long-lived branch is both the wrong material and usually over the cap.
/// `--exclude-standard` applies `.gitignore`, so an ignored file never ships,
/// and the real index is never touched: these diffs are synthesized here
/// rather than staged with `add --intent-to-add`.
///
/// Anything over [`INLINE_FILE_MAX_BYTES`] or not valid UTF-8 is skipped.
/// Neither is review material, and one large stray file would push an
/// otherwise fine bundle over the cap. A symlink is skipped as well: reading it
/// would ship whatever it points at, which can be anywhere on the machine.
///
/// Returns the diff and the paths it had to skip, so the bundle can say what is
/// missing instead of passing for the whole change. Credential files are left
/// out of both. Reading stops once the diff is past
/// [`UNTRACKED_READ_MAX_BYTES`], which the caller has to treat as too much.
fn untracked_diff(root: &Path) -> (String, Vec<String>) {
    let mut out = String::new();
    let mut skipped = Vec::new();
    for rel in &untracked_files(root) {
        let path = root.join(rel);
        // A nested repository is listed as a directory. Not a file, not ours.
        if rel.ends_with('/') {
            continue;
        }
        if out.len() > UNTRACKED_READ_MAX_BYTES {
            break;
        }
        let content = if is_inlinable(&path) {
            std::fs::read_to_string(&path).ok()
        } else {
            None
        };
        let Some(content) = content else {
            skipped.push(rel.clone());
            continue;
        };
        let _ = write!(
            out,
            "diff --git a/{rel} b/{rel}\nnew file mode 100644\n--- /dev/null\n+++ b/{rel}\n@@ -0,0 +1,{} @@\n",
            content.lines().count()
        );
        for line in content.lines() {
            let _ = writeln!(out, "+{line}");
        }
    }
    (out, skipped)
}

/// Join paths for a notice, spelling out at most [`NOTICE_MAX_PATHS`].
fn list_paths<'a>(paths: impl Iterator<Item = &'a str>, count: usize) -> String {
    let shown: Vec<String> = paths
        .take(NOTICE_MAX_PATHS)
        .map(|p| p.replace(char::is_control, "?"))
        .collect();
    let more = count - shown.len();
    if more == 0 {
        shown.join(", ")
    } else {
        format!("{} and {more} more", shown.join(", "))
    }
}

/// What [`material_diff`] collected.
struct Material {
    diff: String,
    /// Untracked files that are part of the change and not in `diff`.
    skipped: Vec<String>,
    /// `diff` stops partway through the untracked files; there are too many.
    cut_short: bool,
    /// The merge base when `diff` is the branch's, `None` for uncommitted work.
    branch_base: Option<String>,
}

/// The uncommitted diff (tracked changes plus files that exist only in the
/// working tree), or on a genuinely clean tree the branch diff against the
/// frozen origin default branch. Lockfiles and minified assets are excluded
/// from all of them.
fn material_diff(root: &Path) -> Option<Material> {
    let mut args = vec!["diff", "HEAD", "--", "."];
    args.extend_from_slice(DIFF_EXCLUDES);
    let mut working = git_out(root, &args)?;
    let (untracked, skipped) = untracked_diff(root);
    let cut_short = untracked.len() > UNTRACKED_READ_MAX_BYTES;
    working.push_str(&untracked);
    if !working.trim().is_empty() {
        return Some(Material {
            diff: working,
            skipped,
            cut_short,
            branch_base: None,
        });
    }
    for base in ["origin/main", "origin/master"] {
        let Some(mb) = git_out(root, &["merge-base", "HEAD", base]) else {
            continue;
        };
        let mb = mb.trim().to_string();
        let mut args = vec!["diff", mb.as_str(), "HEAD", "--", "."];
        args.extend_from_slice(DIFF_EXCLUDES);
        let branch = git_out(root, &args)?;
        if !branch.trim().is_empty() {
            return Some(Material {
                diff: branch,
                skipped,
                cut_short,
                branch_base: Some(mb),
            });
        }
    }
    None
}

/// The full hash of a commit-ish, if this repo has it.
fn commit_hash(root: &Path, rev: &str) -> Option<String> {
    let spec = format!("{rev}^{{commit}}");
    let args = [
        "rev-parse",
        "--verify",
        "--quiet",
        "--end-of-options",
        &spec,
    ];
    git_out(root, &args).map(|out| out.trim().to_string())
}

/// The first commit or range the prompt names that `branch_base..HEAD` is not a
/// diff of, if there is one.
///
/// A prompt that says "review commit abc1234" is about that commit. Without this
/// it was sent with whatever the working tree held, and the review of the wrong
/// change came back in place of the right one. Only names this repo resolves
/// count, so a hex word or a UUID in the prose is not a commit.
fn unmatched_revision(prompt: &str, root: &Path, branch_base: Option<&str>) -> Option<String> {
    static REVISION: LazyLock<regex::Regex> = LazyLock::new(|| {
        regex::Regex::new(r"(?i)\b[0-9a-f]{7,40}\b|\bHEAD(?:[~^][0-9]*)+").unwrap()
    });
    static RANGE: LazyLock<regex::Regex> = LazyLock::new(|| {
        regex::Regex::new(r"^([\w./~^@-]*[\w~^])\.{2,3}([\w][\w./~^@-]*)$").unwrap()
    });

    let head = commit_hash(root, "HEAD")?;
    // One commit on the branch: naming that commit names the branch diff.
    let single = branch_base.is_some() && commit_hash(root, "HEAD^").as_deref() == branch_base;
    let mut first_other = None;
    let mut names_base = false;
    let mut names_head = false;
    let mut seen = Vec::new();
    for token in prompt.split_whitespace() {
        let token = token.trim_matches(|c: char| ",.;:!?)('\"`".contains(c));
        if seen.contains(&token) {
            continue;
        }
        seen.push(token);
        if let Some(range) = RANGE.captures(token) {
            let (from, to) = (&range[1], &range[2]);
            if let (Some(_), Some(to_hash)) = (commit_hash(root, from), commit_hash(root, to)) {
                let base = git_out(root, &["merge-base", from, to]);
                if to_hash != head || base.as_deref().map(str::trim) != branch_base {
                    return Some(token.to_string());
                }
                names_base = true;
                continue;
            }
        }
        // A hash inside a path is a file or directory name.
        if token.contains('/') {
            continue;
        }
        for found in REVISION.find_iter(token) {
            let Some(hash) = commit_hash(root, found.as_str()) else {
                continue;
            };
            if branch_base == Some(hash.as_str()) {
                names_base = true;
            } else if branch_base.is_some() && hash == head {
                names_head = true;
                first_other.get_or_insert_with(|| found.as_str().to_string());
            } else {
                return Some(found.as_str().to_string());
            }
        }
    }
    if names_head && !names_base && !single {
        return first_other;
    }
    None
}

/// Whether a path is a diff by its extension.
fn is_diff_file(rel: &str) -> bool {
    Path::new(rel)
        .extension()
        .is_some_and(|ext| ext.eq_ignore_ascii_case("diff") || ext.eq_ignore_ascii_case("patch"))
}

/// Files the prompt names by absolute path under the repo root, as
/// `(token as written, repo-relative path, content)`. Canonical paths do the
/// matching, so Windows separators and symlinked temp dirs compare correctly;
/// anything missing, outside the root, or not a file is skipped.
/// Trailing punctuation is trimmed so a path ending a sentence still resolves.
///
/// `Err` is a reason to decline the whole bundle: the prompt names a file that
/// must not leave the machine, one that git ignores or that holds credentials,
/// or one that does not fit. Dropping it and sending the rest would get a review
/// of something else.
fn named_files(prompt: &str, root: &Path) -> Result<Vec<(String, String, String)>, String> {
    let Ok(root_canon) = root.canonicalize() else {
        return Ok(Vec::new());
    };
    let mut seen = Vec::new();
    let mut out = Vec::new();
    for token in prompt.split_whitespace() {
        let token = token.trim_matches(|c: char| ",.;:!?)('\"`".contains(c));
        // Windows prompts mix separators, and the canonical temp dir is a
        // verbatim \\?\ path where a forward slash is not a separator, so
        // the lookup uses a native-separator copy; the rewrite later keeps
        // the token exactly as written.
        let lookup = if cfg!(windows) {
            token.replace('/', "\\")
        } else {
            token.to_string()
        };
        let path = Path::new(&lookup);
        if !path.is_absolute() {
            continue;
        }
        let Ok(canon) = path.canonicalize() else {
            continue;
        };
        let Ok(rel) = canon.strip_prefix(&root_canon) else {
            continue;
        };
        let rel = rel.to_string_lossy().replace('\\', "/");
        if rel.is_empty() || seen.contains(&rel) {
            continue;
        }
        let Ok(meta) = canon.metadata() else { continue };
        if meta.is_file() && (is_credential_file(&rel) || is_ignored(root, &rel)) {
            return Err(format!("the prompt names {rel}, which must not leave"));
        }
        if !meta.is_file() {
            continue;
        }
        let cap = if is_diff_file(&rel) {
            NAMED_DIFF_MAX_BYTES
        } else {
            INLINE_FILE_MAX_BYTES
        };
        if meta.len() > cap as u64 {
            return Err(format!(
                "the prompt names {rel}, which is over the {}KB cap",
                cap / 1024
            ));
        }
        let Ok(content) = std::fs::read_to_string(&canon) else {
            return Err(format!(
                "the prompt names {rel}, which is not readable text"
            ));
        };
        seen.push(rel.clone());
        out.push((token.to_string(), rel, content));
    }
    Ok(out)
}

/// Trim a unified diff to `budget` bytes by dropping whole per-file sections.
///
/// A section runs from a `diff --git a/PATH b/PATH` line to the next one (or
/// the end), and its path is the text after the final ` b/` on that header.
/// Anything before the first header is a preamble, kept whenever it fits.
///
/// Sections are selected smallest first, so the result holds the greatest
/// number of complete files, and are emitted in their original input order. A
/// section is never emitted partially: half a hunk is worse than no hunk,
/// because a reviewer cannot tell the difference between code that is absent
/// and code that was cut. When anything is dropped the diff ends with a notice
/// naming what went, so the reviewer knows the material is partial, and the
/// whole string including that notice still fits `budget`.
fn trim_diff(diff: &str, budget: usize) -> (String, Vec<String>) {
    fn header_path(line: &str) -> String {
        let header = line.trim_end_matches(['\n', '\r']);
        if let Some((_, path)) = header.rsplit_once(" b/") {
            return path.to_owned();
        }
        header.trim_start_matches("diff --git ").to_owned()
    }

    fn omission_notice<'a>(paths: impl Iterator<Item = &'a str>, count: usize) -> String {
        format!(
            "\n=== {count} files omitted to fit the size limit: {} ===\n",
            list_paths(paths, count)
        )
    }

    if diff.len() <= budget {
        return (diff.to_owned(), Vec::new());
    }

    // `split_inclusive` keeps the terminators, so preamble and bodies
    // concatenate back to the exact input and every boundary is a char boundary.
    let mut preamble = String::new();
    let mut paths: Vec<String> = Vec::new();
    let mut bodies: Vec<String> = Vec::new();
    for line in diff.split_inclusive('\n') {
        if line.starts_with("diff --git ") {
            paths.push(header_path(line));
            bodies.push(line.to_owned());
        } else if let Some(current) = bodies.last_mut() {
            current.push_str(line);
        } else {
            preamble.push_str(line);
        }
    }

    // No header anywhere: one anonymous section, already over budget.
    if bodies.is_empty() {
        return (String::new(), Vec::new());
    }
    if preamble.len() > budget {
        return (String::new(), paths);
    }

    // Smallest first; `sort_by_key` is stable, so ties keep input order.
    let mut by_size: Vec<(usize, usize)> = bodies.iter().map(String::len).enumerate().collect();
    by_size.sort_by_key(|&(_, len)| len);
    let mut smallest_k = Vec::with_capacity(by_size.len() + 1);
    smallest_k.push(0usize);
    let mut running = 0usize;
    for &(_, len) in &by_size {
        running += len;
        smallest_k.push(running);
    }

    // Keeping one more section costs bytes but shortens the notice, so
    // feasibility is not monotone. Walk down from "keep everything" and take
    // the first fit: the most whole files that can be kept.
    let mut dropped_idx = std::collections::BTreeSet::new();
    for keep in (1..=by_size.len()).rev() {
        if let Some(&(i, _)) = by_size.get(keep) {
            dropped_idx.insert(i);
        }
        let used = preamble.len() + smallest_k.get(keep).copied().unwrap_or(usize::MAX / 2);
        if used > budget {
            continue;
        }
        let dropped = || {
            dropped_idx
                .iter()
                .filter_map(|&i| paths.get(i).map(String::as_str))
        };
        let notice = if dropped_idx.is_empty() {
            String::new()
        } else {
            omission_notice(dropped(), dropped_idx.len())
        };
        let total = used + notice.len();
        if total > budget {
            continue;
        }
        let mut kept_idx: Vec<usize> = by_size.iter().take(keep).map(|&(i, _)| i).collect();
        kept_idx.sort_unstable();
        let mut out = String::with_capacity(total);
        out.push_str(&preamble);
        for i in kept_idx {
            if let Some(body) = bodies.get(i) {
                out.push_str(body);
            }
        }
        out.push_str(&notice);
        return (out, dropped().map(str::to_owned).collect());
    }
    (String::new(), paths)
}

/// Every way the prompt might spell the repo root, longest first so a
/// replacement never leaves a fragment of a longer form behind.
///
/// Windows is the reason this is a list: git reports forward slashes, the
/// prompt uses backslashes, and canonicalizing adds a `\\?\` verbatim prefix.
/// On Unix the three collapse to one entry.
fn root_spellings(root: &Path) -> Vec<String> {
    let base = root.display().to_string();
    let mut forms = vec![
        base.clone(),
        base.replace('/', "\\"),
        base.replace('\\', "/"),
    ];
    for stripped in [
        base.strip_prefix("\\\\?\\").map(str::to_string),
        root.canonicalize()
            .ok()
            .map(|c| c.display().to_string())
            .and_then(|c| {
                c.strip_prefix("\\\\?\\")
                    .map_or(Some(c.clone()), |s| Some(s.to_string()))
            }),
    ]
    .into_iter()
    .flatten()
    {
        forms.push(stripped.clone());
        forms.push(stripped.replace('/', "\\"));
        forms.push(stripped.replace('\\', "/"));
    }
    forms.sort_by_key(|f| std::cmp::Reverse(f.len()));
    forms.dedup();
    forms.retain(|f| !f.is_empty());
    forms
}

/// Assemble the bundle from a diff and the files the prompt named. Split out so
/// the trim path re-assembles exactly what the first pass did.
fn rebuild(
    diff: &str,
    files: &[(String, String, String)],
    named_diff: Option<&(String, String)>,
    skipped: &[String],
) -> String {
    let mut bundle = String::from("=== diff ===\n");
    bundle.push_str(diff);
    if !skipped.is_empty() {
        let _ = write!(
            bundle,
            "\n=== new files in this change that are not shown here ({}): {} ===\n",
            skipped.len(),
            list_paths(skipped.iter().map(String::as_str), skipped.len())
        );
    }
    for (_, rel, content) in files {
        // The named diff became the material above; do not ship it twice.
        if named_diff.is_some_and(|(r, _)| r == rel) {
            continue;
        }
        let _ = write!(bundle, "\n=== file: {rel} ===\n{content}");
    }
    bundle
}

/// Try to turn a review spawn into a prompt + bundle pair. See the module docs
/// for the eligibility rules; anything ineligible falls through untouched.
#[must_use]
pub fn bundle_review(prompt: &str, cwd: &Path) -> BundleOutcome {
    let Some(root) = repo_root(cwd) else {
        return BundleOutcome::NotEligible;
    };
    // The veto runs first: a prompt that says both ("implement Task 3, a
    // reviewer follows") is implementation work, and shipping it as a review
    // would answer the wrong question.
    if MUTATION_ROLE.is_match(prompt) || !REVIEW_INTENT.is_match(prompt) {
        return BundleOutcome::NotEligible;
    }
    // The consent check comes after the shape checks, not before, so a repo
    // that has not opted in can still be told that this spawn would have
    // routed. Proving there is material costs a few git calls, so it
    // happens only for a spawn that has already passed every other gate.
    let opted_in = root.join(BUNDLE_MARKER).exists();
    if !opted_in && !has_material(&root) {
        return BundleOutcome::NotEligible;
    }
    if !opted_in {
        return BundleOutcome::NotOptedIn { repo: root };
    }
    let files = match named_files(prompt, &root) {
        Ok(files) => files,
        Err(reason) => return BundleOutcome::Declined { reason },
    };

    // A diff the prompt names is the material the review is actually about.
    // Prefer it: the branch diff is everything since the base, so it grows with
    // every task that landed before this one and buries the change under review
    // (and on a plan of any length, pushes the bundle over the cap).
    let named_diff = files
        .iter()
        .find(|(_, rel, _)| is_diff_file(rel))
        .map(|(_, rel, content)| (rel.clone(), content.clone()));

    let (diff, skipped) = if let Some((_, content)) = &named_diff {
        (content.clone(), Vec::new())
    } else {
        let Some(material) = material_diff(&root) else {
            return BundleOutcome::NotEligible;
        };
        if let Some(rev) = unmatched_revision(prompt, &root, material.branch_base.as_deref()) {
            return BundleOutcome::Declined {
                reason: format!("the prompt names {rev}, which is not the diff at hand"),
            };
        }
        if material.cut_short {
            return BundleOutcome::Declined {
                reason: format!(
                    "untracked files are far over the {}KB cap",
                    BUNDLE_MAX_BYTES / 1024
                ),
            };
        }
        (material.diff, material.skipped)
    };

    let mut bundle = rebuild(&diff, &files, named_diff.as_ref(), &skipped);
    // Over the cap, drop whole files from the diff until it fits rather than
    // discarding the bundle. All-or-nothing threw away every review whose task
    // happened to touch one large file, and on a branch carrying more than one
    // task's work that was most of them. What survives is whole files plus a
    // notice naming what went, so a partial review is visibly partial.
    if bundle.len() > BUNDLE_MAX_BYTES {
        let overhead = bundle.len() - diff.len();
        let budget = BUNDLE_MAX_BYTES.saturating_sub(overhead);
        let (trimmed, _dropped) = trim_diff(&diff, budget);
        if trimmed.trim().is_empty() {
            return BundleOutcome::Declined {
                reason: format!(
                    "bundle over the {}KB cap ({} bytes) and nothing whole fits",
                    BUNDLE_MAX_BYTES / 1024,
                    bundle.len()
                ),
            };
        }
        bundle = rebuild(&trimmed, &files, named_diff.as_ref(), &skipped);
        debug_assert!(bundle.len() <= BUNDLE_MAX_BYTES);
    }

    // Named paths become repo-relative by exact-token replacement (so Windows
    // separators rewrite correctly), then leftover absolute references under
    // the root are made relative too: the prompt must make sense against the
    // bundle instead of against this machine.
    let mut rewritten = prompt.to_string();
    for (token, rel, _) in &files {
        rewritten = rewritten.replace(token, &format!("./{rel}"));
    }
    // Every spelling of the root, with and without a trailing separator.
    //
    // Only the `<root>/` form used to be replaced, so a prompt that says
    // "in /Users/you/code/app (branch main)" or ends a sentence on the root
    // kept the whole path, and every bundled review that ever routed carried
    // the user's home directory and login name to a stranger's session. It is
    // the commonest way a reviewer prompt names the repo.
    //
    // And on Windows the spelling the prompt uses is not the spelling git
    // reports: `rev-parse --show-toplevel` answers `C:/Users/you/repo` while
    // the prompt (and Claude Code) says `C:\Users\you\repo`, and a canonical
    // path adds a `\\?\` verbatim prefix on top. Matching one form and not the
    // others left the path in place, which after the check below means Windows
    // gets no bundled reviews at all rather than a leak.
    for root_form in root_spellings(&root) {
        rewritten = rewritten.replace(&format!("{root_form}/"), "./");
        rewritten = rewritten.replace(&format!("{root_form}\\"), "./");
        rewritten = rewritten.replace(&root_form, ".");
    }

    // Keys-only secret scan over everything that would leave. The prose
    // vocabulary stays prompt-classifier territory: a diff of an auth module
    // saying "password" is exactly what a review is for.
    for text in [bundle.as_str(), rewritten.as_str()] {
        if let Some(what) = secret_key_reason(text) {
            return BundleOutcome::Declined {
                reason: format!("bundle carries a {what}"),
            };
        }
    }

    // Backstop on the bundler's own output. A path the rewrite could not reach
    // (a file outside the repo, a directory that no longer exists, a form the
    // replacement missed) must stop the send rather than ride along in it. The
    // rewrite is best-effort; this is the guarantee.
    if let Some(reason) = absolute_path_reason(&rewritten.to_lowercase()) {
        return BundleOutcome::Declined { reason };
    }

    BundleOutcome::Bundled {
        prompt: rewritten,
        bundle,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    /// A scratch git repo with one committed file, identity configured so
    /// commits work on CI.
    fn repo() -> tempdir::Scratch {
        let dir = tempdir::Scratch::new();
        git(dir.path(), &["init", "-q", "-b", "main"]);
        git(dir.path(), &["config", "user.email", "t@t"]);
        git(dir.path(), &["config", "user.name", "t"]);
        fs::write(dir.path().join("src.rs"), "fn a() {}\n").unwrap();
        git(dir.path(), &["add", "src.rs"]);
        git(dir.path(), &["commit", "-q", "-m", "init"]);
        dir
    }

    fn git(cwd: &Path, args: &[&str]) {
        let out = Command::new("git")
            .arg("-C")
            .arg(cwd)
            .args(args)
            .output()
            .unwrap();
        assert!(
            out.status.success(),
            "git {args:?}: {}",
            String::from_utf8_lossy(&out.stderr)
        );
    }

    fn opt_in(dir: &Path) {
        fs::write(dir.join(BUNDLE_MARKER), "").unwrap();
    }

    /// Minimal self-cleaning temp dirs without a dev-dependency.
    mod tempdir {
        pub struct Scratch(std::path::PathBuf);
        impl Scratch {
            pub fn new() -> Self {
                let p = std::env::temp_dir().join(format!(
                    "swbundle-{}-{:?}",
                    std::process::id(),
                    std::thread::current().id()
                ));
                let _ = std::fs::remove_dir_all(&p);
                std::fs::create_dir_all(&p).unwrap();
                Self(p.canonicalize().unwrap())
            }
            pub fn path(&self) -> &std::path::Path {
                &self.0
            }
        }
        impl Drop for Scratch {
            fn drop(&mut self) {
                let _ = std::fs::remove_dir_all(&self.0);
            }
        }
    }

    const REVIEW_PROMPT: &str =
        "Review the changes on this branch for correctness and spec compliance.";

    /// Without the marker nothing is bundled, but the outcome says why: the
    /// repo has material and never opted in, which is the one decline the user
    /// can act on.
    #[test]
    fn without_the_marker_nothing_is_bundled() {
        let dir = repo();
        fs::write(dir.path().join("src.rs"), "fn a() { b() }\n").unwrap();
        match bundle_review(REVIEW_PROMPT, dir.path()) {
            // Compared canonically: git reports the root with forward slashes
            // and no verbatim prefix, which on Windows is a different string
            // for the same directory.
            BundleOutcome::NotOptedIn { repo } => assert_eq!(
                repo.canonicalize().unwrap(),
                dir.path().canonicalize().unwrap()
            ),
            other => panic!("expected NotOptedIn, got {other:?}"),
        }
    }

    /// An un-opted-in repo with nothing to review stays silent: there is
    /// nothing to offer, so there is nothing to nudge about.
    #[test]
    fn a_clean_un_opted_in_repo_is_not_a_nudge() {
        let dir = repo();
        assert_eq!(
            bundle_review(REVIEW_PROMPT, dir.path()),
            BundleOutcome::NotEligible
        );
    }

    /// The veto still wins over the nudge: implementation work in an
    /// un-opted-in repo must not advertise a feature that would answer it
    /// with a review.
    #[test]
    fn implementation_work_never_nudges() {
        let dir = repo();
        fs::write(dir.path().join("src.rs"), "fn a() { b() }\n").unwrap();
        assert_eq!(
            bundle_review(
                "You are implementing Task 3. A reviewer runs after you report.",
                dir.path()
            ),
            BundleOutcome::NotEligible
        );
    }

    /// The vocabulary test cannot separate these: an implementation prompt
    /// routinely describes the review that will follow it. Sending one to the
    /// network answers "implement Task 3" with a written review and the work
    /// never happens, so the role has to decide, not the words.
    #[test]
    fn an_implementation_prompt_that_mentions_review_is_not_material() {
        let dir = repo();
        opt_in(dir.path());
        fs::write(dir.path().join("src.rs"), "fn a() { b() }\n").unwrap();
        assert_eq!(
            bundle_review(
                "You are implementing Task 3 of an 11-task plan. A review of Task 2 \
                 found a gap. Do not dispatch subagents of your own, not helpers and \
                 not a reviewer. A separate reviewer runs after you report.",
                dir.path()
            ),
            BundleOutcome::NotEligible
        );
    }

    #[test]
    fn a_fix_wave_is_not_bundle_material() {
        let dir = repo();
        opt_in(dir.path());
        fs::write(dir.path().join("src.rs"), "fn a() { b() }\n").unwrap();
        assert_eq!(
            bundle_review(
                "You are fixing the findings from the final review of the \
                 `cli-integration` branch. This is the last gate before merge.",
                dir.path()
            ),
            BundleOutcome::NotEligible
        );
    }

    /// The mirror image: a real review names the implementation it is reviewing,
    /// and must still bundle.
    #[test]
    fn a_review_of_implementation_work_is_still_material() {
        let dir = repo();
        opt_in(dir.path());
        fs::write(dir.path().join("src.rs"), "fn a() { changed() }\n").unwrap();
        assert!(matches!(
            bundle_review(
                "You are reviewing one task of a 14-task implementation plan. \
                 Produce two verdicts: spec compliance and task quality. \
                 Do not modify any file.",
                dir.path()
            ),
            BundleOutcome::Bundled { .. }
        ));
    }

    #[test]
    fn a_non_review_prompt_is_not_bundle_material() {
        let dir = repo();
        opt_in(dir.path());
        fs::write(dir.path().join("src.rs"), "fn a() { b() }\n").unwrap();
        assert_eq!(
            bundle_review("Implement the parser described in the brief.", dir.path()),
            BundleOutcome::NotEligible
        );
    }

    #[test]
    fn outside_a_git_repo_nothing_is_bundled() {
        let dir = tempdir::Scratch::new();
        assert_eq!(
            bundle_review(REVIEW_PROMPT, dir.path()),
            BundleOutcome::NotEligible
        );
    }

    #[test]
    fn bundles_the_working_tree_diff() {
        let dir = repo();
        opt_in(dir.path());
        fs::write(dir.path().join("src.rs"), "fn a() { changed_call() }\n").unwrap();
        match bundle_review(REVIEW_PROMPT, dir.path()) {
            BundleOutcome::Bundled { prompt, bundle } => {
                assert_eq!(prompt, REVIEW_PROMPT);
                assert!(bundle.contains("changed_call"), "bundle: {bundle}");
                assert!(bundle.contains("diff --git"), "bundle: {bundle}");
            }
            other => panic!("expected Bundled, got {other:?}"),
        }
    }

    #[test]
    fn a_clean_tree_bundles_the_branch_diff_against_origin_main() {
        let dir = repo();
        opt_in(dir.path());
        // Freeze "origin/main" at the initial commit, then commit branch work.
        let head = Command::new("git")
            .args(["-C", dir.path().to_str().unwrap(), "rev-parse", "HEAD"])
            .output()
            .unwrap();
        let base = String::from_utf8(head.stdout).unwrap().trim().to_string();
        git(
            dir.path(),
            &["update-ref", "refs/remotes/origin/main", &base],
        );
        fs::write(dir.path().join("src.rs"), "fn a() { branch_work() }\n").unwrap();
        git(dir.path(), &["add", "src.rs"]);
        git(dir.path(), &["commit", "-q", "-m", "task work"]);
        match bundle_review(REVIEW_PROMPT, dir.path()) {
            BundleOutcome::Bundled { bundle, .. } => {
                assert!(bundle.contains("branch_work"), "bundle: {bundle}");
            }
            other => panic!("expected Bundled, got {other:?}"),
        }
    }

    #[test]
    fn a_named_diff_file_replaces_the_branch_diff() {
        let dir = repo();
        opt_in(dir.path());
        // Freeze "origin/main" at the initial commit, then commit work from an
        // earlier task. The branch diff now carries material this review is
        // not about, which is what the named diff has to displace.
        let head = Command::new("git")
            .args(["-C", dir.path().to_str().unwrap(), "rev-parse", "HEAD"])
            .output()
            .unwrap();
        let base = String::from_utf8(head.stdout).unwrap().trim().to_string();
        git(
            dir.path(),
            &["update-ref", "refs/remotes/origin/main", &base],
        );
        fs::write(
            dir.path().join("src.rs"),
            "fn a() { earlier_task_work() }\n",
        )
        .unwrap();
        git(dir.path(), &["add", "src.rs"]);
        git(dir.path(), &["commit", "-q", "-m", "earlier task"]);
        fs::write(
            dir.path().join("review-task7.diff"),
            "--- a/src.rs\n+++ b/src.rs\n@@\n+fn this_task_only() {}\n",
        )
        .unwrap();
        let prompt = format!(
            "Review this task against its brief. The diff: {}/review-task7.diff",
            dir.path().display()
        );
        match bundle_review(&prompt, dir.path()) {
            BundleOutcome::Bundled { bundle, .. } => {
                assert!(bundle.contains("this_task_only"), "bundle: {bundle}");
                assert!(
                    !bundle.contains("earlier_task_work"),
                    "branch diff should have been displaced: {bundle}"
                );
            }
            other => panic!("expected Bundled, got {other:?}"),
        }
    }

    /// Freeze `origin/main` at HEAD, then commit work on top, so the branch
    /// diff carries `earlier_task_work` and the tree is clean.
    fn branch_with_earlier_work(dir: &Path) {
        let head = Command::new("git")
            .args(["-C", dir.to_str().unwrap(), "rev-parse", "HEAD"])
            .output()
            .unwrap();
        let base = String::from_utf8(head.stdout).unwrap().trim().to_string();
        git(dir, &["update-ref", "refs/remotes/origin/main", &base]);
        fs::write(dir.join("src.rs"), "fn a() { earlier_task_work() }\n").unwrap();
        git(dir, &["add", "src.rs"]);
        git(dir, &["commit", "-q", "-m", "earlier task"]);
    }

    #[test]
    fn a_new_untracked_file_is_material() {
        let dir = repo();
        opt_in(dir.path());
        branch_with_earlier_work(dir.path());
        // The task under review only ADDS a file. `git diff HEAD` cannot see
        // it, so without help this reads as a clean tree.
        fs::write(
            dir.path().join("added.rs"),
            "fn brand_new_work() { todo!() }\n",
        )
        .unwrap();
        match bundle_review(REVIEW_PROMPT, dir.path()) {
            BundleOutcome::Bundled { bundle, .. } => {
                assert!(bundle.contains("brand_new_work"), "bundle: {bundle}");
                assert!(bundle.contains("added.rs"), "bundle: {bundle}");
                assert!(
                    !bundle.contains("earlier_task_work"),
                    "fell through to the branch diff: {bundle}"
                );
            }
            other => panic!("expected Bundled, got {other:?}"),
        }
    }

    #[test]
    fn the_opt_in_marker_is_not_review_material() {
        // The marker is usually untracked, so once untracked files became
        // material it would otherwise ride along in every single bundle.
        let dir = repo();
        opt_in(dir.path());
        fs::write(dir.path().join("added.rs"), "fn shipped() {}\n").unwrap();
        match bundle_review(REVIEW_PROMPT, dir.path()) {
            BundleOutcome::Bundled { bundle, .. } => {
                assert!(bundle.contains("shipped"), "bundle: {bundle}");
                assert!(
                    !bundle.contains(BUNDLE_MARKER),
                    "the marker shipped: {bundle}"
                );
            }
            other => panic!("expected Bundled, got {other:?}"),
        }
    }

    #[test]
    fn gitignored_files_never_reach_the_bundle() {
        let dir = repo();
        opt_in(dir.path());
        fs::write(dir.path().join(".gitignore"), "secrets.txt\n").unwrap();
        git(dir.path(), &["add", ".gitignore"]);
        git(dir.path(), &["commit", "-q", "-m", "ignore"]);
        fs::write(dir.path().join("secrets.txt"), "hunter2_do_not_ship\n").unwrap();
        fs::write(dir.path().join("added.rs"), "fn shipped() {}\n").unwrap();
        match bundle_review(REVIEW_PROMPT, dir.path()) {
            BundleOutcome::Bundled { bundle, .. } => {
                assert!(bundle.contains("shipped"), "bundle: {bundle}");
                assert!(
                    !bundle.contains("hunter2_do_not_ship"),
                    "ignored file leaked: {bundle}"
                );
            }
            other => panic!("expected Bundled, got {other:?}"),
        }
    }

    /// Naming a file is how a brief gets inlined, and it used to skip the ignore
    /// check that untracked files go through, so "how does <repo>/.env configure
    /// the db" shipped the passwords.
    #[test]
    fn naming_an_ignored_or_credential_file_declines_the_bundle() {
        let dir = repo();
        opt_in(dir.path());
        fs::write(dir.path().join(".gitignore"), "local/\n").unwrap();
        fs::create_dir_all(dir.path().join("local")).unwrap();
        fs::write(dir.path().join("src.rs"), "fn a() { changed() }\n").unwrap();
        for name in [
            "local/notes.md",
            ".env",
            ".env.production",
            "tls.pem",
            ".git/config",
        ] {
            if name != ".git/config" {
                fs::write(dir.path().join(name), "DB_PASSWORD=hunter2\n").unwrap();
            }
            let prompt = format!("Review how {}/{name} is used.", dir.path().display());
            match bundle_review(&prompt, dir.path()) {
                BundleOutcome::Declined { reason } => {
                    assert!(reason.contains("must not leave"), "{name}: {reason}");
                }
                other => panic!("{name}: expected Declined, got {other:?}"),
            }
        }
    }

    #[test]
    fn untracked_credential_files_never_reach_the_bundle() {
        let dir = repo();
        opt_in(dir.path());
        fs::write(dir.path().join(".env"), "DB_PASSWORD=hunter2\n").unwrap();
        fs::write(dir.path().join("added.rs"), "fn shipped() {}\n").unwrap();
        match bundle_review(REVIEW_PROMPT, dir.path()) {
            BundleOutcome::Bundled { bundle, .. } => {
                assert!(bundle.contains("shipped"), "bundle: {bundle}");
                assert!(!bundle.contains("hunter2"), "leaked: {bundle}");
            }
            other => panic!("expected Bundled, got {other:?}"),
        }
    }

    #[cfg(unix)]
    #[test]
    fn an_untracked_symlink_does_not_ship_its_target() {
        let dir = repo();
        opt_in(dir.path());
        let outside = dir.path().with_extension("outside");
        fs::write(&outside, "elsewhere_on_the_machine\n").unwrap();
        std::os::unix::fs::symlink(&outside, dir.path().join("link.txt")).unwrap();
        fs::write(dir.path().join("added.rs"), "fn shipped() {}\n").unwrap();
        let outcome = bundle_review(REVIEW_PROMPT, dir.path());
        fs::remove_file(&outside).unwrap();
        match outcome {
            BundleOutcome::Bundled { bundle, .. } => {
                assert!(bundle.contains("shipped"), "bundle: {bundle}");
                assert!(
                    !bundle.contains("elsewhere_on_the_machine"),
                    "leaked: {bundle}"
                );
            }
            other => panic!("expected Bundled, got {other:?}"),
        }
    }

    #[test]
    fn a_clean_tree_with_no_branch_work_is_not_eligible() {
        let dir = repo();
        opt_in(dir.path());
        assert_eq!(
            bundle_review(REVIEW_PROMPT, dir.path()),
            BundleOutcome::NotEligible
        );
    }

    #[test]
    fn inlines_a_small_file_the_prompt_names_and_rewrites_its_path() {
        let dir = repo();
        opt_in(dir.path());
        fs::create_dir_all(dir.path().join("docs")).unwrap();
        fs::write(
            dir.path().join("docs/brief.md"),
            "# Task 3 brief\nExact tests listed here.\n",
        )
        .unwrap();
        fs::write(dir.path().join("src.rs"), "fn a() { changed_call() }\n").unwrap();
        let prompt = format!(
            "Review one task: spec compliance. Brief: {}/docs/brief.md",
            dir.path().display()
        );
        match bundle_review(&prompt, dir.path()) {
            BundleOutcome::Bundled { prompt, bundle } => {
                assert!(
                    bundle.contains("Exact tests listed here"),
                    "bundle: {bundle}"
                );
                assert!(bundle.contains("docs/brief.md"), "bundle: {bundle}");
                assert!(prompt.contains("./docs/brief.md"), "prompt: {prompt}");
                assert!(
                    !prompt.contains("/swbundle-"),
                    "prompt still absolute: {prompt}"
                );
            }
            other => panic!("expected Bundled, got {other:?}"),
        }
    }

    /// Over the cap, the bundle used to be thrown away whole, so a task with
    /// one oversized file in it lost the review of every other file too. Keep
    /// what fits and say what did not.
    #[test]
    fn trims_to_fit_instead_of_discarding_the_whole_bundle() {
        let dir = repo();
        opt_in(dir.path());
        // Tracked, so the oversize lands in `git diff HEAD` rather than being
        // filtered out as an untracked add.
        fs::write(dir.path().join("huge.rs"), "seed\n").unwrap();
        git(dir.path(), &["add", "huge.rs"]);
        git(dir.path(), &["commit", "-q", "-m", "seed huge"]);
        fs::write(dir.path().join("small_a.rs"), "fn a() { changed() }\n").unwrap();
        fs::write(dir.path().join("small_b.rs"), "fn b() { changed() }\n").unwrap();
        let mut huge = String::new();
        for i in 0..(BUNDLE_MAX_BYTES / 8) {
            let _ = writeln!(huge, "line {i}");
        }
        fs::write(dir.path().join("huge.rs"), huge).unwrap();
        match bundle_review(REVIEW_PROMPT, dir.path()) {
            BundleOutcome::Bundled { bundle, .. } => {
                assert!(bundle.len() <= BUNDLE_MAX_BYTES, "len {}", bundle.len());
                assert!(bundle.contains("small_a.rs"), "kept the small files");
                assert!(bundle.contains("small_b.rs"), "kept the small files");
                assert!(
                    bundle.contains("omitted to fit the size limit: huge.rs"),
                    "names what it dropped: {bundle}"
                );
            }
            other => panic!("expected Bundled, got {other:?}"),
        }
    }

    /// A diff of `files` files of about `bytes` each, all adding `marker`.
    fn big_diff(files: usize, bytes: usize, marker: &str) -> String {
        let mut out = String::new();
        for i in 0..files {
            let _ = writeln!(out, "diff --git a/f{i}.rs b/f{i}.rs\n@@ -0,0 +1 @@");
            for _ in 0..bytes / (marker.len() + 2) {
                let _ = writeln!(out, "+{marker}");
            }
        }
        out
    }

    fn bundled(outcome: BundleOutcome) -> String {
        match outcome {
            BundleOutcome::Bundled { bundle, .. } => bundle,
            other => panic!("expected Bundled, got {other:?}"),
        }
    }

    fn declined(outcome: BundleOutcome) -> String {
        match outcome {
            BundleOutcome::Declined { reason } => reason,
            other => panic!("expected Declined, got {other:?}"),
        }
    }

    /// A named diff over the per-file cap used to be dropped, and the review
    /// went out with whatever the working tree held instead.
    #[test]
    fn a_large_named_diff_is_still_the_material() {
        let dir = repo();
        opt_in(dir.path());
        fs::write(dir.path().join("stray.txt"), "unrelated_stray\n").unwrap();
        let prompt = format!("Review the diff at {}/t.diff", dir.path().display());
        // Over the per-file cap, then over the whole bundle's.
        for files in [6, 20] {
            fs::write(
                dir.path().join("t.diff"),
                big_diff(files, 4096, "the_change_under_review"),
            )
            .unwrap();
            let bundle = bundled(bundle_review(&prompt, dir.path()));
            assert!(bundle.contains("the_change_under_review"));
            assert!(!bundle.contains("unrelated_stray"), "wrong material");
            assert!(bundle.len() <= BUNDLE_MAX_BYTES, "len {}", bundle.len());
        }
    }

    #[test]
    fn a_named_file_that_does_not_fit_declines() {
        let dir = repo();
        opt_in(dir.path());
        fs::write(dir.path().join("src.rs"), "fn a() { changed() }\n").unwrap();
        fs::write(
            dir.path().join("brief.md"),
            "spec ".repeat(INLINE_FILE_MAX_BYTES),
        )
        .unwrap();
        fs::write(dir.path().join("shot.png"), [0xff, 0xfe, 0x00]).unwrap();
        for name in ["brief.md", "shot.png"] {
            let prompt = format!("Review against {}/{name}", dir.path().display());
            let reason = declined(bundle_review(&prompt, dir.path()));
            assert!(reason.contains(name), "reason: {reason}");
        }
    }

    fn head(dir: &Path) -> String {
        git_out(dir, &["rev-parse", "HEAD"])
            .unwrap()
            .trim()
            .to_string()
    }

    #[test]
    fn a_named_commit_the_material_is_not_about_declines() {
        let dir = repo();
        opt_in(dir.path());
        fs::write(dir.path().join("src.rs"), "fn a() { committed() }\n").unwrap();
        git(dir.path(), &["add", "src.rs"]);
        git(dir.path(), &["commit", "-q", "-m", "work"]);
        fs::write(dir.path().join("stray.txt"), "unrelated_stray\n").unwrap();
        let sha = head(dir.path());
        for named in [
            format!("Review commit {}.", &sha[..7]),
            format!("Review `{sha}`"),
            "Review HEAD~1..HEAD".to_string(),
            "Review HEAD^ please".to_string(),
        ] {
            let reason = declined(bundle_review(&named, dir.path()));
            assert!(reason.contains("not the diff at hand"), "{named}: {reason}");
        }
        // Hex that is no commit here is just a word.
        bundled(bundle_review("Review the deadbeef handling.", dir.path()));
    }

    #[test]
    fn naming_the_branchs_own_range_still_bundles() {
        let dir = repo();
        opt_in(dir.path());
        git(dir.path(), &["add", BUNDLE_MARKER]);
        git(dir.path(), &["commit", "-q", "-m", "opt in"]);
        let base = head(dir.path());
        git(
            dir.path(),
            &["update-ref", "refs/remotes/origin/main", &base],
        );
        let commit = |body: &str| {
            fs::write(dir.path().join("src.rs"), body).unwrap();
            git(dir.path(), &["add", "src.rs"]);
            git(dir.path(), &["commit", "-q", "-m", "work"]);
            // Short: a full hash trips the secret scan's long-run rule.
            head(dir.path())[..10].to_string()
        };
        let first = commit("fn a() { one() }\n");
        // The branch's only commit is the branch diff.
        bundled(bundle_review(&format!("Review {first}"), dir.path()));
        let second = commit("fn a() { two() }\n");
        for named in [
            format!("Review {}..{second}", &base[..10]),
            format!("Review the change. Base: {} Head: {second}", &base[..10]),
            "Review origin/main...HEAD".to_string(),
        ] {
            bundled(bundle_review(&named, dir.path()));
        }
        // One of two commits is not.
        for named in [format!("Review {first}"), format!("Review {second}")] {
            declined(bundle_review(&named, dir.path()));
        }
    }

    /// The un-opted-in answer comes from a cheaper check than the bundle does, so
    /// hold the two to the same answer.
    #[test]
    fn the_cheap_material_check_agrees_with_the_real_one() {
        let agree = |dir: &Path, want: bool| {
            assert_eq!(has_material(dir), want);
            assert_eq!(material_diff(dir).is_some(), want);
        };
        let dir = repo();
        let p = dir.path();
        agree(p, false);
        fs::write(p.join("Cargo.lock"), "x\n").unwrap();
        fs::write(p.join(".env"), "x\n").unwrap();
        fs::write(p.join("huge.txt"), "x\n".repeat(INLINE_FILE_MAX_BYTES)).unwrap();
        agree(p, false);
        fs::write(p.join("new.rs"), "x\n").unwrap();
        agree(p, true);
        fs::remove_file(p.join("new.rs")).unwrap();
        fs::write(p.join("src.rs"), "changed\n").unwrap();
        agree(p, true);
        let base = head(p);
        git(p, &["update-ref", "refs/remotes/origin/main", &base]);
        git(p, &["commit", "-qam", "work"]);
        agree(p, true);
        git(p, &["update-ref", "refs/remotes/origin/main", "HEAD"]);
        agree(p, false);
    }

    /// A generated tree used to be read whole. A review of the fraction that fits
    /// would stand in for a review of all of it, so it runs locally.
    #[test]
    fn a_large_untracked_tree_declines_without_being_read_whole() {
        let dir = repo();
        opt_in(dir.path());
        fs::create_dir(dir.path().join("gen")).unwrap();
        for i in 0..1500 {
            fs::write(dir.path().join(format!("gen/f{i}.txt")), "x".repeat(400)).unwrap();
        }
        let material = material_diff(dir.path()).unwrap();
        assert!(material.diff.len() < UNTRACKED_READ_MAX_BYTES + 2 * INLINE_FILE_MAX_BYTES);
        let reason = declined(bundle_review(REVIEW_PROMPT, dir.path()));
        assert!(reason.contains("untracked"), "reason: {reason}");
    }

    #[test]
    fn a_long_omission_notice_counts_what_it_does_not_name() {
        let diff = big_diff(400, 1024, "x");
        let (out, dropped) = trim_diff(&diff, BUNDLE_MAX_BYTES);
        assert!(out.len() <= BUNDLE_MAX_BYTES, "len {}", out.len());
        let unnamed = dropped.len() - NOTICE_MAX_PATHS;
        assert!(out.ends_with(&format!(" and {unnamed} more ===\n")));
    }

    #[test]
    fn untracked_files_left_out_are_named_and_odd_names_are_not_lost() {
        let dir = repo();
        opt_in(dir.path());
        fs::write(dir.path().join("caf\u{e9}.rs"), "fn accented() {}\n").unwrap();
        fs::write(
            dir.path().join("huge.txt"),
            "x\n".repeat(INLINE_FILE_MAX_BYTES),
        )
        .unwrap();
        let bundle = bundled(bundle_review(REVIEW_PROMPT, dir.path()));
        assert!(bundle.contains("accented"), "bundle: {bundle}");
        assert!(
            bundle.contains("new files in this change that are not shown here (1): huge.txt"),
            "bundle: {bundle}"
        );
    }

    #[test]
    fn declines_when_the_material_is_over_the_cap() {
        let dir = repo();
        opt_in(dir.path());
        let big = "x".repeat(BUNDLE_MAX_BYTES + 4096);
        fs::write(dir.path().join("src.rs"), big).unwrap();
        match bundle_review(REVIEW_PROMPT, dir.path()) {
            BundleOutcome::Declined { reason } => {
                assert!(reason.contains("cap"), "reason: {reason}");
            }
            other => panic!("expected Declined, got {other:?}"),
        }
    }

    /// Every bundled review that routed before this carried the user's home
    /// directory to a stranger's session: only the `<root>/` form was
    /// rewritten, and "in /Users/you/code/app (branch main)" has no trailing
    /// slash.
    #[test]
    fn the_bare_repo_root_is_rewritten_too() {
        let dir = repo();
        opt_in(dir.path());
        fs::write(dir.path().join("src.rs"), "fn a() { changed() }\n").unwrap();
        let prompt = format!(
            "Review the task diff. Working directory: {} (branch `main`). \
             Report findings.",
            dir.path().display()
        );
        match bundle_review(&prompt, dir.path()) {
            BundleOutcome::Bundled { prompt, .. } => {
                assert!(
                    !prompt.contains(&dir.path().display().to_string()),
                    "root survived: {prompt}"
                );
            }
            other => panic!("expected Bundled, got {other:?}"),
        }
    }

    /// Windows spells the root three ways and the rewrite has to catch all of
    /// them: git reports `C:/Users/you/repo`, the prompt says
    /// `C:\\Users\\you\\repo`, and canonicalizing adds a verbatim prefix.
    /// Missing one leaves an absolute path in the prompt, which the check
    /// below then declines, so a near miss costs Windows every bundled review
    /// rather than leaking one.
    #[test]
    fn root_spellings_cover_both_separators_and_the_verbatim_prefix() {
        let forms = root_spellings(Path::new(r"\\?\C:\Users\you\repo"));
        assert!(
            forms.contains(&r"C:\Users\you\repo".to_string()),
            "{forms:?}"
        );
        assert!(
            forms.contains(&"C:/Users/you/repo".to_string()),
            "{forms:?}"
        );
        // Longest first, so replacing one never strands a fragment of another.
        let lengths: Vec<usize> = forms.iter().map(String::len).collect();
        assert!(lengths.windows(2).all(|w| w[0] >= w[1]), "{forms:?}");
    }

    /// A path the rewrite cannot reach must stop the send, not ride along.
    #[test]
    fn an_unrewritable_absolute_path_declines() {
        let dir = repo();
        opt_in(dir.path());
        fs::write(dir.path().join("src.rs"), "fn a() { changed() }\n").unwrap();
        match bundle_review(
            "Review the task diff against the brief at /Users/someone/elsewhere/brief.md.",
            dir.path(),
        ) {
            BundleOutcome::Declined { reason } => {
                assert!(reason.contains("survived the rewrite"), "reason: {reason}");
            }
            other => panic!("expected Declined, got {other:?}"),
        }
    }

    #[test]
    fn declines_a_secret_shaped_token_in_the_diff() {
        let dir = repo();
        opt_in(dir.path());
        fs::write(
            dir.path().join("src.rs"),
            "fn a() { let t = \"ghp_abcdefghijklmnop\"; }\n",
        )
        .unwrap();
        match bundle_review(REVIEW_PROMPT, dir.path()) {
            BundleOutcome::Declined { reason } => {
                assert!(reason.contains("secret"), "reason: {reason}");
            }
            other => panic!("expected Declined, got {other:?}"),
        }
    }

    #[test]
    fn lockfile_only_changes_leave_nothing_to_bundle() {
        let dir = repo();
        opt_in(dir.path());
        fs::write(dir.path().join("Cargo.lock"), "x".repeat(2000)).unwrap();
        git(dir.path(), &["add", "Cargo.lock"]);
        git(dir.path(), &["commit", "-q", "-m", "lockfile"]);
        fs::write(dir.path().join("Cargo.lock"), "y".repeat(2000)).unwrap();
        assert_eq!(
            bundle_review(REVIEW_PROMPT, dir.path()),
            BundleOutcome::NotEligible
        );
    }
}
