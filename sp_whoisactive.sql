/****** Object:  StoredProcedure [dbo].[sp_whoisactive]    Version: 2.3.0 (2026-12-12) ******/
SET ANSI_NULLS ON
GO

SET QUOTED_IDENTIFIER ON
GO
/*********************************************************************************************
Fabric sp_whoisactive by Bob Duffy. bob@prodata.ie

Version: 2.3.0 (2026-12-12)
Releases and upgrade notes: https://github.com/ProdataSQL/FabricWhoIsActive/releases

This is based on the SqlDbEngine sp_WhoIsActive 
(C) 2007-2018, Adam Machanic
http://whoisactive.com

Why the dynamic SQL: Fabric compiles every statement in a procedure on each call, even
statements that don't run, but not text inside a string. So optional work runs through
sp_executesql only when asked for. A nested scope also lets TRY/CATCH catch compile errors,
such as QueryInsights being unavailable, that plain SQL in the procedure would let escape, and
drops its temp tables when it ends.

*********************************************************************************************/
CREATE OR ALTER PROCEDURE [dbo].[sp_whoisactive]
	@show_sleeping_spids tinyint = 1,
	@get_transaction_info bit = 0,
	@get_locks bit = 0,
	@find_block_leaders bit = 0,
	@get_additional_info bit = 0,
	@get_eta bit = 1,
	--Parameters added in 2.1 follow, so positional calls written for 2.0 keep working.
	@filter sysname = N'',
	@filter_type varchar(10) = 'session',
	@not_filter sysname = N'',
	@not_filter_type varchar(10) = 'session',
	@show_own_spid bit = 0,
	@show_system_spids bit = 0,
	@get_full_inner_text bit = 0,
	@get_outer_command bit = 0,
	@sort_order varchar(500) = '',
	@destination_table varchar(4000) = '',
	@return_schema bit = 0,
	@schema varchar(max) = NULL OUTPUT,
	@help bit = 0
AS
BEGIN
	SET NOCOUNT ON;

	/* Each call on Fabric costs time in proportion to this procedure's statements and text,
	   whether they run or not. Keep it lean: checks are one expression, help is compact JSON,
	   and rarely used options (sort parsing, logging) are text run only when needed. */
	DECLARE @error nvarchar(400) = CASE
			WHEN @show_sleeping_spids IS NULL OR @show_sleeping_spids NOT IN (0,1,2)
				THEN N'@show_sleeping_spids must be 0, 1, or 2.'
			WHEN @get_transaction_info IS NULL OR @get_locks IS NULL
				OR @find_block_leaders IS NULL OR @get_additional_info IS NULL OR @get_eta IS NULL
				OR @show_own_spid IS NULL OR @show_system_spids IS NULL OR @get_full_inner_text IS NULL
				OR @get_outer_command IS NULL OR @return_schema IS NULL OR @help IS NULL
				THEN N'Diagnostic flags cannot be NULL.'
			WHEN @filter IS NULL OR @not_filter IS NULL OR @sort_order IS NULL OR @destination_table IS NULL
				THEN N'@filter, @not_filter, @sort_order, and @destination_table cannot be NULL; use an empty string.'
			WHEN @filter_type IS NULL OR LOWER(@filter_type) NOT IN ('session','program','database','login','host')
				OR @not_filter_type IS NULL OR LOWER(@not_filter_type) NOT IN ('session','program','database','login','host')
				THEN N'@filter_type and @not_filter_type must be session, program, database, login, or host.'
			WHEN (LOWER(@filter_type) = 'session' AND @filter <> N'' AND TRY_CONVERT(int,@filter) IS NULL)
				OR (LOWER(@not_filter_type) = 'session' AND @not_filter <> N'' AND TRY_CONVERT(int,@not_filter) IS NULL)
				THEN N'A session filter must be a session ID.'
		END,
		@can_read_connections bit = 0,
		@sql nvarchar(max),
		@ctes nvarchar(max) = N'',
		@collection_time datetime,
		@blocking_counts nvarchar(max) = N'[]',
		@eta_history nvarchar(max) = N'[]',
		@order_by nvarchar(max),
		@destination nvarchar(max)

	IF @help = 1
	BEGIN
		SELECT JSON_VALUE(p.[value],'$[0]') AS parameter, JSON_VALUE(p.[value],'$[1]') AS data_type,
			JSON_VALUE(p.[value],'$[2]') AS default_value, JSON_VALUE(p.[value],'$[3]') AS description
		FROM OPENJSON(N'[["@show_sleeping_spids","tinyint","1","0 = active requests; 1 = also idle sessions with an open transaction; 2 = all user sessions."],
["@get_transaction_info","bit","0","1 = fill tran_start_time and implicit_tran."],
["@get_locks","bit","0","1 = fill locks (JSON)."],
["@find_block_leaders","bit","0","1 = fill blocked_session_count."],
["@get_additional_info","bit","0","1 = fill additional_info (session settings, JSON)."],
["@get_eta","bit","1","1 = approximate percent_complete and eta_time from QueryInsights history; 0 = skip."],
["@filter","sysname","''''","Show only matching rows: a session ID (0 = all), or a name with % and _ wildcards, case-insensitive."],
["@filter_type","varchar(10)","''session''","session, program, database, login, or host (Fabric currently leaves host names empty)."],
["@not_filter","sysname","''''","Hide matching rows; same rules as @filter."],
["@not_filter_type","varchar(10)","''session''","session, program, database, login, or host."],
["@show_own_spid","bit","0","1 = include this session."],
["@show_system_spids","bit","0","1 = include system sessions and QueryInsights."],
["@get_full_inner_text","bit","0","1 = sql_text is the whole batch or module."],
["@get_outer_command","bit","0","1 = fill sql_command: EXEC [schema].[name] of the running module, or the ad hoc batch. Parameter values are not available on Fabric."],
["@sort_order","varchar(500)","''''","Output columns with ASC or DESC, e.g. [dd hh:mm:ss.mss] DESC. Empty = by start_time."],
["@destination_table","varchar(4000)","''''","Insert the rows into this table instead of returning them."],
["@return_schema","bit","0","1 = return CREATE TABLE for @destination_table in @schema; collect nothing."],
["@schema","varchar(max) OUTPUT","NULL","Receives the CREATE TABLE statement."],
["@help","bit","0","1 = show this help."]]') p
		ORDER BY CONVERT(int,p.[key])

		SELECT JSON_VALUE(c.[value],'$[0]') AS column_name, JSON_VALUE(c.[value],'$[1]') AS description
		FROM OPENJSON(N'[["dd hh:mm:ss.mss","Elapsed time of the request, or idle time."],
["session_id","Session ID."],
["sql_text","Current statement, or the last batch of an idle session."],
["login_name","Login."],
["wait_info","Wait type:ms. EDC_EXEC = running in the distributed engine."],
["CPU","Always NULL on Fabric."],
["blocking_session_id","Blocking session; NULL when not blocked. Below 0: -2 orphaned DTC, -3 deferred recovery, -4 latch owner unknown."],
["reads","Always NULL on Fabric."],
["writes","Always NULL on Fabric."],
["physical_reads","Always NULL on Fabric."],
["status","Request status, or session status when idle."],
["open_tran_count","Open transactions."],
["percent_complete","Approximate, from QueryInsights history."],
["eta_time","Approximate finish; before collection_time = slower than its last run."],
["host_name","Client host; Fabric currently leaves it empty."],
["database_name","Database."],
["program_name","Client application."],
["start_time","Request start, or idle start."],
["login_time","Login time."],
["request_id","Request ID; NULL when idle."],
["query_plan_hash","Plan hash."],
["query_hash","Query hash; matches QueryInsights."],
["collection_time","Snapshot time."],
["tran_start_time","Oldest transaction start (@get_transaction_info)."],
["locks","Locks JSON (@get_locks)."],
["implicit_tran","ON/OFF (@get_transaction_info)."],
["blocked_session_count","Blocked sessions (@find_block_leaders)."],
["additional_info","Session settings JSON (@get_additional_info)."],
["label","Query label."],
["dist_statement_id","Distributed statement ID; matches QueryInsights."],
["sql_command","Running module or ad hoc batch (@get_outer_command)."]]') c
		ORDER BY CONVERT(int,c.[key])
		RETURN
	END

	IF @error IS NOT NULL
		THROW 50000, @error, 1;

	/* @sort_order: a comma-separated list of output columns, each optionally [bracketed] and
	   followed by ASC or DESC. Only known columns are accepted, so the list cannot inject SQL.
	   SQL Server rejects a column listed twice, so only missing tie-breakers are added. */
	IF @sort_order <> ''
		EXEC sys.sp_executesql N'
		DECLARE @bad_sort_items int, @sort_items int, @distinct_sort_items int,
			@sort_has_session bit, @sort_has_request bit
		SELECT @order_by = STRING_AGG(CONVERT(nvarchar(max),
				CASE WHEN c.[value] = N''dd hh:mm:ss.mss'' THEN N''elapsed.time_ms'' ELSE QUOTENAME(c.[value]) END
				+ N'' '' + d.direction), N'','') WITHIN GROUP (ORDER BY CONVERT(int,j.[key])),
			@bad_sort_items = SUM(CASE WHEN c.[value] IS NULL THEN 1 ELSE 0 END),
			@sort_items = COUNT(*), @distinct_sort_items = COUNT(DISTINCT c.[value]),
			@sort_has_session = MAX(CASE WHEN c.[value] = N''session_id'' THEN 1 ELSE 0 END),
			@sort_has_request = MAX(CASE WHEN c.[value] = N''request_id'' THEN 1 ELSE 0 END)
		FROM OPENJSON(N''["'' + REPLACE(STRING_ESCAPE(CONVERT(nvarchar(500),@sort_order),''json''),N'','',N''","'') + N''"]'') j
		CROSS APPLY (SELECT LTRIM(RTRIM(j.[value])) AS item) i
		CROSS APPLY (SELECT
			CASE WHEN UPPER(RIGHT(i.item,5)) = N'' DESC'' THEN N''DESC'' ELSE N''ASC'' END AS direction,
			LTRIM(RTRIM(CASE WHEN UPPER(RIGHT(i.item,5)) = N'' DESC'' THEN LEFT(i.item,LEN(i.item) - 5)
				WHEN UPPER(RIGHT(i.item,4)) = N'' ASC'' THEN LEFT(i.item,LEN(i.item) - 4)
				ELSE i.item END)) AS name) d
		CROSS APPLY (SELECT CASE WHEN LEFT(d.name,1) = N''['' AND RIGHT(d.name,1) = N'']''
			THEN SUBSTRING(d.name,2,LEN(d.name) - 2) ELSE d.name END AS name) n
		LEFT JOIN OPENJSON(N''["dd hh:mm:ss.mss","session_id","sql_text","login_name","wait_info",
			"CPU","blocking_session_id","reads","writes","physical_reads","status","open_tran_count",
			"percent_complete","eta_time","host_name","database_name","program_name","start_time","login_time",
			"request_id","query_plan_hash","query_hash","collection_time","tran_start_time","locks",
			"implicit_tran","blocked_session_count","additional_info","label","dist_statement_id","sql_command"]'') c
			ON c.[value] COLLATE Latin1_General_100_CI_AS_KS_WS_SC_UTF8 = n.name COLLATE Latin1_General_100_CI_AS_KS_WS_SC_UTF8
		IF @bad_sort_items > 0 OR @order_by IS NULL OR @distinct_sort_items <> @sort_items
			THROW 50000, ''@sort_order must list distinct output columns, each optionally followed by ASC or DESC, separated by commas.'', 1;
		SET @order_by = @order_by
			+ CASE WHEN @sort_has_session = 1 THEN N'''' ELSE N'',[session_id] ASC'' END
			+ CASE WHEN @sort_has_request = 1 THEN N'''' ELSE N'',[request_id] ASC'' END',
			N'@sort_order varchar(500), @order_by nvarchar(max) OUTPUT',
			@sort_order = @sort_order, @order_by = @order_by OUTPUT

	/* Logging: rebuild the table name from its parts so it cannot inject SQL, and describe the
	   table with Fabric Warehouse types for @return_schema. */
	IF @destination_table <> '' OR @return_schema = 1
		EXEC sys.sp_executesql N'
		IF @destination_table <> ''''
		BEGIN
			IF PARSENAME(@destination_table,4) IS NOT NULL OR PARSENAME(@destination_table,1) IS NULL
				THROW 50000, ''@destination_table must be a one-, two-, or three-part table name.'', 1;
			SET @destination = COALESCE(QUOTENAME(PARSENAME(@destination_table,3)) + N''.'',N'''')
				+ COALESCE(QUOTENAME(PARSENAME(@destination_table,2)),N'''')
				+ CASE WHEN PARSENAME(@destination_table,2) IS NOT NULL OR PARSENAME(@destination_table,3) IS NOT NULL THEN N''.'' ELSE N'''' END
				+ QUOTENAME(PARSENAME(@destination_table,1))
		END
		IF @return_schema = 1
			SET @schema = ''CREATE TABLE '' + COALESCE(CONVERT(varchar(max),@destination),''<table_name>'') + '' (
	[dd hh:mm:ss.mss] varchar(30) NULL,
	[session_id] smallint NULL,
	[sql_text] varchar(max) NULL,
	[login_name] varchar(512) NULL,
	[wait_info] varchar(100) NULL,
	[CPU] bigint NULL,
	[blocking_session_id] smallint NULL,
	[reads] bigint NULL,
	[writes] bigint NULL,
	[physical_reads] bigint NULL,
	[status] varchar(30) NULL,
	[open_tran_count] int NULL,
	[percent_complete] real NULL,
	[eta_time] datetime2(3) NULL,
	[host_name] varchar(512) NULL,
	[database_name] varchar(512) NULL,
	[program_name] varchar(512) NULL,
	[start_time] datetime2(3) NULL,
	[login_time] datetime2(3) NULL,
	[request_id] int NULL,
	[query_plan_hash] varbinary(8) NULL,
	[query_hash] varbinary(8) NULL,
	[collection_time] datetime2(3) NULL,
	[tran_start_time] datetime2(3) NULL,
	[locks] varchar(max) NULL,
	[implicit_tran] varchar(3) NULL,
	[blocked_session_count] int NULL,
	[additional_info] varchar(max) NULL,
	[label] varchar(4000) NULL,
	[dist_statement_id] uniqueidentifier NULL,
	[sql_command] varchar(max) NULL
)''',
			N'@destination_table varchar(4000), @return_schema bit, @destination nvarchar(max) OUTPUT, @schema varchar(max) OUTPUT',
			@destination_table = @destination_table, @return_schema = @return_schema,
			@destination = @destination OUTPUT, @schema = @schema OUTPUT

	--@return_schema collects nothing.
	IF @return_schema = 1
		RETURN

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
			SELECT @active_hashes = JSON_ARRAYAGG(CONVERT(nvarchar(18),r.query_hash,1))
			FROM sys.dm_exec_requests r
			WHERE r.session_id <> @@SPID AND r.query_hash IS NOT NULL AND r.database_id = DB_ID()

			--Dynamic (see header): as plain SQL this made every call ~10 ms slower, and a QueryInsights
			--error would escape TRY/CATCH instead of leaving the ETA NULL.
			IF @active_hashes IS NOT NULL
				EXEC sys.sp_executesql N'
				SELECT @eta_history = JSON_ARRAYAGG(JSON_OBJECT(''query_hash'':h.query_hash,''time_ms'':h.total_elapsed_time_ms))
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
		SELECT @blocking_counts = COALESCE(JSON_ARRAYAGG(JSON_OBJECT(''blocking_session_id'':n.blocking_session_id,
			''blocked_session_count'':n.blocked_session_count)),N''[]'')
		FROM (
			SELECT blocking_session_id,COUNT(*) AS blocked_session_count
			FROM #WhoIsActive_BlockingPairs GROUP BY blocking_session_id
		) n',
			N'@blocking_counts nvarchar(max) OUTPUT',@blocking_counts = @blocking_counts OUTPUT
	END

	IF @show_sleeping_spids > 0
	BEGIN
		BEGIN TRY
			--Connection metadata requires higher permissions than basic session monitoring;
			--without them, connection details are left out.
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
				JSON_ARRAYAGG(JSON_OBJECT(''resource_type'':g.resource_type,
					''resource_id'':CONVERT(nvarchar(30),g.resource_id),
					''resource_description'':g.resource_description,
					''request_mode'':g.request_mode,''request_status'':g.request_status,
					''request_count'':g.request_count)
					ORDER BY g.resource_type,g.resource_id,g.resource_description,g.request_mode,g.request_status) AS locks
			FROM lock_groups g
			GROUP BY g.session_id,g.database_id,g.is_database_lock,g.object_id
		),
		database_locks AS (
			SELECT r.session_id,r.database_id,
				COALESCE(MAX(CASE WHEN r.is_database_lock = 1 THEN r.locks END),N''[]'') AS locks,
				COALESCE(JSON_ARRAYAGG(JSON_QUERY(CASE WHEN r.is_database_lock = 0
					THEN JSON_OBJECT(''object_id'':r.object_id,''locks'':JSON_QUERY(r.locks)) END)
					ORDER BY r.object_id),N''[]'') AS objects
			FROM resource_locks r
			GROUP BY r.session_id,r.database_id
		),
		lock_info AS (
			SELECT d.session_id,
				JSON_OBJECT(''databases'':JSON_ARRAYAGG(JSON_OBJECT(''database_id'':d.database_id,
					''database_name'':DB_NAME(d.database_id),
					''locks'':JSON_QUERY(d.locks),''objects'':JSON_QUERY(d.objects))
					ORDER BY d.database_id)) AS locks
			FROM database_locks d
			GROUP BY d.session_id
		)'

	IF @find_block_leaders = 1
		SET @ctes = @ctes + CASE WHEN @ctes = N'' THEN N'' ELSE N',' END + N'
		blocking_info AS (
			SELECT blocking_session_id,blocked_session_count
			FROM OPENJSON(@blocking_counts) WITH (blocking_session_id int,blocked_session_count int)
		)'

	--Start from nvarchar(max): concatenated literals alone are cut off at 4,000 characters.
	SET @sql = CONVERT(nvarchar(max),N'') + N'
	SELECT CASE WHEN elapsed.time_ms / 86400000 < 10 THEN ''0'' ELSE '''' END
		+ CONVERT(varchar(20),elapsed.time_ms / 86400000) + '' ''
		+ RIGHT(''0'' + CONVERT(varchar(2),(elapsed.time_ms / 3600000) % 24),2) + '':''
		+ RIGHT(''0'' + CONVERT(varchar(2),(elapsed.time_ms / 60000) % 60),2) + '':''
		+ RIGHT(''0'' + CONVERT(varchar(2),(elapsed.time_ms / 1000) % 60),2) + ''.''
		+ RIGHT(''00'' + CONVERT(varchar(3),elapsed.time_ms % 1000),3) AS [dd hh:mm:ss.mss]
		, s.session_id
		, ' + CASE WHEN @get_full_inner_text = 1 THEN N'st.text COLLATE DATABASE_DEFAULT AS sql_text' ELSE
			N'CASE WHEN r.session_id IS NULL OR r.statement_start_offset IS NULL
				OR r.statement_start_offset < 0 OR r.statement_end_offset IS NULL
				OR r.statement_start_offset % 2 <> 0 OR r.statement_end_offset < -1
				OR r.statement_start_offset >= DATALENGTH(st.text)
				OR (r.statement_end_offset <> -1 AND (
					r.statement_end_offset % 2 <> 0 OR r.statement_end_offset < r.statement_start_offset
					OR r.statement_end_offset >= DATALENGTH(st.text))) THEN st.text COLLATE DATABASE_DEFAULT
			ELSE SUBSTRING(st.text COLLATE Latin1_General_100_BIN2,(r.statement_start_offset / 2)+1,
				((CASE WHEN r.statement_end_offset = -1 THEN DATALENGTH(st.text)
					ELSE r.statement_end_offset END-r.statement_start_offset)/2)+1)
				COLLATE DATABASE_DEFAULT END AS sql_text' END + N'
		, s.login_name
		, r.wait_type + '':'' + CONVERT(varchar(20),r.wait_time) AS wait_info
		, CAST(NULL AS bigint) AS CPU
		, NULLIF(r.blocking_session_id,0) AS blocking_session_id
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
		, ' + CASE WHEN @get_outer_command = 1 THEN
			/* Fabric exposes no input buffer (sys.dm_exec_input_buffer and DBCC INPUTBUFFER are
			   unavailable) and the connection handle is the request handle, so the client batch of a
			   module call cannot be read. Name the running module instead; ad hoc batches are shown whole. */
			N'CASE WHEN st.objectid IS NOT NULL THEN N''EXEC ''
				+ CASE WHEN st.dbid <> DB_ID() THEN COALESCE(QUOTENAME(DB_NAME(st.dbid)) + N''.'',N'''') ELSE N'''' END
				+ COALESCE(QUOTENAME(OBJECT_SCHEMA_NAME(st.objectid,st.dbid)) + N''.'',N'''')
				+ COALESCE(QUOTENAME(OBJECT_NAME(st.objectid,st.dbid)),N''<object '' + CONVERT(nvarchar(20),st.objectid) + N''>'')
				ELSE st.text COLLATE DATABASE_DEFAULT END'
			ELSE N'CAST(NULL AS nvarchar(max))' END + N' AS sql_command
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
	WHERE ' + CASE WHEN @show_own_spid = 1 THEN N'1 = 1' ELSE N's.session_id <> @@SPID' END + N'
		' + CASE WHEN @show_system_spids = 1 THEN N'' ELSE N'AND s.is_user_process = 1
		AND (s.program_name IS NULL OR s.program_name <> ''QueryInsights'')' END + N'
		AND (r.session_id IS NOT NULL OR @show_sleeping_spids = 2
			OR (@show_sleeping_spids = 1 AND s.open_transaction_count > 0))'
		/* @filter / @not_filter: values are passed as parameters, never concatenated. Session IDs
		   match exactly (0 = all, as in Adam's procedure); names use LIKE, case-insensitively. */
		+ CASE WHEN @filter = N'' OR (LOWER(@filter_type) = 'session' AND TRY_CONVERT(int,@filter) = 0) THEN N''
			ELSE N'
		AND ' + CASE LOWER(@filter_type) WHEN 'session' THEN N's.session_id = TRY_CONVERT(int,@filter)'
				ELSE N'COALESCE(' + CASE LOWER(@filter_type) WHEN 'program' THEN N's.program_name'
					WHEN 'database' THEN N'DB_NAME(COALESCE(r.database_id,s.database_id))'
					WHEN 'login' THEN N's.login_name' ELSE N's.host_name' END
					+ N',N'''') COLLATE Latin1_General_100_CI_AS_KS_WS_SC_UTF8 LIKE @filter COLLATE Latin1_General_100_CI_AS_KS_WS_SC_UTF8' END END
		+ CASE WHEN @not_filter = N'' OR (LOWER(@not_filter_type) = 'session' AND TRY_CONVERT(int,@not_filter) = 0) THEN N''
			ELSE N'
		AND ' + CASE LOWER(@not_filter_type) WHEN 'session' THEN N's.session_id <> TRY_CONVERT(int,@not_filter)'
				ELSE N'COALESCE(' + CASE LOWER(@not_filter_type) WHEN 'program' THEN N's.program_name'
					WHEN 'database' THEN N'DB_NAME(COALESCE(r.database_id,s.database_id))'
					WHEN 'login' THEN N's.login_name' ELSE N's.host_name' END
					+ N',N'''') COLLATE Latin1_General_100_CI_AS_KS_WS_SC_UTF8 NOT LIKE @not_filter COLLATE Latin1_General_100_CI_AS_KS_WS_SC_UTF8' END END

	/* Fabric cannot INSERT ... EXEC or insert DMV rows into a user table directly, but it can
	   insert rows parsed from a JSON variable in the same batch. Binary hashes travel as 0x... strings. */
	SET @sql = CASE WHEN @destination IS NULL THEN N'' ELSE N'DECLARE @rows_json nvarchar(max);' END
		+ CASE WHEN @ctes = N'' THEN N'' ELSE N';WITH ' + @ctes END
		+ CASE WHEN @destination IS NULL THEN @sql + N'
	ORDER BY ' + COALESCE(@order_by,N'COALESCE(r.start_time,s.last_request_end_time,s.login_time),s.session_id,r.request_id')
		ELSE N'
	SELECT @rows_json = JSON_ARRAYAGG(JSON_OBJECT(
		''dd hh:mm:ss.mss'':x.[dd hh:mm:ss.mss],''session_id'':x.session_id,''sql_text'':x.sql_text,
		''login_name'':x.login_name,''wait_info'':x.wait_info,''CPU'':x.CPU,
		''blocking_session_id'':x.blocking_session_id,''reads'':x.reads,''writes'':x.writes,
		''physical_reads'':x.physical_reads,''status'':x.status,''open_tran_count'':x.open_tran_count,
		''percent_complete'':x.percent_complete,''eta_time'':x.eta_time,''host_name'':x.host_name,
		''database_name'':x.database_name,''program_name'':x.program_name,''start_time'':x.start_time,
		''login_time'':x.login_time,''request_id'':x.request_id,
		''query_plan_hash'':CONVERT(varchar(18),x.query_plan_hash,1),
		''query_hash'':CONVERT(varchar(18),x.query_hash,1),''collection_time'':x.collection_time,
		''tran_start_time'':x.tran_start_time,''locks'':JSON_QUERY(x.locks),''implicit_tran'':x.implicit_tran,
		''blocked_session_count'':x.blocked_session_count,''additional_info'':JSON_QUERY(x.additional_info),
		''label'':x.label,''dist_statement_id'':x.dist_statement_id,''sql_command'':x.sql_command))
	FROM (' + @sql + N'
	) x;
	IF @rows_json IS NOT NULL
		INSERT INTO ' + @destination + N' ([dd hh:mm:ss.mss],[session_id],[sql_text],[login_name],
		[wait_info],[CPU],[blocking_session_id],[reads],[writes],[physical_reads],[status],[open_tran_count],
		[percent_complete],[eta_time],[host_name],[database_name],[program_name],[start_time],[login_time],
		[request_id],[query_plan_hash],[query_hash],[collection_time],[tran_start_time],[locks],[implicit_tran],
		[blocked_session_count],[additional_info],[label],[dist_statement_id],[sql_command])
		SELECT j.[dd hh:mm:ss.mss],j.session_id,j.sql_text,j.login_name,j.wait_info,j.CPU,j.blocking_session_id,
			j.reads,j.writes,j.physical_reads,j.status,j.open_tran_count,j.percent_complete,j.eta_time,j.host_name,
			j.database_name,j.program_name,j.start_time,j.login_time,j.request_id,
			CONVERT(varbinary(8),j.query_plan_hash,1),CONVERT(varbinary(8),j.query_hash,1),j.collection_time,
			j.tran_start_time,j.locks,j.implicit_tran,j.blocked_session_count,j.additional_info,j.label,
			j.dist_statement_id,j.sql_command
		FROM OPENJSON(@rows_json) WITH ([dd hh:mm:ss.mss] varchar(30),session_id smallint,sql_text nvarchar(max),
			login_name nvarchar(128),wait_info nvarchar(100),CPU bigint,blocking_session_id smallint,reads bigint,
			writes bigint,physical_reads bigint,status nvarchar(30),open_tran_count int,percent_complete real,
			eta_time datetime2(3),host_name nvarchar(128),database_name nvarchar(128),program_name nvarchar(128),
			start_time datetime2(3),login_time datetime2(3),request_id int,query_plan_hash varchar(18),
			query_hash varchar(18),collection_time datetime2(3),tran_start_time datetime2(3),locks nvarchar(max) AS JSON,
			implicit_tran varchar(3),blocked_session_count int,additional_info nvarchar(max) AS JSON,label nvarchar(4000),
			dist_statement_id uniqueidentifier,sql_command nvarchar(max)) j' END

	SET @collection_time = GETDATE()
	EXEC sys.sp_executesql @sql,
		N'@show_sleeping_spids tinyint, @collection_time datetime, @blocking_counts nvarchar(max), @eta_history nvarchar(max),
		@filter nvarchar(128), @not_filter nvarchar(128)',
		@show_sleeping_spids = @show_sleeping_spids, @collection_time = @collection_time,
		@blocking_counts = @blocking_counts, @eta_history = @eta_history,
		@filter = @filter, @not_filter = @not_filter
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