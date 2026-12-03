function New-UagUserData {
    <#
    .SYNOPSIS
        Builds the NoCloud cloud-init seed (user-data) for a UAG appliance.

    .DESCRIPTION
        Produces the '#cloud-config' document that Proxmox VE, Nutanix AHV and Red Hat
        OpenShift all deliver to a UAG appliance. The key names, their order and the
        conditions under which each one is emitted follow the Omnissa uagdeploy bundle
        for release 26.09.1; see docs/ini-reference.md for the verified key list.

        Nothing is invented. A [General] key this builder does not recognise is listed in
        the result's UnrecognisedKeys property and is only emitted when
        -AllowUnverifiedKeys is given, with a warning naming each one.

        The output contains the appliance root and admin passwords in clear text, and
        settingsJSON may contain certificates and backend credentials. Treat the file
        and anything that holds it as a secret: see SECURITY.md.

    .PARAMETER Configuration
        A Uag.Configuration from Import-UagIni (optionally merged with
        Merge-UagConfiguration).

    .PARAMETER RootPassword
        Appliance root password. Required, because the vendor cloud-init scripts always
        emit rootPassword.

    .PARAMETER AdminPassword
        Admin UI password. Optional; when omitted the Admin UI password must be set on
        first login at the appliance console.

    .PARAMETER SettingsJson
        The settingsJSON value, normally from New-UagSettingsJson. Required unless
        -WithoutSettingsJson is given.

    .PARAMETER WithoutSettingsJson
        Build a seed with no settingsJSON. The appliance will boot with network,
        passwords and system settings applied but with NO edge services, NO
        certificates and NO authentication methods; those must be configured afterwards
        in the Admin UI. Useful for a first lab bring-up without the vendor bundle.

    .PARAMETER UserDataPath
        In-appliance path of the key/value file. Defaults to
        /var/lib/cloud/instances/user-data.txt, which is what uagdeployopenshift.ps1
        uses and what this project verified on Proxmox. uagdeployntnx.ps1 uses the
        singular /var/lib/cloud/instance/user-data.txt; override it here if your UAG
        release expects that instead.

    .PARAMETER Permissions
        Octal mode for the in-appliance file. Defaults to 0600. The vendor scripts use
        0644, which leaves appliance passwords readable by any local account until UAG
        consumes and clears the file.

    .PARAMETER AllowUnverifiedKeys
        Emit recognised-but-unverified [General] keys such as eth0CustomConfig and
        v6ip0. No Omnissa cloud-init script sends these, so the appliance may ignore
        them or fail to provision. Each one is reported.

    .PARAMETER Path
        Optional local file to write the seed to. The parent directory is created with
        permissions restricted to the current user. Refuses to overwrite unless -Force.

    .PARAMETER Force
        Allow overwriting -Path.

    .OUTPUTS
        Uag.UserData with CloudConfig, Keys (redacted), Sha256, Path, Warnings,
        UnrecognisedKeys and NicCount.

    .EXAMPLE
        $config = Import-UagIni -Path .\examples\proxmox-single.ini
        $root = Read-Host 'root password' -AsSecureString
        $admin = Read-Host 'admin password' -AsSecureString
        $json = New-UagSettingsJson -Configuration $config -VendorModule C:\uagdeploy\uagdeploy.psm1
        $seed = New-UagUserData -Configuration $config -RootPassword $root -AdminPassword $admin -SettingsJson $json

    .EXAMPLE
        $seed = New-UagUserData -Configuration $config -RootPassword $root -WithoutSettingsJson
        Boots a lab appliance with networking and passwords only.

    .EXAMPLE
        $seed.Keys
        Shows the payload with every secret value replaced by ***REDACTED***.
    #>
    [CmdletBinding(DefaultParameterSetName = 'WithSettings', SupportsShouldProcess = $true)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true, ValueFromPipeline = $true)]
        [PSTypeName('Uag.Configuration')] $Configuration,

        [Parameter(Mandatory = $true)]
        [System.Security.SecureString] $RootPassword,

        [System.Security.SecureString] $AdminPassword,

        [Parameter(Mandatory = $true, ParameterSetName = 'WithSettings')]
        [ValidateNotNullOrEmpty()]
        [string] $SettingsJson,

        [Parameter(Mandatory = $true, ParameterSetName = 'NoSettings')]
        [switch] $WithoutSettingsJson,

        [string] $UserDataPath,

        [ValidatePattern('^0[0-7]{3}$')]
        [string] $Permissions,

        [switch] $AllowUnverifiedKeys,

        [string] $Path,

        [switch] $Force
    )

    process {
        $warnings = [System.Collections.Generic.List[string]]::new()

        # ---- Orchestrator overrides from the INI ------------------------------
        if (-not $UserDataPath) {
            $UserDataPath = Get-UagSetting -Configuration $Configuration -Section 'Orchestrator' `
                -Name 'userDataPath' -Default '/var/lib/cloud/instances/user-data.txt'
        }
        if (-not $Permissions) {
            $Permissions = Get-UagSetting -Configuration $Configuration -Section 'Orchestrator' `
                -Name 'userDataPermissions' -Default '0600'
        }
        if (-not $AllowUnverifiedKeys) {
            $AllowUnverifiedKeys = [bool]((Get-UagSetting -Configuration $Configuration -Section 'Orchestrator' `
                        -Name 'allowUnverifiedKeys' -Default 'false') -eq 'true')
        }

        # ---- NIC count --------------------------------------------------------
        $deploymentOption = Get-UagSetting -Configuration $Configuration -Section 'General' -Name 'deploymentOption'
        $nicCount = Get-UagNicCount $deploymentOption

        # ---- Recognised [General] keys, in vendor order -----------------------
        $keys = [ordered]@{}
        foreach ($spec in $script:UagUserDataKeyOrder) {
            $value = Get-UagSetting -Configuration $Configuration -Section 'General' -Name $spec.Name
            if (-not $value) { continue }

            switch ($spec.Rule) {
                'Present' { $keys[$spec.Name] = $value }
                'NotRoot' { if ($value -ne 'root') { $keys[$spec.Name] = $value } }
                'TrueOnly' { if ($value -eq 'true') { $keys[$spec.Name] = 'true' } }
                'FalseOnly' { if ($value -eq 'false') { $keys[$spec.Name] = 'false' } }
            }
        }

        # ---- Passwords: inserted at the vendor position ----------------------
        # The vendor scripts emit rootPassword and adminPassword after
        # secureRandomSource and before enabledAdvancedFeatures. Rebuild the dictionary
        # so the order matches byte for byte.
        $ordered = [ordered]@{}
        $passwordsWritten = $false
        $plainRoot = ConvertFrom-UagSecureString $RootPassword
        $plainAdmin = if ($AdminPassword) { ConvertFrom-UagSecureString $AdminPassword } else { $null }

        try {
            if ($plainRoot.Length -lt 8) {
                $warnings.Add('The root password is shorter than 8 characters. UAG enforces its own policy on first boot and provisioning will fail if the password is rejected. See "Password requirements" in the Omnissa guide.')
            }

            $tailKeys = @('enabledAdvancedFeatures', 'gatewaySpec', 'configURL', 'configKey',
                'configURLThumbprints', 'configURLHttpProxy', 'adminCsrSubject',
                'adminCsrSAN', 'additionalDeploymentMetadata')

            foreach ($key in $keys.Keys) {
                if (-not $passwordsWritten -and $key -in $tailKeys) {
                    $ordered['rootPassword'] = $plainRoot
                    if ($plainAdmin) { $ordered['adminPassword'] = $plainAdmin }
                    $passwordsWritten = $true
                }
                $ordered[$key] = $keys[$key]
            }
            if (-not $passwordsWritten) {
                $ordered['rootPassword'] = $plainRoot
                if ($plainAdmin) { $ordered['adminPassword'] = $plainAdmin }
            }

            # ---- Per-NIC network keys ----------------------------------------
            $networkKeys = Get-UagNetworkKey -Configuration $Configuration -NicCount $nicCount
            foreach ($key in $networkKeys.Keys) { $ordered[$key] = $networkKeys[$key] }

            # ---- Unverified opt-in keys --------------------------------------
            $unverifiedPresent = @()
            foreach ($name in $script:UagUserDataUnverifiedKeys) {
                $value = Get-UagSetting -Configuration $Configuration -Section 'General' -Name $name
                if (-not $value) { continue }
                $unverifiedPresent += $name
                if ($AllowUnverifiedKeys) { $ordered[$name] = $value }
            }
            if ($unverifiedPresent.Count -gt 0) {
                if ($AllowUnverifiedKeys) {
                    $warnings.Add("Emitting $($unverifiedPresent.Count) unverified key(s) because allowUnverifiedKeys is on: $($unverifiedPresent -join ', '). No Omnissa cloud-init script sends these; the appliance may ignore them or fail to provision.")
                }
                else {
                    $warnings.Add("Skipping $($unverifiedPresent.Count) [General] key(s) that no Omnissa cloud-init script sends: $($unverifiedPresent -join ', '). Set [Orchestrator] allowUnverifiedKeys=true or pass -AllowUnverifiedKeys to send them anyway.")
                }
            }

            # ---- Keys present in [General] that this builder does not know ----
            $known = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            foreach ($spec in $script:UagUserDataKeyOrder) { $null = $known.Add($spec.Name) }
            foreach ($name in $script:UagUserDataUnverifiedKeys) { $null = $known.Add($name) }
            foreach ($name in @('name', 'uagName', 'deploymentOption', 'source', 'target', 'ds', 'folder',
                    'diskMode', 'netInternet', 'netManagementNetwork', 'netBackendNetwork',
                    'vmdkExtractionDir', 'ip0', 'ip1', 'ip2', 'netmask0', 'netmask1', 'netmask2',
                    'ipMode0', 'ipMode1', 'ipMode2')) {
                $null = $known.Add($name)
            }

            $unrecognised = @()
            if ($Configuration.Sections.Contains('General')) {
                foreach ($key in $Configuration.Sections['General'].Values.Keys) {
                    if (-not $known.Contains([string]$key)) { $unrecognised += [string]$key }
                }
            }
            if ($unrecognised.Count -gt 0) {
                $warnings.Add("[General] contains $($unrecognised.Count) key(s) this release does not place in the cloud-init seed: $($unrecognised -join ', '). They are preserved in the INI file and are NOT discarded, but they will not reach the appliance through the seed. Several of them are carried by settingsJSON instead; check docs/ini-reference.md.")
            }

            # ---- settingsJSON -------------------------------------------------
            if ($PSCmdlet.ParameterSetName -eq 'WithSettings') {
                $ordered['settingsJSON'] = $SettingsJson
            }
            else {
                $warnings.Add('No settingsJSON in this seed. The appliance will provision network, passwords and system settings only: no edge services, no TLS certificates and no authentication methods. Configure them in the Admin UI after first boot, or re-run with the vendor module.')
            }

            # ---- Render -------------------------------------------------------
            $cloudConfig = Format-UagCloudConfig -UserDataKey $ordered -UserDataPath $UserDataPath -Permissions $Permissions
            $sha = Get-UagStringSha256 $cloudConfig

            $written = $null
            if ($Path) {
                $full = [System.IO.Path]::GetFullPath($Path)
                if ((Test-Path -LiteralPath $full) -and -not $Force) {
                    throw "Refusing to overwrite the existing seed '$full'. Pass -Force if that is intended."
                }
                $dir = Split-Path -Parent $full
                if ($dir -and -not (Test-Path -LiteralPath $dir)) {
                    $null = New-Item -ItemType Directory -Path $dir -Force
                    Protect-UagDirectory -Path $dir
                }
                if ($PSCmdlet.ShouldProcess($full, 'Write cloud-init seed containing appliance passwords')) {
                    [System.IO.File]::WriteAllText($full, $cloudConfig, [System.Text.UTF8Encoding]::new($false))
                    if (-not $IsWindows) { & chmod 600 $full }
                    $written = $full
                    Write-UagLog -Activity 'payload:userdata' -Message "Wrote seed '$full' (sha256 $sha). Content not logged."
                }
            }

            foreach ($w in $warnings) { Write-Warning $w }

            return [pscustomobject]@{
                PSTypeName       = 'Uag.UserData'
                Appliance        = Get-UagSetting -Configuration $Configuration -Section 'General' -Name 'name'
                NicCount         = $nicCount
                DeploymentOption = $deploymentOption
                UserDataPath     = $UserDataPath
                Permissions      = $Permissions
                KeyCount         = $ordered.Count
                Keys             = Protect-UagSettingTable -Table $ordered
                CloudConfig      = $cloudConfig
                Sha256           = $sha
                Path             = $written
                HasSettingsJson  = ($PSCmdlet.ParameterSetName -eq 'WithSettings')
                UnrecognisedKeys = $unrecognised
                UnverifiedKeys   = $unverifiedPresent
                Warnings         = $warnings.ToArray()
            }
        }
        finally {
            $plainRoot = $null
            $plainAdmin = $null
            $ordered = $null
            [System.GC]::Collect()
        }
    }
}
