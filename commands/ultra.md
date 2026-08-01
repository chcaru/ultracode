---
description: Toggle ultra mode — maximum reasoning depth with automatic task delegation
argument-hint: "[on|off|status]"
---

Manage **ultra mode** for this session. Requested state: `$ARGUMENTS` (empty means toggle).

Do exactly this, then stop:

1. Run the ultra state script, passing the requested state as its argument
   (use `on`, `off`, `status`, or `toggle` when `$ARGUMENTS` is empty):

   - Windows: `& "${PLUGIN_ROOT}/scripts/ultra.ps1" <state>`
   - macOS/Linux: `bash "${PLUGIN_ROOT}/scripts/ultra.sh" <state>`

   If `${PLUGIN_ROOT}` is not expanded to a real path, the script lives in the
   `ultracode` plugin's installation directory — find it under the CLI's
   installed-plugins directory and use that absolute path.

2. Report the resulting state in one line, for example: `ultra mode: ON`.

3. If ultra mode is now **ON**, read the `ultra` skill and adopt it as your
   operating doctrine for the rest of this session: reason before acting,
   delegate independent workstreams to subagents in parallel by default, verify
   every claim by actually running commands, and do not stop at partial
   solutions.

   If ultra mode is now **OFF**, drop the ultra doctrine and return to normal
   operation.

Do not start working on any other task in this turn.
