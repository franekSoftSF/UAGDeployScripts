# Changelog

Format based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/). This project
uses [Semantic Versioning](https://semver.org/spec/v2.0.0.html) and is pre-1.0: the
public surface may still change.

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
