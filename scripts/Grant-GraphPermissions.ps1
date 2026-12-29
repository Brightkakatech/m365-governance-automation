<#
.SYNOPSIS
    Grants the Automation account's managed identity the read-only Microsoft
    Graph application permissions the governance runbook needs.

.DESCRIPTION
    A managed identity has no portal page for API permissions, so they are
    granted as app role assignments through Graph. The script is idempotent:
    a permission that is already assigned is skipped.

    Run once from an admin workstation. Needs the Privileged Role Administrator
    or Global Administrator role (activate it in PIM first).

.EXAMPLE
    ./scripts/Grant-GraphPermissions.ps1 -AutomationAccountName aa-bk-governance
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [string]$AutomationAccountName,

    [string[]]$Permissions = @('User.Read.All', 'AuditLog.Read.All', 'Reports.Read.All', 'Group.Read.All')
)

$ErrorActionPreference = 'Stop'
$base = 'https://graph.microsoft.com/v1.0'
$graphAppId = '00000003-0000-0000-c000-000000000000'   # Microsoft Graph, the same in every tenant

Connect-MgGraph -Scopes 'Application.Read.All', 'AppRoleAssignment.ReadWrite.All' -NoWelcome

$mi = (Invoke-MgGraphRequest -Method GET -Uri "$base/servicePrincipals?`$filter=displayName eq '$AutomationAccountName'" -OutputType PSObject).value | Select-Object -First 1
if (-not $mi) { throw "No managed identity named '$AutomationAccountName' found. Check the Automation account has a system-assigned identity." }

$graph = (Invoke-MgGraphRequest -Method GET -Uri "$base/servicePrincipals?`$filter=appId eq '$graphAppId'" -OutputType PSObject).value | Select-Object -First 1
$existing = (Invoke-MgGraphRequest -Method GET -Uri "$base/servicePrincipals/$($mi.id)/appRoleAssignments" -OutputType PSObject).value

foreach ($permission in $Permissions) {
    $role = $graph.appRoles | Where-Object { $_.value -eq $permission -and $_.allowedMemberTypes -contains 'Application' }
    if (-not $role) { Write-Warning "$permission is not a Graph application permission. Skipped."; continue }

    if ($existing | Where-Object { $_.appRoleId -eq $role.id }) {
        Write-Host "$permission already granted"
        continue
    }

    if ($PSCmdlet.ShouldProcess($AutomationAccountName, "Grant $permission")) {
        $body = @{ principalId = $mi.id; resourceId = $graph.id; appRoleId = $role.id }
        Invoke-MgGraphRequest -Method POST -Uri "$base/servicePrincipals/$($mi.id)/appRoleAssignments" -Body $body | Out-Null
        Write-Host "$permission granted"
    }
}

Write-Host "`nPermissions now held by $AutomationAccountName :"
$roleNames = @{}
$graph.appRoles | ForEach-Object { $roleNames[$_.id] = $_.value }
(Invoke-MgGraphRequest -Method GET -Uri "$base/servicePrincipals/$($mi.id)/appRoleAssignments" -OutputType PSObject).value |
    ForEach-Object { "  $($roleNames[$_.appRoleId])" }
