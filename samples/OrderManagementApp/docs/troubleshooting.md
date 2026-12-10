# Azure deployment troubleshooting

Normal setup remains `azd up`; see the [README](../README.md). These are optional recovery steps,
not a second deployment procedure. Run examples from `samples\OrderManagementApp` and replace
placeholders with the affected environment's values. For Azure Local, see
[Azure Local: if a step stops](#azure-local-if-a-step-stops) below and
[Running on Azure Local](./run-on-azure-local.md).

## Find the underlying error

Read the innermost error and its resource target. `DeploymentFailed`, `RecipeDeploymentFailed`
and a hook exception usually wrap the actual cause.

| Symptom | Recovery |
|---|---|
| Cannot resolve subscription access | Check the subscription ID, tenant and account access. `SERVICE_MANAGEMENT_REFERENCE` is a service tree ID, not a subscription ID. |
| azd login disabled in delegated mode | Use the Azure CLI session; do not change authentication mode or force another login if cached access works. |
| `AADSTS53003` | Conditional Access blocked authentication. Use an approved account/device or contact the tenant administrator; another login flow does not bypass policy. |
| SQL `RegionDoesNotAllowProvisioning` | Choose an allowed region or request [SQL region access](https://learn.microsoft.com/azure/azure-sql/database/quota-increase-request#enable-subscription-access-to-a-region). Repeating the same request does not remove a restriction. |
| PostgreSQL allowed versions `[]` | Check subscription access to that region. An empty list does not prove that the requested version is wrong. |
| AKS size unavailable or quota exceeded | Choose an allowed VM size or request quota. Check both regional and VM-family limits; a capability listing does not reserve capacity. |
| `InvalidDeploymentLocation` for an app-registration deployment | A deployment name is already recorded in another region. Nested deployment names in the [identity template](../infra/azure/app-identity.bicep) must be unique to the environment and region; resource-group deletion does not clear subscription-level history. |
| `Request_BadRequest: Invalid filter clause. Filtering on more than one resource not supported.` for a `Microsoft.Graph/appRoleAssignedTo` resource | Microsoft Graph's Bicep extension `microsoftgraph/v1.0:1.0.0` fails `appRoleAssignedTo` with this error, so the [identity template](../infra/azure/app-identity.bicep) holds no app role assignments and [configure-app-identity.ps1](../scripts/infra/azure/configure-app-identity.ps1) assigns the roles through Microsoft Graph's REST API ([list](https://learn.microsoft.com/graph/api/serviceprincipal-list-approleassignedto), then [add](https://learn.microsoft.com/graph/api/serviceprincipal-post-approleassignedto) only the missing ones). |
| Assigning the app roles fails with 403 (Forbidden) | Adding an app role assignment through Microsoft Graph with the Azure CLI's sign-in needs the delegated permissions `AppRoleAssignment.ReadWrite.All` and `Application.Read.All`, and an Entra role that allows it, such as Cloud Application Administrator or Application Administrator ([Microsoft Graph](https://learn.microsoft.com/graph/api/serviceprincipal-post-approleassignedto)). Ask your tenant administrator for one, then run `azd provision` again. |
| Database setup or rollout fails | Inspect the job or workload error; see [Application checks](#application-checks). Do not recreate working databases or add static administrator passwords as a workaround. |

After correcting settings, retry the same environment through the existing workflow:

```powershell
azd up --environment <environment-name>
```

Supported settings are listed in [azure.yaml](../azure.yaml). `SQL_LOCATION` and
`POSTGRES_LOCATION` move only their respective databases, potentially adding latency and egress
charges. To move the whole deployment, create a new environment rather than changing the location
of an existing one. Availability and capacity vary by subscription and region.

## HTTPS and certificate issuance

A successful deployment or ready pod does not guarantee a ready HTTPS certificate. Use the printed
hostname, not the public IP. Check the Gateway, then the certificate and challenge status:

```powershell
kubectl get gateway oms-gateway --namespace oms-ingress --context <cluster-context>
kubectl get certificate app-tls --namespace oms-ingress --context <cluster-context>
kubectl get challenges.acme.cert-manager.io --namespace oms-ingress --context <cluster-context> `
    --output 'custom-columns=NAME:.metadata.name,STATE:.status.state,REASON:.status.reason'
```

The Gateway must show `PROGRAMMED` `True`, and each listener `Accepted`, `Programmed` and
`ResolvedRefs` (its certificate found) for the Gateway's current generation:
`kubectl get gateway oms-gateway --namespace oms-ingress --output yaml --context <cluster-context>`.
The Ingress step and deployment wait for that before they go on, and deployment then waits for the
Gateway to attach the app's route to the `https` listener:
`kubectl describe httproute web --namespace oms-azure --context <cluster-context>` shows `Accepted`
and `ResolvedRefs` for it. Both then send a request to the address; when the machine running them
can't reach it, they warn and go on, so check the printed address from where users are.

| Stop | Recovery |
|---|---|
| The Ingress step finds no GatewayClass `approuting-istio` after waiting 5 minutes for it | Run provisioning again (`azd provision`): it turns on the managed Gateway API and application routing's [Gateway API implementation](https://learn.microsoft.com/azure/aks/app-routing-gateway-api). |
| Another Service holds the DNS label | The step stops before it changes anything. Choose another label (`azd env set DNS_LABEL <label>`), then run `azd up` again. |
| The Gateway's certificate isn't issued: its issuance failed | After a failed issuance cert-manager waits 1 hour before trying again, then 2, 4 and up to 32 ([cert-manager FAQ](https://cert-manager.io/docs/faq/#what-happens-if-issuance-fails-will-it-be-retried)). Fix the cause the step reports, such as the HTTP-01 timeout below, then run the Ingress step again (`azd provision`): it starts a new issuance straight away, as `cmctl renew` does, keeping the Certificate and its Secret. |
| Deployment stops: the Gateway has no `https` listener | The app is published only over HTTPS, and the Ingress step adds that listener once the certificate is issued. Run the Ingress step again (`azd provision`), then deploy again. |
| The Ingress step warns that the Gateway redirects neither with 308 nor with 307 | Plain-HTTP GET and HEAD are redirected to HTTPS with 301, and other methods get 403 `HTTPS required`, so a write is never repeated as a GET. The app's pages and API calls use `https://` and aren't affected; give users `https://` addresses. |

**Let's Encrypt HTTP-01 timeout:** external validation servers must reach port 80. Access from your
own network, or an allow rule in the node NSG, does not prove the entire external path is open.
Check the challenge reason with the network owner; do not add unapproved firewall exceptions.

If external validation cannot reach the cluster, use the supported private CA:

```powershell
azd env set PRIVATE_CA true --environment <environment-name>
azd up --environment <environment-name>
```

The workflow exports `bcd-azure-ca.crt` to the sample folder and prints optional client-trust
instructions. Later private-CA deployments overwrite this file; use the correct environment's
certificate. Deployment does not change your trust store.

Only trust a CA you control and intend to trust. Alternatively, verify with a client that accepts
an explicit CA file. Keep certificate-chain and hostname validation enabled. Private CA use does
not open the network or change app authentication.

## Application checks

If database setup fails, use the job name printed by deployment:

```powershell
kubectl get deployments,pods,jobs --namespace oms-azure --context <cluster-context>
kubectl logs job/<dbsetup-job-name> --namespace oms-azure --context <cluster-context>
```

For rollout failures, inspect the affected deployment's logs. Correct the reported connectivity,
TLS or identity issue, then retry `azd up`; the workflow handles database setup and restarts.

Before calling deployment complete:

- All desired replicas of `api`, `processor` and `inventory` are ready.
- `app-tls` is ready, and the printed HTTPS address loads without certificate errors.
- `/healthz/ready` returns HTTP 200 with `Healthy`. This checks the queue and orders database,
  not inventory.
- Sign-in, product loading, placing an order and confirming processing work.

## Cleanup and support

A failed deployment is not a rollback: already-created resources can remain billable. Decide
whether to remove the old environment before a regional move or retain it until the new one works.

```powershell
azd down --environment <environment-name>
```

Verify the target subscription and resource group before confirming. Cleanup deletes data,
the deployment's resource group, AKS managed node group and environment-specific app registrations.
Confirm those are gone; do not delete unrelated resources. Deployment-history records can remain.

For support, provide the failing phase, innermost error, resource type/region, UTC timestamp and
deployment/operation or correlation IDs. Remove tokens, passwords, private keys and environment-file
contents before sharing logs.

## Azure Local: if a step stops

Each check below stops with what it found; most change nothing before they stop.

- **The connected registry.** Before installing Envoy Gateway, the Ingress step runs a pod next to
  the connected registry that checks for the Envoy Gateway images for up to 15 minutes, and reads
  its status, log and events before removing it. If the images are still missing, or the registry
  still answers HTTP 403 or doesn't answer, it restarts the registry once and checks again: a
  connected registry can stop storing what it syncs while it still reports Online, and it answers
  403 for a repository until it has synced the pull token's access. A 403 after that means the
  token's scope doesn't cover the images: run the Registry step again. Missing images mean
  `import-images.ps1` or the Registry step hasn't run since
  [images.txt](../infra/azurelocal/images.txt) changed. HTTP 401 stops it at once: issue a new pull
  credential with `Registry.NewPullCredential` set to `true` for one run. The checking pod's own
  image comes from the connected registry too, and a failed pull of it counts the same way; a pod
  that couldn't start for another reason, or didn't finish, stops the step with what Kubernetes
  reported. `deploy.ps1` checks the same way for the images and Recipes it publishes, for up to 10
  minutes (`SyncTimeoutMinutes`), and restarts the registry once if any is still missing. Still
  missing after that means the Registry step hasn't run since the Recipes or images changed: its
  scope covers every Recipe under `recipes/`. Both restart the Deployment named after the connected
  registry's extension, `Common.RegistryExtensionName`.
- **The Gateway.** The Ingress step waits for the Gateway to report each listener programmed for
  its current spec, with its certificate resolved, before it redirects HTTP to HTTPS:
  `kubectl get gateway oms-gateway --namespace oms-azurelocal --output yaml --context <context>`
  shows each listener's conditions. `deploy.ps1` waits for its `https` listener the same way, and
  stops before it changes anything when the Gateway has none yet: the app is published only over
  HTTPS, so run the Ingress step again, then deploy. It and the Observability step check that the
  Gateway accepted their route on that listener, with its backends resolved:
  `kubectl describe httproute web --namespace oms-azurelocal --context <context>`.
- **Routes on port 80.** Only the redirect to HTTPS may be on the Gateway's `http` listener: any
  other HTTPRoute there would answer plain HTTP instead. The Ingress step stops if one in the app's
  namespace is, and names it; delete it, or move it to the `https` listener, and run the step
  again. When Envoy Gateway redirects neither with 308 nor with 307, it redirects GET and HEAD with
  301 and answers other methods 403 `HTTPS required`, and warns.
- **The address.** The steps then send a request to the Gateway's address, at the host name users
  open: the first of `Ingress.HostNames`, else the address itself. When the machine running them
  can't reach the site network, they warn and go on; check the address from a machine on that
  network. A name in `Ingress.HostNames` needs a DNS A record that points to the Gateway's
  address, which the Ingress step prints.
