function Import-UagApplianceCsv {
    <#
    .SYNOPSIS
        Generates one INI file per row of a CSV, on top of a template INI.

    .DESCRIPTION
        This is how a project of ten or a hundred appliances is defined without
        hand-editing ten or a hundred files. The template holds everything the
        appliances share (DNS, gateway, storages, edge services, certificates); the CSV
        holds only what differs per appliance.

        Column names address a setting in one of two ways:

          Section.Key   explicit, for example 'Proxmox.vmid' or 'General.ip0'
          Key           the section is inferred: a key this tool knows as a [Proxmox] or
                        an [Import] setting goes there, anything else goes to [General]

        A column whose cell is empty for a given row leaves the template value in place,
        so one CSV can mix appliances that override a setting and appliances that do not.

        The generated files are complete, ordinary INI files: they work with this tool,
        and the [General] parts work with the Omnissa vendor scripts.

        Secrets do not belong in a CSV, and a column that looks secret-bearing is
        refused - unless every value in it is a secret *reference*, which is a pointer to
        a vault entry and not a secret. That exception is the point of the feature: it is
        what lets ten appliances have ten different root passwords instead of sharing
        one, which is what actually happens when the alternative is typing a password
        ten times.

            name,         Secrets.rootPassword
            uag-edge-01,  keepass:UAG Lab/uag-edge-01
            uag-edge-02,  keepass:UAG Lab/uag-edge-02

        The check is per cell, not per column: one literal among the references is
        refused by row and column, because a single pasted password in a file about to
        be committed is exactly what this rule exists to catch.

    .PARAMETER Path
        The CSV file.

    .PARAMETER Template
        The template INI file every row is layered on top of.

    .PARAMETER OutputDirectory
        Where to write the generated INI files. Created if missing.

    .PARAMETER NameColumn
        Column holding the appliance name, which also becomes the file name. Defaults to
        'name', then 'General.name'.

    .PARAMETER Delimiter
        CSV delimiter. Defaults to a comma.

    .PARAMETER Force
        Overwrite existing generated files.

    .PARAMETER Validate
        Run Test-UagConfiguration -Local on each generated file and report the result.

    .OUTPUTS
        One Uag.GeneratedConfiguration per row.

    .EXAMPLE
        Import-UagApplianceCsv -Path .\examples\batch\appliances.csv `
                               -Template .\examples\batch\template.ini `
                               -OutputDirectory .\examples\batch -Validate

    .EXAMPLE
        Import-UagApplianceCsv -Path .\fleet.csv -Template .\prod.ini -OutputDirectory .\out |
            Select-Object -ExpandProperty Path |
            Invoke-UagBatchDeployment -Mode Parallel -MaxConcurrency 2 -WhatIf
    #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true, Position = 0)]
        [ValidateNotNullOrEmpty()]
        [string] $Path,

        [Parameter(Mandatory = $true, Position = 1)]
        [ValidateNotNullOrEmpty()]
        [string] $Template,

        [Parameter(Mandatory = $true, Position = 2)]
        [ValidateNotNullOrEmpty()]
        [string] $OutputDirectory,

        [string] $NameColumn,
        [string] $Delimiter = ',',
        [switch] $Force,
        [switch] $Validate
    )

    $csvPath = (Resolve-Path -LiteralPath $Path -ErrorAction Stop).Path
    $templatePath = (Resolve-Path -LiteralPath $Template -ErrorAction Stop).Path
    $rows = @(Import-Csv -LiteralPath $csvPath -Delimiter $Delimiter)
    if ($rows.Count -eq 0) { throw "'$csvPath' has no data rows." }

    $columns = @($rows[0].PSObject.Properties.Name)

    # Refuse secrets in a CSV: it is the file most likely to be shared or committed.
    # A column of vault references is allowed, because a reference is not a secret - see
    # Test-UagSecretValue for why that distinction is drawn on the value, not the name.
    $secretColumns = @($columns | Where-Object { Test-UagSecretKeyName -Name ($_ -replace '^.*\.', '') })

    $literalColumns = [System.Collections.Generic.List[string]]::new()
    foreach ($column in $secretColumns) {
        $rowNumber = 1
        foreach ($row in $rows) {
            $rowNumber++
            $cell = [string]$row.$column
            if ([string]::IsNullOrWhiteSpace($cell)) { continue }
            if (Test-UagSecretReferenceSyntax -Value $cell) { continue }

            # The column, the row and nothing else. Quoting the cell would copy the
            # password into an error message, a transcript and probably a bug report.
            $literalColumns.Add("$column (row $rowNumber)")
            break
        }
    }

    if ($literalColumns.Count -gt 0) {
        throw "The CSV holds a value that looks like a secret rather than a reference: $($literalColumns -join ', '). Passwords and keys must not live in a CSV. Put the password in a vault and write a reference such as 'keepass:UAG Lab/uag-edge-01' instead, or supply the password at deployment time."
    }

    if ($secretColumns.Count -gt 0) {
        Write-Verbose "Secret-bearing column(s) $($secretColumns -join ', ') hold vault references only, which is allowed."
    }

    if (-not $NameColumn) {
        $NameColumn = @('name', 'General.name') | Where-Object { $_ -in $columns } | Select-Object -First 1
    }
    if (-not $NameColumn -or $NameColumn -notin $columns) {
        throw "The CSV needs a column holding the appliance name. Add 'name' or 'General.name', or pass -NameColumn. Columns found: $($columns -join ', ')."
    }

    # Keys that belong to a section other than [General] when a column is unqualified.
    $proxmoxKeys = @(
        'sshHost', 'sshUser', 'sshPort', 'sshIdentityFile', 'sshKnownHostsFile', 'sshUseSudo',
        'sshTimeoutSeconds', 'sshSkipHostKeyVerification', 'node', 'vmid', 'vmidAuto',
        'diskStorage', 'snippetStorage', 'cloudInitStorage', 'diskSizeGb', 'cores', 'sockets',
        'memory', 'cpu', 'bios', 'machine', 'scsihw', 'ostype', 'agent', 'nicModel',
        'bridge0', 'bridge1', 'bridge2', 'vlan0', 'vlan1', 'vlan2', 'mac0', 'mac1', 'mac2',
        'smbios1', 'smbiosEnabled', 'pool', 'tags', 'protection', 'startOnBoot', 'startAfterDeploy'
    )
    $importKeys = @(
        'source', 'format', 'sha256', 'stagingDir', 'remoteImage', 'reuseIfPresent',
        'verifyChecksum', 'convertOnNode', 'keepStaged', 'uploadTimeoutSeconds'
    )

    if (-not (Test-Path -LiteralPath $OutputDirectory)) {
        if ($PSCmdlet.ShouldProcess($OutputDirectory, 'Create the output directory')) {
            $null = New-Item -ItemType Directory -Path $OutputDirectory -Force
        }
    }
    $outRoot = (Resolve-Path -LiteralPath $OutputDirectory).Path

    $seenNames = @{}
    $rowNumber = 1

    foreach ($row in $rows) {
        $rowNumber++
        $applianceName = [string]$row.$NameColumn
        if ([string]::IsNullOrWhiteSpace($applianceName)) {
            throw "Row $rowNumber has no value in '$NameColumn'."
        }
        $applianceName = $applianceName.Trim()
        if ($applianceName -notmatch '^[A-Za-z0-9][A-Za-z0-9-]{0,31}$') {
            throw "Row ${rowNumber}: appliance name '$applianceName' is not usable. Use 1 to 32 characters: letters, digits and hyphens, starting with a letter or digit."
        }
        if ($seenNames.ContainsKey($applianceName)) {
            throw "Appliance name '$applianceName' appears twice (rows $($seenNames[$applianceName]) and $rowNumber). Names must be unique: they become VM names and file names."
        }
        $seenNames[$applianceName] = $rowNumber

        # Re-read the template per row so rows never contaminate each other.
        $config = Import-UagIni -Path $templatePath
        $applied = [ordered]@{}

        foreach ($column in $columns) {
            $value = [string]$row.$column
            if ([string]::IsNullOrWhiteSpace($value)) { continue }
            $value = $value.Trim()

            if ($column -match '^([A-Za-z0-9_-]+)\.(.+)$') {
                $section = $Matches[1]
                $key = $Matches[2]
            }
            else {
                $key = $column
                $section = if ($key -in $proxmoxKeys) { 'Proxmox' }
                elseif ($key -in $importKeys) { 'Import' }
                else { 'General' }
            }

            Set-UagSetting -Configuration $config -Section $section -Name $key -Value $value
            $applied["$section/$key"] = $value
        }

        # The name column always lands in [General] name, whatever it was called.
        Set-UagSetting -Configuration $config -Section 'General' -Name 'name' -Value $applianceName
        $applied['General/name'] = $applianceName

        $outFile = Join-Path $outRoot "$applianceName.ini"
        if ((Test-Path -LiteralPath $outFile) -and -not $Force) {
            throw "'$outFile' already exists. Pass -Force to regenerate, or choose another -OutputDirectory."
        }

        $written = $null
        if ($PSCmdlet.ShouldProcess($outFile, "Generate the INI for '$applianceName'")) {
            $null = Export-UagIni -Configuration $config -Path $outFile -Force:$Force
            $written = $outFile
        }

        $validation = $null
        if ($Validate -and $written) {
            $validation = Test-UagConfiguration -Path $written -Local
        }

        [pscustomobject]@{
            PSTypeName = 'Uag.GeneratedConfiguration'
            Appliance  = $applianceName
            Row        = $rowNumber
            Path       = $written
            Overrides  = $applied
            Valid      = if ($validation) { $validation.Valid } else { $null }
            Validation = $validation
        }
    }

    Write-UagLog -Activity 'csv:import' -Message "Generated $($rows.Count) INI file(s) in '$outRoot' from '$csvPath' on template '$templatePath'."
}
