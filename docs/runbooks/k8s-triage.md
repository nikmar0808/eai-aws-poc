# Runbook: triage of the backend on Kubernetes

What to do when something in namespace `eai` is not working. It covers the failures seen most often in practice. Each was produced on purpose with `scripts/k8s-drill.ps1`, and the messages quoted below are the ones the cluster actually printed.

All commands are for Windows PowerShell 5.1, from the repository root, against the context `kind-eai`.

## 1. The routine: always the same steps, then the graphs

| Step | Command | What it answers |
|---|---|---|
| 1. get | `kubectl -n eai get pods` and `kubectl -n eai get deployments` | Which pod is not `Running` and `1/1`? What does the STATUS column say? And which Deployment is short of pods (`READY 0/1`, `0/0`)? A Deployment scaled to 0 has no pods at all, so only the second list shows it. |
| 2. describe | `kubectl -n eai describe pod <pod>` | **State**, **Last State** (with its **Reason** and **Exit Code**), **Ready**, **Restart Count**, and the **Events** at the bottom. The Events usually name the cause in one line. |
| 3. logs | `kubectl -n eai logs <pod> -c <container> --previous` | The application's own error from the run that ended. Without `--previous`, the logs come from the current run, which may not have failed yet. |
| 4. events | `kubectl -n eai get events --field-selector type=Warning --sort-by=.lastTimestamp` | What else went wrong recently in the namespace, newest last. |
| 5. graphs | Grafana `http://127.0.0.1:3000`, Prometheus `http://127.0.0.1:9090` (after `scripts\k8s-forward.ps1`) | **Since when?** and **how often?** — questions kubectl cannot answer. |

Three habits help:

- **Look for what is missing, not only for what is red.** A service with no pods at all (scaled to 0, or its Deployment deleted) leaves nothing in `get pods`. `get deployments` lists every service, with or without pods.

- **Read the Events, not only the STATUS column.** The column shows the state at the moment it is read. A failing image pull alternates between `ErrImagePull` and `ImagePullBackOff`, and a crashing container alternates between `Running`, `Error` and `CrashLoopBackOff`. The Events list every attempt, with counts such as `(x5 over 3m)`.
- **Check whether the service is actually down.** During a rolling update, Kubernetes keeps the old pods until a new one is Ready. So a broken new version often leaves the service working on the old pods: `kubectl -n eai get deployment <name>` still shows `READY 1/1`, with `UP-TO-DATE 1`. The urgency is different from a real outage.

## 2. By symptom

| STATUS (get pods) | Usual cause | Where the cause shows | Is the service down? | Fix |
|---|---|---|---|---|
| `Pending` | Requests bigger than any node can give; a PVC that cannot be bound | describe → Events: `FailedScheduling ... 0/3 nodes are available: 1 node(s) had untolerated taint(s), 2 Insufficient memory` | Not if an old pod is still running | Lower the requests (or add nodes); `kubectl rollout undo` to return to the previous version |
| `ErrImagePull` / `ImagePullBackOff` | Wrong image name or tag; registry unreachable; no pull permission | describe → Events: `Failed to pull image "localhost:5001/eai-python-validator:does-not-exist": ... NotFound` | Not if old pods are still running | Fix the tag (the chart's `image.tag`); `kubectl rollout undo` |
| `CreateContainerConfigError` (`Init:CreateContainerConfigError` when an init container needs it) | A Secret or ConfigMap, or one key in it, does not exist | describe → Events: `Error: couldn't find key API_SECURITY_TOKEN in Secret eai/eai-secrets` | **Yes**, for every pod created since the key went missing | Put the key back. Here the Secret is made from `.env`: `kubectl -n eai create secret generic eai-secrets --from-env-file=.env --dry-run=client -o yaml \| kubectl apply -f -`. The waiting pod then starts by itself |
| `CrashLoopBackOff` (alternating with `Running` and `Error`) | The program starts and exits: a wrong setting, a missing dependency, a bug | `logs --previous`: for example `java.net.UnknownHostException: postgres-db-old`. describe: `Last State: Terminated, Reason: Error, Exit Code: 1` | Not if an old pod is still running | Correct the setting; `kubectl rollout undo` |
| `OOMKilled` (in describe as **Last State**; `get pods` shows it briefly, then `CrashLoopBackOff`) | The container went over its memory **limit**, and the kernel killed it | describe: `Last State: Terminated, Reason: OOMKilled, Exit Code: 137`. Logs are often empty: the process had no chance to write anything | Not if an old pod is still running | Raise the limit to what the process needs (Grafana: *Kubernetes / Compute Resources / Pod* shows its memory over time), or find the leak |
| `Running` but `0/1` | The **readiness** check fails, so the pod is taken out of its Service | describe → Events: `Readiness probe failed: HTTP probe failed with statuscode: 503`. Then ask the pod why (below) | **Yes**: no traffic reaches it through its Service | Fix what the check depends on |
| `Running` with a growing RESTARTS count | The **liveness** check fails, or the process crashes after a while | describe → Events `Liveness probe failed`; `logs --previous` | Briefly, at each restart | Depends on the cause |
| Everything `Running 1/1`, yet data is missing | A consumer moved events to a dead-letter topic | Grafana *EAI - Kafka consumers and lag*: the dead-letter panel. The consumer's log: `permanent failure on grid-alerts[1]@30: not JSON ...; to the dead-letter topic` | No. One event did not get through | See section 4 |

### Ready 0/1: follow the dependency

java-gateway's readiness check is its own `/health`, which asks python-validator. When python-validator is gone, the gateway is healthy but not Ready. Ask the pod directly, by its address, from any pod that has `curl` (the broker pod does):

```powershell
$ip = kubectl -n eai get pods -l app=java-gateway -o 'jsonpath={.items[0].status.podIP}'
kubectl -n eai exec eai-dual-role-0 -c kafka -- curl -s "http://${ip}:8081/health"
```

The answer was `{"status":"DOWN","pythonValidator":"DOWN"}`, with HTTP 503. That makes the next place to look `kubectl -n eai get deployment python-validator`. When python-validator was scaled to 0, it showed `READY 0/0`, and `get pods` listed no python-validator pod at all: the cause was visible only as an absence.

What the outage looks like from each side:

| Asked through | Result |
|---|---|
| The Service, inside the cluster (`http://java-gateway:8081`) | No answer, timeout (curl exit code 28): the Service has no Ready endpoints. Check with `kubectl -n eai get endpointslices -l kubernetes.io/service-name=java-gateway` |
| The laptop's port-forward to `service/java-gateway` | Reaches the pod anyway (a port-forward goes to one pod and ignores readiness), and the gateway answers **502 Bad Gateway** |
| The laptop's port-forward when the pod does not run at all (`CreateContainerConfigError`) | `NOT open`: there is no container to forward to |

## 3. After a deploy: Helm

| Symptom | Where it shows | What it means | Fix |
|---|---|---|---|
| `helm upgrade` fails with `pre-upgrade hooks failed: resource Job/eai/db-migrate not ready ... context deadline exceeded` | `kubectl -n eai get jobs,pods`: the Job's pod is in `ImagePullBackOff` | The migration Jobs run before the new version and with its tag. A tag that does not exist stops the upgrade at the first one | With `--rollback-on-failure`, Helm has already rolled back (`helm -n eai history eai`: a `failed` revision, then `Rollback to <n>`), and nothing that serves traffic changed. The stuck Job stays behind, because a rollback does not remove hooks. Delete it: `kubectl -n eai delete job db-migrate`. The next good upgrade makes it again |
| `helm upgrade` fails with `conflict occurred while applying object eai/<name> ... Apply failed with 2 conflicts: conflicts with "kubectl-set"` | `helm -n eai history eai`: a `failed` revision | Someone changed the object by hand (`kubectl set`, `scale`, `edit`). Helm 4 applies its objects server-side, which records who last wrote each field (`managedFields`), and it refuses to overwrite another writer's field without being told | Decide which value is right. If the chart's: `powershell -ExecutionPolicy Bypass -File scripts\k8s-helm.ps1 -ForceConflicts` takes the fields back. If the hand edit's: put that value into the chart's values file first |

**Rule:** a hand edit during an incident is a temporary fix. It is written into the chart's values the same day, or undone, or the next deploy fails or reverses it.

## 4. Events: dead letters and the broker

**A dead-lettered event.** A consumer that meets a message it can never process (not JSON, a field missing, a zone nobody owns) copies it to `<topic>.DLT` at once and carries on, so lag stays at 0. To read it:

```powershell
powershell -ExecutionPolicy Bypass -File scripts\k8s-drill.ps1 -Fix poison
```

This prints the last message on `grid-alerts.DLT` with its headers: original topic, partition, offset, consumer group, the error's class and message, and the number of attempts. Then decide:

- **Discard it**, if the message is junk.
- **Fix the cause and replay**, if a good event failed (an unknown zone that is now registered, say). The replay command for notification-service is run inside its pod:

  ```powershell
  kubectl -n eai exec deploy/notification-service -- python -m app.replay grid-alerts.DLT
  ```

  The command reads the dead-letter topic as its own consumer group, `notification-service-replay`, so a second run finds nothing new. A message that can never be read (not JSON) is reported as unreadable and passed over. It stays on the topic for its 14 days for a person to inspect.

**The broker restarted or was moved.** Strimzi recreates the pod with the same name and the same disk, so no event is lost. During the minute it takes:

- The consumers and Kafka Connect log `Connection refused` and `disconnected`, and reconnect by themselves.
- Kafka Connect's own health check fails, so the kubelet may restart it once.
- In Prometheus, the broker's target comes back under a new pod address, as a new series.
- The connector-status panel has a gap.

Wait for all of these before testing:

```powershell
kubectl -n eai wait kafka/eai kafkaconnect/eai-connect --for=condition=Ready --timeout=600s
kubectl -n eai wait kafkaconnector --all --for=condition=Ready --timeout=300s
powershell -ExecutionPolicy Bypass -File scripts\k8s-forward.ps1      # the laptop's forward followed the old pod
```

## 5. Useful Prometheus queries

kube-state-metrics publishes the pod states. Prometheus scrapes them every 30 seconds, so a new state appears in a query up to about a minute later.

| Question | Query |
|---|---|
| Pods that cannot be scheduled | `kube_pod_status_unschedulable{namespace="eai"} == 1` |
| Why containers are waiting | `kube_pod_container_status_waiting_reason{namespace="eai"}` |
| Why containers last ended (OOMKilled, Error) | `kube_pod_container_status_last_terminated_reason{namespace="eai"}` |
| Restarts | `kube_pod_container_status_restarts_total{namespace="eai"}` |
| Pods not Ready | `kube_pod_container_status_ready{namespace="eai"} == 0` |
| Dead letters so far | `sum by (topic) (kafka_topic_partition_current_offset{topic=~".*DLT"})` |
| Consumer lag | `sum by (consumergroup) (clamp_min(kafka_consumergroup_lag, 0))` |

## 6. Practising

`scripts/k8s-drill.ps1` breaks one thing on purpose (`-Break <name>`) and repairs it (`-Fix <name>`). `-Blind` breaks one thing at random without saying what. `-Reveal` shows what it broke, `-Fix blind` repairs it, and `-Check` reports whether everything in the namespace is healthy again. The list of drills is at the top of the script.

## 7. Alerts

Each alert in `deploy/helm/eai/templates/monitoring/rules.yaml` links here through its `runbook_url` annotation. This section gives the first steps for each one. Firing alerts show on Prometheus' **Alerts** page (`http://127.0.0.1:9090/alerts`, after `scripts\k8s-forward.ps1`). This cluster has no Alertmanager, so nothing is sent anywhere.

### ConsumerLagHigh

A consumer group (`usage-service` or `notification-service`) is more than 10 events behind for more than a minute.

1. Is the consumer running? `kubectl -n eai get pods -l app=<group>` and `kubectl -n eai get deployment <group>`. A Deployment at `0/0` means nobody reads. Scale it back to the chart's number (`scripts\k8s-drill.ps1 -Check` names that number).
2. If it runs, is it stuck or failing? Read its log: `kubectl -n eai logs deploy/<group> --tail=50`. Look for repeated errors on one partition and offset.
3. Watch whether the lag drains: `sum by (consumergroup) (clamp_min(kafka_consumergroup_lag, 0))` in Prometheus' Graph tab. A burst that drains within minutes needs no action.

### DeadLettersArrived

At least one event reached a dead-letter topic (`<topic>.DLT`) in the last 10 minutes. Every pod can be healthy, and lag stays at 0. The alert resolves by itself about ten minutes later; the message stays on the topic.

1. Read the newest dead letter and its headers: `powershell -ExecutionPolicy Bypass -File scripts\k8s-drill.ps1 -Fix poison` prints the last one on `grid-alerts.DLT`. For another topic, run the same console consumer with that topic's name.
2. The header `exception-message` says why. Then decide, as in section 4: discard it, or fix the cause and replay.
3. More than a few at once usually means a producer changed its event format. Check the producing service's last deploy (`helm -n eai history eai`).
