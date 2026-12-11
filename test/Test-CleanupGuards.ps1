#Requires -Version 7.0

<#
.SYNOPSIS
Offline check that both integration utilities' cleanup survives its own failures.

.DESCRIPTION
Parses the integration utilities, takes their real cleanup (finally) blocks, and runs them
against stand-in connections and jobs with failures injected into Wait-Job, Remove-Job,
command disposal, and the middle of the cleanup. Each case checks that no error escapes
(so the original test failure is the one reported), that the remaining cleanup still runs, that every
connection is disposed, and that the fixture table is dropped only once the waiter has
stopped. Needs no database connection.

.EXAMPLE
.\test\Test-CleanupGuards.ps1
#>

$ErrorActionPreference = 'Stop'

function Get-CleanupBody {
    param([string]$ScriptName, [string]$Pattern = 'Wait-Job', [switch]$Nested)
    $scriptPath = Join-Path $PSScriptRoot $ScriptName
    $tokens = $null
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($scriptPath,[ref]$tokens,[ref]$parseErrors)
    if ($parseErrors.Count -gt 0) { throw "Cannot parse ${scriptPath}: $($parseErrors[0].Message)" }
    $cleanup = @($ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.TryStatementAst] -and $node.Finally -and
            $node.Finally.Extent.Text -match $Pattern -and ($Nested -or $node.Parent.Parent -eq $ast)
    }, $true))
    if ($cleanup.Count -ne 1) { throw "Cannot find the cleanup block in $ScriptName." }
    $cleanupText = $cleanup[0].Finally.Extent.Text
    [scriptblock]::Create($cleanupText.Substring(1,$cleanupText.Length - 2))
}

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
        [switch]$CommandDisposeThrows,
        [switch]$StopOnCancel,
        [switch]$MainCleanup,
        [switch]$TableNameThrows,
        [string[]]$ExpectedDrops,
        [string]$ExpectedFailure
    )
    $connectionCount = if ($MainCleanup) { 3 } else { 4 }
    $result = & {
        $connections = [System.Collections.Generic.List[object]]::new()
        foreach ($n in 1..$connectionCount) { $connections.Add((New-FakeConnection)) }
        $cleanupFailures = [System.Collections.Generic.List[string]]::new()
        $statements = [System.Collections.Generic.List[string]]::new()
        $job = [pscustomobject]@{ State = $JobState }
        $waitCommand = [pscustomobject]@{
            Canceled = $false; DisposeAttempted = $false; ThrowOnDispose = [bool]$CommandDisposeThrows
            StopOnCancel = [bool]$StopOnCancel; Job = $job
        }
        $waitCommand | Add-Member ScriptMethod Cancel {
            $this.Canceled = $true
            if ($this.StopOnCancel) { $this.Job.State = 'Completed' }
        }
        $waitCommand | Add-Member ScriptMethod Dispose {
            $this.DisposeAttempted = $true
            if ($this.ThrowOnDispose) { throw 'injected command disposal failure' }
        }
        $failure = 'original failure'
        $createAttempted = $true; $fixtureCreated = $true; $fixture = 'dbo.Fixture'
        $destName = if ($TableNameThrows) { [CleanupGuardBadName]::new() } else { 'Dest' }; $logName = 'Log'; $procName = 'Proc'; $fixtureName = 'Fixture'
        function Invoke-Statement { param($Connection, [string]$Sql) $statements.Add($Sql) }
        function Invoke-Query { param($Connection, [string]$Sql) [pscustomobject]@{ Rows = @([pscustomobject]@{ object_id = [DBNull]::Value }) } }
        function Assert-Condition { param([bool]$Condition, [string]$Message) if (-not $Condition) { throw $Message } }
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
            CommandDisposeAttempted = $waitCommand.DisposeAttempted
        }
    }
    $problems = [System.Collections.Generic.List[string]]::new()
    if ($result.Escaped) { $problems.Add("a cleanup error escaped: $($result.Escaped)") }
    if ($result.Failure -ne 'original failure') { $problems.Add('the original failure was replaced') }
    if ($result.Disposed -ne $connectionCount) { $problems.Add("$($result.Disposed) of $connectionCount connections disposed") }
    if (($result.Drops -join '|') -cne ($ExpectedDrops -join '|')) { $problems.Add("drops were [$($result.Drops -join '; ')]") }
    if ($ExpectedFailure -and -not ($result.Failures -match [regex]::Escape($ExpectedFailure))) { $problems.Add("no '$ExpectedFailure' cleanup failure was recorded") }
    if (-not $ExpectedFailure -and $result.Failures.Count -gt 0) { $problems.Add("unexpected cleanup failures: $($result.Failures -join '; ')") }
    if ($JobState -eq 'Running' -and -not $result.Canceled) { $problems.Add('the running waiter was not canceled') }
    if (($JobState -in @('Completed','Failed','Stopped') -or $StopOnCancel) -and -not $result.CommandDisposeAttempted) {
        $problems.Add('command disposal was skipped after the waiter stopped')
    }
    if ($problems.Count -gt 0) { throw "FAIL: ${Name}: $($problems -join '; ')" }
    Write-Host "PASS: $Name"
}

$allDrops = @('DROP TABLE IF EXISTS dbo.Dest','DROP TABLE IF EXISTS dbo.Log','DROP PROCEDURE IF EXISTS dbo.Proc','DROP TABLE IF EXISTS dbo.Fixture')
$cleanupBody = Get-CleanupBody 'Test-WhoWasActive.ps1'
Invoke-Case -Name 'normal cleanup' -ExpectedDrops $allDrops
Invoke-Case -Name 'Wait-Job fails' -WaitJobThrows -ExpectedDrops $allDrops -ExpectedFailure 'Waiter job cleanup failed'
Invoke-Case -Name 'Remove-Job fails' -RemoveJobThrows -ExpectedDrops $allDrops -ExpectedFailure 'Waiter job cleanup failed'
Invoke-Case -Name 'command disposal fails' -CommandDisposeThrows -ExpectedDrops $allDrops -ExpectedFailure 'Waiter command disposal failed'
Invoke-Case -Name 'waiter never stops' -JobState 'Running' -ExpectedDrops $allDrops[0..2] -ExpectedFailure 'Waiter did not stop'
Invoke-Case -Name 'unexpected error mid-cleanup' -TableNameThrows -ExpectedDrops @() -ExpectedFailure 'Cleanup failed'
$cleanupBody = Get-CleanupBody 'Test-WhoIsActive.ps1'
$mainDrops = @('DROP TABLE dbo.Fixture')
Invoke-Case -Name 'main: normal cleanup' -MainCleanup -ExpectedDrops $mainDrops
Invoke-Case -Name 'main: Remove-Job fails' -MainCleanup -RemoveJobThrows -ExpectedDrops $mainDrops -ExpectedFailure 'Waiter job cleanup failed'
Invoke-Case -Name 'main: command disposal fails' -MainCleanup -CommandDisposeThrows -ExpectedDrops $mainDrops -ExpectedFailure 'Waiter command disposal failed'
Invoke-Case -Name 'main: Wait-Job fails after cancellation' -MainCleanup -JobState 'Running' -StopOnCancel -WaitJobThrows -ExpectedDrops $mainDrops -ExpectedFailure 'Waiter job cleanup failed'
Invoke-Case -Name 'main: waiter stays busy when Wait-Job fails' -MainCleanup -JobState 'Running' -WaitJobThrows -ExpectedDrops @() -ExpectedFailure 'Waiter did not stop'
$unicodeCleanupBody = Get-CleanupBody 'Test-WhoIsActive.ps1' -Pattern '\$unicodeConnection\.Dispose' -Nested
$unicodeConnection = [pscustomobject]@{}
$unicodeConnection | Add-Member ScriptMethod Dispose { throw 'injected Unicode disposal failure' }
$cleanupFailures = [System.Collections.Generic.List[string]]::new()
$unicodeFailure = $null
try {
    try { throw 'original Unicode test failure' }
    finally { . $unicodeCleanupBody }
}
catch { $unicodeFailure = $_.Exception.Message }
if ($unicodeFailure -ne 'original Unicode test failure' -or
    $cleanupFailures.Count -ne 1 -or $cleanupFailures[0] -notlike '*Unicode connection disposal failed*') {
    throw 'FAIL: Unicode connection disposal must record its error and preserve the original test failure.'
}
Write-Host 'PASS: Unicode connection disposal preserves the original failure.'
Write-Host 'All cleanup guard checks passed.'
