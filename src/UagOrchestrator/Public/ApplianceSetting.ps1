<#
    What an appliance definition contains, described well enough to edit it.

    This is the model behind the editor, and it lives in the module rather than in the
    interface because it is knowledge about the INI format, not about a window. The
    command line gets it too: Get-UagApplianceSetting is a readable inventory of a file,
    with the provenance of every value.

    The three kinds of setting, which is the whole point of the model:

      General   the Omnissa cloud-init contract. This project knows these keys, in
                order, and knows which ones it can actually deliver over a cloud-init
                seed - which is not all of them.
      Ours      [Proxmox], [HyperV], [Import], [Orchestrator], [Secrets]. Read by this
                project and nothing else.
      Vendor    [Horizon], [WebReverseProxy1], [SSLCert] and the rest. Passed to the
                Omnissa module untouched; this project never interprets them.

    Everything is editable. Marking the vendor sections read-only was the obvious thing
    and the wrong one: a typo in [Horizon] is exactly what somebody opens an editor to
    fix, and refusing to let them would send them back to Notepad - which is where the
    structure gets broken.
#>

function Get-UagApplianceSetting {
    <#
    .SYNOPSIS
        Lists every setting in an appliance definition, with what is known about each.

    .DESCRIPTION
        One row per setting: where it lives, what it holds, whether this project
        recognises it, and who reads it. Values of secret-bearing keys are redacted
        unless -IncludeSecrets, the same rule Get-UagEffectiveConfiguration follows - and
        a vault reference is not a secret, so it is shown.

        Sections are returned in file order, so an editor built on this shows a file the
        way its author wrote it.

    .PARAMETER Path
        The INI file.

    .PARAMETER Configuration
        An already-parsed configuration, instead of -Path.

    .PARAMETER IncludeSecrets
        Show secret values in clear text. Off by default.

    .EXAMPLE
        Get-UagApplianceSetting -Path .\uag.ini | Format-Table Section, Name, Value, Kind, Known

    .EXAMPLE
        Get-UagApplianceSetting -Path .\uag.ini | Where-Object { -not $_.Known }

    .LINK
        Set-UagApplianceSetting
    .LINK
        Get-UagApplianceSettingChoice
    #>
    [CmdletBinding(DefaultParameterSetName = 'Path')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true, Position = 0, ParameterSetName = 'Path')] [string] $Path,
        [Parameter(Mandatory = $true, ParameterSetName = 'Configuration')] [PSTypeName('Uag.Configuration')] $Configuration,
        [switch] $IncludeSecrets
    )

    $config = if ($PSCmdlet.ParameterSetName -eq 'Path') { Import-UagIni -Path $Path } else { $Configuration }

    foreach ($sectionName in $config.Sections.Keys) {
        $kind = Get-UagSectionKind -Section $sectionName
        foreach ($key in $config.Sections[$sectionName].Values.Keys) {
            $value = [string]$config.Sections[$sectionName].Values[$key]
            $secret = Test-UagSecretValue -Name $key -Value $value

            [pscustomobject]@{
                PSTypeName = 'Uag.ApplianceSetting'
                Section    = $sectionName
                Name       = $key
                Value      = $(if ($secret -and -not $IncludeSecrets) { '***REDACTED***' } else { $value })
                Kind       = $kind
                Known      = Test-UagKnownSetting -Section $sectionName -Name $key
                IsSecret   = $secret
                ReadBy     = Get-UagSettingReader -Kind $kind
            }
        }
    }
}

function Get-UagSectionKind {
    <#
    .SYNOPSIS
        'General', 'Ours', 'Vendor' or 'Unknown' for a section name. Not exported.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory = $true)] [string] $Section)

    if ($Section -eq 'General') { return 'General' }
    if ($Section -in @('Import', 'Orchestrator', 'Secrets')) { return 'Ours' }

    # A provider's own section, which this project reads and the vendor does not.
    foreach ($provider in (Get-UagProvider)) {
        if ($provider.SectionName -eq $Section) { return 'Ours' }
    }

    if (Get-UagVendorSectionName -Section $Section) { return 'Vendor' }
    return 'Unknown'
}

function Get-UagSettingReader {
    <#
    .SYNOPSIS
        Plain English for who consumes a section. Not exported.

    .DESCRIPTION
        Worth saying in an editor, because it changes what a mistake costs. A wrong key
        in a section this project reads is caught by validation; a wrong key in a vendor
        section is ignored silently by the Omnissa module and shows up as an edge service
        that is simply not configured.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory = $true)] [string] $Kind)

    switch ($Kind) {
        'General' { 'The appliance, through the cloud-init payload or the vendor script.' }
        'Ours' { 'This project. Validated before anything is created.' }
        'Vendor' { 'The Omnissa module, when it builds settingsJSON. Not interpreted here.' }
        default { 'Nothing recognises this section. It is carried through the file untouched.' }
    }
}

function Test-UagKnownSetting {
    <#
    .SYNOPSIS
        Does this project or the vendor vocabulary recognise this key? Not exported.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory = $true)] [string] $Section,
        [Parameter(Mandatory = $true)] [string] $Name
    )

    # This project's own vocabulary first: [Nutanix] and [OpenShift] are both ours and
    # the vendor's, and the keys we read for them are the ones that matter here.
    if ($script:UagSettingSchema.Contains($Section)) {
        $candidate = $Name -replace '\d+$', '<n>'
        foreach ($known in $script:UagSettingSchema[$Section]) {
            if ($known -eq $Name -or $known -eq $candidate) { return $true }
        }
    }

    if (Get-UagVendorSectionName -Section $Section) {
        return (Test-UagVendorKey -Section $Section -Key $Name)
    }
    return $false
}

function Get-UagApplianceSettingChoice {
    <#
    .SYNOPSIS
        The settings that may be added to a section, for an editor to offer.

    .DESCRIPTION
        An editor that only lets you change what is already in the file is half an
        editor, and one that lets you type any key name is a text editor with extra
        steps. This is the middle: the keys each section actually defines, so adding one
        is a choice from a list rather than a spelling test.

        Two vocabularies, both derived rather than written from memory:
        Private/SettingSchema.ps1 for the sections this project reads, and
        Private/VendorSchema.ps1 for the ones the Omnissa module reads. Each names where
        it came from and how to regenerate it.

        Neither is a whitelist. A key absent from both is reported by validation, never
        refused.

        Required reflects what a provider's descriptor declares, which is not the same as
        'the deployment will fail without it'. The delegated providers declare their
        required keys; the native ones check requirements when they build the plan, so
        they declare none and nothing here is marked required for them. Saying so is
        better than inventing a list.

    .PARAMETER Section
        The section to list. All of them when omitted.

    .EXAMPLE
        Get-UagApplianceSettingChoice -Section Proxmox | Format-Table Name, Required, Indexed

    .LINK
        Get-UagApplianceSetting
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Position = 0)] [string] $Section)

    # Required keys come from the provider descriptors, which is where 'required' is
    # actually decided; the vocabularies only say a key exists.
    $required = @{}
    $perNic = @{}
    foreach ($provider in (Get-UagProvider)) {
        foreach ($key in $provider.RequiredKey) { $required["$($provider.SectionName)/$key"] = $true }
        foreach ($key in $provider.PerNicKey) { $perNic["$($provider.SectionName)/$key"] = $true }
    }

    $note = @{
        General      = 'Read by the appliance, through the cloud-init payload or the vendor script.'
        Secrets      = 'A reference such as keepass:Group/Entry, never a password.'
        Orchestrator = 'Controls this project, not the appliance.'
        Import       = 'Image staging.'
    }

    foreach ($sectionName in $script:UagSettingSchema.Keys) {
        if ($Section -and $sectionName -ne $Section) { continue }
        foreach ($key in $script:UagSettingSchema[$sectionName]) {
            $plain = $key -replace '<n>$', ''
            [pscustomobject]@{
                PSTypeName = 'Uag.ApplianceSettingChoice'
                Section    = $sectionName
                Name       = $plain
                Required   = [bool]$required["$sectionName/$plain"]
                Indexed    = ($key.EndsWith('<n>') -or [bool]$perNic["$sectionName/$plain"])
                Kind       = Get-UagSectionKind -Section $sectionName
                Note       = $(if ($note.ContainsKey($sectionName)) { $note[$sectionName] } else { "Read by this project's $sectionName provider." })
            }
        }
    }

    foreach ($sectionName in $script:UagVendorSchema.Keys) {
        if ($Section) {
            if ((Get-UagVendorSectionName -Section $Section) -ne $sectionName) { continue }
        }
        if ($script:UagSettingSchema.Contains($sectionName)) { continue }   # ours already listed it
        foreach ($key in $script:UagVendorSchema[$sectionName]) {
            [pscustomobject]@{
                PSTypeName = 'Uag.ApplianceSettingChoice'
                Section    = $sectionName
                Name       = ($key -replace '<n>$', '')
                Required   = $false
                Indexed    = $key.EndsWith('<n>')
                Kind       = 'Vendor'
                Note       = 'Read by the Omnissa module. A key it does not recognise is ignored without an error.'
            }
        }
    }
}

function Get-UagChangeField {
    <#
    .SYNOPSIS
        One field of a change, whether it arrived as a hashtable or an object. Not
        exported.

    .DESCRIPTION
        A hashtable and a PSCustomObject expose their contents differently, and under
        Set-StrictMode a missing one throws rather than returning $null. The caller wants
        to say 'this change is missing its Section', which it cannot do if reading the
        field is what fails.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)] [AllowNull()] $Item,
        [Parameter(Mandatory = $true)] [string] $Name
    )

    if ($null -eq $Item) { return $null }
    if ($Item -is [System.Collections.IDictionary]) {
        if ($Item.Contains($Name)) { return $Item[$Name] }
        return $null
    }
    $property = $Item.PSObject.Properties[$Name]
    if ($property) { return $property.Value }
    return $null
}

function Set-UagApplianceSetting {
    <#
    .SYNOPSIS
        Applies a set of changes to an appliance definition and writes it back.

    .DESCRIPTION
        Written through Export-UagIni, which is lossless: comments, ordering, blank lines
        and every section this call does not touch survive exactly as they were. That is
        the property that makes editing a file somebody else wrote acceptable at all.

        A backup of the original is written beside it first, unless -NoBackup.

    .PARAMETER Path
        The INI file to change.

    .PARAMETER Change
        One or more changes: a hashtable or object with Section, Name and Value. A $null
        or empty Value removes the key.

    .PARAMETER NoBackup
        Do not write a .bak copy first.

    .EXAMPLE
        Set-UagApplianceSetting -Path .\uag.ini -Change @{ Section = 'General'; Name = 'ip0'; Value = '192.0.2.40' }

    .LINK
        Get-UagApplianceSetting
    #>
    [CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true, Position = 0)] [string] $Path,
        [Parameter(Mandatory = $true, Position = 1)] [object[]] $Change,
        [switch] $NoBackup
    )

    if (-not (Test-Path -LiteralPath $Path)) { throw "'$Path' does not exist." }
    $resolved = (Resolve-Path -LiteralPath $Path).Path
    $config = Import-UagIni -Path $resolved

    $applied = [System.Collections.Generic.List[object]]::new()
    foreach ($item in $Change) {
        # Read through PSObject.Properties: under Set-StrictMode, $item.Section on a
        # hashtable that has no Section throws before the check below can report it,
        # which turned a clear message into 'Cannot find property Section'.
        $section = [string](Get-UagChangeField -Item $item -Name 'Section')
        $name = [string](Get-UagChangeField -Item $item -Name 'Name')
        $value = [string](Get-UagChangeField -Item $item -Name 'Value')

        if (-not $section -or -not $name) {
            throw 'Each change needs a Section and a Name.'
        }

        $before = Get-UagSetting -Configuration $config -Section $section -Name $name
        if ([string]$before -eq $value) { continue }

        Set-UagSetting -Configuration $config -Section $section -Name $name -Value $value
        $applied.Add([pscustomobject]@{ Section = $section; Name = $name })
    }

    if ($applied.Count -eq 0) {
        Write-Verbose 'Nothing changed.'
        return [pscustomobject]@{
            PSTypeName = 'Uag.ApplianceEdit'
            Path       = $resolved
            Changed    = 0
            Backup     = $null
        }
    }

    $summary = ($applied | ForEach-Object { "[$($_.Section)] $($_.Name)" }) -join ', '
    if (-not $PSCmdlet.ShouldProcess($resolved, "Change $($applied.Count) setting(s): $summary")) { return }

    $backup = $null
    if (-not $NoBackup) {
        $backup = "$resolved.bak"
        Copy-Item -LiteralPath $resolved -Destination $backup -Force -WhatIf:$false
    }

    # -IncludeSecrets, because this is the operator's own file being written back:
    # omitting the secret-bearing keys here would silently delete them from it.
    Export-UagIni -Configuration $config -Path $resolved -IncludeSecrets -Force -WhatIf:$false

    Write-UagLog -Activity 'appliance:edit' `
        -Message "Changed $($applied.Count) setting(s) in '$resolved': $summary."

    return [pscustomobject]@{
        PSTypeName = 'Uag.ApplianceEdit'
        Path       = $resolved
        Changed    = $applied.Count
        Backup     = $backup
    }
}
