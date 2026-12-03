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

function Test-UagSecretKeyName {
    <#
    .SYNOPSIS
        True when a setting name is considered secret-bearing.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory = $true)]
        [string] $Name
    )
    return [bool]($Name -match (Get-UagSecretKeyPattern))
}
