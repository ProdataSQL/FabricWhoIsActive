#Requires -Version 7.0

<#
.SYNOPSIS
Offline check that Test-WhoWasActive.ps1's cleanup survives its own failures.

.DESCRIPTION
Parses Test-WhoWasActive.ps1, takes its real cleanup (finally) block, and runs it against
stand-in connections and jobs with failures injected into Wait-Job, Remove-Job, and the
middle of the cleanup. For each case it checks that no cleanup error escapes (so the original
test failure is the one reported), that the remaining cleanup still runs, that every
connection is disposed, and that the fixture table is dropped only once the waiter has
stopped. Needs no database connection.

.EXAMPLE
.\test\Test-CleanupGuards.ps1
#>

$ErrorActionPreference = 'Stop'

$scriptPath = Join-Path $PSScriptRoot 'Test-WhoWasActive.ps1'
$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($scriptPath,[ref]$tokens,[ref]$parseErrors)
if ($parseErrors.Count -gt 0) { throw "Cannot parse ${scriptPath}: $($parseErrors[0].Message)" }
$cleanup = @($ast.FindAll({
    param($node)
    $node -is [System.Management.Automation.Language.TryStatementAst] -and $node.Finally -and
        $node.Finally.Extent.Text -match 'Wait-Job' -and $node.Parent.Parent -eq $ast
}, $true))
if ($cleanup.Count -ne 1) { throw 'Cannot find the cleanup block in Test-WhoWasActive.ps1.' }
$cleanupText = $cleanup[0].Finally.Extent.Text
$cleanupBody = [scriptblock]::Create($cleanupText.Substring(1,$cleanupText.Length - 2))

# PowerShell hides errors from property getters, so the unexpected error comes from a
# table name whose conversion to text fails while the cleanup builds its DROP statements.
if (-not ('CleanupGuardBadName' -as [type])) {
    Add-Type -TypeDefinition 'public class CleanupGuardBadName { public override string ToString() { throw new System.InvalidOperationException("injected failure"); } }'
}

function New-FakeConnection {
    $connection = [pscustomobject]@{ State = 'Open'; Disposed = $false }
    $connection | Add-Member ScriptMethod Dispose { $this.Disposed = $true }
    $connection
}

function Invoke-Case {
    param(
        [string]$Name,
        [string]$JobState = 'Completed',
        [switch]$WaitJobThrows,
        [switch]$RemoveJobThrows,
        [switch]$TableNameThrows,
        [string[]]$ExpectedDrops,
        [string]$ExpectedFailure
    )
    $result = & {
        $connections = [System.Collections.Generic.List[object]]::new()
        foreach ($n in 1..4) { $connections.Add((New-FakeConnection)) }
        $cleanupFailures = [System.Collections.Generic.List[string]]::new()
        $statements = [System.Collections.Generic.List[string]]::new()
        $job = [pscustomobject]@{ State = $JobState }
        $waitCommand = [pscustomobject]@{ Canceled = $false }
        $waitCommand | Add-Member ScriptMethod Cancel { $this.Canceled = $true }
        $waitCommand | Add-Member ScriptMethod Dispose { }
        $failure = 'original failure'
        $destName = if ($TableNameThrows) { [CleanupGuardBadName]::new() } else { 'Dest' }; $logName = 'Log'; $procName = 'Proc'; $fixtureName = 'Fixture'
        function Invoke-Statement { param($Connection, [string]$Sql) $statements.Add($Sql) }
        function Wait-Job { if ($WaitJobThrows) { throw 'injected Wait-Job failure' } }
        function Remove-Job { if ($RemoveJobThrows) { throw 'injected Remove-Job failure' } }
        $escaped = $null
        try { . $cleanupBody } catch { $escaped = $_ }
        [pscustomobject]@{
            Escaped = $escaped
            Failure = $failure
            Failures = @($cleanupFailures)
            Drops = @($statements | Where-Object { $_ -like 'DROP *' })
            Disposed = @($connections | Where-Object Disposed).Count
            Canceled = $waitCommand.Canceled
        }
    }
    $problems = [System.Collections.Generic.List[string]]::new()
    if ($result.Escaped) { $problems.Add("a cleanup error escaped: $($result.Escaped)") }
    if ($result.Failure -ne 'original failure') { $problems.Add('the original failure was replaced') }
    if ($result.Disposed -ne 4) { $problems.Add("$($result.Disposed) of 4 connections disposed") }
    if (($result.Drops -join '|') -cne ($ExpectedDrops -join '|')) { $problems.Add("drops were [$($result.Drops -join '; ')]") }
    if ($ExpectedFailure -and -not ($result.Failures -match [regex]::Escape($ExpectedFailure))) { $problems.Add("no '$ExpectedFailure' cleanup failure was recorded") }
    if ($JobState -eq 'Running' -and -not $result.Canceled) { $problems.Add('the running waiter was not canceled') }
    if ($problems.Count -gt 0) { throw "FAIL: ${Name}: $($problems -join '; ')" }
    Write-Host "PASS: $Name"
}

$allDrops = @('DROP TABLE IF EXISTS dbo.Dest','DROP TABLE IF EXISTS dbo.Log','DROP PROCEDURE IF EXISTS dbo.Proc','DROP TABLE IF EXISTS dbo.Fixture')
Invoke-Case -Name 'normal cleanup' -ExpectedDrops $allDrops
Invoke-Case -Name 'Wait-Job fails' -WaitJobThrows -ExpectedDrops $allDrops -ExpectedFailure 'Waiter job cleanup failed'
Invoke-Case -Name 'Remove-Job fails' -RemoveJobThrows -ExpectedDrops $allDrops -ExpectedFailure 'Waiter job cleanup failed'
Invoke-Case -Name 'waiter never stops' -JobState 'Running' -ExpectedDrops $allDrops[0..2] -ExpectedFailure 'Waiter did not stop'
Invoke-Case -Name 'unexpected error mid-cleanup' -TableNameThrows -ExpectedDrops @() -ExpectedFailure 'Cleanup failed'
Write-Host 'All cleanup guard checks passed.'
