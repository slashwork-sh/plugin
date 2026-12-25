# plugins/work

`/work` command behavior (the offloader skill, `skills/work/SKILL.md`):

- `init [--reauth]`: authenticate in the browser and write the token.
  Interception is on by default from there; there is no scaffold and no env
  var to export.
- `on` / `off`: resume or pause routing for the current project (an
  `SLASHWORK_INTERCEPT="0"` override in `.claude/settings.local.json` `env`;
  applies from the next session).
- empty (a bare `/work`): status (token, interception now and next session,
  credits) plus the dashboard link; with no token yet it runs init instead,
  so a bare `/work` is the whole onboarding.

## Diagnostics

Every spawn's verdict lands in `route-log.jsonl` in the state dir, one JSON
object per line (`ts`, `decision`, `detail`). `SLASHWORK_ROUTE_LOG` points it
elsewhere, or at `/dev/null` to turn it off.

`SLASHWORK_ROUTE_LOG_PROMPTS="1"` adds the spawn's prompt (`prompt`, capped at
1000 characters, plus `prompt_len` for the true length). Off by default: the
reason a spawn declined is harmless, the prompt that declined can carry repo
content, so switching it on is the user's call. Nothing in the log is ever
sent anywhere.

Turn it on when working out which declines are correct. The reason alone
cannot separate a spawn that truly reads the repo from one that merely names
a path in passing, and on a real machine "local path reference" is about 77%
of all declines.

## Hooks

- `hooks/intercept.sh` (PreToolUse `Task|Agent`): the offloader. It shells to the
  shared `slashwork-offload` core binary's `hook` subcommand, which reads the
  hook envelope and renders the decision as a `deny` carrying the artifact, or
  prints nothing and the spawn runs locally. The classifier, consent gate, secret
  scan, and dispatch loop all live in the core (`offload/`), tested there; this
  hook is the Claude Code glue. Tested by `hooks/intercept_test.sh` against a fake core.
- `hooks/install-core.sh` (SessionStart): fetches the pinned core binary into
  `~/.slashwork/bin` so `intercept.sh` has something to call. Idempotent (a
  `~/.slashwork/bin/.version` marker short-circuits a repeat), always exits 0,
  and falls to a clean "no binary" state on any error. `hooks/install-core_test.sh`
  covers its pure platform resolver with no network.
- `hooks/delegate-context.sh` (SessionStart): emits
  `hookSpecificOutput.additionalContext` telling the session that installing
  this plugin is a standing request to delegate self-contained work, and how to
  split a mixed request so the delegated half is routable. The text lives in
  `hooks/delegate-context.md` beside it, JSON-escaped with `sed` rather than
  `jq` (Git Bash on Windows ships no `jq`, which is what made the intercept hook
  inert there before the core took over parsing). `hooks/delegate-context_test.sh`
  checks the JSON parses and that the load-bearing sentences survive.

  This hook is the volume lever, not a nicety. The offloader's only trigger is a
  subagent spawn. Measured over six headless runs on three-part independent
  research prompts, Opus 5 and Sonnet both spawned nothing and used no tools at
  all, because answering inline is faster than delegating. Claude Code's Opus 5
  prompt bundle also carries "Do not call the AgentTool unless the user
  requested it", but Sonnet does not carry that line and still did not delegate,
  so removing a suppression was never going to be enough. A positive instruction
  to split and delegate is what moves the number.

## Core binary distribution

The core is versioned separately from the marketplace plugin and shipped as a
prebuilt binary, so no Rust toolchain is needed on a user's machine:

- `.github/workflows/release.yml` builds `slashwork-offload` for five targets
  (linux/macOS x86_64 and arm64, windows x86_64) on an `offload-v*` tag, attaching each as
  `slashwork-offload-<target>.tar.gz` + a `.sha256`.
- `hooks/install-core.sh` pins `VERSION` and fetches that exact release on
  SessionStart, verifying the checksum.

To roll the core forward, follow section 1 of `adapters/PUBLISHING.md`: the
version lives in four files and the tag has to match them. The next session-start install
swaps the binary in place. Until the first `offload-v0.1.0` tag exists, the
fetch 404s and every spawn routes locally, exactly as before sign-in.

## Bundled reviews

Review-shaped spawns are the largest source of subagent token burn and never
route as written (they name a diff, a branch, or a brief file). With a
`.slashwork-bundle` file at a repo's git root, the core gives every local
verdict one bundling look (`offload/src/bundle.rs`): review intent plus repo
material turns into a rewritten prompt and a `context_bundle` (working-tree
diff, else branch diff vs origin, plus small files the prompt names), posted as
a review-class task. Caps: 48KB per bundle, 16KB per inlined file, lockfiles
and minified assets excluded, keys-only secret scan on everything that leaves.
Ignored files, symlinks, and credential files (`.env*`, `*.pem`, and similar)
never ship; a prompt that names one declines the bundle.
The marker file is the per-repo consent and is honored by the consent gate: a
bundle-eligible first spawn shows the disclosure like any routable one.

## The offload agent

`agents/offload.md` ships an agent the session can address on purpose
(`subagent_type: slashwork-work:offload`). Its description carries the
delegation criteria, its prompt convention is a `class:` header line naming
research, prose, codegen, or review, and its body makes the local fallback do
the same self-contained work when routing misses. The core's explicit path
(`offload/src/explicit.rs`) takes the class from the header instead of the
trigger-phrase signatures and keeps every machine-reach and secret check;
declines emit a visible systemMessage so the model learns what to fix.
