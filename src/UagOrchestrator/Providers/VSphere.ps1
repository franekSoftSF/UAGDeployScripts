<#
    vSphere provider - delegated to the Omnissa uagdeploy.ps1 script and ovftool.

    vSphere is the platform Omnissa documents first, and its deployment path is OVA via
    ovftool with the UAG settings passed as OVF properties (--prop:key=value). That path
    is supported by Omnissa, handles all eleven IPv4/IPv6 address mode combinations and
    reads network settings from Network Protocol Profiles where present. There is no
    reason for this project to reimplement it.

    vSphere settings live in [General] (source, target, ds, netInternet, ...), not in a
    section of their own, so this provider cannot be auto-detected: select it with
    [Orchestrator] provider=VSphere or -Provider VSphere.
#>

Register-UagProvider -Name 'VSphere' -Descriptor @{
    DisplayName      = 'VMware vSphere / vCenter (delegated to Omnissa uagdeploy.ps1)'
    Mode             = 'Delegated'
    Status           = 'Vendor-supported, not verified by this project'
    SupportStatement = 'Deployment is performed by the Omnissa uagdeploy.ps1 script with ovftool, which is the vendor-supported path for vSphere. This project validates the INI, verifies the image and keeps the audit log, then hands over. No part of the vSphere path has been run in this project''s lab, so treat the hand-over itself as untested.'
    SectionName      = 'General'
    AutoDetect       = $false
    ImageFormat      = @('ova')
    ImageSection     = 'General'
    ImageKey         = 'source'
    ConfigMechanism  = 'OVF properties applied by ovftool (--prop:key=value)'
    Transport        = 'ovftool over HTTPS to vCenter'
    VendorShell      = 'pwsh'
    RequiredKey      = @('source', 'target', 'ds', 'netInternet')
    PerNicKey        = @()
    Capability       = [ordered]@{
        Connect             = 'Delegated'
        DiscoverCapability  = 'NotSupported'
        TestPrerequisite    = 'Implemented'
        StageImageQcow2     = 'NotSupported'
        ApplyConfiguration  = 'Delegated'
        NewAppliance        = 'Delegated'
        StartAppliance      = 'Delegated'
        GetTaskStatus       = 'NotSupported'
        TestHealth          = 'Implemented'
        RemoveOwnedResource = 'NotSupported'
        MultiNic            = 'Delegated'
        StaticIPv4          = 'Delegated'
        StaticIPv6          = 'Delegated'
        DhcpIPv4            = 'Delegated'
        WhatIf              = 'Implemented'
        Upgrade             = 'Delegated'
    }
    TestPrerequisite = { param($Context) Test-UagDelegatedPrerequisite -Context $Context }
    Deploy           = { param($Context, $ExtraArgument) Invoke-UagDelegatedDeployment -Context $Context -ExtraArgument @($ExtraArgument) }
    Notes            = @(
        'ovftool must be installed. The vendor script looks for C:\Program Files\VMware\VMware OVF Tool\ovftool.exe on Windows and /usr/bin/ovftool elsewhere.'
        'In [General] target, writing PASSWORD in upper case makes the vendor script prompt instead of storing the vCenter password in the INI file. Use that.'
        'vCenter is mandatory; the vendor scripts do not deploy to a standalone ESXi host.'
        'Health checking from this project is limited to a TLS probe of the Admin UI on port 9443.'
    )
}
