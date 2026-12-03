# Hyper-V: automatic VLAN tagging

> **The native Hyper-V provider has never been run against a real Hyper-V host.** Every
> one of its capabilities is declared `Untested`, `-AcceptUntested` is required, and the
> tool warns each time. Use a disposable lab and please report what happens.

## The problem

`uagdeployhv.ps1`, the Omnissa Hyper-V deployment script, does this:

```powershell
New-VM -Name $VMName -MemoryStartupBytes $vRAM -VHDPath $vhdxFile -SwitchName $netInternet
if ($netManagementNetwork) { Add-VMNetworkAdapter -VMName $VMName -SwitchName $netManagementNetwork ... }
if ($netBackendNetwork)    { Add-VMNetworkAdapter -VMName $VMName -SwitchName $netBackendNetwork ... }
Set-VMProcessor -VMName $VMName -count $vCPU
start-vm -vmname $VMName
```

There is no `Set-VMNetworkAdapterVlan` anywhere in it. The script has no VLAN setting in
its INI schema at all.

On an access-mode switch that is fine — the switch does the tagging. On a **trunked**
switch, which is how most Hyper-V hosts carrying a DMZ are built, it means:

1. the appliance boots with every adapter untagged;
2. it provisions with no usable connectivity on the networks you intended;
3. somebody opens Hyper-V Manager, finds the VM, opens each adapter, ticks *Enable virtual
   LAN identification*, types the VLAN ID and clicks OK;
4. and then has to work out whether the appliance needs restarting, because the
   first-boot configuration already ran on the wrong network.

Multiply by ten appliances and two NICs each and it is twenty manual edits, after the
fact, on a security appliance.

## What this provider does instead

The VLAN comes from the INI file and is applied **before anything boots**:

```
StageImage           copy the VHDX to the appliance's own file
NewAppliance         New-VM
                     Set-VMProcessor / Set-VMMemory
                     Add-VMNetworkAdapter        for NIC 1 and NIC 2
                     Set-VMNetworkAdapterVlan    for EVERY NIC         <-- here
                     Get-VMNetworkAdapterVlan    read it back and ASSERT it
StartAppliance       Start-VM                                          <-- only now
ApplyConfiguration   write the Hyper-V key-value pairs
```

If the read-back does not match what was asked for, the deployment **throws and never
starts the appliance**:

```text
VLAN was not applied to 'Network Adapter': expected access VLAN 100, Hyper-V reports 0.
Do NOT start the appliance; it would boot on the wrong network.
```

A failed deployment is a much better outcome than a gateway quietly attached to the wrong
network segment.

## Configuration

```ini
[General]
name=uag-hv-01
deploymentOption=twonic
source=C:\UAGs\euc-unified-access-gateway-26.09.1.0-00000000000_OVF10.vhdx
ds=E:\Hyper-V\Virtual Hard Disks

# The vendor switch keys still work, and [HyperV] switch<N> overrides them.
netInternet=Trunk-Switch
netManagementNetwork=Trunk-Switch

ipMode0=STATICV4
ip0=192.0.2.30
netmask0=255.255.255.0
ipMode1=STATICV4
ip1=198.51.100.30
netmask1=255.255.255.0
defaultGateway=192.0.2.1
DNS=198.51.100.53

[HyperV]
switch0=Trunk-Switch
vlan0=100                 ; DMZ
switch1=Trunk-Switch
vlan1=200                 ; management
generation=1
cores=2
memory=4096

[Orchestrator]
provider=HyperV
hyperVMode=native
```

Both NICs are on the **same** trunked switch. The VLAN tag is what separates them — which
is the normal way to build a DMZ appliance on a single trunk, and precisely what the
vendor script cannot express.

Run it on the Hyper-V host, elevated:

```powershell
Invoke-UagDeployment -Path .\hyperv-vlan.ini -WhatIf -AcceptUntested
```

```powershell
Invoke-UagDeployment -Path .\hyperv-vlan.ini -Wait -AcceptUntested
```

The dry run prints the VLAN plan and changes nothing:

```text
Plan
  VM               'uag-hv-01'  on Hyper-V host 'HV-TEST'
  Hardware         Generation 1, 2 vCPU, 4096 MB
  Disk             'E:\Hyper-V\Virtual Hard Disks\uag-hv-01.vhdx', a full copy of 'C:\UAGs\...vhdx'
  Settings channel Hyper-V key-value pairs, pushed after the appliance starts
  NIC 0            'Network Adapter' on switch 'Trunk-Switch', VLAN 100 (access)
                   STATICV4 192.0.2.30/255.255.255.0
  NIC 1            'Management Network Adapter' on switch 'Trunk-Switch', VLAN 200 (access)
                   STATICV4 198.51.100.30/255.255.255.0
  VLAN timing      set with Set-VMNetworkAdapterVlan before the first boot, then read back and asserted
```

## Access mode versus trunk mode

**Access mode** is what you almost always want:

```ini
vlan0=100
vlanMode0=access     ; the default when vlan0 is set
```

Hyper-V tags the frames. The appliance sees a plain untagged interface and UAG needs no
VLAN awareness at all. This is the equivalent of `tag=` on a Proxmox net device.

**Trunk mode** hands tagged frames to the guest:

```ini
vlanMode1=trunk
trunkVlanList1=100,200,220-230
nativeVlanId1=100
```

It is implemented and validated, but UAG does **not** create tagged interfaces from its
INI settings, so the appliance will ignore the tags unless you have
`commandsFirstBoot`/`commandsEveryBoot` that build them. Preflight says so:

```text
[warn] vlan:nic1      Trunk mode hands tagged frames to the appliance, which must then
                      create tagged interfaces itself. UAG does not do that from its INI
                      settings, so this is only useful with custom boot-time commands.
                      -> Use access mode unless you know the appliance is configured to handle tags.
```

**Untagged** is the explicit default when no `vlan<N>` is given. The end state matches
what the vendor script leaves, but it is recorded rather than undefined.

## What the tool cannot check

It reads back what **Hyper-V** has in force. It cannot see your physical switch, so it
cannot tell you whether the uplink behind `Trunk-Switch` actually carries VLAN 100.
Preflight is explicit about that:

```text
[warn] vlan:nic0      VLAN 100 must be allowed on the physical port that backs
                      'Trunk-Switch'. This tool cannot verify the physical switch
                      configuration.
                      -> Confirm the uplink is a trunk carrying this VLAN before expecting connectivity.
```

Also note: an access VLAN on a **private** switch separates guests on that host but
carries no uplink at all. The tool warns about that combination too.

## Why the settings arrive after the appliance starts

Hyper-V has no cloud-init path. UAG settings travel over the Hyper-V **data exchange**
channel as Key-Value Pairs, written with
`Msvm_VirtualSystemManagementService.AddKvpItems`. That channel exists only while the
guest is running and its Data Exchange integration service has started.

So Hyper-V inverts the order used on Proxmox:

| Platform | Order |
| --- | --- |
| Proxmox (cloud-init) | write the seed → create the VM → start it. The seed must exist before the first boot |
| Hyper-V (KVP) | create the VM → start it → write the pairs. The channel needs a live guest |

The provider declares this as `ConfigureAfterStart = $true` and the orchestrator honours
it. The VLAN is unaffected either way: it is set inside `NewAppliance`, before anything
starts.

Two implementation details, because they matter if you are debugging:

- **Values over 1000 characters are split** into `key.0`, `key.1`, `key.2`… which is the
  Hyper-V per-value limit and what the appliance expects and reassembles. `settingsJSON`
  always needs this.
- **The pairs are written by a Windows PowerShell 5.1 helper**
  (`src/UagOrchestrator/Helpers/Set-HyperVKvp.ps1`), because `AddKvpItems` takes each item
  as a WMI instance in *text* form and Windows PowerShell produces that text with correct
  escaping for embedded quotes and backslashes. `settingsJSON` is full of both.

## Native or delegated?

| | `hyperVMode=native` | `hyperVMode=delegated` |
| --- | --- | --- |
| Who creates the VM | this project | `uagdeployhv.ps1` |
| **VLAN** | **from the INI, before first boot, asserted** | **not configured at all** |
| Omnissa support | none — community code | the vendor-supported path |
| Existing VM with the same name | refuses | deleted and recreated |
| Dry run | plans and changes nothing | local validation only |
| Verified | **never run on a real host** | vendor-supported, not run here |
| Needs `-AcceptUntested` | yes | no |

If your switches are access-mode and you want the supported path, use `delegated`. If you
need VLAN tagging done automatically, `native` is the only option here — and it is
unverified, so treat the first run as an experiment.

```ini
[Orchestrator]
provider=HyperV
hyperVMode=delegated
vendorShell=powershell
```

Selecting `delegated` warns you about the consequence:

```text
WARNING: Using the delegated Hyper-V path ([Orchestrator] hyperVMode=delegated). The
Omnissa uagdeployhv.ps1 script does not configure a VLAN on any adapter, so you will have
to set the VLAN id by hand in Hyper-V Manager after the appliance has already booted.
```

## Requirements

- run **on the Hyper-V host**, in an **elevated** PowerShell 7 session
- the Hyper-V PowerShell module:
  ```powershell
  Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V-Management-PowerShell
  ```
- Windows PowerShell 5.1 present, for the KVP helper. It is, on every Windows host
- the UAG **VHDX** image, not the OVA and not the QCOW2
- **Generation 1.** The UAG VHDX boots through BIOS; a Generation 2 VM will not boot, and
  preflight fails rather than creating one

## Verifying the VLAN afterwards

```powershell
Get-VM -Name uag-hv-01 | Get-VMNetworkAdapter | Get-VMNetworkAdapterVlan |
    Format-Table ParentAdapter, OperationMode, AccessVlanId, NativeVlanId, AllowedVlanIdList
```

```powershell
Test-UagHealth -Path .\hyperv-vlan.ini
```

The health report includes one row per NIC showing the VLAN Hyper-V has in force, plus
the usual distinction between *the VM runs*, *the Admin UI answers* and *provisioning
finished* — the last of which can only be confirmed from the appliance console. See
[lab-validation.md](lab-validation.md).
