#Requires -Version 7.3
<#
.SYNOPSIS
    Deploys the Order Management sample to AKS enabled by Arc on a connected Azure Local
    instance.

.DESCRIPTION
    The Azure Local instance is connected, but the workload is built to keep running if that link
    drops. So the backing services run in the cluster (RabbitMQ, SQL Server, PostgreSQL, and the
    site's S3 object store), identity is the in-cluster Keycloak bound to the site's Active
    Directory, and every image and Recipe is pulled from the ACR connected registry inside the
    cluster.

    Each service signs in to Keycloak as itself, with its Kubernetes service account token
    (Keycloak client workload-<service>), to the queue with that token, and to its database as its
    own least-privilege user. The database passwords are generated on site, once, into Secret
    oms-db-passwords, and kept on later runs; nothing in Azure holds them. This script sets them in
    the databases through the database setup job, then copies each service's password into
    <service>-db-credentials, which the Recipe Pack hands to that service only. To change one, run
    scripts/infra/azurelocal/rotate-credentials.ps1, which needs only the cluster.

    The RabbitMQ administrator is the platform's, not a workload's: this script generates its
    password once, into Secret -RabbitMqAdminSecretName, and the queue Recipes take it from there.

    -SharedWorkloadIdentity, off by default, runs the API and the processor as one service account,
    'shared', signing in to Keycloak as one client, workload-shared, instead of their own. Keycloak
    must have that client and the service account must exist: run keycloak.ps1
    -SharedWorkloadIdentity first, or set Common.SharedWorkloadIdentity in scripts/settings.json for
    both. The client holds what both services need (send and receive on the queue, every inventory
    role), so either can do what the other can: less least privilege. Each service keeps its own
    database login, and the inventory service its own service account.

    Two registries are involved:

      * Push registry  - the Premium ACR in Azure (<acr-name>.azurecr.io). Images are built
                         and Recipes published here, from this machine.
      * Pull registry  - the connected registry's ClusterIP inside the cluster. Kubelet and the
                         Radius control plane pull from here. It syncs from the push registry while
                         the link is up and keeps serving what it has when it is not.

    Prerequisite: ./scripts/setup-platform.ps1 -Target AzureLocal (cluster, image mirror, connected
    registry, Keycloak, ingress and the orders app's sign-in registration). Usually
    run through ./scripts/deploy.ps1 -Target AzureLocal, which supplies the settings.

    Images are built with podman when it is available, otherwise docker. With neither, for example
    on Windows Server, the registry builds them itself with 'az acr build' (ACR Tasks).

.PARAMETER ReinstallRadius
    Reinstall the Radius control plane even when present. Needed whenever the registry CA or pull
    secret changes, since 'rad install kubernetes' otherwise leaves an existing installation alone.

.EXAMPLE
    ./scripts/deploy/azurelocal.ps1 -RegistryName <acr-name> -ResourceGroup <resource-group> -KubeContext <context>
#>
[CmdletBinding()]
param(
    # The cloud registry and the Azure resource group that holds it (the platform's).
    [Parameter(Mandatory = $true)][string]$RegistryName,
    [Parameter(Mandatory = $true)][string]$ResourceGroup,
    [Parameter(Mandatory = $true)][string]$KubeContext,

    # Connected registry address, its pull secret and CA, as written by connected-registry.ps1. An
    # empty address is read from the pull secret.
    [string]$PullRegistry,
    [string]$ImagePullSecretName = 'azurelocal-registry',
    [string]$RegistryCaConfigMapName = 'azurelocal-registry-ca',
    # How long to wait for the connected registry to hold what this run published, before and again
    # after restarting it once.
    [int]$SyncTimeoutMinutes = 10,
    # oras, which checks what the connected registry holds, as connected-registry.ps1 syncs it.
    [string]$RegistryClientImage = 'oras-project/oras:v1.3.6',
    # The connected registry's namespace, and the name of the Arc extension connected-registry.ps1
    # installs there (its -ExtensionName; with up.ps1, Common.RegistryExtensionName), which its
    # Deployment has too. That Deployment is restarted once when it still lacks what this run published.
    [string]$RegistryNamespace = 'connected-registry',
    [string]$RegistryExtensionName = 'bcd-connected-registry',

    [switch]$ReinstallRadius,

    # How the queue and PostgreSQL run: 'high' (operators, replicas, backups) or 'standard' (one
    # StatefulSet each, no backups). Set it once, as Common.Availability in the settings file, so the
    # platform and the app agree.
    [ValidateSet('high', 'standard')]
    [string]$Availability = 'high',
    # A RADIUS resource group, not an Azure one: holds the Environment, Recipe Pack and application.
    [string]$RadiusGroup = 'oms',
    [string]$WorkspaceName = 'oms-azurelocal',
    [string]$EnvironmentName = 'oms-azurelocal',
    # The application's namespace. Set it once, as Common.ApplicationNamespace in the settings file.
    [string]$ApplicationNamespace = 'oms-azurelocal',
    [string]$RadiusVersion = '0.60',
    # The tag of Radius's stock secrets Recipe, as infra/azurelocal/images.txt mirrors it.
    [string]$RadiusRecipeTag = '0.61.0',
    # Empty: the current git commit.
    [string]$ImageTag,

    # The application's services; each gets its own service account, Keycloak client and database user.
    [string[]]$Services = @('api', 'processor', 'inventory'),
    # The API and the processor share one service account and Keycloak client instead of one each.
    # Off by default; see the description.
    [switch]$SharedWorkloadIdentity,

    # Database passwords, generated on site once, and the Secret that records the administrator
    # passwords the databases currently have.
    [string]$PasswordsSecretName = 'oms-db-passwords',
    [string]$AppliedAdminSecretName = 'oms-db-admin',
    # The RabbitMQ administrator's credentials (keys username, password and default_user.conf),
    # generated once by this script.
    [string]$RabbitMqAdminSecretName = 'rabbitmq-admin',
    # SQL Server edition: Express is free and licensed for production within its limits (10 GB per database);
    # pass Standard, Enterprise or a product key for more. Developer is not licensed for production.
    [string]$SqlServerEdition = 'Express',
    # CPU cores SQL Server may use, which is also how many a per-core edition is licensed for.
    [string]$SqlServerCpuLimit = '2',
    # cert-manager ClusterIssuer from provision-ingress.ps1. The queue and PostgreSQL get their TLS
    # certificates from it, so every connection inside the cluster is encrypted and verified.
    [ValidateNotNullOrEmpty()]
    [string]$CertificateIssuer = 'site-ca',
    # That issuer's CA certificate, which provision-ingress.ps1 publishes in the application namespace.
    [string]$SiteCaSecretName = 'oms-site-ca',

    # The site's object store and this namespace's credentials for it, from provision-object-store.ps1:
    # the application's object storage buckets, and PostgreSQL's backups, are there.
    [string]$ObjectStoreNamespace = 'object-store',
    [string]$ObjectStoreService = 'seaweedfs-s3',
    [int]$ObjectStorePort = 8443,
    [string]$ObjectStoreCredentialsSecretName = 'object-store-credentials',
    [string]$BackupCredentialsSecretName = 'backup-object-store',

    # On-site telemetry: the OpenTelemetry collector the services send to, over TLS with a site CA
    # certificate, and the namespace that scrapes the backing services' metrics. Not used when the
    # collector isn't installed.
    [string]$MonitoringNamespace = 'observability',
    [string]$OtlpEndpoint = 'https://otel-collector.observability.svc.cluster.local:4317',

    # How long to wait for the application's Deployments to become available after 'rad deploy'.
    [int]$RolloutTimeoutSeconds = 900,

    # Keycloak, from keycloak.ps1: the token issuer for the queue, the services and the users.
    [string]$IdentityNamespace = 'identity',
    [string]$KeycloakRelease = 'keycloak',
    [string]$KeycloakRealm = 'oms',
    # Keycloak clients the services authenticate as, from infra/azurelocal/keycloak/realm.json: one
    # per service account, '{serviceAccount}' being the one a service runs as, named after the service
    # unless it shares one. The inventory service accepts tokens issued for its own client.
    [string]$WorkloadClientId = 'workload-{serviceAccount}',
    [string]$InventoryClientId = 'oms-inventory',
    [string]$IdentityCaSecretName = 'oms-identity-ca',

    # Keycloak clients for user sign-in, defined in infra/azurelocal/keycloak/realm.json.
    [string]$OrdersApiClientId = 'oms-api',
    [string]$OrdersSpaClientId = 'oms-spa',
    [int]$UiLocalPort = 5090,

    # Gateway from scripts/infra/azurelocal/provision-ingress.ps1, in the application namespace, and
    # the namespace its Envoy proxies run in. The app is published through the Gateway over HTTPS
    # only, on its https listener; deploying stops when the Gateway has none. With no Gateway, the
    # app has no route and is reached through kubectl port-forward.
    [string]$IngressNamespace = 'envoy-gateway-system',
    [string]$GatewayName = 'oms-gateway',
    [string]$IngressTlsSecretName = 'oms-app-tls',

    [switch]$SkipImageBuild,
    [switch]$SkipRadiusInstall
)

$ErrorActionPreference = 'Stop'
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
# Images and Recipes are tagged with the commit they're built from, so every deployment names exactly
# what it runs, and a site never pulls a moving tag.
if (-not $ImageTag) {
    $ImageTag = git -C $repoRoot rev-parse --short=12 HEAD 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $ImageTag) { throw 'Pass -ImageTag: this folder is not a git checkout to take the commit from.' }
}
. (Join-Path $repoRoot 'scripts/lib/common.ps1')
. (Join-Path $repoRoot 'scripts/lib/recipes.ps1')
. (Join-Path $repoRoot 'scripts/lib/cluster.ps1')
. (Join-Path $repoRoot 'scripts/lib/database.ps1')
. (Join-Path $repoRoot 'scripts/lib/credentials.ps1')
. (Join-Path $repoRoot 'scripts/lib/azure.ps1')
. (Join-Path $repoRoot 'scripts/lib/shared-identity.ps1')
Push-Location $repoRoot

$temporaryFiles = @()

# Letters and digits only, so the value needs no quoting in RabbitMQ's configuration file.
function New-RandomPassword([int]$Length = 32) {
    $buffer = [byte[]]::new($Length)
    [Security.Cryptography.RandomNumberGenerator]::Fill($buffer)
    -join ($buffer | ForEach-Object { 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789'[$_ % 62] })
}

# Runs oras in the cluster, next to the connected registry, until it holds every artifact in
# $Expected (reference => digest, or => '' for any digest), for up to -SyncTimeoutMinutes. It reaches
# the registry on its ClusterIP with the pull secret and the registry CA. Returns Present, or Missing
# when something is still not there, or still at another digest, at the end. A registry that answers
# 403 for a repository, or can't serve the oras image itself, counts as not there yet: both are how a
# registry that stopped storing what it syncs shows, and the caller's restart clears it. Any other
# answer, such as a rejected credential (401), stops it with the Pod's log, status and events, read
# before it's removed.
function Wait-RegistrySync([hashtable]$Expected) {
    $podName = 'oms-registry-sync'
    $script = @'
deadline=$(( $(date +%s) + $TIMEOUT_SECONDS ))
while :; do
  pending=""
  for item in $ARTIFACTS; do
    reference=${item%%=*}
    expected=${item#*=}
    if digest=$(oras resolve --registry-config /auth/.dockerconfigjson --ca-file /ca/ca.crt "$REGISTRY/$reference" 2>&1); then
      if [ -n "$expected" ] && [ "$digest" != "$expected" ]; then pending="$pending $reference"; fi
    else
      case "$digest" in
        *"not found"*|*"403"*|*[Ff]orbidden*) pending="$pending $reference" ;;
        *) echo "$reference: $digest" >&2; exit 1 ;;
      esac
    fi
  done
  if [ -z "$pending" ]; then echo "all present"; exit 0; fi
  if [ "$(date +%s)" -ge "$deadline" ]; then echo "still missing after $TIMEOUT_SECONDS seconds:$pending" >&2; exit 3; fi
  echo "waiting on:$pending"
  sleep 20
done
'@
    $timeoutSeconds = $SyncTimeoutMinutes * 60
    $pod = @{
        apiVersion = 'v1'
        kind       = 'Pod'
        metadata   = @{ name = $podName; namespace = $ApplicationNamespace }
        spec       = @{
            restartPolicy         = 'Never'
            activeDeadlineSeconds = $timeoutSeconds + 300
            imagePullSecrets      = @(@{ name = $ImagePullSecretName })
            securityContext       = @{ runAsNonRoot = $true; runAsUser = 65534; runAsGroup = 65534; seccompProfile = @{ type = 'RuntimeDefault' } }
            containers            = @(@{
                    name            = $podName
                    image           = "$PullRegistry/$RegistryClientImage"
                    # A Windows checkout can give the here-string CRLF line ends, which sh can't parse.
                    command         = @('/bin/sh', '-c', ($script -replace "`r", ''))
                    env             = @(
                        @{ name = 'REGISTRY'; value = $PullRegistry },
                        @{ name = 'TIMEOUT_SECONDS'; value = "$timeoutSeconds" },
                        @{ name = 'ARTIFACTS'; value = (@($Expected.Keys | Sort-Object | ForEach-Object { "$_=$($Expected[$_])" }) -join ' ') })
                    securityContext = @{ allowPrivilegeEscalation = $false; readOnlyRootFilesystem = $true; capabilities = @{ drop = @('ALL') } }
                    volumeMounts    = @(
                        @{ name = 'auth'; mountPath = '/auth'; readOnly = $true },
                        @{ name = 'ca'; mountPath = '/ca'; readOnly = $true })
                })
            volumes               = @(
                @{ name = 'auth'; secret = @{ secretName = $ImagePullSecretName } },
                @{ name = 'ca'; configMap = @{ name = $RegistryCaConfigMapName } })
        }
    }
    Write-Host "    up to $SyncTimeoutMinutes minutes for $($Expected.Count) artifacts" -ForegroundColor DarkGray
    # oras itself comes from the connected registry, so kubelet gets as long to pull it.
    $run = Invoke-OmsCheckPod -KubeContext $KubeContext -Namespace $ApplicationNamespace -Pod $pod `
        -PullTimeoutSeconds 600 -TimeoutSeconds ($timeoutSeconds + 900)
    if ($run.Log) { Write-Host $run.Log }
    switch ($run.ExitCode) {
        0 { return 'Present' }
        3 { return 'Missing' }
    }
    # kubelet couldn't pull oras itself from the connected registry, for another reason than a
    # rejected credential: the same fault as a missing artifact, which a restart clears.
    if ($run.PullError -and "$($run.PullError)" -notmatch '\b401\b|unauthorized') {
        Write-Host "    the connected registry didn't serve the oras image: $($run.PullError)" -ForegroundColor Yellow
        return 'Missing'
    }
    $evidence = (@("ended: $($run.Reason)", $run.PullError, $run.Events) | Where-Object { $_ }) -join "`n"
    $hint = if ("$($run.Log)`n$evidence" -match '\b401\b|unauthorized') {
        " The registry refused the credential in Secret '$ApplicationNamespace/$ImagePullSecretName' (HTTP 401): issue a new one with scripts/infra/azurelocal/connected-registry.ps1 -NewPullCredential (with up.ps1: Registry.NewPullCredential true in scripts/settings.json, for one run)."
    }
    throw "Checking the connected registry ($($Expected.Count) artifacts) failed.$hint`n$evidence"
}

try {
    # The Recipe Pack and the app definition use the queue type, so Bicep needs its extension.
    Invoke-Checked 'rad bicep publish-extension' {
        rad bicep publish-extension -f $QueueTypeFile --target $QueueTypeExtension
    }

    Write-Host "==> Checking the cluster is reachable" -ForegroundColor Cyan
    Invoke-Checked 'kubectl cluster-info' { kubectl cluster-info --context $KubeContext --request-timeout=20s | Out-Null }
    Set-OmsNamespace $KubeContext $ApplicationNamespace
    # The app goes only on the Gateway's https listener; its http listener is for the redirect to it.
    # A Gateway without one is from a provision-ingress.ps1 run that stopped before HTTPS.
    $gatewayPresent = (Test-OmsResource $KubeContext '' 'crd' 'gateways.gateway.networking.k8s.io') -and
        (Test-OmsResource $KubeContext $ApplicationNamespace 'gateway' $GatewayName)
    $httpsProblem = if ($gatewayPresent) { Get-OmsHttpsListenerProblem $KubeContext $ApplicationNamespace $GatewayName }
    if ($httpsProblem) {
        throw "Gateway '$ApplicationNamespace/$GatewayName' $httpsProblem, and the app is published only over HTTPS: re-run scripts/infra/azurelocal/provision-ingress.ps1 (setup-platform.ps1, Ingress step), then deploy again."
    }

    # ------------------------------------------------------------------------------------------
    # Connected registry credentials and CA, kept in the cluster by connected-registry.ps1.
    # ------------------------------------------------------------------------------------------
    if (-not $PullRegistry) { $PullRegistry = Get-OmsPullRegistry $KubeContext $ApplicationNamespace $ImagePullSecretName }
    if (-not $PullRegistry) {
        throw "Pull secret '$ImagePullSecretName' is missing from '$ApplicationNamespace'. Run scripts/infra/azurelocal/connected-registry.ps1 first."
    }
    $dockerConfig = Get-OmsSecretValue $KubeContext $ApplicationNamespace $ImagePullSecretName '.dockerconfigjson'
    $pullAuth = ($dockerConfig | ConvertFrom-Json).auths.$PullRegistry
    if (-not $pullAuth -or -not $pullAuth.username -or -not $pullAuth.password) {
        throw "Pull secret '$ImagePullSecretName' holds no credentials for '$PullRegistry'."
    }

    $registryCaPem = (Invoke-Checked "reading ConfigMap '$RegistryCaConfigMapName'" {
            kubectl get configmap $RegistryCaConfigMapName --context $KubeContext --namespace $ApplicationNamespace `
                --ignore-not-found --output 'jsonpath={.data.ca\.crt}'
        }) -join "`n"
    if ([string]::IsNullOrWhiteSpace($registryCaPem)) {
        throw "ConfigMap '$RegistryCaConfigMapName' is missing from '$ApplicationNamespace'. Run scripts/infra/azurelocal/connected-registry.ps1 first."
    }
    $registryCaFile = New-TemporaryFile
    $temporaryFiles += $registryCaFile
    [System.IO.File]::WriteAllText($registryCaFile, $registryCaPem, [System.Text.UTF8Encoding]::new($false))

    $pushRegistry = Invoke-Checked "az acr show $RegistryName" {
        az acr show --name $RegistryName --resource-group $ResourceGroup --query loginServer --output tsv
    }

    # ------------------------------------------------------------------------------------------
    # Build, push and publish to the cloud registry.
    # ------------------------------------------------------------------------------------------
    # An ACR access token lasts three hours, plenty for one run. It is written to the Docker-
    # compatible config as well, because that is where 'rad bicep publish' looks for credentials.
    Write-Host "==> Signing in to $pushRegistry" -ForegroundColor Cyan
    $acrToken = az acr login --name $RegistryName --expose-token --query accessToken --output tsv
    if ($LASTEXITCODE -ne 0 -or -not $acrToken) { throw 'az acr login --expose-token failed.' }

    $containerTool = if (Get-Command podman -ErrorAction SilentlyContinue) { 'podman' }
    elseif (Get-Command docker -ErrorAction SilentlyContinue) { 'docker' }
    else { $null }

    $dockerConfigFile = Join-Path $HOME '.docker/config.json'
    New-Item -ItemType Directory -Force -Path (Split-Path $dockerConfigFile) | Out-Null
    $acrUser = '00000000-0000-0000-0000-000000000000'
    if ($containerTool -eq 'podman') {
        $acrToken | podman login $pushRegistry --username $acrUser --password-stdin | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'podman login failed.' }
        $acrToken | podman login $pushRegistry --username $acrUser --password-stdin --compat-auth-file $dockerConfigFile | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'podman login (Docker-compatible config) failed.' }
    }
    elseif ($containerTool -eq 'docker') {
        $acrToken | docker login $pushRegistry --username $acrUser --password-stdin | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'docker login failed.' }
    }
    else {
        # No container engine, for example on Windows Server. 'rad bicep publish' still needs the
        # registry credential in the Docker-compatible config, so it is written there directly.
        $existingConfig = if (Test-Path $dockerConfigFile) { Get-Content $dockerConfigFile -Raw | ConvertFrom-Json -AsHashtable } else { @{} }
        if (-not $existingConfig.auths) { $existingConfig.auths = @{} }
        $existingConfig.auths[$pushRegistry] = @{ auth = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("${acrUser}:$acrToken")) }
        [System.IO.File]::WriteAllText($dockerConfigFile, ($existingConfig | ConvertTo-Json -Depth 5), [System.Text.UTF8Encoding]::new($false))
        # Owner-only, as docker and podman keep it.
        if ($IsLinux -or $IsMacOS) { [System.IO.File]::SetUnixFileMode($dockerConfigFile, 'UserRead, UserWrite') }
    }
    $acrToken = $null

    $components = @('api', 'processor', 'inventory', 'dbsetup')
    if (-not $SkipImageBuild) {
        foreach ($component in $components) {
            $image = "$pushRegistry/oms/${component}:$ImageTag"
            if ($containerTool) {
                Write-Host "==> Building $component with $containerTool" -ForegroundColor Cyan
                Invoke-Checked "$containerTool build $component" {
                    & $containerTool build -f "docker/Dockerfile.$component" -t $image .
                }
                Invoke-Checked "$containerTool push $component" { & $containerTool push $image }
            }
            else {
                # ACR builds the image itself, so this machine needs no container engine.
                Write-Host "==> Building $component in $RegistryName (az acr build)" -ForegroundColor Cyan
                Invoke-Checked "az acr build $component" {
                    az acr build --registry $RegistryName --resource-group $ResourceGroup `
                        --image "oms/${component}:$ImageTag" `
                        --file "docker/Dockerfile.$component" --platform linux/amd64 . --output none
                }
            }
        }
    }

    Write-Host "==> Publishing Recipes to $pushRegistry" -ForegroundColor Cyan
    ./scripts/deploy/publish-recipes.ps1 -Registry $pushRegistry -Platform azure-local -Tag $ImageTag

    # The cluster pulls latest-tagged images and Recipes by tag, so a stale digest would still
    # answer. Their digests in the cloud registry are what the sync check below waits for.
    $expectedDigests = @{}
    $published = @($components | ForEach-Object { "oms/$_" }) + (Get-LibraryRecipe -Platform azure-local | ForEach-Object { Get-LibraryRecipeRepository $_ })
    foreach ($repository in $published) {
        $digest = Invoke-OmsAzShow @('acr', 'manifest', 'show-metadata', "$pushRegistry/${repository}:$ImageTag", '--query', 'digest', '--output', 'tsv')
        if (-not $digest) { throw "No ${repository}:$ImageTag in $pushRegistry. Build and publish it: run this again without -SkipImageBuild." }
        $expectedDigests["${repository}:$ImageTag"] = $digest
    }

    # ------------------------------------------------------------------------------------------
    # Wait for the connected registry to hold everything this deployment pulls. It syncs
    # continuously, but a Recipe the control plane cannot find yet fails the deployment outright.
    # The Radius images and Radius's stock secrets Recipe are mirrored, not built here, so any
    # digest will do.
    # ------------------------------------------------------------------------------------------
    Write-Host "==> Waiting for the connected registry ($PullRegistry) to sync" -ForegroundColor Cyan
    $artifacts = @{} + $expectedDigests
    foreach ($radiusImage in 'ucpd', 'controller', 'applications-rp', 'dynamic-rp', 'deployment-engine', 'bicep') {
        $artifacts["${radiusImage}:$RadiusVersion"] = ''
    }
    $artifacts["radius-project/kube-recipes/secrets:$RadiusRecipeTag"] = ''
    if ((Wait-RegistrySync $artifacts) -ne 'Present') {
        # A connected registry can stop storing what it syncs while it still reports Online (seen with
        # 1.5.2, whose log then shows a panic in its blob cache for each blob it syncs), so an image or
        # Recipe with content new to the site never arrives. A restart clears that: as it starts, the
        # registry syncs its scope again, keeping what its volume holds. provision-ingress.ps1 does the same.
        Write-Host "    restarting the connected registry ('$RegistryNamespace/$RegistryExtensionName')" -ForegroundColor Yellow
        Invoke-Checked "restarting '$RegistryNamespace/$RegistryExtensionName'" {
            kubectl rollout restart deployment/$RegistryExtensionName --namespace $RegistryNamespace --context $KubeContext | Out-Null
        }
        Invoke-Checked "waiting for '$RegistryNamespace/$RegistryExtensionName' to restart" {
            kubectl rollout status deployment/$RegistryExtensionName --namespace $RegistryNamespace --context $KubeContext --timeout=10m | Out-Null
        }
        if ((Wait-RegistrySync $artifacts) -ne 'Present') {
            throw "The connected registry ($PullRegistry) still lacks what this deployment pulls after a restart. Check that scripts/infra/azurelocal/connected-registry.ps1 has run since this sample's Recipes or images changed (its scope is its -Repositories and every Recipe under recipes/), then the registry's log: kubectl logs deployment/$RegistryExtensionName --namespace $RegistryNamespace --context $KubeContext"
        }
    }

    # ------------------------------------------------------------------------------------------
    # Radius control plane, pulled from the connected registry.
    # ------------------------------------------------------------------------------------------
    if (-not $SkipRadiusInstall) {
        Write-Host "==> Installing the Radius control plane from $PullRegistry" -ForegroundColor Cyan
        $installArgs = @(
            'install', 'kubernetes',
            '--kubecontext', $KubeContext,
            '--skip-contour-install',
            '--set', "global.imageRegistry=$PullRegistry",
            '--set', "global.imageTag=$RadiusVersion",
            '--set', "global.imagePullSecrets[0].name=$ImagePullSecretName",
            # The sample doesn't use the Radius dashboard; not running it removes a Node.js runtime to patch.
            '--set', 'dashboard.enabled=false',
            # The control plane fetches Recipes itself, with its own trust store.
            '--set-file', "global.rootCA.cert=$registryCaFile"
        )
        if ($ReinstallRadius) { $installArgs += '--reinstall' }
        Invoke-Checked 'rad install' { rad @installArgs }

        if ($ReinstallRadius) {
            # Go caches the system cert pool on first use, so a changed rootCA only applies after restart.
            Invoke-Checked 'restart Radius control plane' {
                kubectl rollout restart deployment --namespace radius-system --context $KubeContext | Out-Null
            }
            Invoke-Checked 'wait for Radius control plane' {
                kubectl rollout status deployment --namespace radius-system --context $KubeContext --timeout=600s | Out-Null
            }
        }
    }

    Write-Host "==> Binding Radius workspace '$WorkspaceName' to context '$KubeContext'" -ForegroundColor Cyan
    Invoke-Checked 'rad workspace create' {
        rad workspace create kubernetes $WorkspaceName --context $KubeContext --force
    }
    Invoke-Checked 'rad group create' { rad group create $RadiusGroup --workspace $WorkspaceName }
    Invoke-Checked 'rad workspace bind group' {
        rad workspace create kubernetes $WorkspaceName --context $KubeContext --group $RadiusGroup --force
    }

    Write-Host "==> Registering the messageQueues Resource Type" -ForegroundColor Cyan
    Invoke-Checked 'rad resource-type create' {
        rad resource-type create messageQueues -f $QueueTypeFile --workspace $WorkspaceName
    }

    Write-Host "==> Creating the bootstrap environment" -ForegroundColor Cyan
    Invoke-Checked 'rad env create bootstrap' {
        rad env create bootstrap --group $RadiusGroup --workspace $WorkspaceName
    }
    # An earlier deploy can leave a Radius.Core environment of the same name; the full ID picks this one.
    $bootstrapEnvironment = "/planes/radius/local/resourcegroups/$RadiusGroup/providers/Applications.Core/environments/bootstrap"

    # Clients verify the certificates the site CA issues, for the queue, the object store, PostgreSQL
    # and Keycloak, against it.
    $siteCaPem = Get-OmsSecretValue $KubeContext $ApplicationNamespace $SiteCaSecretName 'ca.crt'
    if (-not $siteCaPem) {
        throw "Secret '$SiteCaSecretName' with the site CA is missing from '$ApplicationNamespace'. Run scripts/infra/azurelocal/provision-ingress.ps1."
    }

    # Keycloak issues every token on the site: the services' for the queue and the inventory
    # service, and the users'. It is reached on the address the Arc load balancer gave its Service.
    $oauthIssuer = Get-OmsKeycloakIssuer $KubeContext $KeycloakRealm $IdentityNamespace $KeycloakRelease
    if (-not $oauthIssuer) {
        throw "No Keycloak Service with a load balancer address in '$IdentityNamespace'. Run scripts/infra/azurelocal/keycloak.ps1 (setup-platform.ps1, Keycloak step)."
    }
    $identityCa = Get-OmsSecretValue $KubeContext $ApplicationNamespace $IdentityCaSecretName 'ca.crt'
    if (-not $identityCa) {
        throw "Secret '$IdentityCaSecretName' is missing from namespace '$ApplicationNamespace'. Re-run scripts/infra/azurelocal/keycloak.ps1 with -ApplicationNamespace $ApplicationNamespace."
    }
    # Pods trust the site CA for every in-cluster service, Keycloak included.
    if ($identityCa.Trim() -ne $siteCaPem.Trim()) {
        throw "Keycloak's certificate isn't from the site CA ('$IdentityCaSecretName' and '$SiteCaSecretName' in '$ApplicationNamespace' differ). Run scripts/infra/azurelocal/keycloak.ps1 with its default -CertificateIssuer."
    }
    Write-Host "==> Tokens from $oauthIssuer" -ForegroundColor Cyan
    $serviceAccountNames = Get-OmsServiceAccountNames $SharedWorkloadIdentity
    if ($SharedWorkloadIdentity) {
        if (-not (Test-OmsResource $KubeContext $ApplicationNamespace 'serviceaccount' $OmsSharedServiceAccountName)) {
            throw "No service account '$OmsSharedServiceAccountName' in '$ApplicationNamespace' for the shared identity. Run scripts/infra/azurelocal/keycloak.ps1 -SharedWorkloadIdentity."
        }
        Write-Host "    $($OmsSharedWorkloadNames -join ' and ') share service account '$OmsSharedServiceAccountName' and its Keycloak client" -ForegroundColor DarkGray
    }

    # The broker administrator, generated once and kept: a new password would lock out the broker's
    # existing administrator. Workloads never use it; they sign in with their Keycloak tokens.
    $rabbitMqAdmin = Get-OmsSecretData $KubeContext $ApplicationNamespace $RabbitMqAdminSecretName
    if ($rabbitMqAdmin.Count -eq 0) {
        $username = 'oms-admin'
        $password = New-RandomPassword
        Set-OmsSecret $KubeContext $ApplicationNamespace $RabbitMqAdminSecretName @{
            username            = $username
            password            = $password
            'default_user.conf' = "default_user = $username`ndefault_pass = $password`n"
        }
        $password = $null
        Write-Host "    generated the RabbitMQ administrator in Secret '$RabbitMqAdminSecretName'" -ForegroundColor DarkGray
    }
    elseif (-not $rabbitMqAdmin['username'] -or -not $rabbitMqAdmin['password'] -or -not $rabbitMqAdmin['default_user.conf']) {
        throw "Secret '$ApplicationNamespace/$RabbitMqAdminSecretName' lacks username, password or default_user.conf. Complete it with the broker's current administrator."
    }
    $rabbitMqAdmin = $null

    Write-Host "==> Deploying the Recipe Pack" -ForegroundColor Cyan
    $ingressAddress = $null
    $appOrigin = $null
    if ($gatewayPresent) {
        Wait-OmsGatewayListener $KubeContext $ApplicationNamespace $GatewayName 'https'
        $ingressAddress = Wait-OmsGatewayAddress $KubeContext $ApplicationNamespace $GatewayName
        # Users open the app at the origin Keycloak lets it sign in from: keycloak.ps1's SPA_ORIGIN,
        # https://<the first of Ingress.HostNames> when the site names the Gateway's address, else
        # the address itself.
        $appOrigin = Invoke-Checked "reading ConfigMap '$IdentityNamespace/keycloak-realm-settings'" {
            kubectl get configmap keycloak-realm-settings --namespace $IdentityNamespace --context $KubeContext `
                --ignore-not-found --output 'jsonpath={.data.SPA_ORIGIN}'
        }
        $appOrigin = "$appOrigin".Trim().TrimEnd('/')
        if (-not $appOrigin) { $appOrigin = "https://$ingressAddress" }
        Write-Host "    publishing through Gateway '$GatewayName' ($ingressAddress) at $appOrigin" -ForegroundColor DarkGray
    }
    else { Write-Host "    no Gateway '$ApplicationNamespace/$GatewayName'; the app gets no route and is reached through port-forward" -ForegroundColor Yellow }
    $useCollector = $false
    if ($OtlpEndpoint) {
        # <service>.<namespace>.svc.cluster.local
        $collectorService, $collectorNamespace, $null = ([uri]$OtlpEndpoint).Host -split '\.', 3
        $useCollector = Test-OmsResource $KubeContext $collectorNamespace 'service' $collectorService
        if (-not $useCollector) { Write-Host "    no OpenTelemetry collector at $OtlpEndpoint; the services send no telemetry" -ForegroundColor Yellow }
    }
    # The application's object storage is in the site's object store, and with high availability
    # PostgreSQL's backups are too.
    $highAvailability = $Availability -eq 'high'
    $requiredSecrets = @($ObjectStoreCredentialsSecretName) + $(if ($highAvailability) { @($BackupCredentialsSecretName) } else { @() })
    foreach ($required in $requiredSecrets) {
        if (-not (Test-OmsResource $KubeContext $ObjectStoreNamespace 'service' $ObjectStoreService) -or
            -not (Test-OmsResource $KubeContext $ApplicationNamespace 'secret' $required)) {
            throw "No object store for '$ApplicationNamespace': Service $ObjectStoreNamespace/$ObjectStoreService or Secret '$required' is missing. Run scripts/infra/azurelocal/provision-object-store.ps1 (setup-platform.ps1, ObjectStore step) with ApplicationNamespace '$ApplicationNamespace' and Availability '$Availability'."
        }
    }
    $objectStoreEndpoint = "https://$ObjectStoreService.$ObjectStoreNamespace.svc.cluster.local:$ObjectStorePort"
    $backupBucket = ''
    if ($highAvailability) {
        $backupBucket = (Get-OmsSecretData $KubeContext $ApplicationNamespace $BackupCredentialsSecretName)['BUCKET']
        Write-Host "    PostgreSQL backs up to bucket '$backupBucket' in the object store" -ForegroundColor DarkGray
    }
    else {
        Write-Host "    availability 'standard': one RabbitMQ and one PostgreSQL StatefulSet, no backups" -ForegroundColor DarkGray
    }

    $recipePackParameters = New-ParameterFile @{
        availability                       = $Availability
        registry                           = $PullRegistry
        tag                                = $ImageTag
        radiusRecipeTag                    = $RadiusRecipeTag
        imagePullSecretName                = $ImagePullSecretName
        oauthIssuer                        = $oauthIssuer
        oauthCaSecretName                  = $IdentityCaSecretName
        oauthClientId                      = $WorkloadClientId
        rabbitMqAdminCredentialsSecretName = $RabbitMqAdminSecretName
        # Each service runs as its own service account, named after it, unless it shares one.
        serviceAccountName                 = '{resource}'
        serviceAccountNames                = $serviceAccountNames
        # Each service's database password, written by this script after the database setup job.
        containerEnvFromSecrets            = @('{resource}-db-credentials')
        sqlServerEdition                   = $SqlServerEdition
        sqlServerCpuLimit                  = $SqlServerCpuLimit
        certificateIssuer                  = $CertificateIssuer
        siteCaSecretName                   = $SiteCaSecretName
        otlpEndpoint                       = $(if ($useCollector) { $OtlpEndpoint } else { '' })
        objectStoreEndpoint                = $objectStoreEndpoint
        objectStoreCredentialsSecretName   = $ObjectStoreCredentialsSecretName
        backupEndpoint                     = $(if ($highAvailability) { $objectStoreEndpoint } else { '' })
        backupBucket                       = $backupBucket
        backupCredentialsSecretName        = $(if ($highAvailability) { $BackupCredentialsSecretName } else { '' })
        # The app's route is published through the site's Gateway, on its https listener. With no
        # Gateway, the Recipe creates no route.
        gatewayName                        = $(if ($gatewayPresent) { $GatewayName } else { '' })
        ingressTlsSecretName               = $IngressTlsSecretName
    }
    $temporaryFiles += $recipePackParameters
    Invoke-Checked 'rad deploy recipe pack' {
        rad deploy (Join-Path $LibraryRecipePackRoot 'azure-local.bicep') `
            --workspace $WorkspaceName `
            --group $RadiusGroup `
            --environment $bootstrapEnvironment `
            --parameters "@$recipePackParameters"
    }

    # The connected registry always requires authentication, so Recipe pulls always need it. The
    # Environment must exist before the secret store that references it, so on the first run it is
    # created once without registry credentials.
    $registryAuth = Get-OmsRadiusResource -Type 'Radius.Core/bicepSettings' -Name 'oms-registry-auth' `
        -Workspace $WorkspaceName -Group $RadiusGroup -AllowMissing
    if (-not $registryAuth) {
        Write-Host "==> Creating the Environment (first pass, no registry credentials)" -ForegroundColor Cyan
        Invoke-Checked 'rad deploy environment' {
            rad deploy deploy/environments/azurelocal.bicep `
                --workspace $WorkspaceName --group $RadiusGroup --environment $bootstrapEnvironment `
                --parameters namespace=$ApplicationNamespace
        }
    }

    Write-Host "==> Configuring registry authentication for Recipe pulls" -ForegroundColor Cyan
    $registryAuthParameters = New-ParameterFile @{
        registryHost     = $PullRegistry
        registryUsername = $pullAuth.username
        registryPassword = $pullAuth.password
    }
    $temporaryFiles += $registryAuthParameters
    Invoke-Checked 'rad deploy registry auth' {
        rad deploy deploy/recipe-registry-credentials.bicep `
            --workspace $WorkspaceName --group $RadiusGroup --environment $EnvironmentName `
            --parameters "@$registryAuthParameters"
    }

    $bicepSettingsId = (Get-OmsRadiusResource -Type 'Radius.Core/bicepSettings' -Name 'oms-registry-auth' `
            -Workspace $WorkspaceName -Group $RadiusGroup).id

    Write-Host "==> Deploying the Environment" -ForegroundColor Cyan
    Invoke-Checked 'rad deploy environment' {
        rad deploy deploy/environments/azurelocal.bicep `
            --workspace $WorkspaceName `
            --group $RadiusGroup `
            --environment $bootstrapEnvironment `
            --parameters namespace=$ApplicationNamespace `
            --parameters bicepSettingsId=$bicepSettingsId
    }

    # ------------------------------------------------------------------------------------------
    # Database passwords, generated on site the first time into Secret $PasswordsSecretName and kept
    # after that. A changed SQL administrator password is set in the running server; the PostgreSQL
    # Recipes apply a changed administrator password themselves, from the Secret they write.
    # ------------------------------------------------------------------------------------------
    Write-Host "==> Database passwords (Secret '$PasswordsSecretName')" -ForegroundColor Cyan
    $passwords = Initialize-OmsDatabasePasswords $KubeContext $ApplicationNamespace $PasswordsSecretName
    Set-OmsSqlAdminPassword -KubeContext $KubeContext -Namespace $ApplicationNamespace `
        -Password $passwords['sql-admin-password'] -AppliedSecretName $AppliedAdminSecretName

    # User sign-in for the orders API and browser app goes through the same Keycloak realm. Only
    # these values differ from an Entra deployment; the application code is identical.
    $apiAuthentication = @{
        Authority       = $oauthIssuer
        # Microsoft.Identity.Web appends '/v2.0' to an authority (an Entra convention).
        MetadataAddress = "$oauthIssuer/.well-known/openid-configuration"
        ClientId        = $OrdersApiClientId
        Audience        = $OrdersApiClientId
    }
    $spaSettings = @{
        Authority        = $oauthIssuer
        ClientId         = $OrdersSpaClientId
        ProtocolMode     = 'OIDC'
        # Keeps MSAL from validating the authority against login.microsoftonline.com.
        KnownAuthorities = ([uri]$oauthIssuer).Authority
        ApiScope         = "api://$OrdersApiClientId/access_as_user"
        IdentityProvider = 'Keycloak (Active Directory)'
        Environment      = 'Azure Local'
    }

    # The inventory service accepts tokens Keycloak issued for its own client; the callers' tokens
    # carry that audience, so they need no scope.
    $inventoryAuthentication = @{
        Authority       = $oauthIssuer
        MetadataAddress = "$oauthIssuer/.well-known/openid-configuration"
        Audience        = $InventoryClientId
    }

    # The same parameters as on Azure: everything platform-specific is in the Recipe Pack.
    # Images are pinned by digest: with a bare ':latest' the pod spec never changes, so a rebuild
    # never rolls out.
    $applicationParameters = New-ParameterFile @{
        apiImage                = "$PullRegistry/oms/api@$($expectedDigests["oms/api:$ImageTag"])"
        processorImage          = "$PullRegistry/oms/processor@$($expectedDigests["oms/processor:$ImageTag"])"
        inventoryImage          = "$PullRegistry/oms/inventory@$($expectedDigests["oms/inventory:$ImageTag"])"
        apiAuthentication       = $apiAuthentication
        spaSettings             = $spaSettings
        inventoryAuthentication = $inventoryAuthentication
        sqlAdminPassword        = $passwords['sql-admin-password']
        postgresAdminPassword   = $passwords['postgres-admin-password']
    }
    $temporaryFiles += $applicationParameters

    # The network policies go first: the operators' clusters need their rules (replication, the
    # operators reaching their pods) as soon as their pods start.
    $monitoringPresent = Test-OmsResource $KubeContext '' 'namespace' $MonitoringNamespace
    Set-OmsNetworkPolicy -KubeContext $KubeContext -Namespace $ApplicationNamespace -IngressNamespace $IngressNamespace `
        -MonitoringNamespace $(if ($monitoringPresent) { $MonitoringNamespace } else { '' }) `
        -ManifestPath (Join-Path $repoRoot 'deploy/network-policies.yaml')
    Write-Host "==> Deploying the application" -ForegroundColor Cyan
    Invoke-Checked 'rad deploy application' {
        rad deploy deploy/app.bicep `
            --workspace $WorkspaceName `
            --group $RadiusGroup `
            --environment $EnvironmentName `
            --parameters "@$applicationParameters"
    }

    # 'rad deploy' returns once the resources are applied, not once the pods are serving. With high
    # availability the operators bring up the PostgreSQL and RabbitMQ clusters after that, and report
    # when they're ready; otherwise the StatefulSets below are all there is.
    Write-Host "==> Waiting for the backing services (images come from $PullRegistry)" -ForegroundColor Cyan
    $operatorResources = if ($highAvailability) {
        @(
            @{ Kind = 'clusters.postgresql.cnpg.io'; Condition = 'Ready' },
            @{ Kind = 'rabbitmqclusters.rabbitmq.com'; Condition = 'AllReplicasReady' })
    }
    foreach ($backing in $operatorResources) {
        Invoke-Checked "waiting for $($backing.Kind)" {
            kubectl wait $backing.Kind --all --for="condition=$($backing.Condition)" --namespace $ApplicationNamespace `
                --context $KubeContext --timeout="${RolloutTimeoutSeconds}s" | Out-Null
        }
    }
    Invoke-Checked 'kubectl rollout status' {
        kubectl rollout status statefulset --namespace $ApplicationNamespace --context $KubeContext `
            --timeout="${RolloutTimeoutSeconds}s" | Out-Null
    }

    # As the database administrators, create the schemas and each service's database user with
    # only the rights it needs, setting the passwords from $PasswordsSecretName.
    $sql = (Get-OmsRadiusResource -Type 'Radius.Data/sqlServerDatabases' -Name 'ordersdb' -Workspace $WorkspaceName -Group $RadiusGroup).properties
    $postgres = (Get-OmsRadiusResource -Type 'Radius.Data/postgreSqlDatabases' -Name 'inventorydb' -Workspace $WorkspaceName -Group $RadiusGroup).properties
    $fromPasswords = { param($key) @{ Secret = $PasswordsSecretName; Key = $key } }
    Invoke-OmsDatabaseSetup -KubeContext $KubeContext -Namespace $ApplicationNamespace `
        -Image "$PullRegistry/oms/dbsetup@$($expectedDigests["oms/dbsetup:$ImageTag"])" `
        -ImagePullSecretName $ImagePullSecretName `
        -CaSecretName $SiteCaSecretName `
        -Environment @{
            CONNECTION_SQL_HOST             = $sql.host
            CONNECTION_SQL_PORT             = $sql.port
            CONNECTION_SQL_DATABASE         = $sql.database
            # The SQL Server container's administrator login.
            SQL_ADMIN_USERNAME              = 'sa'
            CONNECTION_INVENTORYDB_HOST     = $postgres.host
            CONNECTION_INVENTORYDB_PORT     = $postgres.port
            CONNECTION_INVENTORYDB_DATABASE = $postgres.database
            CONNECTION_INVENTORYDB_TLS      = $postgres.tls
            POSTGRES_ADMIN_USERNAME         = 'pgadmin'
        } `
        -SecretEnvironment @{
            SQL_ADMIN_PASSWORD      = & $fromPasswords 'sql-admin-password'
            SQL_API_PASSWORD        = & $fromPasswords 'sql-api-password'
            SQL_PROCESSOR_PASSWORD  = & $fromPasswords 'sql-processor-password'
            POSTGRES_ADMIN_PASSWORD = & $fromPasswords 'postgres-admin-password'
            INVENTORY_DB_PASSWORD   = & $fromPasswords 'postgres-inventory-password'
        }

    # Each service gets only its own password, now that the database has it.
    $serviceCredentials = @{
        api       = @{ SQL_PASSWORD = $passwords['sql-api-password'] }
        processor = @{ SQL_PASSWORD = $passwords['sql-processor-password'] }
        inventory = @{ POSTGRES_PASSWORD = $passwords['postgres-inventory-password'] }
    }
    foreach ($service in $Services) {
        Set-OmsSecret $KubeContext $ApplicationNamespace "$service-db-credentials" $serviceCredentials[$service]
    }
    $passwords = $null; $serviceCredentials = $null

    # Environment variables from a Secret are read when a container starts, so the services restart
    # to pick up their credentials.
    Write-Host "==> Waiting for the application to roll out" -ForegroundColor Cyan
    foreach ($service in $Services) {
        Invoke-Checked "restart $service" {
            kubectl rollout restart deployment $service --namespace $ApplicationNamespace --context $KubeContext | Out-Null
        }
    }
    Invoke-Checked 'kubectl rollout status' {
        kubectl rollout status deployment --namespace $ApplicationNamespace --context $KubeContext `
            --timeout="${RolloutTimeoutSeconds}s" | Out-Null
    }

    # The route is published only once the Gateway has attached it to its https listener, and the
    # app is reachable only once its address answers for it, at the host users open, with the site
    # CA's certificate.
    if ($gatewayPresent) {
        Write-Host "==> Checking the app's route on Gateway '$ApplicationNamespace/$GatewayName' (https)" -ForegroundColor Cyan
        Wait-OmsRoutesAccepted -KubeContext $KubeContext -Namespace $ApplicationNamespace -GatewayNamespace $ApplicationNamespace `
            -GatewayName $GatewayName -SectionName 'https' -Name 'web'
        $siteCa = Get-OmsSecretValue -KubeContext $KubeContext -Namespace $ApplicationNamespace -Name $SiteCaSecretName -Key 'ca.crt'
        [void](Assert-OmsAppEndpoint -Address $ingressAddress -HostName ([uri]$appOrigin).Host -CaPem $siteCa)
    }
    Write-Host "`nDeployed to Azure Local (AKS Arc)." -ForegroundColor Green
    if ($gatewayPresent) {
        Write-Host "Open the orders app: $appOrigin"
        if (([uri]$appOrigin).Host -ne $ingressAddress) {
            Write-Host "  ($(([uri]$appOrigin).Host) must resolve to the Gateway's address, $ingressAddress, in the site's DNS)"
        }
        Write-Host "Sign in with the account name of an AD user in the app's groups, such as oms-demo, not name@domain."
    }
    else {
        Write-Host "Open the orders app (MSAL needs a secure context, so it is served on localhost):"
        Write-Host "  kubectl port-forward -n $ApplicationNamespace service/api-api ${UiLocalPort}:8080 --context $KubeContext"
        Write-Host "  http://localhost:$UiLocalPort"
    }
    Write-Host "Watch the order processor with:"
    Write-Host "  kubectl logs -n $ApplicationNamespace -l radapp.io/resource=processor --context $KubeContext -f"
}
finally {
    foreach ($file in $temporaryFiles) {
        Remove-Item $file -Force -ErrorAction SilentlyContinue
    }
    Pop-Location
}
