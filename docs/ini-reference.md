# INI reference

An INI file here is an ordinary Omnissa UAG INI file plus up to four sections this
project adds. `[General]` and every vendor section stay exactly as the vendor documents
them, so a working vendor file keeps working.

| Section | Who owns it |
| --- | --- |
| `[General]` | Omnissa. System and network settings, delivered to the appliance |
| `[Horizon]`, `[Airwatch]`, `[WebReverseProxy1]`, `[SSLCert]`, `[RADIUSAuth]`, … | Omnissa. Carried inside `settingsJSON` |
| `[Nutanix]`, `[OpenShift]` | Omnissa. Platform settings for their own scripts |
| `[Proxmox]` | **this project**. Where and how to build the VM |
| `[HyperV]` | **this project**. VM shape and, above all, the VLAN per NIC |
| `[Import]` | **this project**. The image, and how it gets to the target |
| `[Orchestrator]` | **this project**. This tool's own behaviour |

See the *Deploying and Configuring Omnissa Unified Access Gateway Guide*, section
"PowerShell deployment parameters", for the authoritative `[General]` reference. This
document covers what **this tool** does with it.

---

## Parsing rules you need to know

Reproduced from the Omnissa `ImportIni` function on purpose, including the surprising
parts. Each one is reported as a warning by `Import-UagIni`, so run
`(Import-UagIni -Path .\x.ini).Warnings` or `Test-UagConfiguration` to see them.

| Written | Result |
| --- | --- |
| `# comment` | ignored |
| `; comment` | **not** a comment to the vendor parser. Use `#` |
| `sshEnabled=` | the key is **NOT SET**, not set-to-empty. The vendor regex needs at least one character after `=` |
| `name=  uag1  ` | trimmed to `uag1` |
| `text="say \"hi\""` | outer quotes stripped, `\"` unescaped. UAG 26.03+ exports look like this |
| a second `[General]` | **resets** the section. Every key read for it before that point is lost |
| `key=a` then `key=b` | last value wins |
| `stray=1` before any `[Section]` | ignored |

Unknown sections and unknown keys are kept verbatim and are never discarded.

---

## `[General]` — what reaches the appliance

### Keys this tool sends in a cloud-init seed

Taken from `uagdeployopenshift.ps1` and `uagdeployntnx.ps1` for release 26.09.1, in that
order. The **Rule** column is the condition under which the key is emitted at all:

| Key | Rule |
| --- | --- |
| `DNS` | non-empty |
| `osLoginUsername` | non-empty and not `root` |
| `osMaxLoginLimit` | non-empty |
| `rootPasswordExpirationDays` | non-empty |
| `passwordPolicyMinLen`, `passwordPolicyMinClass`, `passwordPolicyDifok` | non-empty |
| `passwordPolicyUnlockTime`, `passwordPolicyFailedLockout` | non-empty |
| `adminPasswordPolicyFailedLockoutCount`, `adminPasswordPolicyMinLen`, `adminPasswordPolicyUnlockTime` | non-empty |
| `adminSessionIdleTimeoutMinutes`, `adminMaxConcurrentSessions`, `rootSessionIdleTimeoutSeconds` | non-empty |
| `commandsFirstBoot`, `commandsEveryBoot` | non-empty |
| `defaultGateway`, `v6DefaultGateway`, `forwardrules` | non-empty |
| `routes0`, `routes1`, `routes2` | non-empty |
| `policyRouteGateway0`, `policyRouteGateway1`, `policyRouteGateway2` | non-empty |
| `ceipEnabled` | only when exactly `true` |
| `dsComplianceOS` | only when exactly `true` |
| `tlsPortSharingEnabled` | only when exactly `true` |
| `sshEnabled` | only when exactly `true` |
| `sshPasswordAccessEnabled` | only when exactly `false` |
| `sshKeyAccessEnabled` | only when exactly `true` |
| `sshLoginBannerText`, `sshInterface`, `sshPort`, `secureRandomSource` | non-empty |
| **`rootPassword`** | always |
| **`adminPassword`** | when supplied |
| `enabledAdvancedFeatures`, `gatewaySpec` | non-empty |
| `configURL`, `configKey`, `configURLThumbprints`, `configURLHttpProxy` | non-empty |
| `adminCsrSubject`, `adminCsrSAN`, `additionalDeploymentMetadata` | non-empty |
| `ipMode<N>`, `ip<N>`, `netmask<N>` | per NIC, see below |
| **`settingsJSON`** | last, byte for byte as the vendor module produced it |

Read those "only when exactly" rules carefully. `sshEnabled=false` sends **nothing** — it
relies on the appliance default rather than stating it. That is vendor behaviour, and
changing it here would be inventing a setting.

### Per-NIC addressing

`deploymentOption` decides how many NICs: `onenic`, `twonic`, `threenic`, each optionally
suffixed `-standard`, `-large`, `-xl`, plus the short forms `onenic-L`, `twonic-L`,
`threenic-L`. Default is `onenic`.

| `ipMode<N>` | Keys sent | Supported on a cloud-init platform |
| --- | --- | --- |
| `STATICV4` | `ipMode<N>`, `ip<N>`, `netmask<N>` | yes |
| `DHCPV4` | `ipMode<N>` only | yes |
| anything else | — | **no** |

Only `STATICV4` and `DHCPV4` work over a cloud-init seed, because no Omnissa cloud-init
script sends anything else. The tool refuses the rest with an explicit message rather
than sending something the appliance will not understand. For
`STATICV4+STATICV6`, `DHCPV4+AUTOV6` and the other combinations, use vSphere, whose OVF
property path supports all eleven.

A static NIC needs both `ip<N>` and `netmask<N>`. `v6ip<N>` is reported as skipped with a
warning.

### Keys this tool does NOT put in a cloud-init seed

Recognised, but no vendor cloud-init script sends them. They stay in your INI file and are
listed in `UnverifiedKeys`; `-AllowUnverifiedKeys` (or
`[Orchestrator] allowUnverifiedKeys=true`) sends them anyway, with a warning naming each:

`eth0CustomConfig`, `eth1CustomConfig`, `eth2CustomConfig`,
`v6ip0`–`v6ip2`, `v6ipprefix0`–`v6ipprefix2`,
`honorCipherOrder`, `requestTimeoutMsec`, `snmpEnabled`

Several of these *are* delivered — inside `settingsJSON` — when you use the vendor
module. `honorCipherOrder` is one such case. Any other `[General]` key is listed in
`UnrecognisedKeys` so you can see exactly what was not sent.

### Keys consumed by the tool itself, never sent

`name`, `uagName`, `deploymentOption`, `source`, `target`, `ds`, `folder`, `diskMode`,
`netInternet`, `netManagementNetwork`, `netBackendNetwork`, `vmdkExtractionDir`.

### Interactions worth checking before you deploy

`Test-UagConfiguration` catches these up front rather than failing after you have typed
passwords:

- `dsComplianceOS=true` **requires** `passwordPolicyMinLen=15` and
  `passwordPolicyMinClass=4`. The vendor module aborts otherwise
- `sshEnabled=true` without `sshPasswordAccessEnabled=false` leaves SSH password login
  enabled on a gateway appliance
- a static address with no `defaultGateway` leaves the appliance reachable only from its
  own subnet
- no `DNS` breaks backend host-name resolution, and therefore most edge services
- `allowedHostHeaderValues` must list every name and address clients use, or UAG rejects
  the request

---

## `[Proxmox]`

### Connection

| Key | Default | Notes |
| --- | --- | --- |
| `sshHost` | *required* | Host name or IP of the node. Register its key with `Register-UagHostKey` |
| `sshUser` | `root` | `qm` needs root, or `sshUseSudo=true` |
| `sshPort` | `22` | |
| `sshIdentityFile` | — | Private key. Omit to use the OpenSSH defaults and agent |
| `sshKnownHostsFile` | `~/.ssh/known_hosts` | |
| `sshUseSudo` | `false` | Prefixes `sudo -n --`. Needs passwordless sudo |
| `sshTimeoutSeconds` | `180` | Per command. Image operations use their own, longer value |
| `sshSkipHostKeyVerification` | `false` | **Disables MITM protection.** Only for a disposable isolated lab |

### Placement

| Key | Default | Notes |
| --- | --- | --- |
| `node` | the remote hostname | Informational; the VM is created on the node you connect to |
| `vmid` | *required* | 100–999999999. Never reuses an existing VMID |
| `vmidAuto` | `false` | `true` takes the next free id from `pvesh get /cluster/nextid` |
| `diskStorage` | `local-lvm` | Must allow the `images` content type |
| `snippetStorage` | `local` | Must allow `snippets`, normally a directory storage |
| `cloudInitStorage` | = `diskStorage` | Where the cloud-init drive is created |
| `pool` | — | Proxmox resource pool |
| `tags` | — | Semicolon-separated Proxmox tags |
| `protection` | `false` | Sets the Proxmox protection flag after creation |

### Hardware

| Key | Default | Notes |
| --- | --- | --- |
| `cores` | `2` | `cores` × `sockets` must be at least 2 |
| `sockets` | `1` | |
| `memory` | `4096` | MB. At least 4096 |
| `cpu` | `host` | |
| `bios` | `seabios` | The UAG disk boots through BIOS |
| `machine` | — | Leave unset unless you know you need it |
| `scsihw` | `virtio-scsi-single` | |
| `ostype` | `l26` | |
| `agent` | `1` | Enables the QEMU guest agent, used by the health check |
| `diskSizeGb` | — | Resizes `scsi0` after import. **Untested** |
| `startOnBoot` | `false` | |
| `startAfterDeploy` | `false` | Informational; `-Start` on the command decides |

### Networking

| Key | Default | Notes |
| --- | --- | --- |
| `bridge<N>` | *required per NIC* | `bridge0`, `bridge1`, `bridge2` as `deploymentOption` requires |
| `vlan<N>` | — | **Access VLAN tag, 1–4094, applied automatically** and asserted from `qm config` |
| `trunks<N>` | — | Tagged VLANs passed through, e.g. `100,110,200-203`. Only useful with custom boot-time commands |
| `mac<N>` | — | Pin a MAC address |
| `nicModel` | `virtio` | |

### Platform identification

| Key | Default | Notes |
| --- | --- | --- |
| `smbios1` | `manufacturer=RedHat,product=OpenShift` | **The key setting.** See [proxmox-guide.md](proxmox-guide.md) |
| `smbiosEnabled` | `true` | `false` turns it off; the tool warns that provisioning will probably fail |

---

## `[HyperV]`

| Key | Default | Notes |
| --- | --- | --- |
| `switch<N>` | `[General] netInternet` / `netManagementNetwork` / `netBackendNetwork` | Virtual switch per NIC |
| `vlan<N>` | — | **Access VLAN id, 1–4094.** Applied before first boot, then asserted |
| `vlanMode<N>` | `access` when `vlan<N>` is set, else `untagged` | `access` \| `trunk` \| `untagged` |
| `trunkVlanList<N>` | *required for trunk* | `100,200,220-230` |
| `nativeVlanId<N>` | `0` | Untagged VLAN within a trunk |
| `mac<N>` | — | Pin a MAC address |
| `macAddressSpoofing<N>` | `off` | `on` only if the appliance forwards for other MACs |
| `source` | `[General] source` | The UAG `.vhdx` |
| `ds` | `[General] ds`, else the host default | Folder for the appliance disk |
| `generation` | `1` | **Must be 1**: the UAG VHDX boots through BIOS |
| `cores` | `2` | |
| `memory` | `4096` | MB |
| `dynamicMemory` | `false` | |
| `automaticCheckpoints` | `false` | A checkpoint captures the gateway's TLS private keys |
| `startAfterDeploy` | `true` | Hyper-V must start the appliance to configure it |
| `notes` | — | Written to the VM's Notes field |

---

## `[Import]`

How the image gets to the target. Proxmox uses all of it; the delegated providers use
`sha256` for an integrity check only.

| Key | Default | Notes |
| --- | --- | --- |
| `source` | *required unless `remoteImage`* | A local path, or a name registered with `Register-UagImage` |
| `format` | from the extension | `qcow2` \| `vmdk` \| `ova`. vmdk and ova are converted on the node and are **Untested** |
| `sha256` | — | **Supply the Omnissa-published digest.** Without it the checksum is only locally calculated and proves nothing about origin |
| `stagingDir` | `/root/uag-images` | On the node. Created mode 700, the image mode 600 |
| `remoteImage` | — | Absolute path of an image already on the node. Skips the upload entirely |
| `reuseIfPresent` | `true` | Skip the upload when the staged file already matches the local SHA-256 |
| `verifyChecksum` | `true` | Re-read the uploaded file on the node and compare digests |
| `convertOnNode` | `true` | Convert `.vmdk`/`.ova` to QCOW2 with `qemu-img` on the node |
| `keepStaged` | `true` | Keep the staged image so other appliances reuse it |
| `uploadTimeoutSeconds` | `3600` | Raise it for a slow link; a UAG image is several GB |

### The idempotent path

```
remoteImage set        -> verify it exists (and its digest, if declared), upload nothing
staged file matches    -> skip the upload, log that it was reused
staged file differs    -> REFUSE. Never overwrites an image it did not put there
otherwise              -> scp to a .uag-partial name, then install into place
source is .vmdk/.ova   -> convert on the node, then validate the result is a standalone
                          QCOW2 with no backing file
```

This is what makes a ten-appliance batch upload the image once.

---

## `[Orchestrator]`

| Key | Default | Notes |
| --- | --- | --- |
| `provider` | auto-detected | `Proxmox` \| `HyperV` \| `VSphere` \| `Nutanix` \| `OpenShift`. Required for vSphere and delegated Hyper-V |
| `hyperVMode` | `native` | `native` sets the VLAN before first boot; `delegated` uses `uagdeployhv.ps1`, which sets **no** VLAN |
| `vendorBundle` | `$env:UAG_VENDOR_BUNDLE` | Folder you extracted the Omnissa *UAG PowerShell Scripts* zip into |
| `vendorModule` | `<vendorBundle>\uagdeploy.psm1` | Used to build `settingsJSON` |
| `vendorShell` | `pwsh`, or `powershell` for Hyper-V | Which shell runs the vendor script |
| `vendorTimeoutSeconds` | `3600` | Includes time spent at the vendor script's own prompts |
| `userDataPath` | `/var/lib/cloud/instances/user-data.txt` | In-appliance path. The **plural** form is what this project verified; `uagdeployntnx.ps1` uses the singular `/var/lib/cloud/instance/...` |
| `userDataPermissions` | `0600` | The vendor scripts use `0644`, which leaves appliance passwords readable by any local account until UAG consumes the file |
| `allowUnverifiedKeys` | `false` | Send the recognised-but-unverified `[General]` keys listed above |

---

## Precedence when layering files

```powershell
$effective = Merge-UagConfiguration -Layer $projectDefaults, $serviceTemplate, $appliance
Get-UagEffectiveConfiguration -Configuration $effective | Format-Table -AutoSize
```

Lowest precedence first, so later layers win key by key:

```
project defaults  <  service template  <  appliance overrides
```

`Get-UagEffectiveConfiguration` shows one row per setting with the file that supplied the
winning value, and redacts every secret unless you ask otherwise.

`Import-UagApplianceCsv` is the same idea for many appliances: the template is the lower
layer, each CSV row the upper one. An empty cell leaves the template value alone.

---

## `[Secrets]`

This project's own section. No Omnissa script reads it, which is what makes it safe to
put a reference here: it can never reach the vendor module as if it were a password.

It holds **references**, never values.

| Key | Meaning |
| --- | --- |
| `vault` | Where the vault lives. Informational: it is used to say which file to unlock when none is open. Unlocking stays a deliberate act. |
| `rootPassword` | Reference to the appliance root password |
| `adminPassword` | Reference to the Admin UI password |

Any other key is reported as unrecognised and ignored, the same way an unknown `[General]`
key is.

```ini
[Secrets]
vault         = C:\lab\uag-lab.kdbx
rootPassword  = keepass:UAG Lab/uag-edge-01
adminPassword = keepass:UAG Lab/uag-edge-01#AdminPassword
```

A reference is `<provider>:<identifier>[#<attribute>]`. Without an attribute it reads the
entry's password; `#Name` reads a named attribute, including a custom protected one.

A value in this section that is **not** shaped like a reference fails validation, and the
error never repeats the value it is complaining about.

Precedence, per appliance: a `SecureString` passed on the command line wins, then the
reference, then a prompt. Full detail in [secrets-guide.md](secrets-guide.md).

---

## Passwords still do not belong in an INI file

Appliance passwords are supplied at deployment time — interactively, as a
`SecureString`, or resolved from a vault through `[Secrets]` — and are never read
literally from the INI.

Secret-bearing keys that the vendor sections *do* define — `apiServerPassword`,
`sharedSecret`, `pemPrivKey`, `pfxCerts`, `bearerToken`, `clientSecret`,
`privacyPassword`, `communityName` — are read only by the Omnissa module when it builds
`settingsJSON`. This project:

- **omits** them from `Export-UagIni` output unless you pass `-IncludeSecrets` — but
  writes a *reference* through, because a reference is not a secret and dropping it would
  silently break every generated file in a batch;
- **refuses** a CSV column whose name looks secret-bearing, unless every value in it is a
  reference. One literal among them is refused by column and row, without quoting the
  value;
- **redacts** them from every log line, error message, stage result and job record.

The exemption is drawn on the value, not the name, and only when the scheme names a
registered provider — so a password that happens to look like a reference
(`Passw0rd:letmein`) is still treated as a secret.

Keep any INI file that contains a literal secret out of version control and in a
directory with restricted permissions. A file that contains only references does not need
that treatment, which is the point. See [SECURITY.md](../SECURITY.md).
