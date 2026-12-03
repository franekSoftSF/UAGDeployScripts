#Requires -Version 7.2
#Requires -PSEdition Core
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

<#
    INI parsing, export and merging.

    The point of most of these tests is vendor compatibility: the parser must agree with
    the Omnissa uagdeploy.psm1 ImportIni function, including the places where that
    function silently drops something. Where it drops, this parser drops too but records
    a warning, and that is what is asserted here.
#>

BeforeAll {
    $script:ModulePath = Join-Path (Split-Path -Parent $PSScriptRoot) 'src/UagOrchestrator/UagOrchestrator.psd1'
    Import-Module $script:ModulePath -Force
    $script:TempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("uag-tests-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $script:TempRoot -Force

    function New-TestIni {
        param([string] $Content, [string] $Name = 'test.ini')
        $path = Join-Path $script:TempRoot $Name
        [System.IO.File]::WriteAllText($path, $Content, [System.Text.UTF8Encoding]::new($false))
        return $path
    }
}

AfterAll {
    if ($script:TempRoot -and (Test-Path -LiteralPath $script:TempRoot)) {
        Remove-Item -LiteralPath $script:TempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Describe 'Import-UagIni' {

    Context 'basic structure' {
        It 'reads sections and keys in order' {
            $path = New-TestIni @'
[General]
name=uag1
deploymentOption=onenic

[Proxmox]
vmid=901
'@
            $config = Import-UagIni -Path $path
            @($config.Sections.Keys) | Should -Be @('General', 'Proxmox')
            @($config.Sections['General'].Values.Keys) | Should -Be @('name', 'deploymentOption')
            $config.Sections['Proxmox'].Values['vmid'] | Should -Be '901'
        }

        It 'exposes the appliance name on the configuration object' {
            $path = New-TestIni "[General]`nname=uag-lab`n"
            (Import-UagIni -Path $path).Name | Should -Be 'uag-lab'
        }

        It 'looks keys up case-insensitively, as the vendor hashtable does' {
            $path = New-TestIni "[General]`nDNS=192.0.2.53`n"
            $config = Import-UagIni -Path $path
            Get-UagSetting -Configuration $config -Section 'general' -Name 'dns' | Should -Be '192.0.2.53'
            Get-UagSetting -Configuration $config -Section 'GENERAL' -Name 'DNS' | Should -Be '192.0.2.53'
        }

        It 'returns the default for a missing section or key instead of throwing' {
            $path = New-TestIni "[General]`nname=x`n"
            $config = Import-UagIni -Path $path
            Get-UagSetting -Configuration $config -Section 'Nope' -Name 'key' -Default 'fallback' | Should -Be 'fallback'
            Get-UagSetting -Configuration $config -Section 'General' -Name 'nope' -Default 'fallback' | Should -Be 'fallback'
        }
    }

    Context 'vendor-compatible quirks' {
        It 'treats an empty value as NOT SET, matching the vendor regex' {
            # The vendor pattern is ([A-Za-z0-9#_-]+)=(.+) - at least one character is
            # required after '=', so 'sshEnabled=' leaves the key unset rather than empty.
            $path = New-TestIni "[General]`nname=x`nsshEnabled=`n"
            $config = Import-UagIni -Path $path
            $config.Sections['General'].Values.Contains('sshEnabled') | Should -BeFalse
            $config.Warnings | Should -Not -BeNullOrEmpty
            ($config.Warnings -join ' ') | Should -Match 'sshEnabled'
        }

        It 'unwraps a double-quoted value and unescapes embedded quotes' {
            # UAG 26.03+ INI exports quote values that contain special characters.
            $path = New-TestIni '[General]
name=x
sshLoginBannerText="Say \"hello\" first"
'
            $config = Import-UagIni -Path $path
            Get-UagSetting -Configuration $config -Section 'General' -Name 'sshLoginBannerText' |
                Should -Be 'Say "hello" first'
        }

        It 'lets a repeated section RESET it, as the vendor parser does, and warns' {
            $path = New-TestIni @'
[General]
name=first
DNS=192.0.2.53

[General]
name=second
'@
            $config = Import-UagIni -Path $path
            Get-UagSetting -Configuration $config -Section 'General' -Name 'name' | Should -Be 'second'
            Get-UagSetting -Configuration $config -Section 'General' -Name 'DNS' | Should -BeNullOrEmpty
            ($config.Warnings -join ' ') | Should -Match 'more than once'
        }

        It 'ignores comment lines' {
            $path = New-TestIni "[General]`n# name=commented`nname=real`n"
            Get-UagSetting -Configuration (Import-UagIni -Path $path) -Section 'General' -Name 'name' |
                Should -Be 'real'
        }

        It 'warns that a semicolon comment is not a comment to the vendor parser' {
            $path = New-TestIni "[General]`n; this is not a vendor comment`nname=x`n"
            ((Import-UagIni -Path $path).Warnings -join ' ') | Should -Match 'semicolon'
        }

        It 'warns and ignores a key that appears before any section header' {
            $path = New-TestIni "stray=1`n[General]`nname=x`n"
            $config = Import-UagIni -Path $path
            ($config.Warnings -join ' ') | Should -Match 'before any'
            $config.Sections['General'].Values.Contains('stray') | Should -BeFalse
        }

        It 'keeps the last value when a key is repeated, and warns' {
            $path = New-TestIni "[General]`nname=first`nname=last`n"
            $config = Import-UagIni -Path $path
            Get-UagSetting -Configuration $config -Section 'General' -Name 'name' | Should -Be 'last'
            ($config.Warnings -join ' ') | Should -Match 'more than once'
        }

        It 'trims surrounding whitespace from values' {
            $path = New-TestIni "[General]`nname=   uag1   `n"
            Get-UagSetting -Configuration (Import-UagIni -Path $path) -Section 'General' -Name 'name' |
                Should -Be 'uag1'
        }
    }

    Context 'never discards anything silently' {
        It 'preserves unknown sections and unknown keys verbatim' {
            $path = New-TestIni @'
[General]
name=x

[SomeFutureUagSection]
futureKey=futureValue
anotherKey=42
'@
            $config = Import-UagIni -Path $path
            $config.Sections.Contains('SomeFutureUagSection') | Should -BeTrue
            Get-UagSetting -Configuration $config -Section 'SomeFutureUagSection' -Name 'futureKey' |
                Should -Be 'futureValue'
        }

        It 'reports an unparseable line rather than dropping it quietly' {
            $path = New-TestIni "[General]`nname=x`nthis line makes no sense`n"
            ((Import-UagIni -Path $path).Warnings -join ' ') | Should -Match 'could not be parsed'
        }
    }
}

Describe 'Export-UagIni' {

    It 'round-trips a file, preserving comments, blank lines and order' {
        $original = @'
# a leading comment
[General]
name=uag1

# about DNS
DNS=192.0.2.53
'@
        $path = New-TestIni $original 'roundtrip.ini'
        $config = Import-UagIni -Path $path
        $out = Join-Path $script:TempRoot 'roundtrip-out.ini'
        $null = Export-UagIni -Configuration $config -Path $out

        $written = Get-Content -LiteralPath $out -Raw
        $written | Should -Match '# a leading comment'
        $written | Should -Match '# about DNS'
        $written | Should -Match 'name=uag1'
        $written | Should -Match 'DNS=192\.0\.2\.53'
    }

    It 'writes a changed value in place of the original' {
        $path = New-TestIni "[General]`nname=before`n" 'change.ini'
        $config = Import-UagIni -Path $path
        Set-UagSetting -Configuration $config -Section 'General' -Name 'name' -Value 'after'
        $out = Join-Path $script:TempRoot 'change-out.ini'
        $null = Export-UagIni -Configuration $config -Path $out
        (Get-Content -LiteralPath $out -Raw) | Should -Match 'name=after'
        (Get-Content -LiteralPath $out -Raw) | Should -Not -Match 'name=before'
    }

    It 'appends a key added in memory' {
        $path = New-TestIni "[General]`nname=x`n" 'append.ini'
        $config = Import-UagIni -Path $path
        Set-UagSetting -Configuration $config -Section 'Proxmox' -Name 'vmid' -Value '901'
        $out = Join-Path $script:TempRoot 'append-out.ini'
        $null = Export-UagIni -Configuration $config -Path $out
        $written = Get-Content -LiteralPath $out -Raw
        $written | Should -Match '\[Proxmox\]'
        $written | Should -Match 'vmid=901'
    }

    It 'omits secret-bearing keys by default and says so in the file' {
        $path = New-TestIni "[Airwatch]`napiServerPassword=hunter2`napiServerUrl=https://x`n" 'secret.ini'
        $config = Import-UagIni -Path $path
        $out = Join-Path $script:TempRoot 'secret-out.ini'
        $null = Export-UagIni -Configuration $config -Path $out
        $written = Get-Content -LiteralPath $out -Raw
        $written | Should -Not -Match 'hunter2'
        $written | Should -Match 'omitted by Export-UagIni'
        $written | Should -Match 'apiServerUrl=https://x'
    }

    It 'writes secrets only when explicitly asked' {
        $path = New-TestIni "[Airwatch]`napiServerPassword=hunter2`n" 'secret2.ini'
        $config = Import-UagIni -Path $path
        $out = Join-Path $script:TempRoot 'secret2-out.ini'
        $null = Export-UagIni -Configuration $config -Path $out -IncludeSecrets
        (Get-Content -LiteralPath $out -Raw) | Should -Match 'hunter2'
    }

    It 'refuses to overwrite without -Force' {
        $path = New-TestIni "[General]`nname=x`n" 'overwrite.ini'
        $config = Import-UagIni -Path $path
        { Export-UagIni -Configuration $config -Path $path } | Should -Throw '*Refusing to overwrite*'
    }
}

Describe 'Merge-UagConfiguration' {

    It 'gives later layers precedence, key by key' {
        $defaults = Import-UagIni -Path (New-TestIni "[General]`nname=default`nDNS=192.0.2.1`ndeploymentOption=onenic`n" 'l1.ini')
        $appliance = Import-UagIni -Path (New-TestIni "[General]`nname=specific`nDNS=192.0.2.9`n" 'l2.ini')

        $merged = Merge-UagConfiguration -Layer $defaults, $appliance
        Get-UagSetting -Configuration $merged -Section 'General' -Name 'name' | Should -Be 'specific'
        Get-UagSetting -Configuration $merged -Section 'General' -Name 'DNS' | Should -Be '192.0.2.9'
        # Keys only the lower layer has must survive.
        Get-UagSetting -Configuration $merged -Section 'General' -Name 'deploymentOption' | Should -Be 'onenic'
    }

    It 'records which layer supplied each winning value' {
        $defaults = Import-UagIni -Path (New-TestIni "[General]`nname=default`ndeploymentOption=onenic`n" 'o1.ini')
        $appliance = Import-UagIni -Path (New-TestIni "[General]`nname=specific`n" 'o2.ini')
        $merged = Merge-UagConfiguration -Layer $defaults, $appliance

        $effective = Get-UagEffectiveConfiguration -Configuration $merged
        ($effective | Where-Object Name -eq 'name').Source | Should -Be 'o2.ini'
        ($effective | Where-Object Name -eq 'deploymentOption').Source | Should -Be 'o1.ini'
    }

    It 'merges sections from every layer' {
        $a = Import-UagIni -Path (New-TestIni "[General]`nname=x`n" 'm1.ini')
        $b = Import-UagIni -Path (New-TestIni "[Proxmox]`nvmid=901`n" 'm2.ini')
        $merged = Merge-UagConfiguration -Layer $a, $b
        @($merged.Sections.Keys) | Should -Contain 'General'
        @($merged.Sections.Keys) | Should -Contain 'Proxmox'
    }

    It 'rejects anything that is not a Uag.Configuration' {
        { Merge-UagConfiguration -Layer @([pscustomobject]@{ Nope = 1 }) } | Should -Throw '*Uag.Configuration*'
    }
}

Describe 'Get-UagEffectiveConfiguration' {

    It 'redacts secret values by default and flags them' {
        $path = New-TestIni "[RADIUSAuth]`nsharedSecret=topsecret`nhostName=radius.example.com`n" 'eff.ini'
        $effective = Get-UagEffectiveConfiguration -Configuration (Import-UagIni -Path $path)

        $secret = $effective | Where-Object Name -eq 'sharedSecret'
        $secret.Value | Should -Be '***REDACTED***'
        $secret.IsSecret | Should -BeTrue
        ($effective | Where-Object Name -eq 'hostName').Value | Should -Be 'radius.example.com'
    }

    It 'shows secrets only when explicitly asked' {
        $path = New-TestIni "[RADIUSAuth]`nsharedSecret=topsecret`n" 'eff2.ini'
        $effective = Get-UagEffectiveConfiguration -Configuration (Import-UagIni -Path $path) -IncludeSecrets
        ($effective | Where-Object Name -eq 'sharedSecret').Value | Should -Be 'topsecret'
    }
}
