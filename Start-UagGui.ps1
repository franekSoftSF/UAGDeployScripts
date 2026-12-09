<#
.SYNOPSIS
    Opens the UAG Orchestrator desktop interface.

.DESCRIPTION
    Phase 1 of the interface: the screens that inspect, validate and report. It cannot
    create an appliance, and says so on every screen rather than hiding a disabled
    button somewhere.

        Hypervisors     the capability matrix. What is implemented, and by whom.
        Image library   the local image catalogue, with digest provenance.
        Appliances      load a project's INI files, validate them, read the resolved plan.
        History         every recorded run, and what each one created.
        Settings        paths, the Omnissa bundle, and which external tools are present.

    Deployment stays on the command line until a real lab run has verified the engine.
    See ROADMAP.md.

    WPF needs a single-threaded apartment, and PowerShell 7 starts in MTA by default. If
    this is run from an MTA session it re-launches itself with -STA rather than failing
    with a COM error forty lines in, so '.\Start-UagGui.ps1' works from any prompt.

.PARAMETER Theme
    Light or Dark. Defaults to Dark, and the header button switches it live.

.PARAMETER Culture
    String resources to load, for example 'en'. Falls back to English.

.PARAMETER VendorBundle
    Folder holding the extracted Omnissa UAG PowerShell Scripts bundle. Sets
    UAG_VENDOR_BUNDLE for this session; the Settings screen shows the result.

.PARAMETER NoRelaunch
    Do not re-launch for STA. Used by the relaunch itself, and by the tests.

.PARAMETER Verify
    Build the window and every screen, report what each one loaded, and exit without
    showing anything. Use it to check that the interface works on a machine before
    relying on it, and it is what the test suite runs.

.EXAMPLE
    .\Start-UagGui.ps1

.EXAMPLE
    .\Start-UagGui.ps1 -Theme Light -VendorBundle C:\uagdeploy

.EXAMPLE
    pwsh -STA -File .\Start-UagGui.ps1 -Verify

.LINK
    docs/dependencies.md
#>

# After the help block, not before it: a #Requires ahead of comment-based help stops
# Get-Help finding it at all. It is still enforced here - PowerShell parses the whole
# file before running any of it.
#Requires -Version 7.2
#Requires -PSEdition Core

[CmdletBinding()]
param(
    [ValidateSet('Light', 'Dark')]
    [string] $Theme = 'Dark',

    [string] $Culture = 'en',

    [string] $VendorBundle,

    [switch] $NoRelaunch,

    [switch] $Verify
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0

$repoRoot = $PSScriptRoot
$modulePath = Join-Path $repoRoot 'src/UagOrchestrator/UagOrchestrator.psd1'
$guiRoot = Join-Path $repoRoot 'src/GUI'

# ---------------------------------------------------------------------------
# Apartment state
# ---------------------------------------------------------------------------
if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
    if ($NoRelaunch) {
        throw 'WPF requires a single-threaded apartment. Start this with: pwsh -STA -File .\Start-UagGui.ps1'
    }

    Write-Host 'Re-launching in a single-threaded apartment, which WPF requires...' -ForegroundColor DarkGray

    $pwsh = (Get-Process -Id $PID).Path
    if (-not $pwsh) { $pwsh = 'pwsh' }

    $arguments = @('-STA', '-NoProfile', '-File', $PSCommandPath, '-NoRelaunch', '-Theme', $Theme, '-Culture', $Culture)
    if ($VendorBundle) { $arguments += @('-VendorBundle', $VendorBundle) }
    if ($Verify) { $arguments += '-Verify' }

    $process = Start-Process -FilePath $pwsh -ArgumentList $arguments -NoNewWindow -PassThru -Wait
    exit $process.ExitCode
}

# ---------------------------------------------------------------------------
# Prerequisites, checked before a window appears
# ---------------------------------------------------------------------------
if (-not $IsWindows) {
    throw 'The desktop interface needs Windows. The command line works everywhere: see docs/quickstart.md.'
}

if (-not (Test-Path -LiteralPath $modulePath)) {
    throw "Could not find the module at '$modulePath'. Run this from the root of the repository."
}

try {
    Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase -ErrorAction Stop
}
catch {
    throw "Could not load WPF: $($_.Exception.Message). The desktop interface needs the Windows Desktop runtime."
}

if ($VendorBundle) {
    if (Test-Path -LiteralPath $VendorBundle) {
        $env:UAG_VENDOR_BUNDLE = (Resolve-Path -LiteralPath $VendorBundle).Path
    }
    else {
        Write-Warning "-VendorBundle '$VendorBundle' does not exist; ignoring it. Set it on the Settings screen instead."
    }
}

# ---------------------------------------------------------------------------
# Load
# ---------------------------------------------------------------------------
Import-Module $modulePath -Force -ErrorAction Stop
$moduleVersion = (Get-Module -Name UagOrchestrator).Version.ToString()

# Imported, not dot-sourced. The interface is a module so that its event handlers, which
# are closures invoked long after the function that built them returned, resolve its
# functions against module scope. See the header of src/GUI/UagGui.psm1.
$guiModulePath = Join-Path $guiRoot 'UagGui.psm1'
if (-not (Test-Path -LiteralPath $guiModulePath)) {
    throw "Could not find the interface module at '$guiModulePath'."
}
Import-Module $guiModulePath -Force -ErrorAction Stop

$null = Import-UiStrings -Culture $Culture

# ---------------------------------------------------------------------------
# Build and show
# ---------------------------------------------------------------------------
$window = New-UiWindow -Theme $Theme
Initialize-UiWork -Element $window -ModulePath $modulePath

# Registration order is navigation order, and the first one registered is what opens.
# Hypervisors is first deliberately: it is the screen that says what is actually
# implemented, which is what someone should read before planning anything.
Register-UiView -Key 'Hypervisors'  -NavControlName 'NavHypervisors'  -LabelPath 'Nav.Hypervisors'  -Factory { New-UagHypervisorsView }
Register-UiView -Key 'ImageLibrary' -NavControlName 'NavImageLibrary' -LabelPath 'Nav.ImageLibrary' -Factory { New-UagImageLibraryView }
Register-UiView -Key 'Appliances'   -NavControlName 'NavAppliances'   -LabelPath 'Nav.Appliances'   -Factory { New-UagAppliancesView }
Register-UiView -Key 'History'      -NavControlName 'NavHistory'      -LabelPath 'Nav.History'      -Factory { New-UagHistoryView }
Register-UiView -Key 'Settings'     -NavControlName 'NavSettings'     -LabelPath 'Nav.Settings'     -Factory { New-UagSettingsView }

Initialize-UiShell -Window $window -ModuleVersion $moduleVersion

# Logged BEFORE the -Verify branch, deliberately.
#
# This line used to sit after it, past the 'exit 0', which meant the self-check never
# executed it - and it was calling a command the module did not export. The self-check
# reported all five screens fine while the real launch died before the window appeared,
# which is the exact failure the self-check exists to prevent.
#
# Anything this script does after building the window now runs in the checked path too.
# tests/Gui.Tests.ps1 asserts that every command this file calls actually resolves.
Write-UagLog -Activity 'gui:start' `
    -Message "Desktop interface $(if ($Verify) { 'self-check' } else { 'opened' }) (theme $Theme, culture $Culture, module $moduleVersion)."

if ($Verify) {
    # Every screen is built lazily, so showing the window is normally the only thing that
    # proves they all parse. This builds each one in turn and reports it, which is what
    # the test suite asserts on and what someone can run before relying on the interface.
    Write-Host ''
    Write-Host "UAG Orchestrator $moduleVersion - interface self-check" -ForegroundColor Cyan
    Write-Host ("PowerShell {0} ({1}), apartment {2}" -f $PSVersionTable.PSVersion, $PSVersionTable.PSEdition,
        [System.Threading.Thread]::CurrentThread.GetApartmentState())
    Write-Host ''

    $failures = @()
    foreach ($key in @('Hypervisors', 'ImageLibrary', 'Appliances', 'History', 'Settings')) {
        try {
            Show-UiView -Key $key

            # Show-UiView swallows a failure on purpose, so asking it is the only way to
            # tell. Checking the title alone is not enough: a view whose Activate threw
            # still has an instance with its title set.
            $viewError = Get-UiViewError -Key $key
            if ($viewError) { throw $viewError }

            $instance = Get-UiViewInstance -Key $key
            $title = Get-UiControl -Root $instance.Root -Name 'ViewTitle'
            if (-not $title.Text) { throw 'built, but its title is empty' }
            Write-Host ("  {0,-13} ok    {1}" -f $key, $title.Text) -ForegroundColor Green
        }
        catch {
            $failures += "$key : $($_.Exception.Message)"
            Write-Host ("  {0,-13} FAIL  {1}" -f $key, $_.Exception.Message) -ForegroundColor Red
        }
    }

    # Both palettes, because a DynamicResource that does not resolve fails silently and
    # leaves the window unstyled rather than throwing.
    foreach ($theme in @('Dark', 'Light')) {
        Set-UiTheme -Window $window -Theme $theme
        $missing = @(@('Surface', 'Text', 'Accent', 'StatePass', 'StateFail') |
                Where-Object { -not $window.TryFindResource($_) })
        if ($missing.Count -gt 0) {
            $failures += "$theme palette does not resolve: $($missing -join ', ')"
            Write-Host ("  {0,-13} FAIL  missing {1}" -f "$theme theme", ($missing -join ', ')) -ForegroundColor Red
        }
        else {
            Write-Host ("  {0,-13} ok    palette and control styles resolve" -f "$theme theme") -ForegroundColor Green
        }
    }

    $window.Close()
    Write-Host ''

    if ($failures.Count -gt 0) {
        Write-UagLog -Level Warning -Activity 'gui:stop' -Message "Self-check found $($failures.Count) problem(s): $($failures -join '; ')"
        Write-Host "$($failures.Count) problem(s) found." -ForegroundColor Red
        exit 1
    }

    Write-UagLog -Activity 'gui:stop' -Message 'Self-check passed: five screens, both themes.'
    Write-Host 'All five screens built and both themes resolve.' -ForegroundColor Green
    exit 0
}

# ShowDialog rather than an Application object: there is one window, and this keeps the
# script a script. Stop-UiWork is wired to the window's Closed event in Initialize-UiShell.
$null = $window.ShowDialog()

Write-UagLog -Activity 'gui:stop' -Message 'Desktop interface closed.'
