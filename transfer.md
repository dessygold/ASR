# Deployment

This document describes the deployment process for `YACE` (Yet Another CloudWatch Exporter).

## Overview

[`YACE`](https://github.com/prometheus-community/yet-another-cloudwatch-exporter) reads metrics that AWS services have already published to CloudWatch (CPU of an EC2 instance, free storage of an RDS database, requests on a load balancer) and serves them as Prometheus metrics. Our VictoriaMetrics stack scrapes them and Grafana draws them.

YACE is **read-only**. It only pulls existing CloudWatch metrics. It never writes to AWS.

```mermaid
flowchart LR
    cw["AWS CloudWatch<br/>(metrics published by AWS services)"]
    yace["YACE pod<br/>namespace: monitoring"]
    vma["vmagent"]
    vm["VictoriaMetrics"]
    gr["Grafana<br/>(core cluster)"]

    yace -- "1. pulls metrics<br/>(read-only AWS API calls)" --> cw
    vma -- "2. scrapes /metrics<br/>every 60s" --> yace
    vma -- "3. sends the metrics to" --> vm
    gr -- "4. queries" --> vm
```

Each arrow starts at the component that asks and ends at the component that answers. Nothing is written to AWS.

- [YACE source code](https://github.com/prometheus-community/yet-another-cloudwatch-exporter)
- [Helm chart](https://github.com/prometheus-community/helm-charts/tree/main/charts/prometheus-yet-another-cloudwatch-exporter)

## Deployment process, start to finish

### 1. Infrastructure (Terraform, once per cluster)

The DSOP [`monitoring` Terraform module](https://code.cdso.army.mil/dsop/modules/monitoring) is called from each system's infra project. It creates:

- The IAM role `tenant_YACE` and its EKS Pod Identity association for namespace `monitoring`, service account `yace` ([yace_pod_identity.tf](https://code.cdso.army.mil/dsop/modules/monitoring/-/blob/main/yace_pod_identity.tf)).
- The VPC endpoint `com.amazonaws.us-gov-west-1.tagging`, which YACE needs to find resources ([vpc_endpoint.tf](https://code.cdso.army.mil/dsop/modules/monitoring/-/blob/main/vpc_endpoint.tf)).

Also required on the cluster: the EKS Pod Identity Agent add-on, and the VictoriaMetrics operator, which provides the `VMServiceScrape` resource used in step 4. The operator is deployed by [appset-victoria-operator.yaml](https://code.cdso.army.mil/dsop/deploy/gitops/shared/-/blob/main/templates/appset-victoria-operator.yaml) in the same Shared ApplicationSets project, to every system YACE runs on.

### 2. Mirror the chart and image to ECR (`dsop/pipelines`)

[.gitlab-ci.yml](../.gitlab-ci.yml) includes the [`external-application.yaml`](https://code.cdso.army.mil/dsop/pipelines/-/blob/main/pipelines/external-application.yaml) pipeline. It runs on a schedule or manually from the GitLab web console, and:

- Checks upstream for a newer chart, and opens an upgrade issue for the [CODEOWNERS](../CODEOWNERS).
- Runs the cDSO container pipeline for the image, using [cdso_config.yml](../cdso_config.yml). Results are in [CDSO_STATUS.md](./CDSO_STATUS.md).
- Copies the chart (`charts/prometheus-yet-another-cloudwatch-exporter`) and the image (`containers/prometheus-yet-another-cloudwatch-exporter/yet-another-cloudwatch-exporter`) to the core-test ECR, `186542266927.dkr.ecr.us-gov-west-1.amazonaws.com`, which serves every environment.

[pipeline-values.yaml](../pipeline-values.yaml) (`testConnection: false`) is only used so the pipeline does not migrate the chart's test image.

### 3. Enroll the system in the shared ApplicationSet

YACE is deployed by the `yace` ApplicationSet in the Shared ApplicationSets project ([appset-yace.yaml](https://code.cdso.army.mil/dsop/deploy/gitops/shared/-/blob/main/templates/appset-yace.yaml)). In `values-<env>.yaml` of that project:

- `yace.targetRevision` is the chart version.
- `yace.systems` lists the systems that get YACE. Argo CD creates one Application per listed system on the cluster labeled with that system.

### 4. Argo CD deploys it

For each system Argo CD creates the Application `<system>-yace` in project `<system>`, namespace `monitoring`, with automated sync, prune and self-heal. It has three sources:

| Source | What it provides |
| :-- | :-- |
| Chart from ECR | The chart at `yace.targetRevision` |
| This repo's `helm-values/` on `main` | [values.yaml](../helm-values/values.yaml) (image and tag, `fullnameOverride: yace`), then [`configs/<system>.yaml`](../helm-values/configs/) (what to scrape), then `values-<env>.yaml` (currently only commented placeholders) |
| This repo's [support-manifests/](../support-manifests/) on `main` | [VMServiceScrape.yaml](../support-manifests/VMServiceScrape.yaml): tells `vmagent` to scrape YACE on port `http`, path `/metrics`, every 60s |

The chart creates a `Deployment` (one replica), a `ServiceAccount`, a `ClusterIP` `Service` (port 80 to container port 5000) and a `ConfigMap` with the config file. Ingress is off.

A merge to `main` in this repo is applied to every enrolled cluster at once.

### 5. Check it works

- In Argo CD, the Application `<system>-yace` is `Synced` and `Healthy`.
- In Grafana, Drilldown > Metrics with filter `job=yace` shows metrics (it can take a minute or two).

## Environments

YACE runs on the systems listed in `yace.systems` in each `values-<env>.yaml` of the Shared ApplicationSets project.

| Environment | Systems |
| :-- | :-- |
| dev | `core`, `enterprise`, `runners` |
| test | `core`, `enterprise`, `runners`, `commercial` |
| prod | `core`, `enterprise`, `runners`, `commercial` |

All three environments use chart version `0.47.0`.

[`helm-values/configs/`](../helm-values/configs/) has a config file for each system: `core`, `enterprise`, `runners` and `commercial`. Before enrolling a new system, add its config file here.

## Configuration

The scrape config (which AWS services and metrics) is in [`helm-values/configs/<system>.yaml`](../helm-values/configs/):

| System | AWS services scraped |
| :-- | :-- |
| `core` | EC2, EBS, RDS, ElastiCache, ApplicationELB, NetworkELB, S3, WAFV2 |
| `enterprise` | EC2, EBS, RDS, ApplicationELB, S3 |
| `commercial` | EC2, EBS, RDS, ElastiCache, ApplicationELB, NetworkELB, S3 |
| `runners` | EC2, EBS |

- Some jobs only discover resources tagged `Platform=DSOP`. A resource without the tag is not scraped.
- The tags `Name`, `Application`, `System` and `Environment` are copied onto the metrics as labels.
- To change what is scraped, edit the file and merge to `main`. YACE reads the file at start-up, so the pod must restart to use a change.
- Command-line flags and supported services: [CONFIGURATION.md](./CONFIGURATION.md).

## Authentication

There are no passwords or keys. The pod gets AWS credentials from EKS Pod Identity, through the role `tenant_YACE` created in step 1. `/metrics` has no authentication and is only reachable inside the cluster.

The role is read-only: `tag:GetResources`, the CloudWatch metric read calls (`GetMetricData`, `GetMetricStatistics`, `ListMetrics`), `iam:ListAccountAliases`, `rds:DescribeDBInstances` and `elasticache:DescribeCacheClusters` (for enhanced metrics), and a few other service lookups. See the [policy](https://code.cdso.army.mil/dsop/modules/monitoring/-/blob/main/yace_pod_identity.tf).

## Networking

- **Outbound from the pod:** HTTPS to the AWS APIs in `us-gov-west-1` (STS, Resource Groups Tagging, CloudWatch, RDS, ElastiCache). The `tagging` VPC endpoint is created by the module in step 1.
- **Inbound to the pod:** only the `vmagent` in the same cluster, through the `ClusterIP` service. No ingress.

## Stateful data

None. No volumes and no database. The metrics are kept in VictoriaMetrics. See [BACKUP-RESTORE.md](./BACKUP-RESTORE.md).

## Integrations

| System | Role |
| :-- | :-- |
| AWS CloudWatch and tagging APIs | Source of the metrics |
| VictoriaMetrics operator and `vmagent` | Scrape YACE and store the metrics (`dsop/apps/victoria-manifests`) |
| Grafana (core cluster) | Dashboards `yace-alb`, `yace-ebs`, `yace-ec2`, `yace-elasticache`, `yace-nlb`, `yace-rds`, `yace-s3` in [grafana-dashboards](https://code.cdso.army.mil/dsop/apps/grafana-dashboards/-/tree/main/deploy/dashboards/evaluation) |
| `monitoring` Terraform module | IAM role, Pod Identity, `tagging` VPC endpoint |
| `dsop/pipelines`, core-test ECR | Chart and image |
| Shared ApplicationSets | Creates the Applications |

## Security considerations

- Read-only AWS access, no secrets, no ingress.
- The role also has S3 read access (`dsop-artifacts` and the logging bucket) and the AWS managed policy `AmazonGrafanaCloudWatchAccess`. YACE does not need the S3 access. These come from the `monitoring` module.
- The pod has no `securityContext` or `resources` set in [values.yaml](../helm-values/values.yaml), so it runs with chart defaults.
- [CDSO_STATUS.md](./CDSO_STATUS.md) lists unmitigated vulnerabilities on the image (Go standard library and `busybox`). Check for a newer image on each upgrade.
- Auto-sync from `main` means a merge reaches every enrolled cluster, so use merge requests with codeowner review.

## Upgrade process

1. Run the CI pipeline (manually from the GitLab web console, or wait for the schedule) to migrate the new chart and container versions to ECR. Check the cDSO results in [CDSO_STATUS.md](./CDSO_STATUS.md).
2. Overwrite [default-helm-values.yaml](../default-helm-values.yaml) with the new chart's default values. Check for breaking changes or newly required parameters, and update any deprecated parameters in use.
3. Update the image `tag` in [helm-values/values.yaml](../helm-values/values.yaml).
4. In the Shared ApplicationSets project, update `yace.targetRevision` in `values-<env>.yaml` to the new chart version.
5. Check the [YACE release notes](https://github.com/prometheus-community/yet-another-cloudwatch-exporter/releases) for changes to the config file format, and compare them to `helm-values/configs/*.yaml`.
6. Verify the rollout in `dev`, then promote to the next environment.

See also [UPGRADE.md](./UPGRADE.md).
