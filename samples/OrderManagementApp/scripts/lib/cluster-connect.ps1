# Shared by setup-platform.ps1, deploy.ps1 and preflight.ps1: how this machine reaches the Azure
# Local cluster's API server, from the 'Common' ClusterAccess setting.
#
#   Direct          The default. kubectl, helm and rad reach the API server on the site network with
#                   the admin credentials provision-infra.ps1 writes, which keep working offline.
#   ClusterConnect  For a management machine with no network path to the site. They reach it through
#                   Azure Arc cluster connect instead: 'az connectedk8s proxy' runs in the background
#                   for the length of the run, signed in as you with Entra ID, so you must be in the
#                   cluster's admin group (Cluster.AdminGroupObjectId, or the group provision-infra.ps1
#                   creates). It needs Azure: with the site disconnected, manage the cluster from the
#                   site network with its admin credentials.

# The target's ClusterAccess, 'Direct' unless set.
function Get-OmsClusterAccess([hashtable]$Settings) {
    $access = if ($Settings.ContainsKey('Common')) { $Settings['Common']['ClusterAccess'] }
    if (-not $access) { return 'Direct' }
    if ($access -notin 'Direct', 'ClusterConnect') {
        throw "ClusterAccess in the Common settings is '$access'; use 'Direct' or 'ClusterConnect'."
    }
    $access
}

function Test-OmsLocalPortFree([int]$Port) {
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, $Port)
    try { $listener.Start(); $true }
    catch { $false }
    finally { $listener.Stop() }
}

# The proxy serves the API server on the port it's given and uses the one below it, or 47010, itself.
function Get-OmsClusterConnectPort {
    for ($port = 47011; $port -lt 47211; $port += 2) {
        if ((Test-OmsLocalPortFree $port) -and (Test-OmsLocalPortFree ($port - 1))) { return $port }
    }
    throw 'No free pair of local ports between 47010 and 47210 for the cluster connect proxy.'
}

# Puts back the kubeconfig Start-OmsClusterConnect copied. An empty copy means there was none. The
# contents are written back through the path, so a ~/.kube/config that is a link keeps pointing at
# the same file.
function Restore-OmsKubeconfig([string]$Kubeconfig, [string]$Backup) {
    if (-not (Test-Path $Backup)) { return }
    if ((Get-Item $Backup).Length -eq 0) { Remove-Item $Kubeconfig -Force -ErrorAction SilentlyContinue }
    else { [IO.File]::WriteAllBytes($Kubeconfig, [IO.File]::ReadAllBytes($Backup)) }
    Remove-Item $Backup -Force
}

# Starts the proxy and returns a handle for Stop-OmsClusterConnect. The Radius CLI this sample uses
# (0.60) reads only ~/.kube/config, not KUBECONFIG, so the proxy writes its context there, as
# <KubeContext>, and every '--context <KubeContext>' in the scripts goes through it. The file is
# copied first and put back when the proxy stops; a copy that an interrupted run left is put back
# before anything else. Run one at a time.
function Start-OmsClusterConnect {
    param(
        [Parameter(Mandatory = $true)][string]$ClusterName,
        [Parameter(Mandatory = $true)][string]$ResourceGroup,
        [Parameter(Mandatory = $true)][string]$KubeContext,
        [string]$SubscriptionId,
        # The first run also downloads the proxy binary.
        [int]$TimeoutSeconds = 300
    )

    if (-not (az extension list --query "[?name=='connectedk8s'].version" --output tsv)) {
        Write-Host "==> Installing the 'connectedk8s' az CLI extension" -ForegroundColor Cyan
        az extension add --name connectedk8s --only-show-errors
        if ($LASTEXITCODE -ne 0) { throw "Installing the 'connectedk8s' az CLI extension failed." }
    }

    # Cluster connect goes through the cluster's Arc agents, so an Offline cluster can't answer.
    $subscriptionArguments = if ($SubscriptionId) { @('--subscription', $SubscriptionId) } else { @() }
    $connectivity = az resource show --resource-group $ResourceGroup --name $ClusterName `
        --resource-type Microsoft.Kubernetes/connectedClusters --query properties.connectivityStatus --output tsv @subscriptionArguments
    if ($LASTEXITCODE -ne 0) { throw "Reading connected cluster '$ClusterName' in '$ResourceGroup' failed." }
    if ($connectivity -in 'Offline', 'Expired') {
        throw "Connected cluster '$ClusterName' is $connectivity in Azure, so cluster connect can't reach it. Connect the site to Azure, or manage the cluster from the site network."
    }

    $port = Get-OmsClusterConnectPort
    $kubeconfig = Join-Path $HOME '.kube/config'
    $backup = "$kubeconfig.oms-cluster-connect"
    Restore-OmsKubeconfig $kubeconfig $backup
    New-Item -ItemType Directory -Force -Path (Split-Path $kubeconfig) | Out-Null
    if (Test-Path $kubeconfig) { Copy-Item $kubeconfig $backup } else { New-Item -ItemType File -Path $backup | Out-Null }
    # It holds the admin credentials of any cluster in the file: owner-only.
    if ($IsLinux -or $IsMacOS) { [IO.File]::SetUnixFileMode($backup, 'UserRead, UserWrite') }

    $directory = Join-Path ([IO.Path]::GetTempPath()) "oms-cluster-connect-$([guid]::NewGuid().ToString('N'))"
    New-Item -ItemType Directory -Path $directory | Out-Null
    $noInput = Join-Path $directory 'stdin'
    New-Item -ItemType File -Path $noInput | Out-Null
    $handle = [pscustomobject]@{
        Process            = $null
        Directory          = $directory
        Kubeconfig         = $kubeconfig
        Backup             = $backup
        KubeconfigVariable = $env:KUBECONFIG
    }
    # kubectl and Helm read KUBECONFIG instead when it's set, so ~/.kube/config goes first in it.
    if ($env:KUBECONFIG) { $env:KUBECONFIG = $kubeconfig + [IO.Path]::PathSeparator + $env:KUBECONFIG }

    $arguments = @('connectedk8s', 'proxy', '--name', $ClusterName, '--resource-group', $ResourceGroup,
        '--kube-context', $KubeContext, '--file', "`"$kubeconfig`"", '--port', $port, '--only-show-errors') + $subscriptionArguments

    Write-Host "==> Opening Azure Arc cluster connect to '$ClusterName' as context '$KubeContext' (port $port)" -ForegroundColor Cyan
    # A finally rather than a catch, so stopping the script (Ctrl+C) cleans up too.
    $started = $false
    try {
        # stdin from an empty file, so az never waits for input.
        $handle.Process = Start-Process -FilePath az -ArgumentList $arguments -NoNewWindow -PassThru `
            -RedirectStandardInput $noInput -RedirectStandardOutput (Join-Path $directory 'proxy.log') `
            -RedirectStandardError (Join-Path $directory 'proxy-error.log')

        $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
        while ($true) {
            if ($handle.Process.HasExited) {
                $why = (Get-Content (Join-Path $directory 'proxy-error.log') -Raw -ErrorAction SilentlyContinue) -replace '\s+$', ''
                throw "az connectedk8s proxy stopped: $why"
            }
            # Once the proxy has written the context, its server is the proxy's port; until then a
            # context of the same name may point at the site network.
            $server = kubectl config view --kubeconfig $kubeconfig --output "jsonpath={.clusters[?(@.name=='$KubeContext')].cluster.server}" 2>$null
            if ("$server".StartsWith("https://127.0.0.1:$port")) {
                kubectl get --raw /readyz --context $KubeContext --request-timeout=15s 2>$null | Out-Null
                if ($LASTEXITCODE -eq 0) { break }
            }
            if ((Get-Date) -gt $deadline) {
                $log = @(Get-Content (Join-Path $directory 'proxy-error.log') -Tail 5 -ErrorAction SilentlyContinue) -join ' '
                throw "The cluster's API server didn't answer through cluster connect within $TimeoutSeconds seconds. Is the cluster connected to Azure? $log".Trim()
            }
            Start-Sleep -Seconds 3
        }

        # Every setup step needs cluster-admin, so a missing role fails here rather than halfway.
        $admin = kubectl auth can-i '*' '*' --all-namespaces --context $KubeContext 2>$null
        if ($admin -ne 'yes') {
            $who = az account show --query user.name --output tsv
            throw "Cluster connect signs in as '$who', who isn't a cluster administrator of '$ClusterName'. Add yourself to the cluster's admin group (Cluster.AdminGroupObjectId in the settings)."
        }
        $started = $true
    }
    finally {
        if (-not $started) { Stop-OmsClusterConnect $handle }
    }
    $handle
}

function Stop-OmsClusterConnect($Handle) {
    if (-not $Handle) { return }
    if ($Handle.Process -and -not $Handle.Process.HasExited) {
        # az starts the proxy binary as a child process, which would otherwise keep the ports.
        $Handle.Process.Kill($true)
        $Handle.Process.WaitForExit(10000) | Out-Null
    }
    Restore-OmsKubeconfig $Handle.Kubeconfig $Handle.Backup
    $env:KUBECONFIG = $Handle.KubeconfigVariable
    Remove-Item $Handle.Directory -Recurse -Force -ErrorAction SilentlyContinue
}

# Opens cluster connect when the target's ClusterAccess is 'ClusterConnect', from its 'Common'
# settings; returns nothing otherwise.
function Start-OmsClusterAccess([hashtable]$Settings) {
    if ((Get-OmsClusterAccess $Settings) -ne 'ClusterConnect') { return }
    $common = $Settings['Common']
    $missing = @('ClusterName', 'ResourceGroup', 'KubeContext') | Where-Object { -not $common[$_] -or $common[$_] -like '<*' }
    if ($missing) { throw "ClusterAccess 'ClusterConnect' needs $($missing -join ', ') in the Common settings." }
    $subscription = if ($common['SubscriptionId'] -notlike '<*') { $common['SubscriptionId'] }
    Start-OmsClusterConnect -ClusterName $common['ClusterName'] -ResourceGroup $common['ResourceGroup'] `
        -KubeContext $common['KubeContext'] -SubscriptionId $subscription
}
