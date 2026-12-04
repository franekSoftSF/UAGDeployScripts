#Requires -Version 7.2
#Requires -PSEdition Core
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

<#
    The model behind the editor: what a definition contains, what may be added to it,
    and writing changes back without damaging the rest of the file.

    The property that matters most is the last one. An editor is only acceptable on a
    file somebody else wrote if everything it does not touch survives exactly - comments,
    ordering, blank lines, and whole sections this project does not understand. Several
    tests here do nothing but assert that.
#>

BeforeAll {
    $script:ModulePath = Join-Path (Split-Path -Parent $PSScriptRoot) 'src/UagOrchestrator/UagOrchestrator.psd1'
    Import-Module $script:ModulePath -Force

    $script:RepoRoot = Split-Path -Parent $PSScriptRoot
    $script:TempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("uag-edit-tests-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $script:TempRoot -Force

    $script:SavedHome = $env:UAG_ORCHESTRATOR_HOME
    $env:UAG_ORCHESTRATOR_HOME = Join-Path $script:TempRoot 'home'
    $null = New-Item -ItemType Directory -Path $env:UAG_ORCHESTRATOR_HOME -Force

    $script:Sample = @'
# A comment that must survive being edited.
[General]
name=uag-edit
deploymentOption=onenic

# Addresses
ip0=192.0.2.10
netmask0=255.255.255.0
defaultGateway=192.0.2.1
dns=198.51.100.53

[Horizon]
proxyDestinationUrl=https://cs.example.invalid
gatewayLocation=external

[Orchestrator]
provider=Proxmox

[Proxmox]
node=pve01
sshTarget=root@pve01
diskStorage=local-lvm
snippetStorage=local
bridge0=vmbr0
'@

    function New-EditIni {
        param([string] $Name = 'edit.ini', [string] $Content = $script:Sample)
        $path = Join-Path $script:TempRoot $Name
        [System.IO.File]::WriteAllText($path, $Content, [System.Text.UTF8Encoding]::new($false))
        return $path
    }
}

AfterAll {
    $env:UAG_ORCHESTRATOR_HOME = $script:SavedHome
    if ($script:TempRoot -and (Test-Path -LiteralPath $script:TempRoot)) {
        Remove-Item -LiteralPath $script:TempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Describe 'Get-UagApplianceSetting' {

    It 'returns every setting in the file' {
        $settings = @(Get-UagApplianceSetting -Path (New-EditIni))
        $settings.Count | Should -Be 14
    }

    It 'says who reads each section' {
        $settings = @(Get-UagApplianceSetting -Path (New-EditIni))
        ($settings | Where-Object { $_.Section -eq 'General' })[0].Kind | Should -Be 'General'
        ($settings | Where-Object { $_.Section -eq 'Proxmox' })[0].Kind | Should -Be 'Ours'
        ($settings | Where-Object { $_.Section -eq 'Horizon' })[0].Kind | Should -Be 'Vendor'
    }

    It 'warns in its own words that a vendor key is not interpreted here' {
        $horizon = @(Get-UagApplianceSetting -Path (New-EditIni) | Where-Object { $_.Kind -eq 'Vendor' })[0]
        $horizon.ReadBy | Should -Match 'Omnissa'
        $horizon.ReadBy | Should -Match 'Not interpreted here'
    }

    It 'recognises every key in this sample' {
        @(Get-UagApplianceSetting -Path (New-EditIni) | Where-Object { -not $_.Known }) | Should -BeNullOrEmpty
    }

    It 'redacts a secret value but shows a vault reference' {
        $path = New-EditIni -Name 'secrets.ini' -Content @'
[General]
name=uag-secret

[Secrets]
rootPassword=keepass:Lab/uag-edge-01

[Horizon]
pemPrivKey=-----BEGIN PRIVATE KEY-----AAAA-----END PRIVATE KEY-----
'@
        $settings = @(Get-UagApplianceSetting -Path $path)
        ($settings | Where-Object { $_.Name -eq 'rootPassword' }).Value | Should -Be 'keepass:Lab/uag-edge-01'
        ($settings | Where-Object { $_.Name -eq 'pemPrivKey' }).Value | Should -Be '***REDACTED***'
    }

    It 'keeps the file''s own section order' {
        $sections = @(Get-UagApplianceSetting -Path (New-EditIni) | ForEach-Object { $_.Section } | Select-Object -Unique)
        $sections | Should -Be @('General', 'Horizon', 'Orchestrator', 'Proxmox')
    }
}

Describe 'Get-UagApplianceSettingChoice' {

    It 'offers the keys a provider section defines' {
        $choices = @(Get-UagApplianceSettingChoice -Section 'Proxmox')
        $choices.Count | Should -BeGreaterThan 20
        $choices.Name | Should -Contain 'cores'
        $choices.Name | Should -Contain 'diskStorage'
    }

    It 'marks a required key as required where the provider declares one' {
        # The delegated providers declare their required keys; the native ones check
        # requirements when they build the plan and declare none, so nothing is marked
        # required for Proxmox or Hyper-V. That is reported rather than invented.
        @(Get-UagApplianceSettingChoice -Section 'OpenShift' | Where-Object { $_.Required }).Count |
            Should -BeGreaterThan 0
        @(Get-UagApplianceSettingChoice -Section 'Proxmox' | Where-Object { $_.Required }) |
            Should -BeNullOrEmpty
    }

    It 'marks a per-NIC key as indexed, so an editor asks for the number' {
        $bridge = @(Get-UagApplianceSettingChoice -Section 'Proxmox' | Where-Object { $_.Name -eq 'bridge' })
        $bridge.Count | Should -Be 1
        $bridge[0].Indexed | Should -BeTrue
    }

    It 'offers vendor keys for a vendor section' {
        $choices = @(Get-UagApplianceSettingChoice -Section 'Horizon')
        $choices.Name | Should -Contain 'gatewayLocation'
        $choices[0].Kind | Should -Be 'Vendor'
    }

    It 'resolves a numbered section to its family' {
        @(Get-UagApplianceSettingChoice -Section 'WebReverseProxy2').Name | Should -Contain 'healthCheckUrl'
    }

    It 'covers every key the shipped examples use' {
        # The guard that keeps the derived vocabularies honest: if an example gains a key
        # neither vocabulary knows, this fails until the vocabulary is regenerated.
        $unknown = @(Get-ChildItem -LiteralPath (Join-Path $script:RepoRoot 'examples') -Recurse -Filter '*.ini' |
                ForEach-Object { Get-UagApplianceSetting -Path $_.FullName } |
                Where-Object { -not $_.Known } |
                ForEach-Object { "$($_.Section)/$($_.Name)" })
        $unknown | Should -BeNullOrEmpty
    }
}

Describe 'Set-UagApplianceSetting' {

    It 'changes a value' {
        $path = New-EditIni -Name 'change.ini'
        $result = Set-UagApplianceSetting -Path $path -Change @{ Section = 'General'; Name = 'ip0'; Value = '192.0.2.99' } -Confirm:$false
        $result.Changed | Should -Be 1
        (Get-UagSetting -Configuration (Import-UagIni -Path $path) -Section 'General' -Name 'ip0') | Should -Be '192.0.2.99'
    }

    It 'leaves comments, order and untouched sections exactly as they were' {
        # The property that makes editing somebody else's file acceptable at all.
        $path = New-EditIni -Name 'preserve.ini'
        $null = Set-UagApplianceSetting -Path $path -Change @{ Section = 'General'; Name = 'ip0'; Value = '192.0.2.99' } -Confirm:$false

        $text = Get-Content -LiteralPath $path -Raw
        $text | Should -Match 'A comment that must survive being edited'
        $text | Should -Match '# Addresses'
        $text | Should -Match ([regex]::Escape('proxyDestinationUrl=https://cs.example.invalid'))
        $text | Should -Match 'gatewayLocation=external'
    }

    It 'can change a vendor key, because that is what an editor is opened for' {
        $path = New-EditIni -Name 'vendor.ini'
        $null = Set-UagApplianceSetting -Path $path -Change @{ Section = 'Horizon'; Name = 'gatewayLocation'; Value = 'internal' } -Confirm:$false
        (Get-UagSetting -Configuration (Import-UagIni -Path $path) -Section 'Horizon' -Name 'gatewayLocation') | Should -Be 'internal'
    }

    It 'adds a key that was not there' {
        $path = New-EditIni -Name 'add.ini'
        $null = Set-UagApplianceSetting -Path $path -Change @{ Section = 'Proxmox'; Name = 'cores'; Value = '4' } -Confirm:$false
        (Get-UagSetting -Configuration (Import-UagIni -Path $path) -Section 'Proxmox' -Name 'cores') | Should -Be '4'
    }

    It 'writes a backup first' {
        $path = New-EditIni -Name 'backup.ini'
        $result = Set-UagApplianceSetting -Path $path -Change @{ Section = 'General'; Name = 'ip0'; Value = '192.0.2.77' } -Confirm:$false
        Test-Path -LiteralPath $result.Backup | Should -BeTrue
        Get-Content -LiteralPath $result.Backup -Raw | Should -Match 'ip0=192\.0\.2\.10'
    }

    It 'writes nothing when nothing actually changed' {
        $path = New-EditIni -Name 'nochange.ini'
        $before = (Get-Item -LiteralPath $path).LastWriteTimeUtc
        $result = Set-UagApplianceSetting -Path $path -Change @{ Section = 'General'; Name = 'ip0'; Value = '192.0.2.10' } -Confirm:$false
        $result.Changed | Should -Be 0
        (Get-Item -LiteralPath $path).LastWriteTimeUtc | Should -Be $before
        Test-Path -LiteralPath "$path.bak" | Should -BeFalse
    }

    It 'keeps a secret that it did not touch' {
        # Export-UagIni omits secret-bearing keys by default. Writing a file back that
        # way would silently delete the operator's own certificate from it.
        $path = New-EditIni -Name 'keepsecret.ini' -Content @'
[General]
name=uag-keep

[Horizon]
pemPrivKey=-----BEGIN PRIVATE KEY-----KEEPME-----END PRIVATE KEY-----
'@
        $null = Set-UagApplianceSetting -Path $path -Change @{ Section = 'General'; Name = 'name'; Value = 'uag-renamed' } -Confirm:$false
        Get-Content -LiteralPath $path -Raw | Should -Match 'KEEPME'
    }

    It 'refuses a change with no section or name' {
        $path = New-EditIni -Name 'bad.ini'
        { Set-UagApplianceSetting -Path $path -Change @{ Name = 'ip0'; Value = 'x' } -Confirm:$false } |
            Should -Throw '*Section and a Name*'
    }

    It 'refuses a file that does not exist' {
        { Set-UagApplianceSetting -Path (Join-Path $script:TempRoot 'nope.ini') `
                -Change @{ Section = 'General'; Name = 'ip0'; Value = 'x' } -Confirm:$false } |
            Should -Throw '*does not exist*'
    }

    It 'changes nothing with -WhatIf' {
        $path = New-EditIni -Name 'whatif.ini'
        $null = Set-UagApplianceSetting -Path $path -Change @{ Section = 'General'; Name = 'ip0'; Value = '192.0.2.88' } -WhatIf
        (Get-UagSetting -Configuration (Import-UagIni -Path $path) -Section 'General' -Name 'ip0') | Should -Be '192.0.2.10'
    }
}

Describe 'an image referenced by catalogue name' {

    BeforeAll {
        $script:ImageFile = Join-Path $script:TempRoot 'uag-cat.ova'
        [System.IO.File]::WriteAllBytes($script:ImageFile, [byte[]]::new(4096))
        $null = Register-UagImage -Path $script:ImageFile -Name 'cat-image' -Release '26.09.1' `
            -Force -Confirm:$false -WarningAction SilentlyContinue
    }

    It 'resolves for a delegated provider, not only a native one' {
        # This worked for Proxmox and Hyper-V and silently did not for vSphere, Nutanix
        # and OpenShift, which is the whole point of referencing an image by name:
        # catalogue a new one and every definition that names it follows.
        $path = New-EditIni -Name 'delegated.ini' -Content @"
[General]
name=uag-delegated
deploymentOption=onenic
ip0=192.0.2.60
netmask0=255.255.255.0
defaultGateway=192.0.2.1
dns=198.51.100.53
source=cat-image
target=vi://administrator@vsphere.local@vc.example.invalid/DC1
ds=datastore1
netInternet=VM Network

[Orchestrator]
provider=VSphere
"@
        $checks = @((Test-UagConfiguration -Path $path -Local -WarningAction SilentlyContinue).Checks |
                Where-Object { $_.Check -like 'image*' })

        ($checks | Where-Object { $_.Check -eq 'image' }).State | Should -Be 'Pass'
        ($checks | Where-Object { $_.Check -eq 'image:catalogue' }).State | Should -Be 'Pass'
    }

    It 'says that the vendor script gets a copy with the path filled in' {
        $path = New-EditIni -Name 'delegated2.ini' -Content @"
[General]
name=uag-delegated2
deploymentOption=onenic
ip0=192.0.2.61
netmask0=255.255.255.0
defaultGateway=192.0.2.1
dns=198.51.100.53
source=cat-image
target=vi://administrator@vsphere.local@vc.example.invalid/DC1
ds=datastore1
netInternet=VM Network

[Orchestrator]
provider=VSphere
"@
        $check = @((Test-UagConfiguration -Path $path -Local -WarningAction SilentlyContinue).Checks |
                Where-Object { $_.Check -eq 'image:catalogue' })[0]
        $check.Remedy | Should -Match 'copy of the INI'
    }

    It 'still reports a plain path that is missing' {
        $path = New-EditIni -Name 'missing.ini' -Content @"
[General]
name=uag-missing
deploymentOption=onenic
ip0=192.0.2.62
netmask0=255.255.255.0
defaultGateway=192.0.2.1
dns=198.51.100.53
source=C:\no\such\image.ova
target=vi://administrator@vsphere.local@vc.example.invalid/DC1
ds=datastore1
netInternet=VM Network

[Orchestrator]
provider=VSphere
"@
        $check = @((Test-UagConfiguration -Path $path -Local -WarningAction SilentlyContinue).Checks |
                Where-Object { $_.Check -eq 'image' })[0]
        $check.State | Should -Be 'Fail'
    }
}
