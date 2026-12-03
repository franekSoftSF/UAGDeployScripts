# Architecture

## The idea the whole project rests on

Reading the Omnissa `uagdeploy` bundle for release 26.09.1 side by side makes one thing
obvious: the appliance has **one** configuration interface, a flat list of key/value
settings, and the per-platform scripts differ almost entirely in how they deliver that
list.

`uagdeployopenshift.ps1` and `uagdeployntnx.ps1` build the *same* document:

```yaml
#cloud-config
write_files:
  - path: /var/lib/cloud/instances/user-data.txt
    content: |
      DNS=192.0.2.53
      defaultGateway=192.0.2.1
      sshEnabled=true
      rootPassword=...
      ipMode0=STATICV4
      ip0=192.0.2.20
      netmask0=255.255.255.0
      settingsJSON={...}
    permissions: '0600'
```

`uagdeploy.ps1` emits the same keys as `--prop:key=value` arguments to `ovftool`.
`uagdeployhv.ps1` writes the same keys as Hyper-V Key-Value Pairs. Different transport,
identical semantics.

So this project has **one payload builder and five transports**:

```mermaid
flowchart LR
    INI["vendor-compatible INI<br/>[General] + provider section"] --> P[New-UagUserData<br/>ordered key/value payload]
    P --> T1[NoCloud snippet<br/>Proxmox VE]
    P --> T2[Hyper-V KVP<br/>Hyper-V native]
    P -. same payload,<br/>built by vendor script .-> T3[Prism cloudInitScript<br/>Nutanix AHV]
    P -. same payload,<br/>built by vendor script .-> T4[cloudInitNoCloud Secret<br/>OpenShift]
    P -. OVF properties,<br/>built by vendor script .-> T5[ovftool --prop<br/>vSphere]
```

The dashed arrows matter. For vSphere, Hyper-V (delegated), Nutanix and OpenShift the
payload is built by the **vendor** script, not by this one. The shared builder exists
here because Proxmox has no vendor script at all, and because the native Hyper-V provider
needs the same ordered list to write as key-value pairs.

## Two provider modes, and why

### Native

This project drives the platform itself, stage by stage. **Proxmox VE** and the native
**Hyper-V** path are native.

Native exists for exactly two reasons:

- **Proxmox**: Omnissa ships no script for it. Without a native provider there is no
  automation at all, only a long manual procedure.
- **Hyper-V**: the vendor script sets no VLAN on any adapter. The only way to have the
  VLAN in place *before the first boot* is to create the VM here.

### Delegated

Omnissa already ships a script, it is the only path they support, and it tracks each UAG
release. Reimplementing vSphere's ovftool invocation or Nutanix's Prism v4 API here would
add a second, unsupported code path and no capability.

So for those platforms this project does the parts the vendor scripts leave out —
validation, image resolution, effective-configuration reporting, bulk runs, audit logging
— and then hands the INI over.

Stated plainly: for a delegated provider, `-WhatIf` validates locally and never contacts
the platform, there is no stage-by-stage progress, and the outcome is reported as
`SucceededUnverified`, because this project cannot inspect what the vendor script created.

## Module layout

```
src/UagOrchestrator/
├── UagOrchestrator.psd1          manifest: exported surface, PS 7.2+, Core only
├── UagOrchestrator.psm1          loader: Private -> Providers -> Public
│
├── Private/                      no exported surface
│   ├── Redaction.ps1             the secret classifier and the redactor
│   ├── Log.ps1                   audit log, restricted data root, stage results
│   ├── Ini.ps1                   vendor-compatible parse, lossless export, merge
│   ├── Payload.ps1               the key order table and the cloud-config renderer
│   ├── Ssh.ps1                   ssh/scp transport, shell quoting, host keys
│   ├── ProviderRegistry.ps1      the provider contract and the capability gate
│   └── Delegation.ps1            vendor bundle resolution, delegated preflight
│
├── Providers/
│   ├── Proxmox.ps1               native, over SSH/SCP
│   ├── HyperV.ps1                native (VLAN) + delegated registration
│   ├── VSphere.ps1               delegated
│   ├── Nutanix.ps1               delegated
│   └── OpenShift.ps1             delegated
│
├── Public/                       the commands
│   ├── New-UagUserData.ps1
│   ├── New-UagSettingsJson.ps1
│   ├── Test-UagConfiguration.ps1
│   ├── Invoke-UagDeployment.ps1
│   ├── Invoke-UagBatchDeployment.ps1
│   ├── Import-UagApplianceCsv.ps1
│   ├── ImageLibrary.ps1
│   └── Operations.ps1            health, job state, scoped cleanup
│
└── Helpers/                      scripts run as separate processes, NOT dot-sourced
    ├── New-VendorSettingsJson.ps1   calls the Omnissa module (it calls Exit)
    └── Set-HyperVKvp.ps1            writes Hyper-V KVPs (needs full WMI, so 5.1)
```

### Why two helper scripts run out of process

**`New-VendorSettingsJson.ps1`.** The Omnissa module calls `Exit` and `CleanExit` on
validation failures. In-process that terminates the operator's session halfway through a
deployment. It also prompts interactively for edge-service secrets, so the child inherits
the console. The result comes back through a file in a per-user restricted directory,
which is then overwritten and deleted.

**`Set-HyperVKvp.ps1`.** The Hyper-V KVP channel is
`Msvm_VirtualSystemManagementService.AddKvpItems`, whose `DataItems` argument takes each
item as a WMI instance in *text* form. Windows PowerShell produces that text correctly
with `[WMIClass]...CreateInstance()` and `PSBase.GetText(1)`, which escapes embedded
quotes and backslashes. `settingsJSON` is full of both, so hand-building that text would
be a silent-corruption bug waiting to happen. Hence Windows PowerShell 5.1, in a child
process.

## The provider contract

A native provider supplies these as script blocks on its descriptor. The orchestrator
calls them in this order and nothing else:

| Stage | Obligation |
| --- | --- |
| `NewTarget` | Build the transport descriptor from the INI (`$null` for a local platform) |
| `Connect` | Prove the target is reachable and is the platform it claims to be |
| `DiscoverCapability` | Read-only inventory. Must be safe to run during a dry run |
| `GetPlan` | Resolve the INI into one concrete, validated plan object |
| `TestPrerequisite` | Check the plan against reality, one row per check, fail closed |
| `StageImage` | Put a usable image where the platform needs it, idempotently |
| `ApplyConfiguration` | Deliver the settings payload |
| `NewAppliance` | Create the appliance, then read the configuration back and assert it |
| `StartAppliance` | Boot it |
| `TestHealth` | Report what is proven and what is not, separately |
| `RemoveOwnedResource` | Remove only what this job created |

Plus `ConfigureAfterStart`, a boolean, because the configuration order is a property of
the platform rather than a choice:

- **cloud-init** (Proxmox): the seed must exist *before* the first boot, so
  `ApplyConfiguration` runs before `NewAppliance`.
- **Hyper-V KVP**: the data exchange channel does not exist until the guest is running,
  so the appliance is started first and configured immediately after.

Either way the VLAN is already correct when the appliance first boots, because that
happens inside `NewAppliance`, before anything starts.

### The capability gate

Every provider declares, per capability, one of four states:

| State | Meaning | Behaviour |
| --- | --- | --- |
| `Implemented` | Implemented here and exercised by tests | Proceeds |
| `Delegated` | Handled by the Omnissa vendor script | Proceeds |
| `Untested` | Code exists, never run against a real platform | Needs `-AcceptUntested`, always warns |
| `NotSupported` | The platform or this project cannot do it | Always throws |

An **undeclared** capability is treated as `NotSupported`. `Invoke-UagDeployment` asserts
`NewAppliance` and `ApplyConfiguration` before it prompts for anything, so an operator is
never asked for an appliance password and only then told the provider is unverified.

This is the mechanism that keeps the README honest. `Get-UagProvider -Capability` prints
the table, the tests assert that the table matches the modes, and nothing can quietly
present an unverified path as working.

## Design decisions worth knowing

### INI compatibility is bug-for-bug

`Import-UagIni` reproduces the Omnissa `ImportIni` function, including where that
function silently drops something — and reports each such case as a warning:

| Vendor behaviour | Reproduced | Reported |
| --- | --- | --- |
| `key=` with an empty value leaves the key **unset** | yes | warning |
| a repeated `[Section]` header **resets** the section | yes | warning |
| a value in double quotes is unwrapped, `\"` unescaped | yes | — |
| `;` is *not* a comment to the vendor parser | — | warning |
| a `key=value` before any section header is ignored | yes | warning |

Unknown sections and unknown keys are preserved verbatim. `Export-UagIni` round-trips
comments, blank lines and order, and writes a key added in memory **inside** its existing
section rather than under a second header — because a second header would be read back as
a duplicate and the vendor parser resets a section on its second header, losing every
original key in it.

### Nothing is invented

`Payload.ps1` holds an explicit, ordered table of the keys the vendor cloud-init scripts
emit, with the condition for each (`Present`, `TrueOnly`, `FalseOnly`, `NotRoot`). A
`[General]` key that is not in that table is:

- reported in `UnrecognisedKeys`, never silently dropped;
- emitted only with `-AllowUnverifiedKeys`, and then named in a warning.

One real divergence between the vendor scripts is carried as a setting rather than
guessed: `uagdeployopenshift.ps1` writes `/var/lib/cloud/instances/user-data.txt`
(plural), `uagdeployntnx.ps1` writes `/var/lib/cloud/instance/...` (singular). The plural
form is the default because it is what this project verified on Proxmox;
`[Orchestrator] userDataPath` overrides it.

### Dry run means dry run

`-WhatIf` sets `DryRun` on the transport descriptor. Every call that changes remote state
must be marked `-Mutating`, and a mutating call against a dry-run target is reported as
planned and **never executed**. Read-only discovery still runs, because a dry run that
cannot see the target cannot tell you anything useful.

A test asserts this by mocking the process layer to throw if it is ever reached during a
dry run.

### Command injection

`ssh` concatenates its arguments and hands the result to the remote login shell, so every
value that comes from a configuration file is quoted for POSIX `sh` with
`ConvertTo-UagShellArgument`. Remote commands are built from an argv array, never from
string interpolation. A test runs each quoted value through a real `sh` and asserts the
shell reproduces it byte for byte, including `$(...)`, backticks, `;`, `|`, `*` and
embedded quotes.

### Secrets

Three layers:

1. **Classification.** One broad regex decides which setting names carry secrets. A false
   positive only costs log readability.
2. **Redaction.** Everything heading for a log, an error message, an exported INI, a
   stage result or a job record goes through `Protect-UagSecretString`, which handles
   `key=value`, JSON properties, PEM private key blocks and credentials embedded in URLs
   such as an ovftool target.
3. **Lifetime.** A plaintext payload exists on disk only inside a per-user restricted
   directory, is uploaded with mode 600, and is overwritten and deleted in a `finally`
   block. `SecureString` is converted to plain text only inside one short-lived scope.

This is defence in depth, not a guarantee: managed runtimes copy strings, and overwriting
a file is not secure deletion. [SECURITY.md](../SECURITY.md) says so explicitly.

### Ownership, for cleanup

Every stage that creates something records it on the context's `Owned` list. A job's
state record persists that list, redacted. `Remove-UagDeployment` acts on *that list
only*, so it structurally cannot destroy infrastructure that existed before the job. The
staged image is deliberately never owned: it is shared between deployments and was almost
certainly there first.

## Testing strategy

224 Pester tests, all against mocks. Three kinds:

**Contract tests** pin what reaches an appliance: the exact key order, the six-space
indentation, `settingsJSON` last and byte-for-byte unmodified, the vendor emission rules
for each key.

**Fake-platform tests** mock the one function that touches the outside world
(`Invoke-UagProcess` for Proxmox, the Hyper-V cmdlets for Hyper-V) and answer with
realistic output: `pvesm status`, `/etc/pve/storage.cfg` with tabs, `ip -br link`,
`pvesh get /cluster/resources`, `qemu-img info --output=json`, `qm config`. A full
deployment runs against this and the exact command sequence is asserted, including that
`ApplyConfiguration` precedes `NewAppliance.Create`, and that a missing VLAN tag in the
read-back aborts *before* `qm start`.

**Adversarial tests** assert the safety properties: a mutating command never runs during
a dry run, cleanup never touches a resource it does not own, a secret never reaches the
log or the job record, and the shell quoting survives a real shell.

What the tests do **not** do is prove the tool works against your hypervisor. See
[lab-validation.md](lab-validation.md).
