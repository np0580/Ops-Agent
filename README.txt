OPS AGENTS: PROJECT LAYOUT

Start with SETUP.txt: one copy on the NAS for the whole team.
Each person runs Test-MyComputer.ps1 once before first use.

ops-agents\
  README.txt            this file
  SETUP.txt             every setup step, plus audit, update and going back
  release.json          version and fingerprint of every file
  Test-MyComputer.ps1   checks whether a VDI can run the agents, and what is missing
  config\
    settings.psd1       limits, people, extra servers no agent may touch
    services.csv        the only services the service agent may stop or start,
                        and on which servers (see docs\services.txt)
    server-groups.csv   names for sets of servers
    to-fill-in\         forms with your server types, to copy into config\
  shared\
    OpsShared.psm1      safety check, approval prompt, activity log,
                        service list, planned-restart record.
                        Every agent uses this file.
  agents\
    disk-cleanup\       built, not yet tried on real servers: scan and approved
                        cleanup. Deleting is off in settings.psd1.
    cpu-memory\         planned, not built
    service-control\    built, not yet tried on real servers: status, stop,
                        start, restart
    event-log\          planned, not built: errors from Event Viewer / Linux journal
  docs\
    cleanup-rules.txt   what the disk agent may suggest and never touches
    dynatrace-85-warning.txt  setting up the 85% disk warning
    activity-log.txt    who did what: the format, and how to trace back
    services.txt        how to fill in the service list
    ai-model.txt        connecting an approved AI model later (off for now)
    false-alerts.txt    how planned restarts are kept from raising tickets
  dashboard\            who ran what; run Show-Dashboard.ps1, or -Sample to try
  tools\
    Test-Package.ps1    shows the version and whether any file was changed
    New-Release.ps1     makes a new release after a reviewed change
  tests\
    Test-Shared.ps1     run this after changing anything in shared\
    Test-ServiceControl.ps1, Test-DiskCleanup.ps1
                        run these after changing that agent or shared\
  data\                 created on first use: activity log, restart records

RULES EVERY AGENT FOLLOWS
  1. No agent connects to a database server, not even to read.
     Call Get-OpsSkipReason before connecting. It refuses servers with "DB" in
     the name, IP addresses, and servers listed in settings.psd1.
  2. Read first. Anything that changes a server shows exactly what it will do
     and waits for the person running it to type YES (Confirm-OpsAction).
  3. Start with Start-OpsRun, record every action with Write-OpsLog (an
     action-start line before each change, an action line after), and end
     with Complete-OpsRun. If the log cannot be written, change nothing.
  4. NAS drives mounted on servers are never scanned or cleaned.
  5. Never save a password. Use the normal sign-in prompt with the CyberArk login.

ADDING AN AGENT
  1. Create agents\<name>\ with a README.txt and one main script.
  2. Load the shared file:  Import-Module "$PSScriptRoot\..\..\shared\OpsShared.psm1"
  3. Put its limits in config\settings.psd1, not inside the script.
  4. Code that two agents need goes in shared\, not in both agents.
