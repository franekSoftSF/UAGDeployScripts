<#
    Background work, kept dispatcher-safe by construction.

    The GUI must stay responsive while Test-UagConfiguration talks to a Proxmox node,
    which takes seconds per appliance and can block for the SSH connect timeout. So that
    work runs in a runspace pool.

    The shape here is deliberate. Rather than marshalling results back from worker
    threads - where one forgotten Dispatcher.Invoke is a crash that only happens on a
    slow network - a DispatcherTimer on the UI thread polls for completion. Every
    callback therefore runs on the UI thread already, and no view has to think about
    threading at all.

    What a view sees:

        Start-UiWork -Name 'validate' -Work { ... } -OnEach { ... } -OnDone { ... }

    OnEach fires on the UI thread for each object the work emits, OnDone once at the end
    with the full result and any error. Nothing else is needed.
#>

Set-StrictMode -Version 3.0

$script:UiRunspacePool = $null
$script:UiJobs = [System.Collections.Generic.List[object]]::new()
$script:UiPump = $null
$script:UiModulePath = $null

function Initialize-UiWork {
    <#
    .SYNOPSIS
        Starts the runspace pool and the completion pump.

    .DESCRIPTION
        Each runspace imports UagOrchestrator itself, because a runspace does not inherit
        the caller's modules. The pool is small on purpose: this GUI runs validations and
        checksums, and a wide pool against one Proxmox node just queues on its storage.

    .PARAMETER Element
        Any element of the UI thread, used for the dispatcher the pump runs on.

    .PARAMETER ModulePath
        Path to UagOrchestrator.psd1, imported into every runspace.

    .PARAMETER MaxConcurrency
        Worker runspaces. Default 3.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.Windows.Threading.DispatcherObject] $Element,

        [Parameter(Mandatory = $true)]
        [string] $ModulePath,

        [ValidateRange(1, 8)]
        [int] $MaxConcurrency = 3
    )

    if ($script:UiRunspacePool) { return }

    $script:UiModulePath = (Resolve-Path -LiteralPath $ModulePath).Path

    $state = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
    $state.ImportPSModule(@($script:UiModulePath))
    # The engine is strict; a worker that quietly tolerates a missing property would
    # behave differently from the same code on the command line.
    $state.LanguageMode = [System.Management.Automation.PSLanguageMode]::FullLanguage

    $script:UiRunspacePool = [runspacefactory]::CreateRunspacePool(1, $MaxConcurrency, $state, $Host)
    $script:UiRunspacePool.ApartmentState = 'MTA'   # workers never touch the UI
    $script:UiRunspacePool.ThreadOptions = 'ReuseThread'
    $script:UiRunspacePool.Open()

    $script:UiPump = [System.Windows.Threading.DispatcherTimer]::new()
    $script:UiPump.Interval = [timespan]::FromMilliseconds(150)
    $script:UiPump.Add_Tick({ Update-UiWork }.GetNewClosure())
    $script:UiPump.Start()
}

function Stop-UiWork {
    <#
    .SYNOPSIS
        Stops the pump and disposes the pool. Called as the window closes.
    #>
    [CmdletBinding()]
    param()

    if ($script:UiPump) { $script:UiPump.Stop(); $script:UiPump = $null }

    foreach ($job in @($script:UiJobs)) {
        try { $job.Shell.Stop() } catch { Write-Debug $_.Exception.Message }
        try { $job.Shell.Dispose() } catch { Write-Debug $_.Exception.Message }
    }
    $script:UiJobs.Clear()

    if ($script:UiRunspacePool) {
        try { $script:UiRunspacePool.Close(); $script:UiRunspacePool.Dispose() }
        catch { Write-Debug $_.Exception.Message }
        $script:UiRunspacePool = $null
    }
}

function Start-UiWork {
    <#
    .SYNOPSIS
        Runs a script block in the background and reports back on the UI thread.

    .DESCRIPTION
        -Work runs in a runspace with UagOrchestrator imported. It receives the hashtable
        given as -Argument, splatted as named parameters if the block declares them, or
        available as $Argument otherwise.

        -OnEach is called once per emitted object, -OnDone once at the end. Both run on
        the UI thread, so they can touch controls directly.

        A job with a -Name that is already running is refused, which is how the views
        prevent a double submission: the button does not have to be disabled correctly
        for the guarantee to hold.

    .PARAMETER Name
        Identifies the job. Only one job per name runs at a time.

    .PARAMETER Work
        The script block to run in the background.

    .PARAMETER Argument
        Values passed to the work block.

    .PARAMETER OnEach
        Called on the UI thread with each emitted object as $args[0].

    .PARAMETER OnProgress
        Called on the UI thread with the MessageData of each Information record the work
        writes, as $args[0].

        A separate channel from -OnEach on purpose. Progress is not a result, and a
        command that reported it on the output stream would have its progress written
        into whatever assigned its return value - which is a bug this project has
        already had once.

    .PARAMETER OnDone
        Called on the UI thread with a result object: Name, Output, Error, Cancelled,
        Duration.

    .OUTPUTS
        $true when the job started, $false when one of that name was already running.

    .EXAMPLE
        Start-UiWork -Name 'providers' -Work { Get-UagProvider } -OnDone {
            Set-UiItems -Control $grid -Items $args[0].Output
        }
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory = $true)] [string] $Name,
        [Parameter(Mandatory = $true)] [scriptblock] $Work,
        [hashtable] $Argument = @{},
        [scriptblock] $OnEach,
        [scriptblock] $OnProgress,
        [scriptblock] $OnDone
    )

    if (-not $script:UiRunspacePool) { throw 'Initialize-UiWork has not been called.' }

    if ($script:UiJobs | Where-Object { $_.Name -eq $Name }) {
        Write-Verbose "A job named '$Name' is already running; refusing to start a second."
        return $false
    }

    $shell = [powershell]::Create()
    $shell.RunspacePool = $script:UiRunspacePool
    $null = $shell.AddScript($Work.ToString())
    foreach ($key in $Argument.Keys) { $null = $shell.AddParameter($key, $Argument[$key]) }

    $output = [System.Management.Automation.PSDataCollection[psobject]]::new()

    $job = [pscustomobject]@{
        Name       = $Name
        Shell      = $shell
        Output     = $output
        Handle     = $shell.BeginInvoke([System.Management.Automation.PSDataCollection[psobject]]::new(), $output)
        OnEach     = $OnEach
        OnProgress = $OnProgress
        Reported   = 0
        OnDone     = $OnDone
        Delivered  = 0
        StartedAt  = Get-Date
    }
    $script:UiJobs.Add($job)
    return $true
}

function Test-UiWorkRunning {
    <#
    .SYNOPSIS
        Whether a job of this name is in flight.
    .DESCRIPTION
        Used by views to put a button into a busy state. The real guard against a double
        submission is in Start-UiWork, which refuses a duplicate name; this is only for
        showing it.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory = $true)] [string] $Name)
    return [bool]($script:UiJobs | Where-Object { $_.Name -eq $Name })
}

function Stop-UiWorkByName {
    <#
    .SYNOPSIS
        Cancels a running job.
    .DESCRIPTION
        The work stops at the next point PowerShell can interrupt it. A remote command
        already issued still completes on the far side; the GUI says so rather than
        implying the operation was undone.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)] [string] $Name)

    foreach ($job in @($script:UiJobs | Where-Object { $_.Name -eq $Name })) {
        $job | Add-Member -NotePropertyName 'Cancelled' -NotePropertyValue $true -Force
        try { $job.Shell.Stop() } catch { Write-Debug $_.Exception.Message }
    }
}

function Update-UiWork {
    <#
    .SYNOPSIS
        The completion pump. Runs on the UI thread, called by the DispatcherTimer.

    .DESCRIPTION
        Delivers newly emitted objects to OnEach, and for a finished job calls OnDone
        once and disposes it. A failing callback is reported and the pump keeps going: a
        bad callback in one view must not freeze the whole GUI.
    #>
    [CmdletBinding()]
    param()

    foreach ($job in @($script:UiJobs)) {

        # Stream whatever has arrived since the last tick.
        if ($job.OnEach) {
            $available = $job.Output.Count
            while ($job.Delivered -lt $available) {
                $item = $job.Output[$job.Delivered]
                $job.Delivered++
                try { & $job.OnEach $item }
                catch { Write-Warning "GUI callback (OnEach, job '$($job.Name)') failed: $($_.Exception.Message)" }
            }
        }

        # Progress arrives on the Information stream, which is read the same way and
        # with its own counter, so a job can report progress and emit results without
        # either interfering with the other.
        if ($job.OnProgress) {
            $records = $job.Shell.Streams.Information
            while ($job.Reported -lt $records.Count) {
                $record = $records[$job.Reported]
                $job.Reported++
                try { & $job.OnProgress $record.MessageData }
                catch { Write-Warning "GUI callback (OnProgress, job '$($job.Name)') failed: $($_.Exception.Message)" }
            }
        }

        if (-not $job.Handle.IsCompleted) { continue }

        $errorText = $null
        try {
            $null = $job.Shell.EndInvoke($job.Handle)
        }
        catch {
            $errorText = $_.Exception.Message
        }

        if (-not $errorText -and $job.Shell.Streams.Error.Count -gt 0) {
            $errorText = ($job.Shell.Streams.Error | ForEach-Object { $_.ToString() }) -join '; '
        }

        $warnings = @($job.Shell.Streams.Warning | ForEach-Object { $_.Message })

        $result = [pscustomobject]@{
            PSTypeName = 'Uag.Gui.WorkResult'
            Name       = $job.Name
            Output     = @($job.Output)
            Warning    = $warnings
            Error      = $errorText
            Cancelled  = [bool]($job.PSObject.Properties.Name -contains 'Cancelled' -and $job.Cancelled)
            Duration   = (Get-Date) - $job.StartedAt
        }

        $script:UiJobs.Remove($job) | Out-Null
        try { $job.Shell.Dispose() } catch { Write-Debug $_.Exception.Message }

        if ($job.OnDone) {
            try { & $job.OnDone $result }
            catch { Write-Warning "GUI callback (OnDone, job '$($job.Name)') failed: $($_.Exception.Message)" }
        }
    }
}
