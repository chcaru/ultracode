# ultracode

**Ultra mode for GitHub Copilot CLI** — maximum reasoning depth with automatic
task delegation.

## What it does

Turning ultra mode on changes three things about how the agent works:

- **It reasons before acting.** A doctrine skill requires naming assumptions and
  weighing alternatives before committing to an approach on non-trivial work.
- **It delegates by default.** Instead of doing everything in one context, it
  decomposes work into independent workstreams and dispatches them in parallel
  to three purpose-built subagents.
- **It has to prove its work.** Any turn that modifies files is intercepted
  before it can end and forced to re-read the changes, run a real
  build/test/lint command, and state what was *verified* versus what was
  *assumed*.

It is **off by default**, scoped **per session**, and completely inert until
enabled. See [ARCHITECTURE.md](ARCHITECTURE.md) for how it is built.

## What this replicates

OpenAI's Codex harness exposes a reasoning tier called `ultra`. In the
open-source repo it is a single enum variant:

```rust
// codex-rs/protocol/src/openai_models.rs
pub enum ReasoningEffort { None, Minimal, Low, Medium, High, XHigh, Max, Ultra, Custom(String) }
```

and the bundled model catalog describes it as:

> `{ "effort": "ultra", "description": "Maximum reasoning with automatic task delegation" }`
>
> — `codex-rs/models-manager/models.json` (`gpt-5.6-sol`, `gpt-5.6-terra`)

Notably, `ultra` is **not** purely a server-side tier. There is exactly one
client-side branch in the harness that keys off it, and it is the one that
matters — in `codex-rs/core/src/session/multi_agents.rs`:

```rust
pub(crate) fn effective_multi_agent_mode(turn_context: &TurnContext) -> Option<MultiAgentMode> {
    if turn_context.multi_agent_version != MultiAgentVersion::V2 {
        return None;
    }
    let multi_agent_mode = match &turn_context.config.multi_agent_v2.multi_agent_mode_hint_text {
        Some(hint_text) => MultiAgentMode::Custom(hint_text.clone()),
        None => match turn_context.effective_reasoning_effort() {
            Some(ReasoningEffort::Ultra) => MultiAgentMode::Proactive,      // <- the gate
            _ => MultiAgentMode::ExplicitRequestOnly,
        },
    };
    // ...
}
```

So "automatic task delegation" is concrete and client-side: at `ultra`, and only
at `ultra`, Codex swaps the delegation policy in the system prompt from
*"delegate only when the user explicitly asks"* to *"proactively spawn
sub-agents to fulfill the user's goals."* The `spawn_agent` / `followup_task` /
`send_message` / `wait_agent` / `interrupt_agent` / `list_agents` tools are
already registered for any multi-agent-v2 model; ultra changes the
**instructions about when to use them**, not the tool set.

What remains genuinely server-side is the deeper reasoning itself. And notably,
proactive mode is deliberately **not** cascaded: `SessionSource::Internal` and
`SessionSource::SubAgent` are excluded from it, so spawned agents do not
recursively fan out.

Copilot CLI has no reasoning-effort tier to set and no `spawn_agent` toolset, so
this plugin reproduces the same design with the primitives Copilot CLI does
have — the `task` tool, custom subagents, and hooks:

| Codex ultra mechanism | How ultracode reproduces it |
| --- | --- |
| `MultiAgentMode::Proactive` — swap the delegation policy in the system prompt | A delegate-by-default doctrine skill, plus a directive re-injected into every prompt while the mode is active. |
| `spawn_agent` fan-out over a shared filesystem with bounded concurrency | Parallel `task` calls to three purpose-built subagents, with an explicit no-two-agents-touch-the-same-file rule. |
| Proactive mode not cascaded to subagents | The `subagentStart` hook injects rigor requirements into subagents, but never tells them to delegate further. |
| Maximum reasoning (server-side in Codex) | Not reproducible directly; approximated by a hook-enforced verification gate that forces a proof pass after any turn that modified files. |

## Prior art: Codex vs Claude Code

Both shipping implementations of this idea converge on the same design —
**maximum reasoning effort plus an orchestration change** — which is why this
plugin implements both halves rather than just a "think harder" prompt.

| | Codex | Claude Code |
| --- | --- | --- |
| Name | `ultra` (a `ReasoningEffort` variant) | `ultracode` (an `/effort` level) |
| Effort | A distinct server-side tier above `xhigh` | Sends `xhigh` — the same tier `/effort xhigh` sends |
| Orchestration change | Delegation policy flips to `MultiAgentMode::Proactive` | Claude orchestrates dynamic workflows for substantive tasks |
| Activation | `model_reasoning_effort = "ultra"` on `gpt-5.6-sol` / `gpt-5.6-terra` (not `luna`) | `/effort ultracode`, `claude agents --effort ultracode`, `effortLevel` in `settings.json`, or the `ultracode` prompt keyword |
| Inspectable? | Yes — the gate is in the open-source `codex-rs` | No — the npm package is minified and `anthropics/claude-code` holds no harness source |

Claude Code's version is the closer analogue to a plugin, because the whole
thing is client-side: `ultracode` is not a model capability, it is a harness
setting that raises effort to `xhigh` *and* turns on dynamic workflow
orchestration. Codex splits the same behaviour across a server-side reasoning
tier and one client-side policy flip.

Two details from Claude Code that this plugin deliberately copies:

- **Keyword activation.** `ultracode` is a recognized prompt keyword, not only a
  setting, so a single turn can be escalated without changing session state.
  ultracode implements this as `ultrathink` (see above) to avoid colliding with
  its own name.
- **A bounded self-interrupt.** Claude Code's stop hook caps consecutive blocks
  (`CLAUDE_CODE_STOP_HOOK_BLOCK_CAP`, default 8) — the same cap Copilot CLI
  enforces on `agentStop`. This plugin's verification gate blocks at most once
  per dirty turn and clears its own marker, so it never approaches the cap.

For the record on Claude's *thinking* keywords, which are widely
mis-documented: `ultrathink` is still recognized, but as an in-context
instruction only — it does not change the effort parameter. `think` /
`think hard` / `think harder` are no longer recognized and pass through as
ordinary text, and the token budgets commonly cited for these keywords have no
primary source.

## Install

From the marketplace:

```shell
copilot plugin marketplace add chcaru/ultracode
copilot plugin install ultracode@ultracode
```

Or from a local clone:

```shell
git clone https://github.com/chcaru/ultracode
copilot plugin install ./ultracode
```

Then, in a session:

```
/ultra          # toggle
/ultra on       # enable
/ultra off      # disable
/ultra status   # report current state
```

Ultra mode is **off by default** and its state is **per session**. Enabling it
in one session does not affect any other session. State survives `/resume`.

### One-turn escalation

Include the word **`ultrathink`** anywhere in a prompt to apply the ultra
doctrine to that turn only, without changing session state:

```
ultrathink — why does the cache invalidation race only show up under load?
```

This mirrors Claude Code, where `ultracode` / `ultrathink` are recognized prompt
keywords in addition to the `/effort` setting. Matching is whole-word and
case-insensitive, so `ultrathinking` does not trigger it, and mentioning this
plugin by name does not either. The keyword injects the doctrine; the
verification gate applies only when the mode is toggled on.

> Local plugin installs are cached. After editing this plugin, re-run
> `copilot plugin install ./ultracode` to pick up the changes.

## Components

```
ultracode/
├── plugin.json                       # manifest
├── commands/ultra.md                 # /ultra slash command
├── skills/ultra/SKILL.md             # the ultra operating doctrine
├── agents/
│   ├── ultra-planner.agent.md        # decompose into a parallelizable plan (read-only)
│   ├── ultra-implementer.agent.md    # execute one workstream end to end
│   └── ultra-verifier.agent.md       # independently prove it works (read-only)
├── hooks/hooks.json                  # orchestration wiring
└── scripts/
    ├── ultra.ps1                     # state machine + hook handler (Windows)
    └── ultra.sh                      # state machine + hook handler (macOS/Linux)
```

Plugin agents are namespaced. Pass these exact names to the `task` tool:
`ultracode:ultra-planner`, `ultracode:ultra-implementer`,
`ultracode:ultra-verifier`.

## How it works

All five hooks call the same script with a different subcommand. When ultra mode
is off, every handler returns `{}` and the session behaves normally — the plugin
is inert until you turn it on.

| Hook | Behavior while ultra is ON |
| --- | --- |
| `sessionStart` | Injects the ultra directive, so the mode survives `/resume`. |
| `userPromptTransformed` | Appends the ultra directive to the model-facing content of every prompt, keeping the doctrine sticky without re-sending the full skill. |
| `postToolUse` (`edit`/`create`/`apply_patch`/`str_replace_editor`) | Marks the session as having mutated files this turn. |
| `agentStop` | If files were mutated, returns `decision: "block"` once to force a verification pass. |
| `subagentStart` | Prepends the same rigor requirements to every subagent's prompt. |

### The verification gate

This is the orchestration change that makes ultra mode more than a prompt. When
a turn that modified files tries to end, `agentStop` blocks it once and forces a
pass that requires re-reading the changed files, running a real test/build/lint
command, and stating explicitly what was **verified** versus what was
**assumed**.

The gate is deliberately bounded:

- It only fires when files were actually modified — conversational turns are
  never gated.
- It fires **at most once per turn**. The handler checks `stop_hook_active`, so
  the forced turn is always allowed to complete. There is no loop.
- It clears the mutation marker as it fires.

### State

State is two marker files per session under
`${COPILOT_HOME:-~/.copilot}/ultracode/state/`:

- `<sessionId>.on` — ultra mode is enabled
- `<sessionId>.dirty` — files were modified in the current turn

The session id comes from the hook payload's `sessionId`, falling back to the
`COPILOT_AGENT_SESSION_ID` environment variable that Copilot CLI exposes to
tools.

## Design notes

- **Fail-safe prompt rewriting.** `modifiedTransformedPrompt` *replaces* the
  model-facing content, so the handler never emits it unless it successfully
  parsed the original content. Empty or malformed stdin returns `{}` rather than
  risking the destruction of a user's prompt.
- **Idempotent injection.** The directive is skipped if `<ultra_mode>` is already
  present in the content.
- **No `preToolUse` hook.** Command `preToolUse` hooks are fail-closed in Copilot
  CLI — a crash would deny tool calls. Ultra mode deliberately avoids sitting on
  that path.
- **Portable handler.** On Unix the prompt-rewriting handler requires `jq` or
  `python3` to round-trip JSON safely. If neither is present it degrades to a
  no-op instead of corrupting the prompt; the rest of the mode still works.
- **Model choice is left alone.** The agents intentionally do not pin a `model`,
  so they follow your current model preference. Use `/model` and `/subagents` to
  control that, and `/fleet` for parallel subagent execution.

## Caveats

- Ultra mode raises cost and latency by design. It is for hard problems, not for
  every prompt.
- The doctrine explicitly warns against delegation theater and padding — effort
  is meant to scale with problem difficulty.

## License

MIT
