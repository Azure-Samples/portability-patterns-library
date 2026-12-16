<#
.SYNOPSIS
    Gives applications on AKS a public HTTPS address: a Gateway API Gateway on AKS application
    routing's Istio implementation (enabled by infra/azure/platform-resources.bicep), with an Azure
    DNS name and a Let's Encrypt certificate.

.DESCRIPTION
    Platform layer, the Azure counterpart of scripts/infra/azurelocal/provision-ingress.ps1. Applications
    only declare ports; the Recipe Pack tells the routes Recipe to publish them through this
    Gateway (see recipe-packs/azure.bicep at the repository root), so deploy/app.bicep is the same as on Azure Local.

      1. Creates the Gateway -GatewayName in -IngressNamespace, of GatewayClass approuting-istio,
         once AKS has created that GatewayClass. Application routing runs its Istio proxies in that
         namespace, behind a public IP that gets the DNS name <DnsLabel>.<region>.cloudapp.azure.com,
         which the script checks with az; it stops first when another Service holds that name. Its
         HTTP listener accepts routes only from that namespace: the redirect to HTTPS, the answer to
         writes sent to http:// and cert-manager's HTTP-01 challenges. The app is published only on
         the HTTPS listener.
      2. Installs cert-manager, with its Gateway API support on, and a ClusterIssuer for the
         Gateway: Let's Encrypt with HTTP-01 challenges answered through the Gateway's HTTP
         listener, or with -PrivateCa a CA kept in the cluster. Use -PrivateCa where policy blocks
         inbound internet traffic (Let's Encrypt cannot reach the challenge); trust the CA printed
         at the end on the machines that open the app.
      3. Creates that CA in the cluster either way: it issues the certificates of the app's own
         services, which only callers in the cluster reach.
      4. Requests the Gateway's certificate for the DNS name into Secret -IngressTlsSecretName in
         -IngressNamespace, adds the HTTPS listener that serves it to -AppNamespace's routes, waits
         until the Gateway reports that listener serving, and checks the certificate it serves.
         After a failed issuance cert-manager waits 1 hour before trying again (then 2, 4, ... up to
         32 hours), so a run that finds the last issuance failed starts a new one straight away, as
         cmctl renew does.
      5. Redirects plain HTTP to HTTPS. With 308, and else 307, a client repeats a POST with its
         body. Gateway API makes both extended features, so each is used only where the cluster's
         Gateway API admits the code, the controller accepts the route, and either a POST to the
         Gateway gets the code back or, where this machine can't reach the Gateway, the
         GatewayClass lists the feature (HTTPRoute308RedirectStatusCode,
         HTTPRoute307RedirectStatusCode). Otherwise GET and HEAD are redirected with 301, and other
         methods go to a small responder in -IngressNamespace (Envoy, from Docker Hub) that answers
         403 "HTTPS required", so a write sent to http:// is refused rather than repeated as a GET;
         the script checks GET, HEAD and POST. The app's pages and their API calls use https://.

    Idempotent. Run after scripts/infra/azure/provision-infra.ps1. Reads the cluster's public IPs
    with az, which must be signed in.

.EXAMPLE
    ./scripts/infra/azure/provision-ingress.ps1 -DnsLabel bcd-orders-demo -KubeContext <cluster-context>

.EXAMPLE
    ./scripts/infra/azure/provision-ingress.ps1 -DnsLabel bcd-orders-demo -KubeContext <cluster-context> -PrivateCa
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidatePattern('^[a-z][a-z0-9-]{1,61}[a-z0-9]$')]
    [string]$DnsLabel,

    [Parameter(Mandatory = $true)][string]$KubeContext,
    # The cluster's subscription, whose public IPs az reads; empty: az's current one.
    [string]$SubscriptionId,
    # The Gateway that publishes the apps, and its namespace, where application routing runs its
    # Istio proxies and cert-manager its HTTP-01 solver.
    [string]$GatewayName = 'oms-gateway',
    [string]$IngressNamespace = 'oms-ingress',
    [string]$GatewayClassName = 'approuting-istio',
    # The application's namespace, whose routes the Gateway accepts.
    [string]$AppNamespace = 'oms-azure',
    # Secret in -IngressNamespace with the Gateway's certificate; deploy/azure.ps1 reads its CA with
    # -PrivateCa. Set it once, in the Common settings, for both.
    [string]$IngressTlsSecretName = 'app-tls',
    [string]$CertManagerVersion = 'v1.21.2',
    # The Gateway's Let's Encrypt issuer.
    [string]$IssuerName = 'letsencrypt',
    [string]$AcmeServer = 'https://acme-v02.api.letsencrypt.org/directory',
    [switch]$PrivateCa,
    [string]$PrivateIssuerName = 'bcd-private-ca',
    [string]$PrivateCaCommonName = 'BCD Azure Demo CA',
    # The responder that refuses writes sent to http:// where the Gateway can't redirect them with
    # 308 or 307: Envoy, the release Envoy Gateway v1.9.4 runs on Azure Local.
    [string]$HttpsRequiredImage = 'docker.io/envoyproxy/envoy:distroless-v1.39.6'
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../../lib/common.ps1')
. (Join-Path $PSScriptRoot '../../lib/cluster.ps1')

$dnsLabelAnnotation = 'service.beta.kubernetes.io/azure-dns-label-name'
$redirectRouteName = "$GatewayName-https-redirect"
$httpsRequiredName = "$GatewayName-https-required"
$httpsRequiredBody = 'HTTPS required: send this request to https:// on the same address.'
$subscription = @(if ($SubscriptionId) { '--subscription', $SubscriptionId })

# One object, as a hashtable; nothing when it doesn't exist. Throws when the cluster can't be read.
function Get-OmsObject([string]$Kind, [string]$Name, [string]$Namespace) {
    $namespaceArguments = if ($Namespace) { @('--namespace', $Namespace) } else { @() }
    $json = kubectl get $Kind $Name @namespaceArguments --context $KubeContext --ignore-not-found --output json
    if ($LASTEXITCODE -ne 0) { throw "Reading $Kind '$Name' failed." }
    if ("$json".Trim()) { ($json | Out-String) | ConvertFrom-Json -AsHashtable }
}

# Applies the Gateway, with its HTTP listener and, with -WithHttps, its HTTPS listener serving Secret
# -IngressTlsSecretName, and waits until they serve. $Label is the DNS name for its public IP. The
# HTTP listener accepts routes only from -IngressNamespace (the redirect, the HTTPS-required
# responder's and cert-manager's challenges): the app goes only on the HTTPS listener, so it never
# answers on plain HTTP. Without -WithHttps the redirect goes. Annotation oms.portability/dns-label
# says which name it's for; deploy/azure.ps1 reads it. Returns the Gateway's address.
function Set-OmsGateway([string]$Label, [switch]$WithHttps) {
    $listeners = @(
        @{
            name = 'http'; port = 80; protocol = 'HTTP'
            allowedRoutes = @{
                namespaces = @{
                    from     = 'Selector'
                    selector = @{ matchExpressions = @(@{ key = 'kubernetes.io/metadata.name'; operator = 'In'; values = @($IngressNamespace) }) }
                }
            }
        }
    )
    if ($WithHttps) {
        $listeners += @{
            name          = 'https'; port = 443; protocol = 'HTTPS'
            tls           = @{ mode = 'Terminate'; certificateRefs = @(@{ name = $IngressTlsSecretName }) }
            allowedRoutes = @{
                namespaces = @{
                    from     = 'Selector'
                    selector = @{ matchExpressions = @(@{ key = 'kubernetes.io/metadata.name'; operator = 'In'; values = @($AppNamespace) }) }
                }
            }
        }
    }
    @{
        apiVersion = 'gateway.networking.k8s.io/v1'
        kind       = 'Gateway'
        metadata   = @{
            name        = $GatewayName; namespace = $IngressNamespace
            annotations = @{ 'oms.portability/dns-label' = $DnsLabel }
        }
        spec       = @{
            gatewayClassName = $GatewayClassName
            # Annotations here reach the proxies' load balancer Service: Azure gives its public IP the DNS name.
            infrastructure   = @{ annotations = @{ $dnsLabelAnnotation = $Label } }
            listeners        = $listeners
        }
    } | ConvertTo-Json -Depth 15 | kubectl apply --context $KubeContext -f - | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Applying the Gateway '$IngressNamespace/$GatewayName' failed." }
    if (-not $WithHttps) {
        Invoke-Checked "deleting HTTPRoute '$IngressNamespace/$redirectRouteName'" {
            kubectl delete httproute $redirectRouteName --namespace $IngressNamespace --context $KubeContext --ignore-not-found | Out-Null
        }
    }
    Invoke-Checked "Gateway '$IngressNamespace/$GatewayName'" {
        kubectl wait gateway/$GatewayName --for=condition=Programmed --timeout=10m --namespace $IngressNamespace --context $KubeContext | Out-Null
    }
    Wait-OmsGatewayListener $KubeContext $IngressNamespace $GatewayName 'http'
    if ($WithHttps) { Wait-OmsGatewayListener $KubeContext $IngressNamespace $GatewayName 'https' }
    Wait-OmsGatewayAddress $KubeContext $IngressNamespace $GatewayName
}

# Waits until Azure reports $Label as the DNS name of the public IP with address $Address, or no DNS
# name for ''. The cluster's public IPs are in its node resource group.
function Wait-OmsPublicIpLabel([string]$Address, [string]$Label, [int]$TimeoutSeconds = 300) {
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ($true) {
        $json = az network public-ip list --resource-group $nodeResourceGroup @subscription `
            --query "[?ipAddress=='$Address'].{label:dnsSettings.domainNameLabel}" --output json
        if ($LASTEXITCODE -ne 0) { throw "Reading the public IPs in resource group '$nodeResourceGroup' failed. Is az signed in (az login)?" }
        $found = @(($json | Out-String) | ConvertFrom-Json)
        if (-not $found) { throw "Resource group '$nodeResourceGroup' has no public IP with address $Address." }
        $current = "$($found[0].label)"
        if ($current -eq $Label) { return }
        if ((Get-Date) -gt $deadline) {
            $has = if ($current) { "the DNS name '$current'" } else { 'no DNS name' }
            $wanted = if ($Label) { "'$Label'" } else { 'none' }
            throw "The public IP $Address still has $has after $TimeoutSeconds seconds; expected $wanted."
        }
        Start-Sleep -Seconds 10
    }
}

# The responder writes sent to http:// go to where the Gateway can't redirect them with 308 or 307:
# one Envoy with a static configuration that answers every request 403 with $httpsRequiredBody
# (a direct response, https://www.envoyproxy.io/docs/envoy/v1.39.6/api-v3/config/route/v3/route_components.proto),
# in -IngressNamespace, behind a Service the fallback redirect route sends them to. Gateway API has
# no standard direct response, and application routing's implementation doesn't support EnvoyFilter
# (https://learn.microsoft.com/azure/aks/app-routing-gateway-api#limitations). Waits until it runs.
function Set-OmsHttpsRequiredResponder {
    $bootstrap = @{
        static_resources = @{
            listeners = @(@{
                    name           = 'https-required'
                    address        = @{ socket_address = @{ address = '0.0.0.0'; port_value = 8080 } }
                    filter_chains  = @(@{
                            filters = @(@{
                                    name         = 'envoy.filters.network.http_connection_manager'
                                    typed_config = @{
                                        '@type'      = 'type.googleapis.com/envoy.extensions.filters.network.http_connection_manager.v3.HttpConnectionManager'
                                        stat_prefix  = 'https_required'
                                        route_config = @{
                                            virtual_hosts = @(@{
                                                    name    = 'all'
                                                    domains = @('*')
                                                    routes  = @(@{
                                                            match           = @{ prefix = '/' }
                                                            direct_response = @{ status = 403; body = @{ inline_string = "$httpsRequiredBody`n" } }
                                                        })
                                                })
                                        }
                                        http_filters = @(@{
                                                name         = 'envoy.filters.http.router'
                                                typed_config = @{ '@type' = 'type.googleapis.com/envoy.extensions.filters.http.router.v3.Router' }
                                            })
                                    }
                                })
                        })
                })
        }
    }
    $labels = @{ 'app.kubernetes.io/name' = $httpsRequiredName }
    $metadata = @{ name = $httpsRequiredName; namespace = $IngressNamespace; labels = $labels }
    @{
        apiVersion = 'v1'
        kind       = 'List'
        items      = @(
            @{
                apiVersion = 'v1'; kind = 'ConfigMap'; metadata = $metadata
                # JSON, which Envoy reads as YAML.
                data = @{ 'envoy.yaml' = ($bootstrap | ConvertTo-Json -Depth 30) }
            },
            @{
                apiVersion = 'apps/v1'; kind = 'Deployment'; metadata = $metadata
                spec       = @{
                    replicas = 1
                    selector = @{ matchLabels = $labels }
                    template = @{
                        metadata = @{ labels = $labels }
                        spec     = @{
                            automountServiceAccountToken = $false
                            securityContext              = @{ runAsNonRoot = $true; runAsUser = 65532; runAsGroup = 65532; seccompProfile = @{ type = 'RuntimeDefault' } }
                            containers                   = @(@{
                                    name            = 'envoy'
                                    image           = $HttpsRequiredImage
                                    args            = @('-c', '/etc/https-required/envoy.yaml', '--disable-hot-restart', '--concurrency', '1', '--log-level', 'warn')
                                    ports           = @(@{ name = 'http'; containerPort = 8080 })
                                    readinessProbe  = @{ tcpSocket = @{ port = 8080 }; periodSeconds = 5 }
                                    resources       = @{ requests = @{ cpu = '10m'; memory = '32Mi' }; limits = @{ cpu = '200m'; memory = '128Mi' } }
                                    securityContext = @{ allowPrivilegeEscalation = $false; capabilities = @{ drop = @('ALL') } }
                                    volumeMounts    = @(@{ name = 'config'; mountPath = '/etc/https-required'; readOnly = $true })
                                })
                            volumes                      = @(@{ name = 'config'; configMap = @{ name = $httpsRequiredName } })
                        }
                    }
                }
            },
            @{
                apiVersion = 'v1'; kind = 'Service'; metadata = $metadata
                spec       = @{ selector = $labels; ports = @(@{ name = 'http'; port = 80; targetPort = 'http' }) }
            }
        )
    } | ConvertTo-Json -Depth 40 | kubectl apply --context $KubeContext -f - | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Applying the HTTPS-required responder '$IngressNamespace/$httpsRequiredName' failed." }
    Invoke-Checked "the HTTPS-required responder '$IngressNamespace/$httpsRequiredName'" {
        kubectl rollout status deployment $httpsRequiredName --namespace $IngressNamespace --context $KubeContext --timeout=5m | Out-Null
    }
}

# Redirects plain HTTP for the DNS name to HTTPS and checks it on the Gateway's address: with 308,
# else 307, where the cluster's Gateway API admits the code and the controller answers with it (see
# the description); else GET and HEAD with 301, and other methods go to the HTTPS-required responder,
# so a write is never resent as a GET. Returns the code (301 for that fallback), whether it's the
# fallback, and whether this machine saw the Gateway answer so. Only for the DNS name: cert-manager's
# challenge route for it, an exact path, wins over the redirect, so it answers on plain HTTP when a
# certificate is issued or renewed.
function Set-OmsRedirect {
    $codes = @(@(308, 307) | Where-Object { "$redirectCodes" -match "\b$_\b" }) + 301
    $location = "^https://$([regex]::Escape($fqdn))(:443)?/api/orders$"
    foreach ($code in $codes) {
        $fallback = $code -eq 301
        $redirect = @{ type = 'RequestRedirect'; requestRedirect = @{ scheme = 'https'; statusCode = $code } }
        # Assigned in each branch: an if expression's single rule would reach ConvertTo-Json as an
        # object, not a list.
        if ($fallback) {
            Set-OmsHttpsRequiredResponder
            # A method match wins over none on the same path, so only GET and HEAD are redirected.
            $rules = @(
                @{ matches = @(@{ method = 'GET' }, @{ method = 'HEAD' }); filters = @($redirect) },
                @{
                    matches     = @(@{ path = @{ type = 'PathPrefix'; value = '/' } })
                    backendRefs = @(@{ name = $httpsRequiredName; port = 80 })
                }
            )
        }
        else { $rules = @(@{ filters = @($redirect) }) }
        $what = if ($fallback) { 'GET and HEAD with 301, other methods answered 403 (HTTPS required)' } else { "$code" }
        Write-Host "==> Redirecting HTTP to HTTPS: $what" -ForegroundColor Cyan
        @{
            apiVersion = 'gateway.networking.k8s.io/v1'
            kind       = 'HTTPRoute'
            metadata   = @{ name = $redirectRouteName; namespace = $IngressNamespace }
            spec       = @{
                parentRefs = @(@{ name = $GatewayName; sectionName = 'http' })
                hostnames  = @($fqdn)
                rules      = $rules
            }
        } | ConvertTo-Json -Depth 10 | kubectl apply --context $KubeContext -f - | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Applying HTTPRoute '$IngressNamespace/$redirectRouteName' failed." }
        try {
            Wait-OmsRoutesAccepted -KubeContext $KubeContext -Namespace $IngressNamespace -GatewayNamespace $IngressNamespace `
                -GatewayName $GatewayName -SectionName 'http' -Name $redirectRouteName -TimeoutSeconds $(if ($fallback) { 300 } else { 60 })
            if ($fallback) {
                $expectRedirect = { param($answer) $answer.Status -eq 301 -and "$($answer.Location)" -match $location }.GetNewClosure()
                $answered = $true
                foreach ($method in 'GET', 'HEAD') {
                    if ($answered) {
                        $answered = Assert-OmsEndpoint -Address $ip -HostName $fqdn -Scheme http -Path '/api/orders' -Method $method `
                            -Expect $expectRedirect -Expected "301 to https://$fqdn/api/orders" -TimeoutSeconds 120
                    }
                }
                if ($answered) {
                    $answered = Assert-OmsEndpoint -Address $ip -HostName $fqdn -Scheme http -Path '/api/orders' -Method POST `
                        -Expect { param($answer) $answer.Status -eq 403 -and -not $answer.Location -and $answer.Body -match 'HTTPS required' } `
                        -Expected '403 with "HTTPS required" and no redirect' -TimeoutSeconds 120
                }
            }
            else {
                # A POST, as a client would send to http://, must come back with the code and the
                # same path on https://.
                $expect = { param($answer) $answer.Status -eq $code -and "$($answer.Location)" -match $location }.GetNewClosure()
                $answered = Assert-OmsEndpoint -Address $ip -HostName $fqdn -Scheme http -Path '/api/orders' -Method POST `
                    -Expect $expect -Expected "$code to https://$fqdn/api/orders" -TimeoutSeconds 120
            }
        }
        catch {
            if ($fallback) { throw }
            Write-Warning "The Gateway doesn't redirect with ${code}: $($_.Exception.Message)"
            continue
        }
        $result = $null
        if ($answered) { $result = [pscustomobject]@{ Code = $code; Fallback = $fallback; Verified = $true } }
        elseif ($fallback -or ($code -in $declaredCodes)) { $result = [pscustomobject]@{ Code = $code; Fallback = $fallback; Verified = $false } }
        if ($result) {
            if (-not $fallback) {
                Invoke-Checked "deleting the HTTPS-required responder '$IngressNamespace/$httpsRequiredName'" {
                    kubectl delete deployment,service,configmap $httpsRequiredName --namespace $IngressNamespace --context $KubeContext --ignore-not-found | Out-Null
                }
            }
            return $result
        }
        Write-Warning "Couldn't check from this machine that the Gateway answers $code, and GatewayClass '$GatewayClassName' doesn't list HTTPRoute${code}RedirectStatusCode among its supported features."
    }
}

# Gets the Gateway's certificate for the DNS name from ClusterIssuer $Issuer into Secret
# -IngressTlsSecretName, and waits until the Secret holds one from it. cert-manager replaces a
# certificate that another issuer signed, which the Secret's annotations show, and the Gateway serves
# the one in the Secret until then. From Let's Encrypt, only once the DNS name points at the
# Gateway's IP. After a failed issuance cert-manager waits 1 hour before it tries again, then 2, 4,
# ... up to 32 (https://cert-manager.io/docs/faq/#what-happens-if-issuance-fails-will-it-be-retried),
# so when the last issuance failed and none is under way, this starts a new one straight away as
# cmctl renew does (https://cert-manager.io/docs/reference/cmctl/#renew): it sets the Certificate's
# Issuing condition to True, and cert-manager replaces the failed CertificateRequest. Nothing is
# deleted.
function Set-OmsGatewayCertificate([string]$Issuer) {
    Write-Host "==> TLS certificate for $fqdn (issuer '$Issuer')" -ForegroundColor Cyan
    $condition = { param($certificate, $type) @($certificate.status.conditions | Where-Object { $_ -and $_.type -eq $type })[0] }
    $issuingNow = { param($certificate) $issuing = & $condition $certificate 'Issuing'; $issuing -and $issuing.status -eq 'True' }
    $readyFrom = {
        param($certificate)
        $ready = & $condition $certificate 'Ready'
        $secret = Get-OmsObject 'secret' $IngressTlsSecretName $IngressNamespace
        $signedBy = if ($secret) { ($secret.metadata.annotations ?? @{})['cert-manager.io/issuer-name'] }
        $ready -and $ready.status -eq 'True' -and "$($ready.observedGeneration)" -eq "$($certificate.metadata.generation)" -and $signedBy -eq $Issuer
    }
    @{
        apiVersion = 'cert-manager.io/v1'
        kind       = 'Certificate'
        metadata   = @{ name = $IngressTlsSecretName; namespace = $IngressNamespace }
        spec       = @{
            secretName = $IngressTlsSecretName
            dnsNames   = @($fqdn)
            issuerRef  = @{ kind = 'ClusterIssuer'; name = $Issuer }
        }
    } | ConvertTo-Json -Depth 5 | kubectl apply --context $KubeContext -f - | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Creating the Certificate '$IngressNamespace/$IngressTlsSecretName' failed." }
    $backoff = "After a failed issuance cert-manager waits 1 hour before trying again (then 2, 4, ... up to 32 hours): fix the cause, then run this again, which starts a new issuance straight away."
    $see = "See: kubectl describe certificate,certificaterequest,order,challenge --namespace $IngressNamespace --context $KubeContext"

    # A failure from before this run: start a new issuance instead of waiting out the backoff.
    $certificate = Get-OmsObject 'certificates.cert-manager.io' $IngressTlsSecretName $IngressNamespace
    $seenFailure = "$($certificate.status.lastFailureTime)"
    if ($certificate.status.lastFailureTime -and -not (& $issuingNow $certificate) -and -not (& $readyFrom $certificate)) {
        Write-Host "    its last issuance failed at $seenFailure, and cert-manager is waiting before it tries again: starting a new one" -ForegroundColor Yellow
        # After the failure on the cluster's clock, should this machine's clock be behind it:
        # cert-manager replaces a failed request only when it failed before this.
        $now = [datetime]::UtcNow
        $afterFailure = ([datetime]$certificate.status.lastFailureTime).ToUniversalTime().AddSeconds(1)
        $at = if ($afterFailure -gt $now) { $afterFailure } else { $now }
        $issuing = [ordered]@{
            type               = 'Issuing'
            status             = 'True'
            reason             = 'ManuallyTriggered'
            message            = 'Certificate re-issuance manually triggered'
            lastTransitionTime = $at.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
            observedGeneration = $certificate.metadata.generation
        }
        $conditions = @($certificate.status.conditions)
        $index = @(0..($conditions.Count - 1) | Where-Object { $conditions.Count -and $conditions[$_].type -eq 'Issuing' })[0]
        # The test operations make the patch fail rather than overwrite a condition cert-manager
        # changed meanwhile.
        $patch = if ($null -ne $index) {
            @(
                @{ op = 'test'; path = "/status/conditions/$index/type"; value = 'Issuing' },
                @{ op = 'test'; path = "/status/conditions/$index/status"; value = 'False' },
                @{ op = 'replace'; path = "/status/conditions/$index"; value = $issuing }
            )
        }
        else { @(@{ op = 'add'; path = '/status/conditions/-'; value = $issuing }) }
        $patchFile = New-TemporaryFile
        try {
            # @(): an if's single-item array comes out unwrapped, and a JSON Patch must be an array.
            Set-Content -LiteralPath $patchFile.FullName -Value (ConvertTo-Json -InputObject @($patch) -Depth 5) -Encoding utf8NoBOM
            kubectl patch certificates.cert-manager.io $IngressTlsSecretName --namespace $IngressNamespace --context $KubeContext `
                --subresource=status --type=json --patch-file $patchFile.FullName | Out-Null
            $patched = $LASTEXITCODE -eq 0
        }
        finally { Remove-Item -LiteralPath $patchFile.FullName -Force -ErrorAction SilentlyContinue }
        if (-not $patched -and -not (& $issuingNow (Get-OmsObject 'certificates.cert-manager.io' $IngressTlsSecretName $IngressNamespace))) {
            throw "Starting a new issuance for Certificate '$IngressNamespace/$IngressTlsSecretName' failed. $backoff $see"
        }
    }

    $deadline = (Get-Date).AddSeconds(600)
    while ($true) {
        $certificate = Get-OmsObject 'certificates.cert-manager.io' $IngressTlsSecretName $IngressNamespace
        if (& $readyFrom $certificate) { return }
        $ready = & $condition $certificate 'Ready'
        $why = if ($ready) { "$($ready.reason): $($ready.message)" } else { 'no Ready condition' }
        # A failure in this run: a newer status.lastFailureTime, with no issuance under way.
        if ($certificate.status.lastFailureTime -and "$($certificate.status.lastFailureTime)" -ne $seenFailure -and -not (& $issuingNow $certificate)) {
            $issuing = & $condition $certificate 'Issuing'
            throw "Certificate '$IngressNamespace/$IngressTlsSecretName' got no certificate from '$Issuer': its issuance failed ($($issuing.reason): $($issuing.message)). $backoff $see"
        }
        if ((Get-Date) -gt $deadline) {
            throw "Certificate '$IngressNamespace/$IngressTlsSecretName' got no certificate from '$Issuer' in 600 seconds ($why). $backoff $see"
        }
        Start-Sleep -Seconds 10
    }
}

# Gets the Gateway's certificate, turns on its HTTPS listener and checks the certificate it serves,
# then the redirect. Returns the redirect, as Set-OmsRedirect does.
function Complete-OmsGateway {
    Set-OmsGatewayCertificate $IssuerName
    Write-Host "==> HTTPS listener on Gateway '$IngressNamespace/$GatewayName'" -ForegroundColor Cyan
    $null = Set-OmsGateway -Label $DnsLabel -WithHttps
    # No route may be attached yet, so any answer will do: what counts is the certificate.
    $null = Assert-OmsEndpoint -Address $ip -HostName $fqdn -CaPem $caPem -Expect { $true } `
        -Expected "an answer over HTTPS with a trusted certificate for $fqdn"
    Set-OmsRedirect
}

# ----------------------------------------------------------------------------------------------
# 1. The Gateway, with the DNS name, once AKS has created its GatewayClass and no other Service holds
#    the name; with HTTPS when it has its certificate.
# ----------------------------------------------------------------------------------------------
# AKS creates the GatewayClass when it enables application routing's Istio implementation, which can
# take a few minutes after the cluster is ready.
$deadline = (Get-Date).AddMinutes(5)
$waiting = $false
while (-not ((Test-OmsResource $KubeContext '' 'crd' 'gatewayclasses.gateway.networking.k8s.io') -and
        (Test-OmsResource $KubeContext '' 'gatewayclass' $GatewayClassName))) {
    if ((Get-Date) -gt $deadline) {
        throw "The cluster has no GatewayClass '$GatewayClassName' after 5 minutes. Run scripts/infra/azure/provision-infra.ps1 (the Cluster step): it enables AKS's managed Gateway API and application routing's Istio implementation (https://learn.microsoft.com/azure/aks/app-routing-gateway-api)."
    }
    if (-not $waiting) { Write-Host "==> Waiting for AKS to create GatewayClass '$GatewayClassName'" -ForegroundColor Cyan; $waiting = $true }
    Start-Sleep -Seconds 10
}
$location = Invoke-Checked 'reading the cluster region' {
    kubectl get nodes --context $KubeContext -o 'jsonpath={.items[0].metadata.labels.topology\.kubernetes\.io/region}'
}
$fqdn = "$DnsLabel.$location.cloudapp.azure.com"
$nodeResourceGroup = Invoke-Checked 'reading the node resource group' {
    kubectl get nodes --context $KubeContext -o 'jsonpath={.items[0].metadata.labels.kubernetes\.azure\.com/cluster}'
}
if (-not $nodeResourceGroup) { throw "The cluster's nodes don't name their resource group (label kubernetes.azure.com/cluster)." }
# The redirect's status: 308 or 307 needs the Gateway API release AKS installed to allow it, and the
# controller to support it (see Set-OmsRedirect).
$redirectCodes = Invoke-Checked 'reading the HTTPRoute CRD' {
    kubectl get crd httproutes.gateway.networking.k8s.io --context $KubeContext `
        -o "jsonpath={.spec.versions[?(@.name=='v1')].schema.openAPIV3Schema.properties.spec.properties.rules.items.properties.filters.items.properties.requestRedirect.properties.statusCode.enum}"
}
$gatewayClass = Get-OmsObject 'gatewayclass' $GatewayClassName ''
$supportedFeatures = @($gatewayClass.status.supportedFeatures | ForEach-Object { if ($_ -is [string]) { $_ } else { $_.name } })
$declaredCodes = @(308, 307 | Where-Object { "HTTPRoute${_}RedirectStatusCode" -in $supportedFeatures })

# A DNS name belongs to one public IP: another Service holding it stays as it is, and stops the script.
$ownServices = @("$IngressNamespace/$GatewayName-$GatewayClassName")
$services = (Invoke-Checked 'reading the Services' {
        kubectl get services --all-namespaces --context $KubeContext --output json
    } | Out-String | ConvertFrom-Json -AsHashtable).items
$holders = @($services | Where-Object {
        $annotations = $_.metadata.annotations ?? @{}
        $annotations[$dnsLabelAnnotation] -eq $DnsLabel -and "$($_.metadata.namespace)/$($_.metadata.name)" -notin $ownServices
    } | ForEach-Object { "$($_.metadata.namespace)/$($_.metadata.name)" })
if ($holders) {
    throw "Service $($holders -join ', ') holds the DNS name '$DnsLabel'. Choose another -DnsLabel (with azd: azd env set DNS_LABEL <label>). Nothing was changed."
}

Set-OmsNamespace $KubeContext $IngressNamespace
Write-Host "==> Gateway '$IngressNamespace/$GatewayName' ($GatewayClassName) with the DNS name $fqdn" -ForegroundColor Cyan
# A re-run keeps serving HTTPS: the certificate is already there.
$ip = Set-OmsGateway -Label $DnsLabel -WithHttps:(Test-OmsResource $KubeContext $IngressNamespace 'secret' $IngressTlsSecretName)
Wait-OmsPublicIpLabel $ip $DnsLabel
Write-Host "    $fqdn -> $ip" -ForegroundColor DarkGray

# ----------------------------------------------------------------------------------------------
# 2. cert-manager, with its Gateway API support, and the issuers
# ----------------------------------------------------------------------------------------------
Write-Host "==> cert-manager $CertManagerVersion" -ForegroundColor Cyan
# AKS's admissions enforcer edits the webhook after install, so re-applying the same release
# conflicts; an installed release at this version with Gateway API support is left alone.
$installed = Invoke-Checked 'helm list' { helm list -n cert-manager --kube-context $KubeContext --filter '^cert-manager$' -o json } | ConvertFrom-Json
$gatewaySupport = $false
if ($installed) {
    $installedValues = Invoke-Checked 'helm get values cert-manager' {
        helm get values cert-manager -n cert-manager --kube-context $KubeContext -o json
    } | Out-String | ConvertFrom-Json -AsHashtable
    $gatewaySupport = [bool]$installedValues.config.gatewayAPI.enabled
}
if ($installed -and $installed[0].chart -eq "cert-manager-$CertManagerVersion" -and $installed[0].status -eq 'deployed' -and $gatewaySupport) {
    Write-Host '    already installed' -ForegroundColor DarkGray
}
else {
    Invoke-Checked 'helm repo add jetstack' { helm repo add jetstack https://charts.jetstack.io --force-update | Out-Null }
    # --force-conflicts: AKS's admissions enforcer co-owns the webhook's namespaceSelector.
    # config.gatewayAPI.enabled: HTTP-01 challenges answered through a Gateway
    # (https://cert-manager.io/docs/configuration/acme/http01/).
    Invoke-Checked 'helm upgrade --install cert-manager' {
        helm upgrade --install cert-manager jetstack/cert-manager --version $CertManagerVersion `
            --namespace cert-manager --create-namespace --kube-context $KubeContext `
            --set crds.enabled=true --set config.gatewayAPI.enabled=true --force-conflicts --wait --timeout 10m
    }
    # cert-manager looks for the Gateway API when it starts.
    Invoke-Checked 'restarting cert-manager' {
        kubectl rollout restart deployment cert-manager -n cert-manager --context $KubeContext | Out-Null
    }
    Invoke-Checked 'cert-manager rollout' {
        kubectl rollout status deployment cert-manager -n cert-manager --context $KubeContext --timeout=5m | Out-Null
    }
}

Write-Host "==> ClusterIssuer '$IssuerName' (Let's Encrypt, HTTP-01 through Gateway '$IngressNamespace/$GatewayName')" -ForegroundColor Cyan
@"
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: $IssuerName
spec:
  acme:
    server: $AcmeServer
    privateKeySecretRef:
      name: $IssuerName-account
    solvers:
      - http01:
          gatewayHTTPRoute:
            parentRefs:
              - name: $GatewayName
                namespace: $IngressNamespace
                kind: Gateway
                sectionName: http
"@ | kubectl apply --context $KubeContext -f - | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'Creating the ClusterIssuer failed.' }

Write-Host "==> ClusterIssuer '$PrivateIssuerName' (CA '$PrivateCaCommonName' kept in the cluster)" -ForegroundColor Cyan
@"
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: $PrivateIssuerName-bootstrap
spec:
  selfSigned: {}
---
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: $PrivateIssuerName
  namespace: cert-manager
spec:
  isCA: true
  commonName: $PrivateCaCommonName
  secretName: $PrivateIssuerName
  duration: 87600h
  privateKey:
    algorithm: RSA
    size: 3072
  issuerRef:
    name: $PrivateIssuerName-bootstrap
    kind: ClusterIssuer
---
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: $PrivateIssuerName
spec:
  ca:
    secretName: $PrivateIssuerName
"@ | kubectl apply --context $KubeContext -f - | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'Creating the private CA failed.' }
Invoke-Checked 'wait for the private CA' {
    kubectl wait certificate/$PrivateIssuerName -n cert-manager --for=condition=Ready --timeout=120s --context $KubeContext | Out-Null
}

if ($PrivateCa) {
    $caPem = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String((Invoke-Checked 'reading the private CA' {
                    kubectl get secret $PrivateIssuerName -n cert-manager --context $KubeContext -o 'jsonpath={.data.ca\.crt}'
                })))
    $caFile = Join-Path (Resolve-Path (Join-Path $PSScriptRoot '../../..')).Path 'bcd-azure-ca.crt'
    [IO.File]::WriteAllText($caFile, $caPem)
    $IssuerName = $PrivateIssuerName
}

# ----------------------------------------------------------------------------------------------
# 3. The Gateway's certificate, HTTPS and the redirect
# ----------------------------------------------------------------------------------------------
$redirect = Complete-OmsGateway

Write-Host "`nGateway ready: https://$fqdn  (Gateway '$IngressNamespace/$GatewayName', TLS secret '$IngressNamespace/$IngressTlsSecretName', issuer '$IssuerName')" -ForegroundColor Green
Write-Host 'Deploy or re-deploy the app (scripts/deploy/azure.ps1) to publish it through this Gateway.'
if ($redirect.Fallback) {
    Write-Warning "The Gateway redirects neither with 308 nor with 307 here, so plain HTTP redirects to HTTPS only for GET and HEAD (301), and other methods sent to http:// get 403 ""HTTPS required"" rather than being repeated as a GET. The app's pages and their API calls use https:// and aren't affected."
}
elseif (-not $redirect.Verified) {
    Write-Warning "Plain HTTP redirects to HTTPS with $($redirect.Code), which GatewayClass '$GatewayClassName' says it supports, but this machine couldn't reach the Gateway to see it answer so."
}
if ($PrivateCa) {
    Write-Host "Trust the CA on client machines (once, shows a confirmation prompt):"
    Write-Host "  Import-Certificate -FilePath $caFile -CertStoreLocation Cert:\CurrentUser\Root"
}
