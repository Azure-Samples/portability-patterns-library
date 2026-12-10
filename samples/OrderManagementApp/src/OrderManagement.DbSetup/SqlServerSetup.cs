using Dapper;
using DbUp;
using Microsoft.Data.SqlClient;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Options;
using OrderManagement.Shared.Configuration;
using OrderManagement.Shared.Identity;
using OrderManagement.Shared.Persistence;

namespace OrderManagement.DbSetup;

/// <summary>
/// The orders database (the <c>sql</c> connection): its migrations (<c>dbo.Orders</c>), and a
/// database user per service with only the rights its statements need. On Azure the users are the
/// services' Entra identities (<c>SQL_API_CLIENT_ID</c>, <c>SQL_PROCESSOR_CLIENT_ID</c>: their managed
/// identities' client IDs); elsewhere they are SQL logins (<c>SQL_API_PASSWORD</c>,
/// <c>SQL_PROCESSOR_PASSWORD</c>). Services that share one Entra identity share one user.
/// </summary>
public sealed class SqlServerSetup(
    IOptions<SqlOptions> options,
    IOptions<DbSetupOptions> setup,
    WorkloadIdentity identity,
    IConfiguration configuration,
    ILoggerFactory loggerFactory)
{
    private readonly ILogger _logger = loggerFactory.CreateLogger<SqlServerSetup>();

    internal sealed record Principal(string Name, string? ClientId, string? Password, string Permissions);

    public async Task RunAsync(CancellationToken cancellationToken)
    {
        var admin = DatabaseLogin.Create(configuration, identity, "SQL_ADMIN_USERNAME", "SQL_ADMIN_PASSWORD",
            DatabaseLogin.SqlScope, tokenNeedsUserName: false);
        var connections = new SqlConnectionFactory(options, admin);
        var target = connections.Options;

        // What each service's statements need (Shared/Persistence/SqlOrderStore.cs): the api reads a
        // customer's orders; the processor inserts an order once (MERGE ... WHEN NOT MATCHED) and reads
        // it back before releasing a dead-lettered order's stock.
        Principal[] principals = ShareUsers(
        [
            ReadPrincipal("api", "SQL_API", "SELECT"),
            ReadPrincipal("processor", "SQL_PROCESSOR", "SELECT, INSERT")
        ]);

        _logger.LogInformation("Setting up SQL host {Host}, database {Database}", target.Host, target.Database);

        // SQL logins live in master, and a SQL Server container starts without the application
        // database. With Entra users only (Azure SQL) the database exists and master is not needed.
        var loginPrincipals = principals.Where(principal => principal.ClientId is null).ToList();
        var useMaster = !admin.UsesToken || loginPrincipals.Count > 0;

        await using var session = await setup.Value.CreateConnectPipeline($"SQL Server {target.Host}", _logger, retryLoginFailure: admin.UsesToken)
            .ExecuteAsync(async token => await connections.OpenAsync(useMaster ? "master" : null, token), cancellationToken);

        if (useMaster)
        {
            await EnsureDatabaseAsync(session, target.Database!, cancellationToken);
            foreach (var principal in loginPrincipals)
            {
                await EnsureLoginAsync(session, principal, cancellationToken);
            }
        }

        // The journal is dbo.SchemaVersions.
        Migrations.Apply(DeployChanges.To.SqlDatabase(() => connections.CreateConnection()), "SqlServer", loggerFactory);

        await using var applicationDatabase = useMaster ? await connections.OpenAsync(cancellationToken) : null;
        var database = applicationDatabase ?? session;
        foreach (var principal in principals)
        {
            await EnsureUserAsync(database, principal, cancellationToken);
            await database.ExecuteAsync(new CommandDefinition(
                $"GRANT {principal.Permissions} ON dbo.Orders TO [{principal.Name}];", cancellationToken: cancellationToken));
            _logger.LogInformation("Database user {User} has {Permissions} on dbo.Orders", principal.Name, principal.Permissions);
        }
    }

    /// <summary>
    /// Services that share one Entra identity (deployed with <c>-SharedWorkloadIdentity</c>) sign in
    /// as one database user, so they get one, named after all of them, with the rights of each. A
    /// database can't hold two users for one identity.
    /// </summary>
    internal static Principal[] ShareUsers(IEnumerable<Principal> principals) =>
        principals
            .GroupBy(principal => (principal.ClientId, Login: principal.ClientId is null ? principal.Name : null))
            .Select(group => group.Count() == 1 ? group.First() : new Principal(
                string.Join('-', group.Select(principal => principal.Name)),
                group.Key.ClientId,
                null,
                string.Join(", ", group
                    .SelectMany(principal => principal.Permissions.Split(',', StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries))
                    .Distinct(StringComparer.OrdinalIgnoreCase))))
            .ToArray();

    private Principal ReadPrincipal(string name, string prefix, string permissions)
    {
        var clientId = Value($"{prefix}_CLIENT_ID");
        var password = Value($"{prefix}_PASSWORD");

        if (clientId is not null)
        {
            if (!Guid.TryParse(clientId, out var parsed))
            {
                throw new InvalidOperationException($"{prefix}_CLIENT_ID is not a valid client ID.");
            }

            return new Principal(name, parsed.ToString("D"), null, permissions);
        }

        return password is not null
            ? new Principal(name, null, password, permissions)
            : throw new InvalidOperationException(
                $"No principal for '{name}': set {prefix}_CLIENT_ID (Entra) or {prefix}_PASSWORD (SQL login).");
    }

    private async Task EnsureDatabaseAsync(SqlConnection master, string databaseName, CancellationToken cancellationToken)
    {
        // The database name cannot be parameterized in CREATE DATABASE, so it is quoted instead.
        var quoted = databaseName.Replace("]", "]]", StringComparison.Ordinal);
        var created = await master.ExecuteScalarAsync<int>(new CommandDefinition(
            $"IF DB_ID(@databaseName) IS NULL BEGIN CREATE DATABASE [{quoted}]; SELECT 1; END ELSE SELECT 0;",
            new { databaseName }, cancellationToken: cancellationToken));

        _logger.LogInformation(created == 1 ? "Created database {Database}" : "Database {Database} exists", databaseName);
    }

    private async Task EnsureLoginAsync(SqlConnection master, Principal principal, CancellationToken cancellationToken)
    {
        // ALTER when it exists, so a changed (rotated) password takes effect. CREATE/ALTER LOGIN
        // take no parameters, so the statement is built on the server from a parameter: the
        // password never appears in the command text. SQL Server stores only its hash.
        await master.ExecuteAsync(new CommandDefinition(
            $"""
            DECLARE @password_literal NVARCHAR(400) = N'''' + REPLACE(@password, N'''', N'''''') + N'''';
            DECLARE @sql NVARCHAR(MAX) =
                CASE WHEN SUSER_ID(N'{principal.Name}') IS NULL THEN N'CREATE' ELSE N'ALTER' END +
                N' LOGIN [{principal.Name}] WITH PASSWORD = ' + @password_literal;
            EXEC sp_executesql @sql;
            """, new { password = principal.Password }, cancellationToken: cancellationToken));

        _logger.LogInformation("SQL login {Login} is set", principal.Name);
    }

    private static Task EnsureUserAsync(SqlConnection database, Principal principal, CancellationToken cancellationToken)
    {
        if (principal.ClientId is not null)
        {
            // A user for an Entra application or managed identity, created from its SID: the
            // client ID's bytes. FROM EXTERNAL PROVIDER would look the identity up in Microsoft
            // Graph, which needs the server to have an identity with Directory Readers, a role only
            // a tenant administrator can grant. CREATE USER takes no parameters, so the SID literal
            // is built on the server from one.
            return database.ExecuteAsync(new CommandDefinition(
                $"""
                IF DATABASE_PRINCIPAL_ID(N'{principal.Name}') IS NULL
                BEGIN
                    DECLARE @sid NVARCHAR(40) = CONVERT(NVARCHAR(40), CONVERT(VARBINARY(16), CAST(@clientId AS UNIQUEIDENTIFIER)), 1);
                    EXEC (N'CREATE USER [{principal.Name}] WITH SID = ' + @sid + N', TYPE = E;');
                END
                """, new { clientId = principal.ClientId }, cancellationToken: cancellationToken));
        }

        // Re-linking an existing user repairs it if the login was dropped and created again.
        return database.ExecuteAsync(new CommandDefinition(
            $"""
            IF DATABASE_PRINCIPAL_ID(N'{principal.Name}') IS NULL
                CREATE USER [{principal.Name}] FOR LOGIN [{principal.Name}];
            ELSE
                ALTER USER [{principal.Name}] WITH LOGIN = [{principal.Name}];
            """, cancellationToken: cancellationToken));
    }

    private string? Value(string key) => string.IsNullOrWhiteSpace(configuration[key]) ? null : configuration[key];
}
