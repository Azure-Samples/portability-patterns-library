#Requires -Version 7.3
<#
.SYNOPSIS
    Checks that a site is ready for the Order Management sample on Azure Local, without changing anything.

.DESCRIPTION
    Run it before scripts/setup-platform.ps1 -Target AzureLocal, or after anything fails. It checks
    the assumptions listed under "Before you start" in the sample README:

      Tools        PowerShell 7, az, kubectl, helm, rad
      Azure        signed in, the subscription, resource providers, the Azure Local instance's
                   custom location and Arc resource bridge, the virtual switch; with ClusterAccess
                   'ClusterConnect', your place in the cluster's admin group
      Network      addresses for the control plane, node pool and load balancer fit together
      Directory    the domain controller resolves through the site DNS and answers on LDAPS; for
                   the ActiveDirectory step, this machine reaches it over PowerShell remoting, or
                   its Arc machine is connected (ActiveDirectory.ArcMachineName). With ClusterAccess
                   'ClusterConnect', this machine isn't on the site network, so DNS and LDAPS
                   aren't checked
      Cluster      if it already exists: reachable (through cluster connect with ClusterAccess
                   'ClusterConnect'), nodes ready, the connected registry's storage
                   class and ClusterIP, the AD Secrets Keycloak needs, a storage class for the
                   observability volumes

    Values come from the AzureLocal section of scripts/settings.json, the same values
    setup-platform.ps1 passes to the setup scripts. Each check prints PASS, WARN or FAIL; the script
    exits with 1 on any FAIL.


.EXAMPLE
    ./scripts/infra/azurelocal/preflight.ps1
#>
[CmdletBinding()]
param(
    # Empty: scripts/settings.json.
    [string]$SettingsPath,
    [string]$RadiusVersion = '0.60',
    # Setup steps that won't run, as for setup-platform.ps1 -Skip; their checks are left out.
    [string[]]$Skip = @()
)

$ErrorActionPreference = 'Stop'

$results = [System.Collections.Generic.List[object]]::new()
. (Join-Path $PSScriptRoot '../../lib/settings.ps1')
. (Join-Path $PSScriptRoot '../../lib/azure.ps1')
. (Join-Path $PSScriptRoot '../../lib/secrets.ps1')
. (Join-Path $PSScriptRoot '../../lib/cluster-connect.ps1')

$proxy = $null
$previousSubscription = $null
$clusterExists = $false

function Add-Result([string]$Area, [string]$Check, [ValidateSet('PASS', 'WARN', 'FAIL')][string]$Status, [string]$Detail = '') {
    $results.Add([pscustomobject]@{ Area = $Area; Check = $Check; Status = $Status; Detail = $Detail })
    $color = @{ PASS = 'Green'; WARN = 'Yellow'; FAIL = 'Red' }[$Status]
    Write-Host ("  {0,-4}  {1,-10} {2}{3}" -f $Status, $Area, $Check, $(if ($Detail) { " - $Detail" })) -ForegroundColor $color
}

function ConvertTo-UInt32([string]$Address) {
    $bytes = [Net.IPAddress]::Parse($Address).GetAddressBytes()
    [Array]::Reverse($bytes)
    [BitConverter]::ToUInt32($bytes, 0)
}

function Test-InSubnet([string]$Address, [string]$Prefix) {
    $network, $length = $Prefix.Split('/')
    $mask = if ([int]$length -eq 0) { [uint32]0 } else { [uint32]::MaxValue -shl (32 - [int]$length) }
    ((ConvertTo-UInt32 $Address) -band $mask) -eq ((ConvertTo-UInt32 $network) -band $mask)
}

function Test-InRange([string]$Address, [string]$First, [string]$Last) {
    $value = ConvertTo-UInt32 $Address
    $value -ge (ConvertTo-UInt32 $First) -and $value -le (ConvertTo-UInt32 $Last)
}

# Plain TCP connect, so it works on any OS (Test-NetConnection is Windows-only).
function Test-TcpPort([string]$HostName, [int]$Port, [int]$TimeoutMs = 3000) {
    $client = [Net.Sockets.TcpClient]::new()
    try { $client.ConnectAsync($HostName, $Port).Wait($TimeoutMs) -and $client.Connected }
    catch { $false }
    finally { $client.Dispose() }
}

# Runs a check that reads Azure and reports a failed read, which isn't the same as a missing resource.
function Invoke-AzureCheck([string]$Check, [scriptblock]$Read) {
    try { & $Read }
    catch { Add-Result Azure $Check FAIL $_.Exception.Message }
}

# --- Settings -----------------------------------------------------------------------------------
# The sections whose values the checks use, merged as setup-platform.ps1 merges 'Common' into each step.
$site = Read-OmsSettings 'AzureLocal' $SettingsPath
$s = @{}
foreach ($section in 'Common', 'Cluster', 'Registry', 'Keycloak', 'Ingress') {
    if ($site[$section]) { foreach ($key in $site[$section].Keys) { $s[$key] = $site[$section][$key] } }
}
$missingShared = @('SubscriptionId', 'ResourceGroup', 'ClusterName', 'KubeContext', 'RegistryName') |
    Where-Object { -not $s[$_] -or $s[$_] -like '<*' }
$accessError = $null
$access = try { Get-OmsClusterAccess $site } catch { $accessError = $_.Exception.Message; 'Direct' }
$clusterConnect = $access -eq 'ClusterConnect'
$arcMachine = if ($site['ActiveDirectory']) { $site['ActiveDirectory']['ArcMachineName'] }
$arcMachineGroup = if ($site['ActiveDirectory']) { $site['ActiveDirectory']['ArcMachineResourceGroup'] }

# --- Tools --------------------------------------------------------------------------------------
Write-Host "`nTools" -ForegroundColor Cyan
if ($PSVersionTable.PSVersion -ge [version]'7.3') { Add-Result Tools 'PowerShell 7.3+' PASS "$($PSVersionTable.PSVersion)" }
else { Add-Result Tools 'PowerShell 7.3+' FAIL "running $($PSVersionTable.PSVersion); install PowerShell 7.3 or later and use pwsh" }

foreach ($tool in 'az', 'kubectl', 'helm', 'rad') {
    if (Get-Command $tool -ErrorAction SilentlyContinue) { Add-Result Tools $tool PASS }
    else { Add-Result Tools $tool FAIL 'not on PATH' }
}
# The setup scripts wait for objects to appear with 'kubectl wait --for=create'.
if (Get-Command kubectl -ErrorAction SilentlyContinue) {
    $kubectlVersion = (kubectl version --client --output json | ConvertFrom-Json).clientVersion
    if ($LASTEXITCODE -eq 0 -and [int]$kubectlVersion.major -eq 1 -and [int]($kubectlVersion.minor -replace '\D') -ge 31) {
        Add-Result Tools 'kubectl 1.31+' PASS $kubectlVersion.gitVersion
    }
    else { Add-Result Tools 'kubectl 1.31+' FAIL "found '$($kubectlVersion.gitVersion)'; install kubectl 1.31 or later" }
}

if (Get-Command rad -ErrorAction SilentlyContinue) {
    # rad version also asks the cluster for its control plane, so it runs with a timeout.
    $job = Start-Job { rad version --output json 2>$null }
    $radVersion = if (Wait-Job $job -Timeout 60) { ((Receive-Job $job) -join "`n" | ConvertFrom-Json).cli.release }
    Remove-Job $job -Force
    if ($radVersion -like "$RadiusVersion*") { Add-Result Tools "rad $RadiusVersion" PASS $radVersion }
    else { Add-Result Tools "rad $RadiusVersion" WARN "found '$radVersion'; the mirrored Radius images are $RadiusVersion" }
}

if ($missingShared -or $accessError) {
    Write-Host "`nSettings" -ForegroundColor Cyan
    if ($missingShared) { Add-Result Settings 'Common' FAIL "set $($missingShared -join ', ') in the Common section of the AzureLocal settings" }
    if ($accessError) { Add-Result Settings 'ClusterAccess' FAIL $accessError }
}

# --- Azure --------------------------------------------------------------------------------------
$signedIn = $false
Write-Host "`nAzure" -ForegroundColor Cyan
if ((Get-Command az -ErrorAction SilentlyContinue) -and $s.SubscriptionId -and $s.SubscriptionId -notlike '<*') {
    Invoke-AzureCheck 'Subscription' {
        $account = Invoke-OmsAzShow @('account', 'show', '--subscription', $s.SubscriptionId, '--output', 'json') | ConvertFrom-Json
        if ($account) { $script:account = $account; $script:signedIn = $true; Add-Result Azure 'Subscription' PASS "$($account.name) as $($account.user.name)" }
        else { Add-Result Azure 'Subscription' FAIL "'$($s.SubscriptionId)' not found; run az login and check SubscriptionId" }
    }
}

if ($signedIn) {
    $sub = @('--subscription', $s.SubscriptionId)
    foreach ($provider in 'Microsoft.ExtendedLocation', 'Microsoft.HybridContainerService', 'Microsoft.AzureStackHCI',
        'Microsoft.Kubernetes', 'Microsoft.KubernetesConfiguration', 'Microsoft.KubernetesRuntime', 'Microsoft.ContainerRegistry') {
        Invoke-AzureCheck $provider {
            $state = Invoke-OmsAzShow (@('provider', 'show', '--namespace', $provider, '--query', 'registrationState', '--output', 'tsv') + $sub)
            if ($state -eq 'Registered') { Add-Result Azure $provider PASS }
            else { Add-Result Azure $provider WARN "$state; setup registers it, which needs Contributor on the subscription" }
        }
    }

    Invoke-AzureCheck 'Custom location' {
        $customLocation = Invoke-OmsAzShow (@('resource', 'show', '--resource-group', $s.AzureLocalResourceGroup, '--name', $s.CustomLocationName,
                '--resource-type', 'Microsoft.ExtendedLocation/customLocations', '--output', 'json') + $sub) | ConvertFrom-Json
        if (-not $customLocation) {
            Add-Result Azure 'Custom location' FAIL "'$($s.CustomLocationName)' not found in '$($s.AzureLocalResourceGroup)'"
        }
        elseif ($customLocation.properties.provisioningState -ne 'Succeeded') {
            Add-Result Azure 'Custom location' FAIL "$($customLocation.name) is $($customLocation.properties.provisioningState)"
        }
        else {
            Add-Result Azure 'Custom location' PASS $customLocation.name
            $bridge = Invoke-OmsAzShow (@('resource', 'show', '--ids', $customLocation.properties.hostResourceId, '--output', 'json') + $sub) | ConvertFrom-Json
            if ($bridge.properties.status -eq 'Running') { Add-Result Azure 'Arc resource bridge' PASS $bridge.name }
            else { Add-Result Azure 'Arc resource bridge' FAIL "'$($customLocation.properties.hostResourceId)' is '$($bridge.properties.status)'; the instance must be connected to deploy" }

            if ('Cluster' -notin $Skip -and -not $missingShared) {
                Invoke-AzureCheck 'Kubernetes version' {
                    $kubernetes = Resolve-OmsKubernetesVersion -SubscriptionId $s.SubscriptionId -ResourceGroup $s.ResourceGroup `
                        -ClusterName $s.ClusterName -CustomLocationId $customLocation.id -KubernetesVersion $s.KubernetesVersion
                    if (-not $kubernetes.Offered) { Add-Result Azure 'Kubernetes version' FAIL "the instance doesn't offer $($kubernetes.Version); it offers $($kubernetes.Ready -join ', '). Change KubernetesVersion in the Cluster settings, or leave it empty" }
                    elseif (-not $kubernetes.Supported) { Add-Result Azure 'Kubernetes version' FAIL "$($kubernetes.Version) ($($kubernetes.Reason)) isn't one Envoy Gateway, which the Ingress step installs, supports ($((Get-OmsIngressKubernetesVersions) -join ', ')); see docs/azure-local-settings.md" }
                    elseif ($kubernetes.Tested) { Add-Result Azure 'Kubernetes version' PASS "$($kubernetes.Version) ($($kubernetes.Reason))" }
                    else { Add-Result Azure 'Kubernetes version' WARN "$($kubernetes.Version) ($($kubernetes.Reason)); this sample wasn't tested on it" }
                }
            }
        }
    }

    if ($s.VmSwitchName -and $s.VmSwitchName -notlike '<*') {
        Add-Result Azure 'Virtual switch' PASS "$($s.VmSwitchName) (from settings; not verified)"
    }
    elseif ($s.SwitchSourceLogicalNetworkName) {
        Invoke-AzureCheck 'Virtual switch' {
            $lnet = Invoke-OmsAzShow (@('resource', 'show', '--resource-group', $s.AzureLocalResourceGroup, '--name', $s.SwitchSourceLogicalNetworkName,
                    '--resource-type', 'Microsoft.AzureStackHCI/logicalNetworks', '--output', 'json') + $sub) | ConvertFrom-Json
            if ($lnet.properties.vmSwitchName) { Add-Result Azure 'Virtual switch' PASS "$($lnet.properties.vmSwitchName), from $($lnet.name)" }
            else { Add-Result Azure 'Virtual switch' FAIL "logical network '$($s.SwitchSourceLogicalNetworkName)' not found in '$($s.AzureLocalResourceGroup)', or it has no switch" }
        }
    }
    else { Add-Result Azure 'Virtual switch' FAIL 'set VmSwitchName, or SwitchSourceLogicalNetworkName to an existing logical network, in the Cluster settings' }

    Invoke-AzureCheck 'Registry' {
        # Listed rather than shown: 'az acr show' exits 1, not 3, for a registry that doesn't exist.
        $registry = Invoke-OmsAzShow (@('acr', 'list', '--query', "[?name=='$($s.RegistryName)'] | [0]", '--output', 'json') + $sub) | ConvertFrom-Json
        if ($registry -and $registry.sku.name -ne 'Premium') { Add-Result Azure 'Registry' FAIL "$($s.RegistryName) is $($registry.sku.name); a connected registry needs Premium" }
        elseif ($registry) { Add-Result Azure 'Registry' PASS "$($s.RegistryName) (exists, Premium)" }
        else {
            $available = Invoke-OmsAzShow (@('acr', 'check-name', '--name', $s.RegistryName, '--query', 'nameAvailable', '--output', 'tsv') + $sub)
            if ($available -eq 'true') { Add-Result Azure 'Registry' PASS "$($s.RegistryName) (available, setup creates it)" }
            else { Add-Result Azure 'Registry' FAIL "'$($s.RegistryName)' is taken; pick another RegistryName" }
        }
    }

    # The KeyVault step grants the extension's identity, and you, access to the vault's secrets,
    # which takes the right to create role assignments; Contributor doesn't have it. Roles held
    # through a group count; a PIM-eligible role counts only once activated.
    if ('KeyVault' -notin $Skip) {
        Invoke-AzureCheck 'Can create role assignments' {
            $assignee = if ($account.user.type -eq 'servicePrincipal') { $account.user.name } else { Invoke-OmsAzShow @('ad', 'signed-in-user', 'show', '--query', 'id', '--output', 'tsv') }
            $subscriptionScope = "/subscriptions/$($account.id)"
            $scopes = @('/', $subscriptionScope, "$subscriptionScope/resourceGroups/$($s.ResourceGroup)")
            $assignments = Invoke-OmsAzShow (@('role', 'assignment', 'list', '--assignee', $assignee, '--all', '--include-inherited', '--include-groups', '--output', 'json') + $sub)
            $canAssign = @($assignments | ConvertFrom-Json |
                    Where-Object { $_.roleDefinitionName -in 'Owner', 'User Access Administrator', 'Role Based Access Control Administrator' -and
                        ($_.scope -in $scopes -or $_.scope -like '/providers/Microsoft.Management/managementGroups/*') }) | Select-Object -First 1
            if ($canAssign) { Add-Result Azure 'Can create role assignments' PASS "$($canAssign.roleDefinitionName) on $($canAssign.scope)" }
            else { Add-Result Azure 'Can create role assignments' FAIL "needs Owner, User Access Administrator or Role Based Access Control Administrator on the subscription or resource group '$($s.ResourceGroup)', for the KeyVault step (or skip it: -Skip KeyVault)" }
        }
    }

    # Cluster connect signs in as you with Entra ID, so you must be in the cluster's admin group.
    if ($clusterConnect -and -not $missingShared) {
        $adminGroup = $s.AdminGroupObjectId
        if ($account.user.type -ne 'user') {
            Add-Result Azure 'Admin group' WARN "signed in as a service principal: put it in the cluster's admin group yourself"
        }
        elseif ($adminGroup -and $adminGroup -notlike '<*') {
            Invoke-AzureCheck 'Admin group' {
                $token = Invoke-OmsAzShow @('account', 'get-access-token', '--tenant', $account.tenantId, '--resource-type', 'ms-graph', '--query', 'accessToken', '--output', 'tsv')
                $member = (Invoke-RestMethod -Method Post -Uri 'https://graph.microsoft.com/v1.0/me/checkMemberGroups' `
                        -Headers @{ Authorization = "Bearer $token" } -ContentType 'application/json' `
                        -Body (@{ groupIds = @($adminGroup) } | ConvertTo-Json -Compress)).value
                if ($member -contains $adminGroup) { Add-Result Azure 'Admin group' PASS "you're in $adminGroup, which cluster connect needs" }
                else { Add-Result Azure 'Admin group' FAIL "you aren't in group $adminGroup (Cluster.AdminGroupObjectId), and cluster connect signs in as you; ask the group's owner to add you" }
            }
        }
        else {
            $groupName = if ($s.AdminGroupName) { $s.AdminGroupName } else { 'azurelocal-aks-admins' }
            Add-Result Azure 'Admin group' PASS "setup adds you to '$groupName', which cluster connect needs"
        }

        # The directory and cluster checks below open cluster connect to it if it exists.
        Invoke-AzureCheck 'Cluster' {
            $script:clusterExists = [bool](Invoke-OmsAzShow (@('resource', 'show', '--resource-group', $s.ResourceGroup, '--name', $s.ClusterName,
                        '--resource-type', 'Microsoft.Kubernetes/connectedClusters', '--query', 'id', '--output', 'tsv') + $sub))
        }
    }
}
# --- Network ------------------------------------------------------------------------------------
# The cluster's addresses come from the site's network plan.
Write-Host "`nNetwork" -ForegroundColor Cyan
$plan = 'AddressPrefix', 'Gateway', 'DnsServers', 'IpPoolStart', 'IpPoolEnd', 'ControlPlaneIp', 'LoadBalancerAddresses'
$missing = @($plan | Where-Object { $value = @($s[$_]) -join ','; -not $value -or $value -like '<*' })
if ($missing) {
    Add-Result Network 'Network plan' FAIL "set $($missing -join ', ') in the Cluster settings, from your site's network plan"
}
else {
    try {
        $prefix = $s.AddressPrefix
        $lbFirst, $lbLast = $s.LoadBalancerAddresses.Split('-')

        foreach ($pair in @(@('Gateway', $s.Gateway), @('Node pool start', $s.IpPoolStart), @('Node pool end', $s.IpPoolEnd),
                @('Control plane', $s.ControlPlaneIp), @('Load balancer range', $lbFirst), @('Load balancer range', $lbLast))) {
            if (Test-InSubnet $pair[1] $prefix) { continue }
            Add-Result Network "$($pair[0]) in $prefix" FAIL "$($pair[1]) is outside the subnet"
        }

        if (Test-InRange $s.ControlPlaneIp $s.IpPoolStart $s.IpPoolEnd) { Add-Result Network 'Control plane outside node pool' FAIL "$($s.ControlPlaneIp) is inside $($s.IpPoolStart)-$($s.IpPoolEnd)" }
        else { Add-Result Network 'Control plane outside node pool' PASS $s.ControlPlaneIp }

        if ((Test-InRange $lbFirst $s.IpPoolStart $s.IpPoolEnd) -or (Test-InRange $lbLast $s.IpPoolStart $s.IpPoolEnd) -or
            (Test-InRange $s.IpPoolStart $lbFirst $lbLast)) { Add-Result Network 'Load balancer outside node pool' FAIL "$($s.LoadBalancerAddresses) overlaps the node pool" }
        else { Add-Result Network 'Load balancer outside node pool' PASS $s.LoadBalancerAddresses }

        if (-not $s.IngressIp) { Add-Result Network 'Ingress address' PASS "the first free address of $($s.LoadBalancerAddresses)" }
        elseif (Test-InRange $s.IngressIp $lbFirst $lbLast) { Add-Result Network 'Ingress address in load balancer range' PASS $s.IngressIp }
        else { Add-Result Network 'Ingress address in load balancer range' FAIL "$($s.IngressIp) is outside $($s.LoadBalancerAddresses)" }

        # The ingress and Keycloak each take an address from the range.
        $lbSize = (ConvertTo-UInt32 $lbLast) - (ConvertTo-UInt32 $lbFirst) + 1
        if ($lbSize -ge 2) { Add-Result Network 'Load balancer addresses' PASS "$lbSize (the ingress and Keycloak take one each)" }
        else { Add-Result Network 'Load balancer addresses' FAIL "$($s.LoadBalancerAddresses) has $lbSize; the ingress and Keycloak need one each" }
        if ($s.KeycloakIp) {
            if (-not (Test-InRange $s.KeycloakIp $lbFirst $lbLast)) { Add-Result Network 'Keycloak address in load balancer range' FAIL "$($s.KeycloakIp) is outside $($s.LoadBalancerAddresses)" }
            elseif ($s.KeycloakIp -eq $s.IngressIp) { Add-Result Network 'Keycloak address' FAIL "$($s.KeycloakIp) is also the ingress address" }
            else { Add-Result Network 'Keycloak address in load balancer range' PASS $s.KeycloakIp }
        }
    }
    catch {
        Add-Result Network 'Addresses' FAIL "can't parse the address settings: $($_.Exception.Message)"
    }
}

# The registry's certificate is issued for this address when the Registry step installs it.
if (-not $s.ServiceClusterIp -or $s.ServiceClusterIp -like '<*') {
    Add-Result Network 'Registry ClusterIP' FAIL "set ServiceClusterIp in the Registry settings: an unused address in the cluster's service range"
}
else { Add-Result Network 'Registry ClusterIP' PASS $s.ServiceClusterIp }

# --- Cluster connect ----------------------------------------------------------------------------
# With ClusterAccess 'ClusterConnect', the directory and cluster checks read the cluster through it.
# The finally closes it, and gives az back its subscription, however the script ends.
try {
    if ($clusterConnect -and $clusterExists) {
        Write-Host "`nCluster connect" -ForegroundColor Cyan
        try {
            $previousSubscription = Select-OmsSubscription $site
            $proxy = Start-OmsClusterAccess $site
            Add-Result Cluster 'Cluster connect' PASS 'the API server answers through the tunnel over Azure Arc, with the admin credentials'
        }
        catch { Add-Result Cluster 'Cluster connect' FAIL $_.Exception.Message }
    }

    # --- Directory ------------------------------------------------------------------------------
    $dns = @($s.DnsServers)[0]
    # setup-platform.ps1 skips the ActiveDirectory step when the cluster already holds what it writes,
    # so the checks for reaching the controller from this machine are left out then too. A cluster that
    # doesn't exist yet or can't be read counts as not prepared, so they run.
    $directoryPrepared = $false
    # With cluster connect, the cluster is read only through it; an old context of the same
    # name may point at the site network.
    $canReadCluster = -not $clusterConnect -or $proxy
    if ('ActiveDirectory' -notin $Skip -and $s.KubeContext -and $canReadCluster -and (Get-Command kubectl -ErrorAction SilentlyContinue)) {
        $knownContexts = @(kubectl config get-contexts --output name 2>$null)
        if ($s.KubeContext -in $knownContexts) {
            $directoryPrepared = try {
                Test-OmsDirectoryPrepared -KubeContext $s.KubeContext -WithoutCertificate:([bool]$site['ActiveDirectory'].SkipCertificateAuthority)
            }
            catch { $false }
        }
    }
    if (-not $s.AdServer -or $s.AdServer -like '<*') {
        Write-Host "`nDirectory" -ForegroundColor Cyan
        Add-Result Directory 'Domain controller' FAIL 'set AdServer in the Keycloak settings to the DC FQDN'
    }
    else {
        Write-Host "`nDirectory" -ForegroundColor Cyan
        $resolved = $null
        if ($clusterConnect) {
            Add-Result Directory 'Site network' WARN "not checked from here (ClusterAccess 'ClusterConnect'); the cluster nodes must resolve $($s.AdServer) through the DNS servers of their logical network and reach it on LDAPS (636)"
        }
        else {
            # Through the DNS server the cluster nodes use when the settings name it, else this machine's.
            $through = if ($dns) { $dns } else { "this machine's DNS" }
            if (Get-Command Resolve-DnsName -ErrorAction SilentlyContinue) {
                $server = if ($dns) { @{ Server = $dns } } else { @{} }
                $resolved = Resolve-DnsName -Name $s.AdServer @server -Type A -DnsOnly -QuickTimeout -ErrorAction SilentlyContinue |
                    Where-Object IPAddress | Select-Object -First 1
            }
            if ($resolved) { Add-Result Directory "Resolves through $through" PASS "$($s.AdServer) -> $($resolved.IPAddress)" }
            else { Add-Result Directory "Resolves through $through" WARN "$($s.AdServer) didn't resolve from here; the cluster nodes must resolve it through the DNS servers of their logical network" }

            # The address the site's DNS returned, which is what the cluster nodes will use; this machine's
            # own resolver may not know the site's domain.
            $ldapsTarget = if ($resolved) { $resolved.IPAddress } else { $s.AdServer }
            $ldaps = Test-TcpPort $ldapsTarget 636
            if ($ldaps) { Add-Result Directory 'LDAPS (636)' PASS }
            else { Add-Result Directory 'LDAPS (636)' WARN "no answer from this machine; Keycloak in the cluster needs it" }
        }

        # The ActiveDirectory step runs ad-setup.ps1 on this machine, which reaches the controller by
        # name over PowerShell remoting (WinRM), so through this machine's own resolver, or through its
        # Arc machine with ArcMachineName.
        if ($directoryPrepared) {
            Add-Result Directory 'Prepared' PASS 'the cluster holds Secrets identity/oms-ad-bind and identity/oms-ad-ca, so setup skips the ActiveDirectory step'
        }
        elseif ('ActiveDirectory' -notin $Skip -and $arcMachine) {
            if (-not $arcMachineGroup) {
                Add-Result Directory 'Arc machine' FAIL "set ArcMachineResourceGroup in the ActiveDirectory settings, the resource group of '$arcMachine'"
            }
            elseif ($signedIn) {
                try {
                    $machine = Invoke-OmsAzShow (@('resource', 'show', '--resource-group', $arcMachineGroup, '--name', $arcMachine,
                            '--resource-type', 'Microsoft.HybridCompute/machines', '--output', 'json') + $sub) | ConvertFrom-Json
                    if (-not $machine) { Add-Result Directory 'Arc machine' FAIL "'$arcMachine' not found in '$arcMachineGroup'" }
                    elseif ($machine.properties.osType -ne 'windows') { Add-Result Directory 'Arc machine' FAIL "'$arcMachine' runs $($machine.properties.osType), not Windows" }
                    elseif ($machine.properties.status -ne 'Connected') { Add-Result Directory 'Arc machine' FAIL "'$arcMachine' is $($machine.properties.status); the ActiveDirectory step runs its commands through it" }
                    else { Add-Result Directory 'Arc machine' PASS "$arcMachine is connected; the ActiveDirectory step runs its commands there through Azure Arc" }
                }
                catch { Add-Result Directory 'Arc machine' FAIL $_.Exception.Message }
            }
        }
        elseif ('ActiveDirectory' -notin $Skip) {
            # With cluster connect, this machine may have no path to the site network at all.
            $orArc = if ($clusterConnect) { " If this machine can't reach the site network, set ArcMachineName and ArcMachineResourceGroup in the ActiveDirectory settings to the controller's Arc machine instead." }
            $domain = if ($s.AdDomain -and $s.AdDomain -notlike '<*') { $s.AdDomain } else { ($s.AdServer -split '\.', 2)[1] }
            $local = try { [Net.Dns]::GetHostAddresses($s.AdServer) | Where-Object AddressFamily -eq 'InterNetwork' | Select-Object -First 1 } catch { $null }
            if (-not $local) {
                $fix = if ($resolved -and $dns -and $domain) {
                    "This machine doesn't use the site's DNS ($dns resolves it). Point this machine's DNS at $dns, or, in an elevated PowerShell, send only the site's domain there: Add-DnsClientNrptRule -Namespace '.$domain' -NameServers $dns"
                }
                else { "Use a management machine that resolves the site's domain" }
                Add-Result Directory 'PowerShell remoting (5985)' FAIL "this machine doesn't resolve $($s.AdServer), which the ActiveDirectory step connects to. $fix. Or prepare the directory yourself and -Skip ActiveDirectory$(if ($orArc) { ".$orArc" })"
            }
            elseif (Test-TcpPort $local.IPAddressToString 5985) {
                Add-Result Directory 'PowerShell remoting (5985)' PASS "$($s.AdServer) -> $($local.IPAddressToString)"

                # Outside the site's domain, ad-setup.ps1 signs in with Kerberos, so this machine must
                # find a KDC of the domain through DNS and reach it. Windows tries them in priority order.
                $computer = if ($IsWindows) { Get-CimInstance -ClassName Win32_ComputerSystem }
                if (-not ($computer -and $computer.PartOfDomain -and $computer.Domain -eq $domain)) {
                    $kdcs = @()
                    if (Get-Command Resolve-DnsName -ErrorAction SilentlyContinue) {
                        $kdcs = @(Resolve-DnsName -Name "_kerberos._tcp.$domain" -Type SRV -DnsOnly -QuickTimeout -ErrorAction SilentlyContinue |
                                Where-Object NameTarget | Sort-Object Priority, @{ Expression = 'Weight'; Descending = $true } |
                                Select-Object -ExpandProperty NameTarget -Unique)
                    }
                    $kdc = $kdcs | Where-Object { Test-TcpPort $_ 88 } | Select-Object -First 1
                    if (-not $kdcs) {
                        Add-Result Directory 'Kerberos (88)' FAIL "this machine isn't in '$domain', so the ActiveDirectory step signs in with Kerberos, but it can't find the domain's KDC (_kerberos._tcp.$domain); use the site's DNS"
                    }
                    elseif ($kdc) { Add-Result Directory 'Kerberos (88)' PASS "this machine isn't in '$domain'; the ActiveDirectory step signs in with Kerberos through $kdc" }
                    else { Add-Result Directory 'Kerberos (88)' FAIL "no answer on port 88 from any of the domain's KDCs ($($kdcs -join ', ')), which the ActiveDirectory step signs in through from outside the domain" }
                }
            }
            else { Add-Result Directory 'PowerShell remoting (5985)' FAIL "no answer from $($s.AdServer) ($($local.IPAddressToString)); the ActiveDirectory step connects to it over PowerShell remoting$(if ($orArc) { ".$orArc" })" }
        }
    }

    # Keycloak takes the directory's CA from this file the first time, so a wrong path only shows there.
    if ('ActiveDirectory' -notin $Skip) {
        Add-Result Directory 'Directory CA certificate' PASS 'the ActiveDirectory step hands it to the cluster'
    }
    elseif ($s.AdCaCertificatePath -and $s.AdCaCertificatePath -notlike '<*') {
        if ((Test-Path $s.AdCaCertificatePath) -and ((Get-Content $s.AdCaCertificatePath -Raw) -match '-----BEGIN CERTIFICATE-----')) {
            Add-Result Directory 'Directory CA certificate' PASS $s.AdCaCertificatePath
        }
        else { Add-Result Directory 'Directory CA certificate' FAIL "'$($s.AdCaCertificatePath)' is not a PEM certificate file" }
    }
    else { Add-Result Directory 'Directory CA certificate' WARN 'set AdCaCertificatePath in the Keycloak settings, unless Secret identity/oms-ad-ca already exists' }

    # --- Cluster --------------------------------------------------------------------------------
    # Reads the cluster with kubectl; a failed read throws rather than passing for an empty answer.
    function Invoke-Kubectl {
        $output = kubectl --context $s.KubeContext @args
        if ($LASTEXITCODE -ne 0) { throw "kubectl $($args -join ' ') failed." }
        $output
    }

    Write-Host "`nCluster" -ForegroundColor Cyan
    $contexts = @(kubectl config get-contexts --output name)
    if ($LASTEXITCODE -ne 0) {
        Add-Result Cluster 'Kube context' FAIL "kubectl can't read its kubeconfig"
    }
    elseif (-not $s.KubeContext) {
        Add-Result Cluster 'Kube context' FAIL 'set KubeContext in the Common settings'
    }
    elseif ($clusterConnect -and -not $proxy) {
        if ($clusterExists) { Add-Result Cluster 'Cluster' WARN 'not checked: cluster connect failed (see above)' }
        else { Add-Result Cluster 'Cluster' PASS "'$($s.ClusterName)' not created yet; setup creates the cluster" }
    }
    elseif ($s.KubeContext -notin $contexts) {
        Add-Result Cluster 'Kube context' PASS "'$($s.KubeContext)' not created yet; setup creates the cluster"
    }
    else {
        $nodes = kubectl --context $s.KubeContext get nodes --request-timeout=20s --output json | ConvertFrom-Json
        if ($LASTEXITCODE -ne 0 -or -not $nodes) {
            Add-Result Cluster 'API server' FAIL "context '$($s.KubeContext)' doesn't answer"
        }
        else {
            try {
                $notReady = @($nodes.items | Where-Object { ($_.status.conditions | Where-Object type -eq 'Ready').status -ne 'True' })
                if ($notReady) { Add-Result Cluster 'Nodes ready' FAIL "$($notReady.Count) of $($nodes.items.Count) not ready" }
                else { Add-Result Cluster 'Nodes ready' PASS "$($nodes.items.Count) nodes" }

                # The RabbitMQ nodes and the PostgreSQL instances spread one per worker, so losing a worker
                # loses one replica, not the service.
                $workers = @($nodes.items | Where-Object { -not $_.metadata.labels.'node-role.kubernetes.io/control-plane' })
                if ($workers.Count -ge 3) { Add-Result Cluster 'Workers' PASS "$($workers.Count)" }
                else { Add-Result Cluster 'Workers' WARN "$($workers.Count); with fewer than 3, replicas share a worker and losing it takes the queue or a database down" }

                # The cluster as it runs now: the Ingress step stops on a version Envoy Gateway doesn't
                # support, and the Cluster step doesn't change the version of a cluster that exists.
                if ('Ingress' -notin $Skip) {
                    $server = (Invoke-Kubectl version --output json | Out-String | ConvertFrom-Json).serverVersion
                    $serverMinor = "$($server.major).$($server.minor -replace '\D', '')"
                    $supported = Get-OmsIngressKubernetesVersions
                    if ($serverMinor -in $supported) { Add-Result Cluster 'Kubernetes version for the Ingress step' PASS $server.gitVersion }
                    else { Add-Result Cluster 'Kubernetes version for the Ingress step' FAIL "$($server.gitVersion); Envoy Gateway supports $($supported -join ', '). Set the site up on a new cluster that runs one of them (docs/azure-local-settings.md)" }
                }

                # The connected registry is installed from Azure, which can't check these; a wrong value
                # only fails once the extension is half installed.
                if (-not $s.StorageClassName) {
                    Add-Result Cluster 'Registry storage class' WARN 'not checked: set StorageClassName in the Registry settings'
                }
                elseif (Invoke-Kubectl get storageclass $s.StorageClassName --ignore-not-found --output name) {
                    Add-Result Cluster 'Registry storage class' PASS $s.StorageClassName
                }
                else { Add-Result Cluster 'Registry storage class' FAIL "'$($s.StorageClassName)' not found; set StorageClassName in the Registry settings (kubectl get storageclass)" }

                # The address the Registry settings give the connected registry: in the service range, and
                # free or already the registry's.
                if ($s.ServiceClusterIp -and $s.ServiceClusterIp -notlike '<*') {
                    $registryIp = $s.ServiceClusterIp
                    $kubernetesServiceIp = Invoke-Kubectl get service kubernetes --namespace default --output 'jsonpath={.spec.clusterIP}'
                    $taken = (Invoke-Kubectl get services --all-namespaces --output json | ConvertFrom-Json).items |
                        Where-Object { $_.spec.clusterIP -eq $registryIp } | Select-Object -First 1
                    if (-not $registryIp.StartsWith((($kubernetesServiceIp -split '\.')[0..1] -join '.') + '.')) {
                        Add-Result Cluster 'Registry ClusterIP' FAIL "$registryIp doesn't look like it is in the service range (the 'kubernetes' service is '$kubernetesServiceIp')"
                    }
                    elseif ($taken -and $taken.metadata.namespace -ne 'connected-registry') {
                        Add-Result Cluster 'Registry ClusterIP' FAIL "$registryIp is taken by $($taken.metadata.namespace)/$($taken.metadata.name)"
                    }
                    else { Add-Result Cluster 'Registry ClusterIP' PASS $registryIp }
                }

                foreach ($secret in 'oms-ad-bind', 'oms-ad-ca') {
                    if (Invoke-Kubectl --namespace identity get secret $secret --ignore-not-found --output name) {
                        Add-Result Cluster "Secret identity/$secret" PASS
                    }
                    else {
                        $how = if ('ActiveDirectory' -notin $Skip) { 'the ActiveDirectory step creates it' }
                        elseif ($secret -eq 'oms-ad-bind') { "the Keycloak step asks for the bind account's password" }
                        else { 'the Keycloak step reads AdCaCertificatePath' }
                        Add-Result Cluster "Secret identity/$secret" PASS "not there yet; $how"
                    }
                }

                # The Observability step's volumes use the class in its settings, else the cluster's default.
                $observabilityClass = if ($site['Observability']) { $site['Observability']['StorageClassName'] }
                if ($observabilityClass) {
                    if (Invoke-Kubectl get storageclass $observabilityClass --ignore-not-found --output name) {
                        Add-Result Cluster 'Observability storage class' PASS $observabilityClass
                    }
                    else { Add-Result Cluster 'Observability storage class' FAIL "'$observabilityClass' not found; fix StorageClassName in the Observability settings (kubectl get storageclass)" }
                }
                else {
                    $defaultClass = (Invoke-Kubectl get storageclass --output json | ConvertFrom-Json).items |
                        Where-Object { $_.metadata.annotations.'storageclass.kubernetes.io/is-default-class' -eq 'true' } | Select-Object -First 1
                    if ($defaultClass) { Add-Result Cluster 'Observability storage class' PASS "$($defaultClass.metadata.name) (the cluster's default)" }
                    else { Add-Result Cluster 'Observability storage class' FAIL 'the cluster has no default storage class; set StorageClassName in the Observability settings' }
                }
            }
            catch {
                Add-Result Cluster 'Reading the cluster' FAIL $_.Exception.Message
            }
        }
    }
}
finally {
    Stop-OmsClusterConnect $proxy
    Restore-OmsSubscription $previousSubscription
}
# --- Summary ------------------------------------------------------------------------------------
$failed = @($results | Where-Object Status -eq 'FAIL').Count
$warned = @($results | Where-Object Status -eq 'WARN').Count
Write-Host ''
if ($failed) {
    Write-Host "$failed check(s) failed, $warned warning(s). Fix the failures before running setup." -ForegroundColor Red
    exit 1
}
Write-Host "Ready: $($results.Count) checks, $warned warning(s)." -ForegroundColor Green
exit 0
