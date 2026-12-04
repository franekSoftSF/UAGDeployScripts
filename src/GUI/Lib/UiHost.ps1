<#
    XAML hosting.

    There is no compiled assembly and no code-behind here: each view is a plain XAML
    fragment loaded with XamlReader and wired up from PowerShell by control name. That
    keeps the GUI inspectable - every file in this folder is readable text - and it is
    what makes the headless tests possible, because a test can parse and construct every
    view without ever showing a window.

    Three rules the views rely on:

      * A view's XAML must NOT carry x:Class. XamlReader cannot resolve a code-behind
        type, and the error it gives is unhelpful. Views are wired by name instead.

      * Every control a view script touches must have x:Name, and Get-UiControl throws
        when it is missing rather than returning $null, because a $null here surfaces
        thirty lines later as something unrelated.

      * Do NOT call .GetNewClosure() on an event handler or a background callback.
        This is the opposite of the intuition, so it is worth stating precisely.

        A plain scriptblock keeps its defining scope chain. Created inside a view factory
        and invoked later - from a WPF event, or from the work pump in another file - it
        still sees that factory's locals, including the other closures and every control
        reference. That is what these views need.

        .GetNewClosure() instead SNAPSHOTS only the locals of the scope where it is
        called. On a nested callback that means a helper reached through the enclosing
        closure is not captured at all: it resolves to $null, and inside a function there
        is no script-scope fallback to mask it. The symptom is
        "the expression after & returned an invalid object", raised from inside the work
        pump, nowhere near the cause.

        It IS required for one thing: capturing a loop variable by value.

            foreach ($i in 1..3) { { $i } }                 -> 3, 3, 3
            foreach ($i in 1..3) { { $i }.GetNewClosure() } -> 1, 2, 3

        The navigation wiring in Shell.ps1 is the only place in this GUI that needs it,
        and it is marked there. tests/Gui.Tests.ps1 asserts no other use appears.

      * And the part of that rule learned the expensive way: a closed block ALSO gets its
        own script scope, so `$script:Anything` inside one reads $null.

            # inside the module, where $script:ShellWindow holds a real Window
            { $script:ShellWindow }.GetNewClosure()   -> $null
            { $script:ShellWindow }                   -> the Window

        That is not a variable the closure forgot to capture; it is a different script
        scope. The symptom was 'Cannot bind argument to parameter Window because it is
        null', thrown the first time anybody clicked the theme button - and the matching
        silent case, a re-entrancy guard that read $null and was therefore always open.

        So a closed handler never reads $script:. It calls a function instead
        (Get-UiShellWindow, Test-UiShellNavigating), because a function body runs in
        module scope wherever it is invoked from. tests/Gui.Tests.ps1 asserts this, and
        also clicks the controls, which is the only way this class of bug shows up at
        all: building a screen does not run its handlers.
#>

Set-StrictMode -Version 3.0

$script:UiRoot = Split-Path -Parent $PSScriptRoot
$script:UiStrings = $null
$script:UiTheme = 'Dark'

function Get-UiRoot {
    <#
    .SYNOPSIS
        The src/GUI directory, resolved once.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()
    return $script:UiRoot
}

function Import-UiStrings {
    <#
    .SYNOPSIS
        Loads the user-visible strings for a culture.

    .DESCRIPTION
        Every string the GUI shows comes from Resources/Strings.<culture>.psd1. English is
        the source language and the fallback. Adding a translation means adding a file;
        no view changes.

    .PARAMETER Culture
        A culture name such as 'en' or 'pl'. Falls back to 'en' when the file is absent.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [string] $Culture = 'en'
    )

    $directory = Join-Path $script:UiRoot 'Resources'
    $candidate = Join-Path $directory "Strings.$Culture.psd1"
    $fallback = Join-Path $directory 'Strings.en.psd1'

    $path = if (Test-Path -LiteralPath $candidate) { $candidate } else { $fallback }
    if (-not (Test-Path -LiteralPath $path)) {
        throw "No string resources found. Expected '$fallback'."
    }

    $script:UiStrings = Import-PowerShellDataFile -LiteralPath $path
    return $script:UiStrings
}

function Get-UiString {
    <#
    .SYNOPSIS
        Looks up a string by dotted path, for example 'Nav.Hypervisors'.

    .DESCRIPTION
        Throws on a missing key rather than returning the key name. A GUI that renders
        'Nav.Hypervisors' as a button label is a GUI nobody noticed was broken, and the
        tests assert that every path a view uses resolves.

    .PARAMETER Path
        Dotted path into the string table.

    .PARAMETER Format
        Values for -f formatting, when the string contains placeholders.

    .EXAMPLE
        Get-UiString 'Nav.ImageLibrary'

    .EXAMPLE
        Get-UiString 'ImageLibrary.Status.Catalogued' -Format 7
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true, Position = 0)]
        [string] $Path,

        [object[]] $Format
    )

    if (-not $script:UiStrings) { $null = Import-UiStrings }

    $node = $script:UiStrings
    foreach ($segment in ($Path -split '\.')) {
        if ($node -isnot [System.Collections.IDictionary] -or -not $node.Contains($segment)) {
            throw "String resource '$Path' does not exist (failed at '$segment')."
        }
        $node = $node[$segment]
    }

    if ($node -is [System.Collections.IDictionary]) {
        throw "String resource '$Path' is a group, not a string."
    }

    # Deliberately not 'if ($Format)'. PowerShell evaluates a single-element array as its
    # element, so @(0), @('') and @($false) are all FALSE - which meant a count of zero
    # silently skipped formatting and showed the user the literal '{0}'. An empty list is
    # exactly the case where a count is zero, so this fired on the first empty screen.
    # Formatted against the invariant culture, not the machine's. English is the source
    # language of this interface, and a Polish or German machine would otherwise render
    # 'took 0,4s' in an English sentence. A translation sets its own conventions in its
    # own string file; it does not inherit the operator's regional settings by accident.
    if ($null -ne $Format -and $Format.Count -gt 0) {
        return [string]::Format([cultureinfo]::InvariantCulture, [string]$node, $Format)
    }
    return [string]$node
}

function Import-UiXaml {
    <#
    .SYNOPSIS
        Loads one XAML file and returns its root element.

    .DESCRIPTION
        Strips the design-time attributes Visual Studio and Blend add, which XamlReader
        rejects, and gives a parse failure that names the file and the line rather than
        just the message.

    .PARAMETER Path
        Path to a .xaml file, absolute or relative to src/GUI.

    .EXAMPLE
        $window = Import-UiXaml 'Views/MainWindow.xaml'
    #>
    [CmdletBinding()]
    [OutputType([System.Windows.DependencyObject])]
    param(
        [Parameter(Mandatory = $true, Position = 0)]
        [string] $Path
    )

    $full = if ([System.IO.Path]::IsPathRooted($Path)) { $Path } else { Join-Path $script:UiRoot $Path }
    if (-not (Test-Path -LiteralPath $full)) { throw "XAML file '$full' was not found." }

    $text = [System.IO.File]::ReadAllText($full)

    # XamlReader has no design-time context, so these have to go. A view that still
    # carries x:Class cannot be loaded at all; say so plainly.
    if ($text -match 'x:Class\s*=') {
        throw "'$Path' declares x:Class. XamlReader cannot resolve code-behind; wire the view from PowerShell by control name instead."
    }
    $text = $text -replace '\s+mc:Ignorable="[^"]*"', ''
    $text = $text -replace '\s+xmlns:(mc|d)="[^"]*"', ''
    $text = $text -replace '\s+d:[A-Za-z0-9_.]+="[^"]*"', ''

    try {
        $reader = [System.Xml.XmlNodeReader]::new([xml]$text)
        return [System.Windows.Markup.XamlReader]::Load($reader)
    }
    catch {
        $inner = $_.Exception
        while ($inner.InnerException) { $inner = $inner.InnerException }
        $where = ''
        if ($inner -is [System.Windows.Markup.XamlParseException]) {
            $where = " at line $($inner.LineNumber), position $($inner.LinePosition)"
        }
        throw "Failed to parse '$Path'$where : $($inner.Message)"
    }
}

function Get-UiControl {
    <#
    .SYNOPSIS
        Finds a named control, and throws when it is absent.

    .DESCRIPTION
        Returning $null for a typo would push the failure far away from its cause, so
        this is deliberately strict. Use -Optional when absence is a legitimate state.

    .PARAMETER Root
        The element to search within, normally a loaded view.

    .PARAMETER Name
        The x:Name of the control.

    .PARAMETER Optional
        Return $null instead of throwing.

    .EXAMPLE
        $grid = Get-UiControl -Root $view -Name 'ProviderGrid'
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.Windows.FrameworkElement] $Root,

        [Parameter(Mandatory = $true, Position = 0)]
        [string] $Name,

        [switch] $Optional
    )

    $control = $Root.FindName($Name)
    if (-not $control -and -not $Optional) {
        throw "Control '$Name' was not found. Does its XAML carry x:Name=`"$Name`"?"
    }
    return $control
}

function Set-UiTheme {
    <#
    .SYNOPSIS
        Applies the light or dark palette to a window, live.

    .DESCRIPTION
        Only the palette dictionary is swapped; the control styles in Controls.xaml stay
        loaded and reference the palette with DynamicResource, so switching takes effect
        without rebuilding any view.

    .PARAMETER Window
        The window whose resources to update.

    .PARAMETER Theme
        'Light' or 'Dark'.

    .EXAMPLE
        Set-UiTheme -Window $window -Theme Light
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.Windows.Window] $Window,

        [Parameter(Mandatory = $true)]
        [ValidateSet('Light', 'Dark')]
        [string] $Theme
    )

    # Loaded through XamlReader, not ResourceDictionary.Source.
    #
    # Setting .Source to a plain absolute Windows path produces a dictionary that reports
    # Count = 1 and resolves nothing: WPF's resource loader wants a pack:// URI or a
    # relative URI with a base, and gives no error when it gets neither. Because
    # DynamicResource lookups fail silently, the window still constructs and every brush
    # is simply absent - which looks like a styling bug, not a loading bug. Loading the
    # dictionary the same way views are loaded avoids the whole problem.
    $palette = Import-UiXaml "Themes/Palette.$Theme.xaml"
    if ($palette -isnot [System.Windows.ResourceDictionary]) {
        throw "Themes/Palette.$Theme.xaml must have a ResourceDictionary as its root element."
    }

    $dictionaries = $Window.Resources.MergedDictionaries
    # The palette is always first, so Controls.xaml can override it if it ever needs to.
    if ($dictionaries.Count -gt 0) { $dictionaries[0] = $palette } else { $dictionaries.Add($palette) }

    $script:UiTheme = $Theme
}

function Get-UiTheme {
    <#
    .SYNOPSIS
        The theme currently applied.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()
    return $script:UiTheme
}

function New-UiWindow {
    <#
    .SYNOPSIS
        Loads the shell window with its theme and control styles applied.

    .DESCRIPTION
        Loads Themes/Controls.xaml into the window's resources after the palette, so
        every view gets consistent styling without importing anything itself.

    .PARAMETER Theme
        Initial theme.

    .EXAMPLE
        $window = New-UiWindow -Theme Dark
    #>
    [CmdletBinding()]
    [OutputType([System.Windows.Window])]
    param(
        [ValidateSet('Light', 'Dark')]
        [string] $Theme = 'Dark'
    )

    $window = Import-UiXaml 'Views/MainWindow.xaml'
    if ($window -isnot [System.Windows.Window]) {
        throw 'Views/MainWindow.xaml must have a Window as its root element.'
    }

    Set-UiTheme -Window $window -Theme $Theme

    $controls = Import-UiXaml 'Themes/Controls.xaml'
    if ($controls -isnot [System.Windows.ResourceDictionary]) {
        throw 'Themes/Controls.xaml must have a ResourceDictionary as its root element.'
    }
    $window.Resources.MergedDictionaries.Add($controls)

    # Prove the dictionaries actually loaded. DynamicResource failures are silent, so a
    # window whose palette never loaded renders as unstyled rather than erroring - and
    # that is a bug that reaches a user. Two sentinel lookups, one per dictionary, cost
    # nothing and turn a silent cosmetic failure into a startup error that names the file.
    foreach ($sentinel in @(
            @{ Key = 'Surface'; File = "Themes/Palette.$Theme.xaml" },
            @{ Key = 'TitleText'; File = 'Themes/Controls.xaml' })) {
        if ($null -eq $window.TryFindResource($sentinel.Key)) {
            throw "'$($sentinel.File)' loaded but its resources are not reachable: '$($sentinel.Key)' did not resolve. The window would render unstyled."
        }
    }

    return $window
}

function Invoke-UiDispatcher {
    <#
    .SYNOPSIS
        Runs a script block on the UI thread.

    .DESCRIPTION
        WPF throws if a control is touched from any thread but its own. Background work
        in this GUI reports back through the completion pump in BackgroundWork.ps1, which
        already runs on the UI thread, so this is for the rarer case of code that cannot
        be sure where it is.

    .PARAMETER Element
        Any element belonging to the target dispatcher.

    .PARAMETER Action
        What to run.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.Windows.Threading.DispatcherObject] $Element,

        [Parameter(Mandatory = $true)]
        [scriptblock] $Action
    )

    if ($Element.Dispatcher.CheckAccess()) {
        & $Action
        return
    }
    $null = $Element.Dispatcher.Invoke([action]$Action)
}

function Set-UiItems {
    <#
    .SYNOPSIS
        Replaces the contents of an items control.

    .DESCRIPTION
        The GUI refreshes on demand rather than observing changes: a PSCustomObject raises
        no property-change notification, so binding to a live collection would show stale
        values. Re-assigning ItemsSource is honest about that and cannot go stale.

        A deliberately empty result sets ItemsSource to an empty array rather than $null,
        so an empty-state message can be shown instead of an empty grid.

    .PARAMETER Control
        The ItemsControl, usually a DataGrid or ListBox.

    .PARAMETER Items
        The rows.

    .EXAMPLE
        Set-UiItems -Control $grid -Items (Get-UagProvider)
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.Windows.Controls.ItemsControl] $Control,

        [Parameter(Mandatory = $true)]
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]] $Items
    )

    $Control.ItemsSource = $null
    $Control.ItemsSource = @($Items | Where-Object { $null -ne $_ })
}

function Show-UiEmptyState {
    <#
    .SYNOPSIS
        Shows or hides an empty-state panel according to whether a grid has rows.

    .DESCRIPTION
        An empty grid with no explanation is the most common way a working tool looks
        broken. Every list screen in this GUI has a panel saying what is missing and what
        to do about it.

    .PARAMETER Panel
        The empty-state panel.

    .PARAMETER Grid
        The items control it belongs to.

    .PARAMETER Message
        Optional text to set on a TextBlock named 'EmptyMessage' inside the panel.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)] [System.Windows.FrameworkElement] $Panel,
        [Parameter(Mandatory = $true)] [System.Windows.Controls.ItemsControl] $Grid,
        [string] $Message
    )

    $count = 0
    if ($Grid.ItemsSource) { $count = @($Grid.ItemsSource).Count }

    if ($Message -and $Panel -is [System.Windows.Controls.Panel]) {
        $text = $Panel.FindName('EmptyMessage')
        if ($text) { $text.Text = $Message }
    }

    $Panel.Visibility = if ($count -eq 0) { 'Visible' } else { 'Collapsed' }
    $Grid.Visibility = if ($count -eq 0) { 'Collapsed' } else { 'Visible' }
}
