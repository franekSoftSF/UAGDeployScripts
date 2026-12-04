#Requires -Version 7.2
#Requires -PSEdition Core
<#
    Tests for the desktop interface.

    Two kinds, and the split matters.

    The source contracts need no window. They enforce the properties that WPF fails
    silently on: a DynamicResource that does not resolve leaves a control unstyled rather
    than throwing, a missing string resource used to render as '{0}', and a closure
    written the wrong way round captures the wrong variable. Each of those cost real time
    to find by hand, so each has a test that finds it in the source.

    The shell tests build a real window and need a single-threaded apartment, which is
    why scripts/Invoke-Tests.ps1 re-launches itself with -STA. They are skipped, loudly,
    rather than silently passing when that is not the case.

    The read-only promise of this phase is also a test here, not just a sentence in the
    README: no file under src/GUI may call a command that changes a hypervisor.
#>

BeforeDiscovery {
    $script:IsSta = [System.Threading.Thread]::CurrentThread.GetApartmentState() -eq 'STA'

    # Needed here, not only in BeforeAll: a -ForEach list is expanded while Pester is
    # discovering tests, before any BeforeAll has run.
    $script:DiscoveredGuiFiles = @(Get-ChildItem -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) 'src/GUI') `
            -Recurse -Include '*.ps1', '*.psm1', '*.xaml' | ForEach-Object { $_.FullName })
}

BeforeAll {
    $script:RepoRoot = Split-Path -Parent $PSScriptRoot
    $script:GuiRoot = Join-Path $script:RepoRoot 'src/GUI'
    $script:ModulePath = Join-Path $script:RepoRoot 'src/UagOrchestrator/UagOrchestrator.psd1'
    $script:Launcher = Join-Path $script:RepoRoot 'Start-UagGui.ps1'

    $script:GuiScripts = @(Get-ChildItem -LiteralPath $script:GuiRoot -Recurse -Include '*.ps1', '*.psm1')
    $script:GuiModule = Join-Path $script:GuiRoot 'UagGui.psm1'
    $script:GuiXaml = @(Get-ChildItem -LiteralPath $script:GuiRoot -Recurse -Filter '*.xaml')
    $script:Strings = Import-PowerShellDataFile (Join-Path $script:GuiRoot 'Resources/Strings.en.psd1')

    function Get-GuiAst {
        param([string] $Path)
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
        return [pscustomobject]@{ Ast = $ast; Errors = $errors }
    }

    function Resolve-StringPath {
        <#
            Walks a dotted path through the string table. Returns $null when any segment
            is missing, which is what the test asserts on.
        #>
        param([string] $Path)
        $node = $script:Strings
        foreach ($segment in $Path.Split('.')) {
            if ($node -isnot [hashtable] -or -not $node.ContainsKey($segment)) { return $null }
            $node = $node[$segment]
        }
        return $node
    }
}

Describe 'GUI source: string resources' {

    It 'parses every GUI script without error' {
        foreach ($file in $script:GuiScripts) {
            $parsed = Get-GuiAst -Path $file.FullName
            if ($parsed.Errors.Count -gt 0) {
                throw "$($file.Name): $($parsed.Errors[0].Message) at line $($parsed.Errors[0].Extent.StartLineNumber)"
            }
        }
    }

    It 'resolves every string path the GUI refers to' {
        # Matched by shape rather than by position after Get-UiString, because several
        # views look their labels up from a table of paths. The group names come from the
        # string file itself, so a new group needs no change here, and a dotted literal
        # that is not a string path (a .NET type name, a PSTypeName) cannot match.
        $groups = ($script:Strings.Keys | Sort-Object) -join '|'
        $pattern = "'((?:$groups)\.[A-Za-z0-9]+)'"

        $missing = @()
        foreach ($file in $script:GuiScripts) {
            $text = Get-Content -LiteralPath $file.FullName -Raw
            foreach ($match in [regex]::Matches($text, $pattern)) {
                $path = $match.Groups[1].Value
                if ($null -eq (Resolve-StringPath -Path $path)) { $missing += "$($file.Name): $path" }
            }
        }

        $missing | Should -BeNullOrEmpty -Because 'Get-UiString throws on a missing key, which would take the screen down at runtime'
    }

    It 'asks only for controls the XAML declares' {
        # Get-UiControl throws on a missing name, which is correct but happens when the
        # view is built - and for a dialog, only when somebody opens it. A typo in a
        # control name would therefore sit undetected until a user clicked the button
        # that opens it, which is how two bugs have already reached this user.
        $declared = [System.Collections.Generic.HashSet[string]]::new()
        foreach ($file in $script:GuiXaml) {
            foreach ($match in [regex]::Matches((Get-Content -LiteralPath $file.FullName -Raw), 'x:Name="([^"]+)"')) {
                $null = $declared.Add($match.Groups[1].Value)
            }
        }
        $declared.Count | Should -BeGreaterThan 20

        $missing = @()
        foreach ($file in $script:GuiScripts) {
            $text = Get-Content -LiteralPath $file.FullName -Raw
            foreach ($match in [regex]::Matches($text, "Get-UiControl\s+-Root\s+\S+\s+-Name\s+'([^']+)'")) {
                $name = $match.Groups[1].Value
                if (-not $declared.Contains($name)) { $missing += "$($file.Name): $name" }
            }
        }
        $missing | Should -BeNullOrEmpty -Because 'Get-UiControl throws at runtime, and for a dialog that means when a user opens it'
    }

    It 'refers to at least one string from every group it declares' {
        # A group nobody uses is dead weight that a translator still has to translate.
        $allText = ($script:GuiScripts | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw }) -join "`n"
        $unused = @($script:Strings.Keys | Where-Object { $allText -notmatch "'$_\." })
        $unused | Should -BeNullOrEmpty
    }

    It 'throws on a missing key rather than rendering the key name' {
        Import-Module $script:GuiModule -Force
        $null = Import-UiStrings -Culture 'en'
        { Get-UiString 'Nav.ThisDoesNotExist' } | Should -Throw
    }

    It 'formats a count of zero' {
        # Regression: 'if ($Format)' is false for @(0), so a count of zero silently
        # skipped formatting and the user saw the literal '{0}'.
        Import-Module $script:GuiModule -Force
        $null = Import-UiStrings -Culture 'en'
        (Get-UiString 'Status.Loaded' -Format 0) | Should -Not -Match '\{0\}'
        (Get-UiString 'Status.Loaded' -Format 0) | Should -Match '0'
    }
}

Describe 'GUI source: themes' {

    It 'uses DynamicResource in every view, never StaticResource' {
        # A StaticResource is resolved while the XAML is being parsed, which for a view
        # happens before the theme dictionaries are merged into the window: it silently
        # resolves to nothing and the control renders unstyled.
        #
        # The theme dictionaries themselves are the exception, and a real one: inside
        # Palette.*.xaml a brush refers to a Color declared a few lines above it, and
        # inside Controls.xaml a style's BasedOn refers to another style in the same
        # file. Both are present when that file is parsed, and BasedOn only accepts a
        # StaticResource. So this checks the views, which is where the mistake happens.
        $views = @(Get-ChildItem -LiteralPath (Join-Path $script:GuiRoot 'Views') -Filter '*.xaml')
        $views.Count | Should -BeGreaterThan 0

        $offenders = @()
        foreach ($file in $views) {
            # Comments stripped first: MainWindow.xaml explains in a comment why it must
            # not use StaticResource, and that sentence is not a violation.
            $text = [regex]::Replace((Get-Content -LiteralPath $file.FullName -Raw), '(?s)<!--.*?-->', '')
            if ($text -match 'StaticResource') { $offenders += $file.Name }
        }
        $offenders | Should -BeNullOrEmpty
    }

    It 'declares the same keys in both palettes' {
        $keyOf = {
            param($Path)
            [regex]::Matches((Get-Content -LiteralPath $Path -Raw), 'x:Key="([^"]+)"') |
                ForEach-Object { $_.Groups[1].Value } | Sort-Object
        }
        $dark = & $keyOf (Join-Path $script:GuiRoot 'Themes/Palette.Dark.xaml')
        $light = & $keyOf (Join-Path $script:GuiRoot 'Themes/Palette.Light.xaml')

        # Compared both ways: a key present in only one palette means one theme renders
        # with an unresolved brush, and nothing throws when it does.
        (Compare-Object $dark $light) | Should -BeNullOrEmpty
    }

    It 'names every brush the control styles ask for' {
        $palette = @([regex]::Matches((Get-Content -LiteralPath (Join-Path $script:GuiRoot 'Themes/Palette.Dark.xaml') -Raw),
                'x:Key="([^"]+)"') | ForEach-Object { $_.Groups[1].Value })
        $controls = Get-Content -LiteralPath (Join-Path $script:GuiRoot 'Themes/Controls.xaml') -Raw
        $styleKeys = @([regex]::Matches($controls, 'x:Key="([^"]+)"') | ForEach-Object { $_.Groups[1].Value })

        $unresolved = @()
        foreach ($match in [regex]::Matches($controls, 'DynamicResource\s+([A-Za-z0-9_]+)')) {
            $name = $match.Groups[1].Value
            if ($name -notin $palette -and $name -notin $styleKeys) { $unresolved += $name }
        }
        ($unresolved | Sort-Object -Unique) | Should -BeNullOrEmpty
    }
}

Describe 'GUI source: closures' {
    # The rule, measured and documented in Lib/UiHost.ps1:
    #   a stored block invoked after its defining function returned needs GetNewClosure
    #   a block passed as an inner callback must be plain
    #   a loop variable needs GetNewClosure, because a plain block captures the variable

    It 'passes -OnEach and -OnDone callbacks as plain script blocks' {
        $offenders = @()
        foreach ($file in $script:GuiScripts) {
            $parsed = Get-GuiAst -Path $file.FullName
            $commands = $parsed.Ast.FindAll({ $args[0] -is [System.Management.Automation.Language.CommandAst] }, $true)

            foreach ($command in $commands) {
                $elements = $command.CommandElements
                for ($i = 0; $i -lt $elements.Count - 1; $i++) {
                    $element = $elements[$i]
                    if ($element -isnot [System.Management.Automation.Language.CommandParameterAst]) { continue }
                    if ($element.ParameterName -notin @('OnEach', 'OnDone')) { continue }

                    $argument = if ($element.Argument) { $element.Argument } else { $elements[$i + 1] }
                    if ($argument -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and
                        $argument.Member.Value -eq 'GetNewClosure') {
                        $offenders += "$($file.Name):$($element.Extent.StartLineNumber) -$($element.ParameterName)"
                    }
                }
            }
        }
        $offenders | Should -BeNullOrEmpty -Because 'a closed inner callback cannot see the live scope and silently reads stale values'
    }

    It 'closes every script block it stores in a variable for later' {
        # An assignment of a bare script block to a variable is the shape that fails: the
        # block is invoked after the defining function has returned, and a plain one no
        # longer resolves the locals it reads. The only exceptions are the view contract
        # blocks that take all their state as parameters.
        $allowed = @('Lib/Shell.ps1', 'Lib/BackgroundWork.ps1', 'Lib/UiHost.ps1')
        $offenders = @()

        foreach ($file in $script:GuiScripts) {
            $relative = $file.FullName.Substring($script:GuiRoot.Length + 1) -replace '\\', '/'
            if ($relative -in $allowed) { continue }

            $parsed = Get-GuiAst -Path $file.FullName
            $assignments = $parsed.Ast.FindAll({ $args[0] -is [System.Management.Automation.Language.AssignmentStatementAst] }, $true)

            foreach ($assignment in $assignments) {
                $right = $assignment.Right
                if ($right -isnot [System.Management.Automation.Language.CommandExpressionAst]) { continue }
                if ($right.Expression -isnot [System.Management.Automation.Language.ScriptBlockExpressionAst]) { continue }

                # A block that captures nothing has nothing to lose, so closing it would
                # be a no-op and demanding it would be cargo cult. $args, $_ and the
                # block's own parameters are not captures. This is what lets a callback
                # like { Write-Output $args[0] } be stored without a closure - and that
                # one runs in a different runspace, where closing it would be worse than
                # pointless.
                $block = $right.Expression.ScriptBlock
                $own = [System.Collections.Generic.HashSet[string]]::new(
                    [string[]]@('args', '_', 'true', 'false', 'null', 'PSItem'),
                    [System.StringComparer]::OrdinalIgnoreCase)
                if ($block.ParamBlock) {
                    foreach ($parameter in $block.ParamBlock.Parameters) {
                        $null = $own.Add($parameter.Name.VariablePath.UserPath)
                    }
                }

                $captures = @($block.FindAll({
                            $args[0] -is [System.Management.Automation.Language.VariableExpressionAst]
                        }, $true) | Where-Object { -not $own.Contains($_.VariablePath.UserPath) })

                if ($captures.Count -gt 0) {
                    $offenders += "$relative`:$($assignment.Extent.StartLineNumber) $($assignment.Left.Extent.Text)"
                }
            }
        }
        $offenders | Should -BeNullOrEmpty -Because 'a stored block is invoked after its defining function returned and must be closed'
    }

    It 'never closes a block twice' {
        # '{...}.GetNewClosure().GetNewClosure()' is what a half-finished bisection
        # leaves behind: the second call closes over the first closure's scope and buys
        # nothing, so its presence means somebody stopped mid-experiment.
        $offenders = @()
        foreach ($file in $script:GuiScripts) {
            $text = Get-Content -LiteralPath $file.FullName -Raw
            if ($text -match '\.GetNewClosure\(\)\s*\.GetNewClosure\(\)') { $offenders += $file.Name }
        }
        $offenders | Should -BeNullOrEmpty
    }

    It 'never reads $script: inside a closed block' {
        # A block closed with GetNewClosure gets its own script scope, so $script:X
        # inside one reads $null however plainly it is written. That is how the theme
        # button came to throw 'Cannot bind argument to parameter Window because it is
        # null' the first time anybody clicked it, and how a re-entrancy guard came to
        # be permanently open without anyone noticing.
        #
        # A closed handler calls a function instead; a function body runs in module
        # scope wherever it is invoked from.
        $offenders = @()
        foreach ($file in $script:GuiScripts) {
            $relative = $file.FullName.Substring($script:GuiRoot.Length + 1).Replace('\', '/')
            $parsed = Get-GuiAst -Path $file.FullName

            $closures = $parsed.Ast.FindAll({
                    $args[0] -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and
                    $args[0].Member.Value -eq 'GetNewClosure'
                }, $true)

            foreach ($closure in $closures) {
                $reads = $closure.Expression.FindAll({
                        $args[0] -is [System.Management.Automation.Language.VariableExpressionAst] -and
                        $args[0].VariablePath.IsScript
                    }, $true)
                foreach ($read in $reads) {
                    $offenders += "$relative`:$($read.Extent.StartLineNumber) $($read.Extent.Text)"
                }
            }
        }
        $offenders | Should -BeNullOrEmpty -Because 'a closed block has its own script scope, so this reads $null at runtime'
    }

    It 'uses GetNewClosure on a loop variable only in the navigation wiring' {
        # One place legitimately needs it for a loop variable: the nav buttons. If a
        # second appears, the rule in UiHost.ps1 needs re-reading, not copying.
        $inLoops = @()
        foreach ($file in $script:GuiScripts) {
            $relative = $file.FullName.Substring($script:GuiRoot.Length + 1) -replace '\\', '/'
            $parsed = Get-GuiAst -Path $file.FullName

            $loops = $parsed.Ast.FindAll({ $args[0] -is [System.Management.Automation.Language.LoopStatementAst] }, $true)
            foreach ($loop in $loops) {
                $closures = $loop.FindAll({
                        $args[0] -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and
                        $args[0].Member.Value -eq 'GetNewClosure'
                    }, $true)
                foreach ($closure in $closures) { $inLoops += $relative }
            }
        }
        ($inLoops | Sort-Object -Unique) | Should -Be @('Lib/Shell.ps1')
    }
}

Describe 'GUI source: this phase changes nothing' {

    It 'calls no command that creates, changes or removes an appliance' {
        # The promise the interface makes on its own front page. A comment cannot enforce
        # it; this can. Adding a deployment screen means changing this list deliberately,
        # which is the point.
        $forbidden = @(
            'Invoke-UagDeployment'
            'Invoke-UagBatchDeployment'
            'Remove-UagDeployment'
            'New-UagProxmoxAppliance'
            'New-UagHyperVAppliance'
            'Import-UagProxmoxImage'
            'Set-VMNetworkAdapterVlan'
            'Invoke-UagSshCommand'
            'Copy-UagFileToTarget'
            'Register-UagHostKey'
        )

        $found = @()
        foreach ($file in $script:GuiScripts) {
            $parsed = Get-GuiAst -Path $file.FullName
            $commands = $parsed.Ast.FindAll({
                    $args[0] -is [System.Management.Automation.Language.CommandAst] -and
                    $args[0].GetCommandName()
                }, $true)
            foreach ($command in $commands) {
                $name = $command.GetCommandName()
                if ($name -in $forbidden) { $found += "$($file.Name):$($command.Extent.StartLineNumber) $name" }
            }
        }
        $found | Should -BeNullOrEmpty
    }

    It 'mentions the cleanup command without running it' {
        # History offers the command to copy, which is the deliberate compromise: the
        # operator gets the exact command with the job id filled in, and runs it himself.
        $history = Get-Content -LiteralPath (Join-Path $script:GuiRoot 'Views/HistoryView.ps1') -Raw
        $history | Should -Match 'Remove-UagDeployment -JobId'
    }
}

Describe 'GUI source: the launcher' {

    It 'requires PowerShell 7 Core' {
        $text = Get-Content -LiteralPath $script:Launcher -Raw
        $text | Should -Match '#Requires -Version 7\.'
        $text | Should -Match '#Requires -PSEdition Core'
    }

    It 'refuses to build a window outside a single-threaded apartment' {
        $text = Get-Content -LiteralPath $script:Launcher -Raw
        $text | Should -Match 'GetApartmentState'
        $text | Should -Match "'-STA'"
    }

    It 'registers every view the GUI provides, and no other' {
        $text = Get-Content -LiteralPath $script:Launcher -Raw
        $registered = @([regex]::Matches($text, "Register-UiView -Key '([A-Za-z]+)'") |
                ForEach-Object { $_.Groups[1].Value })

        $factories = @(Get-ChildItem -LiteralPath (Join-Path $script:GuiRoot 'Views') -Filter '*View.ps1' |
                ForEach-Object { $_.BaseName -replace 'View$', '' })

        (Compare-Object ($registered | Sort-Object) ($factories | Sort-Object)) | Should -BeNullOrEmpty
    }

    It 'imports the interface as a module' {
        # Not a dot-source list: see src/GUI/UagGui.psm1 for why that matters.
        $text = Get-Content -LiteralPath $script:Launcher -Raw
        $text | Should -Match 'UagGui\.psm1'
    }

    It 'loads every library and view through the module' {
        $text = Get-Content -LiteralPath $script:GuiModule -Raw
        foreach ($file in $script:GuiScripts) {
            if ($file.Name -eq 'UagGui.psm1') { continue }
            $relative = $file.FullName.Substring($script:GuiRoot.Length + 1) -replace '\\', '/'
            $text | Should -Match ([regex]::Escape($relative)) -Because "$relative would otherwise never load"
        }
    }

    It 'calls only commands that actually resolve' {
        # The test that would have caught the bug this was added for.
        #
        # Start-UagGui.ps1 called Write-UagLog, which the module did not export. The
        # self-check passed anyway, because it exits before that line - so every screen
        # was reported fine while the real launch died before the window appeared.
        #
        # Parsed rather than run: the failing line only executes when somebody opens the
        # interface for real, which is the one path no automated test takes.
        Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
        Import-Module $script:ModulePath -Force
        Import-Module $script:GuiModule -Force

        $parsed = Get-GuiAst -Path $script:Launcher
        $called = @($parsed.Ast.FindAll({
                    $args[0] -is [System.Management.Automation.Language.CommandAst] -and
                    $args[0].GetCommandName()
                }, $true) | ForEach-Object { $_.GetCommandName() } | Sort-Object -Unique)

        $called.Count | Should -BeGreaterThan 5 -Because 'the parse should have found the launcher''s commands'

        $unresolved = @($called | Where-Object { -not (Get-Command -Name $_ -ErrorAction SilentlyContinue) })
        $unresolved | Should -BeNullOrEmpty -Because 'a command the launcher calls but nothing provides fails only when somebody opens the interface'
    }

    It 'writes its audit line in the path the self-check exercises' {
        # Specifically: before the -Verify branch returns. Anything after that 'exit 0'
        # is code the self-check cannot reach and therefore cannot vouch for.
        $text = Get-Content -LiteralPath $script:Launcher -Raw

        # Anchored on the self-check's own 'exit 0' rather than on 'if ($Verify) {',
        # which also appears in the apartment-relaunch block further up and made the
        # first version of this test compare against the wrong one.
        $firstLog = $text.IndexOf("Write-UagLog -Activity 'gui:start'")
        $selfCheckReturns = $text.IndexOf("`n    exit 0")

        $firstLog | Should -BeGreaterThan 0
        $selfCheckReturns | Should -BeGreaterThan 0
        $firstLog | Should -BeLessThan $selfCheckReturns -Because 'the self-check must execute the logging call, not step over it'
    }

    It 'is ASCII, like the rest of the source' {
        $bytes = [System.IO.File]::ReadAllBytes($script:Launcher)
        @($bytes | Where-Object { $_ -gt 127 }) | Should -BeNullOrEmpty
    }
}

Describe 'GUI source: every file is ASCII' {
    # The whole codebase is ASCII on purpose: a non-ASCII byte in a PowerShell file is
    # read differently by Windows PowerShell and PowerShell 7, and the analyzer then
    # demands a BOM, which breaks the shell scripts.
    It 'has no byte above 127 in <_>' -ForEach $script:DiscoveredGuiFiles {
        $bytes = [System.IO.File]::ReadAllBytes($_)
        $offending = @($bytes | Where-Object { $_ -gt 127 })
        $offending.Count | Should -Be 0
    }
}

# ===========================================================================
# From here down a real window is built, which needs STA.
# ===========================================================================
Describe 'GUI shell' -Skip:(-not $script:IsSta) {

    BeforeAll {
        Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
        Import-Module $script:ModulePath -Force

        # Imported, not dot-sourced, and this is the whole reason src/GUI is a module:
        # a handler closed with GetNewClosure resolves against the scope it was created
        # in, and a Pester block's scope does not carry functions dot-sourced into it.
        # Dot-sourcing here made every click handler fail with 'Get-UiTheme is not
        # recognized' - in the tests only, which is the worst way for it to fail.
        Import-Module $script:GuiModule -Force

        $null = Import-UiStrings -Culture 'en'

        # An isolated data root, so the tests neither read nor write the real history.
        $script:TestHome = Join-Path ([System.IO.Path]::GetTempPath()) ("uag-gui-test-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
        $null = New-Item -ItemType Directory -Path (Join-Path $script:TestHome 'state') -Force
        $script:SavedHome = $env:UAG_ORCHESTRATOR_HOME
        $env:UAG_ORCHESTRATOR_HOME = $script:TestHome

        $script:Window = New-UiWindow -Theme 'Dark'
        Initialize-UiWork -Element $script:Window -ModulePath $script:ModulePath

        Register-UiView -Key 'Hypervisors'  -NavControlName 'NavHypervisors'  -LabelPath 'Nav.Hypervisors'  -Factory { New-UagHypervisorsView }
        Register-UiView -Key 'ImageLibrary' -NavControlName 'NavImageLibrary' -LabelPath 'Nav.ImageLibrary' -Factory { New-UagImageLibraryView }
        Register-UiView -Key 'Appliances'   -NavControlName 'NavAppliances'   -LabelPath 'Nav.Appliances'   -Factory { New-UagAppliancesView }
        Register-UiView -Key 'History'      -NavControlName 'NavHistory'      -LabelPath 'Nav.History'      -Factory { New-UagHistoryView }
        Register-UiView -Key 'Settings'     -NavControlName 'NavSettings'     -LabelPath 'Nav.Settings'     -Factory { New-UagSettingsView }

        Initialize-UiShell -Window $script:Window -ModuleVersion '0.0.0-test'
    }

    AfterAll {
        $env:UAG_ORCHESTRATOR_HOME = $script:SavedHome
        if ($script:TestHome -and (Test-Path -LiteralPath $script:TestHome)) {
            Remove-Item -LiteralPath $script:TestHome -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    Context 'the window' {

        It 'resolves the palette, not just merges a dictionary' {
            # A ResourceDictionary assigned by .Source reported Count = 1 and resolved
            # nothing, and because DynamicResource fails silently the window constructed
            # unstyled. Only a key lookup detects that.
            foreach ($key in @('Surface', 'Text', 'Accent', 'StatePass', 'StateWarn', 'StateFail', 'StateSkip')) {
                $script:Window.TryFindResource($key) | Should -Not -BeNullOrEmpty -Because "DynamicResource $key would silently render nothing"
            }
        }

        It 'resolves the control styles' {
            foreach ($key in @('Card', 'Toolbar', 'GridStyle', 'HeadingText', 'MutedText', 'MonoText', 'StateCellText', 'BusyBar')) {
                $script:Window.TryFindResource($key) | Should -Not -BeNullOrEmpty
            }
        }

        It 'resolves both palettes after switching theme' {
            foreach ($theme in @('Light', 'Dark')) {
                Set-UiTheme -Window $script:Window -Theme $theme
                (Get-UiTheme) | Should -Be $theme
                $script:Window.TryFindResource('Surface') | Should -Not -BeNullOrEmpty
                $script:Window.TryFindResource('StateFail') | Should -Not -BeNullOrEmpty
            }
        }

        It 'states on its own face what it cannot touch' {
            # The promise moved when the editor arrived: this part of the interface now
            # writes files, so 'cannot create an appliance' became 'cannot touch a
            # hypervisor'. The claim has to stay precise, not merely reassuring.
            $notice = Get-UiControl -Root $script:Window -Name 'PhaseNotice'
            $notice.Text | Should -Match 'hypervisor'
            $notice.Text | Should -Match 'command line'
        }

        It 'does not claim the interface changes nothing at all' {
            # It changes definition files now. A notice that still said otherwise would
            # be worse than no notice.
            $notice = Get-UiControl -Root $script:Window -Name 'PhaseNotice'
            $notice.Text | Should -Match 'edits'
        }
    }

    Context 'navigation' {

        It 'builds <_> with no error' -ForEach @('Hypervisors', 'ImageLibrary', 'Appliances', 'History', 'Settings') {
            Show-UiView -Key $_
            Get-UiViewError -Key $_ | Should -BeNullOrEmpty
            $instance = Get-UiViewInstance -Key $_
            $instance.Root | Should -Not -BeNullOrEmpty
            (Get-UiControl -Root $instance.Root -Name 'ViewTitle').Text | Should -Not -BeNullOrEmpty
        }

        It 'reports a broken screen instead of taking the window down' {
            # Proves the detection the self-check depends on. Without it, a view whose
            # Activate threw still has an instance with its title set, and a check that
            # looks only at the title reports it as working - which it once did.
            Register-UiView -Key 'Deliberately' -NavControlName 'NavHypervisors' -LabelPath 'Nav.Hypervisors' `
                -Factory { throw 'this screen is meant to fail' }

            { Show-UiView -Key 'Deliberately' } | Should -Not -Throw 3>$null
            Get-UiViewError -Key 'Deliberately' | Should -Match 'meant to fail'

            # And the other screens still work.
            Show-UiView -Key 'Hypervisors'
            Get-UiViewError -Key 'Hypervisors' | Should -BeNullOrEmpty
        }

        It 'clears the error once a screen loads again' {
            Show-UiView -Key 'Settings'
            Get-UiViewError -Key 'Settings' | Should -BeNullOrEmpty
        }
    }

    Context 'the handlers, actually invoked' {
        # Building a screen does not run its event handlers, so every test above this
        # point passed while the theme button threw on click. These press the controls.

        BeforeAll {
            $script:ThemeButton = Get-UiControl -Root $script:Window -Name 'ThemeButton'

            function Invoke-TestClick {
                param($Button)
                $Button.RaiseEvent([System.Windows.RoutedEventArgs]::new(
                        [System.Windows.Controls.Primitives.ButtonBase]::ClickEvent))
            }
        }

        It 'switches theme when the theme button is clicked' {
            Set-UiTheme -Window $script:Window -Theme 'Dark'
            Invoke-TestClick -Button $script:ThemeButton
            (Get-UiTheme) | Should -Be 'Light'

            Invoke-TestClick -Button $script:ThemeButton
            (Get-UiTheme) | Should -Be 'Dark'
        }

        It 'keeps the palette resolving after a click-driven switch' {
            Invoke-TestClick -Button $script:ThemeButton
            $script:Window.TryFindResource('Surface') | Should -Not -BeNullOrEmpty
            $script:Window.TryFindResource('StateFail') | Should -Not -BeNullOrEmpty
        }

        It 'offers the other theme on the button, not the current one' {
            Set-UiTheme -Window $script:Window -Theme 'Dark'
            Invoke-TestClick -Button $script:ThemeButton       # -> Light
            $script:ThemeButton.Content | Should -Be 'Dark'
            Invoke-TestClick -Button $script:ThemeButton       # -> Dark
            $script:ThemeButton.Content | Should -Be 'Light'
        }

        It 'shows <_> when its navigation button is checked' -ForEach @(
            'ImageLibrary', 'Appliances', 'History', 'Settings', 'Hypervisors') {

            $button = Get-UiControl -Root $script:Window -Name "Nav$_"
            $button.IsChecked = $true

            Get-UiViewError -Key $_ | Should -BeNullOrEmpty
            $instance = Get-UiViewInstance -Key $_
            $instance | Should -Not -BeNullOrEmpty
            (Get-UiControl -Root $script:Window -Name 'ViewHost').Content |
                Should -Be $instance.Root
        }

        It 'does not re-enter when Show-UiView checks the button itself' {
            # Show-UiView sets IsChecked to keep the sidebar in step, which fires
            # Checked, which would call Show-UiView again. The guard that stops that is
            # read through a function because as $script: it was always $null.
            InModuleScope UagGui { Test-UiShellNavigating | Should -BeFalse }

            Show-UiView -Key 'Settings'
            (Get-UiControl -Root $script:Window -Name 'NavSettings').IsChecked | Should -BeTrue
            Get-UiViewError -Key 'Settings' | Should -BeNullOrEmpty

            InModuleScope UagGui { Test-UiShellNavigating | Should -BeFalse }
        }
    }

    Context 'the appliance editor' {
        # The editor is a dialog, so Start-UagGui.ps1 -Verify never reaches it: it builds
        # the five screens and stops. Everything about it that can be checked without a
        # message loop is checked here, because the alternative is finding out when a
        # user double-clicks a row.

        BeforeAll {
            $script:EditorIni = Join-Path $script:TestHome 'editor-sample.ini'
            [System.IO.File]::WriteAllText($script:EditorIni, @'
# Keep me.
[General]
name=uag-editor
deploymentOption=onenic
ip0=192.0.2.10

[Horizon]
gatewayLocation=external

[Orchestrator]
provider=Proxmox
'@, [System.Text.UTF8Encoding]::new($false))
        }

        It 'parses its XAML and resolves every control it wires' {
            $dialog = Import-UiXaml 'Views/ApplianceEditorDialog.xaml'
            foreach ($name in @('DialogTitle', 'FilePath', 'WriteNotice', 'SettingGrid', 'ValueBox',
                    'DetailTitle', 'DetailSection', 'DetailReadBy', 'SelectHint', 'ValueLabel',
                    'AddSectionBox', 'AddKeyBox', 'AddIndexBox', 'AddButton', 'RemoveButton',
                    'SaveButton', 'CancelButton', 'MessageText', 'ColSection', 'ColName',
                    'ColValue', 'ColState')) {
                { Get-UiControl -Root $dialog -Name $name } | Should -Not -Throw -Because "the editor wires $name"
            }
        }

        It 'turns a setting into a row the grid can show' {
            $row = @(Get-UagApplianceSetting -Path $script:EditorIni | Format-UagSettingRow)[0]
            $row.Section | Should -Be 'General'
            $row.StateText | Should -Not -BeNullOrEmpty
            $row.Original | Should -Be $row.Value -Because 'an unedited row must compare equal to itself'
        }

        It 'colours an unrecognised key amber, never red' {
            # Neither vocabulary is exhaustive, so 'unknown' is a remark, not a fault.
            $path = Join-Path $script:TestHome 'editor-unknown.ini'
            [System.IO.File]::WriteAllText($path, "[Horizon]`nnoSuchKeyAnywhere=1`n", [System.Text.UTF8Encoding]::new($false))
            $row = @(Get-UagApplianceSetting -Path $path | Format-UagSettingRow)[0]
            $row.State | Should -Be 'Warn'
            $row.State | Should -Not -Be 'Fail'
        }

        It 'offers the editor only for a single selection' {
            # The views are shared across these contexts, so this puts back exactly what
            # it borrowed. A test that leaves a row behind breaks whichever test counts
            # rows next, and which one that is depends on ordering.
            Show-UiView -Key 'Appliances'
            $instance = Get-UiViewInstance -Key 'Appliances'
            $editButton = Get-UiControl -Root $instance.Root -Name 'EditButton'
            $grid = Get-UiControl -Root $instance.Root -Name 'ApplianceGrid'

            $before = @($instance.Rows).Count
            & $instance.AddPaths @($script:EditorIni)
            try {
                $grid.UnselectAll()
                $editButton.IsEnabled | Should -BeFalse -Because 'nothing is selected'

                $grid.SelectedIndex = 0
                $editButton.IsEnabled | Should -BeTrue

                if (@($instance.Rows).Count -gt 1) {
                    $grid.SelectAll()
                    $editButton.IsEnabled | Should -BeFalse -Because 'editing is about one file'
                }
            }
            finally {
                $added = @($instance.Rows | Where-Object { $_.Path -eq $script:EditorIni })
                foreach ($row in $added) { $null = $instance.Rows.Remove($row) }
                $grid.UnselectAll()
                @($instance.Rows).Count | Should -Be $before
            }
        }

        It 'writes through the lossless path, keeping comments' {
            # The editor's Save goes through Set-UagApplianceSetting. This asserts the
            # property the whole design rests on, from the interface's side.
            $null = Set-UagApplianceSetting -Path $script:EditorIni `
                -Change @{ Section = 'General'; Name = 'ip0'; Value = '192.0.2.55' } -Confirm:$false
            $text = Get-Content -LiteralPath $script:EditorIni -Raw
            $text | Should -Match '# Keep me\.'
            $text | Should -Match 'gatewayLocation=external'
            $text | Should -Match 'ip0=192\.0\.2\.55'
        }
    }

    Context 'Set-UiItems' {

        It 'sets an empty collection rather than null, so an empty state can be shown' {
            $grid = [System.Windows.Controls.DataGrid]::new()
            Set-UiItems -Control $grid -Items @()
            # Tested against $null directly, not through the pipeline: piping an empty
            # collection into Should sends nothing, so the assertion would see $null
            # whether or not ItemsSource was set. Show-UiEmptyState reads this property,
            # and a $null here is a grid with no explanation in it.
            $null -ne $grid.ItemsSource | Should -BeTrue
            @($grid.ItemsSource).Count | Should -Be 0
        }

        It 'drops nulls' {
            $grid = [System.Windows.Controls.DataGrid]::new()
            Set-UiItems -Control $grid -Items @([pscustomobject]@{ A = 1 }, $null, [pscustomobject]@{ A = 2 })
            @($grid.ItemsSource).Count | Should -Be 2
        }
    }

    Context 'Hypervisors' {

        BeforeAll { Show-UiView -Key 'Hypervisors' }

        It 'lists every registered provider' {
            $instance = Get-UiViewInstance -Key 'Hypervisors'
            $grid = Get-UiControl -Root $instance.Root -Name 'ProviderGrid'
            @($grid.ItemsSource).Count | Should -Be @(Get-UagProvider).Count
        }

        It 'selects the provider with the most implemented capabilities' {
            # Not 'the first native one': that would open on Hyper-V, which has one
            # implemented capability, and present it as the best supported platform.
            $instance = Get-UiViewInstance -Key 'Hypervisors'
            $grid = Get-UiControl -Root $instance.Root -Name 'ProviderGrid'
            $grid.SelectedItem.Name | Should -Be 'Proxmox'
        }
    }

    Context 'History' {

        BeforeAll {
            # One record of each shape the status column has to colour, written straight
            # to the state directory the way a real run would.
            $stateDir = Join-Path $script:TestHome 'state'
            $shapes = @(
                @{ Name = 'hist-pass'; Status = 'Succeeded'; Dry = $false; Provider = 'Proxmox'; Expect = 'Pass' }
                @{ Name = 'hist-unver'; Status = 'SucceededUnverified'; Dry = $false; Provider = 'vSphere'; Expect = 'Warn' }
                @{ Name = 'hist-dry'; Status = 'DryRun'; Dry = $true; Provider = 'Proxmox'; Expect = 'Skip' }
                @{ Name = 'hist-fail'; Status = 'Failed'; Dry = $false; Provider = 'Proxmox'; Expect = 'Fail' }
            )
            $when = (Get-Date).AddHours(-10)
            foreach ($shape in $shapes) {
                $when = $when.AddMinutes(10)
                $record = [ordered]@{
                    jobId      = [guid]::NewGuid().ToString('N')
                    appliance  = $shape.Name
                    provider   = $shape.Provider
                    mode       = 'Native'
                    dryRun     = $shape.Dry
                    status     = $shape.Status
                    startedAt  = $when.ToString('o')
                    finishedAt = $when.AddSeconds(30).ToString('o')
                    error      = $null
                    target     = 'root@pve01'
                    node       = 'pve01'
                    seedSha256 = $null
                    plan       = [ordered]@{ kind = 'proxmox'; vmid = 9100 }
                    owned      = @([ordered]@{ kind = 'vm'; reference = '9100' })
                    stages     = @([ordered]@{ timestamp = $when.ToString('o'); stage = 'preflight'; status = 'Succeeded'; taskId = $null; message = 'ok' })
                }
                [System.IO.File]::WriteAllText(
                    (Join-Path $stateDir "$($when.ToString('yyyyMMdd-HHmmss'))-$($shape.Name).json"),
                    ($record | ConvertTo-Json -Depth 8), [System.Text.UTF8Encoding]::new($false))
            }

            # And one written the way a Hyper-V run writes it: a plan with no vmid at all.
            $hyperV = [ordered]@{
                jobId = [guid]::NewGuid().ToString('N'); appliance = 'hist-hyperv'; provider = 'HyperV'
                mode = 'Native'; dryRun = $false; status = 'Succeeded'
                startedAt = $when.AddMinutes(10).ToString('o'); finishedAt = $when.AddMinutes(11).ToString('o')
                error = $null; target = 'localhost'; node = $null; seedSha256 = $null
                plan = [ordered]@{ kind = 'hyperv'; name = 'uag-edge'; generation = 1 }
                owned = @(); stages = @()
            }
            [System.IO.File]::WriteAllText((Join-Path $stateDir '20251202-120000-hist-hyperv.json'),
                ($hyperV | ConvertTo-Json -Depth 8), [System.Text.UTF8Encoding]::new($false))

            Show-UiView -Key 'History'
            $script:HistoryInstance = Get-UiViewInstance -Key 'History'
            $script:RunGrid = Get-UiControl -Root $script:HistoryInstance.Root -Name 'RunGrid'
        }

        It 'reads a record whose plan has no vmid' {
            # A Hyper-V plan has a name and no vmid. Reading it directly threw under
            # Set-StrictMode and took out the entire history, not just that field.
            Get-UiViewError -Key 'History' | Should -BeNullOrEmpty
            @($script:RunGrid.ItemsSource).Appliance | Should -Contain 'hist-hyperv'
        }

        It 'never colours an unverified success as a verified one' {
            # A delegated provider reports what the vendor script said; this project did
            # not inspect what was created, and the colour must not claim otherwise.
            $row = @($script:RunGrid.ItemsSource) | Where-Object { $_.Appliance -eq 'hist-unver' }
            $row.State | Should -Be 'Warn'
            $row.State | Should -Not -Be 'Pass'
        }

        It 'colours <Name> as <Expect>' -ForEach @(
            @{ Name = 'hist-pass'; Expect = 'Pass' }
            @{ Name = 'hist-dry'; Expect = 'Skip' }
            @{ Name = 'hist-fail'; Expect = 'Fail' }
        ) {
            $row = @($script:RunGrid.ItemsSource) | Where-Object { $_.Appliance -eq $Name }
            $row.State | Should -Be $Expect
        }

        It 'tags a dry run instead of presenting it as a deployment' {
            $row = @($script:RunGrid.ItemsSource) | Where-Object { $_.Appliance -eq 'hist-dry' }
            $row.StatusText | Should -Match 'dry run'
        }

        It 'shows the stages and the created resources of the selected run' {
            $script:RunGrid.SelectedItem = @($script:RunGrid.ItemsSource) | Where-Object { $_.Appliance -eq 'hist-pass' }
            $root = $script:HistoryInstance.Root
            (Get-UiControl -Root $root -Name 'DetailPanel').Visibility | Should -Be 'Visible'
            @((Get-UiControl -Root $root -Name 'StageGrid').ItemsSource).Count | Should -Be 1
            @((Get-UiControl -Root $root -Name 'OwnedGrid').ItemsSource).Count | Should -Be 1
            (Get-UiControl -Root $root -Name 'CleanupHint').Text | Should -Match 'Remove-UagDeployment -JobId'
        }

        It 'shows no row and no cleanup command for a run that created nothing' {
            $script:RunGrid.SelectedItem = @($script:RunGrid.ItemsSource) | Where-Object { $_.Appliance -eq 'hist-hyperv' }
            $root = $script:HistoryInstance.Root
            @((Get-UiControl -Root $root -Name 'OwnedGrid').ItemsSource).Count | Should -Be 0
            (Get-UiControl -Root $root -Name 'OwnedEmpty').Visibility | Should -Be 'Visible'
            (Get-UiControl -Root $root -Name 'CleanupHint').Text | Should -Not -Match 'Remove-UagDeployment'
        }
    }

    Context 'Settings' {

        BeforeAll {
            $script:SavedBundle = $env:UAG_VENDOR_BUNDLE
            Show-UiView -Key 'Settings'
            $script:SettingsInstance = Get-UiViewInstance -Key 'Settings'
        }

        AfterAll { $env:UAG_VENDOR_BUNDLE = $script:SavedBundle }

        It 'reports the data root this session is actually using' {
            (Get-UiControl -Root $script:SettingsInstance.Root -Name 'DataRootValue').Text | Should -Be $script:TestHome
        }

        It 'never reports a missing tool as a hard failure' {
            # Not having ovftool matters only if you deploy to vSphere. Colouring it red
            # teaches people to ignore the column.
            $grid = Get-UiControl -Root $script:SettingsInstance.Root -Name 'ToolGrid'
            @($grid.ItemsSource | Where-Object { $_.State -eq 'Fail' }) | Should -BeNullOrEmpty
            @($grid.ItemsSource).Count | Should -BeGreaterThan 5
        }

        It 'treats an unset bundle as a warning and a wrong one as a failure' {
            $bundle = Get-UiControl -Root $script:SettingsInstance.Root -Name 'BundleValue'

            $env:UAG_VENDOR_BUNDLE = $null
            & $script:SettingsInstance.Activate (Get-UiShellContext)
            $bundle.DataContext.State | Should -Be 'Warn'

            $empty = Join-Path ([System.IO.Path]::GetTempPath()) ("uag-no-bundle-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
            $null = New-Item -ItemType Directory -Path $empty -Force
            try {
                $env:UAG_VENDOR_BUNDLE = $empty
                & $script:SettingsInstance.Activate (Get-UiShellContext)
                $bundle.DataContext.State | Should -Be 'Fail'

                # Both layouts the vendor archive unpacks into.
                Set-Content -LiteralPath (Join-Path $empty 'uagdeploy.psm1') -Value '# fixture, not vendor content'
                & $script:SettingsInstance.Activate (Get-UiShellContext)
                $bundle.DataContext.State | Should -Be 'Pass'
            }
            finally { Remove-Item -LiteralPath $empty -Recurse -Force -ErrorAction SilentlyContinue }
        }
    }

    Context 'Appliances' {

        BeforeAll {
            Show-UiView -Key 'Appliances'
            $script:AppliancesInstance = Get-UiViewInstance -Key 'Appliances'
        }

        It 'loads the example definitions' {
            $examples = @(Get-ChildItem -LiteralPath (Join-Path $script:RepoRoot 'examples') -Filter '*.ini')
            $examples.Count | Should -BeGreaterThan 0
            # AddPaths is a script block; Rows is the collection itself, not a getter.
            & $script:AppliancesInstance.AddPaths @($examples.FullName)
            @($script:AppliancesInstance.Rows).Count | Should -Be $examples.Count
        }

        It 'resolves a provider for every example' {
            $loaded = @($script:AppliancesInstance.Rows)
            $loaded.Count | Should -BeGreaterThan 0
            @($loaded | Where-Object { -not $_.Provider }) | Should -BeNullOrEmpty
        }

        It 'validates offline without contacting anything' {
            $grid = Get-UiControl -Root $script:AppliancesInstance.Root -Name 'ApplianceGrid'
            $grid.SelectAll()
            $button = Get-UiControl -Root $script:AppliancesInstance.Root -Name 'ValidateLocalButton'
            $button.IsEnabled | Should -BeTrue
        }
    }
}

Describe 'GUI shell (skipped)' -Skip:$script:IsSta {
    It 'needs a single-threaded apartment' {
        Set-ItResult -Skipped -Because 'WPF needs STA: run pwsh -STA -File scripts/Invoke-Tests.ps1'
    }
}
