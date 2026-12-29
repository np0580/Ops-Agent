ACTIVITY DASHBOARD

Shows who ran which agent, when, on which server and with what result, and
answers questions about it. It reads the activity log only. It connects to no
server and needs no internet.

OPEN IT (on a VDI or terminal server, from the ops-agents folder)
  .\dashboard\Show-Dashboard.ps1 -Sample     made-up data, to try it first
  .\dashboard\Show-Dashboard.ps1             the last 90 days
  .\dashboard\Show-Dashboard.ps1 -Days 365   a longer history

It needs Edge or Chrome. Internet Explorer cannot show it.
The page is a snapshot. Run the script again to see newer activity.

ASK THE ACTIVITY LOG
  Type a question in plain English, such as:
    Who restarted SERVICE yesterday?
    What failed on AFF servers last week?
    Why did the last run fail?
    Was the alert on APP01 at 14:05 today expected?
    Which servers were refused?
  You can follow up with "and last week?".
  "Looked for" shows how it read your question. Check that line first.
  The answers come from fixed rules, not from an AI model. It understands
  people, servers, server types, services, tickets, actions, results and dates.
  It can only look things up. It cannot see live state or change a server.
  An AI model can be added later; see docs\ai-model.txt.

LOOK AROUND
  Server map     colour shows the last agent result, not the server's health.
                 Click a server or a type to see only its runs. Types come from
                 config\server-groups.csv.
  Timeline       drag across it to zoom in; click a circle to see those runs.
  Run list       click a run to open it. Replay plays it step by step. The left
                 and right arrow keys move between runs, Esc closes.
  Copy for the ticket   copies the whole run as text for ServiceNow.
  Save this list as CSV saves the runs you have filtered, for Excel.

WHAT THE RESULTS MEAN
  Succeeded       everything asked for was done
  Failed          at least one step failed
  Did not finish  the run stopped part way; check the server
  Still running   no end recorded yet, and the last step was under 4 hours ago
  Partly done     some servers were refused or some steps not approved
  Refused         every server was refused, for example a DB server
  Cancelled       the person did not type YES, so nothing was changed
  Files not as approved   the agent files differed from the approved release

GOOD TO KNOW
  The person's name is typed at the start of a run, not proven. The page shows
  the login, terminal server and VDI computer next to it.
  The team sees one shared history only if DataFolder in config\settings.psd1
  points to a shared folder.
  The page file holds names, logins and server names. Share it only with people
  who may see the log. It is saved in your own temp folder unless you use -OutFile.

FILES
  Show-Dashboard.ps1        builds the page and opens it
  dashboard-template.html   the page itself
  sample-*                  the made-up data
