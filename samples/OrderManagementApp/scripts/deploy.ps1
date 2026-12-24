#Requires -Version 7.3
<#
.SYNOPSIS
    Deploys the Order Management sample: the same deploy/app.bicep and images to Azure or to
    Azure Local.

.DESCRIPTION
    Application-team step, after ./scripts/setup-platform.ps1. Builds and pushes the images,
    publishes the Recipes and runs 'rad deploy'. The target's Recipe Pack, not the application,
    decides what backs the queue, object storage and database.

    Values come from the 'Common' and 'Deploy' sections of the target in scripts/settings.json. Any
    other argument goes to scripts/deploy/<target>.ps1 and wins over the settings file.

    On Azure Local with 'Common' ClusterAccess 'ClusterConnect', it reaches the cluster through Azure
    Arc cluster connect for the length of the run; see scripts/lib/cluster-connect.ps1.

.EXAMPLE
    ./scripts/deploy.ps1 -Target Azure

.EXAMPLE
    ./scripts/deploy.ps1 -Target AzureLocal -SkipImageBuild -SkipRadiusInstall
#>
# Not [CmdletBinding()]: an advanced script cannot forward unknown parameters through $args.
param(
    [ValidateSet('Azure', 'AzureLocal')]
    [string]$Target,
    [string]$SettingsPath
)

$ErrorActionPreference = 'Stop'
if (-not $Target) { throw 'Specify -Target Azure or -Target AzureLocal.' }
. "$PSScriptRoot/lib/settings.ps1"
. "$PSScriptRoot/lib/cluster-connect.ps1"

$script = Join-Path $PSScriptRoot "deploy/$($Target.ToLowerInvariant()).ps1"
$settings = Read-OmsSettings $Target $SettingsPath
$arguments = Get-OmsStepArguments $settings 'Deploy' $script
foreach ($argument in $args) {
    if ($argument -is [string] -and $argument -match '^-([A-Za-z]\w*):?$') { $arguments.Remove($Matches[1]) }
}

Push-Location (Split-Path -Parent $PSScriptRoot)
$previousSubscription = Select-OmsSubscription $settings
$proxy = $null
try {
    if ($Target -eq 'AzureLocal') { $proxy = Start-OmsClusterAccess $settings }
    & $script @arguments @args
    if ($proxy) {
        $common = $settings['Common']
        Write-Host "`nThe app and Keycloak are on the site network, so open them from a machine there. kubectl from this machine needs cluster connect, open in another terminal:" -ForegroundColor Yellow
        Write-Host "  az connectedk8s proxy --name $($common['ClusterName']) --resource-group $($common['ResourceGroup']) --kube-context $($common['KubeContext'])"
    }
}
finally {
    Stop-OmsClusterConnect $proxy
    Restore-OmsSubscription $previousSubscription
    Pop-Location
}