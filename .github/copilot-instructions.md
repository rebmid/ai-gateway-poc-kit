# Instructions for GitHub Copilot in this repository

This repository deploys Acme's AI Gateway: Azure AI Gateway in front of Microsoft Foundry, in one subscription and one
resource group. Follow these rules for every change and every deployment.

## Scope
- Build only what Acme's requirements ask for. The scope is in README.md and docs/requirements-coverage.md.
- Do not add resources, modules, services or files that are not asked for, such as hub networks, firewalls, Front Door,
  extra gateways or proxies. If something seems needed, stop and ask.

## Infrastructure
- Bicep only. Use Azure Verified Modules (`br/public:avm/...`) wherever a module exists. Raw resources are allowed
  only where no AVM module exists (the AI Gateway itself), with a comment saying so.
- Keep `az bicep build -f infra/main.bicep` free of errors and warnings.

## Secrets and identifiers
- Never commit subscription IDs, tenant IDs, object IDs, emails or keys. Real values go in
  `infra/parameters/<env>.local.json`, which is git-ignored.
- Never print a gateway key in the terminal output you show.
- Before every commit, if the git-ignored file `.blocked-terms` exists, run `git grep -niIf .blocked-terms`. It must
  return nothing. The file lists names that must never appear in this repository, one per line.

## Deploying
- Follow RUNBOOK.md in order. Non-production first, then the tests in docs/test-plan.md, then production.
- Always run `az deployment sub what-if` and show the result before `az deployment sub create`. Wait for the user to
  say go.
- If a command fails or a policy denies a resource, stop and report it. Do not work around a policy.
