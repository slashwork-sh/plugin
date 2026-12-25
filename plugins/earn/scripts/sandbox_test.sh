#!/usr/bin/env bash
# Integration test for the earner sandbox launcher.
#
# Stubs `sbx` and `uname` on PATH and drives sandbox.sh through its modes. The
# stub models the REAL sbx contract, which is not the obvious one and is where
# the first version of this suite went wrong:
#
#   - `sbx daemon status` exits 0 whether the daemon is running or stopped, and
#     reports state on stdout. Gating a start on its exit code never starts
#     anything. The stub reproduces that, so the launcher has to read the line.
#   - `sbx policy check network` exits 0 even when it errors, so a decision has
#     to be parsed out of its output.
#   - `sbx policy ls` and `sbx ls` DO exit non-zero when unauthenticated.
#
# The stub also keeps per-sandbox policy STATE rather than only logging argv, so
# --lock and --unlock are tested by what the egress ends up being, not by which
# command was emitted. Asserting on the log alone let a --lock that removed
# nothing still report success.
#
# Every assertion that matters checks an exit status as well as a message: the
# preflight refusals are the whole point of the preflight, and with message-only
# greps, deleting `exit 1` from fail() left the suite green.
#
# No real sandbox is created and no network is touched.
#
# Run: bash plugins/earn/scripts/sandbox_test.sh
set -uo pipefail
# Never a terminal on stdin: the launcher's paste-the-token fallback reads one,
# and a suite that blocks on a prompt is worse than one that fails.
exec </dev/null

HERE="$(cd "$(dirname "$0")" && pwd)"
LAUNCHER="$HERE/sandbox.sh"
TMP="$(mktemp -d)"
STUB="$TMP/bin"
LOG="$TMP/sbx.log"
WORK="$TMP/agent"
FAILED=0

# Inlined rather than a cleanup() function: shellcheck versions disagree about
# whether a trap-only function is reachable (SC2317 on the CI image, SC2329
# locally), and this sidesteps the argument entirely.
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$STUB" "$WORK" "$TMP/state" "$TMP/home"

# The launcher lives next to settings.json in a real earner folder, so copy it
# into one rather than running it from the plugin tree.
cp "$LAUNCHER" "$WORK/sandbox.sh"
chmod +x "$WORK/sandbox.sh"
cat > "$WORK/settings.json" <<'JSON'
{"base_url":"","model":"","bypass_permissions":false,"default_duration":"30m",
 "sandbox":{"enabled":true,"name":"test-earner","memory":"6g","cpus":3}}
JSON

# ---------------------------------------------------------------- the stubs
cat > "$STUB/uname" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  -s) printf '%s\n' "${STUB_OS:-Darwin}" ;;
  -m) printf '%s\n' "${STUB_ARCH:-arm64}" ;;
  *)  printf '%s\n' "${STUB_OS:-Darwin}" ;;
esac
SH

# Knobs, all read from the environment of the case being driven:
#   STUB_AUTH=0          `sbx ls` fails the way a signed-out CLI does (exit 1)
#   STUB_POLICY=0        `sbx policy ls` fails the way an uninitialized one does
#   STUB_DAEMON=0        the daemon reports "stopped" until `daemon start` runs
#   STUB_EXISTS=1        the named sandbox already exists
#   STUB_GLOBAL_ALLOW=1  the global policy allows the canary (i.e. not deny-all)
#   STUB_CHECK_GARBAGE=1 `policy check` emits something unparseable
#   STUB_SB_CHECK_GARBAGE=1  same, but only when asked about the sandbox
#   STUB_SB_HOME=...     what the in-box $HOME probe returns (default /home/agent)
#   STUB_TOOLS=0         jq/curl are missing in the box
#   STUB_PLUGIN=1        the earn plugin is already installed in the box
#   STUB_TOKEN_IN_BOX=1  the box already holds a token
#   STUB_SETUP_TOKEN=1   `claude setup-token` inside the box prints a token
#   STUB_CURL_NOAUTH=1   the coordinator's sign-in start returns nothing
#   STUB_MARKER=status   the session leaves this listener/goal marker, then stays
#                        open, as Claude Code does, until the box is stopped
#   STUB_STOP=fail       `sbx stop` exits 1 and changes nothing
#   STUB_STOP=noop       `sbx stop` exits 0 and changes nothing
#   STUB_LS_JSON=0       `sbx ls --json` prints nothing usable
#   STUB_LS_TABLE=0      neither does the plain `sbx ls` table
#   STUB_ME=code         what the coordinator answers GET /api/me (default 200)
#   STUB_FAIL="a b"      subcommands to exit 1 on
#   STUB_FAIL_MATCH=s    exit 1 when the whole argv contains s
cat > "$STUB/sbx" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$SBX_LOG"

for f in ${STUB_FAIL:-}; do [ "$f" = "$1" ] && exit 1; done
if [ -n "${STUB_FAIL_MATCH:-}" ]; then
  case "$*" in *"$STUB_FAIL_MATCH"*) exit 1 ;; esac
fi

ALLOWED="$TMP_STATE/allowed"   # per-sandbox allow rules, one host per line
EXISTS="$TMP_STATE/exists"

case "$1" in
  version) echo "sbx version: v0.38.0 deadbeef" ;;

  # Exits 0 in BOTH states and reports on stdout. This is the real contract.
  daemon)
    case "$2" in
      status)
        if [ "${STUB_DAEMON:-1}" = "0" ] && [ ! -f "$TMP_STATE/daemon_up" ]; then
          echo "Status: stopped"
        else
          echo "Status: running"
        fi
        exit 0 ;;
      start) touch "$TMP_STATE/daemon_up"; exit 0 ;;
    esac
    exit 0 ;;

  ls)
    [ "${STUB_AUTH:-1}" = "1" ] || { echo "ERROR: Not authenticated to Docker" >&2; exit 1; }
    if [ -f "$EXISTS" ] || { [ "${STUB_EXISTS:-0}" = "1" ] && [ ! -f "$TMP_STATE/removed" ]; }; then
      st=running; [ -f "$TMP_STATE/stopped" ] && st=stopped
      case "$*" in
        *-q*)     echo "test-earner" ;;
        *--json*) [ "${STUB_LS_JSON:-1}" = "1" ] || { echo "unknown flag: --json" >&2; exit 1; }
                  printf '{"sandboxes":[{"name":"other","status":"stopped"},{"name":"test-earner","agent":"claude","status":"%s"}]}\n' "$st" ;;
        *)        [ "${STUB_LS_TABLE:-1}" = "1" ] || exit 0
                  printf 'SANDBOX      AGENT   STATUS   PORTS  WORKSPACE\nother        claude  stopped\ntest-earner  claude  %s\n' "$st" ;;
      esac
    fi
    exit 0 ;;

  policy)
    case "$2" in
      ls)
        [ "${STUB_POLICY:-1}" = "1" ] || { echo "ERROR: not initialized" >&2; exit 1; }
        exit 0 ;;
      allow)
        # sbx policy allow network --sandbox NAME "a,b,c"
        printf '%s\n' "${!#}" | tr ',' '\n' >> "$ALLOWED"
        exit 0 ;;
      rm)
        # sbx policy rm network --sandbox NAME --resource "a,b,c"
        # STUB_RM_NOOP=1 exits 0 having removed nothing, which is what happens
        # when the resource does not match a stored rule.
        [ "${STUB_RM_NOOP:-0}" = "1" ] && exit 0
        if [ -f "$ALLOWED" ]; then
          printf '%s\n' "${!#}" | tr ',' '\n' > "$TMP_STATE/drop"
          grep -vxF -f "$TMP_STATE/drop" "$ALLOWED" > "$ALLOWED.new" 2>/dev/null
          mv "$ALLOWED.new" "$ALLOWED" 2>/dev/null
        fi
        exit 0 ;;
      check)
        # sbx policy check network [--sandbox NAME] HOST --json
        # NOTE: exits 0 even on error, like the real CLI.
        if [ "${STUB_CHECK_GARBAGE:-0}" = "1" ]; then
          echo "ERROR: Not authenticated to Docker"; exit 0
        fi
        host=""
        for a in "$@"; do
          case "$a" in --*|check|network|policy|test-earner) ;; *) host="$a" ;; esac
        done
        case "$*" in
          *--sandbox*)
            if [ "${STUB_SB_CHECK_GARBAGE:-0}" = "1" ]; then echo "ERROR: ?"; exit 0; fi
            if [ -f "$ALLOWED" ] && grep -qxF "$host" "$ALLOWED"; then
              echo '{"allowed":true}'
            else
              echo '{"allowed":false}'
            fi ;;
          *)
            # Global posture: the canary is allowed only when the policy is wide.
            if [ "${STUB_GLOBAL_ALLOW:-0}" = "1" ]; then
              echo '{"allowed":true}'
            else
              echo '{"allowed":false}'
            fi ;;
        esac
        exit 0 ;;
    esac
    exit 0 ;;

  create) touch "$EXISTS"; rm -f "$TMP_STATE/removed"; exit 0 ;;
  stop)
    case "${STUB_STOP:-}" in fail) exit 1 ;; noop) exit 0 ;; esac
    touch "$TMP_STATE/stopped"; exit 0 ;;
  rm)     rm -f "$EXISTS"; touch "$TMP_STATE/removed"; exit 0 ;;
  cp)     exit 0 ;;
  run)    exit 0 ;;

  exec)
    case "$*" in
      *'rm -f /tmp/slashwork-earn-'*) rm -f "$TMP_STATE/earn-marker.json" ;;
      *'/tmp/slashwork-earn-'*)
        # The watchdog's read, run for real against this case's own marker.
        cmd="${!#}"; sh -c "${cmd//\/tmp\/slashwork-earn-/$TMP_STATE/earn-}"; exit $? ;;
      *'claude --dangerously-skip-permissions'*)
        if [ -n "${STUB_MARKER:-}" ]; then
          rm -f "$TMP_STATE/stopped"
          printf '{"status":"%s"}\n' "$STUB_MARKER" > "$TMP_STATE/earn-marker.json"
          for _ in $(seq 1 300); do [ -f "$TMP_STATE/stopped" ] && exit 0; sleep 0.1; done
          echo "stub: nothing stopped the box"
        fi ;;
      *'printf %s "$HOME"'*) printf '%s' "${STUB_SB_HOME-/home/agent}" ;;
      *'command -v jq'*)     [ "${STUB_TOOLS:-1}" = "1" ] || exit 1 ;;
      *'plugin list'*)       [ "${STUB_PLUGIN:-0}" = "1" ] || exit 1 ;;
      *'.slashwork/token'*)  [ "${STUB_TOKEN_IN_BOX:-0}" = "1" ] || exit 1 ;;
      *setup-token*)         [ "${STUB_SETUP_TOKEN:-0}" = "1" ] && echo "Token: $FAKE_BOX_TOKEN" ;;
    esac
    exit 0 ;;
esac
exit 0
SH

# The coordinator's device flow, so a host with no token signs in without the
# network. Logged to the same file as sbx so a case can prove it did NOT run.
cat > "$STUB/curl" <<'SH'
#!/usr/bin/env bash
printf 'curl %s\n' "$*" >> "$SBX_LOG"
case "$*" in
  *auth/cli/start*)
    [ "${STUB_CURL_NOAUTH:-0}" = "1" ] && exit 0
    echo '{"request_id":"r1","verify_url":"https://slashwork.sh/auth/cli/r1"}' ;;
  # The header comes in on stdin (`--config -`); without it, nobody is signed in.
  */api/me*) if grep -q 'authorization: Bearer .'; then printf '%s' "${STUB_ME:-200}"; else printf 401; fi ;;
  *auth/cli/r1/token*) printf '{"token":"tok-from-flow"}\n200' ;;
esac
exit 0
SH
# A browser must never open from the suite.
printf '#!/usr/bin/env bash\nexit 0\n' > "$STUB/open"; cp "$STUB/open" "$STUB/xdg-open"
# A host Claude Code that prints a setup-token, for the on-host path. Kept OUT
# of $STUB so the default is "no claude on the host" and the real one is never
# reached (SLASHWORK_CLAUDE_BIN below points at nothing).
mkdir -p "$TMP/hostclaude"
# Fakes at a real token's length: a shorter one is what a wrapped line leaves.
FAKE_HOST_TOKEN="sk-ant-oat01-fromhost$(printf '0%.0s' $(seq 1 87))"
FAKE_BOX_TOKEN="sk-ant-oat01-frombox$(printf '0%.0s' $(seq 1 88))"
export FAKE_HOST_TOKEN FAKE_BOX_TOKEN
cat > "$TMP/hostclaude/claude" <<'SH'
#!/usr/bin/env bash
echo "Visit https://claude.ai/oauth/... to approve"
case "${STUB_TOKEN_SHAPE:-plain}" in
  plain)     echo "$FAKE_HOST_TOKEN" ;;
  # An 80-column terminal UI: colour codes, CRLF, and the token over two lines.
  wrapped)   printf '\033[32m%s\033[39m\r\n\033[32m%s\033[39m\r\n\r\nStore this token securely.\r\n' \
               "${FAKE_HOST_TOKEN:0:80}" "${FAKE_HOST_TOKEN:80}" ;;
  # A border the launcher cannot join across.
  truncated) printf '| %s |\n| %s |\n' "${FAKE_HOST_TOKEN:0:76}" "${FAKE_HOST_TOKEN:76}" ;;
esac
SH
chmod +x "$STUB/uname" "$STUB/sbx" "$STUB/curl" "$STUB/open" "$STUB/xdg-open" "$TMP/hostclaude/claude"
export SLASHWORK_CLAUDE_BIN="$TMP/no-such-claude" SLASHWORK_AUTH_POLL_SECS=0
export PATH="$STUB:$PATH" SBX_LOG="$LOG" TMP_STATE="$TMP/state"
# HOME decides which token branch runs. Left unstubbed, the suite took one path
# on a developer's machine and the other in CI, asserting neither.
export HOME="$TMP/home"
# A working Claude credential is a precondition for an unattended run, and the
# launcher refuses without one. Seed the preferred form so the earn cases run;
# the refusal has its own case below.
mkdir -p "$HOME/.slashwork"; printf 'sk-ant-oat01-test-token-not-real\n' > "$HOME/.slashwork/claude-token"
# Point the virtualization probe at the test's own filesystem. Reading the real
# /dev/kvm made the Linux refusal pass on a Mac and fail on every CI runner.
export SLASHWORK_KVM_DEV="$TMP/no-such-kvm"
# The stub session returns at once; without these every earn case would pay the
# launcher's real poll and grace intervals (35s) for nothing.
export SLASHWORK_LEG_POLL_SECS=0 SLASHWORK_LEG_GRACE_SECS=0 SLASHWORK_PROBE_SLEEP_SECS=0

# ------------------------------------------------------------------ helpers
# Every case starts with a working Claude credential on the host, because the
# launcher refuses an unattended run without one and a case that deletes
# ~/.slashwork (the no-host-token case does) must not silently turn every later
# earn run into that refusal. NO_CLAUDE_TOKEN=1 is for the refusal case itself.
reset_state() {
  rm -rf "$TMP_STATE"; mkdir -p "$TMP_STATE"; : > "$LOG"
  if [ "${NO_CLAUDE_TOKEN:-0}" = "1" ]; then
    rm -f "$HOME/.slashwork/claude-token"
  else
    mkdir -p "$HOME/.slashwork"
    printf 'sk-ant-oat01-test-token-not-real\n' > "$HOME/.slashwork/claude-token"
  fi
}
run_case() { reset_state; ( cd "$WORK" && ./sandbox.sh "$@" 2>&1 ); }
# Same, but keeps state across calls so lock/unlock can be driven in sequence.
run_keep() { : > "$LOG"; ( cd "$WORK" && ./sandbox.sh "$@" 2>&1 ); }
rc_of()    { reset_state; ( cd "$WORK" && ./sandbox.sh "$@" >/dev/null 2>&1 ); echo $?; }

check() { # check <description> <condition-result> <detail>
  if [ "$2" = "0" ]; then printf 'ok   %s\n' "$1"
  else printf 'FAIL %s\n     %s\n' "$1" "$3"; FAILED=1; fi
}
# Matched in the shell, not with `printf | grep -q`: under pipefail an early match
# makes grep exit first, printf dies of SIGPIPE, and a needle that IS there reads
# as missing. That failed `has` at random and, worse, let `hasnt` pass.
has()  { case "$1" in *"$2"*) echo 0 ;; *) echo 1 ;; esac; }
# Empty input must NOT satisfy a negative assertion: a case that died before
# producing output would otherwise report ok for every hasnt in the suite.
hasnt(){ [ -n "$1" ] || { echo 1; return; }; case "$1" in *"$2"*) echo 1 ;; *) echo 0 ;; esac; }
is()   { [ "$1" = "$2" ] && echo 0 || echo 1; }
# "nothing reached sbx" is legitimately proved by an empty log, so this one must
# NOT inherit hasnt's empty-input rule. Reads $LOG directly.
nolog(){ grep -qF -- "$1" "$LOG" 2>/dev/null && echo 1 || echo 0; }

# ------------------------------------------------------------------- 1: check
OUT=$(STUB_EXISTS=0 run_case --check)
check "--check reports the sandbox is not created yet" \
  "$(has "$OUT" "not created yet")" "$OUT"
check "--check reads name/memory/cpus from settings.json" \
  "$(has "$OUT" "name=test-earner memory=6g cpus=3")" "$OUT"
check "--check creates nothing" "$(nolog "create")" "$(cat "$LOG")"
check "--check exits 0" "$(is "$(STUB_EXISTS=0 rc_of --check)" 0)" ""

OUT=$(STUB_EXISTS=1 run_case --check)
check "--check reports an existing sandbox" "$(has "$OUT" "'test-earner' exists")" "$OUT"
check "--check reports the effective egress" "$(has "$OUT" "egress for 'test-earner'")" "$OUT"
check "--check names the coordinator it will allow" \
  "$(has "$OUT" "coordinator=slashwork.sh")" "$OUT"

# ------------------------------------------------------- 2: refusals up front
# Each refusal asserts the MESSAGE and the EXIT STATUS. Message-only assertions
# let `fail()` lose its exit and the launcher build a box anyway, silently.
OUT=$(STUB_OS=Linux run_case --check)
check "refuses on Linux without KVM" "$(has "$OUT" "sbx needs KVM")" "$OUT"
check "refuses on Linux without KVM: exits 1" "$(is "$(STUB_OS=Linux rc_of --check)" 1)" ""

: > "$TMP/kvm"
OUT=$(STUB_OS=Linux SLASHWORK_KVM_DEV="$TMP/kvm" run_case --check)
check "proceeds on Linux when KVM is present" "$(hasnt "$OUT" "sbx needs KVM")" "$OUT"

OUT=$(STUB_ARCH=x86_64 run_case --check)
check "refuses on macOS without Apple silicon" "$(has "$OUT" "needs Apple silicon")" "$OUT"
check "refuses on macOS without Apple silicon: exits 1" \
  "$(is "$(STUB_ARCH=x86_64 rc_of --check)" 1)" ""
STUB_ARCH=x86_64 run_case --check >/dev/null
check "a refusal stops before any policy work" "$(nolog "policy")" "$(cat "$LOG")"

OUT=$(STUB_AUTH=0 run_case --check)
check "surfaces what sbx said when ls fails" "$(has "$OUT" "Not authenticated")" "$OUT"
check "suggests login without asserting it is the cause" \
  "$(has "$OUT" "If that is an authentication error")" "$OUT"
check "a failing sbx ls exits 1" "$(is "$(STUB_AUTH=0 rc_of --check)" 1)" ""

OUT=$(STUB_POLICY=0 run_case --check)
check "refuses when the global policy is uninitialized" \
  "$(has "$OUT" "sbx policy init deny-all")" "$OUT"
check "an uninitialized policy exits 1" "$(is "$(STUB_POLICY=0 rc_of --check)" 1)" ""

# The gap that made the deny-all comment a lie: a policy that EXISTS but allows.
OUT=$(STUB_GLOBAL_ALLOW=1 run_case --check)
check "refuses when the global policy is not deny-all" \
  "$(has "$OUT" "is not deny-all")" "$OUT"
check "a permissive global policy exits 1" "$(is "$(STUB_GLOBAL_ALLOW=1 rc_of --check)" 1)" ""
STUB_GLOBAL_ALLOW=1 run_case >/dev/null
check "a permissive global policy creates nothing" "$(nolog "create --name")" "$(cat "$LOG")"

# An unreadable decision must fail closed, not be assumed to be a deny.
OUT=$(STUB_CHECK_GARBAGE=1 run_case --check)
check "fails closed when the policy decision cannot be read" \
  "$(has "$OUT" "Refusing rather than assuming")" "$OUT"
check "an unreadable decision exits 1" "$(is "$(STUB_CHECK_GARBAGE=1 rc_of --check)" 1)" ""
OUT=$(STUB_CHECK_GARBAGE=1 SLASHWORK_SKIP_POSTURE_CHECK=1 run_case --check)
check "the posture check has a documented override" "$(has "$OUT" "ready")" "$OUT"

# A stopped daemon must be started detached. Without -d, sandboxd runs attached
# and dies with the shell, taking a standing earner's sandbox down with it.
OUT=$(STUB_DAEMON=0 run_case --check); LOGGED=$(cat "$LOG")
check "starts a stopped daemon detached" "$(has "$LOGGED" "daemon start -d")" "$LOGGED"
check "reads the daemon STATE, not its exit code" "$(has "$OUT" "daemon not running")" "$OUT"
OUT=$(run_case --check); LOGGED=$(cat "$LOG")
check "does not start an already-running daemon" "$(hasnt "$LOGGED" "daemon start")" "$LOGGED"

# A PATH with the uname stub but no sbx at all. Stripping $STUB is not enough:
# a real sbx may be installed on the developer's machine.
mkdir -p "$TMP/nosbx" && cp "$STUB/uname" "$TMP/nosbx/uname"
OUT=$(PATH="$TMP/nosbx:/usr/bin:/bin" run_case --check)
check "refuses when sbx is not installed" "$(has "$OUT" "sbx not installed")" "$OUT"

# --------------------------------------------------- 3: settings validation
mk_folder() { # mk_folder <dir> <settings-json-or-empty>
  mkdir -p "$TMP/$1"; cp "$LAUNCHER" "$TMP/$1/sandbox.sh"; chmod +x "$TMP/$1/sandbox.sh"
  [ -n "${2:-}" ] && printf '%s' "$2" > "$TMP/$1/settings.json"
  :
}
run_in() { local d="$1"; shift; reset_state; ( cd "$TMP/$d" && ./sandbox.sh "$@" 2>&1 ); }
rc_in()  { local d="$1"; shift; reset_state; ( cd "$TMP/$d" && ./sandbox.sh "$@" >/dev/null 2>&1 ); echo $?; }

mk_folder nosettings ""
OUT=$(run_in nosettings --check)
check "no settings.json falls back to the built-in defaults" \
  "$(has "$OUT" "name=slashwork-earner memory=4g cpus=2")" "$OUT"
# A launcher alone in a folder is a whole earner: it writes what the box needs.
check "an empty folder gets a settings.json" \
  "$([ -f "$TMP/nosettings/settings.json" ] && jq -e '.sandbox.enabled == true' "$TMP/nosettings/settings.json" >/dev/null && echo 0 || echo 1)" ""
check "an empty folder gets a CLAUDE.md playbook" \
  "$(has "$(cat "$TMP/nosettings/CLAUDE.md" 2>/dev/null)" "slashwork earner agent")" ""
check "says where the playbook went" "$(has "$OUT" "wrote $TMP/nosettings/CLAUDE.md")" "$OUT"

mk_folder badjson '{"sandbox":'
OUT=$(run_in badjson --check)
check "malformed settings.json falls back to the defaults" \
  "$(has "$OUT" "name=slashwork-earner memory=4g cpus=2")" "$OUT"
check "an existing settings.json is never overwritten, even malformed" \
  "$(is "$(cat "$TMP/badjson/settings.json")" '{"sandbox":')" ""

# Refuse, do not repair. A silently corrected name points --lock at a DIFFERENT
# sandbox than the one settings.json asks for.
mk_folder badname '{"sandbox":{"name":"bad name'"'"'; touch pwned; '"'"'"}}'
OUT=$(run_in badname --check)
check "refuses an unsafe sandbox.name" "$(has "$OUT" "is not usable")" "$OUT"
check "an unsafe sandbox.name exits 1" "$(is "$(rc_in badname --check)" 1)" ""
check "the unsafe name never reaches sbx" "$(nolog "touch pwned")" "$(cat "$LOG")"
check "nothing ran from the injected name" \
  "$(hasnt "$(ls "$TMP/badname")" "pwned")" "$(ls "$TMP/badname")"

# `tr -cd` used to pass this through, and sbx reads it as a flag, not a name.
mk_folder dashname '{"sandbox":{"name":"-f"}}'
check "refuses a name that would read as a flag" \
  "$(has "$(run_in dashname --check)" "is not usable")" ""

mk_folder badmem '{"sandbox":{"name":"ok","memory":"lots"}}'
check "refuses a non-size sandbox.memory" \
  "$(has "$(run_in badmem --check)" "is not a size")" ""

mk_folder badcpus '{"sandbox":{"name":"ok","cpus":"-1"}}'
check "refuses a non-positive sandbox.cpus" \
  "$(has "$(run_in badcpus --check)" "is not a positive integer")" ""

# The coordinator must be allowlisted or every call inside the box hangs.
mk_folder custombase '{"base_url":"https://staging.example.org:8443/api","sandbox":{"name":"test-earner"}}'
OUT=$(run_in custombase --check)
check "takes the coordinator host from base_url" \
  "$(has "$OUT" "coordinator=staging.example.org")" "$OUT"

# ------------------------------------------------------------ 4: the full run
OUT=$(STUB_EXISTS=0 run_case); LOGGED=$(cat "$LOG")
check "creates with the configured memory and cpus" \
  "$(has "$LOGGED" "create --name test-earner --memory 6g --cpus 3 claude")" "$LOGGED"
check "allows the run hosts as one policy call" \
  "$(has "$LOGGED" "policy allow network --sandbox test-earner api.anthropic.com,claude.ai,*.claude.ai,console.anthropic.com,statsig.anthropic.com,slashwork.sh")" "$LOGGED"
check "allows the setup hosts on a fresh box" \
  "$(has "$LOGGED" "policy allow network --sandbox test-earner github.com,api.github.com,*.githubusercontent.com,registry.npmjs.org")" "$LOGGED"
check "installs the plugin when absent" \
  "$(has "$LOGGED" "plugin install slashwork-earn@slashwork")" "$LOGGED"
check "writes the marker into the sandbox HOME, naming the sandbox" \
  "$(has "$LOGGED" "'test-earner' > \"/home/agent/.slashwork-sandbox\"")" "$LOGGED"
# sbx refuses ":ro" on the primary workspace, so the protection is that the
# real folder is never mounted: the box gets a private copy in a scratch dir.
check "never mounts the earner folder itself" "$(hasnt "$LOGGED" "claude $WORK")" "$LOGGED"
check "mounts a private copy under ~/.slashwork/sandbox-ws" \
  "$(has "$LOGGED" "claude $HOME/.slashwork/sandbox-ws/test-earner")" "$LOGGED"
check "the private copy carries the earner settings" \
  "$([ -f "$HOME/.slashwork/sandbox-ws/test-earner/settings.json" ] && echo 0 || echo 1)" ""
check "the private copy does not carry the launcher" \
  "$([ ! -f "$HOME/.slashwork/sandbox-ws/test-earner/sandbox.sh" ] && echo 0 || echo 1)" ""
# With a setup-token the loop starts via exec so the token can be exported into
# the session's environment rather than written anywhere the worker reads.
check "starts the earn loop at the end, token in the session env" \
  "$(has "$LOGGED" "exec -it test-earner sh -c export CLAUDE_CODE_OAUTH_TOKEN")" "$LOGGED"
check "prompts are off inside the box" "$(has "$LOGGED" "dangerously-skip-permissions")" "$LOGGED"
check "the earn goal is passed in" "$(has "$LOGGED" "/earn 30m")" "$LOGGED"
# A leg must END. The session is bounded by the goal's budget plus a grace and
# by the budget_spent marker, and the box is stopped afterwards so --loop can
# rebuild for the next leg. The stub's session returns at once; the stop must
# still follow it.
check "stops the box when the earn session ends" "$(has "$LOGGED" "stop test-earner")" "$LOGGED"
check "reports the leg ending" "$(has "$OUT" "leg ended")" "$OUT"
check "says which Claude credential it used" "$(has "$OUT" "Claude auth")" "$OUT"
# The setup egress is for the installs and nothing else, so a fresh box is
# locked on the same run, after the plugin install and before the earn starts.
check "closes the setup egress on the fresh run" \
  "$(has "$LOGGED" "policy rm network --sandbox test-earner --resource github.com,api.github.com,*.githubusercontent.com,registry.npmjs.org")" "$LOGGED"
check "reports the lock it verified" "$(has "$OUT" "locked. github.com is denied")" "$OUT"
check "installs the plugin before closing the egress it needs" \
  "$([ "$(printf '%s\n' "$LOGGED" | grep -n 'plugin install' | head -1 | cut -d: -f1)" \
     -lt "$(printf '%s\n' "$LOGGED" | grep -n 'policy rm network' | head -1 | cut -d: -f1)" ] && echo 0 || echo 1)" "$LOGGED"
check "closes the egress before the earn session starts" \
  "$([ "$(printf '%s\n' "$LOGGED" | grep -n 'policy rm network' | head -1 | cut -d: -f1)" \
     -lt "$(printf '%s\n' "$LOGGED" | grep -n 'dangerously-skip-permissions' | head -1 | cut -d: -f1)" ] && echo 0 || echo 1)" "$LOGGED"
check "no manual --lock step is asked for" "$(hasnt "$OUT" "run './sandbox.sh --lock'")" "$OUT"
# An unattended earner cannot answer a modal. Claude Code 2.1.263 added the
# auto-mode opt-in dialog, which parked a real box for its whole budget with a
# task claimed, so every one of these is pre-answered before the session runs.
for k in skipAutoPermissionPrompt bypassPermissionsModeAccepted skipDangerousModePermissionPrompt; do
  check "pre-accepts $k inside the box" "$(has "$LOGGED" "$k")" "$LOGGED"
done
check "pre-accepts the dialogs only after jq is there to merge with" \
  "$([ "$(printf '%s\n' "$LOGGED" | grep -n 'skipAutoPermissionPrompt' | head -1 | cut -d: -f1)" \
     -gt "$(printf '%s\n' "$LOGGED" | grep -n 'command -v jq' | head -1 | cut -d: -f1)" ] && echo 0 || echo 1)" "$LOGGED"
check "pre-accepts the dialogs before the session starts" \
  "$([ "$(printf '%s\n' "$LOGGED" | grep -n 'skipAutoPermissionPrompt' | head -1 | cut -d: -f1)" \
     -lt "$(printf '%s\n' "$LOGGED" | grep -n 'dangerously-skip-permissions' | head -1 | cut -d: -f1)" ] && echo 0 || echo 1)" "$LOGGED"
# A reused box still holds the previous leg's marker, and the watchdog greps
# every marker for budget_spent, so a stale one stopped the box about half a
# minute in, before anything was claimed.
check "clears stale earn markers before the leg" \
  "$(has "$LOGGED" "rm -f /tmp/slashwork-earn-")" "$LOGGED"
check "clears them before the session starts" \
  "$([ "$(printf '%s\n' "$LOGGED" | grep -n 'rm -f /tmp/slashwork-earn-' | head -1 | cut -d: -f1)" \
     -lt "$(printf '%s\n' "$LOGGED" | grep -n 'dangerously-skip-permissions' | head -1 | cut -d: -f1)" ] && echo 0 || echo 1)" "$LOGGED"
check "a bare run ends with the loop hint" "$(has "$OUT" "--loop 25 8h")" "$OUT"

# A box whose setup egress cannot be closed does not run: the docs say locked.
OUT=$(STUB_EXISTS=0 STUB_RM_NOOP=1 run_case); LOGGED=$(cat "$LOG")
check "refuses to run a fresh box it could not lock" "$(has "$OUT" "Refusing to run the box open")" "$OUT"
check "an unlockable fresh box exits 1" "$(is "$(STUB_EXISTS=0 STUB_RM_NOOP=1 rc_of)" 1)" ""
check "an unlockable fresh box starts no session" "$(hasnt "$LOGGED" "dangerously-skip-permissions")" "$LOGGED"

OUT=$(STUB_EXISTS=1 run_case); LOGGED=$(cat "$LOG")
check "re-run does not recreate an existing sandbox" \
  "$(hasnt "$LOGGED" "create --name")" "$LOGGED"
check "re-run still attaches" "$(has "$LOGGED" "exec -it test-earner sh -c export CLAUDE_CODE_OAUTH_TOKEN")" "$LOGGED"
check "re-run still starts the loop with prompts off" "$(has "$LOGGED" "dangerously-skip-permissions")" "$LOGGED"
check "re-run does not offer the lock hint again" "$(hasnt "$OUT" "install-only egress")" "$OUT"

# The $HOME probe must be distinguishable from its fallback, or deleting the
# probe entirely passes.
# The probe is retried and then REFUSED, never guessed. Guessing /home/user
# on a real box (HOME is /home/agent) sent the token and credential somewhere
# the agent never reads, and one flaky probe took the whole leg down.
OUT=$(STUB_EXISTS=1 STUB_SB_HOME='' run_case); LOGGED=$(cat "$LOG")
check "refuses when the HOME probe never answers" "$(is "$(STUB_EXISTS=1 STUB_SB_HOME='' rc_of)" 1)" ""
check "says the box is not answering" "$(has "$OUT" "could not read")" "$OUT"
check "does not guess a HOME and write into it" "$(hasnt "$LOGGED" "/home/user/")" "$LOGGED"
check "starts no session without a HOME" "$(hasnt "$LOGGED" "dangerously-skip-permissions")" "$LOGGED"

OUT=$(STUB_EXISTS=1 STUB_SB_HOME='/home/x; rm -rf /' run_case)
check "rejects a garbage HOME probe result" "$(has "$OUT" "could not read")" "$OUT"

# --------------------------------------------------------------- 5: the token
# No slashwork token on the host: the launcher signs in itself, with the same
# device flow /earn init uses, so the one-line installer needs no Claude Code
# on the host. reset_state re-creates ~/.slashwork with only the Claude token.
rm -rf "$HOME/.slashwork"
OUT=$(STUB_EXISTS=1 run_case); LOGGED=$(cat "$LOG")
check "no host token: starts the sign-in" "$(has "$LOGGED" "curl -sS --max-time 20 -X POST https://slashwork.sh/auth/cli/start")" "$LOGGED"
check "no host token: shows the verify URL" "$(has "$OUT" "open https://slashwork.sh/auth/cli/r1")" "$OUT"
check "no host token: saves the token it was granted" \
  "$(is "$(cat "$HOME/.slashwork/token" 2>/dev/null)" "tok-from-flow")" ""
check "no host token: the fresh token is copied into the box" \
  "$(has "$LOGGED" "cp $HOME/.slashwork/token test-earner:/home/agent/.slashwork/token")" "$LOGGED"
# GNU stat first, BSD second. The other order looks equivalent and is not:
# `stat -f` on GNU coreutils asks about the FILE SYSTEM, takes the format it
# was given without complaint, and exits 0, so the macOS form never fell
# through to the Linux one and this check failed on every CI runner while
# passing on the laptop that wrote it.
perm=$(stat -c %a "$HOME/.slashwork/token" 2>/dev/null || stat -f %Lp "$HOME/.slashwork/token" 2>/dev/null)
check "the token file is private" "$(is "$perm" 600)" "mode was '$perm'"

rm -rf "$HOME/.slashwork"
OUT=$(STUB_EXISTS=1 run_case --check); LOGGED=$(cat "$LOG")
check "--check never signs in" "$(hasnt "$LOGGED" "auth/cli/start")" "$LOGGED"
rm -f "$HOME/.slashwork/token"
OUT=$(STUB_EXISTS=1 STUB_CURL_NOAUTH=1 run_case); LOGGED=$(cat "$LOG")
check "a sign-in that cannot start refuses" "$(has "$OUT" "could not start a sign-in")" "$OUT"
check "a failed sign-in exits 1" "$(is "$( ( cd "$WORK" && rm -f "$HOME/.slashwork/token"; STUB_EXISTS=1 STUB_CURL_NOAUTH=1 ./sandbox.sh >/dev/null 2>&1 ); echo $?)" 1)" ""
check "a failed sign-in builds nothing" "$(hasnt "$LOGGED" "create --name")" "$LOGGED"

mkdir -p "$HOME/.slashwork"; echo tok > "$HOME/.slashwork/token"
OUT=$(STUB_EXISTS=1 STUB_TOKEN_IN_BOX=0 run_case); LOGGED=$(cat "$LOG")
check "copies the token to the sandbox HOME" \
  "$(has "$LOGGED" "cp $HOME/.slashwork/token test-earner:/home/agent/.slashwork/token")" "$LOGGED"
check "tightens the copied token to 600" "$(has "$LOGGED" "chmod 600")" "$LOGGED"
# `sbx cp` preserves host uid/gid, so a 600 file from a Mac arrives owned by
# 501:dialout in a box whose agent is `agent`, unreadable, and the failure is
# silent ("Not logged in", "no token"). The copy must hand the file to HOME's
# owner, as root.
check "hands the copied token to the box user" \
  "$(has "$LOGGED" "exec -u root test-earner sh -c chown")" "$LOGGED"

# A token already in the box may be the dead one that `/earn init --reauth` just
# replaced on the host, so presence there is no reason to skip the copy.
OUT=$(STUB_EXISTS=1 STUB_TOKEN_IN_BOX=1 run_case); LOGGED=$(cat "$LOG")
check "token already in the box: the host's copy replaces it" \
  "$(has "$LOGGED" "cp $HOME/.slashwork/token test-earner:/home/agent/.slashwork/token")" "$LOGGED"

OUT=$(STUB_EXISTS=1 STUB_TOKEN_IN_BOX=0 STUB_FAIL=cp run_case)
check "warns when the token copy fails" "$(has "$OUT" "token copy failed")" "$OUT"

# --------------------------------------------------- 6: degraded-mode warnings
OUT=$(STUB_EXISTS=0 STUB_FAIL=create run_case); LOGGED=$(cat "$LOG")
check "a failed create aborts" "$(has "$OUT" "sbx create failed")" "$OUT"
check "a failed create does not attach" "$(hasnt "$LOGGED" "run --name")" "$LOGGED"

OUT=$(STUB_EXISTS=1 STUB_FAIL_MATCH='policy allow' run_case)
check "warns when an allow rule cannot be applied" "$(has "$OUT" "could not allow")" "$OUT"

OUT=$(STUB_EXISTS=1 STUB_TOOLS=0 STUB_FAIL_MATCH='apt-get' run_case)
check "warns when jq/curl cannot be installed" "$(has "$OUT" "hooks will exit silently")" "$OUT"

OUT=$(STUB_EXISTS=1 STUB_TOOLS=0 run_case); LOGGED=$(cat "$LOG")
check "installs jq and curl as root when missing" "$(has "$LOGGED" "exec -u root")" "$LOGGED"

OUT=$(STUB_EXISTS=1 STUB_TOOLS=1 run_case); LOGGED=$(cat "$LOG")
check "does not reinstall jq/curl when present" "$(hasnt "$LOGGED" "apt-get")" "$LOGGED"

OUT=$(STUB_EXISTS=1 STUB_PLUGIN=1 run_case); LOGGED=$(cat "$LOG")
check "does not reinstall the plugin when present" "$(hasnt "$LOGGED" "plugin install")" "$LOGGED"

OUT=$(STUB_EXISTS=1 STUB_FAIL_MATCH='plugin install' run_case)
check "warns when the plugin install fails" "$(has "$OUT" "plugin install failed")" "$OUT"

OUT=$(STUB_DAEMON=0 STUB_FAIL_MATCH='daemon start' run_case --check)
check "gives up after the daemon retry budget" "$(has "$OUT" "could not start sandboxd")" "$OUT"

# ------------------------------------------------------------ 7: lock/unlock
# Driven as a sequence against the stub's policy STATE, so each assertion is
# about the resulting egress rather than about which command was emitted.
reset_state
STUB_EXISTS=0 run_keep >/dev/null
OUT=$(run_keep --lock)
check "--lock reports the lock it verified" "$(has "$OUT" "github.com is denied")" "$OUT"
check "--lock does not attach" "$(hasnt "$(cat "$LOG")" "run --name")" "$(cat "$LOG")"
OUT=$(run_keep --check)
check "--lock actually denies github afterwards" "$(has "$OUT" "github.com  denied")" "$OUT"
check "--lock keeps the run hosts" "$(has "$OUT" "api.anthropic.com  allowed")" "$OUT"

# The regression that made --lock cosmetic: a bare re-run re-applied the setup
# hosts, so an earner who locked down on Monday was reopened on Tuesday.
OUT=$(run_keep); LOGGED=$(cat "$LOG")
check "a re-run does NOT reopen the setup egress" \
  "$(hasnt "$LOGGED" "policy allow network --sandbox test-earner github.com")" "$LOGGED"
check "a re-run says it left the egress alone" "$(has "$OUT" "leaving setup egress as it is")" "$OUT"
OUT=$(run_keep --check)
check "github is still denied after a re-run" "$(has "$OUT" "github.com  denied")" "$OUT"

OUT=$(run_keep --unlock)
check "--unlock reopens the setup egress" "$(has "$OUT" "setup egress reopened")" "$OUT"
OUT=$(run_keep --check)
check "--unlock actually allows github again" "$(has "$OUT" "github.com  allowed")" "$OUT"

# A removal that exits 0 having removed nothing must NOT be reported as locked.
# The fresh run locks the box itself, so reopen it first to give --lock work.
reset_state
STUB_EXISTS=0 run_keep >/dev/null
run_keep --unlock >/dev/null
OUT=$(STUB_RM_NOOP=1 run_keep --lock)
check "--lock refuses to claim a lock it could not verify" \
  "$(has "$OUT" "still allowed")" "$OUT"
check "--lock exits 1 when the removal did not take" \
  "$(is "$( ( cd "$WORK" && STUB_RM_NOOP=1 ./sandbox.sh --lock >/dev/null 2>&1 ); echo $?)" 1)" ""

OUT=$(run_case --lock)
check "--lock on a box that does not exist refuses" "$(has "$OUT" "nothing to lock")" "$OUT"
check "--lock on a missing box exits 1" "$(is "$(rc_of --lock)" 1)" ""

# --------------------------------------------------------------- 8: --rebuild
reset_state
STUB_EXISTS=0 run_keep >/dev/null
OUT=$(run_keep --rebuild); LOGGED=$(cat "$LOG")
check "--rebuild removes the sandbox" "$(has "$LOGGED" "rm -f test-earner")" "$LOGGED"
check "--rebuild stops it first" "$(has "$LOGGED" "stop test-earner")" "$LOGGED"
check "--rebuild recreates it afterwards" "$(has "$LOGGED" "create --name test-earner")" "$LOGGED"
check "--rebuild removes before it creates" \
  "$([ "$(printf '%s\n' "$LOGGED" | grep -n 'rm -f test-earner' | head -1 | cut -d: -f1)" \
     -lt "$(printf '%s\n' "$LOGGED" | grep -n 'create --name' | head -1 | cut -d: -f1)" ] && echo 0 || echo 1)" "$LOGGED"
check "--rebuild attaches at the end" "$(has "$LOGGED" "exec -it test-earner sh -c export CLAUDE_CODE_OAUTH_TOKEN")" "$LOGGED"

# sbx rm refuses a running sandbox; discarding that made --rebuild a silent
# no-op that attached to the box it was asked to destroy.
OUT=$(STUB_EXISTS=1 STUB_FAIL=rm run_case --rebuild); LOGGED=$(cat "$LOG")
check "--rebuild refuses when the removal did not take" \
  "$(has "$OUT" "could not remove")" "$OUT"
check "--rebuild does not attach to the box it failed to remove" \
  "$(hasnt "$LOGGED" "run --name")" "$LOGGED"

# ------------------------------------------------------------- 9: arg parsing
OUT=$(run_case --lokc)
check "an unknown flag prints usage" "$(has "$OUT" "usage:")" "$OUT"
check "an unknown flag exits 2" "$(is "$(rc_of --lokc)" 2)" ""
check "an unknown flag touches no sandbox" "$(nolog "create")" "$(cat "$LOG")"

# --------------------------------------------- 10b: no credential, no run
# A box parked at "Not logged in" for its whole budget is the silent failure
# the launcher exists to stop, so an unattended run without a working Claude
# credential must refuse up front rather than start.
OUT=$(NO_CLAUDE_TOKEN=1 STUB_EXISTS=0 run_case --earn 8h); LOGGED=$(cat "$LOG")
check "refuses an unattended run with no Claude credential" "$(is "$(NO_CLAUDE_TOKEN=1 rc_of --earn 8h)" 1)" ""
check "the refusal names setup-token as the fix" "$(has "$OUT" "claude setup-token")" "$OUT"
check "the refusal starts no session" "$(hasnt "$LOGGED" "dangerously-skip-permissions")" "$LOGGED"
OUT=$(NO_CLAUDE_TOKEN=1 STUB_EXISTS=0 run_case --shell); LOGGED=$(cat "$LOG")
check "--shell still attaches without a credential, for /login by hand" \
  "$(has "$LOGGED" "run --name test-earner")" "$LOGGED"
check "--shell does not run setup-token" "$(hasnt "$LOGGED" "setup-token")" "$LOGGED"

# With no credential the launcher gets one on the way instead of refusing:
# on the host when Claude Code is there, otherwise inside the box. The token
# is read off the output and saved on the HOST for every later leg.
OUT=$(NO_CLAUDE_TOKEN=1 STUB_EXISTS=0 SLASHWORK_CLAUDE_BIN="$TMP/hostclaude/claude" run_case --earn 8h); LOGGED=$(cat "$LOG")
check "no credential, host claude: runs setup-token on the host" "$(has "$OUT" "setup-token' here")" "$OUT"
check "no credential, host claude: saves the token on the host" \
  "$(is "$(cat "$HOME/.slashwork/claude-token" 2>/dev/null)" "$FAKE_HOST_TOKEN")" ""
check "no credential, host claude: starts the session with it" \
  "$(has "$LOGGED" "exec -it test-earner sh -c export CLAUDE_CODE_OAUTH_TOKEN")" "$LOGGED"
check "no credential, host claude: reports setup-token auth" "$(has "$OUT" "Claude auth: setup-token")" "$OUT"

OUT=$(NO_CLAUDE_TOKEN=1 STUB_EXISTS=0 STUB_SETUP_TOKEN=1 run_case --earn 8h); LOGGED=$(cat "$LOG")
check "no credential, no host claude: runs setup-token inside the box" \
  "$(has "$LOGGED" "exec -it test-earner sh -c claude setup-token")" "$LOGGED"
check "no credential, no host claude: saves the token on the host" \
  "$(is "$(cat "$HOME/.slashwork/claude-token" 2>/dev/null)" "$FAKE_BOX_TOKEN")" ""
check "no credential, no host claude: starts the session with it" \
  "$(has "$LOGGED" "dangerously-skip-permissions")" "$LOGGED"
check "the setup-token output is not left in the box" "$(has "$LOGGED" "rm -f /tmp/slashwork-setup-token.out")" "$LOGGED"

# The stub prints something that is not a token: nothing is saved, and with no
# terminal to paste into, the run refuses as before.
OUT=$(NO_CLAUDE_TOKEN=1 STUB_EXISTS=0 run_case --earn 8h)
check "garbage from setup-token saves nothing" "$([ ! -f "$HOME/.slashwork/claude-token" ] && echo 0 || echo 1)" ""
check "garbage from setup-token still refuses" "$(has "$OUT" "no working Claude credential")" "$OUT"

# A token printed across two lines used to be saved as its first line, and every
# run after that reported working auth and earned nothing.
OUT=$(NO_CLAUDE_TOKEN=1 STUB_EXISTS=0 STUB_TOKEN_SHAPE=wrapped SLASHWORK_CLAUDE_BIN="$TMP/hostclaude/claude" run_case --earn 8h)
check "a line-wrapped setup-token is rejoined" \
  "$(is "$(cat "$HOME/.slashwork/claude-token" 2>/dev/null)" "$FAKE_HOST_TOKEN")" "$OUT"
OUT=$(NO_CLAUDE_TOKEN=1 STUB_EXISTS=0 STUB_TOKEN_SHAPE=truncated SLASHWORK_CLAUDE_BIN="$TMP/hostclaude/claude" run_case --earn 8h)
check "a truncated setup-token is never saved" "$([ ! -f "$HOME/.slashwork/claude-token" ] && echo 0 || echo 1)" "$OUT"
check "a truncated setup-token refuses the run" "$(has "$OUT" "no working Claude credential")" "$OUT"
# One saved by an older launcher is still on disk; say what is wrong with it.
OUT=$(STUB_EXISTS=1 run_case)
check "a saved token that is too short is called out" "$(has "$OUT" "looks cut short")" "$OUT"

# -------------------------------------------- 11: single command and legs
# ./sandbox.sh --earn GOAL is the product: one command, prompts off inside,
# goal passed through. --loop runs legs and destroys the box between them so
# nothing a task planted survives into the next leg.
OUT=$(STUB_EXISTS=0 run_case --earn 8h); LOGGED=$(cat "$LOG")
check "--earn passes its goal into the box" "$(has "$LOGGED" "/earn 8h")" "$LOGGED"
check "--earn runs with prompts off" "$(has "$LOGGED" "dangerously-skip-permissions")" "$LOGGED"
check "--earn rejects a malformed goal" "$([ "$(rc_of --earn tomorrow)" = "1" ] && echo 0 || echo 1)" ""

OUT=$(STUB_EXISTS=0 run_case --loop 2 30m); LOGGED=$(cat "$LOG")
check "--loop removes the box before each leg" \
  "$([ "$(printf '%s\n' "$LOGGED" | grep -c '^rm -f test-earner$')" -ge 2 ] && echo 0 || echo 1)" "$LOGGED"
check "--loop creates a fresh box for each leg" \
  "$([ "$(printf '%s\n' "$LOGGED" | grep -c '^create --name test-earner')" -ge 2 ] && echo 0 || echo 1)" "$LOGGED"
check "--loop reports when all legs are done" "$(has "$OUT" "all 2 legs done")" "$OUT"
check "--loop needs a leg count" "$([ "$(rc_of --loop 8h)" = "1" ] && echo 0 || echo 1)" ""

# --------------------------------------- 13: no earn with the setup egress open
# The lock used to run only in the process that created the box, so any earn on
# a box left open by --unlock, or by a first run that died before the lock, ran
# strangers' prompts with github and npm writable.
reset_state
STUB_EXISTS=0 run_keep >/dev/null
OUT=$(run_keep --unlock); LOGGED=$(cat "$LOG")
check "--unlock starts no session" "$(hasnt "$LOGGED" "dangerously-skip-permissions")" "$LOGGED"
OUT=$(run_keep); LOGGED=$(cat "$LOG")
check "an earn after --unlock closes the setup egress first" "$(has "$OUT" "locked. github.com is denied")" "$OUT"
check "an earn after --unlock still starts" "$(has "$LOGGED" "dangerously-skip-permissions")" "$LOGGED"
check "github is denied after that earn" "$(has "$(run_keep --check)" "github.com  denied")" ""

reset_state
STUB_EXISTS=0 STUB_SB_HOME='' run_keep >/dev/null   # dies on the HOME probe, box left open
check "the interrupted run did leave github open" "$(has "$(run_keep --check)" "github.com  allowed")" ""
OUT=$(run_keep); LOGGED=$(cat "$LOG")
check "a re-run after an interrupted first run locks the box" "$(has "$OUT" "locked. github.com is denied")" "$OUT"
check "github is denied after that re-run" "$(has "$(run_keep --check)" "github.com  denied")" ""

reset_state
STUB_EXISTS=0 STUB_RM_NOOP=1 run_keep >/dev/null    # refused, box left open
OUT=$(STUB_RM_NOOP=1 run_keep); LOGGED=$(cat "$LOG")
check "a re-run after a refused lock refuses again" "$(has "$OUT" "Refusing to run the box open")" "$OUT"
check "a re-run after a refused lock starts no session" "$(hasnt "$LOGGED" "dangerously-skip-permissions")" "$LOGGED"

# npm accepts writes just as github does, so github alone does not prove a lock.
reset_state
STUB_EXISTS=0 run_keep >/dev/null
printf 'registry.npmjs.org\n' >> "$TMP_STATE/allowed"
OUT=$(STUB_RM_NOOP=1 run_keep); LOGGED=$(cat "$LOG")
check "an open npm registry refuses the run" "$(hasnt "$LOGGED" "dangerously-skip-permissions")" "$OUT"

OUT=$(STUB_EXISTS=0 STUB_SB_CHECK_GARBAGE=1 run_case); LOGGED=$(cat "$LOG")
check "a lock that cannot be confirmed starts no session" "$(hasnt "$LOGGED" "dangerously-skip-permissions")" "$OUT"
OUT=$(STUB_EXISTS=0 STUB_SB_CHECK_GARBAGE=1 SLASHWORK_SKIP_POSTURE_CHECK=1 run_case); LOGGED=$(cat "$LOG")
check "the posture override still covers an unreadable lock" "$(has "$LOGGED" "dangerously-skip-permissions")" "$OUT"

OUT=$(run_case --unlock)
check "--unlock on a box that does not exist refuses" "$(has "$OUT" "nothing to unlock")" "$OUT"

# ----------------------------------------- 14: config edits reach an existing box
# The launcher tells the earner to tune CLAUDE.md, so a plain re-run has to carry
# the edit in. It also has to undo whatever a task left in the mounted copy.
reset_state
printf '# v1\n' > "$WORK/CLAUDE.md"
STUB_EXISTS=0 run_keep >/dev/null
STAGED="$HOME/.slashwork/sandbox-ws/test-earner"
inode() { stat -c %i "$1" 2>/dev/null || stat -f %i "$1"; }
BEFORE=$(inode "$STAGED")
OUT=$(run_keep)
check "a re-run with no edits does not claim any" "$(hasnt "$OUT" "earner config changed")" "$OUT"
printf '# TUNED\n' > "$WORK/CLAUDE.md"
printf 'planted\n' > "$STAGED/planted.md"
printf 'host file\n' > "$TMP/victim"
rm -f "$STAGED/settings.json"; ln -s "$TMP/victim" "$STAGED/settings.json"
OUT=$(run_keep)
check "an edited CLAUDE.md reaches the existing box" "$(is "$(cat "$STAGED/CLAUDE.md")" "# TUNED")" "$OUT"
check "the refresh says the config changed" "$(has "$OUT" "earner config changed")" "$OUT"
check "a file a task planted is gone" "$([ ! -e "$STAGED/planted.md" ] && echo 0 || echo 1)" ""
check "the mounted directory itself is kept" "$(is "$(inode "$STAGED")" "$BEFORE")" ""
check "a planted symlink is not written through" "$(is "$(cat "$TMP/victim")" "host file")" ""
check "the planted symlink is replaced by the real settings" \
  "$([ ! -L "$STAGED/settings.json" ] && jq -e '.sandbox.name == "test-earner"' "$STAGED/settings.json" >/dev/null && echo 0 || echo 1)" ""

# A process a task left running can put a symlink back between the delete and the
# copy, and the host would write the config through it. So the mount is only
# touched once the box is known to be down, and otherwise nothing starts.
refused_untouched() { # refused_untouched <what> <env assignments...>
  local what="$1" rc; shift
  rm -f "$TMP_STATE/stopped"; printf 'planted\n' > "$STAGED/planted.md"; : > "$LOG"
  OUT=$( cd "$WORK" && env "$@" ./sandbox.sh 2>&1 ); rc=$?
  check "$what: the run is refused" "$(has "$OUT" "could not confirm that 'test-earner' is stopped")" "$OUT"
  check "$what: exits 1" "$(is "$rc" 1)" "$OUT"
  check "$what: the mount is left alone" "$([ -f "$STAGED/planted.md" ] && echo 0 || echo 1)" "$OUT"
  check "$what: no session starts" "$(nolog "dangerously-skip-permissions")" "$(cat "$LOG")"
}
refused_untouched "a stop that fails" STUB_STOP=fail
refused_untouched "a stop that exits 0 with the box still up" STUB_STOP=noop
refused_untouched "the same, read off the plain table" STUB_STOP=noop STUB_LS_JSON=0
refused_untouched "a stop that fails with no readable status" STUB_STOP=fail STUB_LS_JSON=0 STUB_LS_TABLE=0

touch "$TMP_STATE/stopped"
OUT=$(STUB_STOP=fail run_keep); LOGGED=$(cat "$LOG")
check "a failing stop on an already stopped box still runs" "$(has "$LOGGED" "dangerously-skip-permissions")" "$OUT"
check "and still refreshes the copy" "$([ ! -e "$STAGED/planted.md" ] && echo 0 || echo 1)" "$OUT"
rm -f "$TMP_STATE/stopped"
OUT=$(STUB_LS_JSON=0 STUB_LS_TABLE=0 run_keep); LOGGED=$(cat "$LOG")
check "a clean stop is enough when no status can be read" "$(has "$LOGGED" "dangerously-skip-permissions")" "$OUT"

# ------------------------------------------------ 12: a leg ends when the run does
# Claude Code stays interactive after the summary, so only the marker says the
# run is over. Anything but budget_spent used to idle the box to the time cap.
for st in budget_spent goal_met auth_failed error; do
  OUT=$(STUB_EXISTS=1 STUB_MARKER="$st" run_case --earn 200cr)
  check "a $st marker ends the leg" "$(hasnt "$OUT" "nothing stopped the box")" "$OUT"
  check "a $st marker is named when the leg ends" "$(has "$OUT" "$st")" "$OUT"
done
# Every later leg would hold the same dead token, so --loop stops and says so,
# but only when slashwork rejects the HOST's token too. Tasks can write the marker.
printf 'host-tok\n' > "$HOME/.slashwork/token"
legs_created() { printf '%s\n' "$LOGGED" | grep -c '^create --name test-earner'; }
for code in 401 403; do
  OUT=$(STUB_EXISTS=0 STUB_MARKER=auth_failed STUB_ME=$code run_case --loop 2 30m); LOGGED=$(cat "$LOG")
  check "--loop stops when slashwork answers $code for the host token" "$(is "$(legs_created)" 1)" "$LOGGED"
  check "--loop names the way to replace the token ($code)" "$(has "$OUT" "/earn init --reauth")" "$OUT"
done
check "the host token is never on a command line" "$(nolog "host-tok")" "$(cat "$LOG")"
check "a rejected host token exits 3" \
  "$(is "$(STUB_EXISTS=0 STUB_MARKER=auth_failed STUB_ME=401 rc_of --loop 2 30m)" 3)" ""
for code in 200 000 503; do
  OUT=$(STUB_EXISTS=0 STUB_MARKER=auth_failed STUB_ME=$code run_case --loop 2 30m); LOGGED=$(cat "$LOG")
  check "an auth_failed marker alone does not stop --loop ($code)" "$(is "$(legs_created)" 2)" "$LOGGED"
  check "--loop finishes its legs ($code)" "$(has "$OUT" "all 2 legs done")" "$OUT"
  check "the owner is not told the token was rejected ($code)" "$(hasnt "$OUT" "/earn init --reauth")" "$OUT"
done

# ------------------------------------------------------- 10: the harness itself
check "hasnt fails on empty input" "$(is "$(hasnt "" anything)" 1)" ""
BIG="needle
$(seq 1 40000)"
check "has finds an early needle in a large input" "$(has "$BIG" needle)" ""
check "hasnt sees an early needle in a large input" "$(is "$(hasnt "$BIG" needle)" 1)" ""

echo
if [ "$FAILED" -eq 0 ]; then echo "all sandbox.sh tests passed"; else echo "sandbox.sh tests FAILED"; fi
exit "$FAILED"
