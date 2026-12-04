<#
    Image library view: wiring.

    This screen establishes the background-work pattern the rest of the GUI follows.
    Two operations read whole files and must never run on the UI thread:

      Register-UagImage   hashes the image once. A UAG image is several gigabytes.
      Get-UagImage -Verify  re-hashes every catalogued file.

    Both go through Start-UiWork, whose completion callbacks already run on the UI
    thread, so nothing here touches a control from a worker.

    Remove-UagImage is the only mutating call on this screen, it affects the catalogue
    and never the image file, and it asks first.
#>

Set-StrictMode -Version 3.0

function Format-UagImageRow {
    <#
    .SYNOPSIS
        Turns a Uag.Image into the row shape the grid binds to.

    .DESCRIPTION
        The grid needs flat strings, and two of the columns carry a judgement rather than
        a value:

          DigestText   whether the digest proves anything about the file's origin
          PresentText  whether the file is still there and still the same size

        'State' is set alongside each, because StateCellText colours by that property -
        so the colour and the word always agree.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true, ValueFromPipeline = $true)] $Image
    )

    process {
        # Presence and integrity first: a missing or changed file outranks everything
        # else the row could say.
        $presentText, $presentState =
        if (-not $Image.Present) { (Get-UiString 'ImageLibrary.Missing'), 'Fail' }
        elseif ($Image.SizeChanged) { (Get-UiString 'ImageLibrary.Changed'), 'Fail' }
        elseif ($Image.PSObject.Properties.Name -contains 'Intact' -and -not $Image.Intact) {
            (Get-UiString 'ImageLibrary.Changed'), 'Fail'
        }
        else { (Get-UiString 'ImageLibrary.Present'), 'Pass' }

        # A vendor-published digest proves provenance. One we computed ourselves only
        # proves the file has not changed since we looked, which is worth much less and
        # must not be shown as if it were the same thing.
        $digestText, $digestState =
        if ($Image.VendorVerified) { (Get-UiString 'ImageLibrary.Vendor'), 'Pass' }
        else { (Get-UiString 'ImageLibrary.Local'), 'Warn' }

        [pscustomobject]@{
            Name         = $Image.Name
            Release      = if ($Image.Release) { $Image.Release } else { Get-UiString 'Common.Unknown' }
            Format       = $Image.Format
            SizeText     = '{0:n2} GB' -f $Image.SizeGb
            PlatformText = (@($Image.Platform) -join ', ')
            DigestText   = $digestText
            PresentText  = $presentText
            # The grid colours on State; presence is the more urgent of the two, so it wins.
            State        = if ($presentState -eq 'Fail') { 'Fail' } else { $digestState }
            Path         = $Image.Path
            Sha256       = $Image.Sha256
            Source       = $Image
        }
    }
}

function Show-UagAddImageDialog {
    <#
    .SYNOPSIS
        Collects the fields for Register-UagImage and runs it in the background.

    .DESCRIPTION
        Returns the catalogued name on success, or $null when cancelled. Hashing happens
        inside the dialog so the progress is visible where the user is looking, and the
        Add button is disabled for the duration so the work cannot be started twice.

    .PARAMETER Owner
        The shell window.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)] [System.Windows.Window] $Owner
    )

    $dialog = Import-UiXaml 'Views/AddImageDialog.xaml'
    $dialog.Owner = $Owner
    # Inherit the shell's palette and styles rather than loading a second copy.
    foreach ($dictionary in $Owner.Resources.MergedDictionaries) {
        $dialog.Resources.MergedDictionaries.Add($dictionary)
    }

    $dialog.Title = Get-UiString 'ImageLibrary.AddTitle'
    (Get-UiControl -Root $dialog -Name 'DialogTitle').Text = Get-UiString 'ImageLibrary.AddTitle'
    (Get-UiControl -Root $dialog -Name 'PathLabel').Text = Get-UiString 'ImageLibrary.AddPath'
    (Get-UiControl -Root $dialog -Name 'UriLabel').Text = Get-UiString 'ImageLibrary.AddUri'
    (Get-UiControl -Root $dialog -Name 'UriHint').Text = Get-UiString 'ImageLibrary.AddUriHint'
    (Get-UiControl -Root $dialog -Name 'SourceButton').Content = Get-UiString 'ImageLibrary.WhereToGet'
    (Get-UiControl -Root $dialog -Name 'NameLabel').Text = Get-UiString 'ImageLibrary.AddName'
    (Get-UiControl -Root $dialog -Name 'NameHint').Text = Get-UiString 'ImageLibrary.AddNameHint'
    (Get-UiControl -Root $dialog -Name 'ReleaseLabel').Text = Get-UiString 'ImageLibrary.AddRelease'
    (Get-UiControl -Root $dialog -Name 'ReleaseHint').Text = Get-UiString 'ImageLibrary.AddReleaseHint'
    (Get-UiControl -Root $dialog -Name 'DigestLabel').Text = Get-UiString 'ImageLibrary.AddDigest'
    (Get-UiControl -Root $dialog -Name 'DigestHint').Text = Get-UiString 'ImageLibrary.AddDigestHint'
    (Get-UiControl -Root $dialog -Name 'BrowseButton').Content = Get-UiString 'Common.Browse'
    (Get-UiControl -Root $dialog -Name 'CancelButton').Content = Get-UiString 'Common.Cancel'
    (Get-UiControl -Root $dialog -Name 'AddButton').Content = Get-UiString 'ImageLibrary.Register'

    $pathBox = Get-UiControl -Root $dialog -Name 'PathBox'
    $uriBox = Get-UiControl -Root $dialog -Name 'UriBox'
    $pathLabel = Get-UiControl -Root $dialog -Name 'PathLabel'
    $sourceButton = Get-UiControl -Root $dialog -Name 'SourceButton'
    $nameBox = Get-UiControl -Root $dialog -Name 'NameBox'
    $releaseBox = Get-UiControl -Root $dialog -Name 'ReleaseBox'
    $digestBox = Get-UiControl -Root $dialog -Name 'DigestBox'
    $addButton = Get-UiControl -Root $dialog -Name 'AddButton'
    $cancelButton = Get-UiControl -Root $dialog -Name 'CancelButton'
    $browseButton = Get-UiControl -Root $dialog -Name 'BrowseButton'
    $messageBorder = Get-UiControl -Root $dialog -Name 'MessageBorder'
    $messageText = Get-UiControl -Root $dialog -Name 'MessageText'
    $busyBar = Get-UiControl -Root $dialog -Name 'BusyBar'
    $downloadPanel = Get-UiControl -Root $dialog -Name 'DownloadPanel'
    $downloadBar = Get-UiControl -Root $dialog -Name 'DownloadBar'
    $downloadDetail = Get-UiControl -Root $dialog -Name 'DownloadDetail'
    $downloadPercent = Get-UiControl -Root $dialog -Name 'DownloadPercent'

    $result = [pscustomobject]@{ Name = $null }

    $say = {
        param([string] $Text)
        $messageText.Text = $Text
        $messageBorder.Visibility = if ($Text) { 'Visible' } else { 'Collapsed' }
    }.GetNewClosure()

    # The path field is a source when the URL box is empty and a destination when it is
    # not, so the label follows what the user has actually typed rather than making them
    # remember which mode they are in.
    $uriBox.Add_TextChanged({
            $downloading = [bool]$uriBox.Text.Trim()
            $pathLabel.Text = Get-UiString $(if ($downloading) { 'ImageLibrary.AddPathDownload' } else { 'ImageLibrary.AddPath' })
        }.GetNewClosure())

    $sourceButton.Add_Click({
            # Opens the portal page for whatever release is typed; downloads nothing.
            $source = Get-UagImageSource -Release $releaseBox.Text.Trim()
            Start-Process $source.Url
            & $say (Get-UiString 'ImageLibrary.SourceOpened' -Format $source.Url)
        }.GetNewClosure())

    $browseButton.Add_Click({
            # Downloading needs a folder to put the file in; cataloguing needs the file.
            if ($uriBox.Text.Trim()) {
                $folderType = 'Microsoft.Win32.OpenFolderDialog' -as [type]
                if ($folderType) {
                    $picker = $folderType::new()
                    $picker.Title = Get-UiString 'ImageLibrary.AddPathDownload'
                    if ($picker.ShowDialog($dialog)) { $pathBox.Text = $picker.FolderName }
                    return
                }
            }

            $picker = [Microsoft.Win32.OpenFileDialog]::new()
            $picker.Title = Get-UiString 'ImageLibrary.AddPath'
            $picker.Filter = 'UAG images (*.qcow2;*.ova;*.vhdx;*.vmdk)|*.qcow2;*.ova;*.vhdx;*.vmdk|All files (*.*)|*.*'
            if ($picker.ShowDialog($dialog)) {
                $pathBox.Text = $picker.FileName
                if (-not $nameBox.Text) {
                    $nameBox.Text = [System.IO.Path]::GetFileNameWithoutExtension($picker.FileName)
                }
            }
        }.GetNewClosure())

    $addButton.Add_Click({
            $path = $pathBox.Text.Trim()
            $digest = $digestBox.Text.Trim()
            $uri = $uriBox.Text.Trim()

            if (-not $path) { & $say (Get-UiString 'ImageLibrary.AddPath'); return }

            if ($uri) {
                # Only the obvious mistakes are caught here. Save-UagImage does the real
                # checking, and repeating its rules in the dialog would mean two places
                # to keep in step.
                if ($uri -notmatch '^(?i)https?://') {
                    & $say 'The download URL must start with http:// or https://. Leave it empty to catalogue a file you already have.'
                    return
                }
                $destinationDirectory = if (Test-Path -LiteralPath $path -PathType Container) { $path } else { Split-Path -Parent $path }
                if ($destinationDirectory -and -not (Test-Path -LiteralPath $destinationDirectory)) {
                    & $say ("'{0}' does not exist. Choose a folder to save into." -f $destinationDirectory)
                    return
                }
            }
            elseif (-not (Test-Path -LiteralPath $path)) {
                & $say ("'{0}' was not found." -f $path); return
            }
            if ($digest -and $digest -notmatch '^(?i)[0-9a-f]{64}$') {
                & $say 'A SHA-256 digest is 64 hexadecimal characters. Leave the field empty to skip it.'
                return
            }

            # Disable rather than rely on the work guard alone: the user should see that
            # the button is unavailable, not just discover that a second click did nothing.
            $addButton.IsEnabled = $false
            $cancelButton.IsEnabled = $false
            $browseButton.IsEnabled = $false
            if ($uri) {
                # A download knows how far along it is, so it gets the determinate bar.
                $downloadBar.Value = 0
                $downloadDetail.Text = ''
                $downloadPercent.Text = ''
                $downloadPanel.Visibility = 'Visible'
            }
            else {
                $busyBar.Visibility = 'Visible'
            }
            & $say (Get-UiString $(if ($uri) { 'ImageLibrary.DownloadBusy' } else { 'ImageLibrary.AddBusy' }))

            $arguments = @{ Path = $path; Uri = $uri }
            if ($nameBox.Text.Trim()) { $arguments['Name'] = $nameBox.Text.Trim() }
            if ($releaseBox.Text.Trim()) { $arguments['Release'] = $releaseBox.Text.Trim() }
            if ($digest) { $arguments['VendorSha256'] = $digest }

            $started = Start-UiWork -Name 'image:register' -Argument $arguments -Work {
                param($Path, $Uri, $Name, $Release, $VendorSha256)
                $parameters = @{ Path = $Path; Force = $true }
                if ($Name) { $parameters['Name'] = $Name }
                if ($Release) { $parameters['Release'] = $Release }
                if ($VendorSha256) { $parameters['VendorSha256'] = $VendorSha256 }
                if ($Uri) { $parameters['Uri'] = $Uri }
                Register-UagImage @parameters -WarningAction SilentlyContinue
            } -OnProgress {
                # Save-UagImage writes these to the Information stream, so nothing has to
                # be filtered out of the result here.
                $item = $args[0]
                if (-not $item -or $item.PSObject.TypeNames -notcontains 'Uag.DownloadProgress') { return }

                $downloadDetail.Text = if ($item.TotalBytes) {
                    Get-UiString 'ImageLibrary.DownloadAt' -Format ($item.BytesRead / 1GB), ($item.TotalBytes / 1GB), ($item.BytesPerSecond / 1MB)
                }
                else {
                    Get-UiString 'ImageLibrary.DownloadAtUnknown' -Format ($item.BytesRead / 1GB), ($item.BytesPerSecond / 1MB)
                }

                if ($null -ne $item.Percent) {
                    $downloadBar.IsIndeterminate = $false
                    $downloadBar.Value = [math]::Min([double]$item.Percent, 100)
                    $downloadPercent.Text = '{0:n0}%' -f $item.Percent
                }
                else {
                    # No Content-Length: the server will not say how big it is, so an
                    # honest bar is one that does not pretend to know.
                    $downloadBar.IsIndeterminate = $true
                    $downloadPercent.Text = ''
                }
            } -OnDone {
                param($Work)
                $busyBar.Visibility = 'Collapsed'
                $downloadPanel.Visibility = 'Collapsed'
                $cancelButton.IsEnabled = $true
                $browseButton.IsEnabled = $true

                if ($Work.Error) {
                    $addButton.IsEnabled = $true
                    & $say (Get-UiString 'Common.Failed' -Format $Work.Error)
                    return
                }

                $registered = @($Work.Output) | Select-Object -Last 1
                $result.Name = if ($registered) { $registered.Name } else { $nameBox.Text.Trim() }
                $dialog.DialogResult = $true
                $dialog.Close()
            }

            if (-not $started) {
                $addButton.IsEnabled = $true
                $cancelButton.IsEnabled = $true
                $browseButton.IsEnabled = $true
                $busyBar.Visibility = 'Collapsed'
                $downloadPanel.Visibility = 'Collapsed'
                & $say (Get-UiString 'Common.AlreadyRunning')
            }
        }.GetNewClosure())

    $null = $dialog.ShowDialog()
    return $result.Name
}

function New-UagImageLibraryView {
    <#
    .SYNOPSIS
        Builds the Image library view.

    .OUTPUTS
        The view contract: @{ Root; Activate }.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()

    $root = Import-UiXaml 'Views/ImageLibraryView.xaml'

    (Get-UiControl -Root $root -Name 'ViewTitle').Text = Get-UiString 'ImageLibrary.Title'
    (Get-UiControl -Root $root -Name 'ViewLead').Text = Get-UiString 'ImageLibrary.Lead'
    (Get-UiControl -Root $root -Name 'LocalWarning').Text = Get-UiString 'ImageLibrary.LocalWarning'
    (Get-UiControl -Root $root -Name 'EmptyTitle').Text = Get-UiString 'ImageLibrary.Empty'
    (Get-UiControl -Root $root -Name 'EmptyMessage').Text = Get-UiString 'ImageLibrary.EmptyHint'
    (Get-UiControl -Root $root -Name 'AddButton').Content = Get-UiString 'ImageLibrary.Register'
    (Get-UiControl -Root $root -Name 'VerifyButton').Content = Get-UiString 'ImageLibrary.Verify'
    (Get-UiControl -Root $root -Name 'ForgetButton').Content = Get-UiString 'ImageLibrary.Forget'
    (Get-UiControl -Root $root -Name 'RefreshButton').Content = Get-UiString 'Common.Refresh'

    foreach ($pair in @(
            @{ Control = 'ColName'; Key = 'ImageLibrary.ColName' },
            @{ Control = 'ColRelease'; Key = 'ImageLibrary.ColRelease' },
            @{ Control = 'ColFormat'; Key = 'ImageLibrary.ColFormat' },
            @{ Control = 'ColSize'; Key = 'ImageLibrary.ColSize' },
            @{ Control = 'ColPlatform'; Key = 'ImageLibrary.ColPlatform' },
            @{ Control = 'ColVerified'; Key = 'ImageLibrary.ColVerified' },
            @{ Control = 'ColPresent'; Key = 'ImageLibrary.ColPresent' },
            @{ Control = 'ColPath'; Key = 'ImageLibrary.ColPath' })) {
        (Get-UiControl -Root $root -Name $pair.Control).Header = Get-UiString $pair.Key
    }

    $imageGrid = Get-UiControl -Root $root -Name 'ImageGrid'
    $emptyPanel = Get-UiControl -Root $root -Name 'EmptyPanel'
    $addButton = Get-UiControl -Root $root -Name 'AddButton'
    $verifyButton = Get-UiControl -Root $root -Name 'VerifyButton'
    $forgetButton = Get-UiControl -Root $root -Name 'ForgetButton'
    $refreshButton = Get-UiControl -Root $root -Name 'RefreshButton'

    $load = {
        param($Context, [string] $SelectName)

        $images = @(Get-UagImage -WarningAction SilentlyContinue | Format-UagImageRow)
        Set-UiItems -Control $imageGrid -Items $images
        Show-UiEmptyState -Panel $emptyPanel -Grid $imageGrid

        if ($SelectName) {
            $imageGrid.SelectedItem = $images | Where-Object { $_.Name -eq $SelectName } | Select-Object -First 1
        }

        if ($Context) {
            & $Context.SetStatus (Get-UiString 'Status.Loaded' -Format $images.Count)
            & $Context.SetRight ''
        }
    }.GetNewClosure()

    $imageGrid.Add_SelectionChanged({
            $forgetButton.IsEnabled = [bool]$imageGrid.SelectedItem
        }.GetNewClosure())

    $refreshButton.Add_Click({ & $load (Get-UiShellContext) $null }.GetNewClosure())

    $addButton.Add_Click({
            $context = Get-UiShellContext
            $name = Show-UagAddImageDialog -Owner $context.Window
            if ($name) {
                & $load $context $name
                & $context.SetStatus (Get-UiString 'ImageLibrary.AddDone' -Format $name)
            }
        }.GetNewClosure())

    $verifyButton.Add_Click({
            $context = Get-UiShellContext

            $started = Start-UiWork -Name 'image:verify' -Work {
                # -Verify re-reads every catalogued file in full, which is the only way
                # to detect silent corruption. It is also why this cannot run inline.
                Get-UagImage -Verify -WarningAction SilentlyContinue
            } -OnDone {
                param($Work)
                # Resolved here rather than captured: $context is a local of the click
                # handler's invocation and is gone by the time this callback fires.
                $ctx = Get-UiShellContext

                $verifyButton.IsEnabled = $true
                & $ctx.SetBusy $false ''

                if ($Work.Error) {
                    & $ctx.SetStatus (Get-UiString 'Common.Failed' -Format $Work.Error)
                    return
                }

                $verified = @($Work.Output)
                $rows = @($verified | Format-UagImageRow)
                Set-UiItems -Control $imageGrid -Items $rows
                Show-UiEmptyState -Panel $emptyPanel -Grid $imageGrid

                $intact = @($verified | Where-Object {
                        $_.Present -and ($_.PSObject.Properties.Name -notcontains 'Intact' -or $_.Intact)
                    }).Count
                $changed = @($verified | Where-Object {
                        $_.Present -and $_.PSObject.Properties.Name -contains 'Intact' -and -not $_.Intact
                    }).Count
                $missing = @($verified | Where-Object { -not $_.Present }).Count

                & $ctx.SetStatus (Get-UiString 'ImageLibrary.VerifyDone' `
                        -Format $verified.Count, $intact, $changed, $missing)
                & $ctx.SetRight (Get-UiString 'Common.Elapsed' -Format $Work.Duration.TotalSeconds)
            }

            if ($started) {
                $verifyButton.IsEnabled = $false
                & $context.SetBusy $true (Get-UiString 'ImageLibrary.VerifyBusy')
            }
            else {
                & $context.SetStatus (Get-UiString 'Common.AlreadyRunning')
            }
        }.GetNewClosure())

    $forgetButton.Add_Click({
            $context = Get-UiShellContext
            $selected = $imageGrid.SelectedItem
            if (-not $selected) { & $context.SetStatus (Get-UiString 'Common.NothingSelected'); return }

            # The catalogue entry goes; the image file does not. The prompt says so,
            # because "forget" and "delete" are easy to confuse when a file is involved.
            $answer = [System.Windows.MessageBox]::Show(
                $context.Window,
                (Get-UiString 'ImageLibrary.ForgetConfirm' -Format $selected.Name),
                (Get-UiString 'ImageLibrary.Forget'),
                [System.Windows.MessageBoxButton]::YesNo,
                [System.Windows.MessageBoxImage]::Question)

            if ($answer -ne [System.Windows.MessageBoxResult]::Yes) { return }

            try {
                Remove-UagImage -Name $selected.Name -Confirm:$false
                & $load $context $null
            }
            catch {
                & $context.SetStatus (Get-UiString 'Common.Failed' -Format $_.Exception.Message)
            }
        }.GetNewClosure())

    return @{
        Root     = $root
        Activate = { param($Context) & $load $Context $null }.GetNewClosure()
    }
}
