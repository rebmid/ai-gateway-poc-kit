<#
.SYNOPSIS
  Sets how long the gateway telemetry tables keep data in Log Analytics.

.DESCRIPTION
  Learn ("Manage data retention in a Log Analytics workspace"): analytics retention can be extended up to two years,
  and total retention (analytics plus long-term) up to 12 years. Beyond two years Azure accepts only whole years:
  1095, 1460, 1826, 2191, 2556, 2922, ... days (the error lists them). Seven years is 2556, the default here.
  Run it AFTER the first telemetry has arrived, because the OTel tables are created by the data. The archive in
  Blob storage (network-foundry.bicep) is the write-once copy; its retention policy is created Unlocked and should be
  locked only after Acme's Legal team decides, because locking cannot be undone.

.EXAMPLE
  ./set-evidence-retention.ps1 -ResourceGroup rg-poc-aigw -WorkspaceName law-poc-abc123
#>
param(
  [Parameter(Mandatory)] [string] $ResourceGroup,
  [Parameter(Mandatory)] [string] $WorkspaceName,
  [string[]] $Tables = @('OTelLogs', 'OTelSpans'),
  [int] $AnalyticsDays = 90,
  [int] $TotalDays = 2556
)
$ErrorActionPreference = 'Stop'
foreach ($t in $Tables) {
  # Keep Azure's own error: it says what is wrong (a missing table, or a value it doesn't accept).
  $err = az monitor log-analytics workspace table update -g $ResourceGroup --workspace-name $WorkspaceName -n $t `
    --retention-time $AnalyticsDays --total-retention-time $TotalDays -o none 2>&1
  if ($LASTEXITCODE -ne 0) { throw "Could not update ${t}: $(($err | Out-String).Trim())" }
  Write-Host "$t keeps $AnalyticsDays days interactive and $TotalDays days in total"
}
