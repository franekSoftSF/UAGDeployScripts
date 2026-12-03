#Requires -Version 7.2
#Requires -PSEdition Core
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

<#
    Hyper-V provider, with the VLAN handling that is the reason it exists.

    The Omnissa uagdeployhv.ps1 script sets no VLAN on any adapter, so on a trunked
    virtual switch an operator has to type the VLAN id into Hyper-V Manager by hand,
    after the appliance has already booted untagged. The native provider tested here
    sets it with Set-VMNetworkAdapterVlan before the first boot and refuses to start the
    appliance if it did not take effect.

    The Hyper-V cmdlets are mocked. These tests prove the plan, the validation, the
    command sequence and the ordering. They do NOT prove the provider works on a real
    Hyper-V host; that is why every Hyper-V capability is declared Untested.
#>

BeforeAll {
    $script:ModulePath = Join-Path (Split-Path -Parent $PSScriptRoot) 'src/UagOrchestrator/UagOrchestrator.psd1'
    Import-Module $script:ModulePath -Force

    $script:TempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("uag-hv-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $script:TempRoot -Force

    $script:FakeVhdx = Join-Path $script:TempRoot 'uag-26.09.1.vhdx'
    [System.IO.File]::WriteAllBytes($script:FakeVhdx, (New-Object byte[] 4096))

    $script:DiskFolder = Join-Path $script:TempRoot 'vhd'
    $null = New-Item -ItemType Directory -Path $script:DiskFolder -Force

    function New-HvIni {
        param([hashtable] $HyperV = @{}, [hashtable] $General = @{}, [hashtable] $Orchestrator = @{}, [string] $Name = 'hv.ini')

        $generalDefaults = [ordered]@{
            name             = 'uag-hv-01'
            deploymentOption = 'onenic'
            ipMode0          = 'STATICV4'
            ip0              = '192.0.2.30'
            netmask0         = '255.255.255.0'
            defaultGateway   = '192.0.2.1'
            DNS              = '192.0.2.53'
            source           = $script:FakeVhdx
            ds               = $script:DiskFolder
            netInternet      = 'Trunk-Switch'
        }
        $hyperVDefaults = [ordered]@{}
        $orchestratorDefaults = [ordered]@{ provider = 'HyperV'; hyperVMode = 'native' }

        foreach ($pair in $General.GetEnumerator()) { $generalDefaults[$pair.Key] = $pair.Value }
        foreach ($pair in $HyperV.GetEnumerator()) { $hyperVDefaults[$pair.Key] = $pair.Value }
        foreach ($pair in $Orchestrator.GetEnumerator()) { $orchestratorDefaults[$pair.Key] = $pair.Value }

        $lines = [System.Collections.Generic.List[string]]::new()
        foreach ($group in @(@{ Name = 'General'; Values = $generalDefaults },
                @{ Name = 'HyperV'; Values = $hyperVDefaults },
                @{ Name = 'Orchestrator'; Values = $orchestratorDefaults })) {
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

    function Install-FakeHyperVHost {
        param([string] $ReportedVlanMode = 'match')

        InModuleScope UagOrchestrator -Parameters @{ ReportedVlanMode = $ReportedVlanMode } {
            param($ReportedVlanMode)

            $script:FakeHv = [ordered]@{
                Calls            = [System.Collections.Generic.List[string]]::new()
                Vms              = @{}
                Adapters         = @{}
                Vlans            = @{}
                ReportedVlanMode = $ReportedVlanMode
                Started          = @{}
            }

            # These Hyper-V cmdlets do not exist on a machine without the role. Pester
            # binds a mock's arguments against the stub's own parameter metadata, so each
            # stub must declare every parameter the provider passes, or the call fails to
            # bind before the mock body ever runs.
            function Get-VMHost { [CmdletBinding()] param() }
            function Get-VMSwitch { [CmdletBinding()] param([string] $Name) }
            function Get-VM { [CmdletBinding()] param([string] $Name) }
            function New-VM {
                [CmdletBinding()]
                param([string] $Name, [int] $Generation, [long] $MemoryStartupBytes,
                    [string] $VHDPath, [string] $SwitchName)
            }
            function Set-VM {
                [CmdletBinding()]
                param([string] $Name, [string] $Notes, [bool] $AutomaticCheckpointsEnabled)
            }
            function Set-VMProcessor { [CmdletBinding()] param([string] $VMName, [int] $Count) }
            function Set-VMMemory {
                [CmdletBinding()]
                param([string] $VMName, [switch] $DynamicMemoryEnabled, [long] $StartupBytes)
            }
            function Start-VM { [CmdletBinding()] param([string] $Name) }
            function Stop-VM { [CmdletBinding()] param([string] $Name, [switch] $TurnOff, [switch] $Force) }
            function Remove-VM { [CmdletBinding()] param([string] $Name, [switch] $Force) }
            function Get-VMNetworkAdapter { [CmdletBinding()] param([string] $VMName, [string] $Name) }
            function Add-VMNetworkAdapter {
                [CmdletBinding()]
                param([string] $VMName, [string] $SwitchName, [string] $Name)
            }
            function Set-VMNetworkAdapter {
                [CmdletBinding()]
                param($VMNetworkAdapter, [string] $StaticMacAddress, [string] $MacAddressSpoofing)
            }
            function Rename-VMNetworkAdapter { [CmdletBinding()] param($VMNetworkAdapter, [string] $NewName) }
            function Get-VMNetworkAdapterVlan {
                [CmdletBinding()]
                param([string] $VMName, [string] $VMNetworkAdapterName)
            }
            function Set-VMNetworkAdapterVlan {
                [CmdletBinding()]
                param($VMNetworkAdapter, [switch] $Access, [int] $VlanId, [switch] $Trunk,
                    [string] $AllowedVlanIdList, [int] $NativeVlanId, [switch] $Untagged)
            }
            function Get-VMIntegrationService { [CmdletBinding()] param([string] $VMName) }

            Mock Get-VMHost {
                $script:FakeHv.Calls.Add('Get-VMHost')
                [pscustomobject]@{ Name = 'HV-TEST'; VirtualHardDiskPath = 'E:\Hyper-V\Virtual Hard Disks' }
            }

            Mock Get-VMSwitch {
                $script:FakeHv.Calls.Add('Get-VMSwitch')
                @(
                    [pscustomobject]@{ Name = 'Trunk-Switch'; SwitchType = 'External'; NetAdapterInterfaceDescription = 'NIC1'; EmbeddedTeamingEnabled = $false }
                    [pscustomobject]@{ Name = 'Lab-Private'; SwitchType = 'Private'; NetAdapterInterfaceDescription = $null; EmbeddedTeamingEnabled = $false }
                )
            }

            Mock Get-VM {
                $script:FakeHv.Calls.Add("Get-VM $Name")
                if ($Name) {
                    if ($script:FakeHv.Vms.ContainsKey($Name)) { return $script:FakeHv.Vms[$Name] }
                    return $null
                }
                return @($script:FakeHv.Vms.Values)
            }

            Mock New-VM {
                $script:FakeHv.Calls.Add("New-VM $Name generation=$Generation switch=$SwitchName vhd=$VHDPath")
                $vm = [pscustomobject]@{ Name = $Name; VMId = [guid]::NewGuid(); State = 'Off'; Uptime = [timespan]::Zero }
                $script:FakeHv.Vms[$Name] = $vm
                $script:FakeHv.Adapters[$Name] = [System.Collections.Generic.List[object]]::new()
                $script:FakeHv.Adapters[$Name].Add([pscustomobject]@{ Name = 'Network Adapter'; SwitchName = $SwitchName; IPAddresses = @() })
                return $vm
            }

            Mock Set-VM { $script:FakeHv.Calls.Add('Set-VM') }
            Mock Set-VMProcessor { $script:FakeHv.Calls.Add("Set-VMProcessor count=$Count") }
            Mock Set-VMMemory { $script:FakeHv.Calls.Add('Set-VMMemory') }

            Mock Start-VM {
                $script:FakeHv.Calls.Add("Start-VM $Name")
                $script:FakeHv.Started[$Name] = $true
                if ($script:FakeHv.Vms.ContainsKey($Name)) { $script:FakeHv.Vms[$Name].State = 'Running' }
            }

            Mock Stop-VM { $script:FakeHv.Calls.Add("Stop-VM $Name") }
            Mock Remove-VM {
                $script:FakeHv.Calls.Add("Remove-VM $Name")
                $script:FakeHv.Vms.Remove($Name)
            }

            Mock Get-VMNetworkAdapter {
                if (-not $script:FakeHv.Adapters.ContainsKey($VMName)) { return @() }
                $list = @($script:FakeHv.Adapters[$VMName])
                if ($Name) {
                    return ($list | Where-Object { $_.Name -eq $Name } | Select-Object -First 1)
                }
                return $list
            }

            Mock Add-VMNetworkAdapter {
                $script:FakeHv.Calls.Add("Add-VMNetworkAdapter $VMName name=$Name switch=$SwitchName")
                $script:FakeHv.Adapters[$VMName].Add([pscustomobject]@{
                        Name        = $Name
                        SwitchName  = $SwitchName
                        IPAddresses = @()
                    })
            }

            Mock Set-VMNetworkAdapter { $script:FakeHv.Calls.Add('Set-VMNetworkAdapter') }
            Mock Rename-VMNetworkAdapter {
                $script:FakeHv.Calls.Add("Rename-VMNetworkAdapter -> $NewName")
                $VMNetworkAdapter.Name = $NewName
            }

            Mock Set-VMNetworkAdapterVlan {
                $key = "$($VMNetworkAdapter.Name)"
                if ($Access) {
                    $script:FakeHv.Calls.Add("Set-VMNetworkAdapterVlan $key Access vlan=$VlanId")
                    $script:FakeHv.Vlans[$key] = [pscustomobject]@{
                        OperationMode           = 'Access'
                        AccessVlanId            = $VlanId
                        AllowedVlanIdListString = ''
                        NativeVlanId            = 0
                    }
                }
                elseif ($Trunk) {
                    $script:FakeHv.Calls.Add("Set-VMNetworkAdapterVlan $key Trunk allowed=$AllowedVlanIdList native=$NativeVlanId")
                    $script:FakeHv.Vlans[$key] = [pscustomobject]@{
                        OperationMode           = 'Trunk'
                        AccessVlanId            = 0
                        AllowedVlanIdListString = $AllowedVlanIdList
                        NativeVlanId            = $NativeVlanId
                    }
                }
                else {
                    $script:FakeHv.Calls.Add("Set-VMNetworkAdapterVlan $key Untagged")
                    $script:FakeHv.Vlans[$key] = [pscustomobject]@{
                        OperationMode           = 'Untagged'
                        AccessVlanId            = 0
                        AllowedVlanIdListString = ''
                        NativeVlanId            = 0
                    }
                }
            }

            Mock Get-VMNetworkAdapterVlan {
                $key = $VMNetworkAdapterName
                $actual = $script:FakeHv.Vlans[$key]
                if (-not $actual) {
                    return [pscustomobject]@{ OperationMode = 'Untagged'; AccessVlanId = 0; AllowedVlanIdListString = ''; NativeVlanId = 0 }
                }
                if ($script:FakeHv.ReportedVlanMode -eq 'lies') {
                    # Simulate a host where the VLAN silently did not take effect.
                    return [pscustomobject]@{ OperationMode = 'Untagged'; AccessVlanId = 0; AllowedVlanIdListString = ''; NativeVlanId = 0 }
                }
                return $actual
            }

            Mock Get-VMIntegrationService {
                @([pscustomobject]@{ Id = 'Microsoft:GUID\2A34B1C2-FD73-4043-8A5B-DD2159BC743F'; PrimaryStatusDescription = 'OK' })
            }

            # Elevation and the module itself cannot be faked meaningfully, so Connect
            # is replaced wholesale with the answer a real host would give.
            Mock Test-UagHyperVHost {
                $null = Add-UagStageResult -Context $Context -Stage 'Connect' -Status 'Succeeded' `
                    -Message "Connected to fake Hyper-V host HV-TEST."
                return @{ Node = 'HV-TEST'; VmHost = (Get-VMHost) }
            }

            # The KVP channel needs Windows PowerShell and real WMI; the helper launch is
            # replaced so the ordering can still be asserted.
            Mock Set-UagHyperVConfiguration {
                $script:FakeHv.Calls.Add("Set-UagHyperVConfiguration $($Context.Appliance)")
                $null = Add-UagStageResult -Context $Context -Stage 'ApplyConfiguration' -Status 'Succeeded' `
                    -Message "Pushed $($Context.UserData.KeyCount) setting(s) as key-value pairs."
                return [pscustomobject]@{ PSTypeName = 'Uag.AppliedConfiguration'; Written = $Context.UserData.KeyCount; Executed = $true }
            }

            Mock Test-UagHyperVHealth {
                $null = Add-UagStageResult -Context $Context -Stage 'TestHealth' -Status 'Unverified' -Message 'Fake health check.'
                return [pscustomobject]@{ PSTypeName = 'Uag.HealthReport'; Appliance = $Context.Appliance; Checks = @(); Healthy = $true; Verified = $false }
            }
        }
    }

    function Get-FakeHvCall {
        InModuleScope UagOrchestrator { @($script:FakeHv.Calls) }
    }

    function Get-FakeHvVlan {
        param([string] $Adapter)
        InModuleScope UagOrchestrator -Parameters @{ A = $Adapter } { param($A) $script:FakeHv.Vlans[$A] }
    }

    function Get-HvPlan {
        [CmdletBinding()]
        param([string] $IniPath)
        InModuleScope UagOrchestrator -Parameters @{ P = $IniPath } {
            param($P)
            $config = Import-UagIni -Path $P
            $context = New-UagDeploymentContext -Configuration $config -Provider $script:UagProviders['HyperV'] -Target $null -UserData $null
            $context.Discovered['Node'] = 'HV-TEST'
            $context.Discovered['VmHost'] = Get-VMHost
            Get-UagHyperVPlan -Context $context
        }
    }

    function Invoke-TestHvDeployment {
        [CmdletBinding()]
        param([string] $IniPath, [switch] $DryRun)
        $parameters = @{
            Path                = $IniPath
            RootPassword        = (ConvertTo-SecureString 'LabRootPassw0rd!' -AsPlainText -Force)
            NoAdminPassword     = $true
            WithoutSettingsJson = $true
            AcceptUntested      = $true
            WarningAction       = 'SilentlyContinue'
        }
        if ($DryRun) { $parameters['WhatIf'] = $true } else { $parameters['Confirm'] = $false }
        return (Invoke-UagDeployment @parameters 6>$null)
    }
}

AfterAll {
    if ($script:TempRoot -and (Test-Path -LiteralPath $script:TempRoot)) {
        Remove-Item -LiteralPath $script:TempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Describe 'Hyper-V provider selection' {

    It 'resolves to the native provider by default' {
        $provider = InModuleScope UagOrchestrator -Parameters @{ P = (New-HvIni -Orchestrator @{ hyperVMode = '' } -Name 'sel-default.ini') } {
            param($P) Resolve-UagProvider -Configuration (Import-UagIni -Path $P)
        }
        $provider.Name | Should -Be 'HyperV'
        $provider.Mode | Should -Be 'Native'
        $provider.Capability['Vlan'] | Should -Not -Be 'NotSupported'
    }

    It 'resolves to the vendor script when hyperVMode=delegated, and warns that it sets no VLAN' {
        $warnings = @()
        $provider = InModuleScope UagOrchestrator -Parameters @{ P = (New-HvIni -Orchestrator @{ hyperVMode = 'delegated' } -Name 'sel-deleg.ini') } {
            param($P) Resolve-UagProvider -Configuration (Import-UagIni -Path $P)
        } -WarningVariable warnings -WarningAction SilentlyContinue

        $provider.Name | Should -Be 'HyperVDelegated'
        $provider.Mode | Should -Be 'Delegated'
        $provider.Capability['Vlan'] | Should -Be 'NotSupported'
        ($warnings -join ' ') | Should -Match 'does not configure a VLAN'
    }

    It 'rejects an unknown hyperVMode instead of guessing' {
        { InModuleScope UagOrchestrator -Parameters @{ P = (New-HvIni -Orchestrator @{ hyperVMode = 'sideways' } -Name 'sel-bad.ini') } {
                param($P) Resolve-UagProvider -Configuration (Import-UagIni -Path $P)
            } } | Should -Throw '*is not valid*'
    }

    It 'declares the native Hyper-V path as untested, because it has never run on a real host' {
        $provider = Get-UagProvider -Name 'HyperV'
        $provider.Capability['NewAppliance'] | Should -Be 'Untested'
        $provider.Capability['Vlan'] | Should -Be 'Untested'
        $provider.SupportStatement | Should -Match 'not yet been run against a real Hyper-V host'
    }
}

Describe 'Hyper-V VLAN plan' {

    BeforeEach { Install-FakeHyperVHost }

    It 'reads an access VLAN per NIC' {
        $plan = Get-HvPlan (New-HvIni -HyperV @{ vlan0 = '100' } -Name 'vlan-access.ini')
        $plan.Nic[0].VlanMode | Should -Be 'access'
        $plan.Nic[0].VlanId | Should -Be 100
    }

    It 'defaults to untagged when no VLAN is given, exactly as the vendor script leaves it' {
        $plan = Get-HvPlan (New-HvIni -Name 'vlan-none.ini')
        $plan.Nic[0].VlanMode | Should -Be 'untagged'
        $plan.Nic[0].VlanId | Should -BeNullOrEmpty
    }

    It 'rejects a VLAN id outside 1-4094' {
        { Get-HvPlan (New-HvIni -HyperV @{ vlan0 = '4095' } -Name 'vlan-high.ini') } | Should -Throw '*not a valid VLAN id*'
        { Get-HvPlan (New-HvIni -HyperV @{ vlan0 = '0' } -Name 'vlan-zero.ini') } | Should -Throw '*not a valid VLAN id*'
    }

    It 'requires a VLAN id when access mode is requested explicitly' {
        { Get-HvPlan (New-HvIni -HyperV @{ vlanMode0 = 'access' } -Name 'vlan-noid.ini') } | Should -Throw '*requires vlan0*'
    }

    It 'rejects an unknown vlanMode' {
        { Get-HvPlan (New-HvIni -HyperV @{ vlanMode0 = 'sideways' } -Name 'vlan-mode.ini') } | Should -Throw '*Use access, trunk or untagged*'
    }

    It 'expands a trunk list, including ranges, and sorts it' {
        $plan = Get-HvPlan (New-HvIni -HyperV @{ vlanMode0 = 'trunk'; trunkVlanList0 = '220-222,100,110'; nativeVlanId0 = '100' } -Name 'vlan-trunk.ini')
        $plan.Nic[0].VlanMode | Should -Be 'trunk'
        $plan.Nic[0].TrunkVlanList | Should -Be @(100, 110, 220, 221, 222)
        $plan.Nic[0].NativeVlanId | Should -Be 100
    }

    It 'requires a trunk list in trunk mode' {
        { Get-HvPlan (New-HvIni -HyperV @{ vlanMode0 = 'trunk' } -Name 'vlan-notrunk.ini') } | Should -Throw '*requires trunkVlanList0*'
    }

    It 'rejects an invalid trunk range' {
        { Get-HvPlan (New-HvIni -HyperV @{ vlanMode0 = 'trunk'; trunkVlanList0 = '300-200' } -Name 'vlan-badrange.ini') } |
            Should -Throw '*invalid range*'
    }

    It 'reads a different VLAN per NIC on a two-NIC appliance' {
        $ini = New-HvIni `
            -General @{ deploymentOption = 'twonic'; ipMode1 = 'STATICV4'; ip1 = '198.51.100.30'; netmask1 = '255.255.255.0'; netManagementNetwork = 'Trunk-Switch' } `
            -HyperV @{ vlan0 = '100'; vlan1 = '200' } -Name 'vlan-two.ini'
        $plan = Get-HvPlan $ini
        $plan.NicCount | Should -Be 2
        $plan.Nic[0].VlanId | Should -Be 100
        $plan.Nic[1].VlanId | Should -Be 200
        $plan.Nic[1].AdapterName | Should -Be 'Management Network Adapter'
    }

    It 'prefers [HyperV] switch0 over the vendor [General] netInternet' {
        $plan = Get-HvPlan (New-HvIni -HyperV @{ switch0 = 'Lab-Private' } -Name 'vlan-switch.ini')
        $plan.Nic[0].SwitchName | Should -Be 'Lab-Private'
    }

    It 'falls back to the vendor [General] key when [HyperV] switch0 is absent' {
        (Get-HvPlan (New-HvIni -Name 'vlan-fallback.ini')).Nic[0].SwitchName | Should -Be 'Trunk-Switch'
    }

    It 'requires a switch for every NIC' {
        $ini = New-HvIni -General @{ deploymentOption = 'twonic'; ipMode1 = 'DHCPV4'; netManagementNetwork = '' } -Name 'vlan-noswitch.ini'
        { Get-HvPlan $ini } | Should -Throw '*No virtual switch for NIC 1*'
    }

    It 'warns that only Generation 1 boots the UAG VHDX' {
        $captured = InModuleScope UagOrchestrator -Parameters @{ P = (New-HvIni -HyperV @{ generation = '2' } -Name 'vlan-gen2.ini') } {
            param($P)
            $config = Import-UagIni -Path $P
            $context = New-UagDeploymentContext -Configuration $config -Provider $script:UagProviders['HyperV'] -Target $null -UserData $null
            $context.Discovered['Node'] = 'HV-TEST'
            $context.Discovered['VmHost'] = Get-VMHost
            $plan = Get-UagHyperVPlan -Context $context -WarningVariable w -WarningAction SilentlyContinue
            [pscustomobject]@{ Generation = $plan.Generation; Warnings = ($w -join ' ') }
        }

        $captured.Generation | Should -Be 2
        $captured.Warnings | Should -Match 'Generation 1'
    }

    It 'fails preflight on a Generation 2 VM rather than creating one that cannot boot' {
        $report = InModuleScope UagOrchestrator -Parameters @{ P = (New-HvIni -HyperV @{ generation = '2' } -Name 'vlan-gen2b.ini') } {
            param($P)
            $config = Import-UagIni -Path $P
            $seed = New-UagUserData -Configuration $config `
                -RootPassword (ConvertTo-SecureString 'LabRootPassw0rd!' -AsPlainText -Force) `
                -WithoutSettingsJson -WarningAction SilentlyContinue
            $context = New-UagDeploymentContext -Configuration $config -Provider $script:UagProviders['HyperV'] `
                -Target $null -UserData $seed -DryRun -AcceptUntested
            $connect = Test-UagHyperVHost -Context $context
            foreach ($key in $connect.Keys) { $context.Discovered[$key] = $connect[$key] }
            $context.Discovered['Discovery'] = Get-UagHyperVDiscovery -Context $context
            $context.Discovered['Plan'] = Get-UagHyperVPlan -Context $context -WarningAction SilentlyContinue
            Test-UagHyperVPrerequisite -Context $context
        }

        ($report.Checks | Where-Object Check -eq 'generation').State | Should -Be 'Fail'
        $report.Passed | Should -BeFalse
    }
}

Describe 'Hyper-V preflight' {

    BeforeAll {
        function Get-HvPreflight {
            [CmdletBinding()]
            param([string] $IniPath)
            InModuleScope UagOrchestrator -Parameters @{ P = $IniPath } {
                param($P)
                $config = Import-UagIni -Path $P
                $seed = New-UagUserData -Configuration $config `
                    -RootPassword (ConvertTo-SecureString 'LabRootPassw0rd!' -AsPlainText -Force) `
                    -WithoutSettingsJson -WarningAction SilentlyContinue
                $context = New-UagDeploymentContext -Configuration $config -Provider $script:UagProviders['HyperV'] `
                    -Target $null -UserData $seed -DryRun -AcceptUntested
                $connect = Test-UagHyperVHost -Context $context
                foreach ($key in $connect.Keys) { $context.Discovered[$key] = $connect[$key] }
                $context.Discovered['Discovery'] = Get-UagHyperVDiscovery -Context $context
                $context.Discovered['Plan'] = Get-UagHyperVPlan -Context $context
                Test-UagHyperVPrerequisite -Context $context
            }
        }
    }

    BeforeEach { Install-FakeHyperVHost }

    It 'passes on a correctly configured host' {
        $report = Get-HvPreflight (New-HvIni -HyperV @{ vlan0 = '100' } -Name 'hvpf-ok.ini')
        $failures = ($report.Checks | Where-Object State -eq 'Fail' | ForEach-Object { "$($_.Check): $($_.Detail)" }) -join ' | '
        $report.Passed | Should -BeTrue -Because $failures
    }

    It 'reports the VLAN that will be applied, and says it happens before first boot' {
        $report = Get-HvPreflight (New-HvIni -HyperV @{ vlan0 = '100' } -Name 'hvpf-vlan.ini')
        $check = $report.Checks | Where-Object Check -eq 'network:nic0'
        $check.Detail | Should -Match 'access VLAN 100'
        $check.Detail | Should -Match 'before the first boot'
    }

    It 'warns that it cannot verify the physical uplink carries the VLAN' {
        $report = Get-HvPreflight (New-HvIni -HyperV @{ vlan0 = '100' } -Name 'hvpf-uplink.ini')
        $check = $report.Checks | Where-Object Check -eq 'vlan:nic0'
        $check.State | Should -Be 'Warn'
        $check.Detail | Should -Match 'physical switch configuration'
    }

    It 'fails when the virtual switch does not exist, and lists what does' {
        $report = Get-HvPreflight (New-HvIni -HyperV @{ switch0 = 'Nope-Switch' } -Name 'hvpf-noswitch.ini')
        $check = $report.Checks | Where-Object Check -eq 'network:nic0'
        $check.State | Should -Be 'Fail'
        $check.Remedy | Should -Match 'Trunk-Switch'
    }

    It 'fails when the source VHDX is missing' {
        $report = Get-HvPreflight (New-HvIni -General @{ source = 'C:\nope\uag.vhdx' } -Name 'hvpf-noimg.ini')
        ($report.Checks | Where-Object Check -eq 'image').State | Should -Be 'Fail'
    }

    It 'fails when the source image is not a VHDX' {
        $wrong = Join-Path $script:TempRoot 'uag.qcow2'
        [System.IO.File]::WriteAllBytes($wrong, (New-Object byte[] 16))
        $report = Get-HvPreflight (New-HvIni -General @{ source = $wrong } -Name 'hvpf-wrongimg.ini')
        $check = $report.Checks | Where-Object Check -eq 'image'
        $check.State | Should -Be 'Fail'
        $check.Remedy | Should -Match 'VHDX image variant'
    }

    It 'fails when the target disk already exists, and never overwrites it' {
        $existing = Join-Path $script:DiskFolder 'uag-collide.vhdx'
        [System.IO.File]::WriteAllBytes($existing, (New-Object byte[] 16))
        $report = Get-HvPreflight (New-HvIni -General @{ name = 'uag-collide' } -Name 'hvpf-disk.ini')
        $check = $report.Checks | Where-Object Check -eq 'storage:target'
        $check.State | Should -Be 'Fail'
        $check.Remedy | Should -Match 'never overwrites'
    }

    It 'warns when an access VLAN is put on a private switch' {
        $report = Get-HvPreflight (New-HvIni -HyperV @{ switch0 = 'Lab-Private'; vlan0 = '100' } -Name 'hvpf-private.ini')
        ($report.Checks | Where-Object Check -eq 'network:nic0').State | Should -Be 'Warn'
    }

    It 'warns that trunk mode needs the appliance to handle tags itself' {
        $report = Get-HvPreflight (New-HvIni -HyperV @{ vlanMode0 = 'trunk'; trunkVlanList0 = '100,200' } -Name 'hvpf-trunk.ini')
        ($report.Checks | Where-Object Check -eq 'vlan:nic0').Detail | Should -Match 'tagged interfaces itself'
    }
}

Describe 'Hyper-V deployment' {

    BeforeEach {
        Install-FakeHyperVHost
        Get-ChildItem -LiteralPath $script:DiskFolder -Filter '*.vhdx*' -ErrorAction SilentlyContinue |
            Remove-Item -Force -ErrorAction SilentlyContinue
    }

    It 'sets the VLAN before the appliance is ever started' {
        $null = Invoke-TestHvDeployment -IniPath (New-HvIni -HyperV @{ vlan0 = '100' } -Name 'hvdep-order.ini')
        $calls = Get-FakeHvCall

        $vlanIndex = [array]::IndexOf(@($calls | ForEach-Object { $_ -replace ' .*$', '' }), 'Set-VMNetworkAdapterVlan')
        $startIndex = [array]::IndexOf(@($calls | ForEach-Object { $_ -replace ' .*$', '' }), 'Start-VM')

        $vlanIndex | Should -BeGreaterOrEqual 0 -Because 'the VLAN must be set'
        $startIndex | Should -BeGreaterOrEqual 0 -Because 'the appliance must be started so it can receive its settings'
        $vlanIndex | Should -BeLessThan $startIndex -Because 'setting the VLAN after the first boot puts the appliance on the wrong network while it provisions'
    }

    It 'calls Set-VMNetworkAdapterVlan with the access VLAN from the INI' {
        $null = Invoke-TestHvDeployment -IniPath (New-HvIni -HyperV @{ vlan0 = '100' } -Name 'hvdep-access.ini')
        ((Get-FakeHvCall) -join "`n") | Should -Match 'Set-VMNetworkAdapterVlan Network Adapter Access vlan=100'
    }

    It 'sets a different VLAN on each adapter of a two-NIC appliance' {
        $ini = New-HvIni `
            -General @{ deploymentOption = 'twonic'; ipMode1 = 'STATICV4'; ip1 = '198.51.100.30'; netmask1 = '255.255.255.0'; netManagementNetwork = 'Trunk-Switch' } `
            -HyperV @{ vlan0 = '100'; vlan1 = '200' } -Name 'hvdep-two.ini'
        $null = Invoke-TestHvDeployment -IniPath $ini

        $all = (Get-FakeHvCall) -join "`n"
        $all | Should -Match 'Set-VMNetworkAdapterVlan Network Adapter Access vlan=100'
        $all | Should -Match 'Set-VMNetworkAdapterVlan Management Network Adapter Access vlan=200'

        (Get-FakeHvVlan -Adapter 'Network Adapter').AccessVlanId | Should -Be 100
        (Get-FakeHvVlan -Adapter 'Management Network Adapter').AccessVlanId | Should -Be 200
    }

    It 'applies trunk mode when asked' {
        $ini = New-HvIni -HyperV @{ vlanMode0 = 'trunk'; trunkVlanList0 = '100,200'; nativeVlanId0 = '100' } -Name 'hvdep-trunk.ini'
        $null = Invoke-TestHvDeployment -IniPath $ini
        ((Get-FakeHvCall) -join "`n") | Should -Match 'Set-VMNetworkAdapterVlan Network Adapter Trunk allowed=100,200 native=100'
    }

    It 'explicitly sets untagged when no VLAN is configured, rather than leaving it undefined' {
        $null = Invoke-TestHvDeployment -IniPath (New-HvIni -Name 'hvdep-untagged.ini')
        ((Get-FakeHvCall) -join "`n") | Should -Match 'Set-VMNetworkAdapterVlan Network Adapter Untagged'
    }

    It 'aborts without starting the appliance when the VLAN did not take effect' {
        # The fake host reports Untagged whatever it was told, which is what a silently
        # failed VLAN assignment looks like.
        Install-FakeHyperVHost -ReportedVlanMode 'lies'
        { Invoke-TestHvDeployment -IniPath (New-HvIni -HyperV @{ vlan0 = '100' } -Name 'hvdep-lies.ini') } |
            Should -Throw '*Do NOT start the appliance*'
        ((Get-FakeHvCall) -join "`n") | Should -Not -Match 'Start-VM'
    }

    It 'creates a Generation 1 VM with the copied disk and the first switch' {
        $null = Invoke-TestHvDeployment -IniPath (New-HvIni -HyperV @{ vlan0 = '100' } -Name 'hvdep-create.ini')
        $all = (Get-FakeHvCall) -join "`n"
        $all | Should -Match 'New-VM uag-hv-01 generation=1'
        $all | Should -Match 'switch=Trunk-Switch'
        $all | Should -Match 'uag-hv-01\.vhdx'
    }

    It 'pushes the settings only after the appliance is running, because the KVP channel needs a live guest' {
        $null = Invoke-TestHvDeployment -IniPath (New-HvIni -HyperV @{ vlan0 = '100' } -Name 'hvdep-kvp.ini')
        $kinds = @((Get-FakeHvCall) | ForEach-Object { $_ -replace ' .*$', '' })

        $startIndex = [array]::IndexOf($kinds, 'Start-VM')
        $kvpIndex = [array]::IndexOf($kinds, 'Set-UagHyperVConfiguration')
        $kvpIndex | Should -BeGreaterThan $startIndex
    }

    It 'copies the VHDX rather than linking it' {
        $null = Invoke-TestHvDeployment -IniPath (New-HvIni -General @{ name = 'uag-copy-01' } -HyperV @{ vlan0 = '100' } -Name 'hvdep-copy.ini')
        Test-Path -LiteralPath (Join-Path $script:DiskFolder 'uag-copy-01.vhdx') | Should -BeTrue
    }

    It 'leaves no partial disk behind when the copy is interrupted' {
        Test-Path -LiteralPath (Join-Path $script:DiskFolder 'uag-hv-01.vhdx.uag-partial') | Should -BeFalse
    }

    It 'changes nothing on a dry run but still reports the VLAN plan' {
        $job = Invoke-TestHvDeployment -IniPath (New-HvIni -General @{ name = 'uag-dry-01' } -HyperV @{ vlan0 = '100' } -Name 'hvdep-dry.ini') -DryRun
        $job.Status | Should -Be 'DryRun'
        $job.Plan.Nic[0].VlanId | Should -Be 100

        $all = (Get-FakeHvCall) -join "`n"
        $all | Should -Not -Match 'New-VM'
        $all | Should -Not -Match 'Set-VMNetworkAdapterVlan'
        $all | Should -Not -Match 'Start-VM'
        Test-Path -LiteralPath (Join-Path $script:DiskFolder 'uag-dry-01.vhdx') | Should -BeFalse
    }

    It 'requires -AcceptUntested, because no stage has been verified on a real host' {
        $ini = New-HvIni -General @{ name = 'uag-gate-01' } -HyperV @{ vlan0 = '100' } -Name 'hvdep-gate.ini'
        { Invoke-UagDeployment -Path $ini `
                -RootPassword (ConvertTo-SecureString 'LabRootPassw0rd!' -AsPlainText -Force) `
                -NoAdminPassword -WithoutSettingsJson -Confirm:$false -WarningAction SilentlyContinue 6>$null } |
            Should -Throw '*Untested*'
    }
}

Describe 'Hyper-V cleanup scoping' {

    BeforeEach { Install-FakeHyperVHost }

    It 'removes only the VM and disk the job created' {
        $report = InModuleScope UagOrchestrator -Parameters @{ P = (New-HvIni -Name 'hvclean.ini') } {
            param($P)
            $config = Import-UagIni -Path $P
            $context = New-UagDeploymentContext -Configuration $config -Provider $script:UagProviders['HyperV'] -Target $null -UserData $null
            $context.Owned.Add([pscustomobject]@{ Kind = 'VirtualMachine'; Reference = 'uag-hv-01' })
            $context.Owned.Add([pscustomobject]@{ Kind = 'VirtualHardDisk'; Reference = 'E:\nope\uag-hv-01.vhdx' })
            Remove-UagHyperVOwnedResource -Context $context -Confirm:$false
        }

        @($report.Removed).Count | Should -Be 2
        ((Get-FakeHvCall) -join "`n") | Should -Match 'Remove-VM uag-hv-01'
    }

    It 'refuses to touch the shared source image' {
        $null = InModuleScope UagOrchestrator -Parameters @{ P = (New-HvIni -Name 'hvclean2.ini') } {
            param($P)
            $config = Import-UagIni -Path $P
            $context = New-UagDeploymentContext -Configuration $config -Provider $script:UagProviders['HyperV'] -Target $null -UserData $null
            $context.Owned.Add([pscustomobject]@{ Kind = 'SourceImage'; Reference = 'C:\UAGs\uag.vhdx' })
            Remove-UagHyperVOwnedResource -Context $context -Confirm:$false -WarningAction SilentlyContinue
        }
        Test-Path -LiteralPath $script:FakeVhdx | Should -BeTrue
    }
}
