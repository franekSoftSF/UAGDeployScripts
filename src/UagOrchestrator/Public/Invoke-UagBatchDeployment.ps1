function Invoke-UagBatchDeployment {
    <#
    .SYNOPSIS
        Deploys many UAG appliances from many INI files, in sequence or in bounded parallel.

    .DESCRIPTION
        Everything that needs an operator happens once, up front, before any deployment
        starts. After that the run is unattended.

            1. load and validate every INI file
            2. run the platform preflight for every appliance
            3. stop here if any appliance fails preflight, unless -ContinueOnInvalid
            4. ask once for the passwords, and build every cloud-init seed, which is
               where the Omnissa vendor module may prompt
            5. deploy, in the chosen mode

        Modes:
          Sequential  one appliance at a time, in file order. Easiest to read, and the
                      only mode where -OnError Stop halts immediately.
          Parallel    waves of -MaxConcurrency appliances. Within a wave the appliances
                      run concurrently; between waves the run can be stopped. This is
                      the honest shape of bounded parallelism here: PowerShell cannot
                      cancel work already dispatched into a wave, so -OnError Stop means
                      "schedule no further waves" and the current wave finishes.

        -WhatIf runs steps 1 to 3 for every appliance and then stops, so a whole project
        can be dry-run in one command without touching anything.

    .PARAMETER Path
        INI files, a directory of them, or a wildcard. Accepts pipeline input from
        Get-ChildItem.

    .PARAMETER Mode
        Sequential (default) or Parallel.

    .PARAMETER MaxConcurrency
        Appliances per wave in Parallel mode. Defaults to 2, which is deliberately low:
        each appliance imports a disk image, and several concurrent imports will
        saturate a single node's storage.

    .PARAMETER OnError
        Stop (default) or Continue. Stop halts scheduling after a failure; already
        dispatched work still finishes. Continue deploys every remaining appliance and
        reports the failures at the end.

    .PARAMETER ContinueOnInvalid
        Deploy the appliances that passed preflight even though others failed, instead of
        refusing the whole batch.

    .PARAMETER SkipSucceeded
        Skip appliances that already have a recorded successful job, so an interrupted
        batch can be re-run without redeploying what worked. Matching is by appliance
        name and provider.

    .PARAMETER RootPassword
        Root password used for every appliance in the batch. Prompted for once when omitted.

    .PARAMETER AdminPassword
        Admin UI password used for every appliance. Prompted for once when omitted.

    .PARAMETER NoAdminPassword
        Do not set an Admin UI password.

    .PARAMETER VendorModule
        Path to uagdeploy.psm1, used to build settingsJSON.

    .PARAMETER WithoutSettingsJson
        Build seeds with no settingsJSON. Needed when the vendor bundle is unavailable.

    .PARAMETER Start
        Boot each appliance after creating it.

    .PARAMETER Wait
        After -Start, run the health checks for each appliance.

    .PARAMETER AcceptUntested
        Allow provider stages declared Untested.

    .OUTPUTS
        Uag.BatchResult with one Uag.DeploymentJob per appliance plus a summary.

    .EXAMPLE
        Invoke-UagBatchDeployment -Path .\examples\batch\*.ini -WhatIf
        Validates and dry-runs ten appliance definitions. Nothing is changed.

    .EXAMPLE
        Invoke-UagBatchDeployment -Path .\examples\batch\*.ini -Mode Parallel -MaxConcurrency 2 -Start
        Two at a time, unattended after the password prompt.

    .EXAMPLE
        Invoke-UagBatchDeployment -Path .\examples\batch\*.ini -SkipSucceeded -OnError Continue
        Resumes an interrupted batch.
    #>
    [CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true, Position = 0, ValueFromPipeline = $true, ValueFromPipelineByPropertyName = $true)]
        [Alias('FullName')]
        [ValidateNotNullOrEmpty()]
        [string[]] $Path,

        [ValidateSet('Sequential', 'Parallel')]
        [string] $Mode = 'Sequential',

        [ValidateRange(1, 16)]
        [int] $MaxConcurrency = 2,

        [ValidateSet('Stop', 'Continue')]
        [string] $OnError = 'Stop',

        [switch] $ContinueOnInvalid,
        [switch] $SkipSucceeded,

        [System.Security.SecureString] $RootPassword,
        [System.Security.SecureString] $AdminPassword,
        [switch] $NoAdminPassword,

        [string] $VendorModule,
        [switch] $WithoutSettingsJson,

        [switch] $Start,
        [switch] $Wait,
        [switch] $AcceptUntested
    )

    begin {
        $collected = [System.Collections.Generic.List[string]]::new()
    }

    process {
        foreach ($entry in $Path) {
            if (Test-Path -LiteralPath $entry -PathType Container) {
                foreach ($file in Get-ChildItem -LiteralPath $entry -Filter '*.ini' | Sort-Object Name) { $collected.Add($file.FullName) }
            }
            elseif (Test-Path -LiteralPath $entry) {
                $collected.Add((Resolve-Path -LiteralPath $entry).Path)
            }
            else {
                foreach ($file in Get-ChildItem -Path $entry -ErrorAction SilentlyContinue | Sort-Object Name) { $collected.Add($file.FullName) }
            }
        }
    }

    end {
        $files = @($collected | Select-Object -Unique)
        if ($files.Count -eq 0) { throw "No INI files matched: $($Path -join ', ')" }

        $dryRun = [bool]$WhatIfPreference
        $batchId = [guid]::NewGuid().ToString()

        Write-Host ''
        Write-Host ("=" * 78) -ForegroundColor DarkGray
        Write-Host "  Batch $($batchId.Substring(0, 8)): $($files.Count) appliance definition(s)" -ForegroundColor Cyan
        Write-Host "  mode $Mode$(if ($Mode -eq 'Parallel') { ", max $MaxConcurrency per wave" }), on error: $OnError" -ForegroundColor DarkGray
        if ($dryRun) { Write-Host '  DRY RUN: nothing will be changed on any platform.' -ForegroundColor Yellow }
        Write-Host ("=" * 78) -ForegroundColor DarkGray

        # ---------------------------------------------------- 1 & 2: validate
        Write-Host ''
        Write-Host 'Validating and running preflight for every appliance...' -ForegroundColor Cyan
        $plans = [System.Collections.Generic.List[object]]::new()

        foreach ($file in $files) {
            $label = Split-Path -Leaf $file
            try {
                $report = Test-UagConfiguration -Path $file -AcceptUntested:$AcceptUntested
                $symbol = if ($report.Valid) { 'ok  ' } else { 'FAIL' }
                $colour = if ($report.Valid) { 'Green' } else { 'Red' }
                Write-Host ("  [{0}] {1,-34} {2} appliance '{3}' -> {4}, {5} warning(s)" -f
                    $symbol, $label, '', $report.Appliance, $report.Provider, $report.Warnings) -ForegroundColor $colour
                if (-not $report.Valid) {
                    foreach ($check in ($report.Checks | Where-Object { $_.State -eq 'Fail' })) {
                        Write-Host "         $($check.Check): $($check.Detail)" -ForegroundColor Red
                        if ($check.Remedy) { Write-Host "         -> $($check.Remedy)" -ForegroundColor Red }
                    }
                }
                $plans.Add([pscustomobject]@{ Path = $file; Label = $label; Report = $report; Skip = (-not $report.Valid); SkipReason = if ($report.Valid) { $null } else { "preflight failed with $($report.Failed) problem(s)" } })
            }
            catch {
                Write-Host ("  [FAIL] {0,-34} {1}" -f $label, $_.Exception.Message) -ForegroundColor Red
                $plans.Add([pscustomobject]@{ Path = $file; Label = $label; Report = $null; Skip = $true; SkipReason = $_.Exception.Message })
            }
        }

        # ------------------------------------------------- 3: gate on validity
        $invalid = @($plans | Where-Object { $_.Skip })
        if ($invalid.Count -gt 0 -and -not $ContinueOnInvalid) {
            throw "$($invalid.Count) of $($files.Count) appliance definition(s) failed validation: $(($invalid.Label) -join ', '). Nothing was deployed. Fix them, or re-run with -ContinueOnInvalid to deploy only the ones that passed."
        }

        # ----------------------------------------- 3b: skip already-successful
        if ($SkipSucceeded) {
            $previous = @(Get-UagDeploymentState -Last 10000)
            foreach ($plan in $plans) {
                if ($plan.Skip -or -not $plan.Report) { continue }
                $match = $previous | Where-Object {
                    $_.Appliance -eq $plan.Report.Appliance -and
                    $_.Provider -eq $plan.Report.Provider -and
                    -not $_.DryRun -and
                    $_.Status -in @('Succeeded', 'SucceededUnverified')
                } | Select-Object -First 1
                if ($match) {
                    $plan.Skip = $true
                    $plan.SkipReason = "already deployed successfully by job $($match.JobId.Substring(0, 8)) at $($match.StartedAt.ToString('yyyy-MM-dd HH:mm'))"
                    Write-Host "  [skip] $($plan.Label): $($plan.SkipReason)" -ForegroundColor DarkGray
                }
            }
        }

        $deployable = @($plans | Where-Object { -not $_.Skip })
        Write-Host ''
        Write-Host "$($deployable.Count) appliance(s) ready to deploy, $(@($plans | Where-Object { $_.Skip }).Count) skipped." -ForegroundColor Cyan

        if ($dryRun) {
            Write-Host ''
            Write-Host 'Dry run complete. Preflight ran for every appliance and nothing was changed.' -ForegroundColor Green
            return (New-UagBatchResult -BatchId $batchId -Plans $plans -Jobs @() -Mode $Mode -DryRun $true)
        }
        if ($deployable.Count -eq 0) {
            return (New-UagBatchResult -BatchId $batchId -Plans $plans -Jobs @() -Mode $Mode -DryRun $false)
        }

        if (-not $PSCmdlet.ShouldProcess(
                "$($deployable.Count) appliance(s): $(($deployable.Label) -join ', ')",
                "Deploy ($Mode$(if ($Mode -eq 'Parallel') { ", $MaxConcurrency at a time" }))")) {
            return (New-UagBatchResult -BatchId $batchId -Plans $plans -Jobs @() -Mode $Mode -DryRun $false)
        }

        # ------------------------------------- 4: credentials and seeds, once
        #
        # Each definition is parsed once here and carried on its plan, because the next
        # three steps all need it and re-reading the file three times invites the three
        # reads to disagree.
        foreach ($plan in $deployable) {
            $plan | Add-Member -NotePropertyName 'Configuration' -NotePropertyValue (Import-UagIni -Path $plan.Path) -Force
            $declared = @(Get-UagSecretReference -Configuration $plan.Configuration)

            $broken = @($declared | Where-Object { -not $_.IsReference })
            if ($broken.Count -gt 0) { throw "'$($plan.Label)': $($broken[0].Problem)" }

            $plan | Add-Member -NotePropertyName 'HasRootReference' `
                -NotePropertyValue ([bool](@($declared | Where-Object { $_.Key -eq 'rootPassword' }).Count)) -Force
            $plan | Add-Member -NotePropertyName 'HasAdminReference' `
                -NotePropertyValue ([bool](@($declared | Where-Object { $_.Key -eq 'adminPassword' }).Count)) -Force
        }

        # Prompt only for what the vault does not already answer. When every appliance
        # names its own root password, this asks nothing at all - which is the whole
        # point: the alternative to per-appliance secrets is not ten prompts, it is one
        # password shared across the estate.
        $needRootPrompt = @($deployable | Where-Object { -not $_.HasRootReference }).Count
        $needAdminPrompt = @($deployable | Where-Object { -not $_.HasAdminReference }).Count

        if (-not $RootPassword -and $needRootPrompt -gt 0) {
            $forWhich = if ($needRootPrompt -eq $deployable.Count) { "all $($deployable.Count) appliance(s)" } else { "the $needRootPrompt appliance(s) without a [Secrets] reference" }
            $RootPassword = Read-Host "Appliance root password (used for $forWhich)" -AsSecureString
            if ($RootPassword.Length -eq 0) { throw 'A root password is required.' }
        }
        if (-not $AdminPassword -and -not $NoAdminPassword -and $needAdminPrompt -gt 0) {
            $AdminPassword = Read-Host 'Admin UI password for the appliances without a [Secrets] reference (press Enter to skip)' -AsSecureString
            if ($AdminPassword.Length -eq 0) { $AdminPassword = $null }
        }

        # Resolved per appliance, and stored on the plan rather than passed around as one
        # batch-wide pair, so an appliance with its own reference genuinely gets its own
        # password instead of the shared one.
        foreach ($plan in $deployable) {
            $resolved = Resolve-UagApplianceSecret -Configuration $plan.Configuration `
                -RootPassword $(if ($plan.HasRootReference) { $null } else { $RootPassword }) `
                -AdminPassword $(if ($plan.HasAdminReference) { $null } else { $AdminPassword })

            $plan | Add-Member -NotePropertyName 'RootPassword' -NotePropertyValue $resolved.RootPassword -Force
            $plan | Add-Member -NotePropertyName 'AdminPassword' -NotePropertyValue $resolved.AdminPassword -Force

            if ($resolved.FromVault.Count -gt 0) {
                Write-Host "  $($plan.Label): $($resolved.FromVault -join ' and ') from the vault." -ForegroundColor DarkGray
                Write-UagLog -Activity 'secret:apply' -Message "'$($plan.Label)': $($resolved.FromVault -join ', ') came from the vault."
            }
        }

        Write-Host ''
        Write-Host 'Building cloud-init seeds. This is the last step that may ask you anything.' -ForegroundColor Cyan

        foreach ($plan in $deployable) {
            $config = $plan.Configuration
            $provider = Resolve-UagProvider -Configuration $config
            if ($provider.Mode -ne 'Native') {
                # Delegated providers build their own payload inside the vendor script,
                # which prompts. Those cannot run unattended in a wave.
                $plan | Add-Member -NotePropertyName 'Seed' -NotePropertyValue $null -Force
                $plan | Add-Member -NotePropertyName 'Delegated' -NotePropertyValue $true -Force

                # A parallel wave re-imports the module in a fresh runspace, which has no
                # unlocked vault and no console to prompt at. A native appliance is fine
                # because its passwords are already inside the seed built here; a
                # delegated one would ask the vendor script's questions into a void.
                if ($Mode -eq 'Parallel') {
                    throw "'$($plan.Label)' uses the delegated '$($provider.Name)' provider, which builds its own payload by prompting inside the Omnissa script. That cannot run in a parallel wave. Use -Mode Sequential for this batch."
                }
                continue
            }

            $settingsJson = $null
            if (-not $WithoutSettingsJson) {
                $moduleCandidate = $VendorModule
                if (-not $moduleCandidate) { $moduleCandidate = Get-UagSetting -Configuration $config -Section 'Orchestrator' -Name 'vendorModule' }
                if (-not $moduleCandidate) {
                    try { $moduleCandidate = Join-Path (Resolve-UagVendorBundle -Configuration $config) 'uagdeploy.psm1' }
                    catch { Write-Verbose $_.Exception.Message }
                }
                if (-not $moduleCandidate) {
                    throw "No Omnissa vendor module was found for '$($plan.Label)', so settingsJSON cannot be built. Set [Orchestrator] vendorModule or vendorBundle, pass -VendorModule, or pass -WithoutSettingsJson."
                }
                Write-Host "  $($plan.Label): building settingsJSON..." -ForegroundColor DarkGray
                $settingsJson = New-UagSettingsJson -Configuration $config -VendorModule $moduleCandidate
            }

            $seedParams = @{ Configuration = $config; RootPassword = $plan.RootPassword; AllowUnverifiedKeys = $AcceptUntested }
            if ($plan.AdminPassword) { $seedParams['AdminPassword'] = $plan.AdminPassword }
            if ($settingsJson) { $seedParams['SettingsJson'] = $settingsJson } else { $seedParams['WithoutSettingsJson'] = $true }

            $plan | Add-Member -NotePropertyName 'Seed' -NotePropertyValue (New-UagUserData @seedParams -WarningAction SilentlyContinue) -Force
            $plan | Add-Member -NotePropertyName 'Delegated' -NotePropertyValue $false -Force
            $settingsJson = $null
            Write-Host "  $($plan.Label): seed ready (sha256 $($plan.Seed.Sha256.Substring(0, 16))...)" -ForegroundColor DarkGray
        }

        # ----------------------------------------------------------- 5: deploy
        $jobs = [System.Collections.Generic.List[object]]::new()
        $stopScheduling = $false
        $modulePath = Join-Path $script:UagModuleRoot 'UagOrchestrator.psd1'

        $deployArguments = @{
            Start          = [bool]$Start
            Wait           = [bool]$Wait
            AcceptUntested = [bool]$AcceptUntested
        }

        if ($Mode -eq 'Sequential') {
            foreach ($plan in $deployable) {
                if ($stopScheduling) {
                    Write-Host "  [skip] $($plan.Label): scheduling stopped after an earlier failure." -ForegroundColor DarkGray
                    $plan.Skip = $true
                    $plan.SkipReason = 'scheduling stopped after an earlier failure'
                    continue
                }
                $job = Invoke-UagBatchItem -Plan $plan -RootPassword $plan.RootPassword -AdminPassword $plan.AdminPassword `
                    -NoAdminPassword:$NoAdminPassword -WithoutSettingsJson:$WithoutSettingsJson -Argument $deployArguments
                $jobs.Add($job)
                if ($job.Status -eq 'Failed' -and $OnError -eq 'Stop') {
                    $stopScheduling = $true
                    Write-Host ''
                    Write-Host "'$($plan.Label)' failed and -OnError is Stop, so no further appliances will be started." -ForegroundColor Yellow
                }
            }
        }
        else {
            $waves = [System.Collections.Generic.List[object]]::new()
            for ($i = 0; $i -lt $deployable.Count; $i += $MaxConcurrency) {
                $waves.Add(@($deployable[$i..([Math]::Min($i + $MaxConcurrency - 1, $deployable.Count - 1))]))
            }

            $waveNumber = 0
            foreach ($wave in $waves) {
                $waveNumber++
                if ($stopScheduling) {
                    foreach ($plan in $wave) {
                        $plan.Skip = $true
                        $plan.SkipReason = 'scheduling stopped after an earlier failure'
                        Write-Host "  [skip] $($plan.Label): scheduling stopped after an earlier failure." -ForegroundColor DarkGray
                    }
                    continue
                }

                Write-Host ''
                Write-Host "Wave $waveNumber of $($waves.Count): $(($wave | ForEach-Object { $_.Label }) -join ', ')" -ForegroundColor Cyan

                $waveJobs = $wave | ForEach-Object -ThrottleLimit $MaxConcurrency -Parallel {
                    Import-Module $using:modulePath -Force -ErrorAction Stop
                    $plan = $_
                    $arguments = $using:deployArguments
                    try {
                        $parameters = @{
                            Path           = $plan.Path
                            Start          = $arguments.Start
                            Wait           = $arguments.Wait
                            AcceptUntested = $arguments.AcceptUntested
                            Confirm        = $false
                            ErrorAction    = 'Stop'
                        }
                        if ($plan.Seed) { $parameters['Seed'] = $plan.Seed }
                        Invoke-UagDeployment @parameters
                    }
                    catch {
                        [pscustomobject]@{
                            PSTypeName = 'Uag.DeploymentJob'
                            JobId      = [guid]::NewGuid().ToString()
                            Appliance  = $plan.Report.Appliance
                            Provider   = $plan.Report.Provider
                            Mode       = 'Native'
                            DryRun     = $false
                            StartedAt  = Get-Date
                            FinishedAt = Get-Date
                            Status     = 'Failed'
                            Stages     = @()
                            Error      = $_.Exception.Message
                        }
                    }
                }

                foreach ($job in @($waveJobs)) {
                    $jobs.Add($job)
                    $colour = if ($job.Status -like 'Succeeded*') { 'Green' } else { 'Red' }
                    Write-Host "  [$($job.Status)] $($job.Appliance)$(if ($job.Error) { ": $($job.Error)" })" -ForegroundColor $colour
                }

                if ($OnError -eq 'Stop' -and @($waveJobs | Where-Object { $_.Status -eq 'Failed' }).Count -gt 0) {
                    $stopScheduling = $true
                    Write-Host ''
                    Write-Host "A appliance in wave $waveNumber failed and -OnError is Stop. The rest of this wave had already been dispatched and ran to completion; no further waves will start." -ForegroundColor Yellow
                }
            }
        }

        return (New-UagBatchResult -BatchId $batchId -Plans $plans -Jobs $jobs.ToArray() -Mode $Mode -DryRun $false)
    }
}

function Invoke-UagBatchItem {
    <#
    .SYNOPSIS
        Deploys one appliance inside a batch, turning a thrown error into a Failed job.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)] $Plan,
        [AllowNull()] [System.Security.SecureString] $RootPassword,
        [AllowNull()] [System.Security.SecureString] $AdminPassword,
        [switch] $NoAdminPassword,
        [switch] $WithoutSettingsJson,
        [hashtable] $Argument = @{}
    )

    $parameters = @{
        Path           = $Plan.Path
        Start          = [bool]$Argument['Start']
        Wait           = [bool]$Argument['Wait']
        AcceptUntested = [bool]$Argument['AcceptUntested']
        Confirm        = $false
        ErrorAction    = 'Stop'
    }

    if ($Plan.PSObject.Properties.Name -contains 'Seed' -and $Plan.Seed) {
        $parameters['Seed'] = $Plan.Seed
    }
    else {
        # Delegated provider: the vendor script builds its own payload and may prompt.
        if ($RootPassword) { $parameters['RootPassword'] = $RootPassword }
        if ($AdminPassword) { $parameters['AdminPassword'] = $AdminPassword }
        if ($NoAdminPassword) { $parameters['NoAdminPassword'] = $true }
        if ($WithoutSettingsJson) { $parameters['WithoutSettingsJson'] = $true }
    }

    try {
        return Invoke-UagDeployment @parameters
    }
    catch {
        return [pscustomobject]@{
            PSTypeName = 'Uag.DeploymentJob'
            JobId      = [guid]::NewGuid().ToString()
            Appliance  = if ($Plan.Report) { $Plan.Report.Appliance } else { $Plan.Label }
            Provider   = if ($Plan.Report) { $Plan.Report.Provider } else { 'unknown' }
            Mode       = 'Native'
            DryRun     = $false
            StartedAt  = Get-Date
            FinishedAt = Get-Date
            Status     = 'Failed'
            Stages     = @()
            Error      = Protect-UagSecretString $_.Exception.Message
        }
    }
}

function New-UagBatchResult {
    <#
    .SYNOPSIS
        Summarises a batch run.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)] [string] $BatchId,
        [Parameter(Mandatory = $true)] $Plans,
        [Parameter(Mandatory = $true)] [AllowEmptyCollection()] $Jobs,
        [Parameter(Mandatory = $true)] [string] $Mode,
        [Parameter(Mandatory = $true)] [bool] $DryRun
    )

    $succeeded = @($Jobs | Where-Object { $_.Status -like 'Succeeded*' })
    $failed = @($Jobs | Where-Object { $_.Status -eq 'Failed' })
    $skipped = @($Plans | Where-Object { $_.Skip })

    Write-Host ''
    Write-Host ("-" * 78) -ForegroundColor DarkGray
    Write-Host "Batch $($BatchId.Substring(0, 8)) summary" -ForegroundColor Cyan
    Write-Host "  definitions  $(@($Plans).Count)"
    Write-Host "  deployed     $($succeeded.Count)" -ForegroundColor $(if ($succeeded.Count -gt 0) { 'Green' } else { 'DarkGray' })
    Write-Host "  failed       $($failed.Count)" -ForegroundColor $(if ($failed.Count -gt 0) { 'Red' } else { 'DarkGray' })
    Write-Host "  skipped      $($skipped.Count)" -ForegroundColor DarkGray
    if ($failed.Count -gt 0) {
        Write-Host ''
        Write-Host 'Failed appliances (their partially created resources were NOT removed):' -ForegroundColor Red
        foreach ($job in $failed) {
            Write-Host "  $($job.Appliance): $($job.Error)" -ForegroundColor Red
            Write-Host "    inspect: Get-UagDeploymentState -JobId $($job.JobId.Substring(0, 8)) -Detailed" -ForegroundColor DarkGray
        }
    }
    Write-Host ("-" * 78) -ForegroundColor DarkGray
    Write-Host ''

    Write-UagLog -Activity 'batch' -Message "Batch $BatchId ($Mode, dry run $DryRun): $($succeeded.Count) deployed, $($failed.Count) failed, $($skipped.Count) skipped."

    return [pscustomobject]@{
        PSTypeName  = 'Uag.BatchResult'
        BatchId     = $BatchId
        Mode        = $Mode
        DryRun      = $DryRun
        Definitions = @($Plans).Count
        Succeeded   = $succeeded.Count
        Failed      = $failed.Count
        Skipped     = $skipped.Count
        Jobs        = @($Jobs)
        SkippedItem = @($skipped | ForEach-Object { [pscustomobject]@{ File = $_.Label; Reason = $_.SkipReason } })
        AllSucceeded = ($failed.Count -eq 0 -and $succeeded.Count -gt 0)
    }
}
