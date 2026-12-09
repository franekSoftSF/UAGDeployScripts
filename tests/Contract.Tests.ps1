#Requires -Version 7.2
#Requires -PSEdition Core
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

<#
    Module-level contracts.

    Two of these replace PSScriptAnalyzer rules that are excluded in
    PSScriptAnalyzerSettings.psd1 because they produce only false positives here. The
    property they protect is real, so it is checked by a test that understands this
    codebase instead of by a generic rule:

      * every exported command that changes state declares SupportsShouldProcess, and
        the destructive ones declare ConfirmImpact High;
      * every source file is ASCII, so a missing BOM cannot mean anything.

    The rest pin the module surface itself: a command cannot be renamed or lose its help
    without a test noticing.
#>

BeforeAll {
    $script:ModulePath = Join-Path (Split-Path -Parent $PSScriptRoot) 'src/UagOrchestrator/UagOrchestrator.psd1'
    $script:RepoRoot = Split-Path -Parent $PSScriptRoot
    Import-Module $script:ModulePath -Force

    $script:Manifest = Import-PowerShellDataFile -LiteralPath $script:ModulePath
    $script:Commands = @(Get-Command -Module UagOrchestrator)

    # Commands that change state somewhere outside this process, and so must support
    # -WhatIf. Keep this list current: adding a command that changes state without adding
    # it here is the mistake this test exists to catch.
    $script:StateChanging = @(
        'Export-UagIni'                 # writes a file
        'New-UagUserData'               # writes a seed file when -Path is given
        'Register-UagImage'             # writes the image catalogue
        'Remove-UagImage'               # writes the image catalogue
        'Import-UagImage'               # uploads to a node
        'Register-UagHostKey'           # writes known_hosts
        'Invoke-UagDeployment'          # creates an appliance
        'Invoke-UagBatchDeployment'     # creates many
        'Import-UagApplianceCsv'        # writes files
        'Remove-UagDeployment'          # destroys an appliance
    )

    # Destructive beyond recovery, so the user must confirm by default.
    $script:Destructive = @(
        'Remove-UagDeployment'
        'Register-UagHostKey'           # a wrong host key silently weakens every later run
    )
}

Describe 'module manifest' {

    It 'exports exactly the commands it declares' {
        $declared = @($script:Manifest.FunctionsToExport)
        $actual = @($script:Commands.Name)

        foreach ($name in $declared) {
            $actual | Should -Contain $name -Because "the manifest exports '$name', so it must exist"
        }
        foreach ($name in $actual) {
            $declared | Should -Contain $name -Because "'$name' is visible but the manifest does not declare it"
        }
    }

    It 'requires PowerShell 7.2 Core, which the SSH transport and ForEach-Object -Parallel need' {
        [version]$script:Manifest.PowerShellVersion | Should -BeGreaterOrEqual ([version]'7.2')
        $script:Manifest.CompatiblePSEditions | Should -Contain 'Core'
    }

    It 'exports no cmdlets, variables or aliases' {
        @($script:Manifest.CmdletsToExport) | Should -BeNullOrEmpty
        @($script:Manifest.VariablesToExport) | Should -BeNullOrEmpty
        @($script:Manifest.AliasesToExport) | Should -BeNullOrEmpty
    }

    It 'has a version that matches the changelog' {
        $changelog = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'CHANGELOG.md') -Raw
        $changelog | Should -Match ([regex]::Escape("## [$($script:Manifest.ModuleVersion)]"))
    }
}

Describe 'command surface' {

    It 'gives every command a synopsis that is not just its own name' {
        foreach ($command in $script:Commands) {
            $help = Get-Help $command.Name
            $help.Synopsis | Should -Not -BeNullOrEmpty -Because $command.Name
            $help.Synopsis.Trim() | Should -Not -Be $command.Name -Because "'$($command.Name)' has no real synopsis"
        }
    }

    It 'gives every command at least one example' {
        foreach ($command in $script:Commands) {
            @((Get-Help $command.Name).Examples.Example).Count |
                Should -BeGreaterThan 0 -Because "'$($command.Name)' needs an example someone can paste"
        }
    }

    It 'documents every parameter of every command' {
        foreach ($command in $script:Commands) {
            $help = Get-Help $command.Name -Full
            $documented = @($help.Parameters.Parameter | ForEach-Object { $_.Name })
            $common = [System.Management.Automation.PSCmdlet]::CommonParameters +
            [System.Management.Automation.PSCmdlet]::OptionalCommonParameters

            foreach ($parameter in $command.Parameters.Keys) {
                if ($parameter -in $common) { continue }
                $documented | Should -Contain $parameter -Because "'$($command.Name)' -$parameter is undocumented"
            }
        }
    }

    It 'uses an approved verb for every command' {
        $approved = @(Get-Verb | ForEach-Object { $_.Verb })
        foreach ($command in $script:Commands) {
            $verb = ($command.Name -split '-')[0]
            $approved | Should -Contain $verb -Because "'$($command.Name)' uses an unapproved verb"
        }
    }

    It 'prefixes every command noun with Uag, so nothing collides with another module' {
        foreach ($command in $script:Commands) {
            $command.Name | Should -Match '^[A-Z][a-z]+-Uag' -Because "'$($command.Name)' is not namespaced"
        }
    }
}

Describe 'ShouldProcess contract' {

    # Replaces PSUseShouldProcessForStateChangingFunctions, which cannot tell an internal
    # factory function from one that touches a hypervisor.

    It 'declares SupportsShouldProcess on every command that changes state' {
        foreach ($name in $script:StateChanging) {
            $command = Get-Command $name -Module UagOrchestrator
            $command | Should -Not -BeNullOrEmpty -Because "'$name' is in the state-changing list but does not exist"
            $command.Parameters.Keys | Should -Contain 'WhatIf' -Because "'$name' changes state, so it must support -WhatIf"
            $command.Parameters.Keys | Should -Contain 'Confirm' -Because "'$name' changes state, so it must support -Confirm"
        }
    }

    It 'declares ConfirmImpact High on the destructive commands' {
        foreach ($name in $script:Destructive) {
            $command = Get-Command $name -Module UagOrchestrator
            $attribute = $command.ScriptBlock.Attributes |
                Where-Object { $_ -is [System.Management.Automation.CmdletBindingAttribute] } |
                Select-Object -First 1
            $attribute.ConfirmImpact | Should -Be 'High' -Because "'$name' is destructive and must confirm by default"
        }
    }

    It 'does not put -WhatIf on a command that only reads' {
        # A read-only command offering -WhatIf suggests it might change something.
        foreach ($name in @('Get-UagProvider', 'Get-UagImage', 'Get-UagDeploymentState',
                'Get-UagSetting', 'Get-UagEffectiveConfiguration', 'Get-UagLogPath',
                'Import-UagIni', 'Merge-UagConfiguration', 'Test-UagConfiguration',
                'Test-UagHealth', 'Protect-UagSecretString')) {
            (Get-Command $name -Module UagOrchestrator).Parameters.Keys |
                Should -Not -Contain 'WhatIf' -Because "'$name' only reads, so -WhatIf would be misleading"
        }
    }
}

Describe 'PowerShell 7 requirement' {

    # The project runs on PowerShell 7 only. There is exactly one exception, and it is
    # named here so it cannot quietly become two.
    BeforeAll {
        $script:FiveOneException = 'Set-HyperVKvp.ps1'
        $script:RequiresBlock = '#Requires -Version 7.2'
        $script:RequiresEdition = '#Requires -PSEdition Core'

        # Entry points: anything a user, Pester or a child process invokes directly.
        # Dot-sourced module files are governed by the manifest instead.
        $script:EntryPoints = @(
            @(Join-Path $script:RepoRoot 'Start-Uag.ps1')
            @(Get-ChildItem -LiteralPath (Join-Path $script:RepoRoot 'scripts') -Recurse -Filter '*.ps1' -File).FullName
            @(Get-ChildItem -LiteralPath (Join-Path $script:RepoRoot 'tests') -Filter '*.ps1' -File).FullName
            @(Get-ChildItem -LiteralPath (Join-Path $script:RepoRoot 'legacy') -Filter '*.ps1' -File).FullName
            @(Get-ChildItem -LiteralPath (Join-Path $script:RepoRoot 'src/UagOrchestrator/Helpers') -Filter '*.ps1' -File).FullName
        ) | Where-Object { $_ } | Where-Object { Test-Path -LiteralPath $_ }
    }

    It 'declares the manifest requirement, so Import-Module refuses on Windows PowerShell' {
        [version]$script:Manifest.PowerShellVersion | Should -BeGreaterOrEqual ([version]'7.2')
        $script:Manifest.CompatiblePSEditions | Should -Be @('Core')
    }

    It 'guards the module root as well, for anyone who dot-sources it past the manifest' {
        $text = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'src/UagOrchestrator/UagOrchestrator.psm1') -Raw
        $text | Should -Match "PSEdition -ne 'Core'"
        $text | Should -Match "7\.2"
    }

    It 'puts both #Requires lines on every entry-point script' {
        $missing = @()
        foreach ($path in $script:EntryPoints) {
            $name = Split-Path -Leaf $path
            if ($name -eq $script:FiveOneException) { continue }

            # ${name} is required: "$name: ..." would be parsed as a scope-qualified
            # variable reference, which is a syntax error.
            $text = Get-Content -LiteralPath $path -Raw
            if ($text -notmatch [regex]::Escape($script:RequiresBlock)) { $missing += "${name}: missing -Version 7.2" }
            if ($text -notmatch [regex]::Escape($script:RequiresEdition)) { $missing += "${name}: missing -PSEdition Core" }
        }
        $missing -join '; ' | Should -BeNullOrEmpty
    }

    It 'declares #Requires before any executable statement' {
        # It used to demand line 1, on the reasoning that PowerShell 'acts on it before
        # anything runs'. That reasoning is wrong: PowerShell parses the whole file
        # first, so a #Requires on line 150 still refuses to run the script. Measured,
        # not assumed - a script with '#Requires -Version 99' six lines down does not
        # execute its first statement.
        #
        # The position does matter, in the other direction. A #Requires BEFORE a script's
        # comment-based help stops Get-Help finding the help at all, so
        # 'Get-Help .\Start-Uag.ps1 -Full' prints the bare syntax. Demanding line 1
        # therefore bought nothing and cost the help.
        #
        # What is still worth asserting: it comes before code, so a reader meets the
        # constraint before the logic, and only comments or help precede it.
        $late = @()
        foreach ($path in $script:EntryPoints) {
            $name = Split-Path -Leaf $path
            if ($name -eq $script:FiveOneException) { continue }

            $parsed = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$null)
            $lines = @(Get-Content -LiteralPath $path)
            $index = [array]::FindIndex($lines, [Predicate[string]] { $args[0] -match '^#Requires -Version' })

            if ($index -lt 0) { $late += "${name}: no #Requires -Version"; continue }

            # The first real statement: param() counts, so a #Requires after it is late.
            $firstStatement = $parsed.EndBlock.Statements | Select-Object -First 1
            $firstLine = if ($parsed.ParamBlock) { $parsed.ParamBlock.Extent.StartLineNumber }
            elseif ($firstStatement) { $firstStatement.Extent.StartLineNumber }
            else { [int]::MaxValue }

            if (($index + 1) -gt $firstLine) { $late += "${name}: line $($index + 1), after code at line $firstLine" }
        }
        $late -join '; ' | Should -BeNullOrEmpty
    }

    It 'lets Get-Help find a script''s own help' {
        # The thing the old rule broke. Comment-based help is only worth writing if the
        # command that shows it can find it.
        $missing = @()
        foreach ($path in $script:EntryPoints) {
            $name = Split-Path -Leaf $path
            if ($name -eq $script:FiveOneException) { continue }

            $text = Get-Content -LiteralPath $path -Raw
            if ($text -notmatch '(?m)^\.SYNOPSIS') { continue }   # no help to find

            $help = Get-Help -Name $path -ErrorAction SilentlyContinue
            # With no comment-based help, Get-Help synthesises a synopsis that is just
            # the syntax line, which always starts with the file name.
            if (-not $help -or $help.Synopsis.TrimStart().StartsWith($name)) {
                $missing += $name
            }
        }
        $missing -join '; ' | Should -BeNullOrEmpty -Because 'a #Requires above the help block hides it from Get-Help'
    }

    It 'keeps the Hyper-V KVP helper on Windows PowerShell, which is the one exception' {
        # It must NOT carry the requirement: AddKvpItems needs the WMI instance text that
        # only Windows PowerShell produces with correct escaping. Adding #Requires here
        # would break Hyper-V deployment outright.
        $path = Join-Path $script:RepoRoot 'src/UagOrchestrator/Helpers/Set-HyperVKvp.ps1'
        $text = Get-Content -LiteralPath $path -Raw

        $text | Should -Not -Match ([regex]::Escape('#Requires -Version 7'))
        $text | Should -Match 'Windows PowerShell 5\.1'
        # And the provider must launch it with powershell.exe, not pwsh.
        $provider = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'src/UagOrchestrator/Providers/HyperV.ps1') -Raw
        $provider | Should -Match 'WindowsPowerShell\\v1\.0\\powershell\.exe'
    }

    It 'does not repeat the requirement in the dot-sourced module files' {
        # The manifest governs those. Twenty copies of a header is where real
        # requirements go unread.
        $noisy = @()
        foreach ($folder in @('Private', 'Providers', 'Public')) {
            foreach ($file in Get-ChildItem -LiteralPath (Join-Path $script:RepoRoot "src/UagOrchestrator/$folder") -Filter '*.ps1' -File) {
                if ((Get-Content -LiteralPath $file.FullName -Raw) -match [regex]::Escape($script:RequiresBlock)) {
                    $noisy += $file.Name
                }
            }
        }
        $noisy -join ', ' | Should -BeNullOrEmpty
    }

    It 'states the requirement in the documentation' {
        foreach ($document in @('README.md', 'docs/dependencies.md', 'docs/quickstart.md')) {
            $text = (Get-Content -LiteralPath (Join-Path $script:RepoRoot $document) -Raw) -replace '\s*[\r\n]+>?\s*', ' '
            [bool]($text -match 'PowerShell 7') | Should -BeTrue -Because "$document must state the requirement"
        }
    }
}

Describe 'source hygiene' {

    # Replaces PSUseBOMForUnicodeEncodedFile: if every file is ASCII there is nothing a
    # BOM could disambiguate, and this says so directly instead.

    It 'keeps every PowerShell source file pure ASCII' {
        $offenders = @()
        foreach ($file in Get-ChildItem -LiteralPath $script:RepoRoot -Recurse -Filter '*.ps1' -File |
            Where-Object { $_.FullName -notmatch '[\\/]\.git[\\/]' }) {

            $bytes = [System.IO.File]::ReadAllBytes($file.FullName)
            $nonAscii = @($bytes | Where-Object { $_ -gt 127 })
            if ($nonAscii.Count -gt 0) {
                $offenders += "$($file.Name) ($($nonAscii.Count) byte(s) above 127)"
            }
        }
        $offenders | Should -BeNullOrEmpty -Because 'a non-ASCII byte without a BOM is read differently by Windows PowerShell'
    }

    It 'keeps every PowerShell source file free of a byte order mark' {
        $offenders = @()
        foreach ($file in Get-ChildItem -LiteralPath $script:RepoRoot -Recurse -Filter '*.ps1' -File |
            Where-Object { $_.FullName -notmatch '[\\/]\.git[\\/]' }) {

            $bytes = [System.IO.File]::ReadAllBytes($file.FullName)
            if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
                $offenders += $file.Name
            }
        }
        $offenders | Should -BeNullOrEmpty
    }

    It 'never hard-codes a credential in the source' {
        $pattern = '(?i)(password|secret|token|passphrase)\s*=\s*[''"][^''"$)\s][^''"]{5,}[''"]'
        $offenders = @()

        foreach ($file in Get-ChildItem -LiteralPath (Join-Path $script:RepoRoot 'src') -Recurse -Filter '*.ps1' -File) {
            foreach ($match in [regex]::Matches((Get-Content -LiteralPath $file.FullName -Raw), $pattern)) {
                $text = $match.Value
                # Setting names, redaction placeholders and documentation are not credentials.
                if ($text -match '(?i)(REDACTED|<|\$\(|keepass|example|\bkey\b.*name)') { continue }
                $offenders += "$($file.Name): $text"
            }
        }
        $offenders | Should -BeNullOrEmpty
    }

    It 'never disables TLS validation outside the certificate-reading probe' {
        # Test-UagManagementEndpoint suppresses validation deliberately, to READ the
        # certificate the appliance presents. Nothing is sent and nothing is trusted. Any
        # other occurrence would be a real bypass.
        $offenders = @()
        foreach ($file in Get-ChildItem -LiteralPath (Join-Path $script:RepoRoot 'src') -Recurse -Filter '*.ps1' -File) {
            $text = Get-Content -LiteralPath $file.FullName -Raw
            foreach ($pattern in @('SkipCertificateCheck', 'ServerCertificateValidationCallback', 'TrustAllCertsPolicy')) {
                if ($text -match [regex]::Escape($pattern)) { $offenders += "$($file.Name): $pattern" }
            }
        }
        $offenders | Should -BeNullOrEmpty
    }
}

Describe 'documentation contract' {

    It 'names every provider in docs/providers.md' {
        $text = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'docs/providers.md') -Raw
        foreach ($provider in Get-UagProvider) {
            $text | Should -Match ([regex]::Escape($provider.Name)) -Because "'$($provider.Name)' is registered but undocumented"
        }
    }

    It 'lists every exported command in the command reference' {
        # Collected rather than asserted one by one, so a failure names the missing
        # commands instead of printing the whole document.
        #
        # This moved out of the README in 1.0.1: the README is now about the standalone
        # Proxmox scripts, and a table of 30-odd module commands in it implied the module
        # was the thing being shipped. The guarantee is unchanged - every exported command
        # must be documented - only the file it is enforced against.
        $text = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'docs/command-reference.md') -Raw
        $missing = @($script:Commands.Name | Where-Object { $text -notmatch [regex]::Escape($_) })
        $missing -join ', ' | Should -BeNullOrEmpty
    }

    It 'states in the README that Proxmox is not supported by Omnissa' {
        # Markdown wraps and prefixes continuation lines inside a blockquote, so the
        # phrase is matched against the text with its line breaks collapsed. The
        # assertion is on a short extract, not the whole file, so a failure stays readable.
        $text = (Get-Content -LiteralPath (Join-Path $script:RepoRoot 'README.md') -Raw) -replace '\s*[\r\n]+>?\s*', ' '
        $found = [bool]($text -match 'not a platform Omnissa lists as supported')
        $found | Should -BeTrue -Because 'the README must say plainly that Omnissa does not support Proxmox for UAG'
    }

    It 'scopes the verification claim in the README instead of generalising it' {
        # Until 1.0.0 this asserted that NOTHING was verified. One path now is, which is
        # harder to state honestly than the old blanket claim: the risk is no longer
        # overstating the danger but understating it. So the README must still say, in the
        # same breath, what the verified run did not cover.
        $text = (Get-Content -LiteralPath (Join-Path $script:RepoRoot 'README.md') -Raw) -replace '\s*[\r\n]+>?\s*', ' '

        [bool]($text -match 'run end to end against Proxmox VE') |
            Should -BeTrue -Because 'the one verified path must be named, with the platform it was verified on'

        [bool]($text -match 'module reproduces the same procedure but has \*{0,2}not\*{0,2} been run') |
            Should -BeTrue -Because 'a reader must not read the standalone result as covering the module'

        [bool]($text -match '[Nn]ever run on a real host') |
            Should -BeTrue -Because 'the native Hyper-V provider is still unrun and must stay labelled'
    }

    It 'lists what the verified run did not cover' {
        $text = (Get-Content -LiteralPath (Join-Path $script:RepoRoot 'docs/proxmox-standalone.md') -Raw) -replace '\s*[\r\n]+>?\s*', ' '
        [bool]($text -match 'Not verified') |
            Should -BeTrue -Because 'a verification claim without its limits is worse than no claim'
        foreach ($gap in @('Multi-NIC', 'VLAN tagging', 'Certificates and Workspace ONE', 'IPv6')) {
            [bool]($text -match [regex]::Escape($gap)) |
                Should -BeTrue -Because "'$gap' has never run on hardware and must be named as such"
        }
    }

    It 'states in docs/providers.md that the delegated platforms were not run by this project' {
        $text = (Get-Content -LiteralPath (Join-Path $script:RepoRoot 'docs/providers.md') -Raw) -replace '\s*[\r\n]+>?\s*', ' '
        [bool]($text -match 'not (run here|verified by this project)') |
            Should -BeTrue -Because 'a reader planning a vSphere or Nutanix deployment must know nobody here has run it'
    }

    It 'states in docs/providers.md that the native Hyper-V path has never run on a real host' {
        $text = (Get-Content -LiteralPath (Join-Path $script:RepoRoot 'docs/providers.md') -Raw) -replace '\s*[\r\n]+>?\s*', ' '
        [bool]($text -match '[Nn]ever run on a real host') | Should -BeTrue
    }

    It 'ships a README, SECURITY, ROADMAP, CHANGELOG, CONTRIBUTING and licence notice' {
        foreach ($name in @('README.md', 'SECURITY.md', 'ROADMAP.md', 'CHANGELOG.md',
                'CONTRIBUTING.md', 'LICENSE-NOTICE.md')) {
            Test-Path -LiteralPath (Join-Path $script:RepoRoot $name) | Should -BeTrue -Because "$name is referenced by the others"
        }
    }

    It 'resolves every relative link in every markdown file' {
        $broken = @()
        foreach ($file in Get-ChildItem -LiteralPath $script:RepoRoot -Recurse -Filter '*.md' -File |
            Where-Object { $_.FullName -notmatch '[\\/]\.git[\\/]' }) {

            $text = Get-Content -LiteralPath $file.FullName -Raw
            foreach ($match in [regex]::Matches($text, '\]\((?!https?://|#|mailto:)([^)#]+)')) {
                $target = $match.Groups[1].Value.Trim()
                $resolved = Join-Path (Split-Path -Parent $file.FullName) $target
                if (-not (Test-Path -LiteralPath $resolved)) { $broken += "$($file.Name) -> $target" }
            }
        }
        $broken | Should -BeNullOrEmpty
    }
}
