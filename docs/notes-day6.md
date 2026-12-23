# Day 6 - HR-driven provisioning: joiners and movers

Today the HR file became the boss. Until now I created accounts by hand. From today,
HR writes a change in one file and a script turns it into accounts - nobody types
accounts manually any more. This joiner/mover/leaver process is the core of IAM.

HR file (source of truth) -> provisioning script -> Active Directory -> Cloud Sync -> Entra ID

## The HR file
`hr/employees.csv` plays the role of a SIRH export: employee ID, department, title,
manager, start/end dates and status. The script matches people on **EmployeeID only**,
never on names - names change and repeat, IDs don't. Managers are referenced by ID too.

The data is fictional. A real HR export would never go into Git: it is personal data
under RGPD and arrives through a secured channel.

## The script
`provisioning/Invoke-HRProvisioning.ps1` compares the HR file with AD and fixes the gaps:
- **Joiner**: new ID -> account created in the department OU, added to GG-<dept>,
  cloud login name set. If the start date is in the future, the account is created
  disabled and enabled automatically on day one.
- **Mover**: department changed -> account moved, old department group removed,
  new one added, title and manager updated.
- Every HR row is validated first. A bad row is rejected and logged, never guessed at.
- Passwords are generated straight into a SecureString - never shown, never logged.
- If an account creation fails halfway, it is rolled back (the Day 3 lesson, in code).
- `-WhatIf` does a full dry run. Everything is logged.

Before deploying, I checked it with PSScriptAnalyzer (0 findings) and ran it against
a simulated AD.

## Deploying it
DC01 downloads the script straight from this repo and I compare its SHA-256 hash with
the copy on my laptop. The code running on the domain controller is exactly what is in Git.

## Results
- First run: `Unchanged=12`. The script changed nothing because AD already matched HR.
- Joiners: Ines Benali created and enabled (the accent is removed from her login:
  ines.benali). Lucas Martin created **disabled** as a pre-hire until 4 January.
- Mover: Julien Moreau, Finance -> Sales. He lost the Finance file share automatically,
  because access goes through GG-Finance (AGDLP). No manual cleanup.
- Re-run after all that: `Unchanged=14`. Running it twice is safe.
- All three changes reached Entra ID through Cloud Sync.

## What went wrong (and what I learned)
- **GitHub served a cached HR file**, so the first joiner run created nobody. A deploy
  can silently pick up an old version; in production you deploy a specific commit.
- **Cloud Sync was quarantined.** DC01 had been off for three weeks, the agent was
  unreachable, Entra logged 506 failed runs and paused the sync
  (HybridIdentityServiceNoActiveAgents). Once the agent was back I restarted provisioning.
  Lesson: one agent is a single point of failure. If sync stops, a leaver's account
  stays enabled in the cloud. Production needs two agents and an alert on quarantine.

## CI pipeline
`.github/workflows/ci.yml` runs on every push:
- PSScriptAnalyzer: any warning fails the build.
- gitleaks: scans the full Git history for secrets.
- The pipeline only has read access to the repo.
