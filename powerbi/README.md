# Power BI

No `.pbix` is committed (binary, and it would hold a connection to a real workspace). Rebuild the report in ~15 minutes:

1. **Get data** → *Azure Synapse Analytics SQL* → server `<workspace>.sql.azuresynapse.net`, database `<pool>`; Import mode for the
   demo (DirectQuery works with the materialized view in `sql/09_performance_tuning.sql`).
2. Import `dw.dim_*`, `dw.fact_*` (or the `dw.vw_*` reporting views).
3. Relationships (all many-to-one, single direction): `fact_*.date_key → dim_date.date_key`, `policyholder_key → dim_policyholder.policyholder_sk`,
   `agent_key → dim_agent.agent_sk`, `product_key → dim_product.product_sk`, `branch_key → dim_branch.branch_sk`,
   `channel_key → dim_channel.channel_sk`. Mark `dim_date` as the date table.
4. Paste the measures from [`measures.dax`](measures.dax).
5. Suggested pages: *Premium collection* (collected vs due, late %, YoY), *Persistency* (13th-month renewal rate by product/region),
   *Claims* (approval rate, amounts by type), *Agent performance* (top agents, tier, branch).
6. Row-level security (optional): role filtering `dim_branch[region]` by `USERPRINCIPALNAME()` through a small mapping table.

Add screenshots of your own report to `docs/images/` and link them from the README as proof of the finished dashboards.
