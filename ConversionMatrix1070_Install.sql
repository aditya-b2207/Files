USE [SalesOrderUAT];
GO
/* Crop Care 1070 – Conversion Matrix admin module.
   Run after dbo.TB_MSAL_ConversionMaster exists. Requires dbo.Users and dbo.TB_PriceMaster.
   This script NEVER alters 1049/1054 objects or removes existing conversion rows.
*/
IF OBJECT_ID(N'dbo.TB_MSAL_ConversionAdmin1070', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.TB_MSAL_ConversionAdmin1070
    (
        UserCode NVARCHAR(50) NOT NULL PRIMARY KEY,
        IsActive BIT NOT NULL CONSTRAINT DF_ConversionAdmin1070_Active DEFAULT (1),
        GrantedAt DATETIME2(3) NOT NULL CONSTRAINT DF_ConversionAdmin1070_Date DEFAULT (SYSUTCDATETIME())
    );
END;
GO
/* SECURITY: A DBA must explicitly grant the right to a real admin UserCode.
   Do NOT add all users or customers. Example, only after approval:
   INSERT dbo.TB_MSAL_ConversionAdmin1070(UserCode) VALUES (N'<approved_admin_user_code>');
*/
IF OBJECT_ID(N'dbo.TB_MSAL_ConversionUploadAudit1070', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.TB_MSAL_ConversionUploadAudit1070
    (
        BatchId UNIQUEIDENTIFIER NOT NULL PRIMARY KEY,
        OriginalFileName NVARCHAR(200) NOT NULL,
        SourceFile NVARCHAR(260) NOT NULL,
        RowsSaved INT NOT NULL,
        UploadedByUserCode NVARCHAR(50) NOT NULL,
        UploadedAt DATETIME2(3) NOT NULL CONSTRAINT DF_ConversionUpload1070_Date DEFAULT (SYSUTCDATETIME())
    );
END;
GO
IF OBJECT_ID(N'dbo.TB_MSAL_ConversionHistory1070', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.TB_MSAL_ConversionHistory1070
    (
        HistoryId BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,
        ConversionId BIGINT NOT NULL,
        ChangeAction NVARCHAR(20) NOT NULL,
        ChangedByUserCode NVARCHAR(50) NOT NULL,
        ChangedAt DATETIME2(3) NOT NULL CONSTRAINT DF_ConversionHistory1070_Date DEFAULT (SYSUTCDATETIME()),
        Details NVARCHAR(1000) NULL
    );
    CREATE INDEX IX_ConversionHistory1070_Conversion
        ON dbo.TB_MSAL_ConversionHistory1070(ConversionId, HistoryId DESC);
END;
GO
IF TYPE_ID(N'dbo.MSAL_ConversionImport1070') IS NULL
BEGIN
    EXEC(N'
        CREATE TYPE dbo.MSAL_ConversionImport1070 AS TABLE
        (
            RowNumber INT NOT NULL PRIMARY KEY,
            MaterialCode NVARCHAR(50) NULL,
            MaterialDescription NVARCHAR(255) NULL,
            ProductName NVARCHAR(200) NULL,
            ProductCategory NVARCHAR(100) NULL,
            TechnicalName NVARCHAR(500) NULL,
            SKUQuantity DECIMAL(18,4) NULL,
            SKUUnit NVARCHAR(10) NULL,
            UnitsPerCase DECIMAL(18,4) NULL,
            OrderUnit NVARCHAR(20) NULL,
            SAPBaseUOM NVARCHAR(10) NULL,
            MinOrderQty DECIMAL(18,4) NULL,
            OrderMultiple DECIMAL(18,4) NULL,
            IsActive BIT NULL,
            ClientIssue NVARCHAR(1000) NULL
        )');
END;
GO

CREATE OR ALTER PROCEDURE dbo.USP_MSAL_CheckConversionAdmin1070
    @ActorUserCode NVARCHAR(50)
AS
BEGIN
    SET NOCOUNT ON;
    SET @ActorUserCode = NULLIF(LTRIM(RTRIM(@ActorUserCode)), N'');
    IF @ActorUserCode IS NULL OR NOT EXISTS
    (
        SELECT 1
        FROM dbo.Users U
        INNER JOIN dbo.TB_MSAL_ConversionAdmin1070 A
            ON A.UserCode = U.UserCode AND A.IsActive = 1
        WHERE U.CompanyCode = 1070
          AND U.UserCode = @ActorUserCode
          AND U.IsActive = 1
    )
        THROW 51001, 'User is not permitted to manage conversion matrix.', 1;
END;
GO

CREATE OR ALTER PROCEDURE dbo.USP_MSAL_GetConversionMatrix1070
    @ActorUserCode NVARCHAR(50),
    @Search NVARCHAR(120) = NULL,
    @Status NVARCHAR(20) = NULL,
    @PageNumber INT = 1,
    @PageSize INT = 20
AS
BEGIN
    SET NOCOUNT ON;
    EXEC dbo.USP_MSAL_CheckConversionAdmin1070 @ActorUserCode;
    IF @PageNumber IS NULL OR @PageNumber < 1 OR @PageSize IS NULL OR @PageSize < 1 OR @PageSize > 100
        THROW 51003, 'Invalid pagination values.', 1;
    SET @Search = NULLIF(LTRIM(RTRIM(@Search)), N'');
    SET @Status = UPPER(NULLIF(LTRIM(RTRIM(@Status)), N''));
    IF @Status IS NOT NULL AND @Status NOT IN (N'ACTIVE', N'INACTIVE', N'CONFLICT')
        THROW 51003, 'Status must be ACTIVE, INACTIVE or CONFLICT.', 1;

    ;WITH ActiveConfigs AS
    (
        SELECT MaterialCode, SKUQuantity, SKUUnit, UnitsPerCase, OrderUnit,
               EquivalentQuantity, EquivalentUnit, SAPBaseUOM, MinOrderQty, OrderMultiple
        FROM dbo.TB_MSAL_ConversionMaster
        WHERE CompanyCode = 1070 AND IsActive = 1
        GROUP BY MaterialCode, SKUQuantity, SKUUnit, UnitsPerCase, OrderUnit,
                 EquivalentQuantity, EquivalentUnit, SAPBaseUOM, MinOrderQty, OrderMultiple
    ),
    ConfigCounts AS
    (
        SELECT MaterialCode, COUNT_BIG(*) AS ActiveConfigCount
        FROM ActiveConfigs GROUP BY MaterialCode
    )
    SELECT
        C.ConversionId, C.CompanyCode, C.MaterialCode, C.MaterialDescription,
        C.ProductName, C.ProductCategory, C.TechnicalName,
        C.SKUQuantity, C.SKUUnit, C.OrderUnit, C.UnitsPerCase,
        C.EquivalentQuantity, C.EquivalentUnit,
        CONCAT(FORMAT(C.EquivalentQuantity, N'0.####', N'en-US'), N' ', C.EquivalentUnit) AS CaseConversion,
        C.SAPBaseUOM, C.MinOrderQty, C.OrderMultiple,
        C.IsActive, C.SourceFile, C.SourceRowNumber, C.CreatedAt, C.UpdatedAt,
        CASE WHEN C.IsActive = 0 THEN N'INACTIVE'
             WHEN ISNULL(CC.ActiveConfigCount,0) > 1 THEN N'CONFLICT'
             ELSE N'ACTIVE'
        END AS ConversionStatus
    INTO #MatchedConversions
    FROM dbo.TB_MSAL_ConversionMaster C
    LEFT JOIN ConfigCounts CC ON CC.MaterialCode = C.MaterialCode
    WHERE C.CompanyCode = 1070
      AND (@Search IS NULL OR C.MaterialCode LIKE N'%' + @Search + N'%'
          OR C.MaterialDescription LIKE N'%' + @Search + N'%'
          OR C.ProductName LIKE N'%' + @Search + N'%');

    SELECT
        ConversionId, CompanyCode, MaterialCode, MaterialDescription,
        ProductName, ProductCategory, TechnicalName,
        SKUQuantity, SKUUnit, OrderUnit, UnitsPerCase,
        EquivalentQuantity, EquivalentUnit, CaseConversion,
        SAPBaseUOM, MinOrderQty, OrderMultiple, IsActive,
        SourceFile, SourceRowNumber, CreatedAt, UpdatedAt, ConversionStatus
    FROM #MatchedConversions
    WHERE @Status IS NULL OR ConversionStatus = @Status
    ORDER BY MaterialCode, ConversionId
    OFFSET (CONVERT(BIGINT,@PageNumber)-1) * @PageSize ROWS
    FETCH NEXT @PageSize ROWS ONLY;

    SELECT COUNT(*) AS TotalRecords
    FROM #MatchedConversions
    WHERE @Status IS NULL OR ConversionStatus = @Status;
END;
GO

/* IMPORTANT:
   - @Commit=0: Preview, no writes.
   - @Commit=1: Revalidates inside a transaction, writes ALL rows only if ALL valid.
   - Existing active conversion for a material is an error, not overwritten.
   - A price master match is required to reject unknown material codes.
   - Exact source row + uploaded batch ID make uploads auditable.
*/
CREATE OR ALTER PROCEDURE dbo.USP_MSAL_PreviewOrSaveConversionExcel1070
    @ActorUserCode NVARCHAR(50),
    @OriginalFileName NVARCHAR(200),
    @Rows dbo.MSAL_ConversionImport1070 READONLY,
    @Commit BIT = 0
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    EXEC dbo.USP_MSAL_CheckConversionAdmin1070 @ActorUserCode;
    SET @ActorUserCode = LTRIM(RTRIM(@ActorUserCode));
    SET @OriginalFileName = NULLIF(LTRIM(RTRIM(@OriginalFileName)), N'');
    IF @OriginalFileName IS NULL OR LEN(@OriginalFileName) > 200
        THROW 51003, 'OriginalFileName is required and must be <= 200 characters.', 1;
    IF (SELECT COUNT_BIG(*) FROM @Rows) = 0
       OR (SELECT COUNT_BIG(*) FROM @Rows) > 2000
        THROW 51003, 'Upload must contain 1 to 2000 data rows.', 1;
    IF @Commit NOT IN (0,1) OR @Commit IS NULL
        THROW 51003, 'Invalid Commit value.', 1;

    DECLARE @BatchId UNIQUEIDENTIFIER = NULL;
    DECLARE @SourceFile NVARCHAR(260);
    DECLARE @SavedRows INT = 0, @ErrorRows INT = 0;
    DECLARE @LockResult INT;

    IF @Commit = 1
    BEGIN
        BEGIN TRANSACTION;
        EXEC @LockResult = sys.sp_getapplock
            @Resource = N'MSALConversionAdmin1070',
            @LockMode = N'Exclusive', @LockOwner = N'Transaction', @LockTimeout = 10000;
        IF @LockResult < 0
            THROW 51018, 'Conversion Matrix is busy. Retry.', 1;
    END;

    SELECT
        R.RowNumber, R.MaterialCode, R.MaterialDescription, R.ProductName,
        R.ProductCategory, R.TechnicalName, R.SKUQuantity, R.SKUUnit,
        R.UnitsPerCase, R.OrderUnit, R.SAPBaseUOM,
        R.MinOrderQty, R.OrderMultiple, R.IsActive,
        CASE WHEN R.SKUUnit = N'ML' THEN N'LTR'
             WHEN R.SKUUnit = N'GM' THEN N'KG' ELSE NULL END AS EquivalentUnit,
        TRY_CONVERT(DECIMAL(18,4),
            (CONVERT(DECIMAL(28,8), R.SKUQuantity) *
             CONVERT(DECIMAL(28,8), R.UnitsPerCase)) / 1000
        ) AS EquivalentQuantity,
        NULLIF(CONCAT(
            CASE WHEN NULLIF(LTRIM(RTRIM(R.ClientIssue)),N'') IS NOT NULL
                 THEN CONCAT(LEFT(R.ClientIssue,700), N'; ') ELSE N'' END,
            CASE WHEN NULLIF(LTRIM(RTRIM(R.MaterialCode)),N'') IS NULL
                 THEN N'MaterialCode is required; ' ELSE N'' END,
            CASE WHEN LEN(R.MaterialCode) > 50
                 THEN N'MaterialCode exceeds 50 chars; ' ELSE N'' END,
            CASE WHEN R.SKUQuantity IS NULL OR R.SKUQuantity <= 0
                 THEN N'SKUQuantity must be positive; ' ELSE N'' END,
            CASE WHEN R.UnitsPerCase IS NULL OR R.UnitsPerCase <= 0
                 THEN N'UnitsPerCase must be positive; ' ELSE N'' END,
            CASE WHEN R.SKUUnit IS NULL OR R.SKUUnit NOT IN (N'ML',N'GM')
                 THEN N'SKUUnit must be ML or GM; ' ELSE N'' END,
            CASE WHEN R.OrderUnit IS NULL OR R.OrderUnit <> N'CASE'
                 THEN N'OrderUnit must be CASE; ' ELSE N'' END,
            CASE WHEN R.IsActive IS NULL
                 THEN N'IsActive must be Yes/No; ' ELSE N'' END,
            CASE WHEN R.MinOrderQty IS NOT NULL AND R.MinOrderQty <= 0
                 THEN N'MinOrderQty must be positive; ' ELSE N'' END,
            CASE WHEN R.OrderMultiple IS NOT NULL AND R.OrderMultiple <= 0
                 THEN N'OrderMultiple must be positive; ' ELSE N'' END,
            CASE WHEN R.SKUQuantity IS NOT NULL AND R.UnitsPerCase IS NOT NULL AND
                        TRY_CONVERT(DECIMAL(18,4),
                            (CONVERT(DECIMAL(28,8),R.SKUQuantity) *
                             CONVERT(DECIMAL(28,8),R.UnitsPerCase)) / 1000) IS NULL
                 THEN N'Equivalent quantity is too large; ' ELSE N'' END,
            CASE WHEN NOT EXISTS
                 (SELECT 1 FROM dbo.TB_PriceMaster P
                  WHERE P.CompanyCode = 1070
                    AND P.Material_Number = R.MaterialCode
                    AND (P.Deletion_Indicator IS NULL OR P.Deletion_Indicator <> N'X'))
                 THEN N'Material not found in active 1070 Price Master; ' ELSE N'' END,
            CASE WHEN (SELECT COUNT_BIG(*) FROM @Rows X
                       WHERE X.MaterialCode = R.MaterialCode) > 1
                 THEN N'MaterialCode repeated in uploaded file; ' ELSE N'' END,
            CASE WHEN R.IsActive = 1 AND EXISTS
                 (SELECT 1 FROM dbo.TB_MSAL_ConversionMaster C WITH (UPDLOCK, HOLDLOCK)
                  WHERE C.CompanyCode = 1070 AND C.MaterialCode = R.MaterialCode
                    AND C.IsActive = 1)
                 THEN N'Active mapping already exists: deactivate existing mapping before upload; '
                 ELSE N'' END
        ),N'') AS ErrorMessage
    INTO #ValidatedRows
    FROM @Rows R;

    SELECT @ErrorRows = COUNT(*)
    FROM #ValidatedRows WHERE ErrorMessage IS NOT NULL;

    IF @Commit = 1 AND @ErrorRows = 0
    BEGIN
        SET @BatchId = NEWID();
        SET @SourceFile =
            CONVERT(NVARCHAR(36), @BatchId) + N'_' + LEFT(@OriginalFileName,200);
        DECLARE @Saved TABLE (ConversionId BIGINT, RowNumber INT);
        INSERT dbo.TB_MSAL_ConversionMaster
        (
            CompanyCode, MaterialCode, MaterialDescription,
            ProductName, ProductCategory, TechnicalName,
            SKUQuantity, SKUUnit, OrderUnit, UnitsPerCase,
            SAPBaseUOM, MinOrderQty, OrderMultiple, IsActive,
            SourceFile, SourceRowNumber
        )
        OUTPUT inserted.ConversionId, inserted.SourceRowNumber
            INTO @Saved (ConversionId, RowNumber)
        SELECT
            1070, MaterialCode, MaterialDescription,
            ProductName, ProductCategory, TechnicalName,
            SKUQuantity, SKUUnit, OrderUnit, UnitsPerCase,
            SAPBaseUOM, MinOrderQty, OrderMultiple, IsActive,
            @SourceFile, RowNumber
        FROM #ValidatedRows;

        SET @SavedRows = @@ROWCOUNT;
        INSERT dbo.TB_MSAL_ConversionUploadAudit1070
            (BatchId, OriginalFileName, SourceFile, RowsSaved, UploadedByUserCode)
        VALUES
            (@BatchId, @OriginalFileName, @SourceFile, @SavedRows, @ActorUserCode);

        INSERT dbo.TB_MSAL_ConversionHistory1070
            (ConversionId, ChangeAction, ChangedByUserCode, Details)
        SELECT S.ConversionId, N'UPLOAD', @ActorUserCode,
               CONCAT(N'Excel upload batch ', CONVERT(NVARCHAR(36),@BatchId),
                      N'; file ', @OriginalFileName, N'; row ', S.RowNumber)
        FROM @Saved S;
    END;

    -- FIRST result set: every uploaded row and its validation result.
    SELECT RowNumber, MaterialCode, MaterialDescription,
           SKUQuantity, SKUUnit, UnitsPerCase,
           OrderUnit, EquivalentQuantity, EquivalentUnit,
           IsActive, CASE WHEN ErrorMessage IS NULL THEN N'VALID' ELSE N'ERROR' END AS RowStatus,
           ErrorMessage
    FROM #ValidatedRows ORDER BY RowNumber;

    -- SECOND result set: summary. Return 422 when save was blocked.
    SELECT CAST(CASE WHEN @Commit=1 AND @ErrorRows>0 THEN 422 ELSE 200 END AS INT) AS StatusCode,
           CAST((SELECT COUNT(*) FROM #ValidatedRows) AS INT) AS TotalRows,
           CAST((SELECT COUNT(*) FROM #ValidatedRows) - @ErrorRows AS INT) AS ValidRows,
           @ErrorRows AS ErrorRows,
           @SavedRows AS SavedRows,
           @BatchId AS BatchId,
           CASE WHEN @Commit=1 AND @ErrorRows=0 THEN N'SAVED'
                WHEN @Commit=1 THEN N'NOT_SAVED'
                ELSE N'PREVIEW' END AS Action;

    IF @Commit = 1 COMMIT TRANSACTION;
END;
GO

CREATE OR ALTER PROCEDURE dbo.USP_MSAL_SetConversionActive1070
    @ActorUserCode NVARCHAR(50),
    @ConversionId BIGINT,
    @IsActive BIT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    EXEC dbo.USP_MSAL_CheckConversionAdmin1070 @ActorUserCode;
    IF @ConversionId IS NULL OR @ConversionId <= 0 OR @IsActive IS NULL
        THROW 51003, 'Valid ConversionId and IsActive are required.', 1;

    BEGIN TRY
        BEGIN TRANSACTION;
        DECLARE @LockResult INT;
        EXEC @LockResult = sys.sp_getapplock
            @Resource = N'MSALConversionAdmin1070',
            @LockMode = N'Exclusive', @LockOwner = N'Transaction', @LockTimeout = 10000;
        IF @LockResult < 0 THROW 51018, 'Conversion Matrix is busy.', 1;

        DECLARE @MaterialCode NVARCHAR(50), @Current BIT;
        SELECT @MaterialCode = MaterialCode, @Current = IsActive
        FROM dbo.TB_MSAL_ConversionMaster WITH (UPDLOCK, HOLDLOCK)
        WHERE CompanyCode = 1070 AND ConversionId = @ConversionId;

        IF @MaterialCode IS NULL THROW 51011, 'Conversion does not exist.', 1;
        IF @Current = @IsActive
        BEGIN
            COMMIT TRANSACTION;
            SELECT @ConversionId AS ConversionId, @IsActive AS IsActive, N'UNCHANGED' AS Action;
            RETURN;
        END;

        -- Do not activate if another material configuration is already active.
        IF @IsActive = 1 AND EXISTS
        (
            SELECT 1 FROM dbo.TB_MSAL_ConversionMaster C WITH (UPDLOCK, HOLDLOCK)
            WHERE C.CompanyCode=1070 AND C.MaterialCode=@MaterialCode
              AND C.IsActive=1 AND C.ConversionId<>@ConversionId
        )
            THROW 51012, 'Another active CASE conversion exists for this material. Deactivate it first.', 1;

        UPDATE dbo.TB_MSAL_ConversionMaster
        SET IsActive = @IsActive, UpdatedAt = SYSUTCDATETIME()
        WHERE CompanyCode=1070 AND ConversionId=@ConversionId;

        INSERT dbo.TB_MSAL_ConversionHistory1070
            (ConversionId, ChangeAction, ChangedByUserCode, Details)
        VALUES
            (@ConversionId, CASE WHEN @IsActive=1 THEN N'ACTIVATED' ELSE N'DEACTIVATED' END,
             @ActorUserCode, CONCAT(N'MaterialCode=',@MaterialCode));

        COMMIT TRANSACTION;
        SELECT @ConversionId AS ConversionId, @IsActive AS IsActive,
               CASE WHEN @IsActive=1 THEN N'ACTIVATED' ELSE N'DEACTIVATED' END AS Action;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT>0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH
END;
GO

CREATE OR ALTER PROCEDURE dbo.USP_MSAL_GetConversionHistory1070
    @ActorUserCode NVARCHAR(50),
    @ConversionId BIGINT
AS
BEGIN
    SET NOCOUNT ON;
    EXEC dbo.USP_MSAL_CheckConversionAdmin1070 @ActorUserCode;
    IF @ConversionId IS NULL OR @ConversionId<=0
        THROW 51003, 'ConversionId must be positive.', 1;
    SELECT H.HistoryId, H.ConversionId, H.ChangeAction, H.ChangedByUserCode,
           H.ChangedAt, H.Details
    FROM dbo.TB_MSAL_ConversionHistory1070 H
    INNER JOIN dbo.TB_MSAL_ConversionMaster C ON C.ConversionId=H.ConversionId
    WHERE C.CompanyCode=1070 AND H.ConversionId=@ConversionId
    ORDER BY H.HistoryId DESC;
END;
GO
