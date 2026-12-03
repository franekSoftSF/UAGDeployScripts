#Requires -Version 7.2
#Requires -PSEdition Core
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

<#
    Secret references and the KeePass provider.

    Two halves, and the split is the usual one for this project.

    The first half is pure logic and runs anywhere: what counts as a reference, what
    counts as a secret, and the consequences of that distinction for export and for CSV
    import. Those consequences are where the bugs would be - a rule that is right in one
    place and forgotten in three is worse than no rule.

    The second half talks to a real keepassxc-cli against a vault created for the run and
    deleted after it. It is skipped, loudly, when the tool is not installed. It never
    opens a vault it did not create: the user's own KDBX files are not test fixtures.

    The test that matters most is the trailing-space one. TrimEnd() is the obvious way to
    strip the newline keepassxc-cli adds, and it silently corrupts any password ending in
    a space - a failure that shows up as an appliance that will not accept its own root
    password, with nothing in the log to explain why, because the value is redacted
    everywhere by design.
#>

BeforeDiscovery {
    $script:KeePassAvailable = [bool](
        (Get-Command -Name 'keepassxc-cli' -CommandType Application -ErrorAction SilentlyContinue) -or
        ($IsWindows -and (Test-Path -LiteralPath (Join-Path $env:ProgramFiles 'KeePassXC\keepassxc-cli.exe')))
    )
}

BeforeAll {
    $script:ModulePath = Join-Path (Split-Path -Parent $PSScriptRoot) 'src/UagOrchestrator/UagOrchestrator.psd1'
    Import-Module $script:ModulePath -Force

    $script:TempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("uag-secret-tests-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $script:TempRoot -Force

    # An isolated data root, so an exported attachment and the log go somewhere the test
    # owns and deletes.
    $script:SavedHome = $env:UAG_ORCHESTRATOR_HOME
    $env:UAG_ORCHESTRATOR_HOME = Join-Path $script:TempRoot 'home'
    $null = New-Item -ItemType Directory -Path $env:UAG_ORCHESTRATOR_HOME -Force

    function New-TestFile {
        param([string] $Content, [string] $Name)
        $path = Join-Path $script:TempRoot $Name
        [System.IO.File]::WriteAllText($path, $Content, [System.Text.UTF8Encoding]::new($false))
        return $path
    }

    function ConvertFrom-TestSecureString {
        # Only in the tests. The module has no command that does this, on purpose.
        param([System.Security.SecureString] $Secure)
        return [System.Net.NetworkCredential]::new('', $Secure).Password
    }
}

AfterAll {
    Lock-UagSecretVault -ErrorAction SilentlyContinue
    $env:UAG_ORCHESTRATOR_HOME = $script:SavedHome
    if ($script:TempRoot -and (Test-Path -LiteralPath $script:TempRoot)) {
        Remove-Item -LiteralPath $script:TempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Describe 'What counts as a reference' {

    It 'accepts <_>' -ForEach @(
        'keepass:UAG Lab/uag-edge-01'
        'keepass:UAG Lab/uag-edge-01#AdminPassword'
        'secretmanagement:uag-root'
        'a-b:x'
    ) {
        InModuleScope UagOrchestrator -Parameters @{ V = $_ } {
            param($V)
            Test-UagSecretReferenceSyntax -Value $V | Should -BeTrue
        }
    }

    It 'rejects <_>' -ForEach @(
        'hunter2'
        ''
        '   '
        'C:\lab\uag.kdbx'          # a drive letter is not a scheme
        'keepass:'                 # no identifier
        '1keepass:x'               # a scheme does not start with a digit
    ) {
        InModuleScope UagOrchestrator -Parameters @{ V = $_ } {
            param($V)
            Test-UagSecretReferenceSyntax -Value $V | Should -BeFalse
        }
    }

    It 'is case-insensitive about the scheme, as the parser is' {
        InModuleScope UagOrchestrator {
            Test-UagSecretReferenceSyntax -Value 'KeePass:Lab/x' | Should -BeTrue
        }
    }

    It 'treats a Windows path as a literal, not a reference' {
        # The one false positive worth naming: 'C:\...' parses as scheme 'C' under a
        # looser rule, and a path is exactly the kind of thing that ends up in a settings
        # file by mistake.
        InModuleScope UagOrchestrator {
            Test-UagSecretReferenceSyntax -Value 'C:\lab\vault.kdbx' | Should -BeFalse
        }
    }
}

Describe 'Parsing a reference' {

    It 'defaults to no attribute, which the provider reads as Password' {
        InModuleScope UagOrchestrator {
            $parsed = ConvertTo-UagSecretReference 'keepass:UAG Lab/uag-edge-01'
            $parsed.Provider | Should -Be 'keepass'
            $parsed.Identifier | Should -Be 'UAG Lab/uag-edge-01'
            $parsed.Attribute | Should -BeNullOrEmpty
        }
    }

    It 'splits on the last hash, so an entry name may contain one' {
        InModuleScope UagOrchestrator {
            $parsed = ConvertTo-UagSecretReference 'keepass:Lab/host#3#AdminPassword'
            $parsed.Identifier | Should -Be 'Lab/host#3'
            $parsed.Attribute | Should -Be 'AdminPassword'
        }
    }

    It 'accepts the leading slash KeePassXC shows in its own interface' {
        InModuleScope UagOrchestrator {
            (ConvertTo-UagSecretReference 'keepass:/UAG Lab/uag-edge-01').Identifier |
                Should -Be 'UAG Lab/uag-edge-01'
        }
    }

    It 'lower-cases the provider so the reference is not case-sensitive' {
        InModuleScope UagOrchestrator {
            (ConvertTo-UagSecretReference 'KeePass:Lab/x').Provider | Should -Be 'keepass'
        }
    }

    It 'refuses a trailing hash with no attribute' {
        InModuleScope UagOrchestrator {
            { ConvertTo-UagSecretReference 'keepass:Lab/x#' } | Should -Throw '*names no attribute*'
        }
    }

    It 'names the known providers when the text is not a reference' {
        InModuleScope UagOrchestrator {
            { ConvertTo-UagSecretReference 'hunter2' } | Should -Throw '*keepass*'
        }
    }
}

Describe 'A reference is not a secret' {

    It 'treats a literal under a secret-looking name as a secret' {
        InModuleScope UagOrchestrator {
            Test-UagSecretValue -Name 'rootPassword' -Value 'hunter2' | Should -BeTrue
        }
    }

    It 'does not treat a reference as a secret' {
        InModuleScope UagOrchestrator {
            Test-UagSecretValue -Name 'rootPassword' -Value 'keepass:Lab/uag-edge-01' | Should -BeFalse
        }
    }

    It 'leaves an ordinary name alone either way' {
        InModuleScope UagOrchestrator {
            Test-UagSecretValue -Name 'ip0' -Value '192.0.2.10' | Should -BeFalse
        }
    }

    It 'treats an unknown value under a secret-looking name as a secret' {
        # The asymmetry that makes the rule safe: only a parseable reference is exempt.
        InModuleScope UagOrchestrator {
            Test-UagSecretValue -Name 'adminPassword' -Value 'keepass' | Should -BeTrue
        }
    }

    It 'treats a reference-shaped password as a secret when the scheme names no provider' {
        # 'Passw0rd:something' is a plausible password and is reference-shaped. Exempting
        # it on shape alone would write it to every generated INI file.
        InModuleScope UagOrchestrator {
            Test-UagSecretValue -Name 'rootPassword' -Value 'Passw0rd:letmein' | Should -BeTrue
            Test-UagSecretValue -Name 'rootPassword' -Value 'notavault:Lab/x' | Should -BeTrue
        }
    }

    It 'exempts a reference whatever the case of its scheme' {
        InModuleScope UagOrchestrator {
            Test-UagSecretValue -Name 'rootPassword' -Value 'KeePass:Lab/uag-edge-01' | Should -BeFalse
        }
    }

    Context 'Export-UagIni' {

        It 'writes a reference through, and omits a literal' {
            $source = New-TestFile -Name 'export-secrets.ini' -Content @'
[General]
name=uag-export

[Secrets]
rootPassword=keepass:UAG Lab/uag-edge-01
adminPassword=literal-password-should-not-survive
'@
            $config = Import-UagIni -Path $source
            $out = Join-Path $script:TempRoot 'exported.ini'
            Export-UagIni -Configuration $config -Path $out -Force

            $text = Get-Content -LiteralPath $out -Raw
            $text | Should -Match ([regex]::Escape('rootPassword=keepass:UAG Lab/uag-edge-01'))
            $text | Should -Not -Match 'literal-password-should-not-survive'
            $text | Should -Match 'adminPassword omitted'
        }

        It 'round-trips a reference so a generated batch keeps it' {
            # The failure this prevents: a template with references, exported per
            # appliance, silently losing every one of them and falling back to a prompt.
            $source = New-TestFile -Name 'roundtrip.ini' -Content @'
[General]
name=uag-roundtrip

[Secrets]
rootPassword=keepass:UAG Lab/uag-edge-01
'@
            $out = Join-Path $script:TempRoot 'roundtrip-out.ini'
            Export-UagIni -Configuration (Import-UagIni -Path $source) -Path $out -Force

            (Get-UagSecretReference -Path $out).Reference | Should -Be 'keepass:UAG Lab/uag-edge-01'
        }
    }

    Context 'Import-UagApplianceCsv' {

        BeforeAll {
            $script:CsvTemplate = New-TestFile -Name 'csv-template.ini' -Content @'
[General]
name=placeholder
deploymentOption=onenic
ip0=192.0.2.10
netmask0=255.255.255.0
defaultGateway=192.0.2.1
dns=198.51.100.53

[Orchestrator]
provider=Proxmox

[Proxmox]
node=pve01
sshTarget=root@pve01
diskStorage=local-lvm
snippetStorage=local
bridge0=vmbr0
'@
        }

        It 'accepts a column of references, which is the point of the feature' {
            $csv = New-TestFile -Name 'refs.csv' -Content @'
name,Proxmox.vmid,Secrets.rootPassword
uag-edge-01,9401,keepass:UAG Lab/uag-edge-01
uag-edge-02,9402,keepass:UAG Lab/uag-edge-02
'@
            $outDir = Join-Path $script:TempRoot 'csv-out'
            $generated = @(Import-UagApplianceCsv -Path $csv -Template $script:CsvTemplate -OutputDirectory $outDir -Force)

            $generated.Count | Should -Be 2
            foreach ($item in $generated) {
                $declared = @(Get-UagSecretReference -Path $item.Path)
                $declared.Count | Should -Be 1
                $declared[0].IsReference | Should -BeTrue
            }
            (Get-UagSecretReference -Path ($generated | Where-Object { $_.Appliance -eq 'uag-edge-02' }).Path).Reference |
                Should -Be 'keepass:UAG Lab/uag-edge-02'
        }

        It 'still refuses a literal password, and names the row' {
            $csv = New-TestFile -Name 'literal.csv' -Content @'
name,Proxmox.vmid,Secrets.rootPassword
uag-edge-01,9401,keepass:UAG Lab/uag-edge-01
uag-edge-02,9402,an-actual-password
'@
            $outDir = Join-Path $script:TempRoot 'csv-out-bad'
            { Import-UagApplianceCsv -Path $csv -Template $script:CsvTemplate -OutputDirectory $outDir -Force } |
                Should -Throw '*row 3*'
        }

        It 'does not repeat the password it refused' {
            # An error message is copied into transcripts and bug reports. Naming the
            # cell is enough to fix it; quoting the value spreads it.
            $csv = New-TestFile -Name 'literal2.csv' -Content @'
name,Secrets.rootPassword
uag-edge-01,SuperSecret123
'@
            $outDir = Join-Path $script:TempRoot 'csv-out-bad2'
            $message = $null
            try { Import-UagApplianceCsv -Path $csv -Template $script:CsvTemplate -OutputDirectory $outDir -Force }
            catch { $message = $_.Exception.Message }

            $message | Should -Not -BeNullOrEmpty
            $message | Should -Not -Match 'SuperSecret123'
        }
    }
}

Describe 'The [Secrets] section' {

    BeforeAll {
        $script:SecretIni = New-TestFile -Name 'secrets-section.ini' -Content @'
[General]
name=uag-secrets

[Secrets]
vault=C:\lab\uag-lab.kdbx
rootPassword=keepass:UAG Lab/uag-edge-01
adminPassword=keepass:UAG Lab/uag-edge-01#AdminPassword
nonsense=ignored
'@
    }

    It 'reports the references it declares' {
        $declared = @(Get-UagSecretReference -Path $script:SecretIni)
        $declared.Count | Should -Be 2
        ($declared | Where-Object { $_.Key -eq 'rootPassword' }).Reference | Should -Be 'keepass:UAG Lab/uag-edge-01'
    }

    It 'does not treat the vault path as a reference declaration' {
        @(Get-UagSecretReference -Path $script:SecretIni).Key | Should -Not -Contain 'vault'
    }

    It 'flags a literal instead of using it' {
        $path = New-TestFile -Name 'literal-secret.ini' -Content @'
[General]
name=uag-literal

[Secrets]
rootPassword=hunter2
'@
        $declared = @(Get-UagSecretReference -Path $path)
        $declared[0].IsReference | Should -BeFalse
        $declared[0].Reference | Should -BeNullOrEmpty
        $declared[0].Problem | Should -Match 'holds references'
    }

    It 'never echoes the literal it is complaining about' {
        $path = New-TestFile -Name 'literal-secret2.ini' -Content @'
[General]
name=uag-literal2

[Secrets]
rootPassword=DoNotPrintThis
'@
        (Get-UagSecretReference -Path $path)[0].Problem | Should -Not -Match 'DoNotPrintThis'
    }

    Context 'validation' {

        It 'skips resolution when no vault is unlocked, and says which one to open' {
            Lock-UagSecretVault
            $checks = @((Test-UagConfiguration -Path $script:SecretIni -Local).Checks |
                    Where-Object { $_.Check -eq 'secret:rootPassword' })

            $checks.Count | Should -Be 1
            $checks[0].State | Should -Be 'Skip'
            $checks[0].Remedy | Should -Match ([regex]::Escape('C:\lab\uag-lab.kdbx'))
        }

        It 'fails a literal' {
            $path = New-TestFile -Name 'validate-literal.ini' -Content @'
[General]
name=uag-vl

[Secrets]
rootPassword=hunter2
'@
            $check = @((Test-UagConfiguration -Path $path -Local).Checks |
                    Where-Object { $_.Check -eq 'secret:rootPassword' })[0]
            $check.State | Should -Be 'Fail'
        }

        It 'fails an unknown provider' {
            $path = New-TestFile -Name 'validate-provider.ini' -Content @'
[General]
name=uag-vp

[Secrets]
rootPassword=nosuchvault:Lab/x
'@
            $check = @((Test-UagConfiguration -Path $path -Local).Checks |
                    Where-Object { $_.Check -eq 'secret:rootPassword' })[0]
            $check.State | Should -Be 'Fail'
            $check.Detail | Should -Match 'Unknown secret provider'
        }

        It 'warns about a key it does not read, rather than ignoring it silently' {
            $check = @((Test-UagConfiguration -Path $script:SecretIni -Local).Checks |
                    Where-Object { $_.Check -eq 'secret:unknown' })
            $check.Count | Should -Be 1
            $check[0].State | Should -Be 'Warn'
            $check[0].Detail | Should -Match 'nonsense'
        }
    }
}

Describe 'Resolution precedence' {

    It 'prefers an explicitly supplied password over the file' {
        # Overriding a file for one run should not mean editing the file - and it must
        # not touch the vault for a value it is about to discard, which is what this
        # asserts by succeeding with no vault open.
        InModuleScope UagOrchestrator -Parameters @{ Root = (Split-Path -Parent $PSScriptRoot) } {
            param($Root)
            Lock-UagSecretVault

            $path = Join-Path ([System.IO.Path]::GetTempPath()) ("uag-prec-" + [guid]::NewGuid().ToString('N') + '.ini')
            [System.IO.File]::WriteAllText($path, @"
[General]
name=uag-precedence

[Secrets]
rootPassword=keepass:Lab/never-resolved
"@)
            try {
                $explicit = ConvertTo-SecureString 'from-the-command-line' -AsPlainText -Force
                $resolved = Resolve-UagApplianceSecret -Configuration (Import-UagIni -Path $path) `
                    -RootPassword $explicit -AdminPassword $null

                $resolved.RootPassword | Should -Be $explicit
                $resolved.FromVault.Count | Should -Be 0
            }
            finally { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue }
        }
    }

    It 'asks for an unlocked vault, naming the file, when a reference needs one' {
        InModuleScope UagOrchestrator {
            Lock-UagSecretVault

            $path = Join-Path ([System.IO.Path]::GetTempPath()) ("uag-prec2-" + [guid]::NewGuid().ToString('N') + '.ini')
            [System.IO.File]::WriteAllText($path, @"
[General]
name=uag-precedence2

[Secrets]
vault=D:\vaults\lab.kdbx
rootPassword=keepass:Lab/uag-edge-01
"@)
            try {
                { Resolve-UagApplianceSecret -Configuration (Import-UagIni -Path $path) `
                        -RootPassword $null -AdminPassword $null } |
                    Should -Throw '*D:\vaults\lab.kdbx*'
            }
            finally { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue }
        }
    }

    It 'refuses a literal rather than deploying with it' {
        InModuleScope UagOrchestrator {
            $path = Join-Path ([System.IO.Path]::GetTempPath()) ("uag-prec3-" + [guid]::NewGuid().ToString('N') + '.ini')
            [System.IO.File]::WriteAllText($path, @"
[General]
name=uag-precedence3

[Secrets]
rootPassword=hunter2
"@)
            try {
                { Resolve-UagApplianceSecret -Configuration (Import-UagIni -Path $path) `
                        -RootPassword $null -AdminPassword $null } |
                    Should -Throw '*holds references*'
            }
            finally { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue }
        }
    }
}

Describe 'Get-UagSecretProvider' {

    It 'declares keepass as Untested, not as working' {
        $keepass = Get-UagSecretProvider -Name 'keepass'
        $keepass.Status | Should -Be 'Untested'
    }

    It 'reports whether the tool is actually present' {
        $keepass = Get-UagSecretProvider -Name 'keepass'
        $keepass.Available | Should -BeOfType [bool]
        $keepass.Detail | Should -Not -BeNullOrEmpty
    }
}

# ===========================================================================
# From here down a real keepassxc-cli runs against a vault created for the run.
# ===========================================================================
Describe 'KeePass provider against a real vault' -Skip:(-not $script:KeePassAvailable) {

    BeforeAll {
        $script:VaultDir = Join-Path $script:TempRoot 'vault'
        $null = New-Item -ItemType Directory -Path $script:VaultDir -Force
        $script:VaultPath = Join-Path $script:VaultDir 'uag-test.kdbx'
        $script:VaultSecret = 'uag-test-vault-' + [guid]::NewGuid().ToString('N').Substring(0, 12)
        $script:Master = ConvertTo-SecureString $script:VaultSecret -AsPlainText -Force

        $script:Cli = InModuleScope UagOrchestrator { Get-UagKeePassXcPath }

        function Invoke-TestCli {
            # Only the test fixture builds a vault, so this writes straight to stdin
            # rather than going through the module. The module itself never passes a
            # secret any other way either; see Invoke-UagProcess -SecureStandardInput.
            param([string[]] $Arguments, [string] $StdIn)
            $psi = [System.Diagnostics.ProcessStartInfo]::new()
            $psi.FileName = $script:Cli
            foreach ($a in $Arguments) { $psi.ArgumentList.Add($a) }
            $psi.RedirectStandardInput = $true
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.UseShellExecute = $false
            $process = [System.Diagnostics.Process]::Start($psi)
            $process.StandardInput.Write($StdIn)
            $process.StandardInput.Close()
            $null = $process.WaitForExit(60000)
            $code = $process.ExitCode
            $process.Dispose()
            return $code
        }

        # The fixture. 'trailing' deliberately ends with a space.
        $created = Invoke-TestCli -Arguments @('db-create', '-q', '-p', $script:VaultPath) `
            -StdIn "$($script:VaultSecret)`n$($script:VaultSecret)`n"
        if ($created -ne 0) { throw "Could not create the test vault (exit $created)." }

        $null = Invoke-TestCli -Arguments @('mkdir', '-q', $script:VaultPath, 'Lab') -StdIn "$($script:VaultSecret)`n"

        $script:EdgePassword = 'R00t-P@ss edge01'
        $null = Invoke-TestCli -Arguments @('add', '-q', '-p', '-u', 'root', $script:VaultPath, 'Lab/uag-edge-01') `
            -StdIn "$($script:VaultSecret)`n$($script:EdgePassword)`n"

        $script:TrailingPassword = 'ends-with-a-space '
        $null = Invoke-TestCli -Arguments @('add', '-q', '-p', $script:VaultPath, 'Lab/trailing') `
            -StdIn "$($script:VaultSecret)`n$($script:TrailingPassword)`n"

        $null = Invoke-TestCli -Arguments @('add', '-q', '-p', $script:VaultPath, 'Lab/empty') `
            -StdIn "$($script:VaultSecret)`n`n"

        $script:AttachmentSource = Join-Path $script:VaultDir 'server.pfx'
        [System.IO.File]::WriteAllText($script:AttachmentSource, 'not a real pfx, just bytes')
        $null = Invoke-TestCli -Arguments @('attachment-import', '-q', $script:VaultPath, 'Lab/uag-edge-01', 'server.pfx', $script:AttachmentSource) `
            -StdIn "$($script:VaultSecret)`n"
    }

    AfterEach { Lock-UagSecretVault }

    Context 'unlocking' {

        It 'opens the vault and counts its entries' {
            Unlock-UagSecretVault -Path $script:VaultPath -MasterPassword $script:Master -WarningAction SilentlyContinue
            $vault = Get-UagSecretVault
            $vault.Provider | Should -Be 'keepass'
            $vault.EntryCount | Should -Be 3
        }

        It 'refuses a wrong master password without blaming the entry' {
            { Unlock-UagSecretVault -Path $script:VaultPath `
                    -MasterPassword (ConvertTo-SecureString 'wrong' -AsPlainText -Force) -WarningAction SilentlyContinue } |
                Should -Throw '*master password*'
        }

        It 'leaves no session behind after a failed unlock' {
            try {
                Unlock-UagSecretVault -Path $script:VaultPath `
                    -MasterPassword (ConvertTo-SecureString 'wrong' -AsPlainText -Force) -WarningAction SilentlyContinue
            }
            catch { Write-Debug 'expected' }
            Get-UagSecretVault | Should -BeNullOrEmpty
        }

        It 'warns that the provider is Untested' {
            $warnings = @()
            Unlock-UagSecretVault -Path $script:VaultPath -MasterPassword $script:Master -WarningVariable warnings -WarningAction SilentlyContinue
            ($warnings -join ' ') | Should -Match 'Untested'
        }

        It 'refuses a vault that does not exist' {
            { Unlock-UagSecretVault -Path (Join-Path $script:VaultDir 'nope.kdbx') -MasterPassword $script:Master } |
                Should -Throw '*does not exist*'
        }
    }

    Context 'resolving' {

        BeforeEach {
            Unlock-UagSecretVault -Path $script:VaultPath -MasterPassword $script:Master -WarningAction SilentlyContinue
        }

        It 'resolves the password' {
            ConvertFrom-TestSecureString (Get-UagSecret 'keepass:Lab/uag-edge-01') | Should -Be $script:EdgePassword
        }

        It 'preserves a trailing space' {
            # The whole reason ConvertTo-UagSecretValue strips exactly one line ending
            # instead of calling TrimEnd().
            ConvertFrom-TestSecureString (Get-UagSecret 'keepass:Lab/trailing') | Should -Be $script:TrailingPassword
        }

        It 'resolves a named attribute' {
            ConvertFrom-TestSecureString (Get-UagSecret 'keepass:Lab/uag-edge-01#UserName') | Should -Be 'root'
        }

        It 'accepts the leading slash' {
            ConvertFrom-TestSecureString (Get-UagSecret 'keepass:/Lab/uag-edge-01') | Should -Be $script:EdgePassword
        }

        It 'returns a SecureString and nothing else' {
            Get-UagSecret 'keepass:Lab/uag-edge-01' | Should -BeOfType [System.Security.SecureString]
        }

        It 'refuses an empty value rather than deploying a blank password' {
            { Get-UagSecret 'keepass:Lab/empty' } | Should -Throw '*empty value*'
        }

        It 'names the reference when the entry does not exist' {
            { Get-UagSecret 'keepass:Lab/no-such-entry' } | Should -Throw '*keepass:Lab/no-such-entry*'
        }

        It 'names the attribute when the attribute does not exist' {
            { Get-UagSecret 'keepass:Lab/uag-edge-01#NoSuchThing' } | Should -Throw '*NoSuchThing*'
        }

        It 'reports an unknown provider as unknown, not as the wrong vault' {
            { Get-UagSecret 'nosuchprovider:x' } | Should -Throw '*Unknown secret provider*'
        }
    }

    Context 'listing' {

        BeforeEach {
            Unlock-UagSecretVault -Path $script:VaultPath -MasterPassword $script:Master -WarningAction SilentlyContinue
        }

        It 'lists entries as ready-to-use references' {
            $entries = @(Get-UagSecretEntry)
            $entries.Reference | Should -Contain 'keepass:Lab/uag-edge-01'
        }

        It 'lists no groups among the entries' {
            @(Get-UagSecretEntry).Reference | Should -Not -Contain 'keepass:Lab/'
        }

        It 'summarises an entry without revealing the password' {
            $summary = (Get-UagSecretEntry -Reference 'keepass:Lab/uag-edge-01').Summary
            $summary | Should -Match 'PROTECTED'
            $summary | Should -Not -Match ([regex]::Escape($script:EdgePassword))
        }
    }

    Context 'attachments' {

        BeforeEach {
            Unlock-UagSecretVault -Path $script:VaultPath -MasterPassword $script:Master -WarningAction SilentlyContinue
        }

        It 'exports an attachment to the restricted directory' {
            $exported = Export-UagSecretAttachment -Reference 'keepass:Lab/uag-edge-01' -Name 'server.pfx' -Force -WarningAction SilentlyContinue
            try {
                Test-Path -LiteralPath $exported | Should -BeTrue
                Get-Content -LiteralPath $exported -Raw | Should -Match 'not a real pfx'
                $exported | Should -BeLike (Join-Path $env:UAG_ORCHESTRATOR_HOME 'secrets*')
            }
            finally { Remove-Item -LiteralPath $exported -Force -ErrorAction SilentlyContinue }
        }

        It 'warns that the exported file is in the clear' {
            $warnings = @()
            $exported = Export-UagSecretAttachment -Reference 'keepass:Lab/uag-edge-01' -Name 'server.pfx' -Force `
                -WarningVariable warnings -WarningAction SilentlyContinue
            try { ($warnings -join ' ') | Should -Match 'Delete it' }
            finally { Remove-Item -LiteralPath $exported -Force -ErrorAction SilentlyContinue }
        }

        It 'names the attachment when it does not exist' {
            { Export-UagSecretAttachment -Reference 'keepass:Lab/uag-edge-01' -Name 'absent.pfx' -Force -WarningAction SilentlyContinue } |
                Should -Throw '*absent.pfx*'
        }
    }

    Context 'locking' {

        It 'refuses to resolve once locked' {
            Unlock-UagSecretVault -Path $script:VaultPath -MasterPassword $script:Master -WarningAction SilentlyContinue
            Lock-UagSecretVault
            { Get-UagSecret 'keepass:Lab/uag-edge-01' } | Should -Throw '*No secret vault is unlocked*'
        }

        It 'is safe to call when nothing is open' {
            Lock-UagSecretVault
            { Lock-UagSecretVault } | Should -Not -Throw
        }

        It 'locks itself once the idle timeout has passed' {
            Unlock-UagSecretVault -Path $script:VaultPath -MasterPassword $script:Master `
                -TimeoutMinutes 1 -WarningAction SilentlyContinue

            # Reach in and age the session rather than waiting a minute.
            InModuleScope UagOrchestrator { $script:UagSecretSession.LastUsed = (Get-Date).AddMinutes(-5) }

            Get-UagSecretVault | Should -BeNullOrEmpty
        }

        It 'does not expire when the timeout is disabled' {
            Unlock-UagSecretVault -Path $script:VaultPath -MasterPassword $script:Master `
                -TimeoutMinutes 0 -WarningAction SilentlyContinue
            InModuleScope UagOrchestrator { $script:UagSecretSession.LastUsed = (Get-Date).AddDays(-7) }
            Get-UagSecretVault | Should -Not -BeNullOrEmpty
        }
    }

    Context 'checking references before a batch' {

        BeforeEach {
            Unlock-UagSecretVault -Path $script:VaultPath -MasterPassword $script:Master -WarningAction SilentlyContinue
        }

        It 'reports resolved and unresolved side by side' {
            $results = @(Test-UagSecretReference 'keepass:Lab/uag-edge-01', 'keepass:Lab/no-such-entry')
            ($results | Where-Object { $_.Reference -like '*uag-edge-01' }).Resolved | Should -BeTrue
            ($results | Where-Object { $_.Reference -like '*no-such-entry' }).Resolved | Should -BeFalse
        }

        It 'reports a length but not a value' {
            $result = Test-UagSecretReference 'keepass:Lab/uag-edge-01'
            $result.Length | Should -Be $script:EdgePassword.Length
            ($result | Out-String) | Should -Not -Match ([regex]::Escape($script:EdgePassword))
        }
    }

    Context 'validation with a vault open' {

        It 'passes a reference that resolves and fails one that does not' {
            Unlock-UagSecretVault -Path $script:VaultPath -MasterPassword $script:Master -WarningAction SilentlyContinue

            $path = New-TestFile -Name 'validate-open.ini' -Content @'
[General]
name=uag-validate-open

[Secrets]
rootPassword=keepass:Lab/uag-edge-01
adminPassword=keepass:Lab/no-such-entry
'@
            $checks = @((Test-UagConfiguration -Path $path -Local).Checks | Where-Object { $_.Check -like 'secret:*' })
            ($checks | Where-Object { $_.Check -eq 'secret:rootPassword' }).State | Should -Be 'Pass'
            ($checks | Where-Object { $_.Check -eq 'secret:adminPassword' }).State | Should -Be 'Fail'
        }

        It 'does not put the resolved value in the report' {
            Unlock-UagSecretVault -Path $script:VaultPath -MasterPassword $script:Master -WarningAction SilentlyContinue

            $path = New-TestFile -Name 'validate-open2.ini' -Content @'
[General]
name=uag-validate-open2

[Secrets]
rootPassword=keepass:Lab/uag-edge-01
'@
            $report = Test-UagConfiguration -Path $path -Local
            ($report.Checks | Out-String) | Should -Not -Match ([regex]::Escape($script:EdgePassword))
        }
    }

    Context 'nothing secret reaches the log' {

        It 'logs the reference and never the value' {
            Unlock-UagSecretVault -Path $script:VaultPath -MasterPassword $script:Master -WarningAction SilentlyContinue
            $null = Get-UagSecret 'keepass:Lab/uag-edge-01'
            $null = Get-UagSecret 'keepass:Lab/trailing'
            Lock-UagSecretVault

            $log = Get-Content -LiteralPath (Get-UagLogPath) -Raw -ErrorAction SilentlyContinue
            $log | Should -Not -BeNullOrEmpty
            $log | Should -Not -Match ([regex]::Escape($script:EdgePassword))
            $log | Should -Not -Match ([regex]::Escape($script:TrailingPassword.Trim()))
            $log | Should -Not -Match ([regex]::Escape($script:VaultSecret))
        }
    }
}

Describe 'KeePass provider (skipped)' -Skip:$script:KeePassAvailable {
    It 'needs keepassxc-cli' {
        Set-ItResult -Skipped -Because 'keepassxc-cli is not installed: install KeePassXC from https://keepassxc.org to run these.'
    }
}
