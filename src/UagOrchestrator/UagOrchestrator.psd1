#
# Module manifest for UagOrchestrator
#
@{
    RootModule           = 'UagOrchestrator.psm1'
    ModuleVersion        = '0.6.0'
    GUID                 = 'a4f2c1e8-5d6b-4a91-9c37-2b8e0f4d7a51'
    Author               = 'UAG Multi-Platform Deployment Orchestrator contributors'
    CompanyName          = 'Community project'
    Copyright            = 'See LICENSE-NOTICE.md'
    Description          = 'Community orchestrator that deploys Omnissa Unified Access Gateway appliances from vendor-compatible INI files to Proxmox VE (native, over SSH/SCP) and to vSphere, Hyper-V, Nutanix AHV and Red Hat OpenShift (delegated to the vendor PowerShell bundle). Not an Omnissa product.'

    PowerShellVersion    = '7.2'
    CompatiblePSEditions = @('Core')

    FunctionsToExport    = @(
        # Configuration
        'Import-UagIni'
        'Export-UagIni'
        'Get-UagSetting'
        'Set-UagSetting'
        'Merge-UagConfiguration'
        'Get-UagEffectiveConfiguration'
        'Get-UagApplianceSetting'
        'Get-UagApplianceSettingChoice'
        'Set-UagApplianceSetting'
        'Import-UagApplianceCsv'
        # Providers
        'Get-UagProvider'
        # Payload
        'New-UagUserData'
        'New-UagSettingsJson'
        # Image library
        'Register-UagImage'
        'Get-UagImage'
        'Remove-UagImage'
        'Import-UagImage'
        'Save-UagImage'
        'Get-UagImageSource'
        # SSH / SCP transport
        'New-UagSshTarget'
        'Register-UagHostKey'
        'Invoke-UagSshCommand'
        'Copy-UagFileToTarget'
        # Validation and deployment
        'Test-UagConfiguration'
        'Invoke-UagDeployment'
        'Invoke-UagBatchDeployment'
        # Operations
        'Test-UagHealth'
        'Get-UagDeploymentState'
        'Remove-UagDeployment'
        # Secrets
        'Get-UagSecretProvider'
        'Unlock-UagSecretVault'
        'Lock-UagSecretVault'
        'Get-UagSecretVault'
        'Get-UagSecret'
        'Get-UagSecretEntry'
        'Export-UagSecretAttachment'
        'Test-UagSecretReference'
        'Get-UagSecretReference'
        # Diagnostics
        'Get-UagLogPath'
        'Write-UagLog'
        'Protect-UagSecretString'
    )
    CmdletsToExport      = @()
    VariablesToExport    = @()
    AliasesToExport      = @()

    PrivateData          = @{
        PSData = @{
            Tags         = @('UAG', 'Omnissa', 'Proxmox', 'vSphere', 'HyperV', 'Nutanix', 'OpenShift', 'Deployment')
            ProjectUri   = 'https://github.com/franekSoftSF/uag-proxmox'
            ReleaseNotes = 'See CHANGELOG.md'
        }
    }
}
