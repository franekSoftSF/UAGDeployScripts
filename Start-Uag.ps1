<#
.SYNOPSIS
    Checks prerequisites, imports the UagOrchestrator module and tells you what to do next.

.DESCRIPTION
    The easiest way to start. It verifies the PowerShell version, finds the OpenSSH client,
    reports whether Pester and an Omnissa vendor bundle are available, imports the module
    from this repository and prints the next command.

    It changes nothing and contacts nothing.

.PARAMETER VendorBundle
    Folder holding the extracted Omnissa UAG PowerShell Scripts bundle. Sets
    UAG_VENDOR_BUNDLE for this session so you do not have to repeat it in every INI file.

.PARAMETER SkipChecks
    Import the module without the prerequisite report.

.PARAMETER Gui
    Open the desktop interface instead of printing the next command. Windows only, and it
    needs a single-threaded apartment, which Start-UagGui.ps1 arranges for itself.

.EXAMPLE
    .\Start-Uag.ps1

.EXAMPLE
    .\Start-Uag.ps1 -VendorBundle C:\uagdeploy

.EXAMPLE
    .\Start-Uag.ps1 -Gui
#>

# After the help block, not before it: a #Requires ahead of comment-based help stops
# Get-Help finding it at all. It is still enforced here - PowerShell parses the whole
# file before running any of it.
#Requires -Version 7.2
#Requires -PSEdition Core

[CmdletBinding()]
param(
    [string] $VendorBundle,
    [switch] $SkipChecks,
    [switch] $Gui
)

$ErrorActionPreference = 'Stop'
$repoRoot = $PSScriptRoot
$modulePath = Join-Path $repoRoot 'src/UagOrchestrator/UagOrchestrator.psd1'

function Write-Banner {
    Write-Host ''
    Write-Host '  UAG Multi-Platform Deployment Orchestrator' -ForegroundColor Cyan
    Write-Host '  Proxmox VE | vSphere | Hyper-V | Nutanix AHV | OpenShift' -ForegroundColor DarkGray
    Write-Host ''
    Write-Host '  Community project. Not an Omnissa product and not officially supported.' -ForegroundColor DarkYellow
    Write-Host '  Proxmox VE is not a platform Omnissa lists as supported for UAG.' -ForegroundColor DarkYellow
    Write-Host '  Lab use. Read SECURITY.md and LICENSE-NOTICE.md first.' -ForegroundColor DarkYellow
    Write-Host ''
}

function Write-Check {
    param(
        [string] $Name,
        [ValidateSet('ok', 'warn', 'fail', 'info')] [string] $State,
        [string] $Detail,
        [string] $Remedy
    )
    $colour = switch ($State) { 'ok' { 'Green' } 'warn' { 'Yellow' } 'fail' { 'Red' } default { 'DarkGray' } }
    Write-Host ("  [{0,-4}] {1,-22} {2}" -f $State, $Name, $Detail) -ForegroundColor $colour
    if ($Remedy) { Write-Host ("         {0}" -f $Remedy) -ForegroundColor $colour }
}

Write-Banner

if (-not (Test-Path -LiteralPath $modulePath)) {
    Write-Host "  Could not find the module at '$modulePath'." -ForegroundColor Red
    Write-Host '  Run this script from the root of the repository.' -ForegroundColor Red
    exit 1
}

$blocking = 0

if (-not $SkipChecks) {
    Write-Host '  Prerequisites' -ForegroundColor Cyan

    # ---- PowerShell -------------------------------------------------------
    $version = $PSVersionTable.PSVersion
    if ($PSVersionTable.PSEdition -ne 'Core') {
        Write-Check 'powershell' 'fail' "Windows PowerShell $version. This module needs PowerShell 7." 'Install PowerShell 7: https://aka.ms/powershell'
        $blocking++
    }
    elseif ($version -lt [version]'7.2') {
        Write-Check 'powershell' 'fail' "PowerShell $version. This module needs 7.2 or newer." 'Install PowerShell 7: https://aka.ms/powershell'
        $blocking++
    }
    else {
        Write-Check 'powershell' 'ok' "PowerShell $version ($($PSVersionTable.PSEdition))."
    }

    # ---- OpenSSH, needed by the Proxmox provider --------------------------
    $missingSsh = @()
    foreach ($tool in @('ssh', 'scp', 'ssh-keyscan', 'ssh-keygen')) {
        if (-not (Get-Command -Name $tool -CommandType Application -ErrorAction SilentlyContinue)) { $missingSsh += $tool }
    }
    if ($missingSsh.Count -eq 0) {
        $sshPath = (Get-Command ssh -CommandType Application | Select-Object -First 1).Source
        Write-Check 'openssh' 'ok' "Found at '$sshPath'."
    }
    else {
        Write-Check 'openssh' 'fail' "Missing: $($missingSsh -join ', '). The Proxmox provider needs these." 'Add-WindowsCapability -Online -Name OpenSSH.Client~~~~0.0.1.0'
        $blocking++
    }

    # ---- Hyper-V, optional ------------------------------------------------
    if ($IsWindows) {
        if (Get-Module -ListAvailable -Name Hyper-V) {
            $elevated = ([System.Security.Principal.WindowsPrincipal]::new(
                    [System.Security.Principal.WindowsIdentity]::GetCurrent())
            ).IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
            if ($elevated) { Write-Check 'hyper-v' 'ok' 'Hyper-V module present and this session is elevated.' }
            else { Write-Check 'hyper-v' 'warn' 'Hyper-V module present but this session is not elevated.' 'Hyper-V deployment needs an elevated session. Proxmox does not.' }
        }
        else {
            Write-Check 'hyper-v' 'info' 'Hyper-V module not installed. Only needed for Hyper-V deployment.' 'Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V-Management-PowerShell'
        }

        $windowsPowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        if (Test-Path -LiteralPath $windowsPowerShell) {
            Write-Check 'powershell 5.1' 'ok' 'Present, for the Hyper-V key-value pair helper.'
        }
        else {
            Write-Check 'powershell 5.1' 'warn' 'Not found. Hyper-V deployment needs it for the KVP channel.' ''
        }
    }

    # ---- Pester, optional -------------------------------------------------
    $pester = Get-Module -ListAvailable -Name Pester |
        Where-Object { $_.Version -ge [version]'5.0' } |
        Sort-Object Version -Descending | Select-Object -First 1
    if ($pester) { Write-Check 'pester' 'ok' "Pester $($pester.Version). Run .\scripts\Invoke-Tests.ps1." }
    else { Write-Check 'pester' 'info' 'Pester 5 not installed. Only needed to run the tests.' 'Install-Module Pester -MinimumVersion 5.0 -Scope CurrentUser' }

    # ---- vendor bundle, optional but recommended --------------------------
    if ($VendorBundle) {
        if (Test-Path -LiteralPath (Join-Path $VendorBundle 'uagdeploy.psm1')) {
            $env:UAG_VENDOR_BUNDLE = (Resolve-Path -LiteralPath $VendorBundle).Path
            Write-Check 'vendor bundle' 'ok' "'$env:UAG_VENDOR_BUNDLE' set for this session."
        }
        elseif (Test-Path -LiteralPath (Join-Path (Join-Path $VendorBundle 'uagdeploy') 'uagdeploy.psm1')) {
            $env:UAG_VENDOR_BUNDLE = (Resolve-Path -LiteralPath (Join-Path $VendorBundle 'uagdeploy')).Path
            Write-Check 'vendor bundle' 'ok' "'$env:UAG_VENDOR_BUNDLE' set for this session."
        }
        else {
            Write-Check 'vendor bundle' 'fail' "'$VendorBundle' does not contain uagdeploy.psm1." 'Point -VendorBundle at the folder you extracted the Omnissa zip into.'
            $blocking++
        }
    }
    elseif ($env:UAG_VENDOR_BUNDLE) {
        Write-Check 'vendor bundle' 'ok' "UAG_VENDOR_BUNDLE = '$env:UAG_VENDOR_BUNDLE'."
    }
    else {
        Write-Check 'vendor bundle' 'info' 'Not configured. Needed only to build settingsJSON.' 'Without it, deploy with -WithoutSettingsJson: network and passwords only, no edge services.'
    }

    Write-Host ''
}

if ($blocking -gt 0) {
    Write-Host "  $blocking blocking problem(s). Fix them and run this again." -ForegroundColor Red
    Write-Host ''
    exit 1
}

# ---- import ---------------------------------------------------------------
try {
    Import-Module $modulePath -Force -ErrorAction Stop
}
catch {
    Write-Host "  Failed to import the module: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}

$commandCount = @(Get-Command -Module UagOrchestrator).Count
Write-Host "  Module imported: $commandCount commands available." -ForegroundColor Green
Write-Host ''

# ---- the desktop interface, if that is what was asked for -----------------
if ($Gui) {
    $guiLauncher = Join-Path $repoRoot 'Start-UagGui.ps1'
    if (-not (Test-Path -LiteralPath $guiLauncher)) {
        Write-Host "  Could not find '$guiLauncher'." -ForegroundColor Red
        exit 1
    }
    if (-not $IsWindows) {
        Write-Host '  The desktop interface needs Windows. Everything below works everywhere.' -ForegroundColor Red
        exit 1
    }

    Write-Host '  Opening the desktop interface. It can inspect and validate; it cannot deploy.' -ForegroundColor Cyan
    Write-Host ''
    # Called rather than re-implemented, so there is one place that knows how to start it
    # - including moving itself into a single-threaded apartment for WPF.
    & $guiLauncher
    exit $LASTEXITCODE
}

Write-Host '  Providers' -ForegroundColor Cyan
Get-UagProvider | ForEach-Object {
    $colour = if ($_.Mode -eq 'Native') { 'White' } else { 'DarkGray' }
    Write-Host ("    {0,-16} {1,-10} {2}" -f $_.Name, $_.Mode, $_.Status) -ForegroundColor $colour
}
Write-Host ''

Write-Host '  Next' -ForegroundColor Cyan
Write-Host '    1. Record your node''s SSH host key, once:'
Write-Host '         Register-UagHostKey -HostName pve-lab' -ForegroundColor White
Write-Host '    2. Copy and edit an example:'
Write-Host '         Copy-Item .\examples\proxmox-single.ini .\my-uag.ini' -ForegroundColor White
Write-Host '    3. Validate it (changes nothing):'
Write-Host '         Test-UagConfiguration -Path .\my-uag.ini' -ForegroundColor White
Write-Host '    4. Dry run (changes nothing):'
Write-Host '         Invoke-UagDeployment -Path .\my-uag.ini -WhatIf' -ForegroundColor White
Write-Host '    5. Deploy:'
Write-Host '         Invoke-UagDeployment -Path .\my-uag.ini -Start -Wait' -ForegroundColor White
Write-Host ''
Write-Host '  Or, for the same checks on screen:'
Write-Host '         .\Start-Uag.ps1 -Gui' -ForegroundColor White
Write-Host ''
Write-Host '  Documentation: docs\quickstart.md, docs\proxmox-guide.md, docs\hyperv-vlan-guide.md, docs\gui-guide.md'
Write-Host "  Audit log:     $(Get-UagLogPath)"
Write-Host ''
Write-Host '  Help for any command:  Get-Help Invoke-UagDeployment -Full' -ForegroundColor DarkGray
Write-Host ''
