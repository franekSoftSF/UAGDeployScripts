<#
    Secret references, the secret-provider contract, and the unlocked-vault session.

    The problem this solves
    -----------------------
    SECURITY.md says appliance passwords are never read from an INI file, and that is
    still true: what an INI may hold is a *reference*. A reference names where a secret
    lives; it is not itself a secret, so it can be committed, diffed and reviewed like
    any other setting. The value is fetched at deployment time from a vault the operator
    unlocks once.

    Without this, a ten-appliance batch has exactly two options, and both are bad: type
    the same password ten times, or reuse one password everywhere. The second is what
    actually happens.

    The grammar
    -----------
        <provider>:<identifier>[#<attribute>]

        keepass:UAG Lab/uag-edge-01                  the Password of that entry
        keepass:UAG Lab/uag-edge-01#AdminPassword    a named attribute of it
        secretmanagement:uag-edge-01-root            a SecretManagement secret

    The provider prefix is part of the reference rather than implied by configuration,
    so a reference means the same thing wherever it is written down, and a file that
    mixes two vaults is readable rather than ambiguous.

    What a provider must implement
    ------------------------------
        TestAvailable     Is the tool or module present? Returns a reason when not.
        Unlock            Open the vault. Takes the master secret as a SecureString.
                          Must verify it and fail loudly, not lazily at first use.
        ResolveSecret     One reference to one SecureString.
        ResolveAttachment One reference plus an attachment name to a file on disk.
        ListEntries       What is in the vault, names only, never values.
        Lock              Forget everything held for this vault.

    The rules every provider follows
    --------------------------------
    - A secret NEVER appears in an argument list. Every argument is visible in the
      process table to every account on the machine. Secrets go over stdin, through
      Invoke-UagProcess -SecureStandardInput.
    - A resolved value is returned as a SecureString and converted as late as possible.
    - A provider never writes a secret to the log, and never includes one in an
      exception message. An error says which reference failed, not what it contained.
    - ListEntries returns names. If a provider cannot list without decrypting values, it
      declares ListEntries unsupported rather than returning them.

    What this does not claim
    ------------------------
    The master password is held as a SecureString for as long as the vault is unlocked,
    because keepassxc-cli is stateless and needs it for every single lookup. On Linux and
    macOS a SecureString is not encrypted at all - .NET only obfuscates it on Windows.
    This is a real limit, it is in SECURITY.md, and Lock-UagSecretVault exists so the
    window can be closed deliberately rather than at process exit.
#>

# Registry of secret providers, populated by SecretProviders/*.ps1 at load.
$script:UagSecretProviders = [ordered]@{}

# The one unlocked vault, or $null. One at a time is deliberate: a run that silently
# drew half its secrets from one vault and half from another would be very hard to audit.
$script:UagSecretSession = $null

function Register-UagSecretProvider {
    <#
    .SYNOPSIS
        Adds a secret provider to the module registry. Called by SecretProviders/*.ps1.

    .PARAMETER Name
        Scheme used in a reference, lower case, for example 'keepass'.

    .PARAMETER Descriptor
        Hashtable implementing the contract described at the top of this file.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)] [string] $Name,
        [Parameter(Mandatory = $true)] [hashtable] $Descriptor
    )

    foreach ($required in @('DisplayName', 'Status', 'TestAvailable', 'Unlock', 'ResolveSecret')) {
        if (-not $Descriptor.ContainsKey($required)) {
            throw "Secret provider '$Name' is missing the required descriptor field '$required'."
        }
    }

    foreach ($optional in @{
            ResolveAttachment = $null
            ListEntries       = $null
            Lock              = $null
            NeedsVaultPath    = $true
            NeedsMasterSecret = $true
            Notes             = ''
        }.GetEnumerator()) {
        if (-not $Descriptor.ContainsKey($optional.Key)) { $Descriptor[$optional.Key] = $optional.Value }
    }

    $Descriptor['Name'] = $Name.ToLowerInvariant()
    $script:UagSecretProviders[$Descriptor['Name']] = [pscustomobject]$Descriptor
    $script:UagSecretProviders[$Descriptor['Name']].PSObject.TypeNames.Insert(0, 'Uag.SecretProvider')
}

function Test-UagSecretReferenceSyntax {
    <#
    .SYNOPSIS
        Is this string shaped like a secret reference?

    .DESCRIPTION
        Used to tell a reference from a literal. The distinction matters: a value in the
        [Secrets] section that is not a reference is refused, because the most likely
        reason for it being there is somebody pasting an actual password into the file
        this project promises never holds one.

        Deliberately strict about the scheme. 'C:\path\to\file' would otherwise parse as
        the scheme 'C', and a Windows path is exactly the kind of thing that ends up in a
        settings file by mistake.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory = $true)] [AllowEmptyString()] [string] $Value)

    if ([string]::IsNullOrWhiteSpace($Value)) { return $false }
    return $Value -match '^[a-z][a-z0-9-]{1,31}:.+$'
}

function ConvertTo-UagSecretReference {
    <#
    .SYNOPSIS
        Parses '<provider>:<identifier>[#<attribute>]' into its parts.

    .DESCRIPTION
        Returns a Uag.SecretReference. Throws with the offending text when the string is
        not a reference, because every caller treats that as a configuration error.

    .PARAMETER Reference
        The reference text.

    .EXAMPLE
        ConvertTo-UagSecretReference 'keepass:UAG Lab/uag-edge-01#AdminPassword'
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory = $true, Position = 0)] [string] $Reference)

    if (-not (Test-UagSecretReferenceSyntax -Value $Reference)) {
        throw "'$Reference' is not a secret reference. The form is <provider>:<identifier>, for example 'keepass:UAG Lab/uag-edge-01'. Known providers: $((Get-UagSecretProvider).Name -join ', ')."
    }

    $colon = $Reference.IndexOf(':')
    $scheme = $Reference.Substring(0, $colon).ToLowerInvariant()
    $rest = $Reference.Substring($colon + 1)

    # Split on the LAST '#', so an entry whose own name contains one still resolves.
    $attribute = $null
    $hash = $rest.LastIndexOf('#')
    if ($hash -ge 0) {
        $attribute = $rest.Substring($hash + 1)
        $rest = $rest.Substring(0, $hash)
        if ([string]::IsNullOrWhiteSpace($attribute)) {
            throw "'$Reference' ends with '#' but names no attribute. Drop the '#' to read the default attribute."
        }
    }

    # KeePassXC shows an entry path as '/Group/Entry'; its CLI wants it without the
    # leading slash. Accepting the form people copy from the application is kinder than
    # being right about it.
    $identifier = $rest.TrimStart('/')
    if ([string]::IsNullOrWhiteSpace($identifier)) {
        throw "'$Reference' names no entry."
    }

    return [pscustomobject]@{
        PSTypeName = 'Uag.SecretReference'
        Provider   = $scheme
        Identifier = $identifier
        Attribute  = $attribute
        Text       = $Reference
    }
}

function Get-UagSecretSession {
    <#
    .SYNOPSIS
        The currently unlocked vault, or $null.

    .DESCRIPTION
        Also enforces the idle timeout: a session older than its timeout is locked here,
        on the way past, rather than by a timer. A background timer that zeroes a
        credential while a deployment is halfway through a stage would be worse than the
        exposure it prevents.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    if (-not $script:UagSecretSession) { return $null }

    $session = $script:UagSecretSession
    if ($session.TimeoutMinutes -gt 0) {
        $idle = (Get-Date) - $session.LastUsed
        if ($idle.TotalMinutes -ge $session.TimeoutMinutes) {
            Write-UagLog -Level Info -Activity 'secret:timeout' `
                -Message "Vault locked after $([int]$idle.TotalMinutes) minute(s) idle."
            Lock-UagSecretVault
            return $null
        }
    }
    return $session
}

function Assert-UagSecretSession {
    <#
    .SYNOPSIS
        The unlocked vault, or a readable error saying how to unlock one.

    .PARAMETER Provider
        When given, also require that the open vault is this provider's.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([string] $Provider)

    $session = Get-UagSecretSession
    if (-not $session) {
        throw 'No secret vault is unlocked. Run Unlock-UagSecretVault first, for example: Unlock-UagSecretVault -Path .\uag-lab.kdbx'
    }
    if ($Provider -and $session.Provider -ne $Provider) {
        throw "The open vault is '$($session.Provider)', but this reference needs '$Provider'. Lock the current vault first: Lock-UagSecretVault."
    }
    return $session
}

function ConvertTo-UagSecureString {
    <#
    .SYNOPSIS
        Builds a SecureString from a char array and clears the array.

    .DESCRIPTION
        The point is the clearing. A provider that reads a value out of a child process
        gets a [string] it cannot erase; this at least keeps the window short and makes
        the intent explicit at the one place where the conversion happens.
    #>
    [CmdletBinding()]
    [OutputType([System.Security.SecureString])]
    param([Parameter(Mandatory = $true)] [AllowEmptyCollection()] [char[]] $Characters)

    $secure = [System.Security.SecureString]::new()
    try {
        foreach ($character in $Characters) { $secure.AppendChar($character) }
        $secure.MakeReadOnly()
        return $secure
    }
    finally {
        [System.Array]::Clear($Characters, 0, $Characters.Length)
    }
}

function ConvertTo-UagSecretValue {
    <#
    .SYNOPSIS
        Turns one line of a child process's stdout into a SecureString.

    .DESCRIPTION
        Strips exactly one trailing line ending, never more. TrimEnd() would be the
        obvious thing to write here and would silently corrupt any password that ends
        with a space - a bug nobody would find until a deployment failed to log in, with
        nothing in the log to explain why, because the value is redacted everywhere.

        keepassxc-cli emits CRLF on Windows and LF elsewhere, so both are handled.
    #>
    [CmdletBinding()]
    [OutputType([System.Security.SecureString])]
    param([Parameter(Mandatory = $true)] [AllowEmptyString()] [string] $Text)

    $value = $Text
    if ($value.EndsWith("`r`n")) { $value = $value.Substring(0, $value.Length - 2) }
    elseif ($value.EndsWith("`n") -or $value.EndsWith("`r")) { $value = $value.Substring(0, $value.Length - 1) }

    return ConvertTo-UagSecureString -Characters $value.ToCharArray()
}

function Get-UagSecretProviderDescriptor {
    <#
    .SYNOPSIS
        One registered secret provider by name, with a readable error when unknown.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory = $true)] [string] $Name)

    $key = $Name.ToLowerInvariant()
    if (-not $script:UagSecretProviders.Contains($key)) {
        throw "Unknown secret provider '$Name'. Known providers: $(($script:UagSecretProviders.Keys) -join ', ')."
    }
    return $script:UagSecretProviders[$key]
}
