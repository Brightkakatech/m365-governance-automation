# M365 Governance Automation

![Tests](https://github.com/Brightkakatech/m365-governance-automation/actions/workflows/test.yml/badge.svg)

## Summary

BrightKaka Tech is a fictional company used for my labs. This project automates five governance checks on its Microsoft 365 tenant. A weekly Azure Automation runbook signs in with a **managed identity** (no stored password or secret), reads the tenant through Microsoft Graph and saves each report as a CSV file in a private Azure Storage container.

| Report | Question it answers |
|---|---|
| Inactive users | Which enabled accounts haven't signed in for 90 days? |
| MFA gaps | Who has no multifactor authentication method registered? (admins first) |
| Ownerless Teams | Which teams have nobody responsible for them? |
| Licence waste | Which licensed accounts haven't been used for 60 days? |
| Guest users | Which outside guests exist, and did they ever accept or sign in? |

Every report is **read only**. The runbook's identity holds read permissions in Graph and can write to one storage account, nothing else. It cannot change users, groups or licences.

The tenant is the one built in my [Zero Trust identity lab](https://github.com/Brightkakatech/zero-trust-identity-lab).

## Architecture

![Architecture diagram](docs/diagrams/architecture.png)

A weekly schedule starts the runbook. It signs in as the Automation account's managed identity, calls Microsoft Graph, and uploads five CSV files to the `reports` container. GitHub Actions checks code style and runs the unit tests on every push.

| Design choice | Why |
|---|---|
| System-assigned managed identity | No password, certificate or client secret to store, rotate or leak |
| Graph **application** permissions, read only | The runbook runs with nobody signed in, and can only read |
| Storage Blob Data Contributor on **one** storage account | Least privilege: it can write blobs there and nowhere else |
| Storage account keys disabled, container private | All access goes through Microsoft Entra roles, nothing anonymous |
| Report logic in a module, separate from the runbook | The same functions run on an admin PC and in Azure, and can be unit tested |

## What you need

| Item | Detail |
|---|---|
| Licences | Microsoft Entra ID P1 (needed to read sign-in activity) |
| Azure | Subscription with a resource group, storage account and Automation account (North Europe) |
| Graph permissions | User.Read.All, AuditLog.Read.All, Reports.Read.All, Group.Read.All (application, read only) |
| Admin role to grant them | Privileged Role Administrator, activated just in time through PIM |
| Tools | PowerShell 7, Microsoft Graph PowerShell SDK 2.x, Pester 5, PSScriptAnalyzer |
| Cost | A few cents a month: Azure Automation includes free monthly job minutes |

## How it was built

### Stage 1: report module and tests

The five reports are functions in [`src/GovernanceReports.psm1`](src/GovernanceReports.psm1). Each one answers one question and returns plain objects, so the caller decides whether to show them, save them or upload them.

The tests in [`tests/`](tests) replace every Graph command with a mock that returns sample users, groups and registrations. They check what each report includes and what it leaves out, so a change in the logic shows up as a failing test before it reaches the tenant. GitHub Actions runs PSScriptAnalyzer and Pester on every push.

![CI tests passing](docs/screenshots/01-ci-tests-passing.jpg)

### Stage 2: Azure resources

| Resource | Name | Settings |
|---|---|---|
| Resource group | rg-bk-governance | North Europe |
| Storage account | stbkgov2026 | LRS, account key access disabled, anonymous access disabled |
| Container | reports | Private |
| Automation account | aa-bk-governance | System-assigned managed identity on |

LRS is enough here: the reports can be regenerated at any time, so paying for geo redundancy adds nothing.

### Stage 3: permissions for the managed identity

**Storage.** In the storage account's Access control (IAM), the managed identity got **Storage Blob Data Contributor**, scoped to stbkgov2026 only.

**Graph.** Application permissions for a managed identity can't be granted in the portal, so [`scripts/Grant-GraphPermissions.ps1`](scripts/Grant-GraphPermissions.ps1) does it through Graph. It finds the identity's service principal, looks up the four app roles on Microsoft Graph and assigns any that are missing. It is safe to run twice and supports `-WhatIf`.

```powershell
./scripts/Grant-GraphPermissions.ps1 -AutomationAccountName aa-bk-governance -WhatIf
./scripts/Grant-GraphPermissions.ps1 -AutomationAccountName aa-bk-governance
```

```
User.Read.All granted
AuditLog.Read.All granted
Reports.Read.All granted
Group.Read.All granted

Permissions now held by aa-bk-governance :
  Group.Read.All
  User.Read.All
  AuditLog.Read.All
  Reports.Read.All
```

![Managed identity Graph permissions](docs/screenshots/06-02-mi-graph-permissions.png)

### Stage 4: first run from an admin PC

Before moving to Azure, I ran the reports locally with delegated, read only scopes, to confirm the module works against a real tenant.

```powershell
./scripts/Invoke-GovernanceReports.ps1 -OutputPath ./reports-output
```

```
Report          Rows Status
------          ---- ------
inactive-users     1 OK
mfa-gaps           1 OK
ownerless-teams    0 OK
licence-waste      0 OK
guest-users        1 OK
```

### Stage 5: runtime environment and runbook

The Automation account uses a **runtime environment** (`rt-governance`, PowerShell 7.6) that holds every module the runbook needs:

* Az (default package, for storage upload)
* Microsoft.Graph.Authentication, Users, Groups, Reports
* GovernanceReports, uploaded as a zip of the module folder

The runbook is [`scripts/Invoke-GovernanceReports.ps1`](scripts/Invoke-GovernanceReports.ps1), the same script used on the admin PC. With `-UseManagedIdentity $true` it signs in to Graph and Azure as the managed identity and uploads each CSV to the container.

```powershell
./Invoke-GovernanceReports.ps1 -UseManagedIdentity $true -StorageAccountName stbkgov2026
```

If any report fails, the others still run and save, and the job ends as **Failed** so the problem can't go unnoticed.

### Stage 6: weekly schedule

The runbook is linked to `weekly-monday-0700`: every Monday at 07:00 Irish time, with the same two parameters.

![Weekly schedule](docs/screenshots/06-07-weekly-schedule.png)

## Results

The cloud run returned the same numbers as the admin PC run, which shows the managed identity sees the tenant the same way an admin does.

![Runbook job completed](docs/screenshots/06-04-runbook-job-completed.png)

![Reports in storage](docs/screenshots/06-06-reports-in-storage.png)

| Report | Rows | What it means in this tenant |
|---|---|---|
| Inactive users | 1 | One enabled account with no sign-in in 90 days or ever |
| MFA gaps | 1 | One account with no MFA method registered |
| Ownerless Teams | 0 | Every team has an owner |
| Licence waste | 0 | Every licensed account signed in within 60 days |
| Guest users | 1 | One guest account to review |

The CSV files themselves are not in this repository, because they contain account names.

## What broke and what I learned

![Job history](docs/screenshots/06-05-runbook-job-history.png)

**A switch parameter that Azure Automation can't pass.** The first job failed before the script started: `Cannot convert value "System.String" to type "System.Management.Automation.SwitchParameter"`. Azure Automation passes runbook parameters as text, and a `[switch]` won't accept text. I changed it to `[bool]$UseManagedIdentity = $false`, which behaves the same on a PC and accepts `True` from the portal.

**`$PSScriptRoot` is empty in a runbook.** The second job failed with `Cannot bind argument to parameter 'Path' because it is an empty string`. On a PC the script loads the module from the repo next to it, using `$PSScriptRoot`. In Azure Automation a runbook has no script folder, so `Join-Path` got nothing. The script now only looks for the local copy when `$PSScriptRoot` is set, and otherwise imports the module from the runtime environment.

**`Write-Host` doesn't reach the job log.** The third job completed, but its Output showed only the upload line and no summary table. Azure Automation doesn't record `Write-Host`. Sending the table to `Write-Output` fixed it, and every scheduled run now shows the five row summary.

**Application permissions for a managed identity aren't in the portal.** The Enterprise Application page can list them but not add them. Granting them through Graph in a script turned out better anyway: it is repeatable, it is reviewed in Git, and `-WhatIf` shows the change before it happens.

## Known limitations

* The inactive users, licence waste and guest reports read `signInActivity`, which needs Microsoft Entra ID P1. Without it those three reports fail, and the job is marked Failed.
* File names use the run date, so two runs on the same day overwrite each other. That is fine for a weekly schedule.
* A report with no rows is saved as an empty file with no header row.

## Teardown

1. Remove the four Graph app role assignments from the managed identity (Enterprise Application, Permissions, Revoke).
2. Delete the resource group `rg-bk-governance`. This removes the Automation account, its managed identity, the runbook, the schedule and the storage account with its reports.

## Repository layout

```
README.md
PSScriptAnalyzerSettings.psd1         code style rules (one documented exception)
src/
  GovernanceReports.psm1              the five report functions
tests/
  GovernanceReports.Tests.ps1         Pester unit tests with mocked Graph data
scripts/
  Invoke-GovernanceReports.ps1        runs the reports on a PC or as the runbook
  Grant-GraphPermissions.ps1          grants the managed identity its Graph permissions
.github/workflows/
  test.yml                            style check and tests on every push and pull request
docs/
  diagrams/                           architecture diagram and its Graphviz source
  evidence/                           text output from setup steps
  screenshots/                        evidence for each stage
```

## Author

Bright Amalahu, Systems Administrator
[LinkedIn](https://www.linkedin.com/in/bright-amalahu/) · [Medium](https://medium.com/@brightkakatech) · [GitHub](https://github.com/Brightkakatech)
