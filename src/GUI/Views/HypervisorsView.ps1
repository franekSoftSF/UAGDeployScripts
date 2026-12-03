<#
    Hypervisors view: wiring.

    Binds straight to Get-UagProvider. There is no second copy of the capability table
    here - if the engine's declaration changes, this screen changes with it, which is the
    only way a matrix like this stays trustworthy.

    Get-UagProvider is in-process and instant, so it is called on the UI thread rather
    than going through Start-UiWork. Background work in this GUI is for the slow things:
    validation that talks to a node, and hashing a multi-gigabyte image.
#>

Set-StrictMode -Version 3.0

function New-UagHypervisorsView {
    <#
    .SYNOPSIS
        Builds the Hypervisors view.

    .OUTPUTS
        The view contract: @{ Root; Activate }.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()

    $root = Import-UiXaml 'Views/HypervisorsView.xaml'

    # ---- static text ----
    (Get-UiControl -Root $root -Name 'ViewTitle').Text = Get-UiString 'Hypervisors.Title'
    (Get-UiControl -Root $root -Name 'ViewLead').Text = Get-UiString 'Hypervisors.Lead'
    (Get-UiControl -Root $root -Name 'LegendText').Text = Get-UiString 'Hypervisors.Legend'
    (Get-UiControl -Root $root -Name 'SelectHint').Text = Get-UiString 'Hypervisors.SelectHint'
    (Get-UiControl -Root $root -Name 'CapLead').Text = Get-UiString 'Hypervisors.CapLead'
    (Get-UiControl -Root $root -Name 'SupportTitle').Text = Get-UiString 'Hypervisors.SupportTitle'
    (Get-UiControl -Root $root -Name 'NotesTitle').Text = Get-UiString 'Hypervisors.NotesTitle'
    (Get-UiControl -Root $root -Name 'RefreshButton').Content = Get-UiString 'Common.Refresh'

    # Column headers come from the string table too, so a translation needs no XAML edit.
    (Get-UiControl -Root $root -Name 'ColName').Header = Get-UiString 'Hypervisors.ColName'
    (Get-UiControl -Root $root -Name 'ColMode').Header = Get-UiString 'Hypervisors.ColMode'
    (Get-UiControl -Root $root -Name 'ColStatus').Header = Get-UiString 'Hypervisors.ColStatus'
    (Get-UiControl -Root $root -Name 'ColImage').Header = Get-UiString 'Hypervisors.ColImage'
    (Get-UiControl -Root $root -Name 'ColMechanism').Header = Get-UiString 'Hypervisors.ColMechanism'
    (Get-UiControl -Root $root -Name 'ColCapability').Header = Get-UiString 'Hypervisors.ColCapability'
    (Get-UiControl -Root $root -Name 'ColState').Header = Get-UiString 'Hypervisors.ColState'

    # ---- controls the handlers need ----
    $providerGrid = Get-UiControl -Root $root -Name 'ProviderGrid'
    $capabilityGrid = Get-UiControl -Root $root -Name 'CapabilityGrid'
    $detailPanel = Get-UiControl -Root $root -Name 'DetailPanel'
    $selectHint = Get-UiControl -Root $root -Name 'SelectHint'
    $capTitle = Get-UiControl -Root $root -Name 'CapTitle'
    $modeText = Get-UiControl -Root $root -Name 'ModeText'
    $supportText = Get-UiControl -Root $root -Name 'SupportText'
    $notesCard = Get-UiControl -Root $root -Name 'NotesCard'
    $notesList = Get-UiControl -Root $root -Name 'NotesList'
    $refreshButton = Get-UiControl -Root $root -Name 'RefreshButton'

    # ---- behaviour ----

    $showDetail = {
        param($Provider)

        if (-not $Provider) {
            $detailPanel.Visibility = 'Collapsed'
            $selectHint.Visibility = 'Visible'
            return
        }

        $selectHint.Visibility = 'Collapsed'
        $detailPanel.Visibility = 'Visible'

        $capTitle.Text = Get-UiString 'Hypervisors.CapTitle' -Format $Provider.Name

        $modeText.Text = if ($Provider.Mode -eq 'Native') {
            Get-UiString 'Hypervisors.ModeNative'
        }
        else {
            Get-UiString 'Hypervisors.ModeDelegated'
        }

        $supportText.Text = $Provider.SupportStatement

        # Ordered as the provider declares them: the engine's order groups the lifecycle
        # stages first and the address modes after, which reads better than alphabetical.
        $rows = foreach ($key in $Provider.Capability.Keys) {
            [pscustomobject]@{
                Capability = [string]$key
                State      = [string]$Provider.Capability[$key]
            }
        }
        Set-UiItems -Control $capabilityGrid -Items @($rows)

        $notes = @()
        if ($Provider.PSObject.Properties.Name -contains 'Notes') { $notes = @($Provider.Notes) }
        if ($notes.Count -gt 0) {
            $notesList.ItemsSource = $notes
            $notesCard.Visibility = 'Visible'
        }
        else {
            $notesCard.Visibility = 'Collapsed'
        }
    }.GetNewClosure()

    $load = {
        param($Context)

        $providers = @(Get-UagProvider | ForEach-Object {
                # ImageFormat is a string array; the grid wants one cell.
                $_ | Add-Member -NotePropertyName 'ImageFormatText' `
                    -NotePropertyValue ((@($_.ImageFormat) -join ', ')) -Force -PassThru
            })

        $previous = if ($providerGrid.SelectedItem) { $providerGrid.SelectedItem.Name } else { $null }
        Set-UiItems -Control $providerGrid -Items $providers

        # Keep the selection across a refresh. Otherwise prefer the provider with the
        # most Implemented capabilities, which is the one an operator can actually use
        # today. Picking "first native" instead would land on Hyper-V, whose every stage
        # is Untested - a misleading first impression on the screen whose whole job is to
        # be honest about what works.
        $target = $null
        if ($previous) { $target = $providers | Where-Object { $_.Name -eq $previous } | Select-Object -First 1 }
        if (-not $target) {
            $target = $providers |
                Where-Object { $_.Mode -eq 'Native' } |
                Sort-Object -Property @{
                    Expression = { @($_.Capability.Values | Where-Object { $_ -eq 'Implemented' }).Count }
                    Descending = $true
                } |
                Select-Object -First 1
        }
        if (-not $target) { $target = $providers | Select-Object -First 1 }
        $providerGrid.SelectedItem = $target

        if ($Context) {
            & $Context.SetStatus (Get-UiString 'Status.Loaded' -Format $providers.Count)
            & $Context.SetRight (Get-UiString 'Status.NoChanges')
        }
    }.GetNewClosure()

    $providerGrid.Add_SelectionChanged({ & $showDetail $providerGrid.SelectedItem }.GetNewClosure())
    $refreshButton.Add_Click({ & $load (Get-UiShellContext) }.GetNewClosure())

    return @{
        Root     = $root
        Activate = $load
    }
}
