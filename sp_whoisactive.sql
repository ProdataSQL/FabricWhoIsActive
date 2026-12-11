/****** Object:  StoredProcedure [dbo].[sp_whoisactive]    Version: 2.1.0 (unreleased) ******/
SET ANSI_NULLS ON
GO

SET QUOTED_IDENTIFIER ON
GO
/*********************************************************************************************
Fabric sp_whoisactive by Bob Duffy. bob@prodata.ie

Version: 2.1.0 (unreleased)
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

	IF @help = 1
	BEGIN
		SELECT p.parameter, p.data_type, p.default_value, p.description
		FROM (VALUES
			(1,N'@show_sleeping_spids',N'tinyint',N'1',N'0 = active requests only; 1 = also idle sessions with an open transaction; 2 = all user sessions.'),
			(2,N'@get_transaction_info',N'bit',N'0',N'1 = fill tran_start_time and implicit_tran.'),
			(3,N'@get_locks',N'bit',N'0',N'1 = fill locks with JSON grouped by database, object, and lock.'),
			(4,N'@find_block_leaders',N'bit',N'0',N'1 = fill blocked_session_count with direct and indirect blocked sessions.'),
			(5,N'@get_additional_info',N'bit',N'0',N'1 = fill additional_info with session settings as JSON.'),
			(6,N'@get_eta',N'bit',N'1',N'1 = estimate percent_complete and eta_time from QueryInsights history (approximate). 0 = skip the lookup.'),
			(7,N'@filter',N'sysname',N'''''',N'Show only rows matching this value. Session IDs are exact (0 or empty = all); other types accept % and _ wildcards, case-insensitive.'),
			(8,N'@filter_type',N'varchar(10)',N'''session''',N'What @filter matches: session, program, database, login, or host.'),
			(9,N'@not_filter',N'sysname',N'''''',N'Hide rows matching this value, with the same rules as @filter.'),
			(10,N'@not_filter_type',N'varchar(10)',N'''session''',N'What @not_filter matches: session, program, database, login, or host.'),
			(11,N'@show_own_spid',N'bit',N'0',N'1 = include the session running this procedure.'),
			(12,N'@show_system_spids',N'bit',N'0',N'1 = include system sessions and the QueryInsights application.'),
			(13,N'@get_full_inner_text',N'bit',N'0',N'1 = sql_text shows the whole batch or module instead of the current statement.'),
			(14,N'@get_outer_command',N'bit',N'0',N'1 = fill sql_command: EXEC [schema].[name] when a procedure or other module is running, otherwise the whole batch. Fabric does not expose the parameter values a module was called with.'),
			(15,N'@sort_order',N'varchar(500)',N'''''',N'Comma-separated output columns with optional ASC or DESC, for example ''[blocked_session_count] DESC, [start_time] ASC''. Empty = by start_time.'),
			(16,N'@destination_table',N'varchar(4000)',N'''''',N'Insert the rows into this table (one-, two-, or three-part name) instead of returning them. Create the table with @return_schema.'),
			(17,N'@return_schema',N'bit',N'0',N'1 = collect nothing; return a CREATE TABLE statement for @destination_table in @schema.'),
			(18,N'@schema',N'varchar(max) OUTPUT',N'NULL',N'Receives the CREATE TABLE statement when @return_schema = 1.'),
			(19,N'@help',N'bit',N'0',N'1 = show this help and the output columns, then stop.')
		) p(ordinal,parameter,data_type,default_value,description)
		ORDER BY p.ordinal

		SELECT c.column_name, c.description
		FROM (VALUES
			(1,N'dd hh:mm:ss.mss',N'Elapsed time of the active request, or idle time since the last request ended.'),
			(2,N'session_id',N'Session ID.'),
			(3,N'sql_text',N'Current statement of the active request, or the last batch of an idle session.'),
			(4,N'login_name',N'Login of the session.'),
			(5,N'wait_info',N'Current wait type and wait time in ms. EDC_EXEC = executing in the distributed engine.'),
			(6,N'CPU',N'Always NULL: Fabric front-end CPU does not measure query cost.'),
			(7,N'blocking_session_id',N'Session blocking this request.'),
			(8,N'reads',N'Always NULL on Fabric.'),
			(9,N'writes',N'Always NULL on Fabric.'),
			(10,N'physical_reads',N'Always NULL on Fabric.'),
			(11,N'status',N'Request status, or session status when idle.'),
			(12,N'open_tran_count',N'Open transactions in the session.'),
			(13,N'percent_complete',N'Approximate progress from QueryInsights history (estimate, not a measurement).'),
			(14,N'eta_time',N'Approximate finish time. Earlier than collection_time = running longer than its last successful run.'),
			(15,N'host_name',N'Client host name.'),
			(16,N'database_name',N'Database of the request, or of the session when idle.'),
			(17,N'program_name',N'Client application name.'),
			(18,N'start_time',N'Request start time, or when the session became idle.'),
			(19,N'login_time',N'Session login time.'),
			(20,N'request_id',N'Request ID, NULL when idle.'),
			(21,N'query_plan_hash',N'Query plan hash of the active request.'),
			(22,N'query_hash',N'Query hash of the active request; matches QueryInsights.'),
			(23,N'collection_time',N'When this snapshot was taken.'),
			(24,N'tran_start_time',N'Begin time of the oldest visible transaction (@get_transaction_info = 1).'),
			(25,N'locks',N'Locks as JSON (@get_locks = 1).'),
			(26,N'implicit_tran',N'ON or OFF for implicit transactions (@get_transaction_info = 1).'),
			(27,N'blocked_session_count',N'Sessions blocked directly or indirectly (@find_block_leaders = 1).'),
			(28,N'additional_info',N'Session settings and command type as JSON (@get_additional_info = 1).'),
			(29,N'label',N'Native query label (OPTION (LABEL = ...)).'),
			(30,N'dist_statement_id',N'Distributed statement ID; matches QueryInsights.'),
			(31,N'sql_command',N'EXEC [schema].[name] of the running module, or the whole ad hoc batch (@get_outer_command = 1).')
		) c(ordinal,column_name,description)
		ORDER BY c.ordinal
		RETURN
	END

	IF @show_sleeping_spids IS NULL OR @show_sleeping_spids NOT IN (0,1,2)
		THROW 50000, '@show_sleeping_spids must be 0, 1, or 2.', 1;
	IF @get_transaction_info IS NULL OR @get_locks IS NULL
		OR @find_block_leaders IS NULL OR @get_additional_info IS NULL OR @get_eta IS NULL
		OR @show_own_spid IS NULL OR @show_system_spids IS NULL OR @get_full_inner_text IS NULL
		OR @get_outer_command IS NULL OR @return_schema IS NULL OR @help IS NULL
		THROW 50000, 'Diagnostic flags cannot be NULL.', 1;
	IF @filter IS NULL OR @not_filter IS NULL OR @sort_order IS NULL OR @destination_table IS NULL
		THROW 50000, '@filter, @not_filter, @sort_order, and @destination_table cannot be NULL; use an empty string.', 1;
	IF @filter_type IS NULL OR LOWER(@filter_type) NOT IN ('session','program','database','login','host')
		OR @not_filter_type IS NULL OR LOWER(@not_filter_type) NOT IN ('session','program','database','login','host')
		THROW 50000, '@filter_type and @not_filter_type must be session, program, database, login, or host.', 1;
	IF (LOWER(@filter_type) = 'session' AND @filter <> N'' AND TRY_CONVERT(int,@filter) IS NULL)
		OR (LOWER(@not_filter_type) = 'session' AND @not_filter <> N'' AND TRY_CONVERT(int,@not_filter) IS NULL)
		THROW 50000, 'A session filter must be a session ID.', 1;

	/* Output columns, in order. Used to validate @sort_order and to build the logging schema. */
	DECLARE @columns nvarchar(max) = N'["dd hh:mm:ss.mss","session_id","sql_text","login_name","wait_info",
		"CPU","blocking_session_id","reads","writes","physical_reads","status","open_tran_count",
		"percent_complete","eta_time","host_name","database_name","program_name","start_time","login_time",
		"request_id","query_plan_hash","query_hash","collection_time","tran_start_time","locks",
		"implicit_tran","blocked_session_count","additional_info","label","dist_statement_id","sql_command"]'

	/* @sort_order: a comma-separated list of output columns, each optionally [bracketed] and
	   followed by ASC or DESC. Only known columns are accepted, so the list cannot inject SQL. */
	DECLARE @order_by nvarchar(max)
	IF LTRIM(RTRIM(@sort_order)) <> ''
	BEGIN
		DECLARE @bad_sort_items int, @sort_items int, @distinct_sort_items int,
			@sort_has_session bit, @sort_has_request bit
		SELECT @order_by = STRING_AGG(CONVERT(nvarchar(max),
				CASE WHEN c.[value] = N'dd hh:mm:ss.mss' THEN N'elapsed.time_ms' ELSE QUOTENAME(c.[value]) END
				+ N' ' + d.direction), N',') WITHIN GROUP (ORDER BY CONVERT(int,j.[key])),
			@bad_sort_items = SUM(CASE WHEN c.[value] IS NULL THEN 1 ELSE 0 END),
			@sort_items = COUNT(*), @distinct_sort_items = COUNT(DISTINCT c.[value]),
			@sort_has_session = MAX(CASE WHEN c.[value] = N'session_id' THEN 1 ELSE 0 END),
			@sort_has_request = MAX(CASE WHEN c.[value] = N'request_id' THEN 1 ELSE 0 END)
		FROM OPENJSON(N'["' + REPLACE(STRING_ESCAPE(CONVERT(nvarchar(500),@sort_order),'json'),N',',N'","') + N'"]') j
		CROSS APPLY (SELECT LTRIM(RTRIM(j.[value])) AS item) i
		CROSS APPLY (SELECT
			CASE WHEN UPPER(RIGHT(i.item,5)) = N' DESC' THEN N'DESC' ELSE N'ASC' END AS direction,
			LTRIM(RTRIM(CASE WHEN UPPER(RIGHT(i.item,5)) = N' DESC' THEN LEFT(i.item,LEN(i.item) - 5)
				WHEN UPPER(RIGHT(i.item,4)) = N' ASC' THEN LEFT(i.item,LEN(i.item) - 4)
				ELSE i.item END)) AS name) d
		CROSS APPLY (SELECT CASE WHEN LEFT(d.name,1) = N'[' AND RIGHT(d.name,1) = N']'
			THEN SUBSTRING(d.name,2,LEN(d.name) - 2) ELSE d.name END AS name) n
		LEFT JOIN OPENJSON(@columns) c
			ON c.[value] COLLATE Latin1_General_100_CI_AS_KS_WS_SC_UTF8 = n.name COLLATE Latin1_General_100_CI_AS_KS_WS_SC_UTF8
		IF @bad_sort_items > 0 OR @order_by IS NULL OR @distinct_sort_items <> @sort_items
			THROW 50000, '@sort_order must list distinct output columns, each optionally followed by ASC or DESC, separated by commas.', 1;
		--Stable ties: SQL Server rejects a column listed twice, so add only the keys not already given.
		SET @order_by = @order_by
			+ CASE WHEN @sort_has_session = 1 THEN N'' ELSE N',[session_id] ASC' END
			+ CASE WHEN @sort_has_request = 1 THEN N'' ELSE N',[request_id] ASC' END
	END

	/* Logging target: rebuild the name from its parts so it cannot inject SQL. */
	DECLARE @destination nvarchar(max)
	IF LTRIM(RTRIM(@destination_table)) <> ''
	BEGIN
		IF PARSENAME(@destination_table,4) IS NOT NULL OR PARSENAME(@destination_table,1) IS NULL
			THROW 50000, '@destination_table must be a one-, two-, or three-part table name.', 1;
		SET @destination = COALESCE(QUOTENAME(PARSENAME(@destination_table,3)) + N'.',N'')
			+ COALESCE(QUOTENAME(PARSENAME(@destination_table,2)),N'')
			+ CASE WHEN PARSENAME(@destination_table,2) IS NOT NULL OR PARSENAME(@destination_table,3) IS NOT NULL THEN N'.' ELSE N'' END
			+ QUOTENAME(PARSENAME(@destination_table,1))
	END

	/* @return_schema: describe a logging table using Fabric Warehouse types, and collect nothing. */
	IF @return_schema = 1
	BEGIN
		SET @schema = 'CREATE TABLE ' + COALESCE(CONVERT(varchar(max),@destination),'<table_name>') + ' (
	[dd hh:mm:ss.mss] varchar(30) NULL,
	[session_id] smallint NULL,
	[sql_text] varchar(max) NULL,
	[login_name] varchar(128) NULL,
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
	[host_name] varchar(128) NULL,
	[database_name] varchar(128) NULL,
	[program_name] varchar(128) NULL,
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
)'
		RETURN
	END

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

	/* @filter / @not_filter: values are passed as parameters, never concatenated. Session IDs
	   match exactly (0 = all, as in Adam's procedure); names use LIKE, case-insensitively. */
	DECLARE @filter_sql nvarchar(max) = N''
	DECLARE @filter_session int = CASE WHEN LOWER(@filter_type) = 'session' THEN TRY_CONVERT(int,NULLIF(@filter,N'')) END
	DECLARE @not_filter_session int = CASE WHEN LOWER(@not_filter_type) = 'session' THEN TRY_CONVERT(int,NULLIF(@not_filter,N'')) END
	IF @filter <> N'' AND COALESCE(@filter_session,-1) <> 0
		SET @filter_sql = @filter_sql + N'
		AND ' + CASE LOWER(@filter_type) WHEN 'session' THEN N's.session_id = @filter_session'
			ELSE N'COALESCE(' + CASE LOWER(@filter_type) WHEN 'program' THEN N's.program_name'
				WHEN 'database' THEN N'DB_NAME(COALESCE(r.database_id,s.database_id))'
				WHEN 'login' THEN N's.login_name' ELSE N's.host_name' END
				+ N',N'''') COLLATE Latin1_General_100_CI_AS_KS_WS_SC_UTF8 LIKE @filter COLLATE Latin1_General_100_CI_AS_KS_WS_SC_UTF8' END
	IF @not_filter <> N'' AND COALESCE(@not_filter_session,-1) <> 0
		SET @filter_sql = @filter_sql + N'
		AND ' + CASE LOWER(@not_filter_type) WHEN 'session' THEN N's.session_id <> @not_filter_session'
			ELSE N'COALESCE(' + CASE LOWER(@not_filter_type) WHEN 'program' THEN N's.program_name'
				WHEN 'database' THEN N'DB_NAME(COALESCE(r.database_id,s.database_id))'
				WHEN 'login' THEN N's.login_name' ELSE N's.host_name' END
				+ N',N'''') COLLATE Latin1_General_100_CI_AS_KS_WS_SC_UTF8 NOT LIKE @not_filter COLLATE Latin1_General_100_CI_AS_KS_WS_SC_UTF8' END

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
			OR (@show_sleeping_spids = 1 AND s.open_transaction_count > 0))' + @filter_sql

	IF @destination IS NULL
		SET @sql = @sql + N'
	ORDER BY ' + COALESCE(@order_by,N'COALESCE(r.start_time,s.last_request_end_time,s.login_time),s.session_id,r.request_id')
	ELSE
		/* Fabric cannot INSERT ... EXEC or insert DMV rows into a user table directly, but it can
		   insert rows parsed from a JSON variable. Binary hashes travel as 0x... strings. */
		SET @sql = N'
	SELECT @rows_json = N''['' + STRING_AGG(CONVERT(nvarchar(max),JSON_OBJECT(
		''dd hh:mm:ss.mss'':x.[dd hh:mm:ss.mss],''session_id'':x.session_id,''sql_text'':x.sql_text,
		''login_name'':x.login_name,''wait_info'':x.wait_info,''CPU'':x.CPU,
		''blocking_session_id'':x.blocking_session_id,''reads'':x.reads,''writes'':x.writes,
		''physical_reads'':x.physical_reads,''status'':x.status,''open_tran_count'':x.open_tran_count,
		''percent_complete'':x.percent_complete,''eta_time'':x.eta_time,''host_name'':x.host_name,
		''database_name'':x.database_name,''program_name'':x.program_name,''start_time'':x.start_time,
		''login_time'':x.login_time,''request_id'':x.request_id,
		''query_plan_hash'':CONVERT(varchar(18),x.query_plan_hash,1),
		''query_hash'':CONVERT(varchar(18),x.query_hash,1),''collection_time'':x.collection_time,
		''tran_start_time'':x.tran_start_time,''locks'':x.locks,''implicit_tran'':x.implicit_tran,
		''blocked_session_count'':x.blocked_session_count,''additional_info'':x.additional_info,
		''label'':x.label,''dist_statement_id'':x.dist_statement_id,''sql_command'':x.sql_command)),N'','') + N'']''
	FROM (' + @sql + N'
	) x'
	SET @sql = CASE WHEN @ctes = N'' THEN N'' ELSE N';WITH ' + @ctes END + @sql

	DECLARE @rows_json nvarchar(max)
	SET @collection_time = GETDATE()
	EXEC sys.sp_executesql @sql,
		N'@show_sleeping_spids tinyint, @collection_time datetime, @blocking_counts nvarchar(max), @eta_history nvarchar(max),
		@filter nvarchar(128), @not_filter nvarchar(128), @filter_session int, @not_filter_session int, @rows_json nvarchar(max) OUTPUT',
		@show_sleeping_spids = @show_sleeping_spids, @collection_time = @collection_time,
		@blocking_counts = @blocking_counts, @eta_history = @eta_history,
		@filter = @filter, @not_filter = @not_filter, @filter_session = @filter_session,
		@not_filter_session = @not_filter_session, @rows_json = @rows_json OUTPUT

	IF @destination IS NOT NULL AND @rows_json IS NOT NULL
	BEGIN
		SET @sql = N'INSERT INTO ' + @destination + N' ([dd hh:mm:ss.mss],[session_id],[sql_text],[login_name],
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
		query_hash varchar(18),collection_time datetime2(3),tran_start_time datetime2(3),locks nvarchar(max),
		implicit_tran varchar(3),blocked_session_count int,additional_info nvarchar(max),label nvarchar(4000),
		dist_statement_id uniqueidentifier,sql_command nvarchar(max)) j'
		EXEC sys.sp_executesql @sql, N'@rows_json nvarchar(max)', @rows_json = @rows_json
	END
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