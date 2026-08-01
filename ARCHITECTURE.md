# Architecture

This document describes how ultracode is built and why. For what it is and how
to use it, see [README.md](README.md).

## The core idea

Every shipping implementation of an "ultra" tier does two things at once:

1. **Raises reasoning effort** — a model-level knob.
2. **Changes orchestration policy** — a harness-level knob, specifically
   flipping delegation from *opt-in* to *default*.

Copilot CLI exposes no reasoning-effort parameter to plugins, so ultracode
cannot do (1) directly. It therefore invests entirely in (2), plus a
*behavioural* substitute for (1): a doctrine that mandates explicit reasoning,
and a gate that refuses to let a file-modifying turn end on an unverified claim.

The design constraint that follows from this: **ultra mode must be more than a
prompt.** A prompt is advisory and the model can drift from it over a long
session. So the plugin is built as a small control loop around the turn, with
state on disk and enforcement in hooks.

## Layers

ultracode is four layers, deliberately separated by how often they change and
how much they cost to send:

| Layer | Artifact | Sent to the model | Cost |
| --- | --- | --- | --- |
| Doctrine | `skills/ultra/SKILL.md` | On demand, via skill loading | Large, loaded rarely |
| Directive | `$UltraDirective` in the scripts | Appended to every prompt | Small, sent constantly |
| Cast | `agents/*.agent.md` | Only when a `task` call spawns one | Per delegation |
| Control | `scripts/ultra.*` + `hooks/hooks.json` | Never — it *is* the harness | Free |

The split between **doctrine** and **directive** is the important one. The full
doctrine is too long to re-send on every prompt, and the directive is too terse
to be the only statement of intent. So the directive acts as a persistent
reminder that keeps the doctrine salient, while the doctrine carries the detail.

## Control flow

A single turn with ultra mode ON:

```
  user prompt
      │
      ▼
┌─────────────────────┐
│ userPromptTransformed│  hook-prompt
└─────────────────────┘  reads transformedPrompt, appends <ultra_mode>
      │                  returns {} if parse failed  (fail-safe)
      ▼
   ┌──────┐
   │ model│ ─── task tool ──▶ subagent
   └──────┘                     │
      │                    ┌──────────────────┐
      │                    │  subagentStart   │ hook-subagent-start
      │                    └──────────────────┘ prepends rigor directive
      │  edit / create / apply_patch
      ▼
┌─────────────────────┐
│    postToolUse      │  hook-mark-dirty
└─────────────────────┘  touch <session>.dirty
      │
      │ model tries to end the turn
      ▼
┌─────────────────────┐
│      agentStop      │  hook-stop
└─────────────────────┘
      │
      ├── dirty && !stop_hook_active ──▶ {"decision":"block", reason: gate}
      │                                   clears .dirty, model must verify
      │                                            │
      │                                            └──▶ back to the model, once
      │
      └── otherwise ──────────────────▶ {}   turn ends
```

`sessionStart` sits outside this loop: it re-injects the directive when a
session is resumed, so the mode survives `/resume` without the user re-toggling.

## State machine

State is two marker files per session under
`${COPILOT_HOME:-~/.copilot}/ultracode/state/`:

| Marker | Meaning | Set by | Cleared by |
| --- | --- | --- | --- |
| `<sessionId>.on` | ultra mode enabled | `/ultra on`, `/ultra toggle` | `/ultra off`, `/ultra toggle` |
| `<sessionId>.dirty` | files modified this turn | `postToolUse` | `agentStop`, always |

Marker files rather than a JSON store, for three reasons: concurrent hook
invocations never need to read-modify-write the same file, existence checks are
atomic enough for this purpose, and a corrupt state file cannot break a session
— at worst the mode reads as off.

`sessionId` is sanitized (`[^A-Za-z0-9._-]` → `_`) before being used as a
filename, so a hostile or unusual session id cannot escape the state directory.

### Session id resolution

Hook handlers read `sessionId` from the payload, falling back to `session_id`,
then to the `COPILOT_AGENT_SESSION_ID` environment variable, then to `default`.
The `on` / `off` / `toggle` / `status` subcommands have no payload and rely on
the environment variable — which Copilot CLI sets for tool invocations, so the
slash command and the hooks agree on which session they are talking about.

## Activation paths

There are two, mirroring Claude Code's design of a setting *and* a keyword:

| Path | Scope | Marks dirty? | Verification gate? |
| --- | --- | --- | --- |
| `/ultra on` | Whole session, persists across `/resume` | Yes | Yes |
| `ultrathink` keyword in a prompt | That one turn | No | No |

The keyword path deliberately does not write state. It is a lightweight
escalation for a single hard question, so it injects the doctrine without
turning on the enforcement machinery. Matching is whole-word and
case-insensitive, so `ultrathinking` does not match and referring to this plugin
by name does not either.

## Safety properties

These are the invariants the implementation is written to preserve. Each maps to
a real failure mode considered during design:

1. **Never destroy a prompt.** `modifiedTransformedPrompt` *replaces* the
   model-facing content rather than appending to it. If the handler emitted it
   based on an empty or unparseable payload, the user's actual prompt would be
   silently discarded and the model would see only the directive. Every prompt
   handler therefore returns `{}` unless the original content was parsed
   successfully.

2. **Never loop.** `agentStop` blocking is the one place a hook can put the
   model back to work. The handler blocks only when `stop_hook_active` is false
   and clears `.dirty` in the same step, so a forced turn can always complete.
   Copilot CLI's own cap is 8 consecutive blocks; this design never reaches 2.

3. **Never deny a tool call.** Command `preToolUse` hooks are fail-closed in
   Copilot CLI — a crash or non-zero exit denies the call. ultracode registers no
   `preToolUse` hook at all, so a bug in this plugin cannot block the agent from
   working.

4. **Inert when off.** Every handler checks state first and returns `{}` when the
   mode is off. Installing the plugin has no effect on a session until it is
   explicitly enabled.

5. **Idempotent injection.** Handlers skip injection if `<ultra_mode>` is already
   present, so overlapping hooks cannot stack duplicate directives.

6. **Degrade, never corrupt.** On Unix the prompt handler needs `jq` or `python3`
   to round-trip JSON safely; with neither, it returns `{}` rather than emitting
   hand-built JSON that could mangle the prompt. The rest of the mode still
   works.

## Delegation model

The three agents are peers, not a hierarchy:

| Agent | Tools | Role |
| --- | --- | --- |
| `ultracode:ultra-planner` | read-only | Decompose a task into independent, parallelizable workstreams |
| `ultracode:ultra-implementer` | all | Execute one workstream end to end |
| `ultracode:ultra-verifier` | read-only | Independently confirm the work, without trusting the implementer's report |

Two rules govern their use, both inherited from how Codex bounds proactive mode:

- **Delegation is not recursive.** The `subagentStart` directive raises a
  subagent's rigor but never instructs it to delegate further. Codex explicitly
  excludes `SessionSource::SubAgent` from proactive mode for the same reason —
  unbounded fan-out is a cost and coherence disaster.
- **Agents share one filesystem.** They are parallel, not isolated. The doctrine
  therefore requires that no two concurrently running agents be assigned the same
  file, since there is no merge step to reconcile conflicting edits.

Agents intentionally do not pin a `model` in their frontmatter, so they inherit
the user's current model preference rather than overriding it.

## Extending it

- **Change the doctrine** — edit `skills/ultra/SKILL.md`. No code change needed.
- **Change what is always in context** — edit `$UltraDirective` /
  `$ULTRA_DIRECTIVE` in *both* `scripts/ultra.ps1` and `scripts/ultra.sh`. These
  are duplicated by design so each script is dependency-free and self-contained.
- **Change when the gate fires** — edit the `hook-stop` branch. The matcher for
  what counts as a mutation lives in `hooks/hooks.json`.
- **Add an agent** — drop a `.agent.md` in `agents/` and reference it as
  `ultracode:<name>`. Bare names silently fail to resolve.

After any edit, re-run `copilot plugin install ./ultracode`: the CLI reads from a
cached copy at `~/.copilot/installed-plugins/_direct/ultracode`, not from the
source tree.

## Testing

The handlers are plain stdin→stdout JSON filters, so they can be exercised
directly without running a session:

```powershell
$s = "./scripts/ultra.ps1"
$env:COPILOT_AGENT_SESSION_ID = "test"

& $s on
'{"sessionId":"test","transformedPrompt":"hello"}' | pwsh -NoProfile -File $s hook-prompt
# -> {"modifiedTransformedPrompt":"hello\n\n<ultra_mode>..."}

'not json' | pwsh -NoProfile -File $s hook-prompt
# -> {}   (fail-safe)

'{"sessionId":"test","stop_hook_active":false}' | pwsh -NoProfile -File $s hook-stop
# -> {} unless .dirty exists, else {"decision":"block",...}

& $s off
```

The cases worth re-checking after any change: malformed stdin returns `{}`, the
keyword matches whole-word only, and `hook-stop` never blocks twice in a row.
