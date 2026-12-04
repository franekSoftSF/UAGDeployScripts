<#
    Delegated provider support.

    For vSphere, Hyper-V, Nutanix AHV and Red Hat OpenShift, Omnissa ships a deployment
    script in the UAG PowerShell bundle. Those scripts are the only path Omnissa
    supports, they already implement the platform APIs and their behaviour tracks each
    UAG release. Reimplementing them here would add a second, unsupported code path for
    no new capability.

    So this project does the parts the vendor scripts do not:

      * parse and validate the INI before anything touches the platform
      * report exactly which keys are recognised, unknown or unverified
      * resolve and verify the image, including its checksum
      * show the effective configuration and a preflight report
      * run many appliances in sequence or in bounded parallel, with per-appliance state
      * keep a redacted audit log of every stage

    and then hands the INI to the vendor script.

    What this means in practice, stated plainly: for these four platforms a dry run
    validates locally and does not contact the platform, and there is no stage-by-stage
    progress, because the vendor script is one opaque step.
#>

$script:UagVendorScript = @{
    VSphere   = 'uagdeploy.ps1'
    HyperV    = 'uagdeployhv.ps1'
    Nutanix   = 'uagdeployntnx.ps1'
    OpenShift = 'uagdeployopenshift.ps1'
}

function Resolve-UagVendorBundle {
    <#
    .SYNOPSIS
        Locates the Omnissa uagdeploy bundle directory.

    .DESCRIPTION
        Resolution order:
          1. an explicit -Path argument
          2. [Orchestrator] vendorBundle in the INI
          3. the UAG_VENDOR_BUNDLE environment variable

        The directory must contain uagdeploy.psm1. Nothing is downloaded and nothing is
        bundled with this project: get the UAG PowerShell Scripts zip from Omnissa
        Customer Connect for the same release as your image, and extract it yourself.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [PSTypeName('Uag.Configuration')] $Configuration,
        [string] $Path
    )

    $candidate = $Path
    if (-not $candidate -and $Configuration) {
        $candidate = Get-UagSetting -Configuration $Configuration -Section 'Orchestrator' -Name 'vendorBundle'
    }
    if (-not $candidate) { $candidate = $env:UAG_VENDOR_BUNDLE }

    if (-not $candidate) {
        throw 'The Omnissa uagdeploy bundle was not found. Set [Orchestrator] vendorBundle to the folder you extracted the "Unified Access Gateway (UAG) PowerShell Scripts" zip into, set the UAG_VENDOR_BUNDLE environment variable, or pass -VendorBundle.'
    }

    $candidate = [System.Environment]::ExpandEnvironmentVariables($candidate)
    if (-not (Test-Path -LiteralPath $candidate)) {
        throw "The vendor bundle path '$candidate' does not exist."
    }
    $resolved = (Resolve-Path -LiteralPath $candidate).Path

    # Accept either the folder itself or its parent, since the zip extracts a subfolder.
    foreach ($dir in @($resolved, (Join-Path $resolved 'uagdeploy'))) {
        if (Test-Path -LiteralPath (Join-Path $dir 'uagdeploy.psm1')) { return $dir }
    }

    throw "'$resolved' does not contain uagdeploy.psm1. Point [Orchestrator] vendorBundle at the extracted Omnissa bundle folder."
}

function Get-UagVendorScriptPath {
    <#
    .SYNOPSIS
        Returns the full path of the vendor deployment script for a provider.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)] [string] $ProviderName,
        [Parameter(Mandatory = $true)] [string] $BundlePath
    )

    if (-not $script:UagVendorScript.ContainsKey($ProviderName)) {
        throw "No vendor deployment script is known for provider '$ProviderName'."
    }
    $file = $script:UagVendorScript[$ProviderName]
    $full = Join-Path $BundlePath $file
    if (-not (Test-Path -LiteralPath $full)) {
        throw "'$file' was not found in '$BundlePath'. The Omnissa bundle for your UAG release should contain it; if it does not, that platform is not supported by this release of the vendor scripts."
    }
    return $full
}

function Invoke-UagDelegatedDeployment {
    <#
    .SYNOPSIS
        Runs the Omnissa vendor deployment script for a delegated provider.

    .DESCRIPTION
        Validation, image resolution and reporting have already happened by the time
        this runs. Here the INI is handed to the vendor script in a child process that
        inherits the console, so the script's own prompts for passwords reach the
        operator and its Exit calls cannot terminate this session.

        A dry run never reaches this function: Invoke-UagDeployment stops after the
        local preflight for delegated providers and says so.

    .PARAMETER Context
        The deployment context.

    .PARAMETER ExtraArgument
        Additional arguments for the vendor script, for example -noSSLVerify.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)] $Context,
        [string[]] $ExtraArgument = @()
    )

    $config = $Context.Configuration
    if (-not $config.Path) {
        throw 'A delegated provider needs a configuration that was read from a file, because the vendor script parses the INI itself. Write it out with Export-UagIni -IncludeSecrets first.'
    }

    $bundle = Resolve-UagVendorBundle -Configuration $config
    $vendorScript = Get-UagVendorScriptPath -ProviderName $Context.Provider.Name -BundlePath $bundle

    # The vendor script parses the INI itself and knows nothing about this project's
    # image catalogue, so a catalogue name has to become a path before it gets there.
    # That is done on a COPY: rewriting the operator's own file behind their back would
    # be worse than the problem it solves.
    $iniForVendor = $config.Path
    $temporaryIni = $null
    if ($Context.Provider.ImageKey) {
        $declared = Get-UagSetting -Configuration $config -Section $Context.Provider.ImageSection -Name $Context.Provider.ImageKey
        if ($declared) {
            $resolvedImage = Resolve-UagImagePath -Source $declared
            if ($resolvedImage -ne [System.Environment]::ExpandEnvironmentVariables($declared)) {
                $handoffDirectory = Join-Path (Get-UagDataRoot) 'handoff'
                if (-not (Test-Path -LiteralPath $handoffDirectory)) {
                    $null = New-Item -ItemType Directory -Path $handoffDirectory -Force -WhatIf:$false
                }
                # The copy carries every secret the original does, so it goes in the
                # restricted directory and is deleted in the finally below.
                Protect-UagDirectory -Path $handoffDirectory

                $copy = Merge-UagConfiguration -Base $config
                Set-UagSetting -Configuration $copy -Section $Context.Provider.ImageSection -Name $Context.Provider.ImageKey -Value $resolvedImage
                $temporaryIni = Join-Path $handoffDirectory ("handoff-" + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.ini')
                Export-UagIni -Configuration $copy -Path $temporaryIni -IncludeSecrets -Force -WhatIf:$false
                $iniForVendor = $temporaryIni

                Write-Host "Image '$declared' resolved from the catalogue to '$resolvedImage'." -ForegroundColor DarkGray
                Write-Host 'The vendor script receives a copy of the INI with that path filled in.' -ForegroundColor DarkGray
            }
        }
    }

    # Some vendor scripts need Windows PowerShell 5.1 for platform modules such as
    # Hyper-V. The provider declares its preference; the INI can override it.
    $shellPreference = Get-UagSetting -Configuration $config -Section 'Orchestrator' -Name 'vendorShell' `
        -Default $Context.Provider.VendorShell
    $shell = switch ($shellPreference) {
        'powershell' {
            if (-not $IsWindows) { throw "[Orchestrator] vendorShell=powershell requires Windows PowerShell, which is not available on this platform." }
            'powershell.exe'
        }
        default { $pwshPath = (Get-Process -Id $PID).Path; if ($pwshPath) { $pwshPath } else { 'pwsh' } }
    }

    $arguments = switch ($shellPreference) {
        'powershell' { @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $vendorScript, '-iniFile', $iniForVendor) }
        default { @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $vendorScript, '-iniFile', $iniForVendor) }
    }
    $arguments += $ExtraArgument

    Write-Host ''
    Write-Host "Handing over to the Omnissa deployment script:" -ForegroundColor Cyan
    Write-Host "  $([System.IO.Path]::GetFileName($vendorScript)) -iniFile $([System.IO.Path]::GetFileName($iniForVendor)) $($ExtraArgument -join ' ')"
    Write-Host "  bundle: $bundle"
    Write-Host "  shell : $shell"
    Write-Host 'Answer its prompts directly. Everything from here on is vendor output.' -ForegroundColor Cyan
    Write-Host ''

    Write-UagLog -Activity "$($Context.Provider.Name.ToLowerInvariant()):delegate" `
        -Message "Launching '$vendorScript' with '$iniForVendor'."

    $timeout = [int](Get-UagSetting -Configuration $config -Section 'Orchestrator' -Name 'vendorTimeoutSeconds' -Default '3600')
    $workingDirectory = Split-Path -Parent $vendorScript

    try {
        $proc = Start-Process -FilePath $shell -ArgumentList $arguments -WorkingDirectory $workingDirectory -NoNewWindow -PassThru
        if (-not $proc.WaitForExit($timeout * 1000)) {
            try { $proc.Kill($true) } catch { Write-Debug $_.Exception.Message }
            throw "The vendor script did not finish within $timeout seconds. If it was waiting for input, raise [Orchestrator] vendorTimeoutSeconds. The platform may have been left with a partially created VM: check it before retrying."
        }
    }
    finally {
        # Whatever happened, the copy does not outlive the handover.
        if ($temporaryIni -and (Test-Path -LiteralPath $temporaryIni)) {
            Remove-Item -LiteralPath $temporaryIni -Force -ErrorAction SilentlyContinue -WhatIf:$false
        }
    }

    $succeeded = ($proc.ExitCode -eq 0)
    $null = Add-UagStageResult -Context $Context -Stage 'DelegatedDeployment' `
        -Status $(if ($succeeded) { 'Unverified' } else { 'Failed' }) `
        -Message "The Omnissa script '$([System.IO.Path]::GetFileName($vendorScript))' exited with code $($proc.ExitCode). This project cannot inspect what it created, so the outcome is reported as unverified: check the platform and the appliance itself."

    return [pscustomobject]@{
        PSTypeName   = 'Uag.DelegatedResult'
        Provider     = $Context.Provider.Name
        VendorScript = $vendorScript
        ExitCode     = $proc.ExitCode
        Succeeded    = $succeeded
        Verified     = $false
    }
}

function Test-UagDelegatedPrerequisite {
    <#
    .SYNOPSIS
        Local-only preflight for a delegated provider.

    .DESCRIPTION
        Checks everything that can be checked without contacting the platform: the
        vendor bundle, the vendor script, the provider's own INI section, its mandatory
        keys, the image file and the NIC count. The platform itself is only contacted by
        the vendor script, so a dry run here is genuinely side-effect free.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory = $true)] $Context)

    $config = $Context.Configuration
    $provider = $Context.Provider
    $checks = [System.Collections.Generic.List[object]]::new()

    function Add-DelegatedCheck {
        param([string] $Name, [ValidateSet('Pass', 'Fail', 'Warn', 'Skip')][string] $State, [string] $Detail, [string] $Remedy = '')
        $checks.Add([pscustomobject]@{ PSTypeName = 'Uag.Check'; Check = $Name; State = $State; Detail = $Detail; Remedy = $Remedy })
    }

    # Vendor bundle and script
    try {
        $bundle = Resolve-UagVendorBundle -Configuration $config
        Add-DelegatedCheck 'vendor:bundle' 'Pass' "Found the Omnissa bundle at '$bundle'."
        try {
            $vendorScript = Get-UagVendorScriptPath -ProviderName $provider.Name -BundlePath $bundle
            Add-DelegatedCheck 'vendor:script' 'Pass' "Will run '$([System.IO.Path]::GetFileName($vendorScript))'."
        }
        catch {
            Add-DelegatedCheck 'vendor:script' 'Fail' $_.Exception.Message 'Use the bundle that matches your UAG release.'
        }
    }
    catch {
        Add-DelegatedCheck 'vendor:bundle' 'Fail' $_.Exception.Message 'Set [Orchestrator] vendorBundle to the extracted Omnissa bundle folder.'
    }

    # Provider section and its mandatory keys
    if (-not $config.Sections.Contains($provider.SectionName)) {
        Add-DelegatedCheck 'ini:section' 'Fail' "The INI file has no [$($provider.SectionName)] section." "Add it with the keys listed in docs/providers.md."
    }
    else {
        Add-DelegatedCheck 'ini:section' 'Pass' "[$($provider.SectionName)] is present."
        foreach ($key in $provider.RequiredKey) {
            $value = Get-UagSetting -Configuration $config -Section $provider.SectionName -Name $key
            if ($value) { Add-DelegatedCheck "ini:$key" 'Pass' "[$($provider.SectionName)] $key is set." }
            else { Add-DelegatedCheck "ini:$key" 'Fail' "[$($provider.SectionName)] $key is required by $($provider.DisplayName)." 'See docs/providers.md.' }
        }
    }

    # Appliance name and NIC count
    if (-not $Context.Appliance) {
        Add-DelegatedCheck 'ini:name' 'Fail' '[General] name is not set.' 'Give the appliance a name of 1-32 characters.'
    }
    else {
        Add-DelegatedCheck 'ini:name' 'Pass' "Appliance name '$($Context.Appliance)'."
    }

    try {
        $nicCount = Get-UagNicCount (Get-UagSetting -Configuration $config -Section 'General' -Name 'deploymentOption')
        Add-DelegatedCheck 'ini:nics' 'Pass' "deploymentOption gives $nicCount NIC(s)."
        foreach ($key in $provider.PerNicKey) {
            for ($i = 0; $i -lt $nicCount; $i++) {
                $name = "$key$i"
                $value = Get-UagSetting -Configuration $config -Section $provider.SectionName -Name $name
                if (-not $value) {
                    Add-DelegatedCheck "ini:$name" 'Fail' "[$($provider.SectionName)] $name is required for a $nicCount-NIC deployment." 'See docs/providers.md.'
                }
            }
        }
    }
    catch {
        Add-DelegatedCheck 'ini:nics' 'Fail' $_.Exception.Message 'Use onenic, twonic or threenic.'
    }

    # Image, when the provider expects a local file
    if ($provider.ImageKey) {
        $imagePath = Get-UagSetting -Configuration $config -Section $provider.ImageSection -Name $provider.ImageKey
        if (-not $imagePath) {
            Add-DelegatedCheck 'image' 'Fail' "[$($provider.ImageSection)] $($provider.ImageKey) is not set." "Point it at the UAG image in one of: $($provider.ImageFormat -join ', ')."
        }
        else {
            # Through the catalogue, exactly as the native providers resolve it. Without
            # this, a delegated INI referring to an image by its catalogue name failed
            # with 'not found' - so the one feature that lets a new image be picked up
            # without editing every file worked for Proxmox and Hyper-V and silently did
            # not for vSphere, Nutanix and OpenShift.
            $literal = [System.Environment]::ExpandEnvironmentVariables($imagePath)
            $expanded = $literal
            try { $expanded = Resolve-UagImagePath -Source $imagePath } catch { $expanded = $literal }

            if (Test-Path -LiteralPath $expanded) {
                $item = Get-Item -LiteralPath $expanded
                if ($expanded -ne $literal) {
                    Add-DelegatedCheck 'image:catalogue' 'Pass' "'$imagePath' resolved from the image catalogue to '$expanded'." 'The vendor script is handed a copy of the INI with the path filled in, because it does not know about the catalogue.'
                }
                $extension = $item.Extension.TrimStart('.').ToLowerInvariant()
                if ($extension -in $provider.ImageFormat) {
                    Add-DelegatedCheck 'image' 'Pass' "Image '$($item.Name)' ($([math]::Round($item.Length / 1GB, 2)) GB, .$extension)."
                }
                else {
                    Add-DelegatedCheck 'image' 'Fail' "'$($item.Name)' is a .$extension file, but $($provider.DisplayName) expects one of: $($provider.ImageFormat -join ', ')." 'Download the right image variant from Omnissa Customer Connect.'
                }
            }
            else {
                Add-DelegatedCheck 'image' 'Fail' "Image '$expanded' was not found." 'This project does not redistribute vendor images; download them from Omnissa Customer Connect.'
            }
        }
    }
    else {
        Add-DelegatedCheck 'image' 'Skip' "$($provider.DisplayName) resolves the image on the platform itself, not from a local file."
    }

    # Image checksum, when declared
    $declaredSha = Get-UagSetting -Configuration $config -Section 'Import' -Name 'sha256'
    if ($declaredSha -and $provider.ImageKey) {
        $imagePath = [System.Environment]::ExpandEnvironmentVariables(
            (Get-UagSetting -Configuration $config -Section $provider.ImageSection -Name $provider.ImageKey -Default ''))
        if ($imagePath -and (Test-Path -LiteralPath $imagePath)) {
            $actual = (Get-FileHash -LiteralPath $imagePath -Algorithm SHA256).Hash.ToUpperInvariant()
            if ($actual -eq $declaredSha.Trim().ToUpperInvariant()) {
                Add-DelegatedCheck 'image:checksum' 'Pass' 'The image matches the SHA-256 you declared in [Import] sha256.'
            }
            else {
                Add-DelegatedCheck 'image:checksum' 'Fail' "SHA-256 mismatch: declared $($declaredSha.Trim().ToUpperInvariant()), computed $actual." 'Do not deploy an image that is not the one you declared.'
            }
        }
    }

    $failed = @($checks | Where-Object { $_.State -eq 'Fail' })
    $warned = @($checks | Where-Object { $_.State -eq 'Warn' })

    $null = Add-UagStageResult -Context $Context -Stage 'TestPrerequisite' `
        -Status $(if ($failed.Count -gt 0) { 'Failed' } elseif ($warned.Count -gt 0) { 'Unverified' } else { 'Succeeded' }) `
        -Message "$($checks.Count) local check(s): $($failed.Count) failed, $($warned.Count) warning(s). The platform itself was not contacted; only the Omnissa script does that." `
        -Data @{ Checks = $checks.ToArray() }

    return [pscustomobject]@{
        PSTypeName = 'Uag.PreflightReport'
        Appliance  = $Context.Appliance
        Provider   = $provider.Name
        Checks     = $checks.ToArray()
        Failed     = $failed.Count
        Warnings   = $warned.Count
        Passed     = ($failed.Count -eq 0)
    }
}
