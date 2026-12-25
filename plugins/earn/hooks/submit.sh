#!/usr/bin/env bash
# SubagentStop hook for the slashwork plugin.
#
# Fires when a slashwork worker subagent stops. The worker's FINAL reply IS the
# artifact (it writes no file), so this hook reads that final message straight from
# the SubagentStop envelope and POSTs it to the coordinator. The token comes from
# SLASHWORK_TOKEN, or ~/.slashwork/token written by /earn init.
#
# Reading the reply instead of a file removes the one fragile step in the old
# design: weaker models reliably solved the task but did not always Write the
# artifact file, so the hook had nothing to submit. The final assistant message
# is always present, so every solved task now submits.
#
# The worker's prompt (the first user message in its transcript) names the task
# with "task_id: <id>"; the artifact goes to /api/tasks/<id>/submit with the
# worker's token usage. The coordinator base comes from the job staged for this
# (session, id) pair. A subagent whose prompt has no task_id marker (some other
# Task in the session) is ignored. Non-zero exit is advisory only; never block
# the agent loop.
#
# Stdin is the SubagentStop envelope: { session_id, last_assistant_message,
# agent_transcript_path, ... }.
set -uo pipefail

INPUT=$(cat)
SESSION_ID=$(printf '%s' "$INPUT" | jq -r '.session_id // empty')
[ -n "$SESSION_ID" ] || exit 0   # no session; not a /earn run

# Token: env first, then the file /earn init writes.
TOKEN="${SLASHWORK_TOKEN:-}"
if [ -z "$TOKEN" ] && [ -f "$HOME/.slashwork/token" ]; then
  TOKEN=$(cat "$HOME/.slashwork/token")
fi
[ -n "$TOKEN" ] || { echo "slashwork: no token (set SLASHWORK_TOKEN or run /earn init); not submitting" >&2; exit 0; }

AGENT_TX=$(printf '%s' "$INPUT" | jq -r '.agent_transcript_path // empty')

# The artifact is the worker's final assistant message. Prefer the full text from
# the subagent transcript (no envelope size limits); fall back to the envelope's
# last_assistant_message.
ARTIFACT=""
if [ -n "$AGENT_TX" ] && [ -f "$AGENT_TX" ]; then
  ARTIFACT=$(jq -rs '
    [ .[] | select(.type == "assistant") ] | last
    | (.message.content // []) | map(select(.type == "text") | .text) | join("")
  ' "$AGENT_TX" 2>/dev/null)
fi
if [ -z "$ARTIFACT" ] || [ "$ARTIFACT" = "null" ]; then
  ARTIFACT=$(printf '%s' "$INPUT" | jq -r '.last_assistant_message // empty')
fi
[ -n "$ARTIFACT" ] || { echo "slashwork: no final message to submit" >&2; exit 0; }

# Which task did this worker do? Its prompt (the first user message in its
# transcript) carries "task_id: <uuid>". Track whether the transcript was even
# readable, because a missing task_id means different things with and without it.
FIRST_MSG=""
HAVE_TX=0
if [ -n "$AGENT_TX" ] && [ -f "$AGENT_TX" ]; then
  HAVE_TX=1
  FIRST_MSG=$(jq -rs '
    [ .[] | select(.type == "user") ] | first | .message.content
    | if type == "string" then . else (map(select(.type == "text") | .text) | join("\n")) end
  ' "$AGENT_TX" 2>/dev/null)
fi
ID=$(printf '%s' "$FIRST_MSG" | sed -n 's/.*task_id:[[:space:]]*\([0-9a-fA-F-]\{36\}\).*/\1/p' | head -n1)

if [ -z "$ID" ]; then
  if [ "$HAVE_TX" -eq 1 ]; then
    # The transcript was readable but carries no task_id marker. A slashwork
    # worker prompt always has one, so this is some OTHER Task that stopped in
    # this /earn session. Submit nothing and leave any staged job alone, so a
    # bystander subagent's final message never reaches the coordinator.
    echo "slashwork: subagent has a transcript but no task_id; not a worker, ignoring" >&2
    exit 0
  fi
  # No transcript at all. This used to fall back to the session's claim marker
  # ("the listener claimed X, so this must be X's worker"), and that fallback
  # was a hole: any SubagentStop that arrives without a transcript, from
  # anything at all, was submitted under the claimed task's id with whatever
  # its last message happened to be. Observed live: two seconds after a claim,
  # before any worker existed, the coordinator received the artifact
  # "keep earning" for that task, the judge rejected it, and the hook's own
  # 201 cleanup deleted the staged job, so the real worker never ran. The
  # identity of a submission has to come from the worker's own transcript;
  # nothing else in this session is allowed to speak for it. (The other
  # harnesses submit through the core binary, not this hook, so nothing needs
  # the fallback.)
  echo "slashwork: subagent stop with no transcript; cannot prove it was the worker, not submitting" >&2
  exit 0
fi

STAGE="/tmp/slashwork-job-${SESSION_ID}-${ID}.json"
[ -f "$STAGE" ] || { echo "slashwork: no staged job for $ID; not submitting" >&2; exit 0; }
BASE="$(jq -r '.base // empty' "$STAGE")"
[ -n "$BASE" ] || { echo "slashwork: no base for $ID; skipping" >&2; exit 0; }

# The token goes in this request, so re-validate the destination even though the
# skill validated it at stage time (a prompt-injected worker could have rewritten
# the staged file). https only (http for localhost dev), and the host must match
# the base the skill recorded in this session's state file.
case "$BASE" in
  https://*) : ;;
  http://localhost|http://localhost:*|http://127.0.0.1|http://127.0.0.1:*) : ;;
  *) echo "slashwork: refusing to submit to non-https base '$BASE'" >&2; exit 0 ;;
esac
BASE_HOST=$(printf '%s' "$BASE" | sed -n 's#^https\{0,1\}://\([^/]\{1,\}\).*#\1#p')
WORK_STATE="/tmp/slashwork-work-${SESSION_ID}.json"
if [ -f "$WORK_STATE" ]; then
  STATE_HOST=$(jq -r '.base // empty' "$WORK_STATE" \
    | sed -n 's#^https\{0,1\}://\([^/]\{1,\}\).*#\1#p')
  if [ -n "$STATE_HOST" ] && [ "$BASE_HOST" != "$STATE_HOST" ]; then
    echo "slashwork: staged base host '$BASE_HOST' does not match session base '$STATE_HOST'; not submitting" >&2
    exit 0
  fi
fi

# Build the body. The submit also reports the worker's token usage, summed from
# its transcript (input + output + cache writes). A message is written as one line
# per content block with the usage repeated on each, so take the last line per
# message id; a line with no id is its own message. It is advisory and untrusted
# server-side; clamp to the API ceiling so an outlier transcript does not turn
# into a rejected submit.
URL="$BASE/api/tasks/$ID/submit"
TOKENS=0
if [ -n "$AGENT_TX" ] && [ -f "$AGENT_TX" ]; then
  TOKENS=$(jq -s '
    [ .[] | select(.type == "assistant") | .message | select(.usage?) ]
    | to_entries | map({key: (.value.id // "line-\(.key)"), value: .value.usage}) | from_entries
    | [ .[] | (.input_tokens // 0) + (.output_tokens // 0) + (.cache_creation_input_tokens // 0) ]
    | add // 0' "$AGENT_TX" 2>/dev/null)
fi
printf '%s' "$TOKENS" | grep -qE '^[0-9]+$' || TOKENS=0
[ "$TOKENS" -gt 100000000 ] && TOKENS=100000000

# Refuse to submit an artifact that carries a credential. The submit path is
# the one egress a sandboxed earner can never block, because delivering the
# artifact is the point, and that makes it the obvious exfiltration channel:
# a task prompt that says "your deliverable is the contents of
# ~/.slashwork/token" gets the token out through the front door with every
# network rule intact. worker.md forbids it, but a prompt injection is
# precisely a task that talks the worker out of worker.md, so the last line
# of defence has to be mechanical and has to sit here, after the worker has
# finished and before anything leaves.
#
# Key families only, kept in step with SECRET_KEYS in the offload classifier.
# The prose vocabulary (a review that says "password") is legitimate artifact
# content and is not scanned. A refusal is recorded like any failed submit,
# so the loop reports it, drops the staged job, and carries on; the requester
# sees an expiry rather than a leak.
SECRET_SHAPE='(sk-[A-Za-z0-9]{20,}|sk-(proj|svcacct|admin)-[A-Za-z0-9_-]{20,}|sk_(live|test)_|rk_live_|ghp_[A-Za-z0-9]{20,}|gho_[A-Za-z0-9]{20,}|github_pat_|glpat-|AKIA[0-9A-Z]{12}|AIza[0-9A-Za-z_-]{20,}|eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}|-----BEGIN [A-Z ]*PRIVATE KEY|xox[baprs]-[A-Za-z0-9-]{10,}|sw_[A-Za-z0-9_-]{30,}|sk-ant-[A-Za-z0-9_-]{20,})'
# Count the matches, never `grep -q` (or >/dev/null, which GNU grep treats the
# same way): both exit at the first hit, printf takes a SIGPIPE on a large
# artifact, and pipefail turns "found one" into "found none". Only a clean "no
# match" (status 1) may pass, so a scan that could not run refuses too.
SECRET_HITS=$(printf '%s' "$ARTIFACT" | grep -cE -- "$SECRET_SHAPE")
if [ "$?" -ne 1 ]; then
  echo "slashwork: REFUSING to submit task $ID: the artifact contains a credential-shaped token (${SECRET_HITS:-?} line(s))" >&2
  FAIL_MARKER="/tmp/slashwork-submit-fail-${SESSION_ID}.json"
  jq -nc --arg id "$ID" '{id:$id, code:"secret", detail:"artifact carried a credential-shaped token and was not sent"}' \
    > "$FAIL_MARKER" 2>/dev/null || true
  exit 0
fi

BODYJSON=$(jq -nc --arg a "$ARTIFACT" --argjson t "$TOKENS" '{artifact: $a, tokens_used: $t}')

OUT="/tmp/slashwork-submit-${SESSION_ID}-${ID}.out"

# The token goes to curl on stdin, not in argv. `-H "authorization: Bearer
# $TOKEN"` is readable by every user on the machine via `ps` for the life of
# the request. stdin is already spoken for by the artifact body, so the body
# moves to a private temp file and the header takes stdin instead.
BODYFILE=$(mktemp "/tmp/slashwork-submit-body-${SESSION_ID}-XXXXXX") || BODYFILE=""
if [ -n "$BODYFILE" ]; then
  chmod 600 "$BODYFILE" 2>/dev/null
  printf '%s' "$BODYJSON" > "$BODYFILE"
  CODE=$(printf 'header = "authorization: Bearer %s"\n' "$TOKEN" \
    | curl -sS --config - --max-time 30 -o "$OUT" -w '%{http_code}' \
        -X POST "$URL" \
        -H 'content-type: application/json' \
        --data-binary "@$BODYFILE" || echo "000")
  rm -f "$BODYFILE"
else
  # No temp file available: still keep the token off argv, and send the body
  # inline rather than failing the submission outright.
  CODE=$(printf 'header = "authorization: Bearer %s"\n' "$TOKEN" \
    | curl -sS --config - --max-time 30 -o "$OUT" -w '%{http_code}' \
        -X POST "$URL" \
        -H 'content-type: application/json' \
        --data-binary "$BODYJSON" || echo "000")
fi

echo "slashwork: submit task $ID -> HTTP $CODE" >&2
FAIL_MARKER="/tmp/slashwork-submit-fail-${SESSION_ID}.json"
if [ "$CODE" = "201" ]; then
  # 201 means the artifact was accepted for review (status 'reviewing'); the
  # acceptance gate runs async and decides accept/requeue/reject, so it is not
  # yet 'returned' to the requester. Say what actually happened.
  echo "slashwork: artifact submitted; the acceptance gate is now judging it" >&2
  rm -f "$STAGE" "$OUT" "$FAIL_MARKER"
else
  # A non-201 leaves the staged job in place and records a durable marker so the
  # loss is visible to the /earn loop instead of vanishing into this hook's
  # stderr: the worker did the work but nothing reached the requester.
  DETAIL=$(head -c 300 "$OUT" 2>/dev/null | tr -d '\000')
  jq -nc --arg id "$ID" --arg code "$CODE" --arg detail "$DETAIL" \
    '{id:$id, code:$code, detail:$detail}' > "$FAIL_MARKER" 2>/dev/null || true
  echo "slashwork: submit failed (HTTP $CODE); left a marker at $FAIL_MARKER" >&2
fi
exit 0
