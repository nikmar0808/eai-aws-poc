# ADR-019: The backend is deployed to Kubernetes as one Helm chart, with one values file per cluster, and proved on kind locally and in CI

- Status: Accepted
- Date: 7 December 2026

## Context

The backend runs on one machine with Docker Compose: three Compose files, twenty services, nine of them one-shot jobs.
Compose is the quick way to run it while writing code, but it does not describe a deployment: it does not spread
containers over machines, replace what dies elsewhere, roll out a new version a few copies at a time, or keep
configuration and passwords apart from the images in a way a cloud platform can supply.

The same backend must later run on a cloud cluster on AWS's Free plan (k3s on one machine, or Amazon EKS), whose
machines have at most 2 vCPUs and 8 GiB. The description written now should move there with a different settings file,
not a rewrite. It must also run on a laptop with 16 GB of memory, and in CI on a free runner.

## Decision

1. **Compose stays; Kubernetes is how the backend is deployed.** Both are kept working. Nothing in the services' code
   depends on which one runs them: the Kubernetes Services carry the Compose service names, so every connection
   setting keeps its value.
2. **One Helm chart**, `deploy/helm/eai`, installed as the release `eai` in the namespace `eai`. `values.yaml` holds
   the defaults. One small file per cluster holds only what differs: `values-kind.yaml` names the registry, the
   StorageClass and whether the monitoring stack is present. The image tag is given at every deploy.
3. **Nothing in the chart is particular to kind.** Images are always pulled from a registry. Every build has its own
   tag, the commit's short SHA (`-dirty-<time>` for a build with uncommitted changes), so `IfNotPresent` is correct
   and a rollback finds its images. The StorageClass is one value. Requests and limits fit nodes of 2 vCPUs and
   8 GiB. Passwords are created outside the chart ([ADR-021](ADR-021-configuration-secrets-and-entry.md)).
4. **Order without `depends_on`.** The one-off work (creating databases and users, migrations, the connectors'
   database rights, schema registration) runs as Helm hook Jobs, after installing and before upgrading, in a set
   order. Services that need something first wait for it in an init container. A first install runs without
   `--wait`, because the services wait for what the hooks create; an upgrade runs with `--wait`, so a revision is
   recorded as deployed only when it is ready.
5. **A pod is replaced only when what it reads changed.** Each pod template carries checksums of the configuration,
   the Secret and, for Keycloak, the realm file. An upgrade with nothing changed replaces no service pod, and CI
   checks exactly that.
6. **Cluster-wide software is installed separately.** The Strimzi operator and the monitoring stack
   (kube-prometheus-stack) are their own Helm releases, pinned to a version and installed once per cluster by
   their own scripts. The chart only uses their resource kinds; its monitoring templates are written only when the
   cluster has those kinds.
7. **Files the chart needs are copies, checked for drift.** Helm reads only files inside the chart folder, so the
   chart holds copies of ten repository files (SQL, the realm, the event schemas and the script that registers them).
   `scripts/k8s-helm.ps1` and CI's `chart-check` fail when a copy differs from its original.
8. **The local cluster is standalone kind**, defined in `deploy/kind/kind-config.yaml`: one control plane, two
   workers, Kubernetes 1.36.4 by a pinned node image, and a registry container linked to it (`localhost:5001`).
9. **CI proves the chart twice on every pull request**, and both checks are required on `develop` and `main`:
   - `chart-check`, without a cluster: `helm lint`, `helm template` with the monitoring kinds, `promtool check rules`
     and `promtool test rules` on the alert rules, and the drift check of decision 7;
   - `k8s-kind`: the same kind configuration on GitHub's standard runner, the five images built and pushed to a
     registry on the runner, the chart installed into the empty cluster with `values-kind.yaml` unchanged, the health
     check `scripts/k8s-drill.ps1 -Check` (the laptop's own script, under PowerShell 7), the end-to-end suite except
     its Compose-only resilience tests, the event pipeline drained to lag 0, and an upgrade with nothing changed that
     must replace no service pod.

## Alternatives considered

- **Plain manifests applied in order by a script.** Simple to read, but there is no versioned release, no history,
  no rollback in one step, and every per-cluster difference is an edit in several files.
- **Kustomize** (plain YAML plus patches per cluster, built into kubectl). A good fit for small differences; Helm is
  more common for packaging an application and is how the operators here are installed anyway.
- **Docker Desktop's built-in Kubernetes, minikube or k3d.** Each works. kind was chosen because the cluster is a file
  in the repository, scratch clusters can be made by name, and the same tool runs in CI.
- **The operators as dependencies of the chart.** They are cluster-wide and usually owned by a platform team; a
  dependency would install or upgrade them with every application deploy.
- **A reused tag (`dev`) pulled every time.** Nobody can tell which build runs, and a rollback cannot bring back an
  overwritten tag. Strimzi starts Kafka Connect with `IfNotPresent`, so a reused tag also left a stale image running.
- **Publishing the images to a registry from every pull request, or larger runners for CI.** Publishing needs
  credentials and leaves images behind for unmerged work; larger runners are charged even on public repositories,
  and the standard runner (4 vCPUs, 16 GB) holds the whole stack at about 5 GB.

## Consequences

- A deploy is one command with a numbered revision; `helm history` and `helm rollback` cover the release.
- The empty-cluster install is proved by CI on every pull request. The laptop's release was taken over from objects
  first applied with kubectl, which a first install never exercises; CI is what proves the path a new cluster takes.
- kind proves the chart, the images and the services. It does not prove the parts a cloud adds: storage drivers,
  load balancers, access roles and node sizes. The first cloud deploy proves those, with its own values file.
- Two ways to run the stack means two places for its settings: the Compose files and the chart. The drift check
  covers the copied files, not environment variable names.
- On the 16 GB laptop the cluster needs 5.1 to 5.7 GiB on top of about 5.7 GB for Windows, so it is started only for
  the work that needs it and stopped afterwards (the README says how).
- Kafka, its node pool and its topics carry `helm.sh/resource-policy: keep`, so `helm uninstall` never deletes the
  events; removing Kafka is a deliberate act.
- Production alternatives: the same chart from an OCI chart registry, applied by a GitOps controller (Argo CD,
  Flux) instead of `helm upgrade` from a laptop; a managed cluster (Amazon EKS, Azure AKS, Google GKE) across
  several machines and zones; images built once, scanned, signed and promoted unchanged between environments.
