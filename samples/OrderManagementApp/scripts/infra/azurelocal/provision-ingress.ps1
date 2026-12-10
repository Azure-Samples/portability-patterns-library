<#
.SYNOPSIS
    Gives applications on the Azure Local cluster an HTTPS address on the site network: an Envoy
    Gateway (Gateway API) on the Arc load balancer, and a TLS certificate from a site CA that
    cert-manager renews in the cluster.

.DESCRIPTION
    Platform layer, like provision-infra.ps1. Applications then only declare ports; the Recipe Pack
    tells the containers Recipe to publish them through this Gateway (see
    recipe-packs/azure-local.bicep at the repository root), so deploy/app.bicep is the same as in Azure.

      1. The Arc load balancer (MetalLB, ARP mode) comes from infra/azurelocal/platform.bicep, with
         its address range outside the AKS logical network pool.
      2. Installs Envoy Gateway, the Gateway API controller. Before it changes anything, it checks
         that the release supports the cluster's Kubernetes version (Get-OmsIngressKubernetesVersions
         in scripts/lib/azure.ps1, from Envoy Gateway's compatibility matrix; preflight.ps1 and the
         Cluster step check the same list), and the Gateway API CRDs on the cluster:
           - none: it installs the Gateway API CRDs of -GatewayApiVersion from the release's CRD
             chart, as field manager oms-gateway-api;
           - only ones it installed (that field manager): it updates them to -GatewayApiVersion;
           - others: it uses them as they are, as Envoy Gateway's Helm install describes for CRDs a
             provider manages, when they're of -GatewayApiVersion's minor release and one channel,
             and serve GatewayClass, Gateway and HTTPRoute at v1 and ReferenceGrant at v1beta1, the
             versions Envoy Gateway's controller reads; otherwise it stops, with nothing changed.
         It then applies Envoy Gateway's own CRDs, unless another Envoy Gateway release is on the
         cluster. It never takes over a field another installer manages: a server-side dry run of
         each set of CRDs it writes comes before the first write, and a conflict stops it with
         nothing changed. Then it installs the chart. The charts come from
         Docker Hub; the images from the connected registry,
         so the ingress keeps serving if Azure is unreachable. Before the chart, a pod next to the
         connected registry checks that the registry serves the images. It tells apart images not
         there yet (it restarts the registry once if they still aren't after -SyncTimeoutMinutes), a
         refused credential (it stops) and a lasting HTTP 403, a scope that doesn't cover them (it
         stops after the restart), and reads the pod's status, events and log before it removes it.
         The Helm values are in infra/azurelocal/envoy-gateway-values.yaml; this script sets only
         the site values.
      3. Creates the Gateway -GatewayName in the application namespace. The load balancer gives its
         Envoy Service the first free address of its range and later runs keep that address; pass
         -IngressIp to choose one.
      4. Creates a cert-manager ClusterIssuer, -IssuerName, that signs with a site CA kept in the
         cluster: cert-manager issues the CA itself, self-signed, the first time. cert-manager is
         the Certificate Management for Azure Arc extension, installed with the cluster; the
         connected registry gets its certificates from it too. keycloak.ps1 gets Keycloak's
         certificate from it too.
      5. Requests a TLS certificate for the Gateway address and any -HostNames from that issuer, into
         Secret -TlsSecretName in the application namespace, and adds the HTTPS listener that serves
         it to routes in the application namespace and in -MonitoringNamespace (Grafana's). Apps are
         published only on that listener: deploy waits for it, and no route but the redirect may be
         on the http listener (this step stops if one is). Once
         Envoy Gateway reports that listener serving the current spec with its certificate, and the
         address answers HTTPS with it (the app's page once the app is deployed on it, else 404),
         plain HTTP on port 80 is redirected to HTTPS with 308, which keeps the method and body.
         Envoy Gateway supports 308 for redirects; the script checks that the route is accepted and
         that a POST to the first of -HostNames (else the address) is answered with 308 to the same
         host and path over HTTPS. Should it refuse 308, or
         answer otherwise, it tries 307, which keeps them too. Should neither do, it redirects only
         GET and HEAD, with 301, answers other methods 403 "HTTPS required" from Envoy Gateway
         (an HTTPRouteFilter's direct response), checks all three, and warns.
         When this machine can't reach the address, it says the answer wasn't checked. cert-manager
         renews the certificate 30 days before it expires, with no link to Azure,
         and the Gateway serves the new one without a restart. Browsers need HTTPS: MSAL.js only
         runs in a secure context.

    Keycloak sends users back after sign-in only to the addresses its realm names: when the
    Gateway's address changes, run keycloak.ps1 again (setup-platform.ps1 runs the Keycloak step
    after this one).

    The site CA stands in for the organisation's PKI. To use yours, put an intermediate CA it
    issued (certificate and key, as a kubernetes.io/tls Secret) in Secret -CaSecretName in
    -CertManagerNamespace before the first run; this script then uses it as it is, and
    domain-joined machines already trust what it signs. Otherwise machines trust the site CA once
    with the command printed at the end. Back up that Secret: a new CA has to be trusted again
    everywhere. Idempotent.

    Prerequisites: scripts/infra/azurelocal/provision-infra.ps1 (load balancer),
    scripts/infra/azurelocal/import-images.ps1 (Envoy Gateway images in the cloud registry) and
    scripts/infra/azurelocal/connected-registry.ps1 (which syncs them into the cluster).

.EXAMPLE
    ./scripts/infra/azurelocal/provision-ingress.ps1 -KubeContext <context> -HostNames orders.contoso.local
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$KubeContext,
    # An address from the load balancer's range. Empty keeps the current one, or takes the first free.
    [string]$IngressIp,
    # DNS names the site gives the ingress address, if any. The certificate always covers the address.
    [string[]]$HostNames = @(),
    # Where Envoy Gateway and the Envoy proxies it starts run.
    [string]$IngressNamespace = 'envoy-gateway-system',
    [string]$GatewayClassName = 'envoy-gateway',
    [string]$GatewayName = 'oms-gateway',
    [string]$ChartVersion = 'v1.9.4',
    # The Gateway API release -ChartVersion's CRD chart carries (Envoy Gateway's compatibility
    # matrix). The Kubernetes versions it supports are in scripts/lib/azure.ps1.
    [string]$GatewayApiVersion = 'v1.6.1',
    # The Envoy proxy image tag imported by import-images.ps1 (infra/azurelocal/images.txt).
    [string]$ProxyImageTag = 'distroless-v1.39.6',
    # The connected registry's address. Empty reads it from the pull secret connected-registry.ps1 wrote.
    [string]$PullRegistry,
    [string]$PullSecretName = 'azurelocal-registry',
    # The connected registry's CA, which connected-registry.ps1 keeps in the application namespace,
    # and oras: they check that the registry has the Envoy Gateway images before Helm installs them.
    [string]$RegistryCaConfigMapName = 'azurelocal-registry-ca',
    [string]$RegistryClientImage = 'oras-project/oras:v1.3.6',
    # The connected registry's namespace, and the name of the Arc extension connected-registry.ps1
    # installs there (its -ExtensionName; with up.ps1, Common.RegistryExtensionName), which its
    # Deployment has too. That Deployment is restarted once when it still lacks those images after
    # -SyncTimeoutMinutes.
    [string]$RegistryNamespace = 'connected-registry',
    [string]$RegistryExtensionName = 'bcd-connected-registry',
    [int]$SyncTimeoutMinutes = 15,
    [string]$ApplicationNamespace = 'oms-azurelocal',
    # Grafana's namespace (provision-observability.ps1), whose route the HTTPS listener also accepts.
    [string]$MonitoringNamespace = 'observability',
    [string]$TlsSecretName = 'oms-app-tls',
    # Where cert-manager runs: the Certificate Management for Azure Arc extension's namespace.
    [string]$CertManagerNamespace = 'cert-manager',
    # ClusterIssuer that signs the app's and Keycloak's certificates with the site CA.
    [string]$IssuerName = 'site-ca',
    [string]$CaSecretName = 'site-ca',
    [string]$CaCommonName = 'BCD Azure Local Site CA',
    # Where the site CA's certificate is published in the application namespace.
    [string]$SiteCaSecretName = 'oms-site-ca',
    [int]$CertificateDays = 90
)

$ErrorActionPreference = 'Stop'
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '../../..')).Path
. (Join-Path $repoRoot 'scripts/lib/common.ps1')
. (Join-Path $repoRoot 'scripts/lib/cluster.ps1')
. (Join-Path $repoRoot 'scripts/lib/azure.ps1')
Push-Location $repoRoot

$redirectRouteName = "$GatewayName-https-redirect"
# Envoy Gateway's direct response for writes sent to plain HTTP when no redirect keeps their method.
$httpsRequiredFilterName = "$GatewayName-https-required"
# The connected registry's Deployment has its extension's name.
$RegistryDeployment = $RegistryExtensionName
# The field manager this script applies the Gateway API CRDs with: CRDs that only it manages are its own.
$crdFieldManager = 'oms-gateway-api'

# Applies the GatewayClass and the Gateway, with -WithHttps also the HTTPS listener that serves Secret
# -TlsSecretName, and waits until its controller reports each listener serving the current spec.
# Without -WithHttps, before the certificate exists, the redirect to HTTPS goes too, as nothing would
# answer it; apps attach only to the https listener, so none is served over plain HTTP meanwhile.
# Returns the address the load balancer gave the Gateway, once it has one.
function Set-OmsGateway([switch]$WithHttps) {
    $listeners = @(
        @{ name = 'http'; port = 80; protocol = 'HTTP'; allowedRoutes = @{ namespaces = @{ from = 'Same' } } }
    )
    if ($WithHttps) {
        # No host name: browsers send no SNI for https://<ip>, so the one certificate answers every name.
        # Routes in the application namespace and Grafana's attach to this listener.
        $listeners += @{
            name          = 'https'; port = 443; protocol = 'HTTPS'
            tls           = @{ mode = 'Terminate'; certificateRefs = @(@{ name = $TlsSecretName }) }
            allowedRoutes = @{
                namespaces = @{
                    from     = 'Selector'
                    selector = @{
                        matchExpressions = @(@{ key = 'kubernetes.io/metadata.name'; operator = 'In'; values = @($ApplicationNamespace, $MonitoringNamespace) })
                    }
                }
            }
        }
    }
    $gatewaySpec = @{ gatewayClassName = $GatewayClassName; listeners = $listeners }
    # MetalLB refuses a Service that also sets spec.loadBalancerIP, so a chosen address goes in its annotation.
    if ($IngressIp) { $gatewaySpec.infrastructure = @{ annotations = @{ 'metallb.io/loadBalancerIPs' = $IngressIp } } }
    @{
        apiVersion = 'v1'
        kind       = 'List'
        items      = @(
            @{
                apiVersion = 'gateway.networking.k8s.io/v1'
                kind       = 'GatewayClass'
                metadata   = @{ name = $GatewayClassName }
                spec       = @{
                    controllerName = 'gateway.envoyproxy.io/gatewayclass-controller'
                    parametersRef  = @{ group = 'gateway.envoyproxy.io'; kind = 'EnvoyProxy'; name = $GatewayClassName; namespace = $IngressNamespace }
                }
            },
            @{
                # The proxy pods the controller starts run this image, with this pull secret.
                apiVersion = 'gateway.envoyproxy.io/v1alpha1'
                kind       = 'EnvoyProxy'
                metadata   = @{ name = $GatewayClassName; namespace = $IngressNamespace }
                spec       = @{
                    provider = @{
                        type       = 'Kubernetes'
                        kubernetes = @{
                            envoyDeployment = @{
                                container = @{ image = "$PullRegistry/envoyproxy/envoy:$ProxyImageTag" }
                                pod       = @{ imagePullSecrets = @(@{ name = $PullSecretName }) }
                            }
                        }
                    }
                }
            },
            @{
                apiVersion = 'gateway.networking.k8s.io/v1'
                kind       = 'Gateway'
                metadata   = @{ name = $GatewayName; namespace = $ApplicationNamespace }
                spec       = $gatewaySpec
            }
        )
    } | ConvertTo-Json -Depth 12 | kubectl apply --context $KubeContext -f - | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Creating the Gateway '$ApplicationNamespace/$GatewayName' failed." }
    if (-not $WithHttps) {
        Invoke-Checked "deleting HTTPRoute '$ApplicationNamespace/$redirectRouteName'" {
            kubectl delete httproute $redirectRouteName --namespace $ApplicationNamespace --context $KubeContext --ignore-not-found | Out-Null
        }
    }
    Invoke-Checked "Gateway '$ApplicationNamespace/$GatewayName'" {
        kubectl wait gateway/$GatewayName --for=condition=Programmed --timeout=10m --namespace $ApplicationNamespace --context $KubeContext | Out-Null
    }
    foreach ($listener in @('http') + @(if ($WithHttps) { 'https' })) {
        Wait-OmsGatewayListener $KubeContext $ApplicationNamespace $GatewayName $listener
    }
    Wait-OmsGatewayAddress $KubeContext $ApplicationNamespace $GatewayName
}

# Redirects plain HTTP to HTTPS, on the same host and path, once HTTPS serves. 308 keeps the method
# and body, which a POST to the API needs, and so does 307; Envoy Gateway supports both, and refuses
# a code it doesn't support by not accepting the route. A code counts once the route is attached to
# the http listener and a POST to the address, at the host users open (the first of -HostNames, else
# the address), is answered with it, pointing at https on the same host and path. When neither does,
# GET and HEAD are redirected with 301 and every other method is answered 403, "HTTPS required", by
# Envoy Gateway itself (an HTTPRouteFilter's direct response,
# https://gateway.envoyproxy.io/v1.9/tasks/traffic/direct-response/), so a write is never resent as a
# GET. Only this route may be on the http listener: another one would answer plain HTTP instead of
# it, so that stops the script. Returns the code (301 for that fallback), whether it's the fallback,
# and whether the answer was seen: not when this machine can't reach the address.
function Set-OmsRedirect([string]$Address) {
    $probeHost = if ($HostNames) { $HostNames[0] } else { $Address }
    $location = '^https://' + [regex]::Escape($probeHost) + '(:443)?/api/orders$'
    foreach ($code in 308, 307, 301) {
        $fallback = $code -eq 301
        $redirect = @{ type = 'RequestRedirect'; requestRedirect = @{ scheme = 'https'; statusCode = $code } }
        $items = @()
        if ($fallback) {
            $items += @{
                apiVersion = 'gateway.envoyproxy.io/v1alpha1'
                kind       = 'HTTPRouteFilter'
                metadata   = @{ name = $httpsRequiredFilterName; namespace = $ApplicationNamespace }
                spec       = @{
                    directResponse = @{
                        statusCode  = 403
                        contentType = 'text/plain'
                        body        = @{ type = 'Inline'; inline = "HTTPS required: send this request to https:// on the same address.`n" }
                    }
                }
            }
            # A method match wins over none on the same path, so only GET and HEAD are redirected.
            $rules = @(
                @{ matches = @(@{ method = 'GET' }, @{ method = 'HEAD' }); filters = @($redirect) },
                @{ filters = @(@{ type = 'ExtensionRef'; extensionRef = @{ group = 'gateway.envoyproxy.io'; kind = 'HTTPRouteFilter'; name = $httpsRequiredFilterName } }) }
            )
        }
        else {
            $rules = @(@{ filters = @($redirect) })
        }
        $items += @{
            apiVersion = 'gateway.networking.k8s.io/v1'
            kind       = 'HTTPRoute'
            metadata   = @{ name = $redirectRouteName; namespace = $ApplicationNamespace }
            spec       = @{ parentRefs = @(@{ name = $GatewayName; sectionName = 'http' }); rules = $rules }
        }
        @{ apiVersion = 'v1'; kind = 'List'; items = $items } | ConvertTo-Json -Depth 12 | kubectl apply --context $KubeContext -f - | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Creating the HTTPRoute '$ApplicationNamespace/$redirectRouteName' failed." }
        try {
            Wait-OmsRoutesAccepted -KubeContext $KubeContext -Namespace $ApplicationNamespace -GatewayNamespace $ApplicationNamespace `
                -GatewayName $GatewayName -SectionName 'http' -Name $redirectRouteName -TimeoutSeconds $(if ($fallback) { 300 } else { 120 })
        }
        catch {
            if (-not $fallback) { Write-Host "    the redirect with $code isn't accepted: $($_.Exception.Message)" -ForegroundColor Yellow; continue }
            throw
        }
        # Any other route on the http listener would answer its paths over plain HTTP instead of
        # the redirect; the app's routes go only on https. A parent reference reaches that listener
        # as Gateway API resolves it: this Gateway (its kind, and its namespace, the route's when
        # unset), then the listener by name, or, without one, by port (any port when unset).
        $routes = Invoke-Checked "reading the HTTPRoutes in '$ApplicationNamespace'" {
            kubectl get httproutes.gateway.networking.k8s.io --namespace $ApplicationNamespace --context $KubeContext --output json
        } | Out-String | ConvertFrom-Json
        $onHttp = @($routes.items | Where-Object {
                $_.metadata.name -ne $redirectRouteName -and
                @($_.spec.parentRefs | Where-Object {
                        $_.name -eq $GatewayName -and
                        (-not $_.kind -or $_.kind -eq 'Gateway') -and
                        (-not $_.namespace -or $_.namespace -eq $ApplicationNamespace) -and
                        ($_.sectionName -eq 'http' -or (-not $_.sectionName -and (-not $_.port -or "$($_.port)" -eq '80')))
                    })
            } | ForEach-Object { $_.metadata.name })
        if ($onHttp) {
            throw "HTTPRoute $($onHttp -join ', ') in '$ApplicationNamespace' is on the http listener of Gateway '$GatewayName' and would answer plain HTTP instead of the redirect to HTTPS. Delete it (kubectl delete httproute $($onHttp -join ' ') --namespace $ApplicationNamespace --context $KubeContext), or move it to the https listener, then run this again."
        }
        try {
            if ($fallback) {
                $expectRedirect = { param($answer) $answer.Status -eq 301 -and $answer.Location -match $location }.GetNewClosure()
                $verified = $true
                foreach ($method in 'GET', 'HEAD') {
                    if ($verified) {
                        $verified = Assert-OmsEndpoint -Address $Address -HostName $probeHost -Scheme http -Path '/api/orders' -Method $method `
                            -Expect $expectRedirect -Expected "301 to https://$probeHost/api/orders"
                    }
                }
                if ($verified) {
                    $verified = Assert-OmsEndpoint -Address $Address -HostName $probeHost -Scheme http -Path '/api/orders' -Method POST `
                        -Expect { param($answer) $answer.Status -eq 403 -and -not $answer.Location -and $answer.Body -match 'HTTPS required' } `
                        -Expected '403 with "HTTPS required" and no redirect'
                }
            }
            else {
                $expect = { param($answer) $answer.Status -eq $code -and $answer.Location -match $location }.GetNewClosure()
                $verified = Assert-OmsEndpoint -Address $Address -HostName $probeHost -Scheme http -Path '/api/orders' -Method POST `
                    -Expect $expect -Expected "$code to https://$probeHost/api/orders"
            }
        }
        catch {
            if (-not $fallback) { Write-Host "    the redirect with $code is accepted but doesn't answer as it should: $($_.Exception.Message)" -ForegroundColor Yellow; continue }
            throw
        }
        if (-not $fallback) {
            Invoke-Checked "deleting HTTPRouteFilter '$ApplicationNamespace/$httpsRequiredFilterName'" {
                kubectl delete httproutefilters.gateway.envoyproxy.io $httpsRequiredFilterName --namespace $ApplicationNamespace --context $KubeContext --ignore-not-found | Out-Null
            }
        }
        return [pscustomobject]@{ Code = $code; Fallback = $fallback; Verified = [bool]$verified }
    }
}

# Checks that the connected registry holds every image in $References, waiting up to
# -SyncTimeoutMinutes while it syncs them, and returns what it found: Present; Missing, when it
# answers "not found"; Forbidden, when it still answers HTTP 403 at the end, which it does for a
# repository until it has synced the pull token's access to it, and for good for one outside the
# token's scope; or Unreachable for any other answer. oras runs in a Pod next to the registry,
# reaching it on its ClusterIP with the pull secret and the registry CA; how the Pod ended, its log
# and its events are read before it's deleted. A rejected credential (HTTP 401) and a Pod that can't
# start stop it, with what kubelet said.
function Test-OmsRegistrySync([string[]]$References) {
    $script = @'
deadline=$(( $(date +%s) + $TIMEOUT_SECONDS ))
while :; do
  missing=""; forbidden=""; failing=""
  for reference in $IMAGES; do
    if ! result=$(oras resolve --registry-config /auth/.dockerconfigjson --ca-file /ca/ca.crt "$REGISTRY/$reference" 2>&1); then
      echo "$reference: $result"
      case "$result" in
        *"status code 401"*) exit 4 ;;
        *"status code 403"*) forbidden="$forbidden $reference" ;;
        *"not found"*) missing="$missing $reference" ;;
        *) failing="$failing $reference" ;;
      esac
    fi
  done
  if [ -z "$missing$forbidden$failing" ]; then echo "all present"; exit 0; fi
  if [ "$(date +%s)" -ge "$deadline" ]; then
    echo "after $TIMEOUT_SECONDS seconds: forbidden:$forbidden; not found:$missing; other errors:$failing"
    if [ -n "$failing" ]; then exit 6; fi
    if [ -n "$forbidden" ]; then exit 5; fi
    exit 3
  fi
  sleep 20
done
'@
    $timeoutSeconds = $SyncTimeoutMinutes * 60
    $pod = @{
        apiVersion = 'v1'
        kind       = 'Pod'
        metadata   = @{ name = 'oms-registry-check'; namespace = $ApplicationNamespace }
        spec       = @{
            restartPolicy         = 'Never'
            activeDeadlineSeconds = 2 * $timeoutSeconds + 300
            imagePullSecrets      = @(@{ name = $PullSecretName })
            securityContext       = @{ runAsNonRoot = $true; runAsUser = 65534; runAsGroup = 65534; seccompProfile = @{ type = 'RuntimeDefault' } }
            containers            = @(@{
                    name            = 'oras'
                    image           = "$PullRegistry/$RegistryClientImage"
                    # A Windows checkout can give the here-string CRLF line ends, which sh can't parse.
                    command         = @('/bin/sh', '-c', ($script -replace "`r", ''))
                    env             = @(
                        @{ name = 'REGISTRY'; value = $PullRegistry },
                        @{ name = 'TIMEOUT_SECONDS'; value = "$timeoutSeconds" },
                        @{ name = 'IMAGES'; value = ($References -join ' ') })
                    securityContext = @{ allowPrivilegeEscalation = $false; readOnlyRootFilesystem = $true; capabilities = @{ drop = @('ALL') } }
                    volumeMounts    = @(
                        @{ name = 'auth'; mountPath = '/auth'; readOnly = $true },
                        @{ name = 'ca'; mountPath = '/ca'; readOnly = $true })
                })
            volumes               = @(
                @{ name = 'auth'; secret = @{ secretName = $PullSecretName } },
                @{ name = 'ca'; configMap = @{ name = $RegistryCaConfigMapName } })
        }
    }
    # oras itself comes from the connected registry, so its pull is given as long as the images'.
    $run = Invoke-OmsCheckPod -KubeContext $KubeContext -Namespace $ApplicationNamespace -Pod $pod `
        -PullTimeoutSeconds $timeoutSeconds -TimeoutSeconds (2 * $timeoutSeconds + 300)
    $evidence = (@("ended: $($run.Reason)", $run.Log, $run.Events) | Where-Object { $_ }) -join "`n"
    $credentialHint = "Issue a new one with scripts/infra/azurelocal/connected-registry.ps1 -NewPullCredential (with up.ps1: Registry.NewPullCredential true in scripts/settings.json, for one run)."
    if ($run.PullError) {
        $image = "$PullRegistry/$RegistryClientImage"
        if ($run.PullError -match '\b401\b|unauthorized') {
            throw "The connected registry rejected the credential in Secret '$ApplicationNamespace/$PullSecretName' (HTTP 401) when kubelet pulled $image. $credentialHint`n$evidence"
        }
        Write-Host "    kubelet couldn't pull ${image}: $($run.PullError)" -ForegroundColor Yellow
        if ($run.PullError -match '\b403\b|forbidden|denied') { return 'Forbidden' }
        if ($run.PullError -match 'not found|manifest unknown|NotFound') { return 'Missing' }
        return 'Unreachable'
    }
    switch ($run.ExitCode) {
        0 { return 'Present' }
        3 { Write-Host $run.Log; return 'Missing' }
        5 { Write-Host $run.Log; return 'Forbidden' }
        6 { Write-Host $run.Log; return 'Unreachable' }
        4 { throw "The connected registry rejected the credential in Secret '$ApplicationNamespace/$PullSecretName' (HTTP 401). $credentialHint`n$evidence" }
        default { throw "The registry check in '$ApplicationNamespace' didn't run to its end, so the connected registry's content is unknown.`n$evidence" }
    }
}

# The Gateway API CRDs are the cluster's, not one controller's. This installs them when there are
# none and updates them only when it installed them itself (field manager $crdFieldManager). A set
# another installer manages it uses as it is, as Envoy Gateway's Helm install describes for CRDs a
# provider manages (https://gateway.envoyproxy.io/v1.9/install/install-helm/), once it's of
# -GatewayApiVersion's minor release and one channel and serves the versions Envoy Gateway's
# controller reads: GatewayClass, Gateway and HTTPRoute at v1, ReferenceGrant at v1beta1. It never
# takes a field another installer manages (no --force-conflicts): a server-side dry run of each set
# it writes comes before the first write, and a conflict stops it. Every check runs before either
# set is written, so a refusal leaves the cluster as it was.
function Install-OmsGatewayCrds {
    # As hashtables: a CRD's schema can have keys that differ only in case (proxyURL and proxyUrl),
    # which ConvertFrom-Json refuses otherwise.
    $all = @((Invoke-Checked 'reading the CRDs' {
                kubectl get crd --context $KubeContext --show-managed-fields --output json
            } | Out-String | ConvertFrom-Json -AsHashtable).items)
    $managers = {
        param($crd)
        @($crd.metadata.managedFields | Where-Object { -not $_.subresource } | ForEach-Object { $_.manager } | Sort-Object -Unique)
    }
    $gatewayApi = @($all | Where-Object { $_.spec.group -in 'gateway.networking.k8s.io', 'gateway.networking.x-k8s.io' })
    $wanted = [version]($GatewayApiVersion.TrimStart('v') -replace '-.*$', '')
    $bundles = @($gatewayApi | ForEach-Object { "$($_.metadata.annotations.'gateway.networking.k8s.io/bundle-version')" } | Sort-Object -Unique)
    $channels = @($gatewayApi | ForEach-Object { "$($_.metadata.annotations.'gateway.networking.k8s.io/channel')" } | Sort-Object -Unique)
    $describe = ($gatewayApi | ForEach-Object {
            "$($_.metadata.name) $($_.metadata.annotations.'gateway.networking.k8s.io/bundle-version') $($_.metadata.annotations.'gateway.networking.k8s.io/channel') (managed by $((& $managers $_) -join ', '))"
        }) -join "`n  "
    $stop = "Nothing was changed. Bring the Gateway API CRDs to $GatewayApiVersion, one channel, with whatever installed them, or remove them once nothing uses them; see the compatibility matrix, https://gateway.envoyproxy.io/news/releases/matrix/. They are:`n  $describe"
    $applyGatewayApi = $null
    if (-not $gatewayApi) {
        $applyGatewayApi = 'experimental'
    }
    elseif (-not @($gatewayApi | Where-Object { @(& $managers $_ | Where-Object { $_ -ne $crdFieldManager }) })) {
        # Only this script's: update them, keeping their channel.
        $newer = @($bundles | Where-Object { $_ -and [version]($_.TrimStart('v') -replace '-.*$', '') -gt $wanted })
        if ($newer -or $channels.Count -ne 1) {
            throw "The Gateway API CRDs this script installed are newer than $GatewayApiVersion, or of more than one channel. $stop"
        }
        $applyGatewayApi = $channels[0]
    }
    else {
        $compatible = $bundles.Count -eq 1 -and $bundles[0] -and $channels.Count -eq 1 -and $channels[0]
        if ($compatible) {
            $found = [version]($bundles[0].TrimStart('v') -replace '-.*$', '')
            $compatible = $found.Major -eq $wanted.Major -and $found.Minor -eq $wanted.Minor
        }
        # What the controller lists and watches (gateway-api's v1 and v1beta1 packages in Envoy Gateway's provider).
        $needed = [ordered]@{ gatewayclasses = 'v1'; gateways = 'v1'; httproutes = 'v1'; referencegrants = 'v1beta1' }
        $unserved = @($needed.Keys | Where-Object {
                $name = "$_.gateway.networking.k8s.io"
                $version = $needed[$_]
                -not @($gatewayApi | Where-Object { $_.metadata.name -eq $name } | ForEach-Object { $_.spec.versions } | Where-Object { $_.served -and $_.name -eq $version })
            } | ForEach-Object { "$_.gateway.networking.k8s.io $($needed[$_])" })
        if (-not $compatible -or $unserved) {
            throw "The Gateway API CRDs on the cluster were installed by something else, and aren't all of Gateway API $($wanted.Major).$($wanted.Minor) and one channel$(if ($unserved) { ", or don't serve $($unserved -join ', ')" }), which Envoy Gateway $ChartVersion needs. $stop"
        }
    }

    # Envoy Gateway's CRDs belong to this release's controller, unless another one is on the cluster.
    $envoyGateway = @($all | Where-Object { $_.spec.group -eq 'gateway.envoyproxy.io' })
    $foreign = @($envoyGateway | Where-Object {
            $release = $_.metadata.annotations.'meta.helm.sh/release-name'
            $release -and ($release -ne 'eg' -or $_.metadata.annotations.'meta.helm.sh/release-namespace' -ne $IngressNamespace)
        } | ForEach-Object { "$($_.metadata.name) (Helm release $($_.metadata.annotations.'meta.helm.sh/release-namespace')/$($_.metadata.annotations.'meta.helm.sh/release-name'))" })
    $releases = @((Invoke-Checked 'helm list' { helm list --all-namespaces --kube-context $KubeContext --output json } | Out-String | ConvertFrom-Json) |
        Where-Object { $_.chart -like 'gateway-helm-*' -and -not ($_.name -eq 'eg' -and $_.namespace -eq $IngressNamespace) } |
        ForEach-Object { "$($_.namespace)/$($_.name) ($($_.chart))" })
    if ($foreign -or $releases) {
        throw "Another Envoy Gateway is on the cluster: $(@($foreign) + @($releases) -join ', '). Nothing was changed. Use it, with -IngressNamespace set to its namespace and its release named eg, or remove it first."
    }

    # Rendered, then checked against the API server, before the first write.
    $sets = @()
    if ($applyGatewayApi) {
        $sets += [pscustomobject]@{
            What = "the Gateway API $GatewayApiVersion CRDs ($applyGatewayApi channel)"
            Yaml = (Invoke-Checked 'helm template eg-crds (Gateway API)' {
                    helm template eg-crds oci://docker.io/envoyproxy/gateway-crds-helm --version $ChartVersion `
                        --set crds.gatewayAPI.enabled=true --set "crds.gatewayAPI.channel=$applyGatewayApi" --set crds.envoyGateway.enabled=false
                }) -join "`n"
        }
    }
    $sets += [pscustomobject]@{
        What = "Envoy Gateway $ChartVersion's CRDs"
        Yaml = (Invoke-Checked 'helm template eg-crds (Envoy Gateway)' {
                helm template eg-crds oci://docker.io/envoyproxy/gateway-crds-helm --version $ChartVersion `
                    --set crds.gatewayAPI.enabled=false --set crds.envoyGateway.enabled=true
            }) -join "`n"
    }
    # Server-side: the CRDs are too large for the last-applied annotation. Without --force-conflicts
    # the API server refuses to change a field another field manager set to another value.
    foreach ($set in $sets) {
        $output = $set.Yaml | kubectl apply --server-side --dry-run=server --field-manager $crdFieldManager --context $KubeContext -f - 2>&1
        if ($LASTEXITCODE -ne 0) {
            throw "Nothing was changed: the API server refuses $($set.What), as field manager ${crdFieldManager}:`n$(($output | Out-String).Trim())`nA conflict means another installer manages those fields: update them to Envoy Gateway $ChartVersion's with it, or remove it, then run this again."
        }
    }
    if (-not $applyGatewayApi) {
        Write-Host "    keeping the Gateway API $($bundles[0]) CRDs ($($channels[0]) channel) another installer manages" -ForegroundColor DarkGray
    }
    foreach ($set in $sets) {
        Write-Host "==> $($set.What)" -ForegroundColor Cyan
        $set.Yaml | kubectl apply --server-side --field-manager $crdFieldManager --context $KubeContext -f - | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Applying $($set.What) failed." }
    }
}

try {
    # Before anything changes: the Kubernetes versions Envoy Gateway supports (preflight.ps1 checks the same).
    $serverVersion = Assert-OmsIngressKubernetesVersion -KubeContext $KubeContext
    if (-not $PullRegistry) {
        $PullRegistry = Get-OmsPullRegistry $KubeContext $ApplicationNamespace $PullSecretName
        if (-not $PullRegistry) {
            throw "No pull secret '$PullSecretName' in '$ApplicationNamespace' to read the connected registry's address from. Run scripts/infra/azurelocal/connected-registry.ps1 first, or pass -PullRegistry."
        }
    }
    # Keep the address the app already has, so re-running never moves it.
    if (-not $IngressIp) { $IngressIp = Get-OmsGatewayAddress $KubeContext $ApplicationNamespace $GatewayName }

    # ------------------------------------------------------------------------------------------
    # 1. Envoy Gateway: its CRDs, then the controller, pulled from the connected registry
    # ------------------------------------------------------------------------------------------
    Write-Host "==> Envoy Gateway $ChartVersion on Kubernetes $serverVersion" -ForegroundColor Cyan
    Install-OmsGatewayCrds

    Write-Host "==> Installing Envoy Gateway $ChartVersion" -ForegroundColor Cyan
    # Kubelet would retry the pulls for as long as Helm waits, but a connected registry can stop
    # storing what it syncs while it still reports Online (seen with 1.5.2, whose log then shows a
    # panic for each blob it syncs). A restart clears that: as it starts, the registry syncs its
    # scope again, keeping what its volume holds.
    Write-Host "    waiting for the connected registry ($PullRegistry) to sync its images" -ForegroundColor DarkGray
    $gatewayImages = @("envoyproxy/gateway:$ChartVersion", "envoyproxy/envoy:$ProxyImageTag")
    $sync = Test-OmsRegistrySync $gatewayImages
    if ($sync -ne 'Present') {
        Write-Host "    $sync after $SyncTimeoutMinutes minutes; restarting the connected registry ('$RegistryNamespace/$RegistryDeployment')" -ForegroundColor Yellow
        Invoke-Checked "restarting '$RegistryNamespace/$RegistryDeployment'" {
            kubectl rollout restart deployment/$RegistryDeployment --namespace $RegistryNamespace --context $KubeContext | Out-Null
        }
        Invoke-Checked "waiting for '$RegistryNamespace/$RegistryDeployment' to restart" {
            kubectl rollout status deployment/$RegistryDeployment --namespace $RegistryNamespace --context $KubeContext --timeout=10m | Out-Null
        }
        $sync = Test-OmsRegistrySync $gatewayImages
        $registryLog = "kubectl logs deployment/$RegistryDeployment --namespace $RegistryNamespace --context $KubeContext"
        switch ($sync) {
            'Present' { }
            'Forbidden' {
                throw "The connected registry still refuses $($gatewayImages -join ' and ') (HTTP 403) after a restart: the pull credential's scope doesn't cover them. Check that connected-registry.ps1 has run since this sample's repositories changed (its -Repositories, from scripts/settings.json Registry), then the registry's log: $registryLog"
            }
            'Missing' {
                throw "The connected registry still lacks $($gatewayImages -join ' and ') after a restart. Check that import-images.ps1 put them in the cloud registry and connected-registry.ps1 has run since, then the registry's log: $registryLog"
            }
            default {
                throw "The connected registry didn't answer for $($gatewayImages -join ' and ') after a restart. Check the registry's log: $registryLog"
            }
        }
    }
    Copy-OmsPullSecret -KubeContext $KubeContext -Namespace $IngressNamespace -SourceNamespace $ApplicationNamespace -SecretName $PullSecretName
    # infra/azurelocal/envoy-gateway-values.yaml holds the settings; only the site values are set here.
    $values = Join-Path $repoRoot 'infra/azurelocal/envoy-gateway-values.yaml'
    $siteValues = @(
        '--set', "global.imageRegistry=$PullRegistry",
        '--set', "global.imagePullSecrets[0].name=$PullSecretName"
    )
    Invoke-Checked 'helm upgrade --install eg' {
        helm upgrade --install eg oci://docker.io/envoyproxy/gateway-helm --version $ChartVersion `
            --namespace $IngressNamespace --create-namespace --kube-context $KubeContext `
            --values $values @siteValues --wait --timeout 20m
    }

    # ------------------------------------------------------------------------------------------
    # 2. The Gateway, first with only its http listener: the load balancer gives its Service an
    #    address, which the certificate needs, and the certificate is what the HTTPS listener needs.
    # ------------------------------------------------------------------------------------------
    Set-OmsNamespace $KubeContext $ApplicationNamespace
    $where = if ($IngressIp) { "on $IngressIp" } else { 'on the first free load balancer address' }
    Write-Host "==> Gateway '$ApplicationNamespace/$GatewayName' $where" -ForegroundColor Cyan
    # A re-run keeps serving HTTPS: the certificate is already there.
    $assigned = Set-OmsGateway -WithHttps:(Test-OmsResource $KubeContext $ApplicationNamespace 'secret' $TlsSecretName)
    if (-not $assigned) { throw 'The Gateway got no address. Check that the cluster has a load balancer with free addresses.' }
    if ($IngressIp -and $assigned -ne $IngressIp) { throw "The Gateway got address '$assigned', expected $IngressIp." }
    $IngressIp = $assigned

    # ------------------------------------------------------------------------------------------
    # 3. Site CA, and a cert-manager ClusterIssuer that signs with it. cert-manager (the Certificate
    #    Management extension) serves the whole cluster and keeps renewing while the site is cut
    #    off from Azure. A ClusterIssuer reads its CA from cert-manager's namespace.
    # ------------------------------------------------------------------------------------------
    Write-Host "==> ClusterIssuer '$IssuerName' (site CA)" -ForegroundColor Cyan
    if (-not (Test-OmsResource $KubeContext '' 'crd' 'clusterissuers.cert-manager.io')) {
        throw 'cert-manager is not installed. The cluster gets it, as the Certificate Management extension, from scripts/infra/azurelocal/provision-infra.ps1.'
    }
    # A CA Secret that cert-manager didn't issue is one you brought, and is used as it is.
    $issuedBy = Invoke-Checked "reading Secret '$CertManagerNamespace/$CaSecretName'" {
        kubectl get secret $CaSecretName --namespace $CertManagerNamespace --context $KubeContext --ignore-not-found `
            --output 'jsonpath={.metadata.annotations.cert-manager\.io/certificate-name}'
    }
    if ((Test-OmsResource $KubeContext $CertManagerNamespace 'secret' $CaSecretName) -and -not $issuedBy) {
        Write-Host "    using your CA in Secret '$CertManagerNamespace/$CaSecretName'" -ForegroundColor DarkGray
    }
    else {
        # Self-signed, for ten years. Renewal keeps the key, so what already trusts the CA still does.
        @"
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: $IssuerName-selfsigned
spec:
  selfSigned: {}
---
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: $CaSecretName
  namespace: $CertManagerNamespace
spec:
  isCA: true
  commonName: $CaCommonName
  secretName: $CaSecretName
  duration: 87600h
  privateKey:
    algorithm: RSA
    size: 3072
    rotationPolicy: Never
  issuerRef:
    kind: ClusterIssuer
    name: $IssuerName-selfsigned
"@ | kubectl apply --context $KubeContext -f - | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Requesting the site CA '$CertManagerNamespace/$CaSecretName' failed." }
        Wait-OmsCertificate $KubeContext $CertManagerNamespace $CaSecretName
    }
    @"
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: $IssuerName
spec:
  ca:
    secretName: $CaSecretName
"@ | kubectl apply --context $KubeContext -f - | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Creating the ClusterIssuer '$IssuerName' failed." }
    Invoke-Checked "ClusterIssuer '$IssuerName'" {
        kubectl wait clusterissuer/$IssuerName --for=condition=Ready --timeout=120s --context $KubeContext | Out-Null
    }
    $caCertPem = Get-OmsSecretValue -KubeContext $KubeContext -Namespace $CertManagerNamespace -Name $CaSecretName -Key 'tls.crt'

    # ------------------------------------------------------------------------------------------
    # 4. The application's TLS certificate, renewed by cert-manager 30 days before it expires.
    #    The Gateway picks up a renewed certificate without a restart.
    # ------------------------------------------------------------------------------------------
    Write-Host "==> TLS certificate for https://$IngressIp $(if ($HostNames) { "($($HostNames -join ', '))" })" -ForegroundColor Cyan
    $certificate = @{
        apiVersion = 'cert-manager.io/v1'
        kind       = 'Certificate'
        metadata   = @{ name = $TlsSecretName; namespace = $ApplicationNamespace }
        spec       = @{
            secretName  = $TlsSecretName
            ipAddresses = @($IngressIp)
            duration    = "$($CertificateDays * 24)h"
            renewBefore = '720h'
            privateKey  = @{ algorithm = 'RSA'; size = 2048; rotationPolicy = 'Always' }
            issuerRef   = @{ kind = 'ClusterIssuer'; name = $IssuerName }
        }
    }
    if ($HostNames) {
        $certificate.spec.commonName = $HostNames[0]
        $certificate.spec.dnsNames = @($HostNames)
    }
    $certificate | ConvertTo-Json -Depth 5 | kubectl apply --context $KubeContext -f - | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Creating the Certificate '$ApplicationNamespace/$TlsSecretName' failed." }
    Wait-OmsCertificate $KubeContext $ApplicationNamespace $TlsSecretName

    # ------------------------------------------------------------------------------------------
    # 5. The HTTPS listener, then, once the address answers HTTPS with the certificate, the
    #    redirect from plain HTTP.
    # ------------------------------------------------------------------------------------------
    Write-Host "==> HTTPS listener on Gateway '$ApplicationNamespace/$GatewayName'" -ForegroundColor Cyan
    $null = Set-OmsGateway -WithHttps
    # The handshake checks the certificate. Once the app is deployed on this listener its page
    # answers; before, Envoy answers 404, as for any path no route has.
    $web = Invoke-Checked "reading HTTPRoute '$ApplicationNamespace/web'" {
        kubectl get httproutes.gateway.networking.k8s.io web --namespace $ApplicationNamespace --context $KubeContext --ignore-not-found --output json
    }
    if ("$web".Trim() -and @((($web | Out-String) | ConvertFrom-Json).spec.parentRefs | Where-Object { $_.name -eq $GatewayName -and $_.sectionName -eq 'https' })) {
        Wait-OmsRoutesAccepted -KubeContext $KubeContext -Namespace $ApplicationNamespace -GatewayNamespace $ApplicationNamespace `
            -GatewayName $GatewayName -SectionName 'https' -Name 'web'
        $null = Assert-OmsEndpoint -Address $IngressIp -HostName $IngressIp -Scheme https -Path '/' -CaPem $caCertPem `
            -Expect { param($answer) $answer.Status -ge 200 -and $answer.Status -lt 300 } -Expected 'the app, over HTTPS with the site CA certificate (2xx)'
    }
    else {
        $null = Assert-OmsEndpoint -Address $IngressIp -HostName $IngressIp -Scheme https -Path '/' -CaPem $caCertPem `
            -Expect { param($answer) $answer.Status -eq 404 } -Expected 'HTTPS with the site CA certificate (404, with the app not deployed on it yet)'
    }
    Write-Host "==> Redirecting http://$IngressIp to HTTPS" -ForegroundColor Cyan
    $redirect = Set-OmsRedirect -Address $IngressIp
    $unchecked = if (-not $redirect.Verified) { "; its answer wasn't checked" }
    if ($redirect.Fallback) {
        Write-Warning "Envoy Gateway redirects neither with 308 nor with 307, which keep a request's method and body: plain HTTP GET and HEAD are redirected with 301, and other methods are answered 403, HTTPS required$unchecked. Use https:// addresses."
    }
    elseif ($unchecked) {
        Write-Host "    plain HTTP is redirected with $($redirect.Code)$unchecked" -ForegroundColor Yellow
    }

    # The site CA's certificate (public), for the app's pods and jobs to verify the servers it
    # signs, such as PostgreSQL.
    Set-OmsSecret -KubeContext $KubeContext -Namespace $ApplicationNamespace -Name $SiteCaSecretName -Data @{ 'ca.crt' = $caCertPem }

    $notAfter = Invoke-Checked "reading Certificate '$ApplicationNamespace/$TlsSecretName'" {
        kubectl get certificate $TlsSecretName --namespace $ApplicationNamespace --context $KubeContext --output 'jsonpath={.status.notAfter}'
    }
    Write-Host "    valid until $notAfter; renewed automatically" -ForegroundColor DarkGray

    $caFile = Join-Path $repoRoot 'bcd-site-ca.crt'
    [IO.File]::WriteAllText($caFile, $caCertPem)
    Write-Host "`nIngress ready: https://$IngressIp  (Gateway '$ApplicationNamespace/$GatewayName', TLS secret '$ApplicationNamespace/$TlsSecretName', issuer '$IssuerName')" -ForegroundColor Green
    Write-Host "Trust the site CA on a machine outside the domain (once; it shows a confirmation prompt):"
    Write-Host "  Import-Certificate -FilePath $caFile -CertStoreLocation Cert:\CurrentUser\Root"
    Write-Host "Opening the .crt and leaving the store on 'automatic' files it under Intermediate CAs, which browsers do not trust." -ForegroundColor DarkGray
}
finally {
    Pop-Location
}