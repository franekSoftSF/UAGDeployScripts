<#
.SYNOPSIS
    Writes the INI that Import-UagProxmox.ps1 and the Omnissa module both read.

.DESCRIPTION
    The companion to Import-UagProxmox.ps1. That tool needs an INI, because settingsJSON
    is mandatory on Proxmox and only the Omnissa module can build it - and that module
    reads an INI file, not parameters. This writes one that both of them accept.

    It checks the addresses before you spend an evening on a 6 GB upload: that each one
    parses, that the netmask is contiguous, and that the gateway is actually reachable
    from the address you gave. A gateway on the wrong side of the mask is the most common
    way to get an appliance that boots perfectly and answers nothing.

    WHAT IT DOES NOT WRITE
    ----------------------
    No passwords. They never belong in a file that sits on disk and gets copied around;
    Import-UagProxmox.ps1 prompts for them and sends them straight into the seed. This
    project's INI files are safe to keep in a repository, and that is deliberate.

    SINGLE NIC ONLY
    ---------------
    Import-UagProxmox.ps1 creates one interface, so this writes a onenic deployment.
    Multi-NIC on Proxmox is untested by this project and the importer cannot deploy it.

    EXPERIMENTAL. LAB ONLY. Proxmox VE is not a platform Omnissa lists as supported for
    Unified Access Gateway.

.PARAMETER Path
    Where to write the INI. Refuses to overwrite without -Force.

.PARAMETER Name
    The appliance name, which also becomes the VM name if you pass -Name to the importer.

.PARAMETER Ip
    The appliance's static IPv4 address. STATICV4 is the only mode written here: DHCP is
    what you get when the seed is ignored, so the importer treats it as a failure signal
    rather than a choice.

.PARAMETER Netmask
    Dotted-quad, e.g. 255.255.255.0. Must be contiguous.

.PARAMETER Gateway
    Must be inside the subnet that -Ip and -Netmask describe, or this refuses to write.

.PARAMETER Dns
    One or more resolvers, in order.

.PARAMETER Bridge
    The Proxmox bridge, recorded in [Proxmox] so the importer can read it instead of
    being told again on the command line. Defaults to vmbr0.

.PARAMETER Vlan
    Optional 802.1Q tag, 1-4094. Omit it for an access port on an untagged bridge, which
    is the common lab case. When given, the importer tags the NIC with it.

.PARAMETER HorizonUrl
    The Connection Server this appliance fronts, e.g. https://cs.lab.internal. Writes a
    [Horizon] edge service. Omit it and you get settingsJSON with no edge service, which
    is enough to finish first boot - you then add services in the Admin UI.

.PARAMETER AdminPasswordMinLength
    UAG rejects a shorter admin password than this during first boot, reporting only a
    policy violation. Saying it here makes the rejection happen at the prompt instead.

.PARAMETER Force
    Overwrite an existing file.

.EXAMPLE
    .\New-UagProxmoxIni.ps1 -Path .\lab.ini -Name uag-lab -Ip 192.168.1.220 `
        -Netmask 255.255.255.0 -Gateway 192.168.1.1 -Dns 192.168.1.1

    The smallest useful file: one NIC, untagged, no edge service.

.EXAMPLE
    .\New-UagProxmoxIni.ps1 -Path .\dmz.ini -Name uag-dmz -Ip 10.20.30.40 `
        -Netmask 255.255.255.0 -Gateway 10.20.30.1 -Dns 10.20.30.5,10.20.30.6 `
        -Vlan 130 -Bridge vmbr1 -HorizonUrl https://cs.corp.internal

    Tagged VLAN 130 on a second bridge, fronting a Connection Server.

.LINK
    Import-UagProxmox.ps1
#>

# After the help block, not before it: a #Requires statement ahead of comment-based help
# stops Get-Help finding it at all, which costs more than the earlier failure gains.
#Requires -Version 7.2
#Requires -PSEdition Core

[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $Path,
    [Parameter(Mandatory)] [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$')] [string] $Name,

    [Parameter(Mandatory)] [string] $Ip,
    [Parameter(Mandatory)] [string] $Netmask,
    [Parameter(Mandatory)] [string] $Gateway,
    [Parameter(Mandatory)] [string[]] $Dns,

    [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._-]{0,14}$')] [string] $Bridge = 'vmbr0',
    [ValidateRange(1, 4094)] [int] $Vlan,

    [string] $HorizonUrl,
    [ValidateRange(8, 128)] [int] $AdminPasswordMinLength = 14,
    [switch] $Force
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ===========================================================================
# Addresses
# ===========================================================================
function ConvertTo-AddressNumber {
    <#
        .SYNOPSIS
            A dotted quad as a UInt32, or a thrown error naming the field.
        .DESCRIPTION
            [ipaddress] accepts a great deal that is not a dotted quad - '10' parses as
            10.0.0.0, and '1.2.3' as 1.2.0.3 - so the four octets are checked by hand
            before anything is converted. Silently widening a typo into a valid-looking
            address is how you end up debugging the appliance instead of the input.
    #>
    param([string] $Value, [string] $Field)

    $parts = $Value -split '\.'
    if ($parts.Count -ne 4) { throw "$Field '$Value' is not a dotted quad like 192.168.1.10." }
    $number = [uint32]0
    foreach ($part in $parts) {
        if ($part -notmatch '^(0|[1-9][0-9]{0,2})$') { throw "$Field '$Value' has a part that is not a plain number: '$part'." }
        $octet = [int]$part
        if ($octet -gt 255) { throw "$Field '$Value' has a part above 255: '$part'." }
        $number = ($number -shl 8) -bor [uint32]$octet
    }
    return $number
}

$ipNumber      = ConvertTo-AddressNumber -Value $Ip      -Field '-Ip'
$maskNumber    = ConvertTo-AddressNumber -Value $Netmask -Field '-Netmask'
$gatewayNumber = ConvertTo-AddressNumber -Value $Gateway -Field '-Gateway'
foreach ($resolver in $Dns) { $null = ConvertTo-AddressNumber -Value $resolver -Field '-Dns' }

# A netmask is ones then zeros, so inverting it gives zeros then ones - a run of host
# bits, which is one less than a power of two. Testing that (inverted + 1) clears every
# bit of inverted catches 255.255.0.255 and the other interleaved masks here, rather
# than leaving them to fail on the appliance.
if ($maskNumber -eq 0) { throw '-Netmask 0.0.0.0 leaves no subnet.' }
$inverted = (-bnot $maskNumber) -band [uint32]::MaxValue
if ((($inverted + 1) -band $inverted) -ne 0) {
    throw "-Netmask '$Netmask' is not contiguous. A mask is all ones then all zeros, like 255.255.255.0."
}

if (($ipNumber -band $maskNumber) -ne ($gatewayNumber -band $maskNumber)) {
    throw @"
-Gateway '$Gateway' is not reachable from '$Ip' with netmask '$Netmask'.

They must share a subnet. With this mask the address sits in $(
    ([ipaddress]([uint32]($ipNumber -band $maskNumber))).IPAddressToString
)/$(
    [System.Convert]::ToString($maskNumber, 2).ToCharArray().Where({ $_ -eq '1' }).Count
), and the gateway is outside it. An appliance configured this way boots cleanly and
answers nothing, which is a slow failure to diagnose.
"@
}

if ($ipNumber -eq $gatewayNumber) { throw "-Ip and -Gateway are both '$Ip'." }

$hostBits = $ipNumber -band $inverted
if ($inverted -ne 0 -and $hostBits -eq 0) { throw "-Ip '$Ip' is the network address of its subnet, not a host." }
if ($inverted -ne 0 -and $hostBits -eq $inverted) { throw "-Ip '$Ip' is the broadcast address of its subnet, not a host." }

if ($HorizonUrl -and $HorizonUrl -notmatch '^https://') {
    throw "-HorizonUrl '$HorizonUrl' must start with https://. UAG will not proxy to a plaintext Connection Server."
}

# ===========================================================================
# The file
# ===========================================================================
# The two-argument overload ignores the base when -Path is already rooted, which
# Join-Path does not: it would cheerfully build C:\here\C:	here.
$resolved = [System.IO.Path]::GetFullPath($Path, (Get-Location).ProviderPath)
if ((Test-Path -LiteralPath $resolved) -and -not $Force) {
    throw "'$resolved' already exists. Pass -Force to overwrite it."
}

$lines = [System.Collections.Generic.List[string]]::new()
$add = { param([string] $Line) $lines.Add($Line) }

& $add '#'
& $add "# $Name - a single-NIC UAG appliance for Proxmox VE."
& $add "# Written by New-UagProxmoxIni.ps1 on $(Get-Date -Format 'yyyy-MM-dd HH:mm')."
& $add '#'
& $add '# Read by two things that do not agree about much:'
& $add '#'
& $add '#   the Omnissa uagdeploy module, which turns the vendor sections into settingsJSON'
& $add '#   Import-UagProxmox.ps1, which reads [General] for networking and [Proxmox] for the node'
& $add '#'
& $add '# No passwords here, by design. The importer prompts for them and puts them straight'
& $add '# into the cloud-init seed, so this file is safe to keep alongside your code.'
& $add '#'
& $add '# Deploy it with:'
& $add '#'
& $add "#   .\Import-UagProxmox.ps1 -SshTarget root@NODE -Vmid NNN -Name $Name ``"
& $add '#       -Image <path to the QCOW2> -IniFile <this file> -VendorBundle <extracted bundle>'
& $add '#'
& $add ''
& $add '[General]'
& $add ''
& $add "name=$Name"
& $add ''
& $add '# One interface. Import-UagProxmox.ps1 creates --net0 and nothing more.'
& $add 'deploymentOption=onenic'
& $add ''
& $add '# STATICV4 only. An appliance that comes up on DHCP has ignored its seed, so the'
& $add '# importer treats a dynamic address as the symptom it is.'
& $add 'ipMode0=STATICV4'
& $add "ip0=$Ip"
& $add "netmask0=$Netmask"
& $add ''
& $add "defaultGateway=$Gateway"
& $add "DNS=$($Dns -join ' ')"
& $add ''
& $add '# Console only. SSH onto the appliance is a separate decision from SSH to the node,'
& $add '# and this project does not turn it on for you.'
& $add 'sshEnabled=false'
& $add 'sshPasswordAccessEnabled=false'
& $add ''
& $add '# UAG refuses a weaker admin password during first boot, reporting only a policy'
& $add '# violation with no hint of the length. Stating it makes the refusal happen at the'
& $add '# prompt instead, where it can be acted on.'
& $add "adminPasswordPolicyMinLen=$AdminPasswordMinLength"

if ($HorizonUrl) {
    & $add ''
    & $add '[Horizon]'
    & $add ''
    & $add '# The Connection Server this appliance fronts.'
    & $add "proxyDestinationUrl=$HorizonUrl"
    & $add 'authMethods=sp-auth'
    & $add ''
    & $add '# Both tunnels terminate on this appliance, so they carry its own address. Change'
    & $add '# them to the name clients actually resolve once there is a certificate to match.'
    & $add "blastExternalUrl=https://${Ip}:443"
    & $add "tunnelExternalUrl=https://${Ip}:443"
    & $add ''
    & $add '# Empty means the backend certificate is not pinned. Acceptable in a lab, not'
    & $add '# beyond one: set a thumbprint, or give the appliance a CA it trusts.'
    & $add 'proxyDestinationUrlThumbprints='
}

& $add ''
& $add '[Proxmox]'
& $add ''
& $add '# Read by Import-UagProxmox.ps1, ignored by the Omnissa module. Command-line'
& $add '# arguments win over anything here.'
& $add "bridge=$Bridge"

if ($PSBoundParameters.ContainsKey('Vlan')) {
    & $add ''
    & $add '# 802.1Q tag for the NIC. Remove this line for an untagged access port.'
    & $add "vlan=$Vlan"
}
else {
    & $add ''
    & $add '# Untagged. For an 802.1Q trunk, add:  vlan=<1-4094>'
}

& $add ''

$text = ($lines -join "`n")
[System.IO.File]::WriteAllText($resolved, $text, [System.Text.UTF8Encoding]::new($false))

Write-Host ''
Write-Host "  Wrote $resolved" -ForegroundColor Green
Write-Host ''
Write-Host ("   {0,-14} {1}" -f 'appliance', "$Name at $Ip/$([System.Convert]::ToString($maskNumber, 2).ToCharArray().Where({ $_ -eq '1' }).Count) via $Gateway")
Write-Host ("   {0,-14} {1}" -f 'dns', ($Dns -join ', '))
if ($PSBoundParameters.ContainsKey('Vlan')) {
    Write-Host ("   {0,-14} {1}" -f 'network', "$Bridge, VLAN $Vlan")
}
else {
    Write-Host ("   {0,-14} {1}" -f 'network', "$Bridge, untagged")
}
if ($HorizonUrl) {
    Write-Host ("   {0,-14} {1}" -f 'horizon', $HorizonUrl)
}
else {
    Write-Host ("   {0,-14} {1}" -f 'horizon', 'none - settingsJSON will carry no edge service')
}
Write-Host ''
Write-Host '  Next, with the Omnissa bundle extracted somewhere:' -ForegroundColor DarkGray
Write-Host ''
Write-Host "    .\Import-UagProxmox.ps1 -SshTarget root@NODE -Vmid NNN -Name $Name ``" -ForegroundColor DarkGray
Write-Host "        -Image <QCOW2> -IniFile $Path -VendorBundle <bundle> -Start" -ForegroundColor DarkGray
Write-Host ''
