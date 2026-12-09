<#
.SYNOPSIS
  The required status checks of the develop and main branches, kept as code.

.DESCRIPTION
  GitHub decides whether a pull request may be merged from the branch's ruleset: one of its rules lists the checks
  (CI job names) that must have passed. That list used to be edited by hand on the repository's settings pages, and it
  drifted: four checks added in POC 4 were never put in it, while the documents said they were required (found in
  POC 5, Stage 8). This script holds the one list, and makes both rulesets match it.

  Without -Apply it only reads: it prints, per ruleset, which checks it would add or remove. With -Apply it writes
  the list into the rulesets' required-status-checks rule, leaves every other rule as it was, and reads them back.

  Run it AFTER the pull request that adds a new CI job is merged, never before: a check that is required but never
  runs leaves every pull request waiting for it ("Expected - Waiting for status to be reported").

  Needs gh, signed in as the repository's owner (rulesets are read and written through GitHub's REST API).

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File scripts\set-required-checks.ps1           # dry run: what would change
  powershell -ExecutionPolicy Bypass -File scripts\set-required-checks.ps1 -Apply    # make both rulesets match
#>
param(
    [switch]$Apply,                                   # write the rulesets; without it, nothing changes
    [string]$Repo = 'nikmar0808/eai-aws-poc',         # owner/name of the repository (eai-backend-poc keeps its own copy)
    [string]$SaveBodies = ''                          # a folder: save each request body there (for review)
)
$ErrorActionPreference = 'Stop'

# The rulesets to keep in step: develop and main need the same checks (a promotion runs the same jobs).
$rulesetNames = @('develop-protection', 'main-protection')

# The required checks: one line per CI job, exactly as GitHub names its check run. A matrix job is named by its
# name: line with the matrix value filled in, for example 'image-scan (eai-java-gateway)'.
$required = @(
    'secret-scan',                                    # ci.yml: TruffleHog and Gitleaks over the history
    'dependency-scan',                                # ci.yml: Trivy over the dependency files
    'contract-lint',                                  # ci.yml: Spectral, AsyncAPI, event examples
    'contract-breaking-change',                       # contract-check.yml: oasdiff and the registry's rule
    'java-build-test',                                # ci.yml: java-gateway's tests and coverage gate
    'python-build-test',                              # ci.yml: python-validator's ruff, mypy, tests, coverage
    'usage-build-test',                               # ci.yml: usage-service (POC 4; missing from the rulesets until POC 5 Stage 8)
    'notification-build-test',                        # ci.yml: notification-service (POC 4; missing until POC 5 Stage 8)
    'image-scan (eai-java-gateway)',                  # ci.yml, pull requests only: each built image scanned by Trivy
    'image-scan (eai-python-validator)',
    'image-scan (eai-usage-service)',                 # POC 4; missing until POC 5 Stage 8
    'image-scan (eai-notification-service)',          # POC 4; missing until POC 5 Stage 8
    'image-scan (eai-kafka-connect)',                 # POC 5 Stage 8: the fifth image
    'e2e',                                            # ci.yml: the whole Compose stack and the end-to-end suite
    'chart-check',                                    # ci.yml, POC 5 Stage 7: the Helm chart and its alert rules
    'k8s-kind',                                       # ci.yml, POC 5 Stage 7: the chart installed into a kind cluster
    'changes',                                        # ci.yml, POC 6 Stage 1B: the path filter. Required because a failed
                                                      #   changes job skips the jobs that need it, and a skipped check counts as passed
    'iac-check'                                       # ci.yml, POC 6 Stage 1B: terraform fmt and validate, Trivy's config scan
)
$actionsAppId = 15368                                 # GitHub Actions' app ID: only a check from Actions counts

# gh prints JSON over several lines; Windows PowerShell 5.1 must get it as one string to parse it.
function Read-Json([string[]]$lines) { ($lines -join "`n") | ConvertFrom-Json }

$all = Read-Json (gh api "repos/$Repo/rulesets")
if ($LASTEXITCODE -ne 0) { throw "gh api could not list the rulesets of $Repo" }

$changes = 0
foreach ($name in $rulesetNames) {
    $summary = $all | Where-Object { $_.name -eq $name }
    if (-not $summary) { throw "no ruleset named $name in $Repo" }
    $rs = Read-Json (gh api "repos/$Repo/rulesets/$($summary.id)")
    $rule = $rs.rules | Where-Object { $_.type -eq 'required_status_checks' }
    if (-not $rule) { throw "ruleset $name has no required-status-checks rule" }

    # Compare by name: what the rule has now against the list above.
    $current = @($rule.parameters.required_status_checks | ForEach-Object { $_.context })
    $toAdd    = @($required | Where-Object { $current -notcontains $_ })
    $toRemove = @($current  | Where-Object { $required -notcontains $_ })
    "== $name (ruleset $($rs.id)): $($current.Count) required now, $($required.Count) in the list"
    $toAdd    | ForEach-Object { "   add     $_" }
    $toRemove | ForEach-Object { "   remove  $_" }
    if ($toAdd.Count -eq 0 -and $toRemove.Count -eq 0) { '   nothing to change'; continue }
    $changes++

    # The new rule: the list above, in its order, each check tied to GitHub Actions. Every other rule and setting of
    # the ruleset is sent back unchanged (a PUT replaces the whole ruleset, so nothing may be left out).
    $rule.parameters.required_status_checks = @($required | ForEach-Object { [pscustomobject]@{ context = $_; integration_id = $actionsAppId } })
    $body = [ordered]@{
        name          = $rs.name
        target        = $rs.target
        enforcement   = $rs.enforcement
        bypass_actors = @($rs.bypass_actors)
        conditions    = $rs.conditions
        rules         = @($rs.rules)
    }
    $json = $body | ConvertTo-Json -Depth 20
    $file = Join-Path $env:TEMP "ruleset-$($rs.id).json"
    [System.IO.File]::WriteAllText($file, $json, (New-Object System.Text.UTF8Encoding $false))   # UTF-8 without BOM
    if ($SaveBodies) { Copy-Item $file (Join-Path $SaveBodies "ruleset-$($rs.id)-body.json") -Force }

    if ($Apply) {
        gh api --method PUT "repos/$Repo/rulesets/$($rs.id)" --input $file --silent
        if ($LASTEXITCODE -ne 0) { throw "GitHub refused the change to $name" }
        $after = Read-Json (gh api "repos/$Repo/rulesets/$($rs.id)")
        $now = @(($after.rules | Where-Object { $_.type -eq 'required_status_checks' }).parameters.required_status_checks | ForEach-Object { $_.context })
        "   written: $($now.Count) required checks now"
    }
    Remove-Item $file
}
if (-not $Apply -and $changes -gt 0) { "dry run: nothing was changed. Run again with -Apply to write the list." }
