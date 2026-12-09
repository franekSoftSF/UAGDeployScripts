<#
.SYNOPSIS
    Imports a UAG appliance onto a Proxmox VE node. One file, no module, no vendor script.

.DESCRIPTION
    Everything the job needs, over ssh and scp, from one PowerShell 7 file you can copy
    anywhere. It does not import UagOrchestrator and it does not need the Omnissa
    uagdeploy bundle.

    What it does, in order:

        connect      ssh to the node, read its version
        preflight    storages, bridge, VMID, snippets content type, image, free space
        stage        scp the QCOW2 to the node, or reuse one already there
        seed         build the NoCloud cloud-init payload and place it as a snippet
        create       qm create, import the disk, attach the cloud-init drive
        verify       read 'qm config' back and refuse to start on any mismatch
        start        optional, with a wait for the Admin UI

    Nothing is created until preflight passes, and nothing is started until the
    configuration has been read back from the node.

    THE SMBIOS WORKAROUND, which is the whole reason this is not trivial
    --------------------------------------------------------------------
    On a generic KVM guest, UAG takes its AWS initialisation path and never reads the
    NoCloud seed: the appliance boots with no settings at all. Presenting
    'manufacturer=RedHat,product=OpenShift' through SMBIOS type 1 makes it take the
    KubeVirt/OpenShift path, which does read the seed.

    This is deliberate platform misidentification, for a lab. It must be set before the
    first boot of a never-booted disk, which is why this tool creates the VM stopped,
    verifies the configuration, and only then starts it.

    SETTINGSJSON IS NOT OPTIONAL
    ----------------------------
    Forcing the OpenShift path is what makes the appliance read the seed at all, and that
    path requires a settingsJSON key. Without it uag_sysconfig spins on

        openshiftenv -k settingsJSON

    at 100% CPU and never finishes first boot: no static address, no root password, no
    uag_supervisord. The appliance answers on DHCP and looks half-configured; it is stuck.

    So give -IniFile together with -VendorBundle, or supply -SettingsJson yourself. This
    tool will refuse to build a seed without one. -WithoutSettingsJson overrides the
    refusal and is only useful for inspecting what the seed would contain.

    Measured on UAG 26.09.1 against Proxmox VE 9.2.2.

    EXPERIMENTAL. LAB ONLY. Proxmox VE is not a platform Omnissa lists as supported for
    Unified Access Gateway. No vendor image or script is redistributed by this file.

.PARAMETER SshTarget
    The node, as user@host. Its host key must already be in known_hosts: this tool never
    disables host key checking, because the seed it uploads carries the root password.

.PARAMETER Vmid
    VMID to create. Refused if it already exists; this tool never overwrites a VM.

.PARAMETER Name
    Appliance name, 1-32 characters. Becomes the Proxmox VM name.

.PARAMETER Image
    The UAG QCOW2 on this machine, to upload. For Proxmox take the QCOW2 Omnissa
    publishes for Nutanix and OpenShift: it is the same disk.

.PARAMETER RemoteImage
    A QCOW2 already on the node. Use instead of -Image to skip the upload.

.PARAMETER Ip
    Appliance IPv4 address for NIC 0. Omit for DHCP.

.PARAMETER Netmask
    Netmask for NIC 0. Required with -Ip.

.PARAMETER Gateway
    Default gateway.

.PARAMETER Dns
    DNS servers, comma separated.

.PARAMETER Bridge
    Proxmox bridge for NIC 0, for example vmbr0.

.PARAMETER Vlan
    VLAN tag for NIC 0. Omitted means untagged.

.PARAMETER RootPassword
    Appliance root password, or the password for whatever [General] osLoginUsername
    names, since configuring one deactivates root. Prompted for when omitted, and the
    prompt says which account it means. Never an argument on a command
    line: see the note in the code.

.PARAMETER AdminPassword
    Admin UI password. Prompted for unless -NoAdminPassword.

.PARAMETER DiskStorage
    Storage for the appliance disk. Default local-lvm.

.PARAMETER SnippetStorage
    Storage holding the cloud-init snippet. Must have the 'snippets' content type.

.PARAMETER StagingDir
    Directory on the node for the uploaded image. Default /root/uag-images.

.PARAMETER IniFile
    A UAG INI file. Two uses, both optional:

      - its [General] section supplies networking defaults, which any parameter given on
        the command line overrides;
      - with -VendorBundle, its vendor sections - [Horizon], [WebReverseProxy1],
        [Airwatch], [SSLCert], [RADIUSAuth], [SecurIDAuth], [SAMLServiceProviderMetadata]
        and the rest - become settingsJSON.

    Parsed with the vendor's own rules, quirks included: 'key=' leaves the key unset, a
    repeated [Section] header resets that section, and ';' is not a comment.

.PARAMETER VendorBundle
    Folder holding the extracted Omnissa uagdeploy bundle, or uagdeploy.psm1 itself.

    Needed only for settingsJSON, and nothing else can build it. Edge services,
    certificates and authentication methods are far too many to reimplement, and a
    second unsupported code path for them would be worse than none. With -IniFile, the
    bundle is called in a child process and the JSON it returns is embedded byte for
    byte.

    No vendor code is redistributed by this file. The bundle is yours, under your own
    entitlement, and should match your image's UAG release.

.PARAMETER SettingsJson
    A settingsJSON you built elsewhere, used as-is instead of calling the bundle.

.PARAMETER Force
    Skip the confirmation before the VM is created. -WhatIf still works as it does
    anywhere else; this only silences the question.

.PARAMETER Check
    Run preflight and stop. Changes nothing, creates nothing.

.PARAMETER Start
    Start the VM after verification.

.PARAMETER Wait
    With -Start, wait for the Admin UI to answer.

.EXAMPLE
    .\Import-UagProxmox.ps1 -SshTarget root@pve-lab -Vmid 901 -Name uag-lab `
        -Image C:\images\uag-26.09.1.qcow2 `
        -Ip 192.0.2.20 -Netmask 255.255.255.0 -Gateway 192.0.2.1 -Dns 192.0.2.53 `
        -Bridge vmbr0 -Check

.EXAMPLE
    .\Import-UagProxmox.ps1 -SshTarget root@pve-lab -Vmid 901 -Name uag-lab `
        -Image C:\images\uag-26.09.1.qcow2 `
        -Ip 192.0.2.20 -Netmask 255.255.255.0 -Gateway 192.0.2.1 -Dns 192.0.2.53 `
        -Bridge vmbr0 -Start -Wait

.LINK
    https://github.com/franekSoftSF/UAGDeployScripts
#>

# After the help block, not before it: a #Requires statement ahead of comment-based help
# stops Get-Help finding it at all, so 'Get-Help .\Import-UagProxmox.ps1 -Full' would
# print the bare syntax instead of any of the above. Verified both ways.
#Requires -Version 7.2
#Requires -PSEdition Core

[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [Parameter(Mandatory = $true)] [string] $SshTarget,
    [Parameter(Mandatory = $true)] [ValidateRange(100, 999999999)] [int] $Vmid,
    [Parameter(Mandatory = $true)] [ValidateLength(1, 32)] [string] $Name,

    [string] $Image,
    [string] $RemoteImage,

    # One entry per NIC, eth0 first. UAG takes one, two or three; -Ip 10.0.0.5,10.1.0.5
    # is a twonic appliance. The gateway and resolvers are appliance-wide, not per-NIC.
    [ValidateCount(1, 3)] [string[]] $Ip,
    [ValidateCount(1, 3)] [string[]] $Netmask,
    [string] $Gateway,
    [string] $Dns,

    [ValidateCount(1, 3)] [string[]] $Bridge = @('vmbr0'),
    [ValidateCount(1, 3)] [int[]] $Vlan,

    [System.Security.SecureString] $RootPassword,
    [System.Security.SecureString] $AdminPassword,
    [switch] $NoAdminPassword,
    [switch] $Force,

    # Left unset, these follow the INI's deploymentOption: 2/4096 for a plain onenic,
    # 4/16384 for -large, 8/32768 for -XL. Giving either one wins over that.
    [ValidateRange(2, 64)] [int] $Cores,
    [ValidateRange(1, 8)] [int] $Sockets = 1,
    [ValidateRange(2048, 262144)] [int] $Memory,

    [string] $DiskStorage = 'local-lvm',
    [string] $SnippetStorage = 'local',
    [string] $StagingDir = '/root/uag-images',
    [int] $SshPort = 22,

    [string] $IniFile,
    [string] $VendorBundle,
    [string] $SettingsJson,
    [switch] $WithoutSettingsJson,

    # Hidden: this file re-invokes itself in a child process to call the Omnissa module,
    # which calls Exit and prompts for secrets. Keeping that in the same file is what
    # lets the tool stay a single file.
    [switch] $BuildSettingsJsonOnly,
    [string] $VendorModulePath,
    [string] $IniPath,
    [string] $OutPath,
    [switch] $NoSmbios,
    [switch] $Check,
    [switch] $Start,
    [switch] $Wait,
    [int] $WaitSeconds = 600
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0

# PowerShell localises its own prompts and errors - the ShouldProcess confirmation, the
# "term is not recognized" text - to the operator's Windows language. This tool's output
# gets pasted into issues and forum posts, where half a transcript in one language and
# half in another helps nobody. The script's own strings were always English; this makes
# the frame around them match. Affects this process only, while it runs.
[System.Threading.Thread]::CurrentThread.CurrentUICulture = [System.Globalization.CultureInfo]::new('en-US')

# A tool reports what went wrong, not where in itself it noticed. The detail is still
# available with -Verbose or by reading the script; what the operator needs first is the
# sentence. -ErrorAction and $ErrorView leave this alone.
trap {
    Write-Host ''
    Write-Host "  $($_.Exception.Message)" -ForegroundColor Red
    if ($script:Created.Count -gt 0) {
        Write-Host ''
        Write-Host '  This run had already created:' -ForegroundColor Yellow
        foreach ($item in $script:Created) { Write-Host "    $item" -ForegroundColor Yellow }
        Write-Host "  Remove it with: ssh $SshTarget qm destroy $Vmid --purge" -ForegroundColor DarkGray
    }
    Write-Host ''
    exit 1
}

$script:ToolVersion = '1.0.0'
$script:Smbios = 'manufacturer=RedHat,product=OpenShift'
$script:Created = [System.Collections.Generic.List[string]]::new()

# ===========================================================================
# The child-process mode that calls the Omnissa module
# ===========================================================================
# Handled before anything else: in this mode the script is a helper, not a deployment.
if ($BuildSettingsJsonOnly) {
    try {
        $modulePath = (Resolve-Path -LiteralPath $VendorModulePath -ErrorAction Stop).Path
        $iniResolved = (Resolve-Path -LiteralPath $IniPath -ErrorAction Stop).Path

        if ([System.IO.Path]::GetFileName($modulePath) -ne 'uagdeploy.psm1') {
            Write-Warning "Expected uagdeploy.psm1, got '$([System.IO.Path]::GetFileName($modulePath))'. Continuing; verify this is the Omnissa bundle for your UAG release."
        }

        Import-Module -Name $modulePath -Force -DisableNameChecking
        foreach ($required in @('ImportIni', 'GetJSONSettings')) {
            if (-not (Get-Command -Name $required -ErrorAction SilentlyContinue)) {
                throw "The vendor module did not provide '$required'. This is not a supported uagdeploy.psm1."
            }
        }

        $vendorSettings = ImportIni $iniResolved
        $json = GetJSONSettings $vendorSettings ''

        if ($json -is [array]) {
            # GetJSONSettings writes progress with Write-Host; take the JSON object only.
            $json = ($json | Where-Object { $_ -is [string] -and $_.TrimStart().StartsWith('{') } | Select-Object -Last 1)
        }
        if ([string]::IsNullOrWhiteSpace($json) -or -not $json.TrimStart().StartsWith('{')) {
            throw 'The vendor module did not return a JSON object. Its errors are above.'
        }

        [System.IO.File]::WriteAllText($OutPath, $json, [System.Text.UTF8Encoding]::new($false))
        Write-Host "settingsJSON built: $($json.Length) characters." -ForegroundColor Green
        exit 0
    }
    catch {
        Write-Host "settingsJSON generation failed: $($_.Exception.Message)" -ForegroundColor Red
        exit 2
    }
}

# ===========================================================================
# Output
# ===========================================================================
function Write-Step {
    param([string] $Text)
    Write-Host ''
    Write-Host "== $Text" -ForegroundColor Cyan
}

function Write-Check {
    param(
        [string] $Name,
        [ValidateSet('ok', 'warn', 'fail', 'skip')] [string] $State,
        [string] $Detail,
        [string] $Remedy
    )
    $colour = switch ($State) { 'ok' { 'Green' } 'warn' { 'Yellow' } 'fail' { 'Red' } default { 'DarkGray' } }
    Write-Host ("   [{0,-4}] {1,-22} {2}" -f $State, $Name, $Detail) -ForegroundColor $colour
    if ($Remedy) { Write-Host ("          -> {0}" -f $Remedy) -ForegroundColor $colour }
    if ($State -eq 'fail') { $script:Failures++ }
}
$script:Failures = 0

# ===========================================================================
# ssh and scp
# ===========================================================================
function ConvertTo-ShellArgument {
    <#
        ssh concatenates its command arguments and hands the result to the remote login
        shell, so every value from outside this script is quoted here. Single quotes with
        the '\'' escape are safe for any byte except NUL.
    #>
    param([Parameter(Mandatory = $true)] [AllowEmptyString()] [string] $Value)
    if ($Value -match "`0") { throw 'A remote argument contains a NUL byte and cannot be quoted safely.' }
    return "'" + ($Value -replace "'", "'\''") + "'"
}

function Get-SshOption {
    # StrictHostKeyChecking stays on, and there is no switch to turn it off. The seed
    # this tool uploads contains the appliance root password, so a man-in-the-middle on
    # the management network would read it. Record the host key first with ssh-keyscan
    # and check the fingerprint by hand.
    return @(
        '-o', 'StrictHostKeyChecking=yes'
        '-o', 'BatchMode=yes'
        '-o', 'NumberOfPasswordPrompts=0'
        '-o', 'ConnectTimeout=15'
    )
}

function Invoke-Node {
    <#
        Runs one command on the node. Arguments are quoted individually, never
        interpolated into a string.
    #>
    param(
        [Parameter(Mandatory = $true)] [string[]] $Argument,
        [int] $TimeoutSeconds = 120,
        [switch] $AllowFailure
    )

    $remote = ($Argument | ForEach-Object { ConvertTo-ShellArgument $_ }) -join ' '
    $sshArgs = @(Get-SshOption) + @('-p', [string]$SshPort, $SshTarget, '--', $remote)

    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = 'ssh'
    foreach ($a in $sshArgs) { $psi.ArgumentList.Add($a) }
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = $true
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true

    $process = [System.Diagnostics.Process]::new()
    $process.StartInfo = $psi
    try { $null = $process.Start() }
    catch [System.ComponentModel.Win32Exception] {
        throw "Could not run ssh. Install the OpenSSH client: Add-WindowsCapability -Online -Name OpenSSH.Client~~~~0.0.1.0"
    }

    $outTask = $process.StandardOutput.ReadToEndAsync()
    $errTask = $process.StandardError.ReadToEndAsync()
    $process.StandardInput.Close()

    $timedOut = $false
    if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
        $timedOut = $true
        try { $process.Kill($true) } catch { Write-Debug $_.Exception.Message }
        $null = $process.WaitForExit(5000)
    }

    $result = [pscustomobject]@{
        ExitCode = $(if ($timedOut) { -1 } else { $process.ExitCode })
        StdOut   = $outTask.GetAwaiter().GetResult()
        StdErr   = $errTask.GetAwaiter().GetResult()
        TimedOut = $timedOut
    }
    $process.Dispose()

    if (-not $AllowFailure -and $result.ExitCode -ne 0) {
        $detail = if ($result.StdErr) { $result.StdErr.Trim() } else { "exit code $($result.ExitCode)" }
        throw "Command failed on $SshTarget : $($Argument -join ' ')`n$detail"
    }
    return $result
}

function Copy-ToNode {
    param(
        [Parameter(Mandatory = $true)] [string] $LocalPath,
        [Parameter(Mandatory = $true)] [string] $RemotePath,
        [int] $TimeoutSeconds = 7200
    )

    $scpArgs = @(Get-SshOption) + @('-P', [string]$SshPort, $LocalPath, "${SshTarget}:$RemotePath")

    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = 'scp'
    foreach ($a in $scpArgs) { $psi.ArgumentList.Add($a) }
    $psi.UseShellExecute = $false
    $psi.RedirectStandardError = $true

    $process = [System.Diagnostics.Process]::new()
    $process.StartInfo = $psi
    $null = $process.Start()
    $errTask = $process.StandardError.ReadToEndAsync()
    if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
        try { $process.Kill($true) } catch { Write-Debug $_.Exception.Message }
        throw "scp did not finish within $TimeoutSeconds seconds."
    }
    $code = $process.ExitCode
    $errorText = $errTask.GetAwaiter().GetResult()
    $process.Dispose()

    if ($code -ne 0) { throw "scp failed (exit $code): $($errorText.Trim())" }
}

# ===========================================================================
# The cloud-init seed
# ===========================================================================
function ConvertFrom-SecureStringPlain {
    <#
        The one place a password becomes a string. It goes straight into the seed
        document and nowhere else: never into an argument, never into a log line.
        The unmanaged buffer is zeroed; the managed string cannot be, which is stated
        plainly rather than pretended otherwise.
    #>
    param([Parameter(Mandatory = $true)] [System.Security.SecureString] $Secure)
    $pointer = [System.IntPtr]::Zero
    try {
        $pointer = [System.Runtime.InteropServices.Marshal]::SecureStringToGlobalAllocUnicode($Secure)
        return [System.Runtime.InteropServices.Marshal]::PtrToStringUni($pointer)
    }
    finally {
        if ($pointer -ne [System.IntPtr]::Zero) {
            [System.Runtime.InteropServices.Marshal]::ZeroFreeGlobalAllocUnicode($pointer)
        }
    }
}

function New-CloudConfig {
    <#
        The NoCloud document UAG reads on first boot.

        Key order and the document shape follow the Omnissa uagdeploy bundle for release
        26.09.1 - six-space indented content, no trailing newline inside the block,
        permissions 0600. The appliance reads the file at
        /var/lib/cloud/instances/user-data.txt (plural 'instances', which is the path
        uagdeployopenshift.ps1 writes and the one verified to provision).
    #>
    param([Parameter(Mandatory = $true)] [System.Collections.Specialized.OrderedDictionary] $Setting)

    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($key in $Setting.Keys) {
        $value = [string]$Setting[$key]
        if ([string]::IsNullOrWhiteSpace($value)) { continue }
        if ($value -match "[`r`n`0]") {
            throw "The value of '$key' contains a line break. The UAG payload is one line per setting, so this would corrupt the seed."
        }
        $lines.Add("      $key=$value")
    }

    $sb = [System.Text.StringBuilder]::new()
    $null = $sb.Append("#cloud-config`n")
    $null = $sb.Append("write_files:`n")
    $null = $sb.Append("  - path: /var/lib/cloud/instances/user-data.txt`n")
    $null = $sb.Append("    content: |`n")
    $null = $sb.Append(($lines -join "`n"))
    $null = $sb.Append("`n    permissions: '0600'`n")
    return $sb.ToString()
}

# Order and emission conditions mirror uagdeployopenshift.ps1 for release 26.09.1,
# extracted from the bundle rather than written from memory. 'Rule' says when a key is
# sent at all:
#
#   Present    the INI value is non-empty
#   TrueOnly   the value is exactly 'true'  (the vendor omits the key otherwise)
#   FalseOnly  the value is exactly 'false' (likewise)
#   NotRoot    non-empty and not 'root'
#
# The rules are not decoration. sshEnabled=false must be ABSENT, not sent as 'false':
# sending it is a different instruction from omitting it.
$script:UagKeyOrder = @(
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
    # rootPassword and adminPassword go here, injected below.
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

# [General] keys this tool knows about but does not send: networking it builds itself,
# and 'name', which names the VM rather than anything inside the appliance. Listing them
# keeps them out of the "unknown key" warning, where they would be noise.
$script:UagHandledElsewhere = @(
    'name', 'deploymentOption', 'deploymentoption'
    'ip0', 'ip1', 'ip2', 'netmask0', 'netmask1', 'netmask2', 'netMask0', 'netMask1', 'netMask2'
    'ipMode0', 'ipMode1', 'ipMode2'
    'dns'
)

function Test-KeyEmitted {
    <#
        Whether a key goes into the payload, given its rule and the INI's value.
    #>
    param([string] $Rule, [string] $Value)

    if ([string]::IsNullOrWhiteSpace($Value)) { return $false }
    switch ($Rule) {
        'TrueOnly'  { return ($Value.Trim() -eq 'true') }
        'FalseOnly' { return ($Value.Trim() -eq 'false') }
        'NotRoot'   { return ($Value.Trim() -ne 'root') }
        default     { return $true }
    }
}

function New-UagSetting {
    <#
        The settings this tool sends, in the vendor's own order.

        Every [General] key the OpenShift path forwards is forwarded here too. An earlier
        version sent a hand-picked eight and silently dropped the rest, so an INI that
        said adminPasswordPolicyMinLen=14 or osLoginUsername=svcadmin got an appliance
        that had never heard of either.
    #>
    param(
        [string] $PlainRoot,
        [string] $PlainAdmin,
        [string] $SettingsJsonContent,
        $Ini,
        $Nic
    )

    $setting = [ordered]@{}

    foreach ($spec in $script:UagKeyOrder) {
        # The command line owns these two, because they can be given without an INI.
        $value = switch ($spec.Name) {
            'DNS' {
                if ($Dns) { ($Dns -split ',' | ForEach-Object { $_.Trim() }) -join ',' }
                else { Get-IniValue $Ini 'General' 'DNS' }
            }
            'defaultGateway' {
                if ($Gateway) { $Gateway } else { Get-IniValue $Ini 'General' 'defaultGateway' }
            }
            'sshPasswordAccessEnabled' {
                # Absent from the INI means off. Leaving password SSH to a default that
                # lives inside the appliance is not a choice worth making silently.
                $fromIni = Get-IniValue $Ini 'General' 'sshPasswordAccessEnabled'
                if ($fromIni) { $fromIni } else { 'false' }
            }
            default { Get-IniValue $Ini 'General' $spec.Name }
        }

        if (Test-KeyEmitted -Rule $spec.Rule -Value $value) { $setting[$spec.Name] = $value.Trim() }

        if ($spec.Name -eq 'secureRandomSource') {
            if ($PlainRoot) { $setting['rootPassword'] = $PlainRoot }
            if ($PlainAdmin) { $setting['adminPassword'] = $PlainAdmin }
        }
    }

    foreach ($nic in $Nic) {
        if ($nic.Ip) {
            $setting["ipMode$($nic.Index)"] = 'STATICV4'
            $setting["ip$($nic.Index)"] = $nic.Ip
            $setting["netmask$($nic.Index)"] = $nic.Netmask
        }
        else {
            $setting["ipMode$($nic.Index)"] = 'DHCPV4'
        }
    }

    if ($SettingsJsonContent) { $setting['settingsJSON'] = $SettingsJsonContent }
    return $setting
}

function Write-UnknownGeneralKey {
    <#
        Names the [General] keys that will not reach the appliance.

        A misspelt key is indistinguishable from an unsupported one in a file this tool
        merely reads, and both fail the same quiet way: the appliance boots without the
        setting and nothing says why. 'osloginname' instead of 'osLoginUsername' costs an
        afternoon when it is silent and a second when it is not.
    #>
    param($Ini)

    if (-not $Ini) { return }
    $general = Get-IniValue $Ini 'General' 'name'
    if ($null -eq $general -and -not $Ini.Contains('General')) { return }

    $known = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($spec in $script:UagKeyOrder) { $null = $known.Add($spec.Name) }
    foreach ($handled in $script:UagHandledElsewhere) { $null = $known.Add($handled) }

    $unknown = @($Ini['General'].Keys | Where-Object { -not $known.Contains($_) })
    if ($unknown.Count -eq 0) { return }

    Write-Check 'unknown keys' 'warn' "[General] has $($unknown.Count) key(s) this tool will not send: $($unknown -join ', ')." `
        'Check the spelling against the Omnissa [General] reference. They are being ignored, not applied.'
}

# ===========================================================================
# The INI, read exactly as the vendor reads it
# ===========================================================================
function Import-VendorIni {
    <#
        Parsing rules copied from ImportIni in uagdeploy.psm1, quirks included, because
        the vendor module parses the same file again and the two must agree about what
        it says:

          '#' at the start of a line is a comment; ';' is NOT
          'key=' with no value does not match, so the key stays unset
          a repeated [Section] header RESETS that section, losing what came before
          a value wrapped in double quotes is unwrapped and \" unescaped

        Reproducing the quirks is the point. A parser that was merely correct would
        disagree with the one that actually builds settingsJSON.
    #>
    param([Parameter(Mandatory = $true)] [string] $Path)

    $ini = [ordered]@{}
    $section = $null
    foreach ($line in (Get-Content -LiteralPath $Path)) {
        if ($line -match '^\s*#') { continue }
        if ($line -match '^\[(.+)\]$') {
            $section = $Matches[1]
            $ini[$section] = [ordered]@{}
            continue
        }
        if ($section -and $line -match '([A-Za-z0-9#_-]+)=(.+)') {
            $name = $Matches[1]
            $value = $Matches[2].Trim()
            if ($value.Length -ge 2 -and $value.StartsWith('"') -and $value.EndsWith('"')) {
                $value = $value.Substring(1, $value.Length - 2) -replace '\\"', '"'
            }
            $ini[$section][$name] = $value
        }
    }
    return $ini
}

function Get-IniValue {
    param($Ini, [string] $Section, [string] $Name)
    if (-not $Ini) { return $null }
    if (-not $Ini.Contains($Section)) { return $null }
    if (-not $Ini[$Section].Contains($Name)) { return $null }
    $value = [string]$Ini[$Section][$Name]
    if ([string]::IsNullOrWhiteSpace($value)) { return $null }
    return $value
}

# vCPU and memory per deploymentOption suffix, taken from $size_map in
# uagdeployntnx.ps1 (release 26.09.1) - the vendor's own code for a platform with no
# OVF to carry the sizing, which is exactly our situation.
#
# Note: Omnissa's published [General] reference says the -large options deploy
# "4 vCPU 8 GB RAM". Their deployment script allocates 17179869184 bytes, which is 16 GB.
# The code wins here, because the code is what runs.
$script:UagSizeMap = @{
    'standard' = @{ Cores = 2; MemoryMb = 4096 }
    'large'    = @{ Cores = 4; MemoryMb = 16384 }
    'xl'       = @{ Cores = 8; MemoryMb = 32768 }
}

function Get-UagSize {
    <#
        The size named by a deploymentOption suffix: onenic-large -> large, and anything
        without a suffix is standard. '-L' is the vendor's own alias for '-large'.
    #>
    param([string] $DeploymentOption)

    if ([string]::IsNullOrWhiteSpace($DeploymentOption)) { return 'standard' }
    $parts = $DeploymentOption.Trim().ToLowerInvariant() -split '-'
    if ($parts.Count -lt 2 -or -not $parts[1]) { return 'standard' }
    $suffix = $parts[1]
    if ($suffix -eq 'l') { $suffix = 'large' }
    if (-not $script:UagSizeMap.ContainsKey($suffix)) {
        throw "[General] deploymentOption='$DeploymentOption' has a size suffix this tool does not know: '$suffix'. Use -large or -XL."
    }
    return $suffix
}

function Resolve-UagNic {
    <#
        .SYNOPSIS
            One entry per interface, eth0 first, from the command line or the INI.
        .DESCRIPTION
            UAG deploys with one, two or three NICs. eth0 is the one the gateway lives on
            by convention; the others carry management and backend traffic and have no
            gateway of their own, which is why -Gateway stays a single value.

            Interface count comes from how many addresses were given. When the INI also
            states a deploymentOption, the two must agree: a threenic appliance with one
            address boots and then waits for interfaces that will never arrive, and that
            is a dull afternoon to spend.
    #>
    param(
        $Ini,
        [string[]] $IpArg,
        [string[]] $NetmaskArg,
        [string[]] $BridgeArg,
        [int[]] $VlanArg,
        [bool] $BridgeGiven,
        [bool] $VlanGiven
    )

    $ips = @()
    $masks = @()
    if ($IpArg) {
        $ips = @($IpArg)
        $masks = @($NetmaskArg)
    }
    else {
        for ($i = 0; $i -lt 3; $i++) {
            $address = Get-IniValue $Ini 'General' "ip$i"
            if (-not $address) { break }
            $ips += $address
            # The vendor's own sample files use both spellings.
            $mask = Get-IniValue $Ini 'General' "netmask$i"
            if (-not $mask) { $mask = Get-IniValue $Ini 'General' "netMask$i" }
            $masks += $mask
        }
    }

    if ($ips.Count -gt 0 -and $masks.Count -ne $ips.Count) {
        throw "Got $($ips.Count) address(es) but $($masks.Count) netmask(s). Each interface needs both."
    }

    $option = Get-IniValue $Ini 'General' 'deploymentOption'
    if (-not $option) { $option = Get-IniValue $Ini 'General' 'deploymentoption' }
    if ($option) {
        $expected = switch -Regex ($option.Trim().ToLowerInvariant()) {
            '^onenic'   { 1 }
            '^twonic'   { 2 }
            '^threenic' { 3 }
            default     { $null }
        }
        $actual = [Math]::Max($ips.Count, 1)
        if ($null -ne $expected -and $expected -ne $actual) {
            throw "[General] deploymentOption=$option describes $expected interface(s), but $actual address set(s) were given. Fix one or the other; they are both read."
        }
    }

    $count = [Math]::Max($ips.Count, 1)
    $nics = @()
    for ($i = 0; $i -lt $count; $i++) {
        # A single -Bridge covers every interface, which is the common case when the
        # interfaces differ only by VLAN. More than one must name them all.
        $bridge = $null
        if ($BridgeGiven) {
            if ($BridgeArg.Count -eq 1) { $bridge = $BridgeArg[0] }
            elseif ($i -lt $BridgeArg.Count) { $bridge = $BridgeArg[$i] }
            else { throw "-Bridge has $($BridgeArg.Count) entries but there are $count interfaces." }
        }
        if (-not $bridge) { $bridge = Get-IniValue $Ini 'Proxmox' "bridge$i" }
        if (-not $bridge -and $i -eq 0) { $bridge = Get-IniValue $Ini 'Proxmox' 'bridge' }
        if (-not $bridge) {
            if ($i -eq 0) { $bridge = 'vmbr0' }
            else { throw "No bridge for interface $i. Give -Bridge one entry per interface, or set [Proxmox] bridge$i." }
        }

        # VLAN is per interface and never broadcast: tagging an interface you did not
        # mean to tag severs it, and silence is the wrong default for that.
        $vlan = $null
        if ($VlanGiven -and $i -lt $VlanArg.Count -and $VlanArg[$i] -gt 0) { $vlan = [int]$VlanArg[$i] }
        if ($null -eq $vlan) {
            $fromIni = Get-IniValue $Ini 'Proxmox' "vlan$i"
            if (-not $fromIni -and $i -eq 0) { $fromIni = Get-IniValue $Ini 'Proxmox' 'vlan' }
            if ($fromIni) {
                $parsed = 0
                if (-not [int]::TryParse($fromIni, [ref] $parsed)) {
                    throw "[Proxmox] vlan$i='$fromIni' is not a number. Give a VLAN id between 1 and 4094, or remove the line."
                }
                $vlan = $parsed
            }
        }
        if ($null -ne $vlan -and ($vlan -lt 1 -or $vlan -gt 4094)) {
            throw "VLAN $vlan for interface $i is outside 1-4094."
        }

        $nics += [pscustomobject]@{
            Index   = $i
            Ip      = if ($i -lt $ips.Count) { $ips[$i] } else { $null }
            Netmask = if ($i -lt $masks.Count) { $masks[$i] } else { $null }
            Bridge  = $bridge
            Vlan    = $vlan
        }
    }
    return $nics
}

function Resolve-VendorModule {
    param([Parameter(Mandatory = $true)] [string] $BundlePath)

    if (-not (Test-Path -LiteralPath $BundlePath)) { throw "-VendorBundle '$BundlePath' does not exist." }
    $item = Get-Item -LiteralPath $BundlePath
    if (-not $item.PSIsContainer) { return $item.FullName }

    foreach ($candidate in @(
            (Join-Path $item.FullName 'uagdeploy.psm1'),
            (Join-Path $item.FullName 'uagdeploy/uagdeploy.psm1'))) {
        if (Test-Path -LiteralPath $candidate) { return (Resolve-Path -LiteralPath $candidate).Path }
    }
    throw "No uagdeploy.psm1 under '$BundlePath'. Point -VendorBundle at the folder you extracted the Omnissa zip into."
}

# Keys whose value is a FILE the Omnissa module opens. It checks them itself, but only
# once it is already running, and it reports the failure by calling Exit - so a missing
# certificate surfaces after the image is staged rather than before.
$script:UagIniFileKeys = @(
    'pemCerts', 'pemPrivKey', 'pfxCerts'
    'encodedCredentialsFile', 'metadataXmlFile'
    'mqttClientCertCertPem', 'mqttClientCertKeyPem', 'mqttServerCACertPem'
    'syslogServerCACertPem', 'syslogClientCertPemV2', 'syslogClientCertKeyPemV2'
    'wazuhAgentCertificate', 'wazuhAgentKey', 'wazuhServerCACertificate'
)

# Sections whose integration account password the module asks for at the console. Naming
# them up front means the operator knows what is coming before a 6 GB upload, instead of
# discovering it when a prompt appears mid-run.
$script:UagPromptingSection = [ordered]@{
    'Airwatch'                       = 'Workspace ONE API server password'
    'AirwatchSecureEmailGateway'     = 'Secure Email Gateway API password'
    'AirWatchContentGateway'         = 'Content Gateway API password'
    'RADIUSAuth'                     = 'RADIUS shared secret'
    'SecurIDAuth'                    = 'RSA SecurID node secret'
    'SnmpSettings'                   = 'SNMP community name or SNMPv3 password'
}

function Test-UagIniReference {
    <#
        .SYNOPSIS
            Checks the files an INI points at, and says which prompts to expect.
        .DESCRIPTION
            Paths are resolved the way the Omnissa module resolves them: relative to the
            directory holding the INI, which is where its own samples keep certificates.
    #>
    param($Ini, [Parameter(Mandatory = $true)] [string] $IniFilePath)

    if (-not $Ini) { return }
    $base = Split-Path -Parent ([System.IO.Path]::GetFullPath($IniFilePath))

    $missing = [System.Collections.Generic.List[string]]::new()
    $found = [System.Collections.Generic.List[string]]::new()

    foreach ($sectionName in $Ini.Keys) {
        foreach ($key in $script:UagIniFileKeys) {
            $value = Get-IniValue $Ini $sectionName $key
            if (-not $value) { continue }
            $full = if ([System.IO.Path]::IsPathRooted($value)) { $value } else { Join-Path $base $value }
            if (Test-Path -LiteralPath $full -PathType Leaf) { $found.Add("[$sectionName] $key") }
            else { $missing.Add("[$sectionName] $key = '$value'") }
        }
    }

    if ($missing.Count -gt 0) {
        Write-Check 'ini files' 'fail' "$($missing.Count) file(s) the INI points at are not there: $($missing -join '; ')." `
            "Paths are relative to $base, which is where the vendor's samples keep them."
    }
    elseif ($found.Count -gt 0) {
        Write-Check 'ini files' 'ok' "$($found.Count) referenced file(s) present: $($found -join ', ')."
    }

    $prompts = [System.Collections.Generic.List[string]]::new()
    foreach ($entry in $script:UagPromptingSection.GetEnumerator()) {
        if ($Ini.Contains($entry.Key)) { $prompts.Add($entry.Value) }
    }
    if ($prompts.Count -gt 0) {
        Write-Check 'prompts' 'warn' "the Omnissa module will ask for: $($prompts -join '; ')." `
            'Have them ready. They are typed at its prompt and never appear on a command line.'
    }
}

function New-SettingsJson {
    <#
        Builds settingsJSON by calling the Omnissa module in a CHILD PROCESS.

        Two reasons it cannot run in this one:

          1. The vendor module calls Exit on a validation failure. In-process that would
             kill this script in the middle of a deployment.
          2. It prompts for edge-service secrets - API passwords, RADIUS shared secrets,
             PFX passphrases. The child inherits this console so the prompts work, and
             the JSON comes back through a file in a restricted directory rather than a
             pipe this script would have to buffer.

        The child is this same file, re-invoked, so the tool stays one file with no
        helper to copy beside it.
    #>
    param(
        [Parameter(Mandatory = $true)] [string] $VendorModuleFile,
        [Parameter(Mandatory = $true)] [string] $IniFilePath
    )

    $directory = Join-Path ([System.IO.Path]::GetTempPath()) ("uag-sj-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $directory -Force
    if (-not $IsWindows) { & chmod 700 $directory }
    $outFile = Join-Path $directory 'settings.json'

    try {
        $pwshPath = (Get-Process -Id $PID).Path
        if (-not $pwshPath) { $pwshPath = 'pwsh' }

        Write-Host '   calling the Omnissa module; answer any prompt it shows.' -ForegroundColor DarkGray
        # The vendor module does Test-Path on the bare value of pemCerts, pfxCerts and
        # friends, so a relative path in the INI is resolved against the child's working
        # directory. The vendor's own samples put the certificates beside the INI, so
        # that is where the child starts - not wherever the operator happened to be.
        $iniDirectory = Split-Path -Parent ([System.IO.Path]::GetFullPath($IniFilePath))

        $child = Start-Process -FilePath $pwshPath -NoNewWindow -Wait -PassThru -WorkingDirectory $iniDirectory -ArgumentList @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath,
            '-BuildSettingsJsonOnly',
            '-SshTarget', 'unused', '-Vmid', '100', '-Name', 'unused',
            '-VendorModulePath', $VendorModuleFile,
            '-IniPath', $IniFilePath,
            '-OutPath', $outFile)

        if ($child.ExitCode -ne 0) {
            throw "The Omnissa module did not produce settingsJSON (exit $($child.ExitCode)). Its own output is above."
        }
        if (-not (Test-Path -LiteralPath $outFile)) {
            throw 'The Omnissa module reported success but wrote no settingsJSON.'
        }

        # Byte for byte: UAG parses the vendor's escaping exactly as produced, so this is
        # never normalised, re-indented or re-serialised.
        return (Get-Content -LiteralPath $outFile -Raw).Trim()
    }
    finally {
        Remove-Item -LiteralPath $directory -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# ===========================================================================
# Banner
# ===========================================================================
Write-Host ''
Write-Host "  Import-UagProxmox $script:ToolVersion" -ForegroundColor Cyan
Write-Host '  Community tool. Not an Omnissa product, not officially supported.' -ForegroundColor DarkYellow
Write-Host '  Proxmox VE is not a platform Omnissa lists as supported for UAG. Lab use.' -ForegroundColor DarkYellow

# ---- the INI, if there is one --------------------------------------------
# Read first, so its [General] values can stand in for parameters that were not given.
# Anything passed on the command line wins: overriding a file for one run should not
# mean editing the file.
$ini = $null
$vendorModuleFile = $null

# Resolved below into one entry per interface: Index, Ip, Netmask, Bridge, Vlan.
# Everything downstream - preflight, qm create, the payload, the verification - walks
# this list, so single-NIC and three-NIC differ only in its length.
$script:Nic = @()
$script:BridgeGiven = $PSBoundParameters.ContainsKey('Bridge')
$script:VlanGiven = $PSBoundParameters.ContainsKey('Vlan')

if ($IniFile) {
    if (-not (Test-Path -LiteralPath $IniFile)) { throw "-IniFile '$IniFile' was not found." }
    $IniFile = (Resolve-Path -LiteralPath $IniFile).Path
    $ini = Import-VendorIni -Path $IniFile
    Write-Host "  Reading $([System.IO.Path]::GetFileName($IniFile)): $($ini.Count) section(s)." -ForegroundColor DarkGray

    # Addresses are NOT read here: Resolve-UagNic reads ip0..ip2 below, and filling $Ip
    # from ip0 would make the INI indistinguishable from a command-line argument, so a
    # twonic file would quietly deploy one interface.
    if (-not $Gateway) { $Gateway = Get-IniValue $ini 'General' 'defaultGateway' }
    if (-not $Dns) {
        # The vendor accepts either spelling and so does this.
        $Dns = Get-IniValue $ini 'General' 'DNS'
        if (-not $Dns) { $Dns = Get-IniValue $ini 'General' 'dns' }
    }

}

# ===========================================================================
# The interfaces
# ===========================================================================
# Splatted rather than continued across lines: a backtick at a line end is one
# keystroke away from being a literal backtick, and then every argument after it
# becomes its own statement.
$nicArgs = @{
    Ini          = $ini
    IpArg        = $Ip
    NetmaskArg   = $Netmask
    BridgeArg    = $Bridge
    VlanArg      = $Vlan
    BridgeGiven  = $script:BridgeGiven
    VlanGiven    = $script:VlanGiven
}
$script:Nic = @(Resolve-UagNic @nicArgs)

# ---- how big ----
$deploymentOption = Get-IniValue $ini 'General' 'deploymentOption'
if (-not $deploymentOption) { $deploymentOption = Get-IniValue $ini 'General' 'deploymentoption' }
$uagSize = Get-UagSize -DeploymentOption $deploymentOption
$sized = $script:UagSizeMap[$uagSize]

if (-not $PSBoundParameters.ContainsKey('Cores')) { $Cores = $sized.Cores }
if (-not $PSBoundParameters.ContainsKey('Memory')) { $Memory = $sized.MemoryMb }

$sizeNote = if ($deploymentOption) { "deploymentOption=$deploymentOption" } else { 'no deploymentOption; assuming standard' }
Write-Host "  Sizing: $uagSize - $Cores vCPU, $Memory MB ($sizeNote)." -ForegroundColor DarkGray
if ($PSBoundParameters.ContainsKey('Cores') -and $Cores -lt $sized.Cores) {
    Write-Warning "-Cores $Cores is below the $($sized.Cores) that '$deploymentOption' expects. UAG sizes its own workers from the appliance it was told it is."
}
if ($PSBoundParameters.ContainsKey('Memory') -and $Memory -lt $sized.MemoryMb) {
    Write-Warning "-Memory $Memory MB is below the $($sized.MemoryMb) MB that '$deploymentOption' expects."
}

if ($VendorBundle) {
    $vendorModuleFile = Resolve-VendorModule -BundlePath $VendorBundle
    if (-not $IniFile) {
        throw '-VendorBundle needs -IniFile: the Omnissa module builds settingsJSON by reading an INI file, not parameters.'
    }
    if ($SettingsJson) {
        throw 'Give -VendorBundle or -SettingsJson, not both: one builds the JSON, the other supplies one already built.'
    }
    Write-Host "  settingsJSON will be built by $vendorModuleFile" -ForegroundColor DarkGray
}

# ---- argument sanity, before anything is contacted ------------------------
if (-not $Image -and -not $RemoteImage) {
    throw 'Give -Image (a QCOW2 on this machine, to upload) or -RemoteImage (one already on the node).'
}
if ($Image -and $RemoteImage) {
    throw 'Give -Image or -RemoteImage, not both.'
}
if ($Image) {
    if (-not (Test-Path -LiteralPath $Image)) { throw "Image '$Image' was not found." }
    $Image = (Resolve-Path -LiteralPath $Image).Path
    if ([System.IO.Path]::GetExtension($Image).ToLowerInvariant() -ne '.qcow2') {
        throw "'$Image' is not a .qcow2. For Proxmox take the QCOW2 Omnissa publishes for Nutanix and OpenShift: it is the same disk."
    }
}
if ($Ip -and -not $Netmask) { throw '-Ip needs -Netmask, one per address.' }
if ($Netmask -and -not $Ip) { throw '-Netmask without -Ip does nothing. Omit both for DHCP.' }
if ($Ip -and $Netmask -and $Ip.Count -ne $Netmask.Count) {
    throw "-Ip has $($Ip.Count) entries and -Netmask has $($Netmask.Count). Each interface needs both."
}
if ($Ip -and -not $Gateway) {
    Write-Warning 'A static address with no -Gateway leaves the appliance unable to reach anything off its own subnet.'
}
if ($SettingsJson) {
    if (-not (Test-Path -LiteralPath $SettingsJson)) { throw "-SettingsJson '$SettingsJson' was not found." }
    $SettingsJson = (Resolve-Path -LiteralPath $SettingsJson).Path
}

# ===========================================================================
# 1. Connect
# ===========================================================================
Write-Step 'Connect'
$version = Invoke-Node -Argument @('pveversion')
$nodeName = (Invoke-Node -Argument @('hostname')).StdOut.Trim()
Write-Check 'ssh' 'ok' "$SshTarget ($nodeName)"
Write-Check 'proxmox' 'ok' $version.StdOut.Trim()

# ===========================================================================
# 2. Preflight
# ===========================================================================
Write-Step 'Preflight'

# ---- VMID free ----
$existing = Invoke-Node -Argument @('qm', 'config', [string]$Vmid) -AllowFailure
if ($existing.ExitCode -eq 0) {
    Write-Check 'vmid' 'fail' "VMID $Vmid already exists on $nodeName." 'This tool never overwrites a VM. Choose another VMID.'
}
else {
    Write-Check 'vmid' 'ok' "$Vmid is free."
}

# ---- storages ----
# 'pvesm status' columns are Name, Type, Status, Total, Used, Available, %.
$storageState = @{}
foreach ($line in ((Invoke-Node -Argument @('pvesm', 'status')).StdOut -split "`r?`n" | Select-Object -Skip 1)) {
    $fields = @($line -split '\s+' | Where-Object { $_ })
    if ($fields.Count -ge 3) {
        $storageState[$fields[0]] = [pscustomobject]@{ Type = $fields[1]; Status = $fields[2] }
    }
}

# /etc/pve/storage.cfg, parsed once into sections, because three separate greps over it
# is how the snippet directory came to be read from whichever section happened to carry
# the first 'path' line.
$cfg = (Invoke-Node -Argument @('cat', '/etc/pve/storage.cfg')).StdOut
$storageConfig = @{}
$currentName = $null
foreach ($line in ($cfg -split "`r?`n")) {
    if ($line -match '^(\S+):\s*(\S+)\s*$') {
        $currentName = $Matches[2]
        $storageConfig[$currentName] = [pscustomobject]@{ Type = $Matches[1]; Path = $null; Content = $null }
        continue
    }
    if (-not $currentName) { continue }
    if ($line -match '^\s+path\s+(\S+)\s*$') { $storageConfig[$currentName].Path = $Matches[1] }
    if ($line -match '^\s+content\s+(.+)$') { $storageConfig[$currentName].Content = $Matches[1].Trim() }
}

foreach ($pair in @(@{ N = 'disk storage'; S = $DiskStorage }, @{ N = 'snippet storage'; S = $SnippetStorage })) {
    if (-not $storageState.ContainsKey($pair.S)) {
        Write-Check $pair.N 'fail' "'$($pair.S)' is not a storage on $nodeName." `
            "Storages found: $(($storageState.Keys | Sort-Object) -join ', ')"
        continue
    }

    $state = $storageState[$pair.S]
    if ($state.Status -eq 'active') {
        Write-Check $pair.N 'ok' "'$($pair.S)' is active ($($state.Type))."
    }
    else {
        # A storage that exists but is not active fails later, deep inside qm, with a
        # message about the volume rather than about the storage.
        Write-Check $pair.N 'fail' "'$($pair.S)' exists ($($state.Type)) but its status is '$($state.Status)'." `
            "On the node: pvesm status, and bring it up before deploying."
    }
}

# ---- the snippets content type, which is the usual first failure ----
$snippetEntry = $storageConfig[$SnippetStorage]
$snippetContent = if ($snippetEntry) { $snippetEntry.Content } else { $null }
if ($snippetContent -and ($snippetContent -split ',' | ForEach-Object { $_.Trim() }) -contains 'snippets') {
    Write-Check 'snippets' 'ok' "'$SnippetStorage' accepts snippets."
}
else {
    # The existing content types are preserved: 'pvesm set --content snippets' alone
    # would REPLACE them and take iso and backup off that storage.
    $merged = if ($snippetContent) { "$snippetContent,snippets" } else { 'snippets' }
    Write-Check 'snippets' 'fail' "'$SnippetStorage' does not accept the 'snippets' content type." `
        "On the node: pvesm set $SnippetStorage --content $merged"
}

# ---- files the INI points at, and the prompts it implies ----
if ($ini) { Test-UagIniReference -Ini $ini -IniFilePath $IniFile }

# ---- bridge ----
$bridges = @((Invoke-Node -Argument @('sh', '-c', "ls /sys/class/net | grep -E '^vmbr'")).StdOut -split "`r?`n" | Where-Object { $_ })
$wantedBridges = @($script:Nic | ForEach-Object { $_.Bridge } | Select-Object -Unique)
$missingBridges = @($wantedBridges | Where-Object { $_ -notin $bridges })
if ($missingBridges.Count -eq 0) {
    Write-Check 'bridge' 'ok' "$($wantedBridges -join ', ') exist$(if ($wantedBridges.Count -eq 1) { 's' })."
}
else {
    Write-Check 'bridge' 'fail' "$($missingBridges -join ', ') not a bridge on $nodeName." "Bridges found: $($bridges -join ', ')"
}

# ---- the image ----
$stagedPath = $RemoteImage
if ($Image) {
    $stagedPath = "$StagingDir/$([System.IO.Path]::GetFileName($Image))"
    $localSize = (Get-Item -LiteralPath $Image).Length
    Write-Check 'image (local)' 'ok' "$([System.IO.Path]::GetFileName($Image)), $([math]::Round($localSize / 1GB, 2)) GB"

    # The extension is a claim; the first four bytes are evidence. A renamed .ova or a
    # half-finished download would otherwise be found out after uploading gigabytes of
    # it, by 'qm set --import-from' failing with something about the image format.
    $header = [byte[]]::new(8)
    $stream = [System.IO.File]::OpenRead($Image)
    try { $null = $stream.Read($header, 0, 8) } finally { $stream.Dispose() }

    if ($header[0] -eq 0x51 -and $header[1] -eq 0x46 -and $header[2] -eq 0x49 -and $header[3] -eq 0xFB) {
        Write-Check 'image format' 'ok' "QCOW2 version $([int]$header[7])."
    }
    else {
        $seen = [System.Text.Encoding]::ASCII.GetString($header[0..3]) -replace '[^\x20-\x7E]', '.'
        Write-Check 'image format' 'fail' "'$([System.IO.Path]::GetFileName($Image))' does not start with the QCOW2 magic (reads '$seen')." `
            'Take the .qcow2 Omnissa publishes for Nutanix and OpenShift. A .ova renamed to .qcow2 is not one.'
    }
}

$remoteStat = Invoke-Node -Argument @('stat', '-c', '%s', $stagedPath) -AllowFailure
$imageOnNode = ($remoteStat.ExitCode -eq 0)
if ($imageOnNode) {
    $remoteSize = [int64]$remoteStat.StdOut.Trim()
    Write-Check 'image (node)' 'ok' "$stagedPath is already there ($([math]::Round($remoteSize / 1GB, 2)) GB)."
}
elseif ($RemoteImage) {
    Write-Check 'image (node)' 'fail' "'$RemoteImage' is not on $nodeName." 'Check the path, or use -Image to upload one.'
}
else {
    Write-Check 'image (node)' 'skip' "Will upload to $stagedPath."
}

# ---- free space, when something is to be uploaded ----
if ($Image -and -not $imageOnNode) {
    # The staging directory is usually created later in the run, so asking df about it
    # fails and the check quietly does not happen - which is how 6 GB gets uploaded to a
    # node with no room for it. Walk up to a directory that exists.
    $probe = $StagingDir
    while ($probe -and $probe -ne '/' -and (Invoke-Node -Argument @('test', '-d', $probe) -AllowFailure).ExitCode -ne 0) {
        $parent = $probe.TrimEnd('/')
        $parent = $parent.Substring(0, [Math]::Max(1, $parent.LastIndexOf('/')))
        if ($parent -eq $probe) { break }
        $probe = $parent
    }

    $freeRaw = (Invoke-Node -Argument @('df', '--output=avail', '-B1', $probe) -AllowFailure)
    if ($freeRaw.ExitCode -ne 0) {
        Write-Check 'free space' 'warn' "Could not read free space for '$StagingDir'." 'Check it on the node before uploading several gigabytes.'
    }
    else {
        $free = [int64](($freeRaw.StdOut -split "`r?`n" | Where-Object { $_ -match '^\d+$' } | Select-Object -First 1))
        $where = if ($probe -eq $StagingDir) { $StagingDir } else { "$probe (which will hold $StagingDir)" }
        if ($free -gt $localSize * 1.1) {
            Write-Check 'free space' 'ok' "$([math]::Round($free / 1GB, 1)) GB available on $where."
        }
        else {
            Write-Check 'free space' 'fail' "$([math]::Round($free / 1GB, 1)) GB on $where, image is $([math]::Round($localSize / 1GB, 2)) GB." `
                'Free some space, or point -StagingDir at a filesystem with room.'
        }
    }
}

# ---- SMBIOS, the thing that decides whether any of this works ----
if ($NoSmbios) {
    Write-Check 'smbios' 'warn' 'SMBIOS identification disabled by -NoSmbios.' `
        'A generic KVM guest takes the UAG AWS path and ignores the seed. Expect provisioning to fail.'
}
else {
    Write-Check 'smbios' 'ok' "Will present '$script:Smbios'."
}

if ($script:Failures -gt 0) {
    Write-Host ''
    Write-Host "  $script:Failures preflight check(s) failed. Nothing was created." -ForegroundColor Red
    Write-Host ''
    exit 1
}

Write-Host ''
Write-Host '  Preflight passed.' -ForegroundColor Green

if ($Check) {
    Write-Host '  -Check was given, so nothing was created.' -ForegroundColor DarkGray
    Write-Host ''
    exit 0
}

# ===========================================================================
# 3. Credentials
# ===========================================================================
if (-not $RootPassword) {
    # The payload key stays rootPassword either way - that is the vendor's own spelling -
    # but the account it sets up is whatever osLoginUsername names, and configuring one
    # deactivates root. Asking for "the root password" would name an account that will
    # not exist by the time anyone tries to log in with it.
    $privilegedUser = Get-IniValue $ini 'General' 'osLoginUsername'
    if (-not $privilegedUser -or $privilegedUser -eq 'root') {
        $RootPassword = Read-Host "Appliance root password for '$Name'" -AsSecureString
    }
    else {
        $RootPassword = Read-Host "Appliance '$privilegedUser' password for '$Name' (root login will be deactivated)" -AsSecureString
    }
    if ($RootPassword.Length -eq 0) { throw 'A root password is required: the UAG payload always carries rootPassword.' }
}
if (-not $AdminPassword -and -not $NoAdminPassword) {
    $AdminPassword = Read-Host "Admin UI password for '$Name' (press Enter to skip)" -AsSecureString
    if ($AdminPassword.Length -eq 0) { $AdminPassword = $null }
}

# -WhatIf is still PowerShell's to handle; the confirmation is ours, so that it reads
# the same whatever language Windows is installed in.
if (-not $PSCmdlet.ShouldProcess("$nodeName VMID $Vmid", "Create UAG appliance '$Name'")) {
    Write-Host '  Cancelled. Nothing was created.' -ForegroundColor DarkGray
    exit 0
}

if (-not $Force) {
    Write-Host ''
    Write-Host "  About to create VM $Vmid '$Name' on $nodeName." -ForegroundColor White
    $answer = Read-Host '  Continue? [y/N]'
    if ($answer -notmatch '^\s*(y|yes)\s*$') {
        Write-Host '  Cancelled. Nothing was created.' -ForegroundColor DarkGray
        exit 0
    }
}

# ===========================================================================
# 4. Stage the image
# ===========================================================================
if ($Image -and -not $imageOnNode) {
    Write-Step 'Stage the image'
    $null = Invoke-Node -Argument @('install', '-d', '-m', '700', $StagingDir)
    Write-Host "   uploading $([math]::Round($localSize / 1GB, 2)) GB to $stagedPath ..." -ForegroundColor DarkGray
    $uploadStart = Get-Date
    Copy-ToNode -LocalPath $Image -RemotePath $stagedPath
    $null = Invoke-Node -Argument @('chmod', '600', $stagedPath)
    $elapsed = (Get-Date) - $uploadStart
    Write-Check 'upload' 'ok' ("done in {0:n0}s" -f $elapsed.TotalSeconds)
}

# ===========================================================================
# 5. The seed
# ===========================================================================
Write-Step 'Cloud-init seed'

$plainRoot = $null
$plainAdmin = $null
$seedLocal = $null
try {
    $plainRoot = ConvertFrom-SecureStringPlain -Secure $RootPassword
    if ($AdminPassword) { $plainAdmin = ConvertFrom-SecureStringPlain -Secure $AdminPassword }

    $settingsJsonContent = $null
    if ($SettingsJson) {
        $settingsJsonContent = (Get-Content -LiteralPath $SettingsJson -Raw).Trim()
        Write-Check 'settingsJSON' 'ok' "supplied, $($settingsJsonContent.Length) characters."
    }
    elseif ($vendorModuleFile) {
        $settingsJsonContent = New-SettingsJson -VendorModuleFile $vendorModuleFile -IniFilePath $IniFile
        Write-Check 'settingsJSON' 'ok' "built by the Omnissa module, $($settingsJsonContent.Length) characters."
    }
    elseif ($WithoutSettingsJson) {
        Write-Check 'settingsJSON' 'warn' 'omitted, because -WithoutSettingsJson was given.' `
            'The appliance will hang in uag_sysconfig instead of finishing its first boot. See the help.'
    }
    else {
        # Measured on a real appliance (UAG 26.09.1, Proxmox VE 9.2.2), not inferred: without
        # this key uag_sysconfig spins on `openshiftenv -k settingsJSON` at 100% CPU, logging
        # "Unable to find a key named 'settingsJSON'" forever. It never applies the networking
        # or the passwords that ARE in the payload and never enables uag_supervisord, so the
        # appliance comes up on DHCP, named localhost, with no root password. It looks like a
        # half-configured machine; it is a stuck one.
        #
        # This script used to call that case 'skip' and tell the operator the appliance would
        # come up with networking and passwords. That was wrong, and cost an evening to find.
        throw @'
settingsJSON is missing, and the appliance will not boot without it.

Forcing the OpenShift path - which is what the SMBIOS setting does, and the whole reason
this works on Proxmox - makes settingsJSON mandatory. uag_sysconfig waits for that key and
never gives up, so the appliance hangs on first boot with no address and no root password.

Give both of these:
  -IniFile <file>        the sections the Omnissa module reads
  -VendorBundle <dir>    the folder you extracted the Omnissa zip into

or pass -SettingsJson <file> if you built the JSON elsewhere.

-WithoutSettingsJson overrides this, and is only useful for testing what the seed looks like.
'@
    }

    $setting = New-UagSetting -PlainRoot $plainRoot -PlainAdmin $plainAdmin -SettingsJsonContent $settingsJsonContent -Ini $ini -Nic $script:Nic
    Write-UnknownGeneralKey -Ini $ini
    $document = New-CloudConfig -Setting $setting

    # Hidden by NAME, which over-matches: sshPasswordAccessEnabled holds 'false', not a
    # password. Listing it is more honest than counting it among 'the password(s)' and
    # leaving the operator to wonder which eight keys were sent.
    $secretKeys = @('rootPassword', 'adminPassword', 'settingsJSON')
    $reported = @($setting.Keys | Where-Object { $_ -notin $secretKeys })
    $withheld = @($setting.Keys | Where-Object { $_ -in $secretKeys })
    $tail = if ($withheld.Count -gt 0) {
        $last = $withheld[-1]
        $spelled = if ($withheld.Count -eq 1) { $last } else { "$($withheld[0..($withheld.Count - 2)] -join ', ') and $last" }
        ", plus $spelled (not shown)"
    }
    else { '' }
    Write-Check 'payload' 'ok' "$($setting.Count) key(s): $($reported -join ', ')$tail."

    # Written locally with a restrictive mode, uploaded, then deleted here. The snippet
    # on the node carries the root password, so it is created 600 in a 700 directory.
    # From the snippet storage's own section. Reading whichever 'path' line came first
    # in the file would put the seed under a different storage's directory, and qm would
    # then reference a snippet that is not there.
    $snippetDir = '/var/lib/vz/snippets'
    if ($snippetEntry -and $snippetEntry.Path) { $snippetDir = "$($snippetEntry.Path)/snippets" }
    elseif ($SnippetStorage -ne 'local') {
        throw "Could not work out where '$SnippetStorage' keeps its files: /etc/pve/storage.cfg gives it no 'path'. Use -SnippetStorage local, or another directory storage."
    }
    $snippetName = "uag-$Vmid.yaml"
    $snippetRemote = "$snippetDir/$snippetName"
    $snippetVolume = "${SnippetStorage}:snippets/$snippetName"

    $seedLocal = Join-Path ([System.IO.Path]::GetTempPath()) ("uag-seed-" + [guid]::NewGuid().ToString('N') + '.yaml')
    [System.IO.File]::WriteAllText($seedLocal, $document, [System.Text.UTF8Encoding]::new($false))
    if (-not $IsWindows) { & chmod 600 $seedLocal }

    $null = Invoke-Node -Argument @('install', '-d', '-m', '700', $snippetDir)
    Copy-ToNode -LocalPath $seedLocal -RemotePath $snippetRemote -TimeoutSeconds 120
    $null = Invoke-Node -Argument @('chmod', '600', $snippetRemote)

    $digest = (Get-FileHash -LiteralPath $seedLocal -Algorithm SHA256).Hash
    Write-Check 'seed' 'ok' "placed at $snippetRemote (mode 600, sha256 $($digest.Substring(0,16))...)"
}
finally {
    # The local copy does not outlive this step.
    if ($seedLocal -and (Test-Path -LiteralPath $seedLocal)) {
        Remove-Item -LiteralPath $seedLocal -Force -ErrorAction SilentlyContinue
    }
    $plainRoot = $null
    $plainAdmin = $null
    [System.GC]::Collect()
}

# ===========================================================================
# 6. Create
# ===========================================================================
Write-Step 'Create the appliance'

# Checked again: time passed since preflight, and this tool must never overwrite a VM.
$recheck = Invoke-Node -Argument @('qm', 'config', [string]$Vmid) -AllowFailure
if ($recheck.ExitCode -eq 0) { throw "VMID $Vmid now exists on $nodeName. Nothing was overwritten." }

$create = [System.Collections.Generic.List[string]]::new()
$create.AddRange([string[]]@('qm', 'create', [string]$Vmid, '--name', $Name))
$create.AddRange([string[]]@('--cores', [string]$Cores, '--sockets', [string]$Sockets, '--memory', [string]$Memory))
$create.AddRange([string[]]@('--cpu', 'host', '--bios', 'seabios', '--scsihw', 'virtio-scsi-single', '--ostype', 'l26'))
$create.AddRange([string[]]@('--agent', '1'))

# UAG's startup script echoes progress to a serial console. With no serial device the node's
# journal fills with '/bin/echo: write error: Input/output error' and `qm terminal` has nothing
# to attach to - which is exactly when you most want to watch a first boot.
$create.AddRange([string[]]@('--serial0', 'socket'))
if (-not $NoSmbios) { $create.AddRange([string[]]@('--smbios1', $script:Smbios)) }

$netSummary = [System.Collections.Generic.List[string]]::new()
foreach ($nic in $script:Nic) {
    $netSpec = "virtio,bridge=$($nic.Bridge)"
    if ($null -ne $nic.Vlan) { $netSpec += ",tag=$($nic.Vlan)" }
    $create.AddRange([string[]]@("--net$($nic.Index)", $netSpec))
    $netSummary.Add("net$($nic.Index) $netSpec")
}

$null = Invoke-Node -Argument $create.ToArray()
$script:Created.Add("VM $Vmid")
Write-Check 'qm create' 'ok' "VM $Vmid '$Name': ${Cores}x$Sockets vCPU, $Memory MB, $($netSummary -join '; ')"

$null = Invoke-Node -Argument @('qm', 'set', [string]$Vmid, '--scsi0', "${DiskStorage}:0,import-from=$stagedPath") -TimeoutSeconds 3600
Write-Check 'import disk' 'ok' "scsi0 on $DiskStorage from $stagedPath"

$null = Invoke-Node -Argument @(
    'qm', 'set', [string]$Vmid,
    '--ide2', "${DiskStorage}:cloudinit",
    '--citype', 'nocloud',
    '--cicustom', "user=$snippetVolume",
    '--boot', 'order=scsi0')
Write-Check 'cloud-init' 'ok' "ide2 NoCloud, cicustom user=$snippetVolume"

$null = Invoke-Node -Argument @('qm', 'cloudinit', 'update', [string]$Vmid)
Write-Check 'regenerate' 'ok' 'NoCloud seed image rebuilt from the snippet.'

# ===========================================================================
# 7. Verify before starting
# ===========================================================================
Write-Step 'Verify'

$config = (Invoke-Node -Argument @('qm', 'config', [string]$Vmid)).StdOut
$problems = [System.Collections.Generic.List[string]]::new()

if (-not $NoSmbios) {
    $smbiosLine = ($config -split "`r?`n" | Where-Object { $_ -match '^smbios1:' }) | Select-Object -First 1
    # Proxmox stores the SMBIOS fields base64-encoded, so compare on the decoded form.
    $decoded = $smbiosLine
    foreach ($match in [regex]::Matches([string]$smbiosLine, '(manufacturer|product)=([A-Za-z0-9+/=]+)')) {
        try {
            $plain = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($match.Groups[2].Value))
            $decoded = $decoded -replace [regex]::Escape($match.Value), "$($match.Groups[1].Value)=$plain"
        }
        catch { Write-Debug 'not base64; comparing as written' }
    }
    if ($decoded -match 'product=OpenShift') {
        Write-Check 'smbios' 'ok' 'product=OpenShift is set; UAG will take the cloud-init path.'
    }
    else {
        $problems.Add("smbios1 does not report product=OpenShift (qm config says: $smbiosLine)")
    }
}

if ($config -match '(?m)^ide2:.*cloudinit') { Write-Check 'ide2' 'ok' 'Cloud-init drive present.' }
else { $problems.Add('no cloud-init drive on ide2') }

if ($config -match '(?m)^cicustom:.*user=') { Write-Check 'cicustom' 'ok' 'User snippet referenced.' }
else { $problems.Add('no cicustom user snippet') }

foreach ($nic in $script:Nic) {
    $label = "net$($nic.Index)"
    $line = ($config -split "`r?`n" | Where-Object { $_ -match "^${label}:" }) | Select-Object -First 1
    if (-not $line) {
        $problems.Add("no $label")
        continue
    }
    if ($line -notmatch "bridge=$([regex]::Escape($nic.Bridge))(|,|$)") {
        $problems.Add("$label should be on bridge $($nic.Bridge) but reads: $line")
        continue
    }
    if ($null -ne $nic.Vlan) {
        if ($line -match "tag=$($nic.Vlan)(|,|$)") { Write-Check $label 'ok' "$($nic.Bridge), tag=$($nic.Vlan)." }
        else { $problems.Add("$label should carry tag=$($nic.Vlan) but reads: $line") }
    }
    else {
        Write-Check $label 'ok' "$($nic.Bridge), untagged, as asked."
    }
}

if ($problems.Count -gt 0) {
    Write-Host ''
    foreach ($problem in $problems) { Write-Host "   FAIL  $problem" -ForegroundColor Red }
    Write-Host ''
    Write-Host "  VM $Vmid was created but does NOT match the plan. It has deliberately been left stopped." -ForegroundColor Red
    Write-Host "  Inspect it with: ssh $SshTarget qm config $Vmid" -ForegroundColor Red
    Write-Host "  Remove it with:  ssh $SshTarget qm destroy $Vmid --purge" -ForegroundColor DarkGray
    Write-Host ''
    exit 1
}

Write-Host ''
Write-Host "  VM $Vmid is configured as planned and is stopped." -ForegroundColor Green

# ===========================================================================
# 8. Start
# ===========================================================================
if (-not $Start) {
    Write-Host ''
    Write-Host '  Not started (-Start was not given). To start it:' -ForegroundColor DarkGray
    Write-Host "    ssh $SshTarget qm start $Vmid" -ForegroundColor White
    Write-Host ''
    exit 0
}

Write-Step 'Start'
$null = Invoke-Node -Argument @('qm', 'start', [string]$Vmid)
Write-Check 'qm start' 'ok' "VM $Vmid started."

# eth0 is the interface the Admin UI answers on, so it is the one worth reporting.
$primaryIp = if ($script:Nic -and $script:Nic[0].Ip) { $script:Nic[0].Ip } else { $null }

if (-not $Wait) {
    Write-Host ''
    Write-Host "  First boot takes several minutes while UAG provisions from the seed." -ForegroundColor DarkGray
    if ($primaryIp) { Write-Host "  Admin UI will be at https://${primaryIp}:9443/admin/" -ForegroundColor White }
    Write-Host ''
    exit 0
}

Write-Host "   waiting up to $WaitSeconds s for the appliance to answer ..." -ForegroundColor DarkGray
$deadline = (Get-Date).AddSeconds($WaitSeconds)
$ready = $false
while ((Get-Date) -lt $deadline) {
    Start-Sleep -Seconds 10

    $status = (Invoke-Node -Argument @('qm', 'status', [string]$Vmid) -AllowFailure).StdOut.Trim()
    if ($status -notmatch 'running') {
        Write-Host "   VM status: $status" -ForegroundColor Yellow
        continue
    }

    if (-not $primaryIp) { continue }

    # Probed from the node, not from here: the appliance is usually on a lab network the
    # workstation cannot reach.
    $probe = Invoke-Node -Argument @('sh', '-c', "echo > /dev/tcp/$primaryIp/9443") -AllowFailure -TimeoutSeconds 20
    if ($probe.ExitCode -eq 0) { $ready = $true; break }

    Write-Host '   not answering on 9443 yet ...' -ForegroundColor DarkGray
}

Write-Host ''
if ($ready) {
    Write-Host "  The appliance is answering on 9443." -ForegroundColor Green
    Write-Host "  Admin UI: https://${primaryIp}:9443/admin/" -ForegroundColor White
    Write-Host '  A reachable Admin UI is not a working gateway: no edge service is configured by this tool.' -ForegroundColor DarkYellow
}
elseif ($primaryIp) {
    Write-Host "  The appliance did not answer on ${primaryIp}:9443 within $WaitSeconds s." -ForegroundColor Yellow
    Write-Host '  That is not necessarily a failure - first boot can take longer. To look:' -ForegroundColor DarkGray
    Write-Host "    ssh $SshTarget qm terminal $Vmid        # serial console" -ForegroundColor White
    Write-Host "    ssh $SshTarget qm status $Vmid" -ForegroundColor White
    Write-Host '  On the appliance console, check /var/log/boot.msg and whether firstboot_error is empty.' -ForegroundColor DarkGray
}
else {
    Write-Host '  Started. No -Ip was given, so there is nothing to probe.' -ForegroundColor DarkGray
}
Write-Host ''
