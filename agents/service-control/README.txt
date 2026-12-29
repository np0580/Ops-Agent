SERVICE CONTROL AGENT

Shows, starts, stops and restarts application services on Windows Server
2019/2022 and Red Hat 8/9. Run it in PowerShell on a VDI or terminal server,
from the complete ops-agents folder.

  Invoke-ServiceControl.ps1   the only file you run
  service_control.sh          sent to Linux servers over ssh, not saved there

BEFORE THE FIRST USE
  Fill in config\services.csv. docs\services.txt explains how. Only services
  listed there, on the servers listed there, can be changed.
    .\Invoke-ServiceControl.ps1 -Action List
  A service can run on a whole group, on one server of it, or a mix:
    ,ServiceA,Windows,@AFF,10,          every server in the group AFF
    ,ServiceB,Windows,SERVER1,10,       only SERVER1
    ,ServiceC,Windows,@AFF;SERVER9,10,  the group and one more server

EVERYDAY USE (each command is one line)
  Status on every server that has the service:
    .\Invoke-ServiceControl.ps1 -Action Status -Service MyApp -AskCredential
  Restart on one server:
    .\Invoke-ServiceControl.ps1 -Action Restart -Service MyApp -Server APP01 -Ticket CHG0012345 -AskCredential
  Restart on some servers, or on all of them, one after another:
    ... -Server APP01,APP02        or        ... -AllServers
  Stop and Start work the same way. -App picks all services of an application.
  Linux:
    .\Invoke-ServiceControl.ps1 -Action Restart -Service orders -Server LNX01 -Ticket CHG0012345 -UserName USER -AskSudoPassword

SIGNING IN
  -AskCredential opens the normal Windows prompt for the CyberArk login. ssh
  asks for the Linux password itself, usually twice for each server: once to
  look and once to make the change. Passwords are never saved.
  If each server has its own CyberArk password, do one server at a time.

WHAT HAPPENS IN A RESTART
  1. It asks your name for the activity log, and a reason if you gave none.
  2. It shows the state now and any running services that would stop too.
     If one of those is not in services.csv for that server, it refuses.
  3. You type YES for that server. Anything else cancels.
  4. It records the planned restart, then restarts. If a colleague is already
     restarting the same service there, it refuses and names them.
  5. It waits until the service has stayed up for three checks, 5 seconds apart,
     with the same process, so a crash loop does not count as running.
  6. If that is not seen within MaxRestartMinutes, it says NOT CONFIRMED in red
     and leaves the remaining servers alone. Check the server at once.
  It never kills a process that will not stop.

IF A TICKET ARRIVES ANYWAY
  docs\false-alerts.txt, part 3, shows how to check whether a restart caused it.
  Only restarts are recorded that way. For a Stop followed later by a Start, open
  a Dynatrace maintenance window first.

IF A SERVER CANNOT BE REACHED REMOTELY
  Add -Manual to Restart, Stop or Start. The agent shows the command, you run it on the
  server, and then you say whether the service is running. It is recorded as
  done by hand, because the agent could not check it.

IT ALWAYS REFUSES
  - Servers with "DB" in the name, before connecting, even for Status.
  - Servers where it finds SQL Server or Oracle Database. This includes a small
    SQL Server Express or Windows Internal Database on an application server.
  - Any start, stop or restart on the servers in the group TERMINAL in
    config\server-groups.csv. Status still works there. Keep that group filled
    in: a terminal server missing from it is not recognised.
  - Services that keep a server reachable, such as WinRM, sshd and Netlogon.

LINUX PERMISSIONS
  The account needs sudo for these only (Status needs no sudo):
    /usr/bin/systemctl --no-block start|stop|restart NAME.service

NOT TESTED ON REAL SERVERS YET
  The Windows part ran only in PowerShell 7 against made-up services, not in
  Windows PowerShell 5.1 or on Windows Server. The Linux part ran in Rocky Linux
  8 and 9 (built to match Red Hat) with a made-up systemctl and sudo. Real ssh,
  real remoting and CyberArk logins are untested.
  Start with Status on one non-production server, then restart a harmless
  service there. After any edit, run tests\Test-ServiceControl.ps1.
