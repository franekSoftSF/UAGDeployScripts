<#
.SYNOPSIS
    Builds the downloadable release package.

.DESCRIPTION
    Produces dist/UagOrchestrator-<version>.zip containing the module, the examples, the
    documentation, the scripts and the launcher, plus dist/SHA256SUMS.txt.

    What is deliberately NOT in the package:
      * any Omnissa image or script - users supply their own (LICENSE-NOTICE.md)
      * any INI file other than the examples
      * anything matched by the secret patterns in .gitignore

    The build refuses to continue if it finds a file that should not be shipped, so a
    stray vendor module or a working INI cannot be published by accident.

.PARAMETER Version
    Overrides the version read from the module manifest.

.PARAMETER OutputDirectory
    Where to write the package. Defaults to dist/ in the repository root.

.PARAMETER SkipTests
    Package without running the test suite first. Not recommended.

.PARAMETER Force
    Overwrite an existing package of the same version.

.EXAMPLE
    .\scripts\Build-Release.ps1

.EXAMPLE
    .\scripts\Build-Release.ps1 -SkipTests -Force
#>

# After the help block, not before it: a #Requires ahead of comment-based help stops
# Get-Help finding it at all. It is still enforced here - PowerShell parses the whole
# file before running any of it.
#Requires -Version 7.2
#Requires -PSEdition Core

[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string] $Version,
    [string] $OutputDirectory,
    [switch] $SkipTests,
    [switch] $Force
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot
$manifestPath = Join-Path $repoRoot 'src/UagOrchestrator/UagOrchestrator.psd1'

if (-not $OutputDirectory) { $OutputDirectory = Join-Path $repoRoot 'dist' }

# ---------------------------------------------------------------------------
# Version
# ---------------------------------------------------------------------------
if (-not $Version) {
    $manifest = Import-PowerShellDataFile -LiteralPath $manifestPath
    $Version = $manifest.ModuleVersion
}
Write-Host ''
Write-Host "Building UagOrchestrator $Version" -ForegroundColor Cyan

# ---------------------------------------------------------------------------
# Tests
# ---------------------------------------------------------------------------
if (-not $SkipTests) {
    Write-Host ''
    Write-Host 'Running the test suite first.' -ForegroundColor Cyan
    & (Join-Path $PSScriptRoot 'Invoke-Tests.ps1')
    if ($LASTEXITCODE -ne 0) {
        throw 'Tests failed. Fix them, or pass -SkipTests if you know what you are doing.'
    }
}

# ---------------------------------------------------------------------------
# What goes in
# ---------------------------------------------------------------------------
$include = @(
    @{ Source = 'src';            Required = $true }
    @{ Source = 'examples';       Required = $true }
    @{ Source = 'docs';           Required = $true }
    @{ Source = 'scripts';        Required = $true }
    @{ Source = 'tests';          Required = $true }
    @{ Source = 'legacy';         Required = $false }
    @{ Source = 'Start-Uag.ps1';  Required = $true }
    # The desktop interface. src/GUI travels inside src; this is its launcher.
    @{ Source = 'Start-UagGui.ps1'; Required = $true }
    @{ Source = 'README.md';      Required = $true }
    @{ Source = 'SECURITY.md';    Required = $true }
    @{ Source = 'ROADMAP.md';     Required = $true }
    @{ Source = 'CHANGELOG.md';   Required = $true }
    @{ Source = 'CONTRIBUTING.md'; Required = $true }
    @{ Source = 'LICENSE-NOTICE.md'; Required = $true }
    @{ Source = '.gitignore';     Required = $false }
)

$staging = Join-Path ([System.IO.Path]::GetTempPath()) ("uag-build-" + [guid]::NewGuid().ToString('N'))
$packageRoot = Join-Path $staging "UagOrchestrator-$Version"
$null = New-Item -ItemType Directory -Path $packageRoot -Force

try {
    foreach ($item in $include) {
        $source = Join-Path $repoRoot $item.Source
        if (-not (Test-Path -LiteralPath $source)) {
            if ($item.Required) { throw "Required item '$($item.Source)' is missing from the repository." }
            Write-Host "  skip  $($item.Source) (not present)" -ForegroundColor DarkGray
            continue
        }
        Copy-Item -LiteralPath $source -Destination $packageRoot -Recurse -Force
        Write-Host "  add   $($item.Source)" -ForegroundColor DarkGray
    }

    # -----------------------------------------------------------------------
    # Refuse to ship anything that should not be shipped
    # -----------------------------------------------------------------------
    Write-Host ''
    Write-Host 'Checking the package for files that must not be published' -ForegroundColor Cyan

    $forbidden = @(
        @{ Pattern = '*.qcow2'; Reason = 'vendor appliance image' }
        @{ Pattern = '*.vhdx';  Reason = 'vendor appliance image' }
        @{ Pattern = '*.ova';   Reason = 'vendor appliance image' }
        @{ Pattern = '*.vmdk';  Reason = 'vendor appliance image' }
        @{ Pattern = '*.psm1';  Reason = 'possible vendor module' }
        @{ Pattern = '*.pem';   Reason = 'certificate or private key' }
        @{ Pattern = '*.key';   Reason = 'private key' }
        @{ Pattern = '*.pfx';   Reason = 'certificate bundle' }
        @{ Pattern = '*.p12';   Reason = 'certificate bundle' }
        @{ Pattern = '*.kdbx';  Reason = 'password database' }
        @{ Pattern = '*.log';   Reason = 'log file' }
        @{ Pattern = '*.yaml';  Reason = 'possible cloud-init seed' }
        @{ Pattern = '*.yml';   Reason = 'possible cloud-init seed' }
    )

    $violations = @()
    foreach ($rule in $forbidden) {
        foreach ($found in (Get-ChildItem -LiteralPath $packageRoot -Recurse -File -Filter $rule.Pattern)) {
            # This project's own .psm1 files, listed by name rather than by a pattern:
            # the rule exists to catch a vendor module that somebody left in the working
            # tree, and a wildcard exemption would catch those too.
            if ($rule.Pattern -eq '*.psm1' -and $found.Name -in @('UagOrchestrator.psm1', 'UagGui.psm1')) { continue }
            $violations += [pscustomobject]@{
                Path   = $found.FullName.Substring($packageRoot.Length + 1)
                Reason = $rule.Reason
            }
        }
    }

    # Only the examples may ship as INI files: anything else is somebody's real config.
    $allowedIni = @(Get-ChildItem -LiteralPath (Join-Path $repoRoot 'examples') -Recurse -File -Filter '*.ini' |
        ForEach-Object { $_.Name })
    $allowedIni += 'uag-lab.ini'      # the legacy example
    foreach ($ini in (Get-ChildItem -LiteralPath $packageRoot -Recurse -File -Filter '*.ini')) {
        if ($ini.Name -notin $allowedIni) {
            $violations += [pscustomobject]@{
                Path   = $ini.FullName.Substring($packageRoot.Length + 1)
                Reason = 'INI file that is not one of the shipped examples'
            }
        }
    }

    if ($violations.Count -gt 0) {
        Write-Host ''
        foreach ($violation in $violations) {
            Write-Host "  REFUSED  $($violation.Path)" -ForegroundColor Red
            Write-Host "           $($violation.Reason)" -ForegroundColor DarkRed
        }
        throw "$($violations.Count) file(s) must not be published. Remove them from the repository and build again."
    }
    Write-Host '  Nothing forbidden found.' -ForegroundColor Green

    # -----------------------------------------------------------------------
    # A short note inside the package
    # -----------------------------------------------------------------------
    $buildInfo = @(
        "UAG Multi-Platform Deployment Orchestrator $Version"
        ''
        "Built:      $((Get-Date).ToString('yyyy-MM-dd HH:mm:ss zzz'))"
        "PowerShell: $($PSVersionTable.PSVersion) ($($PSVersionTable.PSEdition))"
        "Tests:      $(if ($SkipTests) { 'SKIPPED at build time' } else { 'passed at build time' })"
        ''
        'Community project. Not an Omnissa product and not officially supported.'
        'Proxmox VE is not a platform Omnissa lists as supported for Unified Access Gateway.'
        ''
        'This package contains NO Omnissa appliance image and NO Omnissa script.'
        'Download those from Omnissa Customer Connect under your own entitlement.'
        'See LICENSE-NOTICE.md.'
        ''
        'To start:'
        '  1. Unzip anywhere.'
        '  2. pwsh -File .\Start-Uag.ps1'
        '  3. Follow docs\quickstart.md'
        ''
        'Or, on Windows, for the same information on screen:'
        '     pwsh -File .\Start-UagGui.ps1'
        'The desktop interface can inspect, validate and dry-run. It cannot deploy; that'
        'stays on the command line until a real lab run has verified the engine.'
        'See docs\gui-guide.md.'
        ''
        'Nothing in this release has been verified end to end against a real platform by'
        'an automated test. Use a disposable lab and read docs\lab-validation.md.'
    )
    [System.IO.File]::WriteAllLines((Join-Path $packageRoot 'BUILD-INFO.txt'), $buildInfo, [System.Text.UTF8Encoding]::new($false))

    # -----------------------------------------------------------------------
    # Zip it
    # -----------------------------------------------------------------------
    if (-not (Test-Path -LiteralPath $OutputDirectory)) {
        $null = New-Item -ItemType Directory -Path $OutputDirectory -Force
    }
    $zipPath = Join-Path $OutputDirectory "UagOrchestrator-$Version.zip"

    if ((Test-Path -LiteralPath $zipPath) -and -not $Force) {
        throw "'$zipPath' already exists. Pass -Force to replace it, or bump ModuleVersion."
    }

    if ($PSCmdlet.ShouldProcess($zipPath, 'Create the release package')) {
        if (Test-Path -LiteralPath $zipPath) { Remove-Item -LiteralPath $zipPath -Force }
        Compress-Archive -Path $packageRoot -DestinationPath $zipPath -CompressionLevel Optimal

        $hash = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash
        $size = [math]::Round((Get-Item -LiteralPath $zipPath).Length / 1MB, 2)
        $fileCount = @(Get-ChildItem -LiteralPath $packageRoot -Recurse -File).Count

        $sumsPath = Join-Path $OutputDirectory 'SHA256SUMS.txt'
        $existing = if (Test-Path -LiteralPath $sumsPath) {
            @(Get-Content -LiteralPath $sumsPath | Where-Object { $_ -notmatch [regex]::Escape((Split-Path -Leaf $zipPath)) })
        }
        else { @() }
        [System.IO.File]::WriteAllLines($sumsPath,
            ($existing + "$hash  $(Split-Path -Leaf $zipPath)"),
            [System.Text.UTF8Encoding]::new($false))

        Write-Host ''
        Write-Host ('-' * 70) -ForegroundColor DarkGray
        Write-Host "Package  $zipPath" -ForegroundColor Green
        Write-Host "Size     $size MB, $fileCount files"
        Write-Host "SHA-256  $hash"
        Write-Host "Sums     $sumsPath"
        Write-Host ('-' * 70) -ForegroundColor DarkGray
        Write-Host ''
        Write-Host 'Verify a downloaded copy with:' -ForegroundColor DarkGray
        Write-Host "  (Get-FileHash .\UagOrchestrator-$Version.zip -Algorithm SHA256).Hash" -ForegroundColor DarkGray
        Write-Host ''

        return [pscustomobject]@{
            PSTypeName = 'Uag.ReleasePackage'
            Version    = $Version
            Path       = $zipPath
            Sha256     = $hash
            SizeMb     = $size
            FileCount  = $fileCount
            SumsPath   = $sumsPath
        }
    }
}
finally {
    Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue
}
