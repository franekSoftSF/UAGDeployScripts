<#
    Settings view: wiring.

    A report, almost entirely. The one thing it changes is UAG_VENDOR_BUNDLE, and only
    for this process: a persistent setting belongs in the INI file where it is visible
    and version-controlled, not in a hidden GUI preference an operator cannot diff.

    The tools table is the same information Install-Prerequisites.ps1 prints, shown where
    somebody looks after a deployment has just told them a tool is missing.
#>

Set-StrictMode -Version 3.0

function Get-UagToolRow {
    <#
    .SYNOPSIS
        Reports which external tools are present, and what each is needed for.

    .DESCRIPTION
        Mirrors the required/optional split in docs/dependencies.md. 'present' is green
        and a missing optional tool is amber, never red: not having ovftool is only a
        problem if you deploy to vSphere, and colouring it as a failure would train
        people to ignore the column.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    $tools = @(
        @{ Tool = 'ssh'; Needed = 'Proxmox: every remote command' }
        @{ Tool = 'scp'; Needed = 'Proxmox: image and seed upload' }
        @{ Tool = 'ssh-keyscan'; Needed = 'Proxmox: Register-UagHostKey' }
        @{ Tool = 'ssh-keygen'; Needed = 'Proxmox: host key fingerprints' }
        @{ Tool = 'ovftool'; Needed = 'vSphere: used by the Omnissa script' }
        @{ Tool = 'oc'; Needed = 'OpenShift: used by the Omnissa script' }
    )

    foreach ($entry in $tools) {
        $command = Get-Command -Name $entry.Tool -CommandType Application -ErrorAction SilentlyContinue |
            Select-Object -First 1
        [pscustomobject]@{
            Tool      = $entry.Tool
            StateText = if ($command) { Get-UiString 'Settings.ToolPresent' } else { Get-UiString 'Settings.ToolMissing' }
            State     = if ($command) { 'Pass' } else { 'Warn' }
            Needed    = if ($command) { $command.Source } else { $entry.Needed }
        }
    }

    # The secret vaults, asked of the module rather than probed here, so this screen and
    # Get-UagSecretProvider can never disagree about what is installed.
    foreach ($provider in (Get-UagSecretProvider)) {
        [pscustomobject]@{
            Tool      = "vault: $($provider.Name)"
            StateText = if ($provider.Available) { Get-UiString 'Settings.ToolPresent' } else { Get-UiString 'Settings.ToolMissing' }
            # Amber, never red: a vault is needed only when an INI declares a
            # [Secrets] reference, and most do not.
            State     = if ($provider.Available) { 'Pass' } else { 'Warn' }
            Needed    = if ($provider.Available) { $provider.Detail } else { "[Secrets] references: $($provider.Detail)" }
        }
    }

    # The Hyper-V module and Windows PowerShell 5.1, which are a module and a path rather
    # than something on PATH.
    if ($IsWindows) {
        $hyperV = Get-Module -ListAvailable -Name Hyper-V | Select-Object -First 1
        [pscustomobject]@{
            Tool      = 'Hyper-V module'
            StateText = if ($hyperV) { Get-UiString 'Settings.ToolPresent' } else { Get-UiString 'Settings.ToolMissing' }
            State     = if ($hyperV) { 'Pass' } else { 'Warn' }
            Needed    = if ($hyperV) { "version $($hyperV.Version)" } else { 'Hyper-V: VM creation and VLAN tagging' }
        }

        $windowsPowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $present = Test-Path -LiteralPath $windowsPowerShell
        [pscustomobject]@{
            Tool      = 'PowerShell 5.1'
            StateText = if ($present) { Get-UiString 'Settings.ToolPresent' } else { Get-UiString 'Settings.ToolMissing' }
            State     = if ($present) { 'Pass' } else { 'Warn' }
            # The one documented exception to this project being PowerShell 7 only.
            Needed    = 'Hyper-V: the key-value pair helper needs full WMI'
        }
    }
}

function New-UagSettingsView {
    <#
    .SYNOPSIS
        Builds the Settings view.

    .OUTPUTS
        The view contract: @{ Root; Activate }.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()

    $root = Import-UiXaml 'Views/SettingsView.xaml'

    (Get-UiControl -Root $root -Name 'ViewTitle').Text = Get-UiString 'Settings.Title'
    (Get-UiControl -Root $root -Name 'ViewLead').Text = Get-UiString 'Settings.Lead'
    (Get-UiControl -Root $root -Name 'SessionTitle').Text = Get-UiString 'Settings.SessionTitle'
    (Get-UiControl -Root $root -Name 'PowerShellLabel').Text = Get-UiString 'Settings.PowerShell'
    (Get-UiControl -Root $root -Name 'ModuleLabel').Text = Get-UiString 'Settings.Module'
    (Get-UiControl -Root $root -Name 'ThemeLabel').Text = Get-UiString 'Settings.Theme'
    (Get-UiControl -Root $root -Name 'PathsTitle').Text = Get-UiString 'Settings.PathsTitle'
    (Get-UiControl -Root $root -Name 'DataRootLabel').Text = Get-UiString 'Settings.DataRoot'
    (Get-UiControl -Root $root -Name 'DataRootHint').Text = Get-UiString 'Settings.DataRootHint'
    (Get-UiControl -Root $root -Name 'LogFileLabel').Text = Get-UiString 'Settings.LogFile'
    (Get-UiControl -Root $root -Name 'LogFileHint').Text = Get-UiString 'Settings.LogFileHint'
    (Get-UiControl -Root $root -Name 'CatalogueLabel').Text = Get-UiString 'Settings.ImageCatalogue'
    (Get-UiControl -Root $root -Name 'BundleTitle').Text = Get-UiString 'Settings.BundleTitle'
    (Get-UiControl -Root $root -Name 'BundleHint').Text = Get-UiString 'Settings.BundleHint'
    (Get-UiControl -Root $root -Name 'ToolsTitle').Text = Get-UiString 'Settings.ToolsTitle'
    (Get-UiControl -Root $root -Name 'RefreshButton').Content = Get-UiString 'Common.Refresh'
    (Get-UiControl -Root $root -Name 'BrowseBundleButton').Content = Get-UiString 'Settings.BundleBrowse'
    (Get-UiControl -Root $root -Name 'OpenDataRootButton').Content = Get-UiString 'Settings.OpenFolder'
    (Get-UiControl -Root $root -Name 'OpenLogButton').Content = Get-UiString 'Settings.OpenLog'
    (Get-UiControl -Root $root -Name 'ColTool').Header = Get-UiString 'Settings.ColTool'
    (Get-UiControl -Root $root -Name 'ColToolState').Header = Get-UiString 'Settings.ColToolState'
    (Get-UiControl -Root $root -Name 'ColToolNeeded').Header = Get-UiString 'Settings.ColToolNeeded'

    $powerShellValue = Get-UiControl -Root $root -Name 'PowerShellValue'
    $moduleValue = Get-UiControl -Root $root -Name 'ModuleValue'
    $themeValue = Get-UiControl -Root $root -Name 'ThemeValue'
    $dataRootValue = Get-UiControl -Root $root -Name 'DataRootValue'
    $logFileValue = Get-UiControl -Root $root -Name 'LogFileValue'
    $catalogueValue = Get-UiControl -Root $root -Name 'CatalogueValue'
    $bundleValue = Get-UiControl -Root $root -Name 'BundleValue'
    $toolGrid = Get-UiControl -Root $root -Name 'ToolGrid'
    $refreshButton = Get-UiControl -Root $root -Name 'RefreshButton'
    $browseBundleButton = Get-UiControl -Root $root -Name 'BrowseBundleButton'
    $openDataRootButton = Get-UiControl -Root $root -Name 'OpenDataRootButton'
    $openLogButton = Get-UiControl -Root $root -Name 'OpenLogButton'

    # Resolved once; these do not change while the window is open.
    $logPath = Get-UagLogPath
    $dataRoot = Split-Path -Parent (Split-Path -Parent $logPath)

    $showBundle = {
        # Reported as a state so the colour matches the rest of the GUI: configured and
        # found is a pass, configured but wrong is a failure, absent is only a warning
        # because a Proxmox deployment works without it.
        $configured = $env:UAG_VENDOR_BUNDLE

        if (-not $configured) {
            $bundleValue.Text = Get-UiString 'Settings.BundleNotSet'
            $bundleValue.DataContext = [pscustomobject]@{ State = 'Warn' }
            return
        }

        $candidates = @($configured, (Join-Path $configured 'uagdeploy'))
        $found = $candidates | Where-Object { Test-Path -LiteralPath (Join-Path $_ 'uagdeploy.psm1') } | Select-Object -First 1

        if ($found) {
            $bundleValue.Text = Get-UiString 'Settings.BundleFound' -Format $found
            $bundleValue.DataContext = [pscustomobject]@{ State = 'Pass' }
        }
        else {
            $bundleValue.Text = Get-UiString 'Settings.BundleMissing' -Format $configured
            $bundleValue.DataContext = [pscustomobject]@{ State = 'Fail' }
        }
    }.GetNewClosure()

    $load = {
        param($Context)

        $powerShellValue.Text = "$($PSVersionTable.PSVersion) ($($PSVersionTable.PSEdition))"

        $module = Get-Module -Name UagOrchestrator | Select-Object -First 1
        $moduleValue.Text = if ($module) { "$($module.Version)  $($module.Path)" } else { Get-UiString 'Common.Unknown' }

        $themeValue.Text = Get-UiTheme
        $dataRootValue.Text = $dataRoot
        $logFileValue.Text = $logPath
        $catalogueValue.Text = Join-Path $dataRoot 'images.json'

        & $showBundle
        Set-UiItems -Control $toolGrid -Items @(Get-UagToolRow)

        if ($Context) {
            & $Context.SetStatus (Get-UiString 'Status.Ready')
            & $Context.SetRight (Get-UiString 'Status.NoChanges')
        }
    }.GetNewClosure()

    $refreshButton.Add_Click({ & $load (Get-UiShellContext) }.GetNewClosure())

    $openDataRootButton.Add_Click({
            if (Test-Path -LiteralPath $dataRoot) { Start-Process -FilePath explorer.exe -ArgumentList $dataRoot }
        }.GetNewClosure())

    $openLogButton.Add_Click({
            # Opened with the shell's default handler for .log rather than a hard-coded
            # editor. The log is redacted, so there is nothing sensitive in it.
            if (Test-Path -LiteralPath $logPath) { Start-Process -FilePath $logPath }
        }.GetNewClosure())

    $browseBundleButton.Add_Click({
            $context = Get-UiShellContext
            $folder = $null

            $dialogType = 'Microsoft.Win32.OpenFolderDialog' -as [type]
            if ($dialogType) {
                $picker = $dialogType::new()
                $picker.Title = Get-UiString 'Settings.BundleBrowse'
                if ($picker.ShowDialog($context.Window)) { $folder = $picker.FolderName }
            }
            else {
                $picker = [Microsoft.Win32.OpenFileDialog]::new()
                $picker.Title = Get-UiString 'Settings.BundleBrowse'
                $picker.Filter = 'uagdeploy.psm1|uagdeploy.psm1|All files (*.*)|*.*'
                if ($picker.ShowDialog($context.Window)) { $folder = Split-Path -Parent $picker.FileName }
            }

            if (-not $folder) { return }

            # This session only. A persistent setting goes in the INI file, where it can
            # be reviewed and committed; a hidden GUI preference cannot.
            $env:UAG_VENDOR_BUNDLE = $folder
            & $showBundle
            & $context.SetStatus "UAG_VENDOR_BUNDLE set for this session: $folder"
        }.GetNewClosure())

    return @{
        Root     = $root
        Activate = $load
    }
}
