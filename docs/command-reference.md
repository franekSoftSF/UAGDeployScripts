# Command reference

Every command `UagOrchestrator` exports.

This is the **module's** surface, not the standalone Proxmox scripts'. The module
reproduces the Proxmox procedure across several platforms with state tracking, batches
and a desktop interface, and it is still 0.x: it has not been run against a real node.
For the tooling that has, see [proxmox-standalone.md](proxmox-standalone.md).

A command listed here exists and has tests. That is not the same as having been used
against real hardware — see [providers.md](providers.md) for what each platform's status
actually is.

| Command | What it is for |
| --- | --- |
| `Import-UagIni` / `Export-UagIni` | Read and write vendor-compatible INI, lossless, comments preserved |
| `Get-UagSetting` / `Set-UagSetting` | Read or change one setting |
| `Merge-UagConfiguration` | Layer project defaults < template < appliance overrides |
| `Get-UagEffectiveConfiguration` | One redacted row per setting, with provenance |
| `Get-UagApplianceSetting` | Every setting in a definition: which kind it is, and who reads it |
| `Get-UagApplianceSettingChoice` | The keys a section defines, so adding one is a choice rather than a spelling test |
| `Set-UagApplianceSetting` | Change settings and write back losslessly, keeping comments and untouched sections |
| `Get-UagProvider` | Per-platform capability matrix and support status |
| `New-UagSettingsJson` | Build settingsJSON with the Omnissa module, in a child process |
| `New-UagUserData` | Build the cloud-init seed |
| `Register-UagImage` / `Get-UagImage` / `Remove-UagImage` | Local image catalog with checksums |
| `Import-UagImage` | Stage an image onto a Proxmox node, nothing else |
| `Save-UagImage` | Fetch an image from a URL, resume an interrupted transfer, verify before keeping it |
| `Get-UagImageSource` | Which Customer Connect page to open, and which file to take for which platform |
| `Register-UagHostKey` | Record a node's SSH host key after showing its fingerprint |
| `New-UagSshTarget` / `Invoke-UagSshCommand` / `Copy-UagFileToTarget` | The SSH/SCP transport, usable directly |
| `Test-UagConfiguration` | Parse report, local validation, platform preflight |
| `Invoke-UagDeployment` | Deploy one appliance, end to end |
| `Invoke-UagBatchDeployment` | Deploy many, sequential or bounded parallel |
| `Import-UagApplianceCsv` | Generate one INI per CSV row from a template |
| `Get-UagSecretProvider` | Which secret vaults this build can read, and whether the tool is here |
| `Unlock-UagSecretVault` / `Lock-UagSecretVault` / `Get-UagSecretVault` | Open one vault for the session, close it, report it |
| `Get-UagSecret` | Resolve one reference to a SecureString. No plain-text switch, by design |
| `Get-UagSecretEntry` | What is in the vault, names only, never a value |
| `Get-UagSecretReference` / `Test-UagSecretReference` | The references an INI declares, and whether they resolve |
| `Export-UagSecretAttachment` | Write a PFX or PEM from the vault into the restricted directory |
| `Test-UagHealth` | VM state, guest agent, Admin UI TLS, what is still unverified |
| `Get-UagDeploymentState` | Redacted history of every run, for retry and reconciliation |
| `Remove-UagDeployment` | Remove exactly what one job created, nothing else |
| `Get-UagLogPath` / `Write-UagLog` / `Protect-UagSecretString` | The audit log, writing to it, and the redactor it uses |

Every command has full help:

```powershell
Get-Help Invoke-UagDeployment -Full
```

---

Moved out of the README in 1.0.1, when the README became a document about the Proxmox
scripts. A contract test asserts every exported command appears here, so the list cannot
quietly fall behind the module.
