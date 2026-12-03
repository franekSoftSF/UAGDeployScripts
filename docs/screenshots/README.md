# Screenshots

This repository ships **no invented screenshots**. A screenshot of a deployment that never
happened is worse than no screenshot: it is a claim the project cannot support, and the
README is careful not to make claims like that.

What is here instead:

- this list of the screens worth capturing, with the exact command for each;
- `scripts/New-Screenshots.ps1`, which writes real transcripts for the four that need no
  lab at all, straight from your own machine;
- the file names [proxmox-guide.md](../proxmox-guide.md#screenshots) already references, so
  images appear in the documentation as soon as you drop them in.

If you capture a set from your own lab, a pull request adding them is very welcome — see
[CONTRIBUTING.md](../../CONTRIBUTING.md), and read the redaction checklist below first.

---

## The set

### No lab required

These four run on any machine with the module imported. `New-Screenshots.ps1` writes each
one to `*.txt` next to this file; capture the terminal as a PNG with the same base name.

| # | File | Command |
| --- | --- | --- |
| 00 | `00-providers.png` | `Get-UagProvider \| Format-Table Name, Mode, Status -AutoSize` |
| 03 | `03-preflight.png` | `(Test-UagConfiguration -Path .\examples\proxmox-single.ini -Local).Checks \| Format-Table -AutoSize` |
| 09 | `09-capability-matrix.png` | `Get-UagProvider -Name Proxmox -Capability \| Format-Table -AutoSize` |
| 10 | `10-csv-fanout.png` | `Import-UagApplianceCsv -Path .\examples\batch\appliances.csv -Template .\examples\batch\template.ini -OutputDirectory .\out -Validate -Force \| Format-Table Appliance, Row, Valid` |

### Lab required

| # | File | What it shows | How |
| --- | --- | --- | --- |
| 01 | `01-proxmox-snippets-storage.png` | Proxmox **Datacenter → Storage → local**, with `snippets` ticked alongside the existing content types | Proxmox web UI |
| 02 | `02-register-hostkey.png` | `Register-UagHostKey` printing the fingerprints and asking you to confirm them | `Register-UagHostKey -HostName pve-lab` |
| 04 | `04-dry-run-plan.png` | The resolved plan: `SMBIOS type 1`, the `cicustom` line, the `net0` line with its VLAN tag | `Invoke-UagDeployment -Path .\my-uag.ini -WhatIf` |
| 05 | `05-deployment.png` | A full run: stage image, upload seed, create, verify, start | `Invoke-UagDeployment -Path .\my-uag.ini -Start -Wait` |
| 06 | `06-qm-config.png` | `qm config 901` with `smbios1`, `ide2`, `cicustom` and `net0` visible | `ssh root@pve-lab "qm config 901"` |
| 07 | `07-appliance-console.png` | The UAG console after first boot, showing `dmidecode` reporting `RedHat`/`OpenShift` and an empty `firstboot_error` | Proxmox console |
| 08 | `08-admin-ui.png` | The UAG Admin UI at `https://<ip>:9443/admin/` | browser on the lab network |
| 11 | `11-hyperv-vlan.png` | `Get-VMNetworkAdapterVlan` showing `Access` and the VLAN id the INI asked for | `Get-VM -Name uag-hv-01 \| Get-VMNetworkAdapter \| Get-VMNetworkAdapterVlan \| Format-Table` |
| 12 | `12-batch-summary.png` | The batch summary: definitions, deployed, failed, skipped | `Invoke-UagBatchDeployment -Path .\generated -Mode Parallel -MaxConcurrency 2 -Start` |

### The desktop interface

No lab is needed for any of these: the interface is read-only, every screen is reachable
on a plain workstation, and four of the five show something real with no node at all.
Start it with `.\Start-UagGui.ps1`, maximise the window, and capture the content area.

| # | File | Screen | What to have on screen |
| --- | --- | --- | --- |
| 13 | `13-gui-hypervisors.png` | Hypervisors | Proxmox selected, so the capability list shows the mix of `Implemented`, `Untested` and `NotSupported` that the legend explains |
| 14 | `14-gui-appliances.png` | Appliances | The `examples` folder loaded and validated offline, with one row selected so its checks and resolved plan are visible |
| 15 | `15-gui-image-library.png` | Image library | At least one catalogued image. Needs a UAG image on disk, not a lab |
| 16 | `16-gui-history.png` | History | A run selected, with its stages and the `Resources this run created` panel. Needs one real or dry run first |
| 17 | `17-gui-settings.png` | Settings | The tools table and the bundle state |

Capture 13 and 14 in the dark theme and one of the others in the light theme, so the
documentation shows both. Everything in 13, 14 and 17 is read from your own machine, so
apply the redaction checklist below to 14 (file paths), 15 (image paths) and 16 (node
names and VMIDs) exactly as you would to a terminal capture.

Numbers 01–08 are the set the Proxmox guide links to. 09–12 are extras for the README and
the Hyper-V guide. 13–17 are for [gui-guide.md](../gui-guide.md).

---

## Redaction checklist

Before you commit an image, check every one of these. A screenshot leaks far more than
people expect.

- [ ] **No real IP addresses or host names.** Use RFC 5737 documentation ranges
      (`192.0.2.0/24`, `198.51.100.0/24`, `203.0.113.0/24`) or RFC 1918 private ranges in
      the lab you capture from, so there is nothing to blur.
- [ ] **No seed content.** Never capture a terminal that has `cat`-ed a snippet, a
      `user-data.txt`, or a `settingsJSON` value. Those hold the appliance passwords in
      clear text.
- [ ] **No password prompts mid-typing**, and no shoulder-surfable password manager.
- [ ] **No certificate or private key content**, and no PFX passphrase.
- [ ] **No real customer, domain or organisation names** — in the window title, the
      prompt, a browser tab, a bookmark bar or a taskbar notification.
- [ ] **No SSH host key fingerprints from a real node.** Screenshot 02 is the exception
      and should come from a disposable lab node you then destroy.
- [ ] **No vendor binaries, vendor module source or Omnissa Customer Connect pages.**
- [ ] **Full-screen captures only if the whole screen is clean.** A window capture is
      usually safer.
- [ ] Open the final PNG and read every line of it before committing.

## Conventions

- PNG, captured at 100% zoom, no scaling artefacts.
- 1200–1600 px wide. Wider than that and GitHub scales it down to illegibility.
- A dark terminal theme matches the rest of the documentation, but either is fine.
- Crop to the content. No desktop wallpaper, no taskbar.
- Name the file exactly as the table above says, so the existing documentation links
  resolve.
- Mention the UAG release and the platform version in the pull request, not in the image.
