<#
    Proxmox VE provider - native, driven entirely over SSH and SCP.

    Omnissa ships no deployment script for Proxmox VE and does not list it as a
    supported platform, so this provider is community work and is labelled
    experimental everywhere it appears. What it automates is the manual procedure that
    this project verified by hand on Proxmox VE 9.2.2 with UAG 26.09.1:

        discover -> preflight -> stage image -> upload seed -> create VM -> boot -> verify

    Every remote action is an 'ssh' command or an 'scp' upload. There is no Proxmox API
    token, no agent on the node and no helper script left behind.

    The platform identification workaround
    --------------------------------------
    A generic KVM guest makes UAG take its AWS initialisation path and provisioning
    fails. The appliance provisions correctly when Proxmox presents the OpenShift DMI
    strings through SMBIOS type 1, because UAG then selects its KubeVirt/OpenShift
    cloud-init path, which matches what a NoCloud seed provides. This is a lab
    workaround for platform detection, not an OpenShift installation, and it must be
    set before the first boot of a never-booted disk.
#>

function Get-UagProxmoxSetting {
    <#
    .SYNOPSIS
        Reads a [Proxmox] setting with a default.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)] $Configuration,
        [Parameter(Mandatory = $true, Position = 0)] [string] $Name,
        [AllowNull()] [string] $Default = $null
    )
    return Get-UagSetting -Configuration $Configuration -Section 'Proxmox' -Name $Name -Default $Default
}

function New-UagProxmoxTargetFromConfiguration {
    <#
    .SYNOPSIS
        Builds the SSH target for a Proxmox node from the [Proxmox] section.

    .DESCRIPTION
        Reads sshHost, sshUser, sshPort, sshIdentityFile, sshKnownHostsFile, sshUseSudo
        and sshTimeoutSeconds. sshHost is mandatory: a tool that guesses which
        hypervisor to talk to is a tool that eventually talks to the wrong one.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)]
        [PSTypeName('Uag.Configuration')] $Configuration,

        [switch] $DryRun,
        [switch] $SkipHostKeyVerification
    )

    $sshHost = Get-UagProxmoxSetting -Configuration $Configuration -Name 'sshHost'
    if (-not $sshHost) {
        throw '[Proxmox] sshHost is required. Set it to the host name or IP address of the Proxmox node, and register its host key once with Register-UagHostKey.'
    }

    $skip = $SkipHostKeyVerification -or
            ((Get-UagProxmoxSetting -Configuration $Configuration -Name 'sshSkipHostKeyVerification' -Default 'false') -eq 'true')

    $params = @{
        HostName       = $sshHost
        UserName       = Get-UagProxmoxSetting -Configuration $Configuration -Name 'sshUser' -Default 'root'
        Port           = [int](Get-UagProxmoxSetting -Configuration $Configuration -Name 'sshPort' -Default '22')
        TimeoutSeconds = [int](Get-UagProxmoxSetting -Configuration $Configuration -Name 'sshTimeoutSeconds' -Default '180')
    }
    $identity = Get-UagProxmoxSetting -Configuration $Configuration -Name 'sshIdentityFile'
    if ($identity) { $params['IdentityFile'] = $identity }
    $knownHosts = Get-UagProxmoxSetting -Configuration $Configuration -Name 'sshKnownHostsFile'
    if ($knownHosts) { $params['KnownHostsFile'] = $knownHosts }
    if ((Get-UagProxmoxSetting -Configuration $Configuration -Name 'sshUseSudo' -Default 'false') -eq 'true') {
        $params['UseSudo'] = $true
    }
    if ($skip) { $params['SkipHostKeyVerification'] = $true }
    if ($DryRun) { $params['DryRun'] = $true }

    return New-UagSshTarget @params
}

function Connect-UagProxmoxNode {
    <#
    .SYNOPSIS
        Provider stage 'Connect'. Verifies the node is reachable and is a Proxmox VE host.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory = $true)] $Context)

    $target = $Context.Target

    $version = Invoke-UagSshCommand -Target $target -Argument @('pveversion')
    $hostname = Invoke-UagSshCommand -Target $target -Argument @('hostname')

    $pveVersion = $version.StdOut.Trim()
    $nodeName = $hostname.StdOut.Trim()

    if ($pveVersion -notmatch 'pve-manager') {
        throw "'$($target.Destination)' did not answer 'pveversion' with a pve-manager string. This does not look like a Proxmox VE node. Got: $pveVersion"
    }

    $declaredNode = Get-UagProxmoxSetting -Configuration $Context.Configuration -Name 'node' -Default $nodeName
    if ($declaredNode -ne $nodeName) {
        Write-Warning "[Proxmox] node='$declaredNode' but the host answered hostname '$nodeName'. VM creation runs locally on the node you connected to, so '$nodeName' is what will be used. Correct the INI or connect to the intended node."
    }

    $null = Add-UagStageResult -Context $Context -Stage 'Connect' -Status 'Succeeded' `
        -Message "Connected to $($target.Destination) ($nodeName, $pveVersion)."

    return @{ Node = $nodeName; PveVersion = $pveVersion }
}

function Get-UagProxmoxDiscovery {
    <#
    .SYNOPSIS
        Provider stage 'DiscoverCapability'. Reads storages, bridges and used VMIDs.

    .DESCRIPTION
        Pure reads, so this runs during a dry run too: a dry run that cannot see the
        node cannot tell you anything useful about whether a deployment would work.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory = $true)] $Context)

    $target = $Context.Target

    # Storage: pvesm status gives usage, storage.cfg gives the content types.
    $storageStatus = Invoke-UagSshCommand -Target $target -Argument @('pvesm', 'status')
    $storageCfg = Invoke-UagSshCommand -Target $target -Argument @('cat', '/etc/pve/storage.cfg')

    $storages = [ordered]@{}
    foreach ($line in ($storageStatus.StdOut -split "`r?`n" | Select-Object -Skip 1)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $f = @($line -split '\s+' | Where-Object { $_ })
        if ($f.Count -lt 6) { continue }
        $storages[$f[0]] = [pscustomobject]@{
            Name         = $f[0]
            Type         = $f[1]
            Active       = ($f[2] -eq 'active')
            TotalBytes   = [int64]$f[3] * 1024
            UsedBytes    = [int64]$f[4] * 1024
            AvailBytes   = [int64]$f[5] * 1024
            ContentTypes = @()
            Path         = $null
        }
    }

    # Parse storage.cfg for content types and the filesystem path of dir storages.
    $currentStorage = $null
    foreach ($line in ($storageCfg.StdOut -split "`r?`n")) {
        if ($line -match '^\s*(\w+):\s*(\S+)\s*$') {
            $currentStorage = $Matches[2]
            continue
        }
        if (-not $currentStorage -or -not $storages.Contains($currentStorage)) { continue }
        if ($line -match '^\s+content\s+(.+)$') {
            $storages[$currentStorage].ContentTypes = @($Matches[1].Trim() -split ',' | ForEach-Object { $_.Trim() })
        }
        elseif ($line -match '^\s+path\s+(.+)$') {
            $storages[$currentStorage].Path = $Matches[1].Trim()
        }
    }

    # Network bridges.
    $links = Invoke-UagSshCommand -Target $target -Argument @('ip', '-br', 'link', 'show', 'type', 'bridge')
    $bridges = @($links.StdOut -split "`r?`n" |
        Where-Object { $_ } |
        ForEach-Object { ($_ -split '\s+')[0] } |
        ForEach-Object { $_ -replace '@.*$', '' } |
        Where-Object { $_ })

    # VMIDs in use across the cluster, plus names so a duplicate name is caught too.
    $resources = Invoke-UagSshCommand -Target $target -AllowFailure `
        -Argument @('pvesh', 'get', '/cluster/resources', '--type', 'vm', '--output-format', 'json')
    $usedVmid = @{}
    $usedName = @{}
    if ($resources.Succeeded -and $resources.StdOut.Trim()) {
        foreach ($vm in (ConvertFrom-Json $resources.StdOut)) {
            $usedVmid[[string]$vm.vmid] = $vm
            if ($vm.PSObject.Properties.Name -contains 'name' -and $vm.name) { $usedName[[string]$vm.name] = $vm }
        }
    }
    else {
        Write-Warning "Could not read /cluster/resources from $($target.Destination). VMID and name collision checks will fall back to 'qm list' on this node only, which does not see other cluster nodes."
        $list = Invoke-UagSshCommand -Target $target -AllowFailure -Argument @('qm', 'list')
        foreach ($line in ($list.StdOut -split "`r?`n" | Select-Object -Skip 1)) {
            $f = @($line -split '\s+' | Where-Object { $_ })
            if ($f.Count -ge 2) { $usedVmid[$f[0]] = $null; $usedName[$f[1]] = $null }
        }
    }

    # Tools the provider relies on.
    $tools = [ordered]@{}
    foreach ($tool in @('qm', 'pvesm', 'pvesh', 'qemu-img', 'sha256sum', 'install', 'tar')) {
        $probe = Invoke-UagSshCommand -Target $target -AllowFailure -Argument @('command', '-v', $tool)
        $tools[$tool] = $probe.Succeeded
    }

    $discovery = @{
        Storage  = $storages
        Bridge   = $bridges
        UsedVmid = $usedVmid
        UsedName = $usedName
        Tool     = $tools
    }

    $null = Add-UagStageResult -Context $Context -Stage 'DiscoverCapability' -Status 'Succeeded' `
        -Message "Found $($storages.Count) storage(s), $($bridges.Count) bridge(s), $($usedVmid.Count) existing VM(s)." `
        -Data @{ Bridges = $bridges; Storages = @($storages.Keys) }

    return $discovery
}

function Get-UagProxmoxPlan {
    <#
    .SYNOPSIS
        Resolves the [Proxmox] section into a concrete, validated VM plan.

    .DESCRIPTION
        Everything the later stages need is decided here, once: VMID, storages, bridges,
        hardware and the snippet volume id. Returning a plan rather than re-reading the
        INI at each stage is what makes the dry run output trustworthy, because the dry
        run and the real run consume the same plan.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory = $true)] $Context)

    $config = $Context.Configuration
    $name = $Context.Appliance
    if (-not $name) { throw '[General] name is required: it becomes the Proxmox VM name.' }
    if ($name -notmatch '^[A-Za-z0-9][A-Za-z0-9-]{0,31}$') {
        throw "[General] name='$name' cannot be used as a Proxmox VM name. Use 1-32 characters, letters, digits and hyphens, starting with a letter or digit."
    }

    $nicCount = Get-UagNicCount (Get-UagSetting -Configuration $config -Section 'General' -Name 'deploymentOption')

    # VMID: explicit, or allocated from the cluster.
    $vmid = Get-UagProxmoxSetting -Configuration $config -Name 'vmid'
    $vmidAuto = (Get-UagProxmoxSetting -Configuration $config -Name 'vmidAuto' -Default 'false') -eq 'true'
    if (-not $vmid) {
        if (-not $vmidAuto) {
            throw '[Proxmox] vmid is required. Set an explicit VMID, or set vmidAuto=true to take the next free one from the cluster.'
        }
        $next = Invoke-UagSshCommand -Target $Context.Target -Argument @('pvesh', 'get', '/cluster/nextid')
        $vmid = $next.StdOut.Trim().Trim('"')
        Write-UagLog -Activity 'proxmox:plan' -Message "Allocated VMID $vmid from /cluster/nextid."
    }
    if ($vmid -notmatch '^\d+$' -or [int]$vmid -lt 100 -or [int]$vmid -gt 999999999) {
        throw "[Proxmox] vmid='$vmid' is not a valid Proxmox VMID. Use an integer between 100 and 999999999."
    }

    $diskStorage = Get-UagProxmoxSetting -Configuration $config -Name 'diskStorage' -Default 'local-lvm'
    $snippetStorage = Get-UagProxmoxSetting -Configuration $config -Name 'snippetStorage' -Default 'local'
    $cloudInitStorage = Get-UagProxmoxSetting -Configuration $config -Name 'cloudInitStorage' -Default $diskStorage

    foreach ($pair in @(@{N = 'diskStorage'; V = $diskStorage }, @{N = 'snippetStorage'; V = $snippetStorage }, @{N = 'cloudInitStorage'; V = $cloudInitStorage })) {
        if ($pair.V -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') {
            throw "[Proxmox] $($pair.N)='$($pair.V)' is not a valid Proxmox storage identifier."
        }
    }

    # NICs.
    $nics = @()
    for ($i = 0; $i -lt $nicCount; $i++) {
        $bridge = Get-UagProxmoxSetting -Configuration $config -Name "bridge$i"
        if (-not $bridge) {
            throw "[Proxmox] bridge$i is required: deploymentOption gives $nicCount NIC(s), so bridge0..bridge$($nicCount - 1) must all be set."
        }
        if ($bridge -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') {
            throw "[Proxmox] bridge$i='$bridge' is not a valid Linux interface name."
        }
        # VLAN. 'tag' is the access VLAN Proxmox puts on the port, which is what an
        # appliance on a trunked bridge needs. 'trunks' additionally passes the listed
        # VLANs through tagged, for a guest that handles tags itself.
        $vlan = Get-UagProxmoxSetting -Configuration $config -Name "vlan$i"
        if ($vlan -and ($vlan -notmatch '^\d+$' -or [int]$vlan -lt 1 -or [int]$vlan -gt 4094)) {
            throw "[Proxmox] vlan$i='$vlan' is not a valid VLAN id (1-4094)."
        }
        $trunks = @()
        $rawTrunks = Get-UagProxmoxSetting -Configuration $config -Name "trunks$i"
        if ($rawTrunks) {
            foreach ($entry in ($rawTrunks -split '[,;]')) {
                $entry = $entry.Trim()
                if (-not $entry) { continue }
                if ($entry -match '^(\d+)-(\d+)$') {
                    $from = [int]$Matches[1]
                    $to = [int]$Matches[2]
                    if ($from -lt 1 -or $to -gt 4094 -or $from -gt $to) {
                        throw "[Proxmox] trunks$i contains an invalid range '$entry'. Use from-to within 1 to 4094."
                    }
                    $trunks += $from..$to
                }
                elseif ($entry -match '^\d+$' -and [int]$entry -ge 1 -and [int]$entry -le 4094) {
                    $trunks += [int]$entry
                }
                else {
                    throw "[Proxmox] trunks$i contains an invalid VLAN id '$entry'. Use ids from 1 to 4094, or a from-to range."
                }
            }
            $trunks = @($trunks | Sort-Object -Unique)
            Write-Warning "[Proxmox] trunks$i passes VLANs $($trunks -join ',') to NIC $i tagged. UAG does not create tagged interfaces from its INI settings, so this only does something useful with custom boot-time commands. Most deployments want vlan$i, an access VLAN, instead."
        }
        $mac = Get-UagProxmoxSetting -Configuration $config -Name "mac$i"
        if ($mac -and $mac -notmatch '^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$') {
            throw "[Proxmox] mac$i='$mac' is not a valid MAC address."
        }
        $nics += [pscustomobject]@{ Index = $i; Bridge = $bridge; Vlan = $vlan; Trunks = $trunks; Mac = $mac }
    }

    $cores = [int](Get-UagProxmoxSetting -Configuration $config -Name 'cores' -Default '2')
    $sockets = [int](Get-UagProxmoxSetting -Configuration $config -Name 'sockets' -Default '1')
    $memory = [int](Get-UagProxmoxSetting -Configuration $config -Name 'memory' -Default '4096')

    # The Omnissa guide requires a minimum of 2 vCPU and 4 GB RAM for UAG.
    if ($cores * $sockets -lt 2) { throw "[Proxmox] cores x sockets = $($cores * $sockets). UAG requires at least 2 vCPU." }
    if ($memory -lt 4096) { throw "[Proxmox] memory=$memory MB. UAG requires at least 4096 MB." }

    $smbios = Get-UagProxmoxSetting -Configuration $config -Name 'smbios1' -Default 'manufacturer=RedHat,product=OpenShift'
    if ((Get-UagProxmoxSetting -Configuration $config -Name 'smbiosEnabled' -Default 'true') -ne 'true') {
        $smbios = $null
        Write-Warning 'SMBIOS platform identification is disabled. In this project''s lab a generic KVM guest took the UAG AWS initialisation path and did NOT provision from the NoCloud seed. Expect provisioning to fail unless your UAG release behaves differently.'
    }
    elseif ($smbios -notmatch 'product=OpenShift') {
        Write-Warning "[Proxmox] smbios1='$smbios' does not contain product=OpenShift. Only the OpenShift identification was verified to make UAG read a NoCloud seed on Proxmox."
    }

    $diskSizeGb = Get-UagProxmoxSetting -Configuration $config -Name 'diskSizeGb'
    if ($diskSizeGb -and ($diskSizeGb -notmatch '^\d+$' -or [int]$diskSizeGb -lt 20)) {
        throw "[Proxmox] diskSizeGb='$diskSizeGb' is invalid. The Omnissa guide states a minimum root disk of 20 GB."
    }

    $snippetFile = "uag-$vmid.yaml"
    $snippetVolume = "${snippetStorage}:snippets/$snippetFile"

    return [pscustomobject]@{
        PSTypeName       = 'Uag.ProxmoxPlan'
        Name             = $name
        Vmid             = [int]$vmid
        Node             = $Context.Discovered['Node']
        DiskStorage      = $diskStorage
        SnippetStorage   = $snippetStorage
        CloudInitStorage = $cloudInitStorage
        SnippetFile      = $snippetFile
        SnippetVolume    = $snippetVolume
        Nic              = $nics
        NicModel         = Get-UagProxmoxSetting -Configuration $config -Name 'nicModel' -Default 'virtio'
        Cores            = $cores
        Sockets          = $sockets
        Memory           = $memory
        Cpu              = Get-UagProxmoxSetting -Configuration $config -Name 'cpu' -Default 'host'
        Bios             = Get-UagProxmoxSetting -Configuration $config -Name 'bios' -Default 'seabios'
        Machine          = Get-UagProxmoxSetting -Configuration $config -Name 'machine'
        ScsiHw           = Get-UagProxmoxSetting -Configuration $config -Name 'scsihw' -Default 'virtio-scsi-single'
        OsType           = Get-UagProxmoxSetting -Configuration $config -Name 'ostype' -Default 'l26'
        Agent            = Get-UagProxmoxSetting -Configuration $config -Name 'agent' -Default '1'
        Smbios1          = $smbios
        DiskSizeGb       = $diskSizeGb
        Pool             = Get-UagProxmoxSetting -Configuration $config -Name 'pool'
        Tags             = Get-UagProxmoxSetting -Configuration $config -Name 'tags'
        OnBoot           = (Get-UagProxmoxSetting -Configuration $config -Name 'startOnBoot' -Default 'false') -eq 'true'
        StartAfterDeploy = (Get-UagProxmoxSetting -Configuration $config -Name 'startAfterDeploy' -Default 'false') -eq 'true'
        Protection       = (Get-UagProxmoxSetting -Configuration $config -Name 'protection' -Default 'false') -eq 'true'
        NicCount         = $nicCount
    }
}

function Test-UagProxmoxPrerequisite {
    <#
    .SYNOPSIS
        Provider stage 'TestPrerequisite'. Checks the plan against what the node actually has.

    .DESCRIPTION
        Returns one row per check so that a dry run reads as a report rather than as a
        single pass/fail. Any Failed row stops the deployment before a single change is
        made on the node.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory = $true)] $Context)

    $plan = $Context.Discovered['Plan']
    $discovery = $Context.Discovered['Discovery']
    $checks = [System.Collections.Generic.List[object]]::new()

    function Add-Check {
        param([string] $Name, [ValidateSet('Pass', 'Fail', 'Warn')][string] $State, [string] $Detail, [string] $Remedy = '')
        $checks.Add([pscustomobject]@{
                PSTypeName = 'Uag.Check'
                Check      = $Name
                State      = $State
                Detail     = $Detail
                Remedy     = $Remedy
            })
    }

    # --- required remote tools ---
    foreach ($tool in @('qm', 'pvesm', 'qemu-img', 'sha256sum', 'install')) {
        if ($discovery.Tool[$tool]) { Add-Check "tool:$tool" 'Pass' "'$tool' is available on the node." }
        else { Add-Check "tool:$tool" 'Fail' "'$tool' was not found on the node." "Confirm you are connected to a Proxmox VE node and that `$PATH includes /usr/sbin." }
    }
    if (-not $discovery.Tool['pvesh']) {
        Add-Check 'tool:pvesh' 'Warn' "'pvesh' was not found; cluster-wide VMID checks are unavailable." 'Cluster-wide duplicate detection falls back to this node only.'
    }

    # --- disk storage ---
    if (-not $discovery.Storage.Contains($plan.DiskStorage)) {
        Add-Check 'storage:disk' 'Fail' "Storage '$($plan.DiskStorage)' does not exist on the node." "Available: $(@($discovery.Storage.Keys) -join ', '). Correct [Proxmox] diskStorage."
    }
    else {
        $store = $discovery.Storage[$plan.DiskStorage]
        if (-not $store.Active) {
            Add-Check 'storage:disk' 'Fail' "Storage '$($plan.DiskStorage)' is not active." 'Bring the storage online in Datacenter > Storage.'
        }
        elseif ($store.ContentTypes.Count -gt 0 -and 'images' -notin $store.ContentTypes) {
            Add-Check 'storage:disk' 'Fail' "Storage '$($plan.DiskStorage)' does not allow the 'images' content type (declares: $($store.ContentTypes -join ', '))." "Add 'images' in Datacenter > Storage > $($plan.DiskStorage), keeping the existing content types."
        }
        else {
            $neededGb = if ($plan.DiskSizeGb) { [int]$plan.DiskSizeGb } else { 20 }
            $availGb = [math]::Round($store.AvailBytes / 1GB, 1)
            if ($store.AvailBytes -lt ($neededGb * 1GB)) {
                Add-Check 'storage:disk' 'Fail' "Storage '$($plan.DiskStorage)' has $availGb GB free; the appliance disk needs about $neededGb GB." 'Free space or choose another storage.'
            }
            else {
                Add-Check 'storage:disk' 'Pass' "Storage '$($plan.DiskStorage)' ($($store.Type)) is active with $availGb GB free."
            }
        }
    }

    # --- snippet storage: the one setting that most often blocks a first run ---
    if (-not $discovery.Storage.Contains($plan.SnippetStorage)) {
        Add-Check 'storage:snippets' 'Fail' "Storage '$($plan.SnippetStorage)' does not exist on the node." "Available: $(@($discovery.Storage.Keys) -join ', '). Correct [Proxmox] snippetStorage."
    }
    else {
        $store = $discovery.Storage[$plan.SnippetStorage]
        if ('snippets' -notin $store.ContentTypes) {
            $withSnippets = (@($store.ContentTypes) + 'snippets') -join ','
            Add-Check 'storage:snippets' 'Fail' "Storage '$($plan.SnippetStorage)' does not allow the 'snippets' content type (declares: $($store.ContentTypes -join ', '))." "Run on the node, preserving the existing types: pvesm set $($plan.SnippetStorage) --content $withSnippets"
        }
        elseif ($store.Type -ne 'dir') {
            Add-Check 'storage:snippets' 'Warn' "Storage '$($plan.SnippetStorage)' is of type '$($store.Type)'. Snippets normally live on a directory storage." 'Verify that pvesm path resolves the snippet to a real file.'
        }
        else {
            Add-Check 'storage:snippets' 'Pass' "Storage '$($plan.SnippetStorage)' allows snippets at '$($store.Path)'."
        }
    }

    # --- cloud-init drive storage ---
    if (-not $discovery.Storage.Contains($plan.CloudInitStorage)) {
        Add-Check 'storage:cloudinit' 'Fail' "Storage '$($plan.CloudInitStorage)' does not exist on the node." 'Correct [Proxmox] cloudInitStorage.'
    }
    else {
        Add-Check 'storage:cloudinit' 'Pass' "Cloud-init drive will be created on '$($plan.CloudInitStorage)'."
    }

    # --- bridges ---
    foreach ($nic in $plan.Nic) {
        if ($nic.Bridge -in $discovery.Bridge) {
            $vlanText = if ($nic.Vlan) { " (VLAN $($nic.Vlan))" } else { '' }
            Add-Check "network:net$($nic.Index)" 'Pass' "Bridge '$($nic.Bridge)'$vlanText exists."
        }
        else {
            Add-Check "network:net$($nic.Index)" 'Fail' "Bridge '$($nic.Bridge)' does not exist on the node." "Available: $($discovery.Bridge -join ', '). Create it under Node > System > Network, or correct [Proxmox] bridge$($nic.Index)."
        }
    }

    # --- VMID and name collisions ---
    if ($discovery.UsedVmid.ContainsKey([string]$plan.Vmid)) {
        Add-Check 'vmid' 'Fail' "VMID $($plan.Vmid) is already in use." 'This provider never overwrites an existing VM. Choose a free VMID or set [Proxmox] vmidAuto=true.'
    }
    else {
        Add-Check 'vmid' 'Pass' "VMID $($plan.Vmid) is free."
    }

    if ($discovery.UsedName.ContainsKey([string]$plan.Name)) {
        Add-Check 'name' 'Warn' "A VM named '$($plan.Name)' already exists. Proxmox allows duplicate names; you will have two VMs you cannot tell apart." 'Use a unique [General] name.'
    }
    else {
        Add-Check 'name' 'Pass' "VM name '$($plan.Name)' is not in use."
    }

    # --- network addressing uniqueness inside this configuration ---
    $addresses = @()
    for ($i = 0; $i -lt $plan.NicCount; $i++) {
        $ip = Get-UagSetting -Configuration $Context.Configuration -Section 'General' -Name "ip$i"
        if ($ip) { $addresses += $ip }
    }
    $duplicate = $addresses | Group-Object | Where-Object { $_.Count -gt 1 }
    if ($duplicate) {
        Add-Check 'addressing' 'Fail' "The same IPv4 address is assigned to more than one NIC: $(($duplicate.Name) -join ', ')." 'Give each NIC a distinct address.'
    }
    elseif ($addresses.Count -gt 0) {
        Add-Check 'addressing' 'Pass' "Static addresses: $($addresses -join ', '). This tool cannot prove they are free on the wire; verify before boot."
    }
    else {
        Add-Check 'addressing' 'Pass' 'All NICs use DHCPV4.'
    }

    # --- the seed itself ---
    if ($Context.UserData) {
        if ($Context.UserData.HasSettingsJson) {
            Add-Check 'seed' 'Pass' "Seed built with settingsJSON, $($Context.UserData.KeyCount) key(s), sha256 $($Context.UserData.Sha256.Substring(0,16))..."
        }
        else {
            Add-Check 'seed' 'Warn' "Seed has no settingsJSON: no edge services, certificates or authentication methods will be configured." 'Supply the vendor module, or configure those in the Admin UI after first boot.'
        }
    }
    else {
        Add-Check 'seed' 'Fail' 'No cloud-init seed was supplied to the provider.' 'Build one with New-UagUserData.'
    }

    $failed = @($checks | Where-Object { $_.State -eq 'Fail' })
    $warned = @($checks | Where-Object { $_.State -eq 'Warn' })

    $status = if ($failed.Count -gt 0) { 'Failed' } elseif ($warned.Count -gt 0) { 'Unverified' } else { 'Succeeded' }
    $null = Add-UagStageResult -Context $Context -Stage 'TestPrerequisite' -Status $status `
        -Message "$($checks.Count) check(s): $($failed.Count) failed, $($warned.Count) warning(s)." `
        -Data @{ Checks = $checks.ToArray() }

    return [pscustomobject]@{
        PSTypeName = 'Uag.PreflightReport'
        Appliance  = $Context.Appliance
        Provider   = 'Proxmox'
        Vmid       = $plan.Vmid
        Checks     = $checks.ToArray()
        Failed     = $failed.Count
        Warnings   = $warned.Count
        Passed     = ($failed.Count -eq 0)
    }
}

function Import-UagProxmoxImage {
    <#
    .SYNOPSIS
        Provider stage 'StageImage'. Puts a usable QCOW2 on the node, idempotently.

    .DESCRIPTION
        Driven by the [Import] section. The flow is:

          remoteImage set        -> verify it exists, use it, upload nothing
          image already staged   -> compare SHA-256, skip the upload when it matches
          otherwise              -> scp the local file into the staging directory
          source is .vmdk/.ova   -> convert to QCOW2 on the node with qemu-img

        The staged image is never executed and never modified: 'qm set --import-from'
        copies it into the VM's own disk.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory = $true)] $Context)

    $config = $Context.Configuration
    $target = $Context.Target

    $get = { param($n, $d) Get-UagSetting -Configuration $config -Section 'Import' -Name $n -Default $d }

    $stagingDir = & $get 'stagingDir' '/root/uag-images'
    if (-not $stagingDir.StartsWith('/')) { throw "[Import] stagingDir must be an absolute path on the node, got '$stagingDir'." }

    $remoteImage = & $get 'remoteImage' $null
    $source = & $get 'source' $null
    $expectedSha = (& $get 'sha256' $null)
    $verify = ((& $get 'verifyChecksum' 'true') -eq 'true')
    $reuse = ((& $get 'reuseIfPresent' 'true') -eq 'true')
    $convertOnNode = ((& $get 'convertOnNode' 'true') -eq 'true')
    $keepStaged = ((& $get 'keepStaged' 'true') -eq 'true')
    $uploadTimeout = [int](& $get 'uploadTimeoutSeconds' '3600')

    if ($expectedSha) {
        $expectedSha = $expectedSha.Trim().ToUpperInvariant()
        if ($expectedSha -notmatch '^[0-9A-F]{64}$') {
            throw "[Import] sha256 must be 64 hexadecimal characters, got '$expectedSha'."
        }
    }

    # ---- Case 1: the image is already on the node -------------------------------
    if ($remoteImage) {
        if (-not $remoteImage.StartsWith('/')) { throw "[Import] remoteImage must be an absolute path on the node, got '$remoteImage'." }
        $probe = Invoke-UagSshCommand -Target $target -AllowFailure -Argument @('test', '-f', $remoteImage)
        if (-not $probe.Succeeded) {
            throw "[Import] remoteImage '$remoteImage' does not exist on $($target.Destination)."
        }
        $info = Get-UagProxmoxImageInfo -Target $target -RemotePath $remoteImage
        if ($expectedSha) {
            $actual = Get-UagRemoteFileHash -Target $target -RemotePath $remoteImage -TimeoutSeconds $uploadTimeout
            if ($actual -ne $expectedSha) {
                throw "[Import] sha256 mismatch for '$remoteImage'. Expected $expectedSha, node reports $actual. Refusing to deploy an image that is not the one you declared."
            }
        }
        $null = Add-UagStageResult -Context $Context -Stage 'StageImage' -Status 'Skipped' `
            -Message "Using the image already on the node: '$remoteImage' ($($info.Format), $([math]::Round($info.VirtualSizeBytes / 1GB, 1)) GB virtual). Nothing uploaded."
        return [pscustomobject]@{
            PSTypeName = 'Uag.StagedImage'
            RemotePath = $remoteImage
            Format     = $info.Format
            Uploaded   = $false
            Converted  = $false
            Sha256     = $expectedSha
        }
    }

    if (-not $source) {
        throw '[Import] needs either source (a local image file) or remoteImage (an absolute path on the node). See docs/ini-reference.md for the [Import] section.'
    }

    # ---- Resolve and inspect the local source -----------------------------------
    # source may be a path or the name of an image registered with Register-UagImage.
    $localPath = Resolve-UagImagePath -Source $source
    $localItem = Get-Item -LiteralPath $localPath
    $extension = $localItem.Extension.ToLowerInvariant()

    $declaredFormat = (& $get 'format' $null)
    $format = if ($declaredFormat) { $declaredFormat.ToLowerInvariant() } else { $extension.TrimStart('.') }
    if ($format -notin @('qcow2', 'vmdk', 'ova')) {
        throw "[Import] format '$format' is not supported. Proxmox needs QCOW2; this provider can also convert a .vmdk, or extract one from a .ova, on the node. Use the UAG QCOW2 image where possible."
    }

    Write-UagLog -Activity 'proxmox:stage-image' -Message "Local source '$($localItem.Name)' ($([math]::Round($localItem.Length / 1GB, 2)) GB, format $format)."

    # ---- Local checksum ---------------------------------------------------------
    $localSha = $null
    if ($verify -or $reuse) {
        Write-Host "Hashing '$($localItem.Name)' ($([math]::Round($localItem.Length / 1GB, 2)) GB). This reads the whole file once." -ForegroundColor DarkGray
        $localSha = (Get-FileHash -LiteralPath $localPath -Algorithm SHA256).Hash.ToUpperInvariant()
    }
    if ($expectedSha) {
        if ($localSha -ne $expectedSha) {
            throw "[Import] sha256 mismatch for '$localPath'. Expected $expectedSha, computed $localSha. The file is not the one you declared; do not deploy it."
        }
        Write-Host "Checksum verified against the value you supplied in [Import] sha256." -ForegroundColor Green
    }
    elseif ($localSha) {
        Write-Warning "No [Import] sha256 was supplied, so '$localSha' is a locally calculated digest and is NOT vendor-verified. Add the Omnissa-published checksum to [Import] sha256 to make this a real integrity check."
    }

    # ---- Upload ------------------------------------------------------------------
    $uploadName = $localItem.Name
    $remoteUpload = "$stagingDir/$uploadName"
    $uploaded = $false

    if ($reuse) {
        $existingSha = Get-UagRemoteFileHash -Target $target -RemotePath $remoteUpload -TimeoutSeconds $uploadTimeout
        if ($existingSha -and $localSha -and $existingSha -eq $localSha) {
            Write-Host "'$uploadName' is already on the node with a matching SHA-256. Skipping the upload." -ForegroundColor Green
            Write-UagLog -Activity 'proxmox:stage-image' -Message "Reusing '$remoteUpload' (sha256 matches)."
        }
        elseif ($existingSha) {
            throw "'$remoteUpload' already exists on the node but its SHA-256 ($existingSha) differs from the local file ($localSha). Remove or rename the remote file, or point [Import] stagingDir somewhere else. This provider will not overwrite an image it did not put there."
        }
        else {
            $copy = Copy-UagFileToTarget -Target $target -LiteralPath $localPath -Destination $remoteUpload -Mode '600' -TimeoutSeconds $uploadTimeout
            $uploaded = $copy.Executed
        }
    }
    else {
        $copy = Copy-UagFileToTarget -Target $target -LiteralPath $localPath -Destination $remoteUpload -Mode '600' -TimeoutSeconds $uploadTimeout
        $uploaded = $copy.Executed
    }

    if ($target.DryRun) {
        $null = Add-UagStageResult -Context $Context -Stage 'StageImage' -Status 'Planned' `
            -Message "Would stage '$uploadName' to '$remoteUpload' (format $format)$(if ($format -ne 'qcow2') { ' and convert it to QCOW2 on the node' })."
        return [pscustomobject]@{
            PSTypeName = 'Uag.StagedImage'
            RemotePath = if ($format -eq 'qcow2') { $remoteUpload } else { "$stagingDir/$([System.IO.Path]::GetFileNameWithoutExtension($uploadName)).qcow2" }
            Format     = 'qcow2'
            Uploaded   = $false
            Converted  = ($format -ne 'qcow2')
            Sha256     = $localSha
        }
    }

    # ---- Verify the upload landed intact ----------------------------------------
    if ($uploaded -and $verify -and $localSha) {
        $remoteSha = Get-UagRemoteFileHash -Target $target -RemotePath $remoteUpload -TimeoutSeconds $uploadTimeout
        if ($remoteSha -ne $localSha) {
            throw "The uploaded image does not match the local file: local $localSha, node $remoteSha. The transfer was corrupted; do not deploy it."
        }
        Write-Host 'Upload verified: the node reports the same SHA-256 as the local file.' -ForegroundColor Green
    }

    # ---- Convert to QCOW2 on the node when needed -------------------------------
    $qcow2Path = $remoteUpload
    $converted = $false

    if ($format -eq 'ova') {
        Assert-UagCapability -Provider $Context.Provider -Capability 'ImportOva' -AcceptUntested:$Context.AcceptUntested
        $extractDir = "$stagingDir/$([System.IO.Path]::GetFileNameWithoutExtension($uploadName))-ova"
        $null = Invoke-UagSshCommand -Target $target -Mutating -Argument @('install', '-d', '-m', '700', $extractDir)
        $null = Invoke-UagSshCommand -Target $target -Mutating -TimeoutSeconds $uploadTimeout `
            -Argument @('tar', '-xf', $remoteUpload, '-C', $extractDir)
        $found = Invoke-UagSshCommand -Target $target -Command "find $(ConvertTo-UagShellArgument $extractDir) -maxdepth 1 -name '*.vmdk' -print"
        $vmdks = @($found.StdOut -split "`r?`n" | Where-Object { $_ })
        if ($vmdks.Count -ne 1) {
            throw "Expected exactly one .vmdk inside '$uploadName', found $($vmdks.Count). Extract the disk yourself and point [Import] source at the .vmdk or, preferably, use the UAG QCOW2 image."
        }
        $remoteUpload = $vmdks[0]
        $format = 'vmdk'
    }

    if ($format -eq 'vmdk') {
        Assert-UagCapability -Provider $Context.Provider -Capability 'ConvertVmdk' -AcceptUntested:$Context.AcceptUntested
        if (-not $convertOnNode) {
            throw "[Import] source is a .vmdk but convertOnNode=false. Either set convertOnNode=true, or convert it to QCOW2 yourself with 'qemu-img convert -f vmdk -O qcow2'."
        }
        $qcow2Path = "$stagingDir/$([System.IO.Path]::GetFileNameWithoutExtension($remoteUpload)).qcow2"
        Write-Host "Converting to QCOW2 on the node. This can take several minutes." -ForegroundColor DarkGray
        $null = Invoke-UagSshCommand -Target $target -Mutating -TimeoutSeconds $uploadTimeout `
            -Argument @('qemu-img', 'convert', '-p', '-f', 'vmdk', '-O', 'qcow2', $remoteUpload, $qcow2Path)
        $null = Invoke-UagSshCommand -Target $target -Mutating -Argument @('chmod', '600', $qcow2Path)
        $converted = $true
    }

    # ---- Validate the final QCOW2 ------------------------------------------------
    $info = Get-UagProxmoxImageInfo -Target $target -RemotePath $qcow2Path
    if ($info.Format -ne 'qcow2') {
        throw "'$qcow2Path' reports format '$($info.Format)', not qcow2."
    }
    if ($info.BackingFile) {
        throw "'$qcow2Path' has a backing file ('$($info.BackingFile)'). Only a standalone QCOW2 can be imported; a differencing image would deploy an incomplete disk."
    }

    if (-not $keepStaged -and $converted) {
        $null = Invoke-UagSshCommand -Target $target -Mutating -AllowFailure -Argument @('rm', '-f', $remoteUpload)
    }

    $null = Add-UagStageResult -Context $Context -Stage 'StageImage' -Status 'Succeeded' `
        -Message "Image ready at '$qcow2Path' ($([math]::Round($info.VirtualSizeBytes / 1GB, 1)) GB virtual, $([math]::Round($info.ActualSizeBytes / 1GB, 2)) GB on disk). Uploaded: $uploaded, converted: $converted." `
        -Data @{ RemotePath = $qcow2Path; Sha256 = $localSha }

    return [pscustomobject]@{
        PSTypeName = 'Uag.StagedImage'
        RemotePath = $qcow2Path
        Format     = 'qcow2'
        Uploaded   = $uploaded
        Converted  = $converted
        Sha256     = $localSha
    }
}

function Get-UagProxmoxImageInfo {
    <#
    .SYNOPSIS
        Reads 'qemu-img info' for a remote image.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)] $Target,
        [Parameter(Mandatory = $true)] [string] $RemotePath
    )

    if ($Target.DryRun) {
        $probe = Invoke-UagSshCommand -Target $Target -AllowFailure -Argument @('test', '-f', $RemotePath)
        if (-not $probe.Succeeded) {
            return [pscustomobject]@{ PSTypeName = 'Uag.ImageInfo'; Format = 'qcow2'; VirtualSizeBytes = 0; ActualSizeBytes = 0; BackingFile = $null; Inspected = $false }
        }
    }

    $result = Invoke-UagSshCommand -Target $Target -Argument @('qemu-img', 'info', '--output=json', $RemotePath)
    $json = ConvertFrom-Json $result.StdOut

    return [pscustomobject]@{
        PSTypeName       = 'Uag.ImageInfo'
        Format           = $json.format
        VirtualSizeBytes = [int64]$json.'virtual-size'
        ActualSizeBytes  = [int64]$json.'actual-size'
        BackingFile      = if ($json.PSObject.Properties.Name -contains 'backing-filename') { $json.'backing-filename' } else { $null }
        Inspected        = $true
    }
}

function Set-UagProxmoxConfiguration {
    <#
    .SYNOPSIS
        Provider stage 'ApplyConfiguration'. Uploads the cloud-init seed as a Proxmox snippet.

    .DESCRIPTION
        The seed carries the appliance root and admin passwords in clear text and may
        carry TLS private keys, so it is written locally into a per-user restricted
        directory, uploaded with mode 600, and deleted locally in a finally block. The
        snippet must exist on the node before 'qm set --cicustom' references it.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory = $true)] $Context)

    $target = $Context.Target
    $plan = $Context.Discovered['Plan']
    $seed = $Context.UserData
    if (-not $seed) { throw 'ApplyConfiguration was called without a cloud-init seed. Build one with New-UagUserData.' }

    # Resolve the node-side filesystem path of the snippet volume.
    $pathResult = Invoke-UagSshCommand -Target $target -AllowFailure -Argument @('pvesm', 'path', $plan.SnippetVolume)
    if (-not $pathResult.Succeeded) {
        # pvesm path fails when the volume does not exist yet on some storage types, so
        # fall back to the directory recorded during discovery.
        $store = $Context.Discovered['Discovery'].Storage[$plan.SnippetStorage]
        if (-not $store -or -not $store.Path) {
            throw "Could not resolve the node path for '$($plan.SnippetVolume)' and storage '$($plan.SnippetStorage)' does not declare a path. Confirm it is a directory storage with the 'snippets' content type."
        }
        $remoteSnippet = "$($store.Path)/snippets/$($plan.SnippetFile)"
    }
    else {
        $remoteSnippet = $pathResult.StdOut.Trim()
    }

    $workDir = Join-Path (Get-UagDataRoot) ('seed-' + $Context.JobId)
    $null = New-Item -ItemType Directory -Path $workDir -Force -WhatIf:$false
    Protect-UagDirectory -Path $workDir
    $localSeed = Join-Path $workDir $plan.SnippetFile

    try {
        [System.IO.File]::WriteAllText($localSeed, $seed.CloudConfig, [System.Text.UTF8Encoding]::new($false))
        if (-not $IsWindows) { & chmod 600 $localSeed }

        $copy = Copy-UagFileToTarget -Target $target -LiteralPath $localSeed -Destination $remoteSnippet -Mode '600'

        if (-not $target.DryRun) {
            # Confirm the node has exactly the bytes we generated. A seed that differs
            # from what was reviewed is a seed nobody has reviewed.
            $remoteSha = Get-UagRemoteFileHash -Target $target -RemotePath $remoteSnippet
            $localRaw = (Get-FileHash -LiteralPath $localSeed -Algorithm SHA256).Hash.ToUpperInvariant()
            if ($remoteSha -ne $localRaw) {
                throw "The uploaded seed does not match the generated file (local $localRaw, node $remoteSha). Not continuing with an unverified seed."
            }
        }

        $Context.Owned.Add([pscustomobject]@{ Kind = 'Snippet'; Reference = $remoteSnippet; Volume = $plan.SnippetVolume })

        $status = if ($copy.Executed) { 'Succeeded' } else { 'Planned' }
        $null = Add-UagStageResult -Context $Context -Stage 'ApplyConfiguration' -Status $status `
            -Message "Seed ($($seed.KeyCount) key(s), sha256 $($seed.Sha256.Substring(0, 16))...) placed at '$remoteSnippet' with mode 600, referenced as '$($plan.SnippetVolume)'." `
            -Data @{ RemotePath = $remoteSnippet; Volume = $plan.SnippetVolume }

        return [pscustomobject]@{
            PSTypeName = 'Uag.AppliedConfiguration'
            RemotePath = $remoteSnippet
            Volume     = $plan.SnippetVolume
            Sha256     = $seed.Sha256
            Executed   = $copy.Executed
        }
    }
    finally {
        if (Test-Path -LiteralPath $localSeed) {
            try {
                $length = (Get-Item -LiteralPath $localSeed).Length
                [System.IO.File]::WriteAllBytes($localSeed, (New-Object byte[] $length))
            }
            catch { Write-Debug $_.Exception.Message }
        }
        Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function New-UagProxmoxAppliance {
    <#
    .SYNOPSIS
        Provider stage 'NewAppliance'. Creates the VM, imports the disk and attaches the NoCloud seed.

    .DESCRIPTION
        Reproduces the command sequence verified by hand in this project's lab:

            qm create  <vmid> ... --smbios1 manufacturer=RedHat,product=OpenShift
            qm set     <vmid> --scsi0 <storage>:0,import-from=<qcow2>
            qm set     <vmid> --ide2 <storage>:cloudinit --citype nocloud
                              --cicustom user=<snippet> --boot order=scsi0
            qm cloudinit update <vmid>

        The VM is left stopped. Starting it is a separate stage, so there is a point at
        which you can read 'qm config' before the disk is ever booted - which matters,
        because the SMBIOS identification and the seed must both be right on the FIRST
        boot of a never-booted disk.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory = $true)] $Context)

    $target = $Context.Target
    $plan = $Context.Discovered['Plan']
    $image = $Context.Discovered['Image']
    $vmid = [string]$plan.Vmid

    # Fail closed on an existing VMID, even though preflight already checked: time
    # passes between preflight and create, and this provider must never overwrite a VM.
    $exists = Invoke-UagSshCommand -Target $target -AllowFailure -Argument @('qm', 'config', $vmid)
    if ($exists.Succeeded) {
        throw "VMID $vmid now exists on the node. This provider never overwrites an existing VM. Choose another VMID."
    }

    $create = [System.Collections.Generic.List[string]]::new()
    $create.AddRange([string[]]@('qm', 'create', $vmid, '--name', $plan.Name))
    $create.AddRange([string[]]@('--cores', [string]$plan.Cores, '--sockets', [string]$plan.Sockets, '--memory', [string]$plan.Memory))
    $create.AddRange([string[]]@('--cpu', $plan.Cpu, '--bios', $plan.Bios, '--scsihw', $plan.ScsiHw, '--ostype', $plan.OsType))
    $create.AddRange([string[]]@('--agent', [string]$plan.Agent))
    if ($plan.Machine) { $create.AddRange([string[]]@('--machine', $plan.Machine)) }
    if ($plan.Smbios1) { $create.AddRange([string[]]@('--smbios1', $plan.Smbios1)) }
    if ($plan.Pool) { $create.AddRange([string[]]@('--pool', $plan.Pool)) }
    if ($plan.Tags) { $create.AddRange([string[]]@('--tags', $plan.Tags)) }
    if ($plan.OnBoot) { $create.AddRange([string[]]@('--onboot', '1')) }

    foreach ($nic in $plan.Nic) {
        $spec = "$($plan.NicModel)"
        if ($nic.Mac) { $spec = "$($plan.NicModel)=$($nic.Mac)" }
        $spec += ",bridge=$($nic.Bridge)"
        if ($nic.Vlan) { $spec += ",tag=$($nic.Vlan)" }
        if (@($nic.Trunks).Count -gt 0) { $spec += ",trunks=$(@($nic.Trunks) -join ';')" }
        $create.AddRange([string[]]@("--net$($nic.Index)", $spec))
    }

    $createResult = Invoke-UagSshCommand -Target $target -Mutating -Argument $create.ToArray()
    if ($createResult.Executed) {
        $Context.Owned.Add([pscustomobject]@{ Kind = 'VirtualMachine'; Reference = $vmid; Node = $plan.Node })
    }
    $null = Add-UagStageResult -Context $Context -Stage 'NewAppliance.Create' `
        -Status $(if ($createResult.Executed) { 'Succeeded' } else { 'Planned' }) `
        -Message "VM $vmid '$($plan.Name)': $($plan.Cores)x$($plan.Sockets) vCPU, $($plan.Memory) MB, $($plan.Nic.Count) NIC(s), SMBIOS '$($plan.Smbios1)'." `
        -TaskId (Get-UagProxmoxUpid -Text "$($createResult.StdOut)$($createResult.StdErr)")

    # Import the disk. This copies the staged QCOW2 into the VM's own volume; the
    # staged file is only read.
    $importSpec = "$($plan.DiskStorage):0,import-from=$($image.RemotePath)"
    $importResult = Invoke-UagSshCommand -Target $target -Mutating -TimeoutSeconds 3600 `
        -Argument @('qm', 'set', $vmid, '--scsi0', $importSpec)
    $null = Add-UagStageResult -Context $Context -Stage 'NewAppliance.ImportDisk' `
        -Status $(if ($importResult.Executed) { 'Succeeded' } else { 'Planned' }) `
        -Message "Imported '$($image.RemotePath)' as scsi0 on '$($plan.DiskStorage)'." `
        -TaskId (Get-UagProxmoxUpid -Text "$($importResult.StdOut)$($importResult.StdErr)")

    # Optional disk growth. Declared Untested: the verified lab run used the image size.
    if ($plan.DiskSizeGb) {
        Assert-UagCapability -Provider $Context.Provider -Capability 'ResizeDisk' -AcceptUntested:$Context.AcceptUntested
        $resize = Invoke-UagSshCommand -Target $target -Mutating -AllowFailure -TimeoutSeconds 1800 `
            -Argument @('qm', 'disk', 'resize', $vmid, 'scsi0', "$($plan.DiskSizeGb)G")
        $null = Add-UagStageResult -Context $Context -Stage 'NewAppliance.ResizeDisk' `
            -Status $(if (-not $resize.Executed) { 'Planned' } elseif ($resize.Succeeded) { 'Unverified' } else { 'Failed' }) `
            -Message "Resize scsi0 to $($plan.DiskSizeGb) GB. UAG grows its own filesystem only if its first-boot logic does so; this project has not verified that."
    }

    # Cloud-init drive and the NoCloud seed.
    $ciResult = Invoke-UagSshCommand -Target $target -Mutating -Argument @(
        'qm', 'set', $vmid,
        '--ide2', "$($plan.CloudInitStorage):cloudinit",
        '--citype', 'nocloud',
        '--cicustom', "user=$($plan.SnippetVolume)",
        '--boot', 'order=scsi0')
    $null = Add-UagStageResult -Context $Context -Stage 'NewAppliance.AttachSeed' `
        -Status $(if ($ciResult.Executed) { 'Succeeded' } else { 'Planned' }) `
        -Message "Attached NoCloud cloud-init drive on '$($plan.CloudInitStorage)' with cicustom user=$($plan.SnippetVolume); boot order scsi0."

    $updateResult = Invoke-UagSshCommand -Target $target -Mutating -Argument @('qm', 'cloudinit', 'update', $vmid)
    $null = Add-UagStageResult -Context $Context -Stage 'NewAppliance.RegenerateSeed' `
        -Status $(if ($updateResult.Executed) { 'Succeeded' } else { 'Planned' }) `
        -Message 'Regenerated the NoCloud seed image from the snippet.'

    if ($plan.Protection) {
        $null = Invoke-UagSshCommand -Target $target -Mutating -AllowFailure -Argument @('qm', 'set', $vmid, '--protection', '1')
    }

    # Read the configuration back and assert the two things that must be right before
    # the first boot.
    $verified = $null
    if (-not $target.DryRun) {
        $configResult = Invoke-UagSshCommand -Target $target -Argument @('qm', 'config', $vmid)
        $verified = $configResult.StdOut

        if ($plan.Smbios1) {
            $wantedProduct = ([regex]::Match($plan.Smbios1, 'product=([^,]+)')).Groups[1].Value
            if ($verified -notmatch "(?m)^smbios1:.*product=$([regex]::Escape($wantedProduct))") {
                throw "VM $vmid was created but 'qm config' does not report smbios1 with product=$wantedProduct. UAG would take the wrong initialisation path on first boot. Inspect 'qm config $vmid' and do NOT start the VM."
            }
        }
        if ($verified -notmatch "(?m)^ide2:.*cloudinit") {
            throw "VM $vmid was created but 'qm config' does not report a cloud-init drive on ide2. The appliance would boot with no settings. Inspect 'qm config $vmid' and do NOT start the VM."
        }
        if ($verified -notmatch "(?m)^cicustom:.*user=") {
            throw "VM $vmid was created but 'qm config' does not report a cicustom user snippet. Inspect 'qm config $vmid' and do NOT start the VM."
        }

        # Assert the VLAN tagging that was asked for. Booting an appliance with the
        # wrong tag puts a gateway on the wrong network segment, which is worse than a
        # failed deployment, so this is a hard stop rather than a warning.
        foreach ($nic in $plan.Nic) {
            $netLine = ([regex]::Match($verified, "(?m)^net$($nic.Index):\s*(.+)$")).Groups[1].Value
            if (-not $netLine) {
                throw "VM $vmid was created but 'qm config' reports no net$($nic.Index). Inspect 'qm config $vmid' and do NOT start the VM."
            }
            if ($nic.Vlan -and $netLine -notmatch "(^|,)tag=$($nic.Vlan)(,|$)") {
                throw "VM $vmid net$($nic.Index) should carry VLAN tag $($nic.Vlan) but 'qm config' reports '$netLine'. The appliance would boot on the wrong network. Do NOT start the VM."
            }
            if ((-not $nic.Vlan) -and $netLine -match '(^|,)tag=') {
                throw "VM $vmid net$($nic.Index) carries a VLAN tag that this configuration did not ask for: '$netLine'. Do NOT start the VM."
            }
        }

        $vlanSummary = (@($plan.Nic | ForEach-Object {
                    $tag = if ($_.Vlan) { "tag $($_.Vlan)" } else { 'untagged' }
                    "net$($_.Index)=$($_.Bridge) $tag"
                }) -join ', ')
        $null = Add-UagStageResult -Context $Context -Stage 'NewAppliance.Verify' -Status 'Succeeded' `
            -Message "Read back 'qm config $vmid': SMBIOS identification, cloud-init drive, cicustom snippet and VLAN tagging are all as planned ($vlanSummary). VM is stopped."
    }

    return [pscustomobject]@{
        PSTypeName = 'Uag.ProxmoxAppliance'
        Vmid       = $plan.Vmid
        Name       = $plan.Name
        Node       = $plan.Node
        Config     = $verified
        Created    = $createResult.Executed
    }
}

function Get-UagProxmoxUpid {
    <#
    .SYNOPSIS
        Extracts a Proxmox task id (UPID) from command output, or returns an empty string.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory = $true)] [AllowEmptyString()] [string] $Text)

    $found = [regex]::Match($Text, 'UPID:[^\s:]+:[^\s]*')
    if ($found.Success) { return $found.Value }
    return ''
}

function Get-UagProxmoxTaskStatus {
    <#
    .SYNOPSIS
        Provider stage 'GetTaskStatus'. Polls a Proxmox task until it finishes or times out.

    .PARAMETER Upid
        A UPID string from command output or from a stage result's TaskId.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)] $Target,
        [Parameter(Mandatory = $true)] [string] $Node,
        [Parameter(Mandatory = $true)] [string] $Upid,
        [int] $TimeoutSeconds = 600,
        [int] $PollSeconds = 3
    )

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $last = $null

    while ((Get-Date) -lt $deadline) {
        $result = Invoke-UagSshCommand -Target $Target -AllowFailure `
            -Argument @('pvesh', 'get', "/nodes/$Node/tasks/$Upid/status", '--output-format', 'json')
        if (-not $result.Succeeded) {
            return [pscustomobject]@{ PSTypeName = 'Uag.TaskStatus'; Upid = $Upid; Status = 'unknown'; ExitStatus = $null; Finished = $false; Detail = $result.StdErr.Trim() }
        }
        $last = ConvertFrom-Json $result.StdOut
        if ($last.status -ne 'running') {
            $exitStatus = if ($last.PSObject.Properties.Name -contains 'exitstatus') { $last.exitstatus } else { $null }
            return [pscustomobject]@{
                PSTypeName = 'Uag.TaskStatus'
                Upid       = $Upid
                Status     = $last.status
                ExitStatus = $exitStatus
                Finished   = $true
                Succeeded  = ($exitStatus -eq 'OK')
                Detail     = $exitStatus
            }
        }
        Start-Sleep -Seconds $PollSeconds
    }

    return [pscustomobject]@{ PSTypeName = 'Uag.TaskStatus'; Upid = $Upid; Status = 'running'; ExitStatus = $null; Finished = $false; Succeeded = $false; Detail = "Still running after ${TimeoutSeconds}s." }
}

function Start-UagProxmoxAppliance {
    <#
    .SYNOPSIS
        Provider stage 'StartAppliance'. Boots the VM for the first time.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory = $true)] $Context)

    $target = $Context.Target
    $plan = $Context.Discovered['Plan']
    $vmid = [string]$plan.Vmid

    $result = Invoke-UagSshCommand -Target $target -Mutating -TimeoutSeconds 300 -Argument @('qm', 'start', $vmid)
    $upid = Get-UagProxmoxUpid -Text "$($result.StdOut)$($result.StdErr)"

    $null = Add-UagStageResult -Context $Context -Stage 'StartAppliance' `
        -Status $(if ($result.Executed) { 'Succeeded' } else { 'Planned' }) `
        -Message "Started VM $vmid. First boot installs the bundled cloud-init package, reads the NoCloud seed, applies the settings and then disables cloud-init. Allow a few minutes." `
        -TaskId $upid

    return [pscustomobject]@{
        PSTypeName = 'Uag.StartResult'
        Vmid       = $plan.Vmid
        TaskId     = $upid
        Executed   = $result.Executed
    }
}

function Test-UagProxmoxHealth {
    <#
    .SYNOPSIS
        Provider stage 'TestHealth'. Distinguishes "VM running" from "UAG configured" from "service healthy".

    .DESCRIPTION
        Three different things are checked and reported separately, because conflating
        them is how a broken gateway gets declared healthy:

          VmRunning          qm status says running
          GuestAgentUp       the QEMU guest agent answers, so the OS booted
          ManagementTlsUp    the Admin UI TLS port answers from THIS workstation
          ProvisioningDone   requires console or SSH access to the appliance; this tool
                             reports it as Unverified and tells you what to run

        A reachable Admin UI proves provisioning applied the network and admin password.
        It does NOT prove any edge service works; nothing here can prove that.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)] $Context,
        [int] $TimeoutSeconds = 600,
        [int] $PollSeconds = 10
    )

    $target = $Context.Target
    $plan = $Context.Discovered['Plan']
    $vmid = [string]$plan.Vmid
    $checks = [System.Collections.Generic.List[object]]::new()

    if ($target.DryRun) {
        $null = Add-UagStageResult -Context $Context -Stage 'TestHealth' -Status 'Planned' `
            -Message 'Health checks are skipped in a dry run because no VM was created.'
        return [pscustomobject]@{ PSTypeName = 'Uag.HealthReport'; Appliance = $Context.Appliance; Checks = @(); Healthy = $false; Verified = $false }
    }

    # 1. VM running
    $status = Invoke-UagSshCommand -Target $target -AllowFailure -Argument @('qm', 'status', $vmid)
    $running = $status.Succeeded -and $status.StdOut -match 'status:\s*running'
    $checks.Add([pscustomobject]@{ Check = 'VmRunning'; State = $(if ($running) { 'Pass' } else { 'Fail' }); Detail = $status.StdOut.Trim() })

    # 2. Guest agent
    $agentUp = $false
    if ($running -and $plan.Agent -ne '0') {
        $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
        while ((Get-Date) -lt $deadline) {
            $ping = Invoke-UagSshCommand -Target $target -AllowFailure -TimeoutSeconds 30 -Argument @('qm', 'agent', $vmid, 'ping')
            if ($ping.Succeeded) { $agentUp = $true; break }
            Start-Sleep -Seconds $PollSeconds
        }
        $checks.Add([pscustomobject]@{
                Check  = 'GuestAgentUp'
                State  = $(if ($agentUp) { 'Pass' } else { 'Warn' })
                Detail = if ($agentUp) { 'The QEMU guest agent answered, so the appliance OS booted.' } else { "No answer from the guest agent within ${TimeoutSeconds}s. UAG may still be provisioning, or qemu-guest-agent may not be running in this UAG release." }
            })
    }
    else {
        $checks.Add([pscustomobject]@{ Check = 'GuestAgentUp'; State = 'Skip'; Detail = 'Guest agent not enabled for this VM.' })
    }

    # 3. Addresses reported by the guest, when available
    $reportedAddresses = @()
    if ($agentUp) {
        $ifaces = Invoke-UagSshCommand -Target $target -AllowFailure -Argument @('qm', 'agent', $vmid, 'network-get-interfaces')
        if ($ifaces.Succeeded -and $ifaces.StdOut.Trim()) {
            try {
                foreach ($iface in (ConvertFrom-Json $ifaces.StdOut)) {
                    if ($iface.name -eq 'lo') { continue }
                    foreach ($addr in @($iface.'ip-addresses')) {
                        if ($addr.'ip-address-type' -eq 'ipv4') { $reportedAddresses += $addr.'ip-address' }
                    }
                }
            }
            catch { Write-Debug "Could not parse network-get-interfaces: $($_.Exception.Message)" }
        }
    }
    if ($reportedAddresses.Count -gt 0) {
        $checks.Add([pscustomobject]@{ Check = 'GuestAddresses'; State = 'Pass'; Detail = "Appliance reports: $($reportedAddresses -join ', ')" })
    }

    # 4. Admin UI TLS, probed from this workstation
    $managementIp = Get-UagSetting -Configuration $Context.Configuration -Section 'General' -Name 'ip0'
    if (-not $managementIp -and $reportedAddresses.Count -gt 0) { $managementIp = $reportedAddresses[0] }

    if ($managementIp) {
        $tls = Test-UagManagementEndpoint -HostName $managementIp -Port 9443 -TimeoutSeconds $TimeoutSeconds -PollSeconds $PollSeconds
        $checks.Add([pscustomobject]@{
                Check  = 'ManagementTlsUp'
                State  = $(if ($tls.Reachable) { 'Pass' } else { 'Fail' })
                Detail = $tls.Detail
            })
        if ($tls.Reachable -and $tls.Certificate) {
            $checks.Add([pscustomobject]@{
                    Check  = 'ManagementCertificate'
                    State  = 'Warn'
                    Detail = "Admin UI certificate subject '$($tls.Certificate.Subject)', expires $($tls.Certificate.NotAfter.ToString('yyyy-MM-dd')). A freshly deployed UAG presents a self-signed certificate; verify its identity before entering credentials."
                })
        }
    }
    else {
        $checks.Add([pscustomobject]@{ Check = 'ManagementTlsUp'; State = 'Skip'; Detail = 'No management address known: [General] ip0 is unset (DHCP) and the guest agent reported nothing.' })
    }

    # 5. Provisioning completion, which cannot be proven from outside
    $checks.Add([pscustomobject]@{
            Check  = 'ProvisioningDone'
            State  = 'Unverified'
            Detail = "This tool cannot prove UAG finished provisioning. On the appliance console run: cloud-init status --long; ls -l /opt/omnissa/root/conf/firstboot.flag; wc -c /opt/omnissa/gateway/conf/firstboot_error; supervisorctl status. See docs/lab-validation.md."
        })

    $failed = @($checks | Where-Object { $_.State -eq 'Fail' })
    $status = if ($failed.Count -gt 0) { 'Failed' } else { 'Unverified' }
    $null = Add-UagStageResult -Context $Context -Stage 'TestHealth' -Status $status `
        -Message "$($checks.Count) check(s), $($failed.Count) failed. 'Healthy' here means the VM runs and the Admin UI answers; it does not mean any edge service works." `
        -Data @{ Checks = $checks.ToArray() }

    return [pscustomobject]@{
        PSTypeName       = 'Uag.HealthReport'
        Appliance        = $Context.Appliance
        Vmid             = $plan.Vmid
        Checks           = $checks.ToArray()
        VmRunning        = $running
        GuestAgentUp     = $agentUp
        ManagementAddress = $managementIp
        Healthy          = ($failed.Count -eq 0)
        Verified         = $false
    }
}

function Test-UagManagementEndpoint {
    <#
    .SYNOPSIS
        Waits for a TLS listener and returns its certificate without trusting it.

    .DESCRIPTION
        Opens a TCP connection and performs a TLS handshake with validation suppressed,
        purely to read the presented certificate. Nothing is sent: no credentials, no
        HTTP request. Suppressing validation here is safe because the result is reported
        to the operator for identification, never used to authenticate.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)] [string] $HostName,
        [int] $Port = 9443,
        [int] $TimeoutSeconds = 300,
        [int] $PollSeconds = 10
    )

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $lastError = 'not attempted'

    while ((Get-Date) -lt $deadline) {
        $client = $null
        $stream = $null
        try {
            $client = [System.Net.Sockets.TcpClient]::new()
            $connect = $client.ConnectAsync($HostName, $Port)
            if (-not $connect.Wait(5000)) { throw "TCP connect to ${HostName}:${Port} timed out." }

            $stream = [System.Net.Security.SslStream]::new($client.GetStream(), $false, { $true })
            $stream.AuthenticateAsClient($HostName)
            $cert = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new($stream.RemoteCertificate)

            return [pscustomobject]@{
                PSTypeName  = 'Uag.EndpointProbe'
                HostName    = $HostName
                Port        = $Port
                Reachable   = $true
                Protocol    = $stream.SslProtocol.ToString()
                Certificate = $cert
                Detail      = "TLS handshake with ${HostName}:${Port} succeeded ($($stream.SslProtocol)). Certificate subject: $($cert.Subject)."
            }
        }
        catch {
            $lastError = $_.Exception.Message
            Start-Sleep -Seconds $PollSeconds
        }
        finally {
            if ($stream) { $stream.Dispose() }
            if ($client) { $client.Dispose() }
        }
    }

    return [pscustomobject]@{
        PSTypeName  = 'Uag.EndpointProbe'
        HostName    = $HostName
        Port        = $Port
        Reachable   = $false
        Protocol    = $null
        Certificate = $null
        Detail      = "No TLS listener on ${HostName}:${Port} within ${TimeoutSeconds}s. Last error: $lastError. Check that the appliance finished provisioning, that the address is right, and that this workstation can reach the lab network."
    }
}

function Remove-UagProxmoxOwnedResource {
    <#
    .SYNOPSIS
        Provider stage 'RemoveOwnedResource'. Deletes only what this job created.

    .DESCRIPTION
        Takes the Owned list that the stages built up, so nothing that existed before
        the job can be touched. The VM is stopped and destroyed; the snippet is removed.
        The staged image is deliberately NOT removed, because it is shared between
        deployments and was very likely there before this job.

        Proxmox 'qm destroy' with --purge removes the VM's disks. Thin-provisioned
        storage and backups can retain the data afterwards; this is not secure erasure.
    #>
    [CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)] $Context,
        [switch] $KeepSnippet
    )

    $target = $Context.Target
    $removed = [System.Collections.Generic.List[object]]::new()

    foreach ($resource in @($Context.Owned)) {
        switch ($resource.Kind) {
            'VirtualMachine' {
                $vmid = [string]$resource.Reference
                if (-not $PSCmdlet.ShouldProcess("VM $vmid on $($target.Destination)", 'Stop and destroy (including its disks)')) { continue }
                $null = Invoke-UagSshCommand -Target $target -Mutating -AllowFailure -Argument @('qm', 'stop', $vmid, '--skiplock', '1')
                $destroy = Invoke-UagSshCommand -Target $target -Mutating -AllowFailure -TimeoutSeconds 600 `
                    -Argument @('qm', 'destroy', $vmid, '--purge', '1', '--destroy-unreferenced-disks', '1')
                $removed.Add([pscustomobject]@{ Kind = 'VirtualMachine'; Reference = $vmid; Succeeded = $destroy.Succeeded; Detail = $destroy.StdErr.Trim() })
            }
            'Snippet' {
                if ($KeepSnippet) { continue }
                $path = [string]$resource.Reference
                if (-not $PSCmdlet.ShouldProcess("$path on $($target.Destination)", 'Delete the cloud-init seed snippet')) { continue }
                $rm = Invoke-UagSshCommand -Target $target -Mutating -AllowFailure -Argument @('rm', '-f', $path)
                $removed.Add([pscustomobject]@{ Kind = 'Snippet'; Reference = $path; Succeeded = $rm.Succeeded; Detail = $rm.StdErr.Trim() })
            }
            default {
                Write-Warning "Not removing resource of kind '$($resource.Kind)' ('$($resource.Reference)'): this provider only removes VMs and snippets it created."
            }
        }
    }

    $null = Add-UagStageResult -Context $Context -Stage 'RemoveOwnedResource' `
        -Status $(if (@($removed | Where-Object { -not $_.Succeeded }).Count -gt 0) { 'Failed' } else { 'Succeeded' }) `
        -Message "Removed $($removed.Count) resource(s) created by job $($Context.JobId). Staged images and pre-existing infrastructure were left alone."

    return [pscustomobject]@{
        PSTypeName = 'Uag.CleanupReport'
        JobId      = $Context.JobId
        Removed    = $removed.ToArray()
    }
}

# ---------------------------------------------------------------------------
# Registration
# ---------------------------------------------------------------------------

Register-UagProvider -Name 'Proxmox' -Descriptor @{
    DisplayName      = 'Proxmox VE (community, native over SSH/SCP)'
    Mode             = 'Native'
    Status           = 'Community-experimental'
    SupportStatement = 'Proxmox VE is NOT a platform Omnissa lists as supported for Unified Access Gateway. This provider is independent community work, verified by hand once on Proxmox VE 9.2.2 with UAG 26.09.1 in an isolated lab. Do not use it for Internet-facing or production gateways, and check your vendor licensing and support terms first.'
    SectionName      = 'Proxmox'
    ImageFormat      = @('qcow2', 'vmdk', 'ova')
    ConfigMechanism  = 'cloud-init NoCloud seed (cicustom user snippet) with SMBIOS type 1 platform identification'
    Transport        = 'OpenSSH ssh + scp, no API token and no agent on the node'
    Capability       = [ordered]@{
        Connect             = 'Implemented'
        DiscoverCapability  = 'Implemented'
        TestPrerequisite    = 'Implemented'
        StageImageQcow2     = 'Implemented'
        ConvertVmdk         = 'Untested'
        ImportOva           = 'Untested'
        ApplyConfiguration  = 'Implemented'
        NewAppliance        = 'Implemented'
        StartAppliance      = 'Implemented'
        GetTaskStatus       = 'Implemented'
        TestHealth          = 'Implemented'
        RemoveOwnedResource = 'Implemented'
        MultiNic            = 'Untested'
        ResizeDisk          = 'Untested'
        StaticIPv4          = 'Implemented'
        StaticIPv6          = 'NotSupported'
        DhcpIPv4            = 'Untested'
        WhatIf              = 'Implemented'
        Vlan                = 'Implemented'
        VlanAccess          = 'Implemented'
        VlanTrunk           = 'Untested'
        Upgrade             = 'NotSupported'
    }
    Connect             = { param($Context) Connect-UagProxmoxNode -Context $Context }
    DiscoverCapability  = { param($Context) Get-UagProxmoxDiscovery -Context $Context }
    GetPlan             = { param($Context) Get-UagProxmoxPlan -Context $Context }
    TestPrerequisite    = { param($Context) Test-UagProxmoxPrerequisite -Context $Context }
    StageImage          = { param($Context) Import-UagProxmoxImage -Context $Context }
    ApplyConfiguration  = { param($Context) Set-UagProxmoxConfiguration -Context $Context }
    NewAppliance        = { param($Context) New-UagProxmoxAppliance -Context $Context }
    StartAppliance      = { param($Context) Start-UagProxmoxAppliance -Context $Context }
    TestHealth          = { param($Context) Test-UagProxmoxHealth -Context $Context }
    RemoveOwnedResource = { param($Context) Remove-UagProxmoxOwnedResource -Context $Context }
    NewTarget           = { param($Configuration, $DryRun) New-UagProxmoxTargetFromConfiguration -Configuration $Configuration -DryRun:$DryRun }
    # Proxmox delivers the configuration through the NoCloud seed, which must be in
    # place before the first boot, so ApplyConfiguration runs before the VM starts.
    ConfigureAfterStart = $false
}
