@{
    Severity     = @('Error', 'Warning')
    ExcludeRules = @(
        # Console output is the intended log channel of a scheduled-task script.
        'PSAvoidUsingWriteHost',
        # Internal helpers; -DryRun is the script-level what-if switch.
        'PSUseShouldProcessForStateChangingFunctions',
        # Locked/inaccessible files are skipped on purpose; failures are counted, not thrown.
        'PSAvoidUsingEmptyCatchBlock'
    )
}
