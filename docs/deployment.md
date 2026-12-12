# Deploying to Azure

1. **Synapse dedicated SQL pool** (DW100c is enough for the sample). Run `sql/00` … `sql/10` in order, then once:
   ```sql
   EXEC etl.usp_load_dim_date '2022-01-01', '2026-12-31';
   ```
2. **ADLS Gen2**: container with `landing/policy_admin`, `landing/finance`, `landing/claims`, `landing/reference`.
   Upload the CSVs from `data/sample/day1` (and later `day2`) into the matching folders. Grant the pool's managed identity (for `COPY INTO`)
   and the factory's identity *Storage Blob Data Reader*.
3. **Key Vault**: secret `synapse-dw-connection-string`; grant the factory identity `get` on secrets.
4. **Data Factory**: create `ls_keyvault`, `ls_adls_landing`, `ls_synapse_dw`, the datasets, `pl_load_insurance_dw` and trigger `tr_daily_0200_utc`
   from `adf/` (Git integration, or the JSON import in ADF Studio). Replace `<storageaccount>`, `<container>`, `<your-keyvault-name>`.
5. **Run**: trigger the pipeline for `day1`, check `dq.check_results` and `dq.rejected_rows`, then upload `day2` files and run again to see SCD2
   versions appear (`SELECT * FROM dw.dim_policyholder WHERE policyholder_id = 'PH000011'`).
6. **Power BI**: follow `powerbi/README.md`.

Clean-up: pause or delete the pool when you finish; a running dedicated pool is billed by the hour.
