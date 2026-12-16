/*
A02 - CropCare / MSAL product catalogue (CompanyCode 1070)
Source: TB_PriceMaster. Read-only business data; creates ONE new stored procedure.
Run only on development/test SQL Server after code review and backup policy checks.
Does NOT modify existing MASL / MHZPC stored procedures or business tables.

IMPORTANT: This is catalogue metadata, NOT a product availability / pricing API.
- One row per normalized Material_Number.
- No customer-specific price. Condition_Amount deliberately NULL.
- SAP pricing deletion flag is NOT treated as product-master deletion status.
- An image is optional. A matching image is used only when ProductName exactly
  matches the existing Variety label; broader material-to-image mapping remains TBD.
- Inventory, conversion eligibility and customer eligibility remain separate tasks.
*/

CREATE OR ALTER PROCEDURE dbo.GetAllProductOffering_MSAL
    @CompanyCode BIGINT,
    @PageNumber INT = 1,
    @PageSize INT = 20,
    @Search NVARCHAR(100) = NULL,
    @Category NVARCHAR(40) = NULL
AS
BEGIN
    SET NOCOUNT ON;

    IF @CompanyCode <> 1070
        THROW 51070, 'This catalogue procedure is restricted to CompanyCode 1070.', 1;

    IF @PageNumber IS NULL OR @PageNumber < 1 SET @PageNumber = 1;
    IF @PageSize IS NULL OR @PageSize < 1 SET @PageSize = 20;
    IF @PageSize > 100 SET @PageSize = 100;

    DECLARE @Term NVARCHAR(100) = NULLIF(LTRIM(RTRIM(@Search)), N'');
    DECLARE @CategoryFilter NVARCHAR(40) = NULLIF(LTRIM(RTRIM(@Category)), N'');

    ;WITH Ranked AS
    (
        SELECT
            PM.CompanyCode,
            PM.Material_Number,
            PM.Material_Description,
            PM.Crop,
            PM.Variety,
            PM.Stage,
            PM.Grade,
            PM.Unit_Of_Measurement,
            PM.PackSize,
            PM.Division,
            PM.ImagePath,
            ROW_NUMBER() OVER
            (
                PARTITION BY UPPER(LTRIM(RTRIM(PM.Material_Number)))
                ORDER BY
                    CASE WHEN UPPER(ISNULL(LTRIM(RTRIM(PM.Deletion_Indicator)), '')) = 'X'
                         THEN 1 ELSE 0 END,
                    CASE WHEN NULLIF(LTRIM(RTRIM(PM.Crop)), '') IS NOT NULL
                               AND UPPER(LTRIM(RTRIM(PM.Crop))) <> 'UNKNOWN'
                         THEN 0 ELSE 1 END,
                    CASE WHEN NULLIF(LTRIM(RTRIM(PM.Variety)), '') IS NOT NULL
                         THEN 0 ELSE 1 END,
                    PM.Id DESC
            ) AS RowNum
        FROM dbo.TB_PriceMaster PM
        WHERE PM.CompanyCode = 1070
          AND PM.SalesOrganisation = 'MCPL'
          AND NULLIF(LTRIM(RTRIM(PM.Material_Number)), '') IS NOT NULL
    )
    SELECT
        R.CompanyCode,
        LTRIM(RTRIM(R.Material_Number)) AS Material_Number,
        R.Material_Description,
        R.Crop,
        COALESCE(NULLIF(LTRIM(RTRIM(R.Variety)), ''),
                 NULLIF(LTRIM(RTRIM(R.Material_Description)), ''),
                 LTRIM(RTRIM(R.Material_Number))) AS Variety,
        R.Stage,
        R.Grade,
        R.Unit_Of_Measurement,
        COALESCE(NULLIF(LTRIM(RTRIM(R.ImagePath)), ''), IMG.APIURL) AS ImagePath,
        CAST(NULL AS DECIMAL(18,2)) AS Condition_Amount,
        R.PackSize,
        R.Division
    INTO #Catalogue
    FROM Ranked R
    OUTER APPLY
    (
        SELECT TOP (1) PI.APIURL
        FROM dbo.TB_ProductImages PI
        WHERE PI.CompanyCode = 1070
          AND NULLIF(LTRIM(RTRIM(PI.APIURL)), '') IS NOT NULL
          AND NULLIF(LTRIM(RTRIM(R.Variety)), '') IS NOT NULL
          AND LTRIM(RTRIM(PI.ProductName)) = LTRIM(RTRIM(R.Variety))
        ORDER BY PI.ProductId DESC
    ) IMG
    WHERE R.RowNum = 1
      AND (
          @Term IS NULL
          OR R.Material_Number LIKE '%' + @Term + '%'
          OR R.Material_Description LIKE '%' + @Term + '%'
          OR R.Variety LIKE '%' + @Term + '%'
      )
      AND (@CategoryFilter IS NULL OR LTRIM(RTRIM(R.Crop)) = @CategoryFilter);

    SELECT
        CompanyCode,
        Material_Number,
        Material_Description,
        Crop,
        Variety,
        Stage,
        Grade,
        Unit_Of_Measurement,
        ImagePath,
        Condition_Amount,
        PackSize,
        Division
    FROM #Catalogue
    ORDER BY
        CASE WHEN NULLIF(LTRIM(RTRIM(Crop)), '') IS NULL THEN 1 ELSE 0 END,
        Crop,
        Variety,
        Material_Number
    OFFSET (CONVERT(BIGINT, @PageNumber - 1) * @PageSize) ROWS
    FETCH NEXT @PageSize ROWS ONLY;

    SELECT COUNT(1) AS TotalRecords FROM #Catalogue;
END;
GO

-- TEST after creation (run separately if preferred)
-- Expected from the latest user-provided snapshot: ~471 total materials,
-- but the live result depends on the database state and MCPL filtering.
EXEC dbo.GetAllProductOffering_MSAL
     @CompanyCode = 1070,
     @PageNumber = 1,
     @PageSize = 20,
     @Search = NULL,
     @Category = NULL;
GO

-- Optional search test
-- EXEC dbo.GetAllProductOffering_MSAL 1070, 1, 20, N'AARTILO', NULL;
-- Optional category test
-- EXEC dbo.GetAllProductOffering_MSAL 1070, 1, 20, NULL, N'Insecticide';
