function Invoke-UagDeployment {
    <#
    .SYNOPSIS
        Deploys one UAG appliance from an INI file, end to end, with no manual steps in between.

    .DESCRIPTION
        This is the single command the project exists for. Given a vendor-compatible INI
        file it resolves the target platform, validates everything it can, builds the
        configuration payload, puts the image where the platform needs it, creates the
        appliance and optionally boots it and waits for the Admin UI to answer.

        On Proxmox VE the whole run is native: every remote action is an 'ssh' command or
        an 'scp' upload, in this order.

            Connect             pveversion, hostname
            DiscoverCapability  storages, bridges, VMIDs, tools
            Plan                resolve [Proxmox] into a concrete VM specification
            TestPrerequisite    check the plan against the node, fail closed
            StageImage          upload or reuse the QCOW2 ([Import] section)
            ApplyConfiguration  upload the cloud-init seed as a snippet, mode 600
            NewAppliance        qm create / qm set / qm cloudinit update
            StartAppliance      qm start                      (with -Start)
            TestHealth          qm status, guest agent, Admin UI TLS   (with -Wait)

        On vSphere, Hyper-V, Nutanix AHV and OpenShift the validation and reporting are
        done here and the deployment itself is handed to the Omnissa vendor script. See
        Get-UagProvider for exactly what each provider does and does not do.

        -WhatIf performs a real dry run: it connects, discovers and runs the full
        preflight, then stops. No remote state is changed, nothing is uploaded and no
        vendor script is launched.

    .PARAMETER Path
        Path to the INI file.

    .PARAMETER Configuration
        A Uag.Configuration instead of -Path, for example the output of
        Merge-UagConfiguration. Delegated providers and settingsJSON generation need a
        configuration that came from a file.

    .PARAMETER Provider
        Target platform. Omit it when the INI has exactly one provider section or sets
        [Orchestrator] provider. vSphere and Hyper-V must always be named explicitly,
        because they configure themselves inside [General].

    .PARAMETER RootPassword
        Appliance root password. Prompted for when omitted.

    .PARAMETER AdminPassword
        Admin UI password. Prompted for when omitted, unless -NoAdminPassword is given.

    .PARAMETER NoAdminPassword
        Do not set an Admin UI password during deployment.

    .PARAMETER VendorModule
        Path to uagdeploy.psm1, used to build settingsJSON for native providers. Taken
        from [Orchestrator] vendorModule when omitted.

    .PARAMETER WithoutSettingsJson
        Build a seed with no settingsJSON: network, passwords and system settings only,
        no edge services, certificates or authentication methods. For a first lab
        bring-up without the vendor bundle.

    .PARAMETER Seed
        A cloud-init seed already built with New-UagUserData. Supplying it skips both the
        password prompts and the vendor module, which is how Invoke-UagBatchDeployment
        runs unattended: every seed is built once, up front, and then each deployment is
        handed the finished one.

    .PARAMETER Start
        Boot the appliance after it is created. Without this the VM is left stopped so
        that you can read 'qm config' before the disk is ever booted, which matters
        because the platform identification and the seed must both be right on the
        first boot of a never-booted disk.

    .PARAMETER Wait
        After -Start, wait for the appliance and run the health checks.

    .PARAMETER AcceptUntested
        Allow stages the provider declares as Untested, such as multi-NIC or VMDK
        conversion on Proxmox. Only for a disposable lab.

    .PARAMETER VendorArgument
        Extra arguments for a delegated provider's vendor script, for example
        -noSSLVerify for Nutanix.

    .PARAMETER SkipHostKeyVerification
        Proxmox only. Disables SSH host key checking. Prefer Register-UagHostKey.

    .PARAMETER TimeoutSeconds
        Health check timeout used with -Wait.

    .OUTPUTS
        Uag.DeploymentJob with Status, every stage result, the plan, the preflight
        report and the health report.

    .EXAMPLE
        Invoke-UagDeployment -Path .\examples\proxmox-single.ini -WhatIf
        A full dry run: connects, discovers the node, prints the plan and the preflight,
        changes nothing.

    .EXAMPLE
        Invoke-UagDeployment -Path .\examples\proxmox-single.ini -Start -Wait
        One command, no manual steps: stage the image, upload the seed, create the VM,
        boot it and wait for the Admin UI.

    .EXAMPLE
        $root = Read-Host 'root' -AsSecureString
        Invoke-UagDeployment -Path .\lab.ini -RootPassword $root -WithoutSettingsJson -Start
        Unattended apart from the one password, with no vendor bundle available.

    .EXAMPLE
        Invoke-UagDeployment -Path .\nutanix.ini -Provider Nutanix -VendorArgument '-noSSLVerify'

    .LINK
        Get-UagProvider
    #>
    [CmdletBinding(DefaultParameterSetName = 'Path', SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true, Position = 0, ParameterSetName = 'Path', ValueFromPipelineByPropertyName = $true)]
        [ValidateNotNullOrEmpty()]
        [string] $Path,

        [Parameter(Mandatory = $true, ParameterSetName = 'Configuration', ValueFromPipeline = $true)]
        [PSTypeName('Uag.Configuration')] $Configuration,

        [ArgumentCompleter({ param($c, $p, $w) ([string[]]$script:UagProviders.Keys) -like "$w*" })]
        [string] $Provider,

        [System.Security.SecureString] $RootPassword,
        [System.Security.SecureString] $AdminPassword,
        [switch] $NoAdminPassword,

        [string] $VendorModule,
        [switch] $WithoutSettingsJson,

        [PSTypeName('Uag.UserData')] $Seed,

        [switch] $Start,
        [switch] $Wait,
        [switch] $AcceptUntested,

        [string[]] $VendorArgument = @(),
        [switch] $SkipHostKeyVerification,

        [ValidateRange(30, 7200)]
        [int] $TimeoutSeconds = 900
    )

    process {
        # ------------------------------------------------------------------ setup
        $config = if ($PSCmdlet.ParameterSetName -eq 'Path') { Import-UagIni -Path $Path } else { $Configuration }

        if ($config.Warnings.Count -gt 0) {
            Write-Host "INI parser reported $($config.Warnings.Count) warning(s):" -ForegroundColor Yellow
            $config.Warnings | ForEach-Object { Write-Host "  $_" -ForegroundColor Yellow }
        }

        $providerDescriptor = Resolve-UagProvider -Configuration $config -Provider $Provider
        $dryRun = [bool]$WhatIfPreference
        $appliance = Get-UagSetting -Configuration $config -Section 'General' -Name 'name'
        if (-not $appliance) { throw '[General] name is required.' }

        Write-Host ''
        Write-Host ("=" * 78) -ForegroundColor DarkGray
        Write-Host "  $appliance  ->  $($providerDescriptor.DisplayName)" -ForegroundColor Cyan
        Write-Host "  mode: $($providerDescriptor.Mode)    status: $($providerDescriptor.Status)" -ForegroundColor DarkGray
        if ($dryRun) { Write-Host '  DRY RUN: nothing on the target platform will be changed.' -ForegroundColor Yellow }
        Write-Host ("=" * 78) -ForegroundColor DarkGray
        Write-Host $providerDescriptor.SupportStatement -ForegroundColor DarkYellow
        Write-Host ''

        # ------------------------------------------- capability gate, before anything
        # Declaring a stage Untested has to mean something, or the declaration is
        # decoration. The gate runs here, before any prompt, so an operator is not asked
        # for an appliance password and only then told the provider is unverified.
        foreach ($required in @('NewAppliance', 'ApplyConfiguration')) {
            Assert-UagCapability -Provider $providerDescriptor -Capability $required -AcceptUntested:$AcceptUntested
        }

        # ----------------------------------------------------- credentials
        $seedSupplied = [bool]$Seed

        # A [Secrets] reference is resolved before the prompt, so an operator who put one
        # in the file is not asked for the password anyway. An explicitly passed
        # SecureString still wins: overriding the file for one run should not mean
        # editing it. Nothing is resolved when the caller supplied a finished seed,
        # because the passwords are already inside it.
        if (-not $seedSupplied) {
            $resolvedSecrets = Resolve-UagApplianceSecret -Configuration $config `
                -RootPassword $RootPassword -AdminPassword $AdminPassword
            $RootPassword = $resolvedSecrets.RootPassword
            $AdminPassword = $resolvedSecrets.AdminPassword
            if ($resolvedSecrets.FromVault.Count -gt 0) {
                Write-Host "Resolved $($resolvedSecrets.FromVault -join ' and ') from the open vault." -ForegroundColor DarkGray
                Write-UagLog -Activity 'secret:apply' `
                    -Message "'$appliance': $($resolvedSecrets.FromVault -join ', ') came from the vault."
            }
        }

        if (-not $RootPassword -and -not $seedSupplied) {
            $RootPassword = Read-Host "Appliance root password for '$appliance'" -AsSecureString
            if ($RootPassword.Length -eq 0) { throw 'A root password is required: the UAG cloud-init payload always carries rootPassword.' }
        }
        if (-not $AdminPassword -and -not $NoAdminPassword -and -not $seedSupplied -and $providerDescriptor.Mode -eq 'Native') {
            $AdminPassword = Read-Host "Admin UI password for '$appliance' (press Enter to skip)" -AsSecureString
            if ($AdminPassword.Length -eq 0) { $AdminPassword = $null }
        }

        # --------------------------------------------- settingsJSON and seed
        $userData = $null
        if ($seedSupplied) {
            $userData = $Seed
            Write-Host "Using the cloud-init seed supplied by the caller (sha256 $($Seed.Sha256.Substring(0, 16))..., settingsJSON: $(if ($Seed.HasSettingsJson) { 'yes' } else { 'NO' }))." -ForegroundColor DarkGray
        }
        elseif ($providerDescriptor.Mode -eq 'Native') {
            $settingsJson = $null
            if (-not $WithoutSettingsJson) {
                $moduleCandidate = $VendorModule
                if (-not $moduleCandidate) {
                    $moduleCandidate = Get-UagSetting -Configuration $config -Section 'Orchestrator' -Name 'vendorModule'
                }
                if (-not $moduleCandidate) {
                    $bundle = Get-UagSetting -Configuration $config -Section 'Orchestrator' -Name 'vendorBundle'
                    if (-not $bundle) { $bundle = $env:UAG_VENDOR_BUNDLE }
                    if ($bundle) {
                        try { $moduleCandidate = Join-Path (Resolve-UagVendorBundle -Configuration $config) 'uagdeploy.psm1' }
                        catch { Write-Verbose $_.Exception.Message }
                    }
                }
                if (-not $moduleCandidate) {
                    throw 'No Omnissa vendor module was found, so settingsJSON cannot be built. Set [Orchestrator] vendorModule or vendorBundle, pass -VendorModule, or pass -WithoutSettingsJson to deploy with network, passwords and system settings only.'
                }
                $settingsJson = New-UagSettingsJson -Configuration $config -VendorModule $moduleCandidate
            }

            $seedParams = @{
                Configuration       = $config
                RootPassword        = $RootPassword
                AllowUnverifiedKeys = $AcceptUntested
            }
            if ($AdminPassword) { $seedParams['AdminPassword'] = $AdminPassword }
            if ($settingsJson) { $seedParams['SettingsJson'] = $settingsJson }
            else { $seedParams['WithoutSettingsJson'] = $true }

            $userData = New-UagUserData @seedParams
            $settingsJson = $null
        }

        # ----------------------------------------------------- SSH target
        $target = $null
        if ($providerDescriptor.Mode -eq 'Native') {
            if ($SkipHostKeyVerification -and $providerDescriptor.Name -eq 'Proxmox') {
                $target = New-UagProxmoxTargetFromConfiguration -Configuration $config -DryRun:$dryRun -SkipHostKeyVerification
            }
            else {
                if ($SkipHostKeyVerification) {
                    Write-Warning "-SkipHostKeyVerification applies only to the Proxmox provider, which is the one that uses SSH. It is ignored for $($providerDescriptor.Name)."
                }
                # Hyper-V runs locally and returns $null here: there is no remote transport.
                $target = & $providerDescriptor.NewTarget $config $dryRun
            }
        }

        $context = New-UagDeploymentContext -Configuration $config -Provider $providerDescriptor `
            -Target $target -UserData $userData -DryRun:$dryRun -AcceptUntested:$AcceptUntested

        Write-UagLog -Activity 'deploy:start' -Message "Job $($context.JobId): '$appliance' to $($providerDescriptor.Name), dry run = $dryRun."

        $job = [pscustomobject]@{
            PSTypeName = 'Uag.DeploymentJob'
            JobId      = $context.JobId
            Appliance  = $appliance
            Provider   = $providerDescriptor.Name
            Mode       = $providerDescriptor.Mode
            DryRun     = $dryRun
            StartedAt  = $context.StartedAt
            FinishedAt = $null
            Status     = 'Running'
            Plan       = $null
            Preflight  = $null
            Image      = $null
            Created    = $null
            Health     = $null
            Stages     = @()
            Seed       = $userData
            Error      = $null
        }

        try {
            if ($providerDescriptor.Mode -eq 'Native') {
                # --- read-only stages, which run even in a dry run ------------
                $connect = & $providerDescriptor.Connect $context
                foreach ($key in $connect.Keys) { $context.Discovered[$key] = $connect[$key] }

                $context.Discovered['Discovery'] = & $providerDescriptor.DiscoverCapability $context
                $context.Discovered['Plan'] = & $providerDescriptor.GetPlan $context
                $job.Plan = $context.Discovered['Plan']

                Write-UagDeploymentPlan -Plan $job.Plan -Configuration $config -Seed $userData

                $job.Preflight = & $providerDescriptor.TestPrerequisite $context
                Write-UagPreflightReport -Report $job.Preflight

                if (-not $job.Preflight.Passed) {
                    throw "Preflight failed with $($job.Preflight.Failed) blocking problem(s). Nothing was changed on the node. Fix the items marked Fail above and run again."
                }

                if ($dryRun) {
                    $job.Status = 'DryRun'
                    $null = Add-UagStageResult -Context $context -Stage 'DryRun' -Status 'Planned' `
                        -Message 'Dry run complete. The node was read but not modified: no image uploaded, no snippet written, no VM created.'
                    Write-Host ''
                    Write-Host 'Dry run complete. Nothing was changed on the node.' -ForegroundColor Green
                    Write-Host 'Re-run the same command without -WhatIf to deploy.' -ForegroundColor Green
                    return (Complete-UagDeploymentJob -Job $job -Context $context)
                }

                $where = if ($target) { $target.Destination } else { $job.Plan.Node }
                if (-not $PSCmdlet.ShouldProcess(
                        "$appliance on $where",
                        'Stage the appliance image and its configuration, then create the virtual machine')) {
                    $job.Status = 'Cancelled'
                    return (Complete-UagDeploymentJob -Job $job -Context $context)
                }

                # --- mutating stages -------------------------------------------
                $context.Discovered['Image'] = & $providerDescriptor.StageImage $context
                $job.Image = $context.Discovered['Image']

                # Two configuration orders exist, and which one applies is a property of
                # the platform, not a choice:
                #
                #   cloud-init (Proxmox)  the seed must be in place BEFORE the first boot,
                #                         because that is when the appliance reads it.
                #   Hyper-V KVP           the data exchange channel does not exist until
                #                         the guest is running, so the appliance must be
                #                         started first and configured immediately after.
                #
                # Either way the VLAN is already set when the appliance first boots: that
                # happens in NewAppliance, before anything is started.
                $started = $false

                if (-not $providerDescriptor.ConfigureAfterStart) {
                    $null = & $providerDescriptor.ApplyConfiguration $context
                    $job.Created = & $providerDescriptor.NewAppliance $context
                    if ($Start) {
                        $null = & $providerDescriptor.StartAppliance $context
                        $started = $true
                    }
                }
                else {
                    $job.Created = & $providerDescriptor.NewAppliance $context
                    if (-not $Start) {
                        Write-Host ''
                        Write-Host "$($providerDescriptor.Name) delivers the UAG settings over a channel that only exists while the guest is running, so the appliance is being started now even though -Start was not given. There is no way to configure it while it is stopped." -ForegroundColor Yellow
                    }
                    $null = & $providerDescriptor.StartAppliance $context
                    $started = $true
                    $null = & $providerDescriptor.ApplyConfiguration $context
                }

                if ($started -and $Wait) {
                    $job.Health = & $providerDescriptor.TestHealth $context
                    Write-UagHealthReport -Report $job.Health
                }

                if (-not $started) {
                    Write-Host ''
                    Write-Host "'$appliance' is created and STOPPED, and has never booted." -ForegroundColor Green
                    Write-Host 'Read the configuration back and confirm it before the first boot:' -ForegroundColor Cyan
                    if ($providerDescriptor.Name -eq 'Proxmox') {
                        Write-Host "  ssh $($target.Destination) qm config $($job.Plan.Vmid)"
                        Write-Host "Then start it:  ssh $($target.Destination) qm start $($job.Plan.Vmid)"
                    }
                    else {
                        Write-Host "  Get-VM -Name $appliance | Get-VMNetworkAdapter | Get-VMNetworkAdapterVlan"
                        Write-Host "Then start it:  Start-VM -Name $appliance"
                    }
                    Write-Host 'Or re-run this command with -Start -Wait to do it automatically.' -ForegroundColor Cyan
                }

                $job.Status = 'Succeeded'
            }
            else {
                # --- delegated providers ---------------------------------------
                $job.Preflight = & $providerDescriptor.TestPrerequisite $context
                Write-UagPreflightReport -Report $job.Preflight

                if (-not $job.Preflight.Passed) {
                    throw "Preflight failed with $($job.Preflight.Failed) blocking problem(s). The Omnissa script was not launched and the platform was not contacted."
                }

                if ($dryRun) {
                    $job.Status = 'DryRun'
                    $null = Add-UagStageResult -Context $context -Stage 'DryRun' -Status 'Planned' `
                        -Message "Dry run complete. For a delegated provider the dry run is local only: the INI and the image were validated and the Omnissa script was NOT launched, so the platform was never contacted."
                    Write-Host ''
                    Write-Host 'Dry run complete (local validation only; the platform was not contacted).' -ForegroundColor Green
                    return (Complete-UagDeploymentJob -Job $job -Context $context)
                }

                if (-not $PSCmdlet.ShouldProcess(
                        "$appliance on $($providerDescriptor.DisplayName)",
                        "Run the Omnissa deployment script, which will create the appliance")) {
                    $job.Status = 'Cancelled'
                    return (Complete-UagDeploymentJob -Job $job -Context $context)
                }

                $delegated = & $providerDescriptor.Deploy $context $VendorArgument
                $job.Created = $delegated
                $job.Status = if ($delegated.Succeeded) { 'SucceededUnverified' } else { 'Failed' }

                if ($delegated.Succeeded -and $Wait) {
                    $job.Health = Test-UagHealth -Configuration $config -TimeoutSeconds $TimeoutSeconds
                    Write-UagHealthReport -Report $job.Health
                }
            }

            return (Complete-UagDeploymentJob -Job $job -Context $context)
        }
        catch {
            $job.Status = 'Failed'
            $job.Error = Protect-UagSecretString $_.Exception.Message
            $null = Add-UagStageResult -Context $context -Stage 'Deployment' -Status 'Failed' -Message $job.Error

            Write-Host ''
            Write-Host "Deployment of '$appliance' failed: $($job.Error)" -ForegroundColor Red
            if ($context.Owned.Count -gt 0) {
                Write-Host ''
                Write-Host "This job created $($context.Owned.Count) resource(s) before failing. They were NOT removed automatically:" -ForegroundColor Yellow
                foreach ($owned in $context.Owned) { Write-Host "  $($owned.Kind): $($owned.Reference)" -ForegroundColor Yellow }
                Write-Host 'Inspect them before cleaning up. To remove exactly these, run:' -ForegroundColor Yellow
                Write-Host "  Remove-UagDeployment -JobId $($context.JobId) -Confirm" -ForegroundColor Yellow
            }

            $null = Complete-UagDeploymentJob -Job $job -Context $context
            throw
        }
    }
}

function Complete-UagDeploymentJob {
    <#
    .SYNOPSIS
        Finalises a deployment job: attaches stage results and persists sanitised state.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)] $Job,
        [Parameter(Mandatory = $true)] $Context
    )

    $Job.FinishedAt = Get-Date
    $Job.Stages = $Context.Result.ToArray()
    Save-UagDeploymentState -Job $Job -Context $Context
    Write-UagLog -Activity 'deploy:end' -Message "Job $($Job.JobId) finished with status '$($Job.Status)' after $([math]::Round(($Job.FinishedAt - $Job.StartedAt).TotalSeconds, 1))s."
    return $Job
}

function Save-UagDeploymentState {
    <#
    .SYNOPSIS
        Writes a redacted record of a deployment job so it can be reconciled or retried later.

    .DESCRIPTION
        The seed, settingsJSON and every secret-looking value are excluded. What is kept
        is what a later run needs: the appliance, the provider, the plan, each stage with
        its status and task id, and the list of resources this job created, so that
        Remove-UagDeployment can clean up exactly those and nothing else.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)] $Job,
        [Parameter(Mandatory = $true)] $Context
    )

    try {
        $dir = Join-Path (Get-UagDataRoot) 'state'
        if (-not (Test-Path -LiteralPath $dir)) {
            $null = New-Item -ItemType Directory -Path $dir -Force -WhatIf:$false
            Protect-UagDirectory -Path $dir
        }

        $record = [ordered]@{
            jobId      = $Job.JobId
            appliance  = $Job.Appliance
            provider   = $Job.Provider
            mode       = $Job.Mode
            dryRun     = $Job.DryRun
            status     = $Job.Status
            startedAt  = $Job.StartedAt.ToString('o')
            finishedAt = if ($Job.FinishedAt) { $Job.FinishedAt.ToString('o') } else { $null }
            error      = $Job.Error
            target     = if ($Context.Target) { $Context.Target.Destination } else { $null }
            node       = if ($Context.Discovered.ContainsKey('Node')) { $Context.Discovered['Node'] } else { $null }
            seedSha256 = if ($Job.Seed) { $Job.Seed.Sha256 } else { $null }
            plan       = if ($Job.Plan -and ($Job.Plan.PSObject.TypeNames -contains 'Uag.HyperVPlan')) {
                [ordered]@{
                    kind       = 'hyperv'
                    name       = $Job.Plan.Name
                    generation = $Job.Plan.Generation
                    cores      = $Job.Plan.Cores
                    memory     = $Job.Plan.MemoryMb
                    vhdx       = $Job.Plan.VhdxPath
                    nics       = @($Job.Plan.Nic | ForEach-Object {
                            $vlan = switch ($_.VlanMode) {
                                'access' { "vlan=$($_.VlanId)" }
                                'trunk' { "trunk=$($_.TrunkVlanList -join ';')" }
                                default { 'untagged' }
                            }
                            "nic$($_.Index)=$($_.SwitchName),$vlan"
                        })
                }
            }
            elseif ($Job.Plan) {
                [ordered]@{
                    kind          = 'proxmox'
                    vmid          = $Job.Plan.Vmid
                    name          = $Job.Plan.Name
                    diskStorage   = $Job.Plan.DiskStorage
                    snippetVolume = $Job.Plan.SnippetVolume
                    cores         = $Job.Plan.Cores
                    memory        = $Job.Plan.Memory
                    smbios1       = $Job.Plan.Smbios1
                    nics          = @($Job.Plan.Nic | ForEach-Object {
                            $tag = if ($_.Vlan) { ",tag=$($_.Vlan)" } else { '' }
                            "net$($_.Index)=$($_.Bridge)$tag"
                        })
                }
            }
            else { $null }
            owned      = @($Context.Owned | ForEach-Object { [ordered]@{ kind = $_.Kind; reference = [string]$_.Reference } })
            stages     = @($Job.Stages | ForEach-Object {
                    [ordered]@{
                        timestamp = $_.Timestamp.ToString('o')
                        stage     = $_.Stage
                        status    = $_.Status
                        taskId    = $_.TaskId
                        message   = $_.Message
                    }
                })
        }

        $file = Join-Path $dir "$($Job.StartedAt.ToString('yyyyMMdd-HHmmss'))-$($Job.Appliance)-$($Job.JobId.Substring(0, 8)).json"
        $json = Protect-UagSecretString ($record | ConvertTo-Json -Depth 8)
        [System.IO.File]::WriteAllText($file, $json, [System.Text.UTF8Encoding]::new($false))
        Write-UagLog -Level Trace -Activity 'state:save' -Message "Wrote job state to '$file'."
    }
    catch {
        Write-Warning "Could not persist deployment state: $($_.Exception.Message). The deployment itself is unaffected."
    }
}

function Get-UagPlannedAddress {
    <#
    .SYNOPSIS
        Describes how one NIC will be addressed, for the plan output.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)] $Configuration,
        [Parameter(Mandatory = $true)] [int] $Index
    )

    $ip = Get-UagSetting -Configuration $Configuration -Section 'General' -Name "ip$Index"
    $netmask = Get-UagSetting -Configuration $Configuration -Section 'General' -Name "netmask$Index"
    $mode = Get-UagSetting -Configuration $Configuration -Section 'General' -Name "ipMode$Index" `
        -Default $(if ($ip) { 'STATICV4' } else { 'DHCPV4' })

    if ($ip) { return "$mode $ip/$netmask" }
    return "$mode (address from DHCP)"
}

function Write-UagDeploymentPlan {
    <#
    .SYNOPSIS
        Prints the resolved plan so an operator can read it before anything is changed.

    .DESCRIPTION
        Handles both plan shapes. The VLAN line is always printed, including when no
        VLAN is set, because 'untagged' is a decision worth seeing before an appliance
        is placed on a trunked switch.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)] $Plan,
        [Parameter(Mandatory = $true)] $Configuration,
        [AllowNull()] $Seed
    )

    Write-Host 'Plan' -ForegroundColor Cyan

    if ($Plan.PSObject.TypeNames -contains 'Uag.HyperVPlan') {
        Write-Host "  VM               '$($Plan.Name)'  on Hyper-V host '$($Plan.Node)'"
        Write-Host "  Hardware         Generation $($Plan.Generation), $($Plan.Cores) vCPU, $($Plan.MemoryMb) MB$(if ($Plan.DynamicMemory) { ' (dynamic memory)' })"
        Write-Host "  Disk             '$($Plan.VhdxPath)', a full copy of '$($Plan.SourceVhdx)'"
        Write-Host "  Settings channel Hyper-V key-value pairs, pushed after the appliance starts"
        foreach ($nic in $Plan.Nic) {
            $vlan = switch ($nic.VlanMode) {
                'access' { "VLAN $($nic.VlanId) (access)" }
                'trunk' { "trunk, allowed $($nic.TrunkVlanList -join ','), native $($nic.NativeVlanId)" }
                default { 'untagged' }
            }
            Write-Host "  NIC $($nic.Index)            '$($nic.AdapterName)' on switch '$($nic.SwitchName)', $vlan"
            Write-Host "                   $(Get-UagPlannedAddress -Configuration $Configuration -Index $nic.Index)"
        }
        Write-Host '  VLAN timing      set with Set-VMNetworkAdapterVlan before the first boot, then read back and asserted'
    }
    else {
        Write-Host "  VM               $($Plan.Vmid)  '$($Plan.Name)'  on node '$($Plan.Node)'"
        Write-Host "  Hardware         $($Plan.Cores) core(s) x $($Plan.Sockets) socket(s), $($Plan.Memory) MB, cpu=$($Plan.Cpu), bios=$($Plan.Bios), scsihw=$($Plan.ScsiHw)"
        Write-Host "  SMBIOS type 1    $(if ($Plan.Smbios1) { $Plan.Smbios1 } else { '(disabled - UAG will probably not provision)' })"
        Write-Host "  Disk             scsi0 on '$($Plan.DiskStorage)'$(if ($Plan.DiskSizeGb) { ", resized to $($Plan.DiskSizeGb) GB" })"
        Write-Host "  Cloud-init       ide2 on '$($Plan.CloudInitStorage)', citype nocloud, cicustom user=$($Plan.SnippetVolume)"
        foreach ($nic in $Plan.Nic) {
            $vlan = if ($nic.Vlan) { "VLAN tag $($nic.Vlan)" } else { 'untagged' }
            if (@($nic.Trunks).Count -gt 0) { $vlan += ", trunks $(@($nic.Trunks) -join ';')" }
            Write-Host "  net$($nic.Index)             $($Plan.NicModel) on '$($nic.Bridge)', $vlan"
            Write-Host "                   $(Get-UagPlannedAddress -Configuration $Configuration -Index $nic.Index)"
        }
    }

    if ($Seed) {
        Write-Host "  Settings         $($Seed.KeyCount) key(s), settingsJSON: $(if ($Seed.HasSettingsJson) { 'yes' } else { 'NO' }), sha256 $($Seed.Sha256.Substring(0, 16))..."
    }
    Write-Host ''
}

function Write-UagPreflightReport {
    <#
    .SYNOPSIS
        Prints a preflight report as a readable table with the remedy for each failure.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)] $Report)

    Write-Host 'Preflight' -ForegroundColor Cyan
    foreach ($check in $Report.Checks) {
        $colour = switch ($check.State) { 'Pass' { 'Green' } 'Warn' { 'Yellow' } 'Fail' { 'Red' } default { 'DarkGray' } }
        $symbol = switch ($check.State) { 'Pass' { 'ok  ' } 'Warn' { 'warn' } 'Fail' { 'FAIL' } default { 'skip' } }
        Write-Host ("  [{0}] {1,-24} {2}" -f $symbol, $check.Check, $check.Detail) -ForegroundColor $colour
        if ($check.Remedy -and $check.State -ne 'Pass') {
            Write-Host ("         -> {0}" -f $check.Remedy) -ForegroundColor $colour
        }
    }
    Write-Host ''
}

function Write-UagHealthReport {
    <#
    .SYNOPSIS
        Prints a health report, keeping "running", "configured" and "healthy" distinct.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)] $Report)

    Write-Host 'Health' -ForegroundColor Cyan
    foreach ($check in $Report.Checks) {
        $colour = switch ($check.State) { 'Pass' { 'Green' } 'Warn' { 'Yellow' } 'Fail' { 'Red' } 'Unverified' { 'Yellow' } default { 'DarkGray' } }
        Write-Host ("  [{0,-10}] {1,-22} {2}" -f $check.State, $check.Check, $check.Detail) -ForegroundColor $colour
    }
    Write-Host ''
    Write-Host 'A reachable Admin UI proves the network and the admin password were applied.' -ForegroundColor DarkYellow
    Write-Host 'It does NOT prove any edge service works. Verify those from the Admin UI and from a client.' -ForegroundColor DarkYellow
    Write-Host ''
}
