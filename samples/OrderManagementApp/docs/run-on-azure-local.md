# Running on Azure Local

## When the link to Azure is down

The app keeps serving users: images come from the in-cluster registry, users sign in through
Keycloak and Active Directory, cert-manager renews certificates from the site CA, and credentials
live in the cluster.

Installing and upgrading need the link (Helm charts, operator manifests, new images), so plan them
for when the site is connected. Azure Local must connect at least once every 30 days; past that,
running VMs keep running but nothing can be created or changed.

## Availability

| | `high` (default) | `standard` |
|---|---|---|
| RabbitMQ | three nodes ([operator](../infra/azurelocal/operators/README.md)) | one broker |
| PostgreSQL | primary and two replicas, backed up to the object store | one server, no backups |
| Object store | replicated across workers | one server of each kind |
| Workers | three, 4 vCPU / 16 GB | three, 4 vCPU / 8 GB |

Set it once, as `Common.Availability`, before the first deployment.

## Credentials

Database passwords and object store keys are generated on site and kept only in the cluster, as
Kubernetes Secrets. To change one:

```powershell
# sql-api-password, sql-processor-password, postgres-inventory-password, sql-admin-password,
# postgres-admin-password, object-store or backup-object-store
./scripts/infra/azurelocal/rotate-credentials.ps1 -KubeContext <context> -Credential sql-api-password
```

A service briefly fails requests while it restarts with a new database password; an object store
key changes with no downtime. To bring a secret that already lives in Azure to the site, keep it in
Key Vault and sync it as [key-vault-sync.yaml](../infra/azurelocal/key-vault-sync.yaml) shows.

## Gateway API CRDs

The app is published through [Envoy Gateway](https://gateway.envoyproxy.io/) v1.9.4 and the
Gateway API. The Ingress step installs the Gateway API v1.6.1 CRDs when the cluster has none, and
updates them only when it installed them itself. CRDs another installer manages are used as they
are when they're all of one Gateway API 1.6 release and one channel, and serve GatewayClass,
Gateway and HTTPRoute at `v1` and ReferenceGrant at `v1beta1`, the versions Envoy Gateway's
controller reads; Envoy Gateway then uses them, as its
[Helm install](https://gateway.envoyproxy.io/v1.9/install/install-helm/) describes. Any other set,
or another Envoy Gateway on the cluster, stops the step before it changes anything, and the message
lists each CRD with its version, channel and manager. The step never takes over a field another
installer manages: it applies each set of CRDs, Gateway API's and Envoy Gateway's own, with a
server-side dry run first, and stops with nothing changed on a conflict, naming the fields and the
manager that holds them. Gateway API's safe-upgrades admission policy isn't installed: Envoy
Gateway's chart renders it only with its CRDs, which the sample installs apart from the chart. For
this and the other checks the steps make, see
[Azure Local: if a step stops](./troubleshooting.md#azure-local-if-a-step-stops).

## For production

See the production list in the [README](../README.md#deploy-to-azure-local).
