/*
  MSAL 1070 SO Creation — ADDITIVE deployment only.
  Uses TB_MSAL_Indent / TB_MSAL_IndentItems, not the MASL 1049 order tables.
  Follows the existing MASL endpoint pattern: no caller authentication or role/hierarchy checks.
  Retains CompanyCode 1070 validation, APPROVED status and atomic duplicate prevention.
  SYSTEM marker below identifies this automated API operation; it is not an authenticated user.
  CAUTION: these endpoints can create SOs without user authorization. Restrict access at
  a trusted API gateway or network boundary before allowing live submission.
*/
SET ANSI_NULLS ON;
GO
SET QUOTED_IDENTIFIER ON;
GO
CREATE OR ALTER PROCEDURE dbo.USP_MSAL_GetSapOrderData1070
    @IndentId BIGINT
AS
BEGIN
    SET NOCOUNT ON;
    IF @IndentId IS NULL OR @IndentId <= 0
        THROW 51003, 'Valid indent ID is required.', 1;

    IF NOT EXISTS (
        SELECT 1 FROM dbo.TB_MSAL_Indent
        WHERE IndentId = @IndentId AND CompanyCode = 1070
    )
        THROW 51011, 'MSAL indent not found.', 1;

    IF NOT EXISTS (
        SELECT 1 FROM dbo.TB_MSAL_Indent
        WHERE IndentId = @IndentId AND CompanyCode = 1070
          AND IndentStatus = N'APPROVED'
          AND ApprovedByUserCode IS NOT NULL
          AND ApprovedByRole IS NOT NULL
          AND ApprovedAt IS NOT NULL
          AND SOStatus IN (N'NOT_CREATED', N'PROCESSING')
          AND SONumber IS NULL
    )
        THROW 51012, 'Indent is not eligible to build SAP SO.', 1;

    IF NOT EXISTS (
        SELECT 1 FROM dbo.TB_MSAL_IndentItems WHERE IndentId = @IndentId
    )
        THROW 51003, 'The approved indent has no saved items.', 1;

    -- Result #1: header snapshot from 1070-specific table.
    SELECT
        I.InvoiceType AS OrderType,
        I.SalesOrganisation,
        I.CompanyCode,
        I.DistChannel,
        I.Division,
        I.CustomerCode,
        I.IndentNumber AS CreateOrderNumber,
        I.SubmittedAt AS DateOfPurchase,
        I.CartId,
        I.Plant
    FROM dbo.TB_MSAL_Indent AS I
    WHERE I.IndentId = @IndentId AND I.CompanyCode = 1070;

    -- Result #2: saved indent items, not current cart/master.
    -- Rate/quantity mapping is provisional and remains in C#.
    SELECT
        II.IndentItemId,
        II.MaterialCode,
        II.MaterialDescription,
        II.EquivalentQuantity,
        II.SAPBaseUOM,
        II.ConditionAmount,
        II.PricingUnit,
        II.PricingUOM,
        II.LineAmount
    FROM dbo.TB_MSAL_IndentItems AS II
    WHERE II.IndentId = @IndentId
    ORDER BY II.IndentItemId;
END;
GO

CREATE OR ALTER PROCEDURE dbo.USP_MSAL_BeginSO1070
    @IndentId BIGINT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    IF @IndentId IS NULL OR @IndentId <= 0
        THROW 51003, 'Valid indent ID is required.', 1;

    IF NOT EXISTS (
        SELECT 1 FROM dbo.TB_MSAL_Indent
        WHERE IndentId = @IndentId AND CompanyCode = 1070
    )
        THROW 51011, 'MSAL indent not found.', 1;

    BEGIN TRANSACTION;
    -- Only one request can claim the approved indent for SAP creation.
    UPDATE dbo.TB_MSAL_Indent WITH (UPDLOCK)
       SET SOStatus = N'PROCESSING',
           SOErrorMessage = NULL,
           UpdatedByUserCode = N'SAP_SO_SERVICE',
           UpdatedAt = SYSUTCDATETIME()
     WHERE CompanyCode = 1070
       AND IndentId = @IndentId
       AND IndentStatus = N'APPROVED'
       AND ApprovedByUserCode IS NOT NULL
       AND ApprovedByRole IS NOT NULL
       AND ApprovedAt IS NOT NULL
       AND SOStatus = N'NOT_CREATED'
       AND SONumber IS NULL
       AND EXISTS (
           SELECT 1 FROM dbo.TB_MSAL_IndentItems AS II WHERE II.IndentId = @IndentId
       );

    IF @@ROWCOUNT <> 1
    BEGIN
        ROLLBACK TRANSACTION;
        THROW 51012, 'SO already started, already created or indent is not approved.', 1;
    END;
    COMMIT TRANSACTION;
END;
GO

CREATE OR ALTER PROCEDURE dbo.USP_MSAL_CompleteSO1070
    @IndentId BIGINT,
    @ResultStatus NVARCHAR(20),
    @SONumber NVARCHAR(50) = NULL,
    @Message NVARCHAR(MAX) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @ResultStatus = UPPER(NULLIF(LTRIM(RTRIM(@ResultStatus)), N''));
    SET @SONumber = NULLIF(LTRIM(RTRIM(@SONumber)), N'');

    IF @IndentId IS NULL OR @IndentId <= 0
        THROW 51003, 'Valid indent ID is required.', 1;
    IF @ResultStatus IS NULL OR @ResultStatus NOT IN (N'CREATED', N'FAILED')
        THROW 51003, 'Result must be CREATED or FAILED.', 1;
    IF (@ResultStatus = N'CREATED' AND @SONumber IS NULL)
       OR (@ResultStatus = N'FAILED' AND @SONumber IS NOT NULL)
        THROW 51003, 'SO number is mandatory for CREATED and forbidden for FAILED.', 1;

    UPDATE dbo.TB_MSAL_Indent WITH (UPDLOCK)
       SET SOStatus = @ResultStatus,
           SONumber = CASE WHEN @ResultStatus = N'CREATED' THEN @SONumber ELSE NULL END,
           SOGeneratedAt = CASE WHEN @ResultStatus = N'CREATED' THEN SYSUTCDATETIME() ELSE NULL END,
           SOErrorMessage = CASE WHEN @ResultStatus = N'FAILED'
                          THEN COALESCE(@Message, N'SAP returned no SO number.') ELSE NULL END,
           UpdatedAt = SYSUTCDATETIME(),
           UpdatedByUserCode = N'SAP_SO_SERVICE'
     WHERE CompanyCode = 1070
       AND IndentId = @IndentId
       AND IndentStatus = N'APPROVED'
       AND SOStatus = N'PROCESSING'
       AND SONumber IS NULL
       AND UpdatedByUserCode = N'SAP_SO_SERVICE';
    IF @@ROWCOUNT <> 1
        THROW 51012, 'Could not complete the SO transition; check the existing SO status.', 1;
END;
GO
