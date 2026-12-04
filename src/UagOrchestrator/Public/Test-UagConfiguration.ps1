function Test-UagConfiguration {
    <#
    .SYNOPSIS
        Validates an INI file and, unless -Local is given, runs the full platform preflight.

    .DESCRIPTION
        Three layers of checking, each useful on its own:

          1. Parse report     every line the vendor parser would silently drop
          2. Local validation appliance name, NIC count, addressing, password policy
                              interactions, provider section and its mandatory keys,
                              the image file and its checksum
          3. Platform preflight (native providers, unless -Local)
                              connects to the node and checks the plan against reality:
                              storages, the snippets content type, bridges, VMID and
                              name collisions, free space and the required tools

        Nothing is changed anywhere. Layer 3 performs reads only, which is why it is safe
        to run as often as you like, including against a node that is in use.

    .PARAMETER Path
        INI file to check. Accepts several, and accepts pipeline input, so a whole
        project can be validated at once.

    .PARAMETER Configuration
        A Uag.Configuration instead of -Path.

    .PARAMETER Provider
        Target platform. Omit it when it can be resolved from the INI.

    .PARAMETER Local
        Skip the platform preflight and check only what can be checked offline.

    .PARAMETER AcceptUntested
        Do not treat an Untested provider capability as a blocking problem.

    .OUTPUTS
        Uag.ValidationReport per input file. Its Plan property carries the resolved
        provider plan when the platform was contacted, and $null otherwise: with -Local,
        for a delegated provider, or when the plan could not be resolved. Together with
        the checks, that makes this a dry run of everything except the cloud-init seed -
        no appliance password is needed and nothing is uploaded. Use
        Invoke-UagDeployment -WhatIf for the full dry run, which also builds the seed.

    .EXAMPLE
        Test-UagConfiguration -Path .\examples\proxmox-single.ini

    .EXAMPLE
        Get-ChildItem .\examples\batch\*.ini | Test-UagConfiguration -Local
        Validates ten appliance definitions offline, fast.

    .EXAMPLE
        (Test-UagConfiguration -Path .\lab.ini).Checks | Where-Object State -eq 'Fail'
    #>
    [CmdletBinding(DefaultParameterSetName = 'Path')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true, Position = 0, ParameterSetName = 'Path', ValueFromPipeline = $true, ValueFromPipelineByPropertyName = $true)]
        [Alias('FullName')]
        [ValidateNotNullOrEmpty()]
        [string[]] $Path,

        [Parameter(Mandatory = $true, ParameterSetName = 'Configuration')]
        [PSTypeName('Uag.Configuration')] $Configuration,

        [ArgumentCompleter({ param($c, $p, $w) ([string[]]$script:UagProviders.Keys) -like "$w*" })]
        [string] $Provider,

        [switch] $Local,
        [switch] $AcceptUntested
    )

    process {
        $configurations = if ($PSCmdlet.ParameterSetName -eq 'Configuration') {
            @($Configuration)
        }
        else {
            @($Path | ForEach-Object { Import-UagIni -Path $_ })
        }

        foreach ($config in $configurations) {
            $label = if ($config.Path) { Split-Path -Leaf $config.Path } else { 'in-memory' }
            $checks = [System.Collections.Generic.List[object]]::new()

            function Add-ValidationCheck {
                param([string] $Name, [ValidateSet('Pass', 'Fail', 'Warn', 'Skip')][string] $State, [string] $Detail, [string] $Remedy = '')
                $checks.Add([pscustomobject]@{ PSTypeName = 'Uag.Check'; Check = $Name; State = $State; Detail = $Detail; Remedy = $Remedy })
            }

            # ---- layer 1: what the parser saw --------------------------------
            foreach ($warning in $config.Warnings) {
                Add-ValidationCheck 'ini:parse' 'Warn' $warning 'Fix the line, or confirm that losing it is intended.'
            }
            if ($config.Warnings.Count -eq 0) {
                Add-ValidationCheck 'ini:parse' 'Pass' "Parsed cleanly: $($config.Sections.Count) section(s), no dropped lines."
            }

            # ---- layer 2: local semantics ------------------------------------
            $name = Get-UagSetting -Configuration $config -Section 'General' -Name 'name'
            if (-not $name) {
                Add-ValidationCheck 'general:name' 'Fail' '[General] name is not set.' 'Every appliance needs a name of 1 to 32 characters.'
            }
            elseif ($name.Length -gt 32) {
                Add-ValidationCheck 'general:name' 'Fail' "[General] name is $($name.Length) characters." 'UAG allows 1 to 32 characters.'
            }
            else {
                Add-ValidationCheck 'general:name' 'Pass' "Appliance name '$name'."
            }

            try {
                $nicCount = Get-UagNicCount (Get-UagSetting -Configuration $config -Section 'General' -Name 'deploymentOption')
                Add-ValidationCheck 'general:nics' 'Pass' "deploymentOption resolves to $nicCount NIC(s)."
            }
            catch {
                $nicCount = 0
                Add-ValidationCheck 'general:nics' 'Fail' $_.Exception.Message 'Use onenic, twonic or threenic.'
            }

            for ($i = 0; $i -lt $nicCount; $i++) {
                $ipMode = Get-UagSetting -Configuration $config -Section 'General' -Name "ipMode$i"
                $ip = Get-UagSetting -Configuration $config -Section 'General' -Name "ip$i"
                $netmask = Get-UagSetting -Configuration $config -Section 'General' -Name "netmask$i"
                $effective = if ($ipMode) { $ipMode.ToUpperInvariant() } elseif ($ip) { 'STATICV4' } else { 'DHCPV4' }

                if ($effective -eq 'STATICV4') {
                    $problems = @()
                    foreach ($pair in @(@{N = "ip$i"; V = $ip }, @{N = "netmask$i"; V = $netmask })) {
                        if (-not $pair.V) { $problems += "$($pair.N) is missing" }
                        elseif ($pair.V -notmatch '^\d{1,3}(\.\d{1,3}){3}$') { $problems += "$($pair.N)='$($pair.V)' is not an IPv4 address" }
                        else {
                            $parsed = $null
                            if (-not [System.Net.IPAddress]::TryParse($pair.V, [ref]$parsed)) { $problems += "$($pair.N)='$($pair.V)' is not parseable" }
                        }
                    }
                    if ($problems.Count -gt 0) {
                        Add-ValidationCheck "network:nic$i" 'Fail' "NIC $i is STATICV4 but $($problems -join '; ')." "A static NIC needs both ip$i and netmask$i."
                    }
                    else {
                        Add-ValidationCheck "network:nic$i" 'Pass' "NIC $i STATICV4 $ip netmask $netmask."
                    }
                }
                elseif ($effective -eq 'DHCPV4') {
                    Add-ValidationCheck "network:nic$i" 'Pass' "NIC $i uses DHCPV4."
                }
                else {
                    Add-ValidationCheck "network:nic$i" 'Warn' "NIC $i uses ipMode$i='$effective'." 'Only STATICV4 and DHCPV4 are supported on a cloud-init platform (Proxmox, Nutanix, OpenShift). vSphere supports all modes through OVF properties.'
                }
            }

            $defaultGateway = Get-UagSetting -Configuration $config -Section 'General' -Name 'defaultGateway'
            $hasStatic = $false
            for ($i = 0; $i -lt $nicCount; $i++) {
                if (Get-UagSetting -Configuration $config -Section 'General' -Name "ip$i") { $hasStatic = $true }
            }
            if ($hasStatic -and -not $defaultGateway) {
                Add-ValidationCheck 'network:gateway' 'Warn' 'A static IPv4 address is configured but [General] defaultGateway is not set.' 'The appliance will have no default route and the Admin UI will only be reachable from its own subnet.'
            }
            elseif ($defaultGateway) {
                Add-ValidationCheck 'network:gateway' 'Pass' "Default gateway $defaultGateway."
            }

            if (-not (Get-UagSetting -Configuration $config -Section 'General' -Name 'DNS')) {
                Add-ValidationCheck 'network:dns' 'Warn' '[General] DNS is not set.' 'Without DNS the appliance cannot resolve backend host names, which breaks most edge services.'
            }
            else {
                Add-ValidationCheck 'network:dns' 'Pass' "DNS $(Get-UagSetting -Configuration $config -Section 'General' -Name 'DNS')."
            }

            # The vendor module enforces this pairing, and failing it aborts a deployment
            # only after the operator has typed passwords, so catch it up front.
            if ((Get-UagSetting -Configuration $config -Section 'General' -Name 'dsComplianceOS') -eq 'true') {
                $minLen = Get-UagSetting -Configuration $config -Section 'General' -Name 'passwordPolicyMinLen'
                $minClass = Get-UagSetting -Configuration $config -Section 'General' -Name 'passwordPolicyMinClass'
                if ($minLen -ne '15' -or $minClass -ne '4') {
                    Add-ValidationCheck 'security:dsCompliance' 'Fail' "dsComplianceOS=true requires passwordPolicyMinLen=15 and passwordPolicyMinClass=4; found '$minLen' and '$minClass'." 'Set both, or remove dsComplianceOS.'
                }
                else {
                    Add-ValidationCheck 'security:dsCompliance' 'Pass' 'dsComplianceOS=true with the required password policy.'
                }
            }

            if ((Get-UagSetting -Configuration $config -Section 'General' -Name 'sshEnabled') -eq 'true') {
                $passwordSsh = Get-UagSetting -Configuration $config -Section 'General' -Name 'sshPasswordAccessEnabled'
                if ($passwordSsh -ne 'false') {
                    Add-ValidationCheck 'security:ssh' 'Warn' 'sshEnabled=true without sshPasswordAccessEnabled=false: the appliance will accept SSH password logins.' 'For a hardened appliance set sshPasswordAccessEnabled=false and sshKeyAccessEnabled=true, or leave SSH off and use the console.'
                }
                else {
                    Add-ValidationCheck 'security:ssh' 'Pass' 'SSH is enabled with password access disabled.'
                }
            }
            else {
                Add-ValidationCheck 'security:ssh' 'Pass' 'SSH is disabled on the appliance; use the console.'
            }

            # ---- secret references -------------------------------------------
            # The [Secrets] section is this project's own; no Omnissa script reads it.
            # It holds references, and the first check is that it holds nothing else:
            # a literal in here is a password sitting in a file that this project
            # promises never holds one, so it fails validation rather than working
            # quietly.
            # Section names are matched case-insensitively by the parser, so ask it
            # rather than indexing, which would miss '[secrets]'.
            $secretSectionName = @($config.Sections.Keys | Where-Object { $_ -eq 'Secrets' }) | Select-Object -First 1
            $secretSection = if ($secretSectionName) { $config.Sections[$secretSectionName] } else { $null }
            if ($secretSection) {
                $declarations = @(Get-UagSecretReference -Configuration $config)

                foreach ($declaration in $declarations) {
                    if (-not $declaration.IsReference) {
                        Add-ValidationCheck "secret:$($declaration.Key)" 'Fail' $declaration.Problem `
                            'Move the value into a vault, write a reference here instead, and change the password that was exposed.'
                        continue
                    }

                    $parsed = $null
                    try { $parsed = ConvertTo-UagSecretReference -Reference $declaration.Reference }
                    catch {
                        Add-ValidationCheck "secret:$($declaration.Key)" 'Fail' $_.Exception.Message `
                            'Use the form <provider>:<identifier>, for example keepass:UAG Lab/uag-edge-01.'
                        continue
                    }

                    try { $null = Get-UagSecretProviderDescriptor -Name $parsed.Provider }
                    catch {
                        Add-ValidationCheck "secret:$($declaration.Key)" 'Fail' $_.Exception.Message `
                            'Check the spelling of the provider, or see Get-UagSecretProvider.'
                        continue
                    }

                    # Resolved only when a vault is already open. Validation never
                    # prompts for a master password: a command that is safe to run
                    # against a stranger's file should not be able to ask for the key to
                    # your estate.
                    $session = Get-UagSecretSession
                    if (-not $session) {
                        Add-ValidationCheck "secret:$($declaration.Key)" 'Skip' `
                            "'$($declaration.Reference)' was not resolved: no vault is unlocked." `
                            "Unlock-UagSecretVault -Path $(if (Get-UagSecretVaultHint -Configuration $config) { "'$(Get-UagSecretVaultHint -Configuration $config)'" } else { '<your vault>' }), then validate again."
                        continue
                    }

                    $check = Test-UagSecretReference -Reference $declaration.Reference
                    if ($check.Resolved) {
                        # The length, never the value. A length is enough to notice that
                        # a reference points at the wrong field; it is not enough to be
                        # worth protecting.
                        Add-ValidationCheck "secret:$($declaration.Key)" 'Pass' `
                            "'$($declaration.Reference)' resolved from $([System.IO.Path]::GetFileName($session.VaultPath)) ($($check.Length) characters)."
                    }
                    else {
                        Add-ValidationCheck "secret:$($declaration.Key)" 'Fail' $check.Problem `
                            'List what the vault holds with Get-UagSecretEntry.'
                    }
                }

                $recognised = @('vault', 'rootPassword', 'adminPassword')
                foreach ($key in $secretSection.Values.Keys) {
                    if ($key -in $recognised) { continue }
                    Add-ValidationCheck 'secret:unknown' 'Warn' `
                        "[Secrets] '$key' is not a key this tool reads, and is ignored." `
                        "Recognised keys: $($recognised -join ', ')."
                }
            }

            # ---- vendor sections ---------------------------------------------
            # These are not read by this project at all: they are handed to the Omnissa
            # module when it builds settingsJSON. So the only useful thing to say about
            # them is whether a key looks like a typo - which is worth saying, because
            # otherwise the first sign is an edge service that silently did not get
            # configured, discovered after the appliance is up.
            #
            # Always a warning, never a failure. The vocabulary is derived from the
            # examples Omnissa ships, which demonstrate the features they chose to
            # demonstrate and are not exhaustive. Refusing an unlisted key would turn a
            # correct configuration into an error. See Private/VendorSchema.ps1.
            $vendorChecked = 0
            $vendorUnknown = 0
            foreach ($sectionName in $config.Sections.Keys) {
                $schemaSection = Get-UagVendorSectionName -Section $sectionName
                if (-not $schemaSection) { continue }
                if ($schemaSection -eq 'General') { continue }   # already checked above, key by key

                $vendorChecked++
                foreach ($key in $config.Sections[$sectionName].Values.Keys) {
                    if (Test-UagVendorKey -Section $sectionName -Key $key) { continue }

                    $vendorUnknown++
                    $suggestion = Get-UagNearestVendorKey -Section $sectionName -Key $key
                    $remedy = if ($suggestion) {
                        "Did you mean '$suggestion'? The Omnissa module ignores a key it does not recognise, so a misspelling leaves that setting unconfigured without an error."
                    }
                    else {
                        "No example Omnissa ships defines '$key' for [$sectionName]. That may be correct - the examples are not exhaustive - but check it against the deployment guide."
                    }
                    Add-ValidationCheck "vendor:$sectionName" 'Warn' `
                        "[$sectionName] '$key' is not a key this project recognises for that section." $remedy
                }
            }
            if ($vendorChecked -gt 0 -and $vendorUnknown -eq 0) {
                Add-ValidationCheck 'vendor:sections' 'Pass' `
                    "$vendorChecked vendor section(s) checked, every key recognised."
            }

            # ---- provider resolution and preflight ---------------------------
            $providerDescriptor = $null
            try {
                $providerDescriptor = Resolve-UagProvider -Configuration $config -Provider $Provider
                Add-ValidationCheck 'provider' 'Pass' "Target: $($providerDescriptor.DisplayName) [$($providerDescriptor.Mode), $($providerDescriptor.Status)]."
            }
            catch {
                Add-ValidationCheck 'provider' 'Fail' $_.Exception.Message 'Add a provider section, set [Orchestrator] provider, or pass -Provider.'
            }

            $preflight = $null
            $plan = $null
            if ($providerDescriptor) {
                if ($providerDescriptor.Mode -eq 'Delegated') {
                    $context = New-UagDeploymentContext -Configuration $config -Provider $providerDescriptor `
                        -Target $null -UserData $null -DryRun -AcceptUntested:$AcceptUntested
                    $preflight = Test-UagDelegatedPrerequisite -Context $context
                    foreach ($check in $preflight.Checks) { $checks.Add($check) }
                }
                elseif (-not $Local) {
                    try {
                        $target = & $providerDescriptor.NewTarget $config $true
                        $context = New-UagDeploymentContext -Configuration $config -Provider $providerDescriptor `
                            -Target $target -UserData $null -DryRun -AcceptUntested:$AcceptUntested
                        $connect = & $providerDescriptor.Connect $context
                        foreach ($key in $connect.Keys) { $context.Discovered[$key] = $connect[$key] }
                        $context.Discovered['Discovery'] = & $providerDescriptor.DiscoverCapability $context
                        $context.Discovered['Plan'] = & $providerDescriptor.GetPlan $context
                        $plan = $context.Discovered['Plan']
                        $preflight = & $providerDescriptor.TestPrerequisite $context
                        foreach ($check in $preflight.Checks) {
                            # The seed is built at deployment time, so a missing seed here is expected.
                            if ($check.Check -eq 'seed') { continue }
                            $checks.Add($check)
                        }
                    }
                    catch {
                        Add-ValidationCheck 'preflight' 'Fail' "The platform preflight could not run: $($_.Exception.Message)" 'Fix the connection, or use -Local to validate offline.'
                    }
                }
                else {
                    Add-ValidationCheck 'preflight' 'Skip' '-Local was given, so the platform was not contacted.' 'Run without -Local to check storages, bridges and VMID availability on the node.'
                }
            }

            $failed = @($checks | Where-Object { $_.State -eq 'Fail' })
            $warned = @($checks | Where-Object { $_.State -eq 'Warn' })

            $report = [pscustomobject]@{
                PSTypeName = 'Uag.ValidationReport'
                File       = $label
                Path       = $config.Path
                Appliance  = $name
                Provider   = if ($providerDescriptor) { $providerDescriptor.Name } else { $null }
                Checks     = $checks.ToArray()
                Failed     = $failed.Count
                Warnings   = $warned.Count
                Valid      = ($failed.Count -eq 0)
                # The resolved plan, when the platform was contacted. $null with -Local,
                # for a delegated provider, or when the plan could not be resolved -
                # so a caller must treat it as optional rather than assume it is there.
                Plan       = $plan
            }

            Write-UagLog -Activity 'validate' -Message "'$label': $($checks.Count) check(s), $($failed.Count) failed, $($warned.Count) warning(s)."
            $report
        }
    }
}
