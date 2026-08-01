<#
.SYNOPSIS
  ultracode - ultra mode state machine and hook handler for GitHub Copilot CLI.

.DESCRIPTION
  Replicates the semantics of Codex's ReasoningEffort::Ultra ("Maximum reasoning
  with automatic task delegation") client-side, since Copilot CLI cannot set a
  server-side reasoning effort tier.

  Subcommands:
    on | off | toggle | status   - manage per-session ultra state
    hook-session-start           - sessionStart hook handler
    hook-prompt                  - userPromptTransformed hook handler
    hook-mark-dirty              - postToolUse hook handler (mutation tracking)
    hook-stop                    - agentStop hook handler (verification gate)
    hook-subagent-start          - subagentStart hook handler

  Hook handlers read the event payload as JSON on stdin and write exactly one
  JSON object to stdout.
#>
param(
    [Parameter(Position = 0)]
    [string]$Command = 'status'
)

$ErrorActionPreference = 'Stop'

function Get-StateDir {
    $home_ = if ($env:COPILOT_HOME) { $env:COPILOT_HOME } else { Join-Path $HOME '.copilot' }
    $dir = Join-Path (Join-Path $home_ 'ultracode') 'state'
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    return $dir
}

function Read-StdinJson {
    $raw = [Console]::In.ReadToEnd()
    if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
    try { return $raw | ConvertFrom-Json } catch { return $null }
}

function Resolve-SessionId {
    param($Payload)
    if ($Payload -and $Payload.sessionId) { return [string]$Payload.sessionId }
    if ($Payload -and $Payload.session_id) { return [string]$Payload.session_id }
    if ($env:COPILOT_AGENT_SESSION_ID) { return $env:COPILOT_AGENT_SESSION_ID }
    return 'default'
}

function Get-Marker {
    param([string]$SessionId, [string]$Kind)
    $safe = ($SessionId -replace '[^A-Za-z0-9._-]', '_')
    return Join-Path (Get-StateDir) "$safe.$Kind"
}

function Test-UltraEnabled {
    param([string]$SessionId)
    return Test-Path -LiteralPath (Get-Marker $SessionId 'on')
}

function Set-UltraEnabled {
    param([string]$SessionId, [bool]$Enabled)
    $marker = Get-Marker $SessionId 'on'
    if ($Enabled) {
        Set-Content -LiteralPath $marker -Value 'ultra' -Encoding utf8 -NoNewline
    }
    elseif (Test-Path -LiteralPath $marker) {
        Remove-Item -LiteralPath $marker -Force
    }
}

function Write-Json {
    param($Object)
    if ($null -eq $Object) { Write-Output '{}'; return }
    Write-Output ($Object | ConvertTo-Json -Depth 8 -Compress)
}

# Compact directive appended to every model-facing prompt while ultra is active.
# Kept short on purpose: the full doctrine lives in skills/ultra/SKILL.md.
$UltraDirective = @'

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
'@

$SubagentDirective = @'
<ultra_mode>
Ultra mode is active in the parent session. Hold yourself to the same bar:
reason before acting, verify every claim by actually running commands and
reading output, and report exactly what you verified versus what you assumed.
Be concrete and cite file paths with line numbers.
</ultra_mode>
'@

$VerificationGate = @'
ULTRA MODE VERIFICATION GATE - you modified files this turn, so before you finish:

1. Re-read every file you changed and confirm the change is complete and correct.
2. Actually run the narrowest build/test/lint command that covers your change and
   read the output. If none exists, say so explicitly rather than implying success.
3. State plainly what you VERIFIED by running something, versus what you ASSUMED.
4. If anything is unverified, incomplete, or broken, fix it now.

If you have already done all of the above this turn, reply with a one-line
confirmation of what you ran and its result, then stop.
'@

switch ($Command.ToLowerInvariant()) {

    'on' {
        $sid = Resolve-SessionId $null
        Set-UltraEnabled $sid $true
        Write-Output "ultra mode: ON (session $sid)"
    }

    'off' {
        $sid = Resolve-SessionId $null
        Set-UltraEnabled $sid $false
        Write-Output "ultra mode: OFF (session $sid)"
    }

    'toggle' {
        $sid = Resolve-SessionId $null
        $new = -not (Test-UltraEnabled $sid)
        Set-UltraEnabled $sid $new
        Write-Output ("ultra mode: " + $(if ($new) { 'ON' } else { 'OFF' }) + " (session $sid)")
    }

    'status' {
        $sid = Resolve-SessionId $null
        Write-Output ("ultra mode: " + $(if (Test-UltraEnabled $sid) { 'ON' } else { 'OFF' }) + " (session $sid)")
    }

    'hook-session-start' {
        $payload = Read-StdinJson
        $sid = Resolve-SessionId $payload
        if (Test-UltraEnabled $sid) {
            Write-Json @{ additionalContext = $UltraDirective }
        }
        else { Write-Output '{}' }
    }

    'hook-prompt' {
        $payload = Read-StdinJson
        $sid = Resolve-SessionId $payload
        # Fail safe: modifiedTransformedPrompt REPLACES the model-facing content,
        # so never emit it unless the original content was read successfully.
        if ($null -eq $payload -or $null -eq $payload.transformedPrompt) { Write-Output '{}'; break }
        $current = [string]$payload.transformedPrompt
        if ($current -like '*<ultra_mode>*') { Write-Output '{}'; break }
        # One-turn escalation: the `ultrathink` keyword applies the doctrine to
        # this turn only, without changing session state.
        $keyword = $current -match '(?i)(^|[^A-Za-z0-9_])ultrathink([^A-Za-z0-9_]|$)'
        if (-not (Test-UltraEnabled $sid) -and -not $keyword) { Write-Output '{}'; break }
        Write-Json @{ modifiedTransformedPrompt = ($current + "`n" + $UltraDirective) }
    }

    'hook-mark-dirty' {
        $payload = Read-StdinJson
        $sid = Resolve-SessionId $payload
        if (Test-UltraEnabled $sid) {
            Set-Content -LiteralPath (Get-Marker $sid 'dirty') -Value '1' -Encoding utf8 -NoNewline
        }
        Write-Output '{}'
    }

    'hook-stop' {
        $payload = Read-StdinJson
        $sid = Resolve-SessionId $payload
        $dirty = Get-Marker $sid 'dirty'
        $alreadyForced = $false
        if ($payload -and $null -ne $payload.stop_hook_active) { $alreadyForced = [bool]$payload.stop_hook_active }
        if ((Test-UltraEnabled $sid) -and (Test-Path -LiteralPath $dirty) -and (-not $alreadyForced)) {
            Remove-Item -LiteralPath $dirty -Force -ErrorAction SilentlyContinue
            Write-Json @{ decision = 'block'; reason = $VerificationGate }
        }
        else {
            if (Test-Path -LiteralPath $dirty) { Remove-Item -LiteralPath $dirty -Force -ErrorAction SilentlyContinue }
            Write-Output '{}'
        }
    }

    'hook-subagent-start' {
        $payload = Read-StdinJson
        $sid = Resolve-SessionId $payload
        if (Test-UltraEnabled $sid) {
            Write-Json @{ additionalContext = $SubagentDirective }
        }
        else { Write-Output '{}' }
    }

    default {
        Write-Output "unknown command: $Command"
        Write-Output "usage: ultra.ps1 [on|off|toggle|status]"
        exit 1
    }
}
