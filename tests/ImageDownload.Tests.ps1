#Requires -Version 7.2
#Requires -PSEdition Core
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

<#
    Downloading an image, against a real HTTP server on localhost.

    A real server rather than a mocked Invoke-WebRequest, because every interesting
    behaviour here is a protocol behaviour: whether a range request is honoured, what a
    401 looks like, what happens when the server ignores Range and sends the whole file
    anyway. Mocking those would mean asserting that my own mock does what I assumed the
    protocol does, which proves nothing.

    Nothing reaches the internet. The listener binds to 127.0.0.1 on a free port, serves
    a few hundred kilobytes of deterministic bytes, and is stopped in AfterAll.

    The test that matters most is the digest mismatch: the partial file must be gone and
    the destination must not exist. A download the tool cannot verify is worse than one
    done by hand, because it looks as though the tool vouched for it.
#>

BeforeAll {
    $script:ModulePath = Join-Path (Split-Path -Parent $PSScriptRoot) 'src/UagOrchestrator/UagOrchestrator.psd1'
    Import-Module $script:ModulePath -Force

    $script:TempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("uag-dl-tests-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $script:TempRoot -Force

    $script:SavedHome = $env:UAG_ORCHESTRATOR_HOME
    $env:UAG_ORCHESTRATOR_HOME = Join-Path $script:TempRoot 'home'
    $null = New-Item -ItemType Directory -Path $env:UAG_ORCHESTRATOR_HOME -Force

    # ---- the payload -------------------------------------------------------
    # Deterministic, so the expected digest is computed once here and every assertion
    # compares against the same value.
    $script:Payload = [byte[]]::new(512 * 1024)
    for ($i = 0; $i -lt $script:Payload.Length; $i++) { $script:Payload[$i] = ($i * 7 + 13) % 256 }

    $script:PayloadSha = [System.BitConverter]::ToString(
        [System.Security.Cryptography.SHA256]::HashData($script:Payload)).Replace('-', '').ToUpperInvariant()

    # ---- a listener on a free port ----------------------------------------
    $probe = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $probe.Start()
    $script:Port = $probe.LocalEndpoint.Port
    $probe.Stop()

    $script:Prefix = "http://127.0.0.1:$($script:Port)/"
    $script:Listener = [System.Net.HttpListener]::new()
    $script:Listener.Prefixes.Add($script:Prefix)
    $script:Listener.Start()

    # Served on a background runspace so the tests can make ordinary blocking calls.
    $script:ServerRunspace = [runspacefactory]::CreateRunspace()
    $script:ServerRunspace.Open()
    $script:ServerRunspace.SessionStateProxy.SetVariable('Listener', $script:Listener)
    $script:ServerRunspace.SessionStateProxy.SetVariable('Payload', $script:Payload)

    $script:ServerShell = [powershell]::Create()
    $script:ServerShell.Runspace = $script:ServerRunspace
    $null = $script:ServerShell.AddScript({
            # Routes, each one a behaviour a real server might have:
            #   /image.qcow2        200, Content-Length, honours Range with 206
            #   /norange.qcow2      200 always, ignores Range entirely
            #   /nolength.qcow2     200, chunked, no Content-Length
            #   /secret.qcow2       401
            #   /expired.qcow2      403
            #   /named              200 with Content-Disposition
            #   /redirect           302 to /image.qcow2
            while ($Listener.IsListening) {
                try { $context = $Listener.GetContext() } catch { break }

                try {
                    $path = $context.Request.Url.AbsolutePath
                    $response = $context.Response

                    switch -Regex ($path) {
                        '^/secret' {
                            $response.StatusCode = 401
                            $response.Close()
                            continue
                        }
                        '^/expired' {
                            $response.StatusCode = 403
                            $response.Close()
                            continue
                        }
                        '^/redirect' {
                            $response.StatusCode = 302
                            $response.RedirectLocation = '/image.qcow2'
                            $response.Close()
                            continue
                        }
                        '^/trickle' {
                            # Sent in slices with a pause, so the progress reporter
                            # fires more than once however fast loopback is.
                            $response.StatusCode = 200
                            $response.ContentLength64 = $Payload.Length
                            $slice = 64 * 1024
                            for ($o = 0; $o -lt $Payload.Length; $o += $slice) {
                                $n = [Math]::Min($slice, $Payload.Length - $o)
                                $response.OutputStream.Write($Payload, $o, $n)
                                $response.OutputStream.Flush()
                                Start-Sleep -Milliseconds 90
                            }
                            $response.Close()
                            continue
                        }
                        '^/nolength' {
                            $response.StatusCode = 200
                            $response.SendChunked = $true
                            $response.OutputStream.Write($Payload, 0, $Payload.Length)
                            $response.Close()
                            continue
                        }
                        '^/norange' {
                            # Deliberately ignores Range and answers 200 with everything.
                            $response.StatusCode = 200
                            $response.ContentLength64 = $Payload.Length
                            $response.OutputStream.Write($Payload, 0, $Payload.Length)
                            $response.Close()
                            continue
                        }
                        default {
                            $offset = 0
                            $range = $context.Request.Headers['Range']
                            if ($range -and $range -match 'bytes=(\d+)-') {
                                $offset = [int]$Matches[1]
                                if ($offset -ge $Payload.Length) {
                                    $response.StatusCode = 416
                                    $response.Close()
                                    continue
                                }
                                $response.StatusCode = 206
                                $response.Headers['Content-Range'] = "bytes $offset-$($Payload.Length - 1)/$($Payload.Length)"
                            }
                            else {
                                $response.StatusCode = 200
                            }

                            if ($path -like '/named*') {
                                $response.Headers['Content-Disposition'] = 'attachment; filename="uag-from-header.qcow2"'
                            }

                            $count = $Payload.Length - $offset
                            $response.ContentLength64 = $count
                            $response.OutputStream.Write($Payload, $offset, $count)
                            $response.Close()
                        }
                    }
                }
                catch {
                    try { $context.Response.Abort() } catch { $null = $_ }
                }
            }
        })
    $script:ServerHandle = $script:ServerShell.BeginInvoke()

    function New-TestDestination {
        param([string] $Name)
        return Join-Path $script:TempRoot $Name
    }
}

AfterAll {
    if ($script:Listener) { try { $script:Listener.Stop(); $script:Listener.Close() } catch { $null = $_ } }
    if ($script:ServerShell) { try { $script:ServerShell.Dispose() } catch { $null = $_ } }
    if ($script:ServerRunspace) { try { $script:ServerRunspace.Dispose() } catch { $null = $_ } }

    $env:UAG_ORCHESTRATOR_HOME = $script:SavedHome
    if ($script:TempRoot -and (Test-Path -LiteralPath $script:TempRoot)) {
        Remove-Item -LiteralPath $script:TempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Describe 'Save-UagImage' {

    Context 'the URL' {

        It 'refuses <_>' -ForEach @('ftp://host/x.qcow2', 'scp://host/x', 'ssh://host/x') {
            { Save-UagImage -Uri $_ -Path (New-TestDestination 'never.qcow2') -Confirm:$false } |
                Should -Throw '*not a scheme*'
        }

        It 'tells someone who pasted a local path what to do instead' {
            # A Windows path parses as an absolute file: URI, so the obvious mistake
            # needs its own message rather than a lecture about URL schemes.
            { Save-UagImage -Uri 'C:\images\uag.qcow2' -Path (New-TestDestination 'never.qcow2') -Confirm:$false } |
                Should -Throw '*Register-UagImage -Path*'
        }

        It 'says the same for a UNC path and a file URL' {
            foreach ($local in @('\\server\share\uag.qcow2', 'file:///C:/x.qcow2')) {
                { Save-UagImage -Uri $local -Path (New-TestDestination 'never.qcow2') -Confirm:$false } |
                    Should -Throw '*local path*'
            }
        }

        It 'refuses a relative string that is no URL at all' {
            { Save-UagImage -Uri 'images/uag.qcow2' -Path (New-TestDestination 'never.qcow2') -Confirm:$false } |
                Should -Throw '*not an absolute URL*'
        }

        It 'warns about plain HTTP without a vendor digest' {
            $warnings = @()
            $destination = New-TestDestination 'http-warn.qcow2'
            $null = Save-UagImage -Uri "$($script:Prefix)image.qcow2" -Path $destination -Confirm:$false `
                -WarningVariable warnings -WarningAction SilentlyContinue
            ($warnings -join ' ') | Should -Match 'plain HTTP'
        }
    }

    Context 'a straightforward download' {

        It 'fetches the file and reports what arrived' {
            $destination = New-TestDestination 'plain.qcow2'
            $result = Save-UagImage -Uri "$($script:Prefix)image.qcow2" -Path $destination `
                -VendorSha256 $script:PayloadSha -Confirm:$false

            $result.Path | Should -Be $destination
            $result.SizeBytes | Should -Be $script:Payload.Length
            $result.Sha256 | Should -Be $script:PayloadSha
            $result.VendorVerified | Should -BeTrue
            (Get-Item -LiteralPath $destination).Length | Should -Be $script:Payload.Length
        }

        It 'writes exactly the bytes the server sent' {
            $destination = New-TestDestination 'bytes.qcow2'
            $null = Save-UagImage -Uri "$($script:Prefix)image.qcow2" -Path $destination -Confirm:$false `
                -WarningAction SilentlyContinue
            $written = [System.IO.File]::ReadAllBytes($destination)
            [System.Linq.Enumerable]::SequenceEqual([byte[]]$written, [byte[]]$script:Payload) | Should -BeTrue
        }

        It 'leaves no .uagpart file behind' {
            $destination = New-TestDestination 'clean.qcow2'
            $null = Save-UagImage -Uri "$($script:Prefix)image.qcow2" -Path $destination `
                -VendorSha256 $script:PayloadSha -Confirm:$false
            Test-Path -LiteralPath "$destination.uagpart" | Should -BeFalse
        }

        It 'follows a redirect' {
            $destination = New-TestDestination 'redirected.qcow2'
            $result = Save-UagImage -Uri "$($script:Prefix)redirect" -Path $destination `
                -VendorSha256 $script:PayloadSha -Confirm:$false
            $result.Sha256 | Should -Be $script:PayloadSha
        }

        It 'copes with no Content-Length' {
            $destination = New-TestDestination 'chunked.qcow2'
            $result = Save-UagImage -Uri "$($script:Prefix)nolength.qcow2" -Path $destination `
                -VendorSha256 $script:PayloadSha -Confirm:$false
            $result.SizeBytes | Should -Be $script:Payload.Length
        }

        It 'reports a locally calculated digest when none was supplied' {
            $warnings = @()
            $destination = New-TestDestination 'nodigest.qcow2'
            $result = Save-UagImage -Uri "$($script:Prefix)image.qcow2" -Path $destination -Confirm:$false `
                -WarningVariable warnings -WarningAction SilentlyContinue

            $result.VendorVerified | Should -BeFalse
            ($warnings -join ' ') | Should -Match 'not that it is the file Omnissa published'
        }
    }

    Context 'the destination' {

        It 'takes the name from the URL when given a directory' {
            $directory = New-TestDestination 'dir-url'
            $null = New-Item -ItemType Directory -Path $directory -Force
            $result = Save-UagImage -Uri "$($script:Prefix)image.qcow2" -Path $directory `
                -VendorSha256 $script:PayloadSha -Confirm:$false
            [System.IO.Path]::GetFileName($result.Path) | Should -Be 'image.qcow2'
        }

        It 'prefers the name the server suggests' {
            $directory = New-TestDestination 'dir-header'
            $null = New-Item -ItemType Directory -Path $directory -Force
            $result = Save-UagImage -Uri "$($script:Prefix)named" -Path $directory `
                -VendorSha256 $script:PayloadSha -Confirm:$false
            [System.IO.Path]::GetFileName($result.Path) | Should -Be 'uag-from-header.qcow2'
        }

        It 'refuses to overwrite without -Force' {
            $destination = New-TestDestination 'existing.qcow2'
            Set-Content -LiteralPath $destination -Value 'already here'
            { Save-UagImage -Uri "$($script:Prefix)image.qcow2" -Path $destination -Confirm:$false } |
                Should -Throw '*already exists*'
            Get-Content -LiteralPath $destination -Raw | Should -Match 'already here'
        }

        It 'overwrites with -Force' {
            $destination = New-TestDestination 'overwrite.qcow2'
            Set-Content -LiteralPath $destination -Value 'old'
            $result = Save-UagImage -Uri "$($script:Prefix)image.qcow2" -Path $destination -Force `
                -VendorSha256 $script:PayloadSha -Confirm:$false
            $result.SizeBytes | Should -Be $script:Payload.Length
        }

        It 'refuses a directory that does not exist' {
            { Save-UagImage -Uri "$($script:Prefix)image.qcow2" `
                    -Path (Join-Path $script:TempRoot 'no-such-dir\x.qcow2') -Confirm:$false } |
                Should -Throw '*does not exist*'
        }

        It 'never lets the server choose a path outside the directory' {
            # The suggested name is remote input. Only its leaf is used.
            InModuleScope UagOrchestrator {
                $disposition = [System.Net.Http.Headers.ContentDispositionHeaderValue]::new('attachment')
                $disposition.FileName = '"../../escaped.qcow2"'
                $name = Get-UagDownloadName -Uri ([uri]'http://example.invalid/x.qcow2') -ContentDisposition $disposition
                $name | Should -Be 'escaped.qcow2'
                $name | Should -Not -Match '\.\.'
            }
        }
    }

    Context 'verification' {

        It 'deletes the download when the digest does not match' {
            # The test this file exists for. A verified download is the only kind worth
            # having; an unverified one that survives looks like the tool vouched for it.
            $destination = New-TestDestination 'mismatch.qcow2'
            $wrong = 'A' * 64

            { Save-UagImage -Uri "$($script:Prefix)image.qcow2" -Path $destination `
                    -VendorSha256 $wrong -Confirm:$false } | Should -Throw '*SHA-256 mismatch*'

            Test-Path -LiteralPath $destination | Should -BeFalse -Because 'a file that failed verification must not be left under its real name'
            Test-Path -LiteralPath "$destination.uagpart" | Should -BeFalse -Because 'nor under a name somebody could simply rename'
        }

        It 'names both digests so the mismatch can be diagnosed' {
            $destination = New-TestDestination 'mismatch2.qcow2'
            $wrong = 'B' * 64
            $message = $null
            try {
                Save-UagImage -Uri "$($script:Prefix)image.qcow2" -Path $destination -VendorSha256 $wrong -Confirm:$false
            }
            catch { $message = $_.Exception.Message }

            $message | Should -Match $wrong
            $message | Should -Match $script:PayloadSha
        }

        It 'hashes with SHA-256, which is FIPS approved' {
            $destination = New-TestDestination 'fips.qcow2'
            $result = Save-UagImage -Uri "$($script:Prefix)image.qcow2" -Path $destination -Confirm:$false `
                -WarningAction SilentlyContinue
            # Same value Get-FileHash gives, which is the OS-backed implementation.
            $result.Sha256 | Should -Be (Get-FileHash -LiteralPath $destination -Algorithm SHA256).Hash.ToUpperInvariant()
        }
    }

    Context 'resuming' {

        It 'continues from a partial file' {
            $destination = New-TestDestination 'resume.qcow2'
            $partial = "$destination.uagpart"

            # Half the file, as an interrupted download would have left it.
            $half = 200 * 1024
            [System.IO.File]::WriteAllBytes($partial, $script:Payload[0..($half - 1)])

            $result = Save-UagImage -Uri "$($script:Prefix)image.qcow2" -Path $destination `
                -Resume -VendorSha256 $script:PayloadSha -Confirm:$false

            $result.ResumedFrom | Should -Be $half
            $result.Sha256 | Should -Be $script:PayloadSha
            (Get-Item -LiteralPath $destination).Length | Should -Be $script:Payload.Length
        }

        It 'treats a complete partial file as complete' {
            $destination = New-TestDestination 'resume-complete.qcow2'
            [System.IO.File]::WriteAllBytes("$destination.uagpart", $script:Payload)

            $result = Save-UagImage -Uri "$($script:Prefix)image.qcow2" -Path $destination `
                -Resume -VendorSha256 $script:PayloadSha -Confirm:$false
            $result.Sha256 | Should -Be $script:PayloadSha
        }

        It 'starts again, and says so, when the server ignores Range' {
            $destination = New-TestDestination 'resume-norange.qcow2'
            [System.IO.File]::WriteAllBytes("$destination.uagpart", $script:Payload[0..9999])

            $warnings = @()
            $result = Save-UagImage -Uri "$($script:Prefix)norange.qcow2" -Path $destination `
                -Resume -VendorSha256 $script:PayloadSha -Confirm:$false `
                -WarningVariable warnings -WarningAction SilentlyContinue

            ($warnings -join ' ') | Should -Match 'does not support resuming'
            $result.Sha256 | Should -Be $script:PayloadSha -Because 'starting again must produce the whole file, not a file with ten thousand bytes of rubbish at the front'
        }

        It 'discards a stale partial file when not resuming' {
            $destination = New-TestDestination 'stale.qcow2'
            [System.IO.File]::WriteAllBytes("$destination.uagpart", [byte[]]@(1, 2, 3, 4, 5))

            $result = Save-UagImage -Uri "$($script:Prefix)image.qcow2" -Path $destination `
                -VendorSha256 $script:PayloadSha -Confirm:$false
            $result.Sha256 | Should -Be $script:PayloadSha
        }
    }

    Context 'what the server says went wrong' {

        It 'explains a 401 without pretending it can log in' {
            { Save-UagImage -Uri "$($script:Prefix)secret.qcow2" `
                    -Path (New-TestDestination 'secret.qcow2') -Confirm:$false } |
                Should -Throw '*does not log in to anything*'
        }

        It 'suggests the signed link expired on a 403' {
            { Save-UagImage -Uri "$($script:Prefix)expired.qcow2" `
                    -Path (New-TestDestination 'expired.qcow2') -Confirm:$false } |
                Should -Throw '*expired*'
        }

        It 'reports the status code it got' {
            { Save-UagImage -Uri "$($script:Prefix)secret.qcow2" `
                    -Path (New-TestDestination 'secret2.qcow2') -Confirm:$false } |
                Should -Throw '*401*'
        }

        It 'writes no destination file when the request failed' {
            $destination = New-TestDestination 'failed.qcow2'
            try { Save-UagImage -Uri "$($script:Prefix)secret.qcow2" -Path $destination -Confirm:$false }
            catch { $null = $_ }
            Test-Path -LiteralPath $destination | Should -BeFalse
        }
    }

    Context 'progress' {

        It 'calls back as it goes' {
            $destination = New-TestDestination 'progress.qcow2'
            $seen = [System.Collections.Generic.List[object]]::new()

            $null = Save-UagImage -Uri "$($script:Prefix)image.qcow2" -Path $destination -Confirm:$false `
                -VendorSha256 $script:PayloadSha -OnProgress { $seen.Add($args[0]) }

            # Half a megabyte over loopback may finish inside one reporting interval, so
            # this asserts the shape of what is reported, not that it reported at all.
            foreach ($item in $seen) {
                $item.BytesRead | Should -BeGreaterThan 0
                $item.BytesRead | Should -BeLessOrEqual $script:Payload.Length
            }
        }
    }

    Context 'progress does not become part of the result' {
        # The bug this context exists for reached a user: Register-UagImage assigned
        # Save-UagImage's output, a progress callback that wrote to the pipeline put its
        # objects in that same output, and $download.Path then failed with
        # 'Cannot find property Path in this object' - after the whole file had been
        # downloaded. Progress goes on the Information stream now.

        It 'reports progress more than once on a slow transfer' {
            $destination = New-TestDestination 'trickle.qcow2'
            $seen = [System.Collections.Generic.List[object]]::new()

            $result = Save-UagImage -Uri "$($script:Prefix)trickle.qcow2" -Path $destination `
                -VendorSha256 $script:PayloadSha -Confirm:$false -OnProgress { $seen.Add($args[0]) }

            $seen.Count | Should -BeGreaterThan 1
            $result.Sha256 | Should -Be $script:PayloadSha
        }

        It 'returns exactly one object even when the callback writes to the pipeline' {
            $destination = New-TestDestination 'trickle-pipeline.qcow2'

            # The exact shape that broke it.
            $result = Save-UagImage -Uri "$($script:Prefix)trickle.qcow2" -Path $destination `
                -VendorSha256 $script:PayloadSha -Confirm:$false -OnProgress { Write-Output $args[0] }

            @($result).Count | Should -Be 1 -Because 'a callback is for side effects; what it returns is not this command''s output'
            $result.Path | Should -Be $destination
        }

        It 'writes progress to the Information stream, where it cannot be assigned by accident' {
            $destination = New-TestDestination 'trickle-info.qcow2'
            $records = @()

            $result = Save-UagImage -Uri "$($script:Prefix)trickle.qcow2" -Path $destination `
                -VendorSha256 $script:PayloadSha -Confirm:$false -InformationVariable records

            @($result).Count | Should -Be 1
            $progress = @($records | Where-Object { $_.Tags -contains 'UagDownloadProgress' })
            $progress.Count | Should -BeGreaterThan 0
            $progress[0].MessageData.BytesRead | Should -BeGreaterThan 0
        }
    }

    Context 'through Register-UagImage' {

        It 'downloads, verifies and catalogues in one step' {
            $directory = New-TestDestination 'register'
            $null = New-Item -ItemType Directory -Path $directory -Force

            $entry = Register-UagImage -Uri "$($script:Prefix)image.qcow2" -Path $directory `
                -Name 'downloaded-image' -Release '26.09.1' -VendorSha256 $script:PayloadSha `
                -Confirm:$false

            $entry.Name | Should -Be 'downloaded-image'
            $entry.VendorVerified | Should -BeTrue
            $entry.Sha256 | Should -Be $script:PayloadSha
            (Get-UagImage -Name 'downloaded-image').Present | Should -BeTrue
        }

        It 'catalogues a progress-reporting download without choking on its own progress' {
            # The user-visible failure: the file downloaded, then
            # 'Cannot find property Path in this object'.
            $directory = New-TestDestination 'register-progress'
            $null = New-Item -ItemType Directory -Path $directory -Force

            $entry = Register-UagImage -Uri "$($script:Prefix)trickle.qcow2" -Path $directory `
                -Name 'progress-image' -VendorSha256 $script:PayloadSha `
                -OnProgress { Write-Output $args[0] } -Confirm:$false

            @($entry).Count | Should -Be 1
            $entry.Name | Should -Be 'progress-image'
            $entry.VendorVerified | Should -BeTrue
        }

        It 'catalogues nothing when the download fails verification' {
            $directory = New-TestDestination 'register-bad'
            $null = New-Item -ItemType Directory -Path $directory -Force

            { Register-UagImage -Uri "$($script:Prefix)image.qcow2" -Path $directory `
                    -Name 'never-catalogued' -VendorSha256 ('C' * 64) -Confirm:$false } |
                Should -Throw '*SHA-256 mismatch*'

            Get-UagImage -Name 'never-catalogued' -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
        }
    }
}

Describe 'Get-UagImageSource' {

    It 'gives the confirmed page for <_>' -ForEach @('26.09', '26.06') {
        $source = Get-UagImageSource -Release $_
        $source.Confirmed | Should -BeTrue
        $source.Url | Should -Be "https://customerconnect.omnissa.com/downloads/info/slug/security_and_compliance/omnissa_unified_access_gateway/$($_.Replace('.', '_'))"
    }

    It 'maps a patch release onto its series page' {
        (Get-UagImageSource -Release '26.09.1').Url | Should -Match '26_09$'
    }

    It 'marks a derived link as unconfirmed rather than implying it was checked' {
        $source = Get-UagImageSource -Release '25.03'
        $source.Confirmed | Should -BeFalse
        $source.Note | Should -Match 'has not been checked'
    }

    It 'falls back to the portal root, which cannot go stale' {
        $source = Get-UagImageSource
        $source.Url | Should -Be 'https://customerconnect.omnissa.com'
        $source.Confirmed | Should -BeFalse
    }

    It 'says to take the QCOW2 for Proxmox' {
        (Get-UagImageSource -Release '26.09').FileByPlatform.Proxmox | Should -Match 'qcow2'
    }

    It 'states that an entitlement is needed and that nothing is redistributed' {
        $source = Get-UagImageSource -Release '26.09'
        $source.Entitlement | Should -Match 'entitle'
        $source.Entitlement | Should -Match 'redistributes nothing'
    }

    It 'downloads nothing' {
        # It is a signpost. If it ever grows a download, that is a different command.
        $source = Get-UagImageSource -Release '26.09'
        $source.PSObject.Properties.Name | Should -Not -Contain 'Path'
    }
}
