<#
    Secret redaction.

    Every string that may reach a log file, the console, a transcript, an exported
    report or an exception message is passed through Protect-UagSecretString or
    Protect-UagSettingTable first.

    This is defence in depth, not a guarantee. The authoritative rule in this
    project is: never put a secret into a string that is going to be logged.
#>

# INI / user-data key names whose VALUE must never be shown.
# Matched case-insensitively against the whole key name.
function Get-UagSecretKeyPattern {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    # Deliberately broad. A false positive only costs readability of a log line.
    return '(?i)(password|passwd|pwd|secret|sharedsecret|bearertoken|token|privkey|privatekey|pfx|keystore|passphrase|credential|apikey|accesskey|clientsecret|communityname|settingsjson|encodedcredentials|userdata|user-data)'
}

function Protect-UagSecretString {
    <#
    .SYNOPSIS
        Replaces secret-looking values inside a free-form string with a placeholder.

    .DESCRIPTION
        Handles the two shapes that appear in this project's output:
          key=value            (INI lines and cloud-init user-data lines)
          "key": "value"       (JSON fragments)
        Also masks anything that looks like a PEM block or a long base64 blob.

        The function is intentionally conservative: when in doubt it redacts.

    .PARAMETER InputObject
        Text to sanitise. $null and empty strings are returned unchanged.

    .EXAMPLE
        'rootPassword=Sekret123' | Protect-UagSecretString
        rootPassword=***REDACTED***
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(ValueFromPipeline = $true)]
        [AllowNull()]
        [AllowEmptyString()]
        [string] $InputObject
    )

    process {
        if ([string]::IsNullOrEmpty($InputObject)) { return $InputObject }

        $pattern = Get-UagSecretKeyPattern
        $text = $InputObject

        # key=value  (INI, user-data, qm/ovftool style --prop:key=value)
        $text = [regex]::Replace(
            $text,
            "(?m)^(\s*(?:--prop:)?[A-Za-z0-9_#-]*$pattern[A-Za-z0-9_#-]*\s*=\s*).+$",
            '${1}***REDACTED***')

        # "key": "value" / "key":"value"
        $text = [regex]::Replace(
            $text,
            "(?i)(`"[A-Za-z0-9_-]*$pattern[A-Za-z0-9_-]*`"\s*:\s*)`"[^`"]*`"",
            '${1}"***REDACTED***"')

        # PEM private key blocks
        $text = [regex]::Replace(
            $text,
            '(?s)-----BEGIN [A-Z ]*PRIVATE KEY-----.*?-----END [A-Z ]*PRIVATE KEY-----',
            '-----BEGIN PRIVATE KEY-----***REDACTED***-----END PRIVATE KEY-----')

        # URLs carrying userinfo credentials. The userinfo itself may contain '@',
        # because an ovftool target looks like
        # vi://administrator@vsphere.local:PASSWORD@vcenter.example.com/DC1.
        $text = [regex]::Replace(
            $text,
            '(?i)([a-z][a-z0-9+.-]*://[^:/\s]+):([^@/\s]+)@',
            '${1}:***REDACTED***@')

        return $text
    }
}

function Protect-UagSettingTable {
    <#
    .SYNOPSIS
        Returns a copy of an ordered dictionary / hashtable with secret values masked.

    .DESCRIPTION
        Used when a key/value payload has to be shown to the operator (dry run output,
        effective-configuration diff, deployment state files).

    .PARAMETER Table
        Dictionary of setting name -> value.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory = $true)]
        [System.Collections.IDictionary] $Table
    )

    $pattern = Get-UagSecretKeyPattern
    $out = [ordered]@{}
    foreach ($key in $Table.Keys) {
        if ($key -match $pattern) {
            $out[[string]$key] = '***REDACTED***'
        }
        else {
            $out[[string]$key] = Protect-UagSecretString ([string]$Table[$key])
        }
    }
    return $out
}

# Keys whose NAME trips the secret classifier while their VALUE never carries a secret.
#
# The classifier is a regex over names, which is the right design for free text where
# only the name is known - and it over-matches. Enumerated against both vocabularies,
# 24 known keys match it and 16 of them are policy numbers, booleans, names or paths.
#
# Leaving them classified as secret is not merely untidy. Export-UagIni omits a
# secret-bearing key, so generating ten appliance files from a template silently dropped
# sshPasswordAccessEnabled and sshKeyAccessEnabled from every one of them - settings that
# decide whether SSH password login is enabled on a security appliance. The appliance
# then takes the UAG default, which may not be what the template said.
#
# The criterion for being on this list: the value is a number, a boolean, an identifier
# or a path, and cannot be the secret itself. A key that holds the secret - rootPassword,
# bearerToken, pemPrivKey, pfxCerts - is NOT here and never will be.
$script:UagNonSecretKeys = @(
    # Password and lockout policy: all numbers.
    'passwordPolicyMinLen', 'passwordPolicyMinClass', 'passwordPolicyDifok'
    'passwordPolicyUnlockTime', 'passwordPolicyFailedLockout'
    'adminPasswordPolicyMinLen', 'adminPasswordPolicyUnlockTime'
    'adminPasswordPolicyFailedLockoutCount'
    # Expiry, in days.
    'rootPasswordExpirationDays', 'adminPasswordExpirationDays'
    'monitoringUsersPasswordExpirationDays'
    # Booleans that decide how the appliance may be logged into.
    'sshPasswordAccessEnabled', 'sshKeyAccessEnabled'
    # Names and aliases, not the thing they name.
    'credentialProfileName', 'pfxCertAlias'
    # A path and a file mode.
    'userDataPath', 'userDataPermissions'
)

function Test-UagSecretKeyName {
    <#
    .SYNOPSIS
        True when a setting name is considered secret-bearing.

    .DESCRIPTION
        A regex over the name, which is all there is to go on when redacting free text.
        It deliberately over-matches, so the keys it catches that never hold a secret -
        policy numbers, booleans, names, paths - are listed by name in
        $script:UagNonSecretKeys and exempted here. See that list for why it is not
        optional.

    .LINK
        Test-UagSecretValue
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory = $true)]
        [string] $Name
    )

    # An indexed key is the same setting: pfxCerts1 is pfxCerts.
    $bare = $Name -replace '\d+$', ''
    foreach ($known in $script:UagNonSecretKeys) {
        if ($bare -eq $known -or $Name -eq $known) { return $false }
    }
    return [bool]($Name -match (Get-UagSecretKeyPattern))
}

function Test-UagSecretValue {
    <#
    .SYNOPSIS
        True when this setting actually holds a secret, as opposed to merely being named
        like one.

    .DESCRIPTION
        Test-UagSecretKeyName asks about the name alone, which is the right question when
        all you have is a name: a log line, a CSV header, a redaction pass over free text.

        When the value is in hand there is a second question worth asking, because
        'rootPassword=keepass:UAG Lab/uag-edge-01' is not a password. It is a pointer to
        one, and treating it as secret has real costs: Export-UagIni would drop it from
        every generated file, Get-UagEffectiveConfiguration would print ***REDACTED***
        where the operator needs to read the reference, and a CSV of per-appliance
        references - the thing that makes a ten-appliance batch stop sharing one password
        - would be refused outright.

        The asymmetry is deliberate and safe in the direction that matters. An unknown
        value under a secret-looking name is treated as a secret; only a value that
        parses as a reference is exempt, and a reference by construction contains no
        secret material.

    .PARAMETER Name
        The setting name.

    .PARAMETER Value
        The setting value.

    .EXAMPLE
        Test-UagSecretValue -Name rootPassword -Value 'hunter2'                   # true
    .EXAMPLE
        Test-UagSecretValue -Name rootPassword -Value 'keepass:Lab/uag-edge-01'   # false

    .LINK
        Test-UagSecretKeyName
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory = $true)] [string] $Name,
        [Parameter(Mandatory = $true)] [AllowEmptyString()] [AllowNull()] [string] $Value
    )

    if (-not (Test-UagSecretKeyName -Name $Name)) { return $false }

    # A second net under the name list: a value that is exactly 'true' or 'false' cannot
    # be a secret whatever its key is called. Numbers are deliberately NOT exempted here
    # - '123456' is a plausible password - which is why the policy keys are exempted by
    # name instead.
    if ($Value -in @('true', 'false', 'True', 'False', 'TRUE', 'FALSE')) { return $false }

    if (-not (Test-UagSecretReferenceSyntax -Value $Value)) { return $true }

    # Shape is not enough here, because the consequence of being wrong is writing a
    # password to a file. A password of the form 'Passw0rd:something' is reference-shaped
    # and is not a reference, so the scheme must name a provider that actually exists.
    #
    # Deliberately stricter than Get-UagSecretReference, which reports an unknown scheme
    # as a reference so that validation can say 'unknown secret provider' rather than
    # the much less useful 'not a reference'. Being strict there would cost a good error
    # message; being loose here would cost a secret.
    $scheme = $Value.Substring(0, $Value.IndexOf(':')).ToLowerInvariant()
    if ($script:UagSecretProviders.Contains($scheme)) { return $false }
    return $true
}
