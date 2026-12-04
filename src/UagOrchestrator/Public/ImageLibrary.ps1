<#
    Image library.

    A small local catalog of the UAG images you already have, so that a checksum is
    computed once rather than before every deployment and so that an INI file can refer
    to an image by name instead of by path.

    No vendor image is ever bundled, downloaded or redistributed by this project. The
    catalog stores metadata and a path; the file stays where you put it.
#>

function Get-UagImageCatalogPath {
    [CmdletBinding()]
    [OutputType([string])]
    param()
    return Join-Path (Get-UagDataRoot) 'images.json'
}

function Register-UagImage {
    <#
    .SYNOPSIS
        Adds a UAG image to the local catalog, recording its checksum and format.

    .DESCRIPTION
        Reads the file once to compute a SHA-256 and, for a QCOW2, records its virtual
        size and whether it has a backing file. Nothing is copied: the catalog points at
        the file where it already lives.

        When you supply -VendorSha256 the computed digest is compared with it and the
        entry is marked as vendor-verified. Without it the entry is explicitly marked
        'locally calculated, not vendor verified', because a digest you computed
        yourself from a file you already have proves only that the file has not changed
        since, not that it is the file Omnissa published.

    .PARAMETER Path
        The image file: .qcow2, .ova, .vmdk or .vhdx. With -Uri, where to put the
        download: a file path, or a directory to take the name from the server.

    .PARAMETER Uri
        Fetch the image from this URL first, then catalogue it. See Save-UagImage for
        what that does and does not do - in particular, it will not log in to Customer
        Connect, because nothing can.

    .PARAMETER Resume
        With -Uri, continue an interrupted download instead of starting again.

    .PARAMETER OnProgress
        With -Uri, called as the download proceeds. See Save-UagImage.

    .PARAMETER Name
        Catalog name. Defaults to the file name without its extension.

    .PARAMETER Release
        UAG release this image belongs to, for example '26.09.1'. Used to warn when an
        INI pairs an image with a mismatched vendor bundle.

    .PARAMETER VendorSha256
        The SHA-256 published by Omnissa for this file.

    .PARAMETER Platform
        Platforms this image is for. Defaults are derived from the format: QCOW2 for
        Proxmox, Nutanix and OpenShift; OVA for vSphere; VHDX for Hyper-V.

    .PARAMETER Force
        Replace an existing entry with the same name.

    .EXAMPLE
        Register-UagImage -Path C:\UAGs\uag-26.09.1-system.qcow2 -Release 26.09.1 -VendorSha256 ABC...

    .EXAMPLE
        # From an internal mirror, or a signed link copied from Customer Connect.
        Register-UagImage -Uri https://artifacts.corp.example/uag-26.09.1.qcow2 `
                          -Path C:\UAGs -Release 26.09.1 -VendorSha256 ABC...

    .EXAMPLE
        Get-UagImage | Format-Table Name, Release, Format, SizeGb, VendorVerified, Present
    #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true, Position = 0, ValueFromPipelineByPropertyName = $true)]
        [ValidateNotNullOrEmpty()]
        [string] $Path,

        [string] $Uri,
        [switch] $Resume,
        [scriptblock] $OnProgress,

        [string] $Name,
        [string] $Release,

        [ValidatePattern('^(?i)[0-9a-f]{64}$')]
        [string] $VendorSha256,

        [string[]] $Platform,
        [switch] $Force
    )

    process {
        # When the image is fetched here, Save-UagImage has already hashed exactly the
        # bytes it wrote and compared them with -VendorSha256. Re-reading several
        # gigabytes to get the same answer would be honest but pointless, so the digest
        # is carried over instead; $downloadedSha staying $null is what makes the local
        # path below hash the file itself.
        $downloadedSha = $null
        if ($Uri) {
            $downloadParameters = @{
                Uri          = $Uri
                Path         = $Path
                VendorSha256 = $VendorSha256
                Resume       = [bool]$Resume
                Force        = [bool]$Force
                Confirm      = $false
            }
            if ($OnProgress) { $downloadParameters['OnProgress'] = $OnProgress }
            $download = Save-UagImage @downloadParameters
            if (-not $download) { return }
            $Path = $download.Path
            $downloadedSha = $download.Sha256
        }

        $resolved = (Resolve-Path -LiteralPath $Path -ErrorAction Stop).Path
        $item = Get-Item -LiteralPath $resolved
        $format = $item.Extension.TrimStart('.').ToLowerInvariant()
        if ($format -notin @('qcow2', 'ova', 'vmdk', 'vhdx')) {
            throw "'$($item.Name)' has extension '.$format'. UAG images are distributed as .qcow2 (Proxmox, Nutanix, OpenShift), .ova (vSphere) or .vhdx (Hyper-V)."
        }

        if (-not $Name) { $Name = $item.BaseName }
        if (-not $Platform) {
            $Platform = switch ($format) {
                'qcow2' { @('Proxmox', 'Nutanix', 'OpenShift') }
                'ova' { @('VSphere') }
                'vhdx' { @('HyperV') }
                'vmdk' { @('Proxmox') }
            }
        }

        $sha = $downloadedSha
        if (-not $sha) {
            Write-Host "Hashing '$($item.Name)' ($([math]::Round($item.Length / 1GB, 2)) GB)..." -ForegroundColor DarkGray
            $sha = (Get-FileHash -LiteralPath $resolved -Algorithm SHA256).Hash.ToUpperInvariant()
        }

        $vendorVerified = $false
        if ($VendorSha256) {
            if ($sha -ne $VendorSha256.ToUpperInvariant()) {
                throw "SHA-256 mismatch for '$($item.Name)': you supplied $($VendorSha256.ToUpperInvariant()), the file is $sha. Do not register or deploy this file."
            }
            $vendorVerified = $true
        }
        else {
            Write-Warning "No -VendorSha256 was supplied. '$sha' is a locally calculated digest and is NOT vendor verified: it detects later changes to the file but does not prove the file is the one Omnissa published."
        }

        $entry = [ordered]@{
            name           = $Name
            path           = $resolved
            format         = $format
            release        = $Release
            sizeBytes      = $item.Length
            sha256         = $sha
            vendorVerified = $vendorVerified
            platform       = @($Platform)
            importedAt     = (Get-Date).ToString('o')
        }

        $catalogPath = Get-UagImageCatalogPath
        $catalog = @{}
        if (Test-Path -LiteralPath $catalogPath) {
            foreach ($property in (Get-Content -LiteralPath $catalogPath -Raw | ConvertFrom-Json).PSObject.Properties) {
                $catalog[$property.Name] = $property.Value
            }
        }
        if ($catalog.ContainsKey($Name) -and -not $Force) {
            throw "An image named '$Name' is already in the catalog (path '$($catalog[$Name].path)'). Use -Force to replace it, or choose another -Name."
        }

        if ($PSCmdlet.ShouldProcess($catalogPath, "Record image '$Name'")) {
            $catalog[$Name] = [pscustomobject]$entry
            ($catalog | ConvertTo-Json -Depth 6) | Set-Content -LiteralPath $catalogPath -Encoding utf8
            Write-UagLog -Activity 'image:register' -Message "Catalogued '$Name' -> '$resolved' (sha256 $sha, vendor verified: $vendorVerified)."
        }

        return (ConvertTo-UagImageRecord -Entry ([pscustomobject]$entry))
    }
}

function ConvertTo-UagImageRecord {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory = $true)] $Entry)

    $present = Test-Path -LiteralPath $Entry.path
    $changed = $false
    if ($present) {
        $changed = ((Get-Item -LiteralPath $Entry.path).Length -ne $Entry.sizeBytes)
    }

    return [pscustomobject]@{
        PSTypeName     = 'Uag.Image'
        Name           = $Entry.name
        Release        = $Entry.release
        Format         = $Entry.format
        Path           = $Entry.path
        SizeGb         = [math]::Round($Entry.sizeBytes / 1GB, 2)
        Sha256         = $Entry.sha256
        VendorVerified = $Entry.vendorVerified
        Platform       = $Entry.platform
        Present        = $present
        SizeChanged    = $changed
        ImportedAt     = $Entry.importedAt
    }
}

function Get-UagImage {
    <#
    .SYNOPSIS
        Lists catalogued UAG images and whether each file is still present and unchanged.

    .PARAMETER Name
        Return one entry.

    .PARAMETER Platform
        Only images usable on this platform.

    .PARAMETER Verify
        Re-read each file and compare its SHA-256 with the catalogued value. This reads
        every file in full, so it is slow but it is the only way to detect silent
        corruption.

    .EXAMPLE
        Get-UagImage -Platform Proxmox

    .EXAMPLE
        Get-UagImage -Verify | Where-Object { -not $_.Intact }
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Position = 0)] [string] $Name,
        [string] $Platform,
        [switch] $Verify
    )

    $catalogPath = Get-UagImageCatalogPath
    if (-not (Test-Path -LiteralPath $catalogPath)) {
        Write-Verbose "No image catalog yet at '$catalogPath'. Add one with Register-UagImage."
        return
    }

    $catalog = Get-Content -LiteralPath $catalogPath -Raw | ConvertFrom-Json

    foreach ($property in $catalog.PSObject.Properties) {
        $entry = $property.Value
        if ($Name -and $entry.name -ne $Name) { continue }
        if ($Platform -and $Platform -notin @($entry.platform)) { continue }

        $record = ConvertTo-UagImageRecord -Entry $entry
        if ($Verify -and $record.Present) {
            $actual = (Get-FileHash -LiteralPath $entry.path -Algorithm SHA256).Hash.ToUpperInvariant()
            $record | Add-Member -NotePropertyName 'Intact' -NotePropertyValue ($actual -eq $entry.sha256)
            $record | Add-Member -NotePropertyName 'CurrentSha256' -NotePropertyValue $actual
            if (-not $record.Intact) {
                Write-Warning "'$($entry.name)' no longer matches its catalogued SHA-256. Catalogued $($entry.sha256), file is now $actual. Do not deploy it until you know why."
            }
        }
        $record
    }
}

function Resolve-UagImagePath {
    <#
    .SYNOPSIS
        Resolves [Import] source, which may be a catalog name instead of a path.

    .DESCRIPTION
        An INI can say either

            source=C:\UAGs\uag-26.09.1-system.qcow2
            source=uag-26.09.1-system            (a Register-UagImage name)

        A catalogued name wins only when it is not also an existing path, so an INI that
        worked before keeps working.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true, Position = 0)]
        [string] $Source
    )

    $expanded = [System.Environment]::ExpandEnvironmentVariables($Source)
    if (Test-Path -LiteralPath $expanded) { return (Resolve-Path -LiteralPath $expanded).Path }

    $catalogued = Get-UagImage -Name $Source
    if ($catalogued) {
        if (-not $catalogued.Present) {
            throw "Image '$Source' is in the catalog but its file '$($catalogued.Path)' is missing. Re-register it with Register-UagImage -Force."
        }
        if ($catalogued.SizeChanged) {
            throw "Image '$Source' is in the catalog but its file size changed. Re-register it with Register-UagImage -Force after confirming why."
        }
        return $catalogued.Path
    }

    throw "[Import] source '$Source' is neither an existing file nor a catalogued image name. Register one with Register-UagImage, or give a full path. This project does not redistribute vendor images; download them from Omnissa Customer Connect."
}

function Import-UagImage {
    <#
    .SYNOPSIS
        Stages a UAG image onto a Proxmox node over SCP, without deploying anything.

    .DESCRIPTION
        Useful before deploying several appliances from one image: the upload happens
        once, and each later deployment finds the file already present with a matching
        SHA-256 and skips the transfer.

        Driven by the same [Import] section as a deployment, so there is exactly one
        place that decides where images live on a node.

    .PARAMETER Path
        INI file holding the [Proxmox] and [Import] sections.

    .PARAMETER Configuration
        A Uag.Configuration instead of -Path.

    .PARAMETER AcceptUntested
        Allow the untested .vmdk and .ova conversion paths.

    .EXAMPLE
        Import-UagImage -Path .\examples\proxmox-single.ini

    .EXAMPLE
        Import-UagImage -Path .\examples\proxmox-single.ini -WhatIf
    #>
    [CmdletBinding(DefaultParameterSetName = 'Path', SupportsShouldProcess = $true)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true, Position = 0, ParameterSetName = 'Path')]
        [string] $Path,

        [Parameter(Mandatory = $true, ParameterSetName = 'Configuration', ValueFromPipeline = $true)]
        [PSTypeName('Uag.Configuration')] $Configuration,

        [switch] $AcceptUntested
    )

    process {
        $config = if ($PSCmdlet.ParameterSetName -eq 'Path') { Import-UagIni -Path $Path } else { $Configuration }
        $provider = Resolve-UagProvider -Configuration $config -Provider 'Proxmox'
        $dryRun = [bool]$WhatIfPreference

        $target = New-UagProxmoxTargetFromConfiguration -Configuration $config -DryRun:$dryRun
        $context = New-UagDeploymentContext -Configuration $config -Provider $provider -Target $target `
            -DryRun:$dryRun -AcceptUntested:$AcceptUntested -UserData $null

        $connect = Connect-UagProxmoxNode -Context $context
        foreach ($key in $connect.Keys) { $context.Discovered[$key] = $connect[$key] }
        $context.Discovered['Discovery'] = Get-UagProxmoxDiscovery -Context $context
        $context.Discovered['Plan'] = Get-UagProxmoxPlan -Context $context

        if (-not $dryRun -and -not $PSCmdlet.ShouldProcess($target.Destination, 'Upload the UAG image')) {
            return
        }

        return Import-UagProxmoxImage -Context $context
    }
}

function Remove-UagImage {
    <#
    .SYNOPSIS
        Removes an entry from the local image catalog. The image file itself is never deleted.

    .DESCRIPTION
        Forgets what the catalog knew about an image: its name, path, digest and platform
        list. The file on disk is left exactly where it is, because the catalog only ever
        pointed at it.

    .PARAMETER Name
        The catalogued name, as shown by Get-UagImage.

    .EXAMPLE
        Remove-UagImage -Name uag-26.09.1-system

    .EXAMPLE
        Get-UagImage | Where-Object { -not $_.Present } | ForEach-Object { Remove-UagImage -Name $_.Name }
        Forgets every entry whose file has gone missing.
    #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory = $true, Position = 0)]
        [string] $Name
    )

    $catalogPath = Get-UagImageCatalogPath
    if (-not (Test-Path -LiteralPath $catalogPath)) { throw 'There is no image catalog yet.' }

    $catalog = @{}
    foreach ($property in (Get-Content -LiteralPath $catalogPath -Raw | ConvertFrom-Json).PSObject.Properties) {
        $catalog[$property.Name] = $property.Value
    }
    if (-not $catalog.ContainsKey($Name)) { throw "No catalogued image named '$Name'." }

    if ($PSCmdlet.ShouldProcess($catalogPath, "Remove the catalog entry '$Name' (the image file is kept)")) {
        $catalog.Remove($Name)
        ($catalog | ConvertTo-Json -Depth 6) | Set-Content -LiteralPath $catalogPath -Encoding utf8
        Write-UagLog -Activity 'image:remove' -Message "Removed catalog entry '$Name'. The file was not deleted."
    }
}
