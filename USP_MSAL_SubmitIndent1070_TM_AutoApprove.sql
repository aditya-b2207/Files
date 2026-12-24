USE [SalesOrderUAT]
GO
/****** Object:  StoredProcedure [dbo].[USP_MSAL_SubmitIndent1070]    Script Date: 24-12-2026 3.41.44 PM ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

ALTER PROCEDURE [dbo].[USP_MSAL_SubmitIndent1070]
    @ActorUserCode         NVARCHAR(50),
    @SubmittedByRole       NVARCHAR(20),
    @CustomerCode          NVARCHAR(50),
    @ShippingAddress       NVARCHAR(500),
    @ShippingCity          NVARCHAR(100),
    @ShippingState         NVARCHAR(100),
    @ShippingZipCode       NVARCHAR(15),
    @ContactPersonName     NVARCHAR(150),
    @ContactPersonNumber   NVARCHAR(20),
    @CustomerRemarks       NVARCHAR(1000) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @CompanyCode BIGINT = 1070;
    DECLARE @SalesOrg NVARCHAR(10) = N'MCPL';
    DECLARE @Today DATE = CONVERT(DATE, SYSDATETIME());
    DECLARE @LockResult INT;
    DECLARE @LockResource NVARCHAR(255);
    DECLARE @CartId BIGINT;
    DECLARE @IndentId BIGINT;
    DECLARE @InvoiceType NVARCHAR(10);
    DECLARE @CustomerName NVARCHAR(120);
    DECLARE @BillingAddress NVARCHAR(500);
    DECLARE @BillingCity NVARCHAR(100);
    DECLARE @BillingZipCode NVARCHAR(15);
    DECLARE @CustomerSalesOrg NVARCHAR(10);
    DECLARE @CustomerDistChannel NVARCHAR(10);
    DECLARE @CustomerDivision NVARCHAR(10);
    DECLARE @Plant NVARCHAR(10);
    DECLARE @TotalItems BIGINT;
    DECLARE @TotalCases DECIMAL(19,4);
    DECLARE @OrderTotal DECIMAL(19,2);
    DECLARE @BadMaterial NVARCHAR(50);
    DECLARE @ErrorMessage NVARCHAR(2048);

    -- TM-created orders can be approved immediately only after database checks.
    DECLARE @ActorRoleId INT;
    DECLARE @ExpectedRoleId INT;
    DECLARE @CartCreatedByUserCode NVARCHAR(50);
    DECLARE @CartUpdatedByUserCode NVARCHAR(50);
    DECLARE @IsAutoApprovedTM BIT = 0;
    DECLARE @IndentStatus NVARCHAR(20) = N'PENDING';
    DECLARE @SubmittedAt DATETIME2(3);

    -- Only used for Super Cash eligibility (same semantics as SaveInvoiceType).
    DECLARE @Outstanding DECIMAL(19,2);
    DECLARE @BalanceRowCount BIGINT = 0;
    DECLARE @HasIncompleteBalance INT = 0;
    DECLARE @HasAmbiguousBalance INT = 0;

    SET @ActorUserCode = NULLIF(LTRIM(RTRIM(@ActorUserCode)), N'');
    SET @SubmittedByRole = UPPER(NULLIF(LTRIM(RTRIM(@SubmittedByRole)), N''));
    SET @CustomerCode = NULLIF(LTRIM(RTRIM(@CustomerCode)), N'');
    SET @ShippingAddress = NULLIF(LTRIM(RTRIM(@ShippingAddress)), N'');
    SET @ShippingCity = NULLIF(LTRIM(RTRIM(@ShippingCity)), N'');
    SET @ShippingState = NULLIF(LTRIM(RTRIM(@ShippingState)), N'');
    SET @ShippingZipCode = NULLIF(LTRIM(RTRIM(@ShippingZipCode)), N'');
    SET @ContactPersonName = NULLIF(LTRIM(RTRIM(@ContactPersonName)), N'');
    SET @ContactPersonNumber = NULLIF(LTRIM(RTRIM(@ContactPersonNumber)), N'');
    SET @CustomerRemarks = NULLIF(LTRIM(RTRIM(@CustomerRemarks)), N'');

    IF @ActorUserCode IS NULL OR @CustomerCode IS NULL OR @SubmittedByRole IS NULL
        THROW 51003, 'ActorUserCode, SubmittedByRole and CustomerCode are required.', 1;
    IF @SubmittedByRole NOT IN (N'CUSTOMER', N'TM', N'RM', N'COMMERCIAL')
        THROW 51003, 'SubmittedByRole must be CUSTOMER, TM, RM or COMMERCIAL.', 1;
    IF @ShippingAddress IS NULL OR @ShippingCity IS NULL OR @ShippingState IS NULL
       OR @ShippingZipCode IS NULL OR @ContactPersonName IS NULL
       OR @ContactPersonNumber IS NULL
        THROW 51003, 'Shipping address, city, state, ZIP and contact person/number are required.', 1;

    BEGIN TRY
        BEGIN TRANSACTION;

        -- Same lock resource used in AddToCart/DeleteCartItem/SaveInvoiceType:
        -- no concurrent quantity or invoice change while submitting.
        SET @LockResource = N'MSALCart1070:' + @CustomerCode;
        EXEC @LockResult = sys.sp_getapplock
            @Resource = @LockResource,
            @LockMode = N'Exclusive',
            @LockOwner = N'Transaction',
            @LockTimeout = 10000;

        IF @LockResult < 0
            THROW 51018, 'Cart is busy; please retry.', 1;

        -- The supplied role must agree with the active database user role.
        -- NOTE: The API must ALSO bind ActorUserCode to the authenticated identity.
        SET @ExpectedRoleId = CASE @SubmittedByRole
            WHEN N'CUSTOMER' THEN 1
            WHEN N'TM' THEN 2
            WHEN N'RM' THEN 3
            WHEN N'COMMERCIAL' THEN 9
        END;

        SELECT TOP (1)
            @ActorRoleId = U.RoleId
        FROM dbo.Users AS U
        WHERE U.CompanyCode = @CompanyCode
          AND U.UserCode = @ActorUserCode
          AND U.IsActive = 1
        ORDER BY U.UserId DESC;

        IF @ActorRoleId IS NULL OR @ActorRoleId <> @ExpectedRoleId
            THROW 51001, 'Active user role does not match SubmittedByRole.', 1;

        -- Customer -> own customer; TM -> directly mapped customer.
        -- RM/Commercial retain PENDING behavior and must be within the hierarchy.
        IF @SubmittedByRole = N'CUSTOMER'
        BEGIN
            IF @ActorUserCode <> @CustomerCode
               OR NOT EXISTS (
                    SELECT 1 FROM dbo.Users AS CU
                    WHERE CU.CompanyCode = @CompanyCode
                      AND CU.UserCode = @CustomerCode
                      AND CU.RoleId = 1
                      AND CU.IsActive = 1
               )
                THROW 51001, 'Customer cannot submit an indent for another customer.', 1;
        END
        ELSE IF @SubmittedByRole = N'TM'
        BEGIN
            IF NOT EXISTS (
                SELECT 1 FROM dbo.Users AS CU
                WHERE CU.CompanyCode = @CompanyCode
                  AND CU.UserCode = @CustomerCode
                  AND CU.IsActive = 1
                  AND CU.RoleId = 1
                  AND LTRIM(RTRIM(CU.RepManCode)) = @ActorUserCode
            )
                THROW 51001, 'Customer is not mapped to this TM.', 1;
        END
        ELSE IF @SubmittedByRole = N'RM'
        BEGIN
            IF NOT EXISTS (
                SELECT 1
                FROM dbo.Users AS CU
                JOIN dbo.Users AS TM
                  ON TM.CompanyCode = CU.CompanyCode
                 AND TM.UserCode = LTRIM(RTRIM(CU.RepManCode))
                 AND TM.RoleId = 2 AND TM.IsActive = 1
                WHERE CU.CompanyCode = @CompanyCode
                  AND CU.UserCode = @CustomerCode
                  AND CU.RoleId = 1 AND CU.IsActive = 1
                  AND LTRIM(RTRIM(TM.RepManCode)) = @ActorUserCode
            )
                THROW 51001, 'Customer is not mapped to this RM.', 1;
        END
        ELSE IF @SubmittedByRole = N'COMMERCIAL'
        BEGIN
            IF NOT EXISTS (
                SELECT 1
                FROM dbo.Users AS CU
                JOIN dbo.Users AS TM
                  ON TM.CompanyCode = CU.CompanyCode
                 AND TM.UserCode = LTRIM(RTRIM(CU.RepManCode))
                 AND TM.RoleId = 2 AND TM.IsActive = 1
                JOIN dbo.Users AS RM
                  ON RM.CompanyCode = TM.CompanyCode
                 AND RM.UserCode = LTRIM(RTRIM(TM.RepManCode))
                 AND RM.RoleId = 3 AND RM.IsActive = 1
                WHERE CU.CompanyCode = @CompanyCode
                  AND CU.UserCode = @CustomerCode
                  AND CU.RoleId = 1 AND CU.IsActive = 1
                  AND LTRIM(RTRIM(RM.RepManCode)) = @ActorUserCode
            )
                THROW 51001, 'Customer is not mapped to this Commercial user.', 1;
        END;

        SELECT TOP (1)
            @CartId = C.CartId,
            @InvoiceType = C.InvoiceType,
            @CartCreatedByUserCode = C.CreatedByUserCode,
            @CartUpdatedByUserCode = C.UpdatedByUserCode
        FROM dbo.TB_MSAL_Cart AS C WITH (UPDLOCK, HOLDLOCK)
        WHERE C.CompanyCode = @CompanyCode
          AND C.CustomerCode = @CustomerCode
          AND C.CartStatus = N'ACTIVE';

        IF @CartId IS NULL
            THROW 51011, 'No ACTIVE cart found for the customer.', 1;

        IF EXISTS (SELECT 1 FROM dbo.TB_MSAL_Indent WHERE CartId = @CartId)
            THROW 51043, 'This cart has already been submitted as an indent.', 1;

        IF @InvoiceType IS NULL OR @InvoiceType NOT IN (N'ZFCM', N'ZFSM')
            THROW 51044, 'Please select an invoice type before submitting.', 1;

        -- A TM may auto-approve only a cart that this TM created and maintained.
        -- One ACTIVE cart exists per customer; an old customer-owned cart must not
        -- become auto-approved just because the submitting actor is a TM.
        IF @SubmittedByRole = N'TM'
        BEGIN
            IF ISNULL(LTRIM(RTRIM(@CartCreatedByUserCode)), N'') <> @ActorUserCode
               OR (@CartUpdatedByUserCode IS NOT NULL
                   AND LTRIM(RTRIM(@CartUpdatedByUserCode)) <> @ActorUserCode)
               OR EXISTS (
                    SELECT 1
                    FROM dbo.TB_MSAL_CartItems AS CI
                    WHERE CI.CartId = @CartId
                      AND CI.IsDeleted = 0
                      AND ISNULL(LTRIM(RTRIM(CI.UpdatedByUserCode)), N'') <> @ActorUserCode
               )
                THROW 51001,
                    'TM auto-approval requires a cart created and maintained by this TM.',
                    1;

            SET @IsAutoApprovedTM = 1;
        END;

        -- Use customer master as authority for customer and billing details.
        SELECT TOP (1)
            @CustomerName = NULLIF(LTRIM(RTRIM(M.CustomerName)), N''),
            @BillingAddress = NULLIF(LTRIM(RTRIM(M.Street)), N''),
            @BillingCity = NULLIF(LTRIM(RTRIM(M.City)), N''),
            @BillingZipCode = NULLIF(LTRIM(RTRIM(M.PostalCode)), N''),
            @CustomerSalesOrg = NULLIF(LTRIM(RTRIM(M.SalesOrganisation)), N''),
            @CustomerDistChannel = NULLIF(LTRIM(RTRIM(M.Dist_Channel)), N''),
            @CustomerDivision = NULLIF(LTRIM(RTRIM(M.Division)), N''),
            @Plant = NULLIF(LTRIM(RTRIM(M.Plant)), N'')
        FROM dbo.TB_CustomerMaster AS M
        WHERE M.CompanyCode = @CompanyCode
          AND M.CustomerCode = @CustomerCode
        ORDER BY M.CustomerId DESC;

        IF @@ROWCOUNT = 0
            THROW 51014, 'Customer does not exist for CompanyCode 1070.', 1;

        IF @CustomerName IS NULL OR @BillingAddress IS NULL
            THROW 51044, 'Customer name or billing street is missing in Customer Master.', 1;

        IF @CustomerSalesOrg <> @SalesOrg OR @CustomerSalesOrg IS NULL
           OR @CustomerDistChannel IS NULL OR @CustomerDivision IS NULL
            THROW 51044, 'Customer sales organisation, distribution channel or division is missing/invalid.', 1;

        -- Current state is not available as a dedicated Customer Master column;
        -- BillingState is deliberately NULL instead of using Region as a guess.

        -- Snapshot candidate lines + CURRENT conversion and CURRENT ZBAG price.
        -- Duplicate identical conversion rows are collapsed; conflicting ones are rejected.
        SELECT
            I.CartItemId,
            I.MaterialCode,
            I.MaterialDescription,
            I.OrderUnit,
            I.CaseQuantity,
            I.ConversionId AS OldConversionId,
            I.QuantityPerCase AS OldQuantityPerCase,
            I.EquivalentQuantity AS OldEquivalentQuantity,
            I.EquivalentUnit AS OldEquivalentUnit,
            I.SAPBaseUOM AS OldSAPBaseUOM,
            I.ConditionAmount AS OldConditionAmount,
            I.PricingUnit AS OldPricingUnit,
            I.PricingUOM AS OldPricingUOM,
            I.ConditionUnit AS OldConditionUnit,
            I.ConditionType AS OldConditionType,
            I.PriceValidFrom AS OldPriceValidFrom,
            I.PriceValidTo AS OldPriceValidTo,
            I.LineAmount AS OldLineAmount,
            COALESCE(RuleCount.RuleCount, 0) AS RuleCount,
            CV.ConversionId,
            CV.QuantityPerCase,
            CV.EquivalentUnit,
            CV.SAPBaseUOM,
            CV.MinOrderQty,
            CV.OrderMultiple,
            Qty.ExpectedEquivalentQuantity,
            PR.Condition_Amount AS ConditionAmount,
            PR.Pricing_Unit AS PricingUnit,
            EffectivePrice.EffectivePricingUOM AS PricingUOM,
            PR.Condition_Unit AS ConditionUnit,
            PR.Condition_Type AS ConditionType,
            PR.Valid_From AS PriceValidFrom,
            PR.Valid_To AS PriceValidTo,
            TRY_CONVERT(DECIMAL(19,4), PR.Pricing_Unit) AS PricingUnitNumber,
            Calculated.PricingQuantity,
            TRY_CONVERT(DECIMAL(19,2),
                ROUND(
                    (CONVERT(DECIMAL(28,8), Calculated.PricingQuantity)
                     * CONVERT(DECIMAL(28,8), PR.Condition_Amount))
                    / NULLIF(
                        CONVERT(DECIMAL(28,8),
                            TRY_CONVERT(DECIMAL(19,4), PR.Pricing_Unit)), 0
                    ),
                    2
                )
            ) AS ExpectedLineAmount
        INTO #VerifiedLines
        FROM dbo.TB_MSAL_CartItems AS I WITH (HOLDLOCK)

        OUTER APPLY
        (
            SELECT COUNT_BIG(*) AS RuleCount
            FROM
            (
                SELECT
                    C.SKUQuantity, C.SKUUnit, C.UnitsPerCase,
                    C.EquivalentQuantity, C.EquivalentUnit,
                    C.SAPBaseUOM, C.MinOrderQty, C.OrderMultiple
                FROM dbo.TB_MSAL_ConversionMaster AS C
                WHERE C.CompanyCode = @CompanyCode
                  AND C.MaterialCode = I.MaterialCode
                  AND C.OrderUnit = N'CASE'
                  AND C.IsActive = 1
                GROUP BY
                    C.SKUQuantity, C.SKUUnit, C.UnitsPerCase,
                    C.EquivalentQuantity, C.EquivalentUnit,
                    C.SAPBaseUOM, C.MinOrderQty, C.OrderMultiple
            ) AS DistinctRules
        ) AS RuleCount

        OUTER APPLY
        (
            SELECT TOP (1)
                MIN(C.ConversionId) AS ConversionId,
                CONVERT(DECIMAL(19,4), C.EquivalentQuantity) AS QuantityPerCase,
                CONVERT(NVARCHAR(20), C.EquivalentUnit) AS EquivalentUnit,
                CONVERT(NVARCHAR(20), C.SAPBaseUOM) AS SAPBaseUOM,
                CONVERT(DECIMAL(19,4), C.MinOrderQty) AS MinOrderQty,
                CONVERT(DECIMAL(19,4), C.OrderMultiple) AS OrderMultiple
            FROM dbo.TB_MSAL_ConversionMaster AS C
            WHERE C.CompanyCode = @CompanyCode
              AND C.MaterialCode = I.MaterialCode
              AND C.OrderUnit = N'CASE'
              AND C.IsActive = 1
            GROUP BY
                C.SKUQuantity, C.SKUUnit, C.UnitsPerCase,
                C.EquivalentQuantity, C.EquivalentUnit,
                C.SAPBaseUOM, C.MinOrderQty, C.OrderMultiple
            ORDER BY MIN(C.ConversionId)
        ) AS CV

        OUTER APPLY
        (
            SELECT TRY_CONVERT(DECIMAL(19,4),
                I.CaseQuantity * CV.QuantityPerCase
            ) AS ExpectedEquivalentQuantity
        ) AS Qty

        OUTER APPLY
        (
            SELECT TOP (1)
                P.Condition_Amount,
                P.Pricing_Unit,
                P.Unit_Of_Measurement,
                P.Condition_Unit,
                P.Condition_Type,
                P.Valid_From,
                P.Valid_To
            FROM dbo.TB_PriceMaster AS P
            WHERE P.CompanyCode = @CompanyCode
              AND P.Material_Number = I.MaterialCode
              AND P.SalesOrganisation = @SalesOrg
              AND P.Condition_Type = N'ZBAG'
              AND P.Condition_Amount IS NOT NULL
              AND P.Condition_Amount > 0
              AND (P.Deletion_Indicator IS NULL OR P.Deletion_Indicator <> 'X')
              AND (P.Valid_From IS NULL OR P.Valid_From <= @Today)
              AND (P.Valid_To IS NULL OR P.Valid_To >= @Today)
              AND
              (
                  P.Customer_Number = @CustomerCode
                  OR
                  (
                      (P.Customer_Number IS NULL
                       OR UPPER(LTRIM(RTRIM(P.Customer_Number))) IN (N'', N'NULL'))
                      AND
                      (P.Plant IS NULL
                       OR UPPER(LTRIM(RTRIM(P.Plant))) IN (N'', N'NULL'))
                  )
              )
              AND
              (
                  P.Dist_Channel IS NULL
                  OR LTRIM(RTRIM(P.Dist_Channel)) = N''
                  OR P.Dist_Channel = @CustomerDistChannel
              )
              AND
              (
                  P.Division IS NULL
                  OR LTRIM(RTRIM(P.Division)) = N''
                  OR P.Division = @CustomerDivision
              )
            ORDER BY
                CASE WHEN P.Customer_Number = @CustomerCode THEN 0 ELSE 1 END,
                CASE WHEN P.Dist_Channel = @CustomerDistChannel THEN 0 ELSE 1 END,
                CASE WHEN P.Division = @CustomerDivision THEN 0 ELSE 1 END,
                P.Valid_From DESC,
                P.Id DESC
        ) AS PR

        -- Same effective pricing UOM rule as USP_MSAL_AddToCart:
        -- liquid CASE conversions are priced per LTR, not per ML.
        -- Keep the source Price Master UOM and all weight-based rules intact.
        OUTER APPLY
        (
            SELECT CASE
                WHEN CV.EquivalentUnit = N'LTR'
                     AND UPPER(LTRIM(RTRIM(PR.Unit_Of_Measurement))) IN
                         (N'ML', N'MILLILITRE', N'MILLILITER',
                          N'L', N'LTR', N'LITRE', N'LITER')
                    THEN N'LTR'
                ELSE PR.Unit_Of_Measurement
            END AS EffectivePricingUOM
        ) AS EffectivePrice

        OUTER APPLY
        (
            SELECT CASE
                WHEN UPPER(LTRIM(RTRIM(EffectivePrice.EffectivePricingUOM)))
                     IN (N'L', N'LTR', N'LITRE', N'LITER')
                    THEN N'LTR'
                WHEN UPPER(LTRIM(RTRIM(EffectivePrice.EffectivePricingUOM)))
                     IN (N'ML', N'MILLILITRE', N'MILLILITER')
                    THEN N'ML'
                WHEN UPPER(LTRIM(RTRIM(EffectivePrice.EffectivePricingUOM)))
                     IN (N'KG', N'KGS')
                    THEN N'KG'
                WHEN UPPER(LTRIM(RTRIM(EffectivePrice.EffectivePricingUOM)))
                     IN (N'G', N'GM', N'GR')
                    THEN N'GM'
                WHEN UPPER(LTRIM(RTRIM(EffectivePrice.EffectivePricingUOM)))
                     IN (N'MT', N'T')
                    THEN N'MT'
                ELSE NULL
            END AS NormalizedPricingUOM
        ) AS Normalized

        OUTER APPLY
        (
            SELECT TRY_CONVERT(DECIMAL(19,4),
                CASE
                    WHEN CV.EquivalentUnit = N'LTR'
                         AND Normalized.NormalizedPricingUOM = N'LTR'
                        THEN Qty.ExpectedEquivalentQuantity
                    WHEN CV.EquivalentUnit = N'LTR'
                         AND Normalized.NormalizedPricingUOM = N'ML'
                        THEN Qty.ExpectedEquivalentQuantity * 1000
                    WHEN CV.EquivalentUnit = N'KG'
                         AND Normalized.NormalizedPricingUOM = N'KG'
                        THEN Qty.ExpectedEquivalentQuantity
                    WHEN CV.EquivalentUnit = N'KG'
                         AND Normalized.NormalizedPricingUOM = N'GM'
                        THEN Qty.ExpectedEquivalentQuantity * 1000
                    WHEN CV.EquivalentUnit = N'KG'
                         AND Normalized.NormalizedPricingUOM = N'MT'
                        THEN Qty.ExpectedEquivalentQuantity / 1000
                    ELSE NULL
                END
            ) AS PricingQuantity
        ) AS Calculated

        WHERE I.CartId = @CartId
          AND I.IsDeleted = 0;

        SELECT
            @TotalItems = COUNT_BIG(*),
            @TotalCases = TRY_CONVERT(DECIMAL(19,4), SUM(CaseQuantity)),
            @OrderTotal = TRY_CONVERT(DECIMAL(19,2), SUM(ExpectedLineAmount))
        FROM #VerifiedLines;

        IF @TotalItems = 0
            THROW 51012, 'Cart has no active products.', 1;

        -- Validate every line; reject any mismatch rather than silently
        -- changing price/quantity during final submission.
        SELECT TOP (1) @BadMaterial = MaterialCode
        FROM #VerifiedLines
        WHERE RuleCount <> 1
           OR OrderUnit <> N'CASE'
           OR QuantityPerCase IS NULL OR QuantityPerCase <= 0
           OR EquivalentUnit NOT IN (N'KG', N'LTR')
           OR CaseQuantity <= 0
           OR (MinOrderQty IS NOT NULL
               AND (MinOrderQty <= 0 OR CaseQuantity < MinOrderQty))
           OR (OrderMultiple IS NOT NULL
               AND (OrderMultiple <= 0 OR CaseQuantity % OrderMultiple <> 0))
           OR ExpectedEquivalentQuantity IS NULL OR ExpectedEquivalentQuantity <= 0
           OR OldQuantityPerCase <> QuantityPerCase
           OR OldEquivalentQuantity <> ExpectedEquivalentQuantity
           OR OldEquivalentUnit <> EquivalentUnit
           OR ISNULL(OldSAPBaseUOM, N'') <> ISNULL(SAPBaseUOM, N'');

        IF @BadMaterial IS NOT NULL
        BEGIN
            SET @ErrorMessage = N'Conversion or quantity changed for material '
                                + @BadMaterial + N'. Please refresh the cart.';
            THROW 51042, @ErrorMessage, 1;
        END;

        SET @BadMaterial = NULL;

        SELECT TOP (1) @BadMaterial = MaterialCode
        FROM #VerifiedLines
        WHERE ConditionAmount IS NULL OR ConditionAmount <= 0
           OR PricingUnitNumber IS NULL OR PricingUnitNumber <= 0
           OR PricingQuantity IS NULL OR PricingQuantity <= 0
           OR ExpectedLineAmount IS NULL OR ExpectedLineAmount <= 0
           OR OldConditionAmount IS NULL OR OldLineAmount IS NULL
           OR OldConditionAmount <> ConditionAmount
           OR OldLineAmount <> ExpectedLineAmount
           OR ISNULL(OldPricingUnit, N'') <> ISNULL(PricingUnit, N'')
           OR ISNULL(OldPricingUOM, N'') <> ISNULL(PricingUOM, N'')
           OR ISNULL(OldConditionUnit, N'') <> ISNULL(ConditionUnit, N'')
           OR ISNULL(OldConditionType, N'') <> ISNULL(ConditionType, N'')
           OR ISNULL(OldPriceValidFrom, '19000101')
              <> ISNULL(PriceValidFrom, '19000101')
           OR ISNULL(OldPriceValidTo, '19000101')
              <> ISNULL(PriceValidTo, '19000101');

        IF @BadMaterial IS NOT NULL
        BEGIN
            SET @ErrorMessage = N'Current ZBAG price changed or is invalid for material '
                                + @BadMaterial + N'. Please refresh the cart.';
            THROW 51045, @ErrorMessage, 1;
        END;

        IF @TotalCases IS NULL OR @TotalCases <= 0
           OR @OrderTotal IS NULL OR @OrderTotal <= 0
            THROW 51045, 'Cart total is invalid or too large.', 1;

        -- Recheck the saved ZFSM selection using same balance rule
        -- as USP_MSAL_SaveCartInvoiceType1070.
        IF @InvoiceType = N'ZFSM'
        BEGIN
            ;WITH BalanceSource AS
            (
                SELECT
                    NULLIF(LTRIM(RTRIM(AR.CCA)), N'') AS CCA,
                    NULLIF(LTRIM(RTRIM(AR.GLAccount)), N'') AS GLAccount,
                    AR.TLAMT,
                    TRY_CONVERT(
                        DATETIME2(3),
                        NULLIF(LTRIM(RTRIM(AR.updated_by)), N''),
                        120
                    ) AS UpdatedAt
                FROM dbo.TB_CustomerAgeingReport AS AR
                WHERE AR.CompanyCode = @CompanyCode
                  AND AR.CustomerCode = @CustomerCode
                  AND (
                      AR.GLAccount IS NULL
                      OR LTRIM(RTRIM(AR.GLAccount)) <> N'23587002'
                  )
            ),
            RankedBalances AS
            (
                SELECT
                    BS.CCA, BS.GLAccount, BS.TLAMT, BS.UpdatedAt,
                    ROW_NUMBER() OVER
                    (
                        PARTITION BY BS.CCA, BS.GLAccount
                        ORDER BY BS.UpdatedAt DESC
                    ) AS RowNum,
                    COUNT_BIG(*) OVER
                    (
                        PARTITION BY BS.CCA, BS.GLAccount, BS.UpdatedAt
                    ) AS SameTimestampCount
                FROM BalanceSource AS BS
            )
            SELECT
                @BalanceRowCount = COUNT_BIG(*),
                @Outstanding = TRY_CONVERT(DECIMAL(19,2),
                    SUM(CONVERT(DECIMAL(38,2), TLAMT))),
                @HasIncompleteBalance = COALESCE(MAX(
                    CASE WHEN TLAMT IS NULL THEN 1 ELSE 0 END), 0),
                @HasAmbiguousBalance = COALESCE(MAX(
                    CASE WHEN SameTimestampCount > 1 THEN 1 ELSE 0 END), 0)
            FROM RankedBalances
            WHERE RowNum = 1;

            IF @BalanceRowCount = 0
               OR @HasIncompleteBalance = 1
               OR @HasAmbiguousBalance = 1
               OR @Outstanding IS NULL
                THROW 51020, 'Super Cash Invoice is disabled: outstanding balance is unavailable or unclear.', 1;

            IF @Outstanding >= 0
                THROW 51020, 'Super Cash Invoice requires negative outstanding.', 1;

            IF -@Outstanding <= @OrderTotal
                THROW 51020, 'Super Cash Invoice is disabled: insufficient credit balance.', 1;
        END;

        -- Make one approval decision and timestamp in the same transaction.
        SET @SubmittedAt = SYSUTCDATETIME();
        SET @IndentStatus = CASE WHEN @IsAutoApprovedTM = 1
                                THEN N'APPROVED' ELSE N'PENDING' END;

        -- Create header and lines as one atomic operation.
        INSERT dbo.TB_MSAL_Indent
        (
            CompanyCode, CartId,
            CustomerCode, CustomerName,
            BillingAddress, BillingCity, BillingState, BillingZipCode,
            ShippingAddress, ShippingCity, ShippingState, ShippingZipCode,
            ContactPersonName, ContactPersonNumber,
            InvoiceType, CustomerRemarks,
            SalesOrganisation, DistChannel, Division, Plant,
            TotalItems, TotalCases, OrderTotal,
            IndentStatus, SubmittedByUserCode, SubmittedByRole, SubmittedAt,
            ApprovedByUserCode, ApprovedByRole, ApprovedAt,
            UpdatedByUserCode, UpdatedAt,
            SOStatus
        )
        VALUES
        (
            @CompanyCode, @CartId,
            @CustomerCode, @CustomerName,
            @BillingAddress, @BillingCity, NULL, @BillingZipCode,
            @ShippingAddress, @ShippingCity, @ShippingState, @ShippingZipCode,
            @ContactPersonName, @ContactPersonNumber,
            @InvoiceType, @CustomerRemarks,
            @CustomerSalesOrg, @CustomerDistChannel, @CustomerDivision, @Plant,
            @TotalItems, @TotalCases, @OrderTotal,
            @IndentStatus, @ActorUserCode, @SubmittedByRole, @SubmittedAt,
            CASE WHEN @IsAutoApprovedTM = 1 THEN @ActorUserCode ELSE NULL END,
            CASE WHEN @IsAutoApprovedTM = 1 THEN N'TM' ELSE NULL END,
            CASE WHEN @IsAutoApprovedTM = 1 THEN @SubmittedAt ELSE NULL END,
            CASE WHEN @IsAutoApprovedTM = 1 THEN @ActorUserCode ELSE NULL END,
            CASE WHEN @IsAutoApprovedTM = 1 THEN @SubmittedAt ELSE NULL END,
            N'NOT_CREATED'
        );

        SET @IndentId = CONVERT(BIGINT, SCOPE_IDENTITY());

        INSERT dbo.TB_MSAL_IndentItems
        (
            IndentId, SourceCartItemId,
            MaterialCode, MaterialDescription,
            ConversionId, OrderUnit,
            CaseQuantity, QuantityPerCase, EquivalentQuantity,
            EquivalentUnit, SAPBaseUOM,
            ConditionAmount, PricingUnit, PricingUOM, ConditionUnit,
            ConditionType, PriceValidFrom, PriceValidTo, LineAmount
        )
        SELECT
            @IndentId, CartItemId,
            MaterialCode, MaterialDescription,
            ConversionId, OrderUnit,
            CaseQuantity, QuantityPerCase, ExpectedEquivalentQuantity,
            EquivalentUnit, SAPBaseUOM,
            ConditionAmount, PricingUnit, PricingUOM, ConditionUnit,
            ConditionType, PriceValidFrom, PriceValidTo, ExpectedLineAmount
        FROM #VerifiedLines;

        IF @@ROWCOUNT <> @TotalItems
            THROW 51046, 'Indent item snapshot is incomplete.', 1;

        UPDATE dbo.TB_MSAL_Cart
        SET CartStatus = N'SUBMITTED',
            CustomerRemarks = @CustomerRemarks,
            SubmittedAt = @SubmittedAt,
            UpdatedAt = @SubmittedAt,
            UpdatedByUserCode = @ActorUserCode
        WHERE CartId = @CartId
          AND CompanyCode = @CompanyCode
          AND CustomerCode = @CustomerCode
          AND CartStatus = N'ACTIVE';

        IF @@ROWCOUNT <> 1
            THROW 51043, 'Cart was already submitted or changed.', 1;

        COMMIT TRANSACTION;

        SELECT
            CAST(200 AS INT) AS StatusCode,
            N'SUBMITTED' AS CartAction,
            @IndentId AS IndentId,
            @IndentId AS IndentNumber,
            @CartId AS CartId,
            @CompanyCode AS CompanyCode,
            @CustomerCode AS CustomerCode,
            @InvoiceType AS InvoiceType,
            @TotalItems AS TotalItems,
            @TotalCases AS TotalCases,
            @OrderTotal AS OrderTotal,
            @IndentStatus AS IndentStatus,
            N'NOT_CREATED' AS SOStatus,
            CAST(NULL AS NVARCHAR(50)) AS SONumber,
            CASE WHEN @IsAutoApprovedTM = 1
                THEN N'Indent created and approved successfully.'
                ELSE N'Indent submitted successfully.'
            END AS Message;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;

GO
