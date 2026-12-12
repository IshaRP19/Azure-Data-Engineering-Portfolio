-- Populates dw.dim_date for a date range (idempotent). Recursive CTEs are not available in a dedicated pool,
-- so a number series is built from a catalog view cross join.
CREATE PROCEDURE etl.usp_load_dim_date @start_date DATE, @end_date DATE
AS
BEGIN
    SET NOCOUNT ON;

    IF NOT EXISTS (SELECT 1 FROM dw.dim_date WHERE date_key = -1)
        INSERT INTO dw.dim_date VALUES (-1, NULL, 0, 0, 0, 'Unknown', 0, 0, 0, 'Unknown', 0);

    INSERT INTO dw.dim_date
    SELECT  CAST(CONVERT(CHAR(8), d.dt, 112) AS INT),
            d.dt,
            YEAR(d.dt), DATEPART(QUARTER, d.dt), MONTH(d.dt), DATENAME(MONTH, d.dt), DAY(d.dt),
            ((DATEPART(WEEKDAY, d.dt) + @@DATEFIRST - 2) % 7) + 1,                       -- 1 = Monday regardless of DATEFIRST
            CASE WHEN ((DATEPART(WEEKDAY, d.dt) + @@DATEFIRST - 2) % 7) + 1 >= 6 THEN 1 ELSE 0 END,
            CONCAT('FY', CASE WHEN MONTH(d.dt) >= 4 THEN YEAR(d.dt) ELSE YEAR(d.dt) - 1 END, '-',
                   RIGHT(CAST(CASE WHEN MONTH(d.dt) >= 4 THEN YEAR(d.dt) + 1 ELSE YEAR(d.dt) END AS VARCHAR(4)), 2)),
            ((MONTH(d.dt) + 8) % 12) / 3 + 1
    FROM (
        SELECT TOP (DATEDIFF(DAY, @start_date, @end_date) + 1)
               DATEADD(DAY, ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) - 1, @start_date) AS dt
        FROM sys.all_columns a CROSS JOIN sys.all_columns b
    ) AS d
    WHERE NOT EXISTS (SELECT 1 FROM dw.dim_date x WHERE x.date_key = CAST(CONVERT(CHAR(8), d.dt, 112) AS INT));
END;
GO
-- EXEC etl.usp_load_dim_date '2022-01-01', '2026-12-31';
