USE [SalesOrderProd];
GO

SET ANSI_NULLS ON
GO

SET QUOTED_IDENTIFIER ON
GO

ALTER PROCEDURE [dbo].[GetCustomerCodesByMaterial_A860]
    @CompanyCode BIGINT,
    @MaterialDescription NVARCHAR(200)
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @md_lower NVARCHAR(210);

    -- Normalize the material received from the API
    SET @md_lower = LOWER(LTRIM(RTRIM(@MaterialDescription)));

    /*
        Special material-description exception:

        Received:
        POTATO JYOTI G G4 GRADE M11

        Consider as:
        POTATO JYOTI G GRADE M11
    */

    IF @CompanyCode = 1054
       AND @md_lower = N'jyoti g g4 grade m11'
    BEGIN
        SET @md_lower = N'potato jyoti g grade m11';
    END;

    IF @CompanyCode = 1054
       AND @md_lower = N'potato jyoti g g4 grade m11'
    BEGIN
        SET @md_lower = N'potato jyoti g grade m11';
    END;

    ------------------------------------------------------------------------
    -- NEW: Automatically add Potato prefix for CompanyCode 1054
    -- If Potato is already present at the beginning, do not add it again.
    ------------------------------------------------------------------------

    IF @CompanyCode = 1054
       AND ISNULL(@md_lower, N'') <> N''
       AND @md_lower <> N'potato'
       AND @md_lower NOT LIKE N'potato %'
    BEGIN
        SET @md_lower = N'potato ' + @md_lower;
    END;

    ------------------------------------------------------------------------
    -- Existing customer code retrieval logic (UNCHANGED)
    ------------------------------------------------------------------------

    ;WITH d AS
    (
        SELECT DISTINCT
            LTRIM(RTRIM(pm.Customer_Number)) AS CustomerCode,
            COALESCE(
                LTRIM(RTRIM(cm.CustomerName)),
                ''
            ) AS CustomerName
        FROM dbo.TB_PriceMaster pm
        LEFT JOIN dbo.TB_CustomerMaster cm
            ON cm.CompanyCode = pm.CompanyCode
           AND LTRIM(RTRIM(cm.CustomerCode))
               = LTRIM(RTRIM(pm.Customer_Number))
        WHERE pm.CompanyCode = @CompanyCode
          AND pm.Condition_Table = 'A860'
          AND
          (
              pm.Material_Description_Lower = @md_lower
              OR LOWER(LTRIM(RTRIM(pm.Material_Description))) = @md_lower
          )
          AND
          (
              pm.Valid_From IS NULL
              OR pm.Valid_From <= CAST(GETDATE() AS DATE)
          )
          AND
          (
              pm.Valid_To IS NULL
              OR pm.Valid_To >= CAST(GETDATE() AS DATE)
          )
          AND pm.Customer_Number IS NOT NULL
          AND LTRIM(RTRIM(pm.Customer_Number)) <> ''
    )
    SELECT
        CustomerCode,
        CustomerName
    FROM d
    ORDER BY
        CASE WHEN CustomerName = '' THEN 1 ELSE 0 END,
        CustomerName,
        CustomerCode;
END;
GO
