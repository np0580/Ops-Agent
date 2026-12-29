DISK CLEANUP AGENT

Finds what is filling a disk on Windows Server 2019/2022 and Red Hat 8/9, and
deletes old temporary files, logs and crash dumps after you approve them.
Run it in PowerShell on a VDI or terminal server, from the ops-agents folder.

  Invoke-DiskScan.ps1      read-only report; changes nothing
  Invoke-DiskCleanup.ps1   shows files, asks, then deletes what you approved
  The other files are used by these two. Do not run them by themselves.

DELETING IS OFF until this is added to config\settings.psd1:
    DiskCleanup = @{ AllowDelete = $true }
Until then Invoke-DiskCleanup.ps1 only shows what it would delete. Read
docs\cleanup-rules.txt and agree with it before switching it on.

TRY THE DEMO FIRST
    .\Invoke-DiskCleanup.ps1 -Demo
  It makes a temporary folder with made-up files on your own computer and runs
  the real process on them. Type YES for one group and something else for the
  next, and compare the list before and after. It works while deleting is off
  and removes its folder at the end.

EVERYDAY USE (each command is one line)
  How full are the disks? 85% or more is marked WARNING:
    .\Invoke-DiskScan.ps1 -ListFile C:\my\servers.txt -AskCredential -CheckOnly
  What is filling this server?
    .\Invoke-DiskScan.ps1 -ComputerName APP01 -AskCredential
  Clean it up:
    .\Invoke-DiskCleanup.ps1 -ComputerName APP01 -AskCredential -Ticket INC0012345
  Linux: add  -Platform Linux -UserName USER -AskSudoPassword  and leave out
  -AskCredential.
  If remoting does not work, log in to the Windows server, open PowerShell as
  administrator, and use -ThisServer instead of -ComputerName. The server must
  be able to open the ops-agents folder.

WHAT HAPPENS IN A CLEANUP
  1. It scans again, so the list is fresh.
  2. It shows one kind of file at a time, up to 100 files, largest first, with
     the full path, size and date of each. -GroupSize changes the 100.
  3. Type YES to delete that group. Anything else keeps it and moves on to the
     next kind of file.
  4. Each file is checked again at the last moment. It is kept if it changed, is
     in use, is too new, is a protected type, or its folder became a link.
  5. It shows what was deleted, what was kept and why, and the free space.
  Deleted files do not go to a recycle bin and cannot be brought back.
  Everything is recorded in the activity log, including every deleted file.

RUN BY HAND
  The Linux journal and package cache, and old Windows update components, are
  cleaned by system commands that choose the files themselves. The agent never
  runs those. For Linux it shows the command.

REPORTS
  Saved in Documents\ops-agents-reports, or where -OutDir says. With -ThisServer
  nothing is saved unless you give -OutDir, because the disk may be full.

IT ALWAYS LEAVES ALONE
  - Servers with "DB" in the name, before connecting, and servers where it finds
    SQL Server or Oracle Database. That includes a small SQL Server Express or
    Windows Internal Database on an application server.
  - NAS drives. On Linux the scan may see that the mount folder exists, but does
    not open it. A Windows drive that cannot be confirmed as local is left out.

GOOD TO KNOW
  - A full scan reads the whole file list of the disk at low priority. It stops
    after 30 minutes and says so. -MaxMinutes changes that.
  - ssh asks for the Linux password itself, once for the scan and once for each
    group you approve. Passwords are never saved.
  - Linux cleanup needs sudo rights to run bash, which is broad. If your policy
    does not allow it, use only the scan and delete by hand.

NOT TESTED ON REAL SERVERS YET
  The Windows part ran only in PowerShell 7 on made-up files, not in Windows
  PowerShell 5.1 or on Windows Server. The Linux part ran in containers of
  Rocky Linux 9 and AlmaLinux 8 (built to match Red Hat), with a stand-in for
  ssh and for the ps command. Real ssh, remoting and CyberArk logins are untested.
  Start with the demo, then a scan, then a preview, on one non-production server.
  After any edit, run tests\Test-DiskCleanup.ps1.
