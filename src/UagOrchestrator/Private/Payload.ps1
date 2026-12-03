<#
    Cloud-init (NoCloud) user-data payload builder.

    This is the single place where UAG settings are turned into the key/value payload
    the appliance reads on first boot. Three platforms consume the identical payload
    and differ only in how it is delivered:

      Nutanix AHV      guestCustomization.config.cloudInitScript.value (base64)
      Red Hat OpenShift cloudInitNoCloud secret referenced by the VirtualMachine
      Proxmox VE       NoCloud seed built from a cicustom 'user' snippet

    The key names, their order and the conditions under which each key is emitted are
    taken from the Omnissa uagdeploy bundle (uagdeployopenshift.ps1 and
    uagdeployntnx.ps1 for release 26.09.1). Nothing is invented here: a key this
    builder does not know about is only emitted when the operator explicitly opts in,
    and it is reported as unverified.

    Known divergence between the two vendor scripts, carried here as a setting:
      uagdeployopenshift.ps1 writes /var/lib/cloud/instances/user-data.txt  (plural)
      uagdeployntnx.ps1      writes /var/lib/cloud/instance/user-data.txt   (singular)
    The plural path is the default because that is the one verified to provision
    successfully in this project's Proxmox lab. Override it with
    [Orchestrator] userDataPath when a future release changes this.
#>

# Order and emission conditions mirror uagdeployopenshift.ps1 for release 26.09.1.
# 'Rule' controls when a key is emitted:
#   Present   - emit when the INI value is non-empty
#   TrueOnly  - emit only when the value is exactly 'true' (emitted as 'true')
#   FalseOnly - emit only when the value is exactly 'false' (emitted as 'false')
#   NotRoot   - emit only when the value is non-empty and not 'root'
$script:UagUserDataKeyOrder = @(
    @{ Name = 'DNS'; Rule = 'Present' }
    @{ Name = 'osLoginUsername'; Rule = 'NotRoot' }
    @{ Name = 'osMaxLoginLimit'; Rule = 'Present' }
    @{ Name = 'rootPasswordExpirationDays'; Rule = 'Present' }
    @{ Name = 'passwordPolicyMinLen'; Rule = 'Present' }
    @{ Name = 'passwordPolicyMinClass'; Rule = 'Present' }
    @{ Name = 'passwordPolicyDifok'; Rule = 'Present' }
    @{ Name = 'passwordPolicyUnlockTime'; Rule = 'Present' }
    @{ Name = 'passwordPolicyFailedLockout'; Rule = 'Present' }
    @{ Name = 'adminPasswordPolicyFailedLockoutCount'; Rule = 'Present' }
    @{ Name = 'adminPasswordPolicyMinLen'; Rule = 'Present' }
    @{ Name = 'adminPasswordPolicyUnlockTime'; Rule = 'Present' }
    @{ Name = 'adminSessionIdleTimeoutMinutes'; Rule = 'Present' }
    @{ Name = 'adminMaxConcurrentSessions'; Rule = 'Present' }
    @{ Name = 'rootSessionIdleTimeoutSeconds'; Rule = 'Present' }
    @{ Name = 'commandsFirstBoot'; Rule = 'Present' }
    @{ Name = 'commandsEveryBoot'; Rule = 'Present' }
    @{ Name = 'defaultGateway'; Rule = 'Present' }
    @{ Name = 'v6DefaultGateway'; Rule = 'Present' }
    @{ Name = 'forwardrules'; Rule = 'Present' }
    @{ Name = 'routes0'; Rule = 'Present' }
    @{ Name = 'routes1'; Rule = 'Present' }
    @{ Name = 'routes2'; Rule = 'Present' }
    @{ Name = 'policyRouteGateway0'; Rule = 'Present' }
    @{ Name = 'policyRouteGateway1'; Rule = 'Present' }
    @{ Name = 'policyRouteGateway2'; Rule = 'Present' }
    @{ Name = 'ceipEnabled'; Rule = 'TrueOnly' }
    @{ Name = 'dsComplianceOS'; Rule = 'TrueOnly' }
    @{ Name = 'tlsPortSharingEnabled'; Rule = 'TrueOnly' }
    @{ Name = 'sshEnabled'; Rule = 'TrueOnly' }
    @{ Name = 'sshPasswordAccessEnabled'; Rule = 'FalseOnly' }
    @{ Name = 'sshKeyAccessEnabled'; Rule = 'TrueOnly' }
    @{ Name = 'sshLoginBannerText'; Rule = 'Present' }
    @{ Name = 'sshInterface'; Rule = 'Present' }
    @{ Name = 'sshPort'; Rule = 'Present' }
    @{ Name = 'secureRandomSource'; Rule = 'Present' }
    # rootPassword and adminPassword are injected here by New-UagUserData.
    @{ Name = 'enabledAdvancedFeatures'; Rule = 'Present' }
    @{ Name = 'gatewaySpec'; Rule = 'Present' }
    @{ Name = 'configURL'; Rule = 'Present' }
    @{ Name = 'configKey'; Rule = 'Present' }
    @{ Name = 'configURLThumbprints'; Rule = 'Present' }
    @{ Name = 'configURLHttpProxy'; Rule = 'Present' }
    @{ Name = 'adminCsrSubject'; Rule = 'Present' }
    @{ Name = 'adminCsrSAN'; Rule = 'Present' }
    @{ Name = 'additionalDeploymentMetadata'; Rule = 'Present' }
    # Per-NIC keys and settingsJSON are appended last, in that order.
)

# [General] keys the vendor OVF/ovftool path supports but which no cloud-init vendor
# script emits. Emitting them on a cloud-init platform is unverified, so it requires
# an explicit opt-in and is always reported.
$script:UagUserDataUnverifiedKeys = @(
    'eth0CustomConfig', 'eth1CustomConfig', 'eth2CustomConfig'
    'v6ip0', 'v6ip1', 'v6ip2'
    'v6ipprefix0', 'v6ipprefix1', 'v6ipprefix2'
    'honorCipherOrder', 'requestTimeoutMsec', 'snmpEnabled'
)

function ConvertFrom-UagSecureString {
    <#
    .SYNOPSIS
        Converts a SecureString to a plain string for the shortest possible time.

    .DESCRIPTION
        Managed runtimes copy and move strings, so this is NOT secure erasure: the
        unmanaged BSTR is zeroed, but the resulting System.String stays on the managed
        heap until the garbage collector reclaims it. Callers must keep the plain value
        inside one short-lived scope and never log it.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true, Position = 0)]
        [System.Security.SecureString] $SecureString
    )

    $ptr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($SecureString)
    try {
        return [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr)
    }
    finally {
        [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr)
    }
}

function Get-UagNicCount {
    <#
    .SYNOPSIS
        Resolves deploymentOption to a NIC count (1, 2 or 3).

    .DESCRIPTION
        Accepts the vendor spellings: onenic, twonic, threenic, each optionally suffixed
        with -standard, -large, -xl, and the short forms onenic-L / twonic-L / threenic-L.
        Defaults to onenic when the key is absent, as the vendor does.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory = $true, Position = 0)]
        [AllowEmptyString()]
        [AllowNull()]
        [string] $DeploymentOption
    )

    if ([string]::IsNullOrWhiteSpace($DeploymentOption)) { return 1 }

    $normalised = $DeploymentOption.Trim().ToLowerInvariant()
    $normalised = switch ($normalised) {
        'onenic-l' { 'onenic-large' }
        'twonic-l' { 'twonic-large' }
        'threenic-l' { 'threenic-large' }
        default { $normalised }
    }

    if ($normalised -notmatch '^(one|two|three)nic(-(standard|large|xl))?$') {
        throw "Unsupported deploymentOption '$DeploymentOption'. Expected onenic, twonic or threenic, optionally suffixed with -standard, -large or -xl."
    }

    return @{ one = 1; two = 2; three = 3 }[$Matches[1]]
}

function Get-UagNetworkKey {
    <#
    .SYNOPSIS
        Builds the per-NIC ipModeN / ipN / netmaskN keys for a cloud-init payload.

    .DESCRIPTION
        Reproduces validateNicSettings from the vendor OpenShift and Nutanix scripts:
        only STATICV4 and DHCPV4 are handled, a static address must have a netmask, and
        a DHCP NIC emits ipModeN alone.

        IPv6 over a cloud-init seed is NOT emitted, because no vendor cloud-init script
        emits it. Set [Orchestrator] allowUnverifiedKeys=true to pass v6ip0/v6ipprefix0
        through anyway, at your own risk.

    .PARAMETER Configuration
        A Uag.Configuration.

    .PARAMETER NicCount
        Number of NICs, from Get-UagNicCount.

    .OUTPUTS
        An ordered dictionary of key -> value, plus warnings on the warning stream.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory = $true)]
        [PSTypeName('Uag.Configuration')] $Configuration,

        [Parameter(Mandatory = $true)]
        [ValidateRange(1, 3)]
        [int] $NicCount
    )

    $keys = [ordered]@{}

    for ($i = 0; $i -lt $NicCount; $i++) {
        $ipMode = Get-UagSetting -Configuration $Configuration -Section 'General' -Name "ipMode$i"
        $ip = Get-UagSetting -Configuration $Configuration -Section 'General' -Name "ip$i"
        $netmask = Get-UagSetting -Configuration $Configuration -Section 'General' -Name "netmask$i"
        $v6ip = Get-UagSetting -Configuration $Configuration -Section 'General' -Name "v6ip$i"

        if ($v6ip) {
            Write-Warning "[General] v6ip$i is set, but no Omnissa cloud-init deployment script sends IPv6 addresses in the seed. NIC $i will be configured for IPv4 only. Configure IPv6 in the Admin UI after first boot."
        }

        if (-not $ipMode) {
            $ipMode = if ($ip) { 'STATICV4' } else { 'DHCPV4' }
        }
        $ipMode = $ipMode.ToUpperInvariant()

        if ($ipMode -notin @('STATICV4', 'DHCPV4')) {
            throw "[General] ipMode$i='$ipMode' is not supported on a cloud-init platform. The Omnissa cloud-init scripts handle STATICV4 and DHCPV4 only. Use the vendor OVF/ovftool path (vSphere) for the other combinations."
        }

        if ($ipMode -eq 'STATICV4') {
            if (-not $ip) { throw "[General] ip$i is required when ipMode$i=STATICV4." }
            if (-not $netmask) { throw "[General] netmask$i is required when ipMode$i=STATICV4." }
            $keys["ipMode$i"] = $ipMode
            $keys["ip$i"] = $ip
            $keys["netmask$i"] = $netmask
        }
        else {
            $keys["ipMode$i"] = $ipMode
        }
    }

    return $keys
}

function Format-UagCloudConfig {
    <#
    .SYNOPSIS
        Wraps a key/value payload in the NoCloud #cloud-config document UAG expects.

    .DESCRIPTION
        Byte-for-byte compatible with createCloudInitPayload in the vendor scripts:
        a write_files entry with six-space indented content and no trailing newline
        inside the block. Blank payload lines are dropped, as the vendor does.

    .PARAMETER UserDataKey
        Ordered dictionary of key -> value.

    .PARAMETER UserDataPath
        In-appliance path of the key/value file.

    .PARAMETER Permissions
        Octal mode written into the write_files entry.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)]
        [System.Collections.IDictionary] $UserDataKey,

        [string] $UserDataPath = '/var/lib/cloud/instances/user-data.txt',

        [ValidatePattern('^0[0-7]{3}$')]
        [string] $Permissions = '0600'
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($key in $UserDataKey.Keys) {
        $value = [string]$UserDataKey[$key]
        if ([string]::IsNullOrWhiteSpace($value)) { continue }
        if ($value -match "[`r`n`0]") {
            throw "Value of '$key' contains a newline or NUL byte. The UAG key/value payload is strictly one line per setting, so this would silently corrupt the seed. Remove the line break."
        }
        $lines.Add("      $key=$value")
    }

    $sb = [System.Text.StringBuilder]::new()
    $null = $sb.Append("#cloud-config`n")
    $null = $sb.Append("write_files:`n")
    $null = $sb.Append("  - path: $UserDataPath`n")
    $null = $sb.Append("    content: |`n")
    $null = $sb.Append(($lines -join "`n"))
    $null = $sb.Append("`n    permissions: '$Permissions'`n")
    return $sb.ToString()
}

function Get-UagStringSha256 {
    <#
    .SYNOPSIS
        SHA-256 of a UTF-8 string, upper-case hex.
    .DESCRIPTION
        Used to fingerprint a generated payload so a redeployment can tell whether the
        seed actually changed, without logging the payload itself.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true, Position = 0)]
        [AllowEmptyString()]
        [string] $Value
    )

    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Value)
        return [System.BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '')
    }
    finally {
        $sha.Dispose()
    }
}
