# Quickstart

> This page deploys with the **`UagOrchestrator` module**, which has not been run against
> a real node. The path that has is the pair of standalone scripts in `scripts/proxmox/`
> - see **[proxmox-standalone.md](proxmox-standalone.md)**. Start there if you want a
> working appliance; come back here for batches, state tracking and the other platforms.

Ten minutes from clone to a deployed appliance, on Proxmox VE. For the reasoning behind
each step see [proxmox-guide.md](proxmox-guide.md).

Full per-platform dependency matrix: [dependencies.md](dependencies.md).

## 0. What you need

> **PowerShell 7.2 or newer, every time.** Every script here refuses to run under Windows
> PowerShell 5.1 — `#Requires` stops it before the first line executes. Start `pwsh`, not
> `powershell`. Check with `$PSVersionTable.PSEdition`; it must read `Core`.

- **Workstation:** Windows with PowerShell 7.2+ and the OpenSSH client (`ssh`, `scp`)
- **Node:** Proxmox VE 8 or 9, reachable by SSH key as root
- **Image:** the UAG QCOW2 published for Nutanix and OpenShift, from Omnissa Customer
  Connect
- **Optional:** the Omnissa *UAG PowerShell Scripts* bundle, extracted. Without it you can
  still deploy, but with no edge services, certificates or authentication methods

## 1. Clone and check

```powershell
git clone https://github.com/franekSoftSF/uag-proxmox.git
cd uag-proxmox
.\Start-Uag.ps1
```

`Start-Uag.ps1` checks the PowerShell version, finds `ssh` and `scp`, reports whether
Pester and a vendor bundle are present, imports the module and prints the next step.

## 2. Install the OpenSSH client, if it is missing

```powershell
Add-WindowsCapability -Online -Name OpenSSH.Client~~~~0.0.1.0
```

## 3. Record the node's host key

```powershell
Register-UagHostKey -HostName pve-lab
```

Compare the fingerprints with the node before accepting:

```powershell
ssh pve-lab "for f in /etc/ssh/ssh_host_*_key.pub; do ssh-keygen -lf `$f; done"
```

## 4. Enable snippets on the node

Check the current content types, then add `snippets` to the existing list:

```powershell
ssh root@pve-lab "cat /etc/pve/storage.cfg"
```

```powershell
ssh root@pve-lab "pvesm set local --content iso,vztmpl,backup,snippets && mkdir -p /var/lib/vz/snippets"
```

Use **your** list, not that one. Step 7 prints the exact command for your node if you
skip this.

## 5. Catalogue the image

```powershell
Register-UagImage -Path C:\UAGs\euc-unified-access-gateway-26.09.1.0-00000000000-system.qcow2 -Release 26.09.1
```

Add `-VendorSha256 <digest>` if Omnissa published one — without it the checksum is only
locally calculated.

## 6. Write your INI file

```powershell
Copy-Item .\examples\proxmox-single.ini .\my-uag.ini
notepad .\my-uag.ini
```

Change at least: `name`, `ip0`, `netmask0`, `defaultGateway`, `DNS`, `[Proxmox] sshHost`,
`vmid`, `bridge0`, `[Import] source`.

Keep `my-uag.ini` out of version control. `.gitignore` already excludes `*.ini` except the
examples.

## 7. Validate

```powershell
Test-UagConfiguration -Path .\my-uag.ini
```

Fix every `FAIL`. Read every `warn`.

## 8. Dry run

```powershell
Invoke-UagDeployment -Path .\my-uag.ini -WhatIf
```

Nothing is changed. Check the plan, especially `SMBIOS type 1`, the `cicustom` line and
the `net0` line.

## 9. Deploy

```powershell
Invoke-UagDeployment -Path .\my-uag.ini -Start -Wait
```

You are prompted for the appliance root password and the Admin UI password. If a vendor
bundle is configured, the Omnissa module may prompt for edge-service secrets. After that
it is unattended.

**There is no "without a vendor bundle" on Proxmox.** The OpenShift path UAG takes there
treats `settingsJSON` as mandatory, and only the Omnissa module can build it. Deploy
without it and `uag_sysconfig` spins on `openshiftenv -k settingsJSON` at 100% CPU and
never finishes first boot: no static address, no password, no `uag_supervisord`. The
appliance answers on DHCP and looks half-configured, but it is stuck, and the seed is
read once so the key cannot be supplied afterwards.

`-WithoutSettingsJson` exists to inspect what a seed would contain. It does not produce a
working appliance. This was measured on a real appliance; earlier versions of this
document said otherwise and were wrong.

## 10. Verify

```powershell
Test-UagHealth -Path .\my-uag.ini
```

Then open `https://<ip0>:9443/admin/` from an authorised client on the lab network.
Verify the certificate identity before entering credentials.

A reachable Admin UI is not a healthy gateway. Finish with
[lab-validation.md](lab-validation.md).

---

## Ten appliances

```powershell
Import-UagApplianceCsv -Path .\examples\batch\appliances.csv `
                       -Template .\examples\batch\template.ini `
                       -OutputDirectory .\generated -Validate -Force
```

```powershell
Invoke-UagBatchDeployment -Path .\generated -WhatIf
```

```powershell
Invoke-UagBatchDeployment -Path .\generated -Mode Parallel -MaxConcurrency 2 -Start
```

Edit `template.ini` for what they share and `appliances.csv` for what differs. The image
uploads once.

---

## Hyper-V with VLAN

Run on the Hyper-V host, elevated:

```powershell
Copy-Item .\examples\hyperv-vlan.ini .\my-hv.ini
notepad .\my-hv.ini
```

```powershell
Invoke-UagDeployment -Path .\my-hv.ini -WhatIf -AcceptUntested
```

```powershell
Invoke-UagDeployment -Path .\my-hv.ini -Wait -AcceptUntested
```

`-AcceptUntested` is required: this path has never run on a real host. See
[hyperv-vlan-guide.md](hyperv-vlan-guide.md).

---

## Delegated platforms

vSphere, Nutanix and OpenShift need the Omnissa bundle, because the vendor script does the
deployment.

```powershell
Test-UagConfiguration -Path .\examples\nutanix.ini   # local validation; nothing contacted
Invoke-UagDeployment  -Path .\examples\nutanix.ini   # hands over to uagdeployntnx.ps1
```

See [providers.md](providers.md) for what each one needs in its section.

---

## Where things are kept

| What | Where | Override |
| --- | --- | --- |
| Audit log | `%LOCALAPPDATA%\UagOrchestrator\logs\uag-<date>.log` | `UAG_ORCHESTRATOR_HOME` |
| Job records | `%LOCALAPPDATA%\UagOrchestrator\state\*.json` | same |
| Image catalogue | `%LOCALAPPDATA%\UagOrchestrator\images.json` | same |

```powershell
Get-Content (Get-UagLogPath) -Tail 40
```

Everything there is redacted. Nothing there is a secret.

## Common first-run failures

| Symptom | Cause | Fix |
| --- | --- | --- |
| `Host key verification failed` | the node's key is not recorded | `Register-UagHostKey -HostName <node>` |
| `storage:snippets ... does not allow 'snippets'` | content type missing | run the `pvesm set` command preflight prints |
| `Permission denied (publickey)` | your key is not on the node | install it, or pass `sshIdentityFile` |
| `No Omnissa vendor module was found` | no bundle configured | set `[Orchestrator] vendorBundle`. On Proxmox there is no alternative: the appliance will not boot without `settingsJSON` |
| `VMID 901 is already in use` | collision | choose another, or `vmidAuto=true` |
| `declares 'NewAppliance' as Untested` | unverified provider path | `-AcceptUntested`, in a lab |
| appliance boots but is unconfigured | SMBIOS wrong, or the disk had booted before | check `qm config`, redeploy from a fresh QCOW2 |

More in [troubleshooting.md](troubleshooting.md).
