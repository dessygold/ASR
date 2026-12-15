# Deployment

This document describes the deployment process for `YACE` (Yet Another CloudWatch Exporter).

## Overview

[`YACE`](https://github.com/prometheus-community/yet-another-cloudwatch-exporter) reads metrics that AWS services have already published to CloudWatch (CPU of an EC2 instance, free storage of an RDS database, requests on a load balancer) and publishes them as Prometheus metrics. Our VictoriaMetrics stack collects them and Grafana shows them.

YACE is **read-only**. It only reads existing CloudWatch metrics. It never writes to AWS.

```mermaid
flowchart LR
    A["AWS CloudWatch<br/>holds the metrics"] --> B["YACE<br/>reads and re-publishes them"]
    B --> C["VictoriaMetrics<br/>collects and stores them"]
    C --> D["Grafana<br/>shows them"]
```

1. AWS services publish their metrics to CloudWatch. AWS does this by itself.
2. YACE reads those metrics from CloudWatch and publishes them on its `/metrics` page.
3. VictoriaMetrics collects the metrics from YACE every 60 seconds and stores them.
4. Grafana reads the stored metrics from VictoriaMetrics to draw the dashboards.

- [YACE source code](https://github.com/prometheus-community/yet-another-cloudwatch-exporter)
- [Helm chart](https://github.com/prometheus-community/helm-charts/tree/main/charts/prometheus-yet-another-cloudwatch-exporter)

## Deployment process, start to finish

| Step | What happens | Where it lives |
| :-- | :-- | :-- |
| 1 | AWS access and a network endpoint are created for YACE | `monitoring` Terraform module |
| 2 | The chart and image are copied to our registry (ECR) | `dsop/pipelines`, started from [.gitlab-ci.yml](../.gitlab-ci.yml) |
| 3 | VictoriaMetrics is told where to collect YACE's metrics | [support-manifests/VMServiceScrape.yaml](../support-manifests/VMServiceScrape.yaml) |
| 4 | YACE is told which metrics to discover | [helm-values/](../helm-values/) |
| 5 | Argo CD deploys everything above to the clusters | Shared ApplicationSets project |
| 6 | Check that it works | Argo CD and Grafana |

Steps 1 and 2 prepare AWS and the registry. Steps 3 and 4 are files in this repo. Step 5 is what makes Argo CD read those files and deploy YACE.

### 1. Infrastructure (Terraform)

The DSOP [`monitoring` Terraform module](https://code.cdso.army.mil/dsop/modules/monitoring) is called from the infra Terraform project of each cluster. It creates:

- The IAM role `tenant_YACE` and its EKS Pod Identity association for namespace `monitoring`, service account `yace` ([yace_pod_identity.tf](https://code.cdso.army.mil/dsop/modules/monitoring/-/blob/main/yace_pod_identity.tf)).
- The VPC endpoint `com.amazonaws.us-gov-west-1.tagging`, which YACE needs to find resources ([vpc_endpoint.tf](https://code.cdso.army.mil/dsop/modules/monitoring/-/blob/main/vpc_endpoint.tf)).

Also required on the cluster:

- The EKS Pod Identity Agent add-on, which Pod Identity needs.
- The VictoriaMetrics operator, which provides the `VMServiceScrape` resource used in step 3. It is deployed by [appset-victoria-operator.yaml](https://code.cdso.army.mil/dsop/deploy/gitops/shared/-/blob/main/templates/appset-victoria-operator.yaml) in the Shared ApplicationSets project.

### 2. Copy the chart and image to ECR (`dsop/pipelines`)

[.gitlab-ci.yml](../.gitlab-ci.yml) includes the [`external-application.yaml`](https://code.cdso.army.mil/dsop/pipelines/-/blob/main/pipelines/external-application.yaml) pipeline. It runs on a schedule, or manually from the GitLab web console, and:

- Checks upstream for a newer chart and opens an upgrade issue assigned to the users in [CODEOWNERS](../CODEOWNERS).
- Runs the cDSO container pipeline on the image, using [cdso_config.yml](../cdso_config.yml). Results are in [CDSO_STATUS.md](./CDSO_STATUS.md).
- Copies the chart (`charts/prometheus-yet-another-cloudwatch-exporter`) and the image (`containers/prometheus-yet-another-cloudwatch-exporter/yet-another-cloudwatch-exporter`) to the core-test ECR, `186542266927.dkr.ecr.us-gov-west-1.amazonaws.com`. That one registry serves every environment.

[pipeline-values.yaml](../pipeline-values.yaml) (`testConnection: false`) is only used so the pipeline does not copy the chart's test image.

### 3. Tell VictoriaMetrics where to collect the metrics (`support-manifests/`)

[VMServiceScrape.yaml](../support-manifests/VMServiceScrape.yaml) is a VictoriaMetrics resource named `yace` in the `monitoring` namespace. It tells the `vmagent` to:

- Find the YACE service in `monitoring` (label `app.kubernetes.io/name: prometheus-yet-another-cloudwatch-exporter`).
- Collect from its `http` port, path `/metrics`, every 60 seconds (timeout 60 seconds).
- Label every metric `job="yace"`. This is the label to filter on in Grafana.

### 4. Tell YACE which metrics to discover (`helm-values/`)

Argo CD gives the chart three value files. Later files override earlier ones:

| File | What it sets |
| :-- | :-- |
| [values.yaml](../helm-values/values.yaml) | Common to all: the image (ECR repository and tag `v0.67.0`) and `fullnameOverride: yace` |
| [`configs/<system>.yaml`](../helm-values/configs/) | **The YACE config: which AWS services and metrics to discover.** One file per system |
| `values-<env>.yaml` | Per-environment overrides. Currently only commented placeholders |

What each system scrapes (`configs/<system>.yaml`):

| System | AWS services |
| :-- | :-- |
| `core` | EC2, EBS, RDS, ElastiCache, ApplicationELB, NetworkELB, S3, WAFV2 |
| `enterprise` | EC2, EBS, RDS, ApplicationELB, S3 |
| `commercial` | EC2, EBS, RDS, ElastiCache, ApplicationELB, NetworkELB, S3 |
| `runners` | EC2, EBS |

- Some jobs only discover resources tagged `Platform=DSOP`. A resource without the tag is not scraped.
- The tags `Name`, `Application`, `System` and `Environment` are copied onto the metrics as labels.
- A change to `configs/<system>.yaml` applies to that system in every environment at once, because Argo CD reads this repo's `main` branch.
- YACE flags and the list of supported services: [CONFIGURATION.md](./CONFIGURATION.md).

### 5. Argo CD deploys it (Shared ApplicationSets)

YACE is deployed by the `yace` ApplicationSet ([appset-yace.yaml](https://code.cdso.army.mil/dsop/deploy/gitops/shared/-/blob/main/templates/appset-yace.yaml)) in the Shared ApplicationSets project. In that project's `values-<env>.yaml` file:

- `yace.targetRevision` is the chart version.
- `yace.systems` lists the systems that get YACE. The cluster for each system must be registered in that environment's Argo CD with the label `system=<system>`.

For each listed system, Argo CD creates the Application `<system>-yace` (project `<system>`, namespace `monitoring`, automated sync with prune and self-heal). It has three sources:

1. The chart from ECR, at `yace.targetRevision`.
2. The value files from step 4, from this repo's `main` branch.
3. The `support-manifests/` folder from step 3, from this repo's `main` branch.

The chart creates a `Deployment` (one replica), a `ServiceAccount`, a `ClusterIP` `Service` (port 80, forwarding to the container's port 5000) and a `ConfigMap` holding the YACE config file. There is no ingress.

### 6. Check that it works

- In Argo CD, the Application `<system>-yace` shows `Synced` and `Healthy`.
- In Grafana, go to Drilldown > Metrics and filter on `job=yace`. Metrics can take a minute or two to appear.

## Environments

YACE runs on the systems listed in `yace.systems` in each `values-<env>.yaml` of the Shared ApplicationSets project.

| Environment | Systems |
| :-- | :-- |
| dev | `core`, `enterprise`, `runners` |
| test | `core`, `enterprise`, `runners`, `commercial` |
| prod | `core`, `enterprise`, `runners`, `commercial` |

All three environments use chart version `0.47.0`. To add a system, first add its `configs/<system>.yaml` file (step 4), then add it to `yace.systems` (step 5).

## Authentication

There are no passwords or keys. The pod gets its AWS credentials from EKS Pod Identity, through the role `tenant_YACE` created in step 1. The `/metrics` page has no authentication.

The role is read-only: `tag:GetResources`, the CloudWatch metric read calls (`GetMetricData`, `GetMetricStatistics`, `ListMetrics`), `iam:ListAccountAliases`, `rds:DescribeDBInstances` and `elasticache:DescribeCacheClusters` (for enhanced metrics), and a few other service lookups. The full list is in the [module's policy](https://code.cdso.army.mil/dsop/modules/monitoring/-/blob/main/yace_pod_identity.tf).

## Stateful data

None. YACE uses no volumes and no database. The metrics are kept in VictoriaMetrics. See [BACKUP-RESTORE.md](./BACKUP-RESTORE.md).

## Integrations

What YACE connects to when it is running:

| Component | What it is | How YACE uses it |
| :-- | :-- | :-- |
| AWS CloudWatch | AWS service that holds the metrics | YACE reads the metrics from it |
| AWS Resource Groups Tagging API | AWS service that finds resources by tag | YACE uses it to discover which resources to read metrics for |
| EKS Pod Identity and AWS IAM | AWS access control for pods | Gives the YACE pod its read-only AWS credentials |
| VictoriaMetrics (`vmagent`) | Our metrics database and its collector | Collects the metrics from YACE and stores them |
| Grafana (core cluster) | Our dashboards | Shows the stored metrics in the dashboards `yace-alb`, `yace-ebs`, `yace-ec2`, `yace-elasticache`, `yace-nlb`, `yace-rds` and `yace-s3`, kept in the [grafana-dashboards](https://code.cdso.army.mil/dsop/apps/grafana-dashboards/-/tree/main/deploy/dashboards/evaluation) repo |

The tools used to build and deploy YACE (the `monitoring` Terraform module, `dsop/pipelines`, ECR, Argo CD and the Shared ApplicationSets) are described in the deployment steps above.

## Security

Security considerations for YACE are documented in [SECURITY.md](./SECURITY.md).

## Upgrade process

1. Run the CI pipeline (manually from the GitLab web console, or wait for the schedule) to copy the new chart and container versions to ECR. Check the cDSO results in [CDSO_STATUS.md](./CDSO_STATUS.md).
2. Overwrite [default-helm-values.yaml](../default-helm-values.yaml) with the new chart's default values. Check for breaking changes or newly required parameters, and update any deprecated parameters in use.
3. Update the image `tag` in [helm-values/values.yaml](../helm-values/values.yaml).
4. In the Shared ApplicationSets project, update `yace.targetRevision` in `values-<env>.yaml` to the new chart version.
5. Check the [YACE release notes](https://github.com/prometheus-community/yet-another-cloudwatch-exporter/releases) for changes to the config file format, and compare them to `helm-values/configs/*.yaml`.
6. Verify the rollout in `dev` (step 6 above), then promote to the next environment.

See also [UPGRADE.md](./UPGRADE.md).
