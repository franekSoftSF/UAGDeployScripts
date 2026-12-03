#
# PSScriptAnalyzer configuration.
#
# Every exclusion below is deliberate and justified here rather than suppressed inline in
# a dozen places. Where an exclusion gives up something real, the replacement check is
# named, so the property is still enforced - just by a test that understands this
# codebase rather than by a generic rule.
#
@{
    Severity     = @('Error', 'Warning')

    ExcludeRules = @(
        # Operator-facing reports: the preflight table, the plan, the health report and the
        # batch summary. Colour carries meaning there (Pass green, Warn yellow, Fail red),
        # and these are reports for a human, not data on the pipeline. Everything that IS
        # data is returned as an object; everything that is a report uses Write-Host
        # on purpose. Write-Verbose would hide it and Write-Output would pollute the
        # pipeline of a command whose return value callers consume.
        'PSAvoidUsingWriteHost'

        # Fires on internal factory functions that build an in-memory object and change
        # nothing: New-UagIniSection, New-UagResult, New-UagDeploymentContext,
        # New-UagSshTarget, New-UagBatchResult, Set-UagSetting.
        #
        # It also fires on provider STAGE functions - New-UagProxmoxAppliance,
        # Set-UagProxmoxConfiguration, Start-UagProxmoxAppliance and their Hyper-V
        # equivalents - which do change remote state but are only ever reached after
        # Invoke-UagDeployment has already called ShouldProcess for the deployment as a
        # whole. A second confirmation per stage would mean six prompts for one deployment
        # and would teach operators to answer 'yes to all'.
        #
        # Replaced by: tests/Contract.Tests.ps1, which asserts that every exported command
        # that changes state declares SupportsShouldProcess, and that the destructive ones
        # declare ConfirmImpact High.
        'PSUseShouldProcessForStateChangingFunctions'

        # Fires on ConvertTo-UagVendorSettings. It converts one configuration into one
        # settings table; 'Setting' would be wrong, because the thing returned is the whole
        # nested structure the Omnissa module expects, not a single setting.
        'PSUseSingularNouns'

        # Fires on two kinds of scriptblock whose signature is fixed by something else:
        #
        #   ArgumentCompleter  { param($commandName, $parameterName, $wordToComplete, ...) }
        #       PowerShell passes five parameters; a completer that only needs the word
        #       being typed must still accept them in order.
        #
        #   provider stages    { param($Context) ... }, { param($Configuration, $DryRun) }
        #       The provider contract fixes the signature so the orchestrator can call any
        #       provider the same way. Hyper-V's NewTarget legitimately ignores both of its
        #       parameters, because Hyper-V runs locally and has no remote transport.
        #
        # It also fires on $WithoutSettingsJson in New-UagUserData, which is a parameter-set
        # switch read through $PSCmdlet.ParameterSetName rather than by name.
        'PSReviewUnusedParameter'

        # Every file in this repository is ASCII, so there is nothing for a BOM to
        # disambiguate. Checked by: tests/Contract.Tests.ps1.
        'PSUseBOMForUnicodeEncodedFile'
    )

    # No formatting rules are enabled.
    #
    # PSPlaceCloseBrace, PSUseConsistentIndentation and PSUseConsistentWhitespace are
    # opinions about layout, not about correctness, and this codebase does not follow all
    # of them: `}` on the same line as `else`, and aligned `=` in hashtable literals, are
    # both deliberate and both readable. Enabling the rules anyway produced 182 warnings
    # that nobody would ever act on, which is the fastest way to teach a team to ignore
    # the analyzer entirely.
    #
    # If the layout is ever normalised with Invoke-Formatter, enable them in the same
    # commit so the signal stays meaningful.
}
