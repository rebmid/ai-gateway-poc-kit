<#
.SYNOPSIS
  Hands one developer their credentials for v4: a gateway key for text models, and a LiteLLM key for images and
  rerank only.

.DESCRIPTION
  The gateway key is created by Bicep from the `developers` parameter (so its budget override lives in code). Add
  the developer there and redeploy first. This script then:
    1. reads the key value from the gateway (POST .../apiKeys/{name}/listSecrets, 2026-11-01)
    2. stores it in Key Vault as gw-<key name> (row 14)
    3. mints a LiteLLM key limited to the image and rerank models, with its own rolling 30-day budget, and stores it
       as litellm-<key name>. LiteLLM is internal, so run this from Acme's private network.

  The gateway cannot see image or rerank spend, so the budget sync job (budget_sync.py, every 15 minutes) keeps
  the two in step: it lowers the gateway override by the LiteLLM spend and caps the LiteLLM key at what is left of
  the developer's monthly USD (docs/GAPS.md, G2). -MediaBudgetUsd is only the starting cap until the first run.
  user_id is set to the key name because the sync reads LiteLLM spend by user_id.

.EXAMPLE
  ./new-developer.ps1 -ResourceGroup rg-acme-pilot-aigw -GatewayName aigw-acme-pilot -KeyVault kv-acme-pilot-x `
    -KeyName dev-jdoe -LitellmUrl https://ca-litellm-acme-pilot.<env domain> -MediaBudgetUsd 50
#>
param(
  [Parameter(Mandatory)] [string] $ResourceGroup,
  [Parameter(Mandatory)] [string] $GatewayName,
  [Parameter(Mandatory)] [string] $KeyVault,
  [Parameter(Mandatory)] [string] $KeyName,
  [Parameter(Mandatory)] [string] $LitellmUrl,
  [double] $MediaBudgetUsd = 50,
  [string[]] $MediaModels = @('gpt-image-1', 'cohere-rerank')
)
$ErrorActionPreference = 'Stop'
$sub = az account show --query id -o tsv
$keyId = "/subscriptions/$sub/resourceGroups/$ResourceGroup/providers/Microsoft.ApiManagement/aigateways/$GatewayName/apiKeys/$KeyName"

$gwKey = az rest --method post --url "https://management.azure.com$keyId/listSecrets?api-version=2026-11-01" --query primaryKey -o tsv
if (-not $gwKey) { throw "No key $KeyName on $GatewayName. Add it to the developers parameter and redeploy." }
az keyvault secret set --vault-name $KeyVault -n "gw-$KeyName" --value $gwKey -o none
Write-Host "Gateway key stored in Key Vault as gw-$KeyName"

$master = az keyvault secret show --vault-name $KeyVault -n litellm-master-key --query value -o tsv
$body = @{
  key_alias       = $KeyName
  user_id         = $KeyName
  models          = $MediaModels
  max_budget      = $MediaBudgetUsd
  budget_duration = '30d'
  soft_budget     = [math]::Round($MediaBudgetUsd * 0.8, 2)
  metadata        = @{ minted_by = 'new-developer.ps1'; purpose = 'images-and-rerank' }
} | ConvertTo-Json -Compress
$res = Invoke-RestMethod -Method Post -Uri "$LitellmUrl/key/generate" -Headers @{ Authorization = "Bearer $master" } `
  -ContentType 'application/json' -Body $body
az keyvault secret set --vault-name $KeyVault -n "litellm-$KeyName" --value $res.key -o none
Write-Host "LiteLLM image and rerank key stored in Key Vault as litellm-$KeyName"
Write-Host 'Give the developer both values from Key Vault. Neither is printed here.'
