# Sample output

Produced by `python scripts/run_local_warehouse.py --publish docs/sample_output` on the synthetic files in `data/sample/`
(pandas reference implementation of the warehouse; all data is fake).

| File | Content |
|---|---|
| `rejected_fact_*.csv` | source rows refused by validation, with the rule(s) they broke (`reject_reasons`) |
| `sample_scd2_history.csv` | policyholders with more than one dimension version: validity interval per version |
| `kpi_premium_collection.csv` | premium due vs collected by fiscal year and product category |
| `kpi_renewal_persistency.csv` | renewals due vs renewed by fiscal year and renewal year |
| `kpi_claims.csv` | claims count / amounts / approval rate |
| `kpi_top_agents.csv` | top 20 agents by premium collected |
