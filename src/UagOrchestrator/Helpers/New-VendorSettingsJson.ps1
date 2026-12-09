<#
.SYNOPSIS
    Child-process helper that calls the Omnissa uagdeploy.psm1 module to build settingsJSON.

.DESCRIPTION
    This script is NOT dot-sourced into UagOrchestrator. It is launched as a separate
    pwsh process by New-UagSettingsJson, for two reasons:

      1. The vendor module calls Exit and CleanExit on validation failures. In-process
         that would terminate the operator's PowerShell session and abandon a
         half-finished deployment. In a child process it only ends the child.

      2. The vendor module prompts interactively for edge-service secrets (API server
         passwords, RADIUS shared secrets, PFX passphrases). The child inherits the
         console so those prompts work normally, while the resulting settingsJSON is
         handed back through a file with restricted permissions instead of through a
         pipe that the parent would have to buffer and risk logging.

    No vendor code is redistributed with this project. -VendorModule must point at the
    uagdeploy.psm1 you obtained from Omnissa for the same UAG release as your image.

.PARAMETER VendorModule
    Full path to uagdeploy.psm1.

.PARAMETER IniFile
    Full path to the UAG INI file.

.PARAMETER OutFile
    Where to write the settingsJSON. The caller creates this directory with restricted
    permissions and deletes the file as soon as it has been read.

.PARAMETER NewAdminUserFile
    Optional path to a UTF-8 file holding the additional admin user's password, forwarded
    to the vendor GetJSONSettings second argument.

    A file, not a parameter value: an argument would be visible in the process table for
    the lifetime of this process. The caller creates the file in a directory restricted to
    the current user and overwrites and deletes it as soon as this script exits.

.EXAMPLE
    pwsh -NoProfile -File New-VendorSettingsJson.ps1 -VendorModule C:\uagdeploy\uagdeploy.psm1 -IniFile C:\lab\uag.ini -OutFile C:\priv\settings.json
#>

# After the help block, not before it: a #Requires ahead of comment-based help stops
# Get-Help finding it at all. It is still enforced here - PowerShell parses the whole
# file before running any of it.
#Requires -Version 7.2
#Requires -PSEdition Core

# PSScriptAnalyzer: this script takes no password as a parameter value, by design. The
# only secret it reads comes from a file in a restricted directory, which is why there is
# no SecureString here: the value has to be handed to the vendor module as plain text.

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)] [string] $VendorModule,
    [Parameter(Mandatory = $true)] [string] $IniFile,
    [Parameter(Mandatory = $true)] [string] $OutFile,
    [string] $NewAdminUserFile
)

$ErrorActionPreference = 'Stop'

try {
    $modulePath = (Resolve-Path -LiteralPath $VendorModule -ErrorAction Stop).Path
    $iniPath = (Resolve-Path -LiteralPath $IniFile -ErrorAction Stop).Path

    if ([System.IO.Path]::GetFileName($modulePath) -ne 'uagdeploy.psm1') {
        Write-Warning "Expected the vendor module to be named 'uagdeploy.psm1', got '$([System.IO.Path]::GetFileName($modulePath))'. Continuing, but verify you are using the Omnissa bundle for your UAG release."
    }

    Import-Module -Name $modulePath -Force -DisableNameChecking

    foreach ($required in @('ImportIni', 'GetJSONSettings', 'GetDeploymentSettingOption')) {
        if (-not (Get-Command -Name $required -ErrorAction SilentlyContinue)) {
            throw "The vendor module did not provide '$required'. This bundle is not a supported uagdeploy.psm1."
        }
    }

    $settings = ImportIni $iniPath

    $newAdminUserPassword = ''
    if ($NewAdminUserFile -and (Test-Path -LiteralPath $NewAdminUserFile)) {
        $newAdminUserPassword = [System.IO.File]::ReadAllText($NewAdminUserFile)
    }

    $json = GetJSONSettings $settings $newAdminUserPassword
    $newAdminUserPassword = $null

    if ($json -is [array]) {
        # The vendor function writes progress with Write-Host, but a validation helper
        # that returns a value without consuming it would leak into the pipeline.
        $json = ($json | Where-Object { $_ -is [string] -and $_.TrimStart().StartsWith('{') } | Select-Object -Last 1)
    }
    if ([string]::IsNullOrWhiteSpace($json)) {
        throw 'The vendor module returned an empty settingsJSON. Check the INI file for errors reported above.'
    }
    if (-not $json.TrimStart().StartsWith('{')) {
        throw 'The vendor module did not return a JSON object. Check the INI file for errors reported above.'
    }

    # Vendor escaping is preserved byte for byte. Do not normalise, re-indent or
    # re-serialise this value: UAG parses it exactly as produced.
    [System.IO.File]::WriteAllText($OutFile, $json, [System.Text.UTF8Encoding]::new($false))
    Write-Host "settingsJSON generated successfully ($($json.Length) characters)."
    exit 0
}
catch {
    Write-Host "settingsJSON generation failed: $($_.Exception.Message)" -ForegroundColor Red
    exit 2
}
