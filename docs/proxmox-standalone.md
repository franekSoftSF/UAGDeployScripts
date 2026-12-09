# Two scripts, no module

`scripts/proxmox/` holds a pair of plain PowerShell 7 files that import a UAG appliance
onto Proxmox VE. They do not import `UagOrchestrator`, they do not need it installed, and
you can copy either one anywhere and run it.

| Script | What it does |
| --- | --- |
| [`New-UagProxmoxIni.ps1`](../scripts/proxmox/New-UagProxmoxIni.ps1) | Writes the INI that the importer and the Omnissa module both read |
| [`Import-UagProxmox.ps1`](../scripts/proxmox/Import-UagProxmox.ps1) | Connects, preflights, stages the image, builds the seed, creates the VM, verifies it, starts it |

This is the path that has actually been run end to end. See **[What is verified](#what-is-verified)**
for exactly what that means and what it does not cover.

---

## The one thing that will cost you an evening

**`settingsJSON` is not optional on Proxmox.**

Forcing the OpenShift path is what makes UAG read a NoCloud seed here at all, and that
path treats `settingsJSON` as mandatory. Without it, `uag_sysconfig` spins on

```
openshiftenv -k settingsJSON
```

at 100% CPU and never finishes first boot. It never applies the networking or the
passwords that *are* in the seed, and never enables `uag_supervisord`. The appliance comes
up on DHCP, calls itself `localhost`, and has no root password.

It looks like a half-configured machine. It is a stuck one, and no amount of waiting
changes that: the seed is read once, so the key cannot be supplied afterwards.

Only the Omnissa `uagdeploy` module can build `settingsJSON`, and it reads an INI file
rather than parameters. So you need both:

```powershell
-IniFile .\lab.ini -VendorBundle C:\uagdeploy-26.09.1
```

The importer refuses to build a seed without one. `-WithoutSettingsJson` overrides the
refusal and is only useful for looking at what a seed would contain.

---

## Getting from nothing to a running appliance

### 1. Write the INI

```powershell
.\scripts\proxmox\New-UagProxmoxIni.ps1 -Path .\lab.ini -Name uag-lab `
    -UagName uag.lab.internal `
    -Ip 192.168.1.220 -Netmask 255.255.255.0 `
    -Gateway 192.168.1.1 -Dns 192.168.1.1 `
    -HorizonUrl https://cs.lab.internal
```

It checks the addresses before you spend an evening on a 6 GB upload: that each one is a
real dotted quad, that the netmask is contiguous, and that the gateway shares a subnet
with eth0. A gateway on the wrong side of the mask gives an appliance that boots
perfectly and answers nothing, which is slow to diagnose and trivial to catch here.

**No passwords are written.** They belong in the seed, which the importer builds after
prompting for them, not in a file that gets copied around. These INI files are safe to
keep in a repository.

### 2. Record the node's host key

The importer uses `StrictHostKeyChecking=yes` and has no switch to turn that off. The
seed carries the appliance's passwords, so the node you send it to has to be the node you
think it is.

```powershell
ssh-keyscan -H pve >> $env:USERPROFILE\.ssh\known_hosts
```

### 3. Import

```powershell
.\scripts\proxmox\Import-UagProxmox.ps1 -SshTarget root@pve -Vmid 901 -Name uag-lab `
    -Image C:\images\euc-unified-access-gateway-26.09.1.0-nnnnnnn_OVF10.qcow2 `
    -IniFile .\lab.ini -VendorBundle C:\uagdeploy-26.09.1 -Start
```

Use `-RemoteImage /root/uag-images/<file>.qcow2` instead of `-Image` when the QCOW2 is
already on the node, which skips the upload.

`-Check` runs the preflight and stops.

---

## What the INI carries

### Interfaces

One `-Ip` per interface, eth0 first, and `deploymentOption` follows from how many you
gave. eth0 is where the gateway and the Admin UI live; eth1 and eth2 carry management and
backend traffic and have no gateway of their own.

```powershell
-Ip 10.0.0.5,10.1.0.5,10.2.0.5 `
-Netmask 255.255.255.0,255.255.255.0,255.255.255.0 `
-Bridge vmbr0,vmbr1,vmbr2 -Vlan 0,200
```

That is a `threenic` appliance with VLAN 200 on eth1 only. A VLAN is never broadcast to
the other interfaces: tagging one you did not mean to tag severs it.

The bridge and VLAN go in a `[Proxmox]` section, which the Omnissa module ignores and the
importer reads, so the node-level choices live with the appliance they belong to.
Command-line arguments still win over the file.

A `deploymentOption` that disagrees with the number of addresses is refused rather than
deployed. A `threenic` appliance with one address boots and then waits for interfaces
that never arrive.

### Size

`-Size Standard|Large|XL` picks the appliance size, which the vendor spells into
`deploymentOption` as a suffix. The importer reads the same field and creates the VM to
match, so the file and the hypervisor cannot disagree.

| `deploymentOption` | vCPU | RAM |
| --- | --- | --- |
| `onenic` | 2 | 4096 MB |
| `onenic-large` (or `-L`) | 4 | 16384 MB |
| `onenic-XL` | 8 | 32768 MB |

These numbers are `$size_map` from the vendor's own `uagdeployntnx.ps1` — their code for
a platform with no OVF to carry the sizing, which is our situation exactly. Omnissa's
published `[General]` reference says the `-large` options are 8 GB; their deployment
script allocates 16 GB. This follows the code, because the code is what runs.

### `uagName`

The appliance's own identity, which is **not** the VM name. Leave it unset and UAG calls
itself `linux` and puts that in `autoAllowedHostHeaderValues`.

### Certificates

```powershell
-SslCertificatePem uag.pem -SslPrivateKeyPem uag-key.pem    # appliance, on 443
-AdminPfx admin.pfx                                          # Admin UI, on 9443
```

Either a PFX or a PEM pair, for each. Paths go into the INI as written and are resolved
**beside the INI**, which is where the vendor's own samples keep them — the importer
starts the Omnissa module there so that holds.

The generator warns when a file is not there yet, because you may well write the INI
before copying the certificates. The importer refuses, because by then it needs them.

A PFX passphrase is asked for during the import and is never written to the file.

### Workspace ONE

One tenant, then a switch per service:

```powershell
-Ws1ApiServerUrl https://as123.awmdm.com -Ws1ApiUsername 'corp\svc-uag' `
-Ws1OrganizationGroupCode corp -Ws1TunnelServerHostname tunnel.corp.example `
-EnableTunnel -EnableSecureEmailGateway -EnableContentGateway
```

This writes `[Airwatch]`, `[AirwatchSecureEmailGateway]` and `[AirWatchContentGateway]`.

**No API password is written.** The Omnissa module asks for each one at the console while
the import runs. It runs in a child process that inherits your terminal, so the prompts
work and nothing reaches a command line or the process table. Preflight tells you which
prompts are coming before the upload starts, so you are not caught out halfway through.

### Everything else

Any `[General]` key the vendor's OpenShift path forwards is forwarded, in its order, with
its emission rules — `sshEnabled=false` must be *absent* rather than sent as `false`, and
`osLoginUsername=root` likewise.

A key the tool does not recognise is **named in a warning** rather than dropped in
silence:

```
[warn] unknown keys   [General] has 1 key(s) this tool will not send: osloginname.
       -> Check the spelling against the Omnissa [General] reference.
```

A misspelt key and an unsupported one used to fail identically and invisibly.

### `osLoginUsername`

Setting it renames the privileged account **and deactivates root**. The importer reads it
and asks for the right password:

```
Appliance 'uagadmin' password for 'uag-lab' (root login will be deactivated):
```

The payload key stays `rootPassword` either way — that is the vendor's own spelling.

---

## What is verified

Verified means run against a real Proxmox node and confirmed from the appliance's own
exported settings. Not "the tests pass".

**Platform:** Proxmox VE 9.2.2, UAG 26.09.1, single NIC, static IPv4.

| | |
| --- | --- |
| SMBIOS reaches the guest | `uag_sysconfig` logs `Detected OpenShift with KVM hypervisor` |
| NoCloud seed is found | cloud-init loads `DataSourceNoCloud [seed=/dev/sr0]` |
| The payload is written where UAG looks | `/var/lib/cloud/instances/user-data.txt` |
| Addressing comes from the seed | static address, `default via … proto static` |
| Passwords come from the seed | console login with the password that was typed |
| `osLoginUsername` is applied | `uid=1002(uagadmin)`, `wheel`, root deactivated |
| **`settingsJSON` contents are applied** | `proxyDestinationUrl` present in the exported `edgeServiceSettingsList` |
| The Admin UI serves | `HTTP/1.1 302` on 9443 with HSTS and CSP |
| It survives a reboot | configuration intact |

### Not verified

- **Multi-NIC.** Covered by tests, never run on hardware.
- **VLAN tagging.** Same.
- **Certificates and Workspace ONE.** The section and key names come from the vendor's
  module and its own sample files, not from memory — but no run has used them. The
  Omnissa module stops at a password prompt, which a test cannot answer.
- **Sizes other than Standard.** The mapping is read from the vendor's code; only
  `onenic` has been deployed.
- **IPv6.** Not attempted.

If you run any of these, [a report](lab-validation.md) is worth more than a patch.

---

## When it goes wrong

The appliance has `sshEnabled=false` unless you change it, so the console is the way in:

```powershell
ssh root@pve qm terminal 901
```

`Ctrl+O` to leave. The importer gives every VM a serial device, because UAG writes its
first-boot progress there and without one the node's journal just fills with
`/bin/echo: write error: Input/output error`.

Useful once you are on the appliance:

| Command | What it tells you |
| --- | --- |
| `systemctl is-active uag_sysconfig uag_supervisord` | `inactive` then `active` is success: sysconfig finished and the runtime came up |
| `journalctl -u uag_sysconfig -b` | `Unable to find a key named 'settingsJSON'` repeating means the seed had no `settingsJSON` |
| `grep -i datasource /var/log/cloud-init.log` | whether the NoCloud seed was found at all |
| `cut -d= -f1 /var/lib/cloud/instances/user-data.txt` | which keys arrived — **names only, the file holds passwords** |
| `cat /sys/class/dmi/id/sys_vendor /sys/class/dmi/id/product_name` | should be `RedHat` and `OpenShift` |

A stuck appliance cannot be repaired by editing the seed. The seed is read once, on first
boot. Destroy it and import again:

```powershell
ssh root@pve qm stop 901; ssh root@pve qm destroy 901 --purge
```

---

## Still a lab tool

Proxmox VE is not a platform Omnissa lists as supported for Unified Access Gateway. The
SMBIOS setting is deliberate platform misidentification: the appliance is told it is
running on OpenShift so that it reads a NoCloud seed. Nothing here is endorsed by the
vendor, and no Omnissa image, script or module is redistributed by this repository.
