# Roadmap

Honest status first: this is a community project whose Proxmox procedure was performed by
hand once, and whose code has never been verified end to end against a real platform by
an automated test. Everything below is ordered by what would reduce that gap fastest.

## Now (v0.3.x) — verification, not features

The most valuable work here is not new code.

- [ ] **A real Proxmox lab run of the automated path.** The procedure was verified by
      hand; the code that reproduces it has not been. Until that happens, the Proxmox
      provider's `Implemented` capabilities rest on mocks.
- [ ] **A real Hyper-V host run.** Every native Hyper-V capability is `Untested`. One
      successful run with VLAN tagging would move several of them.
- [ ] Multi-NIC on Proxmox: `Untested` to verified, or documented as broken.
- [ ] DHCPV4 on Proxmox: `Untested` to verified.
- [ ] VMDK and OVA conversion on the node: `Untested` to verified, or removed.
- [ ] Disk resize after import: find out whether UAG grows its own filesystem. If it does
      not, say so and drop the setting.
- [ ] A real ten-appliance batch run, sequential then parallel, with the image reused.

Reports from other people's labs count for all of the above. See
[CONTRIBUTING.md](CONTRIBUTING.md) and [docs/lab-validation.md](docs/lab-validation.md).

## Secret management

### Done (v0.4.0)

- [x] **A secret-provider interface** — `TestAvailable`, `Unlock`, `ResolveSecret`,
      `ResolveAttachment`, `ListEntries`, `Lock` — so an INI holds a *reference* such as
      `rootPassword=keepass:UAG Lab/uag-edge-01` rather than a value, and the vault is
      opened once per run instead of once per appliance.
- [x] **KeePass (KDBX)** through `keepassxc-cli`. The licensing question that made this
      an open item is answered by not linking anything: KeePassLib is GPL-2.0, and KDBX4
      would also have meant hand-written Argon2 and ChaCha20. Shelling out to the binary
      the KeePassXC project maintains avoids both.
- [x] **`Microsoft.PowerShell.SecretManagement`** as the second provider, which brings
      Azure Key Vault, HashiCorp Vault, 1Password and SecretStore with it.
- [x] PFX and PEM attachments, exported into the restricted directory and the caller's to
      delete.
- [x] Per-appliance references through a CSV column, so a batch of ten stops sharing one
      password — which was the actual reason to build any of this.

### Still to do

- [ ] Certificate inspection without exposing private keys: expiry, chain, key match and
      intended usage, reported before deployment rather than discovered after it.
- [ ] Non-interactive unlock as a separate, explicitly configured mechanism. Interactive
      stays the default; an unattended run has to be a deliberate decision.
- [ ] A vault screen in the desktop interface, which waits on Phase 2 like everything
      else there.
- [ ] A real lab run. Both providers are `Untested`: covered by tests, never yet used to
      deploy anything.

## Fetching the image from the portal itself

Raised as a direction: have the tool pull the image from Customer Connect on its own,
rather than being handed a URL.

The honest position, after looking: Omnissa publishes no download API, and the portal is
an authenticated web application. Automating it means one of two things, and the
difference matters.

- [ ] **A published download API, if one ever appears.** This is the version worth
      waiting for, and the one that would need almost no code here: `Save-UagImage`
      already does the fetching, resuming and verifying. Worth asking Omnissa support
      whether a programmatic path exists for entitled customers.
- [ ] **Scraping the login flow** is the version that is possible today and is not
      planned. It would mean this project holding Omnissa credentials, which is the
      opposite of everything in SECURITY.md, and depending on an undocumented flow that
      breaks whenever the portal changes. If it is ever built it belongs in a separate,
      clearly-labelled component that the orchestrator calls, not inside it.
- [x] What exists instead: `Save-UagImage` fetches any URL you can reach, including the
      signed link Customer Connect hands your browser, and `Get-UagImageSource` opens the
      right page for a release. Authentication stays with you.

## Later (v0.5) — scale and reporting

- [ ] Retry a failed deployment from the stage it failed at, using the recorded job
      state, skipping stages that already succeeded.
- [ ] Project files: one document describing many appliances with real inheritance,
      instead of a template plus a CSV.
- [ ] Richer service-specific health checks where UAG exposes them, each clearly labelled
      verified or unverified.
- [ ] An HTML deployment report generated from the job records, for change tickets.
- [ ] Import an existing appliance's exported settings back into a vendor-compatible INI,
      so a running deployment can be captured.

## The desktop interface

A polished interface over unverified providers would make the project less trustworthy,
not more. So it is being built in two phases, split by what a screen is allowed to do,
and the split is enforced by a test rather than by intent: no file under `src/GUI` may
call a command that changes a platform.

### Phase 1 — done (v0.3.1)

- [x] WPF on PowerShell 7 with STA, background runspaces and dispatcher-safe updates,
      consuming exactly the same public commands as the command line.
- [x] Five screens, all read-only or validate-only: hypervisors, image library,
      appliances (validate, preflight), history, settings.
- [x] Light and dark themes, localisation-ready resources, English as the source
      language.
- [x] A self-check (`Start-UagGui.ps1 -Verify`) that builds every screen and resolves
      both palettes without opening a window, because a WPF resource that does not
      resolve fails silently.

### Phase 2 — after a verified lab run

- [ ] **A field editor for an appliance definition**, opened from the Appliances grid: a
      form over the keys this project recognises, with the vendor sections left exactly
      as they were. Chosen over a raw text editor deliberately - a form over a known
      vocabulary is harder to get wrong than free text, and the vocabulary now exists
      (Private/VendorSchema.ps1). It makes the interface write files for the first time,
      so the read-only promise of the Appliances screen has to be restated rather than
      quietly dropped.

- [ ] Deployment wizard and a monitor with real stage progress, task ids and timestamps.
      No fabricated percentages.
- [ ] Deploy and cleanup from the interface, once the engine those buttons would call
      has been verified against a real platform.
- [ ] Certificate inspection, the vault, and projects or templates — each after the
      command-line feature it would front exists.

Phase 2 waits on the same thing everything else waits on: a real lab run. Deployment
stays on the command line until then.

## Not planned, and why

| Not doing | Why |
| --- | --- |
| Reimplementing the vSphere, Nutanix or OpenShift APIs | The vendor scripts are the supported path and track each UAG release. A second, unsupported code path adds risk and no capability |
| Bundling vendor images or vendor scripts | Licensing. Users supply their own |
| An upgrade path for a deployed appliance | UAG's upgrade story is the vendor's. Deploy a new appliance |
| Claiming FIPS, NIAP, STIG or FedRAMP compliance | Nothing here was evaluated against any of them |
| IPv6 over a cloud-init seed | No Omnissa cloud-init script sends it, and inventing keys is out of scope. Use vSphere |
| Pretending `-OnError Stop` can cancel dispatched parallel work | PowerShell cannot. The documented behaviour is "schedule no further waves" |
| Any secure-deletion claim | Not achievable on SSDs, thin storage, snapshots or backups |

## Version history

See [CHANGELOG.md](CHANGELOG.md).
