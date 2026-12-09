# Changelog

Format based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

**What 1.0 covers.** The standalone Proxmox scripts in `scripts/proxmox/` are stable:
their parameters and INI contract will not break without a major version. The
`UagOrchestrator` module is still 0.x and its surface may change — it reproduces the same
procedure across more platforms, but has never been run against a real node.

## [1.0.0] — 2026-12-09

The first release with a path that has actually been run, start to finish, against a
real Proxmox node — and verified from the appliance's own exported configuration rather
than from the script's own output.

### Added — two scripts that need nothing else

`scripts/proxmox/Import-UagProxmox.ps1` and `scripts/proxmox/New-UagProxmoxIni.ps1`:
plain PowerShell 7 files that import a UAG appliance onto Proxmox VE. No module import,
no installation, nothing to copy beside them. Documented in
[docs/proxmox-standalone.md](docs/proxmox-standalone.md).

The generator writes the INI that both the importer and the Omnissa module read, and
validates the addressing first: each address a real dotted quad, the netmask contiguous,
the gateway inside eth0's subnet. A gateway on the wrong side of the mask produces an
appliance that boots perfectly and answers nothing.

One to three NICs, a bridge and optional 802.1Q tag per interface, and the `-large` and
`-XL` sizes. Certificates for the appliance and the Admin UI, as a PFX or a PEM pair.
Workspace ONE Tunnel, Secure Email Gateway and Content Gateway.

No password is ever written to the INI or passed on a command line. The importer prompts
for the appliance passwords; the Omnissa module prompts for integration account
passwords in a child process that inherits the console.

### Fixed — `settingsJSON` is mandatory, and its absence hangs the appliance

Found by running it. With no `settingsJSON` key in the seed, `uag_sysconfig` spins on
`openshiftenv -k settingsJSON` at 100% CPU and never finishes first boot: no static
address, no root password, no `uag_supervisord`. The appliance answers on DHCP and looks
half-configured. It is stuck, and the seed is read once, so the key cannot be supplied
afterwards.

Four documents in this repository claimed the opposite — that omitting it gave a booting
appliance with networking and passwords. They were wrong and are corrected. The importer
now refuses to build such a seed.

### Fixed — the payload was a hand-picked eight keys

The vendor's OpenShift path forwards 45 `[General]` keys in a fixed order with per-key
emission rules. An INI saying `adminPasswordPolicyMinLen=14` or
`osLoginUsername=svcadmin` produced an appliance that had never heard of either. A key
the tool does not recognise is now named in a warning instead of dropped in silence,
because a misspelling and an unsupported key used to fail identically and invisibly.

### Verified

Proxmox VE 9.2.2, UAG 26.09.1, single NIC, static IPv4. The SMBIOS workaround reaches
UAG's own code (`Detected OpenShift with KVM hypervisor`), the NoCloud seed is found on
`/dev/sr0`, the payload lands where UAG reads it, and the addressing, passwords,
`osLoginUsername` and the **contents of `settingsJSON`** are all applied — confirmed in
the appliance's exported settings, not inferred.

Multi-NIC, VLAN tagging, certificates, Workspace ONE, the larger sizes and IPv6 are
covered by tests and have never run on hardware. The list is in
[docs/proxmox-standalone.md](docs/proxmox-standalone.md#what-is-verified).

## [0.6.1] — 2026-12-04

### Added — the appliance editor

Select a definition on the Appliances screen and press **Edit**, or double-click it.

A form over a known vocabulary, not a text box. You pick a setting and change its value;
adding one is a choice from the keys that section defines, so a key in the wrong section
or a misspelled name is not a mistake that is available to make. The detail panel says
**who reads** the selected setting, because that decides what getting it wrong costs — a
key this project reads is caught by validation, a key in a vendor section is ignored in
silence by the Omnissa module.

Nothing is written until Save. A `.bak` is made first, and the write goes through
`Export-UagIni`, so comments, ordering and every section the edit did not touch survive
exactly. A redacted secret is shown read-only rather than letting the placeholder be
written back into the file.

Vendor sections are editable like everything else. Read-only was the obvious choice and
the wrong one: a typo in `[Horizon]` is exactly what an editor gets opened for.

### Changed — what the interface promises

It writes files now, so the notice had to stop saying otherwise. "It cannot create an
appliance" became "it cannot create, change or remove anything on a **hypervisor**", and
the Appliances screen says plainly that editing writes to the file. A reassuring notice
that is no longer true would be worse than none.

### Fixed — a security setting was being dropped from generated files

`Test-UagSecretKeyName` is a regex over a name, which is right for redacting free text
and wrong for keys that merely *contain* `password`, `key` or `secret` while holding a
number, a boolean, a name or a path. Enumerated against both vocabularies: 24 keys match
it, and **16 of them never hold a secret**.

That is not cosmetic. `Export-UagIni` omits a secret-bearing key, so generating ten
appliance files from a template silently dropped `sshPasswordAccessEnabled` and
`sshKeyAccessEnabled` from every one of them — settings that decide whether SSH password
login is enabled on a security appliance, which would then take the UAG default instead
of what the template said. The password and lockout policy numbers went the same way.

Those 16 keys are now listed by name in `$script:UagNonSecretKeys`, with the criterion
for being on the list: the value is a number, a boolean, an identifier or a path and
cannot be the secret itself. A key that holds the secret — `rootPassword`, `bearerToken`,
`pemPrivKey`, `pfxCerts` — is not on it. A second net exempts a value of exactly `true`
or `false` whatever its key is called; numbers are deliberately not exempted that way,
because `123456` is a plausible password.

Found by looking at a rendering of the new editor and noticing that
`sshPasswordAccessEnabled=false` was displayed as `***REDACTED***`.

## [0.6.0] — 2026-12-04

### Added — an appliance can name its image instead of its path

`[General] source=uag-26.09.1` instead of `source=C:\UAGs\euc-...ova`. Catalogue a new
image under that name and every definition naming it follows, with no file to edit.

This half-worked before, and the half that did not was invisible. `Resolve-UagImagePath`
understood catalogue names and the native providers used it; the **delegated** path did a
plain `Test-Path` and reported a catalogued name as "Image was not found". So the feature
worked for Proxmox and Hyper-V and silently did not for vSphere, Nutanix and OpenShift.

- Delegated preflight resolves through the catalogue and says so.
- The vendor script knows nothing about the catalogue, so it is handed a **copy** of the
  INI with the path filled in. Rewriting the operator's own file behind their back would
  be worse than the problem. The copy carries whatever secrets the original does, so it
  goes in the restricted directory and is deleted in a `finally`.

### Added — the model behind an editor

`Get-UagApplianceSetting`, `Get-UagApplianceSettingChoice` and `Set-UagApplianceSetting`:
what a definition contains, what may be added to it, and writing changes back.

Each setting says which of three kinds it is — the Omnissa cloud-init contract, this
project's own sections, or a vendor section passed through untouched — and **who reads
it**, because that changes what a mistake costs. A wrong key in a section this project
reads is caught by validation; a wrong key in a vendor section is ignored silently by the
Omnissa module.

Writing back goes through `Export-UagIni`, which is lossless: comments, ordering, blank
lines and every section the change does not touch survive exactly. Several tests do
nothing but assert that, because it is what makes editing a file somebody else wrote
acceptable at all. A `.bak` is written first, nothing is written when nothing changed,
and secret-bearing keys the edit did not touch are kept rather than silently dropped.

Vendor sections are editable. Marking them read-only was the obvious choice and the wrong
one: a typo in `[Horizon]` is exactly what somebody opens an editor to fix, and refusing
would send them back to Notepad, where the structure gets broken.

### Added — the vocabulary this project reads

`Private/SettingSchema.ps1`, generated by `scripts/Update-SettingSchema.ps1` from the
union of three derivable sources — every `Get-UagSetting` and provider accessor call site,
the shipped examples, and the provider descriptors — because none of the three is complete
alone. A test asserts every key any shipped example uses is covered, so it cannot quietly
fall behind.

### Fixed

- **`examples/proxmox-twonic-horizon.ini` had `healthCheckUrl` in `[Horizon]`.**
  `uagdeploy.psm1` reads that key from `[General]` and from a `[WebReverseProxy<n>]`
  section, never from `[Horizon]`, so the Omnissa module would have ignored it without a
  word and the health check URL would simply not have been set. Found by the vendor-key
  check, in this project's own example, within minutes of that check existing. Moved to
  `[General]`.
- The vendor vocabulary now also derives from what the vendor **scripts read**, not only
  from what the example INIs demonstrate: 307 key names instead of 134. `gatewayLocation`
  is read by `uagdeploy.psm1` and appears in no example.
- `Set-UagApplianceSetting` reported "Cannot find property Section" instead of "Each
  change needs a Section and a Name", because under `Set-StrictMode` reading the missing
  field threw before the check could report it.

### Known limitations

- `Required` on a setting choice reflects what a provider descriptor declares. The
  delegated providers declare their required keys; the native ones check requirements
  when they build the plan and declare none, so nothing is marked required for Proxmox or
  Hyper-V. Reported rather than invented.
- The editor screen itself is not built yet. This is its model.

## [0.5.2] — 2026-12-04

### Added — the Omnissa INI vocabulary, and typo warnings built on it

Vendor sections such as `[Horizon]`, `[WebReverseProxy1]` and `[SSLCert]` passed through
this project unexamined — correctly, since only the Omnissa module reads them. But that
module **ignores a key it does not recognise**, so a misspelling leaves an edge service
silently unconfigured, and the first sign of it is an appliance that is up and not doing
what the file said.

- `Test-UagConfiguration` now checks vendor section keys and warns about ones it does not
  recognise, naming the key that was probably meant.
- The vocabulary — 21 sections, 134 key names — is **derived from the 17 example INI
  files Omnissa ships in the uagdeploy bundle for 26.09.1**, not written from memory.
  `scripts/Update-VendorSchema.ps1` regenerates it from a bundle you have and is
  idempotent against the committed file, which is how that claim stays checkable. Only
  names are kept: no example's value is stored, several of them being sample
  certificates and endpoints, and no vendor file is redistributed.

Restraint is the point, because a typo check that cries wolf gets ignored and takes the
real warnings with it. So it:

- **warns, never fails.** The examples demonstrate the features Omnissa chose to
  demonstrate and are not exhaustive, so an unlisted key may be perfectly correct;
- **ignores case**, because the vendor's own parser stores into a PowerShell hashtable
  and its own examples spell `proxyDestinationUrl` both ways;
- **handles numbering** — `WebReverseProxy3`, `OriginHeaderDetails1`, `ip0`, `trustedCert1`
  — while leaving `AmazonEC2` alone, where the 2 belongs to the product name;
- **suggests nothing rather than something wrong.** No suggestion below four characters,
  none beyond two edits, and none when two real keys are equally close. `[General]`
  defines both `ds` and `dns`, and guessing between two valid settings reads as though
  the tool knew which was meant.

### Fixed

- `scripts/Update-VendorSchema.ps1` had `-WhatIf` leaking into its own scratch directory,
  so a dry run failed to unpack anything. Unpacking into a directory the script then
  deletes is not a change a dry run is asked to preview; rewriting the schema is, and
  that still honours it.

## [0.5.1] — 2026-12-04

### Fixed

- **A finished download failed with "Cannot find property Path in this object".**
  `Register-UagImage -Uri` assigned `Save-UagImage`'s output, and a progress callback
  that wrote to the pipeline put its objects into that same output — so the result was
  an array of progress reports with the real record at the end, and `.Path` on it threw.
  After the whole file had been downloaded.

  Progress now goes on the **Information stream**, tagged `UagDownloadProgress`, where it
  cannot be assigned by accident, and anything a callback returns is discarded. Three
  tests cover it, including the exact shape that broke: a callback that writes to the
  pipeline must still leave a single result object.

### Added

- **A real progress bar for downloads.** The dialog had only the indeterminate activity
  bar, so a multi-gigabyte transfer looked identical at one per cent and ninety-nine. It
  now shows a determinate bar with the percentage, transferred and total size, and the
  rate — and falls back to indeterminate when the server sends no `Content-Length`,
  rather than inventing a position it cannot know.
- `Start-UiWork -OnProgress`, a channel separate from `-OnEach`. Progress is not a
  result, and the bug above is what happens when the two share a stream.

## [0.5.0] — 2026-12-04

Getting the image, and FIPS stated precisely.

### Added — fetching an image

Omnissa publishes no download API: the image sits behind Customer Connect and an
entitlement. This project will not log in to it, and that is a decision — it would mean
holding Omnissa credentials and scraping an undocumented login flow, which is the
opposite of everything else in SECURITY.md. So the division is:

> **Authentication stays with you. This tool moves the bytes and proves what arrived.**

Which covers the cases that actually occur: an image on an internal mirror, and the
time-limited signed link a browser is handed when you click Download.

- **`Save-UagImage`** — streams from an `http`/`https` URL, resumes an interrupted
  transfer with a range request, and verifies before keeping anything. Bytes land in a
  `.uagpart` file and are given the real name **only after** the digest matches, so an
  abandoned transfer can never be mistaken for a complete image. A mismatch **deletes**
  the partial file, with both digests in the error, because a file that failed
  verification has no legitimate use and leaving it invites a rename.
- **`Register-UagImage -Uri`** — download, verify and catalogue in one step. Nothing is
  catalogued if verification fails. The digest computed during the download is carried
  over rather than re-reading several gigabytes for the same answer.
- **`Get-UagImageSource`** — which Customer Connect page to open for a release, and which
  published file to take for which platform. The release page URL is built from a pattern
  inferred from two confirmed pages, and the result says whether the link is confirmed or
  derived rather than implying it was checked. It downloads nothing.
- The **Add image** dialog takes an optional URL, shows transfer progress, and offers a
  **Where to get it** button that opens the portal page for the release in the field.

Connect timeout covers the response headers only; the transfer itself is not time
limited, because a multi-gigabyte image over a slow link is not a fault. A server that
ignores `Range` makes a resume start again, and says so, instead of appending to what was
already there and producing a corrupt file.

### Added — FIPS stated as two separate claims

The project is built to **run on a host with the Windows FIPS policy enabled**. It is
**not FIPS validated**, and SECURITY.md now says both rather than only the second.

What the first claim rests on, now asserted by `tests/Security.Tests.ps1` against the
source so it stays true:

- every hash is SHA-256 through `Get-FileHash` or `[SHA256]::Create()`, both OS-backed;
- no MD5, no SHA-1, for any purpose;
- no `SHA256Managed`, `SHA512Managed` or `AesManaged` — the trap being an approved
  algorithm in a non-approved implementation, which a FIPS host rejects;
- no pinned cipher suite or protocol version, and no way to relax certificate validation.

Two caveats are stated rather than glossed: KeePassXC's KDBX4 uses Argon2 and ChaCha20,
neither FIPS-approved, inside its own process — a strict posture should use the
`secretmanagement` provider with a validated vault instead; and `SecureString` is only
wrapped, not encrypted, outside Windows.

### Added — tests that press the dialog's controls

- `tests/ImageDownload.Tests.ps1`: 41 tests against a real `HttpListener` on loopback,
  not a mocked `Invoke-WebRequest`. Every interesting behaviour here is a protocol
  behaviour — whether `Range` is honoured, what a 401 looks like, what happens when a
  server ignores `Range` — and mocking those would only assert that the mock matches the
  assumption.
- A new interface test checks that every control name a view asks for is declared in the
  XAML. `Get-UiControl` throws at runtime, and for a dialog that means when a user opens
  it — the failure mode that has already reached this user twice.

### Changed

- The closure-storage test now exempts a block that captures nothing, because closing one
  would be a no-op. It still catches a block that does capture: removing a
  `GetNewClosure()` from a capturing block fails it.
- SECURITY.md documents the one place this project reaches the internet, and what is
  narrow about it.

### Known limitations

- Both the download path and the portal links are `Untested` in the sense that matters:
  the tests use a local server, and no image has been fetched from Customer Connect by
  this code.
- The portal URL pattern is inferred from two pages. Omnissa can restructure the site at
  any time; a derived link that 404s should be reported rather than worked around.
- Entry addressing, resume and verification all assume the server supports ordinary HTTP.
  A portal that requires a session cookie cannot be fetched this way, by design.

## [0.4.2] — 2026-12-04

### Fixed

- **The theme button threw on click.** `Set-UiTheme -Window $script:ShellWindow` inside
  the handler bound `$null`, so switching theme failed with "Cannot bind argument to
  parameter Window because it is null".

  The cause is a property of `GetNewClosure()` that the project's own closure rule did
  not state: **a closed block gets its own script scope**, so `$script:Anything` inside
  one reads `$null` however plainly it is written, while the module holds the real value.
  Measured, not inferred — the probe is in the commit message.

  Handlers now call `Get-UiShellWindow` and `Test-UiShellNavigating`. A function body
  runs in module scope wherever it is invoked from.

- **The navigation re-entrancy guard was permanently open**, the same bug without the
  exception: `$script:ShellNavigating` read `$null` in the handler, so `-not $null` was
  always true and the guard never stopped the re-entrant call it exists to stop. It
  failed open rather than throwing, which is why nothing noticed.

- The closure rule in `src/GUI/Lib/UiHost.ps1` now states this, with the measurement.

### Added — tests that press the controls

Every earlier test built screens and passed while the theme button was broken, because
**building a screen does not run its handlers**. Two new kinds of test close that:

- the theme button is clicked, twice, and the theme, the palette and the button's own
  label are checked after each click; every navigation button is checked and the view
  host verified;
- a static pass over the interface source fails on any `$script:` read inside a closed
  block.

Re-introducing the bug fails four of them, which is how I know they work.

## [0.4.1] — 2026-12-04

### Fixed

- **`.\Start-UagGui.ps1` did not open a window.** It called `Write-UagLog`, which the
  module did not export, and `$ErrorActionPreference = 'Stop'` meant the script died on
  that line — four lines before `ShowDialog()`. The interface never appeared.

  `Write-UagLog` is now exported. It belongs in the public surface next to
  `Get-UagLogPath` and `Protect-UagSecretString`: anything driving this module that wants
  its own actions in the same redacted audit log needs it.

- **The self-check could not have caught it, and now can.** `Start-UagGui.ps1 -Verify`
  reported all five screens fine while the real launch was broken, because the failing
  call sat *after* the `exit 0` that ends the self-check branch. Everything the launcher
  does is now inside the path `-Verify` executes, and a test asserts that the audit line
  stays there.

  A second test parses the launcher and checks that **every command it calls resolves**
  against the module and the interface module. That is the general form of this bug: a
  line that only runs when somebody opens the interface for real is a line no automated
  test was taking.

## [0.4.0] — 2026-12-04

Secret references. An INI file may now say *where* a password lives; it still may not say
what it is.

### Why

A ten-appliance batch has to get ten root passwords from somewhere, and before this there
were two options: type the same password ten times, or use one password for all ten.
Everyone picks the second. So "appliance passwords are supplied at deployment time"
quietly meant one shared password across an estate of security appliances — worse than
the problem the rule was protecting against.

### Added — the `[Secrets]` section

- **References instead of passwords.** `rootPassword=keepass:UAG Lab/uag-edge-01` names
  where a secret lives and contains none of it, so the file can be committed, diffed and
  reviewed like any other setting. `[Secrets]` is this project's own section — no Omnissa
  script reads it, so a reference can never reach the vendor module as if it were a
  password.
- **The grammar is `<provider>:<identifier>[#<attribute>]`**, with the provider in the
  reference rather than implied by configuration, so a reference means the same thing
  wherever it is written down. The leading slash KeePassXC shows in its own interface is
  accepted, because accepting the form people copy is kinder than being right about it.
- **A literal in `[Secrets]` fails validation** rather than working quietly, and the
  error never repeats the value it is complaining about: an error message gets copied
  into transcripts and bug reports, and naming the key is enough to fix it.
- **Per-appliance references through a CSV column**, which is the point of the whole
  feature:

      name,        Proxmox.vmid, Secrets.rootPassword
      uag-edge-01, 9401,         keepass:UAG Lab/uag-edge-01
      uag-edge-02, 9402,         keepass:UAG Lab/uag-edge-02

  `Unlock-UagSecretVault` once, then a ten-appliance batch asks for nothing and every
  appliance gets its own password.
- Examples: `examples/proxmox-vault.ini` and `examples/batch/appliances-vault.csv`.

### Added — two providers

- **`keepass`**, through `keepassxc-cli`. Entries by path, named attributes, file
  attachments, key files, and YubiKey slots (Untested).
- **`secretmanagement`**, through `Microsoft.PowerShell.SecretManagement` — an
  abstraction over vaults rather than a vault, so one provider covers Azure Key Vault,
  HashiCorp Vault, 1Password, SecretStore and anything else with an extension. It unlocks
  its own vaults, so this project holds no key for it, and `-MasterPassword` is refused
  rather than ignored.

  Both are `Untested` in this project's sense: covered by tests, never yet used to supply
  a secret for a real deployment. Unlocking warns about it once.

- **Not a library, and the reason is on the record.** Reading KDBX directly would mean
  linking KeePassLib, which is GPL-2.0 — a licensing decision for whoever owns this
  project, not a side effect of adding a feature — and implementing Argon2 and ChaCha20,
  neither of which is in the .NET base class library. The correct amount of hand-written
  cryptography in a deployment tool is none.

### Added — commands

`Get-UagSecretProvider`, `Unlock-UagSecretVault`, `Lock-UagSecretVault`,
`Get-UagSecretVault`, `Get-UagSecret`, `Get-UagSecretEntry`, `Get-UagSecretReference`,
`Test-UagSecretReference`, `Export-UagSecretAttachment`.

`Get-UagSecret` returns a `SecureString` and has no `-AsPlainText` switch. A command that
prints an appliance root password to a console, and from there into a scrollback buffer
and a screenshot, has no business existing in a deployment tool.

`Test-UagSecretReference` answers the question worth asking before a batch — will all ten
references resolve? — and reports a length, never a value. A four-character result where
twenty was expected means the reference points at the wrong field; length alone does not
meaningfully narrow a password.

### Changed — the secret rule is now about the value, not the name

`Test-UagSecretKeyName` asks about a name, which is the right question for a log line or
a CSV header. With the value in hand there is a second question, because
`rootPassword=keepass:UAG Lab/uag-edge-01` is not a password. The new
`Test-UagSecretValue` answers it, and three behaviours follow:

- `Export-UagIni` writes a reference through instead of dropping it. Dropping it would
  have silently broken every file generated from a template.
- `Get-UagEffectiveConfiguration` shows a reference instead of `***REDACTED***`, where
  reading it is the whole point.
- `Import-UagApplianceCsv` accepts a column of references, and still refuses one literal
  among them — by column and row, without quoting the value.

The exemption applies only when the scheme names a **registered provider**. A password of
the form `Passw0rd:letmein` is reference-shaped and is not a reference; exempting it on
shape alone would have written it to every generated file.

### Changed

- `Invoke-UagProcess` gained `-SecureStandardInput`: a secret marshalled to unmanaged
  memory, copied into a `char[]`, written to the child's stdin and both cleared at once.
  A `[string]` cannot be cleared, and an argument is visible in the process table to
  every account on the machine. Its "is OpenSSH installed?" error is now per-caller
  (`-ExecutableHint`), since it no longer only launches `ssh`.
- `Invoke-UagBatchDeployment` parses each definition once and carries it, resolves
  secrets per appliance rather than passing one batch-wide pair, and prompts only for the
  appliances that have no reference — not at all when every appliance has one.
- A delegated provider in a **parallel** wave is now refused with an explanation instead
  of prompting into a void: a parallel runspace re-imports the module, has no unlocked
  vault and no console. Native appliances are unaffected, because their passwords are
  already inside the seed built in the parent.
- The desktop Settings screen and `scripts/Install-Prerequisites.ps1` both report vault
  availability by asking `Get-UagSecretProvider`, so neither can disagree with the module
  about where `keepassxc-cli` lives.

### Fixed

- **`Lock-UagSecretVault` disposed the caller's `SecureString`.** Unlock, lock, unlock
  again with the same `$master` variable threw "Cannot access a disposed object". The
  session now holds its own copy and disposes only that. Found by the tests, which is
  what they are for.

### Security

- No secret is ever a process argument.
- The master password is held for as long as the vault is unlocked, because
  `keepassxc-cli` is stateless and needs it for every lookup. The vault locks itself
  after 30 minutes idle by default, checked when a secret is next requested rather than
  on a timer — a background thread zeroing a credential halfway through a deployment
  stage would be worse than the exposure it prevents.
- On Linux and macOS a `SecureString` is not encrypted, only wrapped; .NET obfuscates it
  on Windows only. A value read back from a child process arrives as a .NET string that
  cannot be erased. Neither is fixable from here, and both are in SECURITY.md.
- An exported attachment is written in the clear into the restricted directory, mode 700,
  with a warning. Deleting it is the caller's job.

### Documentation

- [docs/secrets-guide.md](docs/secrets-guide.md), new.
- `docs/ini-reference.md` documents `[Secrets]`; SECURITY.md states the changed rule and
  what holding a master password costs; `docs/dependencies.md` covers KeePassXC and
  SecretManagement as optional.

### Known limitations

- Both providers are `Untested`. Nothing here has supplied a secret for a real
  deployment.
- Entries are addressed by path, not by UUID, because `keepassxc-cli` takes no UUID —
  so renaming an entry breaks a reference. The error names the reference that failed.
- A multi-line value cannot be read back unambiguously and is refused rather than
  truncated.
- The desktop interface has no vault screen; that waits on Phase 2 like everything else
  there.

## [0.3.1] — 2026-12-03

A desktop interface for the part of the work that cannot break anything. A patch release
rather than a minor one: the module's command surface is unchanged, and nothing on the
interface is required to use the tool.

### Added — the desktop interface (Windows, optional)

- **`Start-UagGui.ps1`**, a WPF interface on PowerShell 7, consuming exactly the same
  public commands as the command line. It moves itself into a single-threaded apartment,
  which WPF requires and PowerShell 7 does not use by default, so it starts from any
  prompt. `.\Start-Uag.ps1 -Gui` runs the prerequisite checks first.
- **Five screens, none of which can change a platform**: hypervisors (the capability
  matrix), image library (with `vendor verified` separated from `local only`), appliances
  (validate offline, validate with preflight, every check with its fix, the resolved
  plan), history (every recorded run and the exact list of resources it created), and
  settings (paths, the Omnissa bundle, the external tools on this machine).
- **The read-only promise is a test, not a comment.** `tests/Gui.Tests.ps1` fails if any
  file under `src/GUI` calls `Invoke-UagDeployment`, `Remove-UagDeployment`,
  `New-UagProxmoxAppliance`, `New-UagHyperVAppliance`, `Invoke-UagSshCommand` or anything
  else that changes a platform. Adding a deployment screen means changing that list
  deliberately.
- **`Start-UagGui.ps1 -Verify`**: builds every screen, resolves both palettes, prints what
  loaded and exits non-zero on failure, without opening a window. A WPF resource that
  does not resolve fails *silently* and leaves the window unstyled, so there has to be
  something that looks.
- Light and dark themes, both complete, with a test that compares the two palettes key by
  key. Every user-visible string lives in `src/GUI/Resources/Strings.en.psd1`, so a
  translation is a new file and no view changes; `Get-UiString` throws on a missing key
  rather than rendering the key name.
- Visible focus ring, `AutomationProperties.Name` on every grid, and no state conveyed by
  colour alone — the state is spelled out in the cell text.
- 69 interface tests. They build real windows, so `scripts/Invoke-Tests.ps1` now
  re-launches itself with `-STA`; where that is impossible they skip themselves and say
  so rather than quietly passing.
- [docs/gui-guide.md](docs/gui-guide.md).

### Fixed

- **`Get-UagDeploymentState` failed on a Hyper-V run record.** The module runs under
  `Set-StrictMode -Version 3.0`, so reading a property an object does not have throws —
  and a Hyper-V plan record has a name where a Proxmox one has a `vmid`. One absent field
  in one record took out the whole history rather than that field. Every field now goes
  through a reader that returns `$null` for an absent property, and a record with no job
  id or no start time is skipped with a warning instead of stopping the enumeration.
  `Remove-UagDeployment` reads through the same command and was affected identically.
- **`Test-UagConfiguration` now returns the resolved plan** on `Uag.ValidationReport`,
  as `Plan`. It is `$null` with `-Local`, for a delegated provider, or when the plan could
  not be resolved, so a caller must treat it as optional.

### Changed

- `src/GUI` is a module (`UagGui.psm1`), not a list of files to dot-source. Nearly every
  handler in the interface is a script block closed with `GetNewClosure()`, because a
  handler runs long after the function that built it returned — and a closed block
  resolves names against the scope it was created in. Dot-sourced into somebody else's
  scope, such as a test block, those handlers failed at click time with
  `Get-UiTheme is not recognized`: the worst possible moment to find out, and invisible
  to any test that never clicks. Inside a module they resolve against module scope, so
  the interface behaves the same whether the launcher or a test is driving it.
- `scripts/Build-Release.ps1` ships `Start-UagGui.ps1` and recognises `UagGui.psm1` as
  this project's own, rather than refusing it as a possible vendor module.
- `scripts/Invoke-Tests.ps1` also runs PSScriptAnalyzer over `Start-UagGui.ps1`.

### Known limitations

- The interface cannot deploy. That waits on the same verified lab run everything else in
  this project waits on; see [ROADMAP.md](ROADMAP.md).
- Windows only. The command line works everywhere.
- Its tests drive the real screens with real module output, but the module is reading
  fixtures, not a hypervisor.

## [0.3.0] — 2026-12-01

The release that turns a documented manual procedure into a tool, and adds the two
platforms that needed work the vendor scripts do not do.

### Added — multi-platform

- **`UagOrchestrator` PowerShell module** (PowerShell 7.2+, Core only), 26 exported
  commands, replacing the three loose scripts of v0.2.2.
- **Five platforms behind one provider contract**, each declaring its own capabilities and
  support status: `Proxmox` (native), `HyperV` (native), `HyperVDelegated`, `VSphere`,
  `Nutanix`, `OpenShift`.
- **One payload builder, five transports.** The cloud-init key order, the per-key emission
  rules and the document shape are taken from the Omnissa `uagdeploy` bundle for release
  26.09.1. Nothing is invented: an unrecognised `[General]` key is reported, never
  silently dropped and never silently sent.
- **A capability gate that is enforced, not decorative.** `Untested` requires
  `-AcceptUntested` and always warns; `NotSupported` and undeclared capabilities always
  refuse.

### Added — Proxmox VE, fully automated

- End-to-end deployment over `ssh` and `scp` only: connect, discover, plan, preflight,
  stage image, upload seed, create VM, verify, start, health check. No API token, no agent
  on the node, nothing left behind.
- **`[Import]` section**: idempotent image staging. Compares SHA-256 against the staged
  copy and skips the upload when it matches, so a ten-appliance batch uploads the image
  once. Verifies the digest on the node after upload. Optional `.vmdk`/`.ova` conversion
  with `qemu-img` on the node (`Untested`). `remoteImage` skips the upload entirely.
- **VLAN tagging** through `[Proxmox] vlan<N>`, plus `trunks<N>`, both asserted from
  `qm config` after creation.
- Preflight that reads the node and prints the fix, not just the problem — including the
  exact `pvesm set` command, with your existing content types preserved, when the
  `snippets` type is missing.
- SMBIOS type 1 platform identification applied by default and **asserted before
  `qm start`**, because the appliance takes the wrong initialisation path without it.
- Proxmox task (UPID) capture and polling.

### Added — Hyper-V, with the VLAN the vendor script omits

- **Native Hyper-V provider.** `uagdeployhv.ps1` sets no VLAN on any adapter, so on a
  trunked switch every appliance comes up untagged and must be edited by hand in Hyper-V
  Manager after it has already booted. This provider creates the VM itself, runs
  `Set-VMNetworkAdapterVlan` **before the first boot**, reads it back, and refuses to
  start the appliance if it did not take effect.
- `[HyperV]` section: `switch<N>`, `vlan<N>`, `vlanMode<N>` (access / trunk / untagged),
  `trunkVlanList<N>`, `nativeVlanId<N>`, `mac<N>`, `macAddressSpoofing<N>`, generation,
  sizing, dynamic memory, automatic checkpoints and notes. Falls back to the vendor
  `[General] netInternet` / `netManagementNetwork` / `netBackendNetwork` keys so an
  existing vendor INI keeps working.
- Key-Value Pair delivery with the 1000-character chunking the appliance expects, written
  by a Windows PowerShell 5.1 helper because `AddKvpItems` needs correctly escaped WMI
  instance text and `settingsJSON` is full of quotes and backslashes.
- `[Orchestrator] hyperVMode=native|delegated`, with a warning on `delegated` stating that
  no VLAN will be configured.
- Every Hyper-V capability is declared `Untested`: this has never run on a real host.

### Added — orchestration

- `Test-UagConfiguration`: parse report, local validation and platform preflight in one
  command, changing nothing anywhere.
- `Invoke-UagDeployment` with a `-WhatIf` that genuinely performs no remote mutation —
  enforced in the transport layer and asserted by a test that fails if the process layer
  is ever reached during a dry run.
- `Invoke-UagBatchDeployment`: sequential, or bounded-parallel in waves.
  `-MaxConcurrency` (default 2), `-OnError Stop|Continue`, `-ContinueOnInvalid`,
  `-SkipSucceeded`. Every prompt happens once, up front; the run is then unattended.
- `Import-UagApplianceCsv`: one complete INI per CSV row on top of a template. Refuses
  secret-bearing columns and duplicate appliance names.
- Image catalogue: `Register-UagImage`, `Get-UagImage`, `Remove-UagImage`, distinguishing
  vendor-verified from locally-calculated digests explicitly.
- Job state: `Get-UagDeploymentState`, and `Remove-UagDeployment` which removes **only**
  what one recorded job created.
- `Register-UagHostKey`, `New-UagSshTarget`, `Invoke-UagSshCommand`,
  `Copy-UagFileToTarget` — the transport, usable on its own.
- `Merge-UagConfiguration` and `Get-UagEffectiveConfiguration` with per-key provenance.
- A redacted audit log, and `Get-UagLogPath` to find it.

### Changed — PowerShell 7 is now enforced, not just documented

- **Every entry-point script carries `#Requires -Version 7.2` and
  `#Requires -PSEdition Core`**, so the shell refuses to run it under Windows PowerShell
  5.1 before a single line of its body executes. Previously the requirement was declared
  in the manifest and reported by `Start-Uag.ps1`, which left a script invoked directly
  to fail somewhere further in.
- The module root `UagOrchestrator.psm1` also checks the version itself, for anyone who
  dot-sources it past the manifest, and the error names the reason and the fix.
- The requirement is deliberately **not** repeated in the dot-sourced module files, where
  the manifest already governs it.
- One documented exception: `Helpers/Set-HyperVKvp.ps1` still runs under Windows
  PowerShell 5.1, because the Hyper-V KVP channel needs full WMI to produce correctly
  escaped instance text. The provider launches it with `powershell.exe` as a child
  process; it is never invoked directly.
- `tests/Contract.Tests.ps1` asserts all of the above, including that the exception stays
  a single named exception and that the `#Requires` lines sit at the top of each file.

### Added — a node-side import script

- **`scripts/proxmox/uag-import.sh`**: the whole Proxmox import sequence in one auditable
  bash file that runs **on the node** with nothing installed — no Python, no PowerShell,
  no network access of its own, only the tools Proxmox VE already ships. It performs the
  same preflight, issues the same `qm` sequence, asserts the same things from `qm config`
  before the first boot (SMBIOS identification, cloud-init drive, `cicustom` snippet and
  the VLAN tag), and refuses to overwrite a VM or an image it did not place.
  `--check` reports what the node offers, including which storage can hold snippets and
  the exact `pvesm set` command when none can. `--dry-run` prints every command and
  changes nothing. `--json` emits a machine-readable summary.
  It deliberately does not build the cloud-init seed, which needs the Omnissa module, and
  does not do bulk runs.

### Added — documentation and packaging

- `docs/dependencies.md`: what every platform actually needs, side by side, including
  which dependencies are mandatory and which can be skipped, why Hyper-V needs Windows
  PowerShell 5.1, which UAG image variant goes with which platform, and a list of the
  things this project deliberately does **not** depend on.
- `README.md` rewritten, with real captured output instead of invented screenshots.
- `docs/`: architecture, providers, INI reference, Proxmox guide, Hyper-V VLAN guide,
  quickstart, lab validation, troubleshooting, screenshot guide.
- `SECURITY.md` stating what is handled and, as importantly, what is explicitly **not**
  claimed.
- `examples/`: seven INI files, a batch template and a ten-appliance CSV.
- `scripts/Build-Release.ps1` producing `dist/UagOrchestrator-<version>.zip` with
  `SHA256SUMS.txt`; `Invoke-Tests.ps1`; `Install-Prerequisites.ps1`;
  `New-Screenshots.ps1`.
- `Start-Uag.ps1` launcher with prerequisite checks.
- GitHub Actions CI: PSScriptAnalyzer and the Pester suite, on Windows and Linux.

### Added — tests

224 Pester tests, all against mocks: vendor INI quirks, lossless export, merge
precedence, the payload contract (key order, six-space indentation, `settingsJSON` last
and byte-for-byte), secret redaction, shell quoting against a **real** POSIX shell,
provider planning and preflight, a full Proxmox deployment sequence against a fake node,
Hyper-V VLAN ordering and assertion, CSV fan-out, capability-matrix honesty, and cleanup
scoping.

### Fixed

- **`Export-UagIni` silently lost settings.** A key added in memory was written under a
  *second* `[Section]` header. Because the vendor parser resets a section on its second
  header, every original key in that section was lost on re-read. Added keys now go inside
  the existing section. This affected every INI generated by `Import-UagApplianceCsv`.
- **Credentials embedded in a URL were not redacted** when the userinfo itself contained
  an `@` — which is exactly the shape of an ovftool target,
  `vi://administrator@vsphere.local:PASSWORD@host`.
- **A provider declared `Untested` could run without the gate.** `Invoke-UagDeployment`
  now asserts `NewAppliance` and `ApplyConfiguration` before prompting for anything, so
  you are not asked for an appliance password and only then told the path is unverified.
- A loop variable shadowing a `[string]` parameter stringified a provider object and broke
  provider auto-detection. Caught by the provider tests.
- `-WhatIf` no longer suppresses or narrates the audit log and the job record.
- A failed stage no longer emits a duplicate error record alongside the real exception.

### Changed

- `New-UagUserData.ps1`, `deploy.py` and `uag-lab.ini` moved to `legacy/`. They still work
  and remain the reference for what was verified by hand; the module supersedes them.
- The in-appliance seed file defaults to mode **0600**, not the vendor `0644`, which would
  leave appliance passwords readable by any local account until UAG consumes the file.
- Minimum sizing is enforced from the Omnissa guide: 2 vCPU, 4096 MB, 20 GB root disk.

### Known limitations

See the end of [README.md](README.md). In short: nothing here is verified end to end
against a real platform by automated test; Proxmox is not supported by Omnissa; IPv6
cannot be delivered through a cloud-init seed; the native Hyper-V path is unverified; edge
services need the Omnissa bundle; and a reachable Admin UI is not a healthy gateway.

## [0.2.2] — 2026-11-25

Initial release: a documented manual procedure plus three loose scripts.

- `README.md` recording the Proxmox VE 9.2.2 / UAG 26.09.1 lab observation, including the
  SMBIOS type 1 identification that makes provisioning work at all.
- `New-UagUserData.ps1`: seed generator using the separately obtained vendor module. One
  NIC, IPv4 only.
- `deploy.py`: VM creation, disk import and NoCloud attachment on the node, dry-run by
  default.
- `uag-lab.ini`: a one-NIC IPv4 example.
