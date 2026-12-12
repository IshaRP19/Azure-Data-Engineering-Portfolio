-- Performance-tuning toolkit for the dedicated SQL pool. These are the techniques; the MEASURED before/after numbers belong in
-- docs/performance_results.md and have to come from your own pool (none are claimed here).
-- Workflow: label the query -> run -> read timings from the DMV -> change one thing -> repeat.

-- ============================================================ 0. measuring: label queries and read the DMVs
SELECT f.product_key, SUM(f.paid_amount) AS paid
FROM dw.fact_premiums AS f
GROUP BY f.product_key
OPTION (LABEL = 'perf:collection_by_product');

SELECT TOP 20 request_id, [label], status, submit_time, start_time, end_time, total_elapsed_time, command
FROM sys.dm_pdw_exec_requests
WHERE [label] LIKE 'perf:%'
ORDER BY submit_time DESC;

-- steps of one request: look for ShuffleMoveOperation / BroadcastMoveOperation (data movement) and long row counts
-- SELECT * FROM sys.dm_pdw_request_steps WHERE request_id = 'QID####' ORDER BY step_index;

-- ============================================================ 1. statistics (the optimizer's only source of cardinality)
CREATE STATISTICS st_prem_date_key      ON dw.fact_premiums (date_key);
CREATE STATISTICS st_prem_policy_no     ON dw.fact_premiums (policy_no);
CREATE STATISTICS st_prem_product_key   ON dw.fact_premiums (product_key);
CREATE STATISTICS st_claims_date_key    ON dw.fact_claims (date_key);
CREATE STATISTICS st_dimph_bk_range     ON dw.dim_policyholder (policyholder_id, effective_from, effective_to);  -- point-in-time join
UPDATE STATISTICS dw.fact_premiums;          -- after every large load (add as the last step of the daily job)

-- ============================================================ 2. distribution: check for skew and for data movement
-- DBCC PDW_SHOWSPACEUSED('dw.fact_premiums');     -- rows per distribution; a very uneven spread = bad hash key
-- Good key: high cardinality, even, used in joins/GROUP BY (policy_no). Bad: a date, a status, a nullable column.

-- ============================================================ 3. columnstore health: rowgroups should be close to 1M rows
SELECT t.name AS table_name, rg.state_desc, COUNT(*) AS rowgroups, AVG(rg.total_rows) AS avg_rows,
       SUM(CASE WHEN rg.total_rows < 100000 THEN 1 ELSE 0 END) AS tiny_rowgroups
FROM sys.dm_pdw_nodes_db_column_store_row_group_physical_stats AS rg
JOIN sys.pdw_nodes_tables AS nt ON rg.object_id = nt.object_id AND rg.pdw_node_id = nt.pdw_node_id AND rg.distribution_id = nt.distribution_id
JOIN sys.pdw_table_mappings AS tm ON nt.name = tm.physical_name
JOIN sys.tables AS t ON tm.object_id = t.object_id
WHERE t.name LIKE 'fact_%'
GROUP BY t.name, rg.state_desc;
-- many tiny / open rowgroups after trickle loads:   ALTER INDEX ALL ON dw.fact_premiums REORGANIZE;  (REBUILD for heavy fragmentation)

-- ============================================================ 4. partitioning (only pays off at large scale)
-- Rule of thumb: ~60M+ rows per distribution-partition-set before partitions help columnstore (each partition x 60 distributions
-- needs ~1M rows per rowgroup). At the demo scale (a few thousand to ~5M rows) do NOT partition. Variant for large volumes:
CREATE TABLE dw.fact_premiums_part
WITH (
    DISTRIBUTION = HASH(policy_no),
    CLUSTERED COLUMNSTORE INDEX,
    PARTITION (date_key RANGE RIGHT FOR VALUES (20230101, 20240101, 20250101, 20260101))   -- yearly; sliding window by SPLIT/SWITCH
) AS
SELECT * FROM dw.fact_premiums;

-- ============================================================ 5. pre-aggregation: materialized view for the dashboard grain
CREATE MATERIALIZED VIEW dw.mv_premium_by_month_product
WITH (DISTRIBUTION = HASH(product_key))
AS
SELECT d.fiscal_year, d.month_number, f.product_key,
       SUM(f.due_amount) AS due_amount, SUM(f.paid_amount) AS paid_amount, COUNT_BIG(*) AS invoices
FROM dw.fact_premiums AS f
JOIN dw.dim_date AS d ON d.date_key = f.date_key
GROUP BY d.fiscal_year, d.month_number, f.product_key;

-- ============================================================ 6. result-set caching for repeated BI queries (run in master)
-- ALTER DATABASE <pool> SET RESULT_SET_CACHING ON;

-- ============================================================ 7. workload management: keep BI separate from loads
-- CREATE WORKLOAD GROUP wg_bi WITH (MIN_PERCENTAGE_RESOURCE = 30, CAP_PERCENTAGE_RESOURCE = 60, REQUEST_MIN_RESOURCE_GRANT_PERCENT = 3);
-- CREATE WORKLOAD CLASSIFIER wc_bi WITH (WORKLOAD_GROUP = 'wg_bi', MEMBERNAME = 'powerbi_reader');

-- ============================================================ 8. query-plan checklist (what to look at in the estimated plan)
-- EXPLAIN WITH_RECOMMENDATIONS SELECT ... ;   -- shows moves and index/statistics recommendations
-- * ShuffleMove on the big fact -> join/GROUP BY not on the distribution key, or stale statistics
-- * BroadcastMove of a dimension -> dimension not REPLICATE-ed (or the replicated cache is stale after a load)
-- * Join on VARCHAR keys -> prefer INT surrogate keys (all fact FKs here are INT)
-- * Functions on filter columns (WHERE YEAR(date) = ...) -> filter on date_key ranges instead (sargable, segment elimination)
-- * SELECT * on columnstore -> select only needed columns
