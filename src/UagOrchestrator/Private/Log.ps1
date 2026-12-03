<#
    Logging.

    One line per event, redacted, appended to a per-day file under
    %LOCALAPPDATA%\UagOrchestrator\logs. Console output goes through the normal
    PowerShell streams so that -Verbose / -WarningAction behave as expected.
#>

function Get-UagDataRoot {
    <#
    .SYNOPSIS
        Base directory for logs, state and the local image catalog.
    .DESCRIPTION
        Override with the UAG_ORCHESTRATOR_HOME environment variable, for example to
        place state on an encrypted volume.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    if ($env:UAG_ORCHESTRATOR_HOME) {
        $root = $env:UAG_ORCHESTRATOR_HOME
    }
    elseif ($env:LOCALAPPDATA) {
        $root = Join-Path $env:LOCALAPPDATA 'UagOrchestrator'
    }
    else {
        $root = Join-Path ([System.IO.Path]::GetTempPath()) 'UagOrchestrator'
    }

    if (-not (Test-Path -LiteralPath $root)) {
        # -WhatIf:$false throughout this file: writing an audit log is not one of the
        # changes a dry run is previewing, and letting WhatIf suppress it would both
        # clutter the preview and lose the record of what the dry run did.
        $null = New-Item -ItemType Directory -Path $root -Force -WhatIf:$false
        Protect-UagDirectory -Path $root
    }
    return $root
}

function Protect-UagDirectory {
    <#
    .SYNOPSIS
        Restricts a directory to the current user where the platform supports it.
    .DESCRIPTION
        On Windows the inherited ACL is replaced with a single full-control entry for
        the current account. On other platforms the POSIX mode is set to 700.
        Failure is reported as a warning, never as a silent success: callers that
        write secrets must treat a warning here as a reason to stop.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $Path
    )

    try {
        if ($IsWindows) {
            $acl = Get-Acl -LiteralPath $Path
            $acl.SetAccessRuleProtection($true, $false)
            foreach ($rule in @($acl.Access)) { $null = $acl.RemoveAccessRule($rule) }
            $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
            $acl.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new(
                    $identity,
                    [System.Security.AccessControl.FileSystemRights]::FullControl,
                    [System.Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit',
                    [System.Security.AccessControl.PropagationFlags]::None,
                    [System.Security.AccessControl.AccessControlType]::Allow))
            # -WhatIf:$false: restricting permissions on our own state directory is not
            # one of the changes a dry run previews, and it must happen even then,
            # because a dry run still writes a log and a job record.
            Set-Acl -LiteralPath $Path -AclObject $acl -WhatIf:$false
        }
        else {
            & chmod 700 $Path
        }
    }
    catch {
        Write-Warning "Could not restrict permissions on '$Path': $($_.Exception.Message). Do not place secrets here until this is fixed."
    }
}

function Get-UagLogPath {
    <#
    .SYNOPSIS
        Returns the path of the log file currently in use.
    .EXAMPLE
        Get-Content (Get-UagLogPath) -Tail 40
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    if (-not $script:UagLogFile) {
        $dir = Join-Path (Get-UagDataRoot) 'logs'
        if (-not (Test-Path -LiteralPath $dir)) {
            $null = New-Item -ItemType Directory -Path $dir -Force -WhatIf:$false
            Protect-UagDirectory -Path $dir
        }
        $script:UagLogFile = Join-Path $dir ("uag-{0:yyyyMMdd}.log" -f (Get-Date))
    }
    return $script:UagLogFile
}

function Write-UagLog {
    <#
    .SYNOPSIS
        Appends one redacted line to the log file and optionally to a PowerShell stream.

    .PARAMETER Message
        Human readable text. Always passed through Protect-UagSecretString.

    .PARAMETER Level
        Trace, Info, Warning or Error. Warning and Error are also written to the
        corresponding PowerShell stream; Info and Trace go to the verbose stream.

    .PARAMETER Activity
        Short tag identifying the stage, for example 'proxmox:stage-image'.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true, Position = 0)]
        [AllowEmptyString()]
        [string] $Message,

        [ValidateSet('Trace', 'Info', 'Warning', 'Error')]
        [string] $Level = 'Info',

        [string] $Activity = 'general'
    )

    $safe = Protect-UagSecretString $Message
    $line = '{0:yyyy-MM-ddTHH:mm:ss.fffK} [{1,-7}] {2} {3}' -f (Get-Date), $Level, $Activity, $safe

    try {
        Add-Content -LiteralPath (Get-UagLogPath) -Value $line -Encoding utf8 -WhatIf:$false
    }
    catch {
        # Logging must never break a deployment. Surface once, keep going.
        Write-Debug "Log write failed: $($_.Exception.Message)"
    }

    switch ($Level) {
        'Error'   { Write-Error $safe -ErrorAction Continue }
        'Warning' { Write-Warning $safe }
        default   { Write-Verbose "$Activity $safe" }
    }
}

function New-UagResult {
    <#
    .SYNOPSIS
        Builds the uniform result record used by every stage of a deployment.
    .DESCRIPTION
        Stages never return bare strings. A caller (CLI, batch runner or a future GUI)
        can rely on these fields being present.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)] [string] $Stage,
        [Parameter(Mandatory = $true)] [ValidateSet('Succeeded', 'Failed', 'Skipped', 'Planned', 'Unverified')] [string] $Status,
        [string] $Message = '',
        [string] $Appliance = '',
        [string] $Provider = '',
        [string] $TaskId = '',
        [hashtable] $Data = @{}
    )

    return [pscustomobject]@{
        PSTypeName = 'Uag.StageResult'
        Timestamp  = Get-Date
        Appliance  = $Appliance
        Provider   = $Provider
        Stage      = $Stage
        Status     = $Status
        TaskId     = $TaskId
        Message    = Protect-UagSecretString $Message
        Data       = $Data
    }
}
