# Getting the image

```powershell
Get-UagImageSource -Release 26.09.1          # where to download it from
Register-UagImage -Uri <url> -Path C:\images -VendorSha256 <digest>
```

## The thing to understand first

**Omnissa publishes no download API.** The image lives behind Customer Connect, behind
your own entitlement, behind a login. Nothing in this project will log in to it, and that
is a decision rather than a gap:

- it would mean this tool holding your Omnissa credentials, which is the opposite of
  everything else in [SECURITY.md](../SECURITY.md);
- it would mean scraping an undocumented, unsupported authentication flow that breaks
  whenever the portal changes;
- and no vendor image is redistributed by this project, by design.

So the division is deliberate, and it is the whole design:

> **Authentication stays with you. This tool only moves bytes and proves what arrived.**

Which turns out to cover almost every real case.

## Where the bytes actually come from

### An internal mirror — the common case

Most organisations already keep vendor images on an artifact server: Nexus, Artifactory,
a file share, a bucket. That is a plain URL and a plain GET.

```powershell
Register-UagImage -Uri https://artifacts.corp.example/uag/uag-26.09.1.qcow2 `
                  -Path C:\images -Release 26.09.1 -VendorSha256 9f86d081...
```

### A signed link from Customer Connect

When you click **Download** in the portal, your browser is handed a time-limited signed
URL. Right-click the download, copy the link address, and paste it:

```powershell
Save-UagImage -Uri $signed -Path C:\images -Resume
```

You authenticated in your browser. The tool fetches bytes. No credential of yours goes
anywhere near this code.

Those links expire. A `403` after a while means exactly that, and the error says so —
click Download again and copy the new link.

### Finding the page in the first place

```powershell
Get-UagImageSource -Release 26.09.1
```

```
Release        : 26.09.1
Series         : 26.09
Url            : https://customerconnect.omnissa.com/downloads/info/slug/
                 security_and_compliance/omnissa_unified_access_gateway/26_09
Confirmed      : True
FileByPlatform : {Proxmox, Nutanix, OpenShift, VSphere...}
```

The URL is built from a pattern inferred from two confirmed pages (26.09 and 26.06), not
from anything Omnissa documents. `Confirmed` says which you are looking at. A derived
link that 404s is worth reporting, not working around by guessing harder.

`FileByPlatform` answers the question that is only obvious afterwards: **for Proxmox,
take the QCOW2 published for Nutanix and OpenShift — it is the same disk.**

In the desktop interface, the **Where to get it** button beside the release field opens
that page.

## Why verification is the point

A download the tool cannot check is *worse* than one you did by hand, because it looks as
though the tool vouched for it. So:

| | |
| --- | --- |
| Bytes land in `<destination>.uagpart` | An interrupted or failed transfer can never be mistaken for a complete image |
| The digest is checked **before** the rename | The file only gets its real name once it is the right file |
| A mismatch **deletes** the partial file | A file that failed verification has no legitimate use, and leaving it invites a rename |
| Both digests appear in the error | So you can tell a wrong URL from a wrong digest |
| No `-VendorSha256` → explicit warning | A digest of bytes you just fetched proves nothing about who published them |

The same `vendor verified` / `local only` distinction the catalogue already draws. Supply
the digest Omnissa published and it means something; leave it out and the entry says so.

## Interrupted downloads

A UAG image is several gigabytes. `-Resume` continues from the `.uagpart` file using an
HTTP range request:

```powershell
Save-UagImage -Uri $url -Path C:\images\uag.qcow2 -Resume -VendorSha256 <digest>
```

A server that ignores `Range` and sends the whole file makes this start again, and says
so, rather than appending to what was already there and producing a corrupt file.

The connect timeout (`-ConnectTimeoutSeconds`, default 100) covers getting the response
headers. **The transfer itself is not time limited**, because a multi-gigabyte image over
a slow link is not a fault.

## In the desktop interface

The **Add image** dialog takes an optional download URL. Leave it empty to catalogue a
file you already have; fill it in and the path field becomes the folder to save into. The
download reports progress, and the image is verified before it is catalogued — a failed
verification catalogues nothing.

## Network

This is the only part of the module that fetches anything over the network. Everything
else talks to your own hypervisor over SSH, or to nothing at all.

- `http` and `https` only. A local path gets a message pointing at `Register-UagImage`,
  because pasting one into a URL field is the obvious mistake.
- The system proxy is used.
- Plain `http` warns, because without a vendor digest nothing proves the bytes arrived
  unmodified.
- Certificate validation is never relaxed. There is no switch for it and there will not
  be one.
- The name a server suggests via `Content-Disposition` is treated as remote input: only
  its leaf is used, so it cannot escape the directory you chose.

## FIPS

This project is built to **run on a host with the Windows FIPS policy enabled**. That is
a different claim from being FIPS validated, which it does not make — see
[SECURITY.md](../SECURITY.md).

What that means here:

- hashing is SHA-256 through `Get-FileHash` and `[SHA256]::Create()`, the OS-backed
  implementations. SHA-256 is FIPS-approved;
- no MD5, no SHA-1, and no `*Managed` implementation anywhere — the trap being that
  `SHA256Managed` is an approved *algorithm* in a non-approved *implementation*, which a
  FIPS host rejects;
- TLS is left entirely to the operating system. No cipher suite and no protocol version
  is pinned, so a FIPS host's own policy applies;
- `tests/Security.Tests.ps1` asserts all of the above against the source, so it stays
  true rather than being true on the day it was written.

## Troubleshooting

**`401`** — the URL needs authentication. This command does not log in to anything. Open
the download in your browser and copy the signed link it follows.

**`403`** — for a Customer Connect link, the signed link has expired. Click Download
again.

**`SHA-256 mismatch`** — the partial file has been deleted. Check the digest Omnissa
published and that the URL points at the file you think it does. Both digests are in the
message.

**`'C:\images\uag.qcow2' is a local path, not a URL`** — use `Register-UagImage -Path`
for a file you already have.

**The download restarts every time** — the server does not honour range requests. There
is nothing to do about that from this side; fetch it once to a mirror that does.
