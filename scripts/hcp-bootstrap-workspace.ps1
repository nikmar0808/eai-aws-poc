# hcp-bootstrap-workspace.ps1
# Creates the HCP Terraform workspace that holds infra/bootstrap's state, with execution mode "local", if it does not
# exist yet; then prints its settings. Running it again changes nothing.
#
# Why a script and not Terraform: infra/bootstrap keeps its state IN this workspace, so it cannot create it (a layer
# cannot create the place its own state lives before it has run). And the mode must be "local" BEFORE the first
# `terraform init`: the organisation's default is "remote", which would run the bootstrap on HCP's machines, where no
# AWS credentials exist until the bootstrap has created the role they use.
#
# Run (after `terraform login`):  powershell -ExecutionPolicy Bypass -File scripts\hcp-bootstrap-workspace.ps1
# PowerShell 5.1; ASCII only.
param(
    [string]$Organization = 'MyOtg',
    [string]$Workspace = 'eai-aws-bootstrap',
    # The Terraform version recorded on the workspace. It must equal the laptop's (`terraform version`): with local
    # execution, Terraform refuses to work with a workspace set to a different version, and a workspace created without
    # one is set to the newest release.
    [string]$TerraformVersion = '1.15.8'
)
$ErrorActionPreference = 'Stop'

# The token `terraform login` saved. It is used in a request header only, never printed.
$cred = Join-Path $env:APPDATA 'terraform.d\credentials.tfrc.json'
if (-not (Test-Path $cred)) { throw "No HCP Terraform sign-in at $cred. Run: terraform login" }
$token = ((Get-Content $cred -Raw | ConvertFrom-Json).credentials.'app.terraform.io').token
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12   # PowerShell 5.1 needs TLS 1.2 named
$headers = @{ Authorization = "Bearer $token"; 'Content-Type' = 'application/vnd.api+json' }
$api = 'https://app.terraform.io/api/v2'

# Does it exist? The API answers 404 when it does not.
$ws = $null
try { $ws = Invoke-RestMethod -Headers $headers -Uri "$api/organizations/$Organization/workspaces/$Workspace" }
catch { if ($_.Exception.Response.StatusCode.value__ -ne 404) { throw } }

if (-not $ws) {
    # The request body, in HCP Terraform's JSON:API shape. "setting-overwrites" says: this workspace's own execution
    # mode wins over the organisation's default.
    $body = @{
        data = @{
            type       = 'workspaces'
            attributes = @{
                name                 = $Workspace
                description          = 'State of eai-aws-poc infra/bootstrap. Runs locally on the laptop (aws login); state only here.'
                'execution-mode'     = 'local'
                'terraform-version'  = $TerraformVersion
                'setting-overwrites' = @{ 'execution-mode' = $true }
                'auto-apply'         = $false
            }
        }
    } | ConvertTo-Json -Depth 5
    $ws = Invoke-RestMethod -Method Post -Headers $headers -Uri "$api/organizations/$Organization/workspaces" -Body $body
    "created workspace $Workspace"
}
else { "workspace $Workspace exists already: not changed" }

$a = $ws.data.attributes
"  id:              $($ws.data.id)"
"  execution mode:  $($a.'execution-mode')   (must be: local)"
"  Terraform:       $($a.'terraform-version')   (must equal the laptop's: $TerraformVersion)"
"  project id:      $($ws.data.relationships.project.data.id)"
if ($a.'execution-mode' -ne 'local') { throw "Execution mode is $($a.'execution-mode'), not local. Set it to Local in the workspace's Settings > General, then run this script again." }
