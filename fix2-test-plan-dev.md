# Fix 2 test plan: checks before writing `dod-certs` (dev Argo CD)

> **Use `fix2-argo-steps-core-dev.md` for the actual test.** It is built from the real `core-trust-manager` screens. In particular, Argo shows the script in folded style (`- >`), so the script must be replaced as a whole entry (Part B2 below would break it), and Self Heal is on. This file stays as background on what the checks do.

Goal: the CronJob must refuse to patch `dod-certs` when the download looks wrong (empty, damaged, too few certificates, or a big drop compared with what is there today). If a check fails, the job exits and the old good data stays.

Status: the script below was tested locally in 12 cases (good, empty, no certificates, truncated certificate, below minimum, big drop, new cluster with an empty ConfigMap, expired certificate as warning and as failure, `kubectl` read failure, missing setting, small drop that is allowed), also under the CronJob's `set -euo pipefail`. It was **not** run in the real `standard-tools:1.6.5` image or against the real DoD bundle. That is what this plan does.

The standalone tested file is `fix2-sanity-checks.sh` (same folder).

## What the checks do

| Check | Fails the job when |
| :--- | :--- |
| File not empty | the converted file is missing or has no bytes |
| Certificates found | the file contains no `BEGIN CERTIFICATE` blocks |
| Every certificate parses | any certificate cannot be read by `openssl` (for example a cut-off download) |
| Minimum count | fewer certificates than `MIN_DOD_CERTS` / `MIN_WCF_CERTS` |
| Drop check | fewer certificates than the live `dod-certs` has, minus `MAX_DROP_PERCENT` (default 20%). Skipped when the live ConfigMap is empty (new cluster) |
| Expired certificates | only if `EXPIRED_IS_FATAL=true`. By default it prints a WARN and continues |

Settings are environment variables on the container, so changing a threshold does not touch the script.

---

## Part A. Baseline (change nothing yet)

**A1. Look at the app in Argo CD.** Open `core-dev-trust-manager` (dev). In App Details note whether **Self Heal** is on (it is in the gitops file, so expect yes). That means a manual edit may be undone within about a minute, so Create Job right after saving an edit. The Job keeps its own copy of the script, so a later revert does not affect a Job already created.

**A2. Save the "before" copies.**
1. Click the CronJob `dod-cert-updater`, then the **Live Manifest** tab. Copy all of it into a file `before-cronjob.yaml`.
2. Click the ConfigMap `dod-certs`, **Live Manifest**. Copy it into `before-dod-certs.yaml`.

**A3. Count the certificates in each key today.** This gives you the numbers for the minimums.
```powershell
$t = Get-Content before-dod-certs.yaml -Raw
$k = [regex]::Match($t,'(?m)^\s*DoD_WCF_CAs\.crt:').Index
"DoD certificates: " + [regex]::Matches($t.Substring(0,$k),'BEGIN CERTIFICATE').Count
"WCF certificates: " + [regex]::Matches($t.Substring($k),'BEGIN CERTIFICATE').Count
```
This assumes the key `DoD_CAs.crt` comes first in the file, which is alphabetical order. Check that it does. Write both numbers down.

**A4. Choose the minimums.** About 80% of today's count for each. Example: DoD 40 and WCF 12 means `MIN_DOD_CERTS=32`, `MIN_WCF_CERTS=10`. The job refuses to run at all if these are not set, on purpose.

**A5. Baseline run.** On the CronJob use **Create Job** (right-click or the actions menu on the CronJob in the app tree; it depends on your Argo CD version). Open the new Job's pod and its **Logs** tab. It should end with `Done.` Copy the log into `baseline-log.txt`.

---

## Part B. Add the checks in the live CronJob (test only)

In Argo CD, open the CronJob **Live Manifest**, click **Edit**, and make two changes.

**B1. Add four environment variables** next to the existing `NAMESPACE` one (same indentation). Use your numbers from A4.
```yaml
                - name: MIN_DOD_CERTS
                  value: "32"
                - name: MIN_WCF_CERTS
                  value: "10"
                - name: MAX_DROP_PERCENT
                  value: "20"
                - name: EXPIRED_IS_FATAL
                  value: "false"
```

**B2. Insert the checks** into the script. Put the block below **after** the two `openssl pkcs7 -print_certs ...` lines and **before** `echo "Patching dod-certs configmap..."`. The block is already indented to line up with the existing script lines (18 spaces).

```sh

                  : "${MIN_DOD_CERTS:?MIN_DOD_CERTS must be set}"
                  : "${MIN_WCF_CERTS:?MIN_WCF_CERTS must be set}"
                  MAX_DROP_PERCENT="${MAX_DROP_PERCENT:-20}"
                  EXPIRED_IS_FATAL="${EXPIRED_IS_FATAL:-false}"

                  # How many certificates the live ConfigMap holds today (0 if it is empty or cannot be read)
                  current_count() {
                    data=$(kubectl get configmap dod-certs --namespace="$NAMESPACE" -o "jsonpath={.data.$1}" 2>/dev/null) || {
                      echo "WARN: could not read the current dod-certs ConfigMap, skipping the drop check" >&2
                      data=""
                    }
                    printf '%s\n' "$data" | grep -c 'BEGIN CERTIFICATE' || true
                  }

                  # sanity_check <file> <name> <minimum count> <key in the ConfigMap>
                  sanity_check() {
                    file="$1"; name="$2"; min="$3"; key="$4"

                    if [ ! -s "$file" ]; then echo "FAIL [$name]: file is missing or empty"; return 1; fi

                    rm -rf "chk-$name"; mkdir "chk-$name"
                    awk -v d="chk-$name" '
                      /-----BEGIN CERTIFICATE-----/ { n++; f = sprintf("%s/c%03d.pem", d, n) }
                      f { print > f }
                      /-----END CERTIFICATE-----/ { f = "" }' "$file"

                    total=$(ls "chk-$name" | wc -l)
                    if [ "$total" -eq 0 ]; then echo "FAIL [$name]: no certificates found in the file"; return 1; fi

                    bad=0; expired=0
                    for c in chk-$name/*.pem; do
                      if ! openssl x509 -in "$c" -noout >/dev/null 2>&1; then bad=$((bad + 1)); continue; fi
                      openssl x509 -in "$c" -noout -checkend 0 >/dev/null 2>&1 || expired=$((expired + 1))
                    done
                    if [ "$bad" -gt 0 ]; then echo "FAIL [$name]: $bad of $total certificates could not be read"; return 1; fi

                    if [ "$total" -lt "$min" ]; then
                      echo "FAIL [$name]: only $total certificates, the minimum is $min"; return 1
                    fi

                    current=$(current_count "$key")
                    if [ "$current" -gt 0 ]; then
                      allowed=$(( current * (100 - MAX_DROP_PERCENT) / 100 ))
                      if [ "$total" -lt "$allowed" ]; then
                        echo "FAIL [$name]: $total certificates, but the live ConfigMap has $current and the largest allowed drop is ${MAX_DROP_PERCENT}%"
                        return 1
                      fi
                    fi

                    if [ "$expired" -gt 0 ]; then
                      if [ "$EXPIRED_IS_FATAL" = "true" ]; then
                        echo "FAIL [$name]: $expired expired certificate(s)"; return 1
                      fi
                      echo "WARN [$name]: $expired expired certificate(s) in the download"
                    fi

                    echo "OK [$name]: $total certificates (live ConfigMap has $current, minimum $min)"
                  }

                  sanity_check DoD_CAs.crt dod "$MIN_DOD_CERTS" 'DoD_CAs\.crt' || exit 1
                  sanity_check DoD_WCF_CAs.crt wcf "$MIN_WCF_CERTS" 'DoD_WCF_CAs\.crt' || exit 1
```

Save, then **Create Job straight away** (see A1).

If the editor complains about the YAML, the usual cause is indentation. Every line of the block must line up with `echo "Patching dod-certs configmap..."`.

---

## Part C. Tests

**C1. Happy path: should pass.** Logs should show two `OK [...]` lines and then `Done.`
- The text `live ConfigMap has N` should match your A3 numbers. That proves the job can read `dod-certs` (the Role has `get`). If you see `WARN: could not read the current dod-certs ConfigMap`, the drop check was skipped. Tell the codeowner, because the Role would need `get`.
- A `WARN ... expired certificate(s)` line is information, not an error. Note how many.
- Open `dod-certs` Live Manifest again and save it as `after-dod-certs.yaml`. Compare with `before-dod-certs.yaml`. The data should be identical unless DoD published new certificates since the last run.

**C2. Failure test: should fail and change nothing.**
1. Edit the live CronJob again and change `MIN_DOD_CERTS` to `"9999"`. Save.
2. Create Job. The Job should end **Failed**, with the log line `FAIL [dod]: only N certificates, the minimum is 9999` and no `Done.`.
3. Because `backoffLimit` is 1, it will retry once. That is expected.
4. Check `dod-certs` Live Manifest. The data must be **identical** to before. If it changed, stop and tell the lead.
5. Set `MIN_DOD_CERTS` back to your real number.

**C3. Drop check (optional).** Set `MAX_DROP_PERCENT` to `"0"` and `MIN_DOD_CERTS` to `"1"`. If today's download has the same count as the live ConfigMap, the job passes. If DoD changed the count, it fails. Either way you see the drop check working. Put the values back afterwards.

**C4. Expired-certificate rule (optional).** Set `EXPIRED_IS_FATAL` to `"true"`. If the log earlier showed a WARN about expired certificates, the job should now fail. That tells you whether making it strict is realistic. Put it back to `"false"`.

---

## Part D. Compare before and after

Copy the CronJob Live Manifest again as `after-cronjob.yaml`, then:
```powershell
git diff --no-index before-cronjob.yaml after-cronjob.yaml
```
Expected differences: the four new env vars and the new script lines. Ignore noise such as `resourceVersion`, `generation` and `lastScheduleTime`.

Checklist for the lead:
- [ ] Baseline job passed before the change
- [ ] Happy path passes and the log shows the live count matching the baseline
- [ ] `MIN_DOD_CERTS=9999` makes the job fail and `dod-certs` is unchanged
- [ ] Only the expected lines differ between the before and after manifests
- [ ] Any WARN about expired certificates is noted for the codeowner

---

## Part E. Make it permanent

1. In the trust-manager repo, edit `support-manifests/cronjob.yaml` on a branch. Add the same four env vars and the same script block, with the numbers you tested with. Open a merge request.
2. Heads up: the dev and test clusters all track `main` of this repo (core-dev, enterprise-dev and commercial-test), so a merge reaches all of them. That is why the test happens on dev first.
3. After the merge and sync, the live CronJob should match what you tested. Run Create Job once more.
4. Undo any leftover test values (such as `9999`) if Argo did not already revert them.

## Known limits
- Tested with `openssl` 3.5 and GNU tools in Git Bash, not in the real image. If `awk`, `ls` or `wc` behave differently there, the first run log will show it.
- If the job cannot read the current ConfigMap (for example the Role loses `get`), it prints a WARN and **skips the drop check**. It does not fail. The minimum count still applies. We can make this strict later.
- The checks catch a broken or shrunken download. They do **not** catch a download that is complete but tampered with. That is fix 1 (pinned DoD root fingerprints), which can reuse the same script.
- A new cluster with an empty `dod-certs` skips the drop check on its first run, by design, and only the minimums apply.
