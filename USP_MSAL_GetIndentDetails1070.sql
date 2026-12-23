/*
    Crop Care 1070: read-only INDENT DETAIL for PENDING, APPROVED, REJECTED.
    Uses snapshots from TB_MSAL_Indent / TB_MSAL_IndentItems.
    Follows EXACT customer + 3-hop Users.RepManCode visibility as GetIndentList1070.

    Result 1: one indent header
    Result 2: saved indent item snapshots
    Result 3: active mapped eligible decision makers (TM/RM/COMMERCIAL)

    @ActorUserCode is the requesting user (decrypted by the existing API filter).
    Role/company and hierarchy are checked in SQL.
    51003 invalid input; 51011 not found; 51001 unauthorized.

    IMPORTANT: The actor's identity must be tied to the authenticated session by
    the application auth design. Encryption alone is not identity verification.
    Commercial/PCH mapping requires verification in UAT.
*/
SET ANSI_NULLS ON;
GO
SET QUOTED_IDENTIFIER ON;
GO
CREATE OR ALTER PROCEDURE dbo.USP_MSAL_GetIndentDetails1070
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
        I.ApprovedByUserCode, I.ApprovedByRole, I.ApprovedAt,
        I.RejectedByUserCode, I.RejectedAt, I.RejectionReason,
        I.SOStatus, I.SONumber, I.SOGeneratedAt, I.SOErrorMessage,
        I.UpdatedByUserCode, I.UpdatedAt,
        CAST(CASE
            WHEN I.IndentStatus = N'PENDING'
                 AND I.SOStatus = N'NOT_CREATED'
                 AND @ActorRoleId IN (2,3,9)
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
     AND U.RoleId IN (2,3,9)
    WHERE I.CompanyCode = 1070 AND I.IndentId = @IndentId
    ORDER BY ApproverRole, ApproverUserCode;
END;
GO
