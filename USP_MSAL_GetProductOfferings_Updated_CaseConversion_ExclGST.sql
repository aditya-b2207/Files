-- Based on the user-supplied SalesOrderUAT procedure (24 Dec 2026).
-- CHANGE: Adds a single CaseConversion display field (e.g., '8 LTR', '10 KG').
-- UNCHANGED: role security, product selection, images, ZBAG pricing,
-- sales area filters, result sets and paging.
-- GST NOTE: TB_PriceMaster.Condition_Amount is returned as source data;
-- no GST is deducted without SAP-confirmed tax basis.
-- Run in UAT after reviewing a backup of the current procedure.

USE [SalesOrderUAT]
GO
/****** Object:  StoredProcedure [dbo].[USP_MSAL_GetProductOfferings]    Script Date: 24-12-2026 1.23.35 AM ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

ALTER   PROCEDURE [dbo].[USP_MSAL_GetProductOfferings]
    @ActorUserCode NVARCHAR(50),
    @CustomerCode NVARCHAR(50),
    @Crop NVARCHAR(40) = NULL,
    @Search NVARCHAR(120) = NULL,
    @PageNumber INT = 1,
    @PageSize INT = 20
AS
BEGIN
    SET NOCOUNT ON;

    -------------------------------------------------------
    -- 1. FIXED COMPANY CONFIGURATION
    -------------------------------------------------------

    DECLARE @CompanyCode BIGINT = 1070;
    DECLARE @SalesOrganisation NVARCHAR(5) = N'MCPL';
    DECLARE @PriceConditionType NVARCHAR(50) = N'ZBAG';
    DECLARE @Today DATE = CAST(SYSDATETIME() AS DATE);

    DECLARE @ActorRoleId INT;
    DECLARE @ActorUserType NVARCHAR(100);

    DECLARE @CustomerDistChannel NVARCHAR(10);
    DECLARE @CustomerDivision NVARCHAR(10);


    -------------------------------------------------------
    -- 2. CLEAN INPUT PARAMETERS
    -------------------------------------------------------

    SET @ActorUserCode =
        NULLIF(LTRIM(RTRIM(@ActorUserCode)), N'');

    SET @CustomerCode =
        NULLIF(LTRIM(RTRIM(@CustomerCode)), N'');

    SET @Crop =
        NULLIF(LTRIM(RTRIM(@Crop)), N'');

    SET @Search =
        NULLIF(LTRIM(RTRIM(@Search)), N'');


    -------------------------------------------------------
    -- 3. VALIDATE REQUEST
    -------------------------------------------------------

    IF @ActorUserCode IS NULL
       OR @CustomerCode IS NULL
    BEGIN
        THROW 51001,
            'ActorUserCode and CustomerCode are required.',
            1;
    END;

    IF @PageNumber IS NULL
       OR @PageNumber < 1
       OR @PageNumber > 1000000
       OR @PageSize IS NULL
       OR @PageSize < 1
       OR @PageSize > 100
    BEGIN
        THROW 51003,
            'Invalid pagination values.',
            1;
    END;


    -------------------------------------------------------
    -- 4. IDENTIFY ACTOR USER ROLE
    -------------------------------------------------------

    SELECT TOP (1)
        @ActorRoleId = U.RoleId,
        @ActorUserType = U.UserType
    FROM dbo.Users AS U
    WHERE U.CompanyCode = @CompanyCode
      AND U.UserCode = @ActorUserCode
      AND U.IsActive = 1
    ORDER BY U.UserId DESC;

    IF @ActorRoleId IS NULL
    BEGIN
        THROW 51001,
            'Invalid or inactive user.',
            1;
    END;


    -------------------------------------------------------
    -- 5. FETCH CUSTOMER SALES AREA
    -- REGION IS NOT USED
    -------------------------------------------------------

    SELECT TOP (1)
        @CustomerDistChannel =
            NULLIF(LTRIM(RTRIM(C.Dist_Channel)), N''),

        @CustomerDivision =
            NULLIF(LTRIM(RTRIM(C.Division)), N'')

    FROM dbo.TB_CustomerMaster AS C

    WHERE C.CompanyCode = @CompanyCode
      AND C.CustomerCode = @CustomerCode

    ORDER BY C.CustomerId DESC;

    IF @@ROWCOUNT = 0
    BEGIN
        THROW 51002,
            'Customer not found for CompanyCode 1070.',
            1;
    END;


    -------------------------------------------------------
    -- 6. ROLE-BASED CUSTOMER ACCESS
    -------------------------------------------------------

    -------------------------------------------------------
    -- ROLE 1: CUSTOMER
    -- Customer can access only their own prices.
    -------------------------------------------------------

    IF @ActorRoleId = 1
       AND UPPER(LTRIM(RTRIM(@ActorUserType)))
           = N'CUSTOMER'
    BEGIN

        IF @ActorUserCode <> @CustomerCode
        BEGIN
            THROW 51001,
                'Customer cannot access another customer.',
                1;
        END;

    END

    -------------------------------------------------------
    -- ROLE 2: TM
    -- Customer must be directly mapped to this TM.
    -------------------------------------------------------

    ELSE IF @ActorRoleId = 2
        AND UPPER(LTRIM(RTRIM(@ActorUserType)))
            = N'EMPLOYEE'
    BEGIN

        IF NOT EXISTS
        (
            SELECT 1
            FROM dbo.Users AS CU

            WHERE CU.CompanyCode = @CompanyCode
              AND CU.UserCode = @CustomerCode
              AND CU.IsActive = 1
              AND CU.RoleId = 1
              AND LTRIM(RTRIM(CU.RepManCode))
                  = @ActorUserCode
        )
        BEGIN
            THROW 51001,
                'Customer is not mapped to this TM.',
                1;
        END;

    END

    -------------------------------------------------------
    -- ROLE 4: ZM
    -- Hierarchy: Customer -> TM -> ZM
    -------------------------------------------------------

    ELSE IF @ActorRoleId = 4
        AND UPPER(LTRIM(RTRIM(@ActorUserType)))
            = N'EMPLOYEE'
    BEGIN

        IF NOT EXISTS
        (
            SELECT 1

            FROM dbo.Users AS CU

            INNER JOIN dbo.Users AS TM
                ON TM.CompanyCode = CU.CompanyCode
               AND TM.UserCode =
                   LTRIM(RTRIM(CU.RepManCode))
               AND TM.IsActive = 1
               AND TM.RoleId = 2

            WHERE CU.CompanyCode = @CompanyCode
              AND CU.UserCode = @CustomerCode
              AND CU.IsActive = 1
              AND CU.RoleId = 1
              AND LTRIM(RTRIM(TM.RepManCode))
                  = @ActorUserCode
        )
        BEGIN
            THROW 51001,
                'Customer is not mapped to this ZM.',
                1;
        END;

    END

    -------------------------------------------------------
    -- OTHER ROLES
    -------------------------------------------------------

    ELSE
    BEGIN
        THROW 51001,
            'User role is not allowed to view products.',
            1;
    END;


    -------------------------------------------------------
    -- 7. FETCH DISTINCT PRODUCTS
    -- SOURCE: TB_PriceMaster
    -------------------------------------------------------

    ;WITH ProductRows AS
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
            PM.Priority,

            ROW_NUMBER() OVER
            (
                PARTITION BY
                    LTRIM(RTRIM(PM.Material_Number))

                ORDER BY
                    CASE
                        WHEN PM.SalesOrganisation =
                             @SalesOrganisation
                        THEN 0 ELSE 1
                    END,

                    CASE
                        WHEN PM.Customer_Number =
                             @CustomerCode
                        THEN 0 ELSE 1
                    END,

                    CASE
                        WHEN PM.Priority IS NULL
                        THEN 1 ELSE 0
                    END,

                    PM.Priority,
                    PM.Id DESC
            ) AS RowNum

        FROM dbo.TB_PriceMaster AS PM

        WHERE PM.CompanyCode = @CompanyCode

          AND
          (
              PM.SalesOrganisation = @SalesOrganisation
              OR PM.SalesOrganisation IS NULL
          )

          AND PM.Material_Number IS NOT NULL

          AND LTRIM(RTRIM(PM.Material_Number)) <> N''

          AND
          (
              PM.Deletion_Indicator IS NULL
              OR PM.Deletion_Indicator <> 'X'
          )
    )

    SELECT
        CompanyCode,
        Material_Number,
        Material_Description,
        Crop,
        Variety,
        Stage,
        Grade,
        Unit_Of_Measurement,
        PackSize,
        Division,
        Priority

    INTO #FilteredProducts

    FROM ProductRows

    WHERE RowNum = 1

      AND
      (
          @Crop IS NULL
          OR LTRIM(RTRIM(Crop)) = @Crop
      )

      AND
      (
          @Search IS NULL

          OR CHARINDEX(
              @Search,
              Material_Number
          ) > 0

          OR CHARINDEX(
              @Search,
              ISNULL(Material_Description, N'')
          ) > 0

          OR CHARINDEX(
              @Search,
              ISNULL(Variety, N'')
          ) > 0
      );


    -------------------------------------------------------
    -- 8. PRODUCT LIST + IMAGES + CUSTOMER PRICE
    -------------------------------------------------------

    -- Distinct removes duplicate Excel source rows that have
    -- identical conversion rules. Conflicting active rules for
    -- one material are NOT selected for ordering/display.
    ;WITH DistinctActiveCaseConversions AS
    (
        SELECT DISTINCT
            CM.CompanyCode,
            LTRIM(RTRIM(CM.MaterialCode)) AS MaterialCode,
            CM.SKUQuantity,
            UPPER(LTRIM(RTRIM(CM.SKUUnit))) AS SKUUnit,
            UPPER(LTRIM(RTRIM(CM.OrderUnit))) AS OrderUnit,
            CM.UnitsPerCase,
            CM.EquivalentQuantity,
            UPPER(LTRIM(RTRIM(CM.EquivalentUnit))) AS EquivalentUnit,
            NULLIF(UPPER(LTRIM(RTRIM(CM.SAPBaseUOM))), N'') AS SAPBaseUOM,
            CM.MinOrderQty,
            CM.OrderMultiple
        FROM dbo.TB_MSAL_ConversionMaster AS CM
        WHERE CM.CompanyCode = @CompanyCode
          AND UPPER(LTRIM(RTRIM(CM.OrderUnit))) = N'CASE'
          AND CM.IsActive = 1
    ),
    ActiveCaseConfigurationByMaterial AS
    (
        SELECT
            CompanyCode,
            MaterialCode,
            COUNT_BIG(*) AS ConfigurationCount,
            MAX(EquivalentQuantity) AS EquivalentQuantity,
            MAX(EquivalentUnit) AS EquivalentUnit
        FROM DistinctActiveCaseConversions
        GROUP BY CompanyCode, MaterialCode
    )
    SELECT
        P.CompanyCode,
        P.Material_Number,
        P.Material_Description,
        P.Crop,
        P.Variety,
        P.Stage,
        P.Grade,
        P.Unit_Of_Measurement,

        IMG.ImagePath,

        P.PackSize,
        P.Division,

        Price.Condition_Amount,
        Price.Pricing_Unit,
        Price.Condition_Unit,
        Price.Condition_Type,
        Price.Region,
        Price.Valid_From,
        Price.Valid_To,

        -------------------------------------------------------
        -- ADDITION: CASE CONVERSION (display only)
        -- Flutter adds the fixed prefix '1 Case = '.
        -- One distinct active CASE configuration is required.
        -- No conversion, inactive records, or conflicting active
        -- configurations => NULL (do not guess a quantity).
        -------------------------------------------------------
        CASE
            WHEN CASECFG.ConfigurationCount = 1
             AND CASECFG.EquivalentQuantity > 0
             AND CASECFG.EquivalentUnit IN (N'KG', N'LTR')
            THEN CONCAT(
                CONVERT(VARCHAR(40), CAST(CASECFG.EquivalentQuantity AS FLOAT)),
                N' ', CASECFG.EquivalentUnit
            )
            ELSE NULL
        END AS CaseConversion

    FROM #FilteredProducts AS P

    LEFT JOIN ActiveCaseConfigurationByMaterial AS CASECFG
        ON CASECFG.CompanyCode = P.CompanyCode
       AND CASECFG.MaterialCode = LTRIM(RTRIM(P.Material_Number))

    -------------------------------------------------------
    -- 9. FETCH PRODUCT IMAGE
    -- SOURCE: TB_ProductImages
    -------------------------------------------------------

    OUTER APPLY
    (
        SELECT TOP (1)

            COALESCE
            (
                NULLIF(
                    LTRIM(RTRIM(PI.APIURL)),
                    N''
                ),

                NULLIF(
                    LTRIM(RTRIM(PI.ImageURL)),
                    N''
                )
            ) AS ImagePath

        FROM dbo.TB_ProductImages AS PI

        WHERE PI.CompanyCode = P.CompanyCode

          AND PI.ProductName IS NOT NULL

          AND NULLIF(
              LTRIM(RTRIM(PI.ProductName)),
              N''
          ) IS NOT NULL

          AND
          (
              (
                  P.Variety IS NOT NULL

                  AND LTRIM(RTRIM(P.Variety))
                      = LTRIM(RTRIM(PI.ProductName))
              )

              OR

              CHARINDEX
              (
                  LTRIM(RTRIM(PI.ProductName)),
                  COALESCE(
                      P.Material_Description,
                      N''
                  )
              ) > 0
          )

        ORDER BY

            CASE

                WHEN P.Variety IS NOT NULL
                 AND LTRIM(RTRIM(P.Variety))
                     = LTRIM(RTRIM(PI.ProductName))
                THEN 0

                WHEN CHARINDEX
                (
                    LTRIM(RTRIM(PI.ProductName)),
                    COALESCE(
                        P.Material_Description,
                        N''
                    )
                ) = 1
                THEN 1

                ELSE 2

            END,

            LEN(
                LTRIM(RTRIM(PI.ProductName))
            ) DESC,

            PI.ProductId DESC

    ) AS IMG


    -------------------------------------------------------
    -- 10. FETCH APPLICABLE PRODUCT PRICE
    -- SOURCE: TB_PriceMaster
    -- REGION IS NOT CHECKED
    -- ZBAG Condition_Amount is returned UNCHANGED.
    -- PriceExclGst can use it only after SAP confirms that
    -- this ZBAG amount is already exclusive of GST.
    -- Never automatically divide all products by 1.18.
    -------------------------------------------------------

    OUTER APPLY
    (
        SELECT TOP (1)

            PR.Condition_Amount,
            PR.Pricing_Unit,
            PR.Condition_Unit,
            PR.Condition_Type,
            PR.Region,
            PR.Valid_From,
            PR.Valid_To

        FROM dbo.TB_PriceMaster AS PR

        WHERE PR.CompanyCode = @CompanyCode

          AND PR.Material_Number =
              P.Material_Number

          AND PR.SalesOrganisation =
              @SalesOrganisation

          AND PR.Condition_Type =
              @PriceConditionType

          AND PR.Condition_Amount IS NOT NULL

          AND PR.Condition_Amount > 0

          AND
          (
              PR.Deletion_Indicator IS NULL
              OR PR.Deletion_Indicator <> 'X'
          )

          -------------------------------------------------------
          -- PRICE VALIDITY
          -------------------------------------------------------

          AND
          (
              PR.Valid_From IS NULL
              OR PR.Valid_From <= @Today
          )

          AND
          (
              PR.Valid_To IS NULL
              OR PR.Valid_To >= @Today
          )

          -------------------------------------------------------
          -- CUSTOMER-SPECIFIC OR GENERAL PRICE
          -------------------------------------------------------

          AND
          (
              PR.Customer_Number = @CustomerCode

              OR
              (
                  (
                      PR.Customer_Number IS NULL
                      OR UPPER(
                          LTRIM(RTRIM(PR.Customer_Number))
                      ) IN (N'', N'NULL')
                  )

                  AND
                  (
                      PR.Plant IS NULL
                      OR UPPER(
                          LTRIM(RTRIM(PR.Plant))
                      ) IN (N'', N'NULL')
                  )
              )
          )

          -------------------------------------------------------
          -- DISTRIBUTION CHANNEL
          -------------------------------------------------------

          AND
          (
              PR.Dist_Channel IS NULL

              OR LTRIM(RTRIM(PR.Dist_Channel))
                  = N''

              OR
              (
                  @CustomerDistChannel IS NOT NULL
                  AND PR.Dist_Channel =
                      @CustomerDistChannel
              )
          )

          -------------------------------------------------------
          -- DIVISION
          -------------------------------------------------------

          AND
          (
              PR.Division IS NULL

              OR LTRIM(RTRIM(PR.Division))
                  = N''

              OR
              (
                  @CustomerDivision IS NOT NULL
                  AND PR.Division =
                      @CustomerDivision
              )
          )

        -------------------------------------------------------
        -- PRICE PRIORITY
        -------------------------------------------------------

        ORDER BY

            CASE
                WHEN PR.Customer_Number = @CustomerCode
                THEN 0 ELSE 1
            END,

            CASE
                WHEN @CustomerDistChannel IS NOT NULL
                 AND PR.Dist_Channel = @CustomerDistChannel
                THEN 0 ELSE 1
            END,

            CASE
                WHEN @CustomerDivision IS NOT NULL
                 AND PR.Division = @CustomerDivision
                THEN 0 ELSE 1
            END,

            PR.Valid_From DESC,
            PR.Id DESC

    ) AS Price


    -------------------------------------------------------
    -- 11. SORTING + PAGINATION
    -------------------------------------------------------

    ORDER BY

        CASE
            WHEN P.Priority IS NULL
            THEN 1 ELSE 0
        END,

        P.Priority,
        P.Material_Description,
        P.Material_Number

    OFFSET
        (CONVERT(BIGINT, @PageNumber) - 1)
        * @PageSize ROWS

    FETCH NEXT @PageSize ROWS ONLY;


    -------------------------------------------------------
    -- 12. TOTAL RECORD COUNT
    -------------------------------------------------------

    SELECT
        COUNT(*) AS TotalRecords

    FROM #FilteredProducts;

END;
