<#
    Lifts the payload-building functions out of Import-UagProxmox.ps1 so they can be
    exercised without a Proxmox node. Parses the file and re-evaluates only the function
    definitions and the top-level variable assignments they depend on - never the script
    body, which would try to ssh somewhere.
#>

#Requires -Version 7.2
#Requires -PSEdition Core

param([Parameter(Mandatory)] [string] $ScriptPath)

$errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($ScriptPath, [ref] $null, [ref] $errors)
if ($errors) { throw "Parse errors in ${ScriptPath}: $($errors[0].Message)" }

$pieces = [System.Collections.Generic.List[string]]::new()

# $script:Uag* tables, which the functions read.
foreach ($assignment in $ast.FindAll({ $args[0] -is [System.Management.Automation.Language.AssignmentStatementAst] }, $false)) {
    if ($assignment.Left.Extent.Text -match '^\$script:Uag') { $pieces.Add($assignment.Extent.Text) }
}

foreach ($fn in $ast.FindAll({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
    if ($fn.Name -in @('New-UagSetting', 'Test-KeyEmitted', 'Get-IniValue', 'Import-VendorIni', 'Write-UnknownGeneralKey', 'New-CloudConfig', 'Write-Check', 'Resolve-UagNic', 'Get-UagSize')) {
        $pieces.Add($fn.Extent.Text)
    }
}

return [scriptblock]::Create($pieces -join "`n`n")
