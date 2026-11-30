/****** Object:  StoredProcedure [dbo].[GetUserCustomers]    Script Date: 11/30/2026 1:09:29 PM ******/
SET ANSI_NULLS ON
GO

SET QUOTED_IDENTIFIER ON
GO


CREATE PROCEDURE [dbo].[GetUserCustomers]
    @UserCode NVARCHAR(50)
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @RoleName NVARCHAR(50);

    SELECT @RoleName = RM.RoleName
    FROM dbo.Users UM
    INNER JOIN dbo.Roles RM ON UM.RoleId = RM.RoleId
    WHERE UM.UserCode = @UserCode;

    -- normalize
    SET @RoleName = UPPER(LTRIM(RTRIM(@RoleName)));

    IF (@RoleName = 'CUSTOMER')
    BEGIN
        SELECT DISTINCT CustomerCode, CustomerName
        FROM dbo.TB_CustomerMaster
        WHERE CustomerCode = @UserCode;
        RETURN;
    END

    IF (@RoleName = 'TM')
    BEGIN


        SELECT DISTINCT CustomerCode, CustomerName
        FROM dbo.TB_CustomerMaster
        WHERE TM = @UserCode;
        RETURN;
    END

    IF (@RoleName = 'RM')
    BEGIN
	 SELECT DISTINCT CustomerCode, CustomerName
        FROM dbo.TB_CustomerMaster
        WHERE TM = @UserCode

        UNION

        SELECT DISTINCT C.CustomerCode, C.CustomerName
        FROM dbo.TB_CustomerMaster C
        INNER JOIN dbo.Users U ON C.TM = U.UserCode
        WHERE U.RepManCode = @UserCode;
        RETURN;
    END

    IF (@RoleName = 'ZM')
    BEGIN
        SELECT DISTINCT CustomerCode, CustomerName
        FROM dbo.TB_CustomerMaster
        WHERE TM = @UserCode

        UNION

        SELECT DISTINCT C.CustomerCode, C.CustomerName
        FROM dbo.TB_CustomerMaster C
        INNER JOIN dbo.Users TM ON C.TM = TM.UserCode
        WHERE TM.RepManCode = @UserCode

        UNION

        SELECT DISTINCT C.CustomerCode, C.CustomerName
        FROM dbo.TB_CustomerMaster C
        INNER JOIN dbo.Users TM ON C.TM = TM.UserCode
        INNER JOIN dbo.Users RM ON TM.RepManCode = RM.UserCode
        WHERE RM.RepManCode = @UserCode;
        RETURN;
    END

    IF (@RoleName = 'NSM')
    BEGIN
        SELECT DISTINCT C.CustomerCode, C.CustomerName
        FROM dbo.TB_CustomerMaster C
        WHERE
            C.TM IN (SELECT U.UserCode FROM dbo.Users U WHERE U.RepManCode = @UserCode)
         OR C.TM IN (
                SELECT TM.UserCode
                FROM dbo.Users TM
                INNER JOIN dbo.Users ZM ON TM.RepManCode = ZM.UserCode
                WHERE ZM.RepManCode = @UserCode
            )
         OR C.TM IN (
                SELECT TM.UserCode
                FROM dbo.Users TM
                INNER JOIN dbo.Users RM ON TM.RepManCode = RM.UserCode
                INNER JOIN dbo.Users ZM ON RM.RepManCode = ZM.UserCode
                WHERE ZM.RepManCode = @UserCode
            );
        RETURN;
    END

    IF (@RoleName IN ('BUSINESSADMIN','BHM'))
    BEGIN
        SELECT DISTINCT CustomerCode, CustomerName
        FROM dbo.TB_CustomerMaster;
        RETURN;
    END

    -- Unknown/missing role: return empty set with the expected schema
    SELECT CustomerCode, CustomerName
    FROM dbo.TB_CustomerMaster
    WHERE 1 = 0;
END
GO

