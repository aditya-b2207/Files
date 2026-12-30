/* MSAL 1070 - Option B failure/reapproval deployment, 2026-12-30.
   Safe to run after the earlier SO Creation patch. This script also creates
   its SO-fetching procedure if it was not previously deployed.
   Does not alter the shared MASL DTO, sender, URL or the 1049 code.
   No new caller JWT/role/hierarchy checks in the SO endpoint.

   WARNING: 2xx SAP responses with NO SO number are treated as confirmed failures
   and reset to PENDING. Validate this response contract with SAP before enabling
   MSALSO:EnableLiveSubmission. Transport/HTTP errors remain PROCESSING until
   someone verifies the result in SAP. No automatic retries.
*/
SET ANSI_NULLS ON;
GO
SET QUOTED_IDENTIFIER ON;
GO

-- 1. Preserve each SO attempt and its original approving user before resetting.
IF OBJECT_ID(N'dbo.TB_MSAL_SOAttemptAudit1070', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.TB_MSAL_SOAttemptAudit1070
    (
        SOAttemptId BIGINT IDENTITY(1,1) NOT NULL
            CONSTRAINT PK_MSAL_SOAttemptAudit1070 PRIMARY KEY,
        CompanyCode BIGINT NOT NULL CONSTRAINT DF_MSAL_SOAttempt_Company1070 DEFAULT (1070),
        IndentId BIGINT NOT NULL,
        ApprovedByUserCode NVARCHAR(50) NOT NULL,
        ApprovedByRole NVARCHAR(20) NOT NULL,
        ApprovedAt DATETIME2(3) NOT NULL,
        StartedAt DATETIME2(3) NOT NULL,
        CompletedAt DATETIME2(3) NULL,
        Outcome NVARCHAR(20) NOT NULL,
        SONumber NVARCHAR(50) NULL,
        ErrorMessage NVARCHAR(MAX) NULL,
        CONSTRAINT FK_MSAL_SOAttempt_Indent1070 FOREIGN KEY (IndentId)
            REFERENCES dbo.TB_MSAL_Indent(IndentId),
        CONSTRAINT CK_MSAL_SOAttempt_Company1070 CHECK (CompanyCode = 1070),
        CONSTRAINT CK_MSAL_SOAttempt_Outcome1070 CHECK (Outcome IN (N'PROCESSING', N'CREATED', N'FAILED'))
    );
    CREATE UNIQUE INDEX UX_MSAL_SOAttempt_OneProcessing1070
        ON dbo.TB_MSAL_SOAttemptAudit1070(IndentId)
        WHERE Outcome = N'PROCESSING';
END;
GO

-- 2. The old SOConsistency constraint forbids PENDING + FAILED.
--    Broaden it without invalidating legacy APPROVED + FAILED records.
IF EXISTS (
    SELECT 1 FROM sys.check_constraints
    WHERE parent_object_id = OBJECT_ID(N'dbo.TB_MSAL_Indent')
      AND name = N'CK_MSAL_Indent_SOConsistency'
)
BEGIN
    ALTER TABLE dbo.TB_MSAL_Indent
        DROP CONSTRAINT CK_MSAL_Indent_SOConsistency;
END;
GO
ALTER TABLE dbo.TB_MSAL_Indent WITH CHECK ADD CONSTRAINT CK_MSAL_Indent_SOConsistency
CHECK
(
    (SOStatus = N'CREATED' AND IndentStatus = N'APPROVED'
     AND SONumber IS NOT NULL AND LEN(LTRIM(RTRIM(SONumber))) > 0 AND SOGeneratedAt IS NOT NULL)
    OR
    (SOStatus = N'PROCESSING' AND IndentStatus = N'APPROVED'
     AND SONumber IS NULL AND SOGeneratedAt IS NULL)
    OR
    (SOStatus = N'FAILED' AND IndentStatus IN (N'APPROVED', N'PENDING')
     AND SONumber IS NULL AND SOGeneratedAt IS NULL)
    OR
    (SOStatus = N'NOT_CREATED' AND SONumber IS NULL AND SOGeneratedAt IS NULL)
);
GO

-- 3. Patch original 1070 decision SP, keeping its existing authorization,
--    credit/refund flow and response shape; only add FAILED reapproval support.
CREATE OR ALTER PROCEDURE [dbo].[USP_MSAL_ApproveRejectIndent1070]
    @IndentId BIGINT,
    @ActorUserCode NVARCHAR(50),
    @Action NVARCHAR(10),
    @RejectionReason NVARCHAR(500) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @CompanyCode BIGINT = 1070;
    DECLARE @ActorRoleId INT;
    DECLARE @ActorRole NVARCHAR(20);
    DECLARE @CustomerCode NVARCHAR(50);
    DECLARE @CurrentStatus NVARCHAR(20);
    DECLARE @SOStatus NVARCHAR(20);
    DECLARE @OrderTotal DECIMAL(19,2);
    DECLARE @DebitedAmount DECIMAL(18,2);
    DECLARE @RefundAlreadyRecorded BIT = 0;
    DECLARE @SalesOrg NVARCHAR(10);
    DECLARE @DistChannel NVARCHAR(10);
    DECLARE @Division NVARCHAR(10);
    DECLARE @Now DATETIME2(3);
    DECLARE @CreditLockResult INT;
    DECLARE @CreditLockResource NVARCHAR(255);

    SET @ActorUserCode = NULLIF(LTRIM(RTRIM(@ActorUserCode)), N'');
    SET @Action = UPPER(NULLIF(LTRIM(RTRIM(@Action)), N''));
    SET @RejectionReason = NULLIF(LTRIM(RTRIM(@RejectionReason)), N'');

    IF @IndentId IS NULL OR @IndentId <= 0 OR @ActorUserCode IS NULL
        THROW 51003, 'IndentId and ActorUserCode are required.', 1;

    IF @Action IS NULL OR @Action NOT IN (N'APPROVE', N'REJECT')
        THROW 51003, 'Action must be APPROVE or REJECT.', 1;

    IF @Action = N'REJECT' AND @RejectionReason IS NULL
        THROW 51003, 'RejectionReason is mandatory for REJECT.', 1;

    IF @Action = N'APPROVE' AND @RejectionReason IS NOT NULL
        THROW 51003, 'RejectionReason must be empty for APPROVE.', 1;

    SELECT TOP (1) @ActorRoleId = U.RoleId
    FROM dbo.Users AS U
    WHERE U.CompanyCode = @CompanyCode
      AND U.UserCode = @ActorUserCode
      AND U.IsActive = 1;

    IF @ActorRoleId IS NULL OR @ActorRoleId NOT IN (2, 3, 4)
        THROW 51001, 'Only active TM, RM or Commercial users can make indent decisions.', 1;

    SET @ActorRole = CASE @ActorRoleId
        WHEN 2 THEN N'TM'
        WHEN 3 THEN N'RM'
        WHEN 4 THEN N'PCH'
    END;

    BEGIN TRY
        BEGIN TRANSACTION;

        -- Lock the indent row: concurrent decisions for the same indent serialize.
        SELECT
            @CustomerCode = I.CustomerCode,
            @CurrentStatus = I.IndentStatus,
            @SOStatus = I.SOStatus,
            @OrderTotal = I.OrderTotal,
            @SalesOrg = I.SalesOrganisation,
            @DistChannel = I.DistChannel,
            @Division = I.Division
        FROM dbo.TB_MSAL_Indent AS I WITH (UPDLOCK, HOLDLOCK)
        WHERE I.IndentId = @IndentId
          AND I.CompanyCode = @CompanyCode;

        IF @CustomerCode IS NULL
            THROW 51011, 'Indent not found for CompanyCode 1070.', 1;

        IF @CurrentStatus <> N'PENDING'
            THROW 51012, 'Indent already approved or rejected.', 1;

        IF @SOStatus NOT IN (N'NOT_CREATED', N'FAILED')
            THROW 51012, 'Indent cannot be decided because SAP processing already started.', 1;

        -- Serialize the refund with new order reservations for this customer.
        IF @Action = N'REJECT'
        BEGIN
            SET @CreditLockResource = N'MSALCart1070:' + @CustomerCode;
            EXEC @CreditLockResult = sys.sp_getapplock
                @Resource = @CreditLockResource,
                @LockMode = N'Exclusive',
                @LockOwner = N'Transaction',
                @LockTimeout = 10000;
            IF @CreditLockResult < 0
                THROW 51018, 'Customer credit is busy; please retry.', 1;
        END;

        -- Do not trust a frontend-supplied role or customer code.
        -- Exactly the visibility scope used in GetIndentList1070, with actual RoleId check above.
        IF NOT EXISTS
        (
            SELECT 1
            FROM dbo.Users AS CU
            LEFT JOIN dbo.Users AS TM
              ON TM.CompanyCode = CU.CompanyCode
             AND TM.UserCode = CU.RepManCode
             AND TM.IsActive = 1
            LEFT JOIN dbo.Users AS RM
              ON RM.CompanyCode = TM.CompanyCode
             AND RM.UserCode = TM.RepManCode
             AND RM.IsActive = 1
            WHERE CU.CompanyCode = @CompanyCode
              AND CU.UserCode = @CustomerCode
              AND CU.IsActive = 1
              AND @ActorUserCode IN (CU.RepManCode, TM.RepManCode, RM.RepManCode)
        )
            THROW 51001, 'Indent customer is outside the approver hierarchy.', 1;

        SET @Now = SYSUTCDATETIME();

        UPDATE dbo.TB_MSAL_Indent
        SET
            IndentStatus = CASE WHEN @Action = N'APPROVE' THEN N'APPROVED' ELSE N'REJECTED' END,
            ApprovedByUserCode = CASE WHEN @Action = N'APPROVE' THEN @ActorUserCode ELSE NULL END,
            ApprovedByRole = CASE WHEN @Action = N'APPROVE' THEN @ActorRole ELSE NULL END,
            ApprovedAt = CASE WHEN @Action = N'APPROVE' THEN @Now ELSE NULL END,
            RejectedByUserCode = CASE WHEN @Action = N'REJECT' THEN @ActorUserCode ELSE NULL END,
            RejectedAt = CASE WHEN @Action = N'REJECT' THEN @Now ELSE NULL END,
            RejectionReason = CASE WHEN @Action = N'REJECT' THEN @RejectionReason ELSE NULL END,
            SOStatus = N'NOT_CREATED', -- new approval/rejection clears the FAILED retry gate
            UpdatedByUserCode = @ActorUserCode,
            UpdatedAt = @Now
        WHERE CompanyCode = @CompanyCode
          AND IndentId = @IndentId
          AND IndentStatus = N'PENDING'
          AND SOStatus IN (N'NOT_CREATED', N'FAILED');

        IF @@ROWCOUNT <> 1
            THROW 51012, 'Indent decision conflicted with another request.', 1;

        -- APPROVE does not change credit: it was deducted on submission.
        -- REJECT reverses the DEBIT, but only when the separate audit table
        -- proves this exact indent was debited by the new system.
        -- Legacy PENDING indents without a DEBIT audit can still be rejected
        -- but do not receive an unearned credit increase.
        IF @Action = N'REJECT'
        BEGIN
            SELECT @DebitedAmount = A.Amount
            FROM dbo.TB_MSAL_IndentCreditAudit1070 AS A WITH (UPDLOCK, HOLDLOCK)
            WHERE A.CompanyCode = @CompanyCode
              AND A.IndentId = @IndentId
              AND A.CustomerCode = @CustomerCode
              AND A.MovementType = N'DEBIT';

            IF EXISTS
            (
                SELECT 1
                FROM dbo.TB_MSAL_IndentCreditAudit1070 AS A WITH (UPDLOCK, HOLDLOCK)
                WHERE A.CompanyCode = @CompanyCode
                  AND A.IndentId = @IndentId
                  AND A.MovementType = N'REFUND'
            )
                THROW 51048, 'Credit for this indent was already refunded.', 1;

            IF @DebitedAmount IS NOT NULL
            BEGIN
                IF @OrderTotal IS NULL OR @OrderTotal <= 0
                   OR @OrderTotal <> @DebitedAmount
                    THROW 51048, 'Indent amount differs from debit audit; rejection rolled back.', 1;

                DECLARE @CreditRefundMovement TABLE
                (
                    BalanceBefore DECIMAL(18,2) NOT NULL,
                    BalanceAfter DECIMAL(18,2) NOT NULL
                );

                UPDATE CR
                    SET CR.AvailableCreditLimit =
                        CR.AvailableCreditLimit + @DebitedAmount
                    OUTPUT deleted.AvailableCreditLimit,
                           inserted.AvailableCreditLimit
                    INTO @CreditRefundMovement (BalanceBefore, BalanceAfter)
                FROM dbo.TB_CreditLimitOfDealer AS CR WITH (UPDLOCK, HOLDLOCK)
                WHERE CR.CustomerCode = @CustomerCode
                  AND LTRIM(RTRIM(CR.SalesOrganisation)) = @SalesOrg
                  AND ISNULL(NULLIF(LTRIM(RTRIM(CR.Dist_Channel)), N''), N'')
                      = ISNULL(@DistChannel, N'')
                  AND ISNULL(NULLIF(LTRIM(RTRIM(CR.Division)), N''), N'')
                      = ISNULL(@Division, N'')
                  AND CR.AvailableCreditLimit IS NOT NULL;

                IF @@ROWCOUNT <> 1
                    THROW 51047,
                        'Exactly one non-NULL dealer credit row must match; rejection rolled back.',
                        1;

                INSERT INTO dbo.TB_MSAL_IndentCreditAudit1070
                (
                    CompanyCode, IndentId, CustomerCode, SalesOrganisation,
                    Dist_Channel, Division, MovementType, Amount,
                    AvailableCreditBefore, AvailableCreditAfter,
                    PerformedByUserCode, PerformedAt
                )
                SELECT
                    @CompanyCode, @IndentId, @CustomerCode, @SalesOrg,
                    @DistChannel, @Division, N'REFUND', @DebitedAmount,
                    R.BalanceBefore, R.BalanceAfter,
                    @ActorUserCode, @Now
                FROM @CreditRefundMovement AS R;

                IF @@ROWCOUNT <> 1
                    THROW 51048, 'Credit refund tracking row was not recorded; rejection rolled back.', 1;
            END;
        END;

        SELECT
            CAST(200 AS INT) AS StatusCode,
            @Action AS DecisionAction,
            I.IndentId,
            I.IndentNumber,
            I.CompanyCode,
            I.CustomerCode,
            @CurrentStatus AS PreviousStatus,
            I.IndentStatus,
            @ActorUserCode AS DecidedByUserCode,
            @ActorRole AS DecidedByRole,
            @Now AS DecidedAt,
            I.RejectionReason,
            I.SOStatus,
            I.SONumber,
            CASE WHEN @Action = N'APPROVE'
                THEN N'Indent approved successfully.'
                ELSE N'Indent rejected successfully.' END AS Message
        FROM dbo.TB_MSAL_Indent AS I
        WHERE I.IndentId = @IndentId AND I.CompanyCode = @CompanyCode;

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;
GO

-- 4. Make the frontend/details API allow a fresh decision on FAILED + PENDING.
CREATE OR ALTER PROCEDURE [dbo].[USP_MSAL_GetIndentDetails1070]
    @IndentId BIGINT,
    @ActorUserCode NVARCHAR(50)
AS
BEGIN
    SET NOCOUNT ON;

    SET @ActorUserCode = NULLIF(LTRIM(RTRIM(@ActorUserCode)), N'');

    IF @IndentId IS NULL OR @IndentId <= 0 OR @ActorUserCode IS NULL
        THROW 51003, 'Valid IndentId and ActorUserCode are required.', 1;

    IF NOT EXISTS
    (
        SELECT 1 FROM dbo.TB_MSAL_Indent AS I
        WHERE I.IndentId = @IndentId AND I.CompanyCode = 1070
    )
        THROW 51011, 'Indent not found for CompanyCode 1070.', 1;

    DECLARE @ActorRoleId INT;
    SELECT TOP (1) @ActorRoleId = U.RoleId
    FROM dbo.Users AS U
    WHERE U.CompanyCode = 1070
      AND U.UserCode = @ActorUserCode
      AND U.IsActive = 1;

    -- Match GetIndentList1070: an active customer can read their own indent
    -- even if RoleId has not been populated on the customer Users record.
    IF NOT EXISTS
    (
        SELECT 1 FROM dbo.Users AS U
        WHERE U.CompanyCode = 1070
          AND U.UserCode = @ActorUserCode
          AND U.IsActive = 1
    )
        THROW 51001, 'User is not authorized to view this indent.', 1;

    -- Allow customer own indent; for other actors use same mapping as list/approval.
    IF NOT EXISTS
    (
        SELECT 1
        FROM dbo.TB_MSAL_Indent AS I
        WHERE I.IndentId = @IndentId AND I.CompanyCode = 1070
          AND
          (
              I.CustomerCode = @ActorUserCode
              OR EXISTS
              (
                  SELECT 1
                  FROM dbo.Users AS CU
                  LEFT JOIN dbo.Users AS TM
                      ON TM.CompanyCode = CU.CompanyCode
                     AND TM.UserCode = CU.RepManCode AND TM.IsActive = 1
                  LEFT JOIN dbo.Users AS RM
                      ON RM.CompanyCode = TM.CompanyCode
                     AND RM.UserCode = TM.RepManCode AND RM.IsActive = 1
                  WHERE CU.CompanyCode = 1070
                    AND CU.UserCode = I.CustomerCode AND CU.IsActive = 1
                    AND @ActorUserCode IN (CU.RepManCode, TM.RepManCode, RM.RepManCode)
              )
          )
    )
        THROW 51001, 'User is not authorized to view this indent.', 1;

    -- Result #1: immutable checkout snapshot + current decision / SAP statuses.
    SELECT
        I.IndentId, I.IndentNumber, I.CompanyCode, I.CartId,
        I.CustomerCode, I.CustomerName,
        I.BillingAddress, I.BillingCity, I.BillingState, I.BillingZipCode,
        I.ShippingAddress, I.ShippingCity, I.ShippingState, I.ShippingZipCode,
        I.ContactPersonName, I.ContactPersonNumber,
        I.InvoiceType, I.CustomerRemarks,
        I.SalesOrganisation, I.DistChannel, I.Division, I.Plant,
        I.TotalItems, I.TotalCases, I.OrderTotal,
        I.IndentStatus, I.SubmittedByUserCode, I.SubmittedByRole, I.SubmittedAt,
        I.ApprovedByUserCode,
        COALESCE(
            NULLIF(LTRIM(RTRIM(AU.Name)), N''),
            NULLIF(LTRIM(RTRIM(CONCAT(AU.FirstName, N' ', AU.LastName))), N'')
        ) AS ApprovedByUserName,
        I.ApprovedByRole, I.ApprovedAt,
        I.RejectedByUserCode,
        COALESCE(
            NULLIF(LTRIM(RTRIM(RU.Name)), N''),
            NULLIF(LTRIM(RTRIM(CONCAT(RU.FirstName, N' ', RU.LastName))), N'')
        ) AS RejectedByUserName,
        I.RejectedAt, I.RejectionReason,
        I.SOStatus, I.SONumber, I.SOGeneratedAt, I.SOErrorMessage,
        I.UpdatedByUserCode, I.UpdatedAt,
        CAST(CASE
            WHEN I.IndentStatus = N'PENDING'
                 AND I.SOStatus IN (N'NOT_CREATED', N'FAILED')
                 AND @ActorRoleId IN (2,3,4,9)
                 AND EXISTS
                 (
                     SELECT 1
                     FROM dbo.Users AS CU
                     LEFT JOIN dbo.Users AS TM
                        ON TM.CompanyCode = CU.CompanyCode
                       AND TM.UserCode = CU.RepManCode AND TM.IsActive = 1
                     LEFT JOIN dbo.Users AS RM
                        ON RM.CompanyCode = TM.CompanyCode
                       AND RM.UserCode = TM.RepManCode AND RM.IsActive = 1
                     WHERE CU.CompanyCode = 1070
                       AND CU.UserCode = I.CustomerCode AND CU.IsActive = 1
                       AND @ActorUserCode IN (CU.RepManCode, TM.RepManCode, RM.RepManCode)
                 )
            THEN 1 ELSE 0 END AS BIT) AS CanCurrentActorDecide
    FROM dbo.TB_MSAL_Indent AS I
    -- Join saved approver/rejector, not the current login.
    -- No IsActive condition: history remains readable if staff are deactivated.
    LEFT JOIN dbo.Users AS AU
      ON AU.CompanyCode = I.CompanyCode
     AND AU.UserCode = I.ApprovedByUserCode
    LEFT JOIN dbo.Users AS RU
      ON RU.CompanyCode = I.CompanyCode
     AND RU.UserCode = I.RejectedByUserCode
    WHERE I.CompanyCode = 1070 AND I.IndentId = @IndentId;

    -- Result #2: use saved product quantities/prices, NEVER current cart/master.
    SELECT
        II.IndentItemId, II.IndentId, II.SourceCartItemId,
        II.MaterialCode, II.MaterialDescription, II.ConversionId,
        II.OrderUnit, II.CaseQuantity, II.QuantityPerCase,
        II.EquivalentQuantity, II.EquivalentUnit, II.SAPBaseUOM,
        II.ConditionAmount, II.PricingUnit, II.PricingUOM,
        II.ConditionUnit, II.ConditionType,
        II.PriceValidFrom, II.PriceValidTo,
        II.LineAmount
    FROM dbo.TB_MSAL_IndentItems AS II
    WHERE II.IndentId = @IndentId
    ORDER BY II.IndentItemId;

    -- Result #3: current eligible mapped approvers. This is a LIVE hierarchy
    -- lookup, not an approval-time historical snapshot. Actual deciding user is
    -- returned separately in result #1.
    SELECT DISTINCT
        U.UserCode AS ApproverUserCode,
        COALESCE(NULLIF(LTRIM(RTRIM(U.Name)), N''),
            NULLIF(LTRIM(RTRIM(CONCAT(U.FirstName, N' ', U.LastName))), N'')) AS ApproverName,
        CASE U.RoleId
            WHEN 2 THEN N'TM'
            WHEN 3 THEN N'RM'
            WHEN 4 THEN N'PCH'
            WHEN 9 THEN N'COMMERCIAL'
        END AS ApproverRole
    FROM dbo.TB_MSAL_Indent AS I
    JOIN dbo.Users AS CU
      ON CU.CompanyCode = 1070 AND CU.UserCode = I.CustomerCode AND CU.IsActive = 1
    LEFT JOIN dbo.Users AS TM
      ON TM.CompanyCode = CU.CompanyCode AND TM.UserCode = CU.RepManCode AND TM.IsActive = 1
    LEFT JOIN dbo.Users AS RM
      ON RM.CompanyCode = TM.CompanyCode AND RM.UserCode = TM.RepManCode AND RM.IsActive = 1
    CROSS APPLY (VALUES (CU.RepManCode), (TM.RepManCode), (RM.RepManCode)) AS M(UserCode)
    JOIN dbo.Users AS U
      ON U.CompanyCode = 1070 AND U.UserCode = M.UserCode AND U.IsActive = 1
     AND U.RoleId IN (2,3,4,9)
    WHERE I.CompanyCode = 1070 AND I.IndentId = @IndentId
    ORDER BY ApproverRole, ApproverUserCode;
END;
GO

-- 5. 1070 SO data read (unchanged from first patch).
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

-- 6. Atomic SAP claim with attempt audit.
CREATE OR ALTER PROCEDURE dbo.USP_MSAL_BeginSO1070
    @IndentId BIGINT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    IF @IndentId IS NULL OR @IndentId <= 0
        THROW 51003, 'Valid indent ID is required.', 1;

    BEGIN TRY
        BEGIN TRANSACTION;

        DECLARE @Claimed TABLE
        (
            IndentId BIGINT NOT NULL,
            ApprovedByUserCode NVARCHAR(50) NOT NULL,
            ApprovedByRole NVARCHAR(20) NOT NULL,
            ApprovedAt DATETIME2(3) NOT NULL
        );

        -- Atomic claim: reapproval transitions FAILED -> NOT_CREATED in the
        -- existing approval procedure before this procedure can run again.
        UPDATE I WITH (UPDLOCK)
           SET SOStatus = N'PROCESSING',
               SOErrorMessage = NULL,
               UpdatedByUserCode = N'SAP_SO_SERVICE',
               UpdatedAt = SYSUTCDATETIME()
           OUTPUT inserted.IndentId, inserted.ApprovedByUserCode,
                  inserted.ApprovedByRole, inserted.ApprovedAt
             INTO @Claimed(IndentId, ApprovedByUserCode, ApprovedByRole, ApprovedAt)
        FROM dbo.TB_MSAL_Indent AS I
        WHERE I.CompanyCode = 1070
          AND I.IndentId = @IndentId
          AND I.IndentStatus = N'APPROVED'
          AND I.ApprovedByUserCode IS NOT NULL
          AND I.ApprovedByRole IS NOT NULL
          AND I.ApprovedAt IS NOT NULL
          AND I.SOStatus = N'NOT_CREATED'
          AND I.SONumber IS NULL
          AND EXISTS
          (
              SELECT 1 FROM dbo.TB_MSAL_IndentItems AS II
              WHERE II.IndentId = @IndentId
          );

        IF @@ROWCOUNT <> 1
            THROW 51012, 'SO already started, created, or indent is not approved.', 1;

        -- Preserve who gave this approval before any future reset.
        INSERT INTO dbo.TB_MSAL_SOAttemptAudit1070
            (CompanyCode, IndentId, ApprovedByUserCode, ApprovedByRole,
             ApprovedAt, StartedAt, Outcome)
        SELECT 1070, C.IndentId, C.ApprovedByUserCode, C.ApprovedByRole,
               C.ApprovedAt, SYSUTCDATETIME(), N'PROCESSING'
        FROM @Claimed AS C;

        IF @@ROWCOUNT <> 1
            THROW 51012, 'Could not save SO attempt audit.', 1;

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;
GO

-- 7. Confirmed SAP failure returns to PENDING, preserving failure audit.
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
        THROW 51003, 'SO number is required for CREATED and forbidden for FAILED.', 1;

    BEGIN TRY
        BEGIN TRANSACTION;

        DECLARE @SOAttemptId BIGINT;
        SELECT @SOAttemptId = A.SOAttemptId
        FROM dbo.TB_MSAL_SOAttemptAudit1070 AS A WITH (UPDLOCK, HOLDLOCK)
        WHERE A.CompanyCode = 1070
          AND A.IndentId = @IndentId
          AND A.Outcome = N'PROCESSING';

        IF @SOAttemptId IS NULL
            THROW 51012, 'No active SO attempt audit was found; reconcile manually.', 1;

        -- A confirmed no-SO response -> PENDING + FAILED, with active
        -- approval cleared. Unknown timeouts NEVER call this procedure.
        UPDATE I WITH (UPDLOCK)
           SET IndentStatus = CASE WHEN @ResultStatus = N'FAILED' THEN N'PENDING'
                                   ELSE N'APPROVED' END,
               ApprovedByUserCode = CASE WHEN @ResultStatus = N'FAILED' THEN NULL
                                         ELSE I.ApprovedByUserCode END,
               ApprovedByRole = CASE WHEN @ResultStatus = N'FAILED' THEN NULL
                                     ELSE I.ApprovedByRole END,
               ApprovedAt = CASE WHEN @ResultStatus = N'FAILED' THEN NULL
                                  ELSE I.ApprovedAt END,
               SOStatus = @ResultStatus,
               SONumber = CASE WHEN @ResultStatus = N'CREATED' THEN @SONumber ELSE NULL END,
               SOGeneratedAt = CASE WHEN @ResultStatus = N'CREATED' THEN SYSUTCDATETIME() ELSE NULL END,
               SOErrorMessage = CASE WHEN @ResultStatus = N'FAILED'
                                     THEN COALESCE(NULLIF(@Message, N''), N'SAP returned no SO number.')
                                     ELSE NULL END,
               UpdatedAt = SYSUTCDATETIME(),
               UpdatedByUserCode = N'SAP_SO_SERVICE'
        FROM dbo.TB_MSAL_Indent AS I
        WHERE I.CompanyCode = 1070
          AND I.IndentId = @IndentId
          AND I.IndentStatus = N'APPROVED'
          AND I.SOStatus = N'PROCESSING'
          AND I.SONumber IS NULL
          AND I.UpdatedByUserCode = N'SAP_SO_SERVICE';

        IF @@ROWCOUNT <> 1
            THROW 51012, 'Could not complete SO; inspect current indent state.', 1;

        UPDATE dbo.TB_MSAL_SOAttemptAudit1070
           SET Outcome = @ResultStatus,
               CompletedAt = SYSUTCDATETIME(),
               SONumber = CASE WHEN @ResultStatus = N'CREATED' THEN @SONumber ELSE NULL END,
               ErrorMessage = CASE WHEN @ResultStatus = N'FAILED'
                               THEN COALESCE(NULLIF(@Message, N''), N'SAP returned no SO number.')
                               ELSE NULL END
        WHERE SOAttemptId = @SOAttemptId
          AND IndentId = @IndentId
          AND CompanyCode = 1070
          AND Outcome = N'PROCESSING';

        IF @@ROWCOUNT <> 1
            THROW 51012, 'Could not finalize SO attempt audit.', 1;

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;
GO
