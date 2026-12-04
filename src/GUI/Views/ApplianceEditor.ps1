<#
    The appliance editor: wiring.

    This is the first part of the interface that writes a file, and the whole design is
    built around deserving that. Three things make it acceptable:

      the vocabulary   a setting is picked from the keys its section defines, so the
                       common mistake - a key in the wrong section, or misspelled - is
                       not available to make;
      losslessness     Set-UagApplianceSetting writes through Export-UagIni, so comments,
                       ordering and every section untouched by the edit survive exactly;
      visibility       nothing is written until Save, the file is named on screen, a
                       backup is made, and the result says how many settings changed and
                       where the backup went.

    It edits a file. It still does not touch a hypervisor.
#>

Set-StrictMode -Version 3.0

function Format-UagSettingRow {
    <#
    .SYNOPSIS
        Turns a Uag.ApplianceSetting into the row the editor grid binds to.

    .DESCRIPTION
        The state column carries the one thing that is worth colouring: whether this
        project or the Omnissa vocabulary recognises the key. 'unknown' is amber, never
        red - neither vocabulary is exhaustive, and an unrecognised key is often simply
        a setting no example demonstrates.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory = $true, ValueFromPipeline = $true)] $Setting)

    process {
        [pscustomobject]@{
            Section   = $Setting.Section
            Name      = $Setting.Name
            Value     = $Setting.Value
            StateText = $(if ($Setting.Known) { Get-UiString 'Editor.Known' } else { Get-UiString 'Editor.Unknown' })
            State     = $(if ($Setting.Known) { 'Pass' } else { 'Warn' })
            Kind      = $Setting.Kind
            ReadBy    = $Setting.ReadBy
            IsSecret  = $Setting.IsSecret
            Original  = $Setting.Value
        }
    }
}

function Show-UagApplianceEditor {
    <#
    .SYNOPSIS
        Opens the editor for one appliance definition.

    .DESCRIPTION
        Returns $true when the file was changed, $false otherwise, so the caller can
        revalidate only when there is something to revalidate.

    .PARAMETER Owner
        The shell window.

    .PARAMETER Path
        The INI file to edit.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory = $true)] [System.Windows.Window] $Owner,
        [Parameter(Mandatory = $true)] [string] $Path
    )

    $dialog = Import-UiXaml 'Views/ApplianceEditorDialog.xaml'
    $dialog.Owner = $Owner
    foreach ($dictionary in $Owner.Resources.MergedDictionaries) {
        $dialog.Resources.MergedDictionaries.Add($dictionary)
    }

    $dialog.Title = Get-UiString 'Editor.Title' -Format ([System.IO.Path]::GetFileName($Path))
    (Get-UiControl -Root $dialog -Name 'DialogTitle').Text = Get-UiString 'Editor.Title' -Format ([System.IO.Path]::GetFileName($Path))
    (Get-UiControl -Root $dialog -Name 'FilePath').Text = $Path
    (Get-UiControl -Root $dialog -Name 'WriteNotice').Text = Get-UiString 'Editor.WriteNotice'
    (Get-UiControl -Root $dialog -Name 'ValueLabel').Text = Get-UiString 'Editor.Value'
    (Get-UiControl -Root $dialog -Name 'AddLabel').Text = Get-UiString 'Editor.Add'
    (Get-UiControl -Root $dialog -Name 'AddButton').Content = Get-UiString 'Editor.AddButton'
    (Get-UiControl -Root $dialog -Name 'RemoveButton').Content = Get-UiString 'Editor.Remove'
    (Get-UiControl -Root $dialog -Name 'SaveButton').Content = Get-UiString 'Editor.Save'
    (Get-UiControl -Root $dialog -Name 'CancelButton').Content = Get-UiString 'Common.Cancel'
    (Get-UiControl -Root $dialog -Name 'SelectHint').Text = Get-UiString 'Editor.SelectHint'
    (Get-UiControl -Root $dialog -Name 'ColSection').Header = Get-UiString 'Editor.ColSection'
    (Get-UiControl -Root $dialog -Name 'ColName').Header = Get-UiString 'Editor.ColName'
    (Get-UiControl -Root $dialog -Name 'ColValue').Header = Get-UiString 'Editor.ColValue'
    (Get-UiControl -Root $dialog -Name 'ColState').Header = Get-UiString 'Editor.ColState'

    $grid = Get-UiControl -Root $dialog -Name 'SettingGrid'
    $valueBox = Get-UiControl -Root $dialog -Name 'ValueBox'
    $detailTitle = Get-UiControl -Root $dialog -Name 'DetailTitle'
    $detailSection = Get-UiControl -Root $dialog -Name 'DetailSection'
    $detailReadBy = Get-UiControl -Root $dialog -Name 'DetailReadBy'
    $selectHint = Get-UiControl -Root $dialog -Name 'SelectHint'
    $valueLabel = Get-UiControl -Root $dialog -Name 'ValueLabel'
    $addSectionBox = Get-UiControl -Root $dialog -Name 'AddSectionBox'
    $addKeyBox = Get-UiControl -Root $dialog -Name 'AddKeyBox'
    $addIndexBox = Get-UiControl -Root $dialog -Name 'AddIndexBox'
    $addButton = Get-UiControl -Root $dialog -Name 'AddButton'
    $removeButton = Get-UiControl -Root $dialog -Name 'RemoveButton'
    $saveButton = Get-UiControl -Root $dialog -Name 'SaveButton'
    $messageText = Get-UiControl -Root $dialog -Name 'MessageText'

    # Secrets are shown as ***REDACTED*** by Get-UagApplianceSetting. Editing a redacted
    # value would write the placeholder into the file, so a secret row is read-only here
    # and says why. Changing a certificate belongs in a text editor, deliberately.
    $rows = [System.Collections.ObjectModel.ObservableCollection[object]]::new()
    $removed = [System.Collections.Generic.List[object]]::new()
    $state = [pscustomobject]@{ Saved = $false }

    $load = {
        $rows.Clear()
        foreach ($row in (Get-UagApplianceSetting -Path $Path | Format-UagSettingRow)) { $rows.Add($row) }
        $grid.ItemsSource = $null
        $grid.ItemsSource = $rows
    }.GetNewClosure()

    $showDetail = {
        $row = $grid.SelectedItem
        if (-not $row) {
            $selectHint.Visibility = 'Visible'
            $detailTitle.Text = ''
            $detailSection.Text = ''
            $detailReadBy.Text = ''
            $valueBox.Visibility = 'Collapsed'
            $valueLabel.Visibility = 'Collapsed'
            return
        }

        $selectHint.Visibility = 'Collapsed'
        $valueBox.Visibility = 'Visible'
        $valueLabel.Visibility = 'Visible'
        $detailTitle.Text = $row.Name
        $detailSection.Text = "[$($row.Section)]"
        $detailReadBy.Text = $row.ReadBy

        if ($row.IsSecret) {
            $valueBox.Text = $row.Value
            $valueBox.IsEnabled = $false
            $detailReadBy.Text = (Get-UiString 'Editor.SecretReadOnly') + "`n`n" + $row.ReadBy
        }
        else {
            $valueBox.IsEnabled = $true
            $valueBox.Text = [string]$row.Value
        }
    }.GetNewClosure()

    # The edit is kept on the row as it is typed, so moving between settings does not
    # lose what was entered and Save can compare against Original.
    $captureValue = {
        $row = $grid.SelectedItem
        if ($row -and -not $row.IsSecret) { $row.Value = $valueBox.Text }
    }.GetNewClosure()

    $refreshKeys = {
        $section = [string]$addSectionBox.SelectedItem
        $addKeyBox.Items.Clear()
        if (-not $section) { return }

        # Only keys not already in the file: offering one that is there would make 'add'
        # silently mean 'overwrite'.
        $present = @($rows | Where-Object { $_.Section -eq $section } | ForEach-Object { $_.Name })
        foreach ($choice in (Get-UagApplianceSettingChoice -Section $section | Sort-Object Name)) {
            if ($choice.Indexed) { $null = $addKeyBox.Items.Add($choice.Name); continue }
            if ($choice.Name -in $present) { continue }
            $null = $addKeyBox.Items.Add($choice.Name)
        }
    }.GetNewClosure()

    $say = {
        param([string] $Text)
        $messageText.Text = $Text
    }.GetNewClosure()

    # ---- sections offered for adding: the ones in the file, plus the ones this
    #      project and the vendor define, so a section can be created that is not
    #      there yet.
    $sectionNames = [System.Collections.Generic.List[string]]::new()
    foreach ($choice in (Get-UagApplianceSettingChoice)) {
        if (-not $sectionNames.Contains($choice.Section)) { $sectionNames.Add($choice.Section) }
    }
    foreach ($name in ($sectionNames | Sort-Object)) { $null = $addSectionBox.Items.Add($name) }

    & $load
    & $showDetail

    $grid.Add_SelectionChanged({ & $showDetail }.GetNewClosure())
    $valueBox.Add_LostFocus({ & $captureValue }.GetNewClosure())
    $valueBox.Add_TextChanged({ & $captureValue }.GetNewClosure())
    $addSectionBox.Add_SelectionChanged({ & $refreshKeys }.GetNewClosure())

    $addButton.Add_Click({
            $section = [string]$addSectionBox.SelectedItem
            $key = [string]$addKeyBox.Text
            $index = [string]$addIndexBox.Text

            if (-not $section) { & $say (Get-UiString 'Editor.PickSection'); return }
            if (-not $key) { & $say (Get-UiString 'Editor.PickKey'); return }

            if ($index) {
                if ($index -notmatch '^\d+$') { & $say (Get-UiString 'Editor.IndexNumeric'); return }
                $key = "$key$index"
            }

            if (@($rows | Where-Object { $_.Section -eq $section -and $_.Name -eq $key })) {
                & $say (Get-UiString 'Editor.AlreadyThere' -Format $key, $section)
                return
            }

            $rows.Add([pscustomobject]@{
                    Section   = $section
                    Name      = $key
                    Value     = ''
                    # Against the exported vocabulary, with a trailing index stripped,
                    # because 'bridge0' is the key 'bridge' at index 0.
                    StateText = $(if (@(Get-UagApplianceSettingChoice -Section $section | Where-Object { $_.Name -eq ($key -replace '\d+$', '') })) { Get-UiString 'Editor.Known' } else { Get-UiString 'Editor.Unknown' })
                    State     = 'Pass'
                    Kind      = ''
                    ReadBy    = ''
                    IsSecret  = $false
                    # No Original: a row that was not in the file is always a change.
                    Original  = $null
                })
            $grid.Items.Refresh()
            $grid.SelectedItem = $rows[$rows.Count - 1]
            $valueBox.Focus()
            & $say (Get-UiString 'Editor.AddedPending' -Format $key)
        }.GetNewClosure())

    $removeButton.Add_Click({
            $row = $grid.SelectedItem
            if (-not $row) { & $say (Get-UiString 'Common.NothingSelected'); return }

            $removed.Add($row)
            $null = $rows.Remove($row)
            $grid.Items.Refresh()
            & $showDetail
            & $say (Get-UiString 'Editor.RemovedPending' -Format $row.Name)
        }.GetNewClosure())

    $saveButton.Add_Click({
            & $captureValue

            $changes = [System.Collections.Generic.List[object]]::new()
            foreach ($row in $rows) {
                if ($row.IsSecret) { continue }                       # shown redacted, never written back
                if ($null -ne $row.Original -and [string]$row.Original -eq [string]$row.Value) { continue }
                $changes.Add(@{ Section = $row.Section; Name = $row.Name; Value = [string]$row.Value })
            }
            # A removal is an empty value, which Set-UagSetting writes as 'key=' - the
            # form the vendor parser reads as unset.
            foreach ($row in $removed) {
                $changes.Add(@{ Section = $row.Section; Name = $row.Name; Value = '' })
            }

            if ($changes.Count -eq 0) {
                & $say (Get-UiString 'Editor.NoChanges')
                return
            }

            try {
                $result = Set-UagApplianceSetting -Path $Path -Change $changes.ToArray() -Confirm:$false
                $state.Saved = ($result.Changed -gt 0)
                $dialog.DialogResult = $true
                $dialog.Close()
            }
            catch {
                & $say (Get-UiString 'Common.Failed' -Format $_.Exception.Message)
            }
        }.GetNewClosure())

    $null = $dialog.ShowDialog()
    return $state.Saved
}
