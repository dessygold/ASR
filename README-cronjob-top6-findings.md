# trust-manager CronJob: Top 6 Security Findings

Output for trust-manager issue #15 ("look into cronjob improvements, security considerations").

Nothing here has been tested on a cluster. The steps are a plan from reading the repo and the gitops files. Test each one in dev first.

## Background

- **trust-manager** keeps one master list of trusted certificate authorities (CAs) and copies it into every namespace, so any app can trust DoD systems.
- The list is built by the `Bundle` named `dsop-certs` (`support-manifests/trust-bundle.yaml`) from every ConfigMap in the `cert-manager` namespace that has the label `dsop-certs: enabled`.
- One of those ConfigMaps, `dod-certs`, is refreshed every night at 02:00 by the `dod-cert-updater` CronJob (`support-manifests/cronjob.yaml`). It downloads the DoD and WCF certificate bundles from `dl.dod.cyber.mil`, converts them, and patches them into `dod-certs`.
- Because every namespace trusts the result, whatever the CronJob writes is trusted cluster-wide. That is why its security matters.

**Already good:** the Role allows only the one ConfigMap `dod-certs` (`role.yaml`), the pod drops all capabilities, blocks privilege escalation and uses the `RuntimeDefault` seccomp profile, there are CPU and memory limits, `concurrencyPolicy: Forbid`, `activeDeadlineSeconds: 300` and `backoffLimit: 1`, both keys are written in one patch, and Argo CD ignores the `data` of `dod-certs` so it does not wipe what the job writes.

## Summary

| # | Finding | Code needed? | Effort |
| :--- | :--- | :--- | :--- |
| 1 | The DoD download is not verified | Yes, small (script plus one new ConfigMap) | Medium |
| 2 | No checks before writing | Yes, small (script) | Small |
| 3 | Anyone who can add a labeled ConfigMap can add a trusted certificate | Small YAML, plus access review | Small to Medium |
| 4 | No alert if the job fails or goes stale | Yes, one new YAML (alert rule) | Small to Medium |
| 5 | The job runs as root, with a tag-only image | Yes, small YAML | Small |
| 6 | The chart filters for non-CA and expired certificates are off | No code, config only | Small per repo, many repos |

---

## 1. The DoD download is not verified

**What we found.** The job downloads two zip files and uses them as is. There is no hash check, no signature check and no content check (`support-manifests/cronjob.yaml`, lines 55-56).

**Impact.** If the download were tampered with, a fake certificate authority would be written into `dod-certs` and then copied into every namespace. Every app using `dsop-certs` would trust it, so an attacker could impersonate internal or DoD services. This is the "cert poisoning" item in `docs/SECURITY.md`. HTTPS only proves the job reached the DoD site. It does not prove the content is what DISA intended.

**Suggested fix.** Keep the SHA-256 fingerprints of the DoD Root CAs in the repo and fail the job unless every certificate in the download matches or chains to one of them.

**How to do it.**
- A fingerprint is a short unique code (SHA-256) of a certificate. The same certificate always gives the same code, and any change gives a different one.
- Collect the fingerprints **once, by hand**. The job must not fetch them itself, otherwise an attacker who swaps the download could swap the fingerprints too.
1. On a trusted DoD workstation, download the DoD bundle from the official DoD Cyber Exchange page (the same source the job uses).
2. Convert it: `openssl pkcs7 -print_certs -inform der -in <file>.p7b -out all.pem`
3. Split it into single certificates and pick the self-signed ones (subject equals issuer, named "DoD Root CA n").
4. Fingerprint each: `openssl x509 -in root.pem -noout -fingerprint -sha256`
5. Cross-check each fingerprint against a second independent source: thumbprints published on DoD Cyber Exchange and/or the DoD roots already installed on a DoD workstation.
6. Add the list as a new ConfigMap file (`support-manifests/dod-root-fingerprints.yaml`) through a merge request with two reviewers. Mount it into the job. A mounted ConfigMap needs no extra permissions.
7. Change the script in `cronjob.yaml`: every self-signed certificate in the download must match a pinned fingerprint, and every other certificate must verify against the pinned roots (`openssl verify -CAfile pinned-roots.pem -untrusted all.pem`). Otherwise exit before patching.
8. Repeat for the WCF bundle. If the WCF certificates do not chain to a DoD root, pin their fingerprints instead.
- Update the list only when DoD issues a new root (rare), through the same reviewed merge request.

**How to test.** Run the job by hand in dev: `kubectl create job --from=cronjob/dod-cert-updater test1 -n cert-manager`. It should pass. Then put one wrong fingerprint in the list and run again. The job must fail and `dod-certs` must stay unchanged.

---

## 2. No checks before writing

**What we found.** The result is patched into the ConfigMap even if it is empty, much smaller than before, or contains bad certificates (`cronjob.yaml`, lines 69-70).

**Impact.** A bad or partial download silently replaces the good certificates. Apps that need the DoD certificates start failing TLS connections across the cluster, and nobody is told. This is the "cronjob fails" item in `docs/SECURITY.md`.

**Suggested fix.** Add sanity checks before the patch. If any check fails, exit without patching so the previous good data stays.

**How to do it.** About 15 lines in the same script, no new files.
1. Look at the current good bundle and note how many certificates it has (count `BEGIN CERTIFICATE` in the live `dod-certs` data). Use that to pick a minimum.
2. Before the `kubectl patch`, check that:
   - the files are not empty
   - every certificate parses (`openssl x509 -noout`)
   - the certificate count is at least the minimum
   - the count has not dropped by more than a set percentage (for example 20 percent) compared with the current ConfigMap. This needs `get` on `dod-certs`, which the Role already has.
   - certificates are not expired (`openssl x509 -checkend 0`). Decide whether this warns or fails, because a bundle may contain old certificates on purpose.
3. If a check fails, print why and exit with an error.

**How to test.** In dev, make the job read an empty file, then a truncated one. The job must fail and `dod-certs` must be unchanged.

---

## 3. Anyone who can add a labeled ConfigMap can add a trusted certificate

**What we found.** The Bundle trusts every ConfigMap in `cert-manager` that has the label `dsop-certs: enabled`, and includes all keys (`support-manifests/trust-bundle.yaml`, lines 10-11).

**Impact.** This is a bigger path to the same poisoning as finding 1. Anyone who can create a ConfigMap in `cert-manager` can add one extra ConfigMap, and its certificates would be copied into every namespace as trusted.

**Suggested fix.** Make the Bundle list its sources by name, and tighten who can edit ConfigMaps in `cert-manager`.

**How to do it.**
- **Option A (do first):** change `trust-bundle.yaml` to list the three ConfigMaps by name instead of by label: `dod-certs`, `ac2sp-root-cert-email` and `aws-gov-west-1-rds-bundle`. Adding a new CA then needs a reviewed change to the Bundle, which is the point. Update `docs/DEPLOYMENT.md`, which currently says to just add a labeled ConfigMap.
- **Option B (pair with A):** option A alone does not stop someone editing an existing ConfigMap. Find out who can create or edit ConfigMaps in `cert-manager` (`kubectl auth can-i create configmaps -n cert-manager --as <user>`, and review the RoleBindings and ClusterRoleBindings). Remove access that is not needed.
- **Option C (later):** a Kyverno policy in the `kyverno-policies` repo that denies ConfigMaps in `cert-manager` with the label `dsop-certs` unless created by Argo CD or the `dod-cert-updater` service account. Start in Audit mode, review, then Enforce.

**How to test.** After option A in dev, count the certificates in the merged `dsop-certs` before and after: they must match. Then create a test ConfigMap with the label `dsop-certs: enabled` in `cert-manager`. Its certificate must not appear in `dsop-certs`.

---

## 4. No alert if the job fails or goes stale

**What we found.** `docs/SECURITY.md` only says "maybe add an alert". Nothing in the repo alerts on this job.

**Impact.** If the job fails every night, nobody notices and the certificates slowly go out of date. Expired or missing DoD certificates break the apps that rely on them.

**Suggested fix.** Alert on a failed `dod-cert-updater` Job and on no successful run in about 36 hours.

**How to do it.**
1. In Grafana Explore, check that these metrics exist: `kube_cronjob_status_last_successful_time{cronjob="dod-cert-updater"}` and `kube_job_status_failed{namespace="cert-manager"}`. If they do not, kube-state-metrics is not being scraped, and the Victoria or Grafana owners need to enable it.
2. Add a VMRule file in `support-manifests/` with two rules:
   - failed: `kube_job_status_failed{namespace="cert-manager",job_name=~"dod-cert-updater.*"} > 0` for 5 minutes
   - stale: `time() - kube_cronjob_status_last_successful_time{namespace="cert-manager",cronjob="dod-cert-updater"} > 129600` (36 hours)
3. Ask the codeowners where alerts are sent. `docs/SECURITY.md` says Alertmanager is not configured. Until it is, show the two queries on a Grafana panel so a person can see them.

**How to test.** Run a job that fails on purpose in dev (for example with a wrong fingerprint) and confirm the alert fires or the panel shows it.

---

## 5. The job runs as root, with a tag-only image

**What we found.** There is no `runAsNonRoot`, `runAsUser` or `readOnlyRootFilesystem`, and the image is referenced by tag (`standard-tools:1.6.5`), not by digest (`cronjob.yaml`, line 25).

**Impact.** If the job or its tools were compromised, the attacker would have root inside the pod, and the pod can patch the `dod-certs` ConfigMap, which is trusted cluster-wide. A tag can also be repointed to different content, while a digest cannot.

**Suggested fix.** Run as a non-root user with a read-only filesystem, and reference the image by digest.

**How to do it.**
- **Prerequisite:** the script currently runs `apk add` (line 54), which needs root. The tools (`curl`, `openssl`, `unzip`, `kubectl`) must already be inside the image first. Check with a throwaway pod in dev: `kubectl run tools-check --rm -it --restart=Never -n cert-manager --image=186542266927.dkr.ecr.us-gov-west-1.amazonaws.com/containers/standard-tools:1.6.5 -- sh -c "which curl openssl unzip kubectl"`. If any are missing, the image needs to be extended first.
1. In the container `securityContext` add `runAsNonRoot: true`, `runAsUser: 10001` (a number) and `readOnlyRootFilesystem: true`.
2. `kubectl` and other tools write small cache files, so add the env `HOME=/work` and mount a second `emptyDir` at `/tmp`.
3. Pin the image by digest: `aws ecr describe-images --repository-name containers/standard-tools --image-ids imageTag=1.6.5 --query "imageDetails[0].imageDigest"`, then use `image: <repo>@sha256:<digest>`.

**How to test.** Run the job by hand in dev. Look in the logs for "permission denied" or "read-only file system" errors, add a writable `emptyDir` for each path, and repeat until it passes.

---

## 6. The chart filters for non-CA and expired certificates are off

**What we found.** `filterNonCACerts` and `filterExpiredCertificates` default to `false`, and the gitops `app-trust-manager.yaml` does not set them.

**Impact.** Non-CA or expired certificates can end up in the final bundle that every namespace trusts. These filters are a free second layer of protection.

**Suggested fix.** Turn both filters on in the trust-manager Helm values in each system's gitops repo.

**How to do it.** No code, config only.
1. Confirm the deployed chart version (`v0.25.0` in gitops) supports these settings. The repo's `default-helm-values.yaml` lists them.
2. Check what would be removed: look for expired certificates in the current `dsop-certs` (`openssl x509 -noout -enddate` on each).
3. In each gitops repo (core, enterprise, runners, commercial, and each environment branch), in `app-of-apps/templates/app-trust-manager.yaml` under `helm: valuesObject`, add:

```yaml
filterNonCACerts:
  enabled: true
filterExpiredCertificates:
  enabled: true
```

4. Roll out to dev, then test, then prod through the normal promotion.

**How to test.** After Argo CD syncs in dev, the certificate count in `dsop-certs` should equal the expected number (minus any expired). Check that apps depending on the bundle, including through the proxy, still connect.

---

## Suggested order

1. Quick wins: findings 2, 3 (option A) and 6.
2. The main security fix: finding 1.
3. Finding 5 (after confirming the image has the tools).
4. Finding 4 depends on the monitoring stack, so ask the Grafana and Victoria owners early.

## Open questions for the codeowners

- Does DISA publish an official hash or thumbprint list we should treat as the source of truth for the DoD zips?
- Do the WCF certificates chain to a DoD root?
- Does `standard-tools:1.6.5` already contain `curl`, `openssl`, `unzip` and `kubectl`, and who owns that image?
- What minimum certificate count and drop percentage does the team want for the checks in finding 2?
- Is kube-state-metrics scraped, is vmalert running, and where do alerts go?
- Who currently has edit access to ConfigMaps in `cert-manager`?
- Do any apps rely on an expired or non-CA certificate in the bundle on purpose?
