# Troubleshooting

Start here:

```powershell
Get-Content (Get-UagLogPath) -Tail 60
```

```powershell
Get-UagDeploymentState -Last 5 -Detailed | Select-Object -First 1 -ExpandProperty Stages | Format-Table
```

Everything in the log and the job records is redacted, so both are safe to read and to
share after a quick check for addresses and host names.

---

## Connection and SSH

### `Host key verification failed`

The node's host key is not in your `known_hosts`.

```powershell
Register-UagHostKey -HostName pve-lab
```

Verify the fingerprints against the node console before accepting. Do not work around
this by disabling the check: the seed you are about to upload contains the appliance
passwords.

### `REMOTE HOST IDENTIFICATION HAS CHANGED`

The node's key changed. That is either a reinstall, a replaced node — or someone between
you and it. Confirm out of band *first*, then:

```powershell
Register-UagHostKey -HostName pve-lab -Force
```

### `Permission denied (publickey)`

Public key authentication failed. The tool never offers a password prompt
(`BatchMode=yes`, `NumberOfPasswordPrompts=0`) so a missing key fails fast instead of
hanging.

```powershell
ssh-copy-id root@pve-lab           # or install the key by hand
```

Or point at a specific key:

```ini
[Proxmox]
sshIdentityFile=~/.ssh/id_ed25519
```

### `Could not run 'ssh'. Is the OpenSSH client installed and on PATH?`

```powershell
Add-WindowsCapability -Online -Name OpenSSH.Client~~~~0.0.1.0
```

### `An entry for 'pve-lab' already exists`

An entry exists for the name but you are connecting by a different name or IP. A
`known_hosts` entry for `pve-lab` does not cover `192.0.2.10`. Register the exact name you
put in `sshHost`.

### `did not look like a Proxmox VE node`

`pveversion` did not return a `pve-manager` string. You are connected to the wrong host,
or to a container on it.

### `sudo: a password is required`

`sshUseSudo=true` needs passwordless sudo for `qm`, `pvesm`, `qemu-img`, `install`,
`sha256sum` and `rm`. Either configure that or connect as root.

### Commands time out

```ini
[Proxmox]
sshTimeoutSeconds=600
```

Image upload and conversion use `[Import] uploadTimeoutSeconds` instead, default 3600.

---

## Preflight

### `Storage 'local' does not allow the 'snippets' content type`

The most common first-run failure. Preflight prints the exact command, which preserves
your existing content types:

```text
-> Run on the node, preserving the existing types: pvesm set local --content iso,vztmpl,backup,snippets
```

Also create the directory:

```powershell
ssh root@pve-lab "mkdir -p /var/lib/vz/snippets"
```

### `Storage 'local-lvm' does not allow the 'images' content type`

Wrong storage in `[Proxmox] diskStorage`. The failure message lists what exists on the
node.

### `Bridge 'vmbr10' does not exist`

Create it under **Node → System → Network** with no physical ports for a lab, or correct
`bridge0`. The failure lists the bridges that do exist.

### `VMID 901 is already in use`

This provider never overwrites an existing VM. Choose a free VMID, or:

```ini
[Proxmox]
vmidAuto=true
```

### `A VM named 'uag-lab' already exists` (warning)

Proxmox allows duplicate names; you would end up with two VMs you cannot tell apart. Use a
unique `[General] name`. On **Nutanix** this is more serious: the vendor script *deletes*
an existing VM with the same name and recreates it.

### `has N GB free; the appliance disk needs about 20 GB`

Free space or choose another storage. A UAG disk is around 20 GB and the import copies it.

### `declares 'NewAppliance' as Untested`

The provider path has never been verified against a real platform. In a disposable lab:

```powershell
Invoke-UagDeployment -Path .\x.ini -AcceptUntested
```

Applies to the whole native Hyper-V path, and to Proxmox multi-NIC, VMDK/OVA conversion,
disk resize and VLAN trunking.

### `Could not determine the target platform`

No provider section, or two of them. Be explicit:

```ini
[Orchestrator]
provider=Proxmox
```

vSphere and delegated Hyper-V **must** be named explicitly, because their settings live in
`[General]`, which every file has.

---

## Image staging

### `[Import] source '...' is neither an existing file nor a catalogued image name`

Wrong path, or a catalogue name that was never registered. This project redistributes no
vendor image; download it from Omnissa Customer Connect.

```powershell
Get-UagImage | Format-Table Name, Path, Present
```

### `sha256 mismatch`

The file is not the one you declared. Do not deploy it. Re-download, or correct
`[Import] sha256`.

### `already exists on the node but its SHA-256 differs`

A file of the same name is already in `stagingDir` and is a different image. The provider
will not overwrite an image it did not put there. Remove or rename the remote file, or
point `stagingDir` elsewhere.

### `The uploaded image does not match the local file`

The transfer was corrupted. Re-run; the digest is checked on the node every time.

### `has a backing file`

Only a standalone QCOW2 can be imported; a differencing image would deploy an incomplete
disk. Flatten it:

```bash
qemu-img convert -O qcow2 differencing.qcow2 standalone.qcow2
```

### No `[Import] sha256` supplied (warning)

The digest is then only locally calculated: it detects later changes to the file but does
not prove the file is the one Omnissa published. Add the published digest.

---

## settingsJSON and the vendor bundle

### `No Omnissa vendor module was found`

Set one of these, or skip it:

```ini
[Orchestrator]
vendorBundle=C:\uagdeploy
```

```powershell
$env:UAG_VENDOR_BUNDLE = 'C:\uagdeploy'
Invoke-UagDeployment -Path .\x.ini -VendorModule C:\uagdeploy\uagdeploy.psm1
Invoke-UagDeployment -Path .\x.ini -WithoutSettingsJson     # seed only; hangs first boot on Proxmox
```

### `'<script>.ps1' was not found in '<bundle>'`

Use the bundle that matches your UAG release. An older bundle may not contain the script
for a newer platform at all.

### `The vendor module exited with code 2`

The Omnissa module rejected your INI. Its own error output is printed above the message.
The usual causes:

- `dsComplianceOS=true` without `passwordPolicyMinLen=15` and `passwordPolicyMinClass=4`
- a certificate path that does not exist, or a PEM that is not one-line format
- `SSLcert` and `SSLcert1` both present — only one is allowed

`Test-UagConfiguration` catches the first one before you are asked for passwords.

### `The vendor module did not finish within N seconds`

It was probably waiting for an interactive answer.

```ini
[Orchestrator]
vendorTimeoutSeconds=7200
```

### The seed has no settingsJSON (warning)

Then the appliance gets networking, passwords and system settings only: **no edge
services, no TLS certificates, no authentication methods.** Configure them in the Admin
UI, or deploy again with the vendor bundle.

---

## Deployment

### `qm config` does not report `smbios1` with `product=OpenShift`

The deployment aborts before `qm start`, correctly: UAG would take the wrong
initialisation path. Inspect `qm config 901`, destroy the VM and redeploy. Do not start it.

### `net0 should carry VLAN tag 100 but 'qm config' reports ...`

Same discipline for VLANs. Booting a gateway onto the wrong network segment is worse than
a failed deployment. Check that your Proxmox version accepts `tag=` on the net device, and
that nothing else rewrote the configuration between creation and read-back.

### `VLAN was not applied to 'Network Adapter'` (Hyper-V)

`Set-VMNetworkAdapterVlan` reported success but `Get-VMNetworkAdapterVlan` disagrees. The
appliance is **not** started. Check the Hyper-V module version and whether the switch
supports VLAN tagging at all.

### `VMID 901 now exists on the node`

Something created it between preflight and creation. The provider refuses rather than
overwriting.

### The deployment failed and left resources behind

They are not removed automatically — you should look at them first. The error message
lists them, and:

```powershell
Get-UagDeploymentState -Last 1 -Detailed
Remove-UagDeployment -JobId <prefix> -WhatIf
Remove-UagDeployment -JobId <prefix>
```

---

## After first boot

### The appliance boots but is completely unconfigured

Almost always one of three things:

1. **SMBIOS identification missing.** On the console:
   ```bash
   dmidecode -s system-manufacturer    # expect RedHat
   dmidecode -s system-product-name    # expect OpenShift
   ```
2. **The disk had booted before.** UAG records that first boot has run. Import a fresh
   QCOW2 into a new VM; do not reset firstboot flags.
3. **The seed was not read.**
   ```bash
   ls -l /var/lib/cloud/instances/user-data.txt
   cloud-init status --long
   ```
   If the file is missing, try the singular path, which `uagdeployntnx.ps1` uses:
   ```ini
   [Orchestrator]
   userDataPath=/var/lib/cloud/instance/user-data.txt
   ```

### The Admin UI never answers

```bash
ip -br a            # did the static address apply?
ip route            # is there a default route? (defaultGateway)
ss -lnt             # is anything listening on 9443?
supervisorctl status
wc -c /opt/omnissa/gateway/conf/firstboot_error    # non-zero means provisioning failed
journalctl -b -u uag_sysconfig.service --no-pager
```

Then check from outside: is your workstation on a network that can reach the appliance, and
is the bridge the isolated one you intended?

### The guest agent never answers (warning)

Not fatal. `qemu-guest-agent` may not be running in your UAG release. The Admin UI TLS
probe is the check that matters.

### `firstboot_error` is not empty

Read it. It is the single most useful file when provisioning fails. Redact addresses and
host names before sharing.

### Static IPv6 does not work

It cannot. No Omnissa cloud-init script sends IPv6 addresses, so Proxmox, Nutanix and
OpenShift are IPv4-only through the seed. Configure IPv6 in the Admin UI after first boot,
or use vSphere, whose OVF property path supports all eleven address modes.

---

## Batch runs

### `N of M appliance definitions failed validation`

Nothing was deployed, by design. Fix them, or deploy only the ones that passed:

```powershell
Invoke-UagBatchDeployment -Path .\generated -ContinueOnInvalid
```

### One appliance failed and the rest still ran

In `-Mode Parallel` with `-OnError Stop`, "stop" means *schedule no further waves*.
PowerShell cannot cancel work already dispatched into a wave, so the current wave finishes.
Use `-Mode Sequential` if you need an immediate halt.

### Resuming an interrupted batch

```powershell
Invoke-UagBatchDeployment -Path .\generated -SkipSucceeded -OnError Continue
```

Matching is by appliance name and provider, against the recorded job history.

### The image uploaded more than once

Check that every generated INI shares the same `[Import] source` and `stagingDir`, and
that `reuseIfPresent=true`. The log says `Reusing '<path>' (sha256 matches)` when it works.

---

## CSV generation

### `column(s) that look secret-bearing`

Passwords and keys must not live in a CSV. Appliance passwords are supplied at deployment
time; certificates and backend credentials belong in the template INI.

### `appliance name '...' appears twice`

Names become VM names and file names, so they must be unique.

### `The CSV needs a column holding the appliance name`

Add a `name` or `General.name` column, or pass `-NameColumn`. The error lists the columns
it did find.

### A generated INI is missing template settings

Fixed in v0.3.0. Earlier behaviour wrote added keys under a *second* `[Section]` header,
and because the vendor parser resets a section on its second header, the original keys in
it were lost on re-read. Regenerate with `-Force`, then:

```powershell
(Import-UagIni -Path .\generated\uag-lab-01.ini).Warnings
```

Any "appears more than once" warning means something still re-declares a section.

---

## Still stuck

Collect this, redact it, and open an issue:

```powershell
$PSVersionTable
Get-Module UagOrchestrator | Format-List Name, Version, Path
Get-UagProvider | Format-Table Name, Mode, Status
(Import-UagIni -Path .\my-uag.ini).Warnings
Test-UagConfiguration -Path .\my-uag.ini | Select-Object -ExpandProperty Checks | Format-Table
Get-UagDeploymentState -Last 3 -Detailed
Get-Content (Get-UagLogPath) -Tail 100
```

Plus, from the appliance console if it booted: `cloud-init status --long`,
`supervisorctl status`, `wc -c /opt/omnissa/gateway/conf/firstboot_error`.

Never attach a seed snippet, a `settingsJSON` value, a certificate or a private key.
