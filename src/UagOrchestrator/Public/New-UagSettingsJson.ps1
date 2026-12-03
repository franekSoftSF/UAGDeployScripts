function New-UagSettingsJson {
    <#
    .SYNOPSIS
        Builds the UAG settingsJSON value from an INI file using the Omnissa vendor module.

    .DESCRIPTION
        settingsJSON carries everything that is not a plain [General] system setting:
        edge services (Horizon, Tunnel, Content Gateway, SEG, web reverse proxy),
        authentication methods, certificates, syslog, SNMP and device policies. Only the
        Omnissa uagdeploy.psm1 module knows how to serialise it, including its specific
        escaping rules, so this function delegates to that module rather than
        reimplementing it. No vendor code is redistributed with this project.

        The vendor module is executed in a separate pwsh process. It calls Exit on
        validation errors, which in-process would kill your session, and it prompts
        interactively for edge-service secrets, which the child inherits the console for.

        The returned value is a secret: it can contain private keys, API passwords and
        RADIUS shared secrets. It is never written to the log. Pass it straight into
        New-UagUserData and let the variable go out of scope.

    .PARAMETER Configuration
        A Uag.Configuration from Import-UagIni. Its source path is handed to the vendor
        module, so the configuration must have been read from a file.

    .PARAMETER VendorModule
        Path to uagdeploy.psm1 from the Omnissa UAG PowerShell bundle. Use the bundle
        for the same UAG release as the image you are deploying.

    .PARAMETER NewAdminUserPassword
        Password for the additional low-privilege admin user, when the INI defines one.
        Forwarded to the vendor GetJSONSettings second argument.

        It is handed to the child process through a file in a per-user restricted
        directory, never as a command-line argument, because an argument is visible in the
        process table. The file is overwritten and deleted before this function returns.

    .PARAMETER TimeoutSeconds
        How long to wait for the vendor module, including any interactive prompts.

    .OUTPUTS
        System.String - the settingsJSON value, to be passed to New-UagUserData.

    .EXAMPLE
        $config = Import-UagIni -Path .\examples\proxmox-single.ini
        $json = New-UagSettingsJson -Configuration $config -VendorModule C:\uagdeploy\uagdeploy.psm1

    .LINK
        Deploying and Configuring Omnissa Unified Access Gateway Guide, "Using PowerShell to Deploy Unified Access Gateway"
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true, ValueFromPipeline = $true)]
        [PSTypeName('Uag.Configuration')] $Configuration,

        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string] $VendorModule,

        [System.Security.SecureString] $NewAdminUserPassword,

        [ValidateRange(30, 7200)]
        [int] $TimeoutSeconds = 1800
    )

    process {
        if (-not $Configuration.Path) {
            throw 'New-UagSettingsJson needs a configuration that was read from a file, because the vendor module parses the INI itself. Export the configuration with Export-UagIni -IncludeSecrets first, or pass -SettingsJson to New-UagUserData directly.'
        }

        $modulePath = (Resolve-Path -LiteralPath $VendorModule -ErrorAction Stop).Path
        $helper = Join-Path (Join-Path $script:UagModuleRoot 'Helpers') 'New-VendorSettingsJson.ps1'
        if (-not (Test-Path -LiteralPath $helper)) {
            throw "Internal error: helper script '$helper' is missing from the module."
        }

        $pwsh = (Get-Process -Id $PID).Path
        if (-not $pwsh) { $pwsh = 'pwsh' }

        $workDir = Join-Path (Get-UagDataRoot) ('tmp-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $workDir -Force -WhatIf:$false
        Protect-UagDirectory -Path $workDir
        $outFile = Join-Path $workDir 'settings.json'
        $adminPasswordFile = Join-Path $workDir 'newadmin.txt'

        try {
            Write-UagLog -Activity 'payload:settingsjson' -Message "Invoking vendor module '$modulePath' for '$($Configuration.Path)'."
            Write-Host ''
            Write-Host 'Handing over to the Omnissa uagdeploy module. Answer any prompts it shows.' -ForegroundColor Cyan

            $arguments = @(
                '-NoProfile'
                '-ExecutionPolicy', 'Bypass'
                '-File', $helper
                '-VendorModule', $modulePath
                '-IniFile', $Configuration.Path
                '-OutFile', $outFile
            )
            if ($NewAdminUserPassword) {
                # Through a file, not an argument: argv is visible in the process table.
                $plain = ConvertFrom-UagSecureString $NewAdminUserPassword
                try {
                    [System.IO.File]::WriteAllText($adminPasswordFile, $plain, [System.Text.UTF8Encoding]::new($false))
                }
                finally { $plain = $null }
                $arguments += @('-NewAdminUserFile', $adminPasswordFile)
            }

            # Start-Process (not Invoke-UagProcess) so the child inherits the console
            # and the vendor module's Read-Host prompts reach the operator.
            $proc = Start-Process -FilePath $pwsh -ArgumentList $arguments -NoNewWindow -PassThru
            if (-not $proc.WaitForExit($TimeoutSeconds * 1000)) {
                try { $proc.Kill($true) } catch { Write-Debug $_.Exception.Message }
                throw "The vendor module did not finish within $TimeoutSeconds seconds. If it was waiting for an interactive answer, raise -TimeoutSeconds."
            }
            if ($proc.ExitCode -ne 0) {
                throw "The vendor module exited with code $($proc.ExitCode). Its own error output is above this message."
            }
            if (-not (Test-Path -LiteralPath $outFile)) {
                throw 'The vendor module reported success but produced no settingsJSON file.'
            }

            $json = [System.IO.File]::ReadAllText($outFile)
            Write-UagLog -Activity 'payload:settingsjson' -Message "Received settingsJSON ($($json.Length) characters). Value not logged."
            Write-Host "settingsJSON ready ($($json.Length) characters). Its content is a secret and is not logged." -ForegroundColor Green
            return $json
        }
        finally {
            # Shred-on-best-effort: overwrite then delete. On SSDs and copy-on-write
            # filesystems the old blocks may survive; this is not secure deletion.
            foreach ($secretFile in @($outFile, $adminPasswordFile)) {
                if (-not (Test-Path -LiteralPath $secretFile)) { continue }
                try {
                    $length = (Get-Item -LiteralPath $secretFile).Length
                    [System.IO.File]::WriteAllBytes($secretFile, (New-Object byte[] $length))
                }
                catch { Write-Debug $_.Exception.Message }
            }
            Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}
