<#
    Provider registry and the provider contract.

    Two provider modes exist, and the difference is deliberate and visible to the user:

    Native
        This project drives the platform itself, stage by stage. The orchestrator calls
        Connect, DiscoverCapability, TestPrerequisite, StageImage, NewAppliance,
        ApplyConfiguration, StartAppliance, GetTaskStatus, TestHealth and
        RemoveOwnedResource. Only Proxmox VE is native, because Omnissa ships no
        deployment script for it.

    Delegated
        Omnissa already ships a deployment script for the platform. This project
        normalises and validates the configuration, resolves the image, then hands the
        INI to that vendor script. Reimplementing vSphere, Hyper-V, Nutanix and
        OpenShift would add risk without adding capability, and the vendor path is the
        only one Omnissa supports.

    A provider must declare, per capability, one of:
        Implemented   - implemented here and exercised by tests or a real lab run
        Delegated     - handled by the vendor script
        Untested      - code exists but has never run against a real platform
        NotSupported  - the platform or this project cannot do it

    Nothing is ever presented as working on the strength of code alone.
#>

function Register-UagProvider {
    <#
    .SYNOPSIS
        Adds a provider descriptor to the module registry. Called by Providers/*.ps1 at load.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)] [string] $Name,
        [Parameter(Mandatory = $true)] [hashtable] $Descriptor
    )

    foreach ($required in @('DisplayName', 'Mode', 'Status', 'SectionName', 'ImageFormat', 'ConfigMechanism', 'Capability', 'SupportStatement')) {
        if (-not $Descriptor.ContainsKey($required)) {
            throw "Provider '$Name' is missing the required descriptor field '$required'."
        }
    }

    # Defaults for optional descriptor fields, so callers never have to test for them.
    foreach ($optional in @{ AutoDetect = $true; RequiredKey = @(); PerNicKey = @();
            ImageSection = 'General'; ImageKey = $null; VendorShell = 'pwsh'; Transport = 'n/a' }.GetEnumerator()) {
        if (-not $Descriptor.ContainsKey($optional.Key)) { $Descriptor[$optional.Key] = $optional.Value }
    }
    if ($Descriptor.Mode -notin @('Native', 'Delegated')) {
        throw "Provider '$Name' declared an unknown mode '$($Descriptor.Mode)'."
    }

    $Descriptor['Name'] = $Name
    $script:UagProviders[$Name] = [pscustomobject]$Descriptor
    $script:UagProviders[$Name].PSObject.TypeNames.Insert(0, 'Uag.Provider')
}

function Get-UagProvider {
    <#
    .SYNOPSIS
        Lists the deployment providers and what each one can actually do.

    .DESCRIPTION
        Read this before planning a deployment. The Status and Capability fields state
        exactly how much of each platform is implemented, which parts come from the
        Omnissa vendor scripts, and which have never been run against a real platform.

    .PARAMETER Name
        Return one provider instead of all of them.

    .PARAMETER Capability
        Show the per-capability table instead of the summary rows.

    .EXAMPLE
        Get-UagProvider | Format-Table Name, Mode, Status, ConfigMechanism

    .EXAMPLE
        Get-UagProvider -Name Proxmox -Capability
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Position = 0)]
        [ArgumentCompleter({ param($c, $p, $w) ([string[]]$script:UagProviders.Keys) -like "$w*" })]
        [string] $Name,

        [switch] $Capability
    )

    $providers = if ($Name) {
        if (-not $script:UagProviders.Contains($Name)) {
            throw "Unknown provider '$Name'. Known providers: $(($script:UagProviders.Keys) -join ', ')."
        }
        @($script:UagProviders[$Name])
    }
    else {
        @($script:UagProviders.Values)
    }

    if (-not $Capability) { return $providers }

    foreach ($provider in $providers) {
        foreach ($key in $provider.Capability.Keys) {
            [pscustomobject]@{
                PSTypeName = 'Uag.ProviderCapability'
                Provider   = $provider.Name
                Capability = $key
                State      = $provider.Capability[$key]
            }
        }
    }
}

function Resolve-UagProvider {
    <#
    .SYNOPSIS
        Determines which provider a configuration targets.

    .DESCRIPTION
        Resolution order:
          1. an explicit -Provider argument
          2. [Orchestrator] provider=<name>
          3. the single provider section present in the INI ([Proxmox], [Nutanix], ...)
        An INI that carries two provider sections is ambiguous and is rejected rather
        than guessed at, because guessing wrong would deploy to the wrong platform.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)]
        [PSTypeName('Uag.Configuration')] $Configuration,

        [string] $Provider
    )

    if ($Provider) {
        if (-not $script:UagProviders.Contains($Provider)) {
            throw "Unknown provider '$Provider'. Known providers: $(($script:UagProviders.Keys) -join ', ')."
        }
        return (Resolve-UagProviderVariant -Configuration $Configuration -Provider $script:UagProviders[$Provider])
    }

    $fromIni = Get-UagSetting -Configuration $Configuration -Section 'Orchestrator' -Name 'provider'
    if ($fromIni) {
        $match = $script:UagProviders.Keys | Where-Object { $_ -eq $fromIni }
        if (-not $match) {
            throw "[Orchestrator] provider='$fromIni' is not a known provider. Known providers: $(($script:UagProviders.Keys) -join ', ')."
        }
        return (Resolve-UagProviderVariant -Configuration $Configuration -Provider $script:UagProviders[$match])
    }

    # Only providers with a dedicated INI section can be auto-detected. vSphere and
    # Hyper-V configure themselves inside [General], which every file has, so they must
    # be selected explicitly rather than guessed.
    # The loop variable must NOT be called $provider: this function has a [string]
    # $Provider parameter, PowerShell variable names are case-insensitive, and assigning
    # an object to a type-constrained variable silently stringifies it.
    $found = @()
    foreach ($name in @($script:UagProviders.Keys)) {
        $candidate = $script:UagProviders[$name]
        if (-not $candidate.AutoDetect) { continue }
        if ($Configuration.Sections.Contains($candidate.SectionName)) { $found += $name }
    }

    if ($found.Count -eq 1) { return (Resolve-UagProviderVariant -Configuration $Configuration -Provider $script:UagProviders[$found[0]]) }
    if ($found.Count -eq 0) {
        throw "Could not determine the target platform. Add a provider section to the INI file (for example [Proxmox]), set [Orchestrator] provider=<name>, or pass -Provider. Known providers: $(($script:UagProviders.Keys) -join ', ')."
    }
    throw "The INI file contains more than one provider section ($($found -join ', ')). Set [Orchestrator] provider=<name> or pass -Provider so the target platform is unambiguous."
}

function Assert-UagCapability {
    <#
    .SYNOPSIS
        Fails closed when a provider has not declared a capability as usable.

    .DESCRIPTION
        'Implemented' and 'Delegated' proceed. 'Untested' proceeds only with
        -AcceptUntested, and always warns. 'NotSupported' and an undeclared capability
        always throw.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)] $Provider,
        [Parameter(Mandatory = $true)] [string] $Capability,
        [switch] $AcceptUntested
    )

    $state = if ($Provider.Capability.Contains($Capability)) { $Provider.Capability[$Capability] } else { 'NotSupported' }

    switch ($state) {
        'Implemented' { return }
        'Delegated' { return }
        'Untested' {
            if (-not $AcceptUntested) {
                throw "Provider '$($Provider.Name)' declares '$Capability' as Untested: code exists but has never been verified against a real platform. Re-run with -AcceptUntested to proceed in a disposable lab, and report what happens."
            }
            Write-Warning "Provider '$($Provider.Name)' capability '$Capability' is UNTESTED. Proceeding because -AcceptUntested was given. Do not use this outside a disposable lab."
            return
        }
        default {
            throw "Provider '$($Provider.Name)' does not support '$Capability' (declared: $state). See Get-UagProvider -Name $($Provider.Name) -Capability."
        }
    }
}

function New-UagDeploymentContext {
    <#
    .SYNOPSIS
        Builds the per-appliance context object passed to every provider stage.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)] [PSTypeName('Uag.Configuration')] $Configuration,
        [Parameter(Mandatory = $true)] $Provider,
        [AllowNull()] $Target,
        [AllowNull()] $UserData,
        [switch] $DryRun,
        [switch] $AcceptUntested,
        [hashtable] $Option = @{}
    )

    return [pscustomobject]@{
        PSTypeName     = 'Uag.DeploymentContext'
        JobId          = [guid]::NewGuid().ToString()
        Appliance      = Get-UagSetting -Configuration $Configuration -Section 'General' -Name 'name'
        Configuration  = $Configuration
        Provider       = $Provider
        Target         = $Target
        UserData       = $UserData
        DryRun         = [bool]$DryRun
        AcceptUntested = [bool]$AcceptUntested
        Option         = $Option
        Discovered     = @{}
        Owned          = [System.Collections.Generic.List[object]]::new()
        Result         = [System.Collections.Generic.List[object]]::new()
        StartedAt      = Get-Date
    }
}

function Add-UagStageResult {
    <#
    .SYNOPSIS
        Appends a stage result to a deployment context and echoes it to the log.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)] $Context,
        [Parameter(Mandatory = $true)] [string] $Stage,
        [Parameter(Mandatory = $true)] [ValidateSet('Succeeded', 'Failed', 'Skipped', 'Planned', 'Unverified')] [string] $Status,
        [string] $Message = '',
        [string] $TaskId = '',
        [hashtable] $Data = @{}
    )

    $result = New-UagResult -Stage $Stage -Status $Status -Message $Message -TaskId $TaskId -Data $Data `
        -Appliance $Context.Appliance -Provider $Context.Provider.Name
    $Context.Result.Add($result)

    # A Failed stage is always followed by a terminating error raised by the caller, so
    # logging it at Error level here would emit a second, duplicate error record. It is
    # recorded at Warning level; the real error reaches the user from the orchestrator.
    $level = switch ($Status) { 'Failed' { 'Warning' } 'Unverified' { 'Warning' } default { 'Info' } }
    Write-UagLog -Level $level -Activity "$($Context.Provider.Name.ToLowerInvariant()):$Stage" -Message "$Status $Message"
    return $result
}

function Resolve-UagProviderVariant {
    <#
    .SYNOPSIS
        Applies per-provider mode switches from [Orchestrator].

    .DESCRIPTION
        Some platforms have both a native and a delegated implementation here. The
        default is stated by the provider; this is where an operator overrides it.

            [Orchestrator] hyperVMode = native | delegated

        "native" creates the VM in this project, which is the only way the VLAN id gets
        set before the appliance first boots. "delegated" hands the INI to the Omnissa
        uagdeployhv.ps1 script, which configures no VLAN at all.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)] $Configuration,
        [Parameter(Mandatory = $true)] $Provider
    )

    if ($Provider.Name -in @('HyperV', 'HyperVDelegated')) {
        $mode = (Get-UagSetting -Configuration $Configuration -Section 'Orchestrator' -Name 'hyperVMode' -Default 'native').ToLowerInvariant()
        switch ($mode) {
            'delegated' {
                Write-Warning 'Using the delegated Hyper-V path ([Orchestrator] hyperVMode=delegated). The Omnissa uagdeployhv.ps1 script does not configure a VLAN on any adapter, so you will have to set the VLAN id by hand in Hyper-V Manager after the appliance has already booted.'
                return $script:UagProviders['HyperVDelegated']
            }
            'native' { return $script:UagProviders['HyperV'] }
            default {
                throw "[Orchestrator] hyperVMode='$mode' is not valid. Use native (this project creates the VM and sets the VLAN before first boot) or delegated (the Omnissa script creates it and sets no VLAN)."
            }
        }
    }

    return $Provider
}
