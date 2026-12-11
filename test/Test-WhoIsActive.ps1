#Requires -Version 7.0
#Requires -Modules Microsoft.PowerShell.ThreadJob

<#
.SYNOPSIS
Optional integration-test utility for the Fabric version of dbo.sp_whoisactive.

.DESCRIPTION
Reuses three encrypted connections (ODBC, or SqlClient with -UseAzLogin) to check session filtering, transaction
diagnostics, JSON locks, and a controlled sleeping-blocker/DDL scenario.
Synthetic DMV inputs also exercise boundary cases without replacing the procedure.

Creates a uniquely named fixture table. Cleanup rolls back test transactions and
attempts to remove the confirmed fixture after success or failure, reporting any
cleanup errors without masking the original failure. Existing workload tables
and sessions are not modified. An unconfirmed CREATE is reported for manual
inspection instead of deleting an object whose ownership has not been established.

.PARAMETER Server
Fabric Warehouse SQL endpoint.

.PARAMETER Database
Test Warehouse database containing dbo.sp_whoisactive.

.PARAMETER User
Entra user identity for interactive (ODBC sign-in window) authentication.

.PARAMETER Driver
Installed Microsoft ODBC SQL Server driver for interactive authentication.
Defaults to ODBC Driver 17 for SQL Server.

.PARAMETER UseAzLogin
Signs in with the account already signed in to the Azure CLI (az login) instead
of an interactive sign-in window. Gets one access token from
'az account get-access-token' and opens the connections with SqlClient.
Requires the Azure CLI. No ODBC driver is used in this mode.

.PARAMETER TenantId
Entra tenant for -UseAzLogin, when the warehouse is in a tenant other than the
Azure CLI's default account. Passed to 'az account get-access-token --tenant'.

.PARAMETER Deploy
Installs the repository's sp_whoisactive.sql before testing. Without this switch,
the installed definition must already match the local file.

.EXAMPLE
.\test\Test-WhoIsActive.ps1 -Server '<SQL-endpoint>' -Database '<database>' -User '<Entra-user>' -Deploy

.EXAMPLE
.\test\Test-WhoIsActive.ps1 -Server '<SQL-endpoint>' -Database '<database>' -UseAzLogin -TenantId '<tenant-id>' -Deploy

.NOTES
Run only in a test database with permission to execute the procedure, query its
DMVs, read its definition, and create/alter/drop the fixture table. Deploy also
requires permission to create or alter the procedure. Detailed coverage and
remaining validation gaps are recorded in the accompanying commit description.
#>

[CmdletBinding(DefaultParameterSetName = 'Interactive')]
param(
    [Parameter(Mandatory)][string]$Server,
    [Parameter(Mandatory)][string]$Database,
    [Parameter(Mandatory, ParameterSetName = 'Interactive')][string]$User,
    [Parameter(ParameterSetName = 'Interactive')][string]$Driver = 'ODBC Driver 17 for SQL Server',
    [Parameter(Mandatory, ParameterSetName = 'AzLogin')][switch]$UseAzLogin,
    [Parameter(ParameterSetName = 'AzLogin')][string]$TenantId,
    [switch]$Deploy
)

$ErrorActionPreference = 'Stop'

function Invoke-Query {
    param($Connection, [string]$Sql)
    $command = $Connection.CreateCommand()
    $command.CommandText = $Sql
    $command.CommandTimeout = 30
    try {
        $reader = $command.ExecuteReader()
        try {
            # DMV outer joins require nullable columns without inferred table constraints.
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
        finally {
            $reader.Dispose()
        }
    }
    finally {
        $command.Dispose()
    }
}

function Invoke-Statement {
    param($Connection, [string]$Sql)
    $command = $Connection.CreateCommand()
    $command.CommandText = $Sql
    $command.CommandTimeout = 30
    try { $null = $command.ExecuteNonQuery() }
    finally { $command.Dispose() }
}

function Assert-Condition {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function Get-FixtureSessionIds {
    param([int[]]$Excluded)
    return @(1..($Excluded.Count + 6) | Where-Object { $_ -notin $Excluded } | Select-Object -First 6)
}

function Clear-ImplicitTransaction {
    param($Connection, $CleanupFailures)
    try { Invoke-Statement $Connection 'IF @@TRANCOUNT > 0 ROLLBACK; SET IMPLICIT_TRANSACTIONS OFF;' }
    catch { $CleanupFailures.Add("Implicit transaction cleanup failed: $_") }
}

function Assert-LockJson {
    param($Row, [long]$ExpectedCount = -1)
    Assert-Condition ($Row.locks -is [string]) 'Enabled lock collection must return JSON, including when there are no locks.'
    $document = ConvertFrom-Json -InputObject $Row.locks -Depth 64 -ErrorAction Stop
    [long]$total = 0
    foreach ($database in @($document.databases)) {
        $groups = @($database.locks) + @($database.objects | ForEach-Object { $_.locks })
        foreach ($group in $groups) {
            Assert-Condition ($null -eq $group.resource_id -or $group.resource_id -is [string]) 'Resource IDs must be JSON strings or null, never imprecise numbers.'
            Assert-Condition ($group.request_count -isnot [string] -and $group.request_count -gt 0) 'Lock request counts must be positive JSON numbers.'
            $total += $group.request_count
        }
    }
    if ($ExpectedCount -ge 0) {
        Assert-Condition ($total -eq $ExpectedCount) 'JSON request counts must match the expected number of lock requests.'
    }
    return $document
}

$accessToken = $null
if ($UseAzLogin) {
    # One token for all three connections; the run finishes well within its lifetime.
    $azArguments = @('account','get-access-token','--resource','https://database.windows.net/',
        '--query','accessToken','--output','tsv')
    if ($TenantId) { $azArguments += @('--tenant',$TenantId) }
    $accessToken = & az @azArguments
    Assert-Condition ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($accessToken)) 'Cannot get an access token from the Azure CLI. Run az login (with --tenant if needed) first.'
    $accessToken = $accessToken.Trim()
    $builder = [System.Data.SqlClient.SqlConnectionStringBuilder]::new()
    # PowerShell treats the builder as a dictionary, so set keywords rather than properties.
    $builder['Data Source'] = $Server
    $builder['Initial Catalog'] = $Database
    $builder['Encrypt'] = $true
    $builder['TrustServerCertificate'] = $false
    $builder['Application Name'] = 'FabricWhoIsActive.Diagnostics'
    # Like the ODBC path, give each role its own physical session.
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
    $builder['APP'] = 'FabricWhoIsActive.Diagnostics'
}
$connections = [System.Collections.Generic.List[System.Data.Common.DbConnection]]::new()
$fixtureName = 'WhoIsActive_Test_' + [guid]::NewGuid().ToString('N').Substring(0,12)
$fixture = "[dbo].[$fixtureName]"
$fixtureCreated = $false
$createAttempted = $false
$job = $null
$waitCommand = $null
$failure = $null
$cleanupFailures = [System.Collections.Generic.List[string]]::new()
# Resolve relative to the utility, not the caller's current working directory.
$procedurePath = Join-Path $PSScriptRoot '..\sp_whoisactive.sql'

foreach ($actors in @(@(51,52,53),@(10001,52,53),@(1,2,3))) {
    $ids = @(Get-FixtureSessionIds -Excluded $actors)
    Assert-Condition ($ids.Count -eq 6 -and @($ids | Select-Object -Unique).Count -eq 6) 'Synthetic graph IDs must be distinct.'
    Assert-Condition (@($ids | Where-Object { $_ -in $actors }).Count -eq 0) 'Synthetic graph IDs must not collide with real actors.'
}
& {
    function Invoke-Statement { throw 'injected cleanup failure' }
    $errors = [System.Collections.Generic.List[string]]::new()
    $primary = $null
    try {
        try { throw 'injected primary failure' }
        finally { Clear-ImplicitTransaction -Connection $null -CleanupFailures $errors }
    }
    catch { $primary = $_.Exception.Message }
    Assert-Condition ($primary -eq 'injected primary failure') 'Cleanup must preserve the primary failure.'
    Assert-Condition ($errors.Count -eq 1 -and $errors[0].Contains('injected cleanup failure')) 'Cleanup failures must be recorded separately.'
}

try {
    # Keep three connections open for all cases instead of authenticating per query.
    foreach ($role in @('monitor','blocker','waiter')) {
        if ($UseAzLogin) {
            $connection = [System.Data.SqlClient.SqlConnection]::new($builder.ConnectionString)
            $connection.AccessToken = $accessToken
        }
        else {
            $connection = [System.Data.Odbc.OdbcConnection]::new($builder.ConnectionString)
        }
        $connections.Add($connection)
        $connection.Open()
        Write-Host "Opened $role connection."
    }
    $monitor, $blocker, $waiter = $connections.ToArray()
    $monitorId = [int](Invoke-Query $monitor 'SELECT @@SPID AS session_id').Rows[0].session_id
    $blockerId = [int](Invoke-Query $blocker 'SELECT @@SPID AS session_id').Rows[0].session_id
    $waiterId = [int](Invoke-Query $waiter 'SELECT @@SPID AS session_id').Rows[0].session_id

    $source = Get-Content -Raw -LiteralPath $procedurePath
    $batches = [regex]::Split($source,'(?im)^\s*GO\s*$')
    if ($Deploy) {
        foreach ($batch in $batches) {
            if (-not [string]::IsNullOrWhiteSpace($batch)) {
                Invoke-Statement $monitor $batch
            }
        }
        Write-Host 'Deployed dbo.sp_whoisactive.'
    }

    # Prevent a mixed run of installed SQL and different local serializer/body fixtures.
    $procedureBatches = @($batches | Where-Object { $_ -match '(?im)^CREATE OR ALTER PROCEDURE \[dbo\]\.\[sp_whoisactive\]' })
    Assert-Condition ($procedureBatches.Count -eq 1) 'The local procedure batch must be identified exactly once.'
    $definition = Invoke-Query $monitor "SELECT OBJECT_DEFINITION(OBJECT_ID('dbo.sp_whoisactive')) AS definition"
    Assert-Condition ($definition.Rows[0].definition -is [string]) 'Cannot read the installed procedure definition. Deploy it or grant VIEW DEFINITION before testing.'
    $declaration = '(?im)^(?:CREATE(?:\s+OR\s+ALTER)?|ALTER)\s+PROCEDURE'
    $expectedDefinition = [regex]::Replace($procedureBatches[0].Trim().Replace("`r`n","`n"),$declaration,'CREATE PROCEDURE')
    $actualDefinition = [regex]::Replace($definition.Rows[0].definition.Trim().Replace("`r`n","`n"),$declaration,'CREATE PROCEDURE')
    Assert-Condition ($actualDefinition -ceq $expectedDefinition) 'Installed procedure differs from the local source. Use -Deploy before testing.'
    Write-Host 'PASS: installed and local procedure definitions match.'

    $rows = Invoke-Query $monitor 'EXEC dbo.sp_whoisactive'
    $expectedColumns = @(
        'dd hh:mm:ss.mss','session_id','sql_text','login_name','wait_info','CPU',
        'blocking_session_id','reads','writes','physical_reads','status','open_tran_count',
        'percent_complete','eta_time','host_name','database_name','program_name','start_time',
        'login_time','request_id','query_plan_hash','query_hash','collection_time',
        'tran_start_time','locks','implicit_tran','blocked_session_count','additional_info',
        'label','dist_statement_id','sql_command'
    )
    Assert-Condition (($rows.Columns.ColumnName -join ',') -ceq ($expectedColumns -join ',')) 'Output must contain the supported Adam columns, the approximate ETA columns, valid inherited identifiers, and sql_command last.'
    Assert-Condition ($rows.Select("session_id = $monitorId").Count -eq 0) 'Monitor must exclude itself.'
    Assert-Condition ($rows.Select("session_id = $blockerId OR session_id = $waiterId").Count -eq 0) 'Default output must exclude ordinary idle sessions.'
    Assert-Condition ($rows.Select('cpu IS NOT NULL OR reads IS NOT NULL OR writes IS NOT NULL OR physical_reads IS NOT NULL').Count -eq 0) 'Front-end output must not claim distributed execution metrics.'
    Assert-Condition ($rows.Select('percent_complete >= 100 OR percent_complete < 0').Count -eq 0) 'Approximate percent_complete must stay below 100 and is NULL when the history is exceeded.'
    Assert-Condition ($rows.Select('implicit_tran IS NOT NULL OR blocked_session_count IS NOT NULL OR additional_info IS NOT NULL OR sql_command IS NOT NULL').Count -eq 0) 'Optional front-end diagnostics must be NULL when disabled.'
    Write-Host 'PASS: default schema and front-end-only diagnostics.'

    $rows = Invoke-Query $monitor 'EXEC dbo.sp_whoisactive @show_sleeping_spids = 2'
    Assert-Condition ($rows.Select("session_id = $blockerId").Count -eq 1) 'All-session mode must include the first idle connection exactly once.'
    Assert-Condition ($rows.Select("session_id = $waiterId").Count -eq 1) 'All-session mode must include the second idle connection exactly once.'
    foreach ($row in $rows.Select("session_id = $blockerId OR session_id = $waiterId")) {
        Assert-Condition ($row.label -is [DBNull] -and $row.dist_statement_id -is [DBNull]) 'Native request identifiers must be NULL for idle sessions.'
    }
    Write-Host 'PASS: all-session mode, without duplicate sessions.'

    foreach ($arguments in @('@show_sleeping_spids = 3','@show_sleeping_spids = NULL',
        '@get_transaction_info = NULL','@get_locks = NULL',
        '@find_block_leaders = NULL','@get_additional_info = NULL','@show_own_spid = NULL',
        "@filter_type = 'app', @filter = 'x'","@filter = 'abc'","@not_filter = '1; SELECT 1'",
        "@sort_order = '[nope]'","@sort_order = 'session_id; DROP TABLE x'","@sort_order = 'session_id, SESSION_ID DESC'",
        "@destination_table = 'a.b.c.d'",'@filter = NULL')) {
        $rejected = $false
        try { Invoke-Statement $monitor "EXEC dbo.sp_whoisactive $arguments" }
        catch [System.Data.Common.DbException] {
            # ODBC reports the THROW number as NativeError; SqlClient as Number.
            $rejected = @($_.Exception.Errors | Where-Object { $_.NativeError -eq 50000 -or $_.Number -eq 50000 }).Count -gt 0
            if (-not $rejected) { throw }
        }
        Assert-Condition $rejected "Invalid arguments must be rejected: $arguments"
    }
    Write-Host 'PASS: invalid parameter validation.'

    $help = Invoke-Query $monitor 'EXEC dbo.sp_whoisactive @help = 1'
    Assert-Condition ($help.Rows.Count -eq 19 -and $help.Rows[0].parameter -eq '@show_sleeping_spids') 'Help must list every parameter.'
    $rows = Invoke-Query $monitor 'EXEC dbo.sp_whoisactive @show_sleeping_spids = 2, @show_own_spid = 1'
    $own = @($rows.Select("session_id = $monitorId"))
    Assert-Condition ($own.Count -eq 1) '@show_own_spid must include the monitor.'
    # 2.2: an unblocked request has blocking_session_id NULL, not 0, as in Adam's procedure.
    Assert-Condition ($own[0].request_id -isnot [DBNull] -and $own[0].blocking_session_id -is [DBNull]) 'An unblocked active request must have blocking_session_id NULL, not 0.'
    Assert-Condition ($rows.Select('blocking_session_id = 0').Count -eq 0) 'blocking_session_id must never be 0.'
    $system = Invoke-Query $monitor 'EXEC dbo.sp_whoisactive @show_sleeping_spids = 2, @show_system_spids = 1'
    $user = Invoke-Query $monitor 'EXEC dbo.sp_whoisactive @show_sleeping_spids = 2'
    Assert-Condition ($system.Rows.Count -ge $user.Rows.Count) '@show_system_spids must only add sessions.'
    Write-Host 'PASS: help, own session, and system sessions.'

    $rows = Invoke-Query $monitor "EXEC dbo.sp_whoisactive @show_sleeping_spids = 2, @filter = '$blockerId'"
    Assert-Condition ($rows.Rows.Count -eq 1 -and $rows.Rows[0].session_id -eq $blockerId) 'A session filter must return only that session.'
    $rows = Invoke-Query $monitor "EXEC dbo.sp_whoisactive @show_sleeping_spids = 2, @not_filter = '$blockerId'"
    Assert-Condition ($rows.Select("session_id = $blockerId").Count -eq 0 -and $rows.Select("session_id = $waiterId").Count -eq 1) 'A session not-filter must remove only that session.'
    $rows = Invoke-Query $monitor "EXEC dbo.sp_whoisactive @show_sleeping_spids = 2, @filter_type = 'program', @filter = 'fabricwhoisactive.diag%'"
    Assert-Condition ($rows.Select("session_id = $blockerId").Count -eq 1 -and $rows.Select("program_name <> 'FabricWhoIsActive.Diagnostics'").Count -eq 0) 'Program filters must use case-insensitive wildcards.'
    $rows = Invoke-Query $monitor "EXEC dbo.sp_whoisactive @show_sleeping_spids = 2, @not_filter_type = 'program', @not_filter = '%WhoIsActive.Diag%'"
    Assert-Condition ($rows.Select("session_id = $blockerId OR session_id = $waiterId").Count -eq 0) 'Program not-filters must remove matching sessions.'
    $rows = Invoke-Query $monitor "EXEC dbo.sp_whoisactive @show_sleeping_spids = 2, @filter_type = 'database', @filter = '$($Database.ToUpperInvariant())'"
    Assert-Condition ($rows.Select("session_id = $blockerId").Count -eq 1) 'Database filters must match case-insensitively.'
    foreach ($type in 'login','host') {
        $rows = Invoke-Query $monitor "EXEC dbo.sp_whoisactive @show_sleeping_spids = 2, @filter_type = '$type', @filter = 'no match %'"
        Assert-Condition ($rows.Rows.Count -eq 0) "A $type filter without matches must return no rows."
    }
    Write-Host 'PASS: session, program, database, login, and host filters.'

    $rows = Invoke-Query $monitor 'EXEC dbo.sp_whoisactive @show_sleeping_spids = 2, @sort_order = ''[session_id] DESC'''
    $ids = @($rows.Rows | ForEach-Object { [int]$_.session_id })
    Assert-Condition (($ids -join ',') -eq (($ids | Sort-Object -Descending) -join ',')) '@sort_order must sort by the named column and direction.'
    $null = Invoke-Query $monitor 'EXEC dbo.sp_whoisactive @show_sleeping_spids = 2, @sort_order = ''dd hh:mm:ss.mss desc, [status], CPU, [blocked_session_count] DESC'''
    Write-Host 'PASS: sort order, including the elapsed-time and constant columns.'

    $rows = Invoke-Query $monitor 'EXEC dbo.sp_whoisactive @show_sleeping_spids = 2, @get_outer_command = 1, @get_full_inner_text = 1'
    $idle = @($rows.Select("session_id = $blockerId"))
    Assert-Condition ($idle.Count -eq 1 -and $idle[0].sql_command -is [string] -and $idle[0].sql_command -ceq $idle[0].sql_text) 'An idle ad hoc batch must appear whole in sql_text and sql_command.'
    Write-Host 'PASS: outer command and full inner text for ad hoc batches.'

    $logName = 'WhoIsActive_Log_' + [guid]::NewGuid().ToString('N').Substring(0,12)
    $schemaRows = Invoke-Query $monitor "DECLARE @s varchar(max); EXEC dbo.sp_whoisactive @return_schema = 1, @destination_table = 'dbo.$logName', @schema = @s OUTPUT; SELECT @s AS create_table;"
    $createTable = [string]$schemaRows.Rows[0].create_table
    Assert-Condition ($createTable.StartsWith("CREATE TABLE [dbo].[$logName]")) '@return_schema must describe the destination table.'
    try {
        Invoke-Statement $monitor $createTable
        Invoke-Statement $monitor "EXEC dbo.sp_whoisactive @show_sleeping_spids = 2, @destination_table = 'dbo.$logName', @get_outer_command = 1, @get_locks = 1, @get_additional_info = 1"
        Invoke-Statement $monitor "EXEC dbo.sp_whoisactive @show_sleeping_spids = 2, @show_own_spid = 1, @destination_table = '$Database.dbo.$logName'"
        $logged = Invoke-Query $monitor "SELECT COUNT(DISTINCT collection_time) AS snapshots,SUM(CASE WHEN session_id = $monitorId AND request_id IS NOT NULL AND blocking_session_id IS NULL THEN 1 ELSE 0 END) AS unblocked_active_rows,SUM(CASE WHEN session_id = $blockerId THEN 1 ELSE 0 END) AS blocker_rows,SUM(CASE WHEN session_id = $blockerId AND sql_command IS NOT NULL AND locks LIKE '{%' AND additional_info LIKE '{%' THEN 1 ELSE 0 END) AS detailed_rows,SUM(CASE WHEN blocking_session_id = 0 THEN 1 ELSE 0 END) AS zero_blocking_rows FROM dbo.$logName"
        Assert-Condition ($logged.Rows[0].snapshots -eq 2 -and $logged.Rows[0].blocker_rows -eq 2 -and $logged.Rows[0].detailed_rows -eq 1) 'Each @destination_table call must log one snapshot with its optional columns.'
        Assert-Condition ($logged.Rows[0].zero_blocking_rows -eq 0 -and $logged.Rows[0].unblocked_active_rows -eq 1) 'Logged rows must have blocking_session_id NULL, not 0, when not blocked.'

        # 128 two-byte UTF-8 characters: 256 bytes, which the log columns must hold (issue #14).

        # Fabric leaves host_name empty, so only the program name can be checked end to end.
        $unicodeName = [string]::new([char]0x00E9,128)
        if ($UseAzLogin) {
            $unicodeBuilder = [System.Data.SqlClient.SqlConnectionStringBuilder]::new($builder.ConnectionString)
            $unicodeBuilder['Application Name'] = $unicodeName
            $unicodeConnection = [System.Data.SqlClient.SqlConnection]::new($unicodeBuilder.ConnectionString)
            $unicodeConnection.AccessToken = $accessToken
        }
        else {
            $unicodeBuilder = [System.Data.Odbc.OdbcConnectionStringBuilder]::new($builder.ConnectionString)
            $unicodeBuilder['APP'] = $unicodeName
            $unicodeConnection = [System.Data.Odbc.OdbcConnection]::new($unicodeBuilder.ConnectionString)
        }
        try {
            $unicodeConnection.Open()
            $unicodeId = [int](Invoke-Query $unicodeConnection 'SELECT @@SPID AS session_id').Rows[0].session_id
            Invoke-Statement $monitor "EXEC dbo.sp_whoisactive @show_sleeping_spids = 2, @filter_type = 'session', @filter = '$unicodeId', @destination_table = 'dbo.$logName'"
            $roundTrip = Invoke-Query $monitor "SELECT program_name FROM dbo.$logName WHERE session_id = $unicodeId"
            Assert-Condition ($roundTrip.Rows.Count -eq 1 -and $roundTrip.Rows[0].program_name -ceq $unicodeName) 'A 128-character Unicode program name must log and read back exactly.'
        }
        finally {
            try { $unicodeConnection.Dispose() }
            catch { $cleanupFailures.Add("Unicode connection disposal failed: $_") }
        }
    }
    finally {
        try { Invoke-Statement $monitor "DROP TABLE IF EXISTS dbo.$logName" }
        catch { $cleanupFailures.Add("Possible orphaned log table dbo.${logName}: $_") }
    }
    Write-Host 'PASS: return schema, logging snapshots to a table, and long Unicode names.'

    $createAttempted = $true
    Invoke-Statement $monitor "CREATE TABLE $fixture (id int NOT NULL, test_value int NOT NULL)"
    $fixtureCreated = $true
    Invoke-Statement $monitor "INSERT INTO $fixture (id,test_value) VALUES (1,0)"
    $fixtureId = [int](Invoke-Query $monitor "SELECT OBJECT_ID('dbo.$fixtureName') AS object_id").Rows[0].object_id

    # Exercise the production serializer with duplicates and JSON-sensitive characters.
    $serializer = [regex]::Match($source,"(?s)IF @get_locks = 1\s+SET @ctes = @ctes \+ CASE WHEN @ctes = N'' THEN N'' ELSE N',' END \+ N'(?<ctes>(?:''|[^'])*)'")
    Assert-Condition $serializer.Success 'The production lock serializer must be located for the serialization fixture.'
    $lockCtes = $serializer.Groups['ctes'].Value.Replace("''","'")
    $lockSource = @'
SELECT @probe_session_id AS request_session_id,v.database_id AS resource_database_id,v.resource_type,
    v.resource_subtype,v.resource_id AS resource_associated_entity_id,v.resource_description,v.request_mode,v.request_status
FROM (VALUES
    (DB_ID(),N'DATABASE',N'',CONVERT(bigint,0),CONVERT(nvarchar(256),N''),N'S',N'GRANT'),
    (DB_ID(),N'DATABASE',N'SUBTYPE_A',CONVERT(bigint,0),CONVERT(nvarchar(256),N''),N'S',N'GRANT'),
    (DB_ID(),N'DATABASE',N'SUBTYPE_B',CONVERT(bigint,0),CONVERT(nvarchar(256),N''),N'S',N'GRANT'),
    (DB_ID(),N'OBJECT',N'',@probe_object_id,@description,N'IX',N'GRANT'),
    (DB_ID(),N'OBJECT',N'',@probe_object_id,@description,N'IX',N'GRANT'),
    (DB_ID(),N'OBJECT',N'',@probe_object_id,@description,N'S',N'GRANT'),
    (DB_ID(),N'OBJECT',N'',@probe_object_id,@description,N'IX',N'WAIT'),
    (32767,N'KEY',N'',CONVERT(bigint,9223372036854775807),CONVERT(nvarchar(256),NULL),N'Sch-S',N'WAIT'),
    (32767,N'KEY',N'',CONVERT(bigint,NULL),CONVERT(nvarchar(256),NULL),N'S',N'GRANT')
) v(database_id,resource_type,resource_subtype,resource_id,resource_description,request_mode,request_status)
'@
    $lockCtes = $lockCtes.Replace('FROM sys.dm_tran_locks l',"FROM ($lockSource) l")
    $serializationSql = @"
DECLARE @probe_session_id int = $blockerId;
DECLARE @probe_object_id bigint = $fixtureId;
DECLARE @description nvarchar(256) = N'quote" backslash\' + NCHAR(10) + NCHAR(9) + NCHAR(381);
;WITH $lockCtes
SELECT @description AS expected_description,locks FROM lock_info;
"@
    $serialized = Invoke-Query $monitor $serializationSql
    $document = Assert-LockJson $serialized.Rows[0] -ExpectedCount 9
    Assert-Condition ($document.databases.Count -eq 2) 'Lock JSON must keep separate databases.'
    $object = @($document.databases | ForEach-Object { $_.objects } | Where-Object object_id -eq $fixtureId)
    Assert-Condition ($object.Count -eq 1 -and $object[0].locks.Count -eq 3) 'Different lock modes and statuses must remain separate.'
    $grantedIx = @($object[0].locks | Where-Object { $_.resource_type -eq 'OBJECT' -and $_.request_mode -eq 'IX' -and $_.request_status -eq 'GRANT' })
    Assert-Condition ($grantedIx.Count -eq 1 -and $grantedIx[0].request_count -eq 2) 'Equivalent lock requests must retain type, mode, status, and grouped count.'
    Assert-Condition (@($object[0].locks | Where-Object { $_.resource_type -eq 'OBJECT' -and $_.request_mode -eq 'S' -and $_.request_status -eq 'GRANT' }).Count -eq 1) 'Shared locks must retain their mode.'
    Assert-Condition (@($object[0].locks | Where-Object { $_.resource_type -eq 'OBJECT' -and $_.request_mode -eq 'IX' -and $_.request_status -eq 'WAIT' }).Count -eq 1) 'Waiting locks must retain their status.'
    Assert-Condition ($grantedIx[0].resource_description -ceq $serialized.Rows[0].expected_description) 'JSON descriptions must round-trip quotes, slashes, control characters, and Unicode.'
    $databaseLocks = @($document.databases | Where-Object database_id -ne 32767)[0].locks
    Assert-Condition (($databaseLocks.resource_type | Sort-Object) -join ',' -ceq 'DATABASE,DATABASE.SUBTYPE_A,DATABASE.SUBTYPE_B') 'Resource subtypes must remain distinct and use Adam-style qualified names.'
    Assert-Condition (@($databaseLocks | Where-Object { $_.request_mode -ne 'S' -or $_.request_status -ne 'GRANT' -or $_.request_count -ne 1 }).Count -eq 0) 'Database locks must retain their exact diagnostic values.'
    $unknown = @($document.databases | Where-Object database_id -eq 32767)
    Assert-Condition ($unknown.Count -eq 1) 'The unknown database fixture must appear exactly once.'
    $unknown = $unknown[0]
    Assert-Condition ($null -eq $unknown.database_name -and $null -eq $unknown.objects[0].object_id -and $null -eq $unknown.objects[0].locks[0].resource_description) 'Unknown database, object, and resource descriptions must remain JSON null.'
    $unknownLocks = @($unknown.objects | ForEach-Object { $_.locks })
    Assert-Condition (@($unknownLocks | Where-Object resource_id -CEQ '9223372036854775807').Count -eq 1) 'Int64 resource IDs must round-trip exactly as JSON strings.'
    Assert-Condition (@($unknownLocks | Where-Object { $null -eq $_.resource_id }).Count -eq 1) 'Missing resource IDs must remain JSON null.'
    Write-Host 'PASS: hierarchical lock JSON, grouped counts, escaping, and unknown resources.'

    $largeSource = @'
SELECT @probe_session_id AS request_session_id,DB_ID() AS resource_database_id,N'OBJECT' AS resource_type,
    N'' AS resource_subtype,
    CONVERT(bigint,a.n * 10 + b.n + 1) AS resource_associated_entity_id,
    CONVERT(nvarchar(256),REPLICATE(N'x',200)) AS resource_description,N'S' AS request_mode,N'GRANT' AS request_status
FROM (VALUES (0),(1),(2),(3),(4),(5),(6),(7),(8),(9)) a(n)
CROSS JOIN (VALUES (0),(1),(2),(3),(4),(5),(6),(7),(8),(9)) b(n)
'@
    $largeCtes = $serializer.Groups['ctes'].Value.Replace("''","'").Replace(
        'FROM sys.dm_tran_locks l',"FROM ($largeSource) l")
    $serialized = Invoke-Query $monitor "DECLARE @probe_session_id int = $blockerId; ;WITH $largeCtes SELECT locks FROM lock_info"
    $null = Assert-LockJson $serialized.Rows[0] -ExpectedCount 100
    Assert-Condition ($serialized.Rows[0].locks.Length -gt 8000) 'Large lock documents must not truncate.'
    Write-Host 'PASS: production JSON serializer above 8 KB.'

    # Execute controlled copies of the production body; never install these DMV fixtures.
    $bodyMatch = [regex]::Match($source,'(?s)\bAS\s+BEGIN\s*(?<body>.*)\r?\nEND\s*\r?\nGO')
    Assert-Condition $bodyMatch.Success 'The production body must be located for controlled DMV fixtures.'
    $body = "DECLARE @find_block_leaders bit=0,@get_additional_info bit=0,@get_eta bit=0,@filter sysname=N'',@filter_type varchar(10)='session',@not_filter sysname=N'',@not_filter_type varchar(10)='session',@show_own_spid bit=0,@show_system_spids bit=0,@get_full_inner_text bit=0,@get_outer_command bit=0,@sort_order varchar(500)='',@destination_table varchar(4000)='',@return_schema bit=0,@schema varchar(max),@help bit=0;`n" + $bodyMatch.Groups['body'].Value

    $nativeBody = $body.Replace('s.session_id <> @@SPID','s.session_id = @@SPID').Replace(
        "s.session_id,r.request_id')","s.session_id,r.request_id OPTION(LABEL=''WhoIsActiveNativeLabelProbe'')')")
    $nativeRows = Invoke-Query $monitor ("DECLARE @show_sleeping_spids tinyint=0,@get_transaction_info bit=0,@get_locks bit=0; " + $nativeBody)
    Assert-Condition ($nativeRows.Rows.Count -eq 1) 'The labeled self-request fixture must return exactly one active request.'
    $native = $nativeRows.Rows[0]
    Assert-Condition ($native.label -ceq 'WhoIsActiveNativeLabelProbe') 'The native request label must round-trip without SQL-text parsing or history.'
    $nativeId = [guid]::Empty
    Assert-Condition ([guid]::TryParse([string]$native.dist_statement_id,[ref]$nativeId) -and $nativeId -ne [guid]::Empty) 'The labeled active request must expose its real distributed statement ID.'
    Write-Host 'PASS: non-NULL native request label and distributed statement ID.'

    $textMatch = [regex]::Match($source,'(?s)(?<expression>CASE WHEN r.session_id IS NULL OR r.statement_start_offset IS NULL.*?END) AS sql_text')
    Assert-Condition $textMatch.Success 'The production SQL-text expression must be located.'
    $textExpression = $textMatch.Groups['expression'].Value.Replace("''","'")
    foreach ($collation in 'Latin1_General_100_BIN2_UTF8','Latin1_General_100_CI_AS_KS_WS_SC_UTF8') {
        $textSql = @"
DECLARE @prefix nvarchar(max)=N'/*'+NCHAR(55357)+NCHAR(56832)+N'*/ ';
SELECT r.case_name,r.expected,$textExpression AS actual
FROM (VALUES
    (N'finite_end',51,0,16,CONVERT(nvarchar(max),N'SELECT 1; SELECT 2;'),CONVERT(nvarchar(max),N'SELECT 1;')),
    (N'final_character_end',51,20,DATALENGTH(N'SELECT 1; SELECT 2;')-2,N'SELECT 1; SELECT 2;',N'SELECT 2;'),
    (N'end_at_byte_length',51,20,DATALENGTH(N'SELECT 1; SELECT 2;'),N'SELECT 1; SELECT 2;',N'SELECT 1; SELECT 2;'),
    (N'end_sentinel',51,20,-1,N'SELECT 1; SELECT 2;',N'SELECT 2;'),
    (N'supplementary',51,DATALENGTH(@prefix),DATALENGTH(@prefix)+16,@prefix+N'SELECT 1; SELECT 2;',N'SELECT 1;'),
    (N'past_end',51,100,-1,N'SELECT 1;',N'SELECT 1;'),
    (N'reversed',51,10,2,N'SELECT 1;',N'SELECT 1;'),
    (N'odd_start',51,1,-1,N'SELECT 1;',N'SELECT 1;'),
    (N'odd_end',51,0,15,N'SELECT 1;',N'SELECT 1;'),
    (N'negative_end',51,0,-2,N'SELECT 1;',N'SELECT 1;'),
    (N'oversize_end',51,0,100,N'SELECT 1;',N'SELECT 1;'),
    (N'unknown_start',51,NULL,-1,N'SELECT 1;',N'SELECT 1;'),
    (N'unknown_end',51,0,NULL,N'SELECT 1;',N'SELECT 1;'),
    (N'idle',NULL,0,0,N'SELECT 1; SELECT 2;',N'SELECT 1; SELECT 2;'),
    (N'missing_text',51,0,-1,NULL,NULL)
) r(case_name,session_id,statement_start_offset,statement_end_offset,batch,expected)
CROSS APPLY (SELECT r.batch COLLATE $collation AS text) st;
"@
        $textRows = Invoke-Query $monitor $textSql
        foreach ($row in $textRows.Rows) {
            $matches = if ($row.expected -is [DBNull]) { $row.actual -is [DBNull] } else { $row.actual -ceq $row.expected }
            Assert-Condition $matches "SQL text case $($row.case_name) must be exact under $collation."
        }
    }
    Write-Host 'PASS: finite, invalid, missing, and supplementary-character statement offsets under both collations.'

    $elapsedMatch = [regex]::Match($source,'(?s)CROSS APPLY \(SELECT (?<expression>CASE WHEN r.session_id IS NULL.*?END) AS time_ms\) elapsed')
    $formatMatch = [regex]::Match($source,'(?s)SELECT (?<expression>CASE WHEN elapsed.time_ms / 86400000.*?elapsed.time_ms % 1000\),3\)) AS \[dd hh:mm:ss.mss\]')
    $startMatch = [regex]::Match($source,'(?<expression>COALESCE\(r.start_time,s.last_request_end_time,s.login_time\)) AS start_time')
    Assert-Condition ($elapsedMatch.Success -and $formatMatch.Success -and $startMatch.Success) 'Production timing expressions must be located.'
    $elapsedExpression = $elapsedMatch.Groups['expression'].Value
    $formatExpression = $formatMatch.Groups['expression'].Value.Replace("''","'")
    $startExpression = $startMatch.Groups['expression'].Value
    $timingSql = @"
DECLARE @collection_time datetime='2026-01-01T12:00:00';
SELECT v.case_name,v.expected_elapsed,v.expected_start,$formatExpression AS actual_elapsed,$startExpression AS actual_start
FROM (VALUES
    (N'active',51,90061,DATEADD(minute,-2,@collection_time),DATEADD(day,-100,@collection_time),
        N'00 00:01:30.061',DATEADD(minute,-2,@collection_time)),
    (N'idle',NULL,NULL,NULL,DATEADD(second,-2,DATEADD(day,-100,@collection_time)),
        N'100 00:00:02.000',DATEADD(second,-2,DATEADD(day,-100,@collection_time))),
    (N'login_fallback',NULL,NULL,NULL,NULL,N'200 00:00:00.000',DATEADD(day,-200,@collection_time)),
    (N'future_idle',NULL,NULL,NULL,DATEADD(second,1,@collection_time),
        N'00 00:00:00.000',DATEADD(second,1,@collection_time))
) v(case_name,session_id,total_elapsed_time,request_start,last_request_end_time,expected_elapsed,expected_start)
CROSS APPLY (SELECT v.session_id,v.total_elapsed_time,v.request_start AS start_time) r
CROSS APPLY (SELECT v.last_request_end_time,DATEADD(day,-200,@collection_time) AS login_time) s
CROSS APPLY (SELECT $elapsedExpression AS time_ms) elapsed;
"@
    $timingRows = Invoke-Query $monitor $timingSql
    foreach ($row in $timingRows.Rows) {
        Assert-Condition ($row.actual_elapsed -ceq $row.expected_elapsed -and $row.actual_start -eq $row.expected_start) "Timing values must be exact for $($row.case_name)."
    }
    Write-Host 'PASS: active/idle timing, login fallback, future-idle clamping, and day counts above 99.'

    $blockingMatch = [regex]::Match($source,'(?s)\tIF @find_block_leaders = 1\r?\n\tBEGIN.*?(?=\r?\n\tIF @show_sleeping_spids)')
    Assert-Condition $blockingMatch.Success 'The production blocking collector must be located.'
    $chainSource = @'
FROM (
    SELECT a.n*10+b.n+2 AS session_id,a.n*10+b.n+1 AS blocking_session_id
    FROM (VALUES(0),(1),(2),(3),(4),(5),(6),(7),(8),(9)) a(n)
    CROSS JOIN (VALUES(0),(1),(2),(3),(4),(5),(6),(7),(8),(9)) b(n)
    WHERE a.n*10+b.n<99
) requests WHERE blocking_session_id > 0 AND session_id <> blocking_session_id
'@
    $chainSql = $blockingMatch.Value.Replace(
        'FROM sys.dm_exec_requests WHERE blocking_session_id > 0 AND session_id <> blocking_session_id',$chainSource).Replace(
        'CREATE TABLE #WhoIsActive_BlockingEdges','DECLARE @expanded_pairs bigint=0; CREATE TABLE #WhoIsActive_BlockingEdges').Replace(
        'INSERT INTO #WhoIsActive_BlockingNext','SET @expanded_pairs += (SELECT COUNT_BIG(*) FROM #WhoIsActive_BlockingFrontier); INSERT INTO #WhoIsActive_BlockingNext').Replace(
        "''blocked_session_count'':n.blocked_session_count","''blocked_session_count'':n.blocked_session_count,''expanded_pairs'':@expanded_pairs")
    $chainRows = Invoke-Query $monitor ("DECLARE @find_block_leaders bit=1,@blocking_counts nvarchar(max)=N'[]'; " + $chainSql + '; SELECT @blocking_counts AS counts;')
    $chainCounts = @(ConvertFrom-Json -InputObject $chainRows.Rows[0].counts)
    Assert-Condition ($chainCounts.Count -eq 99 -and @($chainCounts | Where-Object blocking_session_id -eq 1)[0].blocked_session_count -eq 99) 'The full 100-session chain must have correct transitive counts.'
    Assert-Condition (@($chainCounts | Where-Object expanded_pairs -ne 4950).Count -eq 0) 'Each distinct root/descendant pair must be expanded once, not the accumulated closure repeatedly.'
    $tempRows = Invoke-Query $monitor "SELECT OBJECT_ID('tempdb..#WhoIsActive_BlockingEdges') AS edges,OBJECT_ID('tempdb..#WhoIsActive_BlockingPairs') AS pairs,OBJECT_ID('tempdb..#WhoIsActive_BlockingFrontier') AS frontier,OBJECT_ID('tempdb..#WhoIsActive_BlockingNext') AS next_rows"
    Assert-Condition (@($tempRows.Rows[0].ItemArray | Where-Object { $_ -isnot [DBNull] }).Count -eq 0) 'Blocking work tables must not leak into the caller session.'
    try {
        foreach ($transactionCount in 0,1) {
            $begin = if ($transactionCount) { 'BEGIN TRAN; ' } else { '' }
            $scopeRows = Invoke-Query $monitor ("SET IMPLICIT_TRANSACTIONS OFF; $begin SET IMPLICIT_TRANSACTIONS ON; DECLARE @find_block_leaders bit=1,@blocking_counts nvarchar(max)=N'[]'; " + $chainSql + '; SELECT @@OPTIONS & 2 AS implicit_option,@@TRANCOUNT AS transaction_count;')
            Assert-Condition ($scopeRows.Rows[0].implicit_option -eq 2 -and $scopeRows.Rows[0].transaction_count -eq $transactionCount) 'Blocking collection must preserve caller SET options and transaction count.'
            Invoke-Statement $monitor 'IF @@TRANCOUNT > 0 ROLLBACK; SET IMPLICIT_TRANSACTIONS OFF;'
        }
        $failureSql = $chainSql.Replace('SELECT @blocking_counts =',";THROW 50001,N''injected collector failure'',1; SELECT @blocking_counts =")
        $failureRows = Invoke-Query $monitor ("SET IMPLICIT_TRANSACTIONS ON; DECLARE @find_block_leaders bit=1,@blocking_counts nvarchar(max)=N'[]'; BEGIN TRY " + $failureSql + " END TRY BEGIN CATCH SELECT ERROR_NUMBER() AS error_number,@@OPTIONS & 2 AS implicit_option,@@TRANCOUNT AS transaction_count,OBJECT_ID('tempdb..#WhoIsActive_BlockingEdges') AS edges,OBJECT_ID('tempdb..#WhoIsActive_BlockingPairs') AS pairs,OBJECT_ID('tempdb..#WhoIsActive_BlockingFrontier') AS frontier,OBJECT_ID('tempdb..#WhoIsActive_BlockingNext') AS next_rows; END CATCH;")
        Assert-Condition ($failureRows.Rows.Count -eq 1 -and $failureRows.Rows[0].error_number -eq 50001 -and $failureRows.Rows[0].implicit_option -eq 2 -and $failureRows.Rows[0].transaction_count -eq 0) "A collector error must preserve the caller SET option without starting a transaction (rows=$($failureRows.Rows.Count), error=$($failureRows.Rows[0].error_number), options=$($failureRows.Rows[0].implicit_option), transactions=$($failureRows.Rows[0].transaction_count))."
        foreach ($name in 'edges','pairs','frontier','next_rows') {
            Assert-Condition ($failureRows.Rows[0][$name] -is [DBNull]) 'Blocking work tables must also be scoped away after an error.'
        }
    }
    finally {
        try { Invoke-Statement $monitor 'IF @@TRANCOUNT > 0 ROLLBACK; SET IMPLICIT_TRANSACTIONS OFF;' }
        catch { $cleanupFailures.Add("Blocking collector fixture cleanup failed: $_") }
    }
    Write-Host 'PASS: frontier-only traversal of a 100-session chain and automatic work-table cleanup.'

    $emptyBody = $body.Replace('FROM sys.dm_tran_locks l','FROM sys.dm_tran_locks l WHERE 1=0')
    $rows = Invoke-Query $monitor ("DECLARE @show_sleeping_spids tinyint=2,@get_transaction_info bit=0,@get_locks bit=1; " + $emptyBody)
    Assert-Condition ($rows.Select("session_id = $blockerId").Count -eq 1) 'Empty-lock fixture must include the idle test actor.'
    foreach ($row in $rows.Rows) {
        Assert-Condition ($row.locks -ceq '{"databases":[]}') 'An empty lock source must produce an empty databases array.'
    }
    Write-Host 'PASS: production projection with no visible locks.'

    $a,$b,$c,$d,$e,$f = Get-FixtureSessionIds -Excluded @($monitorId,$blockerId,$waiterId)
    $edgeSource = @"
FROM (VALUES
    ($a,$blockerId),($b,$a),($c,$blockerId),($c,$blockerId),
    ($blockerId,$b),($d,$waiterId),($e,$e),($f,-5)
) requests(session_id,blocking_session_id)
WHERE blocking_session_id > 0 AND session_id <> blocking_session_id
"@
    $blockingBody = $body.Replace('@find_block_leaders bit=0','@find_block_leaders bit=1').Replace(
        'FROM sys.dm_exec_requests WHERE blocking_session_id > 0 AND session_id <> blocking_session_id',$edgeSource)
    $rows = Invoke-Query $monitor ("DECLARE @show_sleeping_spids tinyint=2,@get_transaction_info bit=0,@get_locks bit=0; " + $blockingBody)
    Assert-Condition ($rows.Select("session_id = $blockerId")[0].blocked_session_count -eq 3) 'Block leaders must count distinct direct and indirect descendants without counting themselves in a cycle.'
    Assert-Condition ($rows.Select("session_id = $waiterId")[0].blocked_session_count -eq 1) 'Separate blocking chains must stay separate.'
    Write-Host 'PASS: transitive blocking counts, branches, duplicates, cycles, and independent chains.'

    $rows = Invoke-Query $monitor 'EXEC dbo.sp_whoisactive @show_sleeping_spids = 2, @get_additional_info = 1'
    $idle = $rows.Select("session_id = $blockerId")[0]
    $info = ConvertFrom-Json -InputObject $idle.additional_info -ErrorAction Stop
    $settings = (Invoke-Query $blocker 'SELECT text_size,language,date_format,date_first,transaction_isolation_level,lock_timeout FROM sys.dm_exec_sessions WHERE session_id=@@SPID').Rows[0]
    foreach ($name in 'text_size','language','date_format','date_first','transaction_isolation_level','lock_timeout') {
        Assert-Condition ($info.$name -eq $settings.$name) "Additional info must match the session setting: $name"
    }
    Assert-Condition ($null -eq $info.command_type) 'Idle sessions must not inherit a request command.'
    Assert-Condition ($null -eq $info.PSObject.Properties['row_count']) 'Additional info must not expose execution row counts.'
    $escapedBody = $body.Replace('@get_additional_info bit=0','@get_additional_info bit=1').Replace(
        "''language'':s.language","''language'':NCHAR(34)+NCHAR(92)+NCHAR(10)+NCHAR(381)")
    $rows = Invoke-Query $monitor ("DECLARE @show_sleeping_spids tinyint=2,@get_transaction_info bit=0,@get_locks bit=0; " + $escapedBody)
    $info = ConvertFrom-Json -InputObject $rows.Select("session_id = $blockerId")[0].additional_info -ErrorAction Stop
    Assert-Condition ($info.language -ceq ([string][char]34+[char]92+[char]10+[char]381)) 'Additional info must escape quotes, backslashes, control characters, and Unicode.'
    Write-Host 'PASS: front-end session settings, idle command, and JSON escaping.'

    $transactionCte = [regex]::Match($source,"(?s)IF @get_transaction_info = 1\s+SET @ctes = N'(?<ctes>(?:''|[^'])*)'")
    Assert-Condition $transactionCte.Success 'The production transaction CTE must be located for the transaction fixture.'
    foreach ($requestTransactionId in @(0,200)) {
        $fakeTransactions = $transactionCte.Groups['ctes'].Value.Replace(
        'FROM sys.dm_exec_requests',"FROM (SELECT $blockerId AS session_id,CONVERT(bigint,$requestTransactionId) AS transaction_id) requests").Replace(
        'FROM sys.dm_tran_session_transactions',"FROM (SELECT $blockerId AS session_id,CONVERT(bigint,100) AS transaction_id) sessions").Replace(
        'INNER JOIN sys.dm_tran_active_transactions a',@'
INNER JOIN (VALUES
    (CONVERT(bigint,100),DATEADD(minute,-2,@collection_time),N''user_transaction'',1),
    (CONVERT(bigint,200),DATEADD(minute,-1,@collection_time),N''implicit_transaction'',1)
) a(transaction_id,transaction_begin_time,name,transaction_type)
'@)
        $transactionBody = $body.Replace($transactionCte.Groups['ctes'].Value,$fakeTransactions)
        $rows = Invoke-Query $monitor ("DECLARE @show_sleeping_spids tinyint=2,@get_transaction_info bit=1,@get_locks bit=0; " + $transactionBody)
        $idle = @($rows.Select("session_id = $blockerId"))
        Assert-Condition ($idle.Count -eq 1) 'The transaction fixture must include its idle actor exactly once.'
        $idle = $idle[0]
        Assert-Condition ($idle.tran_start_time -eq $idle.collection_time.AddMinutes(-2)) 'Transaction start must describe the oldest mapped transaction, not a different request transaction.'
        $expectedImplicit = if ($requestTransactionId -eq 200) { 'ON' } else { 'OFF' }
        Assert-Condition ($idle.implicit_tran -eq $expectedImplicit) 'Implicit transaction detection must include all mapped transactions and exclude unmapped transactions.'
    }
    Write-Host 'PASS: oldest transaction start time with multiple mapped transactions.'

    # Keep a real transaction idle while the separate monitor connection observes it.
    Invoke-Statement $blocker "BEGIN TRAN; DECLARE @touch int; SELECT TOP(1) @touch = 1 FROM $fixture;"
    # A zero-row capability probe tests the branch, not lower-privileged authentication.
    $noConnectionsBody = $body.Replace('FROM sys.dm_exec_connections WHERE session_id = @@SPID',
        'FROM sys.dm_exec_connections WHERE 1=0')
    foreach ($sleepingMode in @(1,2)) {
        $rows = Invoke-Query $monitor ("DECLARE @show_sleeping_spids tinyint=$sleepingMode,@get_transaction_info bit=1,@get_locks bit=1; " + $noConnectionsBody)
        $idle = @($rows.Select("session_id = $blockerId"))
        Assert-Condition ($idle.Count -eq 1 -and $idle[0].sql_text -is [DBNull] -and $idle[0].tran_start_time -is [datetime]) 'Unavailable connection metadata must preserve the idle transaction and optional diagnostics with NULL SQL text.'
        $null = Assert-LockJson $idle[0]
    }
    Write-Host 'PASS: idle diagnostics without connection metadata (simulated capability, not a permission test).'

    $rows = Invoke-Query $monitor 'EXEC dbo.sp_whoisactive'
    $idle = @($rows.Select("session_id = $blockerId"))
    Assert-Condition ($idle.Count -eq 1) 'Default output must include an idle session with an open transaction.'
    Assert-Condition ($idle[0].status -eq 'sleeping' -and $idle[0].open_tran_count -gt 0) 'Idle transaction must have sleeping status and a positive transaction count.'
    Assert-Condition ($idle[0].sql_text -is [string] -and $idle[0].sql_text.Contains($fixtureName)) 'Idle transaction must show its last batch.'
    Assert-Condition ($idle[0].request_id -is [DBNull]) 'Idle session must not inherit a request identifier.'
    Assert-Condition ($idle[0].tran_start_time -is [DBNull] -and $idle[0].locks -is [DBNull]) 'Optional diagnostics must be NULL when disabled.'
    $rows = Invoke-Query $monitor 'EXEC dbo.sp_whoisactive @show_sleeping_spids = 0'
    Assert-Condition ($rows.Select("session_id = $blockerId").Count -eq 0) 'Active-only mode must exclude idle transactions.'
    $rows = Invoke-Query $monitor 'EXEC dbo.sp_whoisactive @show_sleeping_spids = 0, @get_transaction_info = 1, @get_locks = 1'
    Assert-Condition ($rows.Select("session_id = $blockerId").Count -eq 0) 'Active-only diagnostics must work without the connection-metadata join.'
    Write-Host 'PASS: idle transaction visibility, last SQL text, and active-only mode.'

    $rows = Invoke-Query $monitor 'EXEC dbo.sp_whoisactive @get_transaction_info = 1'
    $idle = @($rows.Select("session_id = $blockerId"))
    Assert-Condition ($idle.Count -eq 1 -and $idle[0].tran_start_time -is [datetime] -and $idle[0].locks -is [DBNull]) 'Transaction-only mode must work without lock collection.'
    Assert-Condition ($idle[0].implicit_tran -eq 'OFF') 'An explicit user transaction must report implicit_tran OFF.'
    $rows = Invoke-Query $monitor 'EXEC dbo.sp_whoisactive @get_locks = 1'
    $idle = @($rows.Select("session_id = $blockerId"))
    Assert-Condition ($idle.Count -eq 1 -and $idle[0].tran_start_time -is [DBNull]) 'Lock-only mode must work without transaction collection.'
    $null = Assert-LockJson $idle[0]
    Write-Host 'PASS: independent optional diagnostic modes.'

    $rows = Invoke-Query $monitor 'EXEC dbo.sp_whoisactive @get_transaction_info = 1, @get_locks = 1'
    $idle = @($rows.Select("session_id = $blockerId"))
    Assert-Condition ($idle.Count -eq 1) 'Diagnostic joins must not duplicate the idle session.'
    Assert-Condition ($idle[0].tran_start_time -is [datetime]) 'Transaction start must be available.'
    foreach ($row in $rows.Rows) { $null = Assert-LockJson $row }
    Write-Host 'PASS: transaction start and lock details.'
    Invoke-Statement $blocker 'ROLLBACK'

    try {
        Invoke-Statement $blocker "SET IMPLICIT_TRANSACTIONS ON; DECLARE @touch int; SELECT TOP(1) @touch = 1 FROM $fixture;"
        $rows = Invoke-Query $monitor 'EXEC dbo.sp_whoisactive @get_transaction_info = 1'
        $idle = @($rows.Select("session_id = $blockerId"))
        Assert-Condition ($idle.Count -eq 1 -and $idle[0].implicit_tran -eq 'ON') 'A real implicit transaction must report implicit_tran ON.'
    }
    finally {
        Clear-ImplicitTransaction -Connection $blocker -CleanupFailures $cleanupFailures
    }
    Write-Host 'PASS: explicit and implicit transaction identification.'

    $rows = Invoke-Query $monitor 'EXEC dbo.sp_whoisactive'
    Assert-Condition ($rows.Select("session_id = $blockerId").Count -eq 0) 'Idle session must disappear after rollback.'
    Write-Host 'PASS: transaction cleanup removes the idle session.'

    Invoke-Statement $blocker "BEGIN TRAN; UPDATE $fixture SET test_value = test_value + 1 WHERE id = 1;"
    $waitCommand = $waiter.CreateCommand()
    # Schema modification conflicts with the writer's table lock under snapshot isolation.
    # The supplementary Unicode marker also checks byte-based statement offsets.
    $waitCommand.CommandText = "/* WhoIsActiveOffsetMarker $([char]::ConvertFromUtf32(0x1F600)) */ SELECT 1; ALTER TABLE $fixture ADD blocked_column int NULL; SELECT 987 AS WhoIsActiveTrailingSentinel;"
    $waitCommand.CommandTimeout = 90
    $job = Start-ThreadJob -ArgumentList $waitCommand -ScriptBlock {
        param($Command)
        $ErrorActionPreference = 'Stop'
        $null = $Command.ExecuteNonQuery()
    }

    $blocked = $false
    $pollTimer = [System.Diagnostics.Stopwatch]::StartNew()
    while ($pollTimer.Elapsed.TotalSeconds -lt 30) {
        Start-Sleep -Milliseconds 250
        $rows = Invoke-Query $monitor 'EXEC dbo.sp_whoisactive @get_transaction_info = 1, @get_locks = 1, @find_block_leaders = 1, @get_additional_info = 1'
        $waiting = @($rows.Select("session_id = $waiterId"))
        if ($waiting.Count -eq 1 -and $waiting[0].blocking_session_id -eq $blockerId) {
            $blocked = $true
            break
        }
        if ($job.State -in @('Completed','Failed','Stopped')) { break }
    }
    if (-not $blocked) {
        Write-Host "Waiter job state: $($job.State)"
        Write-Host ($rows.Select("session_id = $blockerId OR session_id = $waiterId") |
            Format-List session_id,status,blocking_session_id,open_tran_count,wait_info,locks | Out-String)
        if ($job.State -in @('Completed','Failed','Stopped')) {
            $null = Receive-Job -Job $job -ErrorAction Stop
        }
        throw 'Fixture schema modification must expose the expected blocking session.'
    }
    Assert-Condition ($rows.Select("session_id = $blockerId").Count -eq 1) 'Sleeping blocker must remain visible alongside the blocked request.'
    Assert-Condition ($rows.Select('blocking_session_id = 0').Count -eq 0) 'Under real blocking, unblocked rows must still have blocking_session_id NULL, not 0.'
    $leader = $rows.Select("session_id = $blockerId")[0]
    foreach ($arguments in @('@show_sleeping_spids = 0','@show_sleeping_spids = 0, @get_transaction_info = 1, @get_locks = 1, @find_block_leaders = 1, @get_additional_info = 1')) {
        $activeRows = Invoke-Query $monitor "EXEC dbo.sp_whoisactive $arguments"
        Assert-Condition ($activeRows.Select("session_id = $waiterId").Count -eq 1) 'Active-only mode must include the blocked request exactly once.'
        Assert-Condition ($activeRows.Select("session_id = $blockerId").Count -eq 0) 'Active-only mode must exclude the sleeping blocker.'
    }
    Assert-Condition ($leader.blocked_session_count -ge 1) 'The real sleeping blocker must count its blocked waiter.'
    $waitingInfo = ConvertFrom-Json -InputObject $waiting[0].additional_info -ErrorAction Stop
    Assert-Condition ($waitingInfo.command_type -eq 'ALTER TABLE') 'Additional info must identify the blocked request command.'
    $leaderLocks = Assert-LockJson $leader
    $fixtureObjects = @($leaderLocks.databases | ForEach-Object { $_.objects } | Where-Object object_id -eq $fixtureId)
    Assert-Condition ($fixtureObjects.Count -eq 1) 'Sleeping blocker JSON must identify the fixture object.'
    Assert-Condition ($waiting[0].request_id -isnot [DBNull]) 'Active blocked request must retain its request identifier.'
    Assert-Condition ($waiting[0].sql_text -is [string] -and $waiting[0].sql_text.Contains($fixtureName)) 'Blocked SQL text must identify the fixture.'
    $offsetRows = Invoke-Query $monitor "SELECT statement_start_offset,statement_end_offset,label,dist_statement_id FROM sys.dm_exec_requests WHERE session_id = $waiterId"
    Assert-Condition ($offsetRows.Rows.Count -eq 1) 'The blocked test request must remain visible for offset validation.'
    $offset = $offsetRows.Rows[0]
    foreach ($name in 'label','dist_statement_id') {
        $nativeMatches = if ($offset.$name -is [DBNull]) { $waiting[0].$name -is [DBNull] }
            else { $waiting[0].$name -ceq $offset.$name }
        Assert-Condition $nativeMatches "Native identifier must match the blocked request metadata: $name"
    }
    if ($offset.statement_start_offset -isnot [DBNull] -and $offset.statement_start_offset -ge 0 -and $offset.statement_end_offset -isnot [DBNull]) {
        Assert-Condition ($waiting[0].sql_text.TrimStart().StartsWith('ALTER TABLE ') -and -not $waiting[0].sql_text.Contains('WhoIsActiveOffsetMarker') -and -not $waiting[0].sql_text.Contains('WhoIsActiveTrailingSentinel')) 'Statement slicing must select only ALTER TABLE, excluding preceding and trailing statements.'
    }
    $rawLocks = Invoke-Query $monitor "SELECT COUNT_BIG(*) AS lock_count FROM sys.dm_tran_locks WHERE request_session_id = $waiterId"
    $null = Assert-LockJson $waiting[0] -ExpectedCount $rawLocks.Rows[0].lock_count
    Write-Host 'PASS: real blocking, sleeping blocker, active request IDs, and source lock count.'

    Invoke-Statement $blocker 'ROLLBACK'
    $null = Wait-Job -Job $job -Timeout 30
    if ($job.State -eq 'Failed') { $null = Receive-Job -Job $job -ErrorAction Stop }
    Assert-Condition ($job.State -eq 'Completed') 'Blocked request must complete after blocker rollback.'
    $null = Receive-Job -Job $job -ErrorAction Stop
    $column = Invoke-Query $monitor "SELECT COUNT(*) AS column_count FROM sys.columns WHERE object_id = OBJECT_ID('dbo.$fixtureName') AND name = 'blocked_column'"
    Assert-Condition ($column.Rows[0].column_count -eq 1) 'The previously blocked schema change must finish successfully.'
    Write-Host 'PASS: waiter completes after releasing the blocker.'
}
catch {
    # Cleanup must not replace the error that originally failed the test.
    $failure = $_
}
finally {
    try {
        # A failed CREATE acknowledgement is not proof that this run owns an object.
        if ($createAttempted -and -not $fixtureCreated) {
            $cleanupFailures.Add("CREATE outcome unconfirmed; inspect possible orphaned fixture $fixture before removing anything manually.")
        }
        # Release the holder, then stop the waiter before reusing its connection.
        if ($connections.Count -ge 2 -and $connections[1].State -eq 'Open') {
            try { Invoke-Statement $connections[1] 'IF @@TRANCOUNT > 0 ROLLBACK' }
            catch { $cleanupFailures.Add("Blocker rollback failed: $_") }
        }
        if ($job -and $job.State -notin @('Completed','Failed','Stopped')) {
            try { $waitCommand.Cancel() }
            catch { $cleanupFailures.Add("Waiter cancellation failed: $_") }
            try { $null = Wait-Job -Job $job -Timeout 100 }
            catch { $cleanupFailures.Add("Waiter job cleanup failed: $_") }
        }
        $waiterBusy = $job -and $job.State -notin @('Completed','Failed','Stopped')
        for ($index = $connections.Count - 1; $index -ge 1; $index--) {
            $connection = $connections[$index]
            if ($connection.State -eq 'Open' -and -not ($index -eq 2 -and $waiterBusy)) {
                try { Invoke-Statement $connection 'IF @@TRANCOUNT > 0 ROLLBACK' }
                catch { $cleanupFailures.Add("Actor rollback failed: $_") }
            }
            try { $connection.Dispose() }
            catch { $cleanupFailures.Add("Actor disconnect failed: $_") }
        }
        if ($waiterBusy) {
            try { $null = Wait-Job -Job $job -Timeout 10 }
            catch { $cleanupFailures.Add("Waiter job cleanup failed: $_") }
            $waiterBusy = $job.State -notin @('Completed','Failed','Stopped')
        }
        if ($waiterBusy) {
            $cleanupFailures.Add("Waiter did not stop; possible orphaned fixture $fixture.")
        }
        else {
            if ($job) {
                try { Remove-Job -Job $job -Force }
                catch { $cleanupFailures.Add("Waiter job cleanup failed: $_") }
            }
            if ($waitCommand) {
                try { $waitCommand.Dispose() }
                catch { $cleanupFailures.Add("Waiter command disposal failed: $_") }
            }
        }
        if ($fixtureCreated) {
            try {
                Assert-Condition (-not $waiterBusy -and $connections[0].State -eq 'Open') 'Monitor must be usable and waiter stopped before removing the fixture.'
                Invoke-Statement $connections[0] "DROP TABLE $fixture"
                $remaining = Invoke-Query $connections[0] "SELECT OBJECT_ID('dbo.$fixtureName') AS object_id"
                Assert-Condition ($remaining.Rows[0].object_id -is [DBNull]) 'The test fixture must be removed.'
                Write-Host 'Removed the test fixture.'
            }
            catch { $cleanupFailures.Add("Possible orphaned fixture ${fixture}: $_") }
        }
    }
    catch {
        $cleanupFailures.Add("Cleanup failed; possible orphaned fixture ${fixture}: $_")
    }
    finally {
        foreach ($connection in $connections) {
            try { $connection.Dispose() }
            catch { $cleanupFailures.Add("Connection disposal failed: $_") }
        }
    }
}

foreach ($cleanupFailure in $cleanupFailures) { Write-Warning $cleanupFailure -WarningAction Continue }
if ($failure) { throw $failure }
if ($cleanupFailures.Count -gt 0) { throw ($cleanupFailures -join [Environment]::NewLine) }
Write-Host 'All Fabric diagnostics checks passed.'
