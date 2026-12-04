#Requires -Version 7.2
#Requires -PSEdition Core
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

<#
    The Omnissa INI vocabulary, and the warnings built on it.

    The property that matters here is restraint. This check exists to catch typos, and a
    typo check that cries wolf is worse than none: people stop reading the warnings, and
    then stop reading the real ones too. So most of these tests assert that something is
    NOT warned about - a different case, a numbered section, an indexed key, a section
    this project does not claim to know.

    The vocabulary itself is derived from the example INI files Omnissa ships, by
    scripts/Update-VendorSchema.ps1. It is not exhaustive and the tests say so: an
    unrecognised key is a warning, never a failure.
#>

BeforeAll {
    $script:ModulePath = Join-Path (Split-Path -Parent $PSScriptRoot) 'src/UagOrchestrator/UagOrchestrator.psd1'
    Import-Module $script:ModulePath -Force

    $script:TempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("uag-schema-tests-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $script:TempRoot -Force

    function New-SchemaIni {
        param([string] $Body, [string] $Name = 'schema.ini')
        $path = Join-Path $script:TempRoot $Name
        $header = @"
[General]
name=uag-schema
deploymentOption=onenic
ip0=192.0.2.10
netmask0=255.255.255.0
defaultGateway=192.0.2.1
dns=198.51.100.53

"@
        [System.IO.File]::WriteAllText($path, $header + $Body, [System.Text.UTF8Encoding]::new($false))
        return $path
    }

    function Get-VendorChecks {
        param([string] $Path)
        return @((Test-UagConfiguration -Path $Path -Local -WarningAction SilentlyContinue).Checks |
                Where-Object { $_.Check -like 'vendor:*' })
    }
}

AfterAll {
    if ($script:TempRoot -and (Test-Path -LiteralPath $script:TempRoot)) {
        Remove-Item -LiteralPath $script:TempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Describe 'the derived vocabulary' {

    It 'knows the sections the vendor examples define' {
        InModuleScope UagOrchestrator {
            foreach ($section in @('Horizon', 'SSLCert', 'Airwatch', 'RADIUSAuth', 'SecurIDAuth', 'HighAvailability')) {
                $script:UagVendorSchema.Contains($section) | Should -BeTrue -Because "the bundle's examples define [$section]"
            }
        }
    }

    It 'treats AmazonEC2 as a name, not as the second Amazon' {
        # The one place a trailing digit is part of the word rather than an index.
        InModuleScope UagOrchestrator {
            Get-UagVendorSectionName -Section 'AmazonEC2' | Should -Be 'AmazonEC2'
            Test-UagVendorKey -Section 'AmazonEC2' -Key 'amiId' | Should -BeTrue
        }
    }

    It 'resolves <_> to its family' -ForEach @('WebReverseProxy1', 'WebReverseProxy12', 'OriginHeaderDetails3', 'IDPExternalMetadata1') {
        InModuleScope UagOrchestrator -Parameters @{ S = $_ } {
            param($S)
            Get-UagVendorSectionName -Section $S | Should -Not -BeNullOrEmpty
        }
    }

    It 'does not claim to know a section the examples never show' {
        InModuleScope UagOrchestrator {
            Get-UagVendorSectionName -Section 'Proxmox' | Should -BeNullOrEmpty
            Get-UagVendorSectionName -Section 'Orchestrator' | Should -BeNullOrEmpty
            Get-UagVendorSectionName -Section 'Secrets' | Should -BeNullOrEmpty
        }
    }

    It 'matches a key whatever its case' {
        # The vendor's parser stores into a PowerShell hashtable, which is
        # case-insensitive, and its own examples spell proxyDestinationUrl both ways.
        # Warning about case would be a false positive about nothing.
        InModuleScope UagOrchestrator {
            Test-UagVendorKey -Section 'Horizon' -Key 'proxyDestinationUrl' | Should -BeTrue
            Test-UagVendorKey -Section 'Horizon' -Key 'proxyDestinationURL' | Should -BeTrue
            Test-UagVendorKey -Section 'Horizon' -Key 'PROXYDESTINATIONURL' | Should -BeTrue
        }
    }

    It 'matches an indexed key at any index' {
        InModuleScope UagOrchestrator {
            foreach ($key in @('ip0', 'ip1', 'ip9')) {
                Test-UagVendorKey -Section 'General' -Key $key | Should -BeTrue
            }
        }
    }
}

Describe 'suggesting the key that was meant' {

    It 'suggests the real key for a one-character typo' {
        InModuleScope UagOrchestrator {
            Get-UagNearestVendorKey -Section 'SSLCert' -Key 'pemCert' | Should -Be 'pemCerts'
            Get-UagNearestVendorKey -Section 'Horizon' -Key 'proxyDestinatonUrl' | Should -Be 'proxyDestinationUrl'
        }
    }

    It 'suggests nothing rather than something wrong' {
        # A suggestion reads as authoritative, so an unrelated key must produce none.
        InModuleScope UagOrchestrator {
            Get-UagNearestVendorKey -Section 'Horizon' -Key 'zzzz' | Should -BeNullOrEmpty
            Get-UagNearestVendorKey -Section 'Horizon' -Key 'completelyUnrelatedSetting' | Should -BeNullOrEmpty
        }
    }

    It 'says nothing about a key too short to be confident about' {
        InModuleScope UagOrchestrator {
            # [General] really does define both 'ds' and 'dns'. For a two-character key,
            # one edit is half the word, and guessing between two valid settings is
            # worse than saying nothing.
            Get-UagNearestVendorKey -Section 'General' -Key 'dx' | Should -BeNullOrEmpty
            Get-UagNearestVendorKey -Section 'General' -Key 'dn' | Should -BeNullOrEmpty
        }
    }

    It 'says nothing when two real keys are equally close' {
        InModuleScope UagOrchestrator {
            # A tie means the tool does not know which was meant, and a suggestion would
            # read as though it did.
            $section = 'General'
            $tied = Get-UagNearestVendorKey -Section $section -Key 'xxxxxxxxxxxx'
            $tied | Should -BeNullOrEmpty
        }
    }
}

Describe 'what validation reports' {

    It 'passes a file whose vendor sections are all recognised' {
        $path = New-SchemaIni -Name 'clean.ini' -Body @'
[Horizon]
proxyDestinationUrl=https://cs.example.invalid
authMethods=certificate-auth

[SSLCert]
pemCerts=C:\certs\server.pem
pemPrivKey=C:\certs\server.key
'@
        $checks = Get-VendorChecks -Path $path
        @($checks | Where-Object { $_.State -eq 'Warn' }) | Should -BeNullOrEmpty
        @($checks | Where-Object { $_.Check -eq 'vendor:sections' -and $_.State -eq 'Pass' }).Count | Should -Be 1
    }

    It 'warns about a typo and names the key that was meant' {
        $path = New-SchemaIni -Name 'typo.ini' -Body @'
[Horizon]
proxyDestinatonUrl=https://cs.example.invalid
'@
        $warning = @(Get-VendorChecks -Path $path | Where-Object { $_.State -eq 'Warn' })[0]
        $warning | Should -Not -BeNullOrEmpty
        $warning.Detail | Should -Match 'proxyDestinatonUrl'
        $warning.Remedy | Should -Match 'proxyDestinationUrl'
    }

    It 'warns, never fails' {
        # The examples are not exhaustive, so refusing an unlisted key would turn a
        # correct configuration into an error.
        $path = New-SchemaIni -Name 'unknown.ini' -Body @'
[Horizon]
someKeyNoExampleDemonstrates=whatever
'@
        $checks = Get-VendorChecks -Path $path
        @($checks | Where-Object { $_.State -eq 'Fail' }) | Should -BeNullOrEmpty
        @($checks | Where-Object { $_.State -eq 'Warn' }).Count | Should -Be 1
    }

    It 'says the examples are not exhaustive when it has no suggestion' {
        $path = New-SchemaIni -Name 'nosuggestion.ini' -Body @'
[Horizon]
someKeyNoExampleDemonstrates=whatever
'@
        $warning = @(Get-VendorChecks -Path $path | Where-Object { $_.State -eq 'Warn' })[0]
        $warning.Remedy | Should -Match 'not exhaustive'
    }

    It 'leaves this project''s own sections alone' {
        # [Proxmox], [Orchestrator], [Import] and [Secrets] are validated elsewhere and
        # are not part of the vendor vocabulary at all.
        $path = New-SchemaIni -Name 'ours.ini' -Body @'
[Orchestrator]
provider=Proxmox

[Proxmox]
node=pve01
sshTarget=root@pve01
diskStorage=local-lvm
snippetStorage=local
bridge0=vmbr0
'@
        Get-VendorChecks -Path $path | Should -BeNullOrEmpty
    }

    It 'checks a numbered section against its family' {
        $path = New-SchemaIni -Name 'numbered.ini' -Body @'
[WebReverseProxy1]
instanceId=intranet
proxyDestinationURL=https://intranet.example.invalid
proxyPattern=/(intranet)(.*)

[WebReverseProxy2]
instanceId=portal
proxyPatern=/(portal)(.*)
'@
        $warnings = @(Get-VendorChecks -Path $path | Where-Object { $_.State -eq 'Warn' })
        $warnings.Count | Should -Be 1 -Because 'only the misspelling in the second instance is wrong'
        $warnings[0].Check | Should -Be 'vendor:WebReverseProxy2'
        $warnings[0].Remedy | Should -Match 'proxyPattern'
    }

    It 'never puts a vendor value in the report' {
        # Several of these sections hold certificates and endpoints.
        $path = New-SchemaIni -Name 'values.ini' -Body @'
[SSLCert]
pemPrivKeyy=DoNotPrintThisValue
'@
        ((Get-VendorChecks -Path $path) | Out-String) | Should -Not -Match 'DoNotPrintThisValue'
    }
}

Describe 'the schema is generated, not hand-written' {

    It 'carries its provenance in the file' {
        $text = Get-Content -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) 'src/UagOrchestrator/Private/VendorSchema.ps1') -Raw
        $text | Should -Match 'Update-VendorSchema\.ps1'
        $text | Should -Match 'not exhaustive'
    }

    It 'has a regenerator that reads a bundle' {
        $script = Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts/Update-VendorSchema.ps1'
        Test-Path -LiteralPath $script | Should -BeTrue
        $text = Get-Content -LiteralPath $script -Raw
        # Names only: no example's value may be written into the repository.
        $text | Should -Match 'Split\(''='', 2\)\[0\]'
    }
}
