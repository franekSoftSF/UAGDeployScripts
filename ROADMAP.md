# Roadmap

Honest status first: this is a community project whose Proxmox procedure was performed by
hand once, and whose code has never been verified end to end against a real platform by
an automated test. Everything below is ordered by what would reduce that gap fastest.

## Now (v0.3.x) — verification, not features

The most valuable work here is not new code.

- [ ] **A real Proxmox lab run of the automated path.** The procedure was verified by
      hand; the code that reproduces it has not been. Until that happens, the Proxmox
      provider's `Implemented` capabilities rest on mocks.
- [ ] **A real Hyper-V host run.** Every native Hyper-V capability is `Untested`. One
      successful run with VLAN tagging would move several of them.
- [ ] Multi-NIC on Proxmox: `Untested` to verified, or documented as broken.
- [ ] DHCPV4 on Proxmox: `Untested` to verified.
- [ ] VMDK and OVA conversion on the node: `Untested` to verified, or removed.
- [ ] Disk resize after import: find out whether UAG grows its own filesystem. If it does
      not, say so and drop the setting.
- [ ] A real ten-appliance batch run, sequential then parallel, with the image reused.

Reports from other people's labs count for all of the above. See
[CONTRIBUTING.md](CONTRIBUTING.md) and [docs/lab-validation.md](docs/lab-validation.md).

## Next (v0.4) — secret management

- [ ] **KeePass (KDBX) secret provider.** A provider interface — `Unlock`, `Lock`,
      `ResolveSecret`, `ResolveAttachment`, `ListEntries` — so an INI holds a *reference*
      such as `rootPassword=keepass://<entry uuid>` rather than a value, and the vault is
      opened once per run. Needs a licence-compatible KeePassLib build, which is the open
      question. PFX attachments and a separately held PFX password are part of it.
- [ ] Certificate inspection without exposing private keys: expiry, chain, key match and
      intended usage, reported before deployment rather than discovered after it.
- [ ] Non-interactive unlock as a separate, explicitly configured mechanism. Interactive
      stays the default; an unattended run has to be a deliberate decision.
- [ ] `Microsoft.PowerShell.SecretManagement` as an alternative provider, which brings
      Azure Key Vault and the rest for free.

## Later (v0.5) — scale and reporting

- [ ] Retry a failed deployment from the stage it failed at, using the recorded job
      state, skipping stages that already succeeded.
- [ ] Project files: one document describing many appliances with real inheritance,
      instead of a template plus a CSV.
- [ ] Richer service-specific health checks where UAG exposes them, each clearly labelled
      verified or unverified.
- [ ] An HTML deployment report generated from the job records, for change tickets.
- [ ] Import an existing appliance's exported settings back into a vendor-compatible INI,
      so a running deployment can be captured.

## Maybe (v0.6+) — a GUI

- [ ] WPF desktop interface on PowerShell 7 with STA, background runspaces and
      dispatcher-safe updates, consuming exactly the same public commands as the CLI.
      Screens: dashboard, projects, appliance grid, templates, image library,
      hypervisors, vault, certificates, deployment wizard, monitor, history, settings.
- [ ] Real stage progress with task ids and timestamps. No fabricated percentages.
- [ ] Light and dark themes, localisation-ready resources, English as the source
      language.

A GUI comes explicitly **after** verification and secret management. A polished interface
over unverified providers would make the project less trustworthy, not more.

## Not planned, and why

| Not doing | Why |
| --- | --- |
| Reimplementing the vSphere, Nutanix or OpenShift APIs | The vendor scripts are the supported path and track each UAG release. A second, unsupported code path adds risk and no capability |
| Bundling vendor images or vendor scripts | Licensing. Users supply their own |
| An upgrade path for a deployed appliance | UAG's upgrade story is the vendor's. Deploy a new appliance |
| Claiming FIPS, NIAP, STIG or FedRAMP compliance | Nothing here was evaluated against any of them |
| IPv6 over a cloud-init seed | No Omnissa cloud-init script sends it, and inventing keys is out of scope. Use vSphere |
| Pretending `-OnError Stop` can cancel dispatched parallel work | PowerShell cannot. The documented behaviour is "schedule no further waves" |
| Any secure-deletion claim | Not achievable on SSDs, thin storage, snapshots or backups |

## Version history

See [CHANGELOG.md](CHANGELOG.md).
