<#
.SYNOPSIS
    Writes real transcripts for the screenshots that need no lab.

.DESCRIPTION
    Four of the screens listed in docs/screenshots/README.md can be produced on any
    machine: the provider list, a local validation table, the Proxmox capability matrix
    and the CSV fan-out. This script runs each command for real and writes its output next
    to that README, so a capture is a picture of something that actually ran.

    It contacts nothing and changes nothing outside docs/screenshots and a temporary
    folder.

    For the screens that need a lab, see docs/screenshots/README.md and read the redaction
    checklist before you commit any image.

.PARAMETER OutputDirectory
    Where to write the transcripts. Defaults to docs/screenshots.

.EXAMPLE
    .\scripts\New-Screenshots.ps1
#>

# After the help block, not before it: a #Requires ahead of comment-based help stops
# Get-Help finding it at all. It is still enforced here - PowerShell parses the whole
# file before running any of it.
#Requires -Version 7.2
#Requires -PSEdition Core

[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string] $OutputDirectory
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot
if (-not $OutputDirectory) { $OutputDirectory = Join-Path $repoRoot 'docs/screenshots' }

Import-Module (Join-Path $repoRoot 'src/UagOrchestrator/UagOrchestrator.psd1') -Force

if (-not (Test-Path -LiteralPath $OutputDirectory)) {
    $null = New-Item -ItemType Directory -Path $OutputDirectory -Force
}

$workDir = Join-Path ([System.IO.Path]::GetTempPath()) ("uag-shots-" + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $workDir -Force

function Write-Transcript {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [string] $Name,
        [string] $Command,
        [string] $Body
    )

    $header = @(
        "# $Name"
        "# Command: $Command"
        "# Captured: $((Get-Date).ToString('yyyy-MM-dd HH:mm:ss zzz'))"
        "# PowerShell $($PSVersionTable.PSVersion) on $([System.Environment]::OSVersion.VersionString)"
        ''
        "PS> $Command"
        ''
    )

    $path = Join-Path $OutputDirectory "$Name.txt"
    if ($PSCmdlet.ShouldProcess($path, 'Write transcript')) {
        [System.IO.File]::WriteAllText($path, (($header + $Body) -join "`n"), [System.Text.UTF8Encoding]::new($false))
        Write-Host "  wrote  $Name.txt" -ForegroundColor Green
    }
}

try {
    Write-Host ''
    Write-Host 'Capturing the transcripts that need no lab' -ForegroundColor Cyan
    Write-Host ''

    # ---- 00: the provider list -------------------------------------------
    $command = 'Get-UagProvider | Format-Table Name, Mode, Status -AutoSize'
    Write-Transcript -Name '00-providers' -Command $command -Body (
        (Get-UagProvider | Format-Table Name, Mode, Status -AutoSize | Out-String -Width 140).TrimEnd()
    )

    # ---- 03: local validation --------------------------------------------
    $examplePath = Join-Path $repoRoot 'examples/proxmox-single.ini'
    $command = '(Test-UagConfiguration -Path .\examples\proxmox-single.ini -Local).Checks | Format-Table Check, State, Detail -AutoSize -Wrap'
    Write-Transcript -Name '03-preflight' -Command $command -Body (
        ((Test-UagConfiguration -Path $examplePath -Local -WarningAction SilentlyContinue).Checks |
            Format-Table Check, State, Detail -AutoSize -Wrap | Out-String -Width 118).TrimEnd()
    )

    # ---- 09: the capability matrix ---------------------------------------
    $command = 'Get-UagProvider -Name Proxmox -Capability | Format-Table Capability, State -AutoSize'
    Write-Transcript -Name '09-capability-matrix' -Command $command -Body (
        (Get-UagProvider -Name Proxmox -Capability | Format-Table Capability, State -AutoSize | Out-String -Width 80).TrimEnd()
    )

    # ---- 10: CSV fan-out --------------------------------------------------
    $batchDir = Join-Path $repoRoot 'examples/batch'
    $generated = Join-Path $workDir 'generated'
    $command = 'Import-UagApplianceCsv -Path .\examples\batch\appliances.csv -Template .\examples\batch\template.ini -OutputDirectory .\generated -Validate -Force | Format-Table Appliance, Row, Valid, Path'
    $rows = Import-UagApplianceCsv `
        -Path (Join-Path $batchDir 'appliances.csv') `
        -Template (Join-Path $batchDir 'template.ini') `
        -OutputDirectory $generated -Validate -Force -WarningAction SilentlyContinue

    # Rewrite the temporary path to the one a reader would have used, so the capture is
    # readable without being misleading about what ran.
    $body = ($rows | Select-Object Appliance, Row, Valid,
        @{ Name = 'Path'; Expression = { '.\generated\' + (Split-Path -Leaf $_.Path) } } |
        Format-Table -AutoSize | Out-String -Width 90).TrimEnd()
    Write-Transcript -Name '10-csv-fanout' -Command $command -Body $body

    Write-Host ''
    Write-Host "Transcripts written to $OutputDirectory" -ForegroundColor Green
    Write-Host ''
    Write-Host 'To turn one into a screenshot: run the command in a clean terminal, then capture'
    Write-Host 'the window. Compare it against the .txt first, so you know what should be there.'
    Write-Host ''
    Write-Host 'The screens that need a lab are listed in docs/screenshots/README.md.' -ForegroundColor DarkGray
    Write-Host 'Read the redaction checklist there before committing any image.' -ForegroundColor DarkYellow
    Write-Host ''
}
finally {
    Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue
}
