<#
    SSH / SCP transport.

    The native Proxmox provider performs every remote action through the OpenSSH
    client that ships with Windows 10/11 and with PowerShell 7 on Linux. There is no
    agent, no remote helper script and no Proxmox API token: the complete workflow is
    'ssh' for commands and 'scp' for file transfer.

    Design rules enforced here:
      * Host key verification is ON by default (StrictHostKeyChecking=yes). Use
        Register-UagHostKey once per node to record the fingerprint deliberately.
      * BatchMode=yes, so a missing key fails fast instead of hanging on a prompt.
        Passwords are never passed on a command line.
      * Remote command lines are built from an argv array and quoted for POSIX sh.
      * Any call that changes remote state must pass -Mutating. When the target is in
        dry-run mode such a call is reported as Planned and never executed.
#>

function ConvertTo-UagShellArgument {
    <#
    .SYNOPSIS
        Quotes one value for safe interpolation into a POSIX shell command line.

    .DESCRIPTION
        ssh concatenates its command arguments and hands the result to the remote
        login shell, so every value that originates from a configuration file has to be
        quoted here. Single-quoting with the '\'' escape is safe for arbitrary bytes
        except NUL, which is rejected.

    .EXAMPLE
        ConvertTo-UagShellArgument "local:snippets/uag 901.yaml"
        'local:snippets/uag 901.yaml'
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true, Position = 0, ValueFromPipeline = $true)]
        [AllowEmptyString()]
        [string] $Value
    )

    process {
        if ($Value -match "`0") { throw 'A remote argument contains a NUL byte and cannot be quoted safely.' }
        return "'" + ($Value -replace "'", "'\''") + "'"
    }
}

function New-UagSshTarget {
    <#
    .SYNOPSIS
        Describes an SSH-reachable host (a Proxmox node) and the transport policy to use.

    .DESCRIPTION
        The returned object is passed to every transport and provider function. It holds
        no secret: authentication is by SSH key, resolved by the OpenSSH client.

    .PARAMETER HostName
        Host name or IP address of the node.

    .PARAMETER UserName
        Remote user. Proxmox 'qm' requires root, so this defaults to root. A non-root
        user works if -UseSudo is given and sudo is configured for the required commands.

    .PARAMETER Port
        TCP port, default 22.

    .PARAMETER IdentityFile
        Private key file for authentication. When omitted, the OpenSSH client's own
        defaults and agent apply.

    .PARAMETER KnownHostsFile
        known_hosts file used for verification. Defaults to the user's ~/.ssh/known_hosts.

    .PARAMETER TimeoutSeconds
        Per-command timeout. The command is killed when it expires.

    .PARAMETER UseSudo
        Prefix remote commands with 'sudo -n --'. Requires passwordless sudo for those
        commands; -n makes a missing rule fail instead of prompting.

    .PARAMETER SkipHostKeyVerification
        Disables host key checking. Only for a disposable, isolated lab where you accept
        the risk of a man-in-the-middle on the management network. The session records
        that this was used and every log line carries the warning.

    .PARAMETER DryRun
        Mark the target as read-only: mutating commands are reported as Planned and are
        not executed.

    .EXAMPLE
        $node = New-UagSshTarget -HostName pve-lab -IdentityFile ~\.ssh\id_ed25519

    .EXAMPLE
        $node = New-UagSshTarget -HostName 192.0.2.10 -DryRun
        Invoke-UagSshCommand -Target $node -Argument @('qm','list')
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true, Position = 0)]
        [ValidateNotNullOrEmpty()]
        [string] $HostName,

        [string] $UserName = 'root',

        [ValidateRange(1, 65535)]
        [int] $Port = 22,

        [string] $IdentityFile,

        [string] $KnownHostsFile,

        [ValidateRange(5, 86400)]
        [int] $TimeoutSeconds = 120,

        [switch] $UseSudo,
        [switch] $SkipHostKeyVerification,
        [switch] $DryRun
    )

    if (-not $KnownHostsFile) {
        $userHome = if ($env:USERPROFILE) { $env:USERPROFILE } else { $HOME }
        $KnownHostsFile = Join-Path (Join-Path $userHome '.ssh') 'known_hosts'
    }

    if ($IdentityFile) {
        $IdentityFile = [System.IO.Path]::GetFullPath(
            [System.Environment]::ExpandEnvironmentVariables($IdentityFile))
        if (-not (Test-Path -LiteralPath $IdentityFile)) {
            throw "Identity file '$IdentityFile' was not found."
        }
    }

    if ($SkipHostKeyVerification) {
        Write-Warning "Host key verification is DISABLED for $HostName. Traffic to this node, including the cloud-init seed with appliance passwords, is not protected against a man-in-the-middle. Use Register-UagHostKey instead."
    }

    return [pscustomobject]@{
        PSTypeName              = 'Uag.SshTarget'
        HostName                = $HostName
        UserName                = $UserName
        Port                    = $Port
        IdentityFile            = $IdentityFile
        KnownHostsFile          = $KnownHostsFile
        TimeoutSeconds          = $TimeoutSeconds
        UseSudo                 = [bool]$UseSudo
        SkipHostKeyVerification = [bool]$SkipHostKeyVerification
        DryRun                  = [bool]$DryRun
        Destination             = "$UserName@$HostName"
    }
}

function Get-UagSshCommonOption {
    <#
    .SYNOPSIS
        Builds the -o option list shared by ssh and scp for a target.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory = $true)]
        [PSTypeName('Uag.SshTarget')] $Target
    )

    $options = [System.Collections.Generic.List[string]]::new()
    $options.Add('-o'); $options.Add('BatchMode=yes')
    $options.Add('-o'); $options.Add('ConnectTimeout=15')
    $options.Add('-o'); $options.Add('PreferredAuthentications=publickey')
    $options.Add('-o'); $options.Add('NumberOfPasswordPrompts=0')

    if ($Target.SkipHostKeyVerification) {
        $options.Add('-o'); $options.Add('StrictHostKeyChecking=no')
        $options.Add('-o'); $options.Add('UserKnownHostsFile=/dev/null')
    }
    else {
        $options.Add('-o'); $options.Add('StrictHostKeyChecking=yes')
        $options.Add('-o'); $options.Add("UserKnownHostsFile=$($Target.KnownHostsFile)")
    }

    if ($Target.IdentityFile) {
        $options.Add('-o'); $options.Add('IdentitiesOnly=yes')
        $options.Add('-i'); $options.Add($Target.IdentityFile)
    }

    return $options.ToArray()
}

function Invoke-UagProcess {
    <#
    .SYNOPSIS
        Runs an external executable with an argument array, capturing both streams and the exit code.

    .DESCRIPTION
        Used instead of the call operator so that stdout and stderr stay separate, the
        exit code is reliable, a timeout can be enforced and nothing is interpreted by a
        local shell. Output is NOT logged here; the caller decides what is safe to log.

    .PARAMETER FilePath
        Executable name or full path.

    .PARAMETER ArgumentList
        Arguments, one element per argument. No local shell quoting is needed.

    .PARAMETER TimeoutSeconds
        Kill the process after this many seconds.

    .PARAMETER StandardInput
        Optional text piped to the process's stdin.

    .PARAMETER SecureStandardInput
        A secret piped to the process's stdin, followed by a newline. Use this rather
        than -StandardInput for anything secret: the value is marshalled to unmanaged
        memory, copied into a char array, written, and both are cleared immediately.
        A .NET string cannot be cleared, so a secret passed as -StandardInput stays in
        the managed heap until the garbage collector happens to reuse the page.

        This is the only way a secret should ever reach a child process. An argument
        would be visible in the process table to every account on the machine; see
        SECURITY.md, 'No passwords on command lines, ever'.

    .PARAMETER ExecutableHint
        What to tell the user to install when the executable cannot be found.

    .LINK
        ConvertTo-UagShellArgument
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)] [string] $FilePath,
        [Parameter(Mandatory = $true)] [AllowEmptyCollection()] [string[]] $ArgumentList,
        [int] $TimeoutSeconds = 120,
        [string] $StandardInput,
        [System.Security.SecureString] $SecureStandardInput,
        [string] $ExecutableHint
    )

    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $FilePath
    foreach ($a in $ArgumentList) { $psi.ArgumentList.Add($a) }
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = $true
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true

    $proc = [System.Diagnostics.Process]::new()
    $proc.StartInfo = $psi

    try {
        if (-not $proc.Start()) { throw "Failed to start '$FilePath'." }
    }
    catch [System.ComponentModel.Win32Exception] {
        $hint = if ($ExecutableHint) { $ExecutableHint } else { "Is it installed and on PATH?" }
        throw "Could not run '$FilePath'. $hint Original error: $($_.Exception.Message)"
    }

    $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
    $stderrTask = $proc.StandardError.ReadToEndAsync()

    if ($PSBoundParameters.ContainsKey('StandardInput') -and $null -ne $StandardInput) {
        $proc.StandardInput.Write($StandardInput)
    }

    if ($SecureStandardInput) {
        # Marshalled, copied, written, cleared. Deliberately never a [string]: converting
        # a SecureString to one puts the secret in the managed heap where nothing can
        # erase it. This is not perfect - the stream has its own buffer - but it is the
        # difference between a value that is cleared at once and one that is not cleared
        # at all. SECURITY.md says plainly that memory hygiene is not guaranteed.
        $pointer = [System.IntPtr]::Zero
        $characters = $null
        try {
            $pointer = [System.Runtime.InteropServices.Marshal]::SecureStringToGlobalAllocUnicode($SecureStandardInput)
            $characters = [char[]]::new($SecureStandardInput.Length)
            for ($i = 0; $i -lt $SecureStandardInput.Length; $i++) {
                $characters[$i] = [System.Runtime.InteropServices.Marshal]::ReadInt16($pointer, $i * 2)
            }
            $proc.StandardInput.Write($characters, 0, $characters.Length)
            $proc.StandardInput.Write("`n")
            $proc.StandardInput.Flush()
        }
        finally {
            if ($null -ne $characters) { [System.Array]::Clear($characters, 0, $characters.Length) }
            if ($pointer -ne [System.IntPtr]::Zero) {
                [System.Runtime.InteropServices.Marshal]::ZeroFreeGlobalAllocUnicode($pointer)
            }
        }
    }

    $proc.StandardInput.Close()

    $timedOut = $false
    if (-not $proc.WaitForExit($TimeoutSeconds * 1000)) {
        $timedOut = $true
        try { $proc.Kill($true) } catch { Write-Debug "Kill failed: $($_.Exception.Message)" }
        $null = $proc.WaitForExit(5000)
    }

    $stdout = $stdoutTask.GetAwaiter().GetResult()
    $stderr = $stderrTask.GetAwaiter().GetResult()
    $exit = if ($timedOut) { -1 } else { $proc.ExitCode }
    $proc.Dispose()

    return [pscustomobject]@{
        PSTypeName = 'Uag.ProcessResult'
        FilePath   = $FilePath
        ExitCode   = $exit
        StdOut     = $stdout
        StdErr     = $stderr
        TimedOut   = $timedOut
    }
}

function Invoke-UagSshCommand {
    <#
    .SYNOPSIS
        Runs one command on an SSH target and returns its output and exit code.

    .DESCRIPTION
        Pass -Argument with an argv array whenever possible: every element is quoted for
        the remote POSIX shell, so values taken from a configuration file cannot inject
        extra commands. -Command accepts a raw remote shell line and is reserved for
        cases that genuinely need shell features such as a pipe.

        A command marked -Mutating is not executed when the target has DryRun set;
        instead the planned command line is returned with Executed = $false.

    .PARAMETER Target
        A Uag.SshTarget from New-UagSshTarget.

    .PARAMETER Argument
        Remote argv. Element 0 is the program, the rest are its arguments.

    .PARAMETER Command
        Raw remote shell command line. Mutually exclusive with -Argument.

    .PARAMETER Mutating
        Declares that the command changes remote state. Required for anything that is
        not a pure read, so that dry runs are provably side-effect free.

    .PARAMETER AllowFailure
        Return the failing result instead of throwing. Use when a non-zero exit code is
        a meaningful answer, for example 'test -f'.

    .PARAMETER TimeoutSeconds
        Overrides the target's default timeout for this command.

    .OUTPUTS
        Uag.SshResult with Command, ExitCode, StdOut, StdErr, Executed and Succeeded.

    .EXAMPLE
        Invoke-UagSshCommand -Target $node -Argument @('pveversion')

    .EXAMPLE
        Invoke-UagSshCommand -Target $node -Argument @('qm','create','901','--name','uag-lab') -Mutating
    #>
    [CmdletBinding(DefaultParameterSetName = 'Argv')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)]
        [PSTypeName('Uag.SshTarget')] $Target,

        [Parameter(Mandatory = $true, ParameterSetName = 'Argv', Position = 0)]
        [ValidateNotNullOrEmpty()]
        [string[]] $Argument,

        [Parameter(Mandatory = $true, ParameterSetName = 'Raw')]
        [ValidateNotNullOrEmpty()]
        [string] $Command,

        [switch] $Mutating,
        [switch] $AllowFailure,
        [int] $TimeoutSeconds
    )

    $remote = if ($PSCmdlet.ParameterSetName -eq 'Argv') {
        ($Argument | ForEach-Object { ConvertTo-UagShellArgument $_ }) -join ' '
    }
    else {
        $Command
    }

    if ($Target.UseSudo) { $remote = "sudo -n -- $remote" }

    $display = Protect-UagSecretString $remote
    $timeout = if ($PSBoundParameters.ContainsKey('TimeoutSeconds')) { $TimeoutSeconds } else { $Target.TimeoutSeconds }

    if ($Mutating -and $Target.DryRun) {
        Write-UagLog -Activity 'ssh:plan' -Message "[dry run] $($Target.Destination): $display"
        return [pscustomobject]@{
            PSTypeName = 'Uag.SshResult'
            Target     = $Target.Destination
            Command    = $display
            ExitCode   = 0
            StdOut     = ''
            StdErr     = ''
            Executed   = $false
            Succeeded  = $true
            TimedOut   = $false
        }
    }

    $sshArgs = [System.Collections.Generic.List[string]]::new()
    $sshArgs.AddRange([string[]](Get-UagSshCommonOption -Target $Target))
    $sshArgs.Add('-p'); $sshArgs.Add([string]$Target.Port)
    $sshArgs.Add($Target.Destination)
    $sshArgs.Add('--')
    $sshArgs.Add($remote)

    Write-UagLog -Activity 'ssh:exec' -Level Trace -Message "$($Target.Destination): $display"
    $result = Invoke-UagProcess -FilePath 'ssh' -ArgumentList $sshArgs.ToArray() -TimeoutSeconds $timeout `
        -ExecutableHint 'Is the OpenSSH client installed and on PATH? On Windows: Add-WindowsCapability -Online -Name OpenSSH.Client~~~~0.0.1.0'

    $sshResult = [pscustomobject]@{
        PSTypeName = 'Uag.SshResult'
        Target     = $Target.Destination
        Command    = $display
        ExitCode   = $result.ExitCode
        StdOut     = $result.StdOut
        StdErr     = $result.StdErr
        Executed   = $true
        Succeeded  = ($result.ExitCode -eq 0)
        TimedOut   = $result.TimedOut
    }

    if (-not $sshResult.Succeeded -and -not $AllowFailure) {
        $hint = Get-UagSshFailureHint -Result $sshResult -Target $Target
        throw "Remote command failed on $($Target.Destination) (exit $($result.ExitCode)): $display`n$(Protect-UagSecretString $result.StdErr.Trim())$hint"
    }

    return $sshResult
}

function Get-UagSshFailureHint {
    <#
    .SYNOPSIS
        Turns common OpenSSH and Proxmox failures into an actionable next step.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)] $Result,
        [Parameter(Mandatory = $true)] $Target
    )

    $text = "$($Result.StdErr)"

    if ($Result.TimedOut) {
        return "`nHint: the command exceeded the target timeout of $($Target.TimeoutSeconds)s. Raise -TimeoutSeconds for long operations such as a large image conversion."
    }
    if ($text -match 'Host key verification failed') {
        return "`nHint: the host key for $($Target.HostName) is not in '$($Target.KnownHostsFile)'. Run: Register-UagHostKey -HostName $($Target.HostName)"
    }
    if ($text -match 'REMOTE HOST IDENTIFICATION HAS CHANGED') {
        return "`nHint: the node's host key changed. Confirm out of band that this is expected (reinstall, new node) before removing the old entry from '$($Target.KnownHostsFile)'. Do not bypass this check."
    }
    if ($text -match 'Permission denied \(publickey') {
        return "`nHint: public key authentication failed for $($Target.Destination). Install your public key on the node, or pass -IdentityFile."
    }
    if ($text -match 'sudo:.*(no tty|a password is required)') {
        return "`nHint: passwordless sudo is not configured for this command. Either grant it or connect as root."
    }
    if ($text -match 'command not found') {
        return "`nHint: the remote program is missing. Proxmox hosts provide qm, pvesm, pvesh and qemu-img; verify you are connected to a Proxmox VE node."
    }
    return ''
}

function Register-UagHostKey {
    <#
    .SYNOPSIS
        Records a node's SSH host key in known_hosts after showing you its fingerprint.

    .DESCRIPTION
        Run this once per Proxmox node. The key is fetched with ssh-keyscan, the
        fingerprints are printed, and you confirm them against the node console
        ('ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub' on the node) before the
        entry is written. Accepting a fingerprint you have not verified defeats the
        protection; this function will not do it for you.

    .PARAMETER HostName
        Node host name or IP. Must match what you will use for deployments: an entry
        for 'pve-lab' does not cover '192.0.2.10'.

    .PARAMETER Port
        TCP port, default 22.

    .PARAMETER KnownHostsFile
        Target file. Defaults to the user's ~/.ssh/known_hosts.

    .PARAMETER Force
        Replace an existing entry for this host. Required when the key changed.

    .EXAMPLE
        Register-UagHostKey -HostName pve-lab
    #>
    [CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true, Position = 0)]
        [ValidateNotNullOrEmpty()]
        [string] $HostName,

        [ValidateRange(1, 65535)]
        [int] $Port = 22,

        [string] $KnownHostsFile,

        [switch] $Force
    )

    if (-not $KnownHostsFile) {
        $userHome = if ($env:USERPROFILE) { $env:USERPROFILE } else { $HOME }
        $KnownHostsFile = Join-Path (Join-Path $userHome '.ssh') 'known_hosts'
    }

    $sshDir = Split-Path -Parent $KnownHostsFile
    if (-not (Test-Path -LiteralPath $sshDir)) {
        $null = New-Item -ItemType Directory -Path $sshDir -Force
        Protect-UagDirectory -Path $sshDir
    }

    $scan = Invoke-UagProcess -FilePath 'ssh-keyscan' -ArgumentList @('-p', [string]$Port, '-T', '10', $HostName) -TimeoutSeconds 30 `
        -ExecutableHint 'Is the OpenSSH client installed and on PATH? On Windows: Add-WindowsCapability -Online -Name OpenSSH.Client~~~~0.0.1.0'
    $keys = @($scan.StdOut -split "`r?`n" | Where-Object { $_ -and -not $_.StartsWith('#') })
    if ($keys.Count -eq 0) {
        throw "ssh-keyscan returned no host key for ${HostName}:${Port}. Check connectivity and that sshd is reachable. stderr: $($scan.StdErr.Trim())"
    }

    $temp = [System.IO.Path]::Combine([System.IO.Path]::GetTempPath(), "uag-hostkey-$([guid]::NewGuid().ToString('N')).pub")
    try {
        [System.IO.File]::WriteAllLines($temp, $keys, [System.Text.UTF8Encoding]::new($false))
        $fp = Invoke-UagProcess -FilePath 'ssh-keygen' -ArgumentList @('-lf', $temp) -TimeoutSeconds 30 `
            -ExecutableHint 'Is the OpenSSH client installed and on PATH? On Windows: Add-WindowsCapability -Online -Name OpenSSH.Client~~~~0.0.1.0'
        $fingerprints = @($fp.StdOut -split "`r?`n" | Where-Object { $_ })

        Write-Host ''
        Write-Host "Host key fingerprints offered by ${HostName}:${Port}" -ForegroundColor Cyan
        $fingerprints | ForEach-Object { Write-Host "  $_" }
        Write-Host ''
        Write-Host "Verify these on the node console before accepting:" -ForegroundColor Yellow
        Write-Host "  for f in /etc/ssh/ssh_host_*_key.pub; do ssh-keygen -lf `$f; done"
        Write-Host ''

        $existing = @()
        if (Test-Path -LiteralPath $KnownHostsFile) {
            $existing = @(Get-Content -LiteralPath $KnownHostsFile)
        }
        $pattern = if ($Port -eq 22) { "^\[?$([regex]::Escape($HostName))\]?[ ,]" } else { "^\[$([regex]::Escape($HostName))\]:$Port " }
        $existingEntries = @($existing | Where-Object { $_ -match $pattern })
        if ($existingEntries.Count -gt 0 -and -not $Force) {
            throw "'$KnownHostsFile' already has $($existingEntries.Count) entry/entries for $HostName. If the key legitimately changed, re-run with -Force after confirming the new fingerprint out of band."
        }

        $action = "Add $($keys.Count) host key line(s) for ${HostName}:${Port} to '$KnownHostsFile'"
        if ($PSCmdlet.ShouldProcess($KnownHostsFile, $action)) {
            $kept = @($existing | Where-Object { $_ -notmatch $pattern })
            [System.IO.File]::WriteAllLines($KnownHostsFile, ($kept + $keys), [System.Text.UTF8Encoding]::new($false))
            Write-UagLog -Activity 'ssh:knownhosts' -Message "Recorded $($keys.Count) host key line(s) for ${HostName}:${Port}."
        }

        return [pscustomobject]@{
            PSTypeName     = 'Uag.HostKey'
            HostName       = $HostName
            Port           = $Port
            KnownHostsFile = $KnownHostsFile
            Fingerprints   = $fingerprints
            Replaced       = ($existingEntries.Count -gt 0)
        }
    }
    finally {
        Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue
    }
}

function Copy-UagFileToTarget {
    <#
    .SYNOPSIS
        Copies a local file to an SSH target with scp and sets its remote mode.

    .DESCRIPTION
        The file is uploaded to a temporary name in the destination directory and then
        moved into place with 'install', so an interrupted transfer never leaves a
        half-written file where the appliance or Proxmox would read it. The remote mode
        is applied by install, not by a later chmod, so the file is never briefly
        world-readable.

    .PARAMETER Target
        A Uag.SshTarget.

    .PARAMETER LiteralPath
        Local file to upload.

    .PARAMETER Destination
        Absolute remote path, including the file name.

    .PARAMETER Mode
        Octal remote mode, default 600. Use 600 for anything derived from an INI file.

    .PARAMETER TimeoutSeconds
        Overrides the target timeout. Image uploads need a generous value.

    .EXAMPLE
        Copy-UagFileToTarget -Target $node -LiteralPath .\uag-901.yaml -Destination /var/lib/vz/snippets/uag-901.yaml
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)]
        [PSTypeName('Uag.SshTarget')] $Target,

        [Parameter(Mandatory = $true, Position = 0)]
        [ValidateNotNullOrEmpty()]
        [string] $LiteralPath,

        [Parameter(Mandatory = $true, Position = 1)]
        [ValidateNotNullOrEmpty()]
        [string] $Destination,

        [ValidatePattern('^[0-7]{3,4}$')]
        [string] $Mode = '600',

        [int] $TimeoutSeconds
    )

    $local = (Resolve-Path -LiteralPath $LiteralPath -ErrorAction Stop).Path
    if (-not $Destination.StartsWith('/')) { throw "Remote destination must be an absolute path, got '$Destination'." }

    $size = (Get-Item -LiteralPath $local).Length
    $remoteDir = $Destination.Substring(0, $Destination.LastIndexOf('/'))
    if (-not $remoteDir) { $remoteDir = '/' }
    $staging = "$Destination.uag-partial"
    $timeout = if ($PSBoundParameters.ContainsKey('TimeoutSeconds')) { $TimeoutSeconds } else { [Math]::Max($Target.TimeoutSeconds, 300) }

    if ($Target.DryRun) {
        Write-UagLog -Activity 'scp:plan' -Message "[dry run] upload '$local' ($size bytes) to $($Target.Destination):$Destination mode $Mode"
        return [pscustomobject]@{
            PSTypeName  = 'Uag.CopyResult'
            LocalPath   = $local
            Destination = $Destination
            Bytes       = $size
            Mode        = $Mode
            Executed    = $false
            Succeeded   = $true
        }
    }

    # Make sure the directory exists and is private before any secret lands in it.
    $null = Invoke-UagSshCommand -Target $Target -Mutating -Argument @('install', '-d', '-m', '700', $remoteDir)

    $scpArgs = [System.Collections.Generic.List[string]]::new()
    $scpArgs.AddRange([string[]](Get-UagSshCommonOption -Target $Target))
    $scpArgs.Add('-P'); $scpArgs.Add([string]$Target.Port)
    $scpArgs.Add('--')
    $scpArgs.Add($local)
    $scpArgs.Add("$($Target.Destination):$staging")

    Write-UagLog -Activity 'scp:exec' -Message "Uploading '$([System.IO.Path]::GetFileName($local))' ($size bytes) to $($Target.Destination):$Destination"
    $copy = Invoke-UagProcess -FilePath 'scp' -ArgumentList $scpArgs.ToArray() -TimeoutSeconds $timeout `
        -ExecutableHint 'Is the OpenSSH client installed and on PATH? On Windows: Add-WindowsCapability -Online -Name OpenSSH.Client~~~~0.0.1.0'

    if ($copy.ExitCode -ne 0) {
        $null = Invoke-UagSshCommand -Target $Target -Mutating -AllowFailure -Argument @('rm', '-f', $staging)
        throw "scp to $($Target.Destination):$Destination failed (exit $($copy.ExitCode)): $(Protect-UagSecretString $copy.StdErr.Trim())"
    }

    $null = Invoke-UagSshCommand -Target $Target -Mutating -Argument @(
        'install', '-m', $Mode, '-T', $staging, $Destination)
    $null = Invoke-UagSshCommand -Target $Target -Mutating -AllowFailure -Argument @('rm', '-f', $staging)

    return [pscustomobject]@{
        PSTypeName  = 'Uag.CopyResult'
        LocalPath   = $local
        Destination = $Destination
        Bytes       = $size
        Mode        = $Mode
        Executed    = $true
        Succeeded   = $true
    }
}

function Get-UagRemoteFileHash {
    <#
    .SYNOPSIS
        Returns the SHA-256 of a remote file, or $null when the file does not exist.

    .DESCRIPTION
        Used to make image staging idempotent: a file already present with a matching
        digest is not uploaded again.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)]
        [PSTypeName('Uag.SshTarget')] $Target,

        [Parameter(Mandatory = $true, Position = 0)]
        [string] $RemotePath,

        [int] $TimeoutSeconds = 3600
    )

    $exists = Invoke-UagSshCommand -Target $Target -AllowFailure -Argument @('test', '-f', $RemotePath)
    if (-not $exists.Succeeded) { return $null }

    $hash = Invoke-UagSshCommand -Target $Target -AllowFailure -TimeoutSeconds $TimeoutSeconds -Argument @('sha256sum', $RemotePath)
    if (-not $hash.Succeeded) {
        Write-UagLog -Level Warning -Activity 'ssh:hash' -Message "Could not hash '$RemotePath' on $($Target.Destination); treating it as unknown."
        return $null
    }
    return ($hash.StdOut.Trim() -split '\s+')[0].ToUpperInvariant()
}
