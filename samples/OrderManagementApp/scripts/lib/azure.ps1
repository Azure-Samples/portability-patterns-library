# Shared by the scripts that read Azure resources with az.

# Runs an az command that reads one resource ('show' and the like), given as an array of arguments,
# and returns what it printed, or $null when az reports that the resource doesn't exist (exit code
# 3). Throws on any other failure, so an expired sign-in, throttling or a network error is never
# mistaken for a missing resource.
function Invoke-OmsAzShow {
    param([Parameter(Mandatory = $true)][string[]]$Arguments)

    $output = az @Arguments 2>&1
    $exitCode = $LASTEXITCODE
    if ($exitCode -eq 3) { return $null }
    if ($exitCode -ne 0) {
        $errors = @($output | Where-Object { $_ -is [Management.Automation.ErrorRecord] } | ForEach-Object { "$_" })
        throw "az $($Arguments[0..1] -join ' ') failed with exit code ${exitCode}: $($errors -join ' ')"
    }
    (@($output | Where-Object { $_ -isnot [Management.Automation.ErrorRecord] }) -join "`n").Trim()
}

# The Kubernetes minor versions that Envoy Gateway v1.9, which the Azure Local Ingress step installs,
# supports (https://gateway.envoyproxy.io/news/releases/matrix/). The Cluster step picks a version
# among them, and preflight and the Ingress step check the cluster's against them, so a site isn't
# half set up on a version the Ingress step then refuses. Change them with the release.
function Get-OmsIngressKubernetesVersions { @('1.33', '1.34', '1.35', '1.36') }

# The minor version, such as '1.35', of a version such as 'v1.35.2' or '1.35.2'.
function Get-OmsKubernetesMinor([string]$Version) { (($Version.TrimStart('v') -split '\.')[0..1]) -join '.' }

# Stops when the cluster behind a kube context runs a Kubernetes version the Azure Local Ingress step
# doesn't support. setup-platform.ps1 runs it before any step when the Cluster step, which checks the
# version itself, is skipped; the Ingress step runs it before it changes anything.
function Assert-OmsIngressKubernetesVersion {
    param([Parameter(Mandatory = $true)][string]$KubeContext)

    $server = (kubectl --context $KubeContext version --output json --request-timeout=20s 2>$null | Out-String | ConvertFrom-Json).serverVersion
    if (-not $server) { throw "Can't read the Kubernetes version of context '$KubeContext'." }
    $minor = "$($server.major).$($server.minor -replace '\D', '')"
    $supported = Get-OmsIngressKubernetesVersions
    if ($minor -notin $supported) {
        throw "The cluster runs Kubernetes $($server.gitVersion); Envoy Gateway, which the Ingress step installs, supports $($supported -join ', '). Nothing was changed. Set the site up on a new cluster that runs one of them: the Cluster step creates it with the newest this sample was tested on, or with Cluster.KubernetesVersion (docs/azure-local-settings.md)."
    }
    $server.gitVersion
}

# The Kubernetes version an AKS Arc cluster gets, and why. A version given in the settings is used
# as is; it is how an existing cluster is upgraded. Otherwise an existing cluster keeps the version
# it runs, so re-running setup never upgrades it. A new one gets the newest generally available
# version, for Linux nodes, of the minor versions this sample was tested on (TestedVersions). Only
# when the instance offers none of those does it get the newest the instance offers of the minor
# versions the Ingress step supports (SupportedVersions), which Tested then reports as untested.
# Supported says whether the version is one of those; callers stop when it isn't. Throws when the
# instance offers no version.
function Resolve-OmsKubernetesVersion {
    param(
        [Parameter(Mandatory = $true)][string]$SubscriptionId,
        [Parameter(Mandatory = $true)][string]$ResourceGroup,
        [Parameter(Mandatory = $true)][string]$ClusterName,
        [Parameter(Mandatory = $true)][string]$CustomLocationId,
        [string]$KubernetesVersion,
        # Minor versions the sample was deployed and tested on, on Azure Local.
        [string[]]$TestedVersions = @('1.35', '1.33'),
        [string[]]$SupportedVersions = (Get-OmsIngressKubernetesVersions)
    )

    $offered = Invoke-OmsAzShow @('rest', '--method', 'get', '--url',
        "https://management.azure.com$CustomLocationId/providers/Microsoft.HybridContainerService/kubernetesVersions/default?api-version=2024-01-01",
        '--output', 'json') | ConvertFrom-Json
    $ready = @(foreach ($minor in @($offered.properties.values | Where-Object { -not $_.isPreview })) {
            foreach ($patch in $minor.patchVersions.PSObject.Properties) {
                if ($patch.Value.readiness | Where-Object { $_.osType -eq 'Linux' -and $_.ready }) { $patch.Name }
            }
        })

    $cluster = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroup/providers/Microsoft.Kubernetes/connectedClusters/$ClusterName"
    $current = Invoke-OmsAzShow @('resource', 'show', '--ids', "$cluster/providers/Microsoft.HybridContainerService/provisionedClusterInstances/default",
        '--api-version', '2024-01-01', '--query', 'properties.kubernetesVersion', '--output', 'tsv')
    $isTested = { param($version) (Get-OmsKubernetesMinor $version) -in $TestedVersions }
    $isSupported = { param($version) (Get-OmsKubernetesMinor $version) -in $SupportedVersions }

    if (-not [string]::IsNullOrWhiteSpace($KubernetesVersion)) {
        # The version a cluster already runs is always fine, even once the instance stops offering it.
        return [pscustomobject]@{ Version = $KubernetesVersion; Reason = 'from the settings'; Offered = $KubernetesVersion -in $ready -or $KubernetesVersion -eq $current; Tested = & $isTested $KubernetesVersion; Supported = & $isSupported $KubernetesVersion; Current = $current; Ready = $ready }
    }
    if ($current) {
        return [pscustomobject]@{ Version = $current; Reason = 'the version the cluster runs'; Offered = $true; Tested = & $isTested $current; Supported = & $isSupported $current; Current = $current; Ready = $ready }
    }

    if (-not $ready) { throw "The Azure Local instance offers no generally available Kubernetes version for Linux nodes ($CustomLocationId)." }
    $tested = @($ready | Where-Object { & $isTested $_ })
    if ($tested) {
        $newest = $tested | Sort-Object { [version]$_ } | Select-Object -Last 1
        return [pscustomobject]@{ Version = $newest; Reason = "the newest the instance offers of the versions this sample was tested on ($($TestedVersions -join ', '))"; Offered = $true; Tested = $true; Supported = & $isSupported $newest; Current = $current; Ready = $ready }
    }
    $candidates = @($ready | Where-Object { & $isSupported $_ })
    if (-not $candidates) { $candidates = $ready }
    $newest = $candidates | Sort-Object { [version]$_ } | Select-Object -Last 1
    [pscustomobject]@{ Version = $newest; Reason = "the newest the instance offers, because it offers none of the versions this sample was tested on ($($TestedVersions -join ', '))"; Offered = $true; Tested = $false; Supported = & $isSupported $newest; Current = $current; Ready = $ready }
}
