# Azure user-assigned managed identity → Azure Local

An Azure user-assigned managed identity gives an app a credential with no secret to manage. Several resources can share it, it can be given permissions before the compute exists, and Azure services accept its tokens. The identity always stays in Microsoft Entra ID in Azure. Options on Azure Local that keep an Azure identity need Microsoft Entra ID for every new token, so this guide doesn't list them. The alternatives below run on site, so the app doesn't need Azure while it runs. This guide describes the alternatives this project explored, what stayed the same and what changed when this project's sample moved from Azure to Azure Local. The [Sample](#sample) section links the code.

How Microsoft Entra ID trusts a pod's Kubernetes-issued token through federated identity credentials is in the [Microsoft Entra Workload ID guide](../workload-identity/README.md). Multi-rack deployments and [disconnected operations](https://learn.microsoft.com/azure/azure-local/manage/disconnected-operations-overview) are out of scope.

> **About the alternatives:** the open-source alternatives in this guide are examples this project explored, not Microsoft recommendations, and other alternatives may exist. Evaluate any alternative against your own requirements.

| Target | Alternative | Portability class | Availability | Summary |
|---|---|---|---|---|
| Azure Local | [Keycloak](./alternatives/keycloak.md) | `adapter-required` | Sample available | Open-source identity provider (Apache-2.0) that you run on site. Each service that signs in gets a Keycloak client that trusts the token of one service account in the cluster, so no secret is stored. Clients and their roles can be set up before the app is deployed. Permissions are claims in the token, not Azure role assignments. A client trusts one service account, so sharing a client means running workloads as the same service account. Azure services don't accept its tokens. |
| Azure Local | [SPIRE (SPIFFE)](https://spiffe.io/docs/latest/spire-about/spire-concepts/) | — | Documentation available | Not evaluated by this project. Open-source project (Apache-2.0) that you run on site: a SPIRE Server and an agent on every node. Workloads get an X.509 certificate or a JWT from the agent's local Workload API, with no stored secret. Registration entries can exist before the workloads, and several entries can name the same identity. Each target service authorizes by SPIFFE ID. There's no built-in permission model. Azure services don't accept its credentials. |
| Azure Local | [Group managed service accounts (gMSA) on domain-joined Azure Local VMs](https://learn.microsoft.com/windows-server/identity/ad-ds/manage/group-managed-service-accounts/group-managed-service-accounts/group-managed-service-accounts-overview) | — | Documentation available | Not evaluated by this project. An Active Directory account that services on Windows VMs use to sign in with Kerberos, on site. Windows manages its password and changes it every 30 days. The VMs get the current password from a domain controller, so domain controllers must be reachable on site. One account can be used on many servers and created before them. Permissions are Active Directory groups and access control lists. Azure services don't accept it. gMSA for Windows containers on AKS on Azure Local isn't supported on 23H2 and 24H2. |
| Azure Local | [Certificates from a site certificate authority (AD CS auto-enrollment)](https://learn.microsoft.com/windows-server/networking/core-network-guide/cncg/server-certs/configure-server-certificate-auto-enrollment) | — | Documentation available | Not evaluated by this project. A certificate authority that you run on site, such as Active Directory Certificate Services (AD CS), issues certificates to the VMs. Group Policy can enroll them automatically. Apps can use them for mutual TLS, and for certificate sign-in to services that accept client certificates. The private key on the machine is a secret, and each certificate belongs to one machine. Each service maps the certificate's subject to a user. As documented, SQL Server doesn't accept certificate sign-in. Azure services don't accept these certificates in place of a managed identity. |
| Azure Local | [OpenBao Kubernetes auth](https://openbao.org/docs/auth/kubernetes/) | — | Documentation available | Not evaluated by this project. Open-source vault (MPL-2.0) that you run on site. A pod signs in with its service account token, which OpenBao checks with the cluster's API server, and gets secrets or short-lived credentials. A role can list several service accounts, and it's set up before the pods. The credentials it issues are secrets that the app holds for the lease. Permissions are OpenBao policies and each service's own grants. Azure services don't accept its credentials. |
| Azure Local | [Kubernetes service account tokens validated by the service](https://kubernetes.io/docs/tasks/configure-pod-container/configure-service-account/) | — | Documentation available | Not evaluated by this project. The kubelet on each node mounts a short-lived token for a chosen audience in each pod and refreshes it, so no secret is stored. The target service checks it with the signing keys that the cluster's API server publishes, or with the TokenReview API. Several pods can run as one service account, and grants keyed on its name can exist before the pods. The token has no roles or scopes, so each service maps the subject to permissions itself. The service must read the keys from the cluster, not from an issuer address hosted in Azure. Azure services don't accept these tokens directly. |

## What stayed the same in the sample

On Azure the sample keeps its user-assigned identities. On Azure Local it uses Keycloak for the services that sign in to it.

- **One identity per service:** the API and the processor each have their own identity on both targets, a user-assigned identity on Azure and a Keycloak client on Azure Local.
- **No stored secret for those identities:** neither the user-assigned identity nor the Keycloak client has a secret that the service stores.
- **Permissions in place before the services are deployed:** on Azure the platform setup gives each service's identity its roles, such as Monitoring Metrics Publisher and the inventory service's app roles. On Azure Local it creates the Keycloak clients and gives them the inventory service's roles. Both run before the app is deployed.
- **The application's code and images:** the services are built from the same code and Dockerfiles. The inventory service checks the `roles` claim the same way on both targets.

## What the sample needed to change

1. **A Keycloak client per service instead of a user-assigned identity.** The API and the processor each got a confidential client with a service account. The inventory service and the database setup job sign in only to the databases, with passwords generated on site.
2. **Client roles and claims instead of Azure role assignments.** The inventory service's app roles became client roles, granted to each client's service account. Each client's access token carries an audience and claims, such as RabbitMQ's scopes and the inventory service's roles. Each service checks them.
3. **Identities defined in Keycloak's realm, not in Azure.** The clients and their roles are in the realm configuration, which the platform setup applies to Keycloak on site.

How each pod gets its token from Keycloak is on [Keycloak for workload identity](../workload-identity/alternatives/keycloak.md), in the Microsoft Entra Workload ID guide.

How user-assigned identity concepts map to Keycloak, and the sample's code and configuration for each step: [Keycloak as an alternative](./alternatives/keycloak.md).

## Limitations observed in the sample

These are the limitations this project found while building the sample. It isn't a complete list.

| Pattern | Limitation for this resource |
|---|---|
| [Identity and access management](https://learn.microsoft.com/azure/well-architected/security/identity-access) | Azure services don't accept Keycloak's tokens, and a Keycloak client can't be a credential of a Microsoft Entra app registration. A client trusts one service account, so sharing a client means running workloads as the same service account. Permissions are claims in the token that each service checks, not Azure role assignments. |
| [Security](https://learn.microsoft.com/azure/well-architected/security/) | Sign-ins appear in Keycloak's own events, not in the Activity log or Microsoft Entra sign-in logs. Keycloak doesn't store events by default, and the sample doesn't turn them on. |
| [Reliability](https://learn.microsoft.com/azure/well-architected/reliability/) | Keycloak is hosted, backed up and scaled on site. It's a critical dependency there: if it's down, pods can't get new tokens once theirs expire. The sample runs two Keycloak replicas. With `Availability` set to `high`, their database fails over and is backed up daily to the site's object store. With `standard`, it's a single server with no backups. |

**Data:** an identity holds no application data. What moves is configuration: what each identity is attached to or trusts, and its permissions. Role assignments aren't translated automatically, and this project didn't find a tool that translates them into Keycloak clients or claims. The sample recreated the API's and the processor's permissions as claims of their Keycloak clients.

## Sample

The [Order Management sample](../../samples/OrderManagementApp/README.md) shows Keycloak on Azure Local while Azure keeps the user-assigned identities. On Azure each service has its own user-assigned identity. On Azure Local the API and the processor each have a Keycloak client, with their roles. The services are built from the same code and Dockerfiles on both targets. [Keycloak as an alternative](./alternatives/keycloak.md#how-the-order-management-sample-does-it) links the code and configuration for each change above.

The sample's only user-assigned identity on Azure Local is used by the Key Vault Secret Store extension, through workload identity federation. The [Key Vault guide](../key-vault/README.md) and the [Microsoft Entra Workload ID guide](../workload-identity/README.md) describe it.
