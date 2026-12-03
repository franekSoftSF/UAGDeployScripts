<#
    Post-deployment operations: health, job state and scoped cleanup.
#>

function Test-UagHealth {
    <#
    .SYNOPSIS
        Checks a deployed appliance and reports what is proven and what is not.

    .DESCRIPTION
        Works for any provider, because it only needs a management address. Three
        separate questions are answered separately, because conflating them is how a
        broken gateway gets reported as healthy:

          ManagementTlsUp       the Admin UI TLS port answers from this workstation
          ManagementCertificate what certificate it presents, so you can identify it
                                before typing credentials
          ProvisioningDone      cannot be proven from outside; the command tells you
                                what to run on the appliance console instead

        On Proxmox, with a [Proxmox] section present, the VM state and the QEMU guest
        agent are checked over SSH as well.

    .PARAMETER Path
        INI file describing the appliance.

    .PARAMETER Configuration
        A Uag.Configuration instead of -Path.

    .PARAMETER HostName
        Check an address directly, with no INI file.

    .PARAMETER Port
        Admin UI port. UAG uses 9443.

    .PARAMETER TimeoutSeconds
        How long to wait for the endpoint to come up. A first boot takes a few minutes.

    .EXAMPLE
        Test-UagHealth -Path .\examples\proxmox-single.ini

    .EXAMPLE
        Test-UagHealth -HostName 192.0.2.20
    #>
    [CmdletBinding(DefaultParameterSetName = 'Path')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true, Position = 0, ParameterSetName = 'Path')]
        [string] $Path,

        [Parameter(Mandatory = $true, ParameterSetName = 'Configuration', ValueFromPipeline = $true)]
        [PSTypeName('Uag.Configuration')] $Configuration,

        [Parameter(Mandatory = $true, ParameterSetName = 'HostName')]
        [string] $HostName,

        [int] $Port = 9443,

        [ValidateRange(5, 7200)]
        [int] $TimeoutSeconds = 300
    )

    process {
        if ($PSCmdlet.ParameterSetName -eq 'HostName') {
            $probe = Test-UagManagementEndpoint -HostName $HostName -Port $Port -TimeoutSeconds $TimeoutSeconds
            $checks = @(
                [pscustomobject]@{ Check = 'ManagementTlsUp'; State = $(if ($probe.Reachable) { 'Pass' } else { 'Fail' }); Detail = $probe.Detail }
            )
            if ($probe.Certificate) {
                $checks += [pscustomobject]@{
                    Check  = 'ManagementCertificate'
                    State  = 'Warn'
                    Detail = "Subject '$($probe.Certificate.Subject)', issuer '$($probe.Certificate.Issuer)', expires $($probe.Certificate.NotAfter.ToString('yyyy-MM-dd')). A freshly deployed UAG presents a self-signed certificate; verify its identity before entering credentials."
                }
            }
            $checks += [pscustomobject]@{
                Check  = 'ProvisioningDone'
                State  = 'Unverified'
                Detail = 'Cannot be proven from outside. On the appliance console run: cloud-init status --long; supervisorctl status; wc -c /opt/omnissa/gateway/conf/firstboot_error'
            }
            return [pscustomobject]@{
                PSTypeName        = 'Uag.HealthReport'
                Appliance         = $HostName
                Checks            = $checks
                ManagementAddress = $HostName
                Healthy           = $probe.Reachable
                Verified          = $false
            }
        }

        $config = if ($PSCmdlet.ParameterSetName -eq 'Path') { Import-UagIni -Path $Path } else { $Configuration }

        # Hyper-V: go through the provider so the VM state and the VLAN in force are included.
        if ($config.Sections.Contains('HyperV') -and $IsWindows) {
            $provider = Resolve-UagProvider -Configuration $config
            if ($provider.Name -eq 'HyperV') {
                $context = New-UagDeploymentContext -Configuration $config -Provider $provider -Target $null -UserData $null
                $connect = Test-UagHyperVHost -Context $context
                foreach ($key in $connect.Keys) { $context.Discovered[$key] = $connect[$key] }
                $context.Discovered['Discovery'] = Get-UagHyperVDiscovery -Context $context
                $context.Discovered['Plan'] = Get-UagHyperVPlan -Context $context
                return Test-UagHyperVHealth -Context $context -TimeoutSeconds $TimeoutSeconds
            }
        }

        # Proxmox: go through the provider so the VM state and guest agent are included.
        if ($config.Sections.Contains('Proxmox') -and (Get-UagSetting -Configuration $config -Section 'Proxmox' -Name 'sshHost')) {
            $provider = $script:UagProviders['Proxmox']
            $target = New-UagProxmoxTargetFromConfiguration -Configuration $config
            $context = New-UagDeploymentContext -Configuration $config -Provider $provider -Target $target -UserData $null
            $connect = Connect-UagProxmoxNode -Context $context
            foreach ($key in $connect.Keys) { $context.Discovered[$key] = $connect[$key] }
            $context.Discovered['Discovery'] = Get-UagProxmoxDiscovery -Context $context
            $context.Discovered['Plan'] = Get-UagProxmoxPlan -Context $context
            return Test-UagProxmoxHealth -Context $context -TimeoutSeconds $TimeoutSeconds
        }

        $address = Get-UagSetting -Configuration $config -Section 'General' -Name 'ip0'
        if (-not $address) {
            throw 'No management address is known: [General] ip0 is not set (the appliance uses DHCP) and there is no [Proxmox] section to ask. Pass -HostName with the address the appliance obtained.'
        }
        return Test-UagHealth -HostName $address -Port $Port -TimeoutSeconds $TimeoutSeconds
    }
}

function Get-UagRecordValue {
    <#
    .SYNOPSIS
        Reads one property of a deserialised JSON record, returning $null when it is absent.

    .DESCRIPTION
        Not exported, and not a convenience: the module runs under Set-StrictMode 3.0, so
        reading a property an object does not have throws. State records on disk were
        written by whatever version of this tool created them, and the shape differs
        between them - a Hyper-V plan has no 'vmid', a record from an older release may
        have no 'plan' at all. Reading those fields directly made Get-UagDeploymentState
        fail on the whole history rather than on one field of one record.

    .PARAMETER InputObject
        The record, or any member of it. $null is accepted and yields $null.

    .PARAMETER Name
        Property name, matched as the JSON spells it.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)] [AllowNull()] $InputObject,
        [Parameter(Mandatory = $true)] [string] $Name
    )

    if ($null -eq $InputObject) { return $null }
    $property = $InputObject.PSObject.Properties[$Name]
    if (-not $property) { return $null }
    return $property.Value
}

function Get-UagDeploymentState {
    <#
    .SYNOPSIS
        Lists past deployment jobs recorded on this machine.

    .DESCRIPTION
        Every run of Invoke-UagDeployment writes a redacted record: the appliance, the
        provider, each stage with its status and Proxmox task id, and the resources the
        job created. This is what makes a safe retry possible after an interruption:
        you can see which appliances finished and which did not, and
        Remove-UagDeployment can act on exactly what one job created.

        Records contain no secrets. The seed is represented by its SHA-256 only.

    .PARAMETER JobId
        Return one job. A unique prefix is enough.

    .PARAMETER Appliance
        Filter by appliance name.

    .PARAMETER Status
        Filter by job status.

    .PARAMETER Last
        Return only the most recent N jobs. Defaults to 20.

    .PARAMETER Detailed
        Include the per-stage list.

    .EXAMPLE
        Get-UagDeploymentState | Format-Table StartedAt, Appliance, Provider, Status

    .EXAMPLE
        (Get-UagDeploymentState -JobId 3f2a -Detailed).Stages | Format-Table

    .EXAMPLE
        Get-UagDeploymentState -Status Failed
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Position = 0)] [string] $JobId,
        [string] $Appliance,
        [string] $Status,
        [ValidateRange(1, 10000)] [int] $Last = 20,
        [switch] $Detailed
    )

    $dir = Join-Path (Get-UagDataRoot) 'state'
    if (-not (Test-Path -LiteralPath $dir)) {
        Write-Verbose "No deployment state recorded yet under '$dir'."
        return
    }

    $files = Get-ChildItem -LiteralPath $dir -Filter '*.json' | Sort-Object Name -Descending
    $emitted = 0

    foreach ($file in $files) {
        if ($emitted -ge $Last) { break }
        try { $record = Get-Content -LiteralPath $file.FullName -Raw | ConvertFrom-Json }
        catch {
            Write-Warning "Skipping unreadable state file '$($file.Name)': $($_.Exception.Message)"
            continue
        }

        # Every field goes through Get-UagRecordValue: a record on disk was written by
        # whatever version created it, and one missing field must not take out the
        # whole history. See that function for why direct access is not safe here.
        $recordJobId = [string](Get-UagRecordValue $record 'jobId')
        $recordStartedAt = Get-UagRecordValue $record 'startedAt'
        if (-not $recordJobId -or -not $recordStartedAt) {
            Write-Warning "Skipping state file '$($file.Name)': it has no job id or no start time."
            continue
        }

        if ($JobId -and -not $recordJobId.StartsWith($JobId, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        if ($Appliance -and (Get-UagRecordValue $record 'appliance') -ne $Appliance) { continue }
        if ($Status -and (Get-UagRecordValue $record 'status') -ne $Status) { continue }

        $recordPlan = Get-UagRecordValue $record 'plan'
        $finishedAt = Get-UagRecordValue $record 'finishedAt'

        $out = [pscustomobject]@{
            PSTypeName = 'Uag.DeploymentState'
            JobId      = $recordJobId
            Appliance  = Get-UagRecordValue $record 'appliance'
            Provider   = Get-UagRecordValue $record 'provider'
            Mode       = Get-UagRecordValue $record 'mode'
            DryRun     = [bool](Get-UagRecordValue $record 'dryRun')
            Status     = Get-UagRecordValue $record 'status'
            StartedAt  = [datetime]$recordStartedAt
            FinishedAt = if ($finishedAt) { [datetime]$finishedAt } else { $null }
            Target     = Get-UagRecordValue $record 'target'
            Node       = Get-UagRecordValue $record 'node'
            # A Hyper-V plan has a name and no vmid, so this is $null for one by design.
            Vmid       = Get-UagRecordValue $recordPlan 'vmid'
            SeedSha256 = Get-UagRecordValue $record 'seedSha256'
            Owned      = @(Get-UagRecordValue $record 'owned' | Where-Object { $null -ne $_ })
            Error      = Get-UagRecordValue $record 'error'
            StateFile  = $file.FullName
        }
        if ($Detailed) {
            $out | Add-Member -NotePropertyName 'Stages' -NotePropertyValue @(Get-UagRecordValue $record 'stages' | Where-Object { $null -ne $_ })
            $out | Add-Member -NotePropertyName 'Plan' -NotePropertyValue $recordPlan
        }

        $out
        $emitted++
    }
}

function Remove-UagDeployment {
    <#
    .SYNOPSIS
        Removes exactly the resources one recorded job created. Nothing else is touched.

    .DESCRIPTION
        Reads the job's state record and removes only what that job added: the virtual
        machine it created and the cloud-init snippet it wrote. A VM that already existed
        before the job cannot be in that list, so this command cannot destroy
        pre-existing infrastructure.

        The staged image is deliberately left in place: it is shared between
        deployments and was almost certainly there before the job.

        Destroying a VM with its disks is irreversible. Thin-provisioned storage and
        backups can retain the data afterwards, so this is not secure erasure.

    .PARAMETER JobId
        The job whose resources to remove. A unique prefix is enough. Find it with
        Get-UagDeploymentState.

    .PARAMETER KeepSnippet
        Leave the cloud-init snippet in place. It contains appliance passwords, so there
        is rarely a reason to keep it.

    .EXAMPLE
        Get-UagDeploymentState -Status Failed
        Remove-UagDeployment -JobId 3f2a1b

    .EXAMPLE
        Remove-UagDeployment -JobId 3f2a1b -WhatIf
        Shows exactly what would be removed.
    #>
    [CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true, Position = 0)]
        [ValidateNotNullOrEmpty()]
        [string] $JobId,

        [switch] $KeepSnippet
    )

    $states = @(Get-UagDeploymentState -JobId $JobId -Last 10000 -Detailed)
    if ($states.Count -eq 0) { throw "No recorded job matches '$JobId'. List them with Get-UagDeploymentState." }
    if ($states.Count -gt 1) {
        throw "'$JobId' matches $($states.Count) jobs: $(($states.JobId | ForEach-Object { $_.Substring(0, 8) }) -join ', '). Use a longer prefix."
    }
    $state = $states[0]

    if ($state.Provider -notin @('Proxmox', 'HyperV')) {
        throw "Job $($state.JobId) targeted '$($state.Provider)', which is a delegated provider: this project did not create those resources and will not delete them. Remove the appliance with the platform's own tools."
    }
    if (-not $state.Owned -or @($state.Owned).Count -eq 0) {
        Write-Host "Job $($state.JobId) recorded no resources of its own; there is nothing to remove." -ForegroundColor Green
        return
    }

    Write-Host ''
    Write-Host "Job $($state.JobId) ('$($state.Appliance)' on $($state.Target)) created:" -ForegroundColor Yellow
    foreach ($owned in @($state.Owned)) { Write-Host "  $($owned.kind): $($owned.reference)" -ForegroundColor Yellow }
    Write-Host 'The staged UAG image is shared between deployments and will NOT be removed.' -ForegroundColor DarkGray
    Write-Host ''

    if (-not $state.Path -and -not (Test-Path -LiteralPath ([string]$state.StateFile))) {
        throw "State file for job $($state.JobId) is missing."
    }

    # Rebuild a minimal context from the record, so the cleanup acts only on the
    # recorded resources and never re-reads an INI file that may have changed since.
    $target = $null
    if ($state.Provider -eq 'Proxmox') {
        if (-not $state.Target) { throw "Job $($state.JobId) has no recorded SSH target, so its Proxmox resources cannot be reached." }
        $target = New-UagSshTarget -HostName ($state.Target -replace '^[^@]+@', '') `
            -UserName ($state.Target -replace '@.*$', '') -DryRun:([bool]$WhatIfPreference)
    }

    $context = [pscustomobject]@{
        PSTypeName = 'Uag.DeploymentContext'
        JobId      = $state.JobId
        Appliance  = $state.Appliance
        Provider   = $script:UagProviders[$state.Provider]
        Target     = $target
        Owned      = [System.Collections.Generic.List[object]]::new()
        Result     = [System.Collections.Generic.List[object]]::new()
        Discovered = @{}
        DryRun     = [bool]$WhatIfPreference
    }
    foreach ($owned in @($state.Owned)) {
        $context.Owned.Add([pscustomobject]@{ Kind = $owned.kind; Reference = $owned.reference })
    }

    $report = if ($state.Provider -eq 'HyperV') {
        Remove-UagHyperVOwnedResource -Context $context
    }
    else {
        Remove-UagProxmoxOwnedResource -Context $context -KeepSnippet:$KeepSnippet
    }
    Write-UagLog -Activity 'cleanup' -Message "Cleanup of job $($state.JobId) removed $(@($report.Removed).Count) resource(s)."
    return $report
}
