# Deploying UAG on Proxmox VE

> This guide uses the **`UagOrchestrator` module**, which reproduces the procedure below
> but has not been run against a real node. For the two standalone scripts that have, see
> **[proxmox-standalone.md](proxmox-standalone.md)**. Part 1 here is worth reading either
> way: it is why the SMBIOS setting is the whole story.

> **Experimental. Lab only.** Proxmox VE is not a platform Omnissa lists as supported for
> Unified Access Gateway. Everything below is independent community work. Do not point it
> at an Internet-facing or production gateway, and check your vendor licensing and
> support terms first.

The whole procedure runs over `ssh` and `scp`. There is no Proxmox API token, no agent on
the node, and nothing left behind except the image you asked to stage and the seed
snippet.

---

## Part 1 — Why the SMBIOS setting is the whole story

The first lab attempt on generic KVM failed, and the reason is worth understanding before
you run anything.

UAG decides *how* to initialise from what the platform tells it about itself. On a generic
KVM guest it selected its **AWS** initialisation path, went looking for an EC2 metadata
service, and never read the NoCloud seed sitting on the cloud-init drive. The appliance
booted; it was simply unconfigured.

The successful run used a fresh QCOW2 and deliberately supplied the **OpenShift** DMI
identification through Proxmox SMBIOS type 1:

| SMBIOS type 1 field | Value |
| --- | --- |
| Manufacturer | `RedHat` |
| Product | `OpenShift` |

UAG then selected its KubeVirt/OpenShift path — which expects exactly what Proxmox
provides: a QCOW2 disk and a NoCloud cloud-init seed. It installed its bundled cloud-init
package, read the seed, applied the settings and disabled cloud-init afterwards.

```mermaid
flowchart TD
    A[Proxmox KVM VM] --> B{SMBIOS type 1}
    B -->|generic KVM| C[UAG picks its AWS path]
    C --> D[looks for EC2 metadata]
    D --> E[seed never read<br/>appliance unconfigured]
    B -->|RedHat / OpenShift| F[UAG picks its KubeVirt path]
    F --> G[installs bundled cloud-init]
    G --> H[reads the NoCloud seed on /dev/sr0]
    H --> I[applies the UAG settings]
    I --> J[disables cloud-init, sets firstboot flag]
```

Three things follow, and they are not negotiable:

1. **It must be set before the first boot of a never-booted disk.** UAG records that it
   has run. Setting SMBIOS after a failed attempt is not the same as starting clean —
   import a fresh QCOW2 into a new VM.
2. **This is platform misidentification for a lab.** It does not make Proxmox an
   OpenShift platform, it is not an OpenShift installation, and this project does not
   claim either.
3. **It is why this provider exists at all.** Without it there is no automated path.

The provider sets it by default, reads `qm config` back afterwards, and **aborts before
`qm start`** if it is not there.

---

## Part 2 — Prepare the node

Once per node. Run as root on the Proxmox shell.

```powershell
ssh root@pve-lab "pveversion; python3 --version; pvesm status; qm list; free -h; ip -br link"
```

### The one thing that usually blocks a first run

The seed is delivered as a Proxmox **snippet**, so a directory storage has to allow the
`snippets` content type. Most installations do not, out of the box.

Check what `local` currently allows:

```powershell
ssh root@pve-lab "cat /etc/pve/storage.cfg"
```

Then add `snippets` **while preserving the existing types**. If `local` currently declares
`iso,vztmpl,backup`:

```powershell
ssh root@pve-lab "pvesm set local --content iso,vztmpl,backup,snippets && mkdir -p /var/lib/vz/snippets"
```

Do not copy that command blindly — use your own list. You do not have to work this out
yourself either: preflight prints the exact command for your node.

```text
[FAIL] storage:snippets         Storage 'local' does not allow the 'snippets' content type (declares: iso, vztmpl, backup).
       -> Run on the node, preserving the existing types: pvesm set local --content iso,vztmpl,backup,snippets
```

### An isolated bridge

For a lab, create a bridge with no physical ports and no uplink under
**Node → System → Network**, for example `vmbr10`. Do not change the management bridge.

```powershell
ssh root@pve-lab "ip link show vmbr10"
```

### Record the host key

```powershell
Register-UagHostKey -HostName pve-lab
```

Verify the fingerprints it prints against the node console before accepting. This is what
stops a man-in-the-middle on the management network from reading an appliance password out
of the seed you are about to upload:

```powershell
ssh pve-lab "for f in /etc/ssh/ssh_host_*_key.pub; do ssh-keygen -lf `$f; done"
```

---

## Part 3 — Get the image

Download the UAG **QCOW2 published for Nutanix and OpenShift** from Omnissa Customer
Connect. It is the same disk Proxmox needs. This project redistributes no vendor image.

Catalogue it once so the checksum is computed once rather than before every deployment:

```powershell
Register-UagImage -Path C:\UAGs\euc-unified-access-gateway-26.09.1.0-00000000000-system.qcow2 -Release 26.09.1 -VendorSha256 <digest from Omnissa>
```

```powershell
Get-UagImage | Format-Table Name, Release, Format, SizeGb, VendorVerified, Present
```

Without `-VendorSha256` the entry is marked *locally calculated, not vendor verified*,
because a digest you computed yourself from a file you already have proves only that the
file has not changed since.

Afterwards `[Import] source` may be the catalogue name instead of a path.

---

## Part 4 — Write the INI file

Start from [`examples/proxmox-single.ini`](../examples/proxmox-single.ini). The minimum
that actually deploys:

```ini
[General]
name=uag-lab
deploymentOption=onenic
ipMode0=STATICV4
ip0=192.0.2.20
netmask0=255.255.255.0
defaultGateway=192.0.2.1
DNS=192.0.2.53
sshEnabled=false
sshPasswordAccessEnabled=false
adminPasswordPolicyMinLen=14

[Proxmox]
sshHost=pve-lab
vmid=901
diskStorage=local-lvm
snippetStorage=local
bridge0=vmbr10
smbios1=manufacturer=RedHat,product=OpenShift

[Import]
source=C:\UAGs\euc-unified-access-gateway-26.09.1.0-00000000000-system.qcow2
sha256=<digest from Omnissa>
stagingDir=/root/uag-images

[Orchestrator]
provider=Proxmox
vendorBundle=C:\uagdeploy
```

`vendorBundle` is **not** optional on Proxmox. Measured on UAG 26.09.1 against Proxmox VE
9.2.2: with no `settingsJSON` key in the seed, `uag_sysconfig` spins on
`openshiftenv -k settingsJSON` at 100% CPU and never finishes first boot. It never applies
the networking or passwords that *are* in the seed, and never enables `uag_supervisord`, so
the appliance answers on DHCP, calls itself `localhost`, and has no root password. It looks
half-configured; it is stuck.

The cause is the SMBIOS setting itself. Forcing the OpenShift path is what makes UAG read a
NoCloud seed on Proxmox at all, and that path treats `settingsJSON` as required.

So on Proxmox, supply the bundle. `-WithoutSettingsJson` remains only for inspecting a seed.

---

## Part 5 — Validate

```powershell
Test-UagConfiguration -Path .\my-uag.ini
```

Three layers at once: what the parser saw, local validation, and a read-only preflight
against the node. Nothing is changed anywhere.

Read every `warn` row. The common ones are a missing `defaultGateway` with a static
address, a missing `DNS`, and `sshEnabled=true` without `sshPasswordAccessEnabled=false`.

---

## Part 6 — Dry run

```powershell
Invoke-UagDeployment -Path .\my-uag.ini -WhatIf
```

This connects, discovers the node, prints the resolved plan and the full preflight, then
stops. No image is uploaded, no snippet is written, no VM is created. Mutating commands
are not merely skipped at the end — they are never issued.

Read the plan line by line. The three that matter most:

```text
  SMBIOS type 1    manufacturer=RedHat,product=OpenShift
  Cloud-init       ide2 on 'local-lvm', citype nocloud, cicustom user=local:snippets/uag-901.yaml
  net0             virtio on 'vmbr10', untagged
                   STATICV4 192.0.2.20/255.255.255.0
```

---

## Part 7 — Deploy

```powershell
Invoke-UagDeployment -Path .\my-uag.ini
```

You are prompted for the root password and the Admin UI password, the vendor module may
prompt for edge-service secrets, and then the run is unattended. The VM is left
**stopped**, which is deliberate: it gives you a point at which you can read the
configuration back before the disk has ever booted.

```powershell
ssh root@pve-lab "qm config 901"
```

Confirm `smbios1`, `ide2` with `cloudinit`, `cicustom` and the `net0` line. Then:

```powershell
ssh root@pve-lab "qm start 901"
```

Or do it all in one step:

```powershell
Invoke-UagDeployment -Path .\my-uag.ini -Start -Wait
```

`-Wait` polls the VM state, the QEMU guest agent and the Admin UI TLS port until they
answer or the timeout expires. First boot takes a few minutes: the appliance installs its
bundled cloud-init package, reads the seed, applies the settings and then disables
cloud-init.

---

## Part 8 — Verify

```powershell
Test-UagHealth -Path .\my-uag.ini
```

```text
[Pass      ] VmRunning              status: running
[Warn      ] GuestAgentUp           No answer from the guest agent within 600s...
[Pass      ] ManagementTlsUp        TLS handshake with 192.0.2.20:9443 succeeded (Tls13)...
[Warn      ] ManagementCertificate  Admin UI certificate subject 'CN=uag-lab', expires 2027-...
[Unverified] ProvisioningDone       This tool cannot prove UAG finished provisioning...
```

Note what the last row says. A reachable Admin UI proves the network and the admin
password were applied. It does **not** prove an edge service works, and nothing here can.
Finish with the appliance-side checks in [lab-validation.md](lab-validation.md).

---

## Part 9 — Clean up

```powershell
Get-UagDeploymentState | Format-Table StartedAt, Appliance, Vmid, Status
```

```powershell
Remove-UagDeployment -JobId 3f2a1b -WhatIf
```

```powershell
Remove-UagDeployment -JobId 3f2a1b
```

It removes **only what that job created**: the VM it made and the snippet it wrote. A VM
that existed before the job cannot be on that list, so this command structurally cannot
destroy your other infrastructure. The staged image is left alone, because it is shared.

`qm destroy --purge` removes the VM's disks, but thin-provisioned storage, snapshots and
backups can retain the data. **This is not secure erasure.** Treat seed snippets,
cloud-init drives, appliance logs and backups as sensitive.

---

## Driving it on the node instead

`scripts/proxmox/uag-import.sh` is the whole sequence in one bash file that runs on the
node with nothing installed. It is the easiest way to verify the procedure
experimentally, because there is no second machine in the loop.

```bash
# what does this node offer?
bash /root/uag-import.sh --check

# dry run: prints every command, changes nothing
bash /root/uag-import.sh --vmid 901 --name uag-lab \
    --image /root/uag-images/uag-26.09.1.qcow2 \
    --seed /root/uag-deploy/uag-901.yaml \
    --bridge vmbr10 --dry-run

# import, VM left stopped so you can read the configuration back
bash /root/uag-import.sh --vmid 901 --name uag-lab \
    --image /root/uag-images/uag-26.09.1.qcow2 \
    --seed /root/uag-deploy/uag-901.yaml \
    --bridge vmbr10 --vlan 100

# two NICs on a trunked bridge, different VLANs, then boot
bash /root/uag-import.sh --vmid 902 --name uag-dmz-01 \
    --image /root/uag-images/uag-26.09.1.qcow2 \
    --seed /root/uag-deploy/uag-902.yaml \
    --bridge vmbr0 --vlan 100 \
    --bridge vmbr0 --vlan 200 \
    --cores 4 --memory 8192 --start
```

It performs the same preflight, asserts the same things from `qm config` before the first
boot, and refuses to overwrite a VM or an image it did not place. What it does **not** do
is build the seed: generate that with `New-UagUserData` on your workstation and copy it
over, because only the Omnissa module can produce `settingsJSON`.

`--check` on its own is worth running before anything else. It lists the storages with
their content types, the bridges, the existing VMs, and which storage can hold snippets —
and if none can, it prints the `pvesm set` command with your existing types preserved.

## The manual equivalent

Useful when something goes wrong and you want to drive it by hand. This is the sequence
the provider issues.

```bash
# 1. the seed must exist first: cloud-init is read on the first boot
install -d -m 700 /var/lib/vz/snippets
install -m 600 /root/uag-deploy/uag-901.yaml /var/lib/vz/snippets/uag-901.yaml

# 2. create the VM, with the platform identification in place from the start
qm create 901 --name uag-lab \
  --cores 2 --sockets 1 --memory 4096 \
  --cpu host --bios seabios --scsihw virtio-scsi-single --ostype l26 --agent 1 \
  --smbios1 manufacturer=RedHat,product=OpenShift \
  --net0 virtio,bridge=vmbr10

# 3. import the disk
qm set 901 --scsi0 local-lvm:0,import-from=/root/uag-images/uag.qcow2

# 4. attach the NoCloud seed
qm set 901 --ide2 local-lvm:cloudinit \
  --citype nocloud \
  --cicustom user=local:snippets/uag-901.yaml \
  --boot order=scsi0
qm cloudinit update 901

# 5. read it back BEFORE the first boot
qm config 901
qm config 901 | grep -E '^(smbios1|ide2|cicustom|net0):'

# 6. boot
qm start 901
```

With a VLAN, step 2 becomes `--net0 virtio,bridge=vmbr10,tag=100` and step 5 must show
`tag=100`.

Optional: confirm the seed the appliance will actually read matches what you generated.
The device path is storage-specific, so check `qm config 901` and
`pvesm path local-lvm:vm-901-cloudinit` first.

```bash
mkdir -p /mnt/uag-cloudinit
mount -t iso9660 -o ro /dev/pve/vm-901-cloudinit /mnt/uag-cloudinit
cmp -s /mnt/uag-cloudinit/user-data /var/lib/vz/snippets/uag-901.yaml && echo MATCH || echo MISMATCH
umount /mnt/uag-cloudinit
```

Do not start the VM if that reports MISMATCH, and do not print the file: it contains the
appliance passwords in clear text.

---

## Multiple appliances

Multi-NIC is `Untested` on Proxmox, so for a fleet start with one NIC each.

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

The image uploads once. Appliances two to ten find it already staged with a matching
SHA-256 and skip the transfer. Keep `-MaxConcurrency` low: each appliance imports a disk
image, and several concurrent imports will saturate a single node's storage.

---

## Screenshots

[`docs/screenshots/README.md`](screenshots/README.md) lists which screens to capture and
the command for each. Once you have captured them, they belong here:

| Screen | File |
| --- | --- |
| Datacenter → Storage → `local`, with `snippets` enabled | `screenshots/01-proxmox-snippets-storage.png` |
| `Register-UagHostKey` showing fingerprints | `screenshots/02-register-hostkey.png` |
| `Test-UagConfiguration` preflight table | `screenshots/03-preflight.png` |
| `Invoke-UagDeployment -WhatIf` plan | `screenshots/04-dry-run-plan.png` |
| A full deployment run | `screenshots/05-deployment.png` |
| `qm config 901` with `smbios1` and `cicustom` | `screenshots/06-qm-config.png` |
| The UAG console after first boot | `screenshots/07-appliance-console.png` |
| The UAG Admin UI at `:9443/admin/` | `screenshots/08-admin-ui.png` |
