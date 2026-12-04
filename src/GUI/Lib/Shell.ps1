<#
    The shell: header, navigation, status bar, view switching.

    The view contract is deliberately small. A view file defines one function returning:

        @{
            Root     = <FrameworkElement>   the UI to place in the content host
            Activate = { param($Context) }.GetNewClosure()  called each time the view is shown
        }

    $Context gives a view everything it needs without a global:

        SetStatus   { param($Text) }            left-hand status text
        SetBusy     { param($IsBusy, $Text) }   the indeterminate bar and status text
        Strings     the loaded string table
        Window      the shell window, for dialogs

    A view never reaches for the window directly and never starts its own timer.
#>

Set-StrictMode -Version 3.0

$script:ShellWindow = $null

# Set while Show-UiView is checking a navigation button itself, so the Checked handler
# does not call Show-UiView straight back for the view that is already being shown.
$script:ShellNavigating = $false
$script:ShellViews = [ordered]@{}
$script:ShellContext = $null
$script:ShellCurrent = $null

function New-UiShellContext {
    <#
    .SYNOPSIS
        Builds the context object handed to every view.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)] [System.Windows.Window] $Window
    )

    $statusText = Get-UiControl -Root $Window -Name 'StatusText'
    $statusRight = Get-UiControl -Root $Window -Name 'StatusRight'
    $busyBar = Get-UiControl -Root $Window -Name 'BusyBar'

    return [pscustomobject]@{
        PSTypeName = 'Uag.Gui.Context'
        Window     = $Window

        SetStatus  = {
            param([string] $Text)
            $statusText.Text = $Text
        }.GetNewClosure()

        SetRight   = {
            param([string] $Text)
            $statusRight.Text = $Text
        }.GetNewClosure()

        SetBusy    = {
            param([bool] $IsBusy, [string] $Text)
            $busyBar.Visibility = if ($IsBusy) { 'Visible' } else { 'Collapsed' }
            if ($Text) { $statusText.Text = $Text }
        }.GetNewClosure()
    }
}

function Register-UiView {
    <#
    .SYNOPSIS
        Registers a view against the navigation button that shows it.

    .PARAMETER Key
        Identifier, matching the nav button name without the 'Nav' prefix.

    .PARAMETER NavControlName
        x:Name of the RadioButton in the shell.

    .PARAMETER LabelPath
        String resource path for the button label.

    .PARAMETER Factory
        Script block returning the view contract hashtable. Called once, lazily, the
        first time the view is shown - so a screen nobody opens costs nothing, and a
        broken screen cannot stop the window from appearing.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)] [string] $Key,
        [Parameter(Mandatory = $true)] [string] $NavControlName,
        [Parameter(Mandatory = $true)] [string] $LabelPath,
        [Parameter(Mandatory = $true)] [scriptblock] $Factory
    )

    $script:ShellViews[$Key] = [pscustomobject]@{
        Key            = $Key
        NavControlName = $NavControlName
        LabelPath      = $LabelPath
        Factory        = $Factory
        Instance       = $null
        # Set by Show-UiView when the factory or Activate throws, cleared when it does
        # not. Without it a caller cannot tell a working screen from one showing the
        # error panel: the instance exists either way, with its title filled in. That
        # is exactly how the self-check reported a broken History screen as 'ok'.
        Error          = $null
    }
}

function Show-UiView {
    <#
    .SYNOPSIS
        Shows a registered view, building it on first use.

    .DESCRIPTION
        A factory or Activate that throws is reported in the status bar and as a panel in
        the content host, rather than taking the window down. One broken screen should
        leave the other four usable.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)] [string] $Key
    )

    if (-not $script:ShellViews.Contains($Key)) { throw "No view registered as '$Key'." }
    $entry = $script:ShellViews[$Key]
    # Not $host: that is the PowerShell host object.
    $viewHost = Get-UiControl -Root $script:ShellWindow -Name 'ViewHost'

    try {
        if (-not $entry.Instance) {
            $entry.Instance = & $entry.Factory
            if (-not $entry.Instance -or -not $entry.Instance.Root) {
                throw "The factory for view '$Key' returned no Root element."
            }
        }

        $viewHost.Content = $entry.Instance.Root
        $script:ShellCurrent = $Key

        # Keep the sidebar in step when this was called in code rather than by a click -
        # by the launcher's first view, by the self-check, by a test. Without it the
        # sidebar highlights one screen while another is on display.
        # $script:ShellNavigating stops the Checked handler calling straight back in.
        $navButton = Get-UiControl -Root $script:ShellWindow -Name $entry.NavControlName
        if (-not $navButton.IsChecked) {
            $script:ShellNavigating = $true
            try { $navButton.IsChecked = $true } finally { $script:ShellNavigating = $false }
        }

        & $script:ShellContext.SetStatus (Get-UiString 'Status.Ready')
        & $script:ShellContext.SetRight ''

        if ($entry.Instance.Activate) {
            & $entry.Instance.Activate $script:ShellContext
        }

        $entry.Error = $null
    }
    catch {
        $message = $_.Exception.Message
        $entry.Error = $message
        Write-Warning "View '$Key' failed: $message"

        $panel = [System.Windows.Controls.StackPanel]::new()
        $panel.Margin = [System.Windows.Thickness]::new(32)

        $title = [System.Windows.Controls.TextBlock]::new()
        $title.Text = "This screen failed to load"
        $title.FontSize = 19
        $title.FontWeight = 'SemiBold'
        $title.Foreground = $script:ShellWindow.TryFindResource('StateFail')
        $title.Margin = [System.Windows.Thickness]::new(0, 0, 0, 10)
        $null = $panel.Children.Add($title)

        $detail = [System.Windows.Controls.TextBlock]::new()
        $detail.Text = $message
        $detail.TextWrapping = 'Wrap'
        $detail.Foreground = $script:ShellWindow.TryFindResource('Text')
        $null = $panel.Children.Add($detail)

        $hint = [System.Windows.Controls.TextBlock]::new()
        $hint.Text = 'The other screens are unaffected. The command line equivalent of this screen still works.'
        $hint.TextWrapping = 'Wrap'
        $hint.Margin = [System.Windows.Thickness]::new(0, 14, 0, 0)
        $hint.Foreground = $script:ShellWindow.TryFindResource('TextMuted')
        $null = $panel.Children.Add($hint)

        $viewHost.Content = $panel
        & $script:ShellContext.SetStatus (Get-UiString 'Common.Failed' -Format $message)
    }
}

function Initialize-UiShell {
    <#
    .SYNOPSIS
        Fills in the shell's text, wires navigation and the theme button, and shows the
        first view.

    .PARAMETER Window
        The window from New-UiWindow.

    .PARAMETER ModuleVersion
        Shown in the header.

    .EXAMPLE
        Initialize-UiShell -Window $window -ModuleVersion '0.3.0'
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)] [System.Windows.Window] $Window,
        [string] $ModuleVersion = ''
    )

    $script:ShellWindow = $Window
    $script:ShellContext = New-UiShellContext -Window $Window

    # ---- header and the notice band ----
    (Get-UiControl -Root $Window -Name 'HeaderTitle').Text = Get-UiString 'App.Title'
    (Get-UiControl -Root $Window -Name 'HeaderSubtitle').Text = Get-UiString 'App.Subtitle'
    (Get-UiControl -Root $Window -Name 'PhaseNotice').Text = Get-UiString 'App.PhaseNotice'
    (Get-UiControl -Root $Window -Name 'DisclaimerNotice').Text = Get-UiString 'App.Disclaimer'
    $Window.Title = Get-UiString 'App.Title'

    if ($ModuleVersion) {
        (Get-UiControl -Root $Window -Name 'VersionText').Text = Get-UiString 'App.Version' -Format $ModuleVersion
    }

    (Get-UiControl -Root $Window -Name 'NavSectionPlan').Text = Get-UiString 'Nav.SectionPlan'
    (Get-UiControl -Root $Window -Name 'NavSectionReview').Text = Get-UiString 'Nav.SectionReview'

    # ---- theme button ----
    $themeButton = Get-UiControl -Root $Window -Name 'ThemeButton'
    $setThemeLabel = {
        # The button offers the OTHER theme, which is what the label must name.
        $other = if ((Get-UiTheme) -eq 'Dark') { 'Light' } else { 'Dark' }
        $themeButton.Content = Get-UiString "App.Theme$other"
    }.GetNewClosure()
    & $setThemeLabel

    # Get-UiShellWindow, not $script:ShellWindow. GetNewClosure gives the block its own
    # script scope, so a $script: read inside a closed handler resolves against that -
    # and gets $null - while the module itself holds the real value. This threw
    # 'Cannot bind argument to parameter Window because it is null' the moment anyone
    # clicked the button. A function call has no such problem: it runs in module scope
    # wherever it is called from.
    $themeButton.Add_Click({
            $next = if ((Get-UiTheme) -eq 'Dark') { 'Light' } else { 'Dark' }
            Set-UiTheme -Window (Get-UiShellWindow) -Theme $next
            & $setThemeLabel
        }.GetNewClosure())

    # ---- navigation ----
    foreach ($key in $script:ShellViews.Keys) {
        $entry = $script:ShellViews[$key]
        $button = Get-UiControl -Root $Window -Name $entry.NavControlName
        $button.Content = Get-UiString $entry.LabelPath

        # The ONE place in this GUI that needs GetNewClosure: $viewKey is a loop
        # variable, so a plain block would capture the variable rather than its value and
        # every button would show the last view. See the rule in UiHost.ps1.
        $viewKey = $entry.Key
        # Test-UiShellNavigating for the same reason as above. Read as $script: here it
        # was always $null, so the guard was always true: it never actually stopped the
        # re-entrant call it exists to stop. It failed open rather than throwing, which
        # is why nothing noticed.
        $button.Add_Checked({
                if (-not (Test-UiShellNavigating)) { Show-UiView -Key $viewKey }
            }.GetNewClosure())
    }

    # ---- shut the background pump down with the window ----
    $Window.Add_Closed({ Stop-UiWork }.GetNewClosure())

    # ---- first view ----
    $first = @($script:ShellViews.Keys)[0]
    Show-UiView -Key $first
}

function Get-UiViewInstance {
    <#
    .SYNOPSIS
        The built instance of a registered view, or $null when it has not been shown yet.

    .DESCRIPTION
        Views are built lazily, so this returns $null until the view has been navigated
        to at least once. Used by the tests to drive a screen without a message loop and
        without a file dialog: a view exposes the few operations a test needs on its
        contract, and nothing else.

    .PARAMETER Key
        The key the view was registered under.

    .EXAMPLE
        $view = Get-UiViewInstance -Key Appliances
        & $view.AddPaths @('C:\lab\uag.ini')
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)] [string] $Key)

    if (-not $script:ShellViews.Contains($Key)) { throw "No view registered as '$Key'." }
    return $script:ShellViews[$Key].Instance
}

function Get-UiViewError {
    <#
    .SYNOPSIS
        The message from the last failed attempt to show a view, or $null if it is fine.

    .DESCRIPTION
        Show-UiView deliberately does not rethrow: one broken screen should leave the
        other four usable. That means the only in-process evidence of a failure is this
        field, which is what the self-check and the tests assert on.

    .PARAMETER Key
        The key the view was registered under.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory = $true)] [string] $Key)

    if (-not $script:ShellViews.Contains($Key)) { throw "No view registered as '$Key'." }
    return $script:ShellViews[$Key].Error
}

function Get-UiShellWindow {
    <#
    .SYNOPSIS
        The shell window, for code that cannot read module scope directly.

    .DESCRIPTION
        Exists because a script block closed with GetNewClosure gets its own script
        scope: $script:ShellWindow inside such a block is $null, however plainly it is
        written. Event handlers are all closed blocks, so they ask for the window instead
        of reading it. See the closure rule in UiHost.ps1.
    #>
    [CmdletBinding()]
    [OutputType([System.Windows.Window])]
    param()
    return $script:ShellWindow
}

function Test-UiShellNavigating {
    <#
    .SYNOPSIS
        True while Show-UiView is checking a navigation button itself.

    .DESCRIPTION
        The re-entrancy guard, read through a function for the same reason as
        Get-UiShellWindow: as $script: inside a closed handler it was always $null, so
        the guard was always open.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param()
    return [bool]$script:ShellNavigating
}

function Get-UiShellContext {
    <#
    .SYNOPSIS
        The context object, for a view that needs it outside Activate.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()
    return $script:ShellContext
}
