<#
    Red Hat OpenShift provider - delegated to the Omnissa uagdeployopenshift.ps1 script.

    OpenShift Virtualization (KubeVirt) is the platform whose mechanism the Proxmox
    provider imitates: the same QCOW2 image and a NoCloud cloud-init seed, delivered as
    a Kubernetes Secret referenced from the VirtualMachine resource as cloudInitNoCloud.

    That shared mechanism is the reason the Proxmox provider presents the OpenShift DMI
    strings through SMBIOS type 1: it makes UAG select the initialisation path that
    matches the seed it is actually given. Presenting those strings does not make
    Proxmox an OpenShift platform, and this project does not claim that it does.

    Omnissa ships OpenShift support as Limited Availability. Deployment is delegated to
    the vendor script, which handles OpenShift authentication, the bootable volume, the
    NetworkAttachmentDefinitions and the VirtualMachine resource.
#>

Register-UagProvider -Name 'OpenShift' -Descriptor @{
    DisplayName      = 'Red Hat OpenShift Virtualization (delegated to Omnissa uagdeployopenshift.ps1)'
    Mode             = 'Delegated'
    Status           = 'Vendor Limited Availability, not verified by this project'
    SupportStatement = 'Omnissa offers PowerShell deployment to Red Hat OpenShift as Limited Availability, granted per customer. Deployment is performed by the Omnissa uagdeployopenshift.ps1 script. This project validates the INI, then hands over. Nothing on the OpenShift path has been run in the lab behind this project.'
    SectionName      = 'OpenShift'
    AutoDetect       = $true
    ImageFormat      = @('qcow2')
    ImageSection     = 'OpenShift'
    ImageKey         = $null
    ConfigMechanism  = 'NoCloud cloud-init seed delivered as a Kubernetes Secret (cloudInitNoCloud)'
    Transport        = 'HTTPS to the OpenShift API server, plus the oc CLI'
    VendorShell      = 'pwsh'
    RequiredKey      = @('openShiftUserName', 'openShiftEndpoint', 'namespace', 'instanceType', 'storageClass', 'diskSizeGi', 'volume')
    PerNicKey        = @('nadName')
    Capability       = [ordered]@{
        Connect             = 'Delegated'
        DiscoverCapability  = 'NotSupported'
        TestPrerequisite    = 'Implemented'
        StageImageQcow2     = 'NotSupported'
        ApplyConfiguration  = 'Delegated'
        NewAppliance        = 'Delegated'
        StartAppliance      = 'Delegated'
        GetTaskStatus       = 'Delegated'
        TestHealth          = 'Implemented'
        RemoveOwnedResource = 'NotSupported'
        MultiNic            = 'Delegated'
        StaticIPv4          = 'Delegated'
        StaticIPv6          = 'NotSupported'
        DhcpIPv4            = 'Delegated'
        WhatIf              = 'Implemented'
        Upgrade             = 'NotSupported'
    }
    TestPrerequisite = { param($Context) Test-UagDelegatedPrerequisite -Context $Context }
    Deploy           = { param($Context, $ExtraArgument) Invoke-UagDelegatedDeployment -Context $Context -ExtraArgument @($ExtraArgument) }
    Notes            = @(
        'The oc CLI must be installed and on PATH.'
        'Create the bootable volume before deploying. [OpenShift] volume is its name in the target namespace.'
        'nadName0 must exist in the target namespace, or in the default namespace as a fallback.'
        'Minimum from the Omnissa guide: 2 vCPU, 4 GB RAM and a 20 GB root disk.'
        'Supply [OpenShift] bearerToken to authenticate with a token instead of a username and password.'
    )
}
