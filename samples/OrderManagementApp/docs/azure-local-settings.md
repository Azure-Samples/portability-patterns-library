# Azure Local settings

`scripts/up.ps1 -Target AzureLocal` reads the `AzureLocal` section of `scripts/settings.json`. Copy
[settings.example.json](../scripts/settings.example.json) to `scripts/settings.json` and replace
every `<...>` placeholder. Leave the other values as they are. Git ignores `settings.json`.

## Azure

| Setting | What to put |
|---|---|
| `Common.SubscriptionId` | The subscription your Azure Local instance is registered in: `az account show --query id -o tsv` |
| `Common.ResourceGroup` | The resource group for the cluster, its registry and the Key Vault (for secrets that already live in Azure), for example `bcd-azurelocal`. The scripts create it when it doesn't exist, which takes rights on the subscription. An existing one works with Contributor on it. |
| `Common.ClusterName` | A name for the AKS cluster, for example `bcd-aksarc` |
| `Common.KubeContext` | The kubectl context the scripts create for it; usually the cluster's name |
| `Common.RegistryName` | A new, globally unique name for the container registry the scripts create: 5–50 lowercase letters and digits |
| `Common.ApplicationNamespace` | The Kubernetes namespace the app runs in. Every step uses this one value: leave `oms-azurelocal` or choose your own. |
| `Common.Availability` | `high` (the default): RabbitMQ, PostgreSQL, Keycloak's database and the object store are replicated across three workers, and the databases are backed up, with operators. `standard`: one copy of each, no operators, no backups; it needs fewer resources, but a service is down while its pod restarts and a lost volume loses its data. Pick it before the first deployment: changing it later doesn't move the data. |
| `Common.SharedWorkloadIdentity` | `false` (the default): each service has its own Keycloak client. `true`: the API and the processor share one service account and one client, with the permissions of both; see [One identity for the API and the processor](./authentication.md#one-identity-for-the-api-and-the-processor-optional). |
| `Common.GatewayName`, `Common.IngressNamespace` | The Gateway that publishes the app, in the application namespace, and the namespace Envoy Gateway and its proxies run in. Every step that publishes through the Gateway, or lets its proxies in, uses these: leave `oms-gateway` and `envoy-gateway-system`. |
| `Common.RegistryExtensionName` | The connected registry's Arc extension, which the Registry step installs, and its Deployment, which the Ingress step and `deploy.ps1` restart once when it still lacks what they pull. Leave `bcd-connected-registry`. |
| `Images.Registry` | The same name followed by `.azurecr.io` |
| `Cluster.Location` | Your Azure Local instance's region, for example `eastus`: `az resource list -g <its resource group> --resource-type Microsoft.AzureStackHCI/clusters --query [].location -o tsv` |

## Your Azure Local instance

Your Azure Local administrator can give you these. To look them up yourself:

| Setting | How to find it |
|---|---|
| `Cluster.AzureLocalResourceGroup` | The resource group of your Azure Local instance, on its Overview page in the Azure portal |
| `Cluster.CustomLocationName` | `az customlocation list -g <that resource group> --query [].name -o tsv` |
| `Cluster.VmSwitchName` | `az stack-hci-vm network lnet list -g <that resource group> --query [].properties.vmSwitchName -o tsv`. Instead, you can set `Cluster.SwitchSourceLogicalNetworkName` to an existing logical network that uses the switch; one of the two is required. |
| `Registry.StorageClassName` | The storage class for the in-cluster registry's volume: `default` on AKS enabled by Arc (`kubectl get storageclass`) |

The cluster gets a 4 vCPU / 6 GB control plane and three 4 vCPU / 16 GB workers (`Standard_D4s_v3`),
so two workers hold everything while the third is down. With `standard`, set `Cluster.NodeVmSize` to
`Standard_A4_v2` (8 GB). List your instance's sizes with
`az aksarc vmsize list --custom-location <custom location ID>`.

### Kubernetes version

Leave `Cluster.KubernetesVersion` empty: the Cluster step creates the cluster with the newest
version your instance offers of those this sample was tested on (1.35, 1.33), and a re-run keeps the
version it runs. To choose one, set it to a version your instance offers
(`az aksarc get-versions --custom-location <custom location ID>`). The cluster has to run a version
that Envoy Gateway v1.9, which the Ingress step installs, supports: 1.33 to 1.36
([compatibility matrix](https://gateway.envoyproxy.io/news/releases/matrix/)). `preflight.ps1`
checks this, and the Cluster step, or `setup-platform.ps1` when you skip that step, stops before
anything changes otherwise. A cluster that runs another version isn't changed: set the site up on a
new cluster.

## Network

Ask your network team for these, on the same subnet as the Azure Local nodes. All addresses must be
free, and the three ranges must not overlap.

| Setting | What to put |
|---|---|
| `Cluster.AddressPrefix` | The subnet, for example `10.0.1.0/24` |
| `Cluster.Gateway` | The subnet's default gateway |
| `Cluster.DnsServers` | Your Active Directory DNS servers, so the cluster can find the domain controller. They must also resolve your Azure Local instance's own name, which AKS reaches on port 55000 while it creates the nodes (for example `mycluster.contoso.local`). With Active Directory based Azure Local, the same DNS holds it. An instance deployed with local identity keeps it in its own DNS zone: add that name to your DNS, or forward its zone there. |
| `Cluster.IpPoolStart`, `Cluster.IpPoolEnd` | A range for the cluster's VMs: at least one address per node, plus one spare for upgrades |
| `Cluster.ControlPlaneIp` | One address outside that range, for the cluster's API |
| `Cluster.LoadBalancerAddresses` | A small range, for example five addresses, as `<first>-<last>`. The app gets the first one, Keycloak the next. To choose them, set `Ingress.IngressIp` and `Keycloak.KeycloakIp`. |
| `Ingress.HostNames` | Optional: DNS names users reach the app by, such as `orders.contoso.local`. The app's certificate names the Gateway's address and these, and users sign in at the first: Keycloak accepts sign-in from `https://<the first host name>` (otherwise `https://<the Gateway's address>`), unless `Keycloak.SpaOrigin` names another origin, and deploy prints that origin. Add a DNS A record in the site's DNS for each name, pointing to the Gateway's address (`Ingress.IngressIp`, else the first of `Cluster.LoadBalancerAddresses`); the Ingress step and deploy print it. |
| `Registry.ServiceClusterIp` | An address inside the cluster for its registry, not on your network. `10.96.0.50` works unless your cluster uses a different service range. |

## Active Directory

| Setting | What to put |
|---|---|
| `Keycloak.AdServer` | Your domain controller's full name, for example `dc01.contoso.local`. It must match the name on its LDAPS certificate. |
| `Keycloak.AdDomain` | Your Active Directory domain, for example `contoso.local` |
| `Keycloak.AdBindUpn` | Only if you prepared the directory yourself (`up.ps1 -Skip ActiveDirectory`): the read-only account Keycloak reads the directory with, for example `svc-keycloak@contoso.local`. The first run asks for its password and keeps it in the cluster; it never goes in this file. |
| `Keycloak.AdCaCertificatePath` | Only with `-Skip ActiveDirectory`: the certificate (PEM) of the CA that issued your domain controller's LDAPS certificate. It's public; on a domain-joined machine export it with `certutil -ca.cert ca.cer` and convert it with `certutil -encode ca.cer ca.crt`. |
| `ActiveDirectory.ResetBindPassword` | Leave it `false`. Set it to `true` for one run when you deploy again to a new cluster, for example after deleting the resource group: the ActiveDirectory step then gives the existing bind account a new password and stores it in the new cluster. A cluster that still uses the old password needs the new one too. |

Otherwise leave the last two empty: the ActiveDirectory step creates the account and hands the CA to
the cluster.

## How the scripts reach the site

The setup runs while the site is connected to Azure. Once it's done, the app keeps running without
Azure.

| Setting | What to put |
|---|---|
| `Common.ClusterAccess` | `ClusterConnect`, as in the example: for each run, kubectl, helm and rad reach the cluster's API server through a tunnel over Azure Arc cluster connect, signed in with the cluster's admin credentials, which the run fetches from Azure (`listAdminKubeconfig`, part of Contributor). The management machine needs no path to the site network. A run adds the cluster's context to `~/.kube/config` and puts the file back afterwards. `Direct`: they reach the cluster's API server on the site network with its admin credentials, which `provision-infra.ps1` writes to `~/.kube/config`; use it on a machine on the site network. A settings file without it uses `Direct`. |
| `Cluster.AdminGroupObjectId` | Opening the tunnel signs you in with Entra ID, so you must be in the cluster's admin group. Leave it empty and the scripts create the group `azurelocal-aks-admins` and add you. If you can't create groups in the tenant, for example as a guest, ask its administrator for a security group with you in it, and put its object ID here. |
| `ActiveDirectory.ArcMachineName`, `ActiveDirectory.ArcMachineResourceGroup` | If your domain controller is an Azure Arc-enabled server: its machine name and resource group. The ActiveDirectory step then runs its commands on the controller as Arc run commands, signed in as the domain administrator. Leave them empty to use PowerShell remoting, which needs a path from this machine to the controller. |

The app and Keycloak are on the site network, so open them from a machine there.

## Check before you deploy

```powershell
./scripts/infra/azurelocal/preflight.ps1
```

It checks the values against Azure, your network plan and your domain controller without changing
anything. Fix anything marked FAIL, then run `up.ps1`.
