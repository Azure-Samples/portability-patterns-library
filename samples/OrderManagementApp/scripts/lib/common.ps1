# Shared by the setup and deploy scripts: native commands they check, and the parameter files and
# secrets they generate.

# $ErrorActionPreference does not apply to native commands, so every external call is checked.
# Returns what the command printed.
function Invoke-Checked {
    param(
        [Parameter(Mandatory = $true)][string]$What,
        [Parameter(Mandatory = $true)][scriptblock]$Command
    )

    & $Command
    if ($LASTEXITCODE -ne 0) {
        throw "$What failed with exit code $LASTEXITCODE."
    }
}

# Creates the Radius.Core Environment `bootstrap` that the Recipe Pack and Environment deploys run
# in, if it isn't there yet, and returns its resource ID. A cluster deployed with an older Radius
# also holds an Applications.Core Environment of that name, so `rad deploy` is given the ID.
function Initialize-OmsBootstrapEnvironment {
    param(
        [Parameter(Mandatory = $true)][string]$KubeContext,
        [Parameter(Mandatory = $true)][string]$Group,
        [Parameter(Mandatory = $true)][string]$Workspace
    )

    $namespace = 'oms-bootstrap'
    Set-OmsNamespace $KubeContext $namespace
    $created = rad env create bootstrap --group $Group --workspace $Workspace --kubernetes-namespace $namespace 2>&1 | Out-String
    # An earlier run already created it: the server then names this Environment as the namespace's owner.
    if ($LASTEXITCODE -ne 0 -and $created -notmatch "Radius\.Core/environments/bootstrap\)") {
        Write-Host $created
        throw "rad env create bootstrap failed with exit code $LASTEXITCODE."
    }
    return "/planes/radius/local/resourcegroups/$Group/providers/Radius.Core/environments/bootstrap"
}

# Writes an ARM-format parameter file for `az deployment` or `rad deploy`, whose
# `--parameters key=value` only handles strings: arrays, objects and booleans go through a file.
# It's owner-only, as New-TemporaryFile creates it, since it can carry passwords, and ends in .json.
# Returns its path; the caller deletes it.
function New-ParameterFile {
    param([Parameter(Mandatory = $true)][hashtable]$Values)

    $parameters = @{}
    foreach ($key in $Values.Keys) {
        $parameters[$key] = @{ value = $Values[$key] }
    }

    $document = @{
        '$schema'      = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'
        contentVersion = '1.0.0.0'
        parameters     = $parameters
    }

    $file = New-TemporaryFile
    $path = "$($file.FullName).json"
    Move-Item $file $path
    # Without a BOM, which the az and rad CLIs reject.
    [System.IO.File]::WriteAllText($path, ($document | ConvertTo-Json -Depth 10), [System.Text.UTF8Encoding]::new($false))
    return $path
}

# 24 random bytes as base64url, so the value survives being pasted into a URL or a header unescaped.
function New-RandomSecret {
    $bytes = [byte[]]::new(24)
    [System.Security.Cryptography.RandomNumberGenerator]::Fill($bytes)
    return [Convert]::ToBase64String($bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}
