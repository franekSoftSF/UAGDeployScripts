# Lab validation

Everything in this repository is tested against mocks. 224 Pester tests prove the logic,
the command sequences and the safety rules. **None of them proves the tool works against
your hypervisor.** This document is how you find that out.

Please report what you find — see [CONTRIBUTING.md](../CONTRIBUTING.md). A lab report is
the most valuable contribution this project can receive, including a negative one.

---

## What "verified" means here

Three different claims, routinely conflated, kept separate throughout this project:

| Claim | How it is established | What the tool reports |
| --- | --- | --- |
| **The VM runs** | hypervisor state | `VmRunning` |
| **UAG provisioned** | appliance console or SSH | `ProvisioningDone` → always `Unverified` |
| **The gateway works** | a real client through the edge service | nothing here can report it |

The tool never claims the second or third. When `Test-UagHealth` says
`ProvisioningDone  Unverified`, that is not a defect — it is the honest answer, and it
tells you to come here.

---

## Before you start

- A **disposable, isolated** lab. Not a network with production traffic on it.
- Lab-only passwords. Rotate them afterwards.
- A VMID and IP you have confirmed are free.
- A fresh, never-booted QCOW2 for each attempt. UAG records that first boot has run, and
  retrying on an initialised disk does not test the same thing.

---

## Stage 1 — the tool's own checks

```powershell
Test-UagConfiguration -Path .\my-uag.ini
```

Record: how many checks, how many failed, how many warned, and whether any remedy text
was wrong or unhelpful.

```powershell
Invoke-UagDeployment -Path .\my-uag.ini -WhatIf
```

Then **confirm the dry run really changed nothing**, which is the claim most worth
checking independently:

```powershell
ssh root@pve-lab "qm list; ls -la /root/uag-images/ /var/lib/vz/snippets/"
```

No new VMID, no new image, no new snippet. If anything appeared, that is a bug worth
reporting immediately.

---

## Stage 2 — deploy, and stop before the first boot

```powershell
Invoke-UagDeployment -Path .\my-uag.ini
```

Without `-Start` the VM is left stopped on purpose. Check the three things that must be
right on the first boot of a never-booted disk:

```powershell
ssh root@pve-lab "qm config 901"
```

```text
smbios1: manufacturer=RedHat,product=OpenShift     <- platform identification
ide2: local-lvm:vm-901-cloudinit,media=cdrom       <- cloud-init drive present
cicustom: user=local:snippets/uag-901.yaml         <- the seed is referenced
net0: virtio=...,bridge=vmbr10,tag=100             <- the VLAN tag, if you set one
scsi0: local-lvm:vm-901-disk-0,size=20G            <- the imported disk
boot: order=scsi0
```

Check the seed is private, and do **not** print it — it holds the appliance passwords in
clear text:

```powershell
ssh root@pve-lab "ls -l /var/lib/vz/snippets/uag-901.yaml; head -c 13 /var/lib/vz/snippets/uag-901.yaml; echo; wc -l /var/lib/vz/snippets/uag-901.yaml"
```

Expect mode `-rw-------`, the first 13 characters `#cloud-config`, and a line count that
looks like the key count the tool reported.

---

## Stage 3 — first boot

```powershell
ssh root@pve-lab "qm start 901"
```

Open the console in the Proxmox UI and watch. First boot takes a few minutes: the
appliance installs its bundled cloud-init package, reads the seed, applies the settings
and then disables cloud-init.

### Platform detection — the thing that decides everything

Log in at the console as root and run:

```bash
systemd-detect-virt
dmidecode -s system-manufacturer
dmidecode -s system-product-name
dmesg | grep -i openshift
```

Expected: `kvm`, `RedHat`, `OpenShift`, and a kernel DMI line containing
`RedHat OpenShift`.

If `dmidecode` does not report those, the SMBIOS setting did not reach the VM and UAG took
the wrong initialisation path. Stop; do not debug further. Destroy the VM and redeploy
from a fresh QCOW2 with the setting in place.

**Reporting `RedHat`/`OpenShift` is not proof of successful provisioning.** It only means
UAG was given the chance to take the right path.

### Did cloud-init actually consume the seed

```bash
rpm -q cloud-init
cloud-init status --long
ls -l /var/lib/cloud/instances/user-data.txt
```

Expected: cloud-init installed, status reporting done or disabled by marker after a
successful run.

If the key/value file is missing, the seed was not read. Check `[Orchestrator]
userDataPath`: this project defaults to the **plural** `/var/lib/cloud/instances/...`
because that is what `uagdeployopenshift.ps1` uses and what this project verified, while
`uagdeployntnx.ps1` uses the singular `/var/lib/cloud/instance/...`. If your UAG release
wants the singular form, set it and report that — it is exactly the kind of thing worth
knowing.

### Did UAG apply the settings

```bash
ip -br a
ip route
systemctl --failed --no-pager
supervisorctl status
ls -l /opt/omnissa/root/conf/firstboot.flag
wc -c /opt/omnissa/gateway/conf/firstboot_error
ss -lnt
```

Expected: the static IPv4 you configured, a default route, no failed units, the admin and
esmanager processes running, the firstboot flag present and `firstboot_error` **empty**
(zero bytes).

A non-empty `firstboot_error` is the single most useful file when provisioning fails.
Read it. Redact addresses and host names before sharing it.

On a first boot you may see `logrotate` and `systemd-firstboot` errors that are absent
after a reboot. That was observed in this project's lab run and did not prevent
provisioning.

---

## Stage 4 — the Admin UI

```powershell
Test-UagHealth -Path .\my-uag.ini
```

Then from an authorised client on the lab network open:

```
https://<ip0>:9443/admin/
```

**Verify the certificate identity before entering credentials.** A freshly deployed UAG
presents a self-signed certificate; `Test-UagHealth` prints its subject and expiry so you
can compare.

Log in with the Admin UI password you supplied. Check that what you put in the INI is
actually there: hostname, DNS, routes, and — if you used a vendor bundle — the edge
services, certificates and authentication methods from `settingsJSON`.

A disabled health status with no edge services configured is normal. It is not proof of a
healthy production gateway.

---

## Stage 5 — persistence across reboot

Settings that do not survive a reboot are not applied, merely present.

```bash
reboot
```

After the appliance comes back, from the console:

```bash
hostname
uptime
ip -br a
ip route
systemctl --failed --no-pager
supervisorctl status
cloud-init status --long
ss -lnt
```

From the node:

```powershell
ssh root@pve-lab "qm status 901; qm agent 901 ping; qm agent 901 network-get-interfaces"
```

Then log in to the Admin UI again. Expect: the same static IPv4, no failed units,
cloud-init still disabled, services running.

**Do not re-enable cloud-init and do not reset the firstboot flags** to retry anything.
Deploy a new appliance from a fresh QCOW2 instead.

---

## Stage 6 — VLAN, if you configured one

### Proxmox

```powershell
ssh root@pve-lab "qm config 901 | grep '^net0:'"
```

The tag must be there — the deployment would have aborted otherwise. What the tool cannot
verify is the physical side, so check it from the appliance:

```bash
ping -c 3 <default gateway on that VLAN>
ping -c 3 <something else on that VLAN>
```

If the tag is right and traffic does not flow, the uplink behind the bridge is not
carrying that VLAN.

### Hyper-V

```powershell
Get-VM -Name uag-hv-01 | Get-VMNetworkAdapter | Get-VMNetworkAdapterVlan |
    Format-Table ParentAdapter, OperationMode, AccessVlanId, NativeVlanId
```

Expect `OperationMode = Access` and your `AccessVlanId` on each adapter. This is the first
thing to confirm on a real Hyper-V host, because the entire native provider exists for it.

---

## Stage 7 — many appliances

```powershell
Invoke-UagBatchDeployment -Path .\generated -Mode Sequential -Start
```

Start with `Sequential` and two or three appliances, not ten in parallel. Record:

- was the image uploaded once and reused? (the log says `Reusing ... (sha256 matches)`)
- did a failure part way through stop scheduling, and did already-dispatched work finish
  as documented?
- did `-SkipSucceeded` correctly skip the ones that worked on a re-run?
- what did `Get-UagDeploymentState` show afterwards?

Then try `-Mode Parallel -MaxConcurrency 2`. Watch node storage I/O: concurrent disk
imports are the bottleneck, and that is why the default is 2.

---

## Stage 8 — cleanup, and its scope

```powershell
Get-UagDeploymentState | Format-Table StartedAt, Appliance, Vmid, Status
Remove-UagDeployment -JobId <prefix> -WhatIf
Remove-UagDeployment -JobId <prefix>
```

Then verify the scope — the claim worth checking independently:

```powershell
ssh root@pve-lab "qm list; ls -la /var/lib/vz/snippets/ /root/uag-images/"
```

Expected: the job's VM and snippet gone; **every other VM untouched**; the staged image
still there, because it is shared.

`qm destroy --purge` removes the VM's disks, but thin-provisioned storage, snapshots and
backups can retain the data. This is not secure erasure.

---

## Afterwards

- Rotate the lab passwords you used.
- Remove redundant copies of the seed snippet and any cloud-init caches.
- Treat appliance logs as sensitive; redact before sharing.
- Do not publish vendor binaries, vendor modules, credentials or real configuration.

---

## Reporting template

```text
Platform:        Proxmox VE 9.2.2 / Hyper-V Server 2022 / ...
UAG release:     26.09.1, image euc-unified-access-gateway-26.09.1.0-...-system.qcow2
Vendor bundle:   uagdeploy-26.09.1.0-... / not used
Orchestrator:    v0.3.0
Workstation:     Windows 11, PowerShell 7.4.x

INI:             onenic / twonic, STATICV4 or DHCPV4, VLAN <id> or none,
                 settingsJSON used or -WithoutSettingsJson

Stage 1 validation and dry run:   pass / fail + what
Stage 2 config read-back:         pass / fail + what
Stage 3 first boot:               pass / fail
    systemd-detect-virt:          kvm
    dmidecode manufacturer:       RedHat
    dmidecode product:            OpenShift
    cloud-init status:            ...
    firstboot_error size:         0 bytes
Stage 4 Admin UI:                 reachable / not
Stage 5 reboot persistence:       pass / fail
Stage 6 VLAN:                     tag in force / traffic flows
Stage 7 batch:                    N appliances, mode, image reused yes/no
Stage 8 cleanup scope:            only the job's resources removed yes/no

Unexpected behaviour:
Error messages that were wrong or unhelpful:
Documentation that was wrong or missing:
```

Redact addresses, host names, certificates and anything secret before you post it.
