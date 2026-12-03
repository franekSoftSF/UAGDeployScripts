# Secrets: references instead of passwords

```powershell
Unlock-UagSecretVault -Path .\uag-lab.kdbx
Invoke-UagBatchDeployment -Path .\generated -Start
Lock-UagSecretVault
```

## The problem

A ten-appliance batch has to get ten root passwords from somewhere. Before this, there
were exactly two ways:

- type the same password ten times, or
- use one password for all ten.

Everyone picks the second. So the real effect of "passwords are supplied at deployment
time" was one shared password across an estate of security appliances, which is worse
than the problem it was protecting against.

## The rule

**An INI file may hold a reference. It still may not hold a password.**

A reference names where a secret lives. It is not a secret, so it can be committed,
diffed and reviewed like any other setting:

```ini
[Secrets]
vault         = C:\lab\uag-lab.kdbx
rootPassword  = keepass:UAG Lab/uag-edge-01
adminPassword = keepass:UAG Lab/uag-edge-01#AdminPassword
```

`[Secrets]` is this project's own section — no Omnissa script reads it, so a reference
can never reach the vendor module as if it were a password.

Anything in `[Secrets]` that is **not** shaped like a reference fails validation:

```
secret:rootPassword  Fail  [Secrets] rootPassword is not a reference. This section holds
                           references such as 'keepass:UAG Lab/uag-edge-01', never a
                           password. Remove the value from the file and change the
                           password you pasted there.
```

The error never repeats the value it is complaining about. An error message gets copied
into transcripts and bug reports; naming the key is enough to fix it.

## The grammar

```
<provider>:<identifier>[#<attribute>]
```

| Reference | Resolves to |
| --- | --- |
| `keepass:UAG Lab/uag-edge-01` | the entry's Password |
| `keepass:UAG Lab/uag-edge-01#AdminPassword` | a named attribute, including a custom protected one |
| `keepass:/UAG Lab/uag-edge-01` | same as the first — the leading slash KeePassXC shows is accepted |
| `secretmanagement:uag-edge-01-root` | a SecretManagement secret in the default vault |
| `secretmanagement:LabVault/uag-edge-01-root` | the same, from a named vault |

The provider is part of the reference rather than implied by configuration, so a
reference means the same thing wherever it is written down.

## Which vaults

```powershell
Get-UagSecretProvider | Format-Table Name, Status, Available, Detail -AutoSize
```

| Provider | How | Status |
| --- | --- | --- |
| `keepass` | `keepassxc-cli` against a KDBX file | Untested |
| `secretmanagement` | `Microsoft.PowerShell.SecretManagement`, and therefore Azure Key Vault, HashiCorp Vault, 1Password, SecretStore and anything else with an extension | Untested |

`Untested` means what it means everywhere else in this project: the code path exists and
is covered by tests, and it has never supplied a secret for a real deployment. Unlocking
a vault warns you about it once.

### Why keepassxc-cli and not a library

Reading the KDBX directly would mean linking KeePassLib, which is GPL-2.0 — a licensing
decision for whoever owns this project, not a side effect of adding a feature. It would
also mean implementing Argon2 and ChaCha20, neither of which is in the .NET base class
library, and having this project maintain its own cryptography to guard the root password
of a security appliance.

The correct amount of hand-written cryptography in a deployment tool is none.
`keepassxc-cli` is a binary the KeePassXC project maintains and audits; this project only
has to call it correctly.

## A session

```powershell
# Prompts for the master password. It is never read from a file, never an argument.
Unlock-UagSecretVault -Path .\uag-lab.kdbx

Get-UagSecretVault        # what is open, and when it locks itself
Get-UagSecretEntry        # what is in it, as ready-to-paste references
Lock-UagSecretVault
```

One vault is open at a time. A run that drew half its secrets from one vault and half
from another would be very hard to audit afterwards, and auditing a deployment afterwards
is most of why this project keeps job records.

The vault locks itself after 30 minutes idle by default (`-TimeoutMinutes`, `0` to
disable). The check happens when a secret is next asked for, not on a timer: a background
thread zeroing a credential halfway through a deployment stage would be worse than the
exposure it prevents.

## Before a batch

The question worth answering before deploying ten appliances is whether all ten
references will resolve:

```powershell
Get-ChildItem .\generated\*.ini | ForEach-Object { Get-UagSecretReference -Path $_ } |
    Select-Object -ExpandProperty Reference | Test-UagSecretReference |
    Format-Table Reference, Resolved, Length, Problem -AutoSize
```

```
Reference                      Resolved Length Problem
---------                      -------- ------ -------
keepass:UAG Lab/uag-edge-01        True     22
keepass:UAG Lab/uag-edge-02        True     22
keepass:UAG Lab/uag-edge-03       False        Could not read 'keepass:UAG Lab/uag-edge-03'...
```

Length is reported because a four-character value where a twenty-character one was
expected means the reference points at the wrong field. Length alone does not
meaningfully narrow a password.

`Test-UagConfiguration` runs the same check as part of validation, and skips it when no
vault is open rather than prompting — a command that is safe to run against a stranger's
file should not be able to ask for the key to your estate.

## Ten appliances, ten passwords

This is what the feature is for. A CSV may carry a column of references:

```csv
name,Proxmox.vmid,Secrets.rootPassword
uag-edge-01,9401,keepass:UAG Lab/uag-edge-01
uag-edge-02,9402,keepass:UAG Lab/uag-edge-02
uag-edge-03,9403,keepass:UAG Lab/uag-edge-03
```

```powershell
Import-UagApplianceCsv -Path .\appliances.csv -Template .\template.ini -OutputDirectory .\generated
Unlock-UagSecretVault -Path .\uag-lab.kdbx
Invoke-UagBatchDeployment -Path .\generated -Mode Parallel -MaxConcurrency 3 -Start -Wait
```

The batch asks for nothing. Every appliance gets its own root password.

A CSV column that looks secret-bearing is still refused if any value in it is a literal,
and the refusal names the column and the row — not the value.

## Precedence

For each appliance, in order:

1. a `SecureString` passed on the command line (`-RootPassword`), which wins so that
   overriding a file for one run does not mean editing the file;
2. the `[Secrets]` reference, resolved from the open vault;
3. a prompt.

A batch prompts only for the appliances that have no reference, and not at all when every
appliance has one.

## Certificates

```powershell
$pfx = Export-UagSecretAttachment -Reference 'keepass:UAG Lab/uag-edge-01' -Name server.pfx
try {
    # ... use $pfx ...
}
finally {
    Remove-Item $pfx -Force
}
```

The file lands in the module's restricted directory, which is created mode 700, rather
than in whatever the current directory happens to be. It is written in the clear and you
are warned about it; deleting it is the caller's job, which is why the shape above is a
`try/finally`.

`Get-UagSecretEntry -Reference ... | Select-Object -ExpandProperty Summary` lists an
entry's attachment names. Protected values show as `PROTECTED`, which is what makes that
summary safe to print.

## What this does and does not protect

**Does.** No secret is ever an argument to a process — arguments are visible in the
process table to every account on the machine. The master password reaches
`keepassxc-cli` on stdin, marshalled to unmanaged memory and cleared immediately after
writing. Resolved values are `SecureString` and converted as late as possible. Nothing
resolved is logged: the log records the reference and the fact of a lookup. `Get-UagSecret`
has no `-AsPlainText` switch, and will not be getting one.

**Does not.** The master password is held for as long as the vault is unlocked, because
`keepassxc-cli` is stateless and needs it for every single lookup. On Linux and macOS a
`SecureString` is not encrypted at all — .NET only obfuscates it on Windows. A value read
back out of a child process arrives as a .NET string that cannot be erased. None of this
is fixable from here, which is why `Lock-UagSecretVault` exists: so the window can be
closed deliberately rather than at process exit.

See [SECURITY.md](../SECURITY.md) for the full threat model.

## Troubleshooting

**"No secret vault is unlocked."** The reference needs one. If the INI names a `vault`,
the error says which file to open.

**"The master password, key file or YubiKey slot is wrong, or the file is not a KDBX
database."** The master password is proved once at unlock, with a command that reads no
entry. After that, a failure can only be about the entry — which is why this message
never appears when resolving. `keepassxc-cli` reports both in the operator's own
language, since it is a Qt application, so parsing its text would work on an English
machine and fail on a Polish one.

**"Could not read 'keepass:...'."** The entry path or the attribute is wrong. Entries are
addressed by path, not by UUID, because `keepassxc-cli` does not take a UUID — so
renaming an entry breaks a reference. `Get-UagSecretEntry` lists what is actually there.

**"resolved to an empty value."** The attribute exists and holds nothing, which is almost
always a typo in an attribute name. Deploying an appliance with a blank root password
would be a serious failure, so this refuses instead.

**"holds a multi-line value."** `keepassxc-cli` returns a value terminated by a newline,
so a value containing one cannot be read back unambiguously. Use a single-line value, or
a file attachment.

**A trailing space in a password.** Preserved. Exactly one line ending is stripped from
what the tool returns, never `TrimEnd()` — a password ending in a space would otherwise be
silently corrupted, and the failure would surface as an appliance refusing its own root
password with nothing in the log to explain why.
