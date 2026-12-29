<#
.SYNOPSIS
    Runs the five governance reports and saves each one as a CSV file.

.DESCRIPTION
    Works in two places:
      - On an admin PC: signs in interactively with read-only delegated scopes
        and writes the CSV files to a local folder.
      - In Azure Automation: run with -UseManagedIdentity $true. Signs in to Graph and
        Azure with the Automation account's managed identity (no secrets) and
        uploads the CSV files to a blob container.

    Every report is read only. Nothing in the tenant is changed.

.EXAMPLE
    ./scripts/Invoke-GovernanceReports.ps1 -OutputPath ./reports-output

.EXAMPLE
    # Azure Automation runbook
    ./Invoke-GovernanceReports.ps1 -UseManagedIdentity $true -StorageAccountName stbkgov2026 -ContainerName reports
#>
[CmdletBinding()]
param(
    [string]$OutputPath = (Join-Path ([System.IO.Path]::GetTempPath()) 'governance-reports'),
    [bool]$UseManagedIdentity = $false,
    [string]$StorageAccountName,
    [string]$ContainerName = 'reports',
    [int]$InactiveDays = 90,
    [int]$LicenceDays = 60
)

$ErrorActionPreference = 'Stop'

# Load the report functions: from the repo when run locally, from the imported module in Azure Automation
# $PSScriptRoot is empty in Azure Automation, so only look for the repo copy when it is set
$localModule = if ($PSScriptRoot) { Join-Path $PSScriptRoot '../src/GovernanceReports.psm1' }
if ($localModule -and (Test-Path $localModule)) { Import-Module $localModule -Force } else { Import-Module GovernanceReports }

if ($UseManagedIdentity) {
    Connect-MgGraph -Identity -NoWelcome
}
else {
    Connect-MgGraph -Scopes 'User.Read.All', 'AuditLog.Read.All', 'Reports.Read.All', 'Group.Read.All' -NoWelcome
}

$stamp = Get-Date -Format 'yyyy-MM-dd'
New-Item -ItemType Directory -Path $OutputPath -Force | Out-Null

$reports = [ordered]@{
    'inactive-users'  = { Get-InactiveUsers -Days $InactiveDays }
    'mfa-gaps'        = { Get-MfaGaps }
    'ownerless-teams' = { Get-OwnerlessTeams }
    'licence-waste'   = { Get-LicenceWaste -Days $LicenceDays }
    'guest-users'     = { Get-GuestUsers }
}

$summary = foreach ($name in $reports.Keys) {
    $file = Join-Path $OutputPath "$stamp-$name.csv"
    try {
        $rows = @(& $reports[$name])
        $rows | Export-Csv -Path $file -NoTypeInformation -Encoding utf8
        if ($rows.Count -eq 0) { Set-Content -Path $file -Value '' -Encoding utf8 }   # an empty report is still a result
        [pscustomobject]@{ Report = $name; Rows = $rows.Count; Status = 'OK'; File = $file }
    }
    catch {
        [pscustomobject]@{ Report = $name; Rows = 0; Status = "Failed: $($_.Exception.Message)"; File = $null }
    }
}

if ($StorageAccountName) {
    if ($UseManagedIdentity) { Connect-AzAccount -Identity | Out-Null }
    $context = New-AzStorageContext -StorageAccountName $StorageAccountName -UseConnectedAccount
    foreach ($item in $summary | Where-Object File) {
        Set-AzStorageBlobContent -File $item.File -Container $ContainerName -Blob (Split-Path $item.File -Leaf) -Context $context -Force | Out-Null
    }
    Write-Output "Uploaded $(@($summary | Where-Object File).Count) reports to $StorageAccountName/$ContainerName"
}

$summary | Format-Table Report, Rows, Status -AutoSize | Out-String -Width 200 | Write-Output
if ($summary | Where-Object Status -ne 'OK') { throw 'One or more reports failed. See the summary above.' }
