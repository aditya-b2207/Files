USE [SalesOrderUAT]
GO
/****** Object:  StoredProcedure [dbo].[USP_MSAL_AddToCart]    Script Date: 24-12-2026 3.41.44 PM ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

ALTER PROCEDURE [dbo].[USP_MSAL_AddToCart]
    @ActorUserCode NVARCHAR(50),
    @CustomerCode  NVARCHAR(50),
    @MaterialCode  NVARCHAR(50),
    @CaseQuantity  DECIMAL(19,4)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @CompanyCode BIGINT = 1070;
    DECLARE @SalesOrg NVARCHAR(5) = N'MCPL';
    DECLARE @Today DATE = CONVERT(DATE, SYSDATETIME());

    DECLARE @CustomerDistChannel NVARCHAR(10);
    DECLARE @CustomerDivision NVARCHAR(10);

    DECLARE @ConversionId BIGINT;
    DECLARE @MaterialDescription NVARCHAR(255);
    DECLARE @QuantityPerCase DECIMAL(19,4);
    DECLARE @EquivalentUnit NVARCHAR(20);
    DECLARE @SAPBaseUOM NVARCHAR(20);
    DECLARE @MinOrderQty DECIMAL(19,4);
    DECLARE @OrderMultiple DECIMAL(19,4);
    DECLARE @ConversionCount INT;
    DECLARE @TotalEquivalentQuantity DECIMAL(19,4);

    DECLARE @ConditionAmount DECIMAL(19,4);
    DECLARE @PricingUnitText NVARCHAR(10);
    DECLARE @PricingUnit DECIMAL(19,4);
    DECLARE @PricingUOM NVARCHAR(20);
    DECLARE @ConditionUnit NVARCHAR(10);
    DECLARE @ConditionType NVARCHAR(50);
    DECLARE @PriceValidFrom DATE;
    DECLARE @PriceValidTo DATE;
    DECLARE @PricingQuantity DECIMAL(19,4);
    DECLARE @PricingUOMNormalized NVARCHAR(20);
    DECLARE @LineAmount DECIMAL(19,2);

    DECLARE @CartId BIGINT;
    DECLARE @CartItemId BIGINT;
    DECLARE @Action NVARCHAR(10);
    DECLARE @LockResult INT;
    DECLARE @LockResource NVARCHAR(255);

    SET @ActorUserCode = NULLIF(LTRIM(RTRIM(@ActorUserCode)), N'');
    SET @CustomerCode = NULLIF(LTRIM(RTRIM(@CustomerCode)), N'');
    SET @MaterialCode = NULLIF(LTRIM(RTRIM(@MaterialCode)), N'');

    IF @ActorUserCode IS NULL OR @CustomerCode IS NULL OR @MaterialCode IS NULL
        THROW 51003, 'ActorUserCode, CustomerCode and MaterialCode are required.', 1;

    IF @CaseQuantity IS NULL OR @CaseQuantity <= 0
        THROW 51003, 'CaseQuantity must be greater than zero.', 1;

    BEGIN TRY
        BEGIN TRANSACTION;

        -- Sales area is used for price matching, not Region.
        SELECT TOP (1)
            @CustomerDistChannel = NULLIF(LTRIM(RTRIM(C.Dist_Channel)), N''),
            @CustomerDivision = NULLIF(LTRIM(RTRIM(C.Division)), N'')
        FROM dbo.TB_CustomerMaster AS C
        WHERE C.CompanyCode = @CompanyCode
          AND C.CustomerCode = @CustomerCode
        ORDER BY C.CustomerId DESC;

        IF @@ROWCOUNT = 0
            THROW 51014, 'Customer not found in CompanyCode 1070.', 1;

        -- Keep imported duplicate source rows.
        -- Only identical active conversion rules collapse to one option.
        SELECT
            MIN(C.ConversionId) AS ConversionId,
            MAX(C.MaterialDescription) AS MaterialDescription,
            CONVERT(DECIMAL(19,4), C.EquivalentQuantity) AS QuantityPerCase,
            CONVERT(NVARCHAR(20), C.EquivalentUnit) AS EquivalentUnit,
            CONVERT(NVARCHAR(20), C.SAPBaseUOM) AS SAPBaseUOM,
            CONVERT(DECIMAL(19,4), C.MinOrderQty) AS MinOrderQty,
            CONVERT(DECIMAL(19,4), C.OrderMultiple) AS OrderMultiple
        INTO #ConversionOptions
        FROM dbo.TB_MSAL_ConversionMaster AS C
        WHERE C.CompanyCode = @CompanyCode
          AND C.MaterialCode = @MaterialCode
          AND C.OrderUnit = N'CASE'
          AND C.IsActive = 1
        GROUP BY C.SKUQuantity, C.SKUUnit, C.UnitsPerCase,
                 C.EquivalentQuantity, C.EquivalentUnit,
                 C.SAPBaseUOM, C.MinOrderQty, C.OrderMultiple;

        SELECT @ConversionCount = COUNT(*) FROM #ConversionOptions;

        IF @ConversionCount = 0
            THROW 51011, 'Active CASE conversion not found for this material.', 1;

        IF @ConversionCount > 1
            THROW 51012, 'Conflicting active CASE conversions for this material.', 1;

        SELECT
            @ConversionId = ConversionId,
            @MaterialDescription = MaterialDescription,
            @QuantityPerCase = QuantityPerCase,
            @EquivalentUnit = EquivalentUnit,
            @SAPBaseUOM = SAPBaseUOM,
            @MinOrderQty = MinOrderQty,
            @OrderMultiple = OrderMultiple
        FROM #ConversionOptions;

        IF @QuantityPerCase IS NULL OR @QuantityPerCase <= 0
           OR @EquivalentUnit NOT IN (N'KG', N'LTR')
            THROW 51013, 'Invalid or unsupported conversion rule.', 1;

        IF (@MinOrderQty IS NOT NULL AND
            (@MinOrderQty <= 0 OR @CaseQuantity < @MinOrderQty))
            THROW 51013, 'CaseQuantity does not meet minimum order quantity.', 1;

        IF @OrderMultiple IS NOT NULL
        BEGIN
            IF @OrderMultiple <= 0 OR @CaseQuantity % @OrderMultiple <> 0
                THROW 51013, 'CaseQuantity does not meet order multiple.', 1;
        END;

        SET @TotalEquivalentQuantity =
            TRY_CONVERT(DECIMAL(19,4), @CaseQuantity * @QuantityPerCase);

        IF @TotalEquivalentQuantity IS NULL OR @TotalEquivalentQuantity <= 0
            THROW 51013, 'Equivalent quantity is invalid or too large.', 1;

        -- Select applicable price using the same ZBAG principles
        -- as USP_MSAL_GetProductOfferings; never filter on Region.
        SELECT TOP (1)
            @ConditionAmount = PR.Condition_Amount,
            @PricingUnitText = PR.Pricing_Unit,
            @PricingUOM = PR.Unit_Of_Measurement,
            @ConditionUnit = PR.Condition_Unit,
            @ConditionType = PR.Condition_Type,
            @PriceValidFrom = PR.Valid_From,
            @PriceValidTo = PR.Valid_To,
            @MaterialDescription =
                COALESCE(NULLIF(LTRIM(RTRIM(PR.Material_Description)), N''),
                         @MaterialDescription)
        FROM dbo.TB_PriceMaster AS PR
        WHERE PR.CompanyCode = @CompanyCode
          AND PR.Material_Number = @MaterialCode
          AND PR.SalesOrganisation = @SalesOrg
          AND PR.Condition_Type = N'ZBAG'
          AND PR.Condition_Amount IS NOT NULL
          AND PR.Condition_Amount > 0
          AND (PR.Deletion_Indicator IS NULL OR PR.Deletion_Indicator <> 'X')
          AND (PR.Valid_From IS NULL OR PR.Valid_From <= @Today)
          AND (PR.Valid_To IS NULL OR PR.Valid_To >= @Today)
          AND
          (
              PR.Customer_Number = @CustomerCode
              OR
              (
                  (PR.Customer_Number IS NULL
                   OR UPPER(LTRIM(RTRIM(PR.Customer_Number))) IN (N'', N'NULL'))
                  AND
                  (PR.Plant IS NULL
                   OR UPPER(LTRIM(RTRIM(PR.Plant))) IN (N'', N'NULL'))
              )
          )
          AND
          (
              PR.Dist_Channel IS NULL
              OR LTRIM(RTRIM(PR.Dist_Channel)) = N''
              OR (@CustomerDistChannel IS NOT NULL
                  AND PR.Dist_Channel = @CustomerDistChannel)
          )
          AND
          (
              PR.Division IS NULL
              OR LTRIM(RTRIM(PR.Division)) = N''
              OR (@CustomerDivision IS NOT NULL
                  AND PR.Division = @CustomerDivision)
          )
        ORDER BY
            CASE WHEN PR.Customer_Number = @CustomerCode THEN 0 ELSE 1 END,
            CASE WHEN @CustomerDistChannel IS NOT NULL
                      AND PR.Dist_Channel = @CustomerDistChannel THEN 0 ELSE 1 END,
            CASE WHEN @CustomerDivision IS NOT NULL
                      AND PR.Division = @CustomerDivision THEN 0 ELSE 1 END,
            PR.Valid_From DESC, PR.Id DESC;

        IF @ConditionAmount IS NULL
            THROW 51015, 'Applicable active ZBAG price not found for this customer and material.', 1;

        SET @PricingUnit = TRY_CONVERT(DECIMAL(19,4), @PricingUnitText);

        IF @PricingUnit IS NULL OR @PricingUnit <= 0
            THROW 51016, 'Pricing_Unit is missing or invalid in SAP Price Master.', 1;

        -- Crop Care 1070 agreed pricing rule:
        -- For a product converted to LTR, ZBAG Condition_Amount is a rate per LTR,
        -- even when TB_PriceMaster.Unit_Of_Measurement is ML (pack/product UOM).
        -- Keep the original Price Master row unchanged; persist the effective
        -- pricing UOM (LTR) in the cart item and response.
        -- Weight-based (KG/GM/MT) pricing is unchanged.
        IF @EquivalentUnit = N'LTR'
           AND UPPER(LTRIM(RTRIM(@PricingUOM))) IN
               (N'ML', N'MILLILITRE', N'MILLILITER',
                N'L', N'LTR', N'LITRE', N'LITER')
        BEGIN
            SET @PricingUOM = N'LTR';
        END;

        -- Condition_Unit is currency (for example INR).
        SET @PricingUOMNormalized =
            CASE
                WHEN UPPER(LTRIM(RTRIM(@PricingUOM)))
                     IN (N'L', N'LTR', N'LITRE', N'LITER') THEN N'LTR'
                WHEN UPPER(LTRIM(RTRIM(@PricingUOM)))
                     IN (N'ML', N'MILLILITRE', N'MILLILITER') THEN N'ML'
                WHEN UPPER(LTRIM(RTRIM(@PricingUOM)))
                     IN (N'KG', N'KGS') THEN N'KG'
                WHEN UPPER(LTRIM(RTRIM(@PricingUOM)))
                     IN (N'G', N'GM', N'GR') THEN N'GM'
                WHEN UPPER(LTRIM(RTRIM(@PricingUOM)))
                     IN (N'MT', N'T') THEN N'MT'
                ELSE NULL
            END;

        SET @PricingQuantity =
            CASE
                WHEN @EquivalentUnit = N'LTR'
                     AND @PricingUOMNormalized = N'LTR'
                    THEN @TotalEquivalentQuantity
                WHEN @EquivalentUnit = N'LTR'
                     AND @PricingUOMNormalized = N'ML'
                    THEN TRY_CONVERT(DECIMAL(19,4), @TotalEquivalentQuantity * 1000)
                WHEN @EquivalentUnit = N'KG'
                     AND @PricingUOMNormalized = N'KG'
                    THEN @TotalEquivalentQuantity
                WHEN @EquivalentUnit = N'KG'
                     AND @PricingUOMNormalized = N'GM'
                    THEN TRY_CONVERT(DECIMAL(19,4), @TotalEquivalentQuantity * 1000)
                WHEN @EquivalentUnit = N'KG'
                     AND @PricingUOMNormalized = N'MT'
                    THEN TRY_CONVERT(DECIMAL(19,4), @TotalEquivalentQuantity / 1000)
                ELSE NULL
            END;

        IF @PricingQuantity IS NULL OR @PricingQuantity <= 0
            THROW 51016, 'Conversion unit is incompatible with SAP pricing UOM.', 1;

        SET @LineAmount = TRY_CONVERT
        (
            DECIMAL(19,2),
            ROUND(
                (CONVERT(DECIMAL(28,8), @PricingQuantity)
                  * CONVERT(DECIMAL(28,8), @ConditionAmount))
                / CONVERT(DECIMAL(28,8), @PricingUnit),
                2
            )
        );

        IF @LineAmount IS NULL OR @LineAmount <= 0
            THROW 51016, 'Calculated line amount is invalid or too large.', 1;

        -- Serialize creation / updates for a customer's active cart.
        SET @LockResource = N'MSALCart1070:' + @CustomerCode;

        EXEC @LockResult = sys.sp_getapplock
            @Resource = @LockResource,
            @LockMode = N'Exclusive',
            @LockOwner = N'Transaction',
            @LockTimeout = 10000;

        IF @LockResult < 0
            THROW 51018, 'Cart is busy; please retry.', 1;

        SELECT @CartId = CartId
        FROM dbo.TB_MSAL_Cart WITH (UPDLOCK, HOLDLOCK)
        WHERE CompanyCode = @CompanyCode
          AND CustomerCode = @CustomerCode
          AND CartStatus = N'ACTIVE';

        IF @CartId IS NULL
        BEGIN
            INSERT INTO dbo.TB_MSAL_Cart
                (CompanyCode, CustomerCode, CreatedByUserCode, CartStatus)
            VALUES
                (@CompanyCode, @CustomerCode, @ActorUserCode, N'ACTIVE');

            SET @CartId = CONVERT(BIGINT, SCOPE_IDENTITY());
        END
        ELSE
        BEGIN
            UPDATE dbo.TB_MSAL_Cart
            SET UpdatedAt = SYSUTCDATETIME(),
                UpdatedByUserCode = @ActorUserCode
            WHERE CartId = @CartId;
        END;

        SELECT @CartItemId = CartItemId
        FROM dbo.TB_MSAL_CartItems WITH (UPDLOCK, HOLDLOCK)
        WHERE CartId = @CartId
          AND MaterialCode = @MaterialCode
          AND OrderUnit = N'CASE'
          AND IsDeleted = 0;

        IF @CartItemId IS NULL
        BEGIN
            INSERT INTO dbo.TB_MSAL_CartItems
            (
                CartId, MaterialCode, MaterialDescription, ConversionId,
                OrderUnit, CaseQuantity, QuantityPerCase,
                EquivalentQuantity, EquivalentUnit, SAPBaseUOM,
                ConditionAmount, PricingUnit, PricingUOM,
                ConditionUnit, ConditionType, PriceValidFrom,
                PriceValidTo, LineAmount, IsDeleted, UpdatedByUserCode
            )
            VALUES
            (
                @CartId, @MaterialCode, LEFT(@MaterialDescription, 120), @ConversionId,
                N'CASE', @CaseQuantity, @QuantityPerCase,
                @TotalEquivalentQuantity, @EquivalentUnit, @SAPBaseUOM,
                @ConditionAmount, @PricingUnitText, @PricingUOM,
                @ConditionUnit, @ConditionType, @PriceValidFrom,
                @PriceValidTo, @LineAmount, 0, @ActorUserCode
            );

            SET @CartItemId = CONVERT(BIGINT, SCOPE_IDENTITY());
            SET @Action = N'ADDED';
        END
        ELSE
        BEGIN
            -- Re-adding the same material REPLACES its Cases
            -- with the submitted quantity; it does not add Cases.
            UPDATE dbo.TB_MSAL_CartItems
            SET MaterialDescription = LEFT(@MaterialDescription, 120),
                ConversionId = @ConversionId,
                CaseQuantity = @CaseQuantity,
                QuantityPerCase = @QuantityPerCase,
                EquivalentQuantity = @TotalEquivalentQuantity,
                EquivalentUnit = @EquivalentUnit,
                SAPBaseUOM = @SAPBaseUOM,
                ConditionAmount = @ConditionAmount,
                PricingUnit = @PricingUnitText,
                PricingUOM = @PricingUOM,
                ConditionUnit = @ConditionUnit,
                ConditionType = @ConditionType,
                PriceValidFrom = @PriceValidFrom,
                PriceValidTo = @PriceValidTo,
                LineAmount = @LineAmount,
                UpdatedByUserCode = @ActorUserCode,
                UpdatedAt = SYSUTCDATETIME()
            WHERE CartItemId = @CartItemId;

            SET @Action = N'UPDATED';
        END;

        COMMIT TRANSACTION;

        SELECT
            200 AS StatusCode,
            @Action AS CartAction,
            @CartId AS CartId,
            @CartItemId AS CartItemId,
            @CustomerCode AS CustomerCode,
            @MaterialCode AS MaterialCode,
            @CaseQuantity AS CaseQuantity,
            @QuantityPerCase AS QuantityPerCase,
            @TotalEquivalentQuantity AS TotalEquivalentQuantity,
            @EquivalentUnit AS EquivalentUnit,
            @ConditionAmount AS ConditionAmount,
            @PricingUnitText AS PricingUnit,
            @PricingUOM AS PricingUOM,
            @ConditionUnit AS ConditionUnit,
            @LineAmount AS LineAmount;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;

GO
