<#
.SYNOPSIS
    Writes UAG settings into a Hyper-V virtual machine as Key-Value Pairs.

.DESCRIPTION
    This script is NOT dot-sourced into UagOrchestrator. It is launched as a separate
    Windows PowerShell 5.1 process by the native Hyper-V provider.

    Why 5.1 and not PowerShell 7: the Hyper-V KVP channel is driven through
    Msvm_VirtualSystemManagementService.AddKvpItems, whose DataItems argument takes
    each item as a WMI instance in text form. Windows PowerShell produces that text
    correctly with [WMIClass]...CreateInstance() and PSBase.GetText(1), which escapes
    embedded quotes and backslashes properly. settingsJSON is full of both, so
    hand-building that text would be a silent-corruption bug waiting to happen.

    Hyper-V limits one KVP value to 1000 characters. A longer value is split into
    key.0, key.1, key.2 ... which is what the appliance expects and reassembles. The
    chunk size and naming match the Omnissa uagdeployhv.ps1 behaviour exactly, because
    the appliance side is fixed.

    No vendor code is used or redistributed here.

.PARAMETER VmName
    The Hyper-V virtual machine name.

.PARAMETER ItemFile
    A UTF-8 JSON file: { "items": [ { "name": "...", "value": "..." }, ... ] }.
    Order is preserved and matters. The caller creates this file in a directory
    restricted to the current user and deletes it immediately afterwards; it contains
    the appliance passwords in clear text.

.PARAMETER WaitForKvpServiceSeconds
    How long to wait for the guest Data Exchange (KVP) integration service to report OK
    before writing. A UAG first boot normally needs under two minutes.

.EXAMPLE
    powershell.exe -NoProfile -File Set-HyperVKvp.ps1 -VmName uag-hv-01 -ItemFile C:\priv\kvp.json
#>
# PSScriptAnalyzer: PSAvoidUsingWMICmdlet is suppressed deliberately. The CIM cmdlets
# cannot produce the WMI instance TEXT that AddKvpItems requires as its DataItems
# argument, with correct escaping for the quotes and backslashes that fill settingsJSON.
# That is the whole reason this helper exists and runs under Windows PowerShell 5.1.
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWMICmdlet', '')]
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)] [string] $VmName,
    [Parameter(Mandatory = $true)] [string] $ItemFile,
    [int] $WaitForKvpServiceSeconds = 600
)

$ErrorActionPreference = 'Stop'

# The guest Data Exchange integration service. This GUID is a fixed Hyper-V identifier.
$kvpExchangeServiceId = '*2A34B1C2-FD73-4043-8A5B-DD2159BC743F'
$maxKvpValueLength = 1000

function Write-Step {
    param([string] $Message)
    Write-Host $Message
}

function Add-KvpItem {
    param(
        [Parameter(Mandatory = $true)] $ManagementService,
        [Parameter(Mandatory = $true)] $VirtualMachine,
        [Parameter(Mandatory = $true)] [string] $Name,
        [Parameter(Mandatory = $true)] [AllowEmptyString()] [string] $Value
    )

    $class = [WMIClass][string]::Format('\\{0}\{1}:{2}',
        $ManagementService.ClassPath.Server,
        $ManagementService.ClassPath.NamespacePath,
        'Msvm_KvpExchangeDataItem')

    $item = $class.CreateInstance()
    $item.Name = $Name
    $item.Data = $Value
    $item.Source = 0

    $result = $ManagementService.AddKvpItems($VirtualMachine, $item.PSBase.GetText(1))

    # 0 = completed, 4096 = started asynchronously.
    if ($result.ReturnValue -eq 0) { return }
    if ($result.ReturnValue -ne 4096) {
        throw "AddKvpItems for '$Name' returned $($result.ReturnValue)."
    }

    $job = [wmi]$result.Job
    if (-not $job) { throw "AddKvpItems for '$Name' started a job that could not be read." }

    # JobState: 7 = Completed, 8 = Terminated, 9 = Killed, 10 = Exception
    $deadline = (Get-Date).AddSeconds(120)
    while ($job.JobState -lt 7) {
        if ((Get-Date) -gt $deadline) { throw "Setting KVP '$Name' did not finish within 120 seconds." }
        Start-Sleep -Milliseconds 500
        $job.Get()
    }
    if ($job.JobState -ne 7) { throw "Setting KVP '$Name' ended in job state $($job.JobState): $($job.ErrorDescription)" }
    if ($job.ErrorCode -ne 0) { throw "Setting KVP '$Name' failed with error code $($job.ErrorCode): $($job.ErrorDescription)" }
}

function Add-KvpValue {
    <#
        Writes one logical setting, splitting it across key.0, key.1, ... when it exceeds
        the 1000-character Hyper-V limit.
    #>
    param(
        [Parameter(Mandatory = $true)] $ManagementService,
        [Parameter(Mandatory = $true)] $VirtualMachine,
        [Parameter(Mandatory = $true)] [string] $Name,
        [Parameter(Mandatory = $true)] [AllowEmptyString()] [string] $Value
    )

    if ($Value.Length -le $maxKvpValueLength) {
        Add-KvpItem -ManagementService $ManagementService -VirtualMachine $VirtualMachine -Name $Name -Value $Value
        return 1
    }

    $index = 0
    for ($offset = 0; $offset -lt $Value.Length; $offset += $maxKvpValueLength) {
        $length = [Math]::Min($maxKvpValueLength, $Value.Length - $offset)
        Add-KvpItem -ManagementService $ManagementService -VirtualMachine $VirtualMachine `
            -Name "$Name.$index" -Value $Value.Substring($offset, $length)
        $index++
    }
    return $index
}

try {
    Import-Module Hyper-V -ErrorAction Stop

    $vm = Get-VM -Name $VmName -ErrorAction Stop
    Write-Step "Virtual machine '$VmName' found, state $($vm.State)."

    # ---- wait for the guest KVP service ------------------------------------
    Write-Step "Waiting for the guest Data Exchange service (up to ${WaitForKvpServiceSeconds}s)..."
    $deadline = (Get-Date).AddSeconds($WaitForKvpServiceSeconds)
    $ready = $false
    while ((Get-Date) -lt $deadline) {
        $service = Get-VMIntegrationService -VMName $VmName |
            Where-Object { $_.Id -like $kvpExchangeServiceId -and $_.PrimaryStatusDescription -eq 'OK' }
        if ($service) { $ready = $true; break }
        Start-Sleep -Seconds 5
    }
    if (-not $ready) {
        throw "The guest Data Exchange (KVP) service did not report OK within ${WaitForKvpServiceSeconds}s. The appliance cannot receive its settings. Check that the VM booted and that the Data Exchange integration service is enabled for it."
    }
    Write-Step 'Guest Data Exchange service is ready.'

    # ---- write the settings -------------------------------------------------
    $payload = Get-Content -LiteralPath $ItemFile -Raw -Encoding UTF8 | ConvertFrom-Json
    $items = @($payload.items)
    if ($items.Count -eq 0) { throw "'$ItemFile' contains no items." }

    $managementService = Get-WmiObject -Namespace 'root\virtualization\v2' -Class 'Msvm_VirtualSystemManagementService'
    $wmiVm = Get-WmiObject -Namespace 'root\virtualization\v2' -Class 'Msvm_ComputerSystem' |
        Where-Object { $_.ElementName -eq $VmName }
    if (-not $wmiVm) { throw "Could not locate '$VmName' through WMI in root\virtualization\v2." }

    $written = 0
    $chunks = 0
    foreach ($item in $items) {
        $name = [string]$item.name
        $value = [string]$item.value
        if ([string]::IsNullOrEmpty($name)) { continue }

        # Names are never secret; values very often are, so only the name is printed.
        Write-Host -NoNewline "  $name "
        $chunks += (Add-KvpValue -ManagementService $managementService -VirtualMachine $wmiVm -Name $name -Value $value)
        $written++
        Write-Host 'ok'
    }

    Write-Step "Wrote $written setting(s) as $chunks key-value pair(s) to '$VmName'."
    exit 0
}
catch {
    Write-Host "Writing Hyper-V key-value pairs failed: $($_.Exception.Message)" -ForegroundColor Red
    exit 2
}
