/****** Object:  StoredProcedure [dbo].[sp_whoisactive]    Version: 2.0.1 (2026-12-11) ******/
SET ANSI_NULLS ON
GO

SET QUOTED_IDENTIFIER ON
GO
/*********************************************************************************************
Fabric sp_whoisactive by Bob Duffy. bob@prodata.ie

Version: 2.0.1 (2026-12-11)
Releases and upgrade notes: https://github.com/ProdataSQL/FabricWhoIsActive/releases

This is based on the SqlDbEngine sp_WhoIsActive 
(C) 2007-2018, Adam Machanic
http://whoisactive.com

*********************************************************************************************/
CREATE OR ALTER PROCEDURE [dbo].[sp_whoisactive]
	@show_sleeping_spids tinyint = 1,
	@get_transaction_info bit = 0,
	@get_locks bit = 0,
	@find_block_leaders bit = 0,
	@get_additional_info bit = 0,
	@get_eta bit = 1
AS
BEGIN
	SET NOCOUNT ON;

	IF @show_sleeping_spids IS NULL OR @show_sleeping_spids NOT IN (0,1,2)
		THROW 50000, '@show_sleeping_spids must be 0, 1, or 2.', 1;
	IF @get_transaction_info IS NULL OR @get_locks IS NULL
		OR @find_block_leaders IS NULL OR @get_additional_info IS NULL OR @get_eta IS NULL
		THROW 50000, 'Diagnostic flags cannot be NULL.', 1;

	DECLARE @can_read_connections bit = 0
	DECLARE @sql nvarchar(max)
	DECLARE @ctes nvarchar(max) = N''
	DECLARE @collection_time datetime
	DECLARE @blocking_counts nvarchar(max) = N'[]'
	DECLARE @eta_history nvarchar(max) = N'[]'

	/* ETA estimate (approximate): the elapsed time of the most recent successful execution of the
	   same query_hash in this warehouse's QueryInsights history. It is NOT a measure of completed
	   work: data volume, contention, capacity and caching all change run time, QueryInsights lags
	   by ~15 minutes, and only the current database's history is searched. DMVs and user tables
	   cannot be joined directly, so the history is handed to the live query as JSON.
	   Only the last 14 days of history are searched, which covers weekly jobs and keeps each
	   call cheap on warehouses with long, busy history.
	   Any failure here (no permission, QueryInsights unavailable) leaves the ETA columns NULL
	   rather than failing basic session monitoring. */
	IF @get_eta = 1
	BEGIN
		BEGIN TRY
			DECLARE @active_hashes nvarchar(max)
			SELECT @active_hashes = N'[' + STRING_AGG(CONVERT(nvarchar(max),
				N'"' + CONVERT(nvarchar(18),r.query_hash,1) + N'"'),N',') + N']'
			FROM sys.dm_exec_requests r
			WHERE r.session_id <> @@SPID AND r.query_hash IS NOT NULL AND r.database_id = DB_ID()

			IF @active_hashes IS NOT NULL
				EXEC sys.sp_executesql N'
				SELECT @eta_history = N''['' + COALESCE(STRING_AGG(CONVERT(nvarchar(max),
					JSON_OBJECT(''query_hash'':h.query_hash,''time_ms'':h.total_elapsed_time_ms)),N'',''),N'''') + N'']''
				FROM (
					SELECT h0.query_hash, h0.total_elapsed_time_ms,
						ROW_NUMBER() OVER (PARTITION BY h0.query_hash ORDER BY h0.start_time DESC) AS recency
					FROM queryinsights.exec_requests_history h0
					WHERE h0.status = ''Succeeded'' AND h0.total_elapsed_time_ms > 0
						AND h0.start_time >= DATEADD(day,-14,GETDATE())
						AND h0.query_hash IN (SELECT a.[value] FROM OPENJSON(@active_hashes) a)
				) h
				WHERE h.recency = 1',
					N'@active_hashes nvarchar(max), @eta_history nvarchar(max) OUTPUT',
					@active_hashes = @active_hashes, @eta_history = @eta_history OUTPUT
		END TRY
		BEGIN CATCH
			SET @eta_history = N'[]'
		END CATCH
		SET @eta_history = COALESCE(@eta_history,N'[]')
	END

	IF @find_block_leaders = 1
	BEGIN
		--Nested execution scopes the indexed work tables to this collection, including on error.
		EXEC sys.sp_executesql N'
		SET IMPLICIT_TRANSACTIONS OFF
		CREATE TABLE #WhoIsActive_BlockingEdges (
			blocking_session_id int NOT NULL,session_id int NOT NULL,
			PRIMARY KEY (blocking_session_id,session_id)
		)
		CREATE TABLE #WhoIsActive_BlockingPairs (
			blocking_session_id int NOT NULL,session_id int NOT NULL,
			PRIMARY KEY (blocking_session_id,session_id)
		)
		CREATE TABLE #WhoIsActive_BlockingFrontier (
			blocking_session_id int NOT NULL,session_id int NOT NULL,
			PRIMARY KEY (blocking_session_id,session_id)
		)
		CREATE TABLE #WhoIsActive_BlockingNext (
			blocking_session_id int NOT NULL,session_id int NOT NULL,
			PRIMARY KEY (blocking_session_id,session_id)
		)
		INSERT INTO #WhoIsActive_BlockingEdges
			SELECT DISTINCT blocking_session_id,session_id
			FROM sys.dm_exec_requests WHERE blocking_session_id > 0 AND session_id <> blocking_session_id
		INSERT INTO #WhoIsActive_BlockingPairs SELECT * FROM #WhoIsActive_BlockingEdges
		INSERT INTO #WhoIsActive_BlockingFrontier SELECT * FROM #WhoIsActive_BlockingEdges
		WHILE EXISTS (SELECT 1 FROM #WhoIsActive_BlockingFrontier)
		BEGIN
			TRUNCATE TABLE #WhoIsActive_BlockingNext
			INSERT INTO #WhoIsActive_BlockingNext
				SELECT DISTINCT p.blocking_session_id,e.session_id
				FROM #WhoIsActive_BlockingFrontier p
				INNER JOIN #WhoIsActive_BlockingEdges e
					ON e.blocking_session_id = p.session_id
				WHERE e.session_id <> p.blocking_session_id
					AND NOT EXISTS (
						SELECT 1 FROM #WhoIsActive_BlockingPairs seen
						WHERE seen.session_id = e.session_id AND seen.blocking_session_id = p.blocking_session_id
					)
			IF @@ROWCOUNT = 0 BREAK
			INSERT INTO #WhoIsActive_BlockingPairs SELECT * FROM #WhoIsActive_BlockingNext
			TRUNCATE TABLE #WhoIsActive_BlockingFrontier
			INSERT INTO #WhoIsActive_BlockingFrontier SELECT * FROM #WhoIsActive_BlockingNext
		END
		SELECT @blocking_counts = N''['' + COALESCE(STRING_AGG(CONVERT(nvarchar(max),
			JSON_OBJECT(''blocking_session_id'':n.blocking_session_id,
				''blocked_session_count'':n.blocked_session_count)),N'',''),N'''') + N'']''
		FROM (
			SELECT blocking_session_id,COUNT(*) AS blocked_session_count
			FROM #WhoIsActive_BlockingPairs GROUP BY blocking_session_id
		) n',
			N'@blocking_counts nvarchar(max) OUTPUT',@blocking_counts = @blocking_counts OUTPUT
	END

	IF @show_sleeping_spids > 0
	BEGIN
		BEGIN TRY
			--Connection metadata requires higher permissions than basic session monitoring.
			EXEC sys.sp_executesql
				N'SELECT @allowed = 1 FROM sys.dm_exec_connections WHERE session_id = @@SPID',
				N'@allowed bit OUTPUT', @allowed = @can_read_connections OUTPUT
		END TRY
		BEGIN CATCH
			SET @can_read_connections = 0
		END CATCH
	END

	IF @get_transaction_info = 1
		SET @ctes = N'transaction_info AS (
			SELECT m.session_id, a.transaction_begin_time AS tran_start_time,
				MAX(CASE WHEN a.transaction_type = 1
					THEN CASE WHEN a.name = N''implicit_transaction'' THEN 1 ELSE 0 END END)
					OVER (PARTITION BY m.session_id) AS implicit_tran,
				ROW_NUMBER() OVER (PARTITION BY m.session_id
					ORDER BY a.transaction_begin_time,a.transaction_id) AS ordinal
			FROM (
				SELECT session_id, transaction_id FROM sys.dm_exec_requests
				UNION
				SELECT session_id, transaction_id FROM sys.dm_tran_session_transactions
			) m
			INNER JOIN sys.dm_tran_active_transactions a ON a.transaction_id = m.transaction_id
		)'

	IF @get_locks = 1
		SET @ctes = @ctes + CASE WHEN @ctes = N'' THEN N'' ELSE N',' END + N'
		lock_groups AS (
			SELECT l.request_session_id AS session_id, l.resource_database_id AS database_id,
				CASE WHEN l.resource_type = N''DATABASE'' THEN 1 ELSE 0 END AS is_database_lock,
				CASE WHEN l.resource_type = N''OBJECT'' THEN l.resource_associated_entity_id END AS object_id,
				l.resource_type + COALESCE(N''.'' + NULLIF(l.resource_subtype,N''''),N'''') AS resource_type,
				l.resource_associated_entity_id AS resource_id,
				NULLIF(RTRIM(l.resource_description),N'''') AS resource_description,
				l.request_mode, l.request_status, COUNT_BIG(*) AS request_count
			FROM sys.dm_tran_locks l
			GROUP BY l.request_session_id,l.resource_database_id,l.resource_type,l.resource_subtype,
				l.resource_associated_entity_id,NULLIF(RTRIM(l.resource_description),N''''),
				l.request_mode,l.request_status
		),
		resource_locks AS (
			SELECT g.session_id,g.database_id,g.is_database_lock,g.object_id,
				N''['' + STRING_AGG(CONVERT(nvarchar(max),CONCAT(
					N''{"resource_type":"'',STRING_ESCAPE(g.resource_type,''json''),
					N''","resource_id":'',CASE WHEN g.resource_id IS NULL THEN N''null''
						ELSE N''"'' + CONVERT(nvarchar(30),g.resource_id) + N''"'' END,
					N'',"resource_description":'',CASE WHEN g.resource_description IS NULL THEN N''null''
						ELSE N''"'' + STRING_ESCAPE(g.resource_description,''json'') + N''"'' END,
					N'',"request_mode":"'',STRING_ESCAPE(g.request_mode,''json''),
					N''","request_status":"'',STRING_ESCAPE(g.request_status,''json''),
					N''","request_count":'',CONVERT(nvarchar(30),g.request_count),N''}''))
					COLLATE DATABASE_DEFAULT,N'','') + N'']'' AS locks
			FROM lock_groups g
			GROUP BY g.session_id,g.database_id,g.is_database_lock,g.object_id
		),
		database_locks AS (
			SELECT r.session_id,r.database_id,
				COALESCE(MAX(CASE WHEN r.is_database_lock = 1 THEN r.locks END),N''[]'') AS locks,
				COALESCE(N''['' + STRING_AGG(CASE WHEN r.is_database_lock = 0
					THEN CONVERT(nvarchar(max),N''{"object_id":''
						+ COALESCE(CONVERT(nvarchar(30),r.object_id),N''null'')
						+ N'',"locks":'' + r.locks + N''}'') COLLATE DATABASE_DEFAULT END,N'','')
					+ N'']'',N''[]'') AS objects
			FROM resource_locks r
			GROUP BY r.session_id,r.database_id
		),
		lock_info AS (
			SELECT d.session_id,
				N''{"databases":['' + STRING_AGG(CONVERT(nvarchar(max),CONCAT(
					N''{"database_id":'',COALESCE(CONVERT(nvarchar(12),d.database_id),N''null''),
					N'',"database_name":'',CASE WHEN DB_NAME(d.database_id) IS NULL THEN N''null''
						ELSE N''"'' + STRING_ESCAPE(DB_NAME(d.database_id),''json'') + N''"'' END,
					N'',"locks":'',d.locks,N'',"objects":'',d.objects,N''}''))
					COLLATE DATABASE_DEFAULT,N'','') + N'']}'' AS locks
			FROM database_locks d
			GROUP BY d.session_id
		)'

	IF @find_block_leaders = 1
		SET @ctes = @ctes + CASE WHEN @ctes = N'' THEN N'' ELSE N',' END + N'
		blocking_info AS (
			SELECT blocking_session_id,blocked_session_count
			FROM OPENJSON(@blocking_counts) WITH (blocking_session_id int,blocked_session_count int)
		)'

	SET @sql = CASE WHEN @ctes = N'' THEN N'' ELSE N';WITH ' + @ctes END + N'
	SELECT CASE WHEN elapsed.time_ms / 86400000 < 10 THEN ''0'' ELSE '''' END
		+ CONVERT(varchar(20),elapsed.time_ms / 86400000) + '' ''
		+ RIGHT(''0'' + CONVERT(varchar(2),(elapsed.time_ms / 3600000) % 24),2) + '':''
		+ RIGHT(''0'' + CONVERT(varchar(2),(elapsed.time_ms / 60000) % 60),2) + '':''
		+ RIGHT(''0'' + CONVERT(varchar(2),(elapsed.time_ms / 1000) % 60),2) + ''.''
		+ RIGHT(''00'' + CONVERT(varchar(3),elapsed.time_ms % 1000),3) AS [dd hh:mm:ss.mss]
		, s.session_id
		, CASE WHEN r.session_id IS NULL OR r.statement_start_offset IS NULL
				OR r.statement_start_offset < 0 OR r.statement_end_offset IS NULL
				OR r.statement_start_offset % 2 <> 0 OR r.statement_end_offset < -1
				OR r.statement_start_offset >= DATALENGTH(st.text)
				OR (r.statement_end_offset <> -1 AND (
					r.statement_end_offset % 2 <> 0 OR r.statement_end_offset < r.statement_start_offset
					OR r.statement_end_offset >= DATALENGTH(st.text))) THEN st.text COLLATE DATABASE_DEFAULT
			ELSE SUBSTRING(st.text COLLATE Latin1_General_100_BIN2,(r.statement_start_offset / 2)+1,
				((CASE WHEN r.statement_end_offset = -1 THEN DATALENGTH(st.text)
					ELSE r.statement_end_offset END-r.statement_start_offset)/2)+1)
				COLLATE DATABASE_DEFAULT END AS sql_text
		, s.login_name
		, r.wait_type + '':'' + CONVERT(varchar(20),r.wait_time) AS wait_info
		, CAST(NULL AS bigint) AS CPU
		, r.blocking_session_id
		, CAST(NULL AS bigint) AS reads
		, CAST(NULL AS bigint) AS writes
		, CAST(NULL AS bigint) AS physical_reads
		, COALESCE(r.status,s.status) AS status
		, s.open_transaction_count AS open_tran_count
		, ' + CASE WHEN @get_eta = 1 THEN
			--Engine-reported progress wins when the engine provides it; otherwise estimate from history.
			N'COALESCE(CASE WHEN r.percent_complete > 0 AND r.percent_complete < 100
					THEN CAST(r.percent_complete AS real) END,
				CASE WHEN eta.time_ms >= 100 AND r.total_elapsed_time < eta.time_ms
					THEN CAST(100.0 * r.total_elapsed_time / eta.time_ms AS real) END)'
			ELSE N'CAST(NULL AS real)' END + N' AS percent_complete
		, ' + CASE WHEN @get_eta = 1 THEN
			N'CASE WHEN eta.time_ms >= 100 THEN DATEADD(second,CONVERT(int,eta.time_ms / 1000),r.start_time) END'
			ELSE N'CAST(NULL AS datetime)' END + N' AS eta_time
		, s.host_name
		, DB_NAME(COALESCE(r.database_id,s.database_id)) AS database_name
		, s.program_name
		, COALESCE(r.start_time,s.last_request_end_time,s.login_time) AS start_time
		, s.login_time
		, r.request_id
		, r.query_plan_hash
		, r.query_hash
		, @collection_time AS collection_time
		, ' + CASE WHEN @get_transaction_info = 1 THEN N'tx.tran_start_time'
			ELSE N'CAST(NULL AS datetime)' END + N' AS tran_start_time
		, ' + CASE WHEN @get_locks = 1 THEN N'COALESCE(lk.locks,N''{"databases":[]}'')'
			ELSE N'CAST(NULL AS nvarchar(max))' END + N' AS locks
		, ' + CASE WHEN @get_transaction_info = 1 THEN
			N'CASE tx.implicit_tran WHEN 1 THEN N''ON'' WHEN 0 THEN N''OFF'' END'
			ELSE N'CAST(NULL AS nvarchar(3))' END + N' AS implicit_tran
		, ' + CASE WHEN @find_block_leaders = 1 THEN N'COALESCE(bk.blocked_session_count,0)'
			ELSE N'CAST(NULL AS int)' END + N' AS blocked_session_count
		, ' + CASE WHEN @get_additional_info = 1 THEN N'JSON_OBJECT(
			''text_size'':s.text_size,''language'':s.language,''date_format'':s.date_format,
			''date_first'':s.date_first,''quoted_identifier'':s.quoted_identifier,''arithabort'':s.arithabort,
			''ansi_null_dflt_on'':s.ansi_null_dflt_on,''ansi_defaults'':s.ansi_defaults,
			''ansi_warnings'':s.ansi_warnings,''ansi_padding'':s.ansi_padding,''ansi_nulls'':s.ansi_nulls,
			''concat_null_yields_null'':s.concat_null_yields_null,
			''transaction_isolation_level'':s.transaction_isolation_level,
			''lock_timeout'':s.lock_timeout,''deadlock_priority'':s.deadlock_priority,
			''command_type'':r.command)'
			ELSE N'CAST(NULL AS nvarchar(max))' END + N' AS additional_info
		, r.label
		, r.dist_statement_id
	FROM sys.dm_exec_sessions s
	LEFT JOIN sys.dm_exec_requests r ON r.session_id = s.session_id
	' + CASE WHEN @can_read_connections = 1 THEN
		N'OUTER APPLY (SELECT TOP(1) c0.most_recent_sql_handle
			FROM sys.dm_exec_connections c0 WHERE c0.session_id = s.session_id
			ORDER BY c0.connect_time DESC,c0.connection_id) c' ELSE N'' END + N'
	OUTER APPLY sys.dm_exec_sql_text(' + CASE WHEN @can_read_connections = 1 THEN
		N'CASE WHEN r.session_id IS NULL THEN c.most_recent_sql_handle ELSE r.sql_handle END'
		ELSE N'r.sql_handle' END + N') st
	CROSS APPLY (SELECT CASE WHEN r.session_id IS NULL
		THEN CASE WHEN COALESCE(s.last_request_end_time,s.login_time) > @collection_time THEN CONVERT(bigint,0)
			ELSE DATEDIFF_BIG(millisecond,COALESCE(s.last_request_end_time,s.login_time),@collection_time) END
		ELSE CONVERT(bigint,r.total_elapsed_time) END AS time_ms) elapsed
	' + CASE WHEN @get_transaction_info = 1 THEN
		N'LEFT JOIN transaction_info tx ON tx.session_id = s.session_id AND tx.ordinal = 1' ELSE N'' END + N'
	' + CASE WHEN @get_locks = 1 THEN
		N'LEFT JOIN lock_info lk ON lk.session_id = s.session_id' ELSE N'' END + N'
	' + CASE WHEN @find_block_leaders = 1 THEN
		N'LEFT JOIN blocking_info bk ON bk.blocking_session_id = s.session_id' ELSE N'' END + N'
	' + CASE WHEN @get_eta = 1 THEN
		N'LEFT JOIN OPENJSON(@eta_history) WITH (query_hash nvarchar(18),time_ms bigint) eta
			ON eta.query_hash = CONVERT(nvarchar(18),r.query_hash,1) AND r.database_id = DB_ID()' ELSE N'' END + N'
	WHERE s.session_id <> @@SPID AND s.is_user_process = 1
		AND (s.program_name IS NULL OR s.program_name <> ''QueryInsights'')
		AND (r.session_id IS NOT NULL OR @show_sleeping_spids = 2
			OR (@show_sleeping_spids = 1 AND s.open_transaction_count > 0))
	ORDER BY COALESCE(r.start_time,s.last_request_end_time,s.login_time),s.session_id,r.request_id'

	SET @collection_time = GETDATE()
	EXEC sys.sp_executesql @sql,
		N'@show_sleeping_spids tinyint, @collection_time datetime, @blocking_counts nvarchar(max), @eta_history nvarchar(max)',
		@show_sleeping_spids = @show_sleeping_spids, @collection_time = @collection_time,
		@blocking_counts = @blocking_counts, @eta_history = @eta_history
END
GO

/* Remove V1's mixed-case dbo.sp_WhoIsActive. Fabric Warehouse names are case-sensitive by
   default, so V1 would otherwise remain beside the new procedure. Only drop it when it is a
   different object: in a case-insensitive warehouse both names resolve to the procedure just
   created above, so nothing is dropped there. Update any callers to dbo.sp_whoisactive. */
IF OBJECT_ID(N'dbo.sp_WhoIsActive') IS NOT NULL
	AND OBJECT_ID(N'dbo.sp_WhoIsActive') <> OBJECT_ID(N'dbo.sp_whoisactive')
	DROP PROCEDURE dbo.sp_WhoIsActive
GO

exec [dbo].[sp_whoisactive]