#Requires -Version 7.3
<#
.SYNOPSIS
    Prepares a site for the Order Management sample, once: cluster, HTTPS ingress, user sign-in
    and, on Azure Local, what keeps the app running when the link to Azure is down.

.DESCRIPTION
    Platform-team step. Application teams then only run ./scripts/deploy.ps1. Every step is
    idempotent, so the whole script can be re-run; -Skip leaves steps out, for example Cluster when
    the cluster already exists.

    Azure
      Cluster   infra/azure/provision-infra.ps1              AKS, ACR, workload identity, Radius
      Ingress   infra/azure/provision-ingress.ps1            Gateway (application routing, Istio), DNS name, certificate issuer
      Identity  infra/azure/configure-app-identity.ps1       Entra app registrations and roles

    AzureLocal
      Cluster   infra/azurelocal/provision-infra.ps1         AKS Arc cluster, ACR, load balancer
      ActiveDirectory infra/azurelocal/ad-setup.ps1          the app's OU, groups and Keycloak bind account in the site's
                                                             directory; asks for a domain administrator
      Images    infra/azurelocal/import-images.ps1           third-party images mirrored into the ACR
      Registry  infra/azurelocal/connected-registry.ps1      in-cluster registry that keeps serving offline
      KeyVault  infra/azurelocal/key-vault.ps1               Key Vault and its Secret Store extension, for secrets from Azure
      Ingress   infra/azurelocal/provision-ingress.ps1       Envoy Gateway (Gateway API), site CA, renewed certificates
      Operators infra/azurelocal/provision-operators.ps1     CloudNativePG and RabbitMQ operators: replicas, failover, backups
                                                             (only with Availability 'high')
      ObjectStore infra/azurelocal/provision-object-store.ps1  S3 storage in the cluster for the app's objects and the database backups
      Keycloak  infra/azurelocal/keycloak.ps1                on-site sign-in and token issuer, federated to Active Directory
      Observability infra/azurelocal/provision-observability.ps1  metrics, logs, traces, alerts and Grafana, in the cluster
    Values come from the target's section of scripts/settings.json (see settings.example.json):
    'Common' goes to every step that takes the parameter, a section named after the step to that
    step only. The ActiveDirectory step also takes the domain controller from the Keycloak section,
    and the Keycloak step the host names (HostNames) from the Ingress section.
    Keep secrets out of it; the scripts read those from Kubernetes Secrets.

    On Azure Local, 'Common' Availability sets how the backing services run, for the platform and
    the app alike: 'high' (the default) replicates them across nodes and backs the databases up,
    with operators; 'standard' runs one copy of each, with no operators and no backups.

    Azure Local needs a read-only bind account in the site's Active Directory for Keycloak. The
    ActiveDirectory step creates it, with the app's OU and groups, and asks for a domain
    administrator; once the cluster holds the bind account's password and the directory's CA, later
    runs skip it. If your directory is already prepared, -Skip ActiveDirectory and set
    Keycloak.AdBindUpn and Keycloak.AdCaCertificatePath instead: the Keycloak step then asks for the
    account's password.

    On Azure Local, run it from a management machine that can sign in to Azure. The steps reach the
    cluster through Azure Arc cluster connect with 'Common' ClusterAccess 'ClusterConnect', as in
    settings.example.json, or over the site network with 'Direct'. The ActiveDirectory step reaches
    the domain controller through Azure Arc with ActiveDirectory.ArcMachineName, or over PowerShell
    remoting; see docs/azure-local-settings.md.

.EXAMPLE
    ./scripts/setup-platform.ps1 -Target AzureLocal


.EXAMPLE
    # Existing cluster: show what would run, then run it.
    ./scripts/setup-platform.ps1 -Target Azure -Skip Cluster -WhatIf
    ./scripts/setup-platform.ps1 -Target Azure -Skip Cluster
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [ValidateSet('Azure', 'AzureLocal')]
    [string]$Target,
    [ValidateSet('Cluster', 'ActiveDirectory', 'Images', 'Registry', 'KeyVault', 'Operators', 'ObjectStore', 'Keycloak', 'Ingress', 'Identity', 'Observability')]
    [string[]]$Skip = @(),
    [string]$SettingsPath
)

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/lib/settings.ps1"
. "$PSScriptRoot/lib/secrets.ps1"
. "$PSScriptRoot/lib/cluster-connect.ps1"

$steps = if ($Target -eq 'Azure') {
    [ordered]@{
        Cluster  = 'infra/azure/provision-infra.ps1'
        Ingress  = 'infra/azure/provision-ingress.ps1'
        Identity = 'infra/azure/configure-app-identity.ps1'
    }
}
else {
    [ordered]@{
        Cluster  = 'infra/azurelocal/provision-infra.ps1'
        # After the cluster, which keeps the bind account's password and the directory's CA as
        # Secrets; before Keycloak, which reads them.
        ActiveDirectory = 'infra/azurelocal/ad-setup.ps1'
        Images   = 'infra/azurelocal/import-images.ps1'
        Registry = 'infra/azurelocal/connected-registry.ps1'
        KeyVault = 'infra/azurelocal/key-vault.ps1'
        # Before Keycloak, which takes the app's address from the ingress.
        Ingress  = 'infra/azurelocal/provision-ingress.ps1'
        # Before Keycloak, whose database is a CloudNativePG cluster that backs up to the object store.
        Operators   = 'infra/azurelocal/provision-operators.ps1'
        ObjectStore = 'infra/azurelocal/provision-object-store.ps1'
        Keycloak = 'infra/azurelocal/keycloak.ps1'
        # After Keycloak, which registers Grafana's sign-in client and its secret.
        Observability = 'infra/azurelocal/provision-observability.ps1'
    }
}

$settings = Read-OmsSettings $Target $SettingsPath
# Sections a step reads besides its own: the domain controller is in Keycloak's settings, and the
# app's host names, its sign-in origin by default, in the Ingress settings.
$shared = @{ ActiveDirectory = @('Keycloak'); Keycloak = @('Ingress') }
# Only highly available backing services need the operators.
$availability = if ($settings.ContainsKey('Common')) { $settings['Common']['Availability'] }
if ($Target -eq 'AzureLocal' -and $availability -eq 'standard') {
    $steps.Remove('Operators')
}
$clusterConnect = $Target -eq 'AzureLocal' -and (Get-OmsClusterAccess $settings) -eq 'ClusterConnect'
$proxy = $null
Push-Location (Split-Path -Parent $PSScriptRoot)
$previousSubscription = if ($WhatIfPreference) { $null } else { Select-OmsSubscription $settings }
try {
    # The Cluster step checks the Kubernetes version before it changes anything. Without it, an
    # existing cluster on a version Envoy Gateway doesn't support would stop the Ingress step only
    # after the registry and the other steps before it had changed the site.
    if ($Target -eq 'AzureLocal' -and 'Cluster' -in $Skip -and 'Ingress' -notin $Skip -and -not $WhatIfPreference) {
        . "$PSScriptRoot/lib/azure.ps1"
        $ingressScript = Join-Path $PSScriptRoot $steps['Ingress']
        $ingressArguments = Get-OmsStepArguments $settings 'Ingress' $ingressScript
        $ingressContext = if ($ingressArguments['KubeContext']) { $ingressArguments['KubeContext'] } else { Get-OmsParameterDefault $ingressScript 'KubeContext' }
        # Through cluster connect, the context only exists once the tunnel is open.
        if ($clusterConnect) { $proxy = Confirm-OmsClusterAccess $settings $proxy }
        $version = Assert-OmsIngressKubernetesVersion -KubeContext $ingressContext
        Write-Host "==> [$Target] Kubernetes $version" -ForegroundColor DarkGray
    }
    foreach ($step in $steps.Keys) {
        if ($step -in $Skip) {
            Write-Host "==> [$Target] $step skipped" -ForegroundColor DarkGray
            continue
        }
        # Every step after Cluster reads or changes the cluster, except Images, which only fills the
        # registry in Azure. The tunnel is checked before each, as a long run can outlive it.
        if ($clusterConnect -and -not $WhatIfPreference -and $step -notin 'Cluster', 'Images') {
            $proxy = Confirm-OmsClusterAccess $settings $proxy
        }
        $script = Join-Path $PSScriptRoot $steps[$step]
        $arguments = Get-OmsStepArguments $settings $step $script $shared[$step]
        # The directory is prepared once. When the cluster already holds the bind account's password
        # and the directory's CA, there is nothing to do and no reason to ask for a domain
        # administrator again; run ad-setup.ps1 itself to change the directory later. A cluster that
        # can't be read stops the run: the step would change the directory first.
        if ($step -eq 'ActiveDirectory') {
            $context = if ($arguments['KubeContext']) { $arguments['KubeContext'] } else { Get-OmsParameterDefault $script 'KubeContext' }
            if ($WhatIfPreference) {
                Write-Host "==> [$Target] $step runs only if the cluster doesn't hold Secrets identity/oms-ad-bind and identity/oms-ad-ca yet" -ForegroundColor DarkGray
            }
            elseif (Test-OmsDirectoryPrepared -KubeContext $context -WithoutCertificate:([bool]$arguments['SkipCertificateAuthority'])) {
                Write-Host "==> [$Target] $step already done: the cluster holds Secrets identity/oms-ad-bind and identity/oms-ad-ca" -ForegroundColor DarkGray
                continue
            }
        }
        $shown = ($arguments.GetEnumerator() | Sort-Object Key | ForEach-Object { "-$($_.Key) $(@($_.Value) -join ',')" }) -join ' '
        if ($PSCmdlet.ShouldProcess("scripts/$($steps[$step]) $shown", "$Target $step")) {
            Write-Host "`n==> [$Target] $step : scripts/$($steps[$step])" -ForegroundColor Magenta
            & $script @arguments
        }
    }
    if (-not $WhatIfPreference) {
        Write-Host "`nPlatform ready for $Target. Deploy the app with: ./scripts/deploy.ps1 -Target $Target" -ForegroundColor Green
    }
}
finally {
    Stop-OmsClusterConnect $proxy
    Restore-OmsSubscription $previousSubscription
    Pop-Location
}