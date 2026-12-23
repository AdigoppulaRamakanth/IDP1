# Leaver test: how long can someone who has left still get in?

**Date:** 23 December 2026  
**Account:** `leaver.test` (Sales, employee ID E1099)  
**Lab:** corp.lab (DC01, WS01) synced to Entra ID with Cloud Sync

## Why I ran this

On my first LinkedIn post about this lab, a senior professional suggested turning the
leaver workflow into an end-to-end test: record when the HR event fires, when the
directory account is disabled, and when a new sign-in is denied. That gives evidence of
both the control and the delay between systems. This report is that test.

## Before: the account works

| Check | Time | Result | Evidence |
|---|---|---|---|
| Kerberos sign-in on WS01 | 14:42:43 | Success | DC01 event 4768, result 0x0 |
| File share from the WS01 session | 14:44 | Opens | `\\dc01\netlogon` |
| Cloud sign-in (My Account) | 14:50:59 | Success | Entra sign-in log |

I left both sessions open on purpose, to see what happens to them later.

## The timeline

| Step | Event | Time | After the HR change | Evidence |
|---|---|---|---|---|
| T0 | HR marks Leaver Test as gone | 15:00:39 | 0 | Git commit of `hr/employees.csv` |
| T1 | AD account disabled by the provisioning script | 15:02:48 | +2 min 09 s | Script log `LEAVER` line, event 4725 |
| T3 | First new on-prem sign-in refused | 15:04:47 | +4 min 08 s | Event 4625, sub-status 0xC0000072 (account disabled) |
| T2 | Account disabled in Entra ID | 15:07:04 | +6 min 25 s | Entra audit log: Disable account |
| T4 | New cloud sign-in refused | 15:10 | +9 min | "Your account has been locked" (disabled) |
| T5a | Already-open Windows session reaches the file share | 15:20 | +19 min | `dir \\dc01\netlogon` still works |
| T5b | Already-open cloud session after a page refresh | 15:27 | +26 min | Sent back to sign-in, refused |
| T5c | Lock the WS01 screen, then unlock | 15:28 | +27 min | "Your account has been disabled" |

The script did everything in one pass at T1: disabled the account, removed it from
GG-Sales, moved it to the Disabled OU and stamped the description with the time.
Cloud Sync carried the disable to Entra ID 4 min 16 s after AD.

## What I found

**1. New sign-ins are blocked quickly.** About 2 minutes on-prem and under 7 minutes in
the cloud after the HR change. The on-prem gap here is mostly me running the script by
hand; scheduled, it would be the scheduling interval.

**2. The AD-to-cloud gap is real.** For a little over 4 minutes, the account was
disabled on-prem but still enabled in Entra ID. I didn't test a cloud sign-in inside that
window, so I can't say it would have worked, but nothing in Entra was blocking it yet.

**3. An open Windows session is not stopped by disabling the account.** Nineteen minutes
after the HR change, the leaver's session could still read a file share. `klist` showed
why: the Kerberos ticket was issued at 14:42:43, before the disable, and stays valid until
00:42:43 (10 hours). The session only ended when the screen was locked. Someone who never
locks their screen keeps working.

**4. The open cloud session died at the next token request.** The My Account page stayed
on screen, but the first refresh after the disable sent the user back to sign-in, where it
was refused.

**5. Refused attempts are visible to a SOC.** Each refused on-prem attempt was logged on
DC01 as event 4625 with sub-status 0xC0000072. A "failed logon by a disabled account"
alert would catch a leaver trying to get back in.

## What I'd change

| Gap | Fix |
|---|---|
| Open Windows sessions survive the disable | Force a sign-off or isolate the device at the moment of departure, not just disable |
| Cloud tokens live until the next refresh | Revoke sessions in Entra ID as part of the leaver step (portal button or Graph `revokeSignInSessions`) |
| 10-hour Kerberos tickets | Put sensitive users in Protected Users (4-hour tickets), or shorten ticket lifetime by policy |
| Leaver processing depends on someone running the script | Run it as a scheduled task with a dedicated, least-privilege service account |
| One sync agent | A second agent and an alert on quarantine (on Day 6 a stopped agent froze sync for three weeks) |
| Leavers trying to come back | Alert on 4625 with sub-status 0xC0000072 |

## Limits of this test

- One run, one account, in a lab. The numbers will differ in production.
- WS01 is a Windows Server machine standing in for a workstation.
- Cloud Sync timing varies; this run took about 4 minutes from AD to Entra ID.
- I did not test a cloud sign-in between T1 and T2.

## Evidence

Screenshots in `screenshots/day7/`:
`03-before-ws01.png`, `04-before-4768.png`, `05-before-cloud-signin.png`,
`06-t1-ad-disabled.png`, `07-t5-session-still-works.png`,
`08-t5-cloud-session-refused.png`, `09-t5-unlock-refused.png`,
`10-t2-entra-disabled.png`, `11-t3-failed-logon-4625.png`
