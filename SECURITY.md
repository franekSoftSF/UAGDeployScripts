# Security

This tool handles the root and administrator passwords of a security appliance, and
potentially its TLS private keys and backend credentials. This document says what it does
with them, what it deliberately does not claim, and where the real risks are.

## Reporting a vulnerability

Open a GitHub issue for anything that is not itself exploitable. For something that is,
include no exploit detail in the issue — say that you have found something and ask for a
contact. There is no bug bounty; this is a community project with no warranty.

---

## What is secret here

`Protect-UagSecretString` classifies a setting name as secret-bearing when it matches any
of: `password`, `passwd`, `pwd`, `secret`, `sharedsecret`, `bearertoken`, `token`,
`privkey`, `privatekey`, `pfx`, `keystore`, `passphrase`, `credential`, `apikey`,
`accesskey`, `clientsecret`, `communityname`, `settingsjson`, `encodedcredentials`,
`userdata`, `user-data`.

Deliberately broad. A false positive only costs log readability; a false negative writes a
password to disk.

`settingsJSON` is treated as secret in full, because it can contain PEM private keys, PFX
material, AirWatch API passwords, RADIUS shared secrets and SNMP community strings.

---

## How secrets are handled

### They never live in an INI file. A reference may.

Appliance root and administrator passwords are supplied at deployment time —
interactively, as a `SecureString`, or resolved from a vault — and are never read from an
INI file.

What an INI file may hold is a *reference*: `rootPassword=keepass:UAG Lab/uag-edge-01`
names where a secret lives and contains none of it, so it is committed and reviewed like
any other setting. References live in `[Secrets]`, which is this project's own section
and which no Omnissa script reads, so a reference cannot reach the vendor module as if it
were a password.

The distinction is enforced rather than assumed:

- a value in `[Secrets]` that is not shaped like a reference **fails validation**, and
  the error never repeats the value;
- `Test-UagSecretValue` exempts a value from secret handling only when its scheme names a
  **registered provider**, so a password that happens to look like a reference
  (`Passw0rd:letmein`) is still treated as a secret;
- a CSV column of references is allowed; one literal among them is refused by column and
  row, again without quoting the value.

Resolved values are `SecureString`, converted as late as possible. `Get-UagSecret` has no
plain-text switch.

Secret-bearing keys that the vendor sections *do* define are read only by the Omnissa
module when it builds `settingsJSON`. This project:

- **omits** them from `Export-UagIni` output unless you pass `-IncludeSecrets`, and writes
  a marker comment so the omission is visible;
- **refuses** a CSV column whose name looks secret-bearing, because a CSV is the file
  most likely to be shared or committed;
- **redacts** them from every log line, error message, stage result and job record.

### Redaction happens on the way out, everywhere

Every string heading for the audit log, an exception message, a stage result, an exported
INI or a persisted job record passes through `Protect-UagSecretString`, which handles:

- `key=value` lines, including the `--prop:key=value` form ovftool uses;
- JSON properties, `"key": "value"`;
- PEM private key blocks;
- credentials embedded in a URL — an ovftool target looks like
  `vi://administrator@vsphere.local:PASSWORD@vcenter.example.com/DC1`, where the userinfo
  itself contains an `@`.

Tests assert each of these, and that a secret never reaches the log file or a job record.

### Plaintext lifetime is kept short, and bounded

The cloud-init seed and the Hyper-V key/value payload contain the appliance passwords in
clear text. They exist on disk only:

- inside a per-user restricted directory under `%LOCALAPPDATA%\UagOrchestrator`
  (ACL replaced with a single full-control entry for the current account on Windows, mode
  700 elsewhere);
- for the duration of one upload or one helper invocation;
- and are overwritten with zeros and deleted in a `finally` block.

`SecureString` is converted to plain text only inside one short-lived scope, with the
unmanaged BSTR zeroed immediately.

### Transfer and remote storage

- `scp` over SSH, with host key verification **on** by default.
- Uploaded to a temporary name, then moved into place with `install -m 600`, so the file
  is never briefly world-readable and an interrupted transfer never leaves a half-written
  seed where Proxmox would read it.
- The directory is created `install -d -m 700` **before** anything secret lands in it.
- The uploaded seed's digest is read back from the node and compared. A mismatch aborts:
  a seed that differs from what was reviewed is a seed nobody has reviewed.
- In the appliance, the key/value file is written mode **0600**. The vendor scripts use
  `0644`, which leaves appliance passwords readable by any local account until UAG
  consumes the file.

---

## What this project does NOT claim

Stated plainly, because these are the claims security tooling most often overstates.

**No secure erasure.** Overwriting a file with zeros and deleting it does not reliably
destroy the data. On SSDs, copy-on-write filesystems, thin-provisioned storage, snapshots
and backups the old blocks can survive. `qm destroy --purge` is not secure erasure either.

**No guaranteed memory hygiene.** .NET copies and moves strings. The unmanaged BSTR behind
a `SecureString` is zeroed, but the resulting `System.String` stays on the managed heap
until the garbage collector reclaims it, and may have been copied in the meantime. A
`SecureString` in a managed runtime is a speed bump, not a vault.

**Redaction is defence in depth, not a guarantee.** The classifier is a regex over setting
names. An unknown future key named in a way it does not match would not be redacted. The
rule the code follows is: do not put a secret into a string that is going to be logged.
Redaction is the second line.

**No FIPS, NIAP, STIG or FedRAMP claim.** Nothing here was evaluated against any of them,
and nothing here bypasses a UAG security control.

**No official support.** Not an Omnissa product, not endorsed by Omnissa. Proxmox VE is
not a platform Omnissa lists as supported for Unified Access Gateway.

---

## Transport security

### Host keys are verified by default

```
StrictHostKeyChecking=yes
UserKnownHostsFile=<your known_hosts>
BatchMode=yes
NumberOfPasswordPrompts=0
PreferredAuthentications=publickey
```

`Register-UagHostKey` fetches the key, prints its fingerprints, tells you how to verify
them on the node console, and refuses to replace an existing entry without `-Force`.

`sshSkipHostKeyVerification=true` (or `-SkipHostKeyVerification`) disables this. It warns
every time, and the warning says what is at stake: the seed you are about to upload holds
the appliance passwords, so a man-in-the-middle on the management network reads them. Use
it only in a disposable isolated lab, if at all.

### A vault master password, and what holding it costs

`keepassxc-cli` is stateless: it opens the file, reads, and exits. So an unlocked vault
means this process holds the master password as a `SecureString` for as long as it stays
unlocked. That is a real exposure and it is the price of not prompting once per
appliance.

What is done about it:

- the master password reaches the child process on **stdin**, marshalled to unmanaged
  memory, copied into a `char[]`, written, and both cleared immediately
  (`Invoke-UagProcess -SecureStandardInput`). It is never a `[string]`, which cannot be
  cleared, and never an argument;
- the session holds its **own copy**, so `Lock-UagSecretVault` never disposes an object
  the caller still owns;
- the vault locks itself after 30 minutes idle by default, checked when a secret is next
  requested rather than on a timer — a background thread zeroing a credential halfway
  through a deployment stage would be worse than the exposure it prevents;
- a failed unlock keeps nothing.

What is **not** promised: on Linux and macOS a `SecureString` is not encrypted at all,
only wrapped — .NET obfuscates it on Windows only. A value read back from a child
process arrives as a .NET string that cannot be erased. Neither is fixable from here.
`Lock-UagSecretVault` exists so the window can be closed deliberately.

An exported attachment (`Export-UagSecretAttachment`) is written in the clear into the
restricted directory, mode 700, and you are warned. Deleting it is the caller's job.

### No passwords on command lines, ever

`BatchMode=yes` and `NumberOfPasswordPrompts=0` mean a missing key fails fast rather than
prompting. No password is ever passed as an argument, which would put it in the process
table and in shell history.

### TLS probing does not trust what it reads

`Test-UagManagementEndpoint` performs a TLS handshake with validation suppressed, purely
to read the certificate the appliance presents, and sends **nothing** — no credentials, no
HTTP request. Suppressing validation is safe there because the result is reported to you
for identification, never used to authenticate. There is no blanket certificate bypass
anywhere else.

---

## Command injection

`ssh` concatenates its arguments and hands the result to the remote login shell. Every
value that originates in a configuration file is therefore quoted for POSIX `sh` by
`ConvertTo-UagShellArgument`, and remote commands are built from an argv array rather than
by string interpolation.

A test runs each quoted value through a **real** `sh` and asserts the shell reproduces it
byte for byte, including `$(touch /tmp/x)`, backticks, `;`, `|`, `&`, `>`, `*`, `$HOME`
and embedded single quotes — and then asserts nothing was executed.

A NUL byte in a value is rejected rather than quoted.

Identifiers are additionally validated by pattern before use: VMID is an integer in
range, storage and bridge names match a restricted character class, VLAN ids are 1–4094,
MAC addresses are checked, and a remote path must be absolute.

---

## Least privilege

**Hypervisor account.** Proxmox `qm` needs root. If that is unacceptable, use
`sshUseSudo=true` with passwordless sudo restricted to `qm`, `pvesm`, `qemu-img`,
`install`, `sha256sum` and `rm`. Use a dedicated key for this, not your personal one.

**Appliance.** Leave `sshEnabled=false` and use the console. If you must enable SSH, set
`sshPasswordAccessEnabled=false` and `sshKeyAccessEnabled=true`. Enabling root SSH to run
diagnostics is not part of this tool and is not recommended.

**Vendor accounts.** For vSphere, write `PASSWORD` in upper case in the `target` so the
vendor script prompts instead of storing the password in the file. For OpenShift prefer
`bearerToken` over a password.

---

## Fail-closed behaviour

| Situation | Behaviour |
| --- | --- |
| Preflight finds any blocking problem | stop before a single change |
| VMID already exists | refuse; never overwrite a VM |
| Target disk already exists (Hyper-V) | refuse; never overwrite a disk |
| Staged image exists with a different digest | refuse; never overwrite an image it did not place |
| Declared SHA-256 does not match | refuse to deploy |
| Uploaded file's digest does not match | abort |
| `qm config` lacks the SMBIOS identification | abort **before** `qm start` |
| `qm config` lacks the requested VLAN tag, or has one not asked for | abort **before** `qm start` |
| Hyper-V VLAN read-back disagrees | throw; never start the appliance |
| Capability declared `Untested` | refuse unless `-AcceptUntested` |
| Capability declared `NotSupported`, or undeclared | always refuse |
| Address mode no vendor cloud-init script supports | refuse, with the reason |
| A value contains a newline | refuse; it would silently corrupt the payload |

---

## Cleanup scope

Every stage that creates something records it on the job's `Owned` list, which is
persisted (redacted) with the job record. `Remove-UagDeployment` acts on **that list
only**, so it structurally cannot destroy infrastructure that existed before the job.

The staged image is deliberately never owned: it is shared between deployments and was
almost certainly there first.

Tests assert that cleanup touches only the owned VM and snippet, never a pre-existing
VMID, and never the staged image.

---

## Local data

| What | Where | Contains secrets |
| --- | --- | --- |
| Audit log | `%LOCALAPPDATA%\UagOrchestrator\logs\` | no — redacted on the way in |
| Job records | `%LOCALAPPDATA%\UagOrchestrator\state\` | no — the seed is a digest only |
| Image catalogue | `%LOCALAPPDATA%\UagOrchestrator\images.json` | no — paths and digests |
| Seed / KVP working directories | `%LOCALAPPDATA%\UagOrchestrator\seed-*`, `kvp-*` | **yes, briefly** — zeroed and deleted in `finally` |

The whole tree is created with restricted permissions. Relocate it with
`UAG_ORCHESTRATOR_HOME`, for example onto an encrypted volume. If the permission hardening
fails you get a warning that says not to put secrets there until it is fixed — treat that
as a stop.

---

## Treat these as sensitive

- the seed snippet on the node, and the generated cloud-init drive
- Proxmox and Hyper-V backups and snapshots of an appliance
- appliance logs, and `firstboot_error`
- any INI file containing vendor secret keys
- any screenshot of a terminal that has displayed a seed

---

## Secrets in Git

`.gitignore` excludes `*.ini` (except the examples), `*.yaml`, `*.json`, `*.pem`, `*.key`,
`*.pfx`, `*.p12`, `*.qcow2`, `*.vhdx`, `*.ova`, `*.vmdk`, `*.psm1`, `*.log` and the
`vendor/` and `uagdeploy/` directories.

Review every commit anyway. `.gitignore` is a convenience, not a control.

Do not commit vendor binaries or vendor module source: this project redistributes no
Omnissa code or images, and that is a licensing matter as much as a security one. See
[LICENSE-NOTICE.md](LICENSE-NOTICE.md).

---

## Residual risks, listed

1. **Proxmox is not a supported platform.** The SMBIOS workaround is deliberate platform
   misidentification. Future UAG releases may behave differently, or refuse.
2. **The appliance passwords traverse the network to the node** inside the seed. SSH
   protects them in transit; host key verification is what makes that true.
3. **The seed sits on the node** until you remove it, readable by root. Root on the
   Proxmox node is equivalent to root on the appliance anyway.
4. **The Hyper-V KVP payload is written by a Windows PowerShell 5.1 child process** from a
   file in the restricted directory. That file is zeroed and deleted, which is not secure
   erasure.
5. **The native Hyper-V provider is unverified.** Treat its first run as an experiment.
6. **`-AcceptUntested` lowers a real guard.** It exists so unverified paths can be
   exercised in a lab, not so they can be used in anger.
7. **No code signing.** Verify the release package digest against `SHA256SUMS.txt`, and
   read the source — it is PowerShell, all of it is readable.
