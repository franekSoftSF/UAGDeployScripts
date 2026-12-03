<#
    Microsoft.PowerShell.SecretManagement.

    The second provider, and the cheap one: SecretManagement is an abstraction over
    vaults rather than a vault itself, so registering it here brings Azure Key Vault,
    HashiCorp Vault, 1Password, the local SecretStore and everything else somebody has
    written an extension for - without this project knowing anything about any of them.

    A reference looks like:

        secretmanagement:uag-edge-01-root
        secretmanagement:MyVault/uag-edge-01-root     a named vault

    The vault name is part of the identifier rather than session state because
    SecretManagement has no single 'open vault': each extension decides for itself
    whether it needs unlocking and how. Unlock-UagSecretVault still exists for it,
    because the orchestrator's model is unlock-then-deploy and a provider that silently
    skipped that step would be the odd one out, but what it actually does is check that
    the named vault exists and is readable.

    How this differs from the KeePass provider
    ------------------------------------------
    There is no master password to hold. SecretManagement handles unlocking itself -
    SecretStore prompts, Key Vault uses the ambient Azure credentials, and so on. That is
    a genuine advantage: nothing in this process holds a key to the vault for the length
    of a batch. It is also why -MasterPassword is refused rather than ignored, since an
    operator who passes one is expecting it to do something.

    Attachments are not supported. SecretManagement stores strings, byte arrays,
    PSCredentials and hashtables, with no notion of a named file attached to an entry,
    and inventing a convention here would mean inventing it for every extension.
#>

function Test-UagSecretManagementAvailable {
    <#
    .SYNOPSIS
        Is Microsoft.PowerShell.SecretManagement installed?
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param()
    return [bool](Get-Module -ListAvailable -Name 'Microsoft.PowerShell.SecretManagement' -ErrorAction SilentlyContinue)
}

function Split-UagSecretManagementIdentifier {
    <#
    .SYNOPSIS
        Splits 'Vault/Name' or 'Name' into its parts.

    .DESCRIPTION
        Splits on the FIRST slash: a vault name cannot contain one, and a secret name
        might.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory = $true)] [string] $Identifier)

    $slash = $Identifier.IndexOf('/')
    if ($slash -lt 0) { return @{ Vault = $null; Name = $Identifier } }
    return @{
        Vault = $Identifier.Substring(0, $slash)
        Name  = $Identifier.Substring($slash + 1)
    }
}

Register-UagSecretProvider -Name 'secretmanagement' -Descriptor @{

    DisplayName       = 'Microsoft.PowerShell.SecretManagement'

    # Untested in this project's vocabulary, and more so than the KeePass provider: the
    # tests exercise it only when the module is installed, and what sits behind
    # SecretManagement differs for every extension.
    Status            = 'Untested'

    NeedsVaultPath    = $false
    NeedsMasterSecret = $false

    Notes             = 'Reference a secret as ''secretmanagement:name'', or ''secretmanagement:VaultName/name'' to name the vault. Unlocking is SecretManagement''s own business; this project holds no key for it.'

    TestAvailable     = {
        if (-not (Test-UagSecretManagementAvailable)) {
            return [pscustomobject]@{
                Available = $false
                Detail    = 'Microsoft.PowerShell.SecretManagement is not installed: Install-Module Microsoft.PowerShell.SecretManagement -Scope CurrentUser'
            }
        }
        $vaults = @(Get-SecretVault -ErrorAction SilentlyContinue)
        return [pscustomobject]@{
            Available = $true
            Detail    = if ($vaults.Count -gt 0) { "$($vaults.Count) registered vault(s): $(($vaults.Name) -join ', ')" } else { 'installed, but no vault is registered (Register-SecretVault)' }
        }
    }

    Unlock            = {
        param($Session)

        Import-Module 'Microsoft.PowerShell.SecretManagement' -ErrorAction Stop

        if ($Session.MasterPassword) {
            # Refused rather than ignored: somebody who passes a master password expects
            # it to be used, and silently dropping it would leave them believing this
            # project unlocked something it did not.
            throw 'SecretManagement unlocks its own vaults, so -MasterPassword does nothing here. Unlock the vault with its own command first, for example Unlock-SecretStore, then run Unlock-UagSecretVault without a password.'
        }

        # Path doubles as the vault name for this provider; empty means the default.
        $vaultName = $Session.VaultPath
        $vaults = @(Get-SecretVault -ErrorAction Stop)
        if ($vaults.Count -eq 0) {
            throw 'No SecretManagement vault is registered. Register one first, for example: Register-SecretVault -Name LabVault -ModuleName Microsoft.PowerShell.SecretStore -DefaultVault'
        }

        if ($vaultName) {
            $match = $vaults | Where-Object { $_.Name -eq $vaultName } | Select-Object -First 1
            if (-not $match) {
                throw "No SecretManagement vault named '$vaultName'. Registered: $(($vaults.Name) -join ', ')."
            }
        }

        # Counted, not listed: a name is not a secret, but there is no reason to copy the
        # whole inventory into a log line either.
        $names = @(Get-SecretInfo -Vault $vaultName -ErrorAction SilentlyContinue)
        return [pscustomobject]@{ EntryCount = $names.Count }
    }

    ResolveSecret     = {
        param($Session, $Reference)

        Import-Module 'Microsoft.PowerShell.SecretManagement' -ErrorAction Stop

        $parts = Split-UagSecretManagementIdentifier -Identifier $Reference.Identifier
        $vault = if ($parts.Vault) { $parts.Vault } elseif ($Session.VaultPath) { $Session.VaultPath } else { $null }

        if ($Reference.Attribute) {
            # A SecretManagement secret has no attributes, except that a PSCredential has
            # UserName and Password. Supporting exactly those two is honest; pretending
            # the model is richer than it is would not be.
            if ($Reference.Attribute -notin @('UserName', 'Password')) {
                throw "'$($Reference.Text)' names the attribute '$($Reference.Attribute)'. SecretManagement secrets have no attributes, except that a PSCredential has UserName and Password."
            }
        }

        $parameters = @{ Name = $parts.Name; ErrorAction = 'Stop' }
        if ($vault) { $parameters['Vault'] = $vault }

        try { $value = Get-Secret @parameters }
        catch {
            throw "Could not read '$($Reference.Text)'. List what is there with Get-SecretInfo$(if ($vault) { " -Vault $vault" })."
        }

        if ($value -is [System.Security.SecureString]) {
            if ($Reference.Attribute -eq 'UserName') {
                throw "'$($Reference.Text)' is a secret string, not a credential, so it has no UserName."
            }
            return $value
        }

        if ($value -is [System.Management.Automation.PSCredential]) {
            if ($Reference.Attribute -eq 'UserName') {
                return ConvertTo-UagSecureString -Characters $value.UserName.ToCharArray()
            }
            return $value.Password
        }

        if ($value -is [string]) {
            # A vault configured to hand back plain text. Converted at once, and the
            # string itself cannot be cleared - which is a property of the vault's
            # configuration, not something this project can fix.
            return ConvertTo-UagSecureString -Characters ([string]$value).ToCharArray()
        }

        throw "'$($Reference.Text)' holds a $($value.GetType().Name), which this project cannot use as a password. Store it as a string, a SecureString or a PSCredential."
    }

    ListEntries       = {
        param($Session, $Reference)

        Import-Module 'Microsoft.PowerShell.SecretManagement' -ErrorAction Stop

        if ($Reference) {
            $parts = Split-UagSecretManagementIdentifier -Identifier $Reference.Identifier
            $vault = if ($parts.Vault) { $parts.Vault } elseif ($Session.VaultPath) { $Session.VaultPath } else { $null }
            $parameters = @{ Name = $parts.Name; ErrorAction = 'Stop' }
            if ($vault) { $parameters['Vault'] = $vault }

            $info = Get-SecretInfo @parameters | Select-Object -First 1
            if (-not $info) { throw "Could not find '$($Reference.Text)'." }

            return [pscustomobject]@{
                PSTypeName = 'Uag.SecretEntry'
                Reference  = $Reference.Text
                # Type and vault only. Get-SecretInfo does not return the value, which is
                # the only reason this is safe to print.
                Summary    = "Name: $($info.Name)`nType: $($info.Type)`nVault: $($info.VaultName)"
            }
        }

        $parameters = @{ ErrorAction = 'SilentlyContinue' }
        if ($Session.VaultPath) { $parameters['Vault'] = $Session.VaultPath }

        foreach ($info in (Get-SecretInfo @parameters)) {
            [pscustomobject]@{
                PSTypeName = 'Uag.SecretEntry'
                Reference  = "secretmanagement:$($info.VaultName)/$($info.Name)"
                Path       = "$($info.VaultName)/$($info.Name)"
            }
        }
    }

    Lock              = {
        param($Session)
        # Nothing to forget: this project never held a key for this provider. Locking the
        # underlying vault is its own command - Lock-SecretStore, for example - and doing
        # it from here would lock something the operator may be using elsewhere in the
        # same session.
        return $null
    }
}
