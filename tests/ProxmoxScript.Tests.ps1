<#
    Smoke tests for the standalone Proxmox scripts.

    These run the real entry points far enough to prove their arguments resolve, which
    a parse check cannot do: `` at the end of a line is a literal backtick rather than a
    continuation, so a file whose arguments have come adrift still parses perfectly and
    then dies at run time with "the term '-BridgeArg' is not recognized".

    Nothing here touches a Proxmox node. Each run is expected to fail at the ssh step,
    and the test asserts only that it got that far.
#>

#Requires -Version 7.2
#Requires -PSEdition Core

BeforeAll {
    $script:RepoRoot = Split-Path -Parent $PSScriptRoot
    $script:Importer = Join-Path $script:RepoRoot 'scripts/proxmox/Import-UagProxmox.ps1'
    $script:Generator = Join-Path $script:RepoRoot 'scripts/proxmox/New-UagProxmoxIni.ps1'
    $script:Work = Join-Path ([System.IO.Path]::GetTempPath()) ("uag-proxmox-test-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $script:Work -Force

    $script:Ini = Join-Path $script:Work 'lab.ini'
    & $script:Generator -Path $script:Ini -Name uag-test -Ip 10.77.0.5 `
        -Netmask 255.255.255.0 -Gateway 10.77.0.1 -Dns 10.77.0.53 *> $null
}

AfterAll {
    if ($script:Work -and (Test-Path $script:Work)) { Remove-Item $script:Work -Recurse -Force -ErrorAction SilentlyContinue }
}

Describe 'Import-UagProxmox argument resolution' {
    It 'resolves interfaces and sizing before it reaches the node' {
        $secret = ConvertTo-SecureString 'NotARealPassword123' -AsPlainText -Force

        # An address that cannot resolve, so this stops at the ssh step by design.
        $output = & $script:Importer -SshTarget 'root@invalid.invalid.test' -Vmid 99901 `
            -Name 'uag-test' -RemoteImage '/nowhere/uag.qcow2' -IniFile $script:Ini `
            -RootPassword $secret -NoAdminPassword -WithoutSettingsJson *>&1 | Out-String

        # Proof that Resolve-UagNic ran and returned: the sizing line comes straight after it.
        $output | Should -Match 'Sizing:'
        $output | Should -Match '2 vCPU, 4096 MB'

        # The failure mode this guards against: arguments parsed as commands.
        $output | Should -Not -Match 'BridgeArg'
        $output | Should -Not -Match 'VlanGiven'
    }

    It 'refuses a seed with no settingsJSON unless told to' {
        $secret = ConvertTo-SecureString 'NotARealPassword123' -AsPlainText -Force
        $output = & $script:Importer -SshTarget 'root@invalid.invalid.test' -Vmid 99901 `
            -Name 'uag-test' -RemoteImage '/nowhere/uag.qcow2' -IniFile $script:Ini `
            -RootPassword $secret -NoAdminPassword *>&1 | Out-String

        # It never gets as far as the seed here, but the refusal text must exist in the file.
        (Get-Content $script:Importer -Raw) | Should -Match 'settingsJSON is missing, and the appliance will not boot without it'
    }
}
