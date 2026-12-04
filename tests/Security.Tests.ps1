#Requires -Version 7.2
#Requires -PSEdition Core
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

<#
    Redaction and command-injection safety.

    These are the tests that matter most when something goes wrong, because a log line
    or an error message is exactly where a secret leaks, and an INI file is attacker-
    controlled input the moment someone shares a "working config".
#>

BeforeAll {
    $script:ModulePath = Join-Path (Split-Path -Parent $PSScriptRoot) 'src/UagOrchestrator/UagOrchestrator.psd1'
    Import-Module $script:ModulePath -Force
}

Describe 'Protect-UagSecretString' {

    Context 'key=value lines' {
        It 'masks the value of a secret-bearing key' {
            Protect-UagSecretString 'rootPassword=Sekret123' | Should -Be 'rootPassword=***REDACTED***'
            Protect-UagSecretString 'adminPassword=Sekret123' | Should -Be 'adminPassword=***REDACTED***'
            Protect-UagSecretString 'sharedSecret=Sekret123' | Should -Be 'sharedSecret=***REDACTED***'
            Protect-UagSecretString 'bearerToken=sha256~abc' | Should -Be 'bearerToken=***REDACTED***'
        }

        It 'masks settingsJSON, which carries certificates and backend credentials' {
            Protect-UagSecretString 'settingsJSON={"a":"b"}' | Should -Be 'settingsJSON=***REDACTED***'
        }

        It 'masks an ovftool property form too' {
            Protect-UagSecretString '--prop:rootPassword=Sekret123' | Should -Match '\*\*\*REDACTED\*\*\*'
            Protect-UagSecretString '--prop:rootPassword=Sekret123' | Should -Not -Match 'Sekret123'
        }

        It 'leaves a harmless key alone' {
            Protect-UagSecretString 'ip0=192.0.2.20' | Should -Be 'ip0=192.0.2.20'
            Protect-UagSecretString 'deploymentOption=onenic' | Should -Be 'deploymentOption=onenic'
        }

        It 'masks every secret line of a multi-line payload' {
            $text = "ip0=192.0.2.20`nrootPassword=Sekret123`nDNS=192.0.2.53`nadminPassword=Other"
            $result = Protect-UagSecretString $text
            $result | Should -Not -Match 'Sekret123'
            $result | Should -Not -Match 'Other'
            $result | Should -Match 'ip0=192\.0\.2\.20'
            $result | Should -Match 'DNS=192\.0\.2\.53'
        }
    }

    Context 'other shapes' {
        It 'masks a JSON secret property' {
            Protect-UagSecretString '{"apiServerPassword": "Sekret123"}' | Should -Not -Match 'Sekret123'
        }

        It 'masks a PEM private key block' {
            $pem = "-----BEGIN RSA PRIVATE KEY-----`nMIIEowIBAAKCAQEA`n-----END RSA PRIVATE KEY-----"
            Protect-UagSecretString $pem | Should -Not -Match 'MIIEowIBAAKCAQEA'
        }

        It 'masks credentials embedded in a URL, as ovftool targets carry them' {
            $url = 'vi://administrator@vsphere.local:Sekret123@vcenter.example.com/DC1'
            Protect-UagSecretString $url | Should -Not -Match 'Sekret123'
        }

        It 'passes null and empty through unchanged' {
            Protect-UagSecretString $null | Should -BeNullOrEmpty
            Protect-UagSecretString '' | Should -Be ''
        }
    }

    Context 'the key-name classifier' {
        It 'recognises the names UAG actually uses for secrets' {
            foreach ($name in @('rootPassword', 'adminPassword', 'sharedSecret', 'bearerToken',
                    'apiServerPassword', 'pemPrivKey', 'pfxCerts', 'clientSecret',
                    'settingsJSON', 'privacyPassword', 'communityName')) {
                InModuleScope UagOrchestrator -Parameters @{ N = $name } { param($N) Test-UagSecretKeyName -Name $N } |
                    Should -BeTrue -Because "'$name' carries a secret"
            }
        }

        It 'does not flag ordinary settings' {
            foreach ($name in @('ip0', 'netmask0', 'DNS', 'defaultGateway', 'deploymentOption', 'name', 'vmid')) {
                InModuleScope UagOrchestrator -Parameters @{ N = $name } { param($N) Test-UagSecretKeyName -Name $N } |
                    Should -BeFalse -Because "'$name' is not a secret"
            }
        }
    }
}

Describe 'ConvertTo-UagShellArgument' {

    It 'single-quotes an ordinary value' {
        InModuleScope UagOrchestrator { ConvertTo-UagShellArgument 'local-lvm' } | Should -Be "'local-lvm'"
    }

    It 'neutralises a command substitution attempt' {
        $quoted = InModuleScope UagOrchestrator { ConvertTo-UagShellArgument '$(rm -rf /)' }
        $quoted | Should -Be "'`$(rm -rf /)'"
    }

    It 'neutralises a command separator' {
        $quoted = InModuleScope UagOrchestrator { ConvertTo-UagShellArgument 'local; rm -rf /' }
        $quoted | Should -Be "'local; rm -rf /'"
    }

    It 'escapes an embedded single quote so the quoting cannot be broken out of' {
        # The classic break-out is a value containing a quote. '\'' closes, escapes and
        # reopens, which keeps everything inside one argument.
        InModuleScope UagOrchestrator { ConvertTo-UagShellArgument "it's" } | Should -Be "'it'\''s'"
    }

    It 'neutralises a quote-then-inject attempt' {
        $quoted = InModuleScope UagOrchestrator { ConvertTo-UagShellArgument "x'; rm -rf / ; echo '" }
        $quoted | Should -Be "'x'\''; rm -rf / ; echo '\'''"
    }

    It 'survives a real POSIX shell: what the shell sees back is exactly the input' {
        # The strongest available test of the quoting: hand the quoted form to a real
        # shell and check that it reproduces the original value as ONE argument, with no
        # command substitution, no word splitting and no injected command.
        # Git for Windows ships a real sh; prefer it over the WSL launcher, which would
        # test a different filesystem and a different shell than the one ssh invokes.
        $shPath = @(
            'C:\Program Files\Git\usr\bin\sh.exe'
            'C:\Program Files (x86)\Git\usr\bin\sh.exe'
            '/bin/sh'
        ) | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1

        if (-not $shPath) {
            $command = Get-Command sh -CommandType Application -ErrorAction SilentlyContinue
            if ($command) { $shPath = $command.Source }
        }
        if (-not $shPath) { Set-ItResult -Skipped -Because 'no POSIX shell is available on this machine'; return }
        $sh = [pscustomobject]@{ Source = $shPath }

        $nasty = @(
            'local-lvm'
            '/var/lib/vz/snippets/uag 901.yaml'
            '$(touch /tmp/uag-pwned)'
            '`touch /tmp/uag-pwned`'
            'a; rm -rf /'
            "it's"
            "x'; rm -rf / ; echo '"
            'a|b&c>d<e'
            '*'
            '$HOME'
            'manufacturer=RedHat,product=OpenShift'
        )

        foreach ($value in $nasty) {
            $quoted = InModuleScope UagOrchestrator -Parameters @{ V = $value } {
                param($V) ConvertTo-UagShellArgument $V
            }
            # printf %s writes the argument verbatim, so any shell interpretation shows up.
            $echoed = & $sh.Source '-c' "printf %s $quoted"
            $echoed | Should -Be $value -Because "'$value' must survive the shell unchanged"
        }

        Test-Path '/tmp/uag-pwned' | Should -BeFalse -Because 'no quoted value may execute anything'
    }

    It 'rejects a NUL byte rather than quoting it' {
        { InModuleScope UagOrchestrator { ConvertTo-UagShellArgument "a`0b" } } | Should -Throw '*NUL byte*'
    }

    It 'quotes a path containing spaces as one argument' {
        InModuleScope UagOrchestrator { ConvertTo-UagShellArgument '/var/lib/vz/snippets/uag 901.yaml' } |
            Should -Be "'/var/lib/vz/snippets/uag 901.yaml'"
    }
}

Describe 'Invoke-UagSshCommand safety' {

    BeforeAll {
        $script:DryTarget = New-UagSshTarget -HostName 'pve-test' -DryRun
    }

    It 'never executes a mutating command against a dry-run target' {
        InModuleScope UagOrchestrator {
            Mock Invoke-UagProcess { throw 'A mutating command was executed during a dry run.' }
            $target = New-UagSshTarget -HostName 'pve-test' -DryRun
            $result = Invoke-UagSshCommand -Target $target -Mutating -Argument @('qm', 'destroy', '901')
            $result.Executed | Should -BeFalse
            $result.Succeeded | Should -BeTrue
            Should -Invoke Invoke-UagProcess -Times 0
        }
    }

    It 'still performs reads against a dry-run target, because a blind dry run is useless' {
        InModuleScope UagOrchestrator {
            Mock Invoke-UagProcess { [pscustomobject]@{ ExitCode = 0; StdOut = 'pve-manager/9.2.2'; StdErr = ''; TimedOut = $false } }
            $target = New-UagSshTarget -HostName 'pve-test' -DryRun
            $result = Invoke-UagSshCommand -Target $target -Argument @('pveversion')
            $result.Executed | Should -BeTrue
            $result.StdOut | Should -Match 'pve-manager'
        }
    }

    It 'quotes each argv element, so an INI value cannot inject a command' {
        InModuleScope UagOrchestrator {
            $script:Captured = $null
            Mock Invoke-UagProcess {
                $script:Captured = $ArgumentList
                [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = ''; TimedOut = $false }
            }
            $target = New-UagSshTarget -HostName 'pve-test'
            $null = Invoke-UagSshCommand -Target $target -Argument @('qm', 'config', '901; rm -rf /')

            $remote = $script:Captured[-1]
            $remote | Should -Be "'qm' 'config' '901; rm -rf /'"
        }
    }

    It 'turns a non-zero exit code into a throw with an actionable hint' {
        InModuleScope UagOrchestrator {
            Mock Invoke-UagProcess {
                [pscustomobject]@{ ExitCode = 255; StdOut = ''; StdErr = 'Host key verification failed.'; TimedOut = $false }
            }
            $target = New-UagSshTarget -HostName 'pve-test'
            { Invoke-UagSshCommand -Target $target -Argument @('pveversion') } |
                Should -Throw '*Register-UagHostKey*'
        }
    }

    It 'returns a failing result instead of throwing when -AllowFailure is given' {
        InModuleScope UagOrchestrator {
            Mock Invoke-UagProcess { [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = ''; TimedOut = $false } }
            $target = New-UagSshTarget -HostName 'pve-test'
            $result = Invoke-UagSshCommand -Target $target -AllowFailure -Argument @('test', '-f', '/nope')
            $result.Succeeded | Should -BeFalse
            $result.ExitCode | Should -Be 1
        }
    }
}

Describe 'New-UagSshTarget defaults' {

    It 'verifies host keys by default' {
        $target = New-UagSshTarget -HostName 'pve-test'
        $target.SkipHostKeyVerification | Should -BeFalse

        $options = InModuleScope UagOrchestrator -Parameters @{ T = $target } {
            param($T) Get-UagSshCommonOption -Target $T
        }
        $options -join ' ' | Should -Match 'StrictHostKeyChecking=yes'
        $options -join ' ' | Should -Not -Match 'StrictHostKeyChecking=no'
    }

    It 'never offers a password prompt, so a missing key fails fast' {
        $options = InModuleScope UagOrchestrator {
            Get-UagSshCommonOption -Target (New-UagSshTarget -HostName 'pve-test')
        }
        $joined = $options -join ' '
        $joined | Should -Match 'BatchMode=yes'
        $joined | Should -Match 'NumberOfPasswordPrompts=0'
        $joined | Should -Match 'PreferredAuthentications=publickey'
    }

    It 'warns when host key verification is turned off' {
        $warnings = @()
        $null = New-UagSshTarget -HostName 'pve-test' -SkipHostKeyVerification -WarningVariable warnings -WarningAction SilentlyContinue
        ($warnings -join ' ') | Should -Match 'man-in-the-middle'
    }

    It 'defaults to root, because Proxmox qm needs it' {
        (New-UagSshTarget -HostName 'pve-test').UserName | Should -Be 'root'
    }
}

Describe 'Copy-UagFileToTarget safety' {

    It 'requires an absolute remote path' {
        InModuleScope UagOrchestrator {
            $target = New-UagSshTarget -HostName 'pve-test' -DryRun
            $local = Join-Path ([System.IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N') + '.txt')
            'x' | Set-Content -LiteralPath $local
            try {
                { Copy-UagFileToTarget -Target $target -LiteralPath $local -Destination 'relative/path' } |
                    Should -Throw '*absolute path*'
            }
            finally { Remove-Item -LiteralPath $local -Force -ErrorAction SilentlyContinue }
        }
    }

    It 'uploads nothing against a dry-run target' {
        InModuleScope UagOrchestrator {
            Mock Invoke-UagProcess { throw 'scp ran during a dry run.' }
            $target = New-UagSshTarget -HostName 'pve-test' -DryRun
            $local = Join-Path ([System.IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N') + '.txt')
            'x' | Set-Content -LiteralPath $local
            try {
                $result = Copy-UagFileToTarget -Target $target -LiteralPath $local -Destination '/root/x.txt'
                $result.Executed | Should -BeFalse
                Should -Invoke Invoke-UagProcess -Times 0
            }
            finally { Remove-Item -LiteralPath $local -Force -ErrorAction SilentlyContinue }
        }
    }

    It 'defaults the remote mode to 600' {
        InModuleScope UagOrchestrator {
            $target = New-UagSshTarget -HostName 'pve-test' -DryRun
            $local = Join-Path ([System.IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N') + '.txt')
            'x' | Set-Content -LiteralPath $local
            try {
                (Copy-UagFileToTarget -Target $target -LiteralPath $local -Destination '/root/x.txt').Mode |
                    Should -Be '600'
            }
            finally { Remove-Item -LiteralPath $local -Force -ErrorAction SilentlyContinue }
        }
    }
}

Describe 'logging' {

    It 'redacts a secret before it reaches the log file' {
        $logPath = Get-UagLogPath
        InModuleScope UagOrchestrator {
            Write-UagLog -Activity 'test' -Message 'rootPassword=ShouldNeverAppear123' -Level Info
        }
        $tail = Get-Content -LiteralPath $logPath -Tail 5 -ErrorAction SilentlyContinue
        ($tail -join "`n") | Should -Not -Match 'ShouldNeverAppear123'
        ($tail -join "`n") | Should -Match 'REDACTED'
    }

    It 'redacts a secret in a stage result message, which is what a report prints' {
        $result = InModuleScope UagOrchestrator {
            New-UagResult -Stage 'Test' -Status 'Succeeded' -Message 'adminPassword=NeverPrintThis456'
        }
        $result.Message | Should -Not -Match 'NeverPrintThis456'
        $result.Message | Should -Match 'REDACTED'
    }
}

Describe 'cryptography on a FIPS-enabled host' {
    <#
        These assert that this project can RUN on a host with the Windows FIPS policy
        enabled. That is a different claim from being FIPS validated, which this project
        does not make and SECURITY.md says so.

        The distinction that matters in code: a FIPS-enforcing host rejects algorithms
        that are not approved, and rejects the managed implementations of approved ones.
        SHA-256 through the OS-backed API is fine; MD5 and SHA-1 are not, whatever they
        are used for, and SHA256Managed is not either.
    #>

    BeforeAll {
        $script:SourceRoot = Split-Path -Parent $PSScriptRoot
        $script:AllSource = @(
            Get-ChildItem -LiteralPath (Join-Path $script:SourceRoot 'src') -Recurse -Include '*.ps1', '*.psm1'
            Get-ChildItem -LiteralPath (Join-Path $script:SourceRoot 'scripts') -Recurse -Include '*.ps1'
        )
    }

    It 'has source files to check' {
        $script:AllSource.Count | Should -BeGreaterThan 10
    }

    It 'uses no algorithm a FIPS host rejects' {
        # Named individually rather than by a loose pattern, so that a variable called
        # $md5sum or a comment about SHA-1 does not fail the build while an actual call
        # slips by. These are the call shapes.
        $forbidden = @(
            'MD5]::'
            'SHA1]::'
            'SHA1Managed'
            'MD5CryptoServiceProvider'
            'SHA1CryptoServiceProvider'
            'RIPEMD160'
            "-Algorithm MD5"
            "-Algorithm SHA1"
            'TripleDES'
            'RC2CryptoServiceProvider'
        )

        $hits = @()
        foreach ($file in $script:AllSource) {
            $text = Get-Content -LiteralPath $file.FullName -Raw
            foreach ($bad in $forbidden) {
                if ($text -like "*$bad*") { $hits += "$($file.Name): $bad" }
            }
        }
        $hits | Should -BeNullOrEmpty -Because 'a FIPS-enforcing host throws on these, and nothing here needs them'
    }

    It 'never uses a managed hash implementation, which a FIPS host rejects even for SHA-256' {
        # SHA256Managed is the trap: the algorithm is approved, the implementation is not.
        # [SHA256]::Create() and Get-FileHash both go to the OS provider.
        $hits = @()
        foreach ($file in $script:AllSource) {
            $text = Get-Content -LiteralPath $file.FullName -Raw
            if ($text -like '*SHA256Managed*' -or $text -like '*SHA512Managed*' -or $text -like '*AesManaged*') {
                $hits += $file.Name
            }
        }
        $hits | Should -BeNullOrEmpty
    }

    It 'hashes through the OS-backed API everywhere it hashes at all' {
        # Every hash site is either Get-FileHash or [SHA256]::Create()/HashData.
        $hashingFiles = @($script:AllSource | Where-Object {
                (Get-Content -LiteralPath $_.FullName -Raw) -match 'ComputeHash|HashData|Get-FileHash'
            })
        $hashingFiles.Count | Should -BeGreaterThan 0

        foreach ($file in $hashingFiles) {
            $text = Get-Content -LiteralPath $file.FullName -Raw
            $text | Should -Match '(Get-FileHash|\[System\.Security\.Cryptography\.SHA256\]|\[SHA256\])' `
                -Because "$($file.Name) hashes something and must do it through an approved, OS-backed path"
        }
    }

    It 'never relaxes certificate validation, which would also defeat the point on a FIPS host' {
        $hits = @()
        foreach ($file in $script:AllSource) {
            $text = Get-Content -LiteralPath $file.FullName -Raw
            foreach ($bad in @('ServerCertificateCustomValidationCallback', 'SkipCertificateCheck', 'ServerCertificateValidationCallback')) {
                if ($text -like "*$bad*") { $hits += "$($file.Name): $bad" }
            }
        }
        $hits | Should -BeNullOrEmpty -Because 'there is no switch for this and there should not be one'
    }

    It 'pins no cipher suite or protocol version, leaving both to the OS policy' {
        # On a FIPS host the OS narrows the allowed suites. Pinning here would either
        # fight that or silently widen it.
        $hits = @()
        foreach ($file in $script:AllSource) {
            $text = Get-Content -LiteralPath $file.FullName -Raw
            foreach ($bad in @('SslProtocols', 'CipherSuitesPolicy', 'SecurityProtocol')) {
                if ($text -like "*$bad*") { $hits += "$($file.Name): $bad" }
            }
        }
        $hits | Should -BeNullOrEmpty
    }
}

Describe 'the secret classifier over-matches, and that is handled by name' {
    <#
        Test-UagSecretKeyName is a regex over a name, which is right for free text and
        wrong for 24 keys that merely contain 'password', 'key' or 'secret' while holding
        a number, a boolean, a name or a path.

        It mattered because Export-UagIni omits a secret-bearing key: generating ten
        appliance files from a template silently dropped sshPasswordAccessEnabled from
        every one of them, a setting that decides whether SSH password login is enabled
        on a security appliance.
    #>

    It 'still treats <_> as a secret' -ForEach @(
        'rootPassword', 'adminPassword', 'bearerToken', 'pemPrivKey', 'privateKeyPem'
        'pfxCerts', 'pfxKeystore', 'accessKey', 'sharedSecret', 'clientSecret'
    ) {
        InModuleScope UagOrchestrator -Parameters @{ K = $_ } {
            param($K)
            Test-UagSecretKeyName -Name $K | Should -BeTrue -Because "$K holds the secret itself"
        }
    }

    It 'does not treat <_> as a secret' -ForEach @(
        'passwordPolicyMinLen', 'passwordPolicyMinClass', 'passwordPolicyDifok'
        'passwordPolicyUnlockTime', 'rootPasswordExpirationDays', 'adminPasswordPolicyMinLen'
        'sshPasswordAccessEnabled', 'sshKeyAccessEnabled', 'credentialProfileName'
        'pfxCertAlias', 'userDataPath', 'userDataPermissions'
    ) {
        InModuleScope UagOrchestrator -Parameters @{ K = $_ } {
            param($K)
            Test-UagSecretKeyName -Name $K | Should -BeFalse -Because "$K holds a number, a boolean, a name or a path"
        }
    }

    It 'keeps a security boolean through a plain export' {
        # The bug this guards: ten files generated from a template, each missing the
        # setting that decides whether SSH password login is on.
        $path = Join-Path ([System.IO.Path]::GetTempPath()) ("uag-bool-" + [guid]::NewGuid().ToString('N') + '.ini')
        $out = "$path.out"
        [System.IO.File]::WriteAllText($path, @'
[General]
name=uag-bool
sshEnabled=false
sshPasswordAccessEnabled=false
sshKeyAccessEnabled=true
passwordPolicyMinLen=15
'@, [System.Text.UTF8Encoding]::new($false))
        try {
            Export-UagIni -Configuration (Import-UagIni -Path $path) -Path $out -Force
            $text = Get-Content -LiteralPath $out -Raw
            $text | Should -Match 'sshPasswordAccessEnabled=false'
            $text | Should -Match 'sshKeyAccessEnabled=true'
            $text | Should -Match 'passwordPolicyMinLen=15'
        }
        finally {
            Remove-Item -LiteralPath $path, $out -Force -ErrorAction SilentlyContinue
        }
    }

    It 'still omits a real secret from a plain export' {
        $path = Join-Path ([System.IO.Path]::GetTempPath()) ("uag-sec-" + [guid]::NewGuid().ToString('N') + '.ini')
        $out = "$path.out"
        [System.IO.File]::WriteAllText($path, @'
[General]
name=uag-sec

[SSLCert]
pfxCerts=C:\certs\server.pfx
'@, [System.Text.UTF8Encoding]::new($false))
        try {
            Export-UagIni -Configuration (Import-UagIni -Path $path) -Path $out -Force
            (Get-Content -LiteralPath $out -Raw) | Should -Not -Match 'server\.pfx'
        }
        finally {
            Remove-Item -LiteralPath $path, $out -Force -ErrorAction SilentlyContinue
        }
    }

    It 'treats a value of exactly true or false as no secret, whatever the key is called' {
        # A second net under the name list. Numbers are deliberately not exempted this
        # way: '123456' is a plausible password.
        InModuleScope UagOrchestrator {
            Test-UagSecretValue -Name 'rootPassword' -Value 'false' | Should -BeFalse
            Test-UagSecretValue -Name 'rootPassword' -Value '123456' | Should -BeTrue
        }
    }

    It 'names every exemption, rather than widening the pattern' {
        # The list is reviewable precisely because it is a list.
        InModuleScope UagOrchestrator {
            $script:UagNonSecretKeys.Count | Should -BeGreaterThan 10
            $script:UagNonSecretKeys | Should -Not -Contain 'rootPassword'
            $script:UagNonSecretKeys | Should -Not -Contain 'pemPrivKey'
        }
    }
}
