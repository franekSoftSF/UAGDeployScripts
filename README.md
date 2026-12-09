# UAG Multi-Platform Deployment Orchestrator

Deploy Omnissa Unified Access Gateway appliances from one vendor-compatible INI file to
**Proxmox VE**, **VMware vSphere**, **Microsoft Hyper-V**, **Nutanix AHV** and
**Red Hat OpenShift** — with a single command and no manual steps in between.

> **Independent community project. Not an Omnissa product, not endorsed by Omnissa and
> not officially supported.** No warranty. Proxmox VE is not a platform Omnissa lists as
> supported for Unified Access Gateway. Check your vendor licensing and support terms
> before using any of this, and do not point it at a production or Internet-facing
> gateway. See [SECURITY.md](SECURITY.md) and [LICENSE-NOTICE.md](LICENSE-NOTICE.md).

---

## What it does

Two things the vendor scripts do not:

**1. Proxmox VE, fully automated over SSH and SCP.** Omnissa ships no Proxmox
deployment script, and the manual procedure is long and easy to get wrong. This tool
runs all of it — discover, preflight, upload image, upload seed, create VM, boot,
verify — as `ssh` and `scp` calls. No API token, no agent, nothing left on the node.

**2. Hyper-V VLAN tagging, applied before the first boot.** The Omnissa
`uagdeployhv.ps1` script sets **no VLAN on any adapter**. On a trunked switch that means
every appliance comes up untagged and someone has to open Hyper-V Manager and type the
VLAN ID in by hand, after the appliance has already booted on the wrong network. Here the
VLAN comes from the INI file, is applied with `Set-VMNetworkAdapterVlan` before anything
starts, is read back, and the deployment **stops** if it did not take effect.

Everything else is orchestration the vendor scripts leave to you: validation that fails
*before* a change, a dry run that genuinely changes nothing, one image upload shared by
many appliances, bulk deployment, scoped cleanup, and a redacted audit log.

### The key insight

Three platforms consume the **same** UAG key/value payload and differ only in transport:

| Platform | Image | How the settings reach the appliance |
| --- | --- | --- |
| Proxmox VE | QCOW2 | NoCloud cloud-init seed (`cicustom` snippet) |
| Nutanix AHV | QCOW2 | base64 `cloudInitScript` via Prism Central v4 |
| Red Hat OpenShift | QCOW2 | `cloudInitNoCloud` Kubernetes Secret |
| VMware vSphere | OVA | OVF properties (`--prop:key=value`) via ovftool |
| Microsoft Hyper-V | VHDX | Hyper-V Key-Value Pairs (data exchange service) |

So there is **one** payload builder in this project and five transports. The key names,
their order and the conditions under which each is emitted come from the Omnissa
`uagdeploy` bundle for release 26.09.1 — nothing is invented.

---

## Quick start (Proxmox VE)

> **There are two ways to use this, and they are not equally proven.**
>
> **[`scripts/proxmox/`](docs/proxmox-standalone.md) — two plain PowerShell 7 files, no
> module.** This is the path that has been run end to end against a real node and
> confirmed from the appliance's own exported settings. Copy the two files anywhere and
> run them. If you want a working appliance, start there.
>
> **The `UagOrchestrator` module**, below, does the same job across several platforms
> with state tracking, batches and a desktop interface. It reproduces the same procedure
> but has not been run against a real node.

### 1. Prerequisites

| On your Windows workstation | On the Proxmox node |
| --- | --- |
| **PowerShell 7.2 or newer** (`pwsh`, not `powershell`) | Proxmox VE 8 or 9, root SSH access by key |
| OpenSSH client (`ssh`, `scp`) — a Windows optional feature | A storage that allows `images` |
| The UAG QCOW2 image from Omnissa Customer Connect | A directory storage that allows `snippets` |
| *(optional)* the Omnissa UAG PowerShell Scripts bundle | An isolated bridge for the lab |

The UAG image to download is the **QCOW2 published for Nutanix and OpenShift** — it is
the same disk Proxmox needs. No vendor image or script is redistributed here.

**PowerShell 7 only.** Every script carries `#Requires -Version 7.2` and
`#Requires -PSEdition Core`, so running one under Windows PowerShell 5.1 is refused by
the shell before any of its code executes. Start `pwsh`. The single exception is the
Hyper-V key-value pair helper, which must run under Windows PowerShell and is launched as
a child process — you never invoke it yourself. Full detail in
[docs/dependencies.md](docs/dependencies.md).

### 2. Install

```powershell
git clone https://github.com/franekSoftSF/uag-proxmox.git
cd uag-proxmox
.\Start-Uag.ps1
```

`Start-Uag.ps1` checks your prerequisites, imports the module and prints what to do next.
Add `-Gui` to open the desktop interface after the checks. To import the module by hand
instead:

```powershell
Import-Module .\src\UagOrchestrator\UagOrchestrator.psd1
```

### 3. Record the node's SSH host key, once

```powershell
Register-UagHostKey -HostName pve-lab
```

It prints the fingerprints and asks you to confirm them. Verify them on the node console
first — this is the step that stops a man-in-the-middle reading an appliance password out
of the cloud-init seed you are about to upload:

```powershell
ssh pve-lab "for f in /etc/ssh/ssh_host_*_key.pub; do ssh-keygen -lf `$f; done"
```

### 4. Write your INI file

Copy [`examples/proxmox-single.ini`](examples/proxmox-single.ini) and edit it. Three
sections matter:

```ini
[General]                                  # the Omnissa vendor section, unchanged
name=uag-lab
deploymentOption=onenic
ipMode0=STATICV4
ip0=192.0.2.20
netmask0=255.255.255.0
defaultGateway=192.0.2.1
DNS=192.0.2.53

[Proxmox]                                  # where and how to build the VM
sshHost=pve-lab
vmid=901
diskStorage=local-lvm
snippetStorage=local
bridge0=vmbr10
vlan0=100                                  # optional: VLAN tag, applied automatically
smbios1=manufacturer=RedHat,product=OpenShift

[Import]                                   # the image, and how it gets onto the node
source=C:\UAGs\euc-unified-access-gateway-26.09.1.0-...-system.qcow2
sha256=<the digest Omnissa published>
stagingDir=/root/uag-images
reuseIfPresent=true
```

### 5. Validate, then dry run, then deploy

```powershell
Test-UagConfiguration -Path .\my-uag.ini
```

```powershell
Invoke-UagDeployment -Path .\my-uag.ini -WhatIf
```

```powershell
Invoke-UagDeployment -Path .\my-uag.ini -Start -Wait
```

That is the whole workflow. The third command stages the image, uploads the seed,
creates the VM, boots it and waits for the Admin UI — with no manual step in between.

---

## What you actually see

These are real outputs, captured from this tool. No lab is needed for any of them.

### `Get-UagProvider` — what is implemented, and by whom

```text
Name            Mode      Status
----            ----      ------
HyperV          Native    Vendor-supported platform, this implementation not yet verified in a lab
HyperVDelegated Delegated Vendor-supported, not verified by this project
Nutanix         Delegated Vendor-supported, not verified by this project
OpenShift       Delegated Vendor Limited Availability, not verified by this project
Proxmox         Native    Community-experimental
VSphere         Delegated Vendor-supported, not verified by this project
```

### `Test-UagConfiguration -Local` — validation before anything is touched

```text
Check           State Detail
-----           ----- ------
ini:parse       Pass  Parsed cleanly: 4 section(s), no dropped lines.
general:name    Pass  Appliance name 'uag-lab'.
general:nics    Pass  deploymentOption resolves to 1 NIC(s).
network:nic0    Pass  NIC 0 STATICV4 192.0.2.20 netmask 255.255.255.0.
network:gateway Pass  Default gateway 192.0.2.1.
network:dns     Pass  DNS 192.0.2.53.
security:ssh    Pass  SSH is disabled on the appliance; use the console.
provider        Pass  Target: Proxmox VE (community, native over SSH/SCP) [Native, Community-experimental].
preflight       Skip  -Local was given, so the platform was not contacted.
```

Drop `-Local` and it also connects to the node and checks storages, the `snippets`
content type, bridges, VMID collisions and free space. When something is wrong it tells
you the fix, not just the problem:

```text
[FAIL] storage:snippets         Storage 'local-lvm' does not allow the 'snippets' content type (declares: rootdir, images).
       -> Run on the node, preserving the existing types: pvesm set local-lvm --content rootdir,images,snippets
```

### `Get-UagProvider -Name Proxmox -Capability` — no capability is overstated

```text
Capability          State
----------          -----
Connect             Implemented
DiscoverCapability  Implemented
TestPrerequisite    Implemented
StageImageQcow2     Implemented
ConvertVmdk         Untested
ImportOva           Untested
ApplyConfiguration  Implemented
NewAppliance        Implemented
StartAppliance      Implemented
GetTaskStatus       Implemented
TestHealth          Implemented
RemoveOwnedResource Implemented
MultiNic            Untested
ResizeDisk          Untested
StaticIPv4          Implemented
StaticIPv6          NotSupported
DhcpIPv4            Untested
WhatIf              Implemented
Vlan                Implemented
VlanAccess          Implemented
VlanTrunk           Untested
Upgrade             NotSupported
```

`Untested` is enforced, not decorative: the tool refuses such a stage unless you pass
`-AcceptUntested`, and warns when you do.

### Screenshots

Screenshots of a real deployment belong to a real lab, so this repository does not ship
invented ones. [`docs/screenshots/README.md`](docs/screenshots/README.md) lists the eight
screens worth capturing, with the exact command for each, and
`scripts/New-Screenshots.ps1` writes the transcripts for the ones that need no lab.
Captured images are referenced from [`docs/proxmox-guide.md`](docs/proxmox-guide.md).

---

## Getting the image

Omnissa publishes no download API: the image sits behind Customer Connect and your own
entitlement. This project will not log in to it, and that is deliberate — it would mean
holding your Omnissa credentials and scraping an undocumented login flow. So the division
is:

> **Authentication stays with you. This tool moves the bytes and proves what arrived.**

Which covers the cases that actually occur — an internal mirror, or the time-limited
signed link your browser is handed when you click Download:

```powershell
Get-UagImageSource -Release 26.09.1        # which page to open, which file to take
Register-UagImage -Uri <url> -Path C:\images -Release 26.09.1 -VendorSha256 <digest>
```

The bytes land in a `.uagpart` file and are given the real name **only after** the digest
matches; a mismatch deletes them, with both digests in the error. `-Resume` continues an
interrupted multi-gigabyte transfer, and a server that ignores `Range` makes it start
again rather than silently producing a corrupt file.

`Get-UagImageSource` also answers the question that is only obvious afterwards: for
Proxmox, take the QCOW2 published for Nutanix and OpenShift — it is the same disk.

Details, and what is and is not verified, in
[docs/image-download.md](docs/image-download.md).

---

## Ten appliances, ten passwords

A ten-appliance batch has to get ten root passwords from somewhere. Before this there
were two options: type the same password ten times, or use one password for all ten.
Everyone picks the second, so "passwords are supplied at deployment time" quietly meant
one shared password across an estate of security appliances.

An INI file may now hold a **reference**. It still may not hold a password.

```ini
[Secrets]
vault         = C:\lab\uag-lab.kdbx
rootPassword  = keepass:UAG Lab/uag-edge-01
adminPassword = keepass:UAG Lab/uag-edge-01#AdminPassword
```

```powershell
Unlock-UagSecretVault -Path .\uag-lab.kdbx     # prompts once
Invoke-UagBatchDeployment -Path .\generated -Mode Parallel -MaxConcurrency 3 -Start -Wait
Lock-UagSecretVault
```

The batch asks for nothing and every appliance gets its own password. A CSV may carry a
column of references, which is how the generated files get them.

A reference is not a secret, so it is committed, diffed and reviewed like any other
setting — and `[Secrets]` is this project's own section, which no Omnissa script reads.
Anything in it that is not shaped like a reference **fails validation**, and the error
does not repeat the value it is complaining about.

Two vaults are supported: KDBX through `keepassxc-cli`, and
`Microsoft.PowerShell.SecretManagement`, which brings Azure Key Vault, HashiCorp Vault
and the rest with it. Both are `Untested` in this project's sense: covered by tests,
never yet used for a real deployment.

No secret is ever a process argument. The master password reaches `keepassxc-cli` on
stdin, marshalled to unmanaged memory and cleared straight after. `Get-UagSecret` returns
a `SecureString` and has no plain-text switch. Details and the honest limits are in
[docs/secrets-guide.md](docs/secrets-guide.md).

---

## A desktop interface, for the part that cannot break anything

```powershell
.\Start-UagGui.ps1
```

Windows only, and optional: the command line does everything it does and more.

A deployment goes wrong for a small number of reasons, and nearly all of them are
knowable before anything is created — the storage does not accept snippets, the bridge
does not exist, the VMID is taken, the image on the node is not the image you think it
is. Finding those on the command line means reading output. Finding them on screen means
reading a table.

| Screen | What it shows |
| --- | --- |
| Hypervisors | The capability matrix. What is implemented, and by whom. |
| Image library | Your UAG images, with `vendor verified` separated from `local only`. |
| Appliances | Load a project's INI files, validate them offline or with preflight, read the resolved plan and every check with its fix — and **edit** them, through a form over the keys each section defines. |
| History | Every recorded run, and the exact list of resources each one created. |
| Settings | Paths, the Omnissa bundle, and which external tools this machine has. |

**It cannot touch a hypervisor**, and it says so on its own front page rather than
hiding a disabled button. The word is 'hypervisor' and not 'anything' because the editor
writes definition files — a notice that claimed otherwise would be worse than none. The
boundary is enforced by a test, not by a comment: no file under `src/GUI` may call
`Invoke-UagDeployment`, `Remove-UagDeployment`, `Invoke-UagSshCommand` or anything else
that changes a platform. Deployment stays on the command line until a real lab run has
verified the engine.

To check that it works on a machine without opening a window:

```powershell
pwsh -STA -File .\Start-UagGui.ps1 -Verify
```

It builds all five screens, resolves both themes, prints what loaded and exits non-zero
if anything failed. Details, including the keyboard and accessibility notes, are in
[docs/gui-guide.md](docs/gui-guide.md).

---

## How a Proxmox deployment runs

```mermaid
flowchart TD
    A[INI file] --> B[Import-UagIni<br/>vendor-compatible parse]
    B --> C{settingsJSON?}
    C -->|vendor bundle available| D[New-UagSettingsJson<br/>child process, Omnissa module]
    C -->|-WithoutSettingsJson| E[seed without settingsJSON<br/>hangs first boot on Proxmox]
    D --> F[New-UagUserData<br/>#cloud-config seed]
    E --> F
    F --> G[ssh: pveversion, pvesm status,<br/>storage.cfg, ip -br link, pvesh]
    G --> H[Plan: VMID, storages, NICs, VLAN, SMBIOS]
    H --> I[Preflight: fail closed]
    I -->|any failure| X[Stop. Nothing changed.]
    I -->|-WhatIf| Y[Report the plan. Nothing changed.]
    I -->|ok| J[scp: QCOW2 to stagingDir<br/>skipped if SHA-256 already matches]
    J --> K[scp: seed to snippets, mode 600<br/>digest verified on the node]
    K --> L[ssh: qm create --smbios1 ...<br/>qm set --scsi0 import-from<br/>qm set --ide2 cloudinit --cicustom<br/>qm cloudinit update]
    L --> M[ssh: qm config, assert SMBIOS,<br/>seed and VLAN tag]
    M -->|mismatch| X
    M --> N[ssh: qm start]
    N --> O[Health: qm status, guest agent,<br/>Admin UI TLS from this workstation]
```

The seed is uploaded **before** the VM exists, because cloud-init is read on the first
boot of a never-booted disk. The VLAN tag and the SMBIOS identification are asserted from
`qm config` before anything starts: if either is wrong the deployment stops rather than
booting a gateway onto the wrong network.

### The Proxmox SMBIOS workaround

A generic KVM guest makes UAG take its **AWS** initialisation path, and provisioning
fails. Presenting the OpenShift DMI strings through Proxmox SMBIOS type 1 makes UAG
select its KubeVirt/OpenShift cloud-init path — which is what a NoCloud seed actually
provides:

```ini
smbios1=manufacturer=RedHat,product=OpenShift
```

Verified on the appliance itself: `uag_sysconfig` logs `Detected OpenShift with KVM
hypervisor`, and `/sys/class/dmi/id/sys_vendor` reads `RedHat`. The workaround reaches
UAG's own code, not merely the kernel.

This is a platform-detection workaround for a lab. It does **not** make Proxmox an
OpenShift platform and this project does not claim that it does. It must be in place
before the first boot of a fresh disk; changing it after a failed attempt is not the same
as starting clean. Full detail in [`docs/proxmox-guide.md`](docs/proxmox-guide.md).

---

## Hyper-V: VLAN without touching Hyper-V Manager

```ini
[General]
name=uag-hv-01
deploymentOption=twonic
source=C:\UAGs\euc-unified-access-gateway-26.09.1.0-..._OVF10.vhdx
ds=E:\Hyper-V\Virtual Hard Disks

[HyperV]
switch0=Trunk-Switch
vlan0=100                 ; applied before the first boot, then read back and asserted
switch1=Trunk-Switch
vlan1=200

[Orchestrator]
provider=HyperV
hyperVMode=native         ; native = this tool creates the VM and sets the VLAN
                          ; delegated = Omnissa uagdeployhv.ps1, which sets NO VLAN
```

```powershell
Invoke-UagDeployment -Path .\hyperv-vlan.ini -Wait -AcceptUntested
```

Run it on the Hyper-V host, elevated. Trunk mode (`vlanMode0=trunk`,
`trunkVlanList0=100,200,220-230`, `nativeVlanId0=100`) is also supported, though UAG does
not create tagged interfaces from its INI settings, so access mode is almost always what
you want. See [`docs/hyperv-vlan-guide.md`](docs/hyperv-vlan-guide.md) and
[`examples/hyperv-vlan.ini`](examples/hyperv-vlan.ini).

**The native Hyper-V path has not yet been run against a real Hyper-V host**, which is
why every one of its capabilities is declared `Untested` and `-AcceptUntested` is
required. Use a disposable lab and please report what happens.

---

## Ten appliances from one CSV

One template holds what the appliances share; the CSV holds only what differs.

`examples/batch/appliances.csv`:

```csv
name,vmid,ip0,bridge0,tags
uag-lab-01,911,192.0.2.101,vmbr10,uag;batch;site-a
uag-lab-02,912,192.0.2.102,vmbr10,uag;batch;site-a
...
uag-lab-10,920,192.0.2.110,vmbr11,uag;batch;site-b
```

```powershell
Import-UagApplianceCsv -Path .\examples\batch\appliances.csv `
                       -Template .\examples\batch\template.ini `
                       -OutputDirectory .\examples\batch\generated -Validate -Force
```

```powershell
Invoke-UagBatchDeployment -Path .\examples\batch\generated -WhatIf
```

```powershell
Invoke-UagBatchDeployment -Path .\examples\batch\generated -Mode Parallel -MaxConcurrency 2 -Start
```

Everything that needs you happens once, up front: validate every definition, preflight
every appliance, then ask for the passwords and build every seed. After that the run is
unattended. The image is uploaded once; appliances two to ten find it already staged with
a matching SHA-256 and skip the transfer.

`-Mode Parallel` runs in waves of `-MaxConcurrency`. `-OnError Stop` means *schedule no
further waves* — PowerShell cannot cancel work already dispatched, and the tool says so
rather than pretending otherwise. `-SkipSucceeded` resumes an interrupted batch.

---

## Command reference

| Command | What it is for |
| --- | --- |
| `Import-UagIni` / `Export-UagIni` | Read and write vendor-compatible INI, lossless, comments preserved |
| `Get-UagSetting` / `Set-UagSetting` | Read or change one setting |
| `Merge-UagConfiguration` | Layer project defaults < template < appliance overrides |
| `Get-UagEffectiveConfiguration` | One redacted row per setting, with provenance |
| `Get-UagApplianceSetting` | Every setting in a definition: which kind it is, and who reads it |
| `Get-UagApplianceSettingChoice` | The keys a section defines, so adding one is a choice rather than a spelling test |
| `Set-UagApplianceSetting` | Change settings and write back losslessly, keeping comments and untouched sections |
| `Get-UagProvider` | Per-platform capability matrix and support status |
| `New-UagSettingsJson` | Build settingsJSON with the Omnissa module, in a child process |
| `New-UagUserData` | Build the cloud-init seed |
| `Register-UagImage` / `Get-UagImage` / `Remove-UagImage` | Local image catalog with checksums |
| `Import-UagImage` | Stage an image onto a Proxmox node, nothing else |
| `Save-UagImage` | Fetch an image from a URL, resume an interrupted transfer, verify before keeping it |
| `Get-UagImageSource` | Which Customer Connect page to open, and which file to take for which platform |
| `Register-UagHostKey` | Record a node's SSH host key after showing its fingerprint |
| `New-UagSshTarget` / `Invoke-UagSshCommand` / `Copy-UagFileToTarget` | The SSH/SCP transport, usable directly |
| `Test-UagConfiguration` | Parse report, local validation, platform preflight |
| `Invoke-UagDeployment` | Deploy one appliance, end to end |
| `Invoke-UagBatchDeployment` | Deploy many, sequential or bounded parallel |
| `Import-UagApplianceCsv` | Generate one INI per CSV row from a template |
| `Get-UagSecretProvider` | Which secret vaults this build can read, and whether the tool is here |
| `Unlock-UagSecretVault` / `Lock-UagSecretVault` / `Get-UagSecretVault` | Open one vault for the session, close it, report it |
| `Get-UagSecret` | Resolve one reference to a SecureString. No plain-text switch, by design |
| `Get-UagSecretEntry` | What is in the vault, names only, never a value |
| `Get-UagSecretReference` / `Test-UagSecretReference` | The references an INI declares, and whether they resolve |
| `Export-UagSecretAttachment` | Write a PFX or PEM from the vault into the restricted directory |
| `Test-UagHealth` | VM state, guest agent, Admin UI TLS, what is still unverified |
| `Get-UagDeploymentState` | Redacted history of every run, for retry and reconciliation |
| `Remove-UagDeployment` | Remove exactly what one job created, nothing else |
| `Get-UagLogPath` / `Write-UagLog` / `Protect-UagSecretString` | The audit log, writing to it, and the redactor it uses |

Every command has full help:

```powershell
Get-Help Invoke-UagDeployment -Full
```

---

## Documentation

| Document | Contents |
| --- | --- |
| [docs/quickstart.md](docs/quickstart.md) | First deployment in ten minutes |
| [docs/dependencies.md](docs/dependencies.md) | What you need per platform, and what this project deliberately avoids |
| [docs/architecture.md](docs/architecture.md) | Module layout, provider contract, design decisions |
| [docs/providers.md](docs/providers.md) | Every platform: mechanism, capabilities, limits |
| [docs/ini-reference.md](docs/ini-reference.md) | Every INI key this tool reads, and which it does not |
| [docs/proxmox-standalone.md](docs/proxmox-standalone.md) | **The two scripts that have actually been run end to end.** No module needed |
| [docs/proxmox-guide.md](docs/proxmox-guide.md) | Proxmox step by step through the module, including the manual equivalent |
| [docs/hyperv-vlan-guide.md](docs/hyperv-vlan-guide.md) | Hyper-V VLAN, native vs delegated |
| [docs/gui-guide.md](docs/gui-guide.md) | The desktop interface: five screens, and what it deliberately cannot do |
| [docs/secrets-guide.md](docs/secrets-guide.md) | Vault references instead of passwords, and why an INI may hold one but not the other |
| [docs/image-download.md](docs/image-download.md) | Getting the image: why there is no API, and what is verified before it is kept |
| [docs/lab-validation.md](docs/lab-validation.md) | How to verify a deployment really worked |
| [docs/troubleshooting.md](docs/troubleshooting.md) | Symptoms, causes, fixes |
| [docs/screenshots/README.md](docs/screenshots/README.md) | Which screens to capture, and how |
| [SECURITY.md](SECURITY.md) | Secret handling, threat model, known risks |
| [ROADMAP.md](ROADMAP.md) | What is planned and what is deliberately out of scope |
| [CHANGELOG.md](CHANGELOG.md) | Release history |

---

## Download a release package

```powershell
.\scripts\Build-Release.ps1
```

Produces `dist/UagOrchestrator-<version>.zip` with the module, the desktop interface,
examples, docs, tests and scripts, plus a `SHA256SUMS.txt`. Unzip it anywhere and run
`Start-Uag.ps1`, or `Start-UagGui.ps1` on Windows; no vendor image or vendor script is
included, by design. The build refuses to produce a package that contains one.
Prebuilt packages are attached to the GitHub releases.

## No workstation? Import on the node

For experimental verification it is often easier to drive the import on the Proxmox node
itself. `scripts/proxmox/uag-import.sh` is the same command sequence in one auditable
bash file, with **no dependencies beyond Proxmox VE** — no Python, no PowerShell, no
network access of its own.

```powershell
scp .\scripts\proxmox\uag-import.sh root@pve-lab:/root/
```

```powershell
ssh root@pve-lab "bash /root/uag-import.sh --check"
```

It runs the same preflight, the same `qm` sequence, the same read-back assertion of the
SMBIOS identification and the VLAN tag, and the same refusal to overwrite an existing VM
or an image it did not place. It does **not** build the cloud-init seed — only the Omnissa
module can produce `settingsJSON` — so generate that with `New-UagUserData`, copy it over,
and point the script at it. `--dry-run`, `--check` and `--help` work as you would expect.

## Run the tests

```powershell
.\scripts\Invoke-Tests.ps1
```

454 Pester tests covering INI parsing and vendor quirks, payload construction, secret
redaction and vault references, image download against a real HTTP server, FIPS algorithm
constraints, shell-injection safety against a real POSIX shell, provider planning and
preflight, the full Proxmox deployment sequence against a fake node, Hyper-V VLAN
ordering, CSV fan-out, cleanup scoping, and the desktop interface. **Every one of them
runs against mocks.** They prove the logic; they do not prove the tool works against your
hypervisor. That is what [docs/lab-validation.md](docs/lab-validation.md) is for.

The interface tests build a real window, which WPF will only do in a single-threaded
apartment, so the runner re-launches itself with `-STA`. The KeePass tests build a
throwaway KDBX vault with `keepassxc-cli` and delete it afterwards; they never open a
vault they did not create. Where either tool is missing, those tests skip themselves and
say so rather than quietly passing.

---

## Limitations, stated plainly

- **One path is verified; the rest is not.** `scripts/proxmox/Import-UagProxmox.ps1` has
  been run end to end against Proxmox VE 9.2.2 with UAG 26.09.1 — single NIC, static
  IPv4 — and the result confirmed from the appliance's own exported settings. What that
  covers, and the several things it does not, is listed in
  [docs/proxmox-standalone.md](docs/proxmox-standalone.md#what-is-verified). The
  `UagOrchestrator` module reproduces the same procedure but has **not** been run that
  way. The native Hyper-V provider has never run on a real host. Treat every first run as
  a lab experiment.
- **`settingsJSON` is mandatory on Proxmox.** Without it the appliance hangs on first
  boot instead of coming up unconfigured, so the Omnissa bundle is required rather than
  optional. Measured, not assumed.
- **Proxmox is not supported by Omnissa.** The SMBIOS workaround is deliberate platform
  misidentification for a lab.
- **IPv6 is not available over a cloud-init seed.** No Omnissa cloud-init script sends
  IPv6 addresses, so Proxmox, Nutanix and OpenShift get IPv4 only. vSphere handles all
  address modes through OVF properties.
- **The Omnissa bundle is required on Proxmox.** Only its module can build `settingsJSON`,
  and the OpenShift path this project forces treats that key as mandatory: without it
  `uag_sysconfig` busy-waits for it and first boot never completes. Measured on UAG 26.09.1
  with Proxmox VE 9.2.2. Whether native Hyper-V, which takes a different path, tolerates its
  absence is `Untested`.
- **Multi-NIC on Proxmox and everything on native Hyper-V are `Untested`.**
- **No upgrade path.** Deploy a new appliance; do not reuse an initialised disk.
- **A healthy Admin UI is not a healthy gateway.** The health checks prove the VM runs
  and the Admin UI answers. Nothing here proves an edge service works.
- **No secure deletion.** Thin-provisioned storage, snapshots and backups retain data
  after a cleanup.
- **Runs on a FIPS-enabled host; is not FIPS validated.** Everything hashes with SHA-256
  through the OS-backed API, there is no MD5, SHA-1 or `*Managed` implementation, and TLS
  is left to the OS policy — all asserted by tests. That is not the same as having been
  through a laboratory. The optional KeePassXC provider uses Argon2 and ChaCha20 inside
  its own process, neither of which is FIPS-approved.
- **The desktop interface cannot deploy.** It inspects and validates; creating an
  appliance stays on the command line until a lab run has verified the engine. It is
  Windows only, and nothing on it is required to use the tool.
- **No interface tests against a real platform either.** They build the real screens and
  drive them with real module output, but the module is reading fixtures, not a node.

## Contributing

Lab reports are the most valuable contribution: which platform, which UAG release, what
worked, what did not, with logs redacted. See [CONTRIBUTING.md](CONTRIBUTING.md).

Omnissa, Unified Access Gateway, Horizon and Workspace ONE are trademarks of Omnissa,
LLC. Proxmox is a trademark of Proxmox Server Solutions GmbH. All other product names
belong to their respective owners.
