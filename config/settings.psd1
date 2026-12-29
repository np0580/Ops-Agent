@{
    # Servers no agent may touch, besides every server with "DB" in its name.
    # The DB rule is in shared\OpsShared.psm1 and cannot be switched off here.
    # Example: NeverTouch = @('APP99', 'LNX07')
    NeverTouch = @()

    # Who may run agents. Each person types their name at the start of a run,
    # because a CyberArk login may be shared. Empty means any name is accepted.
    # Example: People = @('Nil', 'Dana')
    People = @()

    # Where the activity log and planned-restart records are kept.
    # Empty means the data folder next to this one, for one person trying it out.
    # For a team, set the history folder on the NAS. Use the full network path,
    # because a mapped drive letter can differ per person. The folder must exist.
    # Example: DataFolder = '\\NAS01\ops\ops-agents-history'
    DataFolder = ''

    # An alert that starts this many minutes after a successful planned
    # restart is still counted as caused by it.
    GraceMinutes = 5

    # Deleting files is off: the disk agent only shows what it would delete.
    # The rules in docs\cleanup-rules.txt are confirmed. Set this to $true after the
    # safe test in SETUP.txt, step 7, has worked on non-production servers.
    DiskCleanup = @{ AllowDelete = $false }

    # An AI model, for later. Off, and nothing needs it. See docs\ai-model.txt.
    # Never put a password or key in this file: the whole team can read it.
    Ai = @{
        Enabled = $false
        Address = ''        # the approved service, such as 'https://ai.example.local/v1'
        Model   = ''        # the model name that service expects
        SignIn  = 'None'    # None, Windows (your own login) or AskKey (typed each time)
    }
}
