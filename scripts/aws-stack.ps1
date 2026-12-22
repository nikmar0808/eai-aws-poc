# Works on the session's machine from the laptop, through AWS Systems Manager Run Command: no SSH, no open port, no
# password. Each step sends shell commands to the machine, waits for them, and prints what they printed.
#   -Step Ready    waits until the machine is usable: its Systems Manager agent Online, cloud-init finished, k3s's own
#                  workloads rolled out, Traefik's install Job succeeded (it fails once or twice at start, then succeeds)
#   -Step Install  Strimzi, the monitoring stack, the External Secrets Operator and the Secret it makes from Parameter
#                  Store (Stage 4), then the chart from ECR (deploy/aws/stack-install.sh)
#   -Step Health   the health check of scripts/k8s-drill.ps1 -Check, on the machine
#   -Step Measure  memory, disk, CPU, and what the pods request (the sizing evidence)
#   -Step Database the RDS database from inside (Stage 3): connections and their encryption, the replication slots
#   -Step Secrets  the Secret eai-secrets as the External Secrets Operator keeps it (Stage 4): each key's length and
#                  whether it equals its parameter, never a value
#   -Step Front    Stage 5: the public address from the laptop: health 200, ingest without a token 401, a closed path
#                  404, and the token issuer Keycloak publishes (must be <address>/realms/eai)
#   -Step Deploy   Stage 5: what CI's deploy job does, sent from the laptop: the Systems Manager document eai-aws-poc-deploy
#                  with -Tag <build> (default: the newest chart in ECR) and, for the failed-release drill only, -ImageTag
#   -Step E2E      Stage 5: the e2e suite (all but the resilience tests) as a Job inside the cluster, at the deployed
#                  commit, calling the gateway and Keycloak through the PUBLIC address (the rest inside the cluster)
#   -Step Log      the last 150 lines of the machine's /var/log/eai-stack.log (when a step's output was cut off)
# Usage (from the repository root, after `terraform -chdir=infra/session apply`):
#   powershell -ExecutionPolicy Bypass -File scripts\aws-stack.ps1 -Step Ready
#   powershell -ExecutionPolicy Bypass -File scripts\aws-stack.ps1 -Step Install [-Tag <12-character tag>]
#   ... -LogDir <folder>   also writes the output to <folder>\aws-stack-<step>.log (UTF-8)
param(
    [ValidateSet('Ready', 'Install', 'Health', 'Measure', 'Database', 'Secrets', 'Front', 'Deploy', 'E2E', 'Log')][string]$Step = 'Ready',
    [string]$Tag = '',        # empty: the newest chart CI published to ECR, and the images of the same build
    [string]$ImageTag = '',   # -Step Deploy only: another image tag than -Tag (the failed-release drill)
    [string]$LogDir = ''      # empty: the console only
)
$ErrorActionPreference = 'Continue'
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$env:PYTHONUTF8 = '1'         # the AWS CLI writes UTF-8 (a Windows code page cannot show every character it prints)
$repo = Split-Path -Parent $PSScriptRoot
$region = 'ap-south-1'
$log = if ($LogDir) { New-Item -ItemType Directory -Force -Path $LogDir | Out-Null; Join-Path $LogDir "aws-stack-$Step.log" } else { '' }
if ($log) { Set-Content $log "== aws-stack $Step started $(Get-Date -Format s)" -Encoding UTF8 }
function Say([string]$t) { $t; if ($log) { Add-Content $log $t -Encoding UTF8 } }
function Fail([string]$t) { Say "FAILED: $t"; exit 1 }

# Sends shell lines to the machine (document AWS-RunShellScript, run as root), waits, returns the output. Run Command
# keeps at most the first 24,000 characters of a command's output; the machine's log keeps everything (-Step Log).
function Invoke-Remote([string[]]$lines, [int]$timeout = 600) {
    $pf = Join-Path $env:TEMP 'eai-ssm-params.json'
    Set-Content $pf (@{ commands = @($lines); executionTimeout = @("$timeout") } | ConvertTo-Json -Depth 3) -Encoding ASCII
    $cid = aws ssm send-command --region $region --document-name AWS-RunShellScript --instance-ids $script:id `
        --parameters "file://$pf" --query 'Command.CommandId' --output text 2>&1
    if ($LASTEXITCODE -ne 0) { return "SEND FAILED: $cid" }
    do {
        Start-Sleep -Seconds 10
        $inv = aws ssm get-command-invocation --region $region --command-id $cid --instance-id $script:id --output json 2>$null | ConvertFrom-Json
    } while (-not $inv -or $inv.Status -in @('Pending', 'InProgress', 'Delayed'))
    $out = "$($inv.StandardOutputContent)"
    if ($inv.StandardErrorContent) { $out += "`n-- stderr:`n$($inv.StandardErrorContent)" }
    "[command status: $($inv.Status), exit code $($inv.ResponseCode)]`n$out"
}

# Copies a laptop file to the machine in base64 pieces of 2,500 characters (one small command each), decodes it there,
# and prints its MD5 on the machine, to compare with the laptop's. Run Command's output ends with an empty line, so the
# MD5 is the last line that starts with 32 hexadecimal characters (Stage 2: "Select-Object -Last 1" printed nothing).
function Send-File([string]$local, [string]$remote) {
    $b64 = [Convert]::ToBase64String([IO.File]::ReadAllBytes($local))
    $null = Invoke-Remote @("rm -f $remote.b64") 60
    for ($i = 0; $i -lt $b64.Length; $i += 2500) {
        $null = Invoke-Remote @("echo '$($b64.Substring($i, [Math]::Min(2500, $b64.Length - $i)))' >> $remote.b64") 60
    }
    Say ("  laptop: " + (Get-FileHash -Algorithm MD5 $local).Hash.ToLower() + "  $local")
    $md5 = (Invoke-Remote @("base64 -d $remote.b64 > $remote", "rm -f $remote.b64", "md5sum $remote") 60) -split "`n" |
        Where-Object { $_ -match '^[0-9a-f]{32}\s' } | Select-Object -Last 1
    if ($md5) { Say "  machine: $($md5.Trim())" } else { Say '  machine: (no MD5 returned)' }
}

# A machine-side script: TAG=<tag>, DBHOST=<the database's address> and API=<the public address>, then
# deploy/aws/common.sh, then the step's own lines; Linux line ends.
function New-RemoteScript([string]$name, [string[]]$body) {
    $text = (@("TAG=$script:tag", "DBHOST=$script:db", "API=$script:api") + (Get-Content (Join-Path $repo 'deploy\aws\common.sh')) + $body) -join "`n"
    $file = Join-Path $env:TEMP $name
    [IO.File]::WriteAllText($file, $text + "`n", (New-Object Text.ASCIIEncoding))
    $file
}

# ---- Which machine: the session layer's output (HCP Terraform holds the state). ----
$script:id = (terraform -chdir="$repo\infra\session" output -raw instance_id 2>$null)
if (-not ($script:id -match '^i-[0-9a-f]+$')) { Fail "no machine: run terraform -chdir=infra/session apply first (output: $script:id)" }
Say "machine: $script:id"
# Stage 3: the session's RDS database, from the same outputs. Needed by -Step Install (the chart's postgres.host) and
# -Step Database; the other steps only show it.
$script:db = (terraform -chdir="$repo\infra\session" output -raw db_address 2>$null)
if (-not ($script:db -match '^eai-aws-poc-db\.[a-z0-9]+\.ap-south-1\.rds\.amazonaws\.com$')) {
    if ($Step -in @('Install', 'Database')) { Fail "no database address: run terraform -chdir=infra/session apply first (output: $script:db)" }
    $script:db = ''
}
Say "database: $(if ($script:db) { $script:db } else { '(none)' })"
# Stage 5: the public address (the foundation's API, read by the session layer). Needed by -Step Install (Keycloak's
# name and the token issuer), -Step Front and -Step E2E.
$script:api = (terraform -chdir="$repo\infra\session" output -raw api_endpoint 2>$null)
if (-not ($script:api -match '^https://[a-z0-9]+\.execute-api\.ap-south-1\.amazonaws\.com$')) {
    if ($Step -in @('Install', 'Front', 'E2E')) { Fail "no public address: run terraform -chdir=infra/session apply first (output: $script:api)" }
    $script:api = ''
}
Say "public address: $(if ($script:api) { $script:api } else { '(none)' })"
$t0 = Get-Date

# ---- Which build: the newest chart in ECR, unless -Tag is given. ----
$script:tag = $Tag
if (-not $script:tag) {
    $v = aws ecr describe-images --region $region --repository-name eai-aws-poc/charts/eai --query 'sort_by(imageDetails,&imagePushedAt)[-1].imageTags[0]' --output text 2>&1
    if ("$v" -match '-sha-([0-9a-f]{12})$') { $script:tag = $Matches[1] } else { Fail "no chart found in ECR ($v)" }
}
Say "build: $script:tag (chart 0.1.0-sha-$script:tag)"

if ($Step -eq 'Ready') {
    $ok = $false
    for ($i = 0; $i -lt 40; $i++) {
        $p = aws ssm describe-instance-information --region $region --filters "Key=InstanceIds,Values=$script:id" --query 'InstanceInformationList[0].PingStatus' --output text 2>$null
        if ($p -eq 'Online') { $ok = $true; break }
        Start-Sleep -Seconds 15
    }
    if (-not $ok) { Fail 'the Systems Manager agent is not Online after 10 minutes (see the Stage 2B document, Part D)' }
    Say "Systems Manager agent: Online after $([int]((Get-Date) - $t0).TotalSeconds) s"
    $check = @(
        'export KUBECONFIG=/etc/rancher/k3s/k3s.yaml; K="/usr/local/bin/k3s kubectl -n kube-system"',
        'for i in $(seq 1 60); do [ -f /var/lib/eai-init-done ] && break; sleep 10; done',
        'echo "init-done: $(cat /var/lib/eai-init-done 2>/dev/null || echo MISSING)"',
        'for i in $(seq 1 60); do [ "$($K get job helm-install-traefik -o jsonpath={.status.succeeded} 2>/dev/null)" = "1" ] && break; sleep 10; done',
        'for d in coredns local-path-provisioner metrics-server traefik; do $K rollout status deployment/$d --timeout=300s; done',
        'for ds in $($K get daemonset -o name | grep svclb-traefik); do $K rollout status $ds --timeout=300s; done',
        'echo "traefik install job succeeded: $($K get job helm-install-traefik -o jsonpath={.status.succeeded})"',
        '/usr/local/bin/k3s --version | head -1',
        '/usr/local/bin/k3s kubectl get nodes',
        'free -m | head -2'
    )
    Invoke-Remote $check 900 | ForEach-Object { Say $_ }
}
elseif ($Step -eq 'Install') {
    Say '-- copying the two values files and the install script to the machine (MD5s must match)'
    Send-File (Join-Path $repo 'deploy\helm\eai\values-aws.yaml') '/root/values-aws.yaml'
    Send-File (Join-Path $repo 'deploy\monitoring\kube-prometheus-stack.yaml') '/root/kube-prometheus-stack.yaml'
    Send-File (New-RemoteScript 'eai-install.sh' (Get-Content (Join-Path $repo 'deploy\aws\stack-install.sh'))) '/root/eai-install.sh'
    Say '-- installing (about 6 to 10 minutes)'
    Invoke-Remote @('bash /root/eai-install.sh') 2400 | ForEach-Object { Say $_ }
}
elseif ($Step -eq 'Health') {
    Send-File (New-RemoteScript 'eai-health.sh' @('health')) '/root/eai-health.sh'
    Invoke-Remote @('bash /root/eai-health.sh') 120 | ForEach-Object { Say $_ }
}
elseif ($Step -eq 'Database') {
    Send-File (New-RemoteScript 'eai-database.sh' @('dbcheck')) '/root/eai-database.sh'
    Invoke-Remote @('bash /root/eai-database.sh') 180 | ForEach-Object { Say $_ }
}
elseif ($Step -eq 'Secrets') {
    Send-File (New-RemoteScript 'eai-secretcheck.sh' @('secretcheck')) '/root/eai-secretcheck.sh'
    Invoke-Remote @('bash /root/eai-secretcheck.sh') 180 | ForEach-Object { Say $_ }
}
elseif ($Step -eq 'Measure') {
    Send-File (New-RemoteScript 'eai-measure.sh' @('measure')) '/root/eai-measure.sh'
    Invoke-Remote @('bash /root/eai-measure.sh') 120 | ForEach-Object { Say $_ }
}
elseif ($Step -eq 'Front') {
    # curl.exe (Windows 10 and later) prints the status; the body's first 120 characters follow.
    $tmp = Join-Path $env:TEMP 'eai-front.txt'
    function Hit([string]$m, [string]$p, [string]$expect) {
        Remove-Item $tmp -ErrorAction SilentlyContinue
        $code = & curl.exe -s -o $tmp -w '%{http_code}' -X $m -H 'Content-Type: application/json' $(if ($m -eq 'POST') { @('--data-binary', '{}') }) "$script:api$p" 2>&1
        $b = if (Test-Path $tmp) { "$(Get-Content $tmp -Raw)" -replace '\s+', ' ' } else { '' }
        if ($b.Length -gt 120) { $b = $b.Substring(0, 120) + '...' }
        Say ("  {0} {1}  {2} {3} | {4}" -f $code, $(if ("$code" -eq $expect) { 'as expected' } else { "EXPECTED $expect" }), $m, $p, $b)
    }
    Hit 'GET' '/health' '200'
    Hit 'POST' '/api/v1/ingest/bulk' '401'
    Hit 'GET' '/realms/master/.well-known/openid-configuration' '404'
    Hit 'GET' '/realms/eai/.well-known/openid-configuration' '200'
    $iss = ((Get-Content $tmp -Raw) | ConvertFrom-Json).issuer
    Say "  issuer: $iss $(if ($iss -eq "$script:api/realms/eai") { '(the public address: as expected)' } else { "(EXPECTED $script:api/realms/eai)" })"
}
elseif ($Step -eq 'Deploy') {
    # Exactly what CI's deploy job sends (.github/workflows/deploy.yml): the document, with the build as its parameter.
    $pf = Join-Path $env:TEMP 'eai-deploy-params.json'
    Set-Content $pf (@{ Tag = @($script:tag); ImageTag = @($ImageTag) } | ConvertTo-Json -Depth 3) -Encoding ASCII
    Say "-- sending eai-aws-poc-deploy: Tag=$script:tag ImageTag=$(if ($ImageTag) { $ImageTag } else { '(same)' })"
    $cid = aws ssm send-command --region $region --document-name eai-aws-poc-deploy --instance-ids $script:id `
        --parameters "file://$pf" --timeout-seconds 600 --query 'Command.CommandId' --output text 2>&1
    if ($LASTEXITCODE -ne 0) { Fail "send-command: $cid" }
    Say "command: $cid"
    do {
        Start-Sleep -Seconds 15
        $inv = aws ssm get-command-invocation --region $region --command-id $cid --instance-id $script:id --output json 2>$null | ConvertFrom-Json
    } while (-not $inv -or $inv.Status -in @('Pending', 'InProgress', 'Delayed'))
    Say "[command status: $($inv.Status), exit code $($inv.ResponseCode)]"
    "$($inv.StandardOutputContent)" -split "`n" | ForEach-Object { Say $_ }
    if ($inv.StandardErrorContent) { Say '-- stderr:'; "$($inv.StandardErrorContent)" -split "`n" | Select-Object -Last 20 | ForEach-Object { Say $_ } }
}
elseif ($Step -eq 'E2E') {
    Send-File (New-RemoteScript 'eai-e2e.sh' (Get-Content (Join-Path $repo 'deploy\aws\e2e-job.sh'))) '/root/eai-e2e.sh'
    Invoke-Remote @('bash /root/eai-e2e.sh') 1500 | ForEach-Object { Say $_ }
}
else {
    Invoke-Remote @('tail -n 150 /var/log/eai-stack.log') 60 | ForEach-Object { Say $_ }
}
Say "== aws-stack $Step finished $(Get-Date -Format s) (took $([int]((Get-Date) - $t0).TotalSeconds) s)"
