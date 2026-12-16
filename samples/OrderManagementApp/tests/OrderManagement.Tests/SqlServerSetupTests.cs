using OrderManagement.DbSetup;

namespace OrderManagement.Tests;

/// <summary>The database users the setup job creates for the services' identities.</summary>
public sealed class SqlServerSetupTests
{
    private const string Shared = "11111111-1111-1111-1111-111111111111";

    [Fact]
    public void Gives_services_sharing_an_identity_one_user_with_the_rights_of_each()
    {
        var users = SqlServerSetup.ShareUsers(
        [
            new("api", Shared, null, "SELECT"),
            new("processor", Shared, null, "SELECT, INSERT"),
            new("inventory", "22222222-2222-2222-2222-222222222222", null, "SELECT")
        ]);

        Assert.Equal(
            [new("api-processor", Shared, null, "SELECT, INSERT"), new("inventory", "22222222-2222-2222-2222-222222222222", null, "SELECT")],
            users);
    }

    [Fact]
    public void Keeps_a_user_per_service_with_its_own_identity_or_login()
    {
        SqlServerSetup.Principal[] principals =
        [
            new("api", "33333333-3333-3333-3333-333333333333", null, "SELECT"),
            new("processor", "44444444-4444-4444-4444-444444444444", null, "SELECT, INSERT"),
            new("reporting", null, "secret-1", "SELECT"),
            new("archiver", null, "secret-2", "SELECT")
        ];

        Assert.Equal(principals, SqlServerSetup.ShareUsers(principals));
    }
}
