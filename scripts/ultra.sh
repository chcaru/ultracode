#!/usr/bin/env bash
# ultracode - ultra mode state machine and hook handler for GitHub Copilot CLI.
#
# Replicates the semantics of Codex's ReasoningEffort::Ultra ("Maximum reasoning
# with automatic task delegation") client-side, since Copilot CLI cannot set a
# server-side reasoning effort tier.
#
# Subcommands:
#   on | off | toggle | status   - manage per-session ultra state
#   hook-session-start           - sessionStart hook handler
#   hook-prompt                  - userPromptTransformed hook handler
#   hook-mark-dirty              - postToolUse hook handler (mutation tracking)
#   hook-stop                    - agentStop hook handler (verification gate)
#   hook-subagent-start          - subagentStart hook handler
#
# Hook handlers read the event payload as JSON on stdin and write exactly one
# JSON object to stdout.

set -uo pipefail

CMD="${1:-status}"

state_dir() {
  local base="${COPILOT_HOME:-$HOME/.copilot}"
  local dir="$base/ultracode/state"
  mkdir -p "$dir" 2>/dev/null || true
  printf '%s' "$dir"
}

# Extracts a top-level string field from JSON. Only used for short, safe values
# such as session ids; never used to round-trip user-authored text.
json_str_field() {
  local json="$1" key="$2"
  printf '%s' "$json" \
    | tr -d '\n' \
    | sed -n "s/.*\"$key\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" \
    | head -n 1
}

resolve_session_id() {
  local json="${1:-}" sid=""
  if [ -n "$json" ]; then
    sid="$(json_str_field "$json" sessionId)"
    [ -z "$sid" ] && sid="$(json_str_field "$json" session_id)"
  fi
  [ -z "$sid" ] && sid="${COPILOT_AGENT_SESSION_ID:-}"
  [ -z "$sid" ] && sid="default"
  printf '%s' "$sid"
}

marker() {
  local sid safe
  sid="$1"
  safe="$(printf '%s' "$sid" | tr -c 'A-Za-z0-9._-' '_')"
  printf '%s/%s.%s' "$(state_dir)" "$safe" "$2"
}

ultra_enabled() { [ -f "$(marker "$1" on)" ]; }

read_stdin() { cat 2>/dev/null || true; }

# Returns the name of a usable JSON encoder, or empty if none is available.
json_tool() {
  if command -v jq >/dev/null 2>&1; then printf 'jq'
  elif command -v python3 >/dev/null 2>&1; then printf 'python3'
  fi
}

# Emits {"<key>": "<value>"} with correct JSON escaping.
emit_json_field() {
  local key="$1" value="$2" tool
  tool="$(json_tool)"
  case "$tool" in
    jq)      printf '%s' "$value" | jq -Rs --arg k "$key" '{($k): .}' ;;
    python3) KEY="$key" VALUE="$value" python3 -c 'import json,os;print(json.dumps({os.environ["KEY"]: os.environ["VALUE"]}))' ;;
    *)       printf '{}' ;;
  esac
}

read -r -d '' ULTRA_DIRECTIVE <<'EOF' || true

<ultra_mode>
ULTRA MODE IS ACTIVE. Maximum reasoning depth with automatic task delegation.

- Think before acting. For any non-trivial request, reason through the problem,
  name your assumptions, and consider at least two approaches before committing.
- DELEGATE BY DEFAULT. Decompose the work into independent workstreams and
  dispatch them to subagents in parallel with the `task` tool. Keep only the
  non-parallelizable critical path in your own context. Prefer
  `ultracode:ultra-planner` for decomposition, `ultracode:ultra-implementer`
  for workstreams, and `ultracode:ultra-verifier` to independently confirm
  results.
- Never claim something works. Prove it by running a command and reading output.
- Do not stop at a partial solution. Iterate until the task is genuinely done.
</ultra_mode>
EOF

read -r -d '' SUBAGENT_DIRECTIVE <<'EOF' || true
<ultra_mode>
Ultra mode is active in the parent session. Hold yourself to the same bar:
reason before acting, verify every claim by actually running commands and
reading output, and report exactly what you verified versus what you assumed.
Be concrete and cite file paths with line numbers.
</ultra_mode>
EOF

read -r -d '' VERIFICATION_GATE <<'EOF' || true
ULTRA MODE VERIFICATION GATE - you modified files this turn, so before you finish:

1. Re-read every file you changed and confirm the change is complete and correct.
2. Actually run the narrowest build/test/lint command that covers your change and
   read the output. If none exists, say so explicitly rather than implying success.
3. State plainly what you VERIFIED by running something, versus what you ASSUMED.
4. If anything is unverified, incomplete, or broken, fix it now.

If you have already done all of the above this turn, reply with a one-line
confirmation of what you ran and its result, then stop.
EOF

case "$CMD" in
  on)
    sid="$(resolve_session_id)"; printf 'ultra' > "$(marker "$sid" on)"
    echo "ultra mode: ON (session $sid)" ;;

  off)
    sid="$(resolve_session_id)"; rm -f "$(marker "$sid" on)"
    echo "ultra mode: OFF (session $sid)" ;;

  toggle)
    sid="$(resolve_session_id)"
    if ultra_enabled "$sid"; then rm -f "$(marker "$sid" on)"; echo "ultra mode: OFF (session $sid)"
    else printf 'ultra' > "$(marker "$sid" on)"; echo "ultra mode: ON (session $sid)"; fi ;;

  status)
    sid="$(resolve_session_id)"
    if ultra_enabled "$sid"; then echo "ultra mode: ON (session $sid)"; else echo "ultra mode: OFF (session $sid)"; fi ;;

  hook-session-start)
    payload="$(read_stdin)"; sid="$(resolve_session_id "$payload")"
    if ultra_enabled "$sid"; then emit_json_field additionalContext "$ULTRA_DIRECTIVE"; else printf '{}'; fi ;;

  hook-prompt)
    payload="$(read_stdin)"; sid="$(resolve_session_id "$payload")"
    # One-turn escalation: the `ultrathink` keyword applies the doctrine to this
    # turn only, without changing session state.
    keyword=0
    printf '%s' "$payload" | grep -qiE '(^|[^A-Za-z0-9_])ultrathink([^A-Za-z0-9_]|$)' && keyword=1
    if ! ultra_enabled "$sid" && [ "$keyword" -eq 0 ]; then printf '{}'; exit 0; fi
    tool="$(json_tool)"
    # Without a JSON parser we cannot safely round-trip the prompt, so no-op.
    if [ -z "$tool" ]; then printf '{}'; exit 0; fi
    case "$tool" in
      jq)
        # Fail safe: modifiedTransformedPrompt REPLACES the model-facing content,
        # so never emit it unless the original content was read successfully.
        printf '%s' "$payload" | jq -c --arg d "$ULTRA_DIRECTIVE" \
          'if (.transformedPrompt | type) != "string" then {}
           elif (.transformedPrompt | contains("<ultra_mode>")) then {}
           else {modifiedTransformedPrompt: (.transformedPrompt + "\n" + $d)} end' ;;
      python3)
        DIRECTIVE="$ULTRA_DIRECTIVE" python3 -c '
import json,os,sys
try: p=json.load(sys.stdin)
except Exception: print("{}"); sys.exit(0)
cur=p.get("transformedPrompt")
if not isinstance(cur,str) or "<ultra_mode>" in cur: print("{}")
else: print(json.dumps({"modifiedTransformedPrompt": cur+"\n"+os.environ["DIRECTIVE"]}))
' <<< "$payload" ;;
    esac ;;

  hook-mark-dirty)
    payload="$(read_stdin)"; sid="$(resolve_session_id "$payload")"
    if ultra_enabled "$sid"; then printf '1' > "$(marker "$sid" dirty)"; fi
    printf '{}' ;;

  hook-stop)
    payload="$(read_stdin)"; sid="$(resolve_session_id "$payload")"
    dirty="$(marker "$sid" dirty)"
    forced=0
    printf '%s' "$payload" | tr -d ' \n' | grep -q '"stop_hook_active":true' && forced=1
    if ultra_enabled "$sid" && [ -f "$dirty" ] && [ "$forced" -eq 0 ]; then
      rm -f "$dirty"
      if [ -n "$(json_tool)" ]; then
        REASON="$VERIFICATION_GATE" python3 -c 'import json,os;print(json.dumps({"decision":"block","reason":os.environ["REASON"]}))' 2>/dev/null \
          || printf '%s' "$VERIFICATION_GATE" | jq -Rs '{decision:"block",reason:.}'
      else printf '{}'; fi
    else
      rm -f "$dirty" 2>/dev/null || true
      printf '{}'
    fi ;;

  hook-subagent-start)
    payload="$(read_stdin)"; sid="$(resolve_session_id "$payload")"
    if ultra_enabled "$sid"; then emit_json_field additionalContext "$SUBAGENT_DIRECTIVE"; else printf '{}'; fi ;;

  *)
    echo "unknown command: $CMD"
    echo "usage: ultra.sh [on|off|toggle|status]"
    exit 1 ;;
esac
