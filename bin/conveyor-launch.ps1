# Conveyor launcher — Windows shim.
#
# Logic lives once, in conveyor-launch.sh (see that file for why this exists
# at all: CONVEYOR_RUN_DIR must be set in the process Claude Code is launched
# from, since guard.js's hooks are spawned as children of the Claude Code host
# process, not of anything the orchestrating skill does mid-session). This
# script only translates arguments and hands off to bash.exe, mirroring the
# dispatch pattern probe.js already uses for Windows.
#
# Usage:
#   conveyor-launch.ps1 -Repo <path> [-Ticket <KEY>] [-Fixture <path>] [-RunsRoot <path>]
param(
  [Parameter(Mandatory = $true)][string]$Repo,
  [string]$Ticket,
  [string]$Fixture,
  [string]$RunsRoot
)

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$ShFile = Join-Path $ScriptDir "conveyor-launch.sh"

$bashArgs = @("--repo", $Repo)
if ($Ticket)   { $bashArgs += @("--ticket", $Ticket) }
if ($Fixture)  { $bashArgs += @("--fixture", $Fixture) }
if ($RunsRoot) { $bashArgs += @("--runs-root", $RunsRoot) }

& bash.exe $ShFile @bashArgs
exit $LASTEXITCODE
