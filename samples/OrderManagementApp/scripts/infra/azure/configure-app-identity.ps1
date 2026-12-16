<#
.SYNOPSIS
    Registers the orders app with Microsoft Entra ID: the Entra counterpart of the Keycloak
    realm in infra/azurelocal/keycloak/realm.json, producing the same names and claims.

.DESCRIPTION
    The registrations are declared in infra/azure/app-identity.bicep (Microsoft Graph Bicep):

      oms-api        API app registration: identifier URI api://<appId>, delegated scope
                     'access_as_user', user app roles Orders.Read, Orders.Create and
                     Inventory.Manage, v2 tokens
      oms-spa        SPA app registration: redirect URIs -SpaOrigins, permission to the API scope
      oms-inventory  Inventory service registration: identifier URI api://<appId>, application roles
                     Inventory.Read, Inventory.Reserve and Inventory.Restock

    This script checks the inputs, adopts registrations created before (by setting their
    uniqueName once and keeping their scope and role IDs, which Entra won't let change), and
    deploys the template. It then assigns the app roles with Microsoft Graph's REST API, adding only
    the assignments that aren't there yet:

      oms-api        Orders.Create, Orders.Read and Inventory.Manage for the signed-in user, plus
                     any groups in -ReaderGroupIds / -WriterGroupIds / -InventoryAdminGroupIds
      oms-inventory  the roles in -InventoryCallerRoles for the managed identities of the services
                     that call it (with -SharedWorkloadIdentity, those of the API and the processor
                     to the identity they share)

    Since December 2026, Microsoft Graph's Bicep extension (microsoftgraph/v1.0:1.0.0) has failed
    every Microsoft.Graph/appRoleAssignedTo resource of this template with "Invalid filter clause.
    Filtering on more than one resource not supported.", new or existing, so the template doesn't
    hold them. Idempotent.

.PARAMETER ServiceManagementReference
    Some tenants require new app registrations to reference a service record. Supply it if creation
    fails with a policy error.

.EXAMPLE
    ./scripts/infra/azure/configure-app-identity.ps1 -SpaOrigins https://bcd-orders.eastus2.cloudapp.azure.com
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string[]]$SpaOrigins,

    [string]$ApiAppName = 'oms-api',
    [string]$SpaAppName = 'oms-spa',
    [string]$InventoryAppName = 'oms-inventory',
    [string]$ApiScopeName = 'access_as_user',
    [string[]]$ReaderGroupIds = @(),
    [string[]]$WriterGroupIds = @(),
    [string[]]$InventoryAdminGroupIds = @(),

    # Where the services' managed identities are, and which inventory roles each one gets.
    [Parameter(Mandatory = $true)][string]$ResourceGroup,
    [string]$IdentityPrefix = 'id-oms',
    [hashtable]$InventoryCallerRoles = @{ api = @('Inventory.Read', 'Inventory.Restock'); processor = @('Inventory.Reserve') },
    # The API and the processor share one managed identity (provision-infra.ps1
    # -SharedWorkloadIdentity), which then gets the inventory roles of both. Off by default.
    [switch]$SharedWorkloadIdentity,
    [switch]$SkipSignedInUserAssignment,
    [string]$ServiceManagementReference,

    # Region recorded for the deployment; the registrations themselves are tenant-wide.
    [string]$Location = 'eastus2'
)

$ErrorActionPreference = 'Stop'
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '../../..')).Path
. (Join-Path $repoRoot 'scripts/lib/shared-identity.ps1')
$graph = 'https://graph.microsoft.com/v1.0'

# HTTPS only. Plain http is allowed for localhost alone, as Entra itself permits.
foreach ($origin in $SpaOrigins) {
    $uri = [uri]$origin
    if ($origin -match '\*' -or -not ($uri.Scheme -eq 'https' -or ($uri.Scheme -eq 'http' -and $uri.Host -eq 'localhost'))) {
        throw "Redirect origin '$origin' is not allowed: use https (http only for localhost), without wildcards."
    }
}

# Query parameters go through --url-parameters: az.cmd hands the URL to cmd.exe, which splits it at '&'.
function Get-Application([string]$DisplayName) {
    $apps = az rest --method get --url "$graph/applications" `
        --url-parameters "`$filter=displayName eq '$DisplayName'" '$select=id,uniqueName,displayName,api,appRoles,passwordCredentials,keyCredentials' `
        --query value --output json | ConvertFrom-Json
    if ($LASTEXITCODE -ne 0) { throw "Looking up application '$DisplayName' failed." }
    @($apps) | Select-Object -First 1
}

# One Microsoft Graph request, with az's Microsoft Graph token; a URL is sent exactly as given, as an
# @odata.nextLink has to be (https://learn.microsoft.com/graph/paging), which az rest can't do: az.cmd
# hands it to cmd.exe. Only what can succeed later is tried again, up to -MaxAttempts times:
#   - 429 (throttled) and 5xx, after the Retry-After that Graph sends, else with exponential backoff
#     (https://learn.microsoft.com/graph/throttling);
#   - no answer at all, with the same backoff;
#   - an object Graph doesn't find yet (404, or a 400 that says it doesn't exist or names the
#     principalId), since Entra replicates what the deployment has just created, such as a service
#     principal or a managed identity, over time
#     (https://devblogs.microsoft.com/identity/designing-for-eventual-consistency-for-microsoft-entra/).
# Anything else, such as 403, throws at once with Graph's message. Returns the answer's JSON, or
# nothing when Graph's message matches -Accept.
function Invoke-Graph {
    param(
        [Parameter(Mandatory = $true)][string]$Description,
        [Parameter(Mandatory = $true)][string]$Uri,
        [ValidateSet('Get', 'Post')][string]$Method = 'Get',
        [hashtable]$Body,
        [string]$Accept,
        [int]$MaxAttempts = 8
    )
    if (-not $script:graphToken) {
        $script:graphToken = az account get-access-token --resource-type ms-graph --query accessToken --output tsv
        if ($LASTEXITCODE -ne 0 -or -not $script:graphToken) { throw 'Getting a Microsoft Graph token from az failed.' }
    }
    $request = @{ Method = $Method; Uri = $Uri; Headers = @{ Authorization = "Bearer $script:graphToken" }; SkipHttpErrorCheck = $true }
    if ($Body) { $request.Body = $Body | ConvertTo-Json -Compress; $request.ContentType = 'application/json' }
    for ($attempt = 1; ; $attempt++) {
        # 5, 10, 20, 40, then 60 seconds.
        $wait = [int][Math]::Min(60, 5 * [Math]::Pow(2, $attempt - 1))
        try {
            $response = Invoke-WebRequest @request
        }
        catch {
            # With -SkipHttpErrorCheck only a request that got no HTTP answer throws.
            if ($attempt -ge $MaxAttempts) { throw "$Description failed: $($_.Exception.Message)" }
            Write-Host "    $Description got no answer ($($_.Exception.Message)); trying again in $wait seconds" -ForegroundColor DarkGray
            Start-Sleep -Seconds $wait
            continue
        }
        $status = [int]$response.StatusCode
        if ($status -ge 200 -and $status -lt 300) {
            if ("$($response.Content)".Trim()) { return ($response.Content | ConvertFrom-Json) }
            return
        }
        $message = "$($response.Content)"
        try { $graphError = ($message | ConvertFrom-Json).error; if ($graphError) { $message = "$($graphError.code): $($graphError.message)" } } catch { }
        if ($Accept -and $message -match $Accept) { return }
        $transient = $status -eq 429 -or $status -ge 500
        $replicating = $status -eq 404 -or ($status -eq 400 -and $message -match "Request_ResourceNotFound|does not exist|property 'principalId'")
        if (-not ($transient -or $replicating) -or $attempt -ge $MaxAttempts) {
            throw "$Description failed with HTTP ${status}: $message"
        }
        if ($transient) {
            $values = $null
            $retryAfter = if ($response.Headers.TryGetValue('Retry-After', [ref]$values)) { "$values".Trim() } else { '' }
            $seconds = 0
            $date = [DateTimeOffset]::MinValue
            if ([int]::TryParse($retryAfter, [ref]$seconds)) { $wait = [Math]::Min([Math]::Max($seconds, 1), 300) }
            elseif ([DateTimeOffset]::TryParse($retryAfter, [ref]$date)) { $wait = [int][Math]::Min([Math]::Max(($date - [DateTimeOffset]::UtcNow).TotalSeconds, 1), 300) }
        }
        Write-Host "    $Description answered $status; trying again in $wait seconds" -ForegroundColor DarkGray
        Start-Sleep -Seconds $wait
    }
}

# Every app role assignment a resource service principal has granted, page by page: each next page is
# the @odata.nextLink Graph returned.
function Get-AppRoleAssignedTo([string]$ServicePrincipalId) {
    $url = "$graph/servicePrincipals/$ServicePrincipalId/appRoleAssignedTo"
    while ($url) {
        $page = Invoke-Graph "Reading the app role assignments of service principal $ServicePrincipalId" -Uri $url
        @($page.value)
        $url = $page.'@odata.nextLink'
    }
}

$temporaryFiles = @()
try {
    $me = az ad signed-in-user show --query id --output tsv
    if ($LASTEXITCODE -ne 0 -or -not $me) { throw 'Sign in with az login as a user first.' }

    $ids = @{}
    foreach ($name in $ApiAppName, $SpaAppName, $InventoryAppName) {
        $app = Get-Application $name
        if (-not $app) { continue }

        if (@($app.passwordCredentials).Count -or @($app.keyCredentials).Count) {
            throw "'$name' holds secrets or certificates; this app needs none. Remove them first."
        }

        # The template finds a registration by its uniqueName, which can be set once and never changed.
        if (-not $app.uniqueName) {
            Write-Host "==> Adopting existing app registration '$name'" -ForegroundColor Cyan
            $body = New-TemporaryFile; $temporaryFiles += $body
            Set-Content -Path $body -Value (@{ uniqueName = $name } | ConvertTo-Json -Compress) -Encoding ascii
            az rest --method patch --url "$graph/applications/$($app.id)" --headers 'Content-Type=application/json' --body "@$body" --output none
            if ($LASTEXITCODE -ne 0) { throw "Setting uniqueName on '$name' failed." }
        }

        if ($name -eq $ApiAppName) {
            $scope = @($app.api.oauth2PermissionScopes | Where-Object value -eq $ApiScopeName) | Select-Object -First 1
            if ($scope) { $ids.scopeId = $scope.id }
            $read = @($app.appRoles | Where-Object value -eq 'Orders.Read') | Select-Object -First 1
            if ($read) { $ids.readRoleId = $read.id }
            $create = @($app.appRoles | Where-Object value -eq 'Orders.Create') | Select-Object -First 1
            if ($create) { $ids.createRoleId = $create.id }
            $manage = @($app.appRoles | Where-Object value -eq 'Inventory.Manage') | Select-Object -First 1
            if ($manage) { $ids.manageRoleId = $manage.id }
        }
        if ($name -eq $InventoryAppName -and @($app.appRoles).Count) {
            $ids.inventoryRoleIds = @{}
            foreach ($role in $app.appRoles) { $ids.inventoryRoleIds[$role.value] = $role.id }
        }
    }

    $assignments = @()
    if (-not $SkipSignedInUserAssignment) {
        $assignments += @{ principalId = $me; role = 'Orders.Read' }, @{ principalId = $me; role = 'Orders.Create' }, @{ principalId = $me; role = 'Inventory.Manage' }
    }
    $assignments += @($ReaderGroupIds | ForEach-Object { @{ principalId = $_; role = 'Orders.Read' } })
    $assignments += @($WriterGroupIds | ForEach-Object { @{ principalId = $_; role = 'Orders.Create' } })
    $assignments += @($InventoryAdminGroupIds | ForEach-Object { @{ principalId = $_; role = 'Inventory.Manage' } })

    # Services call the inventory service with their own managed identity, so each identity gets only
    # the application roles it needs. A shared identity gets the roles of every service that uses it.
    $rolesByIdentity = [ordered]@{}
    foreach ($service in $InventoryCallerRoles.Keys) {
        $identityName = if ($SharedWorkloadIdentity -and $service -in $OmsSharedWorkloadNames) { $OmsSharedServiceAccountName } else { $service }
        $rolesByIdentity[$identityName] = @($rolesByIdentity[$identityName]) + @($InventoryCallerRoles[$service]) | Where-Object { $_ } | Select-Object -Unique
    }
    $inventoryAssignments = @()
    foreach ($identityName in $rolesByIdentity.Keys) {
        $principalId = az identity show --resource-group $ResourceGroup --name "$IdentityPrefix-$identityName" --query principalId --output tsv
        if ($LASTEXITCODE -ne 0 -or -not $principalId) { throw "Managed identity '$IdentityPrefix-$identityName' not found in '$ResourceGroup'. Deploy infra/azure/platform.bicep first$(if ($SharedWorkloadIdentity) { ', with sharedWorkloadIdentity' })." }
        $inventoryAssignments += @($rolesByIdentity[$identityName] | ForEach-Object { @{ principalId = $principalId; role = $_ } })
    }

    $parameters = [ordered]@{
        apiAppName                 = $ApiAppName
        spaAppName                 = $SpaAppName
        apiScopeName               = $ApiScopeName
        spaOrigins                 = @($SpaOrigins)
        ownerObjectIds             = @($me)
        inventoryAppName           = $InventoryAppName
        serviceManagementReference = [string]$ServiceManagementReference
    }
    foreach ($key in $ids.Keys) { $parameters[$key] = $ids[$key] }
    $document = [ordered]@{
        '$schema'      = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'
        contentVersion = '1.0.0.0'
        parameters     = [ordered]@{}
    }
    foreach ($key in $parameters.Keys) { $document.parameters[$key] = @{ value = $parameters[$key] } }
    $parametersFile = New-TemporaryFile; $temporaryFiles += $parametersFile
    [IO.File]::WriteAllText($parametersFile, ($document | ConvertTo-Json -Depth 10), [Text.UTF8Encoding]::new($false))

    Write-Host "==> Deploying the app registrations '$ApiAppName' and '$SpaAppName' ($($SpaOrigins -join ', '))" -ForegroundColor Cyan
    $outputsJson = az deployment sub create --name "oms-app-identity-$ApiAppName" --location $Location `
        --template-file (Join-Path $repoRoot 'infra/azure/app-identity.bicep') --parameters "@$parametersFile" `
        --query properties.outputs --output json
    if ($LASTEXITCODE -ne 0) { throw 'az deployment sub create failed.' }
    $outputs = $outputsJson | ConvertFrom-Json

    # The app roles, which the template can't assign (see the description): for each resource service
    # principal, only the assignments it hasn't granted yet, so a rerun changes nothing.
    # https://learn.microsoft.com/graph/api/serviceprincipal-post-approleassignedto
    $grants = @(
        @{ App = $ApiAppName; ResourceId = $outputs.apiServicePrincipalId.value; RoleIds = $outputs.apiRoleIds.value; Assignments = $assignments }
        @{ App = $InventoryAppName; ResourceId = $outputs.inventoryServicePrincipalId.value; RoleIds = $outputs.inventoryRoleIds.value; Assignments = $inventoryAssignments }
    )
    foreach ($grant in $grants) {
        if (-not $grant.Assignments) { continue }
        $resourceId = $grant.ResourceId
        $granted = @(Get-AppRoleAssignedTo $resourceId | ForEach-Object { "$($_.principalId)/$($_.appRoleId)" })
        foreach ($assignment in $grant.Assignments) {
            $appRoleId = $grant.RoleIds.($assignment.role)
            if (-not $appRoleId) { throw "'$($grant.App)' has no app role '$($assignment.role)'." }
            if ("$($assignment.principalId)/$appRoleId" -in $granted) { continue }
            Write-Host "==> Assigning '$($grant.App)' role $($assignment.role) to $($assignment.principalId)" -ForegroundColor Cyan
            # 'Already exists': an earlier run's assignment that the read above didn't see yet.
            Invoke-Graph "Assigning '$($grant.App)' role $($assignment.role) to $($assignment.principalId)" `
                -Method Post -Uri "$graph/servicePrincipals/$resourceId/appRoleAssignedTo" `
                -Body @{ principalId = $assignment.principalId; resourceId = $resourceId; appRoleId = $appRoleId } `
                -Accept 'Permission being assigned already exists' | Out-Null
            $granted += "$($assignment.principalId)/$appRoleId"
        }
    }

    Write-Host "`nAuthority     : https://login.microsoftonline.com/$($outputs.tenantId.value)" -ForegroundColor Green
    Write-Host "API appId     : $($outputs.apiAppId.value)"
    Write-Host "SPA appId     : $($outputs.spaAppId.value)"
    Write-Host "API scope     : $($outputs.apiScope.value)"
    Write-Host "Inventory     : $($outputs.inventoryAppId.value) (scope $($outputs.inventoryScope.value))"
}
finally {
    foreach ($file in $temporaryFiles) { Remove-Item $file -ErrorAction SilentlyContinue }
}
