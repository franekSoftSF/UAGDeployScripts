# Providers

Generate this table live at any time:

```powershell
Get-UagProvider | Format-Table Name, Mode, Status, ConfigMechanism -AutoSize -Wrap
Get-UagProvider -Name Proxmox -Capability | Format-Table -AutoSize
```

## At a glance

| Provider | Mode | Image | Settings transport | Verified where |
| --- | --- | --- | --- | --- |
| `Proxmox` | Native | QCOW2 (also VMDK/OVA, untested) | NoCloud cloud-init seed + SMBIOS type 1 | Procedure done by hand once on PVE 9.2.2 / UAG 26.09.1 |
| `HyperV` | Native | VHDX | Hyper-V Key-Value Pairs | Never run on a real host |
| `HyperVDelegated` | Delegated | VHDX | Hyper-V KVP, written by `uagdeployhv.ps1` | Vendor-supported, not run here |
| `VSphere` | Delegated | OVA | OVF properties via `ovftool` | Vendor-supported, not run here |
| `Nutanix` | Delegated | QCOW2 (in Prism) | base64 `cloudInitScript`, Prism v4 | Vendor-supported, not run here |
| `OpenShift` | Delegated | QCOW2 (bootable volume) | `cloudInitNoCloud` Secret | Vendor LA, not run here |

**Mode** is the single most important column. *Native* means this project drives the
platform and you get stage-by-stage progress, a real dry run and scoped cleanup.
*Delegated* means the Omnissa script does the deployment and this project does everything
around it.

## Choosing a provider

Resolution order:

1. `-Provider <name>` on the command
2. `[Orchestrator] provider=<name>` in the INI
3. the single provider section present in the INI (`[Proxmox]`, `[Nutanix]`, `[OpenShift]`, `[HyperV]`)

`VSphere` and `HyperVDelegated` configure themselves inside `[General]`, which every file
has, so they are **never** auto-detected: name them explicitly. An INI carrying two
provider sections is rejected rather than guessed at — guessing wrong deploys to the
wrong platform.

---

## Proxmox VE (native)

> Proxmox VE is **not** a platform Omnissa lists as supported for Unified Access Gateway.
> This provider is independent community work. Do not use it for an Internet-facing or
> production gateway.

### How it works

Everything is `ssh` and `scp` against the node. There is no Proxmox API token, no agent
and nothing left behind except the image you asked to stage and the seed snippet.

```
Connect              ssh pveversion, hostname
DiscoverCapability   pvesm status, cat /etc/pve/storage.cfg, ip -br link,
                     pvesh get /cluster/resources, command -v for each tool
GetPlan              resolve [Proxmox] into VMID, storages, NICs, VLAN, hardware
TestPrerequisite     check all of it against the node; any failure stops the run
StageImage           scp the QCOW2 to [Import] stagingDir, or reuse a matching one
ApplyConfiguration   scp the seed to the snippets storage, mode 600, digest verified
NewAppliance         qm create / qm set / qm cloudinit update, then assert qm config
StartAppliance       qm start
TestHealth           qm status, qm agent ping, then an Admin UI TLS probe from here
```

### The SMBIOS requirement

A generic KVM guest makes UAG select its AWS initialisation path and provisioning fails.
The appliance provisions correctly when Proxmox presents the OpenShift DMI strings through
SMBIOS type 1, because UAG then takes its KubeVirt/OpenShift cloud-init path — which
matches what a NoCloud seed provides.

```ini
smbios1=manufacturer=RedHat,product=OpenShift
```

It must be set before the **first boot of a never-booted disk**. Setting it after a failed
attempt is not equivalent; import a fresh QCOW2 into a new VM instead. Set
`smbiosEnabled=false` to turn it off and the provider warns that provisioning will
probably fail.

This is a platform-detection workaround. It does not make Proxmox an OpenShift platform.

### Capabilities

```
Connect             Implemented     MultiNic            Untested
DiscoverCapability  Implemented     ResizeDisk          Untested
TestPrerequisite    Implemented     StaticIPv4          Implemented
StageImageQcow2     Implemented     StaticIPv6          NotSupported
ConvertVmdk         Untested        DhcpIPv4            Untested
ImportOva           Untested        WhatIf              Implemented
ApplyConfiguration  Implemented     Vlan                Implemented
NewAppliance        Implemented     VlanAccess          Implemented
StartAppliance      Implemented     VlanTrunk           Untested
GetTaskStatus       Implemented     Upgrade             NotSupported
TestHealth          Implemented
RemoveOwnedResource Implemented
```

### VLAN

`vlan<N>` becomes `tag=<N>` on the Proxmox net device, which is an access VLAN: Proxmox
tags the frames and the appliance sees a plain untagged interface, so UAG needs no VLAN
awareness. After creation the provider reads `qm config` back and **aborts** if the tag is
missing or if a tag appears that the configuration did not ask for.

`trunks<N>` adds `trunks=` for a guest that handles tags itself. UAG does not create
tagged interfaces from its INI settings, so this is only useful with custom boot-time
commands; the provider warns accordingly.

### Requirements on the node

- a storage that allows the `images` content type (`local-lvm` by default)
- a **directory** storage that allows `snippets` (`local` by default). Preflight prints
  the exact `pvesm set` command when it is missing, preserving your existing types
- `qm`, `pvesm`, `qemu-img`, `sha256sum`, `install` on `PATH`; `pvesh` for cluster-wide
  VMID checks
- root, or a user with passwordless `sudo` for those commands (`sshUseSudo=true`)

### Known limits

- Multi-NIC and VLAN trunking are `Untested`
- IPv6 cannot be delivered through a cloud-init seed at all
- `.vmdk` and `.ova` conversion on the node is `Untested`; use the QCOW2
- no upgrade path: deploy a new appliance
- `qm destroy --purge` is not secure erasure on thin storage or with backups present

---

## Microsoft Hyper-V (native, with VLAN)

### Why this provider exists

`uagdeployhv.ps1` calls `New-VM` with a switch name and `Add-VMNetworkAdapter` for the
extra NICs, then starts the VM immediately. It **never calls
`Set-VMNetworkAdapterVlan`**. On a trunked switch every appliance therefore comes up
untagged, and an operator has to set the VLAN by hand in Hyper-V Manager after the
appliance has already booted on the wrong network.

The native provider creates the VM here so the VLAN can be set first:

```
Connect              Hyper-V module present, elevated session, Get-VMHost
DiscoverCapability   Get-VMSwitch, Get-VM
GetPlan              switches, VLAN mode and ids, hardware, Generation 1
TestPrerequisite     switches exist, image is a VHDX, target disk free, space, VLAN valid
StageImage           copy the VHDX to its own file (staged name, then renamed)
NewAppliance         New-VM, Set-VMProcessor/Memory, Add-VMNetworkAdapter,
                     Set-VMNetworkAdapterVlan, then read it back and ASSERT it
StartAppliance       Start-VM
ApplyConfiguration   write the key-value pairs (after start: the channel needs a guest)
TestHealth           VM state, the VLAN in force, guest addresses, Admin UI TLS
```

If the read-back does not match what was asked for, the deployment **throws and does not
start the appliance**.

### Settings

```ini
[HyperV]
switch0=Trunk-Switch          ; overrides [General] netInternet
switch1=Trunk-Switch          ;           [General] netManagementNetwork
switch2=Backend-Switch        ;           [General] netBackendNetwork

vlan0=100                     ; access VLAN id, 1-4094
vlanMode0=access              ; access (default when vlan<N> set) | trunk | untagged

vlanMode1=trunk               ; trunk mode, for a guest that handles tags itself
trunkVlanList1=100,200,220-230
nativeVlanId1=100

mac0=00:15:5D:00:11:01        ; pin a MAC
macAddressSpoofing0=off       ; on only if the appliance forwards for other MACs

generation=1                  ; required: the UAG VHDX boots through BIOS
cores=2
memory=4096
dynamicMemory=false
automaticCheckpoints=false    ; a checkpoint captures the gateway's TLS private keys
notes=Deployed by the UAG orchestrator
```

A NIC with no `vlan<N>` is left explicitly untagged — the same end state the vendor script
leaves, but recorded rather than undefined.

### Capabilities

Every one is `Untested`: this implementation has never run against a real Hyper-V host.
`-AcceptUntested` is required, and the tool warns each time. Use a disposable lab.

### Requirements

- run **on the Hyper-V host**, in an **elevated** PowerShell 7 session
- the Hyper-V PowerShell module:
  `Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V-Management-PowerShell`
- Windows PowerShell 5.1 present (it is, on every Windows host) for the KVP helper
- the UAG **VHDX** image

### Known limits

- every stage is `Untested`
- each appliance gets a full copy of the VHDX; there is no shared parent disk
- the settings arrive after the appliance starts, because the KVP channel requires a
  running guest. That is how the vendor script behaves too
- trunk mode is configured but UAG will not use it without custom boot-time commands
- `hyperVMode=delegated` switches to the vendor script, which configures no VLAN

---

## VMware vSphere (delegated)

Deployment is performed by `uagdeploy.ps1` with `ovftool`, which is the vendor-supported
path and the only one that handles all eleven IPv4/IPv6 address-mode combinations.

```ini
[General]
name=uag-vsphere-01
source=C:\UAGs\...-_OVF10.ova
target=vi://administrator@vsphere.local:PASSWORD@vcenter.example.com/DC1/host/esx1
ds=datastore1
netInternet=VM Network
netManagementNetwork=VM Network
netBackendNetwork=VM Network

[Orchestrator]
provider=VSphere
vendorBundle=C:\uagdeploy
```

Notes:

- `ovftool` must be installed. The vendor script looks for
  `C:\Program Files\VMware\VMware OVF Tool\ovftool.exe` on Windows, `/usr/bin/ovftool`
  elsewhere
- writing `PASSWORD` in upper case in `target` makes the vendor script **prompt** instead
  of keeping the vCenter password in the file. Do that
- vCenter is mandatory; the vendor scripts do not deploy to a standalone ESXi host
- VLAN is a property of the vSphere port group, so there is nothing for this tool to set
- health checking from here is a TLS probe of the Admin UI on port 9443

---

## Nutanix AHV (delegated)

Deployment is performed by `uagdeployntnx.ps1` against the Prism Central v4 API.
Minimum versions from the Omnissa guide: **Prism Central 2024.3, AOS 7.0, AHV 10.0**.

From UAG 2606 the Nutanix image is **QCOW2** — the same disk the Proxmox provider uses,
and the payload is the same cloud-init document, base64-encoded into
`guestCustomization.config.cloudInitScript.value`. That is how this project cross-checks
its payload builder against a vendor-supported platform.

```ini
[Nutanix]
prismCentralUserName=uag-deployer@example.com
prismCentralAddress=prism.example.com
prismCentralPort=9440
cluster=cluster1
image=euc-unified-access-gateway-26.09.1.0-...-system.qcow2   ; the NAME in Prism
subnet0=uag-external                                          ; subnet1/subnet2 for 2/3 NIC
```

Notes:

- upload the QCOW2 to Prism Central first; `image` is its name there, not a local path
- untrusted Prism certificate:
  `Invoke-UagDeployment -Path .\nutanix.ini -VendorArgument '-noSSLVerify'` — understand
  what that turns off
- **the vendor script deletes an existing VM with the same name and recreates it.** This
  project warns about a duplicate name during preflight; heed that warning

---

## Red Hat OpenShift (delegated)

Omnissa offers this as **Limited Availability**, granted per customer. Deployment is
performed by `uagdeployopenshift.ps1`.

This is the platform whose mechanism the Proxmox provider imitates: the same QCOW2 and a
NoCloud cloud-init seed, delivered as a Kubernetes Secret referenced from the
VirtualMachine as `cloudInitNoCloud`.

```ini
[OpenShift]
openShiftUserName=uag-deployer
openShiftEndpoint=api.cluster.example.com:6443
namespace=uag-namespace
instanceType=u1.2xmedium          ; at least 2 vCPU and 4 GB RAM
storageClass=ocs-storagecluster-cephfs
diskSizeGi=20Gi                   ; at least 20 GB
volume=uag-bootable-volume        ; must already exist in the namespace
nadName0=uag-external             ; falls back to the default namespace
networkPolicies=uag-policy1,uag-policy2
labels=env=lab,app=uag
bearerToken=sha256~xxxx           ; instead of username and password
```

Notes:

- the `oc` CLI must be installed and on `PATH`
- create the bootable volume before deploying
- network policies apply by `podSelector` label matching, so the VM's labels must match

---

## Adding a provider

1. Create `src/UagOrchestrator/Providers/<Name>.ps1`.
2. Call `Register-UagProvider` with `DisplayName`, `Mode`, `Status`, `SupportStatement`,
   `SectionName`, `ImageFormat`, `ConfigMechanism` and a `Capability` table.
3. Declare every capability honestly. `Untested` until a real platform run says
   otherwise — the gate enforces it and the tests assert the table matches the mode.
4. For a native provider, supply the stage script blocks from
   [architecture.md](architecture.md#the-provider-contract) and set
   `ConfigureAfterStart`.
5. For a delegated provider, supply `TestPrerequisite` (use
   `Test-UagDelegatedPrerequisite`), `Deploy` (use `Invoke-UagDelegatedDeployment`),
   `RequiredKey`, `PerNicKey` and the vendor script name in `Delegation.ps1`.
6. Add an example INI and extend `tests/Orchestration.Tests.ps1`, which asserts that
   every example resolves to the right provider and that the matrix stays truthful.
