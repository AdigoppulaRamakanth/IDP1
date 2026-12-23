<#
.SYNOPSIS
    HR-driven provisioning for corp.lab: joiners, movers and leavers.

.DESCRIPTION
    Reads the HR export (the source of truth) and brings Active Directory in line with it.

      JOINER   EmployeeID not found in AD          -> create the account in the department OU,
                                                      add it to GG-<Department>
      MOVER    Department changed in the HR file   -> move the account to the new OU,
                                                      swap the department group
      UPDATE   Title, manager, OU or group drifted  -> fix it
      START    Pre-hire account reaches start date -> enable it
      LEAVER   Status = Leaver, or end date passed  -> disable the account, remove every group,
                                                      move it to the Disabled OU, stamp the description

    Rules:
      - Accounts are matched on EmployeeID only, never on names.
      - Every row is validated before it touches AD. Bad rows are rejected, not guessed at.
      - A leaver is disabled FIRST (cuts access fastest), then stripped of groups, then moved.
      - A disabled leaver who reappears as Active is NOT re-enabled automatically: rehires need a human.
      - Passwords are generated straight into a SecureString. They are never shown or logged.
      - -WhatIf does a full dry run: it reports every change without making any.

.EXAMPLE
    .\Invoke-HRProvisioning.ps1 -WhatIf
    Dry run. Shows what would change.

.EXAMPLE
    .\Invoke-HRProvisioning.ps1
    Live run.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$HrFile    = 'C:\IDP\hr\employees.csv',
    [string]$LogDir    = 'C:\IDP\logs',
    [string]$BaseOU     = 'OU=Employees,DC=corp,DC=lab',
    [string]$DisabledOU = 'OU=Disabled,DC=corp,DC=lab',
    [string]$UpnSuffix = 'adigoppularamakanthhotmail.onmicrosoft.com'
)

$ErrorActionPreference = 'Stop'
Import-Module ActiveDirectory

$AllowedDepartments = @('Finance', 'HR', 'IT', 'Sales')
$Today   = (Get-Date).Date
$LogFile = Join-Path $LogDir ('provisioning-{0:yyyyMMdd}.log' -f (Get-Date))
$Summary = [ordered]@{ Created = 0; Moved = 0; Updated = 0; Started = 0; Left = 0; Unchanged = 0; Skipped = 0; Errors = 0 }

New-Item -ItemType Directory -Path $LogDir -Force -WhatIf:$false | Out-Null

# ---------------------------------------------------------------- helpers

function Write-JmlLog {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '',
        Justification = 'Coloured console output for the operator. Every line also goes to the log file.')]
    param([string]$Level, [string]$Id, [string]$Text)

    $mode = if ($WhatIfPreference) { 'DRYRUN' } else { 'LIVE' }
    $line = '{0:yyyy-MM-dd HH:mm:ss} [{1}] [{2,-6}] {3,-5} {4}' -f (Get-Date), $mode, $Level, $Id, $Text
    Add-Content -Path $LogFile -Value $line -Encoding UTF8 -WhatIf:$false

    $color = switch ($Level) {
        'ERROR'  { 'Red' }
        'CHANGE' { 'Green' }
        'SKIP'   { 'Yellow' }
        default  { 'Gray' }
    }
    Write-Host $line -ForegroundColor $color
}

function ConvertTo-PlainAscii {
    # Removes accents (an e with a grave accent becomes a plain e). Logins must be plain ASCII.
    param([string]$Text)
    $decomposed = $Text.Normalize([Text.NormalizationForm]::FormD)
    $sb = New-Object System.Text.StringBuilder
    foreach ($c in $decomposed.ToCharArray()) {
        if ([Globalization.CharUnicodeInfo]::GetUnicodeCategory($c) -ne [Globalization.UnicodeCategory]::NonSpacingMark) {
            [void]$sb.Append($c)
        }
    }
    $sb.ToString()
}

function Get-SamName {
    # firstname.lastname, lowercase, ASCII only, max 20 characters (AD limit).
    param([string]$FirstName, [string]$LastName)
    $sam = ('{0}.{1}' -f (ConvertTo-PlainAscii $FirstName), (ConvertTo-PlainAscii $LastName)).ToLower()
    $sam = $sam -replace '[^a-z0-9.\-]', ''
    if ($sam.Length -gt 20) { $sam = $sam.Substring(0, 20) }
    $sam
}

function ConvertTo-HrDate {
    # HR dates are ISO (yyyy-MM-dd). Returns $null if empty or invalid.
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return $null }
    $parsed = [datetime]::MinValue
    if ([datetime]::TryParseExact($Value.Trim(), 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::None, [ref]$parsed)) {
        return $parsed.Date
    }
    $null
}

function Test-HrRow {
    # Never trust the input file. Returns a list of problems (empty = row is valid).
    param($Row)
    $problems = @()
    $namePattern = "^[\p{L}][\p{L}' -]{0,63}$"
    if ($Row.EmployeeID -notmatch '^E\d{4}$')                 { $problems += 'invalid EmployeeID' }
    if ($Row.FirstName  -notmatch $namePattern)                { $problems += 'invalid FirstName' }
    if ($Row.LastName   -notmatch $namePattern)                { $problems += 'invalid LastName' }
    if ($Row.Department -notin $AllowedDepartments)            { $problems += "unknown Department '$($Row.Department)'" }
    if ([string]::IsNullOrWhiteSpace($Row.Title) -or $Row.Title.Length -gt 64) { $problems += 'invalid Title' }
    if ($Row.ManagerEmployeeID -and $Row.ManagerEmployeeID -notmatch '^E\d{4}$') { $problems += 'invalid ManagerEmployeeID' }
    if ($Row.ManagerEmployeeID -eq $Row.EmployeeID)           { $problems += 'employee cannot be their own manager' }
    if (-not (ConvertTo-HrDate $Row.StartDate))                { $problems += 'invalid StartDate' }
    if ($Row.EndDate -and -not (ConvertTo-HrDate $Row.EndDate)) { $problems += 'invalid EndDate' }
    if ($Row.Status -notin 'Active', 'Leaver')                 { $problems += "unknown Status '$($Row.Status)'" }
    $problems
}

function Get-ManagerDN {
    # Manager is identified by EmployeeID (already validated, so safe to put in the filter).
    param([string]$ManagerEmployeeID)
    if ([string]::IsNullOrWhiteSpace($ManagerEmployeeID)) { return $null }
    $manager = @(Get-ADUser -Filter "EmployeeID -eq '$ManagerEmployeeID'")
    if ($manager.Count -ne 1) { throw "manager $ManagerEmployeeID not found (or not unique) in AD" }
    $manager[0].DistinguishedName
}

function New-RandomPassword {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Builds an in-memory SecureString only. No system state is changed.')]
    [OutputType([System.Security.SecureString])]
    # Built character by character into a SecureString: the password never exists as plain text.
    param([int]$Length = 20)
    $sets = @('ABCDEFGHJKLMNPQRSTUVWXYZ', 'abcdefghijkmnopqrstuvwxyz', '23456789', '!#%*+-_=?')
    $all  = -join $sets
    $rng  = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    $buf  = New-Object byte[] 4
    $secure = New-Object System.Security.SecureString
    $chars  = @()
    foreach ($set in $sets) { $chars += $set }                  # one from each class (complexity)
    for ($i = $sets.Count; $i -lt $Length; $i++) { $chars += $all }
    foreach ($pool in $chars) {
        $rng.GetBytes($buf)
        $secure.AppendChar($pool[[int]([BitConverter]::ToUInt32($buf, 0) % [uint32]$pool.Length)])
    }
    $rng.Dispose()
    $secure.MakeReadOnly()
    $secure
}

# ---------------------------------------------------------------- pre-flight checks

if (-not (Test-Path -Path $HrFile)) { throw "HR file not found: $HrFile" }
$rows = @(Import-Csv -Path $HrFile -Encoding UTF8)
if ($rows.Count -eq 0) { throw "HR file is empty: $HrFile" }

$required = 'EmployeeID', 'FirstName', 'LastName', 'Department', 'Title', 'ManagerEmployeeID', 'StartDate', 'EndDate', 'Status'
$missing  = $required | Where-Object { $_ -notin $rows[0].PSObject.Properties.Name }
if ($missing) { throw "HR file is missing columns: $($missing -join ', ')" }

$duplicates = $rows | Group-Object EmployeeID | Where-Object Count -gt 1
if ($duplicates) { throw "Duplicate EmployeeID in HR file: $($duplicates.Name -join ', '). Fix the source first." }

$DeptGroups = @{}
foreach ($d in $AllowedDepartments) {
    $DeptGroups[$d] = Get-ADGroup -Identity "GG-$d"                       # throws if a group is missing
    Get-ADOrganizationalUnit -Identity "OU=$d,$BaseOU" | Out-Null          # throws if an OU is missing
}

Get-ADOrganizationalUnit -Identity $DisabledOU | Out-Null                    # throws if the Disabled OU is missing

Write-JmlLog -Level INFO -Id '-' -Text "Run started. HR file: $HrFile ($($rows.Count) rows)"

# ---------------------------------------------------------------- reconcile

foreach ($row in $rows) {
    $id = $row.EmployeeID
    try {
        $problems = @(Test-HrRow $row)
        if ($problems.Count -gt 0) {
            Write-JmlLog -Level ERROR -Id $id -Text ('Row rejected: ' + ($problems -join '; '))
            $Summary.Errors++
            continue
        }

        # ------------------------------------------------ LEAVER
        $endDate  = ConvertTo-HrDate $row.EndDate
        $isLeaver = ($row.Status -eq 'Leaver') -or ($endDate -and $endDate -lt $Today)
        if ($isLeaver) {
            $found = @(Get-ADUser -Filter "EmployeeID -eq '$id'" -Properties MemberOf, Description, Enabled)
            if ($found.Count -eq 0) {
                Write-JmlLog -Level SKIP -Id $id -Text 'Leaver has no AD account: nothing to do'
                $Summary.Skipped++
                continue
            }
            if ($found.Count -gt 1) {
                Write-JmlLog -Level ERROR -Id $id -Text "$($found.Count) AD accounts share this EmployeeID. Manual review needed."
                $Summary.Errors++
                continue
            }

            $user    = $found[0]
            $uid     = $user.ObjectGUID.ToString()
            $sam     = $user.SamAccountName
            $label   = "$id ($sam)"
            $changes = @()

            # 1. Disable first: this is what actually cuts access.
            if ($user.Enabled) {
                if ($PSCmdlet.ShouldProcess($label, 'Disable account (leaver)')) {
                    Disable-ADAccount -Identity $uid
                }
                $changes += 'disabled'
            }

            # 2. Remove every group membership (Domain Users is the primary group and stays).
            foreach ($groupDN in @($user.MemberOf)) {
                $groupName = ($groupDN -split ',')[0] -replace '^CN='
                if ($PSCmdlet.ShouldProcess($label, "Remove from $groupName")) {
                    Remove-ADGroupMember -Identity $groupDN -Members $sam -Confirm:$false
                }
                $changes += "-$groupName"
            }

            # 3. Park the account in the Disabled OU (kept for the retention period, then deleted).
            $currentOU = ($user.DistinguishedName -split ',', 2)[1]
            if ($currentOU -ne $DisabledOU) {
                if ($PSCmdlet.ShouldProcess($label, "Move to $DisabledOU")) {
                    Move-ADObject -Identity $uid -TargetPath $DisabledOU
                }
                $changes += 'OU -> Disabled'
            }

            # 4. Leave an audit trail on the account itself.
            if (-not ([string]$user.Description -like 'Leaver*')) {
                $lastDay = if ($endDate) { $endDate } else { $Today }
                $stamp   = 'Leaver: last day {0:yyyy-MM-dd}, disabled by HR process {1:yyyy-MM-dd HH:mm:ss}' -f $lastDay, (Get-Date)
                if ($PSCmdlet.ShouldProcess($label, 'Stamp description')) {
                    Set-ADUser -Identity $uid -Description $stamp
                }
                $changes += 'description stamped'
            }

            if ($changes.Count -eq 0) {
                Write-JmlLog -Level INFO -Id $id -Text "UNCHANGED $sam (leaver already processed)"
                $Summary.Unchanged++
            }
            else {
                Write-JmlLog -Level CHANGE -Id $id -Text "LEAVER  $sam`: $($changes -join ', ')"
                $Summary.Left++
            }
            continue
        }

        $dept      = $row.Department
        $targetOU  = "OU=$dept,$BaseOU"
        $startDate = ConvertTo-HrDate $row.StartDate
        $managerDN = Get-ManagerDN $row.ManagerEmployeeID

        $found = @(Get-ADUser -Filter "EmployeeID -eq '$id'" -Properties Department, Title, Manager, MemberOf, Description, Enabled)
        if ($found.Count -gt 1) {
            Write-JmlLog -Level ERROR -Id $id -Text "$($found.Count) AD accounts share this EmployeeID. Manual review needed."
            $Summary.Errors++
            continue
        }

        # ------------------------------------------------ JOINER
        if ($found.Count -eq 0) {
            $sam = Get-SamName $row.FirstName $row.LastName
            if (Get-ADUser -Filter "SamAccountName -eq '$sam'") {
                Write-JmlLog -Level ERROR -Id $id -Text "Joiner blocked: login '$sam' is already used by another person. Manual review needed."
                $Summary.Errors++
                continue
            }

            $enabled  = $startDate -le $Today
            $fullName = "$($row.FirstName) $($row.LastName)"
            $newUser  = @{
                Name                  = $fullName
                DisplayName           = $fullName
                GivenName             = $row.FirstName
                Surname               = $row.LastName
                SamAccountName        = $sam
                UserPrincipalName     = "$sam@$UpnSuffix"
                EmployeeID            = $id
                Department            = $dept
                Title                 = $row.Title
                Office                = 'Paris'
                Company               = 'Corp Lab'
                Path                  = $targetOU
                AccountPassword       = New-RandomPassword
                ChangePasswordAtLogon = $true
                Enabled               = $enabled
            }
            if ($managerDN)    { $newUser.Manager = $managerDN }
            if (-not $enabled) { $newUser.Description = 'Pre-hire: starts {0:yyyy-MM-dd}' -f $startDate }

            if ($PSCmdlet.ShouldProcess("$id ($sam)", 'Create account (joiner)')) {
                try {
                    New-ADUser @newUser
                    Add-ADGroupMember -Identity $DeptGroups[$dept] -Members $sam
                }
                catch {
                    # Day 3 lesson: a failed New-ADUser can leave a half-created account behind. Roll it back.
                    $leftover = Get-ADUser -Filter "SamAccountName -eq '$sam'"
                    if ($leftover) { Remove-ADUser -Identity $leftover -Confirm:$false }
                    throw "Joiner failed, half-created account rolled back: $($_.Exception.Message)"
                }
            }
            $state = if ($enabled) { 'enabled' } else { "disabled until $('{0:yyyy-MM-dd}' -f $startDate)" }
            Write-JmlLog -Level CHANGE -Id $id -Text "JOINER  created $sam in $targetOU, added to GG-$dept, account $state"
            $Summary.Created++
            continue
        }

        # ------------------------------------------------ existing account: MOVER / UPDATE / START
        $user    = $found[0]
        if (-not $user.Enabled -and [string]$user.Description -like 'Leaver*') {
            Write-JmlLog -Level ERROR -Id $id -Text "Rehire? $($user.SamAccountName) is a processed leaver but HR says Active. Not re-enabled automatically: manual review needed."
            $Summary.Errors++
            continue
        }
        $uid     = $user.ObjectGUID.ToString()        # stable identity: survives the OU move
        $sam     = $user.SamAccountName
        $label   = "$id ($sam)"
        $changes = @()
        $isMover = [string]$user.Department -ne $dept

        # 1. Right OU?
        $currentOU = ($user.DistinguishedName -split ',', 2)[1]
        if ($currentOU -ne $targetOU) {
            if ($PSCmdlet.ShouldProcess($label, "Move to $targetOU")) {
                Move-ADObject -Identity $uid -TargetPath $targetOU
            }
            $changes += "OU -> $dept"
        }

        # 2. Exactly one department group: GG-<dept>
        foreach ($d in $AllowedDepartments) {
            $group    = $DeptGroups[$d]
            $isMember = $user.MemberOf -contains $group.DistinguishedName
            if ($d -eq $dept -and -not $isMember) {
                if ($PSCmdlet.ShouldProcess($label, "Add to $($group.Name)")) {
                    Add-ADGroupMember -Identity $group -Members $sam
                }
                $changes += "+$($group.Name)"
            }
            elseif ($d -ne $dept -and $isMember) {
                if ($PSCmdlet.ShouldProcess($label, "Remove from $($group.Name)")) {
                    Remove-ADGroupMember -Identity $group -Members $sam -Confirm:$false
                }
                $changes += "-$($group.Name)"
            }
        }

        # 3. Attributes owned by HR
        $set = @{}
        if ([string]$user.Department -ne $dept)       { $set.Department = $dept;      $changes += "department -> $dept" }
        if ([string]$user.Title      -ne $row.Title)  { $set.Title      = $row.Title; $changes += "title -> $($row.Title)" }
        if ($set.Count -gt 0 -and $PSCmdlet.ShouldProcess($label, 'Update ' + ($set.Keys -join ', '))) {
            Set-ADUser -Identity $uid @set
        }

        if ([string]$user.Manager -ne [string]$managerDN) {
            if ($PSCmdlet.ShouldProcess($label, 'Update manager')) {
                if ($managerDN) { Set-ADUser -Identity $uid -Manager $managerDN }
                else            { Set-ADUser -Identity $uid -Clear manager }
            }
            $managerName = if ($managerDN) { $row.ManagerEmployeeID } else { 'none' }
            $changes += "manager -> $managerName"
        }

        # 4. Pre-hire reaching the start date
        $started = $false
        if (-not $user.Enabled -and [string]$user.Description -like 'Pre-hire*' -and $startDate -le $Today) {
            if ($PSCmdlet.ShouldProcess($label, 'Enable account (start date reached)')) {
                Enable-ADAccount -Identity $uid
                Set-ADUser -Identity $uid -Clear description
            }
            $started = $true
            $changes += 'enabled (start date reached)'
        }

        if ($changes.Count -eq 0) {
            Write-JmlLog -Level INFO -Id $id -Text "UNCHANGED $($user.SamAccountName)"
            $Summary.Unchanged++
        }
        else {
            $kind = if ($isMover) { 'MOVER ' } elseif ($started) { 'START ' } else { 'UPDATE' }
            Write-JmlLog -Level CHANGE -Id $id -Text "$kind  $($user.SamAccountName): $($changes -join ', ')"
            if ($isMover) { $Summary.Moved++ } elseif ($started) { $Summary.Started++ } else { $Summary.Updated++ }
        }
    }
    catch {
        Write-JmlLog -Level ERROR -Id $id -Text $_.Exception.Message
        $Summary.Errors++
    }
}

# ---------------------------------------------------------------- summary

$totals = ($Summary.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join '  '
Write-JmlLog -Level INFO -Id '-' -Text "Run finished. $totals"
Write-JmlLog -Level INFO -Id '-' -Text "Log file: $LogFile"

if ($Summary.Errors -gt 0) { exit 1 }
exit 0
