<#
.SYNOPSIS
    Reports what is missing to run this tool, and installs the optional PowerShell modules.

.DESCRIPTION
    Checks everything the orchestrator needs and tells you the exact command for each gap.
    By default it reports only. With -Install it installs the two PowerShell Gallery
    modules used for testing; it never installs Windows features, because enabling the
    OpenSSH client or the Hyper-V role is a decision for you, not a script.

.PARAMETER Install
    Install Pester 5 and PSScriptAnalyzer for the current user.

.PARAMETER Scope
    Install scope, CurrentUser (default) or AllUsers.

.EXAMPLE
    .\scripts\Install-Prerequisites.ps1

.EXAMPLE
    .\scripts\Install-Prerequisites.ps1 -Install
#>

# After the help block, not before it: a #Requires ahead of comment-based help stops
# Get-Help finding it at all. It is still enforced here - PowerShell parses the whole
# file before running any of it.
#Requires -Version 7.2
#Requires -PSEdition Core

[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [switch] $Install,
    [ValidateSet('CurrentUser', 'AllUsers')] [string] $Scope = 'CurrentUser'
)

$ErrorActionPreference = 'Stop'
$missing = 0

function Write-Requirement {
    param(
        [string] $Name,
        [ValidateSet('ok', 'missing', 'optional')] [string] $State,
        [string] $Detail,
        [string] $Command
    )
    $colour = switch ($State) { 'ok' { 'Green' } 'missing' { 'Red' } default { 'Yellow' } }
    Write-Host ("  [{0,-8}] {1,-22} {2}" -f $State, $Name, $Detail) -ForegroundColor $colour
    if ($Command) { Write-Host ("             {0}" -f $Command) -ForegroundColor DarkGray }
}

Write-Host ''
Write-Host 'Prerequisites for the UAG Multi-Platform Deployment Orchestrator' -ForegroundColor Cyan
Write-Host ''
Write-Host 'Required' -ForegroundColor Cyan

# ---- PowerShell 7 ---------------------------------------------------------
if ($PSVersionTable.PSEdition -eq 'Core' -and $PSVersionTable.PSVersion -ge [version]'7.2') {
    Write-Requirement 'PowerShell 7.2+' 'ok' "$($PSVersionTable.PSVersion)"
}
else {
    Write-Requirement 'PowerShell 7.2+' 'missing' "Found $($PSVersionTable.PSVersion) ($($PSVersionTable.PSEdition))" `
        'winget install --id Microsoft.PowerShell    # or https://aka.ms/powershell'
    $missing++
}

# ---- OpenSSH client -------------------------------------------------------
$sshMissing = @('ssh', 'scp', 'ssh-keyscan', 'ssh-keygen') |
    Where-Object { -not (Get-Command -Name $_ -CommandType Application -ErrorAction SilentlyContinue) }

if ($sshMissing.Count -eq 0) {
    Write-Requirement 'OpenSSH client' 'ok' "$((Get-Command ssh -CommandType Application | Select-Object -First 1).Source)"
}
else {
    Write-Requirement 'OpenSSH client' 'missing' "Missing: $($sshMissing -join ', '). Needed by the Proxmox provider." `
        'Add-WindowsCapability -Online -Name OpenSSH.Client~~~~0.0.1.0    # elevated'
    $missing++
}

Write-Host ''
Write-Host 'Optional' -ForegroundColor Cyan

# ---- Pester ---------------------------------------------------------------
$pester = Get-Module -ListAvailable -Name Pester |
    Where-Object { $_.Version -ge [version]'5.0' } | Sort-Object Version -Descending | Select-Object -First 1
if ($pester) {
    Write-Requirement 'Pester 5' 'ok' "$($pester.Version). Run .\scripts\Invoke-Tests.ps1"
}
else {
    Write-Requirement 'Pester 5' 'optional' 'Not installed. Needed only to run the tests.' `
        "Install-Module Pester -MinimumVersion 5.0 -Scope $Scope -Force"
}

# ---- PSScriptAnalyzer -----------------------------------------------------
$analyzer = Get-Module -ListAvailable -Name PSScriptAnalyzer | Sort-Object Version -Descending | Select-Object -First 1
if ($analyzer) {
    Write-Requirement 'PSScriptAnalyzer' 'ok' "$($analyzer.Version)"
}
else {
    Write-Requirement 'PSScriptAnalyzer' 'optional' 'Not installed. Needed only for -Analyze.' `
        "Install-Module PSScriptAnalyzer -Scope $Scope -Force"
}

# ---- Hyper-V --------------------------------------------------------------
if ($IsWindows) {
    if (Get-Module -ListAvailable -Name Hyper-V) {
        Write-Requirement 'Hyper-V module' 'ok' 'Present. Hyper-V deployment also needs an elevated session.'
    }
    else {
        Write-Requirement 'Hyper-V module' 'optional' 'Not installed. Needed only for Hyper-V deployment.' `
            'Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V-Management-PowerShell    # elevated'
    }

    $windowsPowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (Test-Path -LiteralPath $windowsPowerShell) {
        Write-Requirement 'PowerShell 5.1' 'ok' 'Present, for the Hyper-V key-value pair helper.'
    }
    else {
        Write-Requirement 'PowerShell 5.1' 'optional' 'Not found. Hyper-V deployment needs it for the KVP channel.'
    }
}
else {
    Write-Requirement 'Hyper-V' 'optional' 'Not applicable on this platform.'
}

# ---- vendor bundle --------------------------------------------------------
$bundle = $env:UAG_VENDOR_BUNDLE
if ($bundle -and (Test-Path -LiteralPath (Join-Path $bundle 'uagdeploy.psm1'))) {
    Write-Requirement 'Omnissa bundle' 'ok' "$bundle"
}
else {
    Write-Requirement 'Omnissa bundle' 'optional' 'Not configured. Needed only to build settingsJSON.' `
        '$env:UAG_VENDOR_BUNDLE = "C:\uagdeploy"    # after extracting the Omnissa zip'
}

# ---- ovftool and oc, for the delegated providers --------------------------
foreach ($tool in @(
        @{ Name = 'ovftool'; For = 'vSphere deployment, used by the Omnissa script' },
        @{ Name = 'oc'; For = 'OpenShift deployment, used by the Omnissa script' })) {
    if (Get-Command -Name $tool.Name -CommandType Application -ErrorAction SilentlyContinue) {
        Write-Requirement $tool.Name 'ok' "$((Get-Command $tool.Name -CommandType Application | Select-Object -First 1).Source)"
    }
    else {
        Write-Requirement $tool.Name 'optional' "Not found. Needed for $($tool.For)."
    }
}

# ---- secret vaults, needed only for [Secrets] references ------------------
# Asked of the module rather than probed here, so this script and
# Get-UagSecretProvider can never disagree about where keepassxc-cli lives.
try {
    Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'src/UagOrchestrator/UagOrchestrator.psd1') `
        -Force -ErrorAction Stop

    foreach ($provider in (Get-UagSecretProvider)) {
        if ($provider.Available) {
            Write-Requirement "vault: $($provider.Name)" 'ok' $provider.Detail
        }
        else {
            Write-Requirement "vault: $($provider.Name)" 'optional' "$($provider.Detail) Needed only for [Secrets] references."
        }
    }
}
catch {
    Write-Requirement 'secret vaults' 'optional' "Could not ask the module: $($_.Exception.Message)"
}

# ---------------------------------------------------------------------------
# Install the gallery modules
# ---------------------------------------------------------------------------
if ($Install) {
    Write-Host ''
    Write-Host 'Installing the optional PowerShell modules' -ForegroundColor Cyan
    foreach ($module in @(
            @{ Name = 'Pester'; Minimum = '5.0' },
            @{ Name = 'PSScriptAnalyzer'; Minimum = $null })) {

        $present = Get-Module -ListAvailable -Name $module.Name |
            Where-Object { -not $module.Minimum -or $_.Version -ge [version]$module.Minimum }
        if ($present) {
            Write-Host "  $($module.Name) is already installed." -ForegroundColor DarkGray
            continue
        }
        if ($PSCmdlet.ShouldProcess($module.Name, "Install from the PowerShell Gallery ($Scope)")) {
            $parameters = @{ Name = $module.Name; Scope = $Scope; Force = $true; SkipPublisherCheck = $true }
            if ($module.Minimum) { $parameters['MinimumVersion'] = $module.Minimum }
            Install-Module @parameters
            Write-Host "  Installed $($module.Name)." -ForegroundColor Green
        }
    }
    Write-Host ''
    Write-Host 'Windows features are not installed by this script. Run the commands above yourself,' -ForegroundColor DarkYellow
    Write-Host 'elevated, so that enabling OpenSSH or Hyper-V stays your decision.' -ForegroundColor DarkYellow
}

Write-Host ''
if ($missing -gt 0) {
    Write-Host "$missing required prerequisite(s) missing. The commands are above." -ForegroundColor Red
    Write-Host ''
    exit 1
}

Write-Host 'All required prerequisites are present. Next: .\Start-Uag.ps1' -ForegroundColor Green
Write-Host ''
