# Day 5 - Going hybrid: connecting corp.lab to Entra ID

Today was the day the lab stopped being a closed box. Until now everything lived
on-premises. The goal for Day 5 was to connect my `corp.lab` domain to Microsoft's
cloud (Entra ID) so one identity works in both places. This is the setup almost
every company I'm targeting actually runs, so it's the part I most wanted to get right.

It did not go smoothly, and honestly that was the useful part.

## The domain name problem

My domain is `corp.lab`. That name can't exist on the public internet, and Entra ID
won't accept it as a user's cloud login. I'd read about this on Day 2 but today I hit
it for real. The fix is to give every user a second login name (a UPN suffix) that is
routable - I used my tenant's `onmicrosoft.com` domain. So before syncing anything, I
added that suffix in AD and rewrote every employee's UPN to use it. After that, synced
users show up in the cloud with a clean login instead of a broken one.

## Getting the sync agent to run

Cloud Sync works through a small agent installed on DC01. Installing it was a string
of small walls:

- Creating a brand-new tenant was blocked behind a paid licence, so I used the default
  tenant that came with my account. Fine for a lab.
- The agent's sign-in page was blocked by Internet Explorer Enhanced Security. Turned
  that off, reinstalled.
- Then the sign-in failed with AADSTS50020. The reason was subtle: the account that
  created the tenant is really an *external* Microsoft account, and the agent needs an
  *internal* account that lives inside the tenant. So I created a dedicated cloud admin
  (`sync-admin`, with the Hybrid Identity Administrator role) and used that.
- The agent also runs under a managed service account (gMSA), which needs a KDS root
  key in the forest first. Made that, and the agent finally installed clean.

## Scoping - the security decision

When I configured the sync, I scoped it to the `Employees` OU only. That means my
admin accounts (Tier 0 and Tier 1) never leave the on-prem domain. If the cloud is
ever compromised, those credentials simply aren't up there to steal. This felt like
the most important choice of the day.

## Proving it worked

I ran a provision-on-demand for Claire Dubois. First attempt failed (ResourceNotFound)
because I gave it her login name instead of her full distinguished name - the DN uses
the display name, not the samAccountName. Fixed that, ran again, and it went green:
Claire landed in Entra ID with her department (Finance) and employee ID (E1001)
carried across. Within a few minutes all 12 scoped users were in the cloud.

That last detail matters for what's next: the HR attributes made it to the cloud, which
is what the automated joiner/mover/leaver work will run on. And `leaver.test` is now up
there too, so the leaver timing test can finally measure a disable flowing all the way
from AD to Entra.

## What I'd tell myself before starting
- Sort the routable UPN out *first*, before touching the agent.
- The tenant's creator account can't run the sync. Make a proper internal admin.
- When something "isn't found", check whether you're giving it a name or a DN.
