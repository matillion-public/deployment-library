#!/usr/bin/env bash
# =============================================================================
# test_cloud_credentials.sh — Test cloud credential validation
#
# Creates mock kubectl and environments to verify:
# 1. Cluster-level (C7) cloud credential checks in run-check.sh
# 2. In-pod (P20b) cloud credential checks in pre-deployment-check.sh
#
# Usage:  ./test_cloud_credentials.sh
# Exit:   0 = all tests pass, 1 = any test failed
# =============================================================================
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHECKS_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
RUN_CHECK="${CHECKS_DIR}/run-check.sh"
IN_POD_CHECK="${CHECKS_DIR}/pre-deployment-check.sh"

PASS=0
FAIL=0
MOCK_DIR=""

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
setup_mock_dir() {
    MOCK_DIR=$(mktemp -d)
    export PATH="${MOCK_DIR}:${PATH}"
}

teardown_mock_dir() {
    [[ -n "$MOCK_DIR" && -d "$MOCK_DIR" ]] && rm -rf "$MOCK_DIR"
}

assert_output_contains() {
    local output="$1"
    local pattern="$2"
    local description="$3"

    echo -n "  TEST: ${description}... "
    if echo "$output" | grep -qi "$pattern"; then
        echo "PASS"
        ((PASS++))
        return 0
    else
        echo "FAIL"
        echo "    Expected pattern: ${pattern}"
        echo "    Output (last 20 lines):"
        echo "$output" | tail -20 | sed 's/^/      /'
        ((FAIL++))
        return 1
    fi
}

assert_output_not_contains() {
    local output="$1"
    local pattern="$2"
    local description="$3"

    echo -n "  TEST: ${description}... "
    if echo "$output" | grep -qi "$pattern"; then
        echo "FAIL"
        echo "    Unexpected pattern found: ${pattern}"
        echo "    Matching lines:"
        echo "$output" | grep -i "$pattern" | head -5 | sed 's/^/      /'
        ((FAIL++))
        return 1
    else
        echo "PASS"
        ((PASS++))
        return 0
    fi
}

# ---------------------------------------------------------------------------
# Base mock kubectl — handles all the standard queries that run-check.sh makes
# before reaching C7. Individual tests override the SA/cloud-specific responses.
# ---------------------------------------------------------------------------
write_mock_kubectl_base() {
    cat > "${MOCK_DIR}/kubectl" <<'MOCK_EOF'
#!/usr/bin/env bash
if [[ "$1" == "cluster-info" ]]; then
    echo "Kubernetes control plane is running at https://test-cluster:6443"
    exit 0
fi
if [[ "$1" == "auth" && "$2" == "can-i" ]]; then
    echo "yes"
    exit 0
fi
if [[ "$1" == "version" ]]; then
    echo "serverVersion:"
    echo "  gitVersion: v1.31.2"
    exit 0
fi
if [[ "$1" == "get" && "$2" == "daemonsets" ]]; then
    echo ""
    exit 0
fi
if [[ "$1" == "get" && "$2" == "pods" ]]; then
    printf 'test-ns\ttest-runner-app-abc123\tRunning\tnode-1\t0\n'
    exit 0
fi
if [[ "$1" == "get" && "$2" == "namespace" ]]; then
    echo '{}'
    exit 0
fi
if [[ "$1" == "get" && "$2" == "networkpolicies" ]]; then
    echo ""
    exit 0
fi
if [[ "$1" == "cp" ]]; then
    exit 0
fi
if [[ "$1" == "exec" ]]; then
    echo "  [PASS] All checks"
    exit 0
fi
MOCK_EOF
}

# Appends pod-level and SA-level mock responses to the kubectl mock.
# $1 = cloud_provider value (AWS, AZURE, or empty)
# $2 = SA JSON (full JSON for serviceaccount response)
# $3 = secret_key_refs output (for jsonpath secretKeyRef query)
append_mock_pod_and_sa() {
    local cloud_provider="$1"
    local sa_json="$2"
    local secret_key_refs="${3:-}"

    cat >> "${MOCK_DIR}/kubectl" <<MOCK_EOF
if [[ "\$1" == "get" && "\$2" == "pod" ]]; then
    if echo "\$*" | grep -q 'serviceAccountName'; then
        echo "test-sa"
        exit 0
    fi
    if echo "\$*" | grep -q 'containers\[0\].image'; then
        echo "public.ecr.aws/matillion/etl-agent:current"
        exit 0
    fi
    if echo "\$*" | grep -q 'imageID'; then
        echo ""
        exit 0
    fi
    if echo "\$*" | grep -q 'CLOUD_PROVIDER'; then
        echo "${cloud_provider}"
        exit 0
    fi
    if echo "\$*" | grep -q 'secretKeyRef'; then
        printf '${secret_key_refs}'
        exit 0
    fi
    echo '{"spec":{"containers":[{"envFrom":[]}]}}'
    exit 0
fi
if [[ "\$1" == "get" && "\$2" == "serviceaccount" ]]; then
    echo '${sa_json}'
    exit 0
fi
echo ""
MOCK_EOF
    chmod +x "${MOCK_DIR}/kubectl"
}

# ---------------------------------------------------------------------------
# In-pod mock helpers — builds a mock environment for pre-deployment-check.sh
# ---------------------------------------------------------------------------
setup_inpod_mock_env() {
    local mock_env
    mock_env=$(mktemp -d)
    local mock_bin="${mock_env}/bin"
    mkdir -p "$mock_bin"

    # Normal python3 — both inline and file-based work
    cat > "${mock_bin}/python3" <<'PYEOF'
#!/usr/bin/env bash
if [[ "$1" == "-c" ]]; then
    if echo "$2" | grep -q "^print("; then
        echo "$2" | sed "s/^print(['\"]//;s/['\"])$//"
    fi
    exit 0
fi
if [[ "$1" == "--version" ]]; then
    echo "Python 3.10.12"
    exit 0
fi
if [[ -f "$1" ]]; then
    while IFS= read -r line; do
        if echo "$line" | grep -q "^print("; then
            echo "$line" | sed "s/^print(['\"]//;s/['\"])$//"
        fi
    done < "$1"
    exit 0
fi
exit 0
PYEOF
    chmod +x "${mock_bin}/python3"

    # Mock java
    cat > "${mock_bin}/java" <<'JEOF'
#!/usr/bin/env bash
if [[ "$1" == "-version" || "$1" == "--version" ]]; then
    echo 'openjdk version "21.0.9" 2025-10-21' >&2
    exit 0
fi
JEOF
    chmod +x "${mock_bin}/java"

    # Mock sudo
    cat > "${mock_bin}/sudo" <<'SEOF'
#!/usr/bin/env bash
echo "mock sudo"
SEOF
    chmod +x "${mock_bin}/sudo"

    # Filesystem structure
    mkdir -p "${mock_env}/tmp" "${mock_env}/home/agentuser" "${mock_env}/dev/shm"
    mkdir -p "${mock_env}/proc/self" "${mock_env}/sys/fs/cgroup"

    cat > "${mock_env}/proc/self/status" <<'EOF'
Seccomp:        0
EOF
    echo "104857600" > "${mock_env}/sys/fs/cgroup/memory.current"
    echo "4294967296" > "${mock_env}/sys/fs/cgroup/memory.max"
    echo "oom_kill 0" > "${mock_env}/sys/fs/cgroup/memory.events"
    echo "50" > "${mock_env}/sys/fs/cgroup/pids.current"
    echo "32768" > "${mock_env}/sys/fs/cgroup/pids.max"

    echo "$mock_env"
}

run_inpod_check() {
    local mock_env="$1"
    shift
    # Remaining args are env var overrides as KEY=VALUE pairs
    local env_args=()
    for arg in "$@"; do
        env_args+=("$arg")
    done

    local mock_bin="${mock_env}/bin"
    local cmd_env=(
        PATH="${mock_bin}:/usr/bin:/bin"
        TMPDIR="${mock_env}/tmp"
        HOME="${mock_env}/home/agentuser"
        MTLN_EMERALD_WORKING_DIR="${mock_env}/home/agentuser"
        MATILLION_REGION="eu1"
        ACCOUNT_ID="test-account-123"
        AGENT_ID="test-agent-456"
        FORCE_COLOR=0
    )

    env -i "${cmd_args[@]}" "${env_args[@]}" bash "$IN_POD_CHECK" 2>&1 || true
}

# Mock curl for the GCP metadata server.
# $1 = mock env dir, $2 = HTTP status the /token endpoint returns,
# $3 = what /email returns (default: a Google service account)
# /token prints a fake token body unless the caller discards it with -o /dev/null,
# so a check that prints the token fails the "not contains FAKE-ACCESS-TOKEN" assertions.
write_mock_gcp_curl() {
    local mock_env="$1"
    local token_status="$2"
    local email="${3:-matillion-runner@test-project.iam.gserviceaccount.com}"

    cat > "${mock_env}/bin/curl" <<CURLEOF
#!/usr/bin/env bash
has_w=false
discards_body=false
prev=""
for arg in "\$@"; do
    [[ "\$arg" == "-w" ]] && has_w=true
    [[ "\$prev" == "-o" && "\$arg" == "/dev/null" ]] && discards_body=true
    prev="\$arg"
done
url="\${*: -1}"
case "\$url" in
    */email)
        echo "${email}"
        ;;
    */token)
        [[ "\$discards_body" == false ]] && echo "FAKE-ACCESS-TOKEN-SHOULD-NOT-APPEAR"
        [[ "\$has_w" == true ]] && printf '%s' "${token_status}"
        ;;
    *)
        [[ "\$has_w" == true ]] && printf '200'
        ;;
esac
exit 0
CURLEOF
    chmod +x "${mock_env}/bin/curl"
}

base64url() {
    printf '%s' "$1" | base64 | tr -d '=\n' | tr '/+' '_-'
}

# Writes a JWT-shaped token file with the given "sub" claim and no trailing newline.
# The signature marker lets tests assert the token is never printed or put on argv.
write_fake_jwt() {
    local path="$1"
    local sub="$2"
    mkdir -p "$(dirname "$path")"
    printf '%s.%s.FAKE-SIGNATURE-SHOULD-NOT-APPEAR' \
        "$(base64url '{"alg":"RS256"}')" \
        "$(base64url "{\"sub\":\"${sub}\",\"aud\":\"sts.amazonaws.com\"}")" > "$path"
}

# Mock curl for the AWS STS and Microsoft Entra token exchanges.
# $1 = mock env dir, $2 = substring of the token URL, $3 = HTTP status it returns,
# $4 = response body for a non-200 status
# A 200 body holds FAKE-SECRET-SHOULD-NOT-APPEAR, so a check that prints it fails the
# "not contains FAKE-SECRET" assertions. TOKEN-ON-ARGV and TOKEN-NOT-SENT-FROM-FILE mark
# a token passed on the command line, or not sent with --data-urlencode <field>@<file>.
write_mock_token_curl() {
    local mock_env="$1"
    printf '%s' "$2" > "${mock_env}/token_host"
    printf '%s' "$3" > "${mock_env}/token_status"
    printf '%s' "${4:-}" > "${mock_env}/token_error_body"

    {
        printf '#!/usr/bin/env bash\ncfg=%q\n' "$mock_env"
        cat <<'CURLEOF'
has_w=false
token_from_file=false
posts_form=false
prev=""
for arg in "$@"; do
    [[ "$arg" == *FAKE-SIGNATURE* ]] && { echo "TOKEN-ON-ARGV"; exit 0; }
    [[ "$arg" == "-w" ]] && has_w=true
    if [[ "$prev" == "--data-urlencode" ]]; then
        posts_form=true
        case "$arg" in
            WebIdentityToken@*|client_assertion@*) [[ -f "${arg#*@}" ]] && token_from_file=true ;;
        esac
    fi
    prev="$arg"
done
url="${*: -1}"
host="$(cat "${cfg}/token_host")"
status="$(cat "${cfg}/token_status")"
if [[ "$url" == *"$host"* ]]; then
    [[ "$token_from_file" == false ]] && echo "TOKEN-NOT-SENT-FROM-FILE"
    case "$status" in
        200)
            if [[ "$url" == *amazonaws.com* ]]; then
                printf '<AssumeRoleWithWebIdentityResponse><Credentials><SecretAccessKey>FAKE-SECRET-SHOULD-NOT-APPEAR</SecretAccessKey></Credentials></AssumeRoleWithWebIdentityResponse>\n200'
            else
                printf '{"token_type":"Bearer","access_token":"FAKE-SECRET-SHOULD-NOT-APPEAR"}\n200'
            fi
            ;;
        000)
            printf '\n000'
            exit 7
            ;;
        *)
            cat "${cfg}/token_error_body"
            printf '\n%s' "$status"
            ;;
    esac
elif [[ "$posts_form" == true ]]; then
    # A token request to any other host is unreachable, so a wrong endpoint cannot pass.
    printf '\n000'
    exit 7
else
    [[ "$has_w" == true ]] && printf '200'
fi
exit 0
CURLEOF
    } > "${mock_env}/bin/curl"
    chmod +x "${mock_env}/bin/curl"
}

# Mock wget that refuses (exit 8) any --post-file request, after checking the posted body
# holds the token and the token is not on argv. Other requests succeed.
write_mock_token_wget() {
    local mock_env="$1"
    cat > "${mock_env}/bin/wget" <<'WGETEOF'
#!/usr/bin/env bash
for arg in "$@"; do
    [[ "$arg" == *FAKE-SIGNATURE* ]] && { echo "TOKEN-ON-ARGV"; exit 0; }
    if [[ "$arg" == --post-file=* ]]; then
        grep -q 'FAKE-SIGNATURE' "${arg#--post-file=}" || echo "TOKEN-NOT-SENT-FROM-FILE"
        exit 8
    fi
done
exit 0
WGETEOF
    chmod +x "${mock_env}/bin/wget"
}

# Builds \$1/nocurl: symlinks to every executable in /usr/bin and /bin except curl and wget,
# so a PATH of "\$1/bin:\$1/nocurl" hides the host's curl and wget.
write_path_without_curl_or_wget() {
    local mock_env="$1"
    local nocurl="${mock_env}/nocurl"
    local tool name
    mkdir -p "$nocurl"
    for tool in /usr/bin/* /bin/*; do
        name="${tool##*/}"
        [[ "$name" == "curl" || "$name" == "wget" ]] && continue
        [[ -x "$tool" && ! -e "${nocurl}/${name}" ]] && ln -s "$tool" "${nocurl}/${name}"
    done
}

# ===========================================================================
# CLUSTER-LEVEL TESTS (C7 — mock kubectl)
# ===========================================================================
echo ""
echo "=== Cloud Credential Validation Tests ==="
echo ""
echo "  --- Cluster-Level: AWS Tests ---"

# --- Test: AWS IRSA valid ARN → PASS ---
setup_mock_dir
write_mock_kubectl_base
append_mock_pod_and_sa \
    "AWS" \
    '{"metadata":{"annotations":{"eks.amazonaws.com/role-arn":"arn:aws:iam::123456789012:role/matillion-runner-role"},"labels":{}}}' \
    ""
OUTPUT=$(bash "$RUN_CHECK" --namespace test-ns 2>&1) || true
teardown_mock_dir

assert_output_contains "$OUTPUT" \
    "IRSA configured with valid ARN" \
    "AWS IRSA valid ARN → PASS"

# --- Test: AWS IRSA placeholder ARN → FAIL ---
setup_mock_dir
write_mock_kubectl_base
append_mock_pod_and_sa \
    "AWS" \
    '{"metadata":{"annotations":{"eks.amazonaws.com/role-arn":"<ServiceAccountRoleArn>"},"labels":{}}}' \
    ""
OUTPUT=$(bash "$RUN_CHECK" --namespace test-ns 2>&1) || true
teardown_mock_dir

assert_output_contains "$OUTPUT" \
    "placeholder" \
    "AWS IRSA placeholder ARN → FAIL"

# --- Test: AWS IRSA malformed ARN → WARN ---
setup_mock_dir
write_mock_kubectl_base
append_mock_pod_and_sa \
    "AWS" \
    '{"metadata":{"annotations":{"eks.amazonaws.com/role-arn":"not-a-real-arn"},"labels":{}}}' \
    ""
OUTPUT=$(bash "$RUN_CHECK" --namespace test-ns 2>&1) || true
teardown_mock_dir

assert_output_contains "$OUTPUT" \
    "malformed" \
    "AWS IRSA malformed ARN → WARN"

# --- Test: AWS local creds (no IRSA) → INFO ---
setup_mock_dir
write_mock_kubectl_base
append_mock_pod_and_sa \
    "AWS" \
    '{"metadata":{"annotations":{},"labels":{}}}' \
    'AWS_ACCESS_KEY_ID=aws_access_key_id\nAWS_SECRET_ACCESS_KEY=aws_secret_access_key\n'
OUTPUT=$(bash "$RUN_CHECK" --namespace test-ns 2>&1) || true
teardown_mock_dir

assert_output_contains "$OUTPUT" \
    "local credentials.*AWS_ACCESS_KEY_ID\|AWS.*local credentials" \
    "AWS local creds (no IRSA) → INFO"

# --- Test: AWS no creds at all → WARN ---
setup_mock_dir
write_mock_kubectl_base
append_mock_pod_and_sa \
    "AWS" \
    '{"metadata":{"annotations":{},"labels":{}}}' \
    ""
OUTPUT=$(bash "$RUN_CHECK" --namespace test-ns 2>&1) || true
teardown_mock_dir

assert_output_contains "$OUTPUT" \
    "no IRSA annotation and no local credentials" \
    "AWS no creds → WARN"

echo ""
echo "  --- Cluster-Level: Azure Tests ---"

# --- Test: Azure WI correctly configured → PASS ---
setup_mock_dir
write_mock_kubectl_base
append_mock_pod_and_sa \
    "AZURE" \
    '{"metadata":{"annotations":{"azure.workload.identity/client-id":"abcd1234-5678-90ab-cdef-1234567890ab"},"labels":{"azure.workload.identity/use":"true"}}}' \
    ""
OUTPUT=$(bash "$RUN_CHECK" --namespace test-ns 2>&1) || true
teardown_mock_dir

assert_output_contains "$OUTPUT" \
    "Azure Workload Identity configured" \
    "Azure WI configured → PASS"

assert_output_contains "$OUTPUT" \
    "Workload Identity label present" \
    "Azure WI label present → PASS"

# --- Test: Azure WI missing label → WARN ---
setup_mock_dir
write_mock_kubectl_base
append_mock_pod_and_sa \
    "AZURE" \
    '{"metadata":{"annotations":{"azure.workload.identity/client-id":"abcd1234-5678-90ab-cdef-1234567890ab"},"labels":{}}}' \
    ""
OUTPUT=$(bash "$RUN_CHECK" --namespace test-ns 2>&1) || true
teardown_mock_dir

assert_output_contains "$OUTPUT" \
    "label missing" \
    "Azure WI missing label → WARN"

# --- Test: Azure SP mode → INFO ---
setup_mock_dir
write_mock_kubectl_base
append_mock_pod_and_sa \
    "AZURE" \
    '{"metadata":{"annotations":{},"labels":{}}}' \
    'AZURE_CLIENT_SECRET=azure_client_secret\n'
OUTPUT=$(bash "$RUN_CHECK" --namespace test-ns 2>&1) || true
teardown_mock_dir

assert_output_contains "$OUTPUT" \
    "Service Principal credentials\|SP credentials\|AZURE_CLIENT_SECRET" \
    "Azure SP mode → INFO"

# --- Test: Azure no creds → WARN ---
setup_mock_dir
write_mock_kubectl_base
append_mock_pod_and_sa \
    "AZURE" \
    '{"metadata":{"annotations":{},"labels":{}}}' \
    ""
OUTPUT=$(bash "$RUN_CHECK" --namespace test-ns 2>&1) || true
teardown_mock_dir

assert_output_contains "$OUTPUT" \
    "no Workload Identity annotation and no SP credentials" \
    "Azure no creds → WARN"

echo ""
echo "  --- Cluster-Level: Other ---"

# --- Test: CLOUD_PROVIDER not found → WARN ---
setup_mock_dir
write_mock_kubectl_base
append_mock_pod_and_sa \
    "" \
    '{"metadata":{"annotations":{},"labels":{}}}' \
    ""
OUTPUT=$(bash "$RUN_CHECK" --namespace test-ns 2>&1) || true
teardown_mock_dir

assert_output_contains "$OUTPUT" \
    "CLOUD_PROVIDER.*not found\|CLOUD_PROVIDER.*not set" \
    "CLOUD_PROVIDER not found → WARN"

echo ""
echo "  --- Cluster-Level: kubectl -o json formatting ---"

# --- Test: AWS IRSA valid ARN, indented kubectl JSON → PASS ---
setup_mock_dir
write_mock_kubectl_base
append_mock_pod_and_sa \
    "AWS" \
    '{
    "apiVersion": "v1",
    "kind": "ServiceAccount",
    "metadata": {
        "annotations": {
            "eks.amazonaws.com/role-arn": "arn:aws:iam::123456789012:role/matillion-runner-role"
        },
        "name": "test-sa",
        "namespace": "test-ns"
    }
}' \
    ""
OUTPUT=$(bash "$RUN_CHECK" --namespace test-ns 2>&1) || true
teardown_mock_dir

assert_output_contains "$OUTPUT" \
    "IRSA configured with valid ARN" \
    "AWS IRSA valid ARN, indented JSON → PASS"

assert_output_not_contains "$OUTPUT" \
    "no IRSA annotation" \
    "AWS IRSA valid ARN, indented JSON → no false WARN"

# --- Test: Azure WI client-id and use label, indented kubectl JSON → PASS ---
setup_mock_dir
write_mock_kubectl_base
append_mock_pod_and_sa \
    "AZURE" \
    '{
    "apiVersion": "v1",
    "kind": "ServiceAccount",
    "metadata": {
        "annotations": {
            "azure.workload.identity/client-id": "abcd1234-5678-90ab-cdef-1234567890ab"
        },
        "labels": {
            "azure.workload.identity/use": "true"
        },
        "name": "test-sa",
        "namespace": "test-ns"
    }
}' \
    ""
OUTPUT=$(bash "$RUN_CHECK" --namespace test-ns 2>&1) || true
teardown_mock_dir

assert_output_contains "$OUTPUT" \
    "Azure Workload Identity configured" \
    "Azure WI configured, indented JSON → PASS"

assert_output_contains "$OUTPUT" \
    "Workload Identity label present" \
    "Azure WI label present, indented JSON → PASS"

# --- Test: GCP WI annotation, indented kubectl JSON → INFO ---
setup_mock_dir
write_mock_kubectl_base
append_mock_pod_and_sa \
    "GCP" \
    '{
    "apiVersion": "v1",
    "kind": "ServiceAccount",
    "metadata": {
        "annotations": {
            "iam.gke.io/gcp-service-account": "matillion-runner@test-project.iam.gserviceaccount.com"
        },
        "name": "test-sa",
        "namespace": "test-ns"
    }
}' \
    ""
OUTPUT=$(bash "$RUN_CHECK" --namespace test-ns 2>&1) || true
teardown_mock_dir

assert_output_contains "$OUTPUT" \
    "GCP Workload Identity configured" \
    "GCP WI annotation, indented JSON → INFO"

assert_output_not_contains "$OUTPUT" \
    "no Workload Identity annotation" \
    "GCP WI annotation, indented JSON → no false WARN"

# --- Test: GCP without WI annotation (nodeIdentity) → INFO, no issue ---
setup_mock_dir
write_mock_kubectl_base
append_mock_pod_and_sa \
    "GCP" \
    '{"apiVersion":"v1","kind":"ServiceAccount","metadata":{"name":"test-sa","namespace":"test-ns"}}' \
    ""
OUTPUT=$(bash "$RUN_CHECK" --namespace test-ns 2>&1) || true
teardown_mock_dir

assert_output_contains "$OUTPUT" \
    "\[INFO\] GCP: no Workload Identity annotation" \
    "GCP no WI annotation → INFO"

assert_output_not_contains "$OUTPUT" \
    "\[WARN\] GCP: no Workload Identity annotation" \
    "GCP no WI annotation → no WARN for nodeIdentity"

assert_output_contains "$OUTPUT" \
    "only on a node pool with Workload Identity off (GCE_METADATA)" \
    "GCP no WI annotation → says node identity needs GCE_METADATA (DPC-63742)"

assert_output_contains "$OUTPUT" \
    "Node identity requirements" \
    "GCP no WI annotation → points to the node identity requirements"

# --- Test: other provider without WI annotation → no GCP WARN ---
setup_mock_dir
write_mock_kubectl_base
append_mock_pod_and_sa \
    "OTHER" \
    '{"apiVersion":"v1","kind":"ServiceAccount","metadata":{"name":"test-sa","namespace":"test-ns"}}' \
    ""
OUTPUT=$(bash "$RUN_CHECK" --namespace test-ns 2>&1) || true
teardown_mock_dir

assert_output_not_contains "$OUTPUT" \
    "no Workload Identity annotation" \
    "Other provider, no annotation → no GCP WARN"


# ===========================================================================
# IN-POD TESTS (P20b — mock env)
# ===========================================================================
echo ""
echo "  --- In-Pod: AWS Tests ---"

# --- Test: AWS IRSA, STS accepts the token (HTTP 200) → PASS ---
MOCK_ENV=$(setup_inpod_mock_env)
write_fake_jwt "${MOCK_ENV}/var/run/secrets/eks.amazonaws.com/serviceaccount/token" "system:serviceaccount:matillion:matillion-runner-sa"
write_mock_token_curl "$MOCK_ENV" "sts.eu-west-1.amazonaws.com" 200

OUTPUT=$(
    PATH="${MOCK_ENV}/bin:/usr/bin:/bin" \
    TMPDIR="${MOCK_ENV}/tmp" \
    HOME="${MOCK_ENV}/home/agentuser" \
    MTLN_EMERALD_WORKING_DIR="${MOCK_ENV}/home/agentuser" \
    MATILLION_REGION="eu1" \
    ACCOUNT_ID="test-account-123" \
    AGENT_ID="test-agent-456" \
    FORCE_COLOR=0 \
    CLOUD_PROVIDER="AWS" \
    AWS_ROLE_ARN="arn:aws:iam::123456789012:role/test-role" \
    AWS_WEB_IDENTITY_TOKEN_FILE="${MOCK_ENV}/var/run/secrets/eks.amazonaws.com/serviceaccount/token" \
    AWS_REGION="eu-west-1" \
    bash "$IN_POD_CHECK" 2>&1
) || true
rm -rf "$MOCK_ENV"

assert_output_contains "$OUTPUT" \
    "STS accepted the IRSA token" \
    "AWS IRSA STS 200 → PASS"

assert_output_not_contains "$OUTPUT" \
    "FAKE-SECRET" \
    "AWS IRSA STS 200 → response body not printed"

assert_output_not_contains "$OUTPUT" \
    "FAKE-SIGNATURE" \
    "AWS IRSA STS 200 → token not printed"

assert_output_not_contains "$OUTPUT" \
    "TOKEN-ON-ARGV" \
    "AWS IRSA STS 200 → token not on the curl command line"

assert_output_not_contains "$OUTPUT" \
    "TOKEN-NOT-SENT-FROM-FILE" \
    "AWS IRSA STS 200 → token sent from the file"

# --- Test: AWS IRSA without AWS_REGION uses the global STS endpoint → PASS ---
MOCK_ENV=$(setup_inpod_mock_env)
write_fake_jwt "${MOCK_ENV}/var/run/secrets/eks.amazonaws.com/serviceaccount/token" "system:serviceaccount:matillion:matillion-runner-sa"
write_mock_token_curl "$MOCK_ENV" "sts.amazonaws.com/" 200

OUTPUT=$(
    PATH="${MOCK_ENV}/bin:/usr/bin:/bin" \
    TMPDIR="${MOCK_ENV}/tmp" \
    HOME="${MOCK_ENV}/home/agentuser" \
    MTLN_EMERALD_WORKING_DIR="${MOCK_ENV}/home/agentuser" \
    MATILLION_REGION="eu1" \
    ACCOUNT_ID="test-account-123" \
    AGENT_ID="test-agent-456" \
    FORCE_COLOR=0 \
    CLOUD_PROVIDER="AWS" \
    AWS_ROLE_ARN="arn:aws:iam::123456789012:role/test-role" \
    AWS_WEB_IDENTITY_TOKEN_FILE="${MOCK_ENV}/var/run/secrets/eks.amazonaws.com/serviceaccount/token" \
    AWS_REGION="" \
    bash "$IN_POD_CHECK" 2>&1
) || true
rm -rf "$MOCK_ENV"

assert_output_contains "$OUTPUT" \
    "STS accepted the IRSA token" \
    "AWS IRSA no region → global STS endpoint, PASS"

# --- Test: AWS IRSA, STS denies the token (HTTP 403 AccessDenied) → FAIL ---
MOCK_ENV=$(setup_inpod_mock_env)
write_fake_jwt "${MOCK_ENV}/var/run/secrets/eks.amazonaws.com/serviceaccount/token" "system:serviceaccount:matillion:matillion-runner-sa"
write_mock_token_curl "$MOCK_ENV" "sts.eu-west-1.amazonaws.com" 403 \
    '<ErrorResponse><Error><Type>Sender</Type><Code>AccessDenied</Code><Message>Not authorized</Message></Error></ErrorResponse>'

OUTPUT=$(
    PATH="${MOCK_ENV}/bin:/usr/bin:/bin" \
    TMPDIR="${MOCK_ENV}/tmp" \
    HOME="${MOCK_ENV}/home/agentuser" \
    MTLN_EMERALD_WORKING_DIR="${MOCK_ENV}/home/agentuser" \
    MATILLION_REGION="eu1" \
    ACCOUNT_ID="test-account-123" \
    AGENT_ID="test-agent-456" \
    FORCE_COLOR=0 \
    CLOUD_PROVIDER="AWS" \
    AWS_ROLE_ARN="arn:aws:iam::123456789012:role/test-role" \
    AWS_WEB_IDENTITY_TOKEN_FILE="${MOCK_ENV}/var/run/secrets/eks.amazonaws.com/serviceaccount/token" \
    AWS_REGION="eu-west-1" \
    bash "$IN_POD_CHECK" 2>&1
) || true
rm -rf "$MOCK_ENV"

assert_output_contains "$OUTPUT" \
    "refused the IRSA token (HTTP 403 AccessDenied)" \
    "AWS IRSA STS 403 → FAIL with the error code"

assert_output_contains "$OUTPUT" \
    "system:serviceaccount:matillion:matillion-runner-sa" \
    "AWS IRSA STS 403 → names the subject from the token"

assert_output_contains "$OUTPUT" \
    "arn:aws:iam::123456789012:role/test-role" \
    "AWS IRSA STS 403 → names the role ARN"

assert_output_contains "$OUTPUT" \
    "RESULT: FAIL" \
    "AWS IRSA STS 403 → overall FAIL"

assert_output_not_contains "$OUTPUT" \
    "Not authorized" \
    "AWS IRSA STS 403 → error message not printed"

assert_output_not_contains "$OUTPUT" \
    "FAKE-SIGNATURE" \
    "AWS IRSA STS 403 → token not printed"

assert_output_not_contains "$OUTPUT" \
    "TOKEN-ON-ARGV" \
    "AWS IRSA STS 403 → token not on the curl command line"

# --- Test: AWS IRSA, token not decodable → subject placeholder in the FAIL ---
MOCK_ENV=$(setup_inpod_mock_env)
mkdir -p "${MOCK_ENV}/var/run/secrets/eks.amazonaws.com/serviceaccount"
printf 'not-a-jwt' > "${MOCK_ENV}/var/run/secrets/eks.amazonaws.com/serviceaccount/token"
write_mock_token_curl "$MOCK_ENV" "sts.eu-west-1.amazonaws.com" 400 \
    '<ErrorResponse><Error><Code>InvalidIdentityToken</Code></Error></ErrorResponse>'

OUTPUT=$(
    PATH="${MOCK_ENV}/bin:/usr/bin:/bin" \
    TMPDIR="${MOCK_ENV}/tmp" \
    HOME="${MOCK_ENV}/home/agentuser" \
    MTLN_EMERALD_WORKING_DIR="${MOCK_ENV}/home/agentuser" \
    MATILLION_REGION="eu1" \
    ACCOUNT_ID="test-account-123" \
    AGENT_ID="test-agent-456" \
    FORCE_COLOR=0 \
    CLOUD_PROVIDER="AWS" \
    AWS_ROLE_ARN="arn:aws:iam::123456789012:role/test-role" \
    AWS_WEB_IDENTITY_TOKEN_FILE="${MOCK_ENV}/var/run/secrets/eks.amazonaws.com/serviceaccount/token" \
    AWS_REGION="eu-west-1" \
    bash "$IN_POD_CHECK" 2>&1
) || true
rm -rf "$MOCK_ENV"

assert_output_contains "$OUTPUT" \
    "HTTP 400 InvalidIdentityToken" \
    "AWS IRSA undecodable token → FAIL with the error code"

assert_output_contains "$OUTPUT" \
    "system:serviceaccount:<namespace>:<serviceaccount>" \
    "AWS IRSA undecodable token → subject placeholder"

# --- Test: AWS IRSA, STS unreachable (HTTP 000) → WARN ---
MOCK_ENV=$(setup_inpod_mock_env)
write_fake_jwt "${MOCK_ENV}/var/run/secrets/eks.amazonaws.com/serviceaccount/token" "system:serviceaccount:matillion:matillion-runner-sa"
write_mock_token_curl "$MOCK_ENV" "sts.eu-west-1.amazonaws.com" 000

OUTPUT=$(
    PATH="${MOCK_ENV}/bin:/usr/bin:/bin" \
    TMPDIR="${MOCK_ENV}/tmp" \
    HOME="${MOCK_ENV}/home/agentuser" \
    MTLN_EMERALD_WORKING_DIR="${MOCK_ENV}/home/agentuser" \
    MATILLION_REGION="eu1" \
    ACCOUNT_ID="test-account-123" \
    AGENT_ID="test-agent-456" \
    FORCE_COLOR=0 \
    CLOUD_PROVIDER="AWS" \
    AWS_ROLE_ARN="arn:aws:iam::123456789012:role/test-role" \
    AWS_WEB_IDENTITY_TOKEN_FILE="${MOCK_ENV}/var/run/secrets/eks.amazonaws.com/serviceaccount/token" \
    AWS_REGION="eu-west-1" \
    bash "$IN_POD_CHECK" 2>&1
) || true
rm -rf "$MOCK_ENV"

assert_output_contains "$OUTPUT" \
    "\[WARN\] AWS STS not reachable" \
    "AWS IRSA STS unreachable → WARN"

assert_output_not_contains "$OUTPUT" \
    "refused the IRSA token" \
    "AWS IRSA STS unreachable → no FAIL from the exchange"

# --- Test: AWS IRSA with wget only, STS refuses the token → FAIL ---
MOCK_ENV=$(setup_inpod_mock_env)
write_fake_jwt "${MOCK_ENV}/var/run/secrets/eks.amazonaws.com/serviceaccount/token" "system:serviceaccount:matillion:matillion-runner-sa"
write_path_without_curl_or_wget "$MOCK_ENV"
write_mock_token_wget "$MOCK_ENV"

OUTPUT=$(
    PATH="${MOCK_ENV}/bin:${MOCK_ENV}/nocurl" \
    TMPDIR="${MOCK_ENV}/tmp" \
    HOME="${MOCK_ENV}/home/agentuser" \
    MTLN_EMERALD_WORKING_DIR="${MOCK_ENV}/home/agentuser" \
    MATILLION_REGION="eu1" \
    ACCOUNT_ID="test-account-123" \
    AGENT_ID="test-agent-456" \
    FORCE_COLOR=0 \
    CLOUD_PROVIDER="AWS" \
    AWS_ROLE_ARN="arn:aws:iam::123456789012:role/test-role" \
    AWS_WEB_IDENTITY_TOKEN_FILE="${MOCK_ENV}/var/run/secrets/eks.amazonaws.com/serviceaccount/token" \
    AWS_REGION="eu-west-1" \
    bash "$IN_POD_CHECK" 2>&1
) || true
LEFTOVER_BODY_FILES=$(find "${MOCK_ENV}/tmp" -name 'mtln-check.*' | wc -l | tr -d ' ')
rm -rf "$MOCK_ENV"

assert_output_contains "$OUTPUT" \
    "refused the IRSA token (HTTP non-200 (wget))" \
    "AWS IRSA wget only, token refused → FAIL"

assert_output_not_contains "$OUTPUT" \
    "TOKEN-ON-ARGV\|TOKEN-NOT-SENT-FROM-FILE\|FAKE-SIGNATURE" \
    "AWS IRSA wget only → token posted from the body file, not argv"

assert_output_contains "body files left: ${LEFTOVER_BODY_FILES}" \
    "body files left: 0$" \
    "AWS IRSA wget only → body file removed"

# --- Test: AWS IRSA with neither curl nor wget → WARN ---
MOCK_ENV=$(setup_inpod_mock_env)
write_fake_jwt "${MOCK_ENV}/var/run/secrets/eks.amazonaws.com/serviceaccount/token" "system:serviceaccount:matillion:matillion-runner-sa"
write_path_without_curl_or_wget "$MOCK_ENV"

OUTPUT=$(
    PATH="${MOCK_ENV}/bin:${MOCK_ENV}/nocurl" \
    TMPDIR="${MOCK_ENV}/tmp" \
    HOME="${MOCK_ENV}/home/agentuser" \
    MTLN_EMERALD_WORKING_DIR="${MOCK_ENV}/home/agentuser" \
    MATILLION_REGION="eu1" \
    ACCOUNT_ID="test-account-123" \
    AGENT_ID="test-agent-456" \
    FORCE_COLOR=0 \
    CLOUD_PROVIDER="AWS" \
    AWS_ROLE_ARN="arn:aws:iam::123456789012:role/test-role" \
    AWS_WEB_IDENTITY_TOKEN_FILE="${MOCK_ENV}/var/run/secrets/eks.amazonaws.com/serviceaccount/token" \
    AWS_REGION="eu-west-1" \
    bash "$IN_POD_CHECK" 2>&1
) || true
rm -rf "$MOCK_ENV"

assert_output_contains "$OUTPUT" \
    "\[WARN\] AWS: no curl or wget" \
    "AWS IRSA no curl or wget → WARN"

assert_output_not_contains "$OUTPUT" \
    "accepted" \
    "AWS IRSA no curl or wget → no token result"

# --- Test: AWS IRSA token file missing → FAIL ---
MOCK_ENV=$(setup_inpod_mock_env)

OUTPUT=$(
    PATH="${MOCK_ENV}/bin:/usr/bin:/bin" \
    TMPDIR="${MOCK_ENV}/tmp" \
    HOME="${MOCK_ENV}/home/agentuser" \
    MTLN_EMERALD_WORKING_DIR="${MOCK_ENV}/home/agentuser" \
    MATILLION_REGION="eu1" \
    ACCOUNT_ID="test-account-123" \
    AGENT_ID="test-agent-456" \
    FORCE_COLOR=0 \
    CLOUD_PROVIDER="AWS" \
    AWS_ROLE_ARN="arn:aws:iam::123456789012:role/test-role" \
    AWS_WEB_IDENTITY_TOKEN_FILE="/nonexistent/path/token" \
    bash "$IN_POD_CHECK" 2>&1
) || true
rm -rf "$MOCK_ENV"

assert_output_contains "$OUTPUT" \
    "IRSA token file not found\|token file.*not found" \
    "AWS IRSA token missing → FAIL"

# --- Test: AWS local creds → PASS ---
MOCK_ENV=$(setup_inpod_mock_env)

OUTPUT=$(
    PATH="${MOCK_ENV}/bin:/usr/bin:/bin" \
    TMPDIR="${MOCK_ENV}/tmp" \
    HOME="${MOCK_ENV}/home/agentuser" \
    MTLN_EMERALD_WORKING_DIR="${MOCK_ENV}/home/agentuser" \
    MATILLION_REGION="eu1" \
    ACCOUNT_ID="test-account-123" \
    AGENT_ID="test-agent-456" \
    FORCE_COLOR=0 \
    CLOUD_PROVIDER="AWS" \
    AWS_ACCESS_KEY_ID="AKIAIOSFODNN7EXAMPLE" \
    AWS_SECRET_ACCESS_KEY="wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY" \
    bash "$IN_POD_CHECK" 2>&1
) || true
rm -rf "$MOCK_ENV"

assert_output_contains "$OUTPUT" \
    "local credentials present\|ACCESS_KEY_ID.*SECRET_ACCESS_KEY" \
    "AWS local creds → PASS"

# --- Test: AWS no creds → WARN ---
MOCK_ENV=$(setup_inpod_mock_env)

OUTPUT=$(
    PATH="${MOCK_ENV}/bin:/usr/bin:/bin" \
    TMPDIR="${MOCK_ENV}/tmp" \
    HOME="${MOCK_ENV}/home/agentuser" \
    MTLN_EMERALD_WORKING_DIR="${MOCK_ENV}/home/agentuser" \
    MATILLION_REGION="eu1" \
    ACCOUNT_ID="test-account-123" \
    AGENT_ID="test-agent-456" \
    FORCE_COLOR=0 \
    CLOUD_PROVIDER="AWS" \
    bash "$IN_POD_CHECK" 2>&1
) || true
rm -rf "$MOCK_ENV"

assert_output_contains "$OUTPUT" \
    "no IRSA token and no local credentials" \
    "AWS no creds → WARN"

echo ""
echo "  --- In-Pod: Azure Tests ---"

# --- Test: Azure WI, Entra accepts the token (HTTP 200) → PASS ---
MOCK_ENV=$(setup_inpod_mock_env)
write_fake_jwt "${MOCK_ENV}/var/run/secrets/azure/tokens/azure-identity-token" "system:serviceaccount:matillion:matillion-runner-sa"
write_mock_token_curl "$MOCK_ENV" "login.microsoftonline.com/aaaa1111-2222-3333-4444-555566667777/oauth2/v2.0/token" 200

OUTPUT=$(
    PATH="${MOCK_ENV}/bin:/usr/bin:/bin" \
    TMPDIR="${MOCK_ENV}/tmp" \
    HOME="${MOCK_ENV}/home/agentuser" \
    MTLN_EMERALD_WORKING_DIR="${MOCK_ENV}/home/agentuser" \
    MATILLION_REGION="eu1" \
    ACCOUNT_ID="test-account-123" \
    AGENT_ID="test-agent-456" \
    FORCE_COLOR=0 \
    CLOUD_PROVIDER="AZURE" \
    AZURE_FEDERATED_TOKEN_FILE="${MOCK_ENV}/var/run/secrets/azure/tokens/azure-identity-token" \
    AZURE_CLIENT_ID="abcd1234-5678-90ab-cdef-1234567890ab" \
    AZURE_TENANT_ID="aaaa1111-2222-3333-4444-555566667777" \
    AZURE_AUTHORITY_HOST="https://login.microsoftonline.com/" \
    bash "$IN_POD_CHECK" 2>&1
) || true
rm -rf "$MOCK_ENV"

assert_output_contains "$OUTPUT" \
    "Entra accepted the federated token" \
    "Azure WI Entra 200 → PASS"

assert_output_not_contains "$OUTPUT" \
    "FAKE-SECRET" \
    "Azure WI Entra 200 → response body not printed"

assert_output_not_contains "$OUTPUT" \
    "FAKE-SIGNATURE" \
    "Azure WI Entra 200 → token not printed"

assert_output_not_contains "$OUTPUT" \
    "TOKEN-ON-ARGV" \
    "Azure WI Entra 200 → token not on the curl command line"

assert_output_not_contains "$OUTPUT" \
    "TOKEN-NOT-SENT-FROM-FILE" \
    "Azure WI Entra 200 → token sent from the file"

# --- Test: Azure WI without AZURE_AUTHORITY_HOST uses the public authority → PASS ---
MOCK_ENV=$(setup_inpod_mock_env)
write_fake_jwt "${MOCK_ENV}/var/run/secrets/azure/tokens/azure-identity-token" "system:serviceaccount:matillion:matillion-runner-sa"
write_mock_token_curl "$MOCK_ENV" "login.microsoftonline.com/aaaa1111-2222-3333-4444-555566667777/oauth2/v2.0/token" 200

OUTPUT=$(
    PATH="${MOCK_ENV}/bin:/usr/bin:/bin" \
    TMPDIR="${MOCK_ENV}/tmp" \
    HOME="${MOCK_ENV}/home/agentuser" \
    MTLN_EMERALD_WORKING_DIR="${MOCK_ENV}/home/agentuser" \
    MATILLION_REGION="eu1" \
    ACCOUNT_ID="test-account-123" \
    AGENT_ID="test-agent-456" \
    FORCE_COLOR=0 \
    CLOUD_PROVIDER="AZURE" \
    AZURE_FEDERATED_TOKEN_FILE="${MOCK_ENV}/var/run/secrets/azure/tokens/azure-identity-token" \
    AZURE_CLIENT_ID="abcd1234-5678-90ab-cdef-1234567890ab" \
    AZURE_TENANT_ID="aaaa1111-2222-3333-4444-555566667777" \
    AZURE_AUTHORITY_HOST="" \
    bash "$IN_POD_CHECK" 2>&1
) || true
rm -rf "$MOCK_ENV"

assert_output_contains "$OUTPUT" \
    "Entra accepted the federated token" \
    "Azure WI no authority host → default authority, PASS"

# --- Test: Azure WI, Entra denies the token (HTTP 400 AADSTS70021) → FAIL ---
MOCK_ENV=$(setup_inpod_mock_env)
write_fake_jwt "${MOCK_ENV}/var/run/secrets/azure/tokens/azure-identity-token" "system:serviceaccount:matillion:matillion-runner-sa"
write_mock_token_curl "$MOCK_ENV" "login.microsoftonline.com/aaaa1111-2222-3333-4444-555566667777/oauth2/v2.0/token" 400 \
    '{"error":"invalid_client","error_description":"AADSTS70021: No matching federated identity record found for presented assertion subject '"'"'SUBJECT-SHOULD-NOT-APPEAR'"'"'.","error_codes":[70021]}'

OUTPUT=$(
    PATH="${MOCK_ENV}/bin:/usr/bin:/bin" \
    TMPDIR="${MOCK_ENV}/tmp" \
    HOME="${MOCK_ENV}/home/agentuser" \
    MTLN_EMERALD_WORKING_DIR="${MOCK_ENV}/home/agentuser" \
    MATILLION_REGION="eu1" \
    ACCOUNT_ID="test-account-123" \
    AGENT_ID="test-agent-456" \
    FORCE_COLOR=0 \
    CLOUD_PROVIDER="AZURE" \
    AZURE_FEDERATED_TOKEN_FILE="${MOCK_ENV}/var/run/secrets/azure/tokens/azure-identity-token" \
    AZURE_CLIENT_ID="abcd1234-5678-90ab-cdef-1234567890ab" \
    AZURE_TENANT_ID="aaaa1111-2222-3333-4444-555566667777" \
    AZURE_AUTHORITY_HOST="https://login.microsoftonline.com/" \
    bash "$IN_POD_CHECK" 2>&1
) || true
rm -rf "$MOCK_ENV"

assert_output_contains "$OUTPUT" \
    "refused the federated token (HTTP 400 AADSTS70021)" \
    "Azure WI Entra 400 → FAIL with the AADSTS code"

assert_output_contains "$OUTPUT" \
    "system:serviceaccount:matillion:matillion-runner-sa" \
    "Azure WI Entra 400 → names the subject from the token"

assert_output_contains "$OUTPUT" \
    "abcd1234-5678-90ab-cdef-1234567890ab" \
    "Azure WI Entra 400 → names the client ID"

assert_output_contains "$OUTPUT" \
    "RESULT: FAIL" \
    "Azure WI Entra 400 → overall FAIL"

assert_output_not_contains "$OUTPUT" \
    "SUBJECT-SHOULD-NOT-APPEAR" \
    "Azure WI Entra 400 → error_description not printed"

assert_output_not_contains "$OUTPUT" \
    "FAKE-SIGNATURE" \
    "Azure WI Entra 400 → token not printed"

assert_output_not_contains "$OUTPUT" \
    "TOKEN-ON-ARGV" \
    "Azure WI Entra 400 → token not on the curl command line"

# --- Test: Azure WI, Entra unreachable (HTTP 000) → WARN ---
MOCK_ENV=$(setup_inpod_mock_env)
write_fake_jwt "${MOCK_ENV}/var/run/secrets/azure/tokens/azure-identity-token" "system:serviceaccount:matillion:matillion-runner-sa"
write_mock_token_curl "$MOCK_ENV" "login.microsoftonline.com/aaaa1111-2222-3333-4444-555566667777/oauth2/v2.0/token" 000

OUTPUT=$(
    PATH="${MOCK_ENV}/bin:/usr/bin:/bin" \
    TMPDIR="${MOCK_ENV}/tmp" \
    HOME="${MOCK_ENV}/home/agentuser" \
    MTLN_EMERALD_WORKING_DIR="${MOCK_ENV}/home/agentuser" \
    MATILLION_REGION="eu1" \
    ACCOUNT_ID="test-account-123" \
    AGENT_ID="test-agent-456" \
    FORCE_COLOR=0 \
    CLOUD_PROVIDER="AZURE" \
    AZURE_FEDERATED_TOKEN_FILE="${MOCK_ENV}/var/run/secrets/azure/tokens/azure-identity-token" \
    AZURE_CLIENT_ID="abcd1234-5678-90ab-cdef-1234567890ab" \
    AZURE_TENANT_ID="aaaa1111-2222-3333-4444-555566667777" \
    AZURE_AUTHORITY_HOST="https://login.microsoftonline.com/" \
    bash "$IN_POD_CHECK" 2>&1
) || true
rm -rf "$MOCK_ENV"

assert_output_contains "$OUTPUT" \
    "\[WARN\] Microsoft Entra not reachable" \
    "Azure WI Entra unreachable → WARN"

assert_output_not_contains "$OUTPUT" \
    "refused the federated token" \
    "Azure WI Entra unreachable → no FAIL from the exchange"

# --- Test: Azure WI with wget only, Entra refuses the token → FAIL ---
MOCK_ENV=$(setup_inpod_mock_env)
write_fake_jwt "${MOCK_ENV}/var/run/secrets/azure/tokens/azure-identity-token" "system:serviceaccount:matillion:matillion-runner-sa"
write_path_without_curl_or_wget "$MOCK_ENV"
write_mock_token_wget "$MOCK_ENV"

OUTPUT=$(
    PATH="${MOCK_ENV}/bin:${MOCK_ENV}/nocurl" \
    TMPDIR="${MOCK_ENV}/tmp" \
    HOME="${MOCK_ENV}/home/agentuser" \
    MTLN_EMERALD_WORKING_DIR="${MOCK_ENV}/home/agentuser" \
    MATILLION_REGION="eu1" \
    ACCOUNT_ID="test-account-123" \
    AGENT_ID="test-agent-456" \
    FORCE_COLOR=0 \
    CLOUD_PROVIDER="AZURE" \
    AZURE_FEDERATED_TOKEN_FILE="${MOCK_ENV}/var/run/secrets/azure/tokens/azure-identity-token" \
    AZURE_CLIENT_ID="abcd1234-5678-90ab-cdef-1234567890ab" \
    AZURE_TENANT_ID="aaaa1111-2222-3333-4444-555566667777" \
    AZURE_AUTHORITY_HOST="https://login.microsoftonline.com/" \
    bash "$IN_POD_CHECK" 2>&1
) || true
LEFTOVER_BODY_FILES=$(find "${MOCK_ENV}/tmp" -name 'mtln-check.*' | wc -l | tr -d ' ')
rm -rf "$MOCK_ENV"

assert_output_contains "$OUTPUT" \
    "refused the federated token (HTTP non-200 (wget))" \
    "Azure WI wget only, token refused → FAIL"

assert_output_not_contains "$OUTPUT" \
    "TOKEN-ON-ARGV\|TOKEN-NOT-SENT-FROM-FILE\|FAKE-SIGNATURE" \
    "Azure WI wget only → token posted from the body file, not argv"

assert_output_contains "body files left: ${LEFTOVER_BODY_FILES}" \
    "body files left: 0$" \
    "Azure WI wget only → body file removed"

# --- Test: Azure WI with neither curl nor wget → WARN ---
MOCK_ENV=$(setup_inpod_mock_env)
write_fake_jwt "${MOCK_ENV}/var/run/secrets/azure/tokens/azure-identity-token" "system:serviceaccount:matillion:matillion-runner-sa"
write_path_without_curl_or_wget "$MOCK_ENV"

OUTPUT=$(
    PATH="${MOCK_ENV}/bin:${MOCK_ENV}/nocurl" \
    TMPDIR="${MOCK_ENV}/tmp" \
    HOME="${MOCK_ENV}/home/agentuser" \
    MTLN_EMERALD_WORKING_DIR="${MOCK_ENV}/home/agentuser" \
    MATILLION_REGION="eu1" \
    ACCOUNT_ID="test-account-123" \
    AGENT_ID="test-agent-456" \
    FORCE_COLOR=0 \
    CLOUD_PROVIDER="AZURE" \
    AZURE_FEDERATED_TOKEN_FILE="${MOCK_ENV}/var/run/secrets/azure/tokens/azure-identity-token" \
    AZURE_CLIENT_ID="abcd1234-5678-90ab-cdef-1234567890ab" \
    AZURE_TENANT_ID="aaaa1111-2222-3333-4444-555566667777" \
    AZURE_AUTHORITY_HOST="https://login.microsoftonline.com/" \
    bash "$IN_POD_CHECK" 2>&1
) || true
rm -rf "$MOCK_ENV"

assert_output_contains "$OUTPUT" \
    "\[WARN\] Azure: no curl or wget" \
    "Azure WI no curl or wget → WARN"

# --- Test: Azure WI token missing → FAIL ---
MOCK_ENV=$(setup_inpod_mock_env)

OUTPUT=$(
    PATH="${MOCK_ENV}/bin:/usr/bin:/bin" \
    TMPDIR="${MOCK_ENV}/tmp" \
    HOME="${MOCK_ENV}/home/agentuser" \
    MTLN_EMERALD_WORKING_DIR="${MOCK_ENV}/home/agentuser" \
    MATILLION_REGION="eu1" \
    ACCOUNT_ID="test-account-123" \
    AGENT_ID="test-agent-456" \
    FORCE_COLOR=0 \
    CLOUD_PROVIDER="AZURE" \
    AZURE_FEDERATED_TOKEN_FILE="/nonexistent/azure/token" \
    AZURE_CLIENT_ID="abcd1234-5678-90ab-cdef-1234567890ab" \
    AZURE_TENANT_ID="aaaa1111-2222-3333-4444-555566667777" \
    bash "$IN_POD_CHECK" 2>&1
) || true
rm -rf "$MOCK_ENV"

assert_output_contains "$OUTPUT" \
    "federated token file not found\|WI.*token file not found\|token file.*not found" \
    "Azure WI token missing → FAIL"

# --- Test: Azure WI partial (missing TENANT_ID) → WARN ---
MOCK_ENV=$(setup_inpod_mock_env)
mkdir -p "${MOCK_ENV}/var/run/secrets/azure/tokens"
echo "fake-azure-token" > "${MOCK_ENV}/var/run/secrets/azure/tokens/azure-identity-token"
AZ_TOKEN_PATH="${MOCK_ENV}/var/run/secrets/azure/tokens/azure-identity-token"

OUTPUT=$(
    PATH="${MOCK_ENV}/bin:/usr/bin:/bin" \
    TMPDIR="${MOCK_ENV}/tmp" \
    HOME="${MOCK_ENV}/home/agentuser" \
    MTLN_EMERALD_WORKING_DIR="${MOCK_ENV}/home/agentuser" \
    MATILLION_REGION="eu1" \
    ACCOUNT_ID="test-account-123" \
    AGENT_ID="test-agent-456" \
    FORCE_COLOR=0 \
    CLOUD_PROVIDER="AZURE" \
    AZURE_FEDERATED_TOKEN_FILE="${AZ_TOKEN_PATH}" \
    AZURE_CLIENT_ID="abcd1234-5678-90ab-cdef-1234567890ab" \
    bash "$IN_POD_CHECK" 2>&1
) || true
rm -rf "$MOCK_ENV"

assert_output_contains "$OUTPUT" \
    "incomplete\|partial\|AZURE_TENANT_ID.*NOT SET\|missing.*env" \
    "Azure WI partial (missing TENANT_ID) → WARN"

# --- Test: Azure SP → PASS ---
MOCK_ENV=$(setup_inpod_mock_env)

OUTPUT=$(
    PATH="${MOCK_ENV}/bin:/usr/bin:/bin" \
    TMPDIR="${MOCK_ENV}/tmp" \
    HOME="${MOCK_ENV}/home/agentuser" \
    MTLN_EMERALD_WORKING_DIR="${MOCK_ENV}/home/agentuser" \
    MATILLION_REGION="eu1" \
    ACCOUNT_ID="test-account-123" \
    AGENT_ID="test-agent-456" \
    FORCE_COLOR=0 \
    CLOUD_PROVIDER="AZURE" \
    AZURE_CLIENT_ID="abcd1234-5678-90ab-cdef-1234567890ab" \
    AZURE_CLIENT_SECRET="super-secret-value" \
    AZURE_TENANT_ID="aaaa1111-2222-3333-4444-555566667777" \
    bash "$IN_POD_CHECK" 2>&1
) || true
rm -rf "$MOCK_ENV"

assert_output_contains "$OUTPUT" \
    "Service Principal credentials present" \
    "Azure SP → PASS"

# --- Test: Azure no creds → WARN ---
MOCK_ENV=$(setup_inpod_mock_env)

OUTPUT=$(
    PATH="${MOCK_ENV}/bin:/usr/bin:/bin" \
    TMPDIR="${MOCK_ENV}/tmp" \
    HOME="${MOCK_ENV}/home/agentuser" \
    MTLN_EMERALD_WORKING_DIR="${MOCK_ENV}/home/agentuser" \
    MATILLION_REGION="eu1" \
    ACCOUNT_ID="test-account-123" \
    AGENT_ID="test-agent-456" \
    FORCE_COLOR=0 \
    CLOUD_PROVIDER="AZURE" \
    bash "$IN_POD_CHECK" 2>&1
) || true
rm -rf "$MOCK_ENV"

assert_output_contains "$OUTPUT" \
    "no Workload Identity token and no SP credentials" \
    "Azure no creds → WARN"

echo ""
echo "  --- In-Pod: GCP Tests ---"

# --- Test: GCP metadata token 200 → PASS ---
MOCK_ENV=$(setup_inpod_mock_env)
write_mock_gcp_curl "$MOCK_ENV" 200

OUTPUT=$(
    PATH="${MOCK_ENV}/bin:/usr/bin:/bin" \
    TMPDIR="${MOCK_ENV}/tmp" \
    HOME="${MOCK_ENV}/home/agentuser" \
    MTLN_EMERALD_WORKING_DIR="${MOCK_ENV}/home/agentuser" \
    MATILLION_REGION="eu1" \
    ACCOUNT_ID="test-account-123" \
    AGENT_ID="test-agent-456" \
    FORCE_COLOR=0 \
    CLOUD_PROVIDER="GCP" \
    bash "$IN_POD_CHECK" 2>&1
) || true
rm -rf "$MOCK_ENV"

assert_output_contains "$OUTPUT" \
    "issued an access token (HTTP 200)" \
    "GCP token 200 → PASS"

assert_output_contains "$OUTPUT" \
    "matillion-runner@test-project.iam.gserviceaccount.com" \
    "GCP token 200 → /email reported"

assert_output_not_contains "$OUTPUT" \
    "FAKE-ACCESS-TOKEN" \
    "GCP token 200 → token body not printed"

assert_output_not_contains "$OUTPUT" \
    "skipping credential validation" \
    "GCP token 200 → credentials validated, not skipped"

# --- Test: GCP token 200 for the Workload Identity pool identity → FAIL (DPC-63742) ---
# Node identity on a GKE_METADATA node pool: the token is issued, but for
# <project>.svc.id.goog, which has no roles, so every API call returns 403.
MOCK_ENV=$(setup_inpod_mock_env)
write_mock_gcp_curl "$MOCK_ENV" 200 "test-project.svc.id.goog"

OUTPUT=$(
    PATH="${MOCK_ENV}/bin:/usr/bin:/bin" \
    TMPDIR="${MOCK_ENV}/tmp" \
    HOME="${MOCK_ENV}/home/agentuser" \
    MTLN_EMERALD_WORKING_DIR="${MOCK_ENV}/home/agentuser" \
    MATILLION_REGION="eu1" \
    ACCOUNT_ID="test-account-123" \
    AGENT_ID="test-agent-456" \
    FORCE_COLOR=0 \
    CLOUD_PROVIDER="GCP" \
    bash "$IN_POD_CHECK" 2>&1
) || true
rm -rf "$MOCK_ENV"

assert_output_contains "$OUTPUT" \
    "the pod has the Workload Identity pool identity (test-project.svc.id.goog)" \
    "GCP token 200 for svc.id.goog → FAIL, not PASS"

assert_output_not_contains "$OUTPUT" \
    "issued an access token (HTTP 200)" \
    "GCP token 200 for svc.id.goog → no false PASS"

assert_output_contains "$OUTPUT" \
    "Node identity requirements" \
    "GCP token 200 for svc.id.goog → points to the node identity requirements"

assert_output_contains "$OUTPUT" \
    "RESULT: FAIL" \
    "GCP token 200 for svc.id.goog → overall FAIL"

assert_output_not_contains "$OUTPUT" \
    "FAKE-ACCESS-TOKEN" \
    "GCP token 200 for svc.id.goog → token body not printed"

# --- Test: GCP metadata token 403 → FAIL ---
MOCK_ENV=$(setup_inpod_mock_env)
write_mock_gcp_curl "$MOCK_ENV" 403

OUTPUT=$(
    PATH="${MOCK_ENV}/bin:/usr/bin:/bin" \
    TMPDIR="${MOCK_ENV}/tmp" \
    HOME="${MOCK_ENV}/home/agentuser" \
    MTLN_EMERALD_WORKING_DIR="${MOCK_ENV}/home/agentuser" \
    MATILLION_REGION="eu1" \
    ACCOUNT_ID="test-account-123" \
    AGENT_ID="test-agent-456" \
    FORCE_COLOR=0 \
    CLOUD_PROVIDER="GCP" \
    bash "$IN_POD_CHECK" 2>&1
) || true
rm -rf "$MOCK_ENV"

assert_output_contains "$OUTPUT" \
    "did not issue an access token (HTTP 403)" \
    "GCP token 403 → FAIL"

assert_output_contains "$OUTPUT" \
    "roles/iam.workloadIdentityUser" \
    "GCP token 403 → names the workloadIdentityUser binding"

assert_output_contains "$OUTPUT" \
    "RESULT: FAIL" \
    "GCP token 403 → overall FAIL"

assert_output_not_contains "$OUTPUT" \
    "FAKE-ACCESS-TOKEN" \
    "GCP token 403 → token body not printed"

# --- Test: GCP with wget only, token refused → FAIL ---
MOCK_ENV=$(setup_inpod_mock_env)
write_path_without_curl_or_wget "$MOCK_ENV"
cat > "${MOCK_ENV}/bin/wget" <<'WGETEOF'
#!/usr/bin/env bash
url="${*: -1}"
case "$url" in
    */email) echo "matillion-runner@test-project.iam.gserviceaccount.com"; exit 0 ;;
    */token) exit 8 ;;
esac
exit 0
WGETEOF
chmod +x "${MOCK_ENV}/bin/wget"

OUTPUT=$(
    PATH="${MOCK_ENV}/bin:${MOCK_ENV}/nocurl" \
    TMPDIR="${MOCK_ENV}/tmp" \
    HOME="${MOCK_ENV}/home/agentuser" \
    MTLN_EMERALD_WORKING_DIR="${MOCK_ENV}/home/agentuser" \
    MATILLION_REGION="eu1" \
    ACCOUNT_ID="test-account-123" \
    AGENT_ID="test-agent-456" \
    FORCE_COLOR=0 \
    CLOUD_PROVIDER="GCP" \
    bash "$IN_POD_CHECK" 2>&1
) || true
rm -rf "$MOCK_ENV"

assert_output_contains "$OUTPUT" \
    "did not issue an access token" \
    "GCP wget only, token refused → FAIL"

# --- Test: GCP with wget only, token issued for svc.id.goog → FAIL (DPC-63742) ---
MOCK_ENV=$(setup_inpod_mock_env)
write_path_without_curl_or_wget "$MOCK_ENV"
cat > "${MOCK_ENV}/bin/wget" <<'WGETEOF'
#!/usr/bin/env bash
url="${*: -1}"
case "$url" in
    */email) echo "test-project.svc.id.goog"; exit 0 ;;
    */token) exit 0 ;;
esac
exit 0
WGETEOF
chmod +x "${MOCK_ENV}/bin/wget"

OUTPUT=$(
    PATH="${MOCK_ENV}/bin:${MOCK_ENV}/nocurl" \
    TMPDIR="${MOCK_ENV}/tmp" \
    HOME="${MOCK_ENV}/home/agentuser" \
    MTLN_EMERALD_WORKING_DIR="${MOCK_ENV}/home/agentuser" \
    MATILLION_REGION="eu1" \
    ACCOUNT_ID="test-account-123" \
    AGENT_ID="test-agent-456" \
    FORCE_COLOR=0 \
    CLOUD_PROVIDER="GCP" \
    bash "$IN_POD_CHECK" 2>&1
) || true
rm -rf "$MOCK_ENV"

assert_output_contains "$OUTPUT" \
    "the pod has the Workload Identity pool identity (test-project.svc.id.goog)" \
    "GCP wget only, token for svc.id.goog → FAIL, not PASS"

assert_output_not_contains "$OUTPUT" \
    "issued an access token (HTTP 200)" \
    "GCP wget only, token for svc.id.goog → no false PASS"

# --- Test: GCP with neither curl nor wget → WARN ---
MOCK_ENV=$(setup_inpod_mock_env)
write_path_without_curl_or_wget "$MOCK_ENV"

OUTPUT=$(
    PATH="${MOCK_ENV}/bin:${MOCK_ENV}/nocurl" \
    TMPDIR="${MOCK_ENV}/tmp" \
    HOME="${MOCK_ENV}/home/agentuser" \
    MTLN_EMERALD_WORKING_DIR="${MOCK_ENV}/home/agentuser" \
    MATILLION_REGION="eu1" \
    ACCOUNT_ID="test-account-123" \
    AGENT_ID="test-agent-456" \
    FORCE_COLOR=0 \
    CLOUD_PROVIDER="GCP" \
    bash "$IN_POD_CHECK" 2>&1
) || true
rm -rf "$MOCK_ENV"

assert_output_contains "$OUTPUT" \
    "no curl or wget available" \
    "GCP no curl or wget → WARN message"

assert_output_contains "$OUTPUT" \
    "\[WARN\] GCP: no curl or wget" \
    "GCP no curl or wget → reported as WARN"

assert_output_not_contains "$OUTPUT" \
    "issued an access token" \
    "GCP no curl or wget → no token result"

echo ""
echo "  --- In-Pod: Other ---"

# --- Test: CLOUD_PROVIDER not set → WARN ---
MOCK_ENV=$(setup_inpod_mock_env)

OUTPUT=$(
    PATH="${MOCK_ENV}/bin:/usr/bin:/bin" \
    TMPDIR="${MOCK_ENV}/tmp" \
    HOME="${MOCK_ENV}/home/agentuser" \
    MTLN_EMERALD_WORKING_DIR="${MOCK_ENV}/home/agentuser" \
    MATILLION_REGION="eu1" \
    ACCOUNT_ID="test-account-123" \
    AGENT_ID="test-agent-456" \
    FORCE_COLOR=0 \
    bash "$IN_POD_CHECK" 2>&1
) || true
rm -rf "$MOCK_ENV"

assert_output_contains "$OUTPUT" \
    "CLOUD_PROVIDER not set" \
    "CLOUD_PROVIDER not set → WARN"

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
echo ""
echo "=== Results: ${PASS} passed, ${FAIL} failed ==="

if [[ $FAIL -gt 0 ]]; then
    exit 1
fi
exit 0
