# Runbook: the deploy on AWS (POC 6)

How a build reaches the session's machine, and what to do when it does not. Design: ADR-025 (the front door) and
ADR-026 (the deploy). Laptop commands run in PowerShell from the repository root.

## The normal path
1. A promotion PR into `main` is merged. `Deploy` starts: job `find` names the build and the machine.
2. Job `deploy` waits for approval (environment `production`). Approve it in the run's page ("Review deployments").
3. The machine upgrades, judges health and, on failure, rolls back by itself. The job's log shows the machine's output.
4. The smoke test checks the public address.

The same deploy from the laptop (for drills, or when GitHub is not available):
`powershell -ExecutionPolicy Bypass -File scripts\aws-stack.ps1 -Step Deploy -Tag <12 characters>`.

## Drills (Stage 5)
| Drill | How | What happens | Exit code |
|---|---|---|---|
| Deploy an older build, then the current one again | `-Step Deploy -Tag <older>`, then `-Step Deploy` | Two upgrades, each healthy; `helm history` shows both revisions | 0, 0 |
| A release whose images cannot be pulled | `-Step Deploy -ImageTag 000000000000` | The upgrade's hook Jobs or pods stay in `ImagePullBackOff`; Helm gives up after 5 minutes; `helm rollback` to the revision before; healthy again | 3 |

## When the deploy job fails
| What the job says | Meaning | What to do |
|---|---|---|
| `no session is running (no machine)` (green, a notice) | No session | Start one (`terraform -chdir=infra/session apply`, then `aws-stack.ps1 -Step Ready` and `-Step Install`), then run Deploy by hand |
| `... is not a commit of main` / `no published build is part of main` | The build asked for is not promoted, or publish failed | Promote, or check the develop run's `publish` job |
| `AccessDeniedException ... ssm:SendCommand` | The CI role lacks the Stage 5 permissions, or the machine is not tagged `eai-aws-poc-machine` | `terraform -chdir=infra/bootstrap plan` from the laptop; the session layer tags the machine |
| `InvalidParameters` | The tag is not 12 hexadecimal characters | Fix the input |
| exit code 3 | The build failed; the machine runs the previous revision, healthy | Read the job's log (`DEPLOY FAILED` and the pods listed), fix the build, promote again |
| exit code 4 | The rollback is not healthy either | `aws-stack.ps1 -Step Health`, `-Step Log`; `kubectl -n eai get pods` from a Session Manager shell; `docs/runbooks/k8s-triage.md` |
| Smoke test: issuer not the public address | The release lost `config.kcHostname` | Re-install with `aws-stack.ps1 -Step Install` |
| Smoke test: `503` on `/health` | API Gateway finds no machine in Cloud Map, or Traefik does not answer | `terraform -chdir=infra/session state list` shows `aws_service_discovery_instance.machine`; `aws-stack.ps1 -Step Front` |
