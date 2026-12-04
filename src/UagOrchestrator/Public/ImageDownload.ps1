<#
    Fetching an image over HTTP.

    This is the only place in the module that reaches out to the network for a file, and
    it exists because of one asymmetry: Omnissa publishes no download API, so the image
    is behind an authenticated portal, but the *bytes* are not. Once you have a URL you
    can fetch - an internal mirror, an artifact server, or the time-limited signed link
    Customer Connect hands your browser - a plain GET is all that is needed.

    So the division is deliberate and is the whole design:

        authentication stays with you, in your browser or your artifact server
        this module only moves bytes and proves what arrived

    Nothing here ever holds an Omnissa credential, and no vendor image is redistributed.

    What makes a download worth having at all
    -----------------------------------------
    Verification. A download the tool cannot check is strictly worse than one you did by
    hand, because it looks like the tool vouched for it. So:

      - bytes land in a .uagpart file and are moved into place ONLY after the digest
        matches, which means a failed or abandoned download can never be mistaken for a
        complete image;
      - -VendorSha256 is compared against what actually arrived, and a mismatch deletes
        the partial file rather than leaving something that looks like a UAG image;
      - without -VendorSha256 the computed digest is reported as locally calculated,
        exactly as Register-UagImage does, because a digest of bytes you just fetched
        proves nothing about who published them.

    FIPS
    ----
    Hashing goes through Get-FileHash -Algorithm SHA256, which is the OS-backed
    implementation, as everywhere else in this module. SHA-256 is FIPS-approved and
    there is no MD5 or SHA-1 anywhere in this project; tests/Security.Tests.ps1 asserts
    that.

    TLS is left entirely to the operating system: no cipher suites are pinned and
    certificate validation is never relaxed, not even behind a switch. On a host with
    the FIPS policy enabled that means the connection uses whatever the OS permits,
    which is the only way this code can be correct on such a host without claiming to
    know better than it.

    See SECURITY.md for what is and is not claimed about FIPS.
#>

function Get-UagDownloadName {
    <#
    .SYNOPSIS
        Works out a file name for a download. Not exported.

    .DESCRIPTION
        Content-Disposition first, because a signed CDN link usually carries the real
        name while its path is a hash. The URL path is the fallback.

        Any directory component in whatever the server suggests is discarded: a response
        header is remote input, and a name like '../../evil' must not escape the
        directory the caller chose.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)] [uri] $Uri,
        [AllowNull()] $ContentDisposition
    )

    $candidate = $null
    if ($ContentDisposition -and $ContentDisposition.FileNameStar) { $candidate = $ContentDisposition.FileNameStar }
    elseif ($ContentDisposition -and $ContentDisposition.FileName) { $candidate = $ContentDisposition.FileName }

    if ($candidate) { $candidate = $candidate.Trim('"', ' ') }
    if (-not $candidate) { $candidate = [System.IO.Path]::GetFileName($Uri.LocalPath) }
    if (-not $candidate) { return $null }

    # Remote input: take the leaf only, and strip anything a file name may not hold.
    $candidate = [System.IO.Path]::GetFileName($candidate)
    foreach ($bad in [System.IO.Path]::GetInvalidFileNameChars()) {
        $candidate = $candidate.Replace([string]$bad, '')
    }
    if ([string]::IsNullOrWhiteSpace($candidate)) { return $null }
    return $candidate
}

function Save-UagImage {
    <#
    .SYNOPSIS
        Downloads a UAG image from a URL and verifies what arrived.

    .DESCRIPTION
        For the two cases that actually occur: an image mirrored on an internal artifact
        server, and the time-limited signed link Customer Connect gives your browser when
        you click Download. In both, you have already authenticated somewhere else; this
        only moves the bytes and proves the digest.

        Omnissa publishes no download API and this command does not pretend otherwise. It
        will not log in to anything, and it never holds an Omnissa credential. See
        docs/image-download.md.

        The download lands in a '.uagpart' file beside the destination and is moved into
        place only after verification, so an interrupted transfer is never mistaken for a
        finished image. An interrupted transfer can be continued with -Resume.

    .PARAMETER Uri
        http or https. Any other scheme is refused.

    .PARAMETER Path
        Destination file, or a directory, in which case the name comes from the
        Content-Disposition header or the URL.

    .PARAMETER VendorSha256
        The SHA-256 Omnissa published. The download is compared against it and deleted on
        a mismatch. Without it the digest is reported as locally calculated only.

    .PARAMETER Resume
        Continue a previous partial download instead of starting again. A server that
        ignores the range request makes this start over, and says so.

    .PARAMETER Force
        Overwrite an existing destination file.

    .PARAMETER ConnectTimeoutSeconds
        How long to wait for the response headers. The body transfer itself is not time
        limited, because a multi-gigabyte image over a slow link is not a fault.

    .PARAMETER OnProgress
        Called with a progress object as it goes: BytesRead, TotalBytes, Percent,
        BytesPerSecond. Anything the callback returns is discarded.

        Progress is also written to the Information stream, tagged
        'UagDownloadProgress', which is how a caller running this in a background
        runspace reads it without a callback at all. On the command line a progress bar
        is shown when no callback is given.

    .EXAMPLE
        Save-UagImage -Uri https://artifacts.corp.example/uag/uag-26.09.1.qcow2 `
                      -Path C:\images -VendorSha256 9f86d0...

    .EXAMPLE
        # A signed link copied from Customer Connect after clicking Download.
        Save-UagImage -Uri $signed -Path C:\images\uag-26.09.1.qcow2 -Resume

    .LINK
        Register-UagImage
    #>
    [CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true, Position = 0)] [string] $Uri,
        [Parameter(Mandatory = $true, Position = 1)] [string] $Path,
        [ValidatePattern('^(?i)[0-9a-f]{64}$')] [string] $VendorSha256,
        [switch] $Resume,
        [switch] $Force,
        [ValidateRange(5, 3600)] [int] $ConnectTimeoutSeconds = 100,
        [scriptblock] $OnProgress
    )

    # ---- the URL -----------------------------------------------------------
    $parsed = $null
    if (-not [uri]::TryCreate($Uri, [System.UriKind]::Absolute, [ref]$parsed)) {
        throw "'$Uri' is not an absolute URL."
    }
    # A Windows path parses as an absolute file: URI, so without this the person who
    # pasted C:\images\uag.qcow2 into a URL field is told that 'file' is not a scheme
    # they may use - true, and no help at all.
    if ($parsed.IsFile -or $parsed.IsUnc) {
        throw "'$Uri' is a local path, not a URL. To catalogue a file you already have: Register-UagImage -Path '$Uri'."
    }
    if ($parsed.Scheme -notin @('http', 'https')) {
        throw "'$($parsed.Scheme)' is not a scheme this command fetches. Give an http or https URL; to use a file you already have, pass it to Register-UagImage directly."
    }
    if ($parsed.Scheme -eq 'http') {
        Write-Warning "'$($parsed.Host)' is plain HTTP. The image is not confidential, but nothing proves it arrived unmodified either - supply -VendorSha256 so the digest is checked."
    }

    # ---- the destination ---------------------------------------------------
    $destination = $Path
    if (Test-Path -LiteralPath $Path -PathType Container) {
        $suggested = Get-UagDownloadName -Uri $parsed -ContentDisposition $null
        if (-not $suggested) { throw "'$Path' is a directory and no file name could be taken from the URL. Give a full file path." }
        $destination = Join-Path $Path $suggested
    }

    $directory = Split-Path -Parent $destination
    if ($directory -and -not (Test-Path -LiteralPath $directory)) {
        throw "The directory '$directory' does not exist."
    }
    if ((Test-Path -LiteralPath $destination) -and -not $Force) {
        throw "'$destination' already exists. Pass -Force to replace it, or Register-UagImage to catalogue the file you already have."
    }

    $partial = "$destination.uagpart"

    if (-not $PSCmdlet.ShouldProcess($destination, "Download $($parsed.AbsoluteUri)")) { return }

    # ---- the request -------------------------------------------------------
    $handler = [System.Net.Http.SocketsHttpHandler]::new()
    $handler.AllowAutoRedirect = $true
    $handler.MaxAutomaticRedirections = 10
    # Deliberately off: an image is already compressed, and transparent decompression
    # would make the byte counts disagree with Content-Length and break resume.
    $handler.AutomaticDecompression = [System.Net.DecompressionMethods]::None
    $handler.UseProxy = $true

    $client = [System.Net.Http.HttpClient]::new($handler)
    # Covers connect and headers only. With ResponseHeadersRead the body transfer is not
    # bounded by this, which is what a multi-gigabyte image needs.
    $client.Timeout = [timespan]::FromSeconds($ConnectTimeoutSeconds)
    $client.DefaultRequestHeaders.UserAgent.ParseAdd('UagOrchestrator')

    $existingBytes = 0L
    if ($Resume -and (Test-Path -LiteralPath $partial)) {
        $existingBytes = (Get-Item -LiteralPath $partial).Length
    }
    elseif (Test-Path -LiteralPath $partial) {
        Remove-Item -LiteralPath $partial -Force
    }

    $started = Get-Date
    $stream = $null
    $file = $null
    $response = $null

    try {
        $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get, $parsed)
        if ($existingBytes -gt 0) {
            $request.Headers.Range = [System.Net.Http.Headers.RangeHeaderValue]::new($existingBytes, $null)
            Write-Verbose "Resuming from $existingBytes byte(s)."
        }

        try {
            $response = $client.SendAsync($request, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
        }
        catch [System.Threading.Tasks.TaskCanceledException] {
            throw "'$($parsed.Host)' did not answer within $ConnectTimeoutSeconds seconds."
        }

        # A range the server cannot satisfy usually means the partial file is already the
        # whole thing; fall through to verification rather than failing.
        $alreadyComplete = ($existingBytes -gt 0 -and [int]$response.StatusCode -eq 416)

        if (-not $alreadyComplete -and -not $response.IsSuccessStatusCode) {
            $status = [int]$response.StatusCode
            $hint = switch ($status) {
                401 { " This URL needs authentication. This command does not log in to anything: open the download in your browser, then copy the signed link it follows and pass that instead." }
                403 { " The URL was refused, which for a Customer Connect link usually means the signed link has expired. Click Download in the portal again and copy the new link." }
                404 { " Nothing is published at that URL." }
                default { '' }
            }
            throw "GET $($parsed.AbsoluteUri) returned $status $($response.ReasonPhrase).$hint"
        }

        if ($existingBytes -gt 0 -and -not $alreadyComplete -and [int]$response.StatusCode -ne 206) {
            # The server ignored the range and is sending the whole file.
            Write-Warning "'$($parsed.Host)' does not support resuming; starting again from the beginning."
            $existingBytes = 0
            Remove-Item -LiteralPath $partial -Force -ErrorAction SilentlyContinue
        }

        if (-not $alreadyComplete) {
            $contentLength = $response.Content.Headers.ContentLength
            $total = if ($null -ne $contentLength) { [int64]$contentLength + $existingBytes } else { $null }

            # Only now that a response is in hand can the name the server suggests be
            # used, which is why a directory destination is resolved twice.
            if ((Test-Path -LiteralPath $Path -PathType Container)) {
                $better = Get-UagDownloadName -Uri $parsed -ContentDisposition $response.Content.Headers.ContentDisposition
                if ($better) {
                    $candidate = Join-Path $Path $better
                    if ($candidate -ne $destination) {
                        $destination = $candidate
                        $partial = "$destination.uagpart"
                        if ((Test-Path -LiteralPath $destination) -and -not $Force) {
                            throw "'$destination' already exists. Pass -Force to replace it."
                        }
                    }
                }
            }

            $stream = $response.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
            $file = [System.IO.FileStream]::new(
                $partial,
                $(if ($existingBytes -gt 0) { [System.IO.FileMode]::Append } else { [System.IO.FileMode]::Create }),
                [System.IO.FileAccess]::Write, [System.IO.FileShare]::None, 1048576)

            $buffer = [byte[]]::new(1048576)
            $read = $existingBytes
            $lastReport = [datetime]::MinValue
            $reportEvery = [timespan]::FromMilliseconds(400)

            while ($true) {
                $count = $stream.Read($buffer, 0, $buffer.Length)
                if ($count -le 0) { break }
                $file.Write($buffer, 0, $count)
                $read += $count

                $now = Get-Date
                if (($now - $lastReport) -ge $reportEvery) {
                    $lastReport = $now
                    $elapsed = ($now - $started).TotalSeconds
                    $rate = if ($elapsed -gt 0) { ($read - $existingBytes) / $elapsed } else { 0 }
                    $percent = if ($total) { [math]::Round(100 * $read / $total, 1) } else { $null }

                    $progress = [pscustomobject]@{
                        PSTypeName     = 'Uag.DownloadProgress'
                        BytesRead      = $read
                        TotalBytes     = $total
                        Percent        = $percent
                        BytesPerSecond = [int64]$rate
                    }

                    # The Information stream, not the output stream. A caller that runs
                    # this in a background runspace reads Streams.Information and gets
                    # progress without it ever touching the pipeline - which is the whole
                    # point, because a callback that writes to the pipeline is written
                    # into whatever assigned this function's result. Register-UagImage
                    # does exactly that, and did exactly that.
                    Write-Information -MessageData $progress -Tags 'UagDownloadProgress'

                    if ($OnProgress) {
                        # Suppressed: a callback is for side effects, and anything it
                        # happens to return must not become part of this command's
                        # output. That is the same bug, one level out.
                        $null = & $OnProgress $progress
                    }
                    else {
                        $status = if ($total) {
                            "{0:n2} of {1:n2} GB at {2:n1} MB/s" -f ($read / 1GB), ($total / 1GB), ($rate / 1MB)
                        }
                        else {
                            "{0:n2} GB at {1:n1} MB/s" -f ($read / 1GB), ($rate / 1MB)
                        }
                        Write-Progress -Activity "Downloading $([System.IO.Path]::GetFileName($destination))" `
                            -Status $status -PercentComplete $(if ($percent) { [math]::Min($percent, 100) } else { -1 })
                    }
                }
            }

            $file.Flush()
            $file.Dispose()
            $file = $null
            Write-Progress -Activity 'Downloading' -Completed
        }
    }
    finally {
        if ($file) { $file.Dispose() }
        if ($stream) { $stream.Dispose() }
        if ($response) { $response.Dispose() }
        $client.Dispose()
        $handler.Dispose()
    }

    if (-not (Test-Path -LiteralPath $partial)) {
        throw "Nothing was written for '$($parsed.AbsoluteUri)'."
    }

    # ---- verification, before the file is given its real name --------------
    $item = Get-Item -LiteralPath $partial
    Write-Verbose "Hashing $([math]::Round($item.Length / 1GB, 2)) GB..."
    $sha = (Get-FileHash -LiteralPath $partial -Algorithm SHA256).Hash.ToUpperInvariant()

    $vendorVerified = $false
    if ($VendorSha256) {
        if ($sha -ne $VendorSha256.ToUpperInvariant()) {
            # Deleted, not kept. A file whose digest does not match what the vendor
            # published has no legitimate use, and leaving it on disk under a name
            # ending in .uagpart invites somebody to rename it.
            Remove-Item -LiteralPath $partial -Force -ErrorAction SilentlyContinue
            throw "SHA-256 mismatch: you supplied $($VendorSha256.ToUpperInvariant()), what arrived is $sha. The partial download has been deleted. Check the digest Omnissa published, and that the URL points at the file you think it does."
        }
        $vendorVerified = $true
    }
    else {
        Write-Warning "No -VendorSha256 was supplied, so '$sha' is a locally calculated digest: it proves the file did not change in transit between the first and last byte this command saw, not that it is the file Omnissa published."
    }

    if (Test-Path -LiteralPath $destination) { Remove-Item -LiteralPath $destination -Force }
    Move-Item -LiteralPath $partial -Destination $destination -Force

    $elapsed = (Get-Date) - $started
    Write-UagLog -Activity 'image:download' `
        -Message "Fetched '$($parsed.AbsoluteUri)' to '$destination' ($($item.Length) bytes, sha256 $sha, vendor verified: $vendorVerified, $([math]::Round($elapsed.TotalSeconds, 1))s)."

    return [pscustomobject]@{
        PSTypeName     = 'Uag.DownloadResult'
        Path           = $destination
        Uri            = $parsed.AbsoluteUri
        SizeBytes      = $item.Length
        Sha256         = $sha
        VendorVerified = $vendorVerified
        ResumedFrom    = $existingBytes
        Duration       = $elapsed
    }
}

function Get-UagImageSource {
    <#
    .SYNOPSIS
        Where to get a UAG image, and which file to take for which platform.

    .DESCRIPTION
        Omnissa publishes no download API, so obtaining the image is a manual step behind
        Customer Connect and your own entitlement. This command downloads nothing. It
        gives you the page to open and the file to look for, because 'for Proxmox take
        the QCOW2 published for Nutanix and OpenShift, it is the same disk' is the kind
        of thing that is obvious only after somebody tells you.

        The release page URL is built from a pattern:

            https://customerconnect.omnissa.com/downloads/info/slug/
                security_and_compliance/omnissa_unified_access_gateway/<major>_<minor>

        That pattern is inferred from confirmed pages for 26.09 and 26.06, not from
        anything Omnissa documents, so the result says whether the release is one of the
        confirmed ones or whether the URL was derived. Omnissa can restructure the portal
        whenever it likes; a derived link that 404s should be reported, not worked
        around by guessing harder.

        With no release, the portal root - which cannot go stale.

    .PARAMETER Release
        UAG release, for example '26.09.1' or '26.09'. Only the major and minor parts
        select the page; a patch release lives on its series' page.

    .EXAMPLE
        Get-UagImageSource -Release 26.09.1

    .EXAMPLE
        Start-Process (Get-UagImageSource -Release 26.09).Url

    .LINK
        Save-UagImage
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Position = 0)] [string] $Release)

    $base = 'https://customerconnect.omnissa.com'
    $slugRoot = "$base/downloads/info/slug/security_and_compliance/omnissa_unified_access_gateway"

    # Series whose page has actually been opened and seen to exist.
    $confirmed = @('26.09', '26.06')

    $series = $null
    if ($Release -and $Release -match '^\s*(\d+)\.(\d+)') {
        $series = "$($Matches[1]).$($Matches[2])"
    }

    if (-not $series) {
        return [pscustomobject]@{
            PSTypeName     = 'Uag.ImageSource'
            Release        = $Release
            Series         = $null
            Url            = $base
            Confirmed      = $false
            Note           = 'No release given, so this is the portal root. Search it for Unified Access Gateway.'
            FileByPlatform = Get-UagImageFileHint
            Entitlement    = 'Customer Connect needs an Omnissa account entitled to Unified Access Gateway. This project never logs in for you and redistributes nothing.'
        }
    }

    $isConfirmed = $series -in $confirmed
    return [pscustomobject]@{
        PSTypeName     = 'Uag.ImageSource'
        Release        = $Release
        Series         = $series
        Url            = "$slugRoot/$($series.Replace('.', '_'))"
        Confirmed      = $isConfirmed
        Note           = if ($isConfirmed) {
            "Download page for the UAG $series series."
        }
        else {
            "This URL follows the pattern of the confirmed $($confirmed -join ' and ') pages, but the $series page has not been checked. If it does not exist, search the portal from $base."
        }
        FileByPlatform = Get-UagImageFileHint
        Entitlement    = 'Customer Connect needs an Omnissa account entitled to Unified Access Gateway. This project never logs in for you and redistributes nothing.'
    }
}

function Get-UagImageFileHint {
    <#
    .SYNOPSIS
        Which published file to take for which platform. Not exported.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param()

    return [ordered]@{
        Proxmox   = 'The .qcow2 published for Nutanix and OpenShift: it is the same disk.'
        Nutanix   = 'The .qcow2.'
        OpenShift = 'The .qcow2.'
        VSphere   = 'The .ova.'
        HyperV    = 'The .vhdx, inside the Hyper-V zip.'
    }
}
