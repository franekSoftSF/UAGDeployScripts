<#
.SYNOPSIS
    Regenerates src/UagOrchestrator/Private/SettingSchema.ps1 from this repository.

.DESCRIPTION
    The vocabulary of settings THIS project reads - as opposed to the Omnissa one, which
    scripts/Update-VendorSchema.ps1 derives from the vendor bundle. It is the list an
    editor offers when adding a setting, so it has to be right, and the way to keep it
    right is to derive it rather than maintain it by hand.

    Three sources, because none of them is complete on its own:

      call sites    every Get-UagSetting and every provider accessor wrapper in src/.
                    This is what the code actually reads, and it is authoritative - but
                    blind to any key read through a shape this extractor does not know.
      examples      examples/*.ini, which are reviewed and cover every supported
                    section. These catch exactly that blind spot.
      descriptors   each provider's declared RequiredKey and PerNicKey.

    tests/ApplianceSetting.Tests.ps1 asserts that every key a shipped example uses ends
    up here, so the file cannot quietly fall behind the examples.

    Run it after adding a setting, look at the diff, commit it with the change.

.PARAMETER WhatIf
    Report what would change without writing.

.EXAMPLE
    .\scripts\Update-SettingSchema.ps1 -WhatIf

.LINK
    scripts/Update-VendorSchema.ps1
#>

# After the help block, not before it: a #Requires ahead of comment-based help stops
# Get-Help finding it at all. It is still enforced here - PowerShell parses the whole
# file before running any of it.
#Requires -Version 7.2
#Requires -PSEdition Core

[CmdletBinding(SupportsShouldProcess = $true)]
param()

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0

$repoRoot = Split-Path -Parent $PSScriptRoot
$target = Join-Path $repoRoot 'src/UagOrchestrator/Private/SettingSchema.ps1'

# Sections this project reads. A section not listed here belongs to the vendor and is
# covered by the other schema.
$ours = @('General', 'Proxmox', 'HyperV', 'Import', 'Orchestrator', 'Secrets', 'Nutanix', 'OpenShift', 'VSphere')

$schema = @{}
function Add-Key {
    param([string] $Section, [string] $Key)
    if (-not $Section -or -not $Key) { return }
    if (-not $schema.ContainsKey($Section)) { $schema[$Section] = [System.Collections.Generic.HashSet[string]]::new() }
    # Indexed keys are stored by family: ip0 and ip1 are one entry.
    $null = $schema[$Section].Add(($Key -replace '\d+$', '<n>'))
}

# ---------------------------------------------------------------------------
# 1. The call sites
# ---------------------------------------------------------------------------
$source = (Get-ChildItem -LiteralPath (Join-Path $repoRoot 'src/UagOrchestrator') -Recurse -Filter '*.ps1' |
        ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw }) -join "`n"

# Each provider wraps Get-UagSetting in its own accessor, so find the wrappers and the
# section each one is bound to, then read their call sites too.
$wrappers = @{}
foreach ($match in [regex]::Matches($source, '(?s)function\s+(Get-Uag\w*Setting)\s*\{(.*?)\n\}')) {
    $name = $match.Groups[1].Value
    if ($name -eq 'Get-UagSetting') { continue }
    $sectionMatch = [regex]::Match($match.Groups[2].Value, "-Section\s+'([A-Za-z]+)'")
    if ($sectionMatch.Success) { $wrappers[$name] = $sectionMatch.Groups[1].Value }
}
Write-Host "Accessor wrappers: $(($wrappers.Keys | Sort-Object) -join ', ')" -ForegroundColor DarkGray

foreach ($match in [regex]::Matches($source, "Get-UagSetting\b[^\n]*?-Section\s+'([A-Za-z]+)'[^\n]*?-Name\s+[`"']([^`"'$]+)[`"']")) {
    Add-Key -Section $match.Groups[1].Value -Key $match.Groups[2].Value
}
foreach ($wrapper in $wrappers.Keys) {
    foreach ($match in [regex]::Matches($source, "$([regex]::Escape($wrapper))\b[^\n]*?-Name\s+[`"']([^`"'$]+)[`"']")) {
        Add-Key -Section $wrappers[$wrapper] -Key $match.Groups[1].Value
    }
}

# ---------------------------------------------------------------------------
# 2. The examples
# ---------------------------------------------------------------------------
foreach ($file in (Get-ChildItem -LiteralPath (Join-Path $repoRoot 'examples') -Recurse -Filter '*.ini')) {
    $section = $null
    foreach ($line in (Get-Content -LiteralPath $file.FullName)) {
        $trimmed = $line.Trim()
        if (-not $trimmed -or $trimmed.StartsWith('#')) { continue }
        if ($trimmed -match '^\[([A-Za-z0-9]+)\]$') { $section = $Matches[1]; continue }
        if ($section -in $ours -and $trimmed.Contains('=')) {
            Add-Key -Section $section -Key ($trimmed.Split('=', 2)[0].Trim())
        }
    }
}

# ---------------------------------------------------------------------------
# 3. The provider descriptors
# ---------------------------------------------------------------------------
Import-Module (Join-Path $repoRoot 'src/UagOrchestrator/UagOrchestrator.psd1') -Force
foreach ($provider in (Get-UagProvider)) {
    foreach ($key in $provider.RequiredKey) { Add-Key -Section $provider.SectionName -Key $key }
    foreach ($key in $provider.PerNicKey) { Add-Key -Section $provider.SectionName -Key "$key<n>" }
}

$total = @($schema.Values | ForEach-Object { $_ } | Select-Object -Unique).Count
Write-Host "Derived $($schema.Count) section(s), $total distinct key name(s)." -ForegroundColor Cyan

if (-not $PSCmdlet.ShouldProcess($target, 'Rewrite the setting schema')) { return }

$out = [System.Collections.Generic.List[string]]::new()
$out.Add('<#')
$out.Add('    The settings this project itself reads, per section.')
$out.Add('')
$out.Add('    GENERATED by scripts/Update-SettingSchema.ps1. Do not edit by hand.')
$out.Add('')
$out.Add('    Derived from three sources, because none is complete on its own: every')
$out.Add('    Get-UagSetting and provider accessor call site in src/, which is what the code')
$out.Add('    actually reads; the shipped examples, which catch what the extractor cannot see;')
$out.Add("    and each provider's declared RequiredKey and PerNicKey.")
$out.Add('')
$out.Add('    tests/ApplianceSetting.Tests.ps1 asserts that every key a shipped example uses')
$out.Add('    appears here, so this cannot quietly fall behind the examples.')
$out.Add('')
$out.Add('    This is the vocabulary the editor offers when adding a setting. It is NOT a')
$out.Add('    whitelist: an unrecognised key is reported by validation, never refused, exactly')
$out.Add('    as for the vendor sections.')
$out.Add('')
$out.Add('    Indexed keys - ip0, bridge1 - are stored with <n> and matched by stripping a')
$out.Add('    trailing number.')
$out.Add('#>')
$out.Add('')
$out.Add('$script:UagSettingSchema = @{')
foreach ($section in ($schema.Keys | Sort-Object)) {
    $out.Add("    '$section' = @(")
    $line = '        '
    foreach ($key in ($schema[$section] | Sort-Object)) {
        $piece = "'$key', "
        if (($line.Length + $piece.Length) -gt 96) { $out.Add($line.TrimEnd()); $line = '        ' }
        $line += $piece
    }
    $out.Add($line.TrimEnd().TrimEnd(','))
    $out.Add('    )')
}
$out.Add('}')
$out.Add('')

[System.IO.File]::WriteAllText($target, ($out -join "`n"), [System.Text.UTF8Encoding]::new($false))
Write-Host "Wrote $target" -ForegroundColor Green
Write-Host 'Review the diff before committing.' -ForegroundColor DarkGray
