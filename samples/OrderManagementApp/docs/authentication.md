# How authentication works

There are two kinds of authentication: **users** signing in to the app, and the **app's own
services** signing in to the queue, storage, the databases and each other. Paths are relative to
the sample folder, [samples/OrderManagementApp](../).

## Users

The app is written once, for Microsoft Entra ID: MSAL.js in the browser
([app.js](../src/OrderManagement.Api/wwwroot/js/app.js)) and Microsoft.Identity.Web in the API
([Program.cs](../src/OrderManagement.Api/Program.cs)). On Azure Local, Keycloak issues tokens shaped
like Entra's, so the code doesn't change.

1. The browser loads `/config.json` from the API: which identity provider, client ID and scope to use.
2. MSAL.js sends the user to Entra ID, or to Keycloak, which checks the password against Active
   Directory.
3. The browser calls `/api/...` with the access token.
4. The API checks the token (issuer, audience, scope `access_as_user`), then its `roles` claim:
   `Orders.Read` to list orders, `Orders.Create` to place one, `Inventory.Manage` to restock
   ([OrderAuthorization.cs](../src/OrderManagement.Api/OrderAuthorization.cs)).
5. To restock, the API calls the inventory service with its own token, not the user's (see
   [Calls between services](#calls-between-services)).

Only settings differ: the `apiAuthentication` and `spaSettings` parameters of
[app.bicep](../deploy/app.bicep). The registrations behind them are in
[app-identity.bicep](../infra/azure/app-identity.bicep) for Entra and
[realm.json](../infra/azurelocal/keycloak/realm.json) for Keycloak.

## Workloads

Each service (`api`, `processor`, `inventory`) runs as its own identity: its own Kubernetes service
account, named after it, and behind it its own managed identity on Azure or its own Keycloak client
on Azure Local. Each identity gets only what that service needs (to share one identity between the
API and the processor instead, see [below](#one-identity-for-the-api-and-the-processor-optional)):

| | api | processor | inventory |
|---|---|---|---|
| Queue | send | receive | none |
| Object storage | none | write | none |
| SQL (orders) | read | read, write | none |
| PostgreSQL (stock) | none | none | its own schema |
| Inventory service | `Inventory.Read`, `Inventory.Restock` | `Inventory.Reserve` | n/a |

The pods hold no secrets where the platform can give them an identity. The code picks its
credential from what the platform provides, with no platform switch:

| Service | Azure | Azure Local | Where the choice is made |
|---|---|---|---|
| Queue | [Entra Workload ID](https://learn.microsoft.com/azure/aks/workload-identity-overview) | the pod's Kubernetes token, exchanged at Keycloak for a token RabbitMQ accepts | [ServiceCollectionExtensions.cs](../src/OrderManagement.Shared/DependencyInjection/ServiceCollectionExtensions.cs) |
| Object storage | Entra Workload ID | S3 keys the platform issues to the namespace, limited to its own buckets, given only to the services connected to object storage | [ArchiveOptions.cs](../src/OrderManagement.Shared/Configuration/ArchiveOptions.cs) |
| SQL, PostgreSQL | Entra Workload ID: a database user for the service's managed identity | the service's own database login, with a password generated on site | [DatabaseLogin.cs](../src/OrderManagement.Shared/Identity/DatabaseLogin.cs) |
| Inventory service | Entra Workload ID: a token for the `oms-inventory` app | the same Keycloak token as for the queue, which also names `oms-inventory` | [ServiceCollectionExtensions.cs](../src/OrderManagement.Shared/DependencyInjection/ServiceCollectionExtensions.cs) |

On Azure Local, Keycloak plays Entra's part: it trusts the cluster's token issuer and checks tokens
with keys from the cluster's API server, so the exchange needs nothing in Azure.

| | Azure | Azure Local |
|---|---|---|
| Trusts the pod's token | Entra, through a federated identity credential on the service's managed identity | the service's Keycloak client, `workload-<service>` (`federated-jwt`) |
| Puts the token in the pod | Workload ID webhook | the Recipe Pack, through the container Recipe |
| Tells the app where to use it | `AZURE_CLIENT_ID`, `AZURE_TENANT_ID`, `AZURE_FEDERATED_TOKEN_FILE` | `IDENTITY_CLIENT_ID`, `IDENTITY_TOKEN_ENDPOINT`, `IDENTITY_TOKEN_FILE`, set by the Recipe Pack |
| Checks permissions | Azure RBAC, scoped to the queue and the container | the `rabbitmq_scopes` claim in the token |

### One identity for the API and the processor (optional)

A setting, `SharedWorkloadIdentity`, off by default, shows one identity shared by several workloads.
Turned on, the API and the processor run as one Kubernetes service account, `shared`, and sign in as
one identity; the inventory service, the database setup job and the platform's own identities don't
change.

- **Azure:** one user-assigned managed identity, `id-oms-shared`, with one federated credential for
  that service account, instead of `id-oms-api` and `id-oms-processor`. It gets both services'
  rights: send and receive on the queue, write to object storage, one SQL user (`api-processor`) with
  both services' rights, and the `Inventory.Read`, `Inventory.Restock` and `Inventory.Reserve` roles.
- **Azure Local:** one Keycloak client, `workload-shared`, whose federated subject is that service
  account, instead of `workload-api` and `workload-processor`
  ([realm-shared-workload.json](../infra/azurelocal/keycloak/realm-shared-workload.json)). Its tokens
  carry both clients' audiences, RabbitMQ scopes and inventory roles. Each service keeps its own
  database login.

The trade-off: fewer identities to manage, but each of the two services holds the other's
permissions too, so a flaw in one reaches what only the other needed. Per-service identities, the
default, keep least privilege.

To turn it on, set `"SharedWorkloadIdentity": true` in the target's `Common` section of
`scripts/settings.json` and run `setup-platform.ps1` and `deploy.ps1` again (`up.ps1` runs both). It
goes to every script that takes it: on Azure `provision-infra.ps1`, `configure-app-identity.ps1`
and `deploy/azure.ps1`; on Azure Local `keycloak.ps1` and `deploy/azurelocal.ps1`. With `azd`, run
`azd env set SHARED_WORKLOAD_IDENTITY true` before `azd up`. Setting it back to `false` and running
the same steps returns to per-service identities. On Azure, deployments only add: the identities and
role assignments of the other setting stay until you delete them, with nothing running as them. On
Azure Local, the Keycloak step removes the clients no longer used.

### Databases

No service is a database administrator. A one-off setup job,
[OrderManagement.DbSetup](../src/OrderManagement.DbSetup/Program.cs), runs at each deployment as
the administrator: it applies the [migrations](../src/OrderManagement.DbSetup/Migrations) with
[DbUp](https://dbup.readthedocs.io) and creates each service's database user with only the rights
above. To change the schema, add the next numbered `.sql` file.

- **Azure:** Azure SQL and PostgreSQL accept Entra sign-in only, with no passwords. Their
  administrator is a dedicated managed identity, `id-oms-db-admin`, used by the setup job alone. The
  services' users are their managed identities. A service starts only once its user exists: the
  deploy script then writes Secret `<service>-db-user`, which the Recipe Pack makes its containers
  wait for. Started earlier, it would fail to sign in repeatedly, which Microsoft Defender for Cloud
  reports as a brute-force attack.
- **Azure Local:** each service has its own database login. The deploy script generates the
  passwords on site into Secret `oms-db-passwords` and gives each service only its own, in
  `<service>-db-credentials`. See [Running on Azure Local](./run-on-azure-local.md#credentials) to
  change one.

### Calls between services

The API and the processor call the inventory service with their own tokens. It accepts only tokens
issued for it (audience `oms-inventory`) and checks their roles
([InventoryAuthentication.cs](../src/OrderManagement.Inventory/InventoryAuthentication.cs)). A
user's token never reaches it; the API checks the user's `Inventory.Manage` role before restocking.

- **Azure:** `oms-inventory` is an app registration with application roles
  ([app-identity.bicep](../infra/azure/app-identity.bicep)), assigned to the API's and processor's
  managed identities by
  [configure-app-identity.ps1](../scripts/infra/azure/configure-app-identity.ps1).
- **Azure Local:** `oms-inventory` is a Keycloak client with the same roles, assigned to the
  service accounts of `workload-api` and `workload-processor`
  ([realm.json](../infra/azurelocal/keycloak/realm.json)).

If RabbitMQ refuses the token, check these first:

| Symptom | Cause |
|---|---|
| Keycloak reports a signature validation failure | Keycloak can't read the cluster's signing keys; it needs the `system:service-account-issuer-discovery` role. |
| `client_not_found` from Keycloak | The realm's client authentication flow lacks `federated-jwt` (realms migrated from before Keycloak 26.8). |
| `Bad Certificate - selfsigned_peer` in the RabbitMQ log | Keycloak's certificate must come from a CA, not be self-signed. |

## Connect your Active Directory

On Azure Local, users and their roles come from Active Directory through Keycloak. The directory
needs:

- An OU for the app, `OMS`. Keycloak reads users and groups only from it.
- These groups in it. Granting access is adding people to them:

  | Group | Gets |
  |---|---|
  | `oms-app-readers` | `Orders.Read` |
  | `oms-app-writers` | `Orders.Create` |
  | `oms-inventory-admins` | `Inventory.Manage` and `Orders.Read` |
  | `oms-operators` | `Operations.Monitor`: the site's Grafana (dashboards, logs, traces) |
  | `oms-identity-admins` | Administration of the app's Keycloak realm, `oms`, and nothing else |
- A bind account for Keycloak, `svc-keycloak`, that Keycloak reads the OU's users and groups with.
  Like any domain account it can read the directory, but it can sign in only at the domain
  controllers.
- LDAPS on the domain controller, which needs a server certificate from a certificate authority.

[ad-setup.ps1](../scripts/infra/azurelocal/ad-setup.ps1) creates all of this and hands the bind
account and the CA certificate to the cluster. `up.ps1` runs it right after it creates the cluster,
and asks for a domain administrator's credentials. To change the directory later, run it yourself
from the management machine as a domain administrator:

```powershell
./scripts/infra/azurelocal/ad-setup.ps1 -ComputerName <domain controller> -DomainName <domain> `
    -KubeContext <cluster context>
```

If your directory already has these, run `up.ps1 -Skip ActiveDirectory`, and put the bind account in
`Keycloak.AdBindUpn` and the CA's certificate file in `Keycloak.AdCaCertificatePath`
([settings](./azure-local-settings.md#active-directory)): the first run asks for the bind password
and keeps it in the cluster. To change the bind password, run `ad-setup.ps1 -ResetBindPassword`, then
`keycloak.ps1`. To use an OU other than `OMS`, set `Keycloak.AdOuName`.
