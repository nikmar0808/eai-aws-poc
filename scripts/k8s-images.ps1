# Builds the backend's images from their Dockerfiles and pushes them to the local registry, where the cluster pulls
# them from (Stage 0). The cluster never sees the images in Docker Desktop's own list; only the registry.
#   localhost:5001/eai-java-gateway:<tag>         from 01-java-ingestion-service
#   localhost:5001/eai-python-validator:<tag>     from 02-python-transformation-api
#   localhost:5001/eai-kafka-connect:<tag>        from deploy/kafka-connect (Strimzi's Kafka image + Debezium)
#   localhost:5001/eai-usage-service:<tag>        from 03-java-usage-service
#   localhost:5001/eai-notification-service:<tag> from 04-python-notification-service
# The tag (Stage 4): one per build, never reused, so the cluster can always tell which build runs, and an older
# release can be rolled back to its own images:
#   <short commit SHA>                     when the working tree has no uncommitted changes (what CI does)
#   <short commit SHA>-dirty-<date-time>   when it has: the images then hold changes no commit has yet
# The tag used is written to %TEMP%\eai-image-tag.txt, where scripts\k8s-helm.ps1 reads it, and printed at the end.
# Stages 1 to 3 reused the tag "dev" (with imagePullPolicy Always and a restart of every service at every deploy).
# Usage (from the repository root):
#   powershell -ExecutionPolicy Bypass -File scripts\k8s-images.ps1
#   powershell -ExecutionPolicy Bypass -File scripts\k8s-images.ps1 -Tag dev    # a tag of one's own choosing
param(
    [string]$Registry = 'localhost:5001',   # a name inside image names, read by Docker's engine (Stage 0, Part A)
    [string]$Tag = ''                       # empty: worked out from Git as described above
)
$ErrorActionPreference = 'Continue'
$repo = Split-Path -Parent $PSScriptRoot
$tagFile = Join-Path $env:TEMP 'eai-image-tag.txt'
function Fail([string]$message) { Write-Host "FAILED: $message" -ForegroundColor Red; exit 1 }

if (-not $Tag) {
    # git rev-parse --short HEAD: the current commit's ID, shortened to 7 characters (enough to be unique here).
    $sha = git -C $repo rev-parse --short HEAD
    if ($LASTEXITCODE -ne 0) { Fail 'not a Git working tree: give -Tag' }
    # git status --porcelain prints one line per changed or new file, nothing when the tree is clean.
    $changes = @(git -C $repo status --porcelain)
    if ($changes.Count -gt 0) { $Tag = "$sha-dirty-$(Get-Date -Format 'yyyyMMdd-HHmmss')" } else { $Tag = $sha }
}

# Each line: the image's name in the registry, and the folder holding its Dockerfile.
$images = @(
    @{ Name = 'eai-java-gateway';     Folder = '01-java-ingestion-service' },
    @{ Name = 'eai-python-validator'; Folder = '02-python-transformation-api' },
    @{ Name = 'eai-kafka-connect';    Folder = 'deploy\kafka-connect' },
    @{ Name = 'eai-usage-service';    Folder = '03-java-usage-service' },
    @{ Name = 'eai-notification-service'; Folder = '04-python-notification-service' }
)
foreach ($image in $images) {
    $ref = "$Registry/$($image.Name):$Tag"
    Write-Host "== build $ref" -ForegroundColor Cyan
    # The same build Compose does, under the registry's name. Docker reuses cached layers from earlier builds, so an
    # unchanged service builds in seconds and its push sends only the new tag, not the layers again.
    docker build -t $ref (Join-Path $repo $image.Folder)
    if ($LASTEXITCODE -ne 0) { Fail "docker build of $ref" }
    Write-Host "== push $ref" -ForegroundColor Cyan
    docker push $ref
    if ($LASTEXITCODE -ne 0) { Fail "docker push of $ref (is the registry running? scripts\kind-up.ps1)" }
}
# Recorded for scripts\k8s-helm.ps1 (ASCII: PowerShell 5.1's default would write UTF-16).
Set-Content -Path $tagFile -Value $Tag -Encoding ASCII
# The registry's own list, through its address on this machine (127.0.0.1, not localhost).
$port = $Registry.Split(':')[1]
$catalog = (Invoke-WebRequest -UseBasicParsing -Uri "http://127.0.0.1:$port/v2/_catalog").Content
Write-Host "Registry now holds: $catalog" -ForegroundColor Green
Write-Host "Image tag: $Tag (written to $tagFile)" -ForegroundColor Green
