/****** Object:  StoredProcedure [dbo].[sp_whowasactive]    Version: 2.2.0 (2026-12-11) ******/
SET ANSI_NULLS ON
GO

SET QUOTED_IDENTIFIER ON
GO
/*********************************************************************************************
Fabric sp_whowasactive by Bob Duffy. bob@prodata.ie

Version: 2.2.0 (2026-12-11)
Releases and upgrade notes: https://github.com/ProdataSQL/FabricWhoIsActive/releases

Companion to sp_whoisactive: shows statements that have finished, from this warehouse's
QueryInsights history (queryinsights.exec_requests_history). History can lag by up to
15 minutes and does not include statements that are still running; use sp_whoisactive
for those.
*********************************************************************************************/
CREATE OR ALTER PROCEDURE [dbo].[sp_whowasactive]
	@minutes int = 60,
	@start_time datetime2(6) = NULL,
	@end_time datetime2(6) = NULL,
	@at_time datetime2(6) = NULL,
	@filter nvarchar(4000) = N'',
	@filter_type varchar(20) = 'session',
	@not_filter nvarchar(4000) = N'',
	@not_filter_type varchar(20) = 'session',
	@min_duration_ms bigint = 0,
	@status varchar(20) = '',
	@show_system_spids bit = 0,
	@show_procedural bit = 0,
	@group_by_query bit = 0,
	@get_resource_info bit = 1,
	@get_outer_command bit = 0,
	@get_session_info bit = 0,
	@whoisactive_log varchar(4000) = '',
	@sort_order varchar(500) = '',
	@top int = 1000,
	@destination_table varchar(4000) = '',
	@return_schema bit = 0,
	@schema varchar(max) = NULL OUTPUT,
	@help bit = 0
AS
BEGIN
	SET NOCOUNT ON;

	/* Fabric charges each call in proportion to this procedure's statements and text, whether
	   they run or not, so checks are one expression and the query is built as one text. */
	DECLARE @error nvarchar(400) = CASE
			WHEN @show_system_spids IS NULL OR @show_procedural IS NULL OR @group_by_query IS NULL
				OR @get_resource_info IS NULL OR @get_outer_command IS NULL OR @get_session_info IS NULL
				OR @return_schema IS NULL OR @help IS NULL
				THEN N'Flags cannot be NULL.'
			WHEN @filter IS NULL OR @not_filter IS NULL OR @sort_order IS NULL OR @destination_table IS NULL
				OR @whoisactive_log IS NULL OR @status IS NULL
				THEN N'Text parameters cannot be NULL; use an empty string.'
			WHEN @at_time IS NOT NULL AND (@start_time IS NOT NULL OR @end_time IS NOT NULL)
				THEN N'Use @at_time, or @start_time and @end_time, not both.'
			WHEN @at_time IS NULL AND @start_time IS NULL AND (@minutes IS NULL OR @minutes <= 0 OR @minutes > 43200)
				THEN N'@minutes must be between 1 and 43200 (30 days, the QueryInsights retention).'
			WHEN @start_time > COALESCE(@end_time,GETDATE())
				THEN N'@start_time must be before @end_time.'
			WHEN @min_duration_ms IS NULL OR @min_duration_ms < 0
				THEN N'@min_duration_ms must be 0 or more.'
			WHEN @top IS NULL OR @top < 1
				THEN N'@top must be 1 or more.'
			WHEN LOWER(@status) NOT IN ('','succeeded','failed','canceled','logged')
				THEN N'@status must be empty, Succeeded, Failed, Canceled, or Logged.'
			WHEN LOWER(@status) = 'logged' AND (@whoisactive_log = '' OR @group_by_query = 1)
				THEN N'@status = Logged needs @whoisactive_log and cannot be used with @group_by_query.'
			WHEN @filter_type IS NULL OR LOWER(@filter_type) NOT IN ('session','program','database','login','label','query_hash','statement_id','command')
				OR @not_filter_type IS NULL OR LOWER(@not_filter_type) NOT IN ('session','program','database','login','label','query_hash','statement_id','command')
				THEN N'@filter_type and @not_filter_type must be session, program, database, login, label, query_hash, statement_id, or command.'
			WHEN (LOWER(@filter_type) = 'session' AND @filter <> N'' AND TRY_CONVERT(int,@filter) IS NULL)
				OR (LOWER(@not_filter_type) = 'session' AND @not_filter <> N'' AND TRY_CONVERT(int,@not_filter) IS NULL)
				THEN N'A session filter must be a session ID.'
			WHEN (LOWER(@filter_type) = 'statement_id' AND @filter <> N'' AND TRY_CONVERT(uniqueidentifier,@filter) IS NULL)
				OR (LOWER(@not_filter_type) = 'statement_id' AND @not_filter <> N'' AND TRY_CONVERT(uniqueidentifier,@not_filter) IS NULL)
				THEN N'A statement_id filter must be a distributed statement ID (GUID).'
			WHEN @group_by_query = 1 AND (@destination_table <> '' OR @return_schema = 1)
				THEN N'@destination_table and @return_schema log statements; they cannot be used with @group_by_query.'
		END,
		@sql nvarchar(max),
		@order_by nvarchar(max),
		@destination nvarchar(max),
		@log nvarchar(max),
		@history_complete_until datetime2(6)

	IF @help = 1
	BEGIN
		SELECT JSON_VALUE(p.[value],'$[0]') AS parameter, JSON_VALUE(p.[value],'$[1]') AS data_type,
			JSON_VALUE(p.[value],'$[2]') AS default_value, JSON_VALUE(p.[value],'$[3]') AS description
		FROM OPENJSON(N'[["@minutes","int","60","Look back this many minutes from @end_time (1 to 43200)."],
["@start_time","datetime2","NULL","Window start, in UTC like all times here; overrides @minutes."],
["@end_time","datetime2","NULL (now)","Window end (UTC)."],
["@at_time","datetime2","NULL","Only statements running at this moment (UTC)."],
["@filter","nvarchar(4000)","''''","Show only matching rows: a session ID (0 = all), a statement ID, or text with % and _ wildcards, case-insensitive."],
["@filter_type","varchar(20)","''session''","session, program, database, login, label, query_hash, statement_id, or command."],
["@not_filter","nvarchar(4000)","''''","Hide matching rows; same rules as @filter."],
["@not_filter_type","varchar(20)","''session''","As @filter_type."],
["@min_duration_ms","bigint","0","Hide statements shorter than this."],
["@status","varchar(20)","''''","Succeeded, Failed, Canceled, or Logged (only in @whoisactive_log). Empty = all."],
["@show_system_spids","bit","0","1 = include QueryInsights and client housekeeping (sp_set_session_context)."],
["@show_procedural","bit","0","1 = include assignments, IF, TRY/CATCH, SET and PRINT statements that took under 1 second."],
["@group_by_query","bit","0","1 = one row per query_hash with run counts and totals; statements without a query_hash are left out."],
["@get_resource_info","bit","1","1 = fill CPU, data scanned, row_count and result_cache_hit."],
["@get_outer_command","bit","0","1 = fill sql_command with the procedure call (with parameters) that ran the statement."],
["@get_session_info","bit","0","1 = fill session_start_time and additional_info (session settings, JSON); NULL while the session is still connected."],
["@whoisactive_log","varchar(4000)","''''","sp_whoisactive log table: adds blocking and waits captured live, and statements it logged that are not in history yet (status Logged)."],
["@sort_order","varchar(500)","''''","Output columns with ASC or DESC. Empty = newest first ([total_ms] DESC with @group_by_query)."],
["@top","int","1000","Maximum rows."],
["@destination_table","varchar(4000)","''''","Insert the rows into this table instead of returning them."],
["@return_schema","bit","0","1 = return CREATE TABLE for @destination_table in @schema; collect nothing."],
["@schema","varchar(max) OUTPUT","NULL","Receives the CREATE TABLE statement."],
["@help","bit","0","1 = show this help."]]') p
		ORDER BY CONVERT(int,p.[key])

		SELECT JSON_VALUE(c.[value],'$[0]') AS column_name, JSON_VALUE(c.[value],'$[1]') AS description
		FROM OPENJSON(N'[["dd hh:mm:ss.mss","Duration of the statement; for Logged rows, from the request start to the last snapshot."],["session_id","Session ID."],
["sql_text","Statement text."],["login_name","Login."],["status","Succeeded, Failed, Canceled, or Logged: seen by sp_whoisactive, not in history yet (@whoisactive_log)."],
["error_code","Error number when the statement failed."],["start_time","Start time."],["end_time","End time; NULL for Logged rows."],
["queued_ms","Time between submission and start."],["program_name","Client application."],["database_name","Database."],
["statement_type","Statement type, e.g. SELECT, INSERT, EXECUTE PROC."],["CPU","Allocated CPU ms (@get_resource_info)."],
["data_scanned_remote_storage_mb","Data read from remote storage (@get_resource_info)."],
["data_scanned_memory_mb","Data read from memory cache (@get_resource_info)."],["data_scanned_disk_mb","Data read from disk cache (@get_resource_info)."],
["row_count","Rows returned or affected (@get_resource_info)."],["result_cache_hit","Result-set cache use (@get_resource_info)."],
["is_distributed","1 = ran in the distributed engine."],["label","Query label."],["query_hash","Query hash."],
["dist_statement_id","Distributed statement ID; matches sp_whoisactive."],["root_batch_id","Groups statements from one batch or procedure call."],
["sql_command","Procedure call that ran the statement (@get_outer_command)."],["session_start_time","Session start (@get_session_info); NULL while the session is still connected."],
["additional_info","Session settings JSON (@get_session_info)."],["blocking_session_ids","Blockers seen live (@whoisactive_log); below 0 are special codes, e.g. -4 latch owner unknown."],
["wait_info","Last wait seen live (@whoisactive_log)."],["blocked_session_count","Most sessions it blocked (@whoisactive_log)."],
["logged_snapshots","sp_whoisactive snapshots of the statement (@whoisactive_log)."],
["history_complete_until","Latest end_time in history; later statements may not be ingested yet. NULL for windows that ended over an hour ago."]]') c
		ORDER BY CONVERT(int,c.[key])
		RETURN
	END

	IF @error IS NOT NULL
		THROW 50000, @error, 1;

	--Window: statements that overlap it; @at_time is a window of one instant. Status is
	--matched exactly, as QueryInsights stores it, because Fabric compares text case-sensitively.
	SELECT @end_time = COALESCE(@at_time,@end_time,CONVERT(datetime2(6),GETDATE())),
		@start_time = COALESCE(@at_time,@start_time,DATEADD(minute,-@minutes,COALESCE(@end_time,CONVERT(datetime2(6),GETDATE())))),
		@status = CASE LOWER(@status) WHEN 'succeeded' THEN 'Succeeded' WHEN 'failed' THEN 'Failed'
			WHEN 'canceled' THEN 'Canceled' WHEN 'logged' THEN 'Logged' ELSE '' END

	/* Rarely used set-up runs as text only when needed: sort parsing, and table names rebuilt
	   from their parts so they cannot inject SQL. */
	IF @sort_order <> '' OR @destination_table <> '' OR @whoisactive_log <> '' OR @return_schema = 1
		EXEC sys.sp_executesql N'
		IF @sort_order <> ''''
		BEGIN
			DECLARE @bad int, @items int, @distinct_items int, @has_tie bit
			SELECT @order_by = STRING_AGG(CONVERT(nvarchar(max),
					CASE WHEN c.[value] = N''dd hh:mm:ss.mss'' THEN N''h.total_elapsed_time_ms'' ELSE QUOTENAME(c.[value]) END
					+ N'' '' + d.direction), N'','') WITHIN GROUP (ORDER BY CONVERT(int,j.[key])),
				@bad = SUM(CASE WHEN c.[value] IS NULL THEN 1 ELSE 0 END),
				@items = COUNT(*), @distinct_items = COUNT(DISTINCT c.[value]),
				@has_tie = MAX(CASE WHEN c.[value] IN (N''dist_statement_id'',N''query_hash'') THEN 1 ELSE 0 END)
			FROM OPENJSON(N''["'' + REPLACE(STRING_ESCAPE(CONVERT(nvarchar(500),@sort_order),''json''),N'','',N''","'') + N''"]'') j
			CROSS APPLY (SELECT LTRIM(RTRIM(j.[value])) AS item) i
			CROSS APPLY (SELECT
				CASE WHEN UPPER(RIGHT(i.item,5)) = N'' DESC'' THEN N''DESC'' ELSE N''ASC'' END AS direction,
				LTRIM(RTRIM(CASE WHEN UPPER(RIGHT(i.item,5)) = N'' DESC'' THEN LEFT(i.item,LEN(i.item) - 5)
					WHEN UPPER(RIGHT(i.item,4)) = N'' ASC'' THEN LEFT(i.item,LEN(i.item) - 4)
					ELSE i.item END)) AS name) d
			CROSS APPLY (SELECT CASE WHEN LEFT(d.name,1) = N''['' AND RIGHT(d.name,1) = N'']''
				THEN SUBSTRING(d.name,2,LEN(d.name) - 2) ELSE d.name END AS name) n
			LEFT JOIN OPENJSON(CASE WHEN @group_by_query = 1
				THEN N''["query_hash","runs","failed_runs","canceled_runs","avg_ms","min_ms","max_ms","total_ms","CPU",
					"data_scanned_mb","row_count","first_start_time","last_start_time","last_status","last_login_name",
					"last_program_name","last_dist_statement_id","sql_text","history_complete_until"]''
				ELSE N''["dd hh:mm:ss.mss","session_id","sql_text","login_name","status","error_code","start_time",
					"end_time","queued_ms","program_name","database_name","statement_type","CPU",
					"data_scanned_remote_storage_mb","data_scanned_memory_mb","data_scanned_disk_mb","row_count",
					"result_cache_hit","is_distributed","label","query_hash","dist_statement_id","root_batch_id",
					"sql_command","session_start_time","additional_info","blocking_session_ids","wait_info",
					"blocked_session_count","logged_snapshots","history_complete_until"]'' END) c
				ON c.[value] COLLATE Latin1_General_100_CI_AS_KS_WS_SC_UTF8 = n.name COLLATE Latin1_General_100_CI_AS_KS_WS_SC_UTF8
			IF @bad > 0 OR @order_by IS NULL OR @distinct_items <> @items
				THROW 50000, ''@sort_order must list distinct output columns, each optionally followed by ASC or DESC, separated by commas.'', 1;
			SET @order_by = @order_by + CASE WHEN @has_tie = 1 THEN N''''
				WHEN @group_by_query = 1 THEN N'',[query_hash] ASC'' ELSE N'',[dist_statement_id] ASC'' END
		END
		IF @destination_table <> ''''
		BEGIN
			IF PARSENAME(@destination_table,4) IS NOT NULL OR PARSENAME(@destination_table,1) IS NULL
				THROW 50000, ''@destination_table must be a one-, two-, or three-part table name.'', 1;
			SET @destination = COALESCE(QUOTENAME(PARSENAME(@destination_table,3)) + N''.'',N'''')
				+ COALESCE(QUOTENAME(PARSENAME(@destination_table,2)),N'''')
				+ CASE WHEN PARSENAME(@destination_table,2) IS NOT NULL OR PARSENAME(@destination_table,3) IS NOT NULL THEN N''.'' ELSE N'''' END
				+ QUOTENAME(PARSENAME(@destination_table,1))
		END
		IF @whoisactive_log <> ''''
		BEGIN
			IF PARSENAME(@whoisactive_log,4) IS NOT NULL OR PARSENAME(@whoisactive_log,1) IS NULL
				THROW 50000, ''@whoisactive_log must be a one-, two-, or three-part table name.'', 1;
			SET @log = COALESCE(QUOTENAME(PARSENAME(@whoisactive_log,3)) + N''.'',N'''')
				+ COALESCE(QUOTENAME(PARSENAME(@whoisactive_log,2)),N'''')
				+ CASE WHEN PARSENAME(@whoisactive_log,2) IS NOT NULL OR PARSENAME(@whoisactive_log,3) IS NOT NULL THEN N''.'' ELSE N'''' END
				+ QUOTENAME(PARSENAME(@whoisactive_log,1))
		END
		IF @return_schema = 1
			SET @schema = ''CREATE TABLE '' + COALESCE(CONVERT(varchar(max),@destination),''<table_name>'') + '' (
	[dd hh:mm:ss.mss] varchar(30) NULL,
	[session_id] int NULL,
	[sql_text] varchar(max) NULL,
	[login_name] varchar(512) NULL,
	[status] varchar(30) NULL,
	[error_code] int NULL,
	[start_time] datetime2(6) NULL,
	[end_time] datetime2(6) NULL,
	[queued_ms] bigint NULL,
	[program_name] varchar(512) NULL,
	[database_name] varchar(512) NULL,
	[statement_type] varchar(100) NULL,
	[CPU] bigint NULL,
	[data_scanned_remote_storage_mb] decimal(18,3) NULL,
	[data_scanned_memory_mb] decimal(18,3) NULL,
	[data_scanned_disk_mb] decimal(18,3) NULL,
	[row_count] bigint NULL,
	[result_cache_hit] int NULL,
	[is_distributed] int NULL,
	[label] varchar(8000) NULL,
	[query_hash] varchar(100) NULL,
	[dist_statement_id] uniqueidentifier NULL,
	[root_batch_id] uniqueidentifier NULL,
	[sql_command] varchar(max) NULL,
	[session_start_time] datetime2(6) NULL,
	[additional_info] varchar(max) NULL,
	[blocking_session_ids] varchar(max) NULL,
	[wait_info] varchar(100) NULL,
	[blocked_session_count] int NULL,
	[logged_snapshots] int NULL,
	[history_complete_until] datetime2(6) NULL
)''',
			N'@sort_order varchar(500), @group_by_query bit, @destination_table varchar(4000), @whoisactive_log varchar(4000),
			@return_schema bit, @order_by nvarchar(max) OUTPUT, @destination nvarchar(max) OUTPUT, @log nvarchar(max) OUTPUT,
			@schema varchar(max) OUTPUT',
			@sort_order = @sort_order, @group_by_query = @group_by_query, @destination_table = @destination_table,
			@whoisactive_log = @whoisactive_log, @return_schema = @return_schema, @order_by = @order_by OUTPUT,
			@destination = @destination OUTPUT, @log = @log OUTPUT, @schema = @schema OUTPUT

	--@return_schema collects nothing.
	IF @return_schema = 1
		RETURN

	/* How far ingestion has got: statements that ended after this may not be in history yet.
	   It is a separate scan, so it is skipped for windows that ended over an hour ago. */
	IF @end_time >= DATEADD(hour,-1,GETDATE())
		SELECT @history_complete_until = MAX(end_time) FROM queryinsights.exec_requests_history
		WHERE start_time >= DATEADD(day,-1,GETDATE())

	/* Rows: statements that overlap the window. The start_time bound lets QueryInsights skip
	   old data; statements that started more than a day before the window are not included.
	   QueryInsights stores command text with each quote doubled, so it is undoubled here.
	   With @whoisactive_log, statements the log saw that history has not ingested yet are added
	   with status Logged; their quotes are doubled first so the same undoubling applies. Only this
	   warehouse's are added: the DMVs show every database on the endpoint, and another database's
	   statements never reach this QueryInsights. A snapshot is timed just before the DMVs are read,
	   so a statement can start after it; last_seen is kept at or after the start. */
	SET @sql = CONVERT(nvarchar(max),N'') + N'
	FROM ' + CASE WHEN @log IS NOT NULL AND @group_by_query = 0 THEN N'(
		SELECT distributed_statement_id, submit_time, start_time, end_time, end_time AS last_seen, is_distributed,
			statement_type, total_elapsed_time_ms, login_name, row_count, status, session_id, connection_id,
			program_name, batch_id, root_batch_id, query_hash, label, result_cache_hit, error_code,
			allocated_cpu_time_ms, data_scanned_remote_storage_mb, data_scanned_memory_mb, data_scanned_disk_mb,
			command, database_name, CAST(NULL AS varchar(max)) AS logged_sql_command
		FROM queryinsights.exec_requests_history
		WHERE start_time >= DATEADD(day,-1,@start_time)
		UNION ALL
		SELECT g.dist_statement_id, NULL, CONVERT(datetime2(6),g.start_time), NULL, CONVERT(datetime2(6),g.last_seen), NULL,
			NULL, DATEDIFF_BIG(millisecond,g.start_time,g.last_seen), g.login_name, NULL, ''Logged'', g.session_id, NULL,
			g.program_name, NULL, NULL, CONVERT(varchar(18),g.query_hash,1), g.label, NULL, NULL,
			NULL, NULL, NULL, NULL,
			REPLACE(g.sql_text,CHAR(39),REPLICATE(CHAR(39),2)), g.database_name, g.sql_command
		FROM (SELECT dist_statement_id, start_time, login_name, session_id, program_name, query_hash, label,
				sql_text, database_name, sql_command,
				CASE WHEN MAX(collection_time) OVER (PARTITION BY dist_statement_id) < start_time THEN start_time
					ELSE MAX(collection_time) OVER (PARTITION BY dist_statement_id) END AS last_seen,
				ROW_NUMBER() OVER (PARTITION BY dist_statement_id ORDER BY collection_time DESC) AS rn
			FROM ' + @log + N'
			WHERE dist_statement_id IS NOT NULL AND start_time IS NOT NULL AND database_name = DB_NAME()
				AND collection_time >= DATEADD(day,-1,@start_time) AND collection_time <= DATEADD(day,1,@end_time)) g
		WHERE g.rn = 1 AND NOT EXISTS (SELECT 1 FROM queryinsights.exec_requests_history x
			WHERE x.distributed_statement_id = g.dist_statement_id AND x.start_time >= DATEADD(day,-2,@start_time))
	)' ELSE N'queryinsights.exec_requests_history' END + N' h
	' + CASE WHEN @get_outer_command = 1 AND @group_by_query = 0 THEN N'OUTER APPLY (SELECT TOP (1)
			REPLACE(o.command,REPLICATE(CHAR(39),2),CHAR(39)) AS sql_command
		FROM queryinsights.exec_requests_history o
		WHERE h.batch_id <> h.root_batch_id AND o.batch_id = h.root_batch_id
			AND o.statement_type IN (''EXECUTE PROC'',''EXECUTE STRING'')
			AND o.start_time <= h.start_time AND o.start_time >= DATEADD(day,-1,h.start_time)
		ORDER BY o.start_time DESC) oc' ELSE N'' END + N'
	' + CASE WHEN @get_session_info = 1 AND @group_by_query = 0 THEN N'LEFT JOIN queryinsights.exec_sessions_history ss
		ON ss.connection_id = h.connection_id AND ss.session_start_time <= h.start_time' ELSE N'' END + N'
	' + CASE WHEN @log IS NOT NULL AND @group_by_query = 0 THEN N'LEFT JOIN (
		SELECT l.dist_statement_id, COUNT(*) AS logged_snapshots, MAX(l.blocked_session_count) AS blocked_session_count,
			MAX(CASE WHEN l.wait_rank = 1 THEN l.wait_info END) AS wait_info
		FROM (SELECT dist_statement_id, blocked_session_count, wait_info,
				ROW_NUMBER() OVER (PARTITION BY dist_statement_id
					ORDER BY CASE WHEN wait_info IS NULL THEN 1 ELSE 0 END, collection_time DESC) AS wait_rank
			FROM ' + @log + N' WHERE dist_statement_id IS NOT NULL
				AND collection_time >= DATEADD(day,-1,@start_time) AND collection_time <= DATEADD(day,1,@end_time)) l
		GROUP BY l.dist_statement_id) la ON la.dist_statement_id = h.distributed_statement_id
	/* Not blocked is 0 in logs from sp_whoisactive 2.1 and NULL from 2.2; <> 0 drops both and
	   keeps the negative codes (-2 orphaned DTC, -3 deferred recovery, -4 latch owner unknown). */
	LEFT JOIN (
		SELECT b.dist_statement_id, STRING_AGG(CONVERT(varchar(max),b.blocking_session_id),'','')
			WITHIN GROUP (ORDER BY b.blocking_session_id) AS blocking_session_ids
		FROM (SELECT DISTINCT dist_statement_id, blocking_session_id FROM ' + @log + N'
			WHERE dist_statement_id IS NOT NULL AND blocking_session_id <> 0
				AND collection_time >= DATEADD(day,-1,@start_time) AND collection_time <= DATEADD(day,1,@end_time)) b
		GROUP BY b.dist_statement_id) lb ON lb.dist_statement_id = h.distributed_statement_id' ELSE N'' END + N'
	WHERE h.start_time <= @end_time AND ' + CASE WHEN @log IS NOT NULL AND @group_by_query = 0 THEN N'h.last_seen' ELSE N'h.end_time' END + N' >= @start_time
		AND h.start_time >= DATEADD(day,-1,@start_time)
		AND h.total_elapsed_time_ms >= @min_duration_ms'
		/* Grouping leaves out statements without a query_hash, which would otherwise all be
		   added up in one row of unrelated statements. */
		+ CASE WHEN @group_by_query = 1 THEN N'
		AND h.query_hash IS NOT NULL' ELSE N'' END
		+ CASE WHEN @status = '' THEN N'' ELSE N'
		AND h.status = @status' END
		+ CASE WHEN @show_procedural = 1 THEN N'' ELSE N'
		AND (COALESCE(h.statement_type,'''') NOT IN (''ASSIGN'',''COND'',''BEGIN TRY'',''END TRY'',''BEGIN CATCH'',''END CATCH'',
			''SET ON/OFF'',''SET CMD'',''SET ROWCNT'',''SET TXTSIZE'',''SET TRANSACTION ISOLATION LEVEL'',
			''SELECT WITHOUT QUERY'',''PRINT'',''GOTO'',''RETURN NONE'') OR h.total_elapsed_time_ms >= 1000)' END
		+ CASE WHEN @show_system_spids = 1 THEN N'' ELSE N'
		AND COALESCE(h.program_name,'''') <> ''QueryInsights''
		AND NOT EXISTS (
			SELECT 1
			FROM (SELECT LTRIM(TRANSLATE(COALESCE(h.command,''''),CHAR(9) + CHAR(10) + CHAR(13),''   '')) AS command_text) hk
			CROSS APPLY (SELECT CHARINDEX('' '',hk.command_text + '' '') AS keyword_end) kw
			CROSS APPLY (SELECT LTRIM(SUBSTRING(hk.command_text,kw.keyword_end + 1,2147483647)) AS call_text) pc
			CROSS APPLY (SELECT LEFT(pc.call_text,PATINDEX(''%[- ;(/]%'',pc.call_text + '' '') - 1) AS procedure_name) pn
			WHERE LEFT(hk.command_text,kw.keyword_end - 1) COLLATE Latin1_General_100_CI_AS_KS_WS_SC_UTF8 IN (''EXEC'',''EXECUTE'')
				AND PARSENAME(pn.procedure_name,1) COLLATE Latin1_General_100_CI_AS_KS_WS_SC_UTF8 = ''sp_set_session_context''
				AND COALESCE(PARSENAME(pn.procedure_name,2),N''sys'') COLLATE Latin1_General_100_CI_AS_KS_WS_SC_UTF8 = N''sys''
				AND PARSENAME(pn.procedure_name,3) IS NULL AND PARSENAME(pn.procedure_name,4) IS NULL)' END
		/* @filter / @not_filter: values are passed as parameters, never concatenated. */
		+ CASE WHEN @filter = N'' OR (LOWER(@filter_type) = 'session' AND TRY_CONVERT(int,@filter) = 0) THEN N''
			ELSE N'
		AND ' + CASE LOWER(@filter_type) WHEN 'session' THEN N'h.session_id = TRY_CONVERT(int,@filter)'
				WHEN 'statement_id' THEN N'h.distributed_statement_id = TRY_CONVERT(uniqueidentifier,@filter)'
				ELSE CASE LOWER(@filter_type) WHEN 'program' THEN N'COALESCE(h.program_name,N'''')'
					WHEN 'database' THEN N'COALESCE(h.database_name,N'''')' WHEN 'login' THEN N'COALESCE(h.login_name,N'''')'
					WHEN 'label' THEN N'COALESCE(h.label,N'''')' WHEN 'query_hash' THEN N'COALESCE(h.query_hash,N'''')'
					ELSE N'REPLACE(COALESCE(h.command,N''''),REPLICATE(CHAR(39),2),CHAR(39))' END
					+ N' COLLATE Latin1_General_100_CI_AS_KS_WS_SC_UTF8 LIKE @filter COLLATE Latin1_General_100_CI_AS_KS_WS_SC_UTF8' END END
		+ CASE WHEN @not_filter = N'' OR (LOWER(@not_filter_type) = 'session' AND TRY_CONVERT(int,@not_filter) = 0) THEN N''
			ELSE N'
		AND ' + CASE LOWER(@not_filter_type) WHEN 'session' THEN N'h.session_id <> TRY_CONVERT(int,@not_filter)'
				WHEN 'statement_id' THEN N'h.distributed_statement_id <> TRY_CONVERT(uniqueidentifier,@not_filter)'
				ELSE CASE LOWER(@not_filter_type) WHEN 'program' THEN N'COALESCE(h.program_name,N'''')'
					WHEN 'database' THEN N'COALESCE(h.database_name,N'''')' WHEN 'login' THEN N'COALESCE(h.login_name,N'''')'
					WHEN 'label' THEN N'COALESCE(h.label,N'''')' WHEN 'query_hash' THEN N'COALESCE(h.query_hash,N'''')'
					ELSE N'REPLACE(COALESCE(h.command,N''''),REPLICATE(CHAR(39),2),CHAR(39))' END
					+ N' COLLATE Latin1_General_100_CI_AS_KS_WS_SC_UTF8 NOT LIKE @not_filter COLLATE Latin1_General_100_CI_AS_KS_WS_SC_UTF8' END END

	SET @sql = CASE WHEN @group_by_query = 1 THEN N'
	SELECT TOP (@top) g.query_hash, COUNT(*) AS runs,
		SUM(CASE WHEN g.status = ''Failed'' THEN 1 ELSE 0 END) AS failed_runs,
		SUM(CASE WHEN g.status = ''Canceled'' THEN 1 ELSE 0 END) AS canceled_runs,
		AVG(g.total_elapsed_time_ms) AS avg_ms, MIN(g.total_elapsed_time_ms) AS min_ms,
		MAX(g.total_elapsed_time_ms) AS max_ms, SUM(g.total_elapsed_time_ms) AS total_ms,
		' + CASE WHEN @get_resource_info = 1 THEN N'SUM(g.allocated_cpu_time_ms)' ELSE N'CAST(NULL AS bigint)' END + N' AS CPU,
		' + CASE WHEN @get_resource_info = 1 THEN N'CAST(SUM(COALESCE(g.data_scanned_remote_storage_mb,0) + COALESCE(g.data_scanned_memory_mb,0)
			+ COALESCE(g.data_scanned_disk_mb,0)) AS decimal(18,3))' ELSE N'CAST(NULL AS decimal(18,3))' END + N' AS data_scanned_mb,
		' + CASE WHEN @get_resource_info = 1 THEN N'SUM(g.row_count)' ELSE N'CAST(NULL AS bigint)' END + N' AS row_count, MIN(g.start_time) AS first_start_time, MAX(g.start_time) AS last_start_time,
		MAX(CASE WHEN g.rn = 1 THEN g.status END) AS last_status,
		MAX(CASE WHEN g.rn = 1 THEN g.login_name END) AS last_login_name,
		MAX(CASE WHEN g.rn = 1 THEN g.program_name END) AS last_program_name,
		MAX(CASE WHEN g.rn = 1 THEN CONVERT(varchar(36),g.distributed_statement_id) END) AS last_dist_statement_id,
		MAX(CASE WHEN g.rn = 1 THEN REPLACE(g.command,REPLICATE(CHAR(39),2),CHAR(39)) END) AS sql_text,
		@history_complete_until AS history_complete_until
	FROM (SELECT h.query_hash, h.status, h.total_elapsed_time_ms, h.allocated_cpu_time_ms, h.data_scanned_remote_storage_mb,
			h.data_scanned_memory_mb, h.data_scanned_disk_mb, h.row_count, h.start_time, h.login_name, h.program_name,
			h.distributed_statement_id, h.command,
			ROW_NUMBER() OVER (PARTITION BY h.query_hash ORDER BY h.start_time DESC) AS rn' + @sql + N') g
	GROUP BY g.query_hash
	ORDER BY ' + COALESCE(@order_by,N'[total_ms] DESC,[query_hash] ASC')
	ELSE CASE WHEN @destination IS NULL THEN N'' ELSE N'
	INSERT INTO ' + @destination + N' ([dd hh:mm:ss.mss],[session_id],[sql_text],[login_name],[status],[error_code],
		[start_time],[end_time],[queued_ms],[program_name],[database_name],[statement_type],[CPU],
		[data_scanned_remote_storage_mb],[data_scanned_memory_mb],[data_scanned_disk_mb],[row_count],
		[result_cache_hit],[is_distributed],[label],[query_hash],[dist_statement_id],[root_batch_id],
		[sql_command],[session_start_time],[additional_info],[blocking_session_ids],[wait_info],
		[blocked_session_count],[logged_snapshots],[history_complete_until])' END + N'
	SELECT TOP (@top)
		CASE WHEN h.total_elapsed_time_ms / 86400000 < 10 THEN ''0'' ELSE '''' END
			+ CONVERT(varchar(20),h.total_elapsed_time_ms / 86400000) + '' ''
			+ RIGHT(''0'' + CONVERT(varchar(2),(h.total_elapsed_time_ms / 3600000) % 24),2) + '':''
			+ RIGHT(''0'' + CONVERT(varchar(2),(h.total_elapsed_time_ms / 60000) % 60),2) + '':''
			+ RIGHT(''0'' + CONVERT(varchar(2),(h.total_elapsed_time_ms / 1000) % 60),2) + ''.''
			+ RIGHT(''00'' + CONVERT(varchar(3),h.total_elapsed_time_ms % 1000),3) AS [dd hh:mm:ss.mss]
		, h.session_id
		, REPLACE(h.command,REPLICATE(CHAR(39),2),CHAR(39)) AS sql_text
		, h.login_name
		, h.status
		, h.error_code
		, h.start_time
		, h.end_time
		, DATEDIFF_BIG(millisecond,h.submit_time,h.start_time) AS queued_ms
		, h.program_name
		, h.database_name
		, h.statement_type
		, ' + CASE WHEN @get_resource_info = 1 THEN N'h.allocated_cpu_time_ms' ELSE N'CAST(NULL AS bigint)' END + N' AS CPU
		, ' + CASE WHEN @get_resource_info = 1 THEN N'CAST(h.data_scanned_remote_storage_mb AS decimal(18,3))' ELSE N'CAST(NULL AS decimal(18,3))' END + N' AS data_scanned_remote_storage_mb
		, ' + CASE WHEN @get_resource_info = 1 THEN N'CAST(h.data_scanned_memory_mb AS decimal(18,3))' ELSE N'CAST(NULL AS decimal(18,3))' END + N' AS data_scanned_memory_mb
		, ' + CASE WHEN @get_resource_info = 1 THEN N'CAST(h.data_scanned_disk_mb AS decimal(18,3))' ELSE N'CAST(NULL AS decimal(18,3))' END + N' AS data_scanned_disk_mb
		, ' + CASE WHEN @get_resource_info = 1 THEN N'h.row_count' ELSE N'CAST(NULL AS bigint)' END + N' AS row_count
		, ' + CASE WHEN @get_resource_info = 1 THEN N'h.result_cache_hit' ELSE N'CAST(NULL AS int)' END + N' AS result_cache_hit
		, h.is_distributed
		, h.label
		, h.query_hash
		, h.distributed_statement_id AS dist_statement_id
		, h.root_batch_id
		, ' + CASE WHEN @get_outer_command = 1 AND @log IS NOT NULL THEN N'COALESCE(oc.sql_command,h.logged_sql_command)' WHEN @get_outer_command = 1 THEN N'oc.sql_command' ELSE N'CAST(NULL AS varchar(max))' END + N' AS sql_command
		, ' + CASE WHEN @get_session_info = 1 THEN N'ss.session_start_time' ELSE N'CAST(NULL AS datetime2(6))' END + N' AS session_start_time
		, ' + CASE WHEN @get_session_info = 1 THEN N'CASE WHEN ss.connection_id IS NULL THEN CAST(NULL AS varchar(max)) ELSE JSON_OBJECT(''text_size'':ss.text_size,''language'':ss.language,
			''date_format'':ss.date_format,''date_first'':ss.date_first,''quoted_identifier'':ss.quoted_identifier,
			''arithabort'':ss.arithabort,''ansi_null_dflt_on'':ss.ansi_null_dflt_on,''ansi_defaults'':ss.ansi_defaults,
			''ansi_warnings'':ss.ansi_warnings,''ansi_padding'':ss.ansi_padding,''ansi_nulls'':ss.ansi_nulls,
			''concat_null_yields_null'':ss.concat_null_yields_null,''transaction_isolation_level'':ss.transaction_isolation_level,
			''lock_timeout'':ss.lock_timeout,''deadlock_priority'':ss.deadlock_priority) END'
			ELSE N'CAST(NULL AS varchar(max))' END + N' AS additional_info
		, ' + CASE WHEN @log IS NOT NULL THEN N'lb.blocking_session_ids' ELSE N'CAST(NULL AS varchar(max))' END + N' AS blocking_session_ids
		, ' + CASE WHEN @log IS NOT NULL THEN N'la.wait_info' ELSE N'CAST(NULL AS varchar(100))' END + N' AS wait_info
		, ' + CASE WHEN @log IS NOT NULL THEN N'la.blocked_session_count' ELSE N'CAST(NULL AS int)' END + N' AS blocked_session_count
		, ' + CASE WHEN @log IS NOT NULL THEN N'la.logged_snapshots' ELSE N'CAST(NULL AS int)' END + N' AS logged_snapshots
		, @history_complete_until AS history_complete_until' + @sql + N'
	ORDER BY ' + COALESCE(@order_by,N'[start_time] DESC,[dist_statement_id] ASC') END

	EXEC sys.sp_executesql @sql,
		N'@start_time datetime2(6), @end_time datetime2(6), @min_duration_ms bigint, @status varchar(20),
		@filter nvarchar(4000), @not_filter nvarchar(4000), @top int, @history_complete_until datetime2(6)',
		@start_time = @start_time, @end_time = @end_time, @min_duration_ms = @min_duration_ms, @status = @status,
		@filter = @filter, @not_filter = @not_filter, @top = @top, @history_complete_until = @history_complete_until
END
GO

exec [dbo].[sp_whowasactive]
