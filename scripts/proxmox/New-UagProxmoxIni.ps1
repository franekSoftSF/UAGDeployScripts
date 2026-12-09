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

    ONE, TWO OR THREE NICS
    ----------------------
    Give one -Ip per interface, eth0 first, and deploymentOption follows from how many
    you gave. eth0 is the interface the gateway and the Admin UI live on; eth1 and eth2
    carry management and backend traffic and have no gateway of their own.

    -Size picks the appliance size, which the vendor spells into deploymentOption as a
    suffix: Standard is 2 vCPU and 4 GB, Large is 4 vCPU and 16 GB, XL is 8 vCPU and
    32 GB. Import-UagProxmox.ps1 reads the same field and creates the VM to match, so
    the file and the hypervisor cannot disagree unless you override them by hand.

    Those numbers come from the vendor's own deployment script. Omnissa's published
    reference says Large is 8 GB; their code allocates 16 GB.

    Multi-NIC is covered by this project's tests but has not been run on real hardware.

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

    [Parameter(Mandatory)] [ValidateCount(1, 3)] [string[]] $Ip,
    [Parameter(Mandatory)] [ValidateCount(1, 3)] [string[]] $Netmask,
    [Parameter(Mandatory)] [string] $Gateway,
    [Parameter(Mandatory)] [string[]] $Dns,

    [ValidateCount(1, 3)] [string[]] $Bridge = @('vmbr0'),
    [ValidateCount(1, 3)] [int[]] $Vlan,

    [ValidateSet('Standard', 'Large', 'XL')] [string] $Size = 'Standard',

    [string] $HorizonUrl,
    [ValidateRange(8, 128)] [int] $AdminPasswordMinLength = 14,
    [switch] $Force
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# English output whatever the operator's Windows language is, so a transcript pasted
# into an issue reads the same for everyone. This process only, while it runs.
[System.Threading.Thread]::CurrentThread.CurrentUICulture = [System.Globalization.CultureInfo]::new('en-US')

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

if ($Ip.Count -ne $Netmask.Count) {
    throw "-Ip has $($Ip.Count) entries and -Netmask has $($Netmask.Count). Each interface needs both."
}
if ($PSBoundParameters.ContainsKey('Vlan') -and $Vlan.Count -gt $Ip.Count) {
    throw "-Vlan has $($Vlan.Count) entries but there are $($Ip.Count) interface(s)."
}
if ($Bridge.Count -ne 1 -and $Bridge.Count -ne $Ip.Count) {
    throw "-Bridge must name one bridge for every interface, or a single bridge for all of them. Got $($Bridge.Count) for $($Ip.Count) interface(s)."
}

$gatewayNumber = ConvertTo-AddressNumber -Value $Gateway -Field '-Gateway'
foreach ($resolver in $Dns) { $null = ConvertTo-AddressNumber -Value $resolver -Field '-Dns' }

$interfaces = @()
for ($i = 0; $i -lt $Ip.Count; $i++) {
    $ipNumber   = ConvertTo-AddressNumber -Value $Ip[$i]      -Field "-Ip[$i]"
    $maskNumber = ConvertTo-AddressNumber -Value $Netmask[$i] -Field "-Netmask[$i]"

    # A netmask is ones then zeros, so inverting it gives zeros then ones - a run of host
    # bits, which is one less than a power of two. Testing that (inverted + 1) clears
    # every bit of inverted catches 255.255.0.255 and the other interleaved masks here,
    # rather than leaving them to fail on the appliance.
    if ($maskNumber -eq 0) { throw "-Netmask[$i] 0.0.0.0 leaves no subnet." }
    $inverted = (-bnot $maskNumber) -band [uint32]::MaxValue
    if ((($inverted + 1) -band $inverted) -ne 0) {
        throw "-Netmask[$i] '$($Netmask[$i])' is not contiguous. A mask is all ones then all zeros, like 255.255.255.0."
    }

    $hostBits = $ipNumber -band $inverted
    if ($inverted -ne 0 -and $hostBits -eq 0) { throw "-Ip[$i] '$($Ip[$i])' is the network address of its subnet, not a host." }
    if ($inverted -ne 0 -and $hostBits -eq $inverted) { throw "-Ip[$i] '$($Ip[$i])' is the broadcast address of its subnet, not a host." }

    $prefix = [System.Convert]::ToString($maskNumber, 2).ToCharArray().Where({ $_ -eq '1' }).Count

    # Only eth0 carries the gateway. UAG takes one defaultGateway for the appliance, and
    # it has to be reachable from the interface that will use it.
    if ($i -eq 0) {
        if (($ipNumber -band $maskNumber) -ne ($gatewayNumber -band $maskNumber)) {
            throw @"
-Gateway '$Gateway' is not reachable from '$($Ip[0])' with netmask '$($Netmask[0])'.

They must share a subnet. With this mask the address sits in $(
    ([ipaddress]([uint32]($ipNumber -band $maskNumber))).IPAddressToString
)/$prefix, and the gateway is outside it. An appliance configured this way boots cleanly
and answers nothing, which is a slow failure to diagnose.
"@
        }
        if ($ipNumber -eq $gatewayNumber) { throw "-Ip[0] and -Gateway are both '$Gateway'." }
    }

    foreach ($seen in $interfaces) {
        if ($seen.Number -eq $ipNumber) { throw "-Ip has '$($Ip[$i])' twice." }
    }

    $bridgeForNic = if ($Bridge.Count -eq 1) { $Bridge[0] } else { $Bridge[$i] }
    if ($bridgeForNic -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,14}$') {
        throw "Bridge name '$bridgeForNic' for interface $i is not a plausible Proxmox bridge."
    }

    $vlanForNic = $null
    if ($PSBoundParameters.ContainsKey('Vlan') -and $i -lt $Vlan.Count -and $Vlan[$i] -gt 0) {
        if ($Vlan[$i] -lt 1 -or $Vlan[$i] -gt 4094) { throw "-Vlan[$i] $($Vlan[$i]) is outside 1-4094." }
        $vlanForNic = [int]$Vlan[$i]
    }

    $interfaces += [pscustomobject]@{
        Index = $i; Ip = $Ip[$i]; Netmask = $Netmask[$i]
        Number = $ipNumber; Prefix = $prefix
        Bridge = $bridgeForNic; Vlan = $vlanForNic
    }
}

$nicWord = switch ($interfaces.Count) { 1 { 'onenic' } 2 { 'twonic' } 3 { 'threenic' } }

# Suffix spelling follows the vendor: '-large' lowercase, '-XL' upper. Their parser
# lowercases before looking the size up, but their sample files are written this way and
# a file that matches theirs is easier to compare against.
$sizing = switch ($Size) {
    'Standard' { @{ Option = $nicWord;            Cores = 2; MemoryMb = 4096 } }
    'Large'    { @{ Option = "$nicWord-large";    Cores = 4; MemoryMb = 16384 } }
    'XL'       { @{ Option = "$nicWord-XL";       Cores = 8; MemoryMb = 32768 } }
}
$deploymentOption = $sizing.Option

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
& $add "# $Name - a UAG appliance for Proxmox VE."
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
& $add "# $($interfaces.Count) interface(s), $Size size: $($sizing.Cores) vCPU and $($sizing.MemoryMb) MB."
& $add '# Import-UagProxmox.ps1 reads this field and creates the VM to match.'
& $add "deploymentOption=$deploymentOption"
& $add ''
& $add '# STATICV4 only. An appliance that comes up on DHCP has ignored its seed, so the'
& $add '# importer treats a dynamic address as the symptom it is.'
foreach ($nic in $interfaces) {
    if ($nic.Index -gt 0) { & $add '' }
    & $add "ipMode$($nic.Index)=STATICV4"
    & $add "ip$($nic.Index)=$($nic.Ip)"
    & $add "netmask$($nic.Index)=$($nic.Netmask)"
}
& $add ''
& $add '# One gateway for the appliance, on eth0. The other interfaces reach their own'
& $add '# subnets directly and have no gateway of their own.'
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
    & $add "blastExternalUrl=https://$($interfaces[0].Ip):443"
    & $add "tunnelExternalUrl=https://$($interfaces[0].Ip):443"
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
foreach ($nic in $interfaces) {
    & $add "bridge$($nic.Index)=$($nic.Bridge)"
    if ($null -ne $nic.Vlan) {
        & $add "vlan$($nic.Index)=$($nic.Vlan)"
    }
    else {
        & $add "# vlan$($nic.Index)=<1-4094>   # uncomment for an 802.1Q tag; absent means untagged"
    }
}

& $add ''

$text = ($lines -join "`n")
[System.IO.File]::WriteAllText($resolved, $text, [System.Text.UTF8Encoding]::new($false))

Write-Host ''
Write-Host "  Wrote $resolved" -ForegroundColor Green
Write-Host ''
foreach ($nic in $interfaces) {
    $tag = if ($null -ne $nic.Vlan) { "$($nic.Bridge), VLAN $($nic.Vlan)" } else { "$($nic.Bridge), untagged" }
    Write-Host ("   {0,-14} {1}" -f "eth$($nic.Index)", "$($nic.Ip)/$($nic.Prefix) on $tag")
}
Write-Host ("   {0,-14} {1}" -f 'gateway', "$Gateway (via eth0)")
Write-Host ("   {0,-14} {1}" -f 'size', "$deploymentOption - $($sizing.Cores) vCPU, $($sizing.MemoryMb) MB")
Write-Host ("   {0,-14} {1}" -f 'dns', ($Dns -join ', '))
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
