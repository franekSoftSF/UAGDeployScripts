#Requires -Version 7.2
#Requires -PSEdition Core
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

<#
    Project-level orchestration: the provider matrix, CSV fan-out and batch runs.

    The provider matrix tests are deliberately strict about honesty. A capability table
    that drifts away from what the code does is worse than no table at all, because an
    operator plans a deployment from it.
#>

BeforeAll {
    $script:ModulePath = Join-Path (Split-Path -Parent $PSScriptRoot) 'src/UagOrchestrator/UagOrchestrator.psd1'
    Import-Module $script:ModulePath -Force

    $script:RepoRoot = Split-Path -Parent $PSScriptRoot
    $script:TempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("uag-orch-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $script:TempRoot -Force
}

AfterAll {
    if ($script:TempRoot -and (Test-Path -LiteralPath $script:TempRoot)) {
        Remove-Item -LiteralPath $script:TempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Describe 'provider matrix' {

    It 'registers every platform the project claims to support' {
        $names = @((Get-UagProvider).Name)
        foreach ($expected in @('Proxmox', 'VSphere', 'HyperV', 'HyperVDelegated', 'Nutanix', 'OpenShift')) {
            $names | Should -Contain $expected
        }
    }

    It 'gives every provider a support statement that says who verified it' {
        foreach ($provider in Get-UagProvider) {
            $provider.SupportStatement | Should -Not -BeNullOrEmpty
            $provider.SupportStatement.Length | Should -BeGreaterThan 80 -Because "'$($provider.Name)' needs a statement an operator can act on"
        }
    }

    It 'never claims Omnissa supports Proxmox' {
        $proxmox = Get-UagProvider -Name 'Proxmox'
        $proxmox.Status | Should -Match 'Community'
        $proxmox.SupportStatement | Should -Match 'NOT a platform Omnissa lists as supported'
    }

    It 'says plainly that the delegated providers were never run by this project' {
        foreach ($name in @('VSphere', 'HyperVDelegated', 'Nutanix', 'OpenShift')) {
            (Get-UagProvider -Name $name).Status | Should -Match 'not verified by this project'
        }
    }

    It 'declares only states the capability gate understands' {
        $allowed = @('Implemented', 'Delegated', 'Untested', 'NotSupported')
        foreach ($provider in Get-UagProvider) {
            foreach ($key in $provider.Capability.Keys) {
                $provider.Capability[$key] | Should -BeIn $allowed -Because "'$($provider.Name)'.$key"
            }
        }
    }

    It 'refuses a capability the provider declares NotSupported' {
        { InModuleScope UagOrchestrator {
                Assert-UagCapability -Provider $script:UagProviders['Proxmox'] -Capability 'StaticIPv6'
            } } | Should -Throw '*does not support*'
    }

    It 'refuses a capability the provider declares Untested unless it is accepted' {
        { InModuleScope UagOrchestrator {
                Assert-UagCapability -Provider $script:UagProviders['Proxmox'] -Capability 'ConvertVmdk'
            } } | Should -Throw '*Untested*'

        { InModuleScope UagOrchestrator {
                Assert-UagCapability -Provider $script:UagProviders['Proxmox'] -Capability 'ConvertVmdk' -AcceptUntested -WarningAction SilentlyContinue
            } } | Should -Not -Throw
    }

    It 'refuses an undeclared capability rather than assuming it works' {
        { InModuleScope UagOrchestrator {
                Assert-UagCapability -Provider $script:UagProviders['Proxmox'] -Capability 'TimeTravel'
            } } | Should -Throw '*does not support*'
    }

    It 'only marks a capability Implemented where this project drives the platform itself' {
        # A delegated provider cannot honestly claim to implement appliance creation.
        foreach ($name in @('VSphere', 'HyperVDelegated', 'Nutanix', 'OpenShift')) {
            (Get-UagProvider -Name $name).Capability['NewAppliance'] | Should -Be 'Delegated'
        }
        (Get-UagProvider -Name 'Proxmox').Capability['NewAppliance'] | Should -Be 'Implemented'
    }

    It 'reports VLAN support truthfully per provider' {
        (Get-UagProvider -Name 'Proxmox').Capability['Vlan'] | Should -Be 'Implemented'
        (Get-UagProvider -Name 'HyperV').Capability['Vlan'] | Should -Be 'Untested'
        # The vendor Hyper-V script sets no VLAN at all, so claiming anything else here
        # would send an operator to Hyper-V Manager without warning.
        (Get-UagProvider -Name 'HyperVDelegated').Capability['Vlan'] | Should -Be 'NotSupported'
    }

    It 'lists the capability table as rows for a report' {
        $rows = @(Get-UagProvider -Name 'Proxmox' -Capability)
        $rows.Count | Should -BeGreaterThan 10
        $rows[0].PSObject.Properties.Name | Should -Contain 'State'
    }
}

Describe 'provider resolution' {

    BeforeAll {
        function New-ResolveIni {
            param([string] $Body, [string] $Name)
            $path = Join-Path $script:TempRoot $Name
            [System.IO.File]::WriteAllText($path, $Body, [System.Text.UTF8Encoding]::new($false))
            return $path
        }
    }

    It 'detects Proxmox from its own section' {
        $path = New-ResolveIni "[General]`nname=x`n`n[Proxmox]`nsshHost=pve`n" 'res-pve.ini'
        $provider = InModuleScope UagOrchestrator -Parameters @{ P = $path } {
            param($P) Resolve-UagProvider -Configuration (Import-UagIni -Path $P)
        }
        $provider.Name | Should -Be 'Proxmox'
    }

    It 'detects Nutanix and OpenShift from their own sections' {
        foreach ($pair in @(@{ Section = 'Nutanix'; Expect = 'Nutanix' }, @{ Section = 'OpenShift'; Expect = 'OpenShift' })) {
            $path = New-ResolveIni "[General]`nname=x`n`n[$($pair.Section)]`nsomething=y`n" "res-$($pair.Section).ini"
            $provider = InModuleScope UagOrchestrator -Parameters @{ P = $path } {
                param($P) Resolve-UagProvider -Configuration (Import-UagIni -Path $P)
            }
            $provider.Name | Should -Be $pair.Expect
        }
    }

    It 'refuses to guess when two provider sections are present' {
        $path = New-ResolveIni "[General]`nname=x`n`n[Proxmox]`nsshHost=pve`n`n[Nutanix]`ncluster=c`n" 'res-both.ini'
        { InModuleScope UagOrchestrator -Parameters @{ P = $path } {
                param($P) Resolve-UagProvider -Configuration (Import-UagIni -Path $P)
            } } | Should -Throw '*more than one provider section*'
    }

    It 'refuses to guess when no provider section is present' {
        $path = New-ResolveIni "[General]`nname=x`n" 'res-none.ini'
        { InModuleScope UagOrchestrator -Parameters @{ P = $path } {
                param($P) Resolve-UagProvider -Configuration (Import-UagIni -Path $P)
            } } | Should -Throw '*Could not determine the target platform*'
    }

    It 'never auto-detects vSphere, whose settings live in [General]' {
        # [General] is in every file, so auto-detecting vSphere would hijack every INI.
        (Get-UagProvider -Name 'VSphere').AutoDetect | Should -BeFalse
        $path = New-ResolveIni "[General]`nname=x`nsource=a.ova`ntarget=vi://x`nds=d`nnetInternet=n`n" 'res-vs.ini'
        { InModuleScope UagOrchestrator -Parameters @{ P = $path } {
                param($P) Resolve-UagProvider -Configuration (Import-UagIni -Path $P)
            } } | Should -Throw '*Could not determine*'
    }

    It 'honours an explicit [Orchestrator] provider' {
        $path = New-ResolveIni "[General]`nname=x`nsource=a.ova`n`n[Orchestrator]`nprovider=VSphere`n" 'res-explicit.ini'
        $provider = InModuleScope UagOrchestrator -Parameters @{ P = $path } {
            param($P) Resolve-UagProvider -Configuration (Import-UagIni -Path $P)
        }
        $provider.Name | Should -Be 'VSphere'
    }

    It 'rejects an unknown provider name instead of falling back' {
        $path = New-ResolveIni "[General]`nname=x`n`n[Orchestrator]`nprovider=Xen`n" 'res-unknown.ini'
        { InModuleScope UagOrchestrator -Parameters @{ P = $path } {
                param($P) Resolve-UagProvider -Configuration (Import-UagIni -Path $P)
            } } | Should -Throw '*is not a known provider*'
    }
}

Describe 'Import-UagApplianceCsv' {

    BeforeAll {
        $script:TemplateIni = Join-Path $script:TempRoot 'template.ini'
        [System.IO.File]::WriteAllLines($script:TemplateIni, @(
                '# shared settings'
                '[General]'
                'name=placeholder'
                'deploymentOption=onenic'
                'ipMode0=STATICV4'
                'netmask0=255.255.255.0'
                'defaultGateway=192.0.2.1'
                'DNS=192.0.2.53'
                ''
                '[Proxmox]'
                'sshHost=pve-test'
                'diskStorage=local-lvm'
                'snippetStorage=local'
                'bridge0=vmbr10'
                'cores=2'
                'memory=4096'
                ''
                '[Import]'
                'source=C:\UAGs\uag.qcow2'
                ''
                '[Orchestrator]'
                'provider=Proxmox'
            ), [System.Text.UTF8Encoding]::new($false))

        function New-TestCsv {
            param([string[]] $Lines, [string] $Name)
            $path = Join-Path $script:TempRoot $Name
            [System.IO.File]::WriteAllLines($path, $Lines, [System.Text.UTF8Encoding]::new($false))
            return $path
        }
    }

    It 'generates one complete INI per row from a ten-appliance CSV' {
        $rows = @('name,vmid,ip0,bridge0')
        1..10 | ForEach-Object { $rows += ("uag-lab-{0:d2},{1},192.0.2.{2},vmbr10" -f $_, (910 + $_), (100 + $_)) }
        $csv = New-TestCsv -Lines $rows -Name 'ten.csv'
        $out = Join-Path $script:TempRoot 'generated-ten'

        $generated = @(Import-UagApplianceCsv -Path $csv -Template $script:TemplateIni -OutputDirectory $out -Force)

        $generated.Count | Should -Be 10
        foreach ($item in $generated) {
            Test-Path -LiteralPath $item.Path | Should -BeTrue
            $config = Import-UagIni -Path $item.Path
            $config.Warnings.Count | Should -Be 0 -Because "'$($item.Appliance)' must parse cleanly"
            Get-UagSetting -Configuration $config -Section 'General' -Name 'name' | Should -Be $item.Appliance
            # Shared template values must survive into every generated file.
            Get-UagSetting -Configuration $config -Section 'General' -Name 'DNS' | Should -Be '192.0.2.53'
            Get-UagSetting -Configuration $config -Section 'Proxmox' -Name 'snippetStorage' | Should -Be 'local'
        }

        (Import-UagIni -Path $generated[0].Path | ForEach-Object { Get-UagSetting -Configuration $_ -Section 'Proxmox' -Name 'vmid' }) | Should -Be '911'
        (Import-UagIni -Path $generated[9].Path | ForEach-Object { Get-UagSetting -Configuration $_ -Section 'General' -Name 'ip0' }) | Should -Be '192.0.2.110'
    }

    It 'routes an unqualified column to the section the key belongs to' {
        $csv = New-TestCsv -Lines @('name,vmid,ip0,source') -Name 'route-head.csv'
        $csv = New-TestCsv -Lines @('name,vmid,ip0,source', 'uag-route,951,192.0.2.51,C:\UAGs\other.qcow2') -Name 'route.csv'
        $out = Join-Path $script:TempRoot 'generated-route'
        $generated = @(Import-UagApplianceCsv -Path $csv -Template $script:TemplateIni -OutputDirectory $out -Force)

        $config = Import-UagIni -Path $generated[0].Path
        Get-UagSetting -Configuration $config -Section 'Proxmox' -Name 'vmid' | Should -Be '951'
        Get-UagSetting -Configuration $config -Section 'General' -Name 'ip0' | Should -Be '192.0.2.51'
        Get-UagSetting -Configuration $config -Section 'Import' -Name 'source' | Should -Be 'C:\UAGs\other.qcow2'
    }

    It 'honours an explicit Section.Key column' {
        $csv = New-TestCsv -Lines @('name,HyperV.vlan0,General.DNS', 'uag-qual,100,198.51.100.53') -Name 'qualified.csv'
        $out = Join-Path $script:TempRoot 'generated-qualified'
        $generated = @(Import-UagApplianceCsv -Path $csv -Template $script:TemplateIni -OutputDirectory $out -Force)

        $config = Import-UagIni -Path $generated[0].Path
        Get-UagSetting -Configuration $config -Section 'HyperV' -Name 'vlan0' | Should -Be '100'
        Get-UagSetting -Configuration $config -Section 'General' -Name 'DNS' | Should -Be '198.51.100.53'
    }

    It 'leaves the template value in place for an empty cell' {
        $csv = New-TestCsv -Lines @('name,vmid,DNS', 'uag-empty,961,') -Name 'empty.csv'
        $out = Join-Path $script:TempRoot 'generated-empty'
        $generated = @(Import-UagApplianceCsv -Path $csv -Template $script:TemplateIni -OutputDirectory $out -Force)
        Get-UagSetting -Configuration (Import-UagIni -Path $generated[0].Path) -Section 'General' -Name 'DNS' |
            Should -Be '192.0.2.53'
    }

    It 'refuses a CSV column that looks secret-bearing' {
        $csv = New-TestCsv -Lines @('name,rootPassword', 'uag-bad,hunter2') -Name 'secret.csv'
        $out = Join-Path $script:TempRoot 'generated-secret'
        { Import-UagApplianceCsv -Path $csv -Template $script:TemplateIni -OutputDirectory $out -Force } |
            Should -Throw '*must not live in a CSV*'
    }

    It 'refuses duplicate appliance names, which would collide as VM names and file names' {
        $csv = New-TestCsv -Lines @('name,vmid', 'uag-dup,971', 'uag-dup,972') -Name 'dup.csv'
        $out = Join-Path $script:TempRoot 'generated-dup'
        { Import-UagApplianceCsv -Path $csv -Template $script:TemplateIni -OutputDirectory $out -Force } |
            Should -Throw '*appears twice*'
    }

    It 'refuses an appliance name that cannot be a VM name' {
        $csv = New-TestCsv -Lines @('name,vmid', 'bad name,981') -Name 'badname.csv'
        $out = Join-Path $script:TempRoot 'generated-badname'
        { Import-UagApplianceCsv -Path $csv -Template $script:TemplateIni -OutputDirectory $out -Force } |
            Should -Throw '*not usable*'
    }

    It 'requires a name column and says which columns it did find' {
        $csv = New-TestCsv -Lines @('vmid,ip0', '991,192.0.2.91') -Name 'noname.csv'
        $out = Join-Path $script:TempRoot 'generated-noname'
        { Import-UagApplianceCsv -Path $csv -Template $script:TemplateIni -OutputDirectory $out -Force } |
            Should -Throw '*Columns found: vmid, ip0*'
    }

    It 'refuses to overwrite a generated file without -Force' {
        $csv = New-TestCsv -Lines @('name,vmid', 'uag-once,995') -Name 'once.csv'
        $out = Join-Path $script:TempRoot 'generated-once'
        $null = Import-UagApplianceCsv -Path $csv -Template $script:TemplateIni -OutputDirectory $out
        { Import-UagApplianceCsv -Path $csv -Template $script:TemplateIni -OutputDirectory $out } |
            Should -Throw '*already exists*'
    }

    It 'validates each generated file when asked' {
        $csv = New-TestCsv -Lines @('name,vmid,ip0', 'uag-val,996,192.0.2.96') -Name 'val.csv'
        $out = Join-Path $script:TempRoot 'generated-val'
        $generated = @(Import-UagApplianceCsv -Path $csv -Template $script:TemplateIni -OutputDirectory $out -Force -Validate)
        $generated[0].Valid | Should -BeTrue
        $generated[0].Validation.Checks | Should -Not -BeNullOrEmpty
    }

    It 'does not let one row leak into the next' {
        $csv = New-TestCsv -Lines @('name,vmid,DNS', 'uag-r1,997,198.51.100.1', 'uag-r2,998,') -Name 'leak.csv'
        $out = Join-Path $script:TempRoot 'generated-leak'
        $generated = @(Import-UagApplianceCsv -Path $csv -Template $script:TemplateIni -OutputDirectory $out -Force)

        Get-UagSetting -Configuration (Import-UagIni -Path $generated[0].Path) -Section 'General' -Name 'DNS' | Should -Be '198.51.100.1'
        # Row 2 left DNS empty, so it must fall back to the template, not inherit row 1.
        Get-UagSetting -Configuration (Import-UagIni -Path $generated[1].Path) -Section 'General' -Name 'DNS' | Should -Be '192.0.2.53'
    }
}

Describe 'repository examples' {

    It 'parses every shipped example without a single parser warning' {
        foreach ($file in Get-ChildItem -LiteralPath (Join-Path $script:RepoRoot 'examples') -Filter '*.ini' -Recurse) {
            $config = Import-UagIni -Path $file.FullName
            $config.Warnings | Should -BeNullOrEmpty -Because "'$($file.Name)' is documentation and must be exemplary"
        }
    }

    It 'validates every shipped Proxmox and Hyper-V example offline' {
        foreach ($name in @('proxmox-single.ini', 'proxmox-twonic-horizon.ini', 'hyperv-vlan.ini')) {
            $path = Join-Path (Join-Path $script:RepoRoot 'examples') $name
            $report = Test-UagConfiguration -Path $path -Local -AcceptUntested -WarningAction SilentlyContinue
            $failures = ($report.Checks | Where-Object State -eq 'Fail' | ForEach-Object { "$($_.Check): $($_.Detail)" }) -join ' | '
            $report.Valid | Should -BeTrue -Because "$name -> $failures"
        }
    }

    It 'resolves the right provider for every shipped example' {
        $expected = @{
            'proxmox-single.ini'         = 'Proxmox'
            'proxmox-twonic-horizon.ini' = 'Proxmox'
            'hyperv-vlan.ini'            = 'HyperV'
            'hyperv.ini'                 = 'HyperVDelegated'
            'vsphere.ini'                = 'VSphere'
            'nutanix.ini'                = 'Nutanix'
            'openshift.ini'              = 'OpenShift'
        }
        foreach ($pair in $expected.GetEnumerator()) {
            $path = Join-Path (Join-Path $script:RepoRoot 'examples') $pair.Key
            $provider = InModuleScope UagOrchestrator -Parameters @{ P = $path } {
                param($P) Resolve-UagProvider -Configuration (Import-UagIni -Path $P)
            } -WarningAction SilentlyContinue
            $provider.Name | Should -Be $pair.Value -Because "example $($pair.Key)"
        }
    }

    It 'uses only documentation addresses in every address-bearing setting' {
        # Checked per setting rather than by scanning the file for anything dotted, so an
        # image version such as 26.09.1.0 is not mistaken for an address.
        # Allowed: RFC 5737 documentation ranges and RFC 1918 private ranges.
        $addressKeys = '^(ip\d|v6ip\d|netmask\d|defaultGateway|v6DefaultGateway|DNS|routes\d|policyRouteGateway\d|prismCentralAddress|airwatchServerHostname|hostEntry\d|sshHost)$'
        $octet = '\b(?<!\d)(\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3})(?!\d)\b'

        foreach ($file in Get-ChildItem -LiteralPath (Join-Path $script:RepoRoot 'examples') -Filter '*.ini' -Recurse) {
            $config = Import-UagIni -Path $file.FullName
            foreach ($sectionName in $config.Sections.Keys) {
                foreach ($key in $config.Sections[$sectionName].Values.Keys) {
                    $value = [string]$config.Sections[$sectionName].Values[$key]
                    # Address-bearing keys are checked in full; every other value is
                    # checked only for anything that is unambiguously an IPv4 address.
                    $candidates = if ($key -match $addressKeys) {
                        @([regex]::Matches($value, $octet) | ForEach-Object { $_.Groups[1].Value })
                    }
                    else {
                        @([regex]::Matches($value, '(?<![\d.\-])((?:\d{1,3}\.){3}\d{1,3})(?![\d.\-])') | ForEach-Object { $_.Groups[1].Value })
                    }

                    foreach ($address in $candidates) {
                        if ($address -match '^(255\.|0\.)') { continue }   # masks and wildcards
                        $isDocumentation = $address -match '^(192\.0\.2\.|198\.51\.100\.|203\.0\.113\.)'
                        $isPrivate = $address -match '^(10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.)'
                        ($isDocumentation -or $isPrivate) | Should -BeTrue `
                            -Because "'$address' ([$sectionName] $key in $($file.Name)) must be a documentation or private address, never a real one"
                    }
                }
            }
        }
    }

    It 'ships a ten-appliance CSV that generates ten valid definitions' {
        $batch = Join-Path (Join-Path $script:RepoRoot 'examples') 'batch'
        $out = Join-Path $script:TempRoot 'generated-shipped'
        $generated = @(Import-UagApplianceCsv `
                -Path (Join-Path $batch 'appliances.csv') `
                -Template (Join-Path $batch 'template.ini') `
                -OutputDirectory $out -Force -Validate)

        $generated.Count | Should -Be 10
        @($generated | Where-Object { -not $_.Valid }) | Should -BeNullOrEmpty
        @($generated.Appliance | Select-Object -Unique).Count | Should -Be 10
    }

    It 'gives each appliance in the shipped CSV a unique VMID and address' {
        $batch = Join-Path (Join-Path $script:RepoRoot 'examples') 'batch'
        $rows = @(Import-Csv -LiteralPath (Join-Path $batch 'appliances.csv'))
        @($rows.vmid | Select-Object -Unique).Count | Should -Be $rows.Count
        @($rows.ip0 | Select-Object -Unique).Count | Should -Be $rows.Count
    }
}

Describe 'delegated provider preflight' {

    BeforeAll {
        $script:FakeBundle = Join-Path $script:TempRoot 'uagdeploy'
        $null = New-Item -ItemType Directory -Path $script:FakeBundle -Force
        foreach ($file in @('uagdeploy.psm1', 'uagdeploy.ps1', 'uagdeployhv.ps1', 'uagdeployntnx.ps1', 'uagdeployopenshift.ps1')) {
            Set-Content -LiteralPath (Join-Path $script:FakeBundle $file) -Value '# stand-in for the Omnissa bundle' -Encoding utf8
        }
        $script:FakeOva = Join-Path $script:TempRoot 'uag.ova'
        [System.IO.File]::WriteAllBytes($script:FakeOva, (New-Object byte[] 32))

        function New-DelegatedIni {
            param([string[]] $Lines, [string] $Name)
            $path = Join-Path $script:TempRoot $Name
            [System.IO.File]::WriteAllLines($path, $Lines, [System.Text.UTF8Encoding]::new($false))
            return $path
        }

        function Get-DelegatedPreflight {
            param([string] $IniPath)
            InModuleScope UagOrchestrator -Parameters @{ P = $IniPath } {
                param($P)
                $config = Import-UagIni -Path $P
                $provider = Resolve-UagProvider -Configuration $config
                $context = New-UagDeploymentContext -Configuration $config -Provider $provider -Target $null -UserData $null -DryRun
                Test-UagDelegatedPrerequisite -Context $context
            }
        }
    }

    It 'passes for a complete vSphere configuration' {
        $ini = New-DelegatedIni -Name 'deleg-vs.ini' -Lines @(
            '[General]'
            'name=uag-vs-01'
            'deploymentOption=onenic'
            'ipMode0=DHCPV4'
            "source=$script:FakeOva"
            'target=vi://administrator@vsphere.local:PASSWORD@vcenter.example.com/DC1/host/esx1'
            'ds=datastore1'
            'netInternet=VM Network'
            ''
            '[Orchestrator]'
            'provider=VSphere'
            "vendorBundle=$script:FakeBundle"
        )
        $report = Get-DelegatedPreflight $ini
        $failures = ($report.Checks | Where-Object State -eq 'Fail' | ForEach-Object { "$($_.Check): $($_.Detail)" }) -join ' | '
        $report.Passed | Should -BeTrue -Because $failures
    }

    It 'fails when the vendor bundle is missing, and says where to get it' {
        $ini = New-DelegatedIni -Name 'deleg-nobundle.ini' -Lines @(
            '[General]'
            'name=uag-vs-02'
            'ipMode0=DHCPV4'
            "source=$script:FakeOva"
            'target=vi://x'
            'ds=d'
            'netInternet=n'
            ''
            '[Orchestrator]'
            'provider=VSphere'
            'vendorBundle=C:\does\not\exist'
        )
        $check = (Get-DelegatedPreflight $ini).Checks | Where-Object Check -eq 'vendor:bundle'
        $check.State | Should -Be 'Fail'
        $check.Remedy | Should -Match 'vendorBundle'
    }

    It 'fails when a mandatory provider key is missing' {
        $ini = New-DelegatedIni -Name 'deleg-nutanix.ini' -Lines @(
            '[General]'
            'name=uag-ntnx-01'
            'ipMode0=DHCPV4'
            ''
            '[Nutanix]'
            'prismCentralAddress=prism.example.com'
            ''
            '[Orchestrator]'
            "vendorBundle=$script:FakeBundle"
        )
        $report = Get-DelegatedPreflight $ini
        $report.Passed | Should -BeFalse
        ($report.Checks | Where-Object Check -eq 'ini:prismCentralUserName').State | Should -Be 'Fail'
        ($report.Checks | Where-Object Check -eq 'ini:cluster').State | Should -Be 'Fail'
    }

    It 'requires one per-NIC key per NIC of the deployment option' {
        $ini = New-DelegatedIni -Name 'deleg-nutanix2.ini' -Lines @(
            '[General]'
            'name=uag-ntnx-02'
            'deploymentOption=twonic'
            'ipMode0=DHCPV4'
            'ipMode1=DHCPV4'
            ''
            '[Nutanix]'
            'prismCentralUserName=u'
            'prismCentralAddress=p'
            'cluster=c'
            'image=i'
            'subnet0=s0'
            ''
            '[Orchestrator]'
            "vendorBundle=$script:FakeBundle"
        )
        ((Get-DelegatedPreflight $ini).Checks | Where-Object Check -eq 'ini:subnet1').State | Should -Be 'Fail'
    }

    It 'fails when the image is the wrong format for the platform' {
        $qcow = Join-Path $script:TempRoot 'wrong.qcow2'
        [System.IO.File]::WriteAllBytes($qcow, (New-Object byte[] 16))
        $ini = New-DelegatedIni -Name 'deleg-wrongimg.ini' -Lines @(
            '[General]'
            'name=uag-vs-03'
            'ipMode0=DHCPV4'
            "source=$qcow"
            'target=vi://x'
            'ds=d'
            'netInternet=n'
            ''
            '[Orchestrator]'
            'provider=VSphere'
            "vendorBundle=$script:FakeBundle"
        )
        $check = (Get-DelegatedPreflight $ini).Checks | Where-Object Check -eq 'image'
        $check.State | Should -Be 'Fail'
        $check.Detail | Should -Match 'expects one of: ova'
    }

    It 'skips the image check for a platform that resolves the image itself' {
        $ini = New-DelegatedIni -Name 'deleg-ocp.ini' -Lines @(
            '[General]'
            'name=uag-ocp-01'
            'ipMode0=DHCPV4'
            ''
            '[OpenShift]'
            'openShiftUserName=u'
            'openShiftEndpoint=api.example.com:6443'
            'namespace=n'
            'instanceType=t'
            'storageClass=s'
            'diskSizeGi=20Gi'
            'volume=v'
            'nadName0=nad0'
            ''
            '[Orchestrator]'
            "vendorBundle=$script:FakeBundle"
        )
        $report = Get-DelegatedPreflight $ini
        ($report.Checks | Where-Object Check -eq 'image').State | Should -Be 'Skip'
        $failures = ($report.Checks | Where-Object State -eq 'Fail' | ForEach-Object { "$($_.Check): $($_.Detail)" }) -join ' | '
        $report.Passed | Should -BeTrue -Because $failures
    }

    It 'states that the platform was not contacted' {
        $ini = New-DelegatedIni -Name 'deleg-msg.ini' -Lines @(
            '[General]'
            'name=uag-ocp-02'
            'ipMode0=DHCPV4'
            ''
            '[OpenShift]'
            'openShiftUserName=u'
            'openShiftEndpoint=api:6443'
            'namespace=n'
            'instanceType=t'
            'storageClass=s'
            'diskSizeGi=20Gi'
            'volume=v'
            'nadName0=n0'
            ''
            '[Orchestrator]'
            "vendorBundle=$script:FakeBundle"
        )
        $context = InModuleScope UagOrchestrator -Parameters @{ P = $ini } {
            param($P)
            $config = Import-UagIni -Path $P
            $provider = Resolve-UagProvider -Configuration $config
            $context = New-UagDeploymentContext -Configuration $config -Provider $provider -Target $null -UserData $null -DryRun
            $null = Test-UagDelegatedPrerequisite -Context $context
            $context
        }
        ($context.Result | Where-Object Stage -eq 'TestPrerequisite').Message | Should -Match 'platform itself was not contacted'
    }
}

Describe 'Invoke-UagBatchDeployment dry run' {

    BeforeAll {
        $script:BatchDir = Join-Path $script:TempRoot 'batch'
        $null = New-Item -ItemType Directory -Path $script:BatchDir -Force

        $script:BatchImage = Join-Path $script:TempRoot 'batch-uag.qcow2'
        [System.IO.File]::WriteAllBytes($script:BatchImage, (New-Object byte[] 2048))

        1..3 | ForEach-Object {
            $lines = @(
                '[General]'
                "name=uag-batch-{0:d2}" -f $_
                'deploymentOption=onenic'
                'ipMode0=STATICV4'
                "ip0=192.0.2.{0}" -f (200 + $_)
                'netmask0=255.255.255.0'
                'defaultGateway=192.0.2.1'
                'DNS=192.0.2.53'
                ''
                '[Proxmox]'
                'sshHost=pve-test'
                "vmid={0}" -f (930 + $_)
                'diskStorage=local-lvm'
                'snippetStorage=local'
                'bridge0=vmbr10'
                'cores=2'
                'memory=4096'
                ''
                '[Import]'
                "source=$script:BatchImage"
                ''
                '[Orchestrator]'
                'provider=Proxmox'
            )
            [System.IO.File]::WriteAllLines((Join-Path $script:BatchDir ("uag-batch-{0:d2}.ini" -f $_)), $lines, [System.Text.UTF8Encoding]::new($false))
        }
    }

    It 'validates every definition and contacts nothing when every preflight is local-only' {
        # No node is reachable, so the platform preflight fails for each appliance. The
        # batch must report that per file and refuse the whole run rather than deploying
        # a subset by accident.
        { Invoke-UagBatchDeployment -Path (Join-Path $script:BatchDir '*.ini') -WhatIf -WarningAction SilentlyContinue 6>$null } |
            Should -Throw '*failed validation*'
    }

    It 'deploys only the valid definitions when -ContinueOnInvalid is given' {
        $result = Invoke-UagBatchDeployment -Path (Join-Path $script:BatchDir '*.ini') `
            -WhatIf -ContinueOnInvalid -WarningAction SilentlyContinue 6>$null

        $result.DryRun | Should -BeTrue
        $result.Definitions | Should -Be 3
        # Every appliance failed its platform preflight, so none is deployable.
        $result.Skipped | Should -Be 3
        $result.Succeeded | Should -Be 0
    }

    It 'fails clearly when no INI file matches' {
        { Invoke-UagBatchDeployment -Path (Join-Path $script:TempRoot 'nothing-here\*.ini') -WhatIf 6>$null } |
            Should -Throw '*No INI files matched*'
    }

    It 'accepts a directory, a wildcard and pipeline input' {
        foreach ($input in @($script:BatchDir, (Join-Path $script:BatchDir '*.ini'))) {
            $result = Invoke-UagBatchDeployment -Path $input -WhatIf -ContinueOnInvalid -WarningAction SilentlyContinue 6>$null
            $result.Definitions | Should -Be 3
        }

        $result = Get-ChildItem -LiteralPath $script:BatchDir -Filter '*.ini' |
            Invoke-UagBatchDeployment -WhatIf -ContinueOnInvalid -WarningAction SilentlyContinue 6>$null
        $result.Definitions | Should -Be 3
    }
}

Describe 'Get-UagDeploymentState' {

    It 'returns nothing rather than throwing when there is no history to read' {
        $previous = $env:UAG_ORCHESTRATOR_HOME
        try {
            $env:UAG_ORCHESTRATOR_HOME = Join-Path $script:TempRoot 'empty-home'
            # Re-import so the module picks up the relocated data root.
            Import-Module $script:ModulePath -Force
            @(Get-UagDeploymentState) | Should -BeNullOrEmpty
        }
        finally {
            if ($previous) { $env:UAG_ORCHESTRATOR_HOME = $previous } else { Remove-Item Env:\UAG_ORCHESTRATOR_HOME -ErrorAction SilentlyContinue }
            Import-Module $script:ModulePath -Force
        }
    }

    It 'rejects a cleanup request for a job it has no record of' {
        { Remove-UagDeployment -JobId 'deadbeef-no-such-job' -Confirm:$false } |
            Should -Throw '*No recorded job matches*'
    }
}
