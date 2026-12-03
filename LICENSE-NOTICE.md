# Licence notice

## The repository licence is not yet decided

There is deliberately **no `LICENSE` file** in this repository yet. The code carries no
licence grant, which means the default applies: all rights reserved, and nobody has
permission to copy, modify or redistribute it.

That needs a decision from the repository owner before any release is published as
open source. Until then, treat this as *source available for review and for your own lab
use*, not as open source.

### The decision to make

| Option | Suits |
| --- | --- |
| **MIT** | Maximum adoption. Anyone may use it, including commercially, with attribution |
| **Apache-2.0** | Same, plus an explicit patent grant and a clear contribution clause. The usual choice for infrastructure tooling |
| **GPL-3.0** | Derivative works must stay open. Unusual for a PowerShell module people will want to vendor into internal tooling |
| **Keep it closed** | Fine, but then `CONTRIBUTING.md` should say so and the repository should not be presented as a community project |

Recommendation: **Apache-2.0**, for the patent grant and the contribution clause. MIT is
the reasonable alternative if simplicity matters more.

Contributors are told in [CONTRIBUTING.md](CONTRIBUTING.md) that their contribution may be
released under whichever OSI-approved licence is chosen, so that choice is not blocked.

---

## What this project does NOT include

Nothing from Omnissa is redistributed here. Not in the repository, not in a release
package, not in a test fixture, not in a screenshot:

| Not included | Where to get it |
| --- | --- |
| UAG appliance images (`.qcow2`, `.ova`, `.vhdx`) | Omnissa Customer Connect, under your own entitlement |
| The UAG PowerShell Scripts bundle (`uagdeploy.psm1`, `uagdeploy*.ps1`) | Omnissa Customer Connect |
| Omnissa documentation text | Omnissa, publicly |

This project **calls** the vendor module when you point it at your own copy, in a separate
process, and reads nothing out of it except the `settingsJSON` value it returns. That is
ordinary use of software you are licensed to run, not redistribution.

`.gitignore` excludes `*.psm1`, `*.qcow2`, `*.vhdx`, `*.ova` and `*.vmdk` so a vendor file
cannot be committed by accident. Review every commit anyway.

### What was derived from the vendor bundle, and how

This project reproduces **facts about an interface**, not code:

- the names of the UAG cloud-init settings, the order in which the vendor scripts emit
  them, and the condition under which each is emitted;
- that `settingsJSON` is emitted last and must not be re-serialised;
- the shape of the `#cloud-config write_files` document, including its six-space
  indentation;
- the 1000-character Hyper-V Key-Value Pair limit and the `key.0`, `key.1` chunk naming;
- that `uagdeployopenshift.ps1` writes `/var/lib/cloud/instances/user-data.txt` while
  `uagdeployntnx.ps1` writes the singular `/var/lib/cloud/instance/...`.

These are the interface the appliance exposes. Reproducing them is what makes
interoperability possible, and it is why `Payload.ps1` cites its source in comments. No
vendor source code was copied.

---

## Third-party dependencies

None at runtime, by design.

| Used | Source | Why it is not a dependency |
| --- | --- | --- |
| PowerShell 7.2+ | the platform | required, not bundled |
| OpenSSH `ssh` / `scp` | Windows optional feature, or the OS | required for Proxmox, not bundled |
| Hyper-V PowerShell module | Windows optional feature | required for Hyper-V only |
| Windows PowerShell 5.1 | part of Windows | required for the Hyper-V KVP helper only |
| Pester 5 | PowerShell Gallery | tests only |
| PSScriptAnalyzer | PowerShell Gallery | CI only |

Nothing is vendored, nothing is downloaded at run time, and there is no `packages` folder
to audit. If that ever changes — the most likely candidate is a KeePassLib build for the
planned KDBX provider — the licence of that library has to be checked and recorded here
**before** it is added, and that is exactly why the KeePass item in
[ROADMAP.md](ROADMAP.md) lists its licence as the open question.

---

## Trademarks

Omnissa, Unified Access Gateway, Horizon and Workspace ONE are trademarks or registered
trademarks of Omnissa, LLC. Proxmox and Proxmox VE are trademarks of Proxmox Server
Solutions GmbH. VMware and vSphere are trademarks of Broadcom. Microsoft, Windows,
Hyper-V and PowerShell are trademarks of Microsoft Corporation. Nutanix, AHV and Prism
are trademarks of Nutanix, Inc. Red Hat and OpenShift are trademarks of Red Hat, Inc.
AlmaLinux is a trademark of the AlmaLinux OS Foundation.

They are used here only to identify the products this tool interoperates with. This
project is not affiliated with, endorsed by or sponsored by any of them.

## No warranty

This software is provided without warranty of any kind. It automates the creation of
security appliances and the handling of their credentials. Read the code, run the dry run,
and use a disposable lab first. See [SECURITY.md](SECURITY.md).
