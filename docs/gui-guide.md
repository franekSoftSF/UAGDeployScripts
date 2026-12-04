# The desktop interface

```powershell
.\Start-UagGui.ps1
```

Windows only. The command line does everything this does and more, and works everywhere.

## What it is for

A deployment goes wrong for a small number of reasons, and almost all of them are
knowable before anything is created: the storage does not accept snippets, the bridge
does not exist, the VMID is taken, the image on the node is not the image you think it
is, the vendor bundle is not where the INI says. Finding those on the command line means
reading output. Finding them here means reading a table.

So this phase of the interface is the part that **inspects, validates, edits and
reports**. It cannot create, change or remove anything on a **hypervisor**, and it says
so on its own front page rather than hiding a disabled button somewhere.

The word is 'hypervisor', not 'anything', because the editor writes definition files.
That boundary is enforced by a test (`tests/Gui.Tests.ps1`), not by a comment: no file
under `src/GUI` may call `Invoke-UagDeployment`, `Remove-UagDeployment`,
`New-UagProxmoxAppliance`, `New-UagHyperVAppliance`, `Invoke-UagSshCommand` or anything
else that changes a platform.

Deployment stays on the command line until a real lab run has verified the engine. See
[ROADMAP.md](../ROADMAP.md) and [lab-validation.md](lab-validation.md).

## Starting it

| Command | What it does |
|---|---|
| `.\Start-UagGui.ps1` | Opens the interface. |
| `.\Start-Uag.ps1 -Gui` | Runs the prerequisite checks first, then opens it. |
| `.\Start-UagGui.ps1 -Theme Light` | Starts in the light theme. The header button switches it live. |
| `.\Start-UagGui.ps1 -VendorBundle C:\uagdeploy` | Sets `UAG_VENDOR_BUNDLE` for this session. |
| `pwsh -STA -File .\Start-UagGui.ps1 -Verify` | Builds every screen, reports what loaded, exits. Shows nothing. |

WPF needs a single-threaded apartment and PowerShell 7 starts in MTA, so the launcher
re-runs itself with `-STA` when it has to. That is why `.\Start-UagGui.ps1` works from
any prompt, and why you will briefly see a line saying it is doing that.

Use `-Verify` to find out whether the interface works on a machine without opening a
window — it exits non-zero and names the screen if anything fails to build.

## The five screens

### Hypervisors

The capability matrix, per provider: what is `Implemented`, what is `Delegated` to the
Omnissa script, what is `Untested`, what is `NotSupported`. The same data
`Get-UagProvider -Capability` prints.

This is the screen to read before planning anything, which is why it is the one that
opens first. `Untested` here means code exists and has never run against a real
platform; the engine refuses such a stage unless `-AcceptUntested` is given, so the
word is enforced rather than decorative.

It opens on the provider with the most implemented capabilities, not the first native
one — opening on a provider with one implemented capability would present it as the best
supported platform.

### Image library

The local image catalogue: path, release, format, size, and where the digest came from.

The **Digest** column distinguishes `vendor verified` from `local only`, and the
difference matters. A locally calculated digest detects later changes to a file. It does
not prove the file is the one Omnissa published — only the digest from Customer Connect
does that, which is why "Add image..." asks for it.

The **File** column is read each time the screen loads: `present`, `MISSING` (the file
has gone) or `CHANGED` (it is there but no longer hashes to what the catalogue recorded).

No image is ever copied into this repository, into the release package, or into a
screenshot. The catalogue stores a path and a digest.

### Appliances

Select a definition and press **Edit**, or double-click it, to open the editor: a form
over the keys each section defines, so adding one is a choice from a list rather than a
spelling test. The detail panel says who reads the selected setting — this project, where
a mistake is caught by validation, or the Omnissa module, where an unrecognised key is
ignored in silence.

Nothing is written until Save, a `.bak` is made first, and the write is lossless:
comments, ordering and every section the edit did not touch are kept exactly. A redacted
secret is shown read-only, because editing a placeholder would write the placeholder.

This is the one part of the interface that writes anything, and it writes **files**. It
still does not touch a hypervisor.

Load the INI files for a project, then:

| Button | What it contacts | What it changes |
|---|---|---|
| **Validate (offline)** | nothing | nothing |
| **Validate + preflight** | each target, read-only | nothing |

Offline validation is the three layers `Test-UagConfiguration -Local` runs: the INI
parses the way the vendor parser reads it, the settings make sense together, and the
provider can be resolved. Preflight additionally connects to each target and reads its
storages, bridges and VMID usage, and resolves the full plan.

Select a row to see every check the engine ran, with the fix for anything that failed —
including the exact `pvesm set` command, with your existing content types preserved, when
a storage is missing the `snippets` type.

Parser warnings are shown separately from failures, because the vendor INI parser has
behaviour worth knowing about rather than worth failing on: `key=` leaves the key unset,
a repeated `[Section]` header resets the section, and `;` is not a comment character.

### History

Every recorded run on this machine, including dry runs. A record is written for each one
and they are redacted — the cloud-init seed appears only as a SHA-256.

The status column uses the project's four-state vocabulary, and one distinction in it is
deliberate: `SucceededUnverified` is amber, never green. That status is what a delegated
provider returns, meaning the Omnissa script reported success and this project could not
inspect what it created. It is not the same as a verified success and is not coloured
like one.

**Resources this run created** is the panel that matters operationally. It is the exact
list `Remove-UagDeployment` acts on, which is why that command cannot touch
infrastructure that existed before the run — and showing the list makes that property
visible instead of something you have to take on trust.

Cleanup is not offered here. It destroys a VM and its disks, so it stays on the command
line; the footer gives you the command with the job id already filled in, and a button to
copy it.

### Settings

Where this tool keeps its data, which Omnissa bundle it is using, and which external
tools are present on this machine — the same information
`scripts\Install-Prerequisites.ps1` prints, in the place you look when a deployment has
just told you a tool is missing.

A missing optional tool is amber, never red. Not having `ovftool` is only a problem if
you deploy to vSphere, and colouring it as a failure would teach you to ignore the
column.

"Locate bundle..." sets `UAG_VENDOR_BUNDLE` **for this session only**. A persistent
setting belongs in the INI file, where it is visible and can be committed and diffed; a
hidden interface preference cannot be reviewed.

## What it stores

Nothing. There is no settings file, no window-position file and no cache. Everything on
screen is read from the module each time a screen loads, and the one thing the interface
changes — the bundle path — lasts as long as the process does.

The data directory it reports on the Settings screen is the module's, not the
interface's: `UAG_ORCHESTRATOR_HOME`, or `%LOCALAPPDATA%\UagOrchestrator` by default,
holding the audit log, the run records and the image catalogue.

## Keyboard and accessibility

Tab moves between controls and the focus ring is visible — the default WPF focus
rectangle is nearly invisible on a dark background, so the control styles draw their own.
Every grid carries an `AutomationProperties.Name`, so a screen reader announces what it
is rather than "data grid". The status column is never colour alone: the state is spelled
out in the cell text.

Both themes are complete, and the test suite asserts that: a palette key present in only
one of them would leave that theme rendering an unresolved brush, which WPF does
silently.

## If something goes wrong

**It tells you the screen failed to load.** One broken screen does not take the window
down; the other four keep working and the message names what happened. The command line
equivalent of every screen still works.

**It will not start: "WPF requires a single-threaded apartment".** You passed
`-NoRelaunch`, or `Start-Process` could not launch a child. Run it directly:

```powershell
pwsh -STA -File .\Start-UagGui.ps1
```

**It will not start: "Could not load WPF".** The machine has PowerShell 7 without the
Windows Desktop runtime. Install the .NET Desktop Runtime, or use the command line.

**Everything looks unstyled.** That is the signature of a theme dictionary that did not
load. Run `pwsh -STA -File .\Start-UagGui.ps1 -Verify`, which checks exactly that and
names the missing brushes.

**A screen is empty with no explanation.** That is a bug — every list screen has a panel
saying what is missing and what to do about it. Please report it.

## What is not here yet

Deployment, batch deployment, live progress, certificate management and saved projects.
Those are Phase 2, and they wait on the same thing everything else in this project waits
on: a verified lab run. [ROADMAP.md](../ROADMAP.md) has the order.

## Where the code is

```
src/GUI/
  UagGui.psm1            loads everything; a module, not a dot-source list, and the
                         header explains why that is not cosmetic
  Lib/UiHost.ps1         XAML loading, string resources, themes, the three rules
  Lib/BackgroundWork.ps1 runspace pool and the dispatcher pump
  Lib/Shell.ps1          the window, navigation, error isolation
  Themes/                Palette.Dark.xaml, Palette.Light.xaml, Controls.xaml
  Resources/Strings.en.psd1   every user-visible string
  Views/                 one .xaml and one .ps1 per screen
Start-UagGui.ps1         the launcher, including the -Verify self-check
tests/Gui.Tests.ps1      69 tests
```

Every string the interface shows comes from `Strings.en.psd1`, so a translation is a new
file and no view changes. `Get-UiString` throws on a missing key rather than rendering
the key name, and a test asserts that every path the views refer to resolves.
