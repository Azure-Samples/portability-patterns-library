# Shared by setup-platform.ps1, deploy.ps1 and preflight.ps1: how this machine reaches the Azure
# Local cluster's API server, from the 'Common' ClusterAccess setting. The setup runs while the site
# is connected; the app keeps running without Azure afterwards.
#
#   ClusterConnect  As in settings.example.json, for a management machine anywhere. For the length
#                   of a run, kubectl, helm and rad reach the API server through a tunnel over Azure
#                   Arc cluster connect, signed in with the cluster's admin credentials, which the
#                   run fetches from Azure. Opening the tunnel signs you in with Entra ID, so you
#                   must be in the cluster's admin group (Cluster.AdminGroupObjectId, or the group
#                   provision-infra.ps1 creates).
#   Direct          When the setting is missing. They reach the API server on the site network with
#                   the admin credentials provision-infra.ps1 writes.
#
# Why a tunnel: cluster connect's own endpoint rejects any request that carries an 'api-version'
# query parameter ("unsupported API version"), and every Radius API call carries one. A
# 'kubectl port-forward' to the API server is a byte stream it passes on as it is.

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

# Three free local ports: the cluster connect proxy serves on the second and uses the first itself;
# the tunnel to the API server listens on the third. Away from 47010-47011, the proxy's defaults,
# which other tools use and may reclaim.
function Get-OmsClusterConnectPorts {
    for ($port = 47310; $port -lt 47610; $port += 3) {
        if ((Test-OmsLocalPortFree $port) -and (Test-OmsLocalPortFree ($port + 1)) -and (Test-OmsLocalPortFree ($port + 2))) {
            return [pscustomobject]@{ Proxy = $port + 1; Tunnel = $port + 2 }
        }
    }
    throw 'No three free local ports between 47310 and 47610 for cluster connect.'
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

# Opens the tunnel and returns a handle for Stop-OmsClusterConnect. The Radius CLI this sample uses
# (0.60) reads only ~/.kube/config, not KUBECONFIG, so <KubeContext> goes there, with the admin
# credentials and the tunnel's address. The file is copied first and put back when the tunnel
# closes; a copy that an interrupted run left is put back before anything else. Run one at a time.
function Start-OmsClusterConnect {
    param(
        [Parameter(Mandatory = $true)][string]$ClusterName,
        [Parameter(Mandatory = $true)][string]$ResourceGroup,
        [Parameter(Mandatory = $true)][string]$KubeContext,
        [string]$SubscriptionId,
        # The first run also downloads the proxy binary.
        [int]$TimeoutSeconds = 300
    )

    foreach ($extension in 'connectedk8s', 'aksarc') {
        if (-not (az extension list --query "[?name=='$extension'].version" --output tsv)) {
            Write-Host "==> Installing the '$extension' az CLI extension" -ForegroundColor Cyan
            az extension add --name $extension --only-show-errors
            if ($LASTEXITCODE -ne 0) { throw "Installing the '$extension' az CLI extension failed." }
        }
    }

    # Cluster connect goes through the cluster's Arc agents, so an Offline cluster can't answer.
    $subscriptionArguments = if ($SubscriptionId) { @('--subscription', $SubscriptionId) } else { @() }
    $connectivity = az resource show --resource-group $ResourceGroup --name $ClusterName `
        --resource-type Microsoft.Kubernetes/connectedClusters --query properties.connectivityStatus --output tsv @subscriptionArguments
    if ($LASTEXITCODE -ne 0) { throw "Reading connected cluster '$ClusterName' in '$ResourceGroup' failed." }
    if ($connectivity -in 'Offline', 'Expired') {
        throw "Connected cluster '$ClusterName' is $connectivity in Azure, so cluster connect can't reach it. Connect the site to Azure, or manage the cluster from the site network."
    }

    $ports = Get-OmsClusterConnectPorts
    $kubeconfig = Join-Path $HOME '.kube/config'
    $backup = "$kubeconfig.oms-cluster-connect"
    Restore-OmsKubeconfig $kubeconfig $backup
    New-Item -ItemType Directory -Force -Path (Split-Path $kubeconfig) | Out-Null
    if (Test-Path $kubeconfig) { Copy-Item $kubeconfig $backup } else { New-Item -ItemType File -Path $backup | Out-Null }

    $directory = Join-Path ([IO.Path]::GetTempPath()) "oms-cluster-connect-$([guid]::NewGuid().ToString('N'))"
    New-Item -ItemType Directory -Path $directory | Out-Null
    # The backup and the admin credentials: owner-only.
    if ($IsLinux -or $IsMacOS) {
        [IO.File]::SetUnixFileMode($backup, 'UserRead, UserWrite')
        [IO.File]::SetUnixFileMode($directory, 'UserRead, UserWrite, UserExecute')
    }
    $noInput = Join-Path $directory 'stdin'
    New-Item -ItemType File -Path $noInput | Out-Null
    $arcKubeconfig = Join-Path $directory 'cluster-connect.kubeconfig'
    $adminKubeconfig = Join-Path $directory 'admin.kubeconfig'
    $arcContext = 'cluster-connect'
    $handle = [pscustomobject]@{
        Process            = $null
        Tunnel             = $null
        Directory          = $directory
        Kubeconfig         = $kubeconfig
        Backup             = $backup
        KubeconfigVariable = $env:KUBECONFIG
    }

    Write-Host "==> Opening a tunnel to '$ClusterName' through Azure Arc cluster connect, as context '$KubeContext'" -ForegroundColor Cyan
    # A finally rather than a catch, so stopping the script (Ctrl+C) cleans up too.
    $started = $false
    try {
        # stdin from an empty file, so az never waits for input.
        $proxyArguments = @('connectedk8s', 'proxy', '--name', $ClusterName, '--resource-group', $ResourceGroup,
            '--kube-context', $arcContext, '--file', "`"$arcKubeconfig`"", '--port', $ports.Proxy, '--only-show-errors') + $subscriptionArguments
        $handle.Process = Start-Process -FilePath az -ArgumentList $proxyArguments -NoNewWindow -PassThru `
            -RedirectStandardInput $noInput -RedirectStandardOutput (Join-Path $directory 'proxy.log') `
            -RedirectStandardError (Join-Path $directory 'proxy-error.log')
        $arc = @('--kubeconfig', $arcKubeconfig, '--context', $arcContext)

        $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
        while ($true) {
            if ($handle.Process.HasExited) {
                $why = (Get-Content (Join-Path $directory 'proxy-error.log') -Raw -ErrorAction SilentlyContinue) -replace '\s+$', ''
                throw "az connectedk8s proxy stopped: $why"
            }
            if (Test-Path $arcKubeconfig) {
                kubectl @arc get --raw /readyz --request-timeout=15s 2>$null | Out-Null
                if ($LASTEXITCODE -eq 0) { break }
            }
            if ((Get-Date) -gt $deadline) {
                $log = @(Get-Content (Join-Path $directory 'proxy-error.log') -Tail 5 -ErrorAction SilentlyContinue) -join ' '
                throw "The cluster's API server didn't answer through cluster connect within $TimeoutSeconds seconds. Is the cluster connected to Azure? $log".Trim()
            }
            Start-Sleep -Seconds 3
        }

        $who = az account show --query user.name --output tsv
        if ((kubectl @arc auth can-i create pods/portforward --namespace kube-system 2>$null) -ne 'yes') {
            throw "Cluster connect signs in as '$who', who may not open a tunnel to the API server of '$ClusterName'. Add yourself to the cluster's admin group (Cluster.AdminGroupObjectId in the settings)."
        }
        $apiServer = kubectl @arc get pods --namespace kube-system --selector component=kube-apiserver `
            --field-selector status.phase=Running --output 'jsonpath={.items[0].metadata.name}'
        if ($LASTEXITCODE -ne 0 -or -not $apiServer) { throw "No running API server pod (component=kube-apiserver) in kube-system of '$ClusterName'." }

        # The admin credentials come from Azure, so they need no path to the site either. They name
        # the API server by the control plane address, which its certificate is issued for.
        # Azure answers in seconds, but az can hang on a dropped connection, so each try has a time limit.
        $credentialArguments = @('aksarc', 'get-credentials', '--name', $ClusterName, '--resource-group', $ResourceGroup, '--admin',
            '--context', $KubeContext, '--file', "`"$adminKubeconfig`"", '--overwrite-existing', '--only-show-errors') + $subscriptionArguments
        $credentialError = Join-Path $directory 'credentials-error.log'
        for ($try = 1; ; $try++) {
            $fetch = Start-Process -FilePath az -ArgumentList $credentialArguments -NoNewWindow -PassThru `
                -RedirectStandardInput $noInput -RedirectStandardOutput (Join-Path $directory 'credentials.log') `
                -RedirectStandardError $credentialError
            # Caching the handle keeps ExitCode readable after the process ends.
            $null = $fetch.Handle
            if ($fetch.WaitForExit(180000)) {
                $fetch.WaitForExit()
                if ($fetch.ExitCode -eq 0) { break }
                $why = "$(Get-Content $credentialError -Raw -ErrorAction SilentlyContinue)".Trim()
            }
            else {
                $fetch.Kill($true)
                $fetch.WaitForExit(10000) | Out-Null
                $why = 'no answer within 3 minutes'
            }
            if ($try -ge 3) { throw "Fetching the admin credentials of '$ClusterName' (az aksarc get-credentials --admin) failed: $why" }
            Write-Host "    Fetching the admin credentials failed ($why). Trying again." -ForegroundColor Yellow
        }
        $cluster = kubectl config view --kubeconfig $adminKubeconfig --output "jsonpath={.contexts[?(@.name=='$KubeContext')].context.cluster}"
        $server = kubectl config view --kubeconfig $adminKubeconfig --output "jsonpath={.clusters[?(@.name=='$cluster')].cluster.server}"
        if (-not $server) { throw "The admin credentials of '$ClusterName' have no context '$KubeContext'." }
        kubectl config set-cluster $cluster --kubeconfig $adminKubeconfig --server "https://127.0.0.1:$($ports.Tunnel)" `
            --tls-server-name ([uri]$server).Host | Out-Null

        # The tunnel reopens if cluster connect drops it, and follows the API server pod if it moves.
        $quoted = $arcKubeconfig.Replace("'", "''")
        $tunnel = @"
while (`$true) {
    `$pod = kubectl --kubeconfig '$quoted' --context $arcContext get pods --namespace kube-system --selector component=kube-apiserver --field-selector status.phase=Running --output 'jsonpath={.items[0].metadata.name}'
    if (`$pod) { kubectl --kubeconfig '$quoted' --context $arcContext port-forward --namespace kube-system "pod/`$pod" '$($ports.Tunnel):6443' }
    Start-Sleep -Seconds 2
}
"@
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($tunnel))
        $handle.Tunnel = Start-Process -FilePath (Get-Process -Id $PID).Path -NoNewWindow -PassThru `
            -ArgumentList '-NoProfile', '-NonInteractive', '-EncodedCommand', $encoded `
            -RedirectStandardInput $noInput -RedirectStandardOutput (Join-Path $directory 'tunnel.log') `
            -RedirectStandardError (Join-Path $directory 'tunnel-error.log')

        # <KubeContext> from the admin credentials, merged over ~/.kube/config, which keeps its
        # current context.
        $current = if ((Get-Item $backup).Length) { kubectl config current-context --kubeconfig $backup 2>$null }
        $sources = @($adminKubeconfig) + $(if ((Get-Item $backup).Length) { @($backup) } else { @() })
        $variable = $env:KUBECONFIG
        try {
            $env:KUBECONFIG = $sources -join [IO.Path]::PathSeparator
            $merged = kubectl config view --raw --flatten
            if ($LASTEXITCODE -ne 0) { throw "Merging the admin credentials of '$ClusterName' into $kubeconfig failed." }
        }
        finally { $env:KUBECONFIG = $variable }
        [IO.File]::WriteAllText($kubeconfig, ($merged -join "`n") + "`n")
        if ($current) { kubectl config use-context $current --kubeconfig $kubeconfig | Out-Null }
        # kubectl and Helm read KUBECONFIG instead when it's set, so ~/.kube/config goes first in it.
        if ($env:KUBECONFIG) { $env:KUBECONFIG = $kubeconfig + [IO.Path]::PathSeparator + $env:KUBECONFIG }

        while ($true) {
            if ($handle.Tunnel.HasExited) { throw "The tunnel to the API server stopped: $(Get-Content (Join-Path $directory 'tunnel-error.log') -Raw -ErrorAction SilentlyContinue)".Trim() }
            kubectl get --raw /readyz --context $KubeContext --request-timeout=15s 2>$null | Out-Null
            if ($LASTEXITCODE -eq 0) { break }
            if ((Get-Date) -gt $deadline) {
                $log = @(Get-Content (Join-Path $directory 'tunnel-error.log') -Tail 5 -ErrorAction SilentlyContinue) -join ' '
                throw "The API server didn't answer through the tunnel within $TimeoutSeconds seconds. $log".Trim()
            }
            Start-Sleep -Seconds 2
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
    # Each starts children (the proxy binary, kubectl), which would otherwise keep the ports.
    foreach ($process in $Handle.Tunnel, $Handle.Process) {
        if ($process -and -not $process.HasExited) {
            $process.Kill($true)
            $process.WaitForExit(10000) | Out-Null
        }
    }
    Restore-OmsKubeconfig $Handle.Kubeconfig $Handle.Backup
    $env:KUBECONFIG = $Handle.KubeconfigVariable
    Remove-Item $Handle.Directory -Recurse -Force -ErrorAction SilentlyContinue
}

# Opens the tunnel when the target's ClusterAccess is 'ClusterConnect', from its 'Common' settings;
# returns nothing otherwise.
function Start-OmsClusterAccess([hashtable]$Settings) {
    if ((Get-OmsClusterAccess $Settings) -ne 'ClusterConnect') { return }
    $common = $Settings['Common']
    $missing = @('ClusterName', 'ResourceGroup', 'KubeContext') | Where-Object { -not $common[$_] -or $common[$_] -like '<*' }
    if ($missing) { throw "ClusterAccess 'ClusterConnect' needs $($missing -join ', ') in the Common settings." }
    $subscription = if ($common['SubscriptionId'] -notlike '<*') { $common['SubscriptionId'] }
    Start-OmsClusterConnect -ClusterName $common['ClusterName'] -ResourceGroup $common['ResourceGroup'] `
        -KubeContext $common['KubeContext'] -SubscriptionId $subscription
}

# Returns a working tunnel: the one given if the API server still answers through it, else a new one.
# Cluster connect can drop an idle connection, and another tool can stop the proxy, so a long run
# checks before each step.
function Confirm-OmsClusterAccess([hashtable]$Settings, $Handle) {
    if (-not $Handle) { return Start-OmsClusterAccess $Settings }
    $context = $Settings['Common']['KubeContext']
    $deadline = (Get-Date).AddSeconds(60)
    while (-not $Handle.Process.HasExited -and -not $Handle.Tunnel.HasExited -and (Get-Date) -lt $deadline) {
        kubectl get --raw /readyz --context $context --request-timeout=15s 2>$null | Out-Null
        if ($LASTEXITCODE -eq 0) { return $Handle }
        Start-Sleep -Seconds 3
    }
    Write-Host '==> Cluster connect dropped; opening it again' -ForegroundColor Yellow
    Stop-OmsClusterConnect $Handle
    Start-OmsClusterAccess $Settings
}
