# Contributing

## The most valuable contribution is a lab report

Not code. This project's single biggest weakness is that **nothing in it has been verified
end to end against a real platform by an automated test.** The Proxmox procedure was
run end to end by `scripts/proxmox/Import-UagProxmox.ps1` on Proxmox VE 9.2.2 with UAG
26.09.1, single NIC and static IPv4, and confirmed from the appliance's exported
settings. Multi-NIC, VLAN tagging, certificates, Workspace ONE and the larger sizes are
covered by tests and have never run on hardware. The `UagOrchestrator` module reproduces
the same procedure but has not been run against a real node. The native Hyper-V provider
has never run on a real host.

So if you run this against your lab and tell us what happened, you have done more for the
project than most pull requests would. **Including, and especially, if it failed.**

Use the template at the end of [docs/lab-validation.md](docs/lab-validation.md). Redact
addresses, host names, certificates and anything secret first.

What moves a capability from `Untested` to `Implemented` is a report, not an opinion.

---

## Before you open a pull request

```powershell
.\scripts\Invoke-Tests.ps1
```

All 224 tests must pass. Then:

```powershell
Invoke-ScriptAnalyzer -Path .\src -Recurse -Severity Error,Warning
```

CI runs both on Windows and Linux.

---

## Rules that are not negotiable

These are the properties the project trades on. A change that breaks one of them will not
be merged, however useful it otherwise is.

### Never invent a UAG setting

Every key that reaches an appliance must be traceable to the Omnissa `uagdeploy` bundle or
to the *Deploying and Configuring Omnissa Unified Access Gateway Guide*. If you add one,
say in the commit message which vendor script emits it and under what condition.

A setting that is plausible but unverified goes in `$script:UagUserDataUnverifiedKeys`,
behind `-AllowUnverifiedKeys`, and is named in a warning.

### Never overstate a capability

`Implemented` means implemented here **and** exercised. `Untested` means the code exists
and has never run against a real platform. There is no third option that means "it should
work".

The capability gate enforces this and `tests/Orchestration.Tests.ps1` asserts the table
stays consistent with the provider modes. If you add a provider stage, declare it
`Untested` and let a lab report promote it.

### A dry run changes nothing

Any call that mutates remote state must go through `-Mutating`. A test mocks the process
layer to throw if it is reached during a dry run; keep it passing.

### Fail closed

Never overwrite an existing VM, disk, image or snippet. Read the configuration back after
creating something and assert the things that must be right — the SMBIOS identification
and the VLAN tag are both hard stops before the appliance boots, because a gateway on the
wrong network segment is worse than a failed deployment.

### Never log a secret

Anything that may reach a log, an error message, a stage result, an exported INI or a job
record goes through `Protect-UagSecretString`. If you add a secret-bearing setting name,
extend the pattern in `Private/Redaction.ps1` and add a test.

The rule the code follows is: do not put a secret into a string that will be logged.
Redaction is the second line of defence, not the first.

### Quote everything that crosses into a shell

`ssh` hands its command to the remote login shell. Build remote commands from an argv
array and let `Invoke-UagSshCommand` quote each element. Never interpolate a configuration
value into a command string.

### Cleanup acts only on what the job created

Add to `$Context.Owned` when you create something. Never widen `Remove-*OwnedResource` to
act on anything else. The staged image is deliberately never owned.

### Redistribute nothing of the vendor's

No Omnissa images, no Omnissa scripts, no Omnissa module source — not in the repository,
not in a release package, not in a test fixture, not in a screenshot. Users supply their
own. See [LICENSE-NOTICE.md](LICENSE-NOTICE.md).

---

## Style

- **PowerShell 7.2+, Core only.** `Set-StrictMode -Version 3.0` is on; missing properties
  throw, and that is intentional.
- **Advanced functions.** `[CmdletBinding()]`, `[OutputType()]`, typed parameters,
  `SupportsShouldProcess` on anything that changes state.
- **Full comment-based help** on every exported command: synopsis, description,
  per-parameter help, and at least one `.EXAMPLE` that someone could paste.
- **Verb-Noun** names with the `Uag` prefix. Private functions use the same convention and
  are simply not exported.
- **Never shadow a typed parameter with a local variable.** PowerShell variable names are
  case-insensitive and assigning an object to a type-constrained variable silently
  stringifies it. This cost real debugging time once already; see the v0.3.0 changelog.
- **Comments explain why, not what.** If a line looks wrong but is deliberate — a vendor
  quirk, a platform limit, an ordering requirement — say so there, because the next
  person will otherwise "fix" it.
- **Error messages name the fix.** `"Storage 'x' does not allow snippets"` is half an
  error message. Preflight remedies are the standard to match.

---

## Adding a provider

See [docs/providers.md](docs/providers.md#adding-a-provider). In short: register a
descriptor with an honest `Capability` table, implement the stage script blocks from
[docs/architecture.md](docs/architecture.md#the-provider-contract), add an example INI,
and extend `tests/Orchestration.Tests.ps1` — it asserts that every shipped example
resolves to the right provider and that the matrix stays truthful.

Think hard about native versus delegated. If Omnissa ships a script for the platform, the
default answer is delegated, and the burden is on you to say what native buys. For Hyper-V
the answer was "the VLAN, before the first boot"; that was enough. For vSphere there is no
such answer.

## Adding a test

Pester 5. Note the scoping: helper functions must be defined inside `BeforeAll`, not at
script level, or they are invisible at run time.

Mock the **one** function that touches the outside world — `Invoke-UagProcess` for
Proxmox, the Hyper-V cmdlets for Hyper-V — and return realistic output. The fake Proxmox
node in `tests/Proxmox.Tests.ps1` answers `pvesm status`, `/etc/pve/storage.cfg` with real
tabs, `ip -br link`, `pvesh get /cluster/resources`, `qemu-img info --output=json` and
`qm config`. Extend it rather than adding a second fake.

Mocked Hyper-V cmdlets need a stub with a full parameter block: Pester binds a mock's
arguments against the stub's own metadata, so a stub with no parameters fails to bind
before the mock body ever runs.

## Documentation

Documentation changes are welcome on their own. Two things to preserve:

- **Real output only.** The README shows output captured from the tool. If you add
  console output, capture it; do not write what you think it would say.
- **State the limits where the feature is described**, not only in a list at the end.

If you capture screenshots from your lab, read the redaction checklist in
[docs/screenshots/README.md](docs/screenshots/README.md) first, then open the final PNG
and read every line of it before committing.

## Commits

One logical change per commit. A subject line that says what changed and, where it is not
obvious, why. If you fix a bug, say what the wrong behaviour was — the v0.3.0 changelog
entries are the standard.

## Licence

The licence for this repository is not yet decided and needs the owner's approval; see
[LICENSE-NOTICE.md](LICENSE-NOTICE.md). By contributing you agree your contribution can be
released under whichever OSI-approved licence is chosen. Say so in the pull request if
that is a problem for you.
