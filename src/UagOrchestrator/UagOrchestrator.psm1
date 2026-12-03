<#
    UagOrchestrator - module loader.

    Community project. Not an Omnissa product and not officially supported by Omnissa.
    See LICENSE-NOTICE.md and SECURITY.md before use.
#>

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# PowerShell 7 only.
#
# UagOrchestrator.psd1 already declares PowerShellVersion 7.2 and
# CompatiblePSEditions Core, so Import-Module refuses on Windows PowerShell. This check
# is for the person who dot-sources this .psm1 directly and bypasses the manifest: they
# would otherwise get a confusing parse or runtime error deep inside a provider instead
# of being told the actual problem.
#
# The module genuinely needs 7.2+, not just "a modern PowerShell":
#   ForEach-Object -Parallel          bounded-parallel batch deployment
#   ProcessStartInfo.ArgumentList     launching ssh/scp without shell quoting
#   Set-StrictMode -Version 3.0       property access on a missing member throws
#   $IsWindows and the Core-only
#     assembly set                    platform branching
# ---------------------------------------------------------------------------
if ($PSVersionTable.PSEdition -ne 'Core' -or $PSVersionTable.PSVersion -lt [version]'7.2') {
    throw @"
UagOrchestrator requires PowerShell 7.2 or newer (Core edition).
This session is $($PSVersionTable.PSEdition) $($PSVersionTable.PSVersion).

Install PowerShell 7:  winget install --id Microsoft.PowerShell
Then run 'pwsh' and import the module again.

Note: the Hyper-V key-value pair helper is the one part of this project that runs under
Windows PowerShell 5.1, and it is launched as a child process. You never invoke it
yourself.
"@
}

# ---------------------------------------------------------------------------
# Module-scope state
# ---------------------------------------------------------------------------

$script:UagModuleRoot = $PSScriptRoot

# Registry of provider implementations, populated by Providers/*.ps1
$script:UagProviders = [ordered]@{}

# Secret providers and the one unlocked vault live in Private/Secrets.ps1, which declares
# them before SecretProviders/*.ps1 registers into them.

# Resolved at first use by Get-UagLogPath
$script:UagLogFile = $null

# ---------------------------------------------------------------------------
# Dot-source implementation files. Private first, then providers, then public.
# ---------------------------------------------------------------------------

# SecretProviders sits between Private and Providers: it needs the contract defined in
# Private/Secrets.ps1, and a hypervisor provider may resolve a secret reference.
foreach ($folder in @('Private', 'SecretProviders', 'Providers', 'Public')) {
    $dir = Join-Path $script:UagModuleRoot $folder
    if (-not (Test-Path -LiteralPath $dir)) { continue }
    foreach ($file in Get-ChildItem -LiteralPath $dir -Filter '*.ps1' | Sort-Object Name) {
        try {
            . $file.FullName
        }
        catch {
            throw "Failed to load '$($file.Name)' from '$folder': $($_.Exception.Message)"
        }
    }
}

# ---------------------------------------------------------------------------
# Environment sanity notice (non-fatal; kept quiet unless something is off)
# ---------------------------------------------------------------------------

if (-not (Get-Command -Name ssh -CommandType Application -ErrorAction SilentlyContinue)) {
    Write-Warning "OpenSSH client ('ssh') was not found on PATH. The native Proxmox provider requires ssh and scp. On Windows install the 'OpenSSH Client' optional feature."
}
