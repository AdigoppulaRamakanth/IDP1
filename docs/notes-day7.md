# Day 7 - Leavers, and the timed leaver test

Today closed the joiner/mover/leaver loop, and I finally ran the test a senior
professional suggested on my first LinkedIn post: measure how long someone who has
left can still get in.

## What I built
- **WS01**, a domain-joined machine in the Workstations OU, so the test could use a real
  logged-in user instead of password checks from the DC.
- **Leaver handling** in the provisioning script. When HR sets Status to Leaver (or the end
  date passes) the script disables the account first, removes every group, moves it to
  the Disabled OU and stamps the description with the time. A processed leaver who
  reappears as Active is not re-enabled automatically: rehires need a human.
- Added **OU=Disabled to the Cloud Sync scope**, so a leaver is disabled in Entra ID
  instead of being deleted. The account is kept for a retention period, then removed.

## The result
Full timeline and findings in `reports/leaver-test.md`. In short:
- HR change at 15:00:39. AD disabled at +2 min 09 s, first on-prem sign-in refused at
  +4 min 08 s, Entra ID disabled at +6 min 25 s, cloud sign-in refused at +9 min.
- **An already-open Windows session kept working.** At +19 min it could still read a file
  share, because its Kerberos ticket was issued before the disable and stays valid for
  10 hours. It only ended when the screen was locked.
- The open cloud session ended at the next page refresh.
- Every refused on-prem attempt was logged on DC01 as 4625 with sub-status 0xC0000072
  (account disabled), which a SOC can alert on.

## What I learned
- Disabling an account stops new sign-ins, not existing sessions. A real leaver process
  also has to sign the person out and revoke cloud sessions.
- Where a leaver's account goes matters: moving it outside the sync scope deletes the
  cloud account, keeping it in scope disables it.
- Event 4625 has two account names, the caller and the account that failed. Read the
  structured fields, not the first match in the text.
