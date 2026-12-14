# Deployment

This document describes the deployment process for `YACE` (Yet Another CloudWatch Exporter).

## Overview

[`YACE`](https://github.com/prometheus-community/yet-another-cloudwatch-exporter) is a Prometheus exporter for AWS CloudWatch. AWS publishes performance numbers for its services (CPU of an EC2 instance, free storage of an RDS database, request counts of a load balancer) in CloudWatch. YACE reads those numbers and republishes them on a `/metrics` web page, which our VictoriaMetrics stack collects and Grafana draws.

How it works:

1. YACE finds the AWS resources it should watch ("auto-discovery") through the AWS Resource Groups Tagging API. A job can optionally narrow this to resources with a given tag, for example `Platform=DSOP`.
2. For each discovered resource it asks CloudWatch for the metrics listed in the config file.
3. It serves the results on port `5000` at `/metrics`. Selected AWS tags (`Name`, `Application`, `System`, `Environment`) are added to each metric as labels, so dashboards can group by them.

YACE only reads from AWS. It does not change anything in AWS or in the cluster. It is a single small `Deployment` (one pod, no persistent storage) with one container.

```mermaid
flowchart LR
    subgraph aws["AWS account (us-gov-west-1)"]
        cw["CloudWatch"]
        tag["Resource Groups<br/>Tagging API"]
        sts["STS"]
        res["EC2 / EBS / RDS / ElastiCache<br/>ALB / NLB / S3 / WAFv2"]
        res -. publish metrics .-> cw
    end
    subgraph cluster["Each enrolled cluster, namespace monitoring"]
        yace["YACE pod<br/>:5000 /metrics"]
        vms["VMServiceScrape<br/>(yace)"]
        vma["vmagent"]
    end
    yace -- "IAM role via EKS Pod Identity" --> sts
    yace --> tag
    yace --> cw
    vms -. tells .-> vma
    vma -- "scrape every 60s" --> yace
    vma --> vm["VictoriaMetrics"]
    vm --> graf["Grafana dashboards<br/>(core cluster)"]
```

- [YACE source code](https://github.com/prometheus-community/yet-another-cloudwatch-exporter)
- [YACE installation guide](https://github.com/prometheus-community/yet-another-cloudwatch-exporter/blob/master/docs/installation.md)
- [YACE configuration reference](https://github.com/prometheus-community/yet-another-cloudwatch-exporter/blob/master/docs/configuration.md)
- [Helm chart `prometheus-yet-another-cloudwatch-exporter`](https://github.com/prometheus-community/helm-charts/tree/main/charts/prometheus-yet-another-cloudwatch-exporter)

## How we deploy it to DSOP

Deployment has two parts: getting the chart and image into our registry, and getting them onto the clusters.

### 1. Mirror the chart and image to ECR (`dsop/pipelines`)

[.gitlab-ci.yml](../.gitlab-ci.yml) includes the `dsop/pipelines` `external-application.yaml` pipeline and sets:

- `APP: prometheus-yet-another-cloudwatch-exporter`
- `OCI_CHART_URL: oci://ghcr.io/prometheus-community/charts/prometheus-yet-another-cloudwatch-exporter` (the chart is published as an OCI artifact, not from a classic Helm repo)
- `HELM_VALUES_FILE: pipeline-values.yaml`, which only sets `testConnection: false`. The pipeline uses this file to render the chart and find the images it uses. With the default (`true`) the chart would also include a test-connection image that we do not want to migrate.

The pipeline runs only on a schedule or a manual run from the GitLab web console. It starts with an environment-check job that stops the pipeline early unless `APP`, `ECR_REGISTRY` and `TINY_DANCER_TAG` (the runner tag, `dsop-artifacts` by default) are set, exactly one of `OCI_CHART_URL` or `SOURCE_HELM_REPO` is set, and a `cdso_config.yml` exists. After that it:

- Checks upstream for a newer chart version and finds every container image the chart uses.
- Opens an "upgrade available" GitLab issue assigned to the [CODEOWNERS](../CODEOWNERS) when a newer chart exists (the pipeline default `CREATE_UPDATE_ISSUE: true`; it needs the `ISSUE_API_TOKEN` access token to be available to this project).
- Runs the cDSO prebuilt-container pipeline for each image, using [cdso_config.yml](../cdso_config.yml) (container `yet-another-cloudwatch-exporter`). Results are in [CDSO_STATUS.md](./CDSO_STATUS.md).
- Copies the chart to `charts/prometheus-yet-another-cloudwatch-exporter` and the image to `containers/prometheus-yet-another-cloudwatch-exporter/yet-another-cloudwatch-exporter` in the core-test ECR (`186542266927.dkr.ecr.us-gov-west-1.amazonaws.com`). That one registry serves every environment.
- Tags this repo with the migrated chart version.

### 2. Deploy to clusters (`Shared ApplicationSets`)

YACE is not deployed from an app-specific gitops repo. It is deployed by the `yace` ApplicationSet in the `DSOP/Deployment/Gitops/Shared ApplicationSets` project ([templates/appset-yace.yaml](https://code.cdso.army.mil/dsop/deploy/gitops/shared)). For each system listed under `yace.systems` in the shared `values-<env>.yaml`, Argo CD finds the cluster registered with the matching `system` label and creates one Application there:

| Setting | Value |
| :-- | :-- |
| Application name | `<system>-yace` (for example `core-yace`) |
| Argo CD project | `<system>` |
| Destination namespace | `monitoring` (created automatically) |
| Labels / sync wave | `component: monitoring`, sync wave `2` |
| Sync policy | automated, with prune and self-heal. Options: `CreateNamespace`, `ServerSideApply`, `SkipDryRunOnMissingResource` |

`SkipDryRunOnMissingResource` matters here: the `VMServiceScrape` below is a VictoriaMetrics custom resource. On a brand-new cluster the Application can still sync before the VictoriaMetrics operator has installed that CRD.

Each Application has three sources:

1. **The chart** `charts/prometheus-yet-another-cloudwatch-exporter` from ECR, at the version in `yace.targetRevision` in the shared `values-<env>.yaml`. The chart version is **not** set in this repo or in the template.
2. **Helm values from this repo's `main` branch.** Three files are layered in this order, and later files override earlier ones:
   - [helm-values/values.yaml](../helm-values/values.yaml): the common values (image registry, repository and tag, `fullnameOverride: yace`).
   - `helm-values/configs/<system>.yaml`: the YACE config file for that system (what to scrape). See [Configuration](#configuration).
   - `helm-values/values-<env>.yaml`: per-environment overrides. These files currently only contain a commented-out placeholder, so they change nothing today.
3. **[support-manifests/](../support-manifests/)** from this repo's `main` branch: the VictoriaMetrics scrape configuration ([VMServiceScrape.yaml](../support-manifests/VMServiceScrape.yaml)).

Because the ApplicationSet reads `main` with auto-sync, **a merge to `main` here is applied to every enrolled cluster in dev and test at the same time**.

### What gets created in each cluster

These come from the chart's defaults, plus the values in this repo:

- A `Deployment` named `yace`, with one replica.
- A `ServiceAccount`. The chart names it after the full name, so it is `yace`. That is also the name the Terraform module's Pod Identity association expects (see [Terraform](#terraform)), and AWS access is attached to this service account.
- A `Service` of type `ClusterIP` on port `80` named `http`, forwarding to container port `5000`.
- A `ConfigMap` with the YACE config file (`configMap.enabled: true`), mounted into the pod.
- The `VMServiceScrape` named `yace` in `monitoring` (from `support-manifests/`).

The chart's `ingress`, `serviceMonitor`, `prometheusRule` and `podDisruptionBudget` options are all off. Nothing exposes YACE outside the cluster.

## Environments

| Environment | Systems | Chart version | Notes |
| :-- | :-- | :-- | :-- |
| **dev** | `core`, `enterprise`, `runners` | `0.47.0` | No commercial cluster in dev |
| **test** | `core`, `enterprise`, `runners` | `0.47.0` | `commercial` is **not** enrolled |
| **prod** | none | n/a | There is no `yace` block in the shared `values-prod.yaml`, so no Applications are created |

- The versions above are as of this writing. The shared `values-<env>.yaml` files are the source of truth.
- The container image tag is `v0.67.0` ([helm-values/values.yaml](../helm-values/values.yaml)). It is set in this repo and is separate from the chart version, so the two do not move together.
- `helm-values/configs/commercial.yaml` exists, but commercial is not enrolled in dev or test, so it is not used by anything today.
- To enroll a system or an environment, add it to `yace.systems` in the shared `values-<env>.yaml`. For a system that has no `configs/<system>.yaml` yet, add one first, because the Application's value file path would otherwise not resolve.
- Each enrolled cluster runs its own YACE and reads the AWS account that cluster runs in.

## Prerequisites

Before a new cluster can run YACE, these must already exist:

| Prerequisite | What and why | Where it is managed |
| :-- | :-- | :-- |
| Cluster registered in Argo CD with the label `system=<system>` | The ApplicationSet finds clusters by this label | Shared ApplicationSets README (the label prerequisite) |
| VictoriaMetrics operator in the `monitoring` namespace | It provides the `VMServiceScrape` CRD and the `vmagent` that does the scraping | Each system's gitops repo (`app-victoria-metrics-operator.yaml`, `app-victoria-operator-manifests.yaml`) |
| IAM role `tenant_YACE` plus **EKS Pod Identity** association for namespace `monitoring`, service account `yace` | Gives the pod read access to AWS. See [Authentication](#authentication) | Terraform: the `monitoring` module, called from each system's infra project (see [Terraform](#terraform)) |
| EKS Pod Identity Agent add-on on the cluster | Required for Pod Identity to hand credentials to pods | EKS add-ons (infra project) |
| VPC endpoint `com.amazonaws.us-gov-west-1.tagging` | The pod cannot discover resources without it. See [Networking requirements](#networking-requirements) | Terraform: the same `monitoring` module |
| Core-test ECR with the migrated chart and image | The cluster pulls both from there | `dsop/pipelines` |
| Grafana operator, instance and `grafana-dashboards` (core cluster) | Only to **view** the metrics, not to run YACE | Core gitops repo |

## Configuration

YACE has two kinds of settings: a YAML **config file** (what to scrape) and **command-line flags** (how it runs). See [CONFIGURATION.md](./CONFIGURATION.md) for the flags and the list of supported AWS services.

### The config file

The config file is set through the chart's `config:` value. Each system has its own file in [helm-values/configs/](../helm-values/configs/):

| System | Jobs (AWS services scraped) |
| :-- | :-- |
| `core` | EC2, EBS, RDS, ElastiCache, ApplicationELB, NetworkELB, S3, WAFV2 |
| `enterprise` | EC2, EBS, RDS, ApplicationELB, S3 |
| `runners` | EC2, EBS |
| `commercial` (not enrolled) | EC2, EBS, RDS, ElastiCache, ApplicationELB, NetworkELB, S3 |

How the file is built:

- `sts-region: us-gov-west-1`, and every job uses `regions: [us-gov-west-1]`.
- Each job lists the CloudWatch metrics and statistics to collect, the `period`, `length` and `delay`. The comments in each file explain the choices: for example, EC2 basic monitoring only publishes every 5 minutes, so those jobs use a 300 second period and delay. S3 storage metrics are daily, so that job uses a 24 hour period and a 48 hour length.
- `nilToZero: true` is set on sparse counters (HTTP error codes, rejected connections, WAF blocks). CloudWatch publishes nothing when the count is zero, and without this setting "no errors" and "no data" would look the same in Grafana.
- `exportedTagsOnMetrics` lists the AWS tags (`Name`, `Application`, `System`, `Environment`) that are copied onto the metrics as labels.
- **Tag filter:** some jobs use `searchTags` to only discover resources tagged `Platform=DSOP`. In `core` this applies to RDS, ElastiCache and S3. In `enterprise` it applies to RDS and ApplicationELB. A resource without the tag is silently not scraped, so tag new resources when they should show up in the dashboards.
- Some jobs also set `enhancedMetrics` (RDS `AllocatedStorage`, ElastiCache `NumCacheNodes`). These need extra AWS permissions, see [Authentication](#authentication).

### Making a configuration change

1. Edit `helm-values/configs/<system>.yaml` (or `helm-values/values.yaml` for something common) and open a merge request.
2. After the merge, Argo CD syncs the `<system>-yace` Applications.
3. YACE reads its config file when it starts. Check in the pod logs that the pod restarted after the sync. If it did not, restart the `yace` deployment.
4. Test in `dev` first (see [Verifying a deployment](#verifying-a-deployment)).

### Other values worth knowing

- `replicaCount` is `1` (chart default). The chart's `resources`, `securityContext` and `podSecurityContext` are **not set** in this repo, so the pod has no CPU/memory requests or limits and no extra hardening. See [Security considerations](#security-considerations).
- To turn on debug logging, set `extraArgs: { log.level: debug }`. See [TROUBLESHOOTING.md](./TROUBLESHOOTING.md).

## Authentication

YACE needs no username or password of its own, and `/metrics` has no authentication. The only credentials involved are **AWS IAM**, and there are no static keys: the chart's `aws.role`, `aws.secret` and `aws_access_key_id` values are all left unset.

- The pod gets AWS credentials through **EKS Pod Identity**. An IAM role is associated with the Kubernetes service account used by the YACE pod. On a live cluster the role name appears in the pod logs as `assumed-role/tenant_YACE/...`.
- The role and the association are created by the `monitoring` Terraform module (see [Terraform](#terraform)). The association is for the namespace `monitoring`, the service account `yace` and the cluster name passed to the module. If the service account name or the namespace ever changes, the module inputs `yace_sa_name` and `yace_namespace` must be changed too, or the pod loses all AWS access.
- The chart's `aws.role` value is the older IRSA method and is not used.

### What the role is allowed to do

The role `tenant_YACE` has three permission sets, all defined in the `monitoring` module (`yace_pod_identity.tf`):

| Permission set | What it allows |
| :-- | :-- |
| **YACE policy** (inline, resource `*`) | `tag:GetResources`, `cloudwatch:GetMetricData`, `cloudwatch:GetMetricStatistics`, `cloudwatch:ListMetrics`, `iam:ListAccountAliases`, and the service lookups `apigateway:GET`, `aps:ListWorkspaces`, `autoscaling:DescribeAutoScalingGroups`, `dms:DescribeReplicationInstances`, `dms:DescribeReplicationTasks`, `ec2:DescribeTransitGatewayAttachments`, `ec2:DescribeSpotFleetRequests`, `storagegateway:ListGateways`, `storagegateway:ListTagsForResource`. It also includes `rds:DescribeDBInstances` (RDS enhanced metric `AllocatedStorage`) and `elasticache:DescribeCacheClusters` (ElastiCache enhanced metric `NumCacheNodes`) |
| **S3 read-only** | `s3:Get*`, `s3:List*`, `s3:Describe*` (and the object-lambda equivalents) on the logging bucket (when `logging_bucket_name` is passed) and on the DSOP artifacts bucket (`dsop-artifacts`) |
| **AWS managed policy** `AmazonGrafanaCloudWatchAccess` | Read access to CloudWatch for Grafana. See the AWS documentation for the current list |

- The permissions are read-only. YACE itself does not need the S3 access, and [CONFIGURATION.md](./CONFIGURATION.md) lists a slightly different permission set (it has `shield:ListProtections`, which the module does not). See [Security considerations](#security-considerations).
- The permissions `rds:DescribeDBInstances` and `elasticache:DescribeCacheClusters` were missing on 2026-09-10 (see [TODO.md](../TODO.md)). They are now in the `main` branch of the `monitoring` module. Check which module version each infra project pins (`1.2.3` at the time of writing) and that the clusters were applied with a version that includes them.

The two failures documented so far are both IAM or Pod Identity problems. See the first two scenarios in [TROUBLESHOOTING.md](./TROUBLESHOOTING.md).

## Networking requirements

**Outbound from the YACE pod** (to AWS, in `us-gov-west-1`):

- STS (`GetCallerIdentity`, to learn the account id)
- The Resource Groups Tagging API (`tagging.us-gov-west-1.amazonaws.com`)
- CloudWatch (`monitoring.us-gov-west-1.amazonaws.com`)
- RDS and ElastiCache (the `Describe*` calls for enhanced metrics)

The one endpoint that YACE needs and that is not there by default is **`com.amazonaws.us-gov-west-1.tagging`**. Without it, pod logs show `Couldn't describe resources` with `x509: certificate signed by unknown authority`. The `monitoring` Terraform module creates it: an `Interface` endpoint with private DNS enabled, in the primary subnets, using the security group whose name starts with `vpc_endpoints` in that VPC. That security group must already exist and allow inbound traffic from the pod subnets (the secondary subnets `100.64.0.0/16`). To create the endpoint by hand instead, see [TROUBLESHOOTING.md](./TROUBLESHOOTING.md). For `runners`, check the subnets used by the other VPC endpoints.

If the endpoint already exists in the VPC (for example, it was created by hand earlier), Terraform cannot create a second one with private DNS, so the existing endpoint has to be imported into the Terraform state first.

The repos reviewed do not say whether the other APIs (STS, CloudWatch, RDS, ElastiCache) are reached through VPC endpoints or another path.

**Inbound to the YACE pod:** only the `vmagent` in the same cluster, which scrapes the `http` port at `/metrics` every `60s` (timeout `60s`). The service is `ClusterIP` and there is no ingress.

**Metrics out of the cluster:** the `vmagent` forwards the metrics to VictoriaMetrics. The scrape stack is defined in the `dsop/apps/victoria-manifests` repo (`core`, `spoke` and `common` paths), not in this repo.

## Stateful data

None. YACE keeps no state, uses no `PersistentVolumeClaim` and no database, and it has no `dsop-certs` mount. Metric history is stored in VictoriaMetrics, so any retention or backup is a VictoriaMetrics concern. See [BACKUP-RESTORE.md](./BACKUP-RESTORE.md). If the pod is deleted it starts again with no loss other than a short gap in metrics.

## Terraform

This repo contains no Terraform. The AWS side of YACE comes from the DSOP **`monitoring`** Terraform module ([`code.cdso.army.mil/dsop/monitoring/aws`](https://code.cdso.army.mil/dsop/modules/monitoring.git), also linked in the [README](../README.md)). It is published to the private registry by the `dsop/pipelines` `publish-terraform-module` pipeline.

What the module creates:

| Resource | Details |
| :-- | :-- |
| IAM role and Pod Identity association (`yace_pod_identity.tf`) | Role `tenant_YACE` (built with `terraform-aws-modules/eks-pod-identity/aws` `2.9.0`), associated with namespace `monitoring`, service account `yace`, in the given cluster. Permissions: see [Authentication](#authentication) |
| VPC endpoint (`vpc_endpoint.tf`) | `com.amazonaws.us-gov-west-1.tagging`, `Interface`, private DNS on, in the primary subnets, with the `vpc_endpoints*` security group of the VPC |

Inputs:

| Input | Required | Default | Meaning |
| :-- | :-- | :-- | :-- |
| `cluster_name` | yes | none | EKS cluster for the Pod Identity association, for example `core-dev-cluster` |
| `vpc_id` | yes | none | VPC where the endpoint and the security group are |
| `primary_subnet_ids` | yes | none | Subnets for the endpoint |
| `logging_bucket_name` | no | `null` | Adds S3 read access to this bucket |
| `artifacts_bucket_name` | no | `dsop-artifacts` | Adds S3 read access to this bucket |
| `yace_namespace` | no | `monitoring` | Namespace of the Pod Identity association |
| `yace_sa_name` | no | `yace` | Service account of the Pod Identity association |

Requirements: Terraform `>= 1.10.0` and the AWS provider `~> 6.0`.

How it is used: the `infra-core-dev` and `infra-enterprise-dev` projects each call the module (version `1.2.3` at time of writing), passing the cluster name, VPC id, primary subnet ids and the logging bucket. The module is applied per cluster. The role name `tenant_YACE` is fixed, and IAM role names are unique in an AWS account, so two clusters in the same account cannot both use the module without changing it. The `runners` infrastructure project was not reviewed for this document.

To change the permissions, the endpoint or the service account, change the module, publish a new version, and update the version in each infra project. The IAM changes only take effect after that project's Terraform is applied.

## Integrations with other systems

| System | How YACE uses it | If it is down or wrong |
| :-- | :-- | :-- |
| AWS (STS, Tagging API, CloudWatch, RDS/ElastiCache) | Source of all data | No new data. Logs show `ERROR` lines per job and region |
| EKS Pod Identity / IAM | Gives the pod its AWS credentials | `Couldn't get account Id` errors, or `AccessDenied` per API |
| VictoriaMetrics operator | Provides the `VMServiceScrape` CRD and the `vmagent` | Application sync fails on the scrape manifest, or metrics are not collected |
| VictoriaMetrics | Stores the metrics (`job="yace"`) | Dashboards are empty |
| Grafana | Draws the dashboards | Metrics exist but nobody sees them |
| ECR (core-test) | Source of chart and image | `ImagePullBackOff`, or the chart cannot be fetched |
| `dsop/pipelines` | Migrates new chart/image versions | Upgrades cannot be prepared |
| Shared ApplicationSets | Creates the Applications | Nothing deploys |

**Dashboards** are not in this repo. They live in the `dsop/apps/grafana-dashboards` repo under `deploy/dashboards/evaluation/`: `yace-alb`, `yace-ebs`, `yace-ec2`, `yace-elasticache`, `yace-nlb`, `yace-rds` and `yace-s3`, all in the Grafana `evaluation` folder with the `victoriametrics-prometheus-compatible` data source. There is no dashboard yet for WAFV2, which `core` scrapes. Grafana, its dashboards and its data source run on the **core** cluster. To see which YACE metrics exist, open Grafana, go to Drilldown > Metrics and filter `job=yace`.

## Security considerations

- **Read-only AWS access.** The role only holds read permissions. Review any change to it, because the YACE policy applies to resource `*`, so the role can read information about every resource in the account.
- **The role is broader than YACE needs.** It also has S3 read access (`Get*`, `List*`, `Describe*`) to the DSOP artifacts bucket and, when configured, the logging bucket, and the AWS managed policy `AmazonGrafanaCloudWatchAccess`. Any process in the YACE pod gets these permissions. Consider whether the S3 access and the managed policy are needed, and whether they should be removed from this role. They are in the `monitoring` module, not in this repo.
- **No secrets.** No static AWS keys or other secrets are used or stored in this repo.
- **Not exposed.** `ClusterIP` service, no ingress, `/metrics` has no authentication, so it relies on in-cluster network access only.
- **Pod hardening is left at chart defaults.** No `securityContext`, `podSecurityContext` or `resources` are set in [helm-values/values.yaml](../helm-values/values.yaml), `automountServiceAccountToken` is `true`, and there is a single replica with no `PodDisruptionBudget`. Hardening (drop capabilities, run as non-root, read-only root filesystem, resource limits) is a candidate follow-on work item, to be tested against the image first.
- **Open vulnerabilities.** The most recent cDSO pipeline run in [CDSO_STATUS.md](./CDSO_STATUS.md) reports 13 unmitigated vulnerabilities on the `yet-another-cloudwatch-exporter` image: 10 High and 3 Medium, in the Go standard library (`go1.26.4`) and in `busybox` (`1.38.0`). They are fixed by a newer image, so check for one on each upgrade.
- **Image source.** The image is mirrored to our ECR by the pipeline. Nothing pulls from the internet at runtime.
- **Changes to `main` apply right away** to every enrolled cluster (see above), so use merge requests with codeowner review.
- Application classification ([cdso_config.yml](../cdso_config.yml)): `PRODUCTION`, `PERSISTENT`, `INTERNAL`.

## Verifying a deployment

In Argo CD (on the core instance for the environment):

1. Open the Application `<system>-yace`. It should be `Synced` and `Healthy`.
2. Open the `yace` pod and check the logs. A healthy pod shows no `ERROR` lines. Look for these:
   - `Couldn't get account Id`: Pod Identity or IAM is wrong.
   - `Couldn't describe resources` with `x509`: the `tagging` VPC endpoint is missing.
   - `AccessDenied`: the IAM role is missing a permission. The log names it.
   - `No tagged resources made it through filtering`: nothing matched the job's `searchTags` (for example no `Platform=DSOP` resources of that type).
3. In Grafana, go to Drilldown > Metrics and filter `job=yace`. Metrics can take a minute or two to appear.

If you have `kubectl` access:

```bash
kubectl -n monitoring get deploy,pod,svc,cm -l app.kubernetes.io/name=prometheus-yet-another-cloudwatch-exporter
kubectl -n monitoring logs deploy/yace --tail=50
kubectl -n monitoring get vmservicescrape yace
```

## Risks

- **Silent gaps from the tag filter.** A resource without the `Platform=DSOP` tag is not scraped and no error is shown.
- **IAM drift.** If the role loses a permission, the affected metrics disappear while the pod stays `Running`. Watch the pod logs, not only the pod status.
- **Single replica, no alerting on YACE itself.** If the pod is down, dashboards go empty and nothing notifies anyone.
- **Instant, wide rollout.** A merge to `main` applies to core, enterprise and runners in dev and test together.
- **Config reload.** A bad config file stops YACE from starting. The previous pod keeps serving until the new one is ready, but the failing pod will not become ready.
- **Version skew.** The chart version (shared repo) and the image tag (this repo) are updated separately. Check that they are compatible when only one is changed.
- **AWS API throttling and cost.** More jobs, regions or metrics mean more CloudWatch API calls. Review the effect on throttling before adding many metrics.

## Upgrade process

1. Run the CI pipeline (manually from the GitLab web console, or wait for the schedule) to migrate the new chart and container versions to ECR. Check the cDSO results in [CDSO_STATUS.md](./CDSO_STATUS.md).
2. Overwrite [default-helm-values.yaml](../default-helm-values.yaml) with the new chart's default values. Check for breaking changes or newly required parameters, and update any deprecated parameters in use.
3. Update the image `tag` in [helm-values/values.yaml](../helm-values/values.yaml) to the new container version.
4. In `DSOP/Deployment/Gitops/Shared ApplicationSets/values-<env>.yaml`, update the `yace.targetRevision` key to the new chart version. The chart version is not set in the template.
5. Check the [YACE release notes](https://github.com/prometheus-community/yet-another-cloudwatch-exporter/releases) for changes to the config file format or flags, and compare them to `helm-values/configs/*.yaml`.
6. Verify the rollout in `dev` (see [Verifying a deployment](#verifying-a-deployment)) before promoting to `test`. Prod is not enrolled yet.

See also [UPGRADE.md](./UPGRADE.md).

*Note: YACE has one replica, so the metrics have a short gap while the pod is replaced.*

## Open items to confirm

These could not be confirmed from the repositories alone. Replace each with the confirmed answer, or remove the item.

1. **Module version in use.** This document describes the `main` branch of the `monitoring` module. The infra projects pin `1.2.3`. Confirm that this version includes `rds:DescribeDBInstances` and `elasticache:DescribeCacheClusters`, and that the dev clusters were applied with it (no `AccessDenied` in the pod logs).
2. **Runners infrastructure.** Confirm that the `runners` infra project calls the `monitoring` module with the right cluster name.
3. **`testConnection`.** [pipeline-values.yaml](../pipeline-values.yaml) turns it off only for the pipeline. [helm-values/values.yaml](../helm-values/values.yaml) does not set it, so the chart default (`true`) applies on the clusters. [TODO.md](../TODO.md) says this adds an init container. Check the live pod and decide whether `testConnection: false` should also be set in `values.yaml`.
4. **Other VPC endpoints.** Confirm whether STS, CloudWatch, RDS and ElastiCache are reached through VPC endpoints in each environment, and who owns them.
5. **Prod plan.** There is no date or plan for enrolling prod in this repo.
6. **Commercial.** Confirm whether commercial should be enrolled, since `configs/commercial.yaml` exists.
7. **Config reload.** Confirm whether the pod restarts automatically when the config `ConfigMap` changes.
8. **Where the scraped metrics go.** The `victoria-manifests` repo was not reviewed for this document. Confirm how each cluster's `vmagent` forwards metrics to the core VictoriaMetrics.
9. **Extra permissions on the role.** Confirm whether the S3 read access and `AmazonGrafanaCloudWatchAccess` on `tenant_YACE` are intended (they are not needed by YACE itself).
