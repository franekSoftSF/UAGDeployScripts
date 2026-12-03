<#
    The commands an operator uses to work with a secret vault.

    The shape of a session is: unlock once, deploy many, lock. Everything here is built
    around that, because the alternative - prompting per appliance - is what makes people
    reuse one password across a whole estate.
#>

function Get-UagSecretProvider {
    <#
    .SYNOPSIS
        Lists the secret providers this module knows, and whether each one can run here.

    .DESCRIPTION
        Like Get-UagProvider for hypervisors: it says what is implemented and what is
        merely present. Status 'Untested' means the code path exists and is covered by
        tests, but has never resolved a secret for a real deployment.

    .PARAMETER Name
        One provider instead of all.

    .EXAMPLE
        Get-UagSecretProvider | Format-Table Name, Status, Available, Detail -AutoSize

    .LINK
        Unlock-UagSecretVault
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Position = 0)] [string] $Name)

    $names = if ($Name) { @($Name.ToLowerInvariant()) } else { @($script:UagSecretProviders.Keys) }

    foreach ($key in $names) {
        $descriptor = Get-UagSecretProviderDescriptor -Name $key
        $availability = & $descriptor.TestAvailable

        [pscustomobject]@{
            PSTypeName  = 'Uag.SecretProviderInfo'
            Name        = $descriptor.Name
            DisplayName = $descriptor.DisplayName
            Status      = $descriptor.Status
            Available   = $availability.Available
            Detail      = $availability.Detail
            Attachments = [bool]$descriptor.ResolveAttachment
            Listing     = [bool]$descriptor.ListEntries
            Notes       = $descriptor.Notes
        }
    }
}

function Unlock-UagSecretVault {
    <#
    .SYNOPSIS
        Opens a secret vault for this session.

    .DESCRIPTION
        Prompts for the master password unless one is supplied as a SecureString, proves
        it immediately, and keeps it until Lock-UagSecretVault or the idle timeout.

        One vault is open at a time. A run that drew half its secrets from one vault and
        half from another would be very hard to audit afterwards, and auditing a
        deployment afterwards is most of why this project keeps job records at all.

        The master password is never read from an INI file, never taken from an argument
        and never written anywhere. See SECURITY.md for what this does and does not
        promise about memory.

    .PARAMETER Path
        The vault. A .kdbx file for the keepass provider; for a provider that manages its
        own storage, such as secretmanagement, the vault's name, or omitted for its
        default. A provider that needs no path at all can be opened with -Provider alone.

    .PARAMETER Provider
        Which provider to use. Inferred from the file extension when omitted.

    .PARAMETER MasterPassword
        The master password as a SecureString. Prompted for when omitted.

    .PARAMETER KeyFile
        Key file, for a vault that uses one.

    .PARAMETER NoPassword
        The vault is protected by a key file or YubiKey alone, with no master password.

    .PARAMETER YubiKey
        YubiKey slot, optionally slot:serial. Untested.

    .PARAMETER TimeoutMinutes
        Lock automatically after this many minutes without use. 0 disables it. The
        default is 30: long enough for a ten-appliance batch, short enough that a
        forgotten console does not hold a key to the estate all afternoon.

    .PARAMETER PassThru
        Return the session object.

    .EXAMPLE
        Unlock-UagSecretVault -Path .\uag-lab.kdbx

    .EXAMPLE
        $master = Read-Host 'Vault' -AsSecureString
        Unlock-UagSecretVault -Path .\uag-lab.kdbx -MasterPassword $master -TimeoutMinutes 0

    .LINK
        Get-UagSecret
    .LINK
        Lock-UagSecretVault
    #>
    [CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Low')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Position = 0)] [string] $Path,
        [string] $Provider,
        [System.Security.SecureString] $MasterPassword,
        [string] $KeyFile,
        [switch] $NoPassword,
        [string] $YubiKey,
        [ValidateRange(0, 1440)] [int] $TimeoutMinutes = 30,
        [switch] $PassThru
    )

    if (-not $Provider) {
        if (-not $Path) {
            throw "Name a vault with -Path, a provider with -Provider, or both. Known providers: $(($script:UagSecretProviders.Keys) -join ', ')."
        }
        $Provider = switch ([System.IO.Path]::GetExtension($Path).ToLowerInvariant()) {
            '.kdbx' { 'keepass' }
            default { throw "Could not tell which secret provider '$Path' belongs to. Name one with -Provider. Known providers: $(($script:UagSecretProviders.Keys) -join ', ')." }
        }
    }

    $descriptor = Get-UagSecretProviderDescriptor -Name $Provider
    $availability = & $descriptor.TestAvailable
    if (-not $availability.Available) {
        throw "The '$($descriptor.Name)' provider cannot run here: $($availability.Detail)"
    }

    # A file-backed vault is resolved and must exist. For a provider that manages its own
    # storage, -Path is a vault name and the provider checks it, because only the
    # provider knows what names are valid.
    $resolved = $Path
    if ($descriptor.NeedsVaultPath) {
        if (-not $Path) { throw "The '$($descriptor.Name)' provider needs a vault file. Pass -Path." }
        if (-not (Test-Path -LiteralPath $Path)) { throw "Vault '$Path' does not exist." }
        $resolved = (Resolve-Path -LiteralPath $Path).Path
    }

    if ($KeyFile) {
        if (-not (Test-Path -LiteralPath $KeyFile)) { throw "Key file '$KeyFile' does not exist." }
        $KeyFile = (Resolve-Path -LiteralPath $KeyFile).Path
    }

    if ($descriptor.NeedsMasterSecret -and -not $MasterPassword -and -not $NoPassword) {
        $MasterPassword = Read-Host "Master password for '$([System.IO.Path]::GetFileName($resolved))'" -AsSecureString
        if ($MasterPassword.Length -eq 0) {
            throw 'No master password given. Use -NoPassword if the vault is protected by a key file alone.'
        }
    }

    $label = if ($resolved) { $resolved } else { "the default $($descriptor.Name) vault" }
    if (-not $PSCmdlet.ShouldProcess($label, 'Unlock secret vault')) { return }

    # Any vault already open is closed first, so there is never a moment where two are
    # unlocked and which one answered is a matter of ordering.
    if ($script:UagSecretSession) { Lock-UagSecretVault }

    # A COPY, not the caller's object. Lock-UagSecretVault disposes what the session
    # holds, and disposing a SecureString the caller still owns would leave their own
    # variable unusable: unlock, lock, unlock again with the same $master and the second
    # unlock throws 'Cannot access a disposed object'. The session owns its copy and
    # nothing else.
    $ownedMaster = if ($MasterPassword) { $MasterPassword.Copy() } else { $null }

    $session = [pscustomobject]@{
        PSTypeName     = 'Uag.SecretSession'
        Provider       = $descriptor.Name
        VaultPath      = $resolved
        KeyFile        = $KeyFile
        YubiKey        = $YubiKey
        MasterPassword = $ownedMaster
        TimeoutMinutes = $TimeoutMinutes
        UnlockedAt     = Get-Date
        LastUsed       = Get-Date
        EntryCount     = $null
    }

    try {
        $opened = & $descriptor.Unlock $session
        if ($opened -and $opened.PSObject.Properties.Name -contains 'EntryCount') {
            $session.EntryCount = $opened.EntryCount
        }
    }
    catch {
        # Drop our copy; the caller's object is theirs to keep or dispose.
        if ($ownedMaster) { $ownedMaster.Dispose() }
        throw
    }

    $script:UagSecretSession = $session

    Write-UagLog -Activity 'secret:unlock' `
        -Message "Opened '$label' with the '$($descriptor.Name)' provider; $($session.EntryCount) entries; idle timeout $(if ($TimeoutMinutes -gt 0) { "$TimeoutMinutes min" } else { 'none' })."

    if ($descriptor.Status -eq 'Untested') {
        Write-Warning "The '$($descriptor.Name)' secret provider is Untested: it is covered by this project's tests but has never supplied a secret for a real deployment. Check the first appliance it configures before trusting it with a batch."
    }

    if ($PassThru) { return $session }
}

function Lock-UagSecretVault {
    <#
    .SYNOPSIS
        Closes the open vault and forgets the master password.

    .DESCRIPTION
        Safe to call when nothing is open. Called automatically when the idle timeout
        passes, and when another vault is unlocked.

    .EXAMPLE
        Lock-UagSecretVault

    .LINK
        Unlock-UagSecretVault
    #>
    [CmdletBinding()]
    param()

    $session = $script:UagSecretSession
    if (-not $session) { return }

    # Cleared before the reference goes, not after: between the two the session would
    # otherwise be unreachable but still holding the key.
    try {
        $descriptor = Get-UagSecretProviderDescriptor -Name $session.Provider
        if ($descriptor.Lock) { $null = & $descriptor.Lock $session }
    }
    catch {
        Write-Warning "The '$($session.Provider)' provider raised an error while locking: $($_.Exception.Message). The master password is being cleared anyway."
    }

    if ($session.MasterPassword) {
        try { $session.MasterPassword.Dispose() }
        catch { Write-Debug "Disposing the master password failed: $($_.Exception.Message)" }
    }

    $script:UagSecretSession = $null
    $closed = if ($session.VaultPath) { $session.VaultPath } else { "the default $($session.Provider) vault" }
    Write-UagLog -Activity 'secret:lock' -Message "Closed '$closed'."
}

function Get-UagSecretVault {
    <#
    .SYNOPSIS
        Reports the open vault, without revealing anything from it.

    .EXAMPLE
        Get-UagSecretVault
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    $session = Get-UagSecretSession
    if (-not $session) { return }

    [pscustomobject]@{
        PSTypeName  = 'Uag.SecretVaultInfo'
        Provider    = $session.Provider
        VaultPath   = $session.VaultPath
        KeyFile     = $session.KeyFile
        EntryCount  = $session.EntryCount
        UnlockedAt  = $session.UnlockedAt
        LastUsed    = $session.LastUsed
        LocksAt     = if ($session.TimeoutMinutes -gt 0) { $session.LastUsed.AddMinutes($session.TimeoutMinutes) } else { $null }
    }
}

function Get-UagSecret {
    <#
    .SYNOPSIS
        Resolves one secret reference to a SecureString.

    .DESCRIPTION
        Deliberately returns a SecureString and nothing else. There is no -AsPlainText
        switch: a command that prints an appliance root password to a console, and from
        there into a scrollback buffer and a screenshot, has no business existing in a
        deployment tool. Pass the result to the command that needs it.

    .PARAMETER Reference
        '<provider>:<identifier>[#<attribute>]', for example
        'keepass:UAG Lab/uag-edge-01'.

    .EXAMPLE
        $root = Get-UagSecret 'keepass:UAG Lab/uag-edge-01'
        Invoke-UagDeployment -Path .\uag.ini -RootPassword $root -Start

    .LINK
        Unlock-UagSecretVault
    .LINK
        Get-UagSecretEntry
    #>
    [CmdletBinding()]
    [OutputType([System.Security.SecureString])]
    param([Parameter(Mandatory = $true, Position = 0, ValueFromPipeline = $true)] [string] $Reference)

    process {
        $parsed = ConvertTo-UagSecretReference -Reference $Reference
        # The descriptor first: an unknown provider should say so, not complain that the
        # open vault is the wrong one for a provider that does not exist.
        $descriptor = Get-UagSecretProviderDescriptor -Name $parsed.Provider
        $session = Assert-UagSecretSession -Provider $parsed.Provider

        $value = & $descriptor.ResolveSecret $session $parsed
        $session.LastUsed = Get-Date

        # The reference, never the value. Protect-UagSecretString would redact a value
        # that reached the log, but the correct amount of secret material to hand a
        # logging function is none.
        Write-UagLog -Level Trace -Activity 'secret:resolve' -Message "Resolved reference '$($parsed.Text)'."
        return $value
    }
}

function Get-UagSecretEntry {
    <#
    .SYNOPSIS
        Lists what is in the open vault, or summarises one entry. Never shows a value.

    .DESCRIPTION
        For finding the reference to write in an INI file, and for checking one that does
        not resolve. Protected attributes are shown as PROTECTED, which is what the
        underlying tool prints when it is not asked to reveal them.

    .PARAMETER Reference
        Summarise this entry, including its attachment names, instead of listing all.

    .EXAMPLE
        Get-UagSecretEntry | Format-Table Reference -AutoSize

    .EXAMPLE
        Get-UagSecretEntry -Reference 'keepass:UAG Lab/uag-edge-01'
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Position = 0)] [string] $Reference)

    $parsed = if ($Reference) { ConvertTo-UagSecretReference -Reference $Reference } else { $null }
    if ($parsed) { $null = Get-UagSecretProviderDescriptor -Name $parsed.Provider }
    $session = Assert-UagSecretSession -Provider $(if ($parsed) { $parsed.Provider } else { $null })
    $descriptor = Get-UagSecretProviderDescriptor -Name $session.Provider

    if (-not $descriptor.ListEntries) {
        throw "The '$($descriptor.Name)' provider cannot list entries."
    }

    $result = & $descriptor.ListEntries $session $parsed
    $session.LastUsed = Get-Date
    return $result
}

function Export-UagSecretAttachment {
    <#
    .SYNOPSIS
        Writes a file attachment from the vault to disk, with restricted permissions.

    .DESCRIPTION
        For a PFX or a PEM held in the vault alongside its password. The file lands in
        the module's restricted directory by default, which is created mode 700, so the
        certificate is not written world-readable into whatever the current directory
        happens to be.

        The caller is responsible for deleting it. The usual shape is a try/finally
        around the deployment that removes the file afterwards.

    .PARAMETER Reference
        The entry holding the attachment.

    .PARAMETER Name
        Attachment name as it appears in the entry. See Get-UagSecretEntry -Reference.

    .PARAMETER Path
        Where to write it. Defaults to a file of the same name in the restricted
        directory.

    .PARAMETER Force
        Overwrite an existing file.

    .EXAMPLE
        $pfx = Export-UagSecretAttachment -Reference 'keepass:UAG Lab/uag-edge-01' -Name server.pfx
        try { ... } finally { Remove-Item $pfx -Force }

    .LINK
        Get-UagSecretEntry
    #>
    [CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true, Position = 0)] [string] $Reference,
        [Parameter(Mandatory = $true, Position = 1)] [string] $Name,
        [string] $Path,
        [switch] $Force
    )

    $parsed = ConvertTo-UagSecretReference -Reference $Reference
    $descriptor = Get-UagSecretProviderDescriptor -Name $parsed.Provider
    $session = Assert-UagSecretSession -Provider $parsed.Provider

    if (-not $descriptor.ResolveAttachment) {
        throw "The '$($descriptor.Name)' provider cannot export attachments."
    }

    if (-not $Path) {
        $directory = Join-Path (Get-UagDataRoot) 'secrets'
        if (-not (Test-Path -LiteralPath $directory)) {
            $null = New-Item -ItemType Directory -Path $directory -Force -WhatIf:$false
        }
        # Restricted every time, not only at creation: a directory that already existed
        # may have been created by something less careful.
        Protect-UagDirectory -Path $directory
        $Path = Join-Path $directory ([System.IO.Path]::GetFileName($Name))
    }

    if ((Test-Path -LiteralPath $Path) -and -not $Force) {
        throw "'$Path' already exists. Pass -Force to overwrite it, after checking what it is."
    }

    if (-not $PSCmdlet.ShouldProcess($Path, "Export attachment '$Name' of '$($parsed.Text)'")) { return }

    if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Force -WhatIf:$false }

    $written = & $descriptor.ResolveAttachment $session $parsed $Name $Path
    $session.LastUsed = Get-Date

    Write-UagLog -Activity 'secret:attachment' `
        -Message "Exported attachment '$Name' of '$($parsed.Text)' to '$written'."
    Write-Warning "'$written' holds certificate material in the clear. Delete it when the deployment is done."

    return $written
}

function Test-UagSecretReference {
    <#
    .SYNOPSIS
        Checks that references resolve, without revealing what they resolve to.

    .DESCRIPTION
        Answers the question worth answering before a batch: will every reference in
        these files resolve when the deployment asks for it? It fetches each value and
        reports only its length and whether it was found.

        Length is reported because a ten-character value where a forty-character one was
        expected is worth noticing, and because length alone does not meaningfully narrow
        a password.

    .PARAMETER Reference
        One or more references.

    .EXAMPLE
        Test-UagSecretReference 'keepass:UAG Lab/uag-edge-01', 'keepass:UAG Lab/uag-edge-02'

    .EXAMPLE
        (Get-UagSecretReference -Path .\lab.ini).Reference | Test-UagSecretReference
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory = $true, Position = 0, ValueFromPipeline = $true)] [string[]] $Reference)

    process {
        foreach ($item in $Reference) {
            $resolved = $false
            $length = $null
            $problem = $null

            try {
                $secure = Get-UagSecret -Reference $item
                $resolved = $true
                $length = $secure.Length
                $secure.Dispose()
            }
            catch {
                $problem = $_.Exception.Message
            }

            [pscustomobject]@{
                PSTypeName = 'Uag.SecretReferenceCheck'
                Reference  = $item
                Resolved   = $resolved
                Length     = $length
                Problem    = $problem
            }
        }
    }
}

function Get-UagSecretReference {
    <#
    .SYNOPSIS
        Lists the secret references an appliance definition declares.

    .DESCRIPTION
        Reads the [Secrets] section, which this project owns - no Omnissa script reads
        it. The section holds references, never values, and that rule is enforced:
        anything in it that is not shaped like a reference is reported as a problem
        rather than used, because the most likely explanation for a literal appearing
        there is somebody pasting a real password into the file this project promises
        never holds one.

        Recognised keys:

            vault           where the vault lives, so an error can say which file to
                            unlock. Informational: unlocking stays a deliberate act.
            rootPassword    reference to the appliance root password
            adminPassword   reference to the Admin UI password

        Anything else is reported as unrecognised and ignored, the same way an unknown
        [General] key is.

    .PARAMETER Path
        Appliance INI file.

    .PARAMETER Configuration
        An already-parsed configuration, instead of -Path.

    .EXAMPLE
        Get-UagSecretReference -Path .\uag-edge-01.ini

    .EXAMPLE
        (Get-UagSecretReference -Path .\uag-edge-01.ini).Reference | Test-UagSecretReference

    .LINK
        Test-UagSecretReference
    #>
    [CmdletBinding(DefaultParameterSetName = 'Path')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true, Position = 0, ParameterSetName = 'Path')] [string] $Path,
        [Parameter(Mandatory = $true, ParameterSetName = 'Configuration')] [PSTypeName('Uag.Configuration')] $Configuration
    )

    $config = if ($PSCmdlet.ParameterSetName -eq 'Path') { Import-UagIni -Path $Path } else { $Configuration }

    foreach ($key in @('rootPassword', 'adminPassword')) {
        $value = Get-UagSetting -Configuration $config -Section 'Secrets' -Name $key
        if ($null -eq $value -or [string]::IsNullOrWhiteSpace($value)) { continue }

        $isReference = Test-UagSecretReferenceSyntax -Value $value
        [pscustomobject]@{
            PSTypeName  = 'Uag.SecretReferenceDeclaration'
            Key         = $key
            Reference   = $(if ($isReference) { $value } else { $null })
            IsReference = $isReference
            # Never the value itself. If somebody has pasted a password in here, echoing
            # it back in a report would put it in a second place.
            Problem     = $(if ($isReference) { $null } else { "[Secrets] $key is not a reference. This section holds references such as 'keepass:UAG Lab/uag-edge-01', never a password. Remove the value from the file and change the password you pasted there." })
        }
    }
}

function Get-UagSecretVaultHint {
    <#
    .SYNOPSIS
        The vault path an appliance definition names, if any. Not exported.

    .DESCRIPTION
        Used only to make 'no vault is unlocked' into an error that says which file to
        unlock. Reading it never opens anything.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory = $true)] $Configuration)

    return Get-UagSetting -Configuration $Configuration -Section 'Secrets' -Name 'vault'
}

function Resolve-UagApplianceSecret {
    <#
    .SYNOPSIS
        Works out the root and admin passwords for one appliance. Not exported.

    .DESCRIPTION
        Order of precedence, and the reasons for it:

        1. A SecureString passed on the command line wins. An operator overriding a file
           for one run should not have to edit the file.
        2. A [Secrets] reference, resolved from the open vault.
        3. $null, which leaves the caller to prompt exactly as it always did.

        Nothing here prompts. The caller owns the prompt, so that a batch can decide to
        ask once for the appliances that have no reference and not at all when every
        appliance has one.

    .PARAMETER Configuration
        The appliance configuration.

    .PARAMETER RootPassword
        An explicitly supplied root password, which takes precedence.

    .PARAMETER AdminPassword
        An explicitly supplied admin password, which takes precedence.

    .OUTPUTS
        A hashtable with RootPassword, AdminPassword and FromVault.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory = $true)] $Configuration,
        [AllowNull()] [System.Security.SecureString] $RootPassword,
        [AllowNull()] [System.Security.SecureString] $AdminPassword
    )

    $result = @{ RootPassword = $RootPassword; AdminPassword = $AdminPassword; FromVault = @() }
    $declarations = @(Get-UagSecretReference -Configuration $Configuration)
    if ($declarations.Count -eq 0) { return $result }

    $broken = @($declarations | Where-Object { -not $_.IsReference })
    if ($broken.Count -gt 0) {
        throw ($broken[0].Problem)
    }

    foreach ($declaration in $declarations) {
        # An explicit parameter beats the file, and resolving a reference we are about to
        # discard would touch the vault for nothing.
        if ($declaration.Key -eq 'rootPassword' -and $RootPassword) { continue }
        if ($declaration.Key -eq 'adminPassword' -and $AdminPassword) { continue }

        if (-not (Get-UagSecretSession)) {
            $hint = Get-UagSecretVaultHint -Configuration $Configuration
            $where = if ($hint) { " Unlock-UagSecretVault -Path '$hint'" } else { ' Unlock-UagSecretVault -Path <your vault>' }
            throw "'$($declaration.Reference)' needs an unlocked vault and none is open.$where"
        }

        $value = Get-UagSecret -Reference $declaration.Reference
        if ($declaration.Key -eq 'rootPassword') { $result.RootPassword = $value } else { $result.AdminPassword = $value }
        $result.FromVault += $declaration.Key
    }

    return $result
}
