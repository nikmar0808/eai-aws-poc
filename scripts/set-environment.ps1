<#
.SYNOPSIS
  The GitHub environment "production", kept as code (POC 6 Stage 5).

.DESCRIPTION
  The deploy job (.github/workflows/deploy.yml) names `environment: production`. GitHub then holds the job until a
  required reviewer approves it, and runs it only from the branches the environment allows. The job's OIDC token then
  says "environment:production", which is the one subject the CI role accepts for deploying (infra/bootstrap/roles.tf):
  these protection rules are therefore what guards the deploy permission.
  Settings: one required reviewer (the repository's owner), self-review allowed (a one-person project: the person who
  started the run approves it), no wait timer, deployments only from the branch main.
  Without -Apply it only reads and prints. With -Apply it writes the settings and reads them back.
  Uses gh (signed in as the repository's owner). JSON bodies go through files: Windows PowerShell 5.1 strips the
  double quotes inside arguments of native commands.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File scripts\set-environment.ps1           # what is there now
  powershell -ExecutionPolicy Bypass -File scripts\set-environment.ps1 -Apply    # create or update, then read back
#>
param(
    [string]$Repo = 'nikmar0808/eai-aws-poc',
    [string]$Reviewer = 'nikmar0808',
    [switch]$Apply
)
$ErrorActionPreference = 'Stop'
function Api([string[]]$a) { $o = & gh api @a 2>&1; if ($LASTEXITCODE -ne 0) { return $null }; ($o -join "`n") | ConvertFrom-Json }
function Show {
    $e = Api @("repos/$Repo/environments/production")
    if (-not $e) { 'environment production: not there'; return }
    'environment production:'
    foreach ($r in $e.protection_rules) {
        if ($r.type -eq 'required_reviewers') { "  required reviewers: $(@($r.reviewers | ForEach-Object { $_.reviewer.login }) -join ',')  prevent_self_review=$($r.prevent_self_review)" }
        else { "  rule: $($r.type) $($r.wait_timer)" }
    }
    "  deployment branch policy: protected_branches=$($e.deployment_branch_policy.protected_branches) custom_branch_policies=$($e.deployment_branch_policy.custom_branch_policies)"
    $p = Api @("repos/$Repo/environments/production/deployment-branch-policies")
    "  allowed branches: $(@($p.branch_policies | ForEach-Object { "$($_.name) ($($_.type))" }) -join ', ')"
}
if (-not $Apply) { Show; '(dry run: nothing changed; -Apply writes the settings)'; exit 0 }

$id = (Api @("users/$Reviewer")).id
if (-not $id) { throw "no GitHub user $Reviewer" }
$body = Join-Path $env:TEMP 'eai-environment.json'
Set-Content $body (@{
    wait_timer               = 0
    prevent_self_review      = $false
    reviewers                = @(@{ type = 'User'; id = $id })
    deployment_branch_policy = @{ protected_branches = $false; custom_branch_policies = $true }
} | ConvertTo-Json -Depth 4) -Encoding ASCII
gh api -X PUT "repos/$Repo/environments/production" --input $body | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'GitHub refused the environment' }
$have = Api @("repos/$Repo/environments/production/deployment-branch-policies")
if (-not (@($have.branch_policies) | Where-Object { $_.name -eq 'main' })) {
    Set-Content $body (@{ name = 'main'; type = 'branch' } | ConvertTo-Json) -Encoding ASCII
    gh api -X POST "repos/$Repo/environments/production/deployment-branch-policies" --input $body | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'GitHub refused the branch policy main' }
}
'written; read back:'
Show
