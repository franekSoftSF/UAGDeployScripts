<#
    Appliances view: wiring.

    The centrepiece of this phase. Load a project's INI files, validate them, and read
    the plan the engine resolved - without creating anything.

    Rows are mutated in place and the grid is refreshed with Items.Refresh(), rather than
    rebuilding ItemsSource. Rebuilding would drop the selection and the scroll position
    on every result that arrived, which is exactly the wrong behaviour while ten
    appliances validate one after another.

    Validation streams: each file's report arrives through OnEach, so rows turn from
    'not validated' to their result progressively. That is real progress, from real
    completions - the busy bar stays indeterminate because the engine reports stages, not
    percentages, and this GUI does not invent one.
#>

Set-StrictMode -Version 3.0

function ConvertTo-UagPlanRow {
    <#
    .SYNOPSIS
        Flattens a provider plan into label/value rows for the plan panel.

    .DESCRIPTION
        Handles both plan shapes. Only fields an operator would check before a deployment
        are shown; the rest is in the INI they are looking at anyway.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)] $Plan
    )

    $row = { param($Label, $Value) [pscustomobject]@{ Label = $Label; Value = [string]$Value } }.GetNewClosure()

    if ($Plan.PSObject.TypeNames -contains 'Uag.HyperVPlan') {
        & $row 'VM name' $Plan.Name
        & $row 'Host' $Plan.Node
        & $row 'Generation' $Plan.Generation
        & $row 'Hardware' ("$($Plan.Cores) vCPU, $($Plan.MemoryMb) MB")
        & $row 'Disk' $Plan.VhdxPath
        & $row 'Source' $Plan.SourceVhdx
        foreach ($nic in $Plan.Nic) {
            $vlan = switch ($nic.VlanMode) {
                'access' { "VLAN $($nic.VlanId) (access)" }
                'trunk' { "trunk $($nic.TrunkVlanList -join ','), native $($nic.NativeVlanId)" }
                default { 'untagged' }
            }
            & $row "NIC $($nic.Index)" "$($nic.SwitchName), $vlan"
        }
        & $row 'Settings' 'Hyper-V key-value pairs, after start'
        return
    }

    # Proxmox
    & $row 'VMID' $Plan.Vmid
    & $row 'VM name' $Plan.Name
    & $row 'Node' $Plan.Node
    & $row 'Hardware' ("$($Plan.Cores)x$($Plan.Sockets) vCPU, $($Plan.Memory) MB")
    & $row 'Firmware' ("cpu=$($Plan.Cpu), bios=$($Plan.Bios), scsihw=$($Plan.ScsiHw)")
    # The setting that decides whether the appliance provisions at all.
    & $row 'SMBIOS' $(if ($Plan.Smbios1) { $Plan.Smbios1 } else { 'DISABLED - UAG will probably not provision' })
    & $row 'Disk' ("scsi0 on $($Plan.DiskStorage)" + $(if ($Plan.DiskSizeGb) { ", resized to $($Plan.DiskSizeGb) GB" } else { '' }))
    & $row 'Cloud-init' ("ide2 on $($Plan.CloudInitStorage), nocloud")
    & $row 'Seed' $Plan.SnippetVolume
    foreach ($nic in $Plan.Nic) {
        $vlan = if ($nic.Vlan) { "tag $($nic.Vlan)" } else { 'untagged' }
        if (@($nic.Trunks).Count -gt 0) { $vlan += ", trunks $(@($nic.Trunks) -join ';')" }
        & $row "net$($nic.Index)" "$($nic.Bridge), $vlan"
    }
}

function New-UagApplianceRow {
    <#
    .SYNOPSIS
        Builds a row for one INI file, before it has been validated.

    .DESCRIPTION
        Reads the file far enough to show the appliance name and the target, so the list
        is useful immediately. A file that cannot be parsed becomes a row saying so
        rather than being dropped silently.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)] [string] $Path
    )

    $row = [pscustomobject]@{
        Path       = (Resolve-Path -LiteralPath $Path).Path
        File       = Split-Path -Leaf $Path
        Appliance  = ''
        Provider   = ''
        ResultText = Get-UiString 'Appliances.NotValidated'
        State      = 'Skip'
        Summary    = ''
        Report     = $null
    }

    try {
        $config = Import-UagIni -Path $Path
        $row.Appliance = if ($config.Name) { $config.Name } else { Get-UiString 'Common.Unknown' }

        # Resolution can legitimately fail - an INI with no provider section, or two of
        # them - and that is worth showing in the list rather than at validation time.
        try {
            $row.Provider = (InModuleScopeShim $config).Name
        }
        catch {
            $row.Provider = Get-UiString 'Common.Unknown'
        }

        if ($config.Warnings.Count -gt 0) {
            $row.Summary = Get-UiString 'Appliances.ParserWarning' -Format $config.Warnings.Count
            $row.State = 'Warn'
        }
    }
    catch {
        $row.Appliance = Get-UiString 'Common.Unknown'
        $row.ResultText = Get-UiString 'Appliances.Invalid' -Format 1
        $row.State = 'Fail'
        $row.Summary = Get-UiString 'Appliances.LoadFailed' -Format $row.File, $_.Exception.Message
    }

    return $row
}

function InModuleScopeShim {
    <#
    .SYNOPSIS
        Resolves the target provider for a configuration.

    .DESCRIPTION
        Resolve-UagProvider is private to the module, deliberately. Rather than reach
        into module scope from the GUI, the provider is derived from the same facts the
        engine uses: an explicit [Orchestrator] provider, or the single provider section
        present. When that is ambiguous this throws, and the caller shows 'unknown' -
        which is the honest answer, because the engine would refuse to guess too.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)] $Configuration)

    $explicit = Get-UagSetting -Configuration $Configuration -Section 'Orchestrator' -Name 'provider'
    if ($explicit) {
        $match = Get-UagProvider | Where-Object { $_.Name -eq $explicit } | Select-Object -First 1
        if ($match) { return $match }
        throw "Unknown provider '$explicit'."
    }

    $candidates = @(Get-UagProvider | Where-Object {
            $_.AutoDetect -and $Configuration.Sections.Contains($_.SectionName)
        })
    if ($candidates.Count -eq 1) { return $candidates[0] }
    throw 'Target platform is ambiguous.'
}

function New-UagAppliancesView {
    <#
    .SYNOPSIS
        Builds the Appliances view.

    .OUTPUTS
        The view contract: @{ Root; Activate }.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()

    $root = Import-UiXaml 'Views/AppliancesView.xaml'

    (Get-UiControl -Root $root -Name 'ViewTitle').Text = Get-UiString 'Appliances.Title'
    (Get-UiControl -Root $root -Name 'ViewLead').Text = Get-UiString 'Appliances.Lead'
    (Get-UiControl -Root $root -Name 'EmptyTitle').Text = Get-UiString 'Appliances.Empty'
    (Get-UiControl -Root $root -Name 'EmptyMessage').Text = Get-UiString 'Appliances.EmptyHint'
    (Get-UiControl -Root $root -Name 'SelectHint').Text = Get-UiString 'Appliances.SelectHint'
    (Get-UiControl -Root $root -Name 'PreflightNote').Text = Get-UiString 'Appliances.PreflightNote'
    (Get-UiControl -Root $root -Name 'ScopeNote').Text = Get-UiString 'Appliances.ScopeNote'
    (Get-UiControl -Root $root -Name 'DetailLead').Text = Get-UiString 'Appliances.DetailLead'
    (Get-UiControl -Root $root -Name 'PlanTitle').Text = Get-UiString 'Appliances.PlanTitle'

    (Get-UiControl -Root $root -Name 'AddFilesButton').Content = Get-UiString 'Appliances.AddFiles'
    (Get-UiControl -Root $root -Name 'AddFolderButton').Content = Get-UiString 'Appliances.AddFolder'
    (Get-UiControl -Root $root -Name 'RemoveButton').Content = Get-UiString 'Appliances.Remove'
    (Get-UiControl -Root $root -Name 'EditButton').Content = Get-UiString 'Editor.EditButton'
    (Get-UiControl -Root $root -Name 'SelectAllButton').Content = Get-UiString 'Appliances.SelectAll'
    (Get-UiControl -Root $root -Name 'SelectNoneButton').Content = Get-UiString 'Appliances.SelectNone'
    (Get-UiControl -Root $root -Name 'ValidateLocalButton').Content = Get-UiString 'Appliances.ValidateLocal'
    (Get-UiControl -Root $root -Name 'ValidateFullButton').Content = Get-UiString 'Appliances.ValidateFull'

    foreach ($pair in @(
            @{ Control = 'ColFile'; Key = 'Appliances.ColFile' },
            @{ Control = 'ColAppliance'; Key = 'Appliances.ColAppliance' },
            @{ Control = 'ColProvider'; Key = 'Appliances.ColProvider' },
            @{ Control = 'ColResult'; Key = 'Appliances.ColResult' },
            @{ Control = 'ColDetail'; Key = 'Appliances.ColDetail' },
            @{ Control = 'ColCheck'; Key = 'Appliances.ColCheck' },
            @{ Control = 'ColCheckState'; Key = 'Appliances.ColCheckState' },
            @{ Control = 'ColCheckDetail'; Key = 'Appliances.ColCheckDetail' },
            @{ Control = 'ColRemedy'; Key = 'Appliances.ColRemedy' })) {
        (Get-UiControl -Root $root -Name $pair.Control).Header = Get-UiString $pair.Key
    }

    $applianceGrid = Get-UiControl -Root $root -Name 'ApplianceGrid'
    $checkGrid = Get-UiControl -Root $root -Name 'CheckGrid'
    $emptyPanel = Get-UiControl -Root $root -Name 'EmptyPanel'
    $detailPanel = Get-UiControl -Root $root -Name 'DetailPanel'
    $selectHint = Get-UiControl -Root $root -Name 'SelectHint'
    $detailTitle = Get-UiControl -Root $root -Name 'DetailTitle'
    $planList = Get-UiControl -Root $root -Name 'PlanList'
    $planEmpty = Get-UiControl -Root $root -Name 'PlanEmpty'
    $selectionCount = Get-UiControl -Root $root -Name 'SelectionCount'

    $addFilesButton = Get-UiControl -Root $root -Name 'AddFilesButton'
    $addFolderButton = Get-UiControl -Root $root -Name 'AddFolderButton'
    $removeButton = Get-UiControl -Root $root -Name 'RemoveButton'
    $editButton = Get-UiControl -Root $root -Name 'EditButton'
    $selectAllButton = Get-UiControl -Root $root -Name 'SelectAllButton'
    $selectNoneButton = Get-UiControl -Root $root -Name 'SelectNoneButton'
    $validateLocalButton = Get-UiControl -Root $root -Name 'ValidateLocalButton'
    $validateFullButton = Get-UiControl -Root $root -Name 'ValidateFullButton'

    # One stable collection for the lifetime of the view. Rows are mutated and the grid
    # refreshed, so selection and scroll position survive a validation run.
    $rows = [System.Collections.ObjectModel.ObservableCollection[object]]::new()
    $applianceGrid.ItemsSource = $rows

    # ---- helpers ------------------------------------------------------------

    $updateToolbar = {
        $count = $applianceGrid.SelectedItems.Count
        $total = $rows.Count
        $selectionCount.Text = if ($total -gt 0) { Get-UiString 'Common.CountSelected' -Format $count, $total } else { '' }

        $busy = (Test-UiWorkRunning -Name 'appliance:validate')
        $removeButton.IsEnabled = ($count -gt 0) -and -not $busy
        # Exactly one: editing is about a single file, and a button that silently acts
        # on the first of several selected rows is a trap.
        $editButton.IsEnabled = ($count -eq 1) -and -not $busy
        $validateLocalButton.IsEnabled = ($count -gt 0) -and -not $busy
        $validateFullButton.IsEnabled = ($count -gt 0) -and -not $busy
        $selectAllButton.IsEnabled = ($total -gt 0) -and -not $busy
        $selectNoneButton.IsEnabled = ($count -gt 0) -and -not $busy
        $addFilesButton.IsEnabled = -not $busy
        $addFolderButton.IsEnabled = -not $busy
    }.GetNewClosure()

    $showDetail = {
        $row = $applianceGrid.SelectedItem

        if (-not $row -or -not $row.Report) {
            $detailPanel.Visibility = 'Collapsed'
            $selectHint.Visibility = 'Visible'
            return
        }

        $selectHint.Visibility = 'Collapsed'
        $detailPanel.Visibility = 'Visible'
        $detailTitle.Text = Get-UiString 'Appliances.DetailTitle' -Format $row.Appliance

        Set-UiItems -Control $checkGrid -Items @($row.Report.Checks)

        # The plan is only present when the platform was contacted, so say which it is
        # rather than showing an empty panel.
        $plan = if ($row.Report.PSObject.Properties.Name -contains 'Plan') { $row.Report.Plan } else { $null }
        if ($plan) {
            $planList.ItemsSource = @(ConvertTo-UagPlanRow -Plan $plan)
            $planList.Visibility = 'Visible'
            $planEmpty.Visibility = 'Collapsed'
        }
        else {
            $planList.ItemsSource = @()
            $planList.Visibility = 'Collapsed'
            $planEmpty.Text = Get-UiString 'Appliances.PreflightNote'
            $planEmpty.Visibility = 'Visible'
        }
    }.GetNewClosure()

    $applyReport = {
        param($Report)

        $row = $rows | Where-Object { $_.Path -eq $Report.Path } | Select-Object -First 1
        if (-not $row) { return }

        $row.Report = $Report
        $row.Appliance = if ($Report.Appliance) { $Report.Appliance } else { $row.Appliance }
        $row.Provider = if ($Report.Provider) { $Report.Provider } else { $row.Provider }

        if ($Report.Valid) {
            $row.ResultText = Get-UiString 'Appliances.Valid'
            $row.State = if ($Report.Warnings -gt 0) { 'Warn' } else { 'Pass' }
        }
        else {
            $row.ResultText = Get-UiString 'Appliances.Invalid' -Format $Report.Failed
            $row.State = 'Fail'
        }

        # The first failure is what an operator acts on, so it is what the row shows.
        $firstFailure = @($Report.Checks | Where-Object { $_.State -eq 'Fail' }) | Select-Object -First 1
        $row.Summary = if ($firstFailure) { "$($firstFailure.Check): $($firstFailure.Detail)" }
        elseif ($Report.Warnings -gt 0) { Get-UiString 'Appliances.ParserWarning' -Format $Report.Warnings }
        else { '' }

        # Refresh rather than re-assign: ItemsSource re-assignment would lose the
        # selection and scroll position on every arriving result.
        $applianceGrid.Items.Refresh()
        if ($applianceGrid.SelectedItem -eq $row) { & $showDetail }
    }.GetNewClosure()

    $addPaths = {
        param([string[]] $Paths)

        $added = 0
        foreach ($path in $Paths) {
            $full = (Resolve-Path -LiteralPath $path -ErrorAction SilentlyContinue).Path
            if (-not $full) { continue }
            if ($rows | Where-Object { $_.Path -eq $full }) { continue }   # already listed
            $rows.Add((New-UagApplianceRow -Path $full))
            $added++
        }

        Show-UiEmptyState -Panel $emptyPanel -Grid $applianceGrid
        & $updateToolbar
        return $added
    }.GetNewClosure()

    $runValidation = {
        param($Context, [bool] $LocalOnly)

        $selected = @($applianceGrid.SelectedItems)
        if ($selected.Count -eq 0) { & $Context.SetStatus (Get-UiString 'Common.NothingSelected'); return }

        $paths = @($selected | ForEach-Object { $_.Path })

        # Reset the rows about to be re-checked, so a stale pass is never left on screen
        # next to a fresh failure.
        foreach ($row in $selected) {
            $row.ResultText = Get-UiString 'Appliances.NotValidated'
            $row.State = 'Skip'
            $row.Summary = ''
            $row.Report = $null
        }
        $applianceGrid.Items.Refresh()

        $started = Start-UiWork -Name 'appliance:validate' -Argument @{ Paths = $paths; LocalOnly = $LocalOnly } -Work {
            param([string[]] $Paths, [bool] $LocalOnly)
            # One report per file, emitted as it finishes, so the UI fills in
            # progressively instead of waiting for the slowest node.
            foreach ($path in $Paths) {
                try {
                    if ($LocalOnly) {
                        Test-UagConfiguration -Path $path -Local -AcceptUntested -WarningAction SilentlyContinue
                    }
                    else {
                        Test-UagConfiguration -Path $path -AcceptUntested -WarningAction SilentlyContinue
                    }
                }
                catch {
                    # A thrown validation must still produce a row, or the appliance
                    # silently stays 'not validated' and looks skipped.
                    [pscustomobject]@{
                        PSTypeName = 'Uag.ValidationReport'
                        File       = (Split-Path -Leaf $path)
                        Path       = $path
                        Appliance  = ''
                        Provider   = $null
                        Checks     = @([pscustomobject]@{
                                PSTypeName = 'Uag.Check'
                                Check      = 'validation'
                                State      = 'Fail'
                                Detail     = $_.Exception.Message
                                Remedy     = ''
                            })
                        Failed     = 1
                        Warnings   = 0
                        Valid      = $false
                        Plan       = $null
                    }
                }
            }
        } -OnEach {
            param($Report)
            if ($Report -and $Report.PSObject.Properties.Name -contains 'Path') { & $applyReport $Report }
        } -OnDone {
            param($Work)
            # Resolved here, not captured. An inner callback can reach what the outer
            # CLOSURE captured, but not the outer invocation's own parameters - and
            # $Context is a parameter of $runValidation, so by the time this fires it is
            # gone. Get-UiShellContext is a function, always resolvable.
            $ctx = Get-UiShellContext

            & $updateToolbar
            & $ctx.SetBusy $false ''

            if ($Work.Error) {
                & $ctx.SetStatus (Get-UiString 'Common.Failed' -Format $Work.Error)
                return
            }
            if ($Work.Cancelled) {
                & $ctx.SetStatus (Get-UiString 'Common.Cancelled')
                return
            }

            $reports = @($Work.Output | Where-Object { $_.PSObject.Properties.Name -contains 'Valid' })
            $valid = @($reports | Where-Object { $_.Valid }).Count
            $invalid = $reports.Count - $valid
            $warnings = ($reports | Measure-Object -Property Warnings -Sum).Sum

            & $ctx.SetStatus (Get-UiString 'Appliances.ValidDoneAll' `
                    -Format $reports.Count, $valid, $invalid, ([int]$warnings))
            & $ctx.SetRight (Get-UiString 'Common.Elapsed' -Format $Work.Duration.TotalSeconds)
        }

        if ($started) {
            & $updateToolbar
            & $Context.SetBusy $true (Get-UiString 'Appliances.ValidBusy' -Format $paths.Count)
        }
        else {
            & $Context.SetStatus (Get-UiString 'Common.AlreadyRunning')
        }
    }.GetNewClosure()

    # ---- events -------------------------------------------------------------

    $applianceGrid.Add_SelectionChanged({ & $updateToolbar; & $showDetail }.GetNewClosure())

    $addFilesButton.Add_Click({
            $context = Get-UiShellContext
            $picker = [Microsoft.Win32.OpenFileDialog]::new()
            $picker.Title = Get-UiString 'Appliances.AddFiles'
            $picker.Filter = 'UAG INI files (*.ini)|*.ini|All files (*.*)|*.*'
            $picker.Multiselect = $true
            if ($picker.ShowDialog($context.Window)) {
                $added = & $addPaths $picker.FileNames
                & $context.SetStatus (Get-UiString 'Status.Loaded' -Format $added)
            }
        }.GetNewClosure())

    $addFolderButton.Add_Click({
            $context = Get-UiShellContext
            # OpenFolderDialog exists on .NET 8+; fall back to picking any file in the
            # folder rather than dragging in Windows Forms for a folder browser.
            $folder = $null
            $dialogType = 'Microsoft.Win32.OpenFolderDialog' -as [type]
            if ($dialogType) {
                $picker = $dialogType::new()
                $picker.Title = Get-UiString 'Appliances.AddFolder'
                if ($picker.ShowDialog($context.Window)) { $folder = $picker.FolderName }
            }
            else {
                $picker = [Microsoft.Win32.OpenFileDialog]::new()
                $picker.Title = Get-UiString 'Appliances.AddFolder'
                $picker.Filter = 'Any file in the folder (*.*)|*.*'
                $picker.CheckFileExists = $false
                $picker.FileName = 'select-this-folder'
                if ($picker.ShowDialog($context.Window)) { $folder = Split-Path -Parent $picker.FileName }
            }

            if ($folder -and (Test-Path -LiteralPath $folder)) {
                $files = @(Get-ChildItem -LiteralPath $folder -Filter '*.ini' -File | Sort-Object Name)
                $added = & $addPaths @($files.FullName)
                & $context.SetStatus (Get-UiString 'Status.Loaded' -Format $added)
            }
        }.GetNewClosure())

    $removeButton.Add_Click({
            foreach ($row in @($applianceGrid.SelectedItems)) { $rows.Remove($row) | Out-Null }
            Show-UiEmptyState -Panel $emptyPanel -Grid $applianceGrid
            & $updateToolbar
            & $showDetail
        }.GetNewClosure())

    $openEditor = {
        $selected = @($applianceGrid.SelectedItems)
        if ($selected.Count -ne 1) {
            & (Get-UiShellContext).SetStatus (Get-UiString 'Editor.NeedsOne')
            return
        }

        $context = Get-UiShellContext
        $saved = Show-UagApplianceEditor -Owner $context.Window -Path $selected[0].Path
        if (-not $saved) { return }

        # The file changed, so whatever was validated before is stale. Re-read the row
        # rather than leaving a result that no longer describes the file on screen.
        $fresh = New-UagApplianceRow -Path $selected[0].Path
        $index = $rows.IndexOf($selected[0])
        if ($index -ge 0) {
            $rows[$index] = $fresh
            $applianceGrid.Items.Refresh()
            $applianceGrid.SelectedItem = $rows[$index]
        }
        & $showDetail
        & $context.SetStatus (Get-UiString 'Editor.Saved' -Format 1, [System.IO.Path]::GetFileName($selected[0].Path), "$($selected[0].Path).bak")
    }.GetNewClosure()

    $editButton.Add_Click({ & $openEditor }.GetNewClosure())
    # Double-click a row: the gesture people try first.
    $applianceGrid.Add_MouseDoubleClick({ & $openEditor }.GetNewClosure())

    $selectAllButton.Add_Click({ $applianceGrid.SelectAll() }.GetNewClosure())
    $selectNoneButton.Add_Click({ $applianceGrid.UnselectAll() }.GetNewClosure())

    $validateLocalButton.Add_Click({ & $runValidation (Get-UiShellContext) $true }.GetNewClosure())
    $validateFullButton.Add_Click({ & $runValidation (Get-UiShellContext) $false }.GetNewClosure())

    return @{
        Root     = $root
        Activate = {
            param($Context)
            Show-UiEmptyState -Panel $emptyPanel -Grid $applianceGrid
            & $updateToolbar
            & $Context.SetStatus (Get-UiString 'Status.Ready')
            & $Context.SetRight ''
        }.GetNewClosure()

        # Exposed for the tests, which drive the screen without a message loop.
        AddPaths = $addPaths
        Rows     = $rows
    }
}
