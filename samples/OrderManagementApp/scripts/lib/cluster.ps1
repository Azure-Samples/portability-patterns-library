# Shared by the Azure Local scripts that run against the cluster: addresses the cluster already
# knows, read from it instead of configured.

. (Join-Path $PSScriptRoot 'secrets.ps1')

# The registry the cluster pulls from: the server in the image pull secret that
# connected-registry.ps1 writes into each namespace.
function Get-OmsPullRegistry([string]$KubeContext, [string]$Namespace, [string]$SecretName = 'azurelocal-registry') {
    $dockerConfig = Get-OmsSecretValue -KubeContext $KubeContext -Namespace $Namespace -Name $SecretName -Key '.dockerconfigjson'
    if (-not $dockerConfig) { return }
    @(($dockerConfig | ConvertFrom-Json).auths.PSObject.Properties.Name) | Select-Object -First 1
}

# The address the Arc load balancer gave a Service. Nothing when the Service doesn't exist or has no
# address yet; throws when the cluster can't be read.
function Get-OmsIngressAddress([string]$KubeContext, [string]$Namespace, [string]$ServiceName) {
    $address = kubectl get service $ServiceName --namespace $Namespace --context $KubeContext --ignore-not-found `
        --output 'jsonpath={.status.loadBalancer.ingress[0].ip}'
    if ($LASTEXITCODE -ne 0) { throw "Reading Service '$Namespace/$ServiceName' failed." }
    if (-not [string]::IsNullOrWhiteSpace($address)) { $address.Trim() }
}

# The address of the app's Gateway, which the load balancer gave its proxy Service. Nothing when the
# Gateway (or the Gateway API itself) doesn't exist or has no address yet; throws when the cluster
# can't be read.
function Get-OmsGatewayAddress([string]$KubeContext, [string]$Namespace, [string]$GatewayName = 'oms-gateway') {
    if (-not (Test-OmsResource $KubeContext '' 'crd' 'gateways.gateway.networking.k8s.io')) { return }
    $address = kubectl get gateway $GatewayName --namespace $Namespace --context $KubeContext --ignore-not-found `
        --output 'jsonpath={.status.addresses[0].value}'
    if ($LASTEXITCODE -ne 0) { throw "Reading Gateway '$Namespace/$GatewayName' failed." }
    if (-not [string]::IsNullOrWhiteSpace($address)) { $address.Trim() }
}

# Waits until the app's Gateway has an address, and throws when it has none in time: nothing can be
# checked, or reached, before then.
function Wait-OmsGatewayAddress([string]$KubeContext, [string]$Namespace, [string]$GatewayName = 'oms-gateway', [int]$TimeoutSeconds = 300) {
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while (-not ($address = Get-OmsGatewayAddress $KubeContext $Namespace $GatewayName)) {
        if ((Get-Date) -gt $deadline) {
            throw "Gateway '$Namespace/$GatewayName' has no address after $TimeoutSeconds seconds. See: kubectl describe gateway $GatewayName --namespace $Namespace --context $KubeContext"
        }
        Start-Sleep -Seconds 5
    }
    $address
}

# The state of one listener of a Gateway. 'Absent' when the Gateway API, the Gateway or that listener
# in its spec isn't there; 'Ready' when its controller reports the listener Accepted, Programmed and
# ResolvedRefs (its certificate found) for the Gateway's current spec, by its generation; otherwise
# what it reports. An address alone doesn't say a listener serves, and a condition that doesn't name
# the current generation says nothing about it.
function Get-OmsGatewayListenerState([string]$KubeContext, [string]$Namespace, [string]$GatewayName, [string]$Listener) {
    if (-not (Test-OmsResource $KubeContext '' 'crd' 'gateways.gateway.networking.k8s.io')) { return 'Absent' }
    $json = kubectl get gateway $GatewayName --namespace $Namespace --context $KubeContext --ignore-not-found --output json
    if ($LASTEXITCODE -ne 0) { throw "Reading Gateway '$Namespace/$GatewayName' failed." }
    if (-not "$json".Trim()) { return 'Absent' }
    $gateway = ($json | Out-String) | ConvertFrom-Json
    if (-not @($gateway.spec.listeners | Where-Object { $_.name -eq $Listener })) { return 'Absent' }
    $generation = $gateway.metadata.generation
    $listenerStatus = @($gateway.status.listeners | Where-Object { $_.name -eq $Listener })[0]
    if (-not $listenerStatus) { return "listener '$Listener' has no status yet" }
    $problems = foreach ($type in 'Accepted', 'Programmed', 'ResolvedRefs') {
        $condition = @($listenerStatus.conditions | Where-Object { $_.type -eq $type })[0]
        if (-not $condition) { "$type not reported"; continue }
        if ("$($condition.observedGeneration)" -ne "$generation") {
            "$type from generation $(if ($condition.observedGeneration) { $condition.observedGeneration } else { 'unknown' }), not $generation"; continue
        }
        if ($condition.status -ne 'True') { "$type $($condition.status) ($($condition.reason): $($condition.message))" }
    }
    if ($problems) { "listener '$Listener': $($problems -join '; ')" } else { 'Ready' }
}

# Whether the Gateway's listener serves its current spec; see Get-OmsGatewayListenerState.
function Test-OmsGatewayListener([string]$KubeContext, [string]$Namespace, [string]$GatewayName, [string]$Listener) {
    (Get-OmsGatewayListenerState $KubeContext $Namespace $GatewayName $Listener) -eq 'Ready'
}

# What keeps the app off the Gateway's https listener, or nothing. The deploy scripts publish the app
# only there, so it must exist and serve HTTPS on port 443: a listener with that name that serves
# plain HTTP would publish the app unencrypted.
function Get-OmsHttpsListenerProblem([string]$KubeContext, [string]$Namespace, [string]$GatewayName) {
    $json = kubectl get gateway $GatewayName --namespace $Namespace --context $KubeContext --ignore-not-found --output json
    if ($LASTEXITCODE -ne 0) { throw "Reading Gateway '$Namespace/$GatewayName' failed." }
    if (-not "$json".Trim()) { return 'has no https listener' }
    $listener = @((($json | Out-String) | ConvertFrom-Json).spec.listeners | Where-Object { $_.name -eq 'https' })[0]
    if (-not $listener) { return 'has no https listener' }
    if ($listener.protocol -ne 'HTTPS' -or "$($listener.port)" -ne '443') { return "has an https listener that serves $($listener.protocol) on port $($listener.port), not HTTPS on 443" }
}

# Waits until the Gateway's listener serves its current spec, and throws with what its controller
# reports when it doesn't in time.
function Wait-OmsGatewayListener([string]$KubeContext, [string]$Namespace, [string]$GatewayName, [string]$Listener, [int]$TimeoutSeconds = 600) {
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ($true) {
        $state = Get-OmsGatewayListenerState $KubeContext $Namespace $GatewayName $Listener
        if ($state -eq 'Ready') { return }
        if ((Get-Date) -gt $deadline) {
            throw "Gateway '$Namespace/$GatewayName' doesn't serve its '$Listener' listener after $TimeoutSeconds seconds: $state. See: kubectl describe gateway $GatewayName --namespace $Namespace --context $KubeContext"
        }
        Start-Sleep -Seconds 5
    }
}

# Waits until the HTTPRoute -Name, or every HTTPRoute -Selector finds, is attached to the Gateway's
# -SectionName listener: the route's status for that parent says Accepted and ResolvedRefs (its
# backends found) for the route's current spec. Throws with each route's state when they aren't in
# time, or when the selector finds none.
function Wait-OmsRoutesAccepted {
    param(
        [Parameter(Mandatory = $true)][string]$KubeContext,
        [Parameter(Mandatory = $true)][string]$Namespace,
        [Parameter(Mandatory = $true)][string]$GatewayNamespace,
        [Parameter(Mandatory = $true)][string]$GatewayName,
        [string]$SectionName,
        [string]$Name,
        [string]$Selector,
        [int]$TimeoutSeconds = 300
    )
    $target = @(if ($Name) { $Name } else { '--selector', $Selector })
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ($true) {
        $json = kubectl get httproutes.gateway.networking.k8s.io @target --namespace $Namespace --context $KubeContext `
            --ignore-not-found --output json
        if ($LASTEXITCODE -ne 0) { throw "Reading the HTTPRoutes in '$Namespace' failed." }
        $parsed = if ("$json".Trim()) { ($json | Out-String) | ConvertFrom-Json }
        $routes = @(if ($parsed.kind -eq 'HTTPRoute') { $parsed } elseif ($parsed) { $parsed.items })
        $states = @(foreach ($route in $routes) {
                $parent = @($route.status.parents | Where-Object {
                        $parentNamespace = if ($_.parentRef.namespace) { $_.parentRef.namespace } else { $route.metadata.namespace }
                        $_.parentRef.name -eq $GatewayName -and $parentNamespace -eq $GatewayNamespace -and
                        (-not $SectionName -or $_.parentRef.sectionName -eq $SectionName)
                    })[0]
                $problems = if (-not $parent) { 'no status from the Gateway yet' } else {
                    foreach ($type in 'Accepted', 'ResolvedRefs') {
                        $condition = @($parent.conditions | Where-Object { $_.type -eq $type })[0]
                        if (-not $condition) { "$type not reported" }
                        elseif ("$($condition.observedGeneration)" -ne "$($route.metadata.generation)") {
                            "$type from generation $(if ($condition.observedGeneration) { $condition.observedGeneration } else { 'unknown' }), not $($route.metadata.generation)"
                        }
                        elseif ($condition.status -ne 'True') { "$type $($condition.status) ($($condition.reason): $($condition.message))" }
                    }
                }
                if ($problems) { "$($route.metadata.name): $(@($problems) -join '; ')" }
            })
        if ($routes -and -not $states) { return }
        if ((Get-Date) -gt $deadline) {
            $what = if ($Name) { "HTTPRoute '$Namespace/$Name'" } else { "the HTTPRoutes in '$Namespace' labelled $Selector" }
            $why = if ($routes) { $states -join ' | ' } else { 'none found' }
            throw "$what not attached to listener '$SectionName' of Gateway '$GatewayNamespace/$GatewayName' after $TimeoutSeconds seconds: $why. See: kubectl describe httproute --namespace $Namespace --context $KubeContext"
        }
        Start-Sleep -Seconds 5
    }
}

# One HTTP/1.1 request to -Address (like curl --resolve), naming -HostName, so it reaches the
# endpoint under test whatever DNS says yet. Over https, the certificate must chain to -CaPem when
# given, else to this machine's trust store, and name -HostName. Returns the status code, Location
# header and the start of the body (up to 4 KB); Status 0 when the address refuses the connection;
# and, when this machine can't reach the address at all (no answer in time, no route to it, its name
# not found), no Status and the reason in Unreachable. Throws on anything else: a certificate that
# doesn't check out, an answer that isn't HTTP, or another socket error.
function Invoke-OmsEndpointProbe {
    param(
        [Parameter(Mandatory = $true)][string]$Address,
        [Parameter(Mandatory = $true)][string]$HostName,
        [ValidateSet('http', 'https')][string]$Scheme = 'https',
        [string]$Path = '/',
        [ValidateSet('GET', 'HEAD', 'POST')][string]$Method = 'GET',
        [string]$CaPem,
        [int]$TimeoutSeconds = 10
    )
    $port = if ($Scheme -eq 'https') { 443 } else { 80 }
    $client = [Net.Sockets.TcpClient]::new()
    try {
        try {
            if (-not $client.ConnectAsync($Address, $port).Wait([TimeSpan]::FromSeconds($TimeoutSeconds))) {
                return [pscustomobject]@{ Status = $null; Unreachable = "no answer to a connection on port $port within $TimeoutSeconds seconds" }
            }
        }
        catch {
            $socketError = $_.Exception.GetBaseException()
            if ($socketError -isnot [Net.Sockets.SocketException]) {
                throw "Connecting to $Address port $port failed: $($socketError.Message)"
            }
            if ($socketError.SocketErrorCode -eq 'ConnectionRefused') {
                return [pscustomobject]@{ Status = 0; Location = $null; Body = '' }
            }
            if ("$($socketError.SocketErrorCode)" -in 'TimedOut', 'HostUnreachable', 'NetworkUnreachable', 'HostDown', 'NetworkDown', 'HostNotFound', 'TryAgain', 'NoData') {
                return [pscustomobject]@{ Status = $null; Unreachable = "$($socketError.SocketErrorCode): $($socketError.Message)" }
            }
            throw "Connecting to $Address port $port failed ($($socketError.SocketErrorCode)): $($socketError.Message)"
        }
        $client.ReceiveTimeout = $TimeoutSeconds * 1000
        $client.SendTimeout = $TimeoutSeconds * 1000
        $stream = $client.GetStream()
        if ($Scheme -eq 'https') {
            # The handshake accepts any certificate and keeps it, with the chain the server sent; it's
            # checked below, against the CA given when there is one.
            $captured = @{}
            $callback = {
                param($source, $certificate, $chain, $errors)
                $captured.Errors = [int]$errors
                $captured.Certificate = [Security.Cryptography.X509Certificates.X509Certificate2]::new($certificate)
                $captured.Sent = @(if ($chain) { foreach ($element in $chain.ChainElements) { [Security.Cryptography.X509Certificates.X509Certificate2]::new($element.Certificate) } })
                $true
            }.GetNewClosure() -as [Net.Security.RemoteCertificateValidationCallback]
            $tls = [Net.Security.SslStream]::new($stream, $false, $callback)
            $tls.AuthenticateAsClient($HostName)
            $stream = $tls
            $certificate = $captured.Certificate
            if ($CaPem) {
                $chainCheck = [Security.Cryptography.X509Certificates.X509Chain]::new()
                $chainCheck.ChainPolicy.TrustMode = [Security.Cryptography.X509Certificates.X509ChainTrustMode]::CustomRootTrust
                $chainCheck.ChainPolicy.RevocationMode = [Security.Cryptography.X509Certificates.X509RevocationMode]::NoCheck
                foreach ($block in [regex]::Matches($CaPem, '-----BEGIN CERTIFICATE-----([A-Za-z0-9+/=\s]+)-----END CERTIFICATE-----')) {
                    $der = [Convert]::FromBase64String(($block.Groups[1].Value -replace '\s', ''))
                    [void]$chainCheck.ChainPolicy.CustomTrustStore.Add([Security.Cryptography.X509Certificates.X509Certificate2]::new($der))
                }
                foreach ($sent in $captured.Sent) { [void]$chainCheck.ChainPolicy.ExtraStore.Add($sent) }
                if (-not $chainCheck.Build($certificate)) {
                    throw "https://$HostName (at $Address) serves a certificate the expected CA didn't sign: $(@($chainCheck.ChainStatus | ForEach-Object StatusInformation) -join ' ')"
                }
            }
            elseif ($captured.Errors -band ([int][Net.Security.SslPolicyErrors]::RemoteCertificateChainErrors -bor [int][Net.Security.SslPolicyErrors]::RemoteCertificateNotAvailable)) {
                throw "https://$HostName (at $Address) serves a certificate this machine doesn't trust, issued by '$($certificate.Issuer)'."
            }
            if (-not $certificate.MatchesHostname($HostName, $true, $true)) {
                throw "https://$HostName (at $Address) serves a certificate for '$($certificate.Subject)', not for $HostName."
            }
        }
        $request = "$Method $Path HTTP/1.1`r`nHost: $HostName`r`nUser-Agent: oms-endpoint-check`r`nAccept: */*`r`nConnection: close`r`n"
        $request += if ($Method -eq 'POST') { "Content-Type: application/json`r`nContent-Length: 2`r`n`r`n{}" } else { "`r`n" }
        $bytes = [Text.Encoding]::ASCII.GetBytes($request)
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.Flush()
        $reader = [IO.StreamReader]::new($stream, [Text.Encoding]::ASCII)
        $statusLine = $reader.ReadLine()
        if ($statusLine -notmatch '^HTTP/[\d.]+ (\d{3})') { throw "${Scheme}://$HostName (at $Address) answered '$statusLine', not HTTP." }
        $answer = [pscustomobject]@{ Status = [int]$Matches[1]; Location = $null; Body = '' }
        $length = $null
        while ($line = $reader.ReadLine()) {
            if ($line -match '^Location:\s*(.+)$') { $answer.Location = $Matches[1].Trim() }
            elseif ($line -match '^Content-Length:\s*(\d+)\s*$') { $length = [int]$Matches[1] }
        }
        # The request asks the server to close the connection, so a body without a length ends there.
        # A HEAD answer has none, whatever its Content-Length says.
        $want = if ($Method -eq 'HEAD') { 0 } elseif ($null -ne $length) { [Math]::Min($length, 4096) } else { 4096 }
        $body = [Text.StringBuilder]::new()
        $buffer = [char[]]::new(1024)
        try {
            while ($body.Length -lt $want) {
                $read = $reader.Read($buffer, 0, [Math]::Min($buffer.Length, $want - $body.Length))
                if ($read -le 0) { break }
                [void]$body.Append($buffer, 0, $read)
            }
        }
        catch {
            # A body that stops early is kept as far as it came.
            if ($_.Exception.GetBaseException() -isnot [IO.IOException] -and $_.Exception.GetBaseException() -isnot [Net.Sockets.SocketException]) { throw }
        }
        $answer.Body = $body.ToString()
        $answer
    }
    finally {
        $client.Dispose()
    }
}

# Checks that an address answers as -Expect says (a script block given the answer, with Status,
# Location and Body, that returns $true when it's right), retrying while proxies and load balancers
# catch up. Throws when the endpoint answers wrongly, refuses the connection or the probe fails. When
# this machine can't reach the address at all, which the management machine's network may not allow,
# it warns that the check didn't run, returns $false and leaves the check to the operator.
function Assert-OmsEndpoint {
    param(
        [Parameter(Mandatory = $true)][string]$Address,
        [Parameter(Mandatory = $true)][string]$HostName,
        [Parameter(Mandatory = $true)][scriptblock]$Expect,
        [Parameter(Mandatory = $true)][string]$Expected,
        [ValidateSet('http', 'https')][string]$Scheme = 'https',
        [string]$Path = '/',
        [ValidateSet('GET', 'HEAD', 'POST')][string]$Method = 'GET',
        [string]$CaPem,
        [int]$TimeoutSeconds = 180
    )
    $target = "$Method ${Scheme}://$HostName$Path$(if ($HostName -ne $Address) { " at $Address" })"
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $last = $null
    $unreachable = $null
    while ($true) {
        try {
            $answer = Invoke-OmsEndpointProbe -Address $Address -HostName $HostName -Scheme $Scheme -Path $Path -Method $Method -CaPem $CaPem
            if ($answer.Unreachable) { $unreachable = $answer.Unreachable }
            elseif ($answer.Status -gt 0 -and (& $Expect $answer)) {
                Write-Host "    $target answered $($answer.Status)$(if ($answer.Location) { " to $($answer.Location)" })" -ForegroundColor DarkGray
                return $true
            }
            else {
                $last = if ($answer.Status -eq 0) { 'refused the connection' } else {
                    $excerpt = ("$($answer.Body)" -replace '\s+', ' ').Trim()
                    if ($excerpt.Length -gt 200) { $excerpt = $excerpt.Substring(0, 200) + '...' }
                    "answered $($answer.Status)$(if ($answer.Location) { " to $($answer.Location)" })$(if ($excerpt) { ": $excerpt" })"
                }
            }
        }
        catch { $last = $_.Exception.Message }
        if ((Get-Date) -gt $deadline) {
            if (-not $last) {
                Write-Warning "Couldn't reach $target from this machine ($unreachable), so this check didn't run: expected $Expected. Check it from a machine on that network."
                return $false
            }
            throw "$target $last after $TimeoutSeconds seconds; expected $Expected."
        }
        Start-Sleep -Seconds 10
    }
}

# Checks the app over HTTPS at -Address as users reach it at -HostName: the browser app (GET /, 2xx),
# its sign-in settings from the API (GET /config.json, 200), and an order sent without signing in
# (POST /api/orders, 401), which shows that a write reaches the API as a POST and that the API asks
# for sign-in. Returns $false, with a warning, when this machine can't reach the address; throws
# when it answers wrongly.
function Assert-OmsAppEndpoint {
    param(
        [Parameter(Mandatory = $true)][string]$Address,
        [Parameter(Mandatory = $true)][string]$HostName,
        [string]$CaPem,
        [int]$TimeoutSeconds = 180
    )
    $target = @{ Address = $Address; HostName = $HostName; Scheme = 'https'; CaPem = $CaPem; TimeoutSeconds = $TimeoutSeconds }
    if (-not (Assert-OmsEndpoint @target -Expect { param($r) $r.Status -ge 200 -and $r.Status -lt 300 } -Expected 'the app (2xx)')) {
        return $false
    }
    # Each check returns $false when the address stops answering: then the app wasn't checked.
    if (-not (Assert-OmsEndpoint @target -Path '/config.json' -Expect { param($r) $r.Status -eq 200 } -Expected "the app's sign-in settings (200)")) { return $false }
    if (-not (Assert-OmsEndpoint @target -Path '/api/orders' -Method POST -Expect { param($r) $r.Status -eq 401 } -Expected 'the API asking for sign-in (401)')) { return $false }
    $true
}

# Keycloak's realm URL, the token issuer every site component trusts: https on the address the Arc
# load balancer gave Keycloak's Service (keycloak.ps1), so it doesn't depend on any one node.
function Get-OmsKeycloakIssuer([string]$KubeContext, [string]$Realm = 'oms', [string]$Namespace = 'identity', [string]$ServiceName = 'keycloak') {
    $address = Get-OmsIngressAddress $KubeContext $Namespace $ServiceName
    if ($address) { "https://$address/realms/$Realm" }
}

# Waits for Keycloak's realm Job (infra/azurelocal/keycloak/realm-config.yaml) to finish, and shows
# its log when it fails.
function Wait-OmsKeycloakRealmJob([string]$KubeContext, [string]$Namespace = 'identity', [string]$JobName = 'keycloak-realm-config', [int]$TimeoutSeconds = 1800) {
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ($true) {
        $job = kubectl --context $KubeContext -n $Namespace get job $JobName --output json | ConvertFrom-Json
        if ($LASTEXITCODE -ne 0) { throw "Could not read Job $Namespace/$JobName." }
        $finished = @($job.status.conditions | Where-Object { $_.status -eq 'True' } | ForEach-Object { $_.type })
        if ($finished -contains 'Complete') { return }
        if ($finished -contains 'Failed' -or (Get-Date) -gt $deadline) {
            Write-Host (kubectl --context $KubeContext -n $Namespace logs "job/$JobName" --tail=40 2>&1 | Out-String)
            throw "Applying realm.json failed (Job $Namespace/$JobName). Its log is above."
        }
        Start-Sleep -Seconds 10
    }
}

# Whether a namespaced object exists. Throws when the cluster can't be read, so a failed read is
# never taken for a missing object.
function Test-OmsResource([string]$KubeContext, [string]$Namespace, [string]$Kind, [string]$Name) {
    $namespaceArguments = if ($Namespace) { @('--namespace', $Namespace) } else { @() }
    $found = kubectl get $Kind $Name @namespaceArguments --context $KubeContext --ignore-not-found --output name
    if ($LASTEXITCODE -ne 0) { throw "Reading $Kind '$Name' failed." }
    [bool]$found
}

# Creates a namespace if needed and sets the given labels on it. The labels are set with kubectl
# label, not in the applied object, so a later apply of the namespace without them keeps them.
function Set-OmsNamespace([string]$KubeContext, [string]$Namespace, [hashtable]$Labels = @{}) {
    @{
        apiVersion = 'v1'
        kind       = 'Namespace'
        metadata   = @{ name = $Namespace }
    } | ConvertTo-Json -Depth 5 | kubectl apply --context $KubeContext -f - | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Creating namespace '$Namespace' failed." }
    if ($Labels.Count -eq 0) { return }
    $pairs = @($Labels.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" })
    kubectl label namespace $Namespace @pairs --overwrite --context $KubeContext | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Labelling namespace '$Namespace' failed." }
}

# Creates a namespace if needed and copies the connected registry's pull secret into it, unless one
# is there already (connected-registry.ps1 writes it into the namespaces it knows about).
function Copy-OmsPullSecret {
    param(
        [Parameter(Mandatory = $true)][string]$KubeContext,
        [Parameter(Mandatory = $true)][string]$Namespace,
        [Parameter(Mandatory = $true)][string]$SourceNamespace,
        [string]$SecretName = 'azurelocal-registry'
    )

    Set-OmsNamespace $KubeContext $Namespace
    if (Test-OmsResource $KubeContext $Namespace 'secret' $SecretName) { return }

    $dockerConfig = Get-OmsSecretValue -KubeContext $KubeContext -Namespace $SourceNamespace -Name $SecretName -Key '.dockerconfigjson'
    if (-not $dockerConfig) {
        throw "No pull secret '$SecretName' in '$SourceNamespace' to copy into '$Namespace'. Run scripts/infra/azurelocal/connected-registry.ps1 first."
    }
    Set-OmsSecret -KubeContext $KubeContext -Namespace $Namespace -Name $SecretName -Type 'kubernetes.io/dockerconfigjson' `
        -Data @{ '.dockerconfigjson' = $dockerConfig }
    Write-Host "    copied pull secret $SourceNamespace/$SecretName into $Namespace" -ForegroundColor DarkGray
}

# Copies the site CA's certificate (public, key ca.crt), which provision-ingress.ps1 publishes in the
# application namespace, into another namespace, so what runs there can verify the in-cluster
# services the site CA signs.
function Copy-OmsSiteCa {
    param(
        [Parameter(Mandatory = $true)][string]$KubeContext,
        [Parameter(Mandatory = $true)][string]$Namespace,
        [Parameter(Mandatory = $true)][string]$SourceNamespace,
        [string]$SecretName = 'oms-site-ca'
    )

    $ca = Get-OmsSecretValue -KubeContext $KubeContext -Namespace $SourceNamespace -Name $SecretName -Key 'ca.crt'
    if (-not $ca) {
        throw "No site CA in Secret '$SourceNamespace/$SecretName'. Run scripts/infra/azurelocal/provision-ingress.ps1 first."
    }
    Set-OmsNamespace $KubeContext $Namespace
    Set-OmsSecret -KubeContext $KubeContext -Namespace $Namespace -Name $SecretName -Data @{ 'ca.crt' = $ca }
}

# Waits until cert-manager has issued a Certificate for its current spec. kubectl wait ignores a
# Ready condition left from an earlier generation of the spec.
function Wait-OmsCertificate([string]$KubeContext, [string]$Namespace, [string]$Name, [int]$TimeoutSeconds = 180) {
    kubectl wait "certificate/$Name" --namespace $Namespace --context $KubeContext --for=condition=Ready `
        --timeout="${TimeoutSeconds}s" | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "Certificate $Namespace/$Name was not issued within $TimeoutSeconds seconds. See: kubectl describe certificate $Name --namespace $Namespace --context $KubeContext"
    }
}

# Runs $Pod (one container, restartPolicy Never) to its end and reports how it ended, read before the
# Pod is deleted: ExitCode (-1 when the container never ran), Reason, Log, Events and, when its image
# couldn't be pulled, PullError with kubelet's message. kubelet retries a pull that fails, so a pull
# error ends the wait only after $PullTimeoutSeconds, or at once for HTTP 401, a rejected credential.
# A container that can't be created ends it at once.
function Invoke-OmsCheckPod {
    param(
        [Parameter(Mandatory)][string]$KubeContext,
        [Parameter(Mandatory)][string]$Namespace,
        [Parameter(Mandatory)][hashtable]$Pod,
        [int]$PullTimeoutSeconds = 600,
        [int]$TimeoutSeconds = 3600
    )
    $name = $Pod.metadata.name
    kubectl delete pod $name --namespace $Namespace --context $KubeContext --ignore-not-found --wait=true | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Removing the earlier Pod '$Namespace/$name' failed." }
    $Pod | ConvertTo-Json -Depth 12 | kubectl apply --context $KubeContext -f - | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Creating the Pod '$Namespace/$name' failed." }
    try {
        $started = Get-Date
        $result = $null
        $uid = $null
        while (-not $result) {
            Start-Sleep -Seconds 5
            $elapsed = ((Get-Date) - $started).TotalSeconds
            $json = kubectl get pod $name --namespace $Namespace --context $KubeContext --ignore-not-found --output json 2>$null
            if ($LASTEXITCODE -ne 0) {
                if ($elapsed -ge $TimeoutSeconds) { $result = @{ ExitCode = -1; Reason = 'the API server stopped answering' } }
                continue
            }
            if (-not $json) { $result = @{ ExitCode = -1; Reason = 'the Pod was deleted' }; break }
            $state = $json | Out-String | ConvertFrom-Json
            $uid = $state.metadata.uid
            $container = @($state.status.containerStatuses)[0]
            $waiting = $container.state.waiting
            if ($container.state.terminated) {
                $ended = $container.state.terminated
                $result = @{ ExitCode = [int]$ended.exitCode; Reason = "$($ended.reason) $($ended.message)".Trim() }
            }
            elseif ($state.status.phase -in 'Failed', 'Succeeded') {
                $result = @{ ExitCode = -1; Reason = "$($state.status.reason) $($state.status.message)".Trim() }
            }
            elseif ($waiting.reason -in 'ErrImagePull', 'ImagePullBackOff') {
                if ($waiting.message -match '\b401\b|unauthorized' -or $elapsed -ge $PullTimeoutSeconds) {
                    $result = @{ ExitCode = -1; Reason = $waiting.reason; PullError = "$($waiting.message)" }
                }
            }
            elseif ($waiting.reason -in 'CreateContainerConfigError', 'CreateContainerError', 'InvalidImageName', 'RunContainerError') {
                $result = @{ ExitCode = -1; Reason = "$($waiting.reason) $($waiting.message)".Trim() }
            }
            elseif ($elapsed -ge $TimeoutSeconds) {
                $result = @{ ExitCode = -1; Reason = "not finished after $TimeoutSeconds seconds, in phase $($state.status.phase) $($waiting.reason)".Trim() }
            }
        }
        $log = kubectl logs $name --namespace $Namespace --context $KubeContext --tail 40 2>$null
        $result.Log = if ($LASTEXITCODE -eq 0) { (@($log) -join "`n").Trim() } else { '' }
        # This Pod's events only: an earlier Pod of the same name, deleted above, leaves its events
        # for an hour, and its 401 isn't this one's answer.
        $events = kubectl get events --namespace $Namespace --context $KubeContext --output json `
            --field-selector "involvedObject.kind=Pod,involvedObject.name=$name$(if ($uid) { ",involvedObject.uid=$uid" })" 2>$null
        $result.Events = if ($LASTEXITCODE -eq 0 -and $events) {
            @(($events | Out-String | ConvertFrom-Json).items | Sort-Object { $_.lastTimestamp } |
                ForEach-Object { "$($_.type) $($_.reason): $($_.message)" } | Select-Object -Unique -Last 10) -join "`n"
        }
        else { '' }
        if ($result.PullError -and $result.Events -match '\b401\b|unauthorized' -and $result.PullError -notmatch '\b401\b|unauthorized') {
            $result.PullError = ($result.Events -split "`n" | Where-Object { $_ -match '\b401\b|unauthorized' } | Select-Object -Last 1)
        }
        $result
    }
    finally {
        kubectl delete pod $name --namespace $Namespace --context $KubeContext --ignore-not-found --wait=false 2>$null | Out-Null
    }
}
