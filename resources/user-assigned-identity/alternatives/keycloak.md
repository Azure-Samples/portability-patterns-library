# Keycloak as an alternative to an Azure user-assigned managed identity

[Keycloak](https://www.keycloak.org/documentation) is an open-source identity provider (Apache-2.0) you run yourself, here in the Azure Local cluster. Each service that signs in gets a Keycloak client with a service account, in place of its own user-assigned identity. The client and its roles are kept in a Keycloak realm on site, not in Azure, and Azure services don't accept its tokens.

> **Scope:** this page covers the identity itself: what it is, sharing, lifecycle, permissions and audit. How a pod gets its token from Keycloak is on [Keycloak for workload identity](../../workload-identity/alternatives/keycloak.md), in the Microsoft Entra Workload ID guide. In the sample, the same Keycloak also signs users in. See [Keycloak with Active Directory](../../entra-id/alternatives/keycloak.md).

## User-assigned identity concepts in Keycloak

| User-assigned identity (Azure) | Keycloak (Azure Local) | Notes |
|---|---|---|
| User-assigned managed identity, a standalone Azure resource | Confidential client with a service account, in the realm | One client for each service that signs in, as one identity per service on Azure. |
| No secret to manage | Federated client authentication: the client trusts the token of one service account in the cluster | Keycloak's release notes say this "eliminates the need to assign and manage individual secrets for each client". |
| Tokens from the platform, through the Azure SDK | The pod's service account token, exchanged at Keycloak | Partly. The app uses an OAuth 2.0 client, not the Azure SDK. [Keycloak for workload identity](../../workload-identity/alternatives/keycloak.md) describes the exchange. |
| Lifecycle independent of the compute | A client that exists apart from the pods | On Azure, the identity must be deleted explicitly, and its role assignments aren't deleted with it. |
| One identity shared by several resources, which don't have to be of the same type | One service account per client | Keycloak's documentation: "Each client must also have a unique subject identifier for each issuer." Several pods can run as one service account. So workloads that share a client run as the same service account. The sample's optional `SharedWorkloadIdentity` setting runs the API and the processor as one service account, `shared`, with one client, `workload-shared`. It hasn't been deployed yet. |
| Permissions given before the compute exists | The client and its roles, created before the pods | In the sample, the platform setup creates them before the app is deployed. |
| Azure role assignments | Client roles of the called service, and claims in the access token | Each service checks the claims itself, for example the audience and the `roles` claim. |
| Tokens accepted by Azure services | None | Keycloak's tokens are for services that trust the realm. |
| Activity log and Microsoft Entra sign-in logs | Keycloak events | Keycloak doesn't store events by default. They're turned on per realm, with a retention time, as [Auditing user events](https://www.keycloak.org/docs/latest/server_admin/index.html#auditing-user-events) describes. The sample app doesn't turn them on. |
| Credential of a Microsoft Entra app registration | External OIDC federation; outside this guide's scope | On Azure, a user-assigned identity can be a [federated identity credential of an Entra app](https://learn.microsoft.com/entra/workload-id/workload-identity-federation-config-app-trust-managed-identity#configure-a-federated-identity-credential-on-an-application). A Keycloak-issued token can also be exchanged for an Entra token when its issuer, subject and audience match the federated credential and Entra can reach the issuer's discovery document and signing keys. This requires Azure connectivity and isn't configured in the sample. |
| Federated identity credentials | The realm's Kubernetes identity provider, and the client's federated JWT authenticator | See [Keycloak for workload identity](../../workload-identity/alternatives/keycloak.md). |

## How the Order Management sample does it

On Azure each service has its own user-assigned identity. On Azure Local the API and the processor each have a Keycloak client. The inventory service and the database setup job sign in only to the databases, with passwords generated on site, as [authentication.md](../../../samples/OrderManagementApp/docs/authentication.md#databases) describes.

| Step | On Azure | On Azure Local |
|---|---|---|
| One identity per service | [platform-resources.bicep](../../../samples/OrderManagementApp/infra/azure/platform-resources.bicep), `managedIdentities`: one user-assigned identity each for the API, the processor and the inventory service, and one for the database setup job. `telemetryPublishers` gives each service's identity Monitoring Metrics Publisher on Application Insights. | [realm.json](../../../samples/OrderManagementApp/infra/azurelocal/keycloak/realm.json): clients `workload-api` and `workload-processor`, each with a service account |
| Permissions for calls to the inventory service | [app-identity.bicep](../../../samples/OrderManagementApp/infra/azure/app-identity.bicep): the inventory service's app roles. [configure-app-identity.ps1](../../../samples/OrderManagementApp/scripts/infra/azure/configure-app-identity.ps1) grants them to the API's and the processor's identities through Microsoft Graph's REST API, after it deploys the template. | [realm.json](../../../samples/OrderManagementApp/infra/azurelocal/keycloak/realm.json): the same roles as client roles of `oms-inventory`, granted to each client's service account and mapped into the `roles` claim |
| Permissions for the message queue | [servicebus-queue.bicep](../../../recipes/message-queue/azure/service-bus/servicebus-queue.bicep): Azure Service Bus Data Sender and Data Receiver roles, granted when the Recipe creates the queue | [realm.json](../../../samples/OrderManagementApp/infra/azurelocal/keycloak/realm.json): audience `rabbitmq` and a `rabbitmq_scopes` claim on each client |
| Set up before the app is deployed | [setup-platform.ps1](../../../samples/OrderManagementApp/scripts/setup-platform.ps1): the Cluster step deploys the identities, and the Identity step grants the app roles | [setup-platform.ps1](../../../samples/OrderManagementApp/scripts/setup-platform.ps1): the Keycloak step runs [keycloak.ps1](../../../samples/OrderManagementApp/scripts/infra/azurelocal/keycloak.ps1), which applies `realm.json` |
| One identity shared by two services (optional, off by default, not deployed yet) | [platform.bicep](../../../samples/OrderManagementApp/infra/azure/platform.bicep), `sharedWorkloadIdentity`: one user-assigned identity, `id-oms-shared`, with one federated credential for service account `shared`, holding both services' role assignments and app roles | [realm-shared-workload.json](../../../samples/OrderManagementApp/infra/azurelocal/keycloak/realm-shared-workload.json): client `workload-shared`, trusting service account `shared`, with both services' audiences, RabbitMQ scopes and inventory roles, applied by `keycloak.ps1 -SharedWorkloadIdentity` |

## Not covered by the sample

The sample's setup is for demonstration. Depending on your workload's requirements, a production deployment might also need:

- one client shared by several workloads, deployed and tested. In Keycloak that means running them as one service account. The sample has an optional setting for the API and the processor, off by default, that hasn't been deployed yet;
- Keycloak events turned on for the realm, with their retention, in place of the Activity log and Microsoft Entra sign-in logs;
- a record of which Azure role assignments each client's roles and claims replace, because nothing translates them automatically;
- the operational items in [operating Keycloak](../../entra-id/alternatives/keycloak.md#not-covered-by-the-sample), in the Microsoft Entra ID guide, because Keycloak serves both user sign-in and workloads.

## References

- [Managed identities for Azure resources](https://learn.microsoft.com/entra/identity/managed-identities-azure-resources/overview)
- [Managed identity best practice recommendations](https://learn.microsoft.com/entra/identity/managed-identities-azure-resources/managed-identity-best-practice-recommendations)
- [Azure Well-Architected Framework: identity and access management](https://learn.microsoft.com/azure/well-architected/security/identity-access)
- [Keycloak: Kubernetes identity providers](https://www.keycloak.org/docs/latest/server_admin/index.html#_identity_broker_kubernetes)
- [Keycloak: configuring auditing to track events](https://www.keycloak.org/docs/latest/server_admin/index.html#configuring-auditing-to-track-events)
- [Keycloak 26.6.0 release notes](https://www.keycloak.org/2026/04/keycloak-2660-released)
- [Keycloak server administration](https://www.keycloak.org/docs/latest/server_admin/index.html)
