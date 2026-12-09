<#
.SYNOPSIS
    Regenerates src/UagOrchestrator/Private/VendorSchema.ps1 from an Omnissa bundle.

.DESCRIPTION
    The INI vocabulary this project validates against is derived from the example INI
    files Omnissa ships inside the uagdeploy bundle, not written from memory. This script
    is how that derivation is repeated for a new release, so the claim stays checkable
    instead of becoming folklore.

    It reads only section headers and key names. No vendor file is copied, and no value
    from any example is kept - several of them are sample certificates and endpoints.
    What ends up in the repository is a vocabulary of names.

    Run it when a new UAG release ships, look at the diff, and commit it with the release
    number in the message.

.PARAMETER BundlePath
    The extracted bundle, or the zip. Defaults to $env:UAG_VENDOR_BUNDLE.

.PARAMETER Release
    The release the bundle is for, recorded in the generated file. Taken from the zip
    name when it can be.

.PARAMETER WhatIf
    Report what would change without writing.

.EXAMPLE
    .\scripts\Update-VendorSchema.ps1 -BundlePath C:\Downloads\uagdeploy-26.09.1.0-444.zip

.LINK
    src/UagOrchestrator/Private/VendorSchema.ps1
#>

# After the help block, not before it: a #Requires ahead of comment-based help stops
# Get-Help finding it at all. It is still enforced here - PowerShell parses the whole
# file before running any of it.
#Requires -Version 7.2
#Requires -PSEdition Core

[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string] $BundlePath = $env:UAG_VENDOR_BUNDLE,
    [string] $Release
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0

$repoRoot = Split-Path -Parent $PSScriptRoot
$target = Join-Path $repoRoot 'src/UagOrchestrator/Private/VendorSchema.ps1'

if (-not $BundlePath) {
    throw 'Give -BundlePath, or set UAG_VENDOR_BUNDLE. The bundle comes from Omnissa Customer Connect under your own entitlement; this project ships none.'
}
if (-not (Test-Path -LiteralPath $BundlePath)) {
    throw "'$BundlePath' does not exist."
}

# Sections that repeat with a numeric suffix. AmazonEC2 is deliberately not one: the 2
# belongs to the product name.
$numbered = @('WebReverseProxy', 'OriginHeaderDetails', 'IDPExternalMetadata')

# ---------------------------------------------------------------------------
# Find the example INI files
# ---------------------------------------------------------------------------
$temporary = $null
try {
    $source = $BundlePath
    if ((Get-Item -LiteralPath $BundlePath).Extension -eq '.zip') {
        # Its own empty directory: an archive from elsewhere is untrusted input, and this
        # script only ever reads from it.
        $temporary = Join-Path ([System.IO.Path]::GetTempPath()) ("uag-schema-" + [guid]::NewGuid().ToString('N'))
        # -WhatIf:$false on both: unpacking into a scratch directory this script deletes
        # again is not one of the changes a dry run is asked to preview. The change
        # -WhatIf is about is rewriting the schema file, and that still honours it.
        $null = New-Item -ItemType Directory -Path $temporary -Force -WhatIf:$false
        Expand-Archive -LiteralPath $BundlePath -DestinationPath $temporary -Force -WhatIf:$false
        $source = $temporary

        if (-not $Release -and (Split-Path -Leaf $BundlePath) -match 'uagdeploy-(\d+\.\d+\.\d+)') {
            $Release = $Matches[1]
        }
    }

    $iniFiles = @(Get-ChildItem -LiteralPath $source -Recurse -Filter '*.ini')
    if ($iniFiles.Count -eq 0) {
        throw "No example INI files under '$source'. Point -BundlePath at the uagdeploy bundle."
    }
    Write-Host "Reading $($iniFiles.Count) example INI file(s) from the bundle." -ForegroundColor Cyan

    # -----------------------------------------------------------------------
    # Section headers and key names only
    # -----------------------------------------------------------------------
    $schema = [ordered]@{}
    foreach ($file in $iniFiles) {
        $section = $null
        foreach ($line in (Get-Content -LiteralPath $file.FullName)) {
            $trimmed = $line.Trim()
            if (-not $trimmed -or $trimmed.StartsWith('#')) { continue }

            if ($trimmed -match '^\[([A-Za-z0-9]+)\]$') {
                $name = $Matches[1]
                foreach ($family in $numbered) {
                    if ($name -match "^$([regex]::Escape($family))\d*$") { $name = "$family<n>"; break }
                }
                $section = $name
                if (-not $schema.Contains($section)) { $schema[$section] = [System.Collections.Generic.HashSet[string]]::new() }
                continue
            }

            if ($section -and $trimmed.Contains('=')) {
                $key = $trimmed.Split('=', 2)[0].Trim()
                # The name only. The value is discarded here and never written out.
                if ($key) { $null = $schema[$section].Add(($key -replace '\d+$', '<n>')) }
            }
        }
    }

    # -----------------------------------------------------------------------
    # Also what the vendor scripts themselves read
    # -----------------------------------------------------------------------
    # The example INI files demonstrate the features Omnissa chose to demonstrate, which
    # is not the same as every setting the module supports: gatewayLocation and
    # healthCheckUrl are read by uagdeploy.psm1 and appear in no example. The scripts
    # reach settings as $settings.<Section>.<key>, or $settings.$<SectionVariable>.<key>
    # for the numbered families, so both shapes are read here.
    $scriptFiles = @(Get-ChildItem -LiteralPath $source -Recurse -Include '*.ps1', '*.psm1')
    $scriptText = ($scriptFiles | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw }) -join "`n"

    $fromCode = 0
    foreach ($match in [regex]::Matches($scriptText, '\$settings\.\$?([A-Za-z][A-Za-z0-9]*)\.([A-Za-z][A-Za-z0-9_]*)')) {
        $sectionName = $match.Groups[1].Value
        $key = $match.Groups[2].Value

        # PowerShell members, not settings.
        if ($key -in @('Length', 'length', 'Count', 'count', 'Keys', 'Values', 'Add', 'add', 'Replace', 'replace', 'Contains', 'ContainsKey', 'Trim', 'Substring', 'ToLower', 'ToUpper', 'Split')) { continue }

        foreach ($family in $numbered) {
            if ($sectionName -match "^$([regex]::Escape($family))\d*$") { $sectionName = "$family<n>"; break }
        }
        if (-not $schema.Contains($sectionName)) { continue }   # only sections the examples establish

        if ($schema[$sectionName].Add(($key -replace '\d+$', '<n>'))) { $fromCode++ }
    }
    if ($fromCode -gt 0) {
        Write-Host "  $fromCode key(s) found in the scripts that no example demonstrates." -ForegroundColor Cyan
    }

    $totalKeys = @($schema.Values | ForEach-Object { $_ } | Select-Object -Unique).Count
    Write-Host "Derived $($schema.Count) section(s), $totalKeys distinct key name(s)." -ForegroundColor Cyan

    # -----------------------------------------------------------------------
    # Compare with what is committed, so the diff is visible before writing
    # -----------------------------------------------------------------------
    if (Test-Path -LiteralPath $target) {
        $existing = Get-Content -LiteralPath $target -Raw
        $existingSections = @([regex]::Matches($existing, "^    '([A-Za-z0-9]+)' = @\(", 'Multiline') |
                ForEach-Object { $_.Groups[1].Value })
        $added = @($schema.Keys | Where-Object { $_.Replace('<n>', '') -notin $existingSections })
        $removed = @($existingSections | Where-Object { "$_<n>" -notin $schema.Keys -and $_ -notin $schema.Keys })

        if ($added) { Write-Host "  new section(s): $($added -join ', ')" -ForegroundColor Green }
        if ($removed) { Write-Host "  section(s) no longer in the examples: $($removed -join ', ')" -ForegroundColor Yellow }
        if (-not $added -and -not $removed) { Write-Host '  no section changed.' -ForegroundColor DarkGray }
    }

    if (-not $PSCmdlet.ShouldProcess($target, 'Rewrite the vendor schema')) { return }

    # -----------------------------------------------------------------------
    # Write, keeping everything below the generated data
    # -----------------------------------------------------------------------
    $releaseText = if ($Release) { $Release } else { 'an unrecorded release' }
    $existingText = if (Test-Path -LiteralPath $target) { Get-Content -LiteralPath $target -Raw } else { '' }

    $marker = 'function Get-UagVendorSectionName'
    $tail = if ($existingText.Contains($marker)) { $existingText.Substring($existingText.IndexOf($marker)) } else { '' }
    if (-not $tail) {
        throw "'$target' has no matching functions to keep. Regenerating would discard them; fix the file by hand."
    }

    $out = [System.Collections.Generic.List[string]]::new()
    $out.Add('<#')
    $out.Add('    The Omnissa INI vocabulary: which sections exist and which keys each one defines.')
    $out.Add('')
    $out.Add("    GENERATED by scripts/Update-VendorSchema.ps1 from two places in the uagdeploy")
    $out.Add("    bundle for release ${releaseText}: the example INI files, and the settings the vendor")
    $out.Add('    scripts themselves read. Neither alone is complete - gatewayLocation is read by')
    $out.Add('    uagdeploy.psm1 and appears in no example.')
    $out.Add('')
    $out.Add("    GENERATED - do not edit the data below by hand: regenerate it, look at the diff,")
    $out.Add('    and commit it with the release number.')
    $out.Add('')
    $out.Add('    Nothing here is invented and nothing was taken from memory: a key appears below only')
    $out.Add("    because an example file Omnissa published contains it. That provenance is the whole")
    $out.Add('    value - a list of plausible-looking names would be worse than no list, because it')
    $out.Add('    would turn correct configurations into warnings and teach people to ignore them.')
    $out.Add('')
    $out.Add('    It is NOT exhaustive. The examples demonstrate the features Omnissa chose to')
    $out.Add('    demonstrate, so a key belonging to a feature no example covers is absent. That is')
    $out.Add('    why an unrecognised key is a WARNING and never a failure.')
    $out.Add('')
    $out.Add('    Numbering: WebReverseProxy3, OriginHeaderDetails1 and per-item keys such as ip0 and')
    $out.Add('    trustedCert1 are stored with <n> in place of the digits. AmazonEC2 is not treated')
    $out.Add('    this way: the 2 is part of the product name.')
    $out.Add('')
    $out.Add('    Only names are kept. No value from any example is stored, because several of them')
    $out.Add('    are sample certificates and endpoints, and no vendor file is redistributed.')
    $out.Add('#>')
    $out.Add('')
    $out.Add('# Sections that repeat with a numeric suffix.')
    $out.Add('$script:UagVendorNumberedSections = @(')
    foreach ($family in ($numbered | Sort-Object)) { $out.Add("    '$family'") }
    $out.Add(')')
    $out.Add('')
    $out.Add("# Section -> the keys that bundle's examples define for it. Release $releaseText.")
    $out.Add('$script:UagVendorSchema = @{')
    foreach ($section in ($schema.Keys | Sort-Object)) {
        $out.Add("    '$($section.Replace('<n>', ''))' = @(")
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

    $content = ($out -join "`n") + "`n" + $tail
    [System.IO.File]::WriteAllText($target, $content, [System.Text.UTF8Encoding]::new($false))
    Write-Host "Wrote $target" -ForegroundColor Green
    Write-Host 'Review the diff before committing.' -ForegroundColor DarkGray
}
finally {
    if ($temporary -and (Test-Path -LiteralPath $temporary)) {
        Remove-Item -LiteralPath $temporary -Recurse -Force -ErrorAction SilentlyContinue -WhatIf:$false
    }
}
