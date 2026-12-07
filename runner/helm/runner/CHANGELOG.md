# Changelog — matillion-runner chart

## Unreleased

### Upgrade notes

- **EKS: the AWS IAM trust policy no longer uses wildcards (DPC-59973).** The
  role created by `modules/aws/eks` previously trusted
  `system:serviceaccount:*:matillion-runner-sa` and
  `system:serviceaccount:*:*-script-runner-sa`, which matched any release name
  in any namespace. It now trusts exactly
  `system:serviceaccount:<namespace>:<service_account_name>` and
  `system:serviceaccount:<namespace>:<script_runner_service_account_name>`.
  The defaults are `matillion`, `matillion-runner-sa` and
  `matillion-runner-script-runner-sa`, which is what
  `helm install matillion-runner --namespace matillion` renders.
- If your release is not named `matillion-runner`, or is installed outside the
  `matillion` namespace, set the Terraform variables `namespace`,
  `service_account_name` and `script_runner_service_account_name` in
  `runner/aws/eks` to the names the chart renders, then run `terraform apply`.
  Until then the pods cannot assume the role and calls to AWS fail with
  `AccessDenied`. The role ARN does not change.
- This supersedes the 0.6.1 note "AWS is unchanged. Its IAM trust matches
  `*-script-runner-sa`".

### Added

- **`disableScriptExecution`** (default `false`). When true the runner container
  gets `SCRIPT_OOM_PROTECTION_ENABLED=false`,
  `MTLN_PYTHON_3_COMMAND=/python-script-disabled-on-this-runner` and
  `MTLN_BASH_COMMAND=/bash-script-disabled-on-this-runner`, so Python Script and
  Bash Script fail at Run. Script Pushdown is unaffected. Applies in
  `env.direct` mode too. The same switch is `disable_script_execution` in the
  ECS, Container Apps and `core/compute-*` Terraform modules.
- **`config.existingSecret`** (default empty) (DPC-64049). The name of a Secret
  you manage with the keys `OAUTH_CLIENT_ID` and `OAUTH_CLIENT_SECRET`. When set,
  the chart creates no `<fullname>-config` Secret, `config.oauthClientId` and
  `config.oauthClientSecret` are no longer required and are ignored, and the
  runner reads `OAUTH_CLIENT_ID` and `OAUTH_CLIENT_SECRET` from the named
  Secret by key (a missing key stops the container with an error naming it)
  and mounts it as its config volume. This keeps the credentials out of values
  files and the Helm release record, so they can come from Azure Key Vault
  through the Secrets Store CSI driver, or from the External Secrets Operator.
  The chart refuses an invalid Secret name, and its own `<fullname>-config`,
  which `helm upgrade` would delete. Unset, the rendered output is unchanged.
  The matching AKS Terraform input is `enable_key_vault_secrets_provider` in
  `runner/azure/aks` and `modules/azure/aks`, which turns on the CSI add-on
  with secret rotation.
- **`azure.servicePrincipal.existingSecret` and `aws.local.existingSecret`**
  (default empty). Each names a Secret created outside the chart, in the
  release namespace, for the Azure service principal (keys `client-id`,
  `client-secret`, `tenant-id`) or AWS static keys (keys `aws-region`,
  `aws-access-key-id`, `aws-secret-access-key`). When one is set the chart
  renders no `-azure-sp` or `-aws-local` Secret respectively, skips the
  `required` checks for the values it replaces, and points the Deployment (and
  the NOTES aws-local message) at the named Secret. Releases that do not set
  them render the same manifests as before. Setting one on an existing release
  makes Helm delete the chart-owned Secret on that upgrade, so the named Secret
  must not reuse the chart-owned name, and earlier release revisions keep the
  old values until they leave the revision history or the credentials are
  rotated. See "Using Secrets created outside the chart" in
  `runner/helm/README.md`.

### Fixed

- **GKE node identity: what it needs, and how to check it (DPC-63742).** The
  install notes, the values comments, the chart README and
  `checks/run-check.sh` said that with `gcp.nodeIdentity.enabled=true` the pod
  inherits the node pool's service account. On a node pool with Workload
  Identity on (`GKE_METADATA`), which includes every node pool `runner/gcp/gke`
  creates and every Autopilot cluster, the pod gets the cluster's Workload
  Identity pool identity, `<project>.svc.id.goog`, instead. By default that has
  no roles, so the runner connects but Secret Manager and Cloud Storage return
  403. They now say node identity needs a node pool with Workload Identity off
  (`GCE_METADATA`), the `cloud-platform` scope, and the runner's roles on the
  node pool's service account, listed in `runner/gcp/gke/README.md`, "Node
  identity requirements". The node identity notes also print a Secret Manager
  check that shows only the HTTP status, and the in-pod check
  (`checks/run-check.sh`) now fails, instead of passing, when the pod's identity
  is `<project>.svc.id.goog`. No values or rendered resources change.
- GKE Workload Identity verification in NOTES and `runner/gcp/gke/README.md`
  now checks the HTTP status of the metadata server's `/token` endpoint (expect
  200) instead of `/email`, which returns the annotated account even without the
  `roles/iam.workloadIdentityUser` binding (DPC-63744). The in-pod check
  (`checks/pre-deployment-check.sh`) reports PASS or FAIL on GCP, and
  `checks/run-check.sh` warns when a GCP runner's ServiceAccount has no
  Workload Identity annotation.
- The in-pod check (`checks/pre-deployment-check.sh`) now exchanges the
  projected token on AWS (STS `AssumeRoleWithWebIdentity`) and Azure (Microsoft
  Entra client assertion) instead of passing when the token file exists
  (DPC-64198). It fails with the subject the IAM trust policy or federated
  credential must match (`system:serviceaccount:<namespace>:<serviceaccount>`)
  when the exchange is refused, and warns when STS or Entra is unreachable.
- "Rollback" in `runner/helm/README.md` ran `helm rollback matillion-runner 1`,
  which cannot undo a runner update while the image tag is `current` (every
  revision renders the same image) and omitted the namespace (DPC-64256). It now
  pins the previous version with `--set applicationImageTag=<previous version>`
  and says how to remove the pin. The upgrade example set `image.tag`, which the
  chart does not read; it now uses `applicationImageTag`. `helm status` gains
  `--namespace matillion`. The section now also says how to find the previous
  version after an unplanned update (anonymous tag listing for each registry,
  and the `stable` track), and how a pin is lost (`-f` without
  `--reuse-values`, or `helm rollback` to a pre-pin revision). The EKS and GKE
  READMEs' update steps now use `applicationImageTag`, and the EKS
  `kubectl rollout undo` steps are replaced with a pointer to the Helm README's
  Rollback.

## 0.9.0

Sizing and scaling guidance for the shared script runner (DPC-55688), and a
multi-replica default.

### Changed

- **`scriptRunner.replicas` defaults to 2** (was 1). A release with the script
  runner enabled and no explicit `replicas` gets a second pod on upgrade, so
  Script Pushdown keeps running through a rolling update or a pod failure.
  **That second pod costs a full extra pod of the script runner's size**: at
  the default `small`, 1 vCPU and 4 GiB more in requests, billed continuously on
  EKS Fargate. On a tight node pool it can also trigger a node scale-up or sit
  Pending; GKE's node pool here grows by at most two nodes. Set
  `scriptRunner.replicas: 1` to keep the old footprint. Ignored while
  `scriptRunner.hpa` is on.
- `scriptRunner.replicas` is now rendered as given. Previously `| default 1`
  turned an explicit `0` into 1; `0` now scales the script runner to zero.

### Added

- Script runner pods prefer distinct nodes (`topologySpreadConstraints` on
  `kubernetes.io/hostname`, `ScheduleAnyway`), so the two default replicas
  don't share a node when they don't have to. Zone spread is added when
  `topologySpread.enabled` is set, as for the runner.
- A script runner PodDisruptionBudget (`maxUnavailable` from
  `podDisruptionBudget`) when `podDisruptionBudget.enabled` is set. Like the
  runner's, rendering fails if the script runner's replica floor is below 2.

- "Sizing the script runner" in `runner/helm/README.md`: what a session costs
  (measured per interpreter and driver set), sessions per pod and a starting
  `targetSessionsPerPod` per size, replica and `maxReplicas` formulas, fixed
  replicas versus the HPA, and the grace period. Per-cloud notes in the EKS,
  AKS and GKE READMEs.

## 0.8.0

Autoscaling and graceful scale-in for the shared script runner (DPC-55687).
Pairs with prometheus chart 0.5.0 and a maia-script-runner image that serves
the session metric (DPC-55686). The agent HPA is unchanged.

### Added

- `scriptRunner.metrics.{enabled,port}` (default on, `9100`): a `metrics`
  container port, `prometheus.io/*` pod annotations, `RUNNER_METRICS_ENABLED` /
  `RUNNER_METRICS_PORT` passed to the image, and a NetworkPolicy ingress rule
  on that port only, from the `networkPolicy.prometheusNamespace` namespace
  (matched by `name` or `kubernetes.io/metadata.name`) or a Prometheus pod in
  the release's own namespace. Rendering fails on a port the image refuses
  (below 1024, above 65535, or 2222).
- `scriptRunner.hpa` (default off): an HPA on the script runner Deployment,
  scaling on `script_runner_active_sessions` per pod. `targetSessionsPerPod`
  has no default, is required when enabled and must be above 0; rendering
  fails if the metric is turned off. While on, the Deployment leaves `replicas`
  to the HPA, so turning it on for an existing release resets to one replica
  for that upgrade (see the README for avoiding the dip).
- `scriptRunner.terminationGracePeriodSeconds` (default `600`, was the
  Kubernetes default of 30): the image now drains in-flight sessions on SIGTERM,
  and this is the deadline it drains against.

- A TCP readiness probe on the script runner's ssh port, so pods the HPA adds
  aren't sent connections before sshd is listening.

### Changed

- The script runner's liveness probe passes while the image is draining
  (`/run/sshd/draining`) and is otherwise the same TCP connect to 2222. The
  plain `tcpSocket` check failed once the draining image closed its listener,
  and the kubelet killed the container, and the scripts it was waiting for,
  about 90s into the drain.

- Rendered script runner Deployments gain the metrics port, annotations, env
  vars and the 600s grace period. Against an image without the exporter the
  port is opened and nothing listens; against an image that doesn't drain, a
  pod still exits as soon as sshd does, so the longer grace period costs
  nothing.

### Fixed

- `runner/azure/README.md` documented the runner's metrics on port 8000 at
  `/metrics`; the chart serves them on 8080 at `/actuator/prometheus`.

## 0.7.0

Queue adapter on AWS (DPC-57541). The `queueAdapter` block previously deployed
only the Azure adapter, so an EKS customer had no in-chart way to trigger
pipelines from SQS.

### Added

- `queueAdapter.aws.*`. With `cloudProvider: aws` and `queueAdapter.enabled`,
  the chart deploys the `maia-queue-adapter-eks` image as an SQS consumer, with
  its own IRSA role (`queueAdapter.aws.roleArn`) rather than the runner's.
  - `mode: deployment` (default): a persistent poller, which keeps the OAuth
    token and project-mapping cache warm between messages. `autoscale: true`
    adds a KEDA `ScaledObject` on queue depth.
  - `mode: scaledJob`: a KEDA `ScaledJob` that drains the queue and exits, as
    the Azure path does.
  - KEDA reads queue depth by assuming the adapter's role
    (`TriggerAuthentication` `identityOwner: workload`), so no access keys are
    stored.
- `test-values-queue-adapter-aws.yaml`, scanned by Checkov in CI alongside the
  Azure render.

### Changed

- The Azure `ScaledJob` no longer renders when `cloudProvider` is `aws`. Azure
  output is otherwise unchanged.
- Image references follow the renamed artifacts: `maia-queue-adapter` (Azure
  and Lambda) and `maia-queue-adapter-eks` (EKS). The Lambda image variable
  descriptions now say the URI must be a private ECR repository in the
  function's region.

## 0.6.1

Azure and GCP runners now start under any Helm release name (DPC-58375).

### Fixed

- `values-azure.yaml` and `values-gcp.yaml` set `serviceAccount.name: ""`,
  which overrode the chart's `matillion-runner-sa` default with a name derived
  from the release. The Terraform in this repo creates its workload-identity
  trust for the fixed names `matillion-runner-sa` and
  `matillion-runner-script-runner-sa`. So the two only matched when the release
  was called `matillion-runner`; under any other name the runner couldn't obtain
  cloud credentials. On AKS the postStart `az login --identity` then failed, and
  kubelet restarted the pod indefinitely. The only visible error was a
  misleading `IllegalStateException: Shutdown in progress` from the JVM. Both
  overlays now leave the runner name to the chart default and pin the
  script-runner name.

### Upgrade notes

- No change for releases named `matillion-runner`: they already rendered these
  exact names.
- Installs that worked around this by changing the Terraform
  `runner_service_account_name` / `script_runner_service_account_name` (Azure)
  or `k8s_service_account_name` / `script_runner_k8s_service_account_name`
  (GCP) to match a release-derived name must now also set
  `serviceAccount.name` / `scriptRunner.serviceAccount.name` to that same name.
  Otherwise the service account is renamed on upgrade and the trust stops
  matching.
- AWS is unchanged. Its IAM trust matches `*-script-runner-sa`, and
  `values-aws.yaml` never overrode the runner name.

## 0.6.0

Exposes the runner's OpenTelemetry metrics endpoint alongside the deprecated
Micrometer one (DPC-58190). Runner images from cloud-agent-service DPC-55707
onwards serve the OpenTelemetry Java agent's Prometheus exporter on
`:9464/metrics`, with `matillion_agent_*` names and JVM and process metrics. The
Micrometer `:8080/actuator/prometheus` endpoint (`app_*`) stays as a stopgap
until product sets a cutover date, so both are supported until then.

Defaults leave every existing consumer on the legacy endpoint. The annotations
still advertise `/actuator/prometheus`, and the HPA still scales on `app_*`. The
only rendered differences are a second container port and a second port in the
Prometheus ingress rule.

### Added

- `metrics.legacy.{enabled,port,path}` and `metrics.otel.{enabled,port,path}`:
  whether the chart exposes each endpoint to Prometheus (container port and
  NetworkPolicy ingress). `metrics.otel.port` is also passed to the runner as
  `OTEL_EXPORTER_PROMETHEUS_PORT`, so the exporter can't bind a different port
  from the one the chart opens.
- `metrics.annotationTarget` (`legacy` | `otel`): which endpoint the
  `prometheus.io/*` pod annotations advertise. Annotations can describe only
  one endpoint, so an annotation-driven scraper sees only the target. Scraping
  both needs an explicit job for the other, which the prometheus chart (0.4.0)
  provides.
- `hpa.metricSource` (`legacy` | `otel`): which metrics the HPA scales on.
  `otel` reads `matillion_agent_task_running` / `matillion_agent_request_active`,
  which the prometheus chart's adapter serves from 0.4.0. Both sources count the
  same in-flight work, so `hpa.metrics.target` needs no change when switching.

### Changed

- The Prometheus NetworkPolicy ingress rule now lists one port per exposed
  endpoint. With neither exposed, the rule is dropped rather than rendered with
  no ports, because an empty port list admits every port.

### Upgrade notes

- Contradictory settings fail the render instead of producing a runner whose
  HPA silently sits at `minReplicas`: `hpa.metricSource` or
  `metrics.annotationTarget` naming a disabled endpoint, or an unknown value
  for either.
- `metrics.otel.enabled=false` withdraws the chart's exposure of the endpoint.
  It does not stop the runner serving it inside the pod; that is controlled by
  the image.
- An image older than DPC-55707 has nothing listening on 9464. That's harmless
  while `hpa.metricSource=legacy`: the second scrape target reports down and
  nothing reads it. Don't switch `hpa.metricSource` to `otel` until the image
  serves the endpoint.

## 0.5.0

Non-IRSA AWS credential sources, caller-supplied library volumes, and an
explicit AWS region (DPC-54796, DPC-55696).

The chart previously offered exactly two ways to get AWS credentials to the
pods: the IRSA annotation, or long-lived access keys via `aws.local.enabled`.
Clusters whose platform layer assigns AWS permissions per node rather than per
service account — DuploCloud, and hand-rolled clusters predating IRSA — had
neither. Static keys are a worse posture than the node instance profile such a
cluster already has, so the only available workaround was the wrong one.

### Added

- `serviceAccount.credentialSource` — `irsa`, `node` or `static`. `node` writes
  no `eks.amazonaws.com/role-arn` annotation, so the AWS SDK falls through its
  provider chain to IMDS and picks up the EC2 node instance profile.
- `serviceAccount.create` and `scriptRunner.serviceAccount.create` — set false to
  bind the pods to a service account managed outside this release, rather than
  having the chart own it.
- `extraVolumes`, `extraVolumeMounts` and `initContainers` on both the agent and
  the script runner. Empty by default, so nothing renders for existing releases.
  These make it possible to supply Python libraries from an image the customer
  builds, as an alternative to staging them in object storage and pointing
  `EXTENSION_LIBRARY_LOCATION` at the prefix — an interpreter-loaded code path
  that some security reviews will not accept at rest in a bucket.
- `aws.region` — sets `AWS_REGION` and `AWS_DEFAULT_REGION` on both containers,
  on every credential source. Nothing in the cluster supplies one: IRSA and the
  node profile deliver credentials but not a region, so a pod can hold valid
  credentials and still fail at client construction with `NoRegionError`. Falls
  back to `aws.local.region` where that is already set. Left empty, no region
  variables render at all, which is the previous behaviour.
- Post-install NOTES per credential source: what the node profile needs to be
  granted, that static keys have a better alternative where the nodes carry an
  instance profile, and a warning when `roleArn` is set but ignored because
  `credentialSource` is not `irsa`. A `serviceAccount.create: false` release is
  told that its identity is managed outside the release and that `helm upgrade`
  cannot fix a wrong one.

### Upgrade notes

**No breaking change.** Every new value defaults to the previous behaviour:
`credentialSource` empty resolves to `irsa`, or to `static` when
`aws.local.enabled` is true, so a release that has never heard of this key
renders as it did on 0.4.0. The volume and region values are empty by default.

`credentialSource: node` has to be selected explicitly — blanking `roleArn` does
not get you there, and never did. While the annotation is present the EKS pod
identity webhook injects `AWS_ROLE_ARN` and `AWS_WEB_IDENTITY_TOKEN_FILE`, and
the web-identity provider sits *ahead* of IMDS in the credential chain. An
annotation naming a role the pod cannot assume therefore fails outright rather
than degrading to the node profile. That is the whole reason this is an opt-in
value rather than something inferred from an empty `roleArn`.

## 0.4.0

Close the bypassed-workload-identity hole on GCP and Azure (DPC-55764).

A GCP deployment could be installed with no cloud identity at all, silently.
`gcp.workloadIdentity.serviceAccountEmail` was only `required` *inside* the
`gcp.workloadIdentity.enabled` branch, so setting `enabled: false` skipped the
check and rendered a ServiceAccount with no annotation. The install succeeded
and the runner came up unable to reach Secret Manager or GCS. Azure had the
identical shape. AWS never did: `serviceAccount.roleArn` is `required` unless
`aws.local.enabled` names an alternative credential source.

That is not a hypothetical: a GKE customer deployed by hand rather than through
the terraform on 2026-08-28, had no `runner_workload_sa_email` output to supply,
and `enabled: false` was the obvious way past the error. The runner had no
access to the service account or the project, and nothing in the install said so.

### Added

- `gcp.nodeIdentity.enabled` and `azure.nodeIdentity.enabled` — the one
  sanctioned way to install without per-workload identity on each cloud: the pod
  inherits the node pool's service account (GKE) or kubelet managed identity
  (AKS) from the instance metadata service. Named rather than implied, so
  `helm get values` always says which identity the pod is using.
- **Rendering fails** when a GCP or Azure deployment names no identity at all,
  with a message stating the runtime consequence and both ways out. This matches
  the AWS behaviour, which has never been sidesteppable.
- Post-install NOTES now print the commands to verify the binding actually took
  effect, per cloud — the annotation alone proves nothing, because the other half
  of the binding (IAM policy binding, federated credential, role trust policy)
  lives outside the release. On the `nodeIdentity` paths the NOTES say loudly
  that the runner has no workload identity and what that costs.
- `runner/gcp/gke/README.md` gains "Identity is not optional" — the rule that a
  GKE runner deployed outside the terraform has no identity by default — and
  "Binding an identity to a runner already installed", a runbook for fixing one
  in place without reinstalling.

### Fixed

- `values.yaml` pointed at a non-existent terraform output
  (`agent_workload_sa_email`). The real one is `runner_workload_sa_email`. An
  operator following that comment found nothing, which is the first step on the
  path to `enabled: false`.

### Upgrade notes

**Breaking for one configuration**, deliberately. A release currently running
with `gcp.workloadIdentity.enabled: false`, or with Azure workload identity and
service principal both off, will fail to render on upgrade. That release has no
cloud identity today — the failure is surfacing an existing fault, not creating
one. Either supply the identity, or add `nodeIdentity.enabled: true` to state
that inheriting the node's identity is intended.

Every other configuration renders byte-identically to 0.3.0 apart from the
`helm.sh/chart` version label and the added NOTES output.

## 0.3.0

Multi-tenant chart parameterisation (DPC-53846 item 4). Onboarding a business
unit is now a values file rather than a chart change.

Off by default: with `commonLabels` and `podAnnotations` unset the rendered
manifest is unchanged from 0.2.0 apart from the `helm.sh/chart` version label.

### Added

- `commonLabels` — labels applied to every resource the chart creates and to the
  runner pods, for tenant attribution (business unit, cost centre, owning team).
- `podAnnotations` — merged with the existing `prometheus.io/*` scrape
  annotations rather than replacing them.
- `values-tenant-example.yaml` — worked example of onboarding a business unit,
  documenting what must be unique per tenant and what must never change.

### Upgrade notes

`commonLabels` rejects `app`, `app.kubernetes.io/name` and
`app.kubernetes.io/instance` at template time. This is deliberate: those three
form the Deployment's `spec.selector`, which Kubernetes treats as immutable, so
a label reaching it would make `helm upgrade` of an existing release fail
outright rather than roll. Use your own prefix for attribution.

## 0.2.0

Shared multi-tenant runner platform (DPC-53846).

Every addition here is values-gated and **off by default**. Upgrading without
changing any values produces a rendered manifest identical to 0.1.0 apart from
the `helm.sh/chart` version label, so nothing changes for existing consumers
until they opt in.

### Added

- `topologySpread` — spread replicas across availability zones. Defaults to
  `ScheduleAnyway`; `DoNotSchedule` would leave pods Pending on a single-zone
  cluster. Only useful if the nodes span zones (on AKS that needs
  `node_pool_zones` — see `modules/azure/aks/readme.md`).
- `affinity` — pod affinity/anti-affinity, passed through verbatim.
- `podDisruptionBudget` — voluntary-disruption budget, expressed as
  `maxUnavailable`. **Rendering fails** if enabled when the workload's replica
  floor is below 2: such a budget permits zero evictions and hangs node drains
  indefinitely, so it is rejected rather than silently skipped.
- `readinessProbe` / `livenessProbe`. The default liveness failure window
  (`periodSeconds x failureThreshold`) deliberately outlasts the 43200s
  termination grace period, so a pod draining in-flight tasks is never killed
  early. NOTES warns if that relationship is broken.

### Changed

- NOTES now warns when `gracePeriodSeconds` is lowered below the runner's own
  43200s shutdown timeout (which turns a lossless planned failover into a lossy
  one), when a liveness probe would undercut the grace period, and when
  `topologySpread` is enabled without a PodDisruptionBudget.

### Upgrade notes

Enabling `podDisruptionBudget` on a workload whose replica floor is below 2 is
rejected at template time rather than silently skipped. Raise `hpa.minReplicas`
(or `dpcAgent.replicas` when the HPA is disabled) to at least 2, or leave the
budget off.
