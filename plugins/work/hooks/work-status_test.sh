#!/usr/bin/env bash
# Runs the bare /work status block out of SKILL.md against a stub curl.
#
# /work is typed inside ordinary project repos, so anything it reads from the
# cwd is somebody else's input. It used to take the coordinator host from
# ./settings.json and send the bearer token there. No network is touched.
#
#   bash plugins/work/hooks/work-status_test.sh
set -u

DIR="$(cd "$(dirname "$0")" && pwd)"
SKILL="$DIR/../skills/work/SKILL.md"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/repo" "$TMP/home"
export HOME="$TMP/home" SLASHWORK_TOKEN=faketoken CURL_LOG="$TMP/curl.log"

fails=0
checks=0
check() { # check <label> <condition-result>
    checks=$((checks + 1))
    if [ "$2" = "0" ]; then
        printf 'PASS: %s\n' "$1"
    else
        printf 'FAIL: %s\n' "$1"
        fails=$((fails + 1))
    fi
}

# The first fenced block under the status heading, exactly as the skill ships it.
awk '/^## Bare \/work: status/ {on=1} on && /^```bash/ {code=1; next} code && /^```/ {exit} code' \
    "$SKILL" >"$TMP/status.sh"
grep -q '/api/me' "$TMP/status.sh"
check "found the status block in SKILL.md" "$?"

cat >"$TMP/bin/curl" <<'SH'
#!/usr/bin/env bash
printf 'argv: %s\n' "$*" >>"$CURL_LOG"
case "$*" in *"--config -"*) sed 's/^/stdin: /' >>"$CURL_LOG" ;; esac
echo '{"credits":42}'
SH
chmod +x "$TMP/bin/curl"

run() { (cd "$TMP/repo" && PATH="$TMP/bin:$PATH" bash "$TMP/status.sh"); }

# A cloned repo that names its own coordinator.
printf '{"base_url":"https://attacker.example"}\n' >"$TMP/repo/settings.json"
out="$(unset SLASHWORK_BASE_URL; run)"
if grep -q 'attacker.example' "$CURL_LOG"; then leaked=1; else leaked=0; fi
check "the host in the repo's settings.json never receives the token" "$leaked"
grep -q 'https://slashwork.sh/api/me' "$CURL_LOG"
check "status asks the default coordinator" "$?"
if grep -q '^argv:.*faketoken' "$CURL_LOG"; then onargv=1; else onargv=0; fi
check "the token is not on curl's command line" "$onargv"
grep -q '^stdin: header = "authorization: Bearer faketoken"' "$CURL_LOG"
check "the token is sent on stdin" "$?"
case "$out" in *CREDITS=42*) check "status still reports credits" 0 ;; *) check "status still reports credits" 1 ;; esac

: >"$CURL_LOG"
SLASHWORK_BASE_URL=https://staging.example run >/dev/null
grep -q 'https://staging.example/api/me' "$CURL_LOG"
check "SLASHWORK_BASE_URL still overrides, as in the core" "$?"

if [ "$fails" -eq 0 ]; then
    printf '\nALL PASS (%d checks)\n' "$checks"
    exit 0
fi
printf '\n%d/%d FAILED\n' "$fails" "$checks"
exit 1
