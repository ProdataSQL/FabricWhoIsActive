#Requires -Version 7.0
#Requires -Modules Microsoft.PowerShell.ThreadJob

<#
.SYNOPSIS
Optional integration-test utility for the Fabric version of dbo.sp_whowasactive.

.DESCRIPTION
Runs a small labelled workload (two successful SELECTs, a failing SELECT, a procedure call,
and an ALTER TABLE blocked by an open transaction while sp_whoisactive logs it), waits for
QueryInsights to ingest it, then checks sp_whowasactive's filters, window, grouping, sort
order, outer command, session details, logging, and the join to the sp_whoisactive log.

QueryInsights can take up to 15 minutes to show a finished statement, so a run usually
takes 2 to 15 minutes. Creates uniquely named test objects and drops them afterwards.

.PARAMETER Server
Fabric Warehouse SQL endpoint.

.PARAMETER Database
Test Warehouse database containing dbo.sp_whowasactive and dbo.sp_whoisactive.

.PARAMETER User
Entra user identity for interactive (ODBC sign-in window) authentication.

.PARAMETER Driver
Installed Microsoft ODBC SQL Server driver for interactive authentication.

.PARAMETER UseAzLogin
Signs in with the Azure CLI account (az login) and connects with SqlClient.

.PARAMETER TenantId
Entra tenant for -UseAzLogin.

.PARAMETER Deploy
Installs the repository's sp_whowasactive.sql before testing. Without this switch,
the installed definition must already match the local file.

.PARAMETER HistoryTimeoutMinutes
How long to wait for QueryInsights to ingest the workload. Defaults to 20.

.EXAMPLE
.\test\Test-WhoWasActive.ps1 -Server '<SQL-endpoint>' -Database '<database>' -UseAzLogin -TenantId '<tenant-id>' -Deploy

.NOTES
Needs Contributor (or higher) on the workspace to read QueryInsights, permission to
create and drop tables and procedures, and dbo.sp_whoisactive 2.1 installed.
#>

[CmdletBinding(DefaultParameterSetName = 'Interactive')]
param(
    [Parameter(Mandatory)][string]$Server,
    [Parameter(Mandatory)][string]$Database,
    [Parameter(Mandatory, ParameterSetName = 'Interactive')][string]$User,
    [Parameter(ParameterSetName = 'Interactive')][string]$Driver = 'ODBC Driver 17 for SQL Server',
    [Parameter(Mandatory, ParameterSetName = 'AzLogin')][switch]$UseAzLogin,
    [Parameter(ParameterSetName = 'AzLogin')][string]$TenantId,
    [switch]$Deploy,
    [int]$HistoryTimeoutMinutes = 20
)

$ErrorActionPreference = 'Stop'

function Invoke-Query {
    param($Connection, [string]$Sql)
    $command = $Connection.CreateCommand()
    $command.CommandText = $Sql
    $command.CommandTimeout = 120
    try {
        $reader = $command.ExecuteReader()
        try {
            $table = [System.Data.DataTable]::new()
            for ($column = 0; $column -lt $reader.FieldCount; $column++) {
                $null = $table.Columns.Add($reader.GetName($column),$reader.GetFieldType($column))
            }
            while ($reader.Read()) {
                $values = [object[]]::new($reader.FieldCount)
                $null = $reader.GetValues($values)
                $null = $table.Rows.Add($values)
            }
            return ,$table
        }
        finally { $reader.Dispose() }
    }
    finally { $command.Dispose() }
}

function Invoke-Statement {
    param($Connection, [string]$Sql)
    $command = $Connection.CreateCommand()
    $command.CommandText = $Sql
    $command.CommandTimeout = 120
    try { $null = $command.ExecuteNonQuery() }
    finally { $command.Dispose() }
}

function Assert-Condition {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

if ($UseAzLogin) {
    $azArguments = @('account','get-access-token','--resource','https://database.windows.net/',
        '--query','accessToken','--output','tsv')
    if ($TenantId) { $azArguments += @('--tenant',$TenantId) }
    $accessToken = & az @azArguments
    Assert-Condition ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($accessToken)) 'Cannot get an access token from the Azure CLI. Run az login (with --tenant if needed) first.'
    $accessToken = $accessToken.Trim()
    $builder = [System.Data.SqlClient.SqlConnectionStringBuilder]::new()
    $builder['Data Source'] = $Server
    $builder['Initial Catalog'] = $Database
    $builder['Encrypt'] = $true
    $builder['TrustServerCertificate'] = $false
    $builder['Application Name'] = 'FabricWhoWasActive.Diagnostics'
    $builder['Pooling'] = $false
}
else {
    $builder = [System.Data.Odbc.OdbcConnectionStringBuilder]::new()
    $builder.Driver = $Driver
    $builder['Server'] = $Server
    $builder['Database'] = $Database
    $builder['UID'] = $User
    $builder['Authentication'] = 'ActiveDirectoryInteractive'
    $builder['Encrypt'] = 'yes'
    $builder['TrustServerCertificate'] = 'no'
    $builder['APP'] = 'FabricWhoWasActive.Diagnostics'
}

$id = [guid]::NewGuid().ToString('N').Substring(0,12)
$fixtureName = "WhoWasActive_Test_$id"
$procName = "WhoWasActive_TestProc_$id"
$logName = "WhoWasActive_Log_$id"
$destName = "WhoWasActive_Dest_$id"
$label = "WhoWasActive_$id"
$failedLabel = "${label}_fail" + ('x' * 4096)
$connections = [System.Collections.Generic.List[System.Data.Common.DbConnection]]::new()
$job = $null
$waitCommand = $null
$failure = $null
$cleanupFailures = [System.Collections.Generic.List[string]]::new()
$procedurePath = Join-Path $PSScriptRoot '..\sp_whowasactive.sql'

try {
    foreach ($role in @('monitor','blocker','waiter','caller')) {
        if ($UseAzLogin) {
            $connection = [System.Data.SqlClient.SqlConnection]::new($builder.ConnectionString)
            $connection.AccessToken = $accessToken
        }
        else { $connection = [System.Data.Odbc.OdbcConnection]::new($builder.ConnectionString) }
        $connections.Add($connection)
        $connection.Open()
    }
    $monitor, $blocker, $waiter, $caller = $connections.ToArray()
    $monitorId = [int](Invoke-Query $monitor 'SELECT @@SPID AS session_id').Rows[0].session_id
    $blockerId = [int](Invoke-Query $blocker 'SELECT @@SPID AS session_id').Rows[0].session_id
    $waiterId = [int](Invoke-Query $waiter 'SELECT @@SPID AS session_id').Rows[0].session_id

    $source = Get-Content -Raw -LiteralPath $procedurePath
    $batches = [regex]::Split($source,'(?im)^\s*GO\s*$')
    if ($Deploy) {
        foreach ($batch in $batches) {
            if (-not [string]::IsNullOrWhiteSpace($batch)) { Invoke-Statement $monitor $batch }
        }
        Write-Host 'Deployed dbo.sp_whowasactive.'
    }
    $procedureBatches = @($batches | Where-Object { $_ -match '(?im)^CREATE OR ALTER PROCEDURE \[dbo\]\.\[sp_whowasactive\]' })
    Assert-Condition ($procedureBatches.Count -eq 1) 'The local procedure batch must be identified exactly once.'
    $definition = Invoke-Query $monitor "SELECT OBJECT_DEFINITION(OBJECT_ID('dbo.sp_whowasactive')) AS definition"
    Assert-Condition ($definition.Rows[0].definition -is [string]) 'Cannot read the installed procedure definition. Deploy it or grant VIEW DEFINITION before testing.'
    $declaration = '(?im)^(?:CREATE(?:\s+OR\s+ALTER)?|ALTER)\s+PROCEDURE'
    $expected = [regex]::Replace($procedureBatches[0].Trim().Replace("`r`n","`n"),$declaration,'CREATE PROCEDURE')
    $actual = [regex]::Replace($definition.Rows[0].definition.Trim().Replace("`r`n","`n"),$declaration,'CREATE PROCEDURE')
    Assert-Condition ($actual -ceq $expected) 'Installed procedure differs from the local source. Use -Deploy before testing.'
    $whoIsActive = Invoke-Query $monitor "SELECT OBJECT_ID('dbo.sp_whoisactive') AS object_id"
    Assert-Condition ($whoIsActive.Rows[0].object_id -isnot [DBNull]) 'dbo.sp_whoisactive must be installed for the log join test.'
    Write-Host 'PASS: installed and local procedure definitions match.'

    $expectedColumns = @('dd hh:mm:ss.mss','session_id','sql_text','login_name','status','error_code','start_time',
        'end_time','queued_ms','program_name','database_name','statement_type','CPU','data_scanned_remote_storage_mb',
        'data_scanned_memory_mb','data_scanned_disk_mb','row_count','result_cache_hit','is_distributed','label',
        'query_hash','dist_statement_id','root_batch_id','sql_command','session_start_time','additional_info',
        'blocking_session_ids','wait_info','blocked_session_count','logged_snapshots','history_complete_until')
    $rows = Invoke-Query $monitor 'EXEC dbo.sp_whowasactive @top = 5'
    Assert-Condition ((@($rows.Columns.ColumnName) -join '|') -ceq ($expectedColumns -join '|')) 'Default result columns must match the documented 31-column shape.'
    $help = Invoke-Query $monitor 'EXEC dbo.sp_whowasactive @help = 1'
    Assert-Condition ($help.Rows.Count -eq 23) 'Help must list the 23 parameters.'
    Write-Host 'PASS: default schema and help.'

    foreach ($arguments in @('@minutes = 0','@minutes = NULL',"@at_time = '2026-01-01', @end_time = '2026-01-02'",
            "@start_time = '2026-12-02', @end_time = '2026-12-01'","@status = 'ok'","@filter_type = 'app'",
            "@filter = 'abc'","@filter_type = 'statement_id', @filter = 'x'","@sort_order = '[nope]'",
            "@sort_order = 'session_id; DROP TABLE x'","@sort_order = 'session_id, SESSION_ID DESC'",
            "@destination_table = 'a.b.c.d'","@whoisactive_log = 'a.b.c.d'",'@top = 0','@min_duration_ms = -1',
            '@filter = NULL',"@group_by_query = 1, @destination_table = 'x'",'@help = NULL',
            "@group_by_query = 1, @sort_order = 'session_id'",'@minutes = 43201',"@status = 'logged'",
            "@status = 'logged', @whoisactive_log = 'x', @group_by_query = 1")) {
        $rejected = $false
        try { Invoke-Statement $monitor "EXEC dbo.sp_whowasactive $arguments" }
        catch { $rejected = $_.Exception.Message -match '50000|must|cannot|Use @' }
        Assert-Condition $rejected "Invalid arguments must be rejected: $arguments"
    }
    Write-Host 'PASS: invalid parameter validation.'

    # Workload.
    Invoke-Statement $monitor "CREATE TABLE dbo.$fixtureName (id int NOT NULL, test_value int NOT NULL)"
    Invoke-Statement $monitor "INSERT INTO dbo.$fixtureName (id,test_value) VALUES (1,0)"
    Invoke-Statement $monitor "CREATE PROCEDURE dbo.$procName @marker varchar(20) AS BEGIN SELECT COUNT(*) AS n FROM dbo.$fixtureName WHERE id > 0 OPTION (LABEL = '${label}_proc'); END"
    $schemaRows = Invoke-Query $monitor "DECLARE @s varchar(max); EXEC dbo.sp_whoisactive @return_schema = 1, @destination_table = 'dbo.$logName', @schema = @s OUTPUT; SELECT @s AS create_table;"
    Invoke-Statement $monitor $schemaRows.Rows[0].create_table
    $workloadStart = (Invoke-Query $monitor 'SELECT SYSDATETIME() AS now').Rows[0].now
    for ($run = 1; $run -le 2; $run++) {
        $null = Invoke-Query $monitor "SELECT COUNT(*) AS n FROM dbo.$fixtureName WHERE test_value = 0 OPTION (LABEL = '${label}_ok')"
    }
    try { $null = Invoke-Query $monitor "SELECT 1 / (test_value - test_value) AS x FROM dbo.$fixtureName OPTION (LABEL = '$failedLabel')" } catch { }
    # Client housekeeping with a lower-case EXEC after leading whitespace: hidden by default (2.2).
    # The procedure name itself must be lower case: Fabric's catalog is case-sensitive.
    Invoke-Statement $monitor "`r`n`t  exec sp_set_session_context @key = N'whowas_ssc_$id', @value = 1;"
    # Session history only records sessions that have disconnected, so the procedure
    # call runs on its own connection, which is closed straight away.
    Invoke-Statement $caller "EXEC dbo.$procName @marker = 'it''s $id'"
    $caller.Close()

    Invoke-Statement $blocker "BEGIN TRAN; UPDATE dbo.$fixtureName SET test_value = test_value + 1 WHERE id = 1;"
    $waitCommand = $waiter.CreateCommand()
    $waitCommand.CommandText = "ALTER TABLE dbo.$fixtureName ADD blocked_column int NULL"
    $waitCommand.CommandTimeout = 90
    $job = Start-ThreadJob -ArgumentList $waitCommand -ScriptBlock {
        param($Command)
        $ErrorActionPreference = 'Stop'
        $null = $Command.ExecuteNonQuery()
    }
    Start-Sleep -Seconds 3
    for ($snapshot = 1; $snapshot -le 3; $snapshot++) {
        Invoke-Statement $monitor "EXEC dbo.sp_whoisactive @destination_table = 'dbo.$logName'"
        Start-Sleep -Seconds 1
    }
    $logged = Invoke-Query $monitor "SELECT COUNT(*) AS n FROM dbo.$logName WHERE session_id = $waiterId AND blocking_session_id = $blockerId AND dist_statement_id IS NOT NULL"
    Assert-Condition ($logged.Rows[0].n -ge 1) 'sp_whoisactive must log the blocked ALTER TABLE with its statement ID.'
    # Still running, so not in history: the log supplies it with status Logged.
    $gap = Invoke-Query $monitor "EXEC dbo.sp_whowasactive @minutes = 30, @whoisactive_log = 'dbo.$logName', @status = 'logged', @filter_type = 'command', @filter = 'ALTER TABLE dbo.$fixtureName%'"
    Assert-Condition ($gap.Rows.Count -eq 1 -and $gap.Rows[0].status -eq 'Logged' -and $gap.Rows[0].end_time -is [DBNull] -and $gap.Rows[0].blocking_session_ids -eq [string]$blockerId -and $gap.Rows[0].session_id -eq $waiterId) 'A running statement in the sp_whoisactive log must be returned with status Logged.'
    # Synthetic snapshots: one from another database on the endpoint, which this warehouse's
    # history never ingests, and one whose request started just after the snapshot was timed.
    $otherDbId = [guid]::NewGuid(); $lateId = [guid]::NewGuid()
    Invoke-Statement $monitor "INSERT INTO dbo.$logName (session_id, sql_text, database_name, start_time, collection_time, dist_statement_id) VALUES ($monitorId, 'SELECT ''$label other db''', 'NotThisWarehouse', SYSDATETIME(), SYSDATETIME(), '$otherDbId'), ($monitorId, 'SELECT ''$label late''', DB_NAME(), DATEADD(millisecond, 50, SYSDATETIME()), SYSDATETIME(), '$lateId')"
    $rows = Invoke-Query $monitor "EXEC dbo.sp_whowasactive @minutes = 30, @whoisactive_log = 'dbo.$logName', @status = 'logged', @filter_type = 'command', @filter = 'SELECT ''$label %'"
    Assert-Condition ($rows.Rows.Count -eq 1 -and $rows.Rows[0].dist_statement_id -eq $lateId -and $rows.Rows[0].'dd hh:mm:ss.mss' -ceq '00 00:00:00.000') 'Logged rows must leave out other databases and never have a negative duration.'
    Invoke-Statement $blocker 'ROLLBACK'
    $null = Wait-Job -Job $job -Timeout 60
    Assert-Condition ($job.State -eq 'Completed') 'The blocked ALTER TABLE must finish after the rollback.'
    Remove-Job -Job $job -Force; $job = $null
    Write-Host 'PASS: workload ran, sp_whoisactive logged the blocked statement, and it shows as Logged before history has it.'

    # Wait for QueryInsights to ingest it.
    $window = "@start_time = '$($workloadStart.AddMinutes(-1).ToString('yyyy-MM-dd HH:mm:ss'))'"
    $timer = [System.Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        $labelled = Invoke-Query $monitor "EXEC dbo.sp_whowasactive $window, @filter_type = 'label', @filter = '${label}%'"
        $altered = Invoke-Query $monitor "EXEC dbo.sp_whowasactive $window, @filter_type = 'command', @filter = 'ALTER TABLE dbo.$fixtureName%'"
        $procRows = Invoke-Query $monitor "EXEC dbo.sp_whowasactive $window, @filter_type = 'label', @filter = '${label}_proc', @get_session_info = 1"
        $sessionIngested = $procRows.Rows.Count -eq 1 -and $procRows.Rows[0].session_start_time -isnot [DBNull]
        $housekeeping = Invoke-Query $monitor "EXEC dbo.sp_whowasactive $window, @show_system_spids = 1, @filter_type = 'command', @filter = '%whowas[_]ssc[_]$id%'"
        if (($labelled.Rows.Count -ge 4 -and $altered.Rows.Count -ge 1 -and $sessionIngested -and $housekeeping.Rows.Count -ge 1) -or $timer.Elapsed.TotalMinutes -ge $HistoryTimeoutMinutes) { break }
        Start-Sleep -Seconds 30
    }
    Assert-Condition ($labelled.Rows.Count -eq 4 -and $altered.Rows.Count -eq 1 -and $sessionIngested -and $housekeeping.Rows.Count -eq 1) "QueryInsights did not show the workload within $HistoryTimeoutMinutes minutes ($($labelled.Rows.Count) of 4 labelled statements, $($altered.Rows.Count) of 1 ALTER TABLE, $($housekeeping.Rows.Count) of 1 sp_set_session_context, session ingested: $sessionIngested)."
    Write-Host "PASS: workload reached history after $([int]$timer.Elapsed.TotalSeconds) seconds."

    $ok = @($labelled.Select("label = '${label}_ok'"))
    Assert-Condition ($ok.Count -eq 2 -and @($ok | Where-Object { $_.status -eq 'Succeeded' -and $_.session_id -eq $monitorId -and $_.row_count -eq 1 -and $_.CPU -isnot [DBNull] }).Count -eq 2) 'Successful statements must show status, session, row count, and CPU.'
    $failed = Invoke-Query $monitor "EXEC dbo.sp_whowasactive $window, @status = 'failed', @filter_type = 'label', @filter = '${label}%'"
    Assert-Condition ($failed.Rows.Count -eq 1 -and $failed.Rows[0].label -ceq $failedLabel -and $failed.Rows[0].error_code -eq 8134) 'The failing statement must show error 8134 and preserve its label above 4 KB.'
    Assert-Condition ($ok[0].start_time -ge $ok[1].start_time) 'Default order must be newest first.'
    Write-Host 'PASS: label and status filters, resource columns, and default order.'

    $statementId = $ok[0].dist_statement_id
    $rows = Invoke-Query $monitor "EXEC dbo.sp_whowasactive $window, @filter_type = 'statement_id', @filter = '$statementId'"
    Assert-Condition ($rows.Rows.Count -eq 1 -and $rows.Rows[0].dist_statement_id -eq $statementId) 'The statement_id filter must return exactly that statement.'
    $rows = Invoke-Query $monitor "EXEC dbo.sp_whowasactive $window, @filter_type = 'query_hash', @filter = '$($ok[0].query_hash)', @not_filter_type = 'label', @not_filter = '${label}_fail%'"
    Assert-Condition ($rows.Rows.Count -ge 2) 'The query_hash filter must return both runs.'
    $rows = Invoke-Query $monitor "EXEC dbo.sp_whowasactive $window, @filter = '$monitorId', @filter_type = 'session', @not_filter_type = 'label', @not_filter = '${label}_ok'"
    Assert-Condition (@($rows.Rows | Where-Object { $_.session_id -ne $monitorId -or $_.label -eq "${label}_ok" }).Count -eq 0) 'Session filter and label not_filter must combine.'
    $rows = Invoke-Query $monitor "EXEC dbo.sp_whowasactive $window, @filter_type = 'program', @filter = 'FABRICWHOWASACTIVE.DIAG%', @not_filter_type = 'program', @not_filter = 'no match %'"
    Assert-Condition ($rows.Rows.Count -ge 5) 'Program filters must be case-insensitive.'
    Write-Host 'PASS: statement, query hash, session, and program filters.'

    $rows = Invoke-Query $monitor "EXEC dbo.sp_whowasactive $window, @filter_type = 'command', @filter = '%whowas[_]ssc[_]$id%'"
    Assert-Condition ($rows.Rows.Count -eq 0) 'sp_set_session_context must be hidden by default, whatever its case and leading whitespace.'
    Write-Host 'PASS: housekeeping filter ignores case and leading whitespace.'

    # Only the form Fabric clients send is hidden: EXEC, one whitespace character, the plain name, then a
    # character that can't continue the name. Hand-typed EXECUTE, sys. and bracketed calls stay visible,
    # because recognising every spelling made each call up to 50 times slower.
    $housekeepingCases = @(
        @{ Text = "EXEC sp_set_session_context @key=N'test', @value=1"; Hidden = $true },
        @{ Text = "EXEC sys.sp_set_session_context @key=N'test', @value=1"; Hidden = $false },
        @{ Text = "EXECUTE sp_set_session_context @key=N'test', @value=1"; Hidden = $false },
        @{ Text = "EXEC`tsp_set_session_context @key=N'test', @value=1"; Hidden = $true },
        @{ Text = "`r`n  eXeCuTe`r`n [sys].[sp_set_session_context] @key=N'test', @value=1"; Hidden = $false },
        @{ Text = 'EXEC [sp_set_session_context];'; Hidden = $false },
        @{ Text = "EXEC sp_set_session_context/*trace*/ @key=N'test', @value=1"; Hidden = $true },
        @{ Text = "EXEC sp_set_session_context--trace`r`n @key=N'test', @value=1"; Hidden = $true },
        @{ Text = 'EXEC sp_set_session_context_custom @p=1'; Hidden = $false },
        @{ Text = 'EXEC [sp_set_session_context-custom] @p=1'; Hidden = $false },
        @{ Text = 'EXEC [sp_set_session_context/custom] @p=1'; Hidden = $false },
        @{ Text = 'EXEC "sp_set_session_context-custom" @p=1'; Hidden = $false },
        @{ Text = 'EXEC "sp_set_session_context/custom" @p=1'; Hidden = $false },
        @{ Text = 'EXEC dbo.sp_set_session_context_custom @p=1'; Hidden = $false },
        @{ Text = 'EXEC sp_set_session_context#tmp @p=1'; Hidden = $false },
        @{ Text = "  exec sp_set_session_context @key=N'test', @value=1"; Hidden = $true },
        @{ Text = 'EXEC dbo.sp_set_session_context @p=1'; Hidden = $false },
        @{ Text = 'EXEC [sys.sp_set_session_context] @p=1'; Hidden = $false },
        @{ Text = "EXEC(N'SELECT 1')"; Hidden = $false },
        @{ Text = $null; Hidden = $false }
    )
    $housekeepingSnapshots = @(foreach ($case in $housekeepingCases) {
        $case.Id = [guid]::NewGuid().ToString()
        @{ statement_id = $case.Id; sql_text = $case.Text }
    })
    $housekeepingJson = (ConvertTo-Json -Compress -InputObject $housekeepingSnapshots).Replace("'","''")
    Invoke-Statement $monitor "INSERT INTO dbo.$logName (session_id, sql_text, database_name, start_time, collection_time, dist_statement_id, label) SELECT $monitorId, j.sql_text, DB_NAME(), DATEADD(second,-1,SYSDATETIME()), SYSDATETIME(), j.statement_id, '${label}_housekeeping' FROM OPENJSON(N'$housekeepingJson') WITH (statement_id uniqueidentifier, sql_text varchar(max)) j"
    foreach ($showSystem in @(0,1)) {
        $rows = Invoke-Query $monitor "EXEC dbo.sp_whowasactive @minutes=30, @whoisactive_log='dbo.$logName', @status='logged', @filter_type='label', @filter='${label}_housekeeping', @show_system_spids=$showSystem"
        $expectedIds = @($housekeepingCases | Where-Object { $showSystem -eq 1 -or -not $_.Hidden } | ForEach-Object Id | Sort-Object)
        $actualIds = @($rows.Rows | ForEach-Object { $_.dist_statement_id.ToString() } | Sort-Object)
        Assert-Condition (($actualIds -join ',') -ceq ($expectedIds -join ',')) "Housekeeping must hide only the client form of sp_set_session_context and respect @show_system_spids=$showSystem."
    }
    Write-Host 'PASS: housekeeping hides the client form only, keeps look-alike names, and the system override shows all.'

    $alter = $altered.Rows[0]
    $middle = $alter.start_time.AddTicks([long](($alter.end_time - $alter.start_time).Ticks / 2))
    $rows = Invoke-Query $monitor "EXEC dbo.sp_whowasactive @at_time = '$($middle.ToString('yyyy-MM-dd HH:mm:ss.ffffff'))'"
    Assert-Condition (@($rows.Select("dist_statement_id = '$($alter.dist_statement_id)'")).Count -eq 1) '@at_time must include the statement running at that moment.'
    Assert-Condition (@($rows.Rows | Where-Object { $_.start_time -gt $middle -or $_.end_time -lt $middle }).Count -eq 0) '@at_time must return only statements running at that moment.'
    # Threshold from the blocked statement's own duration, so a slow run of a quick statement can't break the check.
    $toMs = { param($d) $p = $d -split '[ :.]'; (((([long]$p[0] * 24 + $p[1]) * 60 + $p[2]) * 60 + $p[3]) * 1000) + [long]$p[4] }
    $alterMs = & $toMs $alter.'dd hh:mm:ss.mss'
    $rows = Invoke-Query $monitor "EXEC dbo.sp_whowasactive $window, @min_duration_ms = $alterMs, @filter_type = 'command', @filter = '%$fixtureName%'"
    Assert-Condition (@($rows.Rows | Where-Object { $_.dist_statement_id -eq $alter.dist_statement_id }).Count -eq 1 -and @($rows.Rows | Where-Object { (& $toMs $_.'dd hh:mm:ss.mss') -lt $alterMs }).Count -eq 0) '@min_duration_ms must keep the blocked ALTER TABLE and drop shorter statements.'
    Write-Host 'PASS: @at_time window and minimum duration.'

    # "Not blocked" is 0 in logs written by sp_whoisactive 2.1 (issue #14) and NULL from 2.2:
    # one of each for the ALTER TABLE after its release, and for a statement never blocked.
    # A negative special code (-4, latch owner unknown) is a real blocker and is kept.
    Invoke-Statement $monitor "INSERT INTO dbo.$logName (session_id, blocking_session_id, collection_time, dist_statement_id) VALUES ($waiterId, 0, SYSDATETIME(), '$($altered.Rows[0].dist_statement_id)'), ($waiterId, NULL, SYSDATETIME(), '$($altered.Rows[0].dist_statement_id)'), ($monitorId, 0, SYSDATETIME(), '$($ok[0].dist_statement_id)'), ($monitorId, NULL, SYSDATETIME(), '$($ok[0].dist_statement_id)'), ($monitorId, -4, SYSDATETIME(), '$($ok[1].dist_statement_id)'), ($monitorId, NULL, SYSDATETIME(), '$($ok[1].dist_statement_id)')"
    $rows = Invoke-Query $monitor "EXEC dbo.sp_whowasactive $window, @filter_type = 'command', @filter = 'ALTER TABLE dbo.$fixtureName%', @whoisactive_log = 'dbo.$logName'"
    Assert-Condition ($rows.Rows.Count -eq 1 -and $rows.Rows[0].status -eq 'Succeeded' -and $rows.Rows[0].blocking_session_ids -ceq [string]$blockerId -and $rows.Rows[0].logged_snapshots -ge 3 -and $rows.Rows[0].wait_info -like 'LCK_M_SCH_M*') 'Once ingested, the statement must appear once, from history, with only its real blocker (no 0 or NULL), the wait, and the snapshot count from the log.'
    $rows = Invoke-Query $monitor "EXEC dbo.sp_whowasactive $window, @filter_type = 'statement_id', @filter = '$($ok[0].dist_statement_id)', @whoisactive_log = 'dbo.$logName'"
    Assert-Condition ($rows.Rows.Count -eq 1 -and $rows.Rows[0].logged_snapshots -eq 2 -and $rows.Rows[0].blocking_session_ids -is [DBNull]) 'A statement logged only while unblocked (0 or NULL) must have no blocking_session_ids.'
    $rows = Invoke-Query $monitor "EXEC dbo.sp_whowasactive $window, @filter_type = 'statement_id', @filter = '$($ok[1].dist_statement_id)', @whoisactive_log = 'dbo.$logName'"
    Assert-Condition ($rows.Rows.Count -eq 1 -and $rows.Rows[0].blocking_session_ids -ceq '-4') 'A negative blocking code must be shown in blocking_session_ids.'
    # The README's log query filters on blocking_session_id <> 0.
    $readme = Invoke-Query $monitor "SELECT COUNT(*) AS n, COALESCE(SUM(CASE WHEN blocking_session_id IN ($blockerId, -4) THEN 1 ELSE 0 END), 0) AS blocked FROM dbo.$logName WHERE session_id IN ($waiterId, $monitorId) AND blocking_session_id <> 0"
    Assert-Condition ($readme.Rows[0].n -eq $readme.Rows[0].blocked -and $readme.Rows[0].blocked -ge 2) 'The README log query must find the blocked rows and skip both 0 and NULL.'
    Write-Host 'PASS: join to the sp_whoisactive log, with 0 and NULL as not blocked and negative codes kept.'

    $rows = Invoke-Query $monitor "EXEC dbo.sp_whowasactive $window, @filter_type = 'label', @filter = '${label}_proc', @get_outer_command = 1, @get_session_info = 1"
    Assert-Condition ($rows.Rows.Count -eq 1 -and $rows.Rows[0].sql_command -ceq "EXEC dbo.$procName @marker = 'it''s $id'") 'Outer command must show the procedure call exactly as sent.'
    Assert-Condition ($rows.Rows[0].session_start_time -isnot [DBNull] -and $rows.Rows[0].additional_info -like '{*') 'Session info must show the session start time and settings.'
    # The monitor is still connected, so session history has no row for it (issue #14).
    $rows = Invoke-Query $monitor "EXEC dbo.sp_whowasactive $window, @filter_type = 'label', @filter = '${label}_ok', @get_session_info = 1"
    Assert-Condition ($rows.Rows.Count -eq 2 -and @($rows.Rows | Where-Object { $_.session_start_time -isnot [DBNull] -or $_.additional_info -isnot [DBNull] }).Count -eq 0) 'Without session history, session_start_time and additional_info must both be NULL.'
    Write-Host 'PASS: outer command, quote handling, and session info (present and absent).'

    $rows = Invoke-Query $monitor "EXEC dbo.sp_whowasactive $window, @filter_type = 'label', @filter = '${label}_ok', @get_resource_info = 0"
    $resourceColumns = @('CPU','data_scanned_remote_storage_mb','data_scanned_memory_mb','data_scanned_disk_mb','row_count','result_cache_hit')
    Assert-Condition ($rows.Rows.Count -eq 2 -and @(foreach ($row in $rows.Rows) { foreach ($column in $resourceColumns) { if ($row[$column] -isnot [DBNull]) { $column } } }).Count -eq 0) '@get_resource_info = 0 must return NULL resource columns.'
    $rows = Invoke-Query $monitor "EXEC dbo.sp_whowasactive $window, @filter_type = 'label', @filter = '${label}_ok', @get_resource_info = 0, @group_by_query = 1"
    Assert-Condition ($rows.Rows.Count -eq 1 -and $rows.Rows[0].runs -eq 2 -and $rows.Rows[0].CPU -is [DBNull] -and $rows.Rows[0].data_scanned_mb -is [DBNull] -and $rows.Rows[0].row_count -is [DBNull]) '@get_resource_info = 0 must also return NULL resource columns when grouping.'
    Write-Host 'PASS: @get_resource_info = 0 in statement and grouped mode.'

    $rows = Invoke-Query $monitor "EXEC dbo.sp_whowasactive $window, @filter_type = 'label', @filter = '${label}%', @group_by_query = 1"
    $group = @($rows.Rows | Where-Object { $_.query_hash -eq $ok[0].query_hash })
    Assert-Condition ($group.Count -eq 1 -and $group[0].runs -ge 2 -and $group[0].last_dist_statement_id -eq [string]$ok[0].dist_statement_id) 'Grouping must count both runs and keep the latest statement.'
    # QueryInsights rarely leaves query_hash NULL; grouping leaves such statements out rather
    # than adding unrelated statements up in one row.
    $rows = Invoke-Query $monitor "EXEC dbo.sp_whowasactive $window, @group_by_query = 1, @show_system_spids = 1, @show_procedural = 1, @top = 100000"
    Assert-Condition ($rows.Rows.Count -ge 1 -and @($rows.Rows | Where-Object { $_.query_hash -is [DBNull] }).Count -eq 0) 'Grouping must not return a row for statements without a query_hash.'
    $rows = Invoke-Query $monitor "EXEC dbo.sp_whowasactive $window, @filter_type = 'label', @filter = '${label}%', @sort_order = 'label, [dd hh:mm:ss.mss] DESC'"
    $labels = @($rows.Rows | ForEach-Object { $_.label })
    Assert-Condition (($labels -join '|') -ceq ((@($labels) | Sort-Object -CaseSensitive) -join '|')) 'Sort order must sort by label.'
    Write-Host 'PASS: grouping by query and sort order.'

    $schemaRows = Invoke-Query $monitor "DECLARE @s varchar(max); EXEC dbo.sp_whowasactive @return_schema = 1, @destination_table = 'dbo.$destName', @schema = @s OUTPUT; SELECT @s AS create_table;"
    Invoke-Statement $monitor $schemaRows.Rows[0].create_table
    Invoke-Statement $monitor "EXEC dbo.sp_whowasactive $window, @filter_type = 'label', @filter = '${label}%', @destination_table = '$Database.dbo.$destName'"
    $saved = Invoke-Query $monitor "SELECT COUNT(*) AS n, COUNT(CPU) AS cpu FROM dbo.$destName"
    Assert-Condition ($saved.Rows[0].n -eq 4 -and $saved.Rows[0].cpu -eq 4) 'Logging must insert the four labelled statements.'
    $savedLabel = Invoke-Query $monitor "SELECT label FROM dbo.$destName WHERE dist_statement_id = '$($failed.Rows[0].dist_statement_id)'"
    Assert-Condition ($savedLabel.Rows.Count -eq 1 -and $savedLabel.Rows[0].label -ceq $failedLabel) 'Logging must preserve the complete history label above 4 KB.'
    Write-Host 'PASS: return schema and logging to a table.'

    foreach ($blockerCount in @(700,2000)) {
        $largeStatementId = [guid]::NewGuid()
        $blockerIds = @(20000..(20000 + $blockerCount - 1))
        $blockerJson = ConvertTo-Json -Compress -InputObject $blockerIds
        $expectedBlockers = $blockerIds -join ','
        Invoke-Statement $monitor "INSERT INTO dbo.$logName (session_id, sql_text, database_name, start_time, collection_time, dist_statement_id, blocking_session_id) SELECT $monitorId, 'SELECT 1', DB_NAME(), DATEADD(second, -1, SYSDATETIME()), SYSDATETIME(), '$largeStatementId', CONVERT(int, j.[value]) FROM OPENJSON(N'$blockerJson') j"
        $largeArguments = "@minutes = 30, @whoisactive_log = 'dbo.$logName', @status = 'logged', @filter_type = 'statement_id', @filter = '$largeStatementId'"
        $rows = Invoke-Query $monitor "EXEC dbo.sp_whowasactive $largeArguments"
        Assert-Condition ($rows.Rows.Count -eq 1 -and $rows.Rows[0].blocking_session_ids -ceq $expectedBlockers -and $rows.Rows[0].logged_snapshots -eq $blockerCount) "All $blockerCount blocker IDs must be returned in numeric order without truncation."
        Invoke-Statement $monitor "EXEC dbo.sp_whowasactive $largeArguments, @destination_table = 'dbo.$destName'"
        $saved = Invoke-Query $monitor "SELECT blocking_session_ids FROM dbo.$destName WHERE dist_statement_id = '$largeStatementId'"
        Assert-Condition ($saved.Rows.Count -eq 1 -and $saved.Rows[0].blocking_session_ids -ceq $expectedBlockers) "Logging must preserve all $blockerCount blocker IDs in the generated destination table."
    }
    Write-Host 'PASS: blocker lists above 4 KB and 8 KB, including destination roundtrips.'
}
catch {
    $failure = $_
}
finally {
    # Every step records its own failure, so a cleanup error never replaces $failure,
    # and the connections are disposed even if something unexpected goes wrong.
    try {
        if ($connections.Count -ge 2 -and $connections[1].State -eq 'Open') {
            try { Invoke-Statement $connections[1] 'IF @@TRANCOUNT > 0 ROLLBACK' } catch { $cleanupFailures.Add("Blocker rollback failed: $_") }
        }
        $waiterStopped = $true
        if ($job) {
            $finished = @('Completed','Failed','Stopped')
            try {
                $null = Wait-Job -Job $job -Timeout 60
                if ($job.State -notin $finished -and $waitCommand) {
                    $waitCommand.Cancel()
                    $null = Wait-Job -Job $job -Timeout 30
                }
            }
            catch { $cleanupFailures.Add("Waiter job cleanup failed: $_") }
            try { $waiterStopped = $job.State -in $finished } catch { $waiterStopped = $false }
            if ($waiterStopped) {
                try { Remove-Job -Job $job -Force } catch { $cleanupFailures.Add("Waiter job cleanup failed: $_") }
                if ($waitCommand) { try { $waitCommand.Dispose() } catch { $cleanupFailures.Add("Waiter command disposal failed: $_") } }
            }
            else { $cleanupFailures.Add("Waiter did not stop; left dbo.$fixtureName in place.") }
        }
        if ($connections.Count -ge 1 -and $connections[0].State -eq 'Open') {
            $drops = @("DROP TABLE IF EXISTS dbo.$destName","DROP TABLE IF EXISTS dbo.$logName","DROP PROCEDURE IF EXISTS dbo.$procName")
            # Drop the fixture only once the waiter has finished or been canceled.
            if ($waiterStopped) { $drops += "DROP TABLE IF EXISTS dbo.$fixtureName" }
            foreach ($drop in $drops) {
                try { Invoke-Statement $connections[0] $drop } catch { $cleanupFailures.Add("Cleanup failed ($drop): $_") }
            }
        }
    }
    catch { $cleanupFailures.Add("Cleanup failed: $_") }
    finally {
        foreach ($connection in $connections) {
            try { $connection.Dispose() } catch { $cleanupFailures.Add("Connection disposal failed: $_") }
        }
    }
}

foreach ($cleanupFailure in $cleanupFailures) { Write-Warning $cleanupFailure -WarningAction Continue }
if ($failure) { throw $failure }
if ($cleanupFailures.Count -gt 0) { throw ($cleanupFailures -join [Environment]::NewLine) }
Write-Host 'All sp_whowasactive checks passed.'
