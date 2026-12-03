<#
    History view: wiring.

    Reads the redacted run records Get-UagDeploymentState returns. Nothing on this screen
    changes anything; cleanup stays on the command line in this phase, because it
    destroys a VM and its disks.

    The stage and resource grids bind to the lower-case property names the JSON records
    use (stage, status, taskId, message, kind, reference). They are deliberately not
    renamed on the way in: the GUI shows what the record says.
#>

Set-StrictMode -Version 3.0

function Format-UagRunRow {
    <#
    .SYNOPSIS
        Turns a Uag.DeploymentState into the row shape the grid binds to.

    .DESCRIPTION
        The status word is mapped to the project's four-state vocabulary so the colour in
        this grid means the same as everywhere else. A dry run is tagged rather than
        coloured as a success, because it created nothing.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true, ValueFromPipeline = $true)] $Run
    )

    process {
        $status = [string]$Run.Status

        # 'SucceededUnverified' is what a delegated provider returns: the vendor script
        # reported success and this project cannot inspect what it created. That is not
        # the same as a verified success and must not be coloured as one.
        $state = switch -Regex ($status) {
            '^Succeeded$' { 'Pass' }
            '^SucceededUnverified$' { 'Warn' }
            '^DryRun$' { 'Skip' }
            '^Cancelled$' { 'Skip' }
            '^Failed$' { 'Fail' }
            default { 'Warn' }
        }

        $statusText = if ($Run.DryRun) { "$status (" + (Get-UiString 'History.DryRunTag') + ')' } else { $status }

        $duration = ''
        if ($Run.FinishedAt -and $Run.StartedAt) {
            $duration = [string]::Format([cultureinfo]::InvariantCulture, '{0:n1}s',
                ($Run.FinishedAt - $Run.StartedAt).TotalSeconds)
        }

        [pscustomobject]@{
            StartedText  = $Run.StartedAt.ToString('yyyy-MM-dd HH:mm:ss')
            Appliance    = $Run.Appliance
            Provider     = $Run.Provider
            StatusText   = $statusText
            State        = $state
            Vmid         = if ($Run.Vmid) { [string]$Run.Vmid } else { '' }
            # The node name first, the SSH destination only as a fallback: the column is
            # headed 'Node', and the destination carries a user name that does not belong
            # in a list somebody is about to screenshot for a ticket.
            Target       = if ($Run.Node) { $Run.Node } elseif ($Run.Target) { $Run.Target } else { '' }
            DurationText = $duration
            JobId        = $Run.JobId
            Source       = $Run
        }
    }
}

function New-UagHistoryView {
    <#
    .SYNOPSIS
        Builds the History view.

    .OUTPUTS
        The view contract: @{ Root; Activate }.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()

    $root = Import-UiXaml 'Views/HistoryView.xaml'

    (Get-UiControl -Root $root -Name 'ViewTitle').Text = Get-UiString 'History.Title'
    (Get-UiControl -Root $root -Name 'ViewLead').Text = Get-UiString 'History.Lead'
    (Get-UiControl -Root $root -Name 'EmptyTitle').Text = Get-UiString 'History.Empty'
    (Get-UiControl -Root $root -Name 'EmptyMessage').Text = Get-UiString 'History.EmptyHint'
    (Get-UiControl -Root $root -Name 'SelectHint').Text = Get-UiString 'History.SelectHint'
    (Get-UiControl -Root $root -Name 'OwnedTitle').Text = Get-UiString 'History.OwnedTitle'
    (Get-UiControl -Root $root -Name 'OwnedLead').Text = Get-UiString 'History.OwnedLead'
    (Get-UiControl -Root $root -Name 'OwnedEmpty').Text = Get-UiString 'History.OwnedEmpty'
    (Get-UiControl -Root $root -Name 'RefreshButton').Content = Get-UiString 'Common.Refresh'
    (Get-UiControl -Root $root -Name 'CopyCleanupButton').Content = Get-UiString 'Common.Copy'

    foreach ($pair in @(
            @{ Control = 'ColStarted'; Key = 'History.ColStarted' },
            @{ Control = 'ColAppliance'; Key = 'History.ColAppliance' },
            @{ Control = 'ColProvider'; Key = 'History.ColProvider' },
            @{ Control = 'ColStatus'; Key = 'History.ColStatus' },
            @{ Control = 'ColVmid'; Key = 'History.ColVmid' },
            @{ Control = 'ColTarget'; Key = 'History.ColTarget' },
            @{ Control = 'ColDuration'; Key = 'History.ColDuration' },
            @{ Control = 'ColStage'; Key = 'History.ColStage' },
            @{ Control = 'ColStageStatus'; Key = 'History.ColStageStatus' },
            @{ Control = 'ColTaskId'; Key = 'History.ColTaskId' },
            @{ Control = 'ColMessage'; Key = 'History.ColMessage' },
            @{ Control = 'ColKind'; Key = 'History.ColKind' },
            @{ Control = 'ColReference'; Key = 'History.ColReference' })) {
        (Get-UiControl -Root $root -Name $pair.Control).Header = Get-UiString $pair.Key
    }

    $runGrid = Get-UiControl -Root $root -Name 'RunGrid'
    $stageGrid = Get-UiControl -Root $root -Name 'StageGrid'
    $ownedGrid = Get-UiControl -Root $root -Name 'OwnedGrid'
    $ownedEmpty = Get-UiControl -Root $root -Name 'OwnedEmpty'
    $emptyPanel = Get-UiControl -Root $root -Name 'EmptyPanel'
    $detailPanel = Get-UiControl -Root $root -Name 'DetailPanel'
    $selectHint = Get-UiControl -Root $root -Name 'SelectHint'
    $stagesTitle = Get-UiControl -Root $root -Name 'StagesTitle'
    $cleanupHint = Get-UiControl -Root $root -Name 'CleanupHint'
    $refreshButton = Get-UiControl -Root $root -Name 'RefreshButton'
    $copyButton = Get-UiControl -Root $root -Name 'CopyCleanupButton'

    $showDetail = {
        $row = $runGrid.SelectedItem

        if (-not $row) {
            $detailPanel.Visibility = 'Collapsed'
            $selectHint.Visibility = 'Visible'
            return
        }

        $selectHint.Visibility = 'Collapsed'
        $detailPanel.Visibility = 'Visible'
        $stagesTitle.Text = Get-UiString 'History.StagesTitle' -Format $row.Appliance

        # Detailed records carry the stage list; a summary row does not, so re-read the
        # one run rather than showing an empty grid.
        $detailed = Get-UagDeploymentState -JobId $row.JobId -Detailed -Last 1 | Select-Object -First 1
        $stages = if ($detailed -and $detailed.PSObject.Properties.Name -contains 'Stages') { @($detailed.Stages) } else { @() }
        Set-UiItems -Control $stageGrid -Items $stages

        # Filtered, not just @(...): a record whose 'owned' array is absent produces
        # @($null), whose Count is 1, which would show one blank row and claim the run
        # created something.
        $owned = @($row.Source.Owned | Where-Object { $null -ne $_ })
        Set-UiItems -Control $ownedGrid -Items $owned
        $ownedEmpty.Visibility = if ($owned.Count -eq 0) { 'Visible' } else { 'Collapsed' }
        $ownedGrid.Visibility = if ($owned.Count -eq 0) { 'Collapsed' } else { 'Visible' }

        # Only a Proxmox or native Hyper-V run has resources this project can remove; for
        # a delegated run the platform's own tools are the answer.
        $cleanupHint.Text = if ($owned.Count -gt 0 -and $row.Provider -in @('Proxmox', 'HyperV')) {
            # A prefix is enough for -JobId and keeps the line readable, but a record
            # written by an older version may carry a shorter id, so do not assume eight.
            $jobId = [string]$row.JobId
            $shortId = if ($jobId.Length -gt 8) { $jobId.Substring(0, 8) } else { $jobId }
            Get-UiString 'History.CleanupHint' -Format $shortId
        }
        else {
            Get-UiString 'History.OwnedEmpty'
        }
    }.GetNewClosure()

    $load = {
        param($Context)

        $runs = @(Get-UagDeploymentState -Last 200 | Format-UagRunRow)
        $previous = if ($runGrid.SelectedItem) { $runGrid.SelectedItem.JobId } else { $null }

        Set-UiItems -Control $runGrid -Items $runs
        Show-UiEmptyState -Panel $emptyPanel -Grid $runGrid

        if ($previous) {
            $runGrid.SelectedItem = $runs | Where-Object { $_.JobId -eq $previous } | Select-Object -First 1
        }
        & $showDetail

        if ($Context) {
            & $Context.SetStatus (Get-UiString 'Status.Loaded' -Format $runs.Count)
            & $Context.SetRight (Get-UiString 'Status.NoChanges')
        }
    }.GetNewClosure()

    $runGrid.Add_SelectionChanged({ & $showDetail }.GetNewClosure())
    $refreshButton.Add_Click({ & $load (Get-UiShellContext) }.GetNewClosure())

    $copyButton.Add_Click({
            $row = $runGrid.SelectedItem
            if (-not $row) { return }
            # The full job id, not the abbreviated one shown, so the pasted command works.
            [System.Windows.Clipboard]::SetText("Remove-UagDeployment -JobId $($row.JobId)")
            & (Get-UiShellContext).SetStatus "Copied: Remove-UagDeployment -JobId $($row.JobId)"
        }.GetNewClosure())

    return @{
        Root     = $root
        Activate = $load
    }
}
