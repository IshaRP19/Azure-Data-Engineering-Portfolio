-- Example loads from ADLS Gen2 into staging with COPY INTO (what the ADF copy activity runs per feed).
-- <storageaccount> / <container> are placeholders. The pool's managed identity needs "Storage Blob Data Reader" on the account;
-- no keys or SAS tokens are stored in this repository.

TRUNCATE TABLE stg.premiums;
COPY INTO stg.premiums
FROM 'https://<storageaccount>.dfs.core.windows.net/<container>/landing/finance/premiums.csv'
WITH (
    FILE_TYPE = 'CSV',
    FIRSTROW = 2,
    FIELDTERMINATOR = ',',
    ROWTERMINATOR = '0x0A',
    ENCODING = 'UTF8',
    CREDENTIAL = (IDENTITY = 'Managed Identity')
);

-- Same statement per feed; ADF substitutes the folder, file name and target table from etl.feed_control.
