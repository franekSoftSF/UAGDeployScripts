<#
    Nutanix AHV provider - delegated to the Omnissa uagdeployntnx.ps1 script.

    Nutanix matters to this project for a structural reason: from UAG 2606 onward its
    deployment image is the same QCOW2 the Proxmox provider uses, and the settings
    payload is the same cloud-init key/value document. The vendor script base64-encodes
    that document into guestCustomization.config.cloudInitScript.value and posts it
    through the Prism Central v4 API.

    So New-UagUserData output is directly comparable between Proxmox and Nutanix, which
    is how this project cross-checks its payload builder against a vendor-supported
    platform. One difference is recorded in Payload.ps1: the Nutanix script writes
    /var/lib/cloud/instance/user-data.txt (singular) where the OpenShift script writes
    the plural .../instances/... form.

    Deployment itself is delegated: Prism Central authentication, image lookup, subnet
    lookup and task polling are all implemented by the vendor script.
#>

Register-UagProvider -Name 'Nutanix' -Descriptor @{
    DisplayName      = 'Nutanix AHV via Prism Central (delegated to Omnissa uagdeployntnx.ps1)'
    Mode             = 'Delegated'
    Status           = 'Vendor-supported, not verified by this project'
    SupportStatement = 'Deployment is performed by the Omnissa uagdeployntnx.ps1 script against the Prism Central v4 API. Minimum versions from the Omnissa guide: Prism Central 2024.3, AOS 7.0, AHV 10.0. This project validates the INI and reports the shared cloud-init payload, then hands over. Nothing on the Nutanix path has been run in the lab behind this project.'
    SectionName      = 'Nutanix'
    AutoDetect       = $true
    ImageFormat      = @('qcow2')
    ImageSection     = 'Nutanix'
    ImageKey         = $null
    ConfigMechanism  = 'cloud-init payload base64-encoded into guestCustomization.config.cloudInitScript (Prism Central v4)'
    Transport        = 'HTTPS to Prism Central'
    VendorShell      = 'pwsh'
    RequiredKey      = @('prismCentralUserName', 'prismCentralAddress', 'cluster', 'image')
    PerNicKey        = @('subnet')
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
        'Upload the QCOW2 to Prism Central first. [Nutanix] image is the image NAME there, not a local path.'
        'If Prism Central uses an untrusted certificate the vendor script needs -noSSLVerify. Pass it with Invoke-UagDeployment -VendorArgument -noSSLVerify, and understand what that turns off.'
        'The vendor script DELETES an existing VM with the same name and recreates it. This project warns about a duplicate name during preflight; heed that warning.'
        'subnet0 is required. subnet1 and subnet2 are required for twonic and threenic.'
    )
}
