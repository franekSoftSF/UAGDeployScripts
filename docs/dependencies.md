# Dependencies

What you actually need, per platform, to run this tool. Check it with:

```powershell
.\scripts\Install-Prerequisites.ps1
```

That script reports every gap and prints the exact command to close it. It installs only
the two PowerShell Gallery modules, and only with `-Install`; it never enables a Windows
feature, because turning on OpenSSH or the Hyper-V role is your decision, not a script's.

---

## The short answer

| | Proxmox VE | vSphere / vCenter | Hyper-V (native) | Hyper-V (delegated) | Nutanix | OpenShift |
| --- | --- | --- | --- | --- | --- | --- |
| PowerShell 7.2+ | **yes** | **yes** | **yes** | **yes** | **yes** | **yes** |
| OpenSSH `ssh` + `scp` | **yes** | no | no | no | no | no |
| Omnissa `uagdeploy` bundle | for settingsJSON | **mandatory** | for settingsJSON | **mandatory** | **mandatory** | **mandatory** |
| Windows PowerShell 5.1 | no | no | **yes** | **yes** | no | no |
| Hyper-V PowerShell module | no | no | **yes** | **yes** | no | no |
| `ovftool` | no | **yes** | no | no | no | no |
| `oc` CLI | no | no | no | no | no | **yes** |
| Must run on the hypervisor host | no | no | **yes** | **yes** | no | no |
| Elevated session | no | no | **yes** | **yes** | no | no |
| UAG image format | **QCOW2** | **OVA** | **VHDX** | **VHDX** | QCOW2 (in Prism) | QCOW2 (volume) |
| Nothing extra on the target | **true** | ovftool reaches vCenter | n/a | n/a | n/a | n/a |

Nothing is vendored and nothing is downloaded at run time. There is no `packages` folder
to audit. See [LICENSE-NOTICE.md](../LICENSE-NOTICE.md).

---

## Shared by every platform

### PowerShell 7.2 or newer, Core edition — enforced, not suggested

**Every script in this project runs on PowerShell 7 only.** This is not a recommendation
that degrades gracefully; it is a hard requirement, enforced in three places so that
running the wrong shell fails immediately and says why:

| Where | Mechanism | What happens on Windows PowerShell 5.1 |
| --- | --- | --- |
| Entry-point scripts | `#Requires -Version 7.2` and `#Requires -PSEdition Core` | the shell refuses before a single line of the script body runs |
| The module | `PowerShellVersion = '7.2'`, `CompatiblePSEditions = @('Core')` in the manifest | `Import-Module` refuses |
| The module root | an explicit version check in `UagOrchestrator.psm1` | a clear error for anyone who dot-sources the `.psm1` past the manifest |

```powershell
winget install --id Microsoft.PowerShell
```

```powershell
pwsh -NoProfile -Command '$PSVersionTable.PSVersion; $PSVersionTable.PSEdition'
```

`PSEdition` must read `Core`. If it reads `Desktop` you are in Windows PowerShell — start
`pwsh`, not `powershell`.

Why 7.2 specifically, rather than "a recent PowerShell":

| Feature | Used for |
| --- | --- |
| `ForEach-Object -Parallel` | bounded-parallel batch deployment; absent in PowerShell 5.1 and 6 |
| `ProcessStartInfo.ArgumentList` | launching `ssh` and `scp` with no local shell quoting at all |
| `Set-StrictMode -Version 3.0` | accessing a missing property throws instead of silently yielding `$null` |
| `$IsWindows` and the Core assembly set | platform branching that works on Linux too |

#### The one deliberate exception

`src/UagOrchestrator/Helpers/Set-HyperVKvp.ps1` runs under **Windows PowerShell 5.1** and
carries no `#Requires` line, because the Hyper-V KVP channel needs full WMI to produce the
instance text `AddKvpItems` requires, correctly escaped for the quotes and backslashes
that fill `settingsJSON`. You never invoke it yourself: the Hyper-V provider launches it
as a child process with `powershell.exe`.

That exception is asserted by `tests/Contract.Tests.ps1`, which also checks that every
other entry point carries both `#Requires` lines, that they sit at the top of the file,
and that the requirement is not repeated in the dot-sourced module files where the
manifest already governs it. One exception, named in a test, so it cannot become two.

### The UAG appliance image

Download from **Omnissa Customer Connect**, under your own entitlement. This project
redistributes no vendor image.

Which variant matters, and it is easy to get wrong:

| Platform | Download | Why |
| --- | --- | --- |
| Proxmox VE | the **QCOW2 for Nutanix and OpenShift** | it is the same disk Proxmox needs |
| Nutanix AHV | the same QCOW2 | from UAG 2606 Nutanix moved from OVA/VMDK to QCOW2 |
| OpenShift | the same QCOW2 | made into a bootable volume in the namespace |
| vSphere | the **`_OVF10.ova`** | the only platform here that uses the OVA |
| Hyper-V | the **`_OVF10.vhdx`** | the only platform here that uses the VHDX |

Catalogue it once so the digest is computed once rather than before every deployment:

```powershell
Register-UagImage -Path C:\UAGs\euc-unified-access-gateway-26.09.1.0-...-system.qcow2 `
                  -Release 26.09.1 -VendorSha256 <digest published by Omnissa>
```

Without `-VendorSha256` the entry is marked *locally calculated, not vendor verified* —
a digest you computed from a file you already have proves only that it has not changed
since.

### The Omnissa uagdeploy bundle — when it is mandatory and when it is not

Download **UAG PowerShell Scripts** from Omnissa Customer Connect and extract it. Then
either:

```ini
[Orchestrator]
vendorBundle=C:\uagdeploy
```

```powershell
$env:UAG_VENDOR_BUNDLE = 'C:\uagdeploy'
```

| Platform | Needed for | Can you skip it? |
| --- | --- | --- |
| Proxmox | building `settingsJSON` | **No** — the forced OpenShift path requires the key; without it first boot hangs (measured, UAG 26.09.1) |
| native Hyper-V | building `settingsJSON` only | `Untested` — a different UAG path, not measured either way |
| vSphere, Nutanix, OpenShift, delegated Hyper-V | the deployment itself | **No** |

Skipping it on a native provider gives you a booting appliance with networking,
passwords and system settings, and **no edge services, no TLS certificates and no
authentication methods** — you configure those in the Admin UI afterwards. That is a
perfectly good way to do a first lab bring-up.

Use the bundle for the **same UAG release** as your image. An older bundle may not even
contain the script for a newer platform.

---

### A secret vault — optional, and only if you use references

Needed only when an INI declares a `[Secrets]` reference. Nothing else in this project
requires either of these, and a deployment that prompts for its passwords needs neither.

**KeePassXC**, for KDBX files — <https://keepassxc.org>:

| | |
| --- | --- |
| Windows | `winget install --id KeePassXCTeam.KeePassXC` |
| macOS | `brew install --cask keepassxc` |
| Debian / Ubuntu | `apt install keepassxc` |
| Fedora / RHEL | `dnf install keepassxc` |

Only `keepassxc-cli` is used, never the graphical application. The Windows installer does
not add itself to `PATH`, so this project also looks in `%ProgramFiles%\KeePassXC` and
`%LOCALAPPDATA%\Programs\KeePassXC`; `Get-UagSecretProvider` reports the path it found.

The library route was considered and rejected: KeePassLib is GPL-2.0, which would make
this module GPL, and KDBX4 needs Argon2 and ChaCha20, neither of which is in the .NET
base class library. See [secrets-guide.md](secrets-guide.md).

**Microsoft.PowerShell.SecretManagement**, for everything else:

```powershell
Install-Module Microsoft.PowerShell.SecretManagement -Scope CurrentUser
Install-Module Microsoft.PowerShell.SecretStore -Scope CurrentUser   # or another extension
```

It is an abstraction over vaults rather than a vault, so this one dependency covers Azure
Key Vault, HashiCorp Vault, 1Password and anything else with an extension. It unlocks its
own vaults, so this project never holds a key for it.

---

## Proxmox VE

The lightest set of requirements of any platform here, deliberately.

### On your workstation

**OpenSSH client.** `ssh`, `scp`, `ssh-keyscan`, `ssh-keygen`. A Windows optional
feature:

```powershell
Add-WindowsCapability -Online -Name OpenSSH.Client~~~~0.0.1.0
```

That is the entire platform-specific dependency list. No Proxmox API token, no
`Proxmox-VE` PowerShell module, no Python, no `libguestfs`.

### On the Proxmox node

Nothing is installed. The provider uses only what Proxmox VE already ships:

| Tool | Used for |
| --- | --- |
| `qm` | create the VM, import the disk, attach the seed, start |
| `pvesm` | enumerate storages, resolve the snippet path |
| `pvesh` | cluster-wide VMID check, allocate a VMID, poll a task |
| `qemu-img` | validate the image, convert a VMDK (untested) |
| `sha256sum` | verify the image and the seed after transfer |
| `install` | create private directories, place files with mode 600 atomically |
| `ip` | enumerate bridges |
| `tar` | extract a VMDK from an OVA (untested) |

Preflight reports any that are missing rather than failing halfway through.

### Node configuration, not software

Three things, and preflight checks all three:

1. **A storage that allows the `images` content type** — `local-lvm` by default.
2. **A directory storage that allows `snippets`** — `local` by default. Usually the one
   thing missing on a fresh install, and preflight prints the exact `pvesm set` command
   for your node, preserving your existing content types.
3. **A bridge** for each NIC. For a lab, one with no physical ports.

### Access

Root SSH by key, or a user with passwordless `sudo` for the tools above
(`[Proxmox] sshUseSudo=true`). Register the host key once:

```powershell
Register-UagHostKey -HostName pve-lab
```

### No workstation at all

If you want to drive the import on the node itself — which is the easiest way to verify
the procedure experimentally — there is a standalone script with **no dependencies beyond
Proxmox VE itself**:

```bash
scripts/proxmox/uag-import.sh --check
```

Copy it and a seed file to the node and that is all it needs: no Python, no PowerShell,
no network access of its own. See [proxmox-guide.md](proxmox-guide.md).

---

## VMware vSphere / vCenter

### On your workstation

**`ovftool`** — VMware OVF Tool. The vendor script invokes it, and looks for it at:

| Platform | Path the vendor script expects |
| --- | --- |
| Windows | `C:\Program Files\VMware\VMware OVF Tool\ovftool.exe` |
| Linux, macOS | `/usr/bin/ovftool` |

Download it from Broadcom (it ships with some VMware products and is also a standalone
download). Install it at that path, or make sure `ovftool` is on `PATH`.

```powershell
ovftool --version
```

**The Omnissa bundle is mandatory** here: `uagdeploy.ps1` performs the deployment.

**PowerCLI is *not* required.** The vendor vSphere path is ovftool, not PowerCLI, so this
project does not need it either. If you have it installed it is simply unused.

### On vCenter

- **vCenter is mandatory.** The vendor scripts do not deploy to a standalone ESXi host.
- A datastore with room for the appliance disk.
- The port groups named in `netInternet`, `netManagementNetwork`, `netBackendNetwork`.
- An account that can create and power on a VM in the target cluster or host.

### The password

Write `PASSWORD` in upper case inside the `target` string and the vendor script
**prompts** instead of keeping the vCenter password in the file:

```ini
target=vi://administrator@vsphere.local:PASSWORD@vcenter.example.com/DC1/host/esx1
```

Do that. It is the single most useful habit on this platform.

### VLAN

A property of the vSphere port group, so there is nothing for this tool to set. Pick the
right port group in `netInternet` and the VLAN comes with it.

---

## Microsoft Hyper-V

The heaviest requirements, because Hyper-V has no remote API path here: the deployment
runs **on the host**.

### Where it runs

| Requirement | Why |
| --- | --- |
| **On the Hyper-V host itself** | `New-VM`, `Set-VMNetworkAdapterVlan` and the KVP channel are all local |
| **An elevated session** | creating a VM and writing KVPs both need administrator |

The provider checks both and refuses clearly rather than failing halfway.

### Software

**Hyper-V PowerShell module:**

```powershell
Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V-Management-PowerShell
```

**Windows PowerShell 5.1** — already present on every Windows host, at
`%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe`.

This one deserves an explanation, because it looks like an odd requirement for a
PowerShell 7 module. The UAG settings travel over the Hyper-V data exchange channel as
Key-Value Pairs, written with
`Msvm_VirtualSystemManagementService.AddKvpItems`. That method's `DataItems` argument
takes each item as a WMI instance in **text** form. Windows PowerShell produces that text
correctly with `[WMIClass]...CreateInstance()` and `PSBase.GetText(1)`, which escapes
embedded quotes and backslashes properly — and `settingsJSON` is full of both. Building
that text by hand would be a silent-corruption bug waiting to happen, so the KVP write
happens in a small Windows PowerShell 5.1 helper
(`src/UagOrchestrator/Helpers/Set-HyperVKvp.ps1`) launched as a child process.

### Host configuration

- A **virtual switch** per NIC. Both NICs may be the same trunked switch; the VLAN tag is
  what separates them.
- Room in the VHDX folder: each appliance gets a **full copy** of the image, since there
  is no shared parent disk.
- **Generation 1.** The UAG VHDX boots through BIOS. Preflight fails on Generation 2
  rather than creating a VM that cannot boot.

### VLAN

This is the reason the native Hyper-V provider exists: `uagdeployhv.ps1` sets **no VLAN
on any adapter**. See [hyperv-vlan-guide.md](hyperv-vlan-guide.md).

```ini
[HyperV]
switch0=Trunk-Switch
vlan0=100
```

```ini
[Orchestrator]
hyperVMode=native      ; sets the VLAN before first boot
# hyperVMode=delegated ; Omnissa script, no VLAN at all
```

The native path has **never run on a real Hyper-V host**, so every capability is declared
`Untested` and `-AcceptUntested` is required.

---

## Nutanix AHV

### On your workstation

**The Omnissa bundle is mandatory**: `uagdeployntnx.ps1` performs the deployment against
the Prism Central v4 API. Nothing else — no Nutanix SDK, no `acli`.

### On Nutanix

Minimum versions, from the Omnissa guide:

| Component | Minimum |
| --- | --- |
| Prism Central | 2024.3 |
| AOS | 7.0 |
| AHV | 10.0 |

Plus:

- the **QCOW2 uploaded to Prism Central as an image**. `[Nutanix] image` is its *name*
  there, not a local path.
- the subnets named in `subnet0`, `subnet1`, `subnet2`.
- a Prism Central account that can create a VM on the target cluster.

### Two things to know

An untrusted Prism certificate needs the vendor flag:

```powershell
Invoke-UagDeployment -Path .\nutanix.ini -VendorArgument '-noSSLVerify'
```

And: **the vendor script deletes an existing VM with the same name and recreates it.**
This project warns about a duplicate name during preflight. Heed that warning.

---

## Red Hat OpenShift

### On your workstation

**The `oc` CLI**, on `PATH`:

```powershell
oc version
```

Download the Windows client from the Red Hat Customer Portal, extract it, and put `oc` in
a directory on `PATH`.

**The Omnissa bundle is mandatory**: `uagdeployopenshift.ps1` performs the deployment.

### On the cluster

- the target **namespace** exists;
- a supported **StorageClass** at cluster level;
- the **bootable volume** already created in that namespace from the UAG QCOW2
  (`[OpenShift] volume` is its name);
- the **NetworkAttachmentDefinition** named in `nadName0`, in the target namespace or in
  `default` as a fallback;
- any **NetworkPolicy** resources you reference, in the target namespace;
- enough CPU, memory and storage: minimum 2 vCPU, 4 GB RAM, 20 GB disk;
- an account or service account with the RBAC to create those resources.

Prefer `bearerToken` over a username and password.

Note that Omnissa ships OpenShift support as **Limited Availability**, granted per
customer.

---

## Development and testing only

Needed to run the test suite or CI, never to deploy:

| Module | Install | Used by |
| --- | --- | --- |
| **Pester 5** | `Install-Module Pester -MinimumVersion 5.0 -Scope CurrentUser -Force` | `scripts/Invoke-Tests.ps1` |
| **PSScriptAnalyzer** | `Install-Module PSScriptAnalyzer -Scope CurrentUser -Force` | `-Analyze`, CI |

```powershell
.\scripts\Install-Prerequisites.ps1 -Install
```

A POSIX `sh` is used by one test, which runs each shell-quoted value through a real shell
and asserts it survives unchanged. Git for Windows provides one; without it that single
test skips.

---

## What this project deliberately does not depend on

| Not used | Why |
| --- | --- |
| Proxmox API tokens or an API PowerShell module | `ssh` plus `scp` covers the whole workflow, with one credential type and no extra attack surface |
| VMware PowerCLI | the vendor vSphere path is ovftool; PowerCLI would be a second way to do the same thing |
| A Nutanix or OpenShift SDK | the vendor scripts already implement those APIs, and they track each UAG release |
| Python | the v0.2.2 `deploy.py` is kept in `legacy/` for reference; nothing current needs it |
| Any vendored library or NuGet package | nothing to audit, nothing to keep up to date, nothing whose licence has to be cleared |
| A KeePassLib build | planned for v0.4, and its licence is the open question listed in [ROADMAP.md](../ROADMAP.md) |

---

## Minimum viable setup for the three platforms you are testing

The shortest path to having all three ready.

### Once, on the workstation

```powershell
# PowerShell 7
winget install --id Microsoft.PowerShell

# OpenSSH client, for Proxmox (elevated)
Add-WindowsCapability -Online -Name OpenSSH.Client~~~~0.0.1.0

# Test tooling
Install-Module Pester -MinimumVersion 5.0 -Scope CurrentUser -Force
Install-Module PSScriptAnalyzer -Scope CurrentUser -Force
```

Then extract the Omnissa bundle and point the tool at it:

```powershell
$env:UAG_VENDOR_BUNDLE = 'C:\uagdeploy'
```

Download three image variants: the **QCOW2** (Proxmox), the **OVA** (vSphere) and the
**VHDX** (Hyper-V), and catalogue each one with `Register-UagImage`.

### Per platform

```powershell
# Proxmox: register the node key, and enable snippets on the node
Register-UagHostKey -HostName pve-lab
Test-UagConfiguration -Path .\examples\proxmox-single.ini      # prints the pvesm command if needed
```

```powershell
# vSphere: install ovftool, then validate offline
ovftool --version
Test-UagConfiguration -Path .\examples\vsphere.ini -Local
```

```powershell
# Hyper-V: on the host, elevated
Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V-Management-PowerShell
Test-UagConfiguration -Path .\examples\hyperv-vlan.ini -Local -AcceptUntested
```

### Then confirm the whole picture

```powershell
.\scripts\Install-Prerequisites.ps1
.\Start-Uag.ps1
```

Both report every gap with the command to close it. When they are clean, start with the
dry runs in [lab-validation.md](lab-validation.md) — and please record what happens, since
none of these three paths has been verified end to end against a real platform yet.
