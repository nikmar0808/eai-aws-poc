# aws-billable-check.ps1
# Lists everything in the AWS account that can cost money, in EVERY enabled Region, plus the account-wide
# (global) services. It only reads: every call is a describe / list / get call. Nothing is created or changed.
#
# Why it exists: in November 2026 an old stack ran for a month unnoticed and used about USD 30 of credits.
# The billing page shows charges a day late and only for what has already cost something; this script shows
# what exists right now, everywhere, so the end of every working session can end with "CLEAN".
#
# Run (from the repository root, after `aws login`):
#   powershell -ExecutionPolicy Bypass -File scripts\aws-billable-check.ps1
#   powershell -ExecutionPolicy Bypass -File scripts\aws-billable-check.ps1 -Regions ap-south-1   # one Region only
#   powershell -ExecutionPolicy Bypass -File scripts\aws-billable-check.ps1 -Regions ap-south-1,us-east-1   # the short check
#   powershell -ExecutionPolicy Bypass -File scripts\aws-billable-check.ps1 -Log C:\poc\scratch\check.log
#
# Exit code: 0 = nothing that costs money while idle; 2 = something was found; 1 = could not run (no sign-in).
# Two kinds of finding are printed:
#   COSTS-WHILE-IT-EXISTS  charged by the hour or by the GB-month even when nobody uses it (machines, disks,
#                          addresses, load balancers, databases, clusters, stored images, keys, secrets)
#   COSTS-ONLY-WHEN-USED   free while idle (Lambda functions, API Gateway APIs); listed so they are not forgotten
# The account's free defaults (default VPC, subnets, security groups, IAM roles) are not listed: they cost nothing.
# PowerShell 5.1 compatible; ASCII only.

param(
    [string[]]$Regions = @(),      # empty = every Region enabled in the account
    [string]$Log = ''              # optional: also append the report to this file (UTF-8)
)

$ErrorActionPreference = 'Continue'
# Stage 5: "powershell -File ... -Regions ap-south-1,us-east-1" hands the script ONE text "ap-south-1,us-east-1"
# (Windows PowerShell does not split commas given with -File). Split them here, so both ways of calling work.
$Regions = @($Regions | ForEach-Object { "$_" -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
$script:found = 0                  # number of COSTS-WHILE-IT-EXISTS findings
$script:idle = 0                   # number of COSTS-ONLY-WHEN-USED findings
$script:errors = 0                 # number of calls that failed (service missing in a Region, or no permission)

# Writes a line to the screen and, if -Log was given, to the log file.
function Say([string]$t) {
    Write-Host $t
    if ($Log -ne '') { Add-Content -Path $Log -Value $t -Encoding UTF8 }
}

# Runs one AWS CLI call in one Region and reports every non-empty line of its text output as a finding.
#   $region: the Region (or 'us-east-1' for account-wide services)
#   $what:   a short label, e.g. 'EC2 instances'
#   $kind:   'COSTS-WHILE-IT-EXISTS' or 'COSTS-ONLY-WHEN-USED'
#   $cli:    the CLI arguments, as an array (no spaces inside one argument: PowerShell 5.1 quotes them badly)
function Check([string]$region, [string]$what, [string]$kind, [string[]]$cli) {
    $out = & aws @cli --region $region --output text 2>&1
    if ($LASTEXITCODE -ne 0) {
        # A service that does not exist in an older or newer Region answers with an error: noted, not fatal.
        $script:errors++
        Say ("   [could not check] {0,-14} {1}: {2}" -f $region, $what, (($out | Select-Object -First 1) -replace '\s+', ' '))
        return
    }
    # --output text prints 'None' for an empty list in some commands: both mean "nothing here".
    $lines = @($out | ForEach-Object { "$_".Trim() } | Where-Object { $_ -ne '' -and $_ -ne 'None' })
    foreach ($l in $lines) {
        if ($kind -eq 'COSTS-WHILE-IT-EXISTS') { $script:found++ } else { $script:idle++ }
        Say ("   {0,-22} {1,-14} {2,-26} {3}" -f $kind, $region, $what, ($l -replace '\s+', ' '))
    }
}

# 1. Who is asking. Without a sign-in nothing else can work, so stop here with a clear message.
$who = aws sts get-caller-identity --query Arn --output text 2>&1
if ($LASTEXITCODE -ne 0) {
    Say 'Not signed in to AWS. Run:  aws login   then run this script again.'
    exit 1
}
Say "AWS billable check, $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), as $who"

# 2. Which Regions. Every Region enabled in the account, unless -Regions names some.
if ($Regions.Count -eq 0) {
    $Regions = @((aws account list-regions --region-opt-status-contains ENABLED ENABLED_BY_DEFAULT --query 'Regions[].RegionName' --output text 2>&1) -split '\s+' | Where-Object { $_ -match '^[a-z]{2}-[a-z]+-\d$' })
    if ($Regions.Count -eq 0) {
        # Older CLI, or no permission for the Account API: fall back to EC2's own list.
        $Regions = @((aws ec2 describe-regions --query 'Regions[].RegionName' --output text 2>&1) -split '\s+' | Where-Object { $_ -match '^[a-z]{2}-[a-z]+-\d$' })
    }
}
Say "Regions checked ($($Regions.Count)): $($Regions -join ' ')"
Say ''

# 3. Each Region. The order follows what costs most if forgotten.
foreach ($r in $Regions) {
    Write-Host "-- $r"
    # Machines that are running or stopped (stopped ones still pay for their disks). Terminated ones are gone.
    Check $r 'EC2 instances' 'COSTS-WHILE-IT-EXISTS' @('ec2', 'describe-instances', '--query', "Reservations[].Instances[?State.Name!='terminated'][].[InstanceId,InstanceType,State.Name]")
    # Disks: charged per GB-month whether attached or not.
    Check $r 'EBS volumes' 'COSTS-WHILE-IT-EXISTS' @('ec2', 'describe-volumes', '--query', 'Volumes[].[VolumeId,Size,State]')
    # Snapshots the account itself owns (not AWS's public ones).
    Check $r 'EBS snapshots' 'COSTS-WHILE-IT-EXISTS' @('ec2', 'describe-snapshots', '--owner-ids', 'self', '--query', 'Snapshots[].[SnapshotId,VolumeSize,StartTime]')
    # Elastic IPs: charged by the hour, attached or not (every public IPv4 address is).
    Check $r 'Elastic IPs' 'COSTS-WHILE-IT-EXISTS' @('ec2', 'describe-addresses', '--query', 'Addresses[].[PublicIp,AllocationId,AssociationId]')
    # NAT gateways: by the hour plus per GB. Deleted ones stay listed for a while, so they are filtered out.
    Check $r 'NAT gateways' 'COSTS-WHILE-IT-EXISTS' @('ec2', 'describe-nat-gateways', '--query', "NatGateways[?State!='deleted'].[NatGatewayId,State]")
    # Interface VPC endpoints: by the hour per Availability Zone. (Gateway endpoints for S3/DynamoDB are free.)
    Check $r 'VPC endpoints (interface)' 'COSTS-WHILE-IT-EXISTS' @('ec2', 'describe-vpc-endpoints', '--filters', 'Name=vpc-endpoint-type,Values=Interface', '--query', 'VpcEndpoints[].[VpcEndpointId,ServiceName]')
    # Application, Network and Gateway load balancers: by the hour.
    Check $r 'Load balancers' 'COSTS-WHILE-IT-EXISTS' @('elbv2', 'describe-load-balancers', '--query', 'LoadBalancers[].[LoadBalancerName,Type,State.Code]')
    # Databases (running or stopped: storage is charged either way) and manual snapshots of them.
    Check $r 'RDS instances' 'COSTS-WHILE-IT-EXISTS' @('rds', 'describe-db-instances', '--query', 'DBInstances[].[DBInstanceIdentifier,DBInstanceClass,DBInstanceStatus]')
    Check $r 'RDS manual snapshots' 'COSTS-WHILE-IT-EXISTS' @('rds', 'describe-db-snapshots', '--snapshot-type', 'manual', '--query', 'DBSnapshots[].[DBSnapshotIdentifier,AllocatedStorage]')
    # Automated backups RDS keeps after its database is deleted (kept unless the delete asked otherwise; charged as
    # backup storage). The session layer deletes them with the database (delete_automated_backups); this line proves it.
    Check $r 'RDS retained backups' 'COSTS-WHILE-IT-EXISTS' @('rds', 'describe-db-instance-automated-backups', '--query', 'DBInstanceAutomatedBackups[].[DBInstanceIdentifier,Status,AllocatedStorage]')
    # EKS clusters: USD 0.10 an hour each for the control plane alone.
    Check $r 'EKS clusters' 'COSTS-WHILE-IT-EXISTS' @('eks', 'list-clusters', '--query', 'clusters[]')
    # Container image repositories: charged per GB stored.
    Check $r 'ECR repositories' 'COSTS-WHILE-IT-EXISTS' @('ecr', 'describe-repositories', '--query', 'repositories[].repositoryName')
    # DynamoDB tables: storage, and capacity if provisioned.
    Check $r 'DynamoDB tables' 'COSTS-WHILE-IT-EXISTS' @('dynamodb', 'list-tables', '--query', 'TableNames[]')
    # Secrets Manager: about USD 0.40 per secret-month.
    Check $r 'Secrets Manager secrets' 'COSTS-WHILE-IT-EXISTS' @('secretsmanager', 'list-secrets', '--query', 'SecretList[].Name')
    # Customer-managed KMS keys: about USD 1 per key-month. AWS-managed keys (alias/aws/...) are free and skipped.
    $keys = @((aws kms list-keys --region $r --query 'Keys[].KeyId' --output text 2>$null) -split '\s+' | Where-Object { $_ -ne '' -and $_ -ne 'None' })
    foreach ($k in $keys) {
        $info = aws kms describe-key --key-id $k --region $r --query "KeyMetadata.[KeyManager,KeyState]" --output text 2>$null
        if ("$info" -match '^CUSTOMER\s+(Enabled|Disabled)') { $script:found++; Say ("   {0,-22} {1,-14} {2,-26} {3}" -f 'COSTS-WHILE-IT-EXISTS', $r, 'KMS customer keys', "$k $info") }
    }
    # CloudWatch log groups that hold data (storage is charged per GB; tiny for a POC, but listed).
    Check $r 'CloudWatch log groups' 'COSTS-WHILE-IT-EXISTS' @('logs', 'describe-log-groups', '--query', 'logGroups[?storedBytes>`0`].[logGroupName,storedBytes]')
    # Free while idle: listed so nothing is forgotten.
    Check $r 'Lambda functions' 'COSTS-ONLY-WHEN-USED' @('lambda', 'list-functions', '--query', 'Functions[].FunctionName')
    Check $r 'API Gateway HTTP APIs' 'COSTS-ONLY-WHEN-USED' @('apigatewayv2', 'get-apis', '--query', 'Items[].[Name,ApiId]')
    Check $r 'API Gateway REST APIs' 'COSTS-ONLY-WHEN-USED' @('apigateway', 'get-rest-apis', '--query', 'items[].[name,id]')
}

# 4. Account-wide services (one answer for the whole account).
Write-Host '-- account-wide'
Check 'us-east-1' 'S3 buckets' 'COSTS-WHILE-IT-EXISTS' @('s3api', 'list-buckets', '--query', 'Buckets[].Name')
Check 'us-east-1' 'Route 53 hosted zones' 'COSTS-WHILE-IT-EXISTS' @('route53', 'list-hosted-zones', '--query', 'HostedZones[].Name')
Check 'us-east-1' 'CloudFront distributions' 'COSTS-ONLY-WHEN-USED' @('cloudfront', 'list-distributions', '--query', 'DistributionList.Items[].[Id,DomainName]')

# 5. The verdict.
Say ''
if ($script:found -eq 0) {
    Say "CLEAN: nothing that costs money while idle. ($($script:idle) item(s) that cost only when used; $($script:errors) call(s) could not check.)"
    exit 0
}
Say "FOUND $($script:found) item(s) that cost money while they exist (and $($script:idle) that cost only when used). $($script:errors) call(s) could not check."
exit 2
