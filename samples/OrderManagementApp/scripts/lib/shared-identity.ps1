# Shared by the platform and deploy scripts that take -SharedWorkloadIdentity, a setting that is off
# by default. Turned on, these services run as one Kubernetes service account and share one identity
# instead of one each: on Azure the user-assigned managed identity <IdentityPrefix>-shared, with one
# federated credential for that service account; on Azure Local the Keycloak client workload-shared
# (infra/azurelocal/keycloak/realm-shared-workload.json), whose federated subject is that service
# account. The shared identity holds what each of them needs, so each can do what the others can.

$OmsSharedWorkloadNames = @('api', 'processor')
$OmsSharedServiceAccountName = 'shared'

# The service account of each service that doesn't run as its own, for the Recipe Pack's
# serviceAccountNames: none unless the identity is shared.
function Get-OmsServiceAccountNames([bool]$SharedWorkloadIdentity) {
    $names = @{}
    if ($SharedWorkloadIdentity) {
        foreach ($service in $OmsSharedWorkloadNames) { $names[$service] = $OmsSharedServiceAccountName }
    }
    $names
}

# Creates or updates a service account the platform, not the container Recipe, owns.
function Set-OmsServiceAccount([string]$KubeContext, [string]$Namespace, [string]$Name, [hashtable]$Annotations = @{}) {
    @{
        apiVersion = 'v1'
        kind       = 'ServiceAccount'
        metadata   = @{ name = $Name; namespace = $Namespace; annotations = $Annotations }
    } | ConvertTo-Json -Depth 5 | kubectl apply --context $KubeContext -f - | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Creating service account '$Namespace/$Name' failed." }
}
