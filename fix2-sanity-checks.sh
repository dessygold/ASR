# ---- Fix 2: sanity checks before writing dod-certs ----
# Goes in the CronJob script after the two "openssl pkcs7 -print_certs" lines
# and before the "kubectl create configmap ... | kubectl patch" step.
# Needs these env vars on the container: MIN_DOD_CERTS, MIN_WCF_CERTS
# Optional: MAX_DROP_PERCENT (default 20), EXPIRED_IS_FATAL (default false)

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
