<#
.SYNOPSIS
    Runs the Pester suite, and optionally PSScriptAnalyzer.

.DESCRIPTION
    Every test in this suite runs against mocks. They prove the logic, the command
    sequences and the safety rules. They do NOT prove the tool works against a real
    hypervisor - see docs/lab-validation.md for that, which is a separate exercise and
    the thing this project most needs.

.PARAMETER Path
    Run one test file instead of all of them. Accepts a name such as 'Proxmox' or a path.

.PARAMETER Analyze
    Also run PSScriptAnalyzer over src/ and scripts/.

.PARAMETER CodeCoverage
    Measure coverage of src/ and print a per-file summary.

.PARAMETER CI
    Write JUnit results to test-results.xml and exit non-zero on any failure.

.PARAMETER NoRelaunch
    Do not re-launch for STA. The GUI tests are then skipped rather than run.

.EXAMPLE
    .\scripts\Invoke-Tests.ps1

.EXAMPLE
    .\scripts\Invoke-Tests.ps1 -Path Proxmox -Analyze

.EXAMPLE
    .\scripts\Invoke-Tests.ps1 -CI
#>

# After the help block, not before it: a #Requires ahead of comment-based help stops
# Get-Help finding it at all. It is still enforced here - PowerShell parses the whole
# file before running any of it.
#Requires -Version 7.2
#Requires -PSEdition Core

[CmdletBinding()]
param(
    [string] $Path,
    [switch] $Analyze,
    [switch] $CodeCoverage,
    [switch] $CI,
    [switch] $NoRelaunch
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot
$testRoot = Join-Path $repoRoot 'tests'

if ($PSVersionTable.PSEdition -ne 'Core') {
    throw 'The test suite needs PowerShell 7. Windows PowerShell cannot load this module.'
}

# tests/Gui.Tests.ps1 builds a real window, and WPF needs a single-threaded apartment,
# which PowerShell 7 does not use by default. STA costs the other tests nothing, so the
# runner moves itself rather than making the GUI tests a separate command that is easy to
# forget. Without this they skip themselves and say so.
if ($IsWindows -and -not $NoRelaunch -and
    [System.Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {

    $pwsh = (Get-Process -Id $PID).Path
    if (-not $pwsh) { $pwsh = 'pwsh' }

    $arguments = @('-STA', '-NoProfile', '-File', $PSCommandPath, '-NoRelaunch')
    if ($Path) { $arguments += @('-Path', $Path) }
    if ($Analyze) { $arguments += '-Analyze' }
    if ($CodeCoverage) { $arguments += '-CodeCoverage' }
    if ($CI) { $arguments += '-CI' }

    Write-Host 'Re-running in a single-threaded apartment, which the GUI tests need...' -ForegroundColor DarkGray
    $process = Start-Process -FilePath $pwsh -ArgumentList $arguments -NoNewWindow -PassThru -Wait
    exit $process.ExitCode
}

$pester = Get-Module -ListAvailable -Name Pester |
    Where-Object { $_.Version -ge [version]'5.0' } |
    Sort-Object Version -Descending | Select-Object -First 1
if (-not $pester) {
    throw 'Pester 5 is required: Install-Module Pester -MinimumVersion 5.0 -Scope CurrentUser -Force'
}
Import-Module Pester -MinimumVersion 5.0 -Force

# ---------------------------------------------------------------------------
# Which files to run
# ---------------------------------------------------------------------------
$targets = if ($Path) {
    if (Test-Path -LiteralPath $Path) { @((Resolve-Path -LiteralPath $Path).Path) }
    else {
        $candidate = Join-Path $testRoot "$Path.Tests.ps1"
        if (-not (Test-Path -LiteralPath $candidate)) {
            $available = (Get-ChildItem -LiteralPath $testRoot -Filter '*.Tests.ps1' |
                ForEach-Object { $_.Name -replace '\.Tests\.ps1$', '' }) -join ', '
            throw "No test file matches '$Path'. Available: $available"
        }
        @($candidate)
    }
}
else {
    @(Get-ChildItem -LiteralPath $testRoot -Filter '*.Tests.ps1' | Sort-Object Name | ForEach-Object { $_.FullName })
}

Write-Host ''
Write-Host "Running $($targets.Count) test file(s) with Pester $($pester.Version)" -ForegroundColor Cyan
Write-Host 'Every test runs against mocks. See docs/lab-validation.md for real verification.' -ForegroundColor DarkYellow
Write-Host ''

# ---------------------------------------------------------------------------
# Pester
# ---------------------------------------------------------------------------
$configuration = New-PesterConfiguration
$configuration.Run.Path = $targets
$configuration.Run.PassThru = $true
$configuration.Output.Verbosity = if ($CI) { 'Detailed' } else { 'Normal' }

if ($CI) {
    $configuration.TestResult.Enabled = $true
    $configuration.TestResult.OutputFormat = 'JUnitXml'
    $configuration.TestResult.OutputPath = Join-Path $repoRoot 'test-results.xml'
}

if ($CodeCoverage) {
    $configuration.CodeCoverage.Enabled = $true
    $configuration.CodeCoverage.Path = @(Join-Path $repoRoot 'src')
    $configuration.CodeCoverage.OutputFormat = 'JaCoCo'
    $configuration.CodeCoverage.OutputPath = Join-Path $repoRoot 'coverage.xml'
}

$result = Invoke-Pester -Configuration $configuration

Write-Host ''
Write-Host ('-' * 70) -ForegroundColor DarkGray
Write-Host ("Tests:   {0} passed, {1} failed, {2} skipped, in {3:n1}s" -f
    $result.PassedCount, $result.FailedCount, $result.SkippedCount, $result.Duration.TotalSeconds) `
    -ForegroundColor $(if ($result.FailedCount -gt 0) { 'Red' } else { 'Green' })

if ($result.FailedCount -gt 0) {
    Write-Host ''
    foreach ($failure in $result.Failed) {
        Write-Host "  FAILED  $($failure.ExpandedPath)" -ForegroundColor Red
        $message = $failure.ErrorRecord[0].Exception.Message -replace "`r?`n", ' | '
        if ($message.Length -gt 220) { $message = $message.Substring(0, 220) + '...' }
        Write-Host "          $message" -ForegroundColor DarkRed
    }
}

if ($CodeCoverage -and $result.CodeCoverage) {
    $covered = $result.CodeCoverage.CommandsExecutedCount
    $total = $result.CodeCoverage.CommandsAnalyzedCount
    $percent = if ($total -gt 0) { [math]::Round(100 * $covered / $total, 1) } else { 0 }
    Write-Host ("Coverage: {0}% ({1}/{2} commands)" -f $percent, $covered, $total) -ForegroundColor Cyan
}

# ---------------------------------------------------------------------------
# PSScriptAnalyzer
# ---------------------------------------------------------------------------
$analyzerFailures = 0
if ($Analyze) {
    Write-Host ''
    if (-not (Get-Module -ListAvailable -Name PSScriptAnalyzer)) {
        Write-Warning 'PSScriptAnalyzer is not installed: Install-Module PSScriptAnalyzer -Scope CurrentUser'
    }
    else {
        Import-Module PSScriptAnalyzer -Force
        Write-Host 'Running PSScriptAnalyzer' -ForegroundColor Cyan

        # Every exclusion lives in PSScriptAnalyzerSettings.psd1 with the reason for it,
        # and the two properties those exclusions give up are re-checked by
        # tests/Contract.Tests.ps1.
        $settings = Join-Path $repoRoot 'PSScriptAnalyzerSettings.psd1'
        $findings = @(
            Invoke-ScriptAnalyzer -Path (Join-Path $repoRoot 'src') -Recurse -Settings $settings
            Invoke-ScriptAnalyzer -Path (Join-Path $repoRoot 'scripts') -Recurse -Settings $settings
            Invoke-ScriptAnalyzer -Path (Join-Path $repoRoot 'Start-Uag.ps1') -Settings $settings
            Invoke-ScriptAnalyzer -Path (Join-Path $repoRoot 'Start-UagGui.ps1') -Settings $settings
        )

        if ($findings.Count -eq 0) {
            Write-Host '  No Error or Warning findings.' -ForegroundColor Green
        }
        else {
            foreach ($finding in $findings) {
                $colour = if ($finding.Severity -eq 'Error') { 'Red' } else { 'Yellow' }
                Write-Host ("  [{0}] {1}:{2} {3}" -f $finding.Severity, (Split-Path -Leaf $finding.ScriptName),
                    $finding.Line, $finding.RuleName) -ForegroundColor $colour
                Write-Host ("         {0}" -f $finding.Message) -ForegroundColor $colour
            }
            $analyzerFailures = @($findings | Where-Object { $_.Severity -eq 'Error' }).Count
            Write-Host ("  {0} finding(s), {1} of them errors." -f $findings.Count, $analyzerFailures) `
                -ForegroundColor $(if ($analyzerFailures -gt 0) { 'Red' } else { 'Yellow' })
        }
    }
}

Write-Host ('-' * 70) -ForegroundColor DarkGray
Write-Host ''

if ($CI -and ($result.FailedCount -gt 0 -or $analyzerFailures -gt 0)) { exit 1 }
if ($result.FailedCount -gt 0) { exit 1 }
