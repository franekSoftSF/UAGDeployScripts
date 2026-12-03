#Requires -Version 7.2
#Requires -PSEdition Core
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

<#
    Cloud-init payload construction.

    The appliance side is fixed: UAG reads a specific set of key names, in a file whose
    shape is decided by the Omnissa scripts. These tests pin that contract, so a future
    refactor cannot quietly change what reaches an appliance.
#>

BeforeAll {
    $script:ModulePath = Join-Path (Split-Path -Parent $PSScriptRoot) 'src/UagOrchestrator/UagOrchestrator.psd1'
    Import-Module $script:ModulePath -Force

    $script:TempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("uag-payload-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $script:TempRoot -Force

    function New-TestIni {
        param([string] $Content, [string] $Name = 'payload.ini')
        $path = Join-Path $script:TempRoot $Name
        [System.IO.File]::WriteAllText($path, $Content, [System.Text.UTF8Encoding]::new($false))
        return $path
    }

    function New-TestSecureString {
        param([string] $Value)
        return (ConvertTo-SecureString -String $Value -AsPlainText -Force)
    }

    # Pulls the key/value lines back out of a rendered seed, so assertions can be made
    # on the payload the appliance would actually read.
    function Get-PayloadLine {
        param([string] $CloudConfig)
        $lines = @()
        $inContent = $false
        foreach ($line in ($CloudConfig -split "`n")) {
            if ($line -match '^\s*content:\s*\|\s*$') { $inContent = $true; continue }
            if (-not $inContent) { continue }
            if ($line -match '^\s{0,5}\S') { break }
            if ($line -match '^\s{6}(.+)$') { $lines += $Matches[1] }
        }
        return $lines
    }

    $script:MinimalIni = New-TestIni @'
[General]
name=uag-test
deploymentOption=onenic
ipMode0=STATICV4
ip0=192.0.2.20
netmask0=255.255.255.0
defaultGateway=192.0.2.1
DNS=192.0.2.53
'@ 'minimal.ini'
}

AfterAll {
    if ($script:TempRoot -and (Test-Path -LiteralPath $script:TempRoot)) {
        Remove-Item -LiteralPath $script:TempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Describe 'New-UagUserData' {

    Context 'document shape' {
        BeforeAll {
            $script:Seed = New-UagUserData -Configuration (Import-UagIni -Path $script:MinimalIni) `
                -RootPassword (New-TestSecureString 'LabRootPassw0rd!') `
                -WithoutSettingsJson -WarningAction SilentlyContinue
        }

        It 'starts with the cloud-config marker' {
            $script:Seed.CloudConfig | Should -Match '^#cloud-config'
        }

        It 'writes the key/value file through write_files' {
            $script:Seed.CloudConfig | Should -Match '(?m)^write_files:'
            $script:Seed.CloudConfig | Should -Match '(?m)^  - path: /var/lib/cloud/instances/user-data\.txt'
            $script:Seed.CloudConfig | Should -Match '(?m)^    content: \|'
        }

        It 'indents every payload line by exactly six spaces, as the vendor scripts do' {
            $inContent = $false
            foreach ($line in ($script:Seed.CloudConfig -split "`n")) {
                if ($line -match '^\s*content:\s*\|\s*$') { $inContent = $true; continue }
                if (-not $inContent) { continue }
                if ($line -match '^\s{4}permissions:') { break }
                if ([string]::IsNullOrWhiteSpace($line)) { continue }
                $line | Should -Match '^\s{6}\S'
            }
        }

        It 'defaults the in-appliance file mode to 0600, stricter than the vendor 0644' {
            $script:Seed.CloudConfig | Should -Match "permissions: '0600'"
            $script:Seed.Permissions | Should -Be '0600'
        }

        It 'honours an overridden in-appliance path and mode' {
            $seed = New-UagUserData -Configuration (Import-UagIni -Path $script:MinimalIni) `
                -RootPassword (New-TestSecureString 'LabRootPassw0rd!') -WithoutSettingsJson `
                -UserDataPath '/var/lib/cloud/instance/user-data.txt' -Permissions '0644' `
                -WarningAction SilentlyContinue
            $seed.CloudConfig | Should -Match '/var/lib/cloud/instance/user-data\.txt'
            $seed.CloudConfig | Should -Match "permissions: '0644'"
        }

        It 'reports a stable sha256 of the rendered document' {
            $script:Seed.Sha256 | Should -Match '^[0-9A-F]{64}$'
            $again = New-UagUserData -Configuration (Import-UagIni -Path $script:MinimalIni) `
                -RootPassword (New-TestSecureString 'LabRootPassw0rd!') -WithoutSettingsJson `
                -WarningAction SilentlyContinue
            $again.Sha256 | Should -Be $script:Seed.Sha256
        }
    }

    Context 'key emission rules taken from the vendor scripts' {
        It 'always emits rootPassword' {
            $seed = New-UagUserData -Configuration (Import-UagIni -Path $script:MinimalIni) `
                -RootPassword (New-TestSecureString 'LabRootPassw0rd!') -WithoutSettingsJson -WarningAction SilentlyContinue
            (Get-PayloadLine $seed.CloudConfig) | Should -Contain 'rootPassword=LabRootPassw0rd!'
        }

        It 'emits adminPassword only when one is supplied' {
            $without = New-UagUserData -Configuration (Import-UagIni -Path $script:MinimalIni) `
                -RootPassword (New-TestSecureString 'LabRootPassw0rd!') -WithoutSettingsJson -WarningAction SilentlyContinue
            (Get-PayloadLine $without.CloudConfig) -join "`n" | Should -Not -Match 'adminPassword='

            $with = New-UagUserData -Configuration (Import-UagIni -Path $script:MinimalIni) `
                -RootPassword (New-TestSecureString 'LabRootPassw0rd!') `
                -AdminPassword (New-TestSecureString 'LabAdminPassw0rd!') -WithoutSettingsJson -WarningAction SilentlyContinue
            (Get-PayloadLine $with.CloudConfig) | Should -Contain 'adminPassword=LabAdminPassw0rd!'
        }

        It 'emits sshEnabled only when it is true' {
            $off = New-UagUserData -Configuration (Import-UagIni -Path (New-TestIni "[General]`nname=x`nipMode0=DHCPV4`nsshEnabled=false`n" 'sshoff.ini')) `
                -RootPassword (New-TestSecureString 'LabRootPassw0rd!') -WithoutSettingsJson -WarningAction SilentlyContinue
            (Get-PayloadLine $off.CloudConfig) -join "`n" | Should -Not -Match 'sshEnabled'

            $on = New-UagUserData -Configuration (Import-UagIni -Path (New-TestIni "[General]`nname=x`nipMode0=DHCPV4`nsshEnabled=true`n" 'sshon.ini')) `
                -RootPassword (New-TestSecureString 'LabRootPassw0rd!') -WithoutSettingsJson -WarningAction SilentlyContinue
            (Get-PayloadLine $on.CloudConfig) | Should -Contain 'sshEnabled=true'
        }

        It 'emits sshPasswordAccessEnabled only when it is false' {
            $seed = New-UagUserData -Configuration (Import-UagIni -Path (New-TestIni "[General]`nname=x`nipMode0=DHCPV4`nsshPasswordAccessEnabled=false`n" 'sshpw.ini')) `
                -RootPassword (New-TestSecureString 'LabRootPassw0rd!') -WithoutSettingsJson -WarningAction SilentlyContinue
            (Get-PayloadLine $seed.CloudConfig) | Should -Contain 'sshPasswordAccessEnabled=false'

            $seedTrue = New-UagUserData -Configuration (Import-UagIni -Path (New-TestIni "[General]`nname=x`nipMode0=DHCPV4`nsshPasswordAccessEnabled=true`n" 'sshpw2.ini')) `
                -RootPassword (New-TestSecureString 'LabRootPassw0rd!') -WithoutSettingsJson -WarningAction SilentlyContinue
            (Get-PayloadLine $seedTrue.CloudConfig) -join "`n" | Should -Not -Match 'sshPasswordAccessEnabled'
        }

        It 'omits osLoginUsername when it is root' {
            $seed = New-UagUserData -Configuration (Import-UagIni -Path (New-TestIni "[General]`nname=x`nipMode0=DHCPV4`nosLoginUsername=root`n" 'oslogin.ini')) `
                -RootPassword (New-TestSecureString 'LabRootPassw0rd!') -WithoutSettingsJson -WarningAction SilentlyContinue
            (Get-PayloadLine $seed.CloudConfig) -join "`n" | Should -Not -Match 'osLoginUsername'
        }

        It 'puts settingsJSON last, which is where the vendor scripts put it' {
            $seed = New-UagUserData -Configuration (Import-UagIni -Path $script:MinimalIni) `
                -RootPassword (New-TestSecureString 'LabRootPassw0rd!') `
                -SettingsJson '{"systemSettings":{}}' -WarningAction SilentlyContinue
            $lines = Get-PayloadLine $seed.CloudConfig
            $lines[-1] | Should -Match '^settingsJSON='
        }

        It 'keeps settingsJSON byte for byte, including vendor escaping' {
            $json = '{"edgeServiceSettingsList":[{"proxyDestinationUrl":"https://x\\"y"}]}'
            $seed = New-UagUserData -Configuration (Import-UagIni -Path $script:MinimalIni) `
                -RootPassword (New-TestSecureString 'LabRootPassw0rd!') -SettingsJson $json -WarningAction SilentlyContinue
            (Get-PayloadLine $seed.CloudConfig)[-1] | Should -Be "settingsJSON=$json"
        }
    }

    Context 'network keys' {
        It 'emits ipMode, ip and netmask for a static NIC' {
            $seed = New-UagUserData -Configuration (Import-UagIni -Path $script:MinimalIni) `
                -RootPassword (New-TestSecureString 'LabRootPassw0rd!') -WithoutSettingsJson -WarningAction SilentlyContinue
            $lines = Get-PayloadLine $seed.CloudConfig
            $lines | Should -Contain 'ipMode0=STATICV4'
            $lines | Should -Contain 'ip0=192.0.2.20'
            $lines | Should -Contain 'netmask0=255.255.255.0'
        }

        It 'emits only ipMode for a DHCP NIC' {
            $seed = New-UagUserData -Configuration (Import-UagIni -Path (New-TestIni "[General]`nname=x`nipMode0=DHCPV4`n" 'dhcp.ini')) `
                -RootPassword (New-TestSecureString 'LabRootPassw0rd!') -WithoutSettingsJson -WarningAction SilentlyContinue
            $lines = Get-PayloadLine $seed.CloudConfig
            $lines | Should -Contain 'ipMode0=DHCPV4'
            ($lines -join "`n") | Should -Not -Match '(?m)^ip0='
        }

        It 'emits keys for every NIC of a threenic deployment' {
            $path = New-TestIni @'
[General]
name=uag3
deploymentOption=threenic
ipMode0=STATICV4
ip0=192.0.2.20
netmask0=255.255.255.0
ipMode1=STATICV4
ip1=198.51.100.20
netmask1=255.255.255.0
ipMode2=DHCPV4
'@ 'threenic.ini'
            $seed = New-UagUserData -Configuration (Import-UagIni -Path $path) `
                -RootPassword (New-TestSecureString 'LabRootPassw0rd!') -WithoutSettingsJson -WarningAction SilentlyContinue
            $seed.NicCount | Should -Be 3
            $lines = Get-PayloadLine $seed.CloudConfig
            $lines | Should -Contain 'ip0=192.0.2.20'
            $lines | Should -Contain 'ip1=198.51.100.20'
            $lines | Should -Contain 'ipMode2=DHCPV4'
        }

        It 'refuses a static NIC with no netmask' {
            $path = New-TestIni "[General]`nname=x`nipMode0=STATICV4`nip0=192.0.2.20`n" 'nomask.ini'
            { New-UagUserData -Configuration (Import-UagIni -Path $path) `
                    -RootPassword (New-TestSecureString 'LabRootPassw0rd!') -WithoutSettingsJson -WarningAction SilentlyContinue } |
                Should -Throw '*netmask0 is required*'
        }

        It 'refuses an address mode no Omnissa cloud-init script supports' {
            $path = New-TestIni "[General]`nname=x`nipMode0=STATICV4+STATICV6`nip0=192.0.2.20`nnetmask0=255.255.255.0`n" 'v6.ini'
            { New-UagUserData -Configuration (Import-UagIni -Path $path) `
                    -RootPassword (New-TestSecureString 'LabRootPassw0rd!') -WithoutSettingsJson -WarningAction SilentlyContinue } |
                Should -Throw '*not supported on a cloud-init platform*'
        }

        It 'refuses an unknown deploymentOption' {
            $path = New-TestIni "[General]`nname=x`ndeploymentOption=fournic`n" 'fournic.ini'
            { New-UagUserData -Configuration (Import-UagIni -Path $path) `
                    -RootPassword (New-TestSecureString 'LabRootPassw0rd!') -WithoutSettingsJson } |
                Should -Throw '*Unsupported deploymentOption*'
        }
    }

    Context 'inventing nothing' {
        It 'skips keys no Omnissa cloud-init script sends, and says which' {
            $path = New-TestIni "[General]`nname=x`nipMode0=DHCPV4`neth0CustomConfig=DHCP^UseDNS=false`n" 'custom.ini'
            $warnings = @()
            $seed = New-UagUserData -Configuration (Import-UagIni -Path $path) `
                -RootPassword (New-TestSecureString 'LabRootPassw0rd!') -WithoutSettingsJson -WarningVariable warnings -WarningAction SilentlyContinue

            (Get-PayloadLine $seed.CloudConfig) -join "`n" | Should -Not -Match 'eth0CustomConfig'
            $seed.UnverifiedKeys | Should -Contain 'eth0CustomConfig'
            ($warnings -join ' ') | Should -Match 'eth0CustomConfig'
        }

        It 'sends an unverified key only on an explicit opt-in' {
            $path = New-TestIni "[General]`nname=x`nipMode0=DHCPV4`neth0CustomConfig=DHCP^UseDNS=false`n" 'custom2.ini'
            $seed = New-UagUserData -Configuration (Import-UagIni -Path $path) `
                -RootPassword (New-TestSecureString 'LabRootPassw0rd!') -WithoutSettingsJson `
                -AllowUnverifiedKeys -WarningAction SilentlyContinue
            (Get-PayloadLine $seed.CloudConfig) | Should -Contain 'eth0CustomConfig=DHCP^UseDNS=false'
        }

        It 'reports [General] keys it does not place in the seed instead of dropping them quietly' {
            $path = New-TestIni "[General]`nname=x`nipMode0=DHCPV4`nsomeBrandNewUagKey=42`n" 'unknown.ini'
            $seed = New-UagUserData -Configuration (Import-UagIni -Path $path) `
                -RootPassword (New-TestSecureString 'LabRootPassw0rd!') -WithoutSettingsJson -WarningAction SilentlyContinue
            $seed.UnrecognisedKeys | Should -Contain 'someBrandNewUagKey'
        }

        It 'warns loudly when a seed carries no settingsJSON' {
            $warnings = @()
            $null = New-UagUserData -Configuration (Import-UagIni -Path $script:MinimalIni) `
                -RootPassword (New-TestSecureString 'LabRootPassw0rd!') -WithoutSettingsJson `
                -WarningVariable warnings -WarningAction SilentlyContinue
            ($warnings -join ' ') | Should -Match 'no edge services'
        }
    }

    Context 'payload integrity' {
        It 'refuses a value containing a newline, which would corrupt the payload silently' {
            $path = New-TestIni "[General]`nname=x`nipMode0=DHCPV4`n" 'nl.ini'
            $config = Import-UagIni -Path $path
            Set-UagSetting -Configuration $config -Section 'General' -Name 'sshLoginBannerText' -Value "line1`nline2"
            { New-UagUserData -Configuration $config -RootPassword (New-TestSecureString 'LabRootPassw0rd!') `
                    -WithoutSettingsJson -WarningAction SilentlyContinue } |
                Should -Throw '*one line per setting*'
        }

        It 'never exposes a password in the reported key table' {
            $seed = New-UagUserData -Configuration (Import-UagIni -Path $script:MinimalIni) `
                -RootPassword (New-TestSecureString 'LabRootPassw0rd!') `
                -AdminPassword (New-TestSecureString 'LabAdminPassw0rd!') `
                -SettingsJson '{"x":1}' -WarningAction SilentlyContinue

            $seed.Keys['rootPassword'] | Should -Be '***REDACTED***'
            $seed.Keys['adminPassword'] | Should -Be '***REDACTED***'
            $seed.Keys['settingsJSON'] | Should -Be '***REDACTED***'
            ($seed.Keys.Values -join ' ') | Should -Not -Match 'LabRootPassw0rd'
        }

        It 'writes a seed file only where asked and refuses to overwrite it' {
            $out = Join-Path $script:TempRoot 'seed-out.yaml'
            $seed = New-UagUserData -Configuration (Import-UagIni -Path $script:MinimalIni) `
                -RootPassword (New-TestSecureString 'LabRootPassw0rd!') -WithoutSettingsJson `
                -Path $out -WarningAction SilentlyContinue
            $seed.Path | Should -Be ([System.IO.Path]::GetFullPath($out))
            Test-Path -LiteralPath $out | Should -BeTrue

            { New-UagUserData -Configuration (Import-UagIni -Path $script:MinimalIni) `
                    -RootPassword (New-TestSecureString 'LabRootPassw0rd!') -WithoutSettingsJson -Path $out -WarningAction SilentlyContinue } |
                Should -Throw '*Refusing to overwrite*'
        }
    }
}

Describe 'payload reuse across platforms' {

    It 'recovers the exact ordered key/value list from a rendered seed' {
        # The Hyper-V provider writes key-value pairs rather than a file, so it reads the
        # payload back out of the same rendered seed. That round-trip must be lossless,
        # otherwise Hyper-V and Proxmox would receive different settings from one INI.
        $seed = New-UagUserData -Configuration (Import-UagIni -Path $script:MinimalIni) `
            -RootPassword (New-TestSecureString 'LabRootPassw0rd!') `
            -AdminPassword (New-TestSecureString 'LabAdminPassw0rd!') `
            -SettingsJson '{"systemSettings":{"honorCipherOrder":"true"}}' -WarningAction SilentlyContinue

        $recovered = InModuleScope UagOrchestrator -Parameters @{ Cloud = $seed.CloudConfig } {
            param($Cloud)
            @(ConvertFrom-UagCloudConfigPayload -CloudConfig $Cloud)
        }

        $recovered.Count | Should -Be $seed.KeyCount
        ($recovered | Where-Object Name -eq 'rootPassword').Value | Should -Be 'LabRootPassw0rd!'
        ($recovered | Where-Object Name -eq 'ip0').Value | Should -Be '192.0.2.20'
        $recovered[-1].Name | Should -Be 'settingsJSON'
        $recovered[-1].Value | Should -Be '{"systemSettings":{"honorCipherOrder":"true"}}'
    }

    It 'recovers a settingsJSON value that contains an equals sign' {
        $json = '{"a":"b=c=d"}'
        $seed = New-UagUserData -Configuration (Import-UagIni -Path $script:MinimalIni) `
            -RootPassword (New-TestSecureString 'LabRootPassw0rd!') -SettingsJson $json -WarningAction SilentlyContinue

        $recovered = InModuleScope UagOrchestrator -Parameters @{ Cloud = $seed.CloudConfig } {
            param($Cloud)
            @(ConvertFrom-UagCloudConfigPayload -CloudConfig $Cloud)
        }
        ($recovered | Where-Object Name -eq 'settingsJSON').Value | Should -Be $json
    }
}

Describe 'Get-UagNicCount' {

    It 'defaults to one NIC when deploymentOption is absent' {
        InModuleScope UagOrchestrator { Get-UagNicCount $null } | Should -Be 1
        InModuleScope UagOrchestrator { Get-UagNicCount '' } | Should -Be 1
    }

    It 'accepts every vendor spelling' {
        InModuleScope UagOrchestrator { Get-UagNicCount 'onenic' } | Should -Be 1
        InModuleScope UagOrchestrator { Get-UagNicCount 'twonic' } | Should -Be 2
        InModuleScope UagOrchestrator { Get-UagNicCount 'threenic' } | Should -Be 3
        InModuleScope UagOrchestrator { Get-UagNicCount 'twonic-large' } | Should -Be 2
        InModuleScope UagOrchestrator { Get-UagNicCount 'threenic-xl' } | Should -Be 3
        InModuleScope UagOrchestrator { Get-UagNicCount 'onenic-L' } | Should -Be 1
        InModuleScope UagOrchestrator { Get-UagNicCount 'TWONIC' } | Should -Be 2
    }

    It 'rejects anything else' {
        { InModuleScope UagOrchestrator { Get-UagNicCount 'fournic' } } | Should -Throw '*Unsupported deploymentOption*'
    }
}
