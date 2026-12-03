<#
    KeePass (KDBX) through keepassxc-cli.

    Why the command line tool and not a library
    -------------------------------------------
    The obvious implementation is to link KeePassLib and read the KDBX directly. It is
    also the wrong one, for two independent reasons.

    Licensing. KeePassLib is GPL-2.0, as is ModernKeePassLib. Linking a GPL library into
    this module would make the module GPL. That is a decision for whoever owns this
    project, not a side effect of picking a convenient NuGet package, and it is not a
    decision that should be made silently in a commit that adds a feature.

    Cryptography. KDBX4 uses Argon2 for key derivation and ChaCha20 for the inner stream.
    Neither is in the .NET base class library. Writing them here would mean this project
    maintaining its own implementations of two primitives, verified by nobody, guarding
    the root password of a security appliance. The correct amount of hand-written
    cryptography in a deployment tool is none.

    So this shells out to keepassxc-cli: a binary the operator already installed, that
    the KeePassXC project maintains and audits, and that we only have to call correctly.

    How the master password gets in
    -------------------------------
    On stdin, one line, through Invoke-UagProcess -SecureStandardInput. keepassxc-cli
    reads it from stdin when stdin is not a terminal; -q silences the prompt text.

    It is never an argument. Arguments are world-readable in the process table, and
    'ps aux' on a shared management host is not a sophisticated attack.

    Telling a wrong password from a missing entry
    ---------------------------------------------
    keepassxc-cli exits 1 for both and explains the difference on stderr - in the
    operator's own language, because it is a Qt application and its messages are
    translated. Parsing that text would work on an English machine and fail on a Polish
    or German one.

    So Unlock proves the master password once, with a command that touches no entry. A
    failure after that is attributed to the entry, which is then the only thing it can
    be. Verified behaviour of keepassxc-cli 2.7.12 on Windows.

    Known limits
    ------------
    - Entries are addressed by path ('Group/Entry'), not by UUID: keepassxc-cli does not
      take a UUID. Renaming an entry breaks a reference, which is why the error says
      exactly which reference failed.
    - A value containing a newline cannot be read unambiguously, because the value
      arrives on stdout terminated by one. Such a value is refused rather than truncated.
    - Key files and YubiKey slots are supported for unlocking; the YubiKey path is
      Untested here.
#>

$script:UagKeePassXcCommand = $null

function Get-UagKeePassXcPath {
    <#
    .SYNOPSIS
        Full path to keepassxc-cli, or $null.

    .DESCRIPTION
        PATH first, then the default install locations, because the KeePassXC installer
        on Windows does not add itself to PATH and telling somebody with the application
        open that the tool is 'not installed' would be wrong.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    if ($script:UagKeePassXcCommand) { return $script:UagKeePassXcCommand }

    $command = Get-Command -Name 'keepassxc-cli' -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($command) {
        $script:UagKeePassXcCommand = $command.Source
        return $script:UagKeePassXcCommand
    }

    $candidates = if ($IsWindows) {
        @(
            (Join-Path $env:ProgramFiles 'KeePassXC\keepassxc-cli.exe')
            (Join-Path ${env:ProgramFiles(x86)} 'KeePassXC\keepassxc-cli.exe')
            (Join-Path $env:LOCALAPPDATA 'Programs\KeePassXC\keepassxc-cli.exe')
        )
    }
    else {
        @(
            '/usr/bin/keepassxc-cli'
            '/usr/local/bin/keepassxc-cli'
            '/opt/homebrew/bin/keepassxc-cli'
            '/Applications/KeePassXC.app/Contents/MacOS/keepassxc-cli'
        )
    }

    foreach ($candidate in $candidates) {
        if ($candidate -and (Test-Path -LiteralPath $candidate)) {
            $script:UagKeePassXcCommand = $candidate
            return $script:UagKeePassXcCommand
        }
    }
    return $null
}

function Invoke-UagKeePassXc {
    <#
    .SYNOPSIS
        Runs keepassxc-cli with the vault's master password on stdin.

    .DESCRIPTION
        The single place in this provider that launches the tool, so the rules about
        stdin and about never logging stdout live in one function rather than in five.

    .PARAMETER Session
        The unlocked vault session, which carries the vault path and the master password.

    .PARAMETER Command
        keepassxc-cli sub-command, for example 'show'.

    .PARAMETER Argument
        Arguments after the sub-command. Never a secret.

    .OUTPUTS
        Uag.ProcessResult. The caller decides what of it is safe to show.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)] $Session,
        [Parameter(Mandatory = $true)] [string] $Command,
        [Parameter(Mandatory = $true)] [AllowEmptyCollection()] [string[]] $Argument,
        [int] $TimeoutSeconds = 60
    )

    $executable = Get-UagKeePassXcPath
    if (-not $executable) {
        throw "keepassxc-cli was not found. Install KeePassXC (https://keepassxc.org), or put keepassxc-cli on PATH."
    }

    # -q keeps the prompt text off stderr; the password still comes from stdin.
    $arguments = @($Command, '-q')
    if ($Session.KeyFile) { $arguments += @('-k', $Session.KeyFile) }
    if ($Session.YubiKey) { $arguments += @('-y', $Session.YubiKey) }
    if (-not $Session.MasterPassword) { $arguments += '--no-password' }
    $arguments += $Argument

    $parameters = @{
        FilePath        = $executable
        ArgumentList    = $arguments
        TimeoutSeconds  = $TimeoutSeconds
        ExecutableHint  = 'Install KeePassXC from https://keepassxc.org, or put keepassxc-cli on PATH.'
    }
    if ($Session.MasterPassword) { $parameters['SecureStandardInput'] = $Session.MasterPassword }

    $result = Invoke-UagProcess @parameters

    # Only ever the command name. stdout may be a secret and stderr names the entry.
    Write-UagLog -Level Trace -Activity 'secret:keepass' -Message "keepassxc-cli $Command exited $($result.ExitCode)."
    return $result
}

Register-UagSecretProvider -Name 'keepass' -Descriptor @{

    DisplayName       = 'KeePass (KDBX) via keepassxc-cli'

    # Untested, in this project's own vocabulary: the code path is exercised by the test
    # suite against a disposable vault created for the run, and it has never been used
    # for a real deployment against a real platform. Nothing here is presented as
    # verified on the strength of passing tests.
    Status            = 'Untested'

    NeedsVaultPath    = $true
    NeedsMasterSecret = $true

    Notes             = 'Entries are addressed by path, for example ''UAG Lab/uag-edge-01''. Add #Attribute to read a named attribute instead of the password.'

    TestAvailable     = {
        $path = Get-UagKeePassXcPath
        if ($path) {
            return [pscustomobject]@{ Available = $true; Detail = $path }
        }
        return [pscustomobject]@{
            Available = $false
            Detail    = 'keepassxc-cli was not found on PATH or in the default install location. Install KeePassXC from https://keepassxc.org.'
        }
    }

    Unlock            = {
        param($Session)

        # Proves the master password with a command that reads no entry, so that every
        # later failure can be attributed to the reference rather than to the password.
        # See the note at the top of this file about localised error text.
        # -R -f: a flat, recursive listing, so the entry count reported afterwards is the
        # whole vault rather than whatever happens to sit in the root group.
        $probe = Invoke-UagKeePassXc -Session $Session -Command 'ls' `
            -Argument @('-R', '-f', $Session.VaultPath) -TimeoutSeconds 60

        if ($probe.ExitCode -ne 0) {
            if ($probe.TimedOut) {
                throw "keepassxc-cli did not answer within 60 seconds while opening '$($Session.VaultPath)'. A KDBX with a high decryption-time setting can take a while; if this persists, open it once in KeePassXC to confirm it is readable."
            }
            # The vault path is not a secret, so it may be named. The tool's own message
            # is not repeated: it says 'wrong password' in whatever language the machine
            # is set to, and at this point there is nothing else it can be.
            throw "Could not open '$($Session.VaultPath)'. The master password, key file or YubiKey slot is wrong, or the file is not a KDBX database."
        }

        # A line ending in '/' is a group; everything else is an entry.
        $entries = @($probe.StdOut -split "`r?`n" |
                ForEach-Object { $_.Trim() } |
                Where-Object { $_ -and -not $_.EndsWith('/') })

        return [pscustomobject]@{ EntryCount = $entries.Count }
    }

    ResolveSecret     = {
        param($Session, $Reference)

        $attribute = if ($Reference.Attribute) { $Reference.Attribute } else { 'Password' }

        $result = Invoke-UagKeePassXc -Session $Session -Command 'show' `
            -Argument @('-s', '-a', $attribute, $Session.VaultPath, $Reference.Identifier)

        if ($result.ExitCode -ne 0) {
            # The master password was proved at unlock, so this is about the reference.
            throw "Could not read '$($Reference.Text)' from '$($Session.VaultPath)'. Check that the entry path and the attribute '$attribute' both exist - list what is there with Get-UagSecretEntry."
        }

        # An empty attribute is almost always a typo in the attribute name rather than a
        # deliberately empty password, and silently deploying an appliance with a blank
        # root password would be a serious failure.
        $stripped = $result.StdOut -replace "`r?`n$", ''
        if ([string]::IsNullOrEmpty($stripped)) {
            throw "'$($Reference.Text)' resolved to an empty value. The attribute '$attribute' exists but holds nothing."
        }
        if ($stripped.Contains("`n")) {
            throw "'$($Reference.Text)' holds a multi-line value, which cannot be read back unambiguously from keepassxc-cli. Use a single-line value, or a file attachment."
        }

        return ConvertTo-UagSecretValue -Text $result.StdOut
    }

    ResolveAttachment = {
        param($Session, $Reference, $Name, $Destination)

        # Exported to a file rather than to stdout on purpose: an attachment is binary
        # (a PFX, usually) and reading binary back through a text-capturing pipe would
        # corrupt it. The caller passes a destination inside the restricted directory.
        $result = Invoke-UagKeePassXc -Session $Session -Command 'attachment-export' `
            -Argument @($Session.VaultPath, $Reference.Identifier, $Name, $Destination) -TimeoutSeconds 120

        if ($result.ExitCode -ne 0) {
            throw "Could not export attachment '$Name' of '$($Reference.Text)'. List the attachments of an entry with Get-UagSecretEntry -Reference '$($Reference.Text)' -Detailed."
        }
        if (-not (Test-Path -LiteralPath $Destination)) {
            throw "keepassxc-cli reported success but wrote no file for attachment '$Name' of '$($Reference.Text)'."
        }
        return $Destination
    }

    ListEntries       = {
        param($Session, $Reference)

        if ($Reference) {
            $result = Invoke-UagKeePassXc -Session $Session -Command 'show' `
                -Argument @('--show-attachments', $Session.VaultPath, $Reference.Identifier)
            if ($result.ExitCode -ne 0) {
                throw "Could not read '$($Reference.Text)' from '$($Session.VaultPath)'."
            }

            # Without -s, keepassxc-cli prints 'PROTECTED' in place of every protected
            # value, so this summary carries no secret. That is the only reason this
            # output may be shown to the user at all.
            return [pscustomobject]@{
                PSTypeName = 'Uag.SecretEntry'
                Reference  = $Reference.Text
                Summary    = $result.StdOut
            }
        }

        $result = Invoke-UagKeePassXc -Session $Session -Command 'ls' -Argument @('-R', '-f', $Session.VaultPath)
        if ($result.ExitCode -ne 0) {
            throw "Could not list '$($Session.VaultPath)'."
        }

        foreach ($line in ($result.StdOut -split "`r?`n")) {
            $trimmed = $line.Trim()
            if (-not $trimmed) { continue }
            if ($trimmed.EndsWith('/')) { continue }      # a group, not an entry
            [pscustomobject]@{
                PSTypeName = 'Uag.SecretEntry'
                Reference  = "keepass:$trimmed"
                Path       = $trimmed
            }
        }
    }

    Lock              = {
        param($Session)
        # keepassxc-cli holds nothing between calls: each one opens the file, reads and
        # exits. The only thing to forget is the master password, and the session object
        # owns that - Lock-UagSecretVault disposes it. Declared so the contract is
        # complete and so nobody later assumes locking is a no-op for every provider.
        return $null
    }
}
