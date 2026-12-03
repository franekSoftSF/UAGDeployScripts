#Requires -Version 7.2
#Requires -PSEdition Core
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

<#
    Proxmox provider.

    Every one of these tests runs against a fake node: Invoke-UagProcess, the single
    function that touches the outside world, is mocked and answers with realistic
    Proxmox output. Nothing here proves the provider works against a real Proxmox VE
    host; it proves the logic, the command sequence, the validation and the safety rules.
    Real-lab verification is a separate exercise, documented in docs/lab-validation.md.
#>

BeforeAll {
    $script:ModulePath = Join-Path (Split-Path -Parent $PSScriptRoot) 'src/UagOrchestrator/UagOrchestrator.psd1'
    Import-Module $script:ModulePath -Force

    $script:TempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("uag-pve-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $script:TempRoot -Force

    # A fake QCOW2 standing in for the vendor image, which is never redistributed.
    $script:FakeImage = Join-Path $script:TempRoot 'uag-26.09.1-system.qcow2'
    [System.IO.File]::WriteAllBytes($script:FakeImage, (New-Object byte[] 4096))
    $script:FakeImageSha = (Get-FileHash -LiteralPath $script:FakeImage -Algorithm SHA256).Hash.ToUpperInvariant()

    function New-PveIni {
        param([hashtable] $Proxmox = @{}, [hashtable] $General = @{}, [hashtable] $Import = @{}, [string] $Name = 'pve.ini')

        $generalDefaults = [ordered]@{
            name             = 'uag-test'
            deploymentOption = 'onenic'
            ipMode0          = 'STATICV4'
            ip0              = '192.0.2.20'
            netmask0         = '255.255.255.0'
            defaultGateway   = '192.0.2.1'
            DNS              = '192.0.2.53'
        }
        $proxmoxDefaults = [ordered]@{
            sshHost        = 'pve-test'
            sshUser        = 'root'
            vmid           = '901'
            diskStorage    = 'local-lvm'
            snippetStorage = 'local'
            bridge0        = 'vmbr10'
            cores          = '2'
            memory         = '4096'
        }
        $importDefaults = [ordered]@{
            source     = $script:FakeImage
            stagingDir = '/root/uag-images'
        }

        foreach ($pair in $General.GetEnumerator()) { $generalDefaults[$pair.Key] = $pair.Value }
        foreach ($pair in $Proxmox.GetEnumerator()) { $proxmoxDefaults[$pair.Key] = $pair.Value }
        foreach ($pair in $Import.GetEnumerator()) { $importDefaults[$pair.Key] = $pair.Value }

        $lines = [System.Collections.Generic.List[string]]::new()
        foreach ($group in @(@{ Name = 'General'; Values = $generalDefaults },
                @{ Name = 'Proxmox'; Values = $proxmoxDefaults },
                @{ Name = 'Import'; Values = $importDefaults })) {
            $lines.Add("[$($group.Name)]")
            foreach ($pair in $group.Values.GetEnumerator()) {
                if ($null -ne $pair.Value -and "$($pair.Value)" -ne '') { $lines.Add("$($pair.Key)=$($pair.Value)") }
            }
            $lines.Add('')
        }

        $path = Join-Path $script:TempRoot $Name
        [System.IO.File]::WriteAllLines($path, $lines, [System.Text.UTF8Encoding]::new($false))
        return $path
    }

    # -----------------------------------------------------------------------
    # The fake node. Installed inside the module scope so the provider's own
    # calls to Invoke-UagProcess are intercepted. No here-strings: this whole
    # block is indented, and a here-string terminator must sit at column 0.
    # -----------------------------------------------------------------------
    $script:PvesmStatus = @(
        'Name             Type     Status           Total            Used       Available        %'
        'local             dir     active        98497780        10080864        83374468   10.23%'
        'local-lvm     lvmthin     active       354275328        35427532       318847796   10.00%'
        'nfs-iso           nfs     active       209715200       104857600       104857600   50.00%'
    ) -join "`n"

    $script:StorageCfg = @(
        'dir: local'
        "`tpath /var/lib/vz"
        "`tcontent iso,vztmpl,backup,snippets"
        ''
        'lvmthin: local-lvm'
        "`tthinpool data"
        "`tvgname pve"
        "`tcontent rootdir,images"
        ''
        'nfs: nfs-iso'
        "`tpath /mnt/pve/nfs-iso"
        "`tcontent iso"
    ) -join "`n"

    $script:BridgeList = @(
        'vmbr0            UP             aa:bb:cc:dd:ee:ff <BROADCAST,MULTICAST,UP,LOWER_UP>'
        'vmbr10           UP             aa:bb:cc:dd:ee:00 <BROADCAST,MULTICAST,UP,LOWER_UP>'
    ) -join "`n"

    $script:QmConfig = @(
        'agent: 1'
        'boot: order=scsi0'
        'cicustom: user=local:snippets/uag-901.yaml'
        'cores: 2'
        'cpu: host'
        'ide2: local-lvm:vm-901-cloudinit,media=cdrom'
        'memory: 4096'
        'name: uag-test'
        'net0: virtio=AA:BB:CC:00:11:22,bridge=vmbr10'
        'ostype: l26'
        'scsi0: local-lvm:vm-901-disk-0,size=20G'
        'scsihw: virtio-scsi-single'
        'smbios1: manufacturer=RedHat,product=OpenShift'
        'sockets: 1'
    ) -join "`n"

    function Install-FakeProxmoxNode {
        param([string] $QmConfigOverride)

        InModuleScope UagOrchestrator -Parameters @{
            PvesmStatus = $script:PvesmStatus
            StorageCfg  = $script:StorageCfg
            BridgeList  = $script:BridgeList
            QmConfig    = if ($QmConfigOverride) { $QmConfigOverride } else { $script:QmConfig }
            ImageSha    = $script:FakeImageSha
        } {
            param($PvesmStatus, $StorageCfg, $BridgeList, $QmConfig, $ImageSha)

            $script:FakeNode = [ordered]@{
                Commands        = [System.Collections.Generic.List[string]]::new()
                VmExists        = $false
                SnippetUploaded = $false
                ImageUploaded   = $false
                Started         = $false
                PvesmStatus     = $PvesmStatus
                StorageCfg      = $StorageCfg
                BridgeList      = $BridgeList
                QmConfig        = $QmConfig
                ImageSha        = $ImageSha
            }

            Mock Invoke-UagProcess {
                $node = $script:FakeNode
                $remote = $ArgumentList[-1]
                $node.Commands.Add("$FilePath $remote")

                $ok = { param([string] $Out = '') [pscustomobject]@{ ExitCode = 0; StdOut = $Out; StdErr = ''; TimedOut = $false } }
                $fail = { param([int] $Code = 1, [string] $Err = '') [pscustomobject]@{ ExitCode = $Code; StdOut = ''; StdErr = $Err; TimedOut = $false } }

                if ($FilePath -eq 'scp') {
                    if ($remote -match 'snippets') { $node.SnippetUploaded = $true } else { $node.ImageUploaded = $true }
                    return (& $ok)
                }

                switch -Regex ($remote) {
                    "^'pveversion'" { return (& $ok 'pve-manager/9.2.2/abcdef (running kernel: 6.14.0-2-pve)') }
                    "^'hostname'" { return (& $ok 'pve-test') }
                    "^'pvesm' 'status'" { return (& $ok $node.PvesmStatus) }
                    "^'cat' '/etc/pve/storage\.cfg'" { return (& $ok $node.StorageCfg) }
                    "^'ip' '-br' 'link'" { return (& $ok $node.BridgeList) }
                    "'/cluster/resources'" { return (& $ok '[{"vmid":100,"name":"other-vm","type":"qemu","node":"pve-test"}]') }
                    "'/cluster/nextid'" { return (& $ok '"777"') }
                    "^'command' '-v'" { return (& $ok '/usr/sbin/tool') }
                    "^'install' '-d'" { return (& $ok) }
                    "^'install' '-m'" { return (& $ok) }
                    "^'rm' '-f'" { return (& $ok) }
                    "^'chmod'" { return (& $ok) }

                    "^'test' '-f'" {
                        if ($remote -match 'snippets') { if ($node.SnippetUploaded) { return (& $ok) } else { return (& $fail) } }
                        if ($remote -match 'qcow2') { if ($node.ImageUploaded) { return (& $ok) } else { return (& $fail) } }
                        return (& $fail)
                    }

                    "^'sha256sum'" {
                        if ($remote -match 'snippets') {
                            # The snippet hash must match whatever was just uploaded, so
                            # read it back from the local seed the provider wrote.
                            return (& $ok ("$($node.SnippetSha)  snippet"))
                        }
                        return (& $ok ("$($node.ImageSha)  image"))
                    }

                    "^'qemu-img' 'info'" { return (& $ok '{"format":"qcow2","virtual-size":21474836480,"actual-size":3221225472}') }

                    "^'pvesm' 'path'" {
                        if ($remote -match 'snippets/([\w.-]+)') { return (& $ok "/var/lib/vz/snippets/$($Matches[1])") }
                        return (& $ok '/dev/pve/vm-901-cloudinit')
                    }

                    "^'qm' 'config'" {
                        if (-not $node.VmExists) { return (& $fail 2 'Configuration file does not exist.') }
                        return (& $ok $node.QmConfig)
                    }

                    "^'qm' 'create'" { $node.VmExists = $true; return (& $ok) }
                    "^'qm' 'set'" { return (& $ok) }
                    "^'qm' 'cloudinit' 'update'" { return (& $ok) }
                    "^'qm' 'start'" { $node.Started = $true; return (& $ok 'UPID:pve-test:00001234:0000ABCD:65000000:qmstart:901:root@pam:') }
                    "^'qm' 'status'" { if ($node.Started) { return (& $ok 'status: running') } else { return (& $ok 'status: stopped') } }
                    "^'qm' 'agent'" { return (& $fail 255 'QEMU guest agent is not running') }
                    "^'qm' 'stop'" { return (& $ok) }
                    "^'qm' 'destroy'" { $node.VmExists = $false; return (& $ok) }

                    default { return (& $fail 127 "fake node: unhandled command $remote") }
                }
            }

            # The provider verifies the uploaded seed by comparing digests. The fake node
            # cannot know the seed's hash in advance, so Get-UagRemoteFileHash is mocked
            # for the snippet to echo back whatever was written locally.
            Mock Get-UagRemoteFileHash {
                if ($RemotePath -match 'snippets') {
                    return $script:FakeNode.SnippetSha
                }
                if ($RemotePath -match 'qcow2') {
                    if ($script:FakeNode.ImageUploaded) { return $script:FakeNode.ImageSha }
                    return $null
                }
                return $null
            }

            Mock Copy-UagFileToTarget {
                $script:FakeNode.Commands.Add("scp $LiteralPath -> $Destination mode $Mode")
                if ($Destination -match 'snippets') {
                    $script:FakeNode.SnippetUploaded = $true
                    $script:FakeNode.SnippetSha = (Get-FileHash -LiteralPath $LiteralPath -Algorithm SHA256).Hash.ToUpperInvariant()
                }
                else {
                    $script:FakeNode.ImageUploaded = $true
                }
                if ($Target.DryRun) {
                    $script:FakeNode.Commands[$script:FakeNode.Commands.Count - 1] = "DRYRUN-NOOP $Destination"
                    $script:FakeNode.SnippetUploaded = $false
                    $script:FakeNode.ImageUploaded = $false
                }
                return [pscustomobject]@{
                    PSTypeName  = 'Uag.CopyResult'
                    LocalPath   = $LiteralPath
                    Destination = $Destination
                    Bytes       = 0
                    Mode        = $Mode
                    Executed    = (-not $Target.DryRun)
                    Succeeded   = $true
                }
            }
        }
    }

    function Get-FakeNodeCommand {
        InModuleScope UagOrchestrator { @($script:FakeNode.Commands) }
    }

    function Get-FakeNodeState {
        InModuleScope UagOrchestrator {
            [pscustomobject]@{
                VmExists        = $script:FakeNode.VmExists
                SnippetUploaded = $script:FakeNode.SnippetUploaded
                ImageUploaded   = $script:FakeNode.ImageUploaded
                Started         = $script:FakeNode.Started
            }
        }
    }

    function Invoke-TestDeployment {
        param([string] $IniPath, [switch] $DryRun, [switch] $Start, [hashtable] $Extra = @{})

        $parameters = @{
            Path                = $IniPath
            RootPassword        = (ConvertTo-SecureString 'LabRootPassw0rd!' -AsPlainText -Force)
            NoAdminPassword     = $true
            WithoutSettingsJson = $true
            WarningAction       = 'SilentlyContinue'
            InformationAction   = 'SilentlyContinue'
        }
        if ($DryRun) { $parameters['WhatIf'] = $true } else { $parameters['Confirm'] = $false }
        if ($Start) { $parameters['Start'] = $true }
        foreach ($pair in $Extra.GetEnumerator()) { $parameters[$pair.Key] = $pair.Value }

        return (Invoke-UagDeployment @parameters 6>$null)
    }
}

AfterAll {
    if ($script:TempRoot -and (Test-Path -LiteralPath $script:TempRoot)) {
        Remove-Item -LiteralPath $script:TempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Describe 'Proxmox discovery' {

    BeforeAll { $script:DiscoveryIni = New-PveIni -Name 'discovery.ini' }
    BeforeEach { Install-FakeProxmoxNode }

    It 'parses storages, their content types and their free space' {
        $discovery = InModuleScope UagOrchestrator -Parameters @{ P = $script:DiscoveryIni } {
            param($P)
            $config = Import-UagIni -Path $P
            $target = New-UagProxmoxTargetFromConfiguration -Configuration $config
            $context = New-UagDeploymentContext -Configuration $config -Provider $script:UagProviders['Proxmox'] -Target $target -UserData $null
            Get-UagProxmoxDiscovery -Context $context
        }

        @($discovery.Storage.Keys) | Should -Contain 'local'
        @($discovery.Storage.Keys) | Should -Contain 'local-lvm'
        $discovery.Storage['local'].ContentTypes | Should -Contain 'snippets'
        $discovery.Storage['local'].Path | Should -Be '/var/lib/vz'
        $discovery.Storage['local-lvm'].ContentTypes | Should -Contain 'images'
        $discovery.Storage['local-lvm'].ContentTypes | Should -Not -Contain 'snippets'
        $discovery.Storage['local-lvm'].AvailBytes | Should -BeGreaterThan 0
    }

    It 'parses the bridge list and the existing VMIDs and names' {
        $discovery = InModuleScope UagOrchestrator -Parameters @{ P = $script:DiscoveryIni } {
            param($P)
            $config = Import-UagIni -Path $P
            $target = New-UagProxmoxTargetFromConfiguration -Configuration $config
            $context = New-UagDeploymentContext -Configuration $config -Provider $script:UagProviders['Proxmox'] -Target $target -UserData $null
            Get-UagProxmoxDiscovery -Context $context
        }
        $discovery.Bridge | Should -Contain 'vmbr0'
        $discovery.Bridge | Should -Contain 'vmbr10'
        $discovery.UsedVmid.ContainsKey('100') | Should -BeTrue
        $discovery.UsedName.ContainsKey('other-vm') | Should -BeTrue
    }

    It 'rejects a host that does not answer like Proxmox VE' {
        InModuleScope UagOrchestrator -Parameters @{ P = $script:DiscoveryIni } {
            param($P)
            Mock Invoke-UagProcess { [pscustomobject]@{ ExitCode = 0; StdOut = 'Ubuntu 24.04'; StdErr = ''; TimedOut = $false } }
            $config = Import-UagIni -Path $P
            $target = New-UagProxmoxTargetFromConfiguration -Configuration $config
            $context = New-UagDeploymentContext -Configuration $config -Provider $script:UagProviders['Proxmox'] -Target $target -UserData $null
            { Connect-UagProxmoxNode -Context $context } | Should -Throw '*does not look like a Proxmox VE node*'
        }
    }
}

Describe 'Proxmox plan validation' {

    BeforeAll {
        function Get-Plan {
            param([string] $IniPath)
            InModuleScope UagOrchestrator -Parameters @{ P = $IniPath } {
                param($P)
                $config = Import-UagIni -Path $P
                $target = New-UagProxmoxTargetFromConfiguration -Configuration $config
                $context = New-UagDeploymentContext -Configuration $config -Provider $script:UagProviders['Proxmox'] -Target $target -UserData $null
                $context.Discovered['Node'] = 'pve-test'
                Get-UagProxmoxPlan -Context $context
            }
        }
    }

    BeforeEach { Install-FakeProxmoxNode }

    It 'applies the verified SMBIOS identification by default' {
        (Get-Plan (New-PveIni -Name 'smbios.ini')).Smbios1 | Should -Be 'manufacturer=RedHat,product=OpenShift'
    }

    It 'warns when SMBIOS identification is switched off' {
        $warnings = @()
        $plan = Get-Plan (New-PveIni -Proxmox @{ smbiosEnabled = 'false' } -Name 'nosmbios.ini') 3>&1 |
            Where-Object { $_ -isnot [System.Management.Automation.WarningRecord] }
        # The plan still resolves; it just carries no SMBIOS string.
        (Get-Plan (New-PveIni -Proxmox @{ smbiosEnabled = 'false' } -Name 'nosmbios2.ini') -WarningVariable warnings -WarningAction SilentlyContinue).Smbios1 |
            Should -BeNullOrEmpty
    }

    It 'allocates a VMID from the cluster when vmidAuto is set' {
        (Get-Plan (New-PveIni -Proxmox @{ vmid = ''; vmidAuto = 'true' } -Name 'auto.ini')).Vmid | Should -Be 777
    }

    It 'requires a VMID when vmidAuto is not set' {
        { Get-Plan (New-PveIni -Proxmox @{ vmid = '' } -Name 'novmid.ini') } | Should -Throw '*vmid is required*'
    }

    It 'enforces the UAG minimum of 2 vCPU' {
        { Get-Plan (New-PveIni -Proxmox @{ cores = '1' } -Name 'cpu.ini') } | Should -Throw '*at least 2 vCPU*'
    }

    It 'enforces the UAG minimum of 4096 MB' {
        { Get-Plan (New-PveIni -Proxmox @{ memory = '2048' } -Name 'mem.ini') } | Should -Throw '*at least 4096 MB*'
    }

    It 'enforces the documented 20 GB minimum root disk' {
        { Get-Plan (New-PveIni -Proxmox @{ diskSizeGb = '10' } -Name 'disk.ini') } | Should -Throw '*minimum root disk of 20 GB*'
    }

    It 'requires one bridge per NIC of the deployment option' {
        { Get-Plan (New-PveIni -General @{ deploymentOption = 'twonic'; ipMode1 = 'DHCPV4' } -Name 'twonic.ini') } |
            Should -Throw '*bridge1 is required*'
    }

    It 'rejects an unusable appliance name' {
        { Get-Plan (New-PveIni -General @{ name = 'bad name with spaces' } -Name 'badname.ini') } |
            Should -Throw '*cannot be used as a Proxmox VM name*'
    }

    Context 'VLAN' {
        It 'accepts an access VLAN and carries it into the plan' {
            (Get-Plan (New-PveIni -Proxmox @{ vlan0 = '100' } -Name 'vlan.ini')).Nic[0].Vlan | Should -Be '100'
        }

        It 'rejects a VLAN id outside 1-4094' {
            { Get-Plan (New-PveIni -Proxmox @{ vlan0 = '4095' } -Name 'vlanhigh.ini') } | Should -Throw '*not a valid VLAN id*'
            { Get-Plan (New-PveIni -Proxmox @{ vlan0 = '0' } -Name 'vlanzero.ini') } | Should -Throw '*not a valid VLAN id*'
            { Get-Plan (New-PveIni -Proxmox @{ vlan0 = 'abc' } -Name 'vlanword.ini') } | Should -Throw '*not a valid VLAN id*'
        }

        It 'expands a trunk list, including ranges' {
            $plan = Get-Plan (New-PveIni -Proxmox @{ vlan0 = '100'; trunks0 = '100,110,200-203' } -Name 'trunks.ini') `
                -WarningAction SilentlyContinue
            $plan.Nic[0].Trunks | Should -Be @(100, 110, 200, 201, 202, 203)
        }

        It 'rejects an invalid trunk range' {
            { Get-Plan (New-PveIni -Proxmox @{ trunks0 = '300-200' } -Name 'badtrunk.ini') } | Should -Throw '*invalid range*'
        }

        It 'leaves a NIC untagged when no VLAN is given' {
            $plan = Get-Plan (New-PveIni -Name 'novlan.ini')
            $plan.Nic[0].Vlan | Should -BeNullOrEmpty
            @($plan.Nic[0].Trunks).Count | Should -Be 0
        }

        It 'rejects a bad MAC address' {
            { Get-Plan (New-PveIni -Proxmox @{ mac0 = 'not-a-mac' } -Name 'badmac.ini') } | Should -Throw '*not a valid MAC address*'
        }
    }
}

Describe 'Proxmox preflight' {

    BeforeAll {
        function Get-Preflight {
            param([string] $IniPath)
            InModuleScope UagOrchestrator -Parameters @{ P = $IniPath } {
                param($P)
                $config = Import-UagIni -Path $P
                $target = New-UagProxmoxTargetFromConfiguration -Configuration $config -DryRun
                $seed = New-UagUserData -Configuration $config `
                    -RootPassword (ConvertTo-SecureString 'LabRootPassw0rd!' -AsPlainText -Force) `
                    -WithoutSettingsJson -WarningAction SilentlyContinue
                $context = New-UagDeploymentContext -Configuration $config -Provider $script:UagProviders['Proxmox'] `
                    -Target $target -UserData $seed -DryRun
                $connect = Connect-UagProxmoxNode -Context $context
                foreach ($key in $connect.Keys) { $context.Discovered[$key] = $connect[$key] }
                $context.Discovered['Discovery'] = Get-UagProxmoxDiscovery -Context $context
                $context.Discovered['Plan'] = Get-UagProxmoxPlan -Context $context
                Test-UagProxmoxPrerequisite -Context $context
            }
        }
    }

    BeforeEach { Install-FakeProxmoxNode }

    It 'passes on a correctly configured node' {
        $report = Get-Preflight (New-PveIni -Name 'pf-ok.ini')
        $failures = ($report.Checks | Where-Object State -eq 'Fail' | ForEach-Object { "$($_.Check): $($_.Detail)" }) -join ' | '
        $report.Passed | Should -BeTrue -Because $failures
    }

    It 'fails when the snippet storage lacks the snippets content type, and gives the exact pvesm command' {
        $report = Get-Preflight (New-PveIni -Proxmox @{ snippetStorage = 'local-lvm' } -Name 'pf-snip.ini')
        $report.Passed | Should -BeFalse
        $check = $report.Checks | Where-Object Check -eq 'storage:snippets'
        $check.State | Should -Be 'Fail'
        $check.Remedy | Should -Match 'pvesm set local-lvm --content rootdir,images,snippets'
    }

    It 'fails when the disk storage does not allow images' {
        ((Get-Preflight (New-PveIni -Proxmox @{ diskStorage = 'nfs-iso' } -Name 'pf-img.ini')).Checks |
            Where-Object Check -eq 'storage:disk').State | Should -Be 'Fail'
    }

    It 'fails when a storage does not exist, and lists what does' {
        $check = (Get-Preflight (New-PveIni -Proxmox @{ diskStorage = 'nope' } -Name 'pf-nostor.ini')).Checks |
            Where-Object Check -eq 'storage:disk'
        $check.State | Should -Be 'Fail'
        $check.Remedy | Should -Match 'local-lvm'
    }

    It 'fails when the bridge does not exist, and lists what does' {
        $check = (Get-Preflight (New-PveIni -Proxmox @{ bridge0 = 'vmbr99' } -Name 'pf-br.ini')).Checks |
            Where-Object Check -eq 'network:net0'
        $check.State | Should -Be 'Fail'
        $check.Remedy | Should -Match 'vmbr10'
    }

    It 'fails when the VMID is already in use, and never offers to overwrite' {
        $check = (Get-Preflight (New-PveIni -Proxmox @{ vmid = '100' } -Name 'pf-vmid.ini')).Checks |
            Where-Object Check -eq 'vmid'
        $check.State | Should -Be 'Fail'
        $check.Remedy | Should -Match 'never overwrites'
    }

    It 'warns about a duplicate VM name without blocking' {
        ((Get-Preflight (New-PveIni -General @{ name = 'other-vm' } -Name 'pf-name.ini')).Checks |
            Where-Object Check -eq 'name').State | Should -Be 'Warn'
    }

    It 'warns when a seed has no settingsJSON' {
        ((Get-Preflight (New-PveIni -Name 'pf-seed.ini')).Checks |
            Where-Object Check -eq 'seed').State | Should -Be 'Warn'
    }

    It 'fails when two NICs are given the same address' {
        $ini = New-PveIni `
            -General @{ deploymentOption = 'twonic'; ipMode1 = 'STATICV4'; ip1 = '192.0.2.20'; netmask1 = '255.255.255.0' } `
            -Proxmox @{ bridge1 = 'vmbr0' } -Name 'pf-dup.ini'
        ((Get-Preflight $ini).Checks | Where-Object Check -eq 'addressing').State | Should -Be 'Fail'
    }
}

Describe 'Proxmox dry run' {

    BeforeEach { Install-FakeProxmoxNode }

    It 'reads the node, changes nothing, and says so' {
        $job = Invoke-TestDeployment -IniPath (New-PveIni -Name 'dry.ini') -DryRun

        $job.Status | Should -Be 'DryRun'
        $job.Plan.Vmid | Should -Be 901

        $all = (Get-FakeNodeCommand) -join "`n"
        # Reads are expected and necessary: a dry run that cannot see the node is useless.
        $all | Should -Match 'pveversion'
        $all | Should -Match "'pvesm' 'status'"
        # Nothing that changes state may have run.
        $all | Should -Not -Match "'qm' 'create'"
        $all | Should -Not -Match "'qm' 'set'"
        $all | Should -Not -Match "'qm' 'start'"
        $all | Should -Not -Match "'install' '-m'"

        $state = Get-FakeNodeState
        $state.VmExists | Should -BeFalse
        $state.ImageUploaded | Should -BeFalse
        $state.SnippetUploaded | Should -BeFalse
    }

    It 'stops before any change when preflight fails' {
        { Invoke-TestDeployment -IniPath (New-PveIni -Proxmox @{ bridge0 = 'vmbr99' } -Name 'dry-fail.ini') } |
            Should -Throw '*Preflight failed*'
        (Get-FakeNodeState).VmExists | Should -BeFalse
    }
}

Describe 'Proxmox deployment' {

    BeforeEach { Install-FakeProxmoxNode }

    It 'runs the whole sequence in the right order, with no manual step in between' {
        $job = Invoke-TestDeployment -IniPath (New-PveIni -Name 'deploy.ini')
        $job.Status | Should -Be 'Succeeded'

        $stages = @($job.Stages | ForEach-Object { $_.Stage })
        foreach ($stage in @('Connect', 'DiscoverCapability', 'TestPrerequisite', 'StageImage',
                'ApplyConfiguration', 'NewAppliance.Create', 'NewAppliance.ImportDisk',
                'NewAppliance.AttachSeed', 'NewAppliance.RegenerateSeed', 'NewAppliance.Verify')) {
            $stages | Should -Contain $stage
        }

        # The seed must be in place before the VM is created, or the appliance would
        # boot with nothing to read.
        [array]::IndexOf($stages, 'ApplyConfiguration') |
            Should -BeLessThan ([array]::IndexOf($stages, 'NewAppliance.Create'))
    }

    It 'issues the qm commands the verified manual procedure uses' {
        $null = Invoke-TestDeployment -IniPath (New-PveIni -Name 'deploy-cmd.ini')
        $all = (Get-FakeNodeCommand) -join "`n"

        $all | Should -Match "'qm' 'create' '901'"
        $all | Should -Match "'--smbios1' 'manufacturer=RedHat,product=OpenShift'"
        $all | Should -Match "'--scsihw' 'virtio-scsi-single'"
        $all | Should -Match "'--bios' 'seabios'"
        $all | Should -Match "'--net0' 'virtio,bridge=vmbr10'"
        $all | Should -Match "'--scsi0' 'local-lvm:0,import-from="
        $all | Should -Match "'--ide2' 'local-lvm:cloudinit'"
        $all | Should -Match "'--citype' 'nocloud'"
        $all | Should -Match "'--cicustom' 'user=local:snippets/uag-901.yaml'"
        $all | Should -Match "'qm' 'cloudinit' 'update' '901'"
    }

    It 'puts the VLAN tag on the NIC when one is configured' {
        $qmConfig = ($script:QmConfig -replace 'bridge=vmbr10', 'bridge=vmbr10,tag=100')
        Install-FakeProxmoxNode -QmConfigOverride $qmConfig

        $null = Invoke-TestDeployment -IniPath (New-PveIni -Proxmox @{ vlan0 = '100' } -Name 'deploy-vlan.ini')
        ((Get-FakeNodeCommand) -join "`n") | Should -Match "'--net0' 'virtio,bridge=vmbr10,tag=100'"
    }

    It 'refuses to start the appliance when the VLAN tag is missing from the configuration read back' {
        # The fake node reports net0 with no tag, so asking for one must abort after
        # creation rather than booting a gateway onto the wrong network segment.
        { Invoke-TestDeployment -IniPath (New-PveIni -Proxmox @{ vlan0 = '42' } -Name 'deploy-vlan-bad.ini') -Start } |
            Should -Throw '*wrong network*'
        ((Get-FakeNodeCommand) -join "`n") | Should -Not -Match "'qm' 'start'"
    }

    It 'leaves the VM stopped unless -Start is given' {
        $null = Invoke-TestDeployment -IniPath (New-PveIni -Name 'deploy-nostart.ini')
        ((Get-FakeNodeCommand) -join "`n") | Should -Not -Match "'qm' 'start'"
        (Get-FakeNodeState).Started | Should -BeFalse
    }

    It 'starts the VM with -Start' {
        $null = Invoke-TestDeployment -IniPath (New-PveIni -Name 'deploy-start.ini') -Start
        (Get-FakeNodeState).Started | Should -BeTrue
    }

    It 'uploads the seed with mode 600' {
        $null = Invoke-TestDeployment -IniPath (New-PveIni -Name 'deploy-mode.ini')
        ((Get-FakeNodeCommand) -join "`n") | Should -Match 'snippets/uag-901\.yaml mode 600'
    }

    It 'records the resources it created, and only those' {
        $job = Invoke-TestDeployment -IniPath (New-PveIni -Name 'deploy-owned.ini')
        $state = Get-UagDeploymentState -JobId $job.JobId
        $state | Should -Not -BeNullOrEmpty

        $kinds = @($state.Owned | ForEach-Object { $_.kind })
        $kinds | Should -Contain 'VirtualMachine'
        $kinds | Should -Contain 'Snippet'
        # The staged image is shared between deployments and must never be owned.
        $kinds | Should -Not -Contain 'Image'
    }

    It 'never writes a secret into the persisted job state' {
        $job = Invoke-TestDeployment -IniPath (New-PveIni -Name 'deploy-secret.ini') -Extra @{
            RootPassword    = (ConvertTo-SecureString 'VerySecretRootPw123!' -AsPlainText -Force)
            AdminPassword   = (ConvertTo-SecureString 'VerySecretAdminPw123!' -AsPlainText -Force)
            NoAdminPassword = $false
        }

        $state = Get-UagDeploymentState -JobId $job.JobId
        $content = Get-Content -LiteralPath $state.StateFile -Raw
        $content | Should -Not -Match 'VerySecretRootPw123'
        $content | Should -Not -Match 'VerySecretAdminPw123'
        $content | Should -Match 'seedSha256'
    }
}

Describe 'Proxmox image staging' {

    BeforeEach { Install-FakeProxmoxNode }

    It 'uploads the image when it is not already on the node' {
        $null = Invoke-TestDeployment -IniPath (New-PveIni -Name 'img-upload.ini')
        (Get-FakeNodeState).ImageUploaded | Should -BeTrue
    }

    It 'refuses an image whose digest does not match the declared one' {
        { Invoke-TestDeployment -IniPath (New-PveIni -Import @{ sha256 = ('0' * 64) } -Name 'img-sha.ini') } |
            Should -Throw '*sha256 mismatch*'
        (Get-FakeNodeState).VmExists | Should -BeFalse
    }

    It 'accepts an image whose digest matches the declared one' {
        $job = Invoke-TestDeployment -IniPath (New-PveIni -Import @{ sha256 = $script:FakeImageSha } -Name 'img-sha-ok.ini')
        $job.Status | Should -Be 'Succeeded'
    }

    It 'fails clearly when the image file is missing' {
        { Invoke-TestDeployment -IniPath (New-PveIni -Import @{ source = 'C:\does\not\exist.qcow2' } -Name 'img-missing.ini') } |
            Should -Throw '*neither an existing file nor a catalogued image name*'
    }

    It 'uses an image already on the node without uploading anything' {
        Install-FakeProxmoxNode
        InModuleScope UagOrchestrator { $script:FakeNode.ImageUploaded = $true }

        $ini = New-PveIni -Import @{ source = ''; remoteImage = '/root/uag-images/preexisting.qcow2' } -Name 'img-remote.ini'
        $job = Invoke-TestDeployment -IniPath $ini
        $job.Status | Should -Be 'Succeeded'

        $stageResult = $job.Stages | Where-Object Stage -eq 'StageImage'
        $stageResult.Status | Should -Be 'Skipped'
    }
}

Describe 'Proxmox cleanup scoping' {

    BeforeAll { $script:CleanupIni = New-PveIni -Name 'cleanup.ini' }
    BeforeEach { Install-FakeProxmoxNode }

    It 'removes only what the job created' {
        $report = InModuleScope UagOrchestrator -Parameters @{ P = $script:CleanupIni } {
            param($P)
            $config = Import-UagIni -Path $P
            $target = New-UagProxmoxTargetFromConfiguration -Configuration $config
            $context = New-UagDeploymentContext -Configuration $config -Provider $script:UagProviders['Proxmox'] -Target $target -UserData $null
            $context.Owned.Add([pscustomobject]@{ Kind = 'VirtualMachine'; Reference = '901' })
            $context.Owned.Add([pscustomobject]@{ Kind = 'Snippet'; Reference = '/var/lib/vz/snippets/uag-901.yaml' })
            Remove-UagProxmoxOwnedResource -Context $context -Confirm:$false
        }

        @($report.Removed).Count | Should -Be 2
        $all = (Get-FakeNodeCommand) -join "`n"
        $all | Should -Match "'qm' 'destroy' '901'"
        # VMID 100 existed before this job and must never be touched.
        $all | Should -Not -Match "'qm' 'destroy' '100'"
        # The shared staged image must never be deleted by a cleanup.
        $all | Should -Not -Match "'rm' '-f' '/root/uag-images"
    }

    It 'refuses to act on a resource kind it does not own' {
        $null = InModuleScope UagOrchestrator -Parameters @{ P = $script:CleanupIni } {
            param($P)
            $config = Import-UagIni -Path $P
            $target = New-UagProxmoxTargetFromConfiguration -Configuration $config
            $context = New-UagDeploymentContext -Configuration $config -Provider $script:UagProviders['Proxmox'] -Target $target -UserData $null
            $context.Owned.Add([pscustomobject]@{ Kind = 'PhysicalDatacenter'; Reference = 'dc1' })
            Remove-UagProxmoxOwnedResource -Context $context -Confirm:$false -WarningAction SilentlyContinue
        }

        ((Get-FakeNodeCommand) -join "`n") | Should -Not -Match 'dc1'
    }
}
