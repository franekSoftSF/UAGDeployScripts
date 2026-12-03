<#
    Vendor-compatible INI handling.

    Goals, in priority order:
      1. Parse exactly what the Omnissa uagdeploy.psm1 ImportIni function parses, so a
         working vendor INI keeps working and produces the same settings.
      2. Never silently discard anything. Unknown sections and unknown keys are kept
         verbatim; anything the vendor parser would drop is reported as a warning.
      3. Allow lossless round-trip export, preserving comments, blank lines and order.

    Vendor parser behaviour that is reproduced here on purpose:
      * Lines whose first non-space character is '#' are comments.
      * A section header must match ^\[(.+)\]$ on its own line.
      * A key/value line matches ([A-Za-z0-9#_-]+)=(.+) - note that an EMPTY value
        does not match, so 'sshEnabled=' leaves the key unset rather than empty.
      * Values are trimmed, and a value wrapped in double quotes is unwrapped with
        \" unescaped (UAG 26.03+ INI exports do this).
      * A repeated [Section] header RESETS that section; earlier keys are lost.
#>

$script:UagIniSectionRegex = '^\s*\[(.+)\]\s*$'
$script:UagIniPairRegex    = '^\s*([A-Za-z0-9#_-]+)\s*=(.*)$'
$script:UagIniCommentRegex = '^\s*[#;]'

function New-UagIniSection {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory = $true)][string] $Name)

    return [pscustomobject]@{
        PSTypeName = 'Uag.IniSection'
        Name       = $Name
        Values     = [ordered]@{}
    }
}

function Import-UagIni {
    <#
    .SYNOPSIS
        Reads a vendor-compatible UAG INI file.

    .DESCRIPTION
        Returns a Uag.Configuration object that carries:
          Sections  - ordered, case-insensitive section -> key -> value map
          Layout    - the original line structure, for lossless Export-UagIni
          Warnings  - everything that looked wrong or that the vendor parser drops

        No validation of UAG semantics happens here. Use Test-UagConfiguration for that.

    .PARAMETER Path
        Path to the .ini file.

    .PARAMETER Encoding
        Text encoding passed to Get-Content. Defaults to utf8.

    .EXAMPLE
        $config = Import-UagIni -Path .\examples\proxmox-single.ini
        $config.Sections.General.Values['name']

    .EXAMPLE
        (Import-UagIni -Path .\uag.ini).Warnings
        Shows lines the vendor parser would quietly ignore.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true, Position = 0, ValueFromPipelineByPropertyName = $true)]
        [ValidateNotNullOrEmpty()]
        [string] $Path,

        [string] $Encoding = 'utf8'
    )

    process {
        $resolved = (Resolve-Path -LiteralPath $Path -ErrorAction Stop).Path
        $lines = @(Get-Content -LiteralPath $resolved -Encoding $Encoding)

        $sections = [ordered]@{}
        $layout   = [System.Collections.Generic.List[object]]::new()
        $warnings = [System.Collections.Generic.List[string]]::new()
        $current  = $null
        $lineNo   = 0

        foreach ($raw in $lines) {
            $lineNo++

            if ($raw -match $script:UagIniCommentRegex) {
                if ($raw -match '^\s*;') {
                    $warnings.Add("Line ${lineNo}: a leading semicolon is treated as a comment by this tool but NOT by the vendor parser. Use '#' instead.")
                }
                $layout.Add([pscustomobject]@{ Kind = 'Comment'; Section = $current; Name = $null; Raw = $raw })
                continue
            }

            if ([string]::IsNullOrWhiteSpace($raw)) {
                $layout.Add([pscustomobject]@{ Kind = 'Blank'; Section = $current; Name = $null; Raw = $raw })
                continue
            }

            if ($raw -match $script:UagIniSectionRegex) {
                $name = $Matches[1].Trim()
                if ($sections.Contains($name)) {
                    $warnings.Add("Line ${lineNo}: section [$name] appears more than once. The vendor parser discards everything read for [$name] before this point; this tool does the same.")
                }
                $current = $name
                $sections[$name] = New-UagIniSection -Name $name
                $layout.Add([pscustomobject]@{ Kind = 'Section'; Section = $name; Name = $null; Raw = $raw })
                continue
            }

            if ($raw -match $script:UagIniPairRegex) {
                $key   = $Matches[1]
                $value = $Matches[2].Trim()

                if (-not $current) {
                    $warnings.Add("Line ${lineNo}: '$key=...' appears before any [Section] header and is ignored.")
                    $layout.Add([pscustomobject]@{ Kind = 'Orphan'; Section = $null; Name = $key; Raw = $raw })
                    continue
                }

                if ($value.Length -eq 0) {
                    $warnings.Add("Line ${lineNo}: [$current] $key has an empty value and is therefore NOT set. This matches the vendor parser.")
                    $layout.Add([pscustomobject]@{ Kind = 'EmptyPair'; Section = $current; Name = $key; Raw = $raw })
                    continue
                }

                if (($value.Length -ge 2) -and $value.StartsWith('"') -and $value.EndsWith('"')) {
                    $value = $value.Substring(1, $value.Length - 2) -replace '\\"', '"'
                }

                if ($sections[$current].Values.Contains($key)) {
                    $warnings.Add("Line ${lineNo}: [$current] $key is set more than once; the last value wins.")
                }
                $sections[$current].Values[$key] = $value
                $layout.Add([pscustomobject]@{ Kind = 'Pair'; Section = $current; Name = $key; Raw = $raw })
                continue
            }

            $warnings.Add("Line ${lineNo}: could not be parsed and is ignored.")
            $layout.Add([pscustomobject]@{ Kind = 'Unparsed'; Section = $current; Name = $null; Raw = $raw })
        }

        $config = [pscustomobject]@{
            PSTypeName = 'Uag.Configuration'
            Path       = $resolved
            Name       = $null
            Sections   = $sections
            Layout     = $layout
            Warnings   = $warnings.ToArray()
            Origin     = [ordered]@{}
        }

        $config.Name = Get-UagSetting -Configuration $config -Section 'General' -Name 'name'

        Write-UagLog -Activity 'ini:import' -Message "Parsed '$resolved': $($sections.Count) section(s), $($warnings.Count) warning(s)."
        return $config
    }
}

function ConvertTo-UagVendorSettings {
    <#
    .SYNOPSIS
        Produces the nested hashtable shape expected by the Omnissa uagdeploy.psm1 functions.

    .DESCRIPTION
        The vendor functions index settings as $settings.General.name. PowerShell
        hashtables are case-insensitive, so this view behaves like the vendor's own
        ImportIni output and can be handed straight to GetJSONSettings and friends.

    .PARAMETER Configuration
        A Uag.Configuration from Import-UagIni.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory = $true, ValueFromPipeline = $true)]
        [PSTypeName('Uag.Configuration')] $Configuration
    )

    process {
        $out = @{}
        foreach ($sectionName in $Configuration.Sections.Keys) {
            $inner = @{}
            $section = $Configuration.Sections[$sectionName]
            foreach ($key in $section.Values.Keys) {
                $inner[[string]$key] = [string]$section.Values[$key]
            }
            $out[[string]$sectionName] = $inner
        }
        return $out
    }
}

function Get-UagSetting {
    <#
    .SYNOPSIS
        Reads one setting, case-insensitively, returning a default when absent.

    .DESCRIPTION
        Use this instead of indexing Sections directly: it does not throw on a missing
        section, it trims, and it treats whitespace-only values as absent, which is how
        the vendor scripts behave.

    .PARAMETER Configuration
        A Uag.Configuration from Import-UagIni.

    .PARAMETER Section
        Section name, for example 'General' or 'Proxmox'.

    .PARAMETER Name
        Key name, for example 'ip0'.

    .PARAMETER Default
        Returned when the key is absent or empty.

    .EXAMPLE
        Get-UagSetting -Configuration $c -Section Proxmox -Name node -Default 'pve'
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)]
        [PSTypeName('Uag.Configuration')] $Configuration,

        [Parameter(Mandatory = $true, Position = 0)]
        [string] $Section,

        [Parameter(Mandatory = $true, Position = 1)]
        [string] $Name,

        [AllowNull()]
        [string] $Default = $null
    )

    if (-not $Configuration.Sections.Contains($Section)) { return $Default }
    $values = $Configuration.Sections[$Section].Values
    if (-not $values.Contains($Name)) { return $Default }
    $value = [string]$values[$Name]
    if ([string]::IsNullOrWhiteSpace($value)) { return $Default }
    return $value.Trim()
}

function Set-UagSetting {
    <#
    .SYNOPSIS
        Sets or adds one setting on a Uag.Configuration in memory.

    .DESCRIPTION
        Changes the in-memory configuration only; nothing is written until you call
        Export-UagIni. A key that was not in the original file is then written inside its
        existing section, or under a new section header when the section itself is new.

    .PARAMETER Configuration
        A Uag.Configuration from Import-UagIni.

    .PARAMETER Section
        Section name, for example 'General' or 'Proxmox'. Created when missing.

    .PARAMETER Name
        Key name, for example 'vmid'.

    .PARAMETER Value
        The value to set.

    .EXAMPLE
        $config = Import-UagIni -Path .\template.ini
        Set-UagSetting -Configuration $config -Section General -Name name -Value 'uag-lab-07'
        Set-UagSetting -Configuration $config -Section Proxmox -Name vmid -Value '917'
        Export-UagIni -Configuration $config -Path .\uag-lab-07.ini

    .EXAMPLE
        Set-UagSetting -Configuration $config -Section HyperV -Name vlan0 -Value '100'
        Adds the [HyperV] section if the file did not have one.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [PSTypeName('Uag.Configuration')] $Configuration,

        [Parameter(Mandatory = $true, Position = 0)] [string] $Section,
        [Parameter(Mandatory = $true, Position = 1)] [string] $Name,
        [Parameter(Mandatory = $true, Position = 2)] [AllowEmptyString()] [string] $Value
    )

    if (-not $Configuration.Sections.Contains($Section)) {
        $Configuration.Sections[$Section] = New-UagIniSection -Name $Section
    }
    $Configuration.Sections[$Section].Values[$Name] = $Value
}

function Export-UagIni {
    <#
    .SYNOPSIS
        Writes a Uag.Configuration back to an INI file, preserving comments and order.

    .DESCRIPTION
        Lines present at import keep their original text unless the value changed, in
        which case 'key=newvalue' is written with the original indentation. Keys added
        in memory are appended at the end of the file under a marker comment.

        Secret-bearing keys are NOT written unless -IncludeSecrets is given, because
        the usual reason to export is to share or archive a configuration.

    .PARAMETER Configuration
        Configuration to write.

    .PARAMETER Path
        Destination file. Refuses to overwrite unless -Force is given.

    .PARAMETER IncludeSecrets
        Write secret-bearing keys too. The resulting file must then be treated as a secret.

    .PARAMETER Force
        Allow overwriting an existing file.

    .EXAMPLE
        Export-UagIni -Configuration $c -Path .\sanitised.ini
    #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true, ValueFromPipeline = $true)]
        [PSTypeName('Uag.Configuration')] $Configuration,

        [Parameter(Mandatory = $true, Position = 0)]
        [string] $Path,

        [switch] $IncludeSecrets,
        [switch] $Force
    )

    process {
        $full = [System.IO.Path]::GetFullPath($Path)
        if ((Test-Path -LiteralPath $full) -and -not $Force) {
            throw "Refusing to overwrite '$full'. Pass -Force if that is intended."
        }

        $emitted = @{}
        $out = [System.Collections.Generic.List[string]]::new()

        # Where each existing section ends, so a key added in memory can be written
        # INSIDE that section. Writing a second [Section] header instead would be read
        # back as a duplicate, and the vendor parser resets a section on its second
        # header, so every original key in it would be silently lost.
        $anchor = [ordered]@{}

        foreach ($entry in $Configuration.Layout) {
            if ($entry.Kind -eq 'Section') {
                $out.Add($entry.Raw)
                # Default anchor: immediately after the header, for a section whose keys
                # were all removed.
                if (-not $anchor.Contains($entry.Section)) { $anchor[$entry.Section] = $out.Count }
                continue
            }

            if ($entry.Kind -ne 'Pair') {
                $out.Add($entry.Raw)
                continue
            }

            $section = $entry.Section
            $key = $entry.Name
            if (-not $Configuration.Sections.Contains($section)) { continue }
            $values = $Configuration.Sections[$section].Values
            if (-not $values.Contains($key)) { continue }

            if ((-not $IncludeSecrets) -and (Test-UagSecretValue -Name $key -Value ([string]$values[$key]))) {
                $out.Add("# $key omitted by Export-UagIni (secret-bearing). Use -IncludeSecrets to write it.")
                $emitted["$section/$key"] = $true
                $anchor[$section] = $out.Count
                continue
            }

            $indent = ([regex]::Match($entry.Raw, '^\s*')).Value
            $out.Add("$indent$key=$($values[$key])")
            $emitted["$section/$key"] = $true
            $anchor[$section] = $out.Count
        }

        # Collect what still has to be written, per section.
        $insertions = [System.Collections.Generic.List[object]]::new()
        $newSections = [System.Collections.Generic.List[string]]::new()

        foreach ($sectionName in $Configuration.Sections.Keys) {
            $pending = @()
            foreach ($key in $Configuration.Sections[$sectionName].Values.Keys) {
                if ($emitted.ContainsKey("$sectionName/$key")) { continue }
                if ((-not $IncludeSecrets) -and
                    (Test-UagSecretValue -Name $key -Value ([string]$Configuration.Sections[$sectionName].Values[$key]))) {
                    continue
                }
                $pending += $key
            }
            if ($pending.Count -eq 0) { continue }

            $lines = @($pending | ForEach-Object { "$_=$($Configuration.Sections[$sectionName].Values[$_])" })

            if ($anchor.Contains($sectionName)) {
                $insertions.Add([pscustomobject]@{ Index = [int]$anchor[$sectionName]; Lines = $lines })
            }
            else {
                $newSections.Add($sectionName)
                $newSections.Add($lines -join "`n")
            }
        }

        # Insert from the bottom up, so an earlier insertion cannot shift a later index.
        foreach ($insertion in ($insertions | Sort-Object -Property Index -Descending)) {
            $out.InsertRange($insertion.Index, [string[]]$insertion.Lines)
        }

        # A section that did not exist in the original file is appended with its header.
        for ($i = 0; $i -lt $newSections.Count; $i += 2) {
            $out.Add('')
            $out.Add("[$($newSections[$i])]")
            foreach ($line in ($newSections[$i + 1] -split "`n")) { $out.Add($line) }
        }

        if ($PSCmdlet.ShouldProcess($full, 'Write INI file')) {
            $dir = Split-Path -Parent $full
            if ($dir -and -not (Test-Path -LiteralPath $dir)) {
                $null = New-Item -ItemType Directory -Path $dir -Force
            }
            [System.IO.File]::WriteAllLines($full, $out, [System.Text.UTF8Encoding]::new($false))
            $secretState = if ($IncludeSecrets) { 'INCLUDED' } else { 'omitted' }
            Write-UagLog -Activity 'ini:export' -Message "Wrote '$full' ($($out.Count) lines, secrets $secretState)."
        }
        return $full
    }
}

function Merge-UagConfiguration {
    <#
    .SYNOPSIS
        Merges configurations with deterministic precedence.

    .DESCRIPTION
        Precedence is lowest first: later arguments win key by key. The documented
        project order is

            project defaults  <  service template  <  appliance overrides

        so call it as

            Merge-UagConfiguration -Layer $defaults, $template, $appliance

        Unknown sections and keys are carried through from every layer. The result
        records, per key, which layer supplied the winning value, so that
        Get-UagEffectiveConfiguration can show the provenance.

    .PARAMETER Layer
        One or more Uag.Configuration objects, lowest precedence first.

    .EXAMPLE
        $effective = Merge-UagConfiguration -Layer $projectDefaults, $applianceIni
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true, Position = 0)]
        [ValidateNotNullOrEmpty()]
        [object[]] $Layer
    )

    foreach ($candidate in $Layer) {
        if ($candidate.PSObject.TypeNames -notcontains 'Uag.Configuration') {
            throw 'Merge-UagConfiguration accepts only Uag.Configuration objects from Import-UagIni.'
        }
    }

    $sections = [ordered]@{}
    $origin   = [ordered]@{}
    $layout   = [System.Collections.Generic.List[object]]::new()
    $warnings = [System.Collections.Generic.List[string]]::new()

    foreach ($config in $Layer) {
        $label = if ($config.Path) { Split-Path -Leaf $config.Path } else { 'in-memory' }
        foreach ($w in $config.Warnings) { $warnings.Add("[$label] $w") }

        foreach ($sectionName in $config.Sections.Keys) {
            if (-not $sections.Contains($sectionName)) {
                $sections[$sectionName] = New-UagIniSection -Name $sectionName
            }
            foreach ($key in $config.Sections[$sectionName].Values.Keys) {
                $sections[$sectionName].Values[$key] = $config.Sections[$sectionName].Values[$key]
                $origin["$sectionName/$key"] = $label
            }
        }
        foreach ($entry in $config.Layout) { $layout.Add($entry) }
    }

    $merged = [pscustomobject]@{
        PSTypeName = 'Uag.Configuration'
        Path       = $null
        Name       = $null
        Sections   = $sections
        Layout     = $layout
        Warnings   = $warnings.ToArray()
        Origin     = $origin
    }
    $merged.Name = Get-UagSetting -Configuration $merged -Section 'General' -Name 'name'
    return $merged
}

function Get-UagEffectiveConfiguration {
    <#
    .SYNOPSIS
        Flattens a configuration into one redacted row per setting, with provenance.

    .DESCRIPTION
        This is what an operator should read before deploying, and what the
        "effective configuration" view of a future GUI binds to.

    .PARAMETER Configuration
        Configuration, normally the output of Merge-UagConfiguration.

    .PARAMETER IncludeSecrets
        Show secret values in clear text. Off by default.

    .EXAMPLE
        Get-UagEffectiveConfiguration -Configuration $effective | Format-Table -AutoSize
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true, ValueFromPipeline = $true)]
        [PSTypeName('Uag.Configuration')] $Configuration,

        [switch] $IncludeSecrets
    )

    process {
        $fallback = if ($Configuration.Path) { Split-Path -Leaf $Configuration.Path } else { 'in-memory' }

        foreach ($sectionName in $Configuration.Sections.Keys) {
            foreach ($key in $Configuration.Sections[$sectionName].Values.Keys) {
                $value = [string]$Configuration.Sections[$sectionName].Values[$key]
                $secret = Test-UagSecretValue -Name $key -Value $value
                $source = $fallback
                if ($Configuration.Origin -and $Configuration.Origin.Contains("$sectionName/$key")) {
                    $source = $Configuration.Origin["$sectionName/$key"]
                }

                [pscustomobject]@{
                    PSTypeName = 'Uag.EffectiveSetting'
                    Section    = $sectionName
                    Name       = $key
                    Value      = if ($secret -and -not $IncludeSecrets) { '***REDACTED***' } else { $value }
                    IsSecret   = $secret
                    Source     = $source
                }
            }
        }
    }
}
