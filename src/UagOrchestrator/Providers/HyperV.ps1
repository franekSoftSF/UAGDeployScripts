<#
    Hyper-V provider.

    Two modes, selected with [Orchestrator] hyperVMode:

    native (default)
        This project creates the VM, sets the VLAN on every adapter BEFORE the first
        boot, starts the appliance and then pushes the UAG settings as Hyper-V
        Key-Value Pairs.

        The reason this mode exists: the Omnissa uagdeployhv.ps1 script does not set a
        VLAN at all. It calls New-VM with a switch name and Add-VMNetworkAdapter for the
        extra NICs, then starts the VM immediately. On a trunked switch that means every
        appliance comes up untagged and an operator has to open Hyper-V Manager and set
        the VLAN ID by hand on each adapter - after the appliance has already booted on
        the wrong network. Setting it afterwards also means the appliance provisioned
        with no usable connectivity.

    delegated
        Hands the INI to uagdeployhv.ps1, which is the vendor-supported path. VLAN is
        then not configured by anything, so use this only on access-mode switches.

    What the appliance sees is identical in both modes: the same key/value settings
    arriving over the same Hyper-V data exchange channel, in the same order. Only who
    creates the VM differs.
#>

function Get-UagHyperVSetting {
    <#
    .SYNOPSIS
        Reads a [HyperV] setting, falling back to the vendor [General] equivalent.

    .DESCRIPTION
        Switch names have lived in [General] (netInternet, netManagementNetwork,
        netBackendNetwork) since the first vendor script, and existing INI files use
        them. [HyperV] switch0/switch1/switch2 override them when present, so an old
        file keeps working and a new file can be explicit.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)] $Configuration,
        [Parameter(Mandatory = $true, Position = 0)] [string] $Name,
        [string] $GeneralFallback,
        [AllowNull()] [string] $Default = $null
    )

    $value = Get-UagSetting -Configuration $Configuration -Section 'HyperV' -Name $Name
    if ($value) { return $value }
    if ($GeneralFallback) {
        $value = Get-UagSetting -Configuration $Configuration -Section 'General' -Name $GeneralFallback
        if ($value) { return $value }
    }
    return $Default
}

function Test-UagHyperVHost {
    <#
    .SYNOPSIS
        Provider stage 'Connect'. Confirms this machine can drive Hyper-V.

    .DESCRIPTION
        The native mode runs locally against the Hyper-V host: there is no remote
        protocol involved, so this must run ON the host, elevated. Checked here rather
        than discovered halfway through creating a VM.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory = $true)] $Context)

    if (-not $IsWindows) {
        throw 'The Hyper-V provider runs only on Windows, on the Hyper-V host itself.'
    }
    if (-not (Get-Module -ListAvailable -Name Hyper-V)) {
        throw "The Hyper-V PowerShell module is not installed. Add it with: Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V-Management-PowerShell"
    }

    Import-Module Hyper-V -ErrorAction Stop

    $identity = [System.Security.Principal.WindowsPrincipal]::new([System.Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $identity.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'Creating a Hyper-V virtual machine needs an elevated session. Start PowerShell as administrator.'
    }

    $vmHost = Get-VMHost -ErrorAction Stop

    $null = Add-UagStageResult -Context $Context -Stage 'Connect' -Status 'Succeeded' `
        -Message "Hyper-V host '$($vmHost.Name)', default VHD path '$($vmHost.VirtualHardDiskPath)'."

    return @{ Node = $vmHost.Name; VmHost = $vmHost }
}

function Get-UagHyperVDiscovery {
    <#
    .SYNOPSIS
        Provider stage 'DiscoverCapability'. Reads switches, existing VMs and free space.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory = $true)] $Context)

    $switches = [ordered]@{}
    foreach ($vmSwitch in (Get-VMSwitch -ErrorAction Stop)) {
        $switches[$vmSwitch.Name] = [pscustomobject]@{
            Name          = $vmSwitch.Name
            Type          = [string]$vmSwitch.SwitchType
            AllowsVlan    = ($vmSwitch.SwitchType -ne 'Private' -or $true)
            NetAdapter    = $vmSwitch.NetAdapterInterfaceDescription
            EmbeddedTeam  = $vmSwitch.EmbeddedTeamingEnabled
        }
    }

    $existing = @{}
    foreach ($vm in (Get-VM -ErrorAction SilentlyContinue)) { $existing[$vm.Name] = $vm }

    $discovery = @{
        Switch   = $switches
        UsedName = $existing
    }

    $null = Add-UagStageResult -Context $Context -Stage 'DiscoverCapability' -Status 'Succeeded' `
        -Message "Found $($switches.Count) virtual switch(es) and $($existing.Count) existing VM(s)." `
        -Data @{ Switches = @($switches.Keys) }

    return $discovery
}

function Get-UagHyperVPlan {
    <#
    .SYNOPSIS
        Resolves [HyperV] and [General] into a concrete, validated VM plan including VLAN.

    .DESCRIPTION
        VLAN handling is the point of this provider, so it is resolved and validated
        here, once, and printed before anything is created:

            vlan<N>              access VLAN id for NIC N (1-4094)
            vlanMode<N>          access (default when vlan<N> is set) | trunk | untagged
            trunkVlanList<N>     allowed VLAN ids for trunk mode, comma separated
            nativeVlanId<N>      native (untagged) VLAN id for trunk mode

        A NIC with no vlan<N> and no vlanMode<N> is left untagged, which is what the
        vendor script does, so an existing INI behaves exactly as before.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory = $true)] $Context)

    $config = $Context.Configuration
    $name = $Context.Appliance
    if (-not $name) { throw '[General] name is required: it becomes the Hyper-V VM name.' }
    if ($name.Length -gt 32) { throw "[General] name is $($name.Length) characters; UAG allows 1 to 32." }

    $nicCount = Get-UagNicCount (Get-UagSetting -Configuration $config -Section 'General' -Name 'deploymentOption')

    # Switch names: [HyperV] switch0..2 override the vendor [General] keys.
    $generalFallback = @('netInternet', 'netManagementNetwork', 'netBackendNetwork')
    $nics = @()

    for ($i = 0; $i -lt $nicCount; $i++) {
        $switchName = Get-UagHyperVSetting -Configuration $config -Name "switch$i" -GeneralFallback $generalFallback[$i]
        if (-not $switchName) {
            throw "No virtual switch for NIC ${i}: set [HyperV] switch$i, or the vendor key [General] $($generalFallback[$i]). deploymentOption gives $nicCount NIC(s)."
        }

        $vlan = Get-UagSetting -Configuration $config -Section 'HyperV' -Name "vlan$i"
        $mode = (Get-UagSetting -Configuration $config -Section 'HyperV' -Name "vlanMode$i" `
                -Default $(if ($vlan) { 'access' } else { 'untagged' })).ToLowerInvariant()

        if ($mode -notin @('access', 'trunk', 'untagged')) {
            throw "[HyperV] vlanMode$i='$mode' is not valid. Use access, trunk or untagged."
        }

        $trunkList = @()
        $nativeVlan = $null

        if ($mode -eq 'access') {
            if (-not $vlan) { throw "[HyperV] vlanMode$i=access requires vlan$i." }
            if ($vlan -notmatch '^\d+$' -or [int]$vlan -lt 1 -or [int]$vlan -gt 4094) {
                throw "[HyperV] vlan$i='$vlan' is not a valid VLAN id. Use 1 to 4094."
            }
        }
        elseif ($mode -eq 'trunk') {
            $rawList = Get-UagSetting -Configuration $config -Section 'HyperV' -Name "trunkVlanList$i"
            if (-not $rawList) {
                throw "[HyperV] vlanMode$i=trunk requires trunkVlanList$i, a comma separated list of the VLAN ids this NIC may receive."
            }
            foreach ($entry in ($rawList -split ',')) {
                $entry = $entry.Trim()
                if (-not $entry) { continue }
                if ($entry -match '^(\d+)-(\d+)$') {
                    $from = [int]$Matches[1]; $to = [int]$Matches[2]
                    if ($from -lt 1 -or $to -gt 4094 -or $from -gt $to) {
                        throw "[HyperV] trunkVlanList$i contains an invalid range '$entry'. Use from-to within 1 to 4094."
                    }
                    $trunkList += $from..$to
                }
                elseif ($entry -match '^\d+$' -and [int]$entry -ge 1 -and [int]$entry -le 4094) {
                    $trunkList += [int]$entry
                }
                else {
                    throw "[HyperV] trunkVlanList$i contains an invalid VLAN id '$entry'. Use ids from 1 to 4094, or a from-to range."
                }
            }
            $trunkList = @($trunkList | Sort-Object -Unique)
            if ($trunkList.Count -eq 0) { throw "[HyperV] trunkVlanList$i resolved to an empty list." }

            $nativeVlan = Get-UagSetting -Configuration $config -Section 'HyperV' -Name "nativeVlanId$i" -Default '0'
            if ($nativeVlan -notmatch '^\d+$' -or [int]$nativeVlan -gt 4094) {
                throw "[HyperV] nativeVlanId$i='$nativeVlan' is not valid. Use 0 for none, or 1 to 4094."
            }
        }

        $mac = Get-UagSetting -Configuration $config -Section 'HyperV' -Name "mac$i"
        if ($mac) {
            $mac = ($mac -replace '[:-]', '').ToUpperInvariant()
            if ($mac -notmatch '^[0-9A-F]{12}$') {
                throw "[HyperV] mac$i is not a valid MAC address."
            }
        }

        $nics += [pscustomobject]@{
            Index           = $i
            SwitchName      = $switchName
            AdapterName     = @('Network Adapter', 'Management Network Adapter', 'Backend Network Adapter')[$i]
            VlanMode        = $mode
            VlanId          = if ($vlan) { [int]$vlan } else { $null }
            TrunkVlanList   = $trunkList
            NativeVlanId    = if ($null -ne $nativeVlan) { [int]$nativeVlan } else { $null }
            MacAddress      = $mac
            MacSpoofing     = ((Get-UagSetting -Configuration $config -Section 'HyperV' -Name "macAddressSpoofing$i" -Default 'off') -eq 'on')
        }
    }

    $cores = [int](Get-UagHyperVSetting -Configuration $config -Name 'cores' -Default '2')
    $memoryMb = [int](Get-UagHyperVSetting -Configuration $config -Name 'memory' -Default '4096')
    if ($cores -lt 2) { throw "[HyperV] cores=$cores. UAG requires at least 2 vCPU." }
    if ($memoryMb -lt 4096) { throw "[HyperV] memory=$memoryMb MB. UAG requires at least 4096 MB." }

    $source = Get-UagHyperVSetting -Configuration $config -Name 'source' -GeneralFallback 'source'
    if (-not $source) {
        throw 'No appliance image. Set [General] source (the vendor key) or [HyperV] source to the UAG .vhdx file.'
    }
    $diskPath = Get-UagHyperVSetting -Configuration $config -Name 'ds' -GeneralFallback 'ds' `
        -Default $Context.Discovered['VmHost'].VirtualHardDiskPath

    # The UAG VHDX is a BIOS disk, so it needs a Generation 1 VM. The vendor script
    # relies on New-VM defaulting to Generation 1; this provider states it.
    $generation = [int](Get-UagSetting -Configuration $config -Section 'HyperV' -Name 'generation' -Default '1')
    if ($generation -ne 1) {
        Write-Warning "[HyperV] generation=$generation. The UAG VHDX boots through BIOS, and the Omnissa script creates a Generation 1 VM. A Generation 2 VM will almost certainly fail to boot."
    }

    return [pscustomobject]@{
        PSTypeName       = 'Uag.HyperVPlan'
        Name             = $name
        Node             = $Context.Discovered['Node']
        SourceVhdx       = $source
        DiskPath         = $diskPath
        VhdxPath         = Join-Path $diskPath "$name.vhdx"
        Generation       = $generation
        Cores            = $cores
        MemoryMb         = $memoryMb
        DynamicMemory    = ((Get-UagSetting -Configuration $config -Section 'HyperV' -Name 'dynamicMemory' -Default 'false') -eq 'true')
        Nic              = $nics
        NicCount         = $nicCount
        AutomaticCheckpoints = ((Get-UagSetting -Configuration $config -Section 'HyperV' -Name 'automaticCheckpoints' -Default 'false') -eq 'true')
        StartAfterDeploy = ((Get-UagSetting -Configuration $config -Section 'HyperV' -Name 'startAfterDeploy' -Default 'true') -eq 'true')
        Notes            = Get-UagSetting -Configuration $config -Section 'HyperV' -Name 'notes'
    }
}

function Test-UagHyperVPrerequisite {
    <#
    .SYNOPSIS
        Provider stage 'TestPrerequisite'. Checks the plan, including every VLAN, against the host.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory = $true)] $Context)

    $plan = $Context.Discovered['Plan']
    $discovery = $Context.Discovered['Discovery']
    $checks = [System.Collections.Generic.List[object]]::new()

    function Add-HvCheck {
        param([string] $Name, [ValidateSet('Pass', 'Fail', 'Warn')][string] $State, [string] $Detail, [string] $Remedy = '')
        $checks.Add([pscustomobject]@{ PSTypeName = 'Uag.Check'; Check = $Name; State = $State; Detail = $Detail; Remedy = $Remedy })
    }

    # ---- source image ----
    if (-not (Test-Path -LiteralPath $plan.SourceVhdx)) {
        Add-HvCheck 'image' 'Fail' "The source image '$($plan.SourceVhdx)' was not found." 'Download the UAG .vhdx from Omnissa Customer Connect. This project does not redistribute vendor images.'
    }
    else {
        $item = Get-Item -LiteralPath $plan.SourceVhdx
        if ($item.Extension -ne '.vhdx') {
            Add-HvCheck 'image' 'Fail' "'$($item.Name)' is not a .vhdx file." 'Hyper-V needs the VHDX image variant, not the OVA or QCOW2.'
        }
        else {
            Add-HvCheck 'image' 'Pass' "Source image '$($item.Name)' ($([math]::Round($item.Length / 1GB, 2)) GB)."
        }
    }

    # ---- destination folder and free space ----
    if (-not (Test-Path -LiteralPath $plan.DiskPath)) {
        Add-HvCheck 'storage:path' 'Warn' "The VHDX folder '$($plan.DiskPath)' does not exist and will be created." ''
    }
    else {
        try {
            $qualifier = (Split-Path -Qualifier $plan.DiskPath)
            $drive = Get-PSDrive -Name $qualifier.TrimEnd(':') -ErrorAction Stop
            $sourceSize = if (Test-Path -LiteralPath $plan.SourceVhdx) { (Get-Item -LiteralPath $plan.SourceVhdx).Length } else { 20GB }
            if ($drive.Free -lt $sourceSize) {
                Add-HvCheck 'storage:space' 'Fail' "'$($plan.DiskPath)' has $([math]::Round($drive.Free / 1GB, 1)) GB free; the VHDX copy needs $([math]::Round($sourceSize / 1GB, 1)) GB." 'Free space or choose another folder. Each appliance gets a full copy of the image.'
            }
            else {
                Add-HvCheck 'storage:space' 'Pass' "'$($plan.DiskPath)' has $([math]::Round($drive.Free / 1GB, 1)) GB free."
            }
        }
        catch {
            Add-HvCheck 'storage:space' 'Warn' "Could not read free space for '$($plan.DiskPath)': $($_.Exception.Message)" ''
        }
    }

    if (Test-Path -LiteralPath $plan.VhdxPath) {
        Add-HvCheck 'storage:target' 'Fail' "'$($plan.VhdxPath)' already exists." 'This provider never overwrites an existing disk. Remove it, or choose another [General] name or [HyperV] ds.'
    }
    else {
        Add-HvCheck 'storage:target' 'Pass' "The appliance disk will be created at '$($plan.VhdxPath)'."
    }

    # ---- VM name ----
    if ($discovery.UsedName.ContainsKey($plan.Name)) {
        Add-HvCheck 'name' 'Fail' "A virtual machine named '$($plan.Name)' already exists on this host." 'This provider never deletes or overwrites an existing VM. Choose another [General] name. (The Omnissa script would delete and recreate it.)'
    }
    else {
        Add-HvCheck 'name' 'Pass' "VM name '$($plan.Name)' is free."
    }

    # ---- switches and VLANs ----
    foreach ($nic in $plan.Nic) {
        if (-not $discovery.Switch.Contains($nic.SwitchName)) {
            Add-HvCheck "network:nic$($nic.Index)" 'Fail' "Virtual switch '$($nic.SwitchName)' does not exist." "Available: $(@($discovery.Switch.Keys) -join ', '). Correct [HyperV] switch$($nic.Index)."
            continue
        }

        $vmSwitch = $discovery.Switch[$nic.SwitchName]
        switch ($nic.VlanMode) {
            'access' {
                if ($vmSwitch.Type -eq 'Private') {
                    Add-HvCheck "network:nic$($nic.Index)" 'Warn' "NIC $($nic.Index) will be tagged with VLAN $($nic.VlanId) on private switch '$($nic.SwitchName)'. A private switch carries no uplink, so the tag only separates guests on this host." ''
                }
                else {
                    Add-HvCheck "network:nic$($nic.Index)" 'Pass' "NIC $($nic.Index) on '$($nic.SwitchName)' ($($vmSwitch.Type)), access VLAN $($nic.VlanId). This will be set before the first boot."
                }
                Add-HvCheck "vlan:nic$($nic.Index)" 'Warn' "VLAN $($nic.VlanId) must be allowed on the physical port that backs '$($nic.SwitchName)'. This tool cannot verify the physical switch configuration." 'Confirm the uplink is a trunk carrying this VLAN before expecting connectivity.'
            }
            'trunk' {
                $native = if ($nic.NativeVlanId) { $nic.NativeVlanId } else { 'none' }
                Add-HvCheck "network:nic$($nic.Index)" 'Pass' "NIC $($nic.Index) on '$($nic.SwitchName)', trunk mode, allowed VLANs $($nic.TrunkVlanList -join ','), native $native."
                Add-HvCheck "vlan:nic$($nic.Index)" 'Warn' 'Trunk mode hands tagged frames to the appliance, which must then create tagged interfaces itself. UAG does not do that from its INI settings, so this is only useful with custom boot-time commands.' 'Use access mode unless you know the appliance is configured to handle tags.'
            }
            default {
                Add-HvCheck "network:nic$($nic.Index)" 'Pass' "NIC $($nic.Index) on '$($nic.SwitchName)', untagged (no VLAN set, same as the Omnissa script)."
            }
        }
    }

    # ---- generation ----
    if ($plan.Generation -ne 1) {
        Add-HvCheck 'generation' 'Fail' "[HyperV] generation=$($plan.Generation)." 'The UAG VHDX boots through BIOS and needs a Generation 1 VM.'
    }
    else {
        Add-HvCheck 'generation' 'Pass' 'Generation 1 VM, which is what the UAG VHDX needs.'
    }

    # ---- the settings payload ----
    if ($Context.UserData) {
        if ($Context.UserData.HasSettingsJson) {
            Add-HvCheck 'settings' 'Pass' "$($Context.UserData.KeyCount) setting(s) ready, including settingsJSON."
        }
        else {
            Add-HvCheck 'settings' 'Warn' 'No settingsJSON: no edge services, certificates or authentication methods will be configured.' 'Supply the vendor module, or configure those in the Admin UI after first boot.'
        }
    }
    else {
        Add-HvCheck 'settings' 'Fail' 'No settings payload was supplied to the provider.' 'Build one with New-UagUserData.'
    }

    # ---- the 5.1 helper that writes the KVPs ----
    $powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (Test-Path -LiteralPath $powershell) {
        Add-HvCheck 'tool:kvp' 'Pass' 'Windows PowerShell 5.1 is available for writing the Hyper-V key-value pairs.'
    }
    else {
        Add-HvCheck 'tool:kvp' 'Fail' "Windows PowerShell 5.1 was not found at '$powershell'." 'It is required: the KVP channel needs full WMI, which PowerShell 7 does not provide for this API.'
    }

    $failed = @($checks | Where-Object { $_.State -eq 'Fail' })
    $warned = @($checks | Where-Object { $_.State -eq 'Warn' })

    $null = Add-UagStageResult -Context $Context -Stage 'TestPrerequisite' `
        -Status $(if ($failed.Count -gt 0) { 'Failed' } elseif ($warned.Count -gt 0) { 'Unverified' } else { 'Succeeded' }) `
        -Message "$($checks.Count) check(s): $($failed.Count) failed, $($warned.Count) warning(s)." `
        -Data @{ Checks = $checks.ToArray() }

    return [pscustomobject]@{
        PSTypeName = 'Uag.PreflightReport'
        Appliance  = $Context.Appliance
        Provider   = 'HyperV'
        Checks     = $checks.ToArray()
        Failed     = $failed.Count
        Warnings   = $warned.Count
        Passed     = ($failed.Count -eq 0)
    }
}

function Copy-UagHyperVImage {
    <#
    .SYNOPSIS
        Provider stage 'StageImage'. Copies the source VHDX to the appliance's own disk.

    .DESCRIPTION
        Each Hyper-V appliance gets a full copy: there is no equivalent of the Proxmox
        import, and a shared parent disk would make the appliances differencing children
        of one file, which is not how UAG is supported.

        The copy goes to a temporary name and is renamed into place, so an interrupted
        copy never leaves a half-written disk that Hyper-V would happily attach.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory = $true)] $Context)

    $plan = $Context.Discovered['Plan']
    $config = $Context.Configuration

    $verify = ((Get-UagSetting -Configuration $config -Section 'Import' -Name 'verifyChecksum' -Default 'false') -eq 'true')
    $expectedSha = Get-UagSetting -Configuration $config -Section 'Import' -Name 'sha256'

    if ($expectedSha) {
        $expectedSha = $expectedSha.Trim().ToUpperInvariant()
        Write-Host "Verifying the source image against the SHA-256 you supplied..." -ForegroundColor DarkGray
        $actual = (Get-FileHash -LiteralPath $plan.SourceVhdx -Algorithm SHA256).Hash.ToUpperInvariant()
        if ($actual -ne $expectedSha) {
            throw "[Import] sha256 mismatch for '$($plan.SourceVhdx)'. Expected $expectedSha, computed $actual. Do not deploy an image that is not the one you declared."
        }
        Write-Host 'Source image checksum verified.' -ForegroundColor Green
    }

    if ($Context.DryRun) {
        $null = Add-UagStageResult -Context $Context -Stage 'StageImage' -Status 'Planned' `
            -Message "Would copy '$($plan.SourceVhdx)' to '$($plan.VhdxPath)'."
        return [pscustomobject]@{ PSTypeName = 'Uag.StagedImage'; Path = $plan.VhdxPath; Copied = $false }
    }

    if (-not (Test-Path -LiteralPath $plan.DiskPath)) {
        $null = New-Item -ItemType Directory -Path $plan.DiskPath -Force
    }

    $staging = "$($plan.VhdxPath).uag-partial"
    try {
        $sizeGb = [math]::Round((Get-Item -LiteralPath $plan.SourceVhdx).Length / 1GB, 2)
        Write-Host "Copying the appliance disk ($sizeGb GB). This takes a while." -ForegroundColor DarkGray
        Copy-Item -LiteralPath $plan.SourceVhdx -Destination $staging -Force

        if ($verify) {
            $sourceSha = (Get-FileHash -LiteralPath $plan.SourceVhdx -Algorithm SHA256).Hash
            $copySha = (Get-FileHash -LiteralPath $staging -Algorithm SHA256).Hash
            if ($sourceSha -ne $copySha) {
                throw "The copied disk does not match the source. Source $sourceSha, copy $copySha. The copy was corrupted; it has been removed."
            }
            Write-Host 'Disk copy verified against the source.' -ForegroundColor Green
        }

        Move-Item -LiteralPath $staging -Destination $plan.VhdxPath -Force
        $Context.Owned.Add([pscustomobject]@{ Kind = 'VirtualHardDisk'; Reference = $plan.VhdxPath })
    }
    finally {
        if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Force -ErrorAction SilentlyContinue }
    }

    $null = Add-UagStageResult -Context $Context -Stage 'StageImage' -Status 'Succeeded' `
        -Message "Appliance disk created at '$($plan.VhdxPath)'."

    return [pscustomobject]@{ PSTypeName = 'Uag.StagedImage'; Path = $plan.VhdxPath; Copied = $true }
}

function New-UagHyperVAppliance {
    <#
    .SYNOPSIS
        Provider stage 'NewAppliance'. Creates the VM and sets every VLAN before first boot.

    .DESCRIPTION
        The order here is the whole point of the native mode:

            New-VM                       (Generation 1, first switch, copied VHDX)
            Set-VMProcessor / Set-VMMemory
            Add-VMNetworkAdapter         for NIC 1 and NIC 2
            Set-VMNetworkAdapterVlan     for EVERY NIC that declares a VLAN
            read the configuration back and assert each VLAN took effect

        The VM is left stopped. Nothing has booted yet, so when the appliance does boot
        it is already on the right VLAN and its static address is reachable immediately.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory = $true)] $Context)

    $plan = $Context.Discovered['Plan']

    if ($Context.DryRun) {
        foreach ($nic in $plan.Nic) {
            $vlanText = switch ($nic.VlanMode) {
                'access' { "access VLAN $($nic.VlanId)" }
                'trunk' { "trunk, allowed $($nic.TrunkVlanList -join ','), native $($nic.NativeVlanId)" }
                default { 'untagged' }
            }
            $null = Add-UagStageResult -Context $Context -Stage "NewAppliance.Nic$($nic.Index)" -Status 'Planned' `
                -Message "Would attach '$($nic.AdapterName)' to switch '$($nic.SwitchName)' and set $vlanText."
        }
        $null = Add-UagStageResult -Context $Context -Stage 'NewAppliance' -Status 'Planned' `
            -Message "Would create Generation $($plan.Generation) VM '$($plan.Name)' with $($plan.Cores) vCPU, $($plan.MemoryMb) MB and $($plan.NicCount) NIC(s)."
        return [pscustomobject]@{ PSTypeName = 'Uag.HyperVAppliance'; Name = $plan.Name; Created = $false }
    }

    # Fail closed: the name may have been taken since preflight.
    if (Get-VM -Name $plan.Name -ErrorAction SilentlyContinue) {
        throw "A virtual machine named '$($plan.Name)' now exists. This provider never deletes or overwrites an existing VM."
    }

    $firstNic = $plan.Nic[0]
    $vm = New-VM -Name $plan.Name -Generation $plan.Generation `
        -MemoryStartupBytes ($plan.MemoryMb * 1MB) `
        -VHDPath $plan.VhdxPath `
        -SwitchName $firstNic.SwitchName `
        -ErrorAction Stop
    $Context.Owned.Add([pscustomobject]@{ Kind = 'VirtualMachine'; Reference = $plan.Name })

    Set-VMProcessor -VMName $plan.Name -Count $plan.Cores -ErrorAction Stop
    Set-VMMemory -VMName $plan.Name -DynamicMemoryEnabled:$plan.DynamicMemory -StartupBytes ($plan.MemoryMb * 1MB) -ErrorAction Stop
    if (-not $plan.AutomaticCheckpoints) {
        # A checkpoint of a gateway appliance captures its configuration and keys.
        Set-VM -Name $plan.Name -AutomaticCheckpointsEnabled $false -ErrorAction SilentlyContinue
    }
    if ($plan.Notes) { Set-VM -Name $plan.Name -Notes $plan.Notes -ErrorAction SilentlyContinue }

    $null = Add-UagStageResult -Context $Context -Stage 'NewAppliance.Create' -Status 'Succeeded' `
        -Message "Created Generation $($plan.Generation) VM '$($plan.Name)': $($plan.Cores) vCPU, $($plan.MemoryMb) MB, disk '$($plan.VhdxPath)'."

    # ---- NICs ------------------------------------------------------------
    # New-VM already made the first adapter. Rename it so the adapter order is
    # unambiguous, then add the rest in NIC order, because the appliance maps
    # eth0/eth1/eth2 to the adapters in the order Hyper-V presents them.
    $adapters = @(Get-VMNetworkAdapter -VMName $plan.Name)
    Rename-VMNetworkAdapter -VMNetworkAdapter $adapters[0] -NewName $firstNic.AdapterName -ErrorAction SilentlyContinue

    for ($i = 1; $i -lt $plan.Nic.Count; $i++) {
        $nic = $plan.Nic[$i]
        Add-VMNetworkAdapter -VMName $plan.Name -SwitchName $nic.SwitchName -Name $nic.AdapterName -ErrorAction Stop
    }

    foreach ($nic in $plan.Nic) {
        $adapter = Get-VMNetworkAdapter -VMName $plan.Name -Name $nic.AdapterName -ErrorAction Stop

        if ($nic.MacAddress) {
            Set-VMNetworkAdapter -VMNetworkAdapter $adapter -StaticMacAddress $nic.MacAddress -ErrorAction Stop
        }
        if ($nic.MacSpoofing) {
            Set-VMNetworkAdapter -VMNetworkAdapter $adapter -MacAddressSpoofing On -ErrorAction Stop
        }

        # ---- the VLAN, set before the appliance has ever booted ----
        switch ($nic.VlanMode) {
            'access' {
                Set-VMNetworkAdapterVlan -VMNetworkAdapter $adapter -Access -VlanId $nic.VlanId -ErrorAction Stop
                $null = Add-UagStageResult -Context $Context -Stage "NewAppliance.Vlan$($nic.Index)" -Status 'Succeeded' `
                    -Message "Set access VLAN $($nic.VlanId) on '$($nic.AdapterName)' (switch '$($nic.SwitchName)')."
            }
            'trunk' {
                Set-VMNetworkAdapterVlan -VMNetworkAdapter $adapter -Trunk `
                    -AllowedVlanIdList ($nic.TrunkVlanList -join ',') `
                    -NativeVlanId $nic.NativeVlanId -ErrorAction Stop
                $null = Add-UagStageResult -Context $Context -Stage "NewAppliance.Vlan$($nic.Index)" -Status 'Unverified' `
                    -Message "Set trunk mode on '$($nic.AdapterName)': allowed VLANs $($nic.TrunkVlanList -join ','), native $($nic.NativeVlanId). The appliance must create tagged interfaces itself for this to be useful."
            }
            default {
                Set-VMNetworkAdapterVlan -VMNetworkAdapter $adapter -Untagged -ErrorAction Stop
                $null = Add-UagStageResult -Context $Context -Stage "NewAppliance.Vlan$($nic.Index)" -Status 'Succeeded' `
                    -Message "Left '$($nic.AdapterName)' untagged."
            }
        }
    }

    # ---- read back and assert --------------------------------------------
    $verified = @()
    foreach ($nic in $plan.Nic) {
        $vlan = Get-VMNetworkAdapterVlan -VMName $plan.Name -VMNetworkAdapterName $nic.AdapterName -ErrorAction Stop
        $actualMode = [string]$vlan.OperationMode

        $expectedMode = switch ($nic.VlanMode) { 'access' { 'Access' } 'trunk' { 'Trunk' } default { 'Untagged' } }
        if ($actualMode -ne $expectedMode) {
            throw "VLAN was not applied to '$($nic.AdapterName)': expected mode $expectedMode, Hyper-V reports $actualMode. Do NOT start the appliance; it would boot on the wrong network."
        }
        if ($nic.VlanMode -eq 'access' -and [int]$vlan.AccessVlanId -ne $nic.VlanId) {
            throw "VLAN was not applied to '$($nic.AdapterName)': expected access VLAN $($nic.VlanId), Hyper-V reports $($vlan.AccessVlanId). Do NOT start the appliance."
        }

        $verified += [pscustomobject]@{
            Adapter      = $nic.AdapterName
            Switch       = $nic.SwitchName
            Mode         = $actualMode
            AccessVlanId = $vlan.AccessVlanId
            AllowedVlan  = $vlan.AllowedVlanIdListString
            NativeVlanId = $vlan.NativeVlanId
        }
    }

    $null = Add-UagStageResult -Context $Context -Stage 'NewAppliance.Verify' -Status 'Succeeded' `
        -Message "Read the configuration back: every adapter is on the intended switch with the intended VLAN. VM is stopped and has never booted." `
        -Data @{ Adapters = $verified }

    return [pscustomobject]@{
        PSTypeName = 'Uag.HyperVAppliance'
        Name       = $plan.Name
        VmId       = $vm.VMId
        Adapters   = $verified
        Created    = $true
    }
}

function Start-UagHyperVAppliance {
    <#
    .SYNOPSIS
        Provider stage 'StartAppliance'. Boots the appliance on the VLAN already configured.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory = $true)] $Context)

    $plan = $Context.Discovered['Plan']

    if ($Context.DryRun) {
        $null = Add-UagStageResult -Context $Context -Stage 'StartAppliance' -Status 'Planned' -Message "Would start '$($plan.Name)'."
        return [pscustomobject]@{ PSTypeName = 'Uag.StartResult'; Name = $plan.Name; Executed = $false }
    }

    Start-VM -Name $plan.Name -ErrorAction Stop
    $null = Add-UagStageResult -Context $Context -Stage 'StartAppliance' -Status 'Succeeded' `
        -Message "Started '$($plan.Name)'. The settings are pushed next, over the Hyper-V data exchange channel, once the guest service answers."

    return [pscustomobject]@{ PSTypeName = 'Uag.StartResult'; Name = $plan.Name; Executed = $true }
}

function Set-UagHyperVConfiguration {
    <#
    .SYNOPSIS
        Provider stage 'ApplyConfiguration'. Pushes the UAG settings as Hyper-V Key-Value Pairs.

    .DESCRIPTION
        Unlike cloud-init, the Hyper-V channel only exists once the guest is running and
        its Data Exchange service has started, so this stage runs AFTER StartAppliance.
        The appliance picks the values up during its first-boot configuration.

        The payload is written to a file in a per-user restricted directory, handed to a
        Windows PowerShell 5.1 helper, then overwritten and deleted in a finally block.
        It contains the appliance passwords in clear text.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)] $Context,
        [int] $TimeoutSeconds = 900
    )

    $plan = $Context.Discovered['Plan']
    $seed = $Context.UserData
    if (-not $seed) { throw 'ApplyConfiguration was called without a settings payload. Build one with New-UagUserData.' }

    if ($Context.DryRun) {
        $null = Add-UagStageResult -Context $Context -Stage 'ApplyConfiguration' -Status 'Planned' `
            -Message "Would push $($seed.KeyCount) setting(s) to '$($plan.Name)' as Hyper-V key-value pairs."
        return [pscustomobject]@{ PSTypeName = 'Uag.AppliedConfiguration'; Written = 0; Executed = $false }
    }

    if (-not $seed.PSObject.Properties.Name -contains 'PlainKeys') {
        # The seed object deliberately exposes only redacted keys. For KVP the real
        # values are needed, so they are re-derived from the rendered cloud-config,
        # which is the same ordered key/value list the appliance would have read.
        Write-Verbose 'Deriving the key/value payload from the rendered seed.'
    }

    $items = ConvertFrom-UagCloudConfigPayload -CloudConfig $seed.CloudConfig
    if ($items.Count -eq 0) { throw 'The settings payload is empty.' }

    $workDir = Join-Path (Get-UagDataRoot) ('kvp-' + $Context.JobId)
    $null = New-Item -ItemType Directory -Path $workDir -Force -WhatIf:$false
    Protect-UagDirectory -Path $workDir
    $itemFile = Join-Path $workDir 'kvp.json'

    try {
        $payload = @{ items = @($items | ForEach-Object { @{ name = $_.Name; value = $_.Value } }) }
        [System.IO.File]::WriteAllText($itemFile, ($payload | ConvertTo-Json -Depth 4 -Compress), [System.Text.UTF8Encoding]::new($false))

        $helper = Join-Path (Join-Path $script:UagModuleRoot 'Helpers') 'Set-HyperVKvp.ps1'
        if (-not (Test-Path -LiteralPath $helper)) { throw "Internal error: helper '$helper' is missing from the module." }

        $powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $arguments = @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $helper,
            '-VmName', $plan.Name,
            '-ItemFile', $itemFile,
            '-WaitForKvpServiceSeconds', [string]$TimeoutSeconds
        )

        Write-Host ''
        Write-Host "Pushing $($items.Count) setting(s) to '$($plan.Name)' over the Hyper-V data exchange channel." -ForegroundColor Cyan
        Write-UagLog -Activity 'hyperv:kvp' -Message "Writing $($items.Count) setting(s) to '$($plan.Name)'. Values not logged."

        $proc = Start-Process -FilePath $powershell -ArgumentList $arguments -NoNewWindow -PassThru
        if (-not $proc.WaitForExit(($TimeoutSeconds + 120) * 1000)) {
            try { $proc.Kill($true) } catch { Write-Debug $_.Exception.Message }
            throw "Writing the Hyper-V key-value pairs did not finish in time. The appliance may be partially configured; inspect it before retrying."
        }
        if ($proc.ExitCode -ne 0) {
            throw "Writing the Hyper-V key-value pairs failed (exit $($proc.ExitCode)). The appliance may be partially configured; its own error output is above."
        }

        $null = Add-UagStageResult -Context $Context -Stage 'ApplyConfiguration' -Status 'Succeeded' `
            -Message "Pushed $($items.Count) setting(s) to '$($plan.Name)'. Values over 1000 characters, such as settingsJSON, were split into numbered pairs as the appliance expects."

        return [pscustomobject]@{ PSTypeName = 'Uag.AppliedConfiguration'; Written = $items.Count; Executed = $true }
    }
    finally {
        if (Test-Path -LiteralPath $itemFile) {
            try {
                $length = (Get-Item -LiteralPath $itemFile).Length
                [System.IO.File]::WriteAllBytes($itemFile, (New-Object byte[] $length))
            }
            catch { Write-Debug $_.Exception.Message }
        }
        Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function ConvertFrom-UagCloudConfigPayload {
    <#
    .SYNOPSIS
        Recovers the ordered key/value list from a rendered cloud-config seed.

    .DESCRIPTION
        One payload builder serves every platform, so the Hyper-V provider consumes the
        same New-UagUserData output as Proxmox and simply reads the key/value lines back
        out of the write_files block. That keeps a single source of truth for key names,
        order and emission rules rather than maintaining a second list for KVP.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)]
        [string] $CloudConfig
    )

    $inContent = $false
    foreach ($line in ($CloudConfig -split "`r?`n")) {
        if ($line -match '^\s*content:\s*\|\s*$') { $inContent = $true; continue }
        if (-not $inContent) { continue }
        if ($line -match '^\s{0,5}\S') { break }           # dedented: end of the block
        if ($line -notmatch '^\s{6}([^=]+)=(.*)$') { continue }
        [pscustomobject]@{ Name = $Matches[1].Trim(); Value = $Matches[2] }
    }
}

function Test-UagHyperVHealth {
    <#
    .SYNOPSIS
        Provider stage 'TestHealth'. Reports VM state, the VLAN actually in force, and the Admin UI.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)] $Context,
        [int] $TimeoutSeconds = 600,
        [int] $PollSeconds = 10
    )

    $plan = $Context.Discovered['Plan']
    $checks = [System.Collections.Generic.List[object]]::new()

    if ($Context.DryRun) {
        $null = Add-UagStageResult -Context $Context -Stage 'TestHealth' -Status 'Planned' `
            -Message 'Health checks are skipped in a dry run because no VM was created.'
        return [pscustomobject]@{ PSTypeName = 'Uag.HealthReport'; Appliance = $Context.Appliance; Checks = @(); Healthy = $false; Verified = $false }
    }

    $vm = Get-VM -Name $plan.Name -ErrorAction SilentlyContinue
    $running = ($vm -and $vm.State -eq 'Running')
    $checks.Add([pscustomobject]@{ Check = 'VmRunning'; State = $(if ($running) { 'Pass' } else { 'Fail' }); Detail = if ($vm) { "State $($vm.State), uptime $($vm.Uptime)." } else { "VM '$($plan.Name)' not found." } })

    # The VLAN actually in force, which is the thing this provider exists to get right.
    foreach ($nic in $plan.Nic) {
        $vlan = Get-VMNetworkAdapterVlan -VMName $plan.Name -VMNetworkAdapterName $nic.AdapterName -ErrorAction SilentlyContinue
        if (-not $vlan) {
            $checks.Add([pscustomobject]@{ Check = "Vlan$($nic.Index)"; State = 'Warn'; Detail = "Could not read the VLAN of '$($nic.AdapterName)'." })
            continue
        }
        $detail = switch ([string]$vlan.OperationMode) {
            'Access' { "access VLAN $($vlan.AccessVlanId)" }
            'Trunk' { "trunk, allowed $($vlan.AllowedVlanIdListString), native $($vlan.NativeVlanId)" }
            default { 'untagged' }
        }
        $expected = switch ($nic.VlanMode) { 'access' { 'Access' } 'trunk' { 'Trunk' } default { 'Untagged' } }
        $checks.Add([pscustomobject]@{
                Check  = "Vlan$($nic.Index)"
                State  = $(if ([string]$vlan.OperationMode -eq $expected) { 'Pass' } else { 'Fail' })
                Detail = "'$($nic.AdapterName)' on '$($nic.SwitchName)': $detail."
            })
    }

    # Guest integration services report the addresses the appliance actually has.
    $reported = @()
    if ($running) {
        $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
        while ((Get-Date) -lt $deadline) {
            $reported = @(Get-VMNetworkAdapter -VMName $plan.Name | ForEach-Object { $_.IPAddresses } | Where-Object { $_ -and $_ -notmatch ':' })
            if ($reported.Count -gt 0) { break }
            Start-Sleep -Seconds $PollSeconds
        }
    }
    $checks.Add([pscustomobject]@{
            Check  = 'GuestAddresses'
            State  = $(if ($reported.Count -gt 0) { 'Pass' } else { 'Warn' })
            Detail = if ($reported.Count -gt 0) { "Appliance reports: $($reported -join ', ')" } else { "No address reported through integration services within ${TimeoutSeconds}s. The appliance may still be provisioning." }
        })

    $managementIp = Get-UagSetting -Configuration $Context.Configuration -Section 'General' -Name 'ip0'
    if (-not $managementIp -and $reported.Count -gt 0) { $managementIp = $reported[0] }

    if ($managementIp) {
        $tls = Test-UagManagementEndpoint -HostName $managementIp -Port 9443 -TimeoutSeconds $TimeoutSeconds -PollSeconds $PollSeconds
        $checks.Add([pscustomobject]@{ Check = 'ManagementTlsUp'; State = $(if ($tls.Reachable) { 'Pass' } else { 'Fail' }); Detail = $tls.Detail })
        if ($tls.Certificate) {
            $checks.Add([pscustomobject]@{ Check = 'ManagementCertificate'; State = 'Warn'; Detail = "Subject '$($tls.Certificate.Subject)', expires $($tls.Certificate.NotAfter.ToString('yyyy-MM-dd')). A freshly deployed UAG presents a self-signed certificate; verify its identity before entering credentials." })
        }
    }
    else {
        $checks.Add([pscustomobject]@{ Check = 'ManagementTlsUp'; State = 'Skip'; Detail = 'No management address known.' })
    }

    $checks.Add([pscustomobject]@{
            Check  = 'ProvisioningDone'
            State  = 'Unverified'
            Detail = 'This tool cannot prove UAG finished provisioning. On the appliance console run: supervisorctl status; wc -c /opt/omnissa/gateway/conf/firstboot_error. See docs/lab-validation.md.'
        })

    $failed = @($checks | Where-Object { $_.State -eq 'Fail' })
    $null = Add-UagStageResult -Context $Context -Stage 'TestHealth' `
        -Status $(if ($failed.Count -gt 0) { 'Failed' } else { 'Unverified' }) `
        -Message "$($checks.Count) check(s), $($failed.Count) failed. The VLAN rows report what Hyper-V has in force, not whether the physical uplink carries that VLAN." `
        -Data @{ Checks = $checks.ToArray() }

    return [pscustomobject]@{
        PSTypeName        = 'Uag.HealthReport'
        Appliance         = $Context.Appliance
        Checks            = $checks.ToArray()
        VmRunning         = $running
        ManagementAddress = $managementIp
        Healthy           = ($failed.Count -eq 0)
        Verified          = $false
    }
}

function Remove-UagHyperVOwnedResource {
    <#
    .SYNOPSIS
        Provider stage 'RemoveOwnedResource'. Deletes only the VM and disk this job created.
    #>
    [CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory = $true)] $Context)

    $removed = [System.Collections.Generic.List[object]]::new()

    foreach ($resource in @($Context.Owned)) {
        switch ($resource.Kind) {
            'VirtualMachine' {
                $vmName = [string]$resource.Reference
                if (-not $PSCmdlet.ShouldProcess("Hyper-V VM $vmName", 'Stop and remove')) { continue }
                Stop-VM -Name $vmName -TurnOff -Force -ErrorAction SilentlyContinue
                Remove-VM -Name $vmName -Force -ErrorAction SilentlyContinue -ErrorVariable removeError
                $removed.Add([pscustomobject]@{ Kind = 'VirtualMachine'; Reference = $vmName; Succeeded = (-not $removeError); Detail = "$removeError" })
            }
            'VirtualHardDisk' {
                $path = [string]$resource.Reference
                if (-not $PSCmdlet.ShouldProcess($path, 'Delete the appliance disk')) { continue }
                Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue -ErrorVariable removeError
                $removed.Add([pscustomobject]@{ Kind = 'VirtualHardDisk'; Reference = $path; Succeeded = (-not $removeError); Detail = "$removeError" })
            }
            default {
                Write-Warning "Not removing resource of kind '$($resource.Kind)': this provider only removes VMs and disks it created."
            }
        }
    }

    $null = Add-UagStageResult -Context $Context -Stage 'RemoveOwnedResource' `
        -Status $(if (@($removed | Where-Object { -not $_.Succeeded }).Count -gt 0) { 'Failed' } else { 'Succeeded' }) `
        -Message "Removed $($removed.Count) resource(s) created by job $($Context.JobId). The source image and anything that existed before were left alone."

    return [pscustomobject]@{ PSTypeName = 'Uag.CleanupReport'; JobId = $Context.JobId; Removed = $removed.ToArray() }
}

# ---------------------------------------------------------------------------
# Registration
# ---------------------------------------------------------------------------

Register-UagProvider -Name 'HyperV' -Descriptor @{
    DisplayName      = 'Microsoft Hyper-V (native, with automatic VLAN tagging)'
    Mode             = 'Native'
    Status           = 'Vendor-supported platform, this implementation not yet verified in a lab'
    SupportStatement = 'Hyper-V is a platform Omnissa supports for Unified Access Gateway, and the settings channel used here is the same Hyper-V data exchange (KVP) channel the Omnissa uagdeployhv.ps1 script uses. What is new in this provider is that the VM is created by this project so the VLAN id can be set on every adapter BEFORE the first boot: the Omnissa script sets no VLAN at all. This implementation has not yet been run against a real Hyper-V host, so every stage is declared Untested and needs -AcceptUntested. Set [Orchestrator] hyperVMode=delegated to use the vendor script instead and set VLANs by hand.'
    SectionName      = 'HyperV'
    AutoDetect       = $true
    ImageFormat      = @('vhdx')
    ImageSection     = 'General'
    ImageKey         = 'source'
    ConfigMechanism  = 'Hyper-V Key-Value Pairs (Msvm_VirtualSystemManagementService.AddKvpItems), values over 1000 characters split into numbered pairs'
    Transport        = 'Local Hyper-V PowerShell module, plus WMI through a Windows PowerShell 5.1 helper for the KVP channel'
    VendorShell      = 'powershell'
    RequiredKey      = @()
    PerNicKey        = @()
    Capability       = [ordered]@{
        Connect             = 'Untested'
        DiscoverCapability  = 'Untested'
        TestPrerequisite    = 'Untested'
        StageImageVhdx      = 'Untested'
        ApplyConfiguration  = 'Untested'
        NewAppliance        = 'Untested'
        StartAppliance      = 'Untested'
        GetTaskStatus       = 'NotSupported'
        TestHealth          = 'Untested'
        RemoveOwnedResource = 'Untested'
        MultiNic            = 'Untested'
        Vlan                = 'Untested'
        VlanAccess          = 'Untested'
        VlanTrunk           = 'Untested'
        StaticIPv4          = 'Untested'
        StaticIPv6          = 'NotSupported'
        DhcpIPv4            = 'Untested'
        WhatIf              = 'Implemented'
        Upgrade             = 'NotSupported'
    }
    Connect             = { param($Context) Test-UagHyperVHost -Context $Context }
    DiscoverCapability  = { param($Context) Get-UagHyperVDiscovery -Context $Context }
    GetPlan             = { param($Context) Get-UagHyperVPlan -Context $Context }
    TestPrerequisite    = { param($Context) Test-UagHyperVPrerequisite -Context $Context }
    StageImage          = { param($Context) Copy-UagHyperVImage -Context $Context }
    NewAppliance        = { param($Context) New-UagHyperVAppliance -Context $Context }
    StartAppliance      = { param($Context) Start-UagHyperVAppliance -Context $Context }
    ApplyConfiguration  = { param($Context) Set-UagHyperVConfiguration -Context $Context }
    TestHealth          = { param($Context) Test-UagHyperVHealth -Context $Context }
    RemoveOwnedResource = { param($Context) Remove-UagHyperVOwnedResource -Context $Context }
    NewTarget           = { param($Configuration, $DryRun) $null }
    # Hyper-V inverts the cloud-init order: the data exchange channel only exists once
    # the guest is running, so the settings are pushed after the appliance starts.
    ConfigureAfterStart = $true
    Notes               = @(
        'Run on the Hyper-V host itself, in an elevated session.'
        'VLAN is set with Set-VMNetworkAdapterVlan before the first boot, then read back and asserted. If it did not take effect the deployment stops rather than booting the appliance on the wrong network.'
        '[HyperV] vlan0/vlan1/vlan2 set an access VLAN per NIC. vlanMode<N>=trunk with trunkVlanList<N> is also supported but is only useful if the appliance itself creates tagged interfaces.'
        'A NIC with no vlan<N> is left untagged, exactly as the Omnissa script leaves it.'
        'Switch names come from [HyperV] switch0..2, falling back to the vendor keys [General] netInternet, netManagementNetwork and netBackendNetwork.'
        'Each appliance gets a full copy of the VHDX; there is no shared parent disk.'
        'Set [Orchestrator] hyperVMode=delegated to hand over to uagdeployhv.ps1 instead. That script sets no VLAN.'
    )
}

Register-UagProvider -Name 'HyperVDelegated' -Descriptor @{
    DisplayName      = 'Microsoft Hyper-V (delegated to Omnissa uagdeployhv.ps1, no VLAN support)'
    Mode             = 'Delegated'
    Status           = 'Vendor-supported, not verified by this project'
    SupportStatement = 'Deployment is performed by the Omnissa uagdeployhv.ps1 script, which copies the VHDX, creates the VM and pushes every setting as a Hyper-V Key-Value Pair. That script does NOT configure a VLAN on any adapter, so on a trunked switch you must set the VLAN id by hand in Hyper-V Manager after the appliance has already booted. Use the native HyperV provider if that matters.'
    SectionName      = 'General'
    AutoDetect       = $false
    ImageFormat      = @('vhdx')
    ImageSection     = 'General'
    ImageKey         = 'source'
    ConfigMechanism  = 'Hyper-V Key-Value Pairs, written by the vendor script'
    Transport        = 'Local Hyper-V PowerShell module and WMI'
    VendorShell      = 'powershell'
    RequiredKey      = @('source', 'ds', 'netInternet')
    PerNicKey        = @()
    Capability       = [ordered]@{
        Connect             = 'Delegated'
        DiscoverCapability  = 'NotSupported'
        TestPrerequisite    = 'Implemented'
        ApplyConfiguration  = 'Delegated'
        NewAppliance        = 'Delegated'
        StartAppliance      = 'Delegated'
        GetTaskStatus       = 'NotSupported'
        TestHealth          = 'Implemented'
        RemoveOwnedResource = 'NotSupported'
        MultiNic            = 'Delegated'
        Vlan                = 'NotSupported'
        StaticIPv4          = 'Delegated'
        StaticIPv6          = 'Delegated'
        DhcpIPv4            = 'Delegated'
        WhatIf              = 'Implemented'
        Upgrade             = 'NotSupported'
    }
    TestPrerequisite = { param($Context) Test-UagDelegatedPrerequisite -Context $Context }
    Deploy           = { param($Context, $ExtraArgument) Invoke-UagDelegatedDeployment -Context $Context -ExtraArgument @($ExtraArgument) }
    Notes            = @(
        'This provider sets no VLAN. Set it by hand in Hyper-V Manager, or use the native HyperV provider.'
        'Must run on the Hyper-V host itself, elevated, with the Hyper-V PowerShell module installed.'
        'The vendor script deletes an existing VM with the same name and recreates it.'
    )
}
