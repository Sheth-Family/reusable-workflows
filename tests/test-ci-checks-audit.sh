#!/usr/bin/env bash
set -euo pipefail

# Unit tests for the inline "Dependency audit (high and critical)" script inside
# .github/workflows/ci-checks.yml. Extracts the exact `run:` block using Python
# stdlib so no third-party YAML dependency is required.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORKFLOW_FILE="${REPO_ROOT}/.github/workflows/ci-checks.yml"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

AUDIT_SCRIPT="${TMP_DIR}/audit.sh"
FAKE_BIN="${TMP_DIR}/bin"
mkdir -p "$FAKE_BIN"

python3 - "$WORKFLOW_FILE" "$AUDIT_SCRIPT" <<'PY'
import sys

wf_path, out_path = sys.argv[1], sys.argv[2]
with open(wf_path, "r", encoding="utf-8") as f:
    lines = f.read().splitlines()

step_idx = None
for i, line in enumerate(lines):
    if line.strip() == "- name: Dependency audit (high and critical)":
        step_idx = i
        break
if step_idx is None:
    raise SystemExit("Could not find 'Dependency audit (high and critical)' step")

run_idx = None
run_indent = None
for i in range(step_idx + 1, len(lines)):
    stripped = lines[i].lstrip()
    if stripped.startswith("- name:") or stripped.startswith("- uses:"):
        break
    if stripped == "run: |":
        run_idx = i
        run_indent = len(lines[i]) - len(stripped)
        break
if run_idx is None:
    raise SystemExit("Could not find 'run: |' block for audit step")

block_indent = None
script_lines = []
for line in lines[run_idx + 1:]:
    if line.strip() == "":
        script_lines.append("")
        continue
    indent = len(line) - len(line.lstrip())
    if indent <= run_indent:
        break
    if block_indent is None:
        block_indent = indent
    script_lines.append(line[block_indent:])

with open(out_path, "w", encoding="utf-8") as f:
    f.write("\n".join(script_lines).rstrip() + "\n")
PY

cat > "${FAKE_BIN}/npm" <<'EOF'
#!/usr/bin/env bash
if [ -n "${FAKE_AUDIT_OUTPUT_FILE:-}" ]; then
  cat "$FAKE_AUDIT_OUTPUT_FILE"
fi
exit "${FAKE_AUDIT_EXIT:-0}"
EOF
chmod +x "${FAKE_BIN}/npm"

cat > "${FAKE_BIN}/pnpm" <<'EOF'
#!/usr/bin/env bash
if [ -n "${FAKE_AUDIT_OUTPUT_FILE:-}" ]; then
  cat "$FAKE_AUDIT_OUTPUT_FILE"
fi
exit "${FAKE_AUDIT_EXIT:-0}"
EOF
chmod +x "${FAKE_BIN}/pnpm"

PASS=0
FAIL=0

run_case() {
  local name="$1"
  local pm="$2"
  local allowlist="$3"
  local payload="$4"
  local expected_rc="$5"
  local must_contain="${6:-}"
  local must_not_contain="${7:-}"

  local payload_file="${TMP_DIR}/payload.json"
  local out_file="${TMP_DIR}/out.txt"
  printf '%s' "$payload" > "$payload_file"

  set +e
  PATH="${FAKE_BIN}:${PATH}" \
    PM="$pm" \
    AUDIT_ALLOWLIST="$allowlist" \
    FAKE_AUDIT_OUTPUT_FILE="$payload_file" \
    FAKE_AUDIT_EXIT=0 \
    bash "$AUDIT_SCRIPT" > "$out_file" 2>&1
  local rc=$?
  set -e

  local ok=1
  if [ "$rc" -ne "$expected_rc" ]; then
    echo "FAIL [$name]: expected exit $expected_rc, got $rc"
    ok=0
  fi
  if [ -n "$must_contain" ] && ! grep -qF -- "$must_contain" "$out_file"; then
    echo "FAIL [$name]: expected output to contain: $must_contain"
    ok=0
  fi
  if [ -n "$must_not_contain" ] && grep -qF -- "$must_not_contain" "$out_file"; then
    echo "FAIL [$name]: expected output NOT to contain: $must_not_contain"
    ok=0
  fi

  if [ "$ok" -eq 1 ]; then
    echo "PASS [$name]"
    PASS=$((PASS + 1))
  else
    echo "--- output ---"
    cat "$out_file"
    echo "--------------"
    FAIL=$((FAIL + 1))
  fi
}

# 1. Clean report, empty allowlist (npm)
run_case "npm-clean-empty-allowlist" "npm" "" \
  '{"metadata":{"vulnerabilities":{"low":0,"moderate":0,"high":0,"critical":0}}}' \
  0 "No high/critical vulnerabilities found." "::warning::"

# 2. Clean report, stale allowlist entry (npm)
run_case "npm-clean-stale-allowlist" "npm" "GHSA-1111-2222-3333" \
  '{"metadata":{"vulnerabilities":{"low":0,"moderate":0,"high":0,"critical":0}}}' \
  0 "::warning::Stale audit-allowlist entries"

# 3. High GHSA, empty allowlist (npm)
run_case "npm-high-ghsa-unallowed" "npm" "" \
  '{"metadata":{"vulnerabilities":{"high":1,"critical":0}},"vulnerabilities":{"braces":{"severity":"high","via":[{"severity":"high","url":"https://github.com/advisories/GHSA-vfj7-8cjw-p6xm","title":"braces DoS"}]}}}' \
  1 "GHSA-vfj7-8cjw-p6xm"

# 4. High GHSA matching allowlist (npm)
run_case "npm-high-ghsa-allowlisted" "npm" "GHSA-vfj7-8cjw-p6xm" \
  '{"metadata":{"vulnerabilities":{"high":1,"critical":0}},"vulnerabilities":{"braces":{"severity":"high","via":[{"severity":"high","url":"https://github.com/advisories/GHSA-vfj7-8cjw-p6xm","title":"braces DoS"}]}}}' \
  0 "::notice::Allowlisted advisories present" "::warning::"

# 5. High GHSA matching allowlist + extra stale allowlist entry (npm)
run_case "npm-high-ghsa-allowlisted-plus-stale" "npm" "GHSA-vfj7-8cjw-p6xm, GHSA-9999-8888-7777" \
  '{"metadata":{"vulnerabilities":{"high":1,"critical":0}},"vulnerabilities":{"braces":{"severity":"high","via":[{"severity":"high","url":"https://github.com/advisories/GHSA-vfj7-8cjw-p6xm","title":"braces DoS"}]}}}' \
  0 "::warning::Stale audit-allowlist entries"

# 6. Two high/critical GHSAs, only one allowlisted (npm)
run_case "npm-two-ghsa-one-unallowed" "npm" "GHSA-vfj7-8cjw-p6xm" \
  '{"metadata":{"vulnerabilities":{"high":1,"critical":1}},"vulnerabilities":{"a":{"severity":"high","via":[{"severity":"high","url":"https://github.com/advisories/GHSA-vfj7-8cjw-p6xm","title":"braces"}]},"b":{"severity":"critical","via":[{"severity":"critical","url":"https://github.com/advisories/GHSA-aaaa-bbbb-cccc","title":"rce"}]}}}' \
  1 "GHSA-aaaa-bbbb-cccc"

# 7. Non-GHSA high/critical advisory fails closed (npm)
run_case "npm-non-ghsa-fails-closed" "npm" "GHSA-vfj7-8cjw-p6xm" \
  '{"metadata":{"vulnerabilities":{"high":1,"critical":0}},"vulnerabilities":{"x":{"severity":"high","via":[{"severity":"high","url":"https://example.com/adv/1","title":"external high vuln"}]}}}' \
  1 "without a GHSA advisory URL cannot be allowlisted"

# 8a. Empty output fails closed (npm)
run_case "npm-empty-output-fails-closed" "npm" "" "" 1 "produced empty output"

# 8b. Error JSON fails closed (npm)
run_case "npm-error-json-fails-closed" "npm" "" '{"error":{"code":"ENOAUDIT","summary":"bad"}}' 1 "returned an error or unexpected JSON payload"

# 9. Clean report (pnpm)
run_case "pnpm-clean-empty-allowlist" "pnpm" "" \
  '{"advisories":{},"metadata":{"vulnerabilities":{"low":0,"moderate":0,"high":0,"critical":0}}}' \
  0 "No high/critical vulnerabilities found." "::warning::"

# 10. High GHSA unallowed (pnpm .advisories shape)
run_case "pnpm-high-ghsa-unallowed" "pnpm" "" \
  '{"advisories":{"12345":{"severity":"high","title":"braces DoS","url":"https://github.com/advisories/GHSA-vfj7-8cjw-p6xm"}},"metadata":{"vulnerabilities":{"low":0,"moderate":0,"high":1,"critical":0}}}' \
  1 "GHSA-vfj7-8cjw-p6xm"

# 11. High GHSA allowlisted (pnpm .advisories shape)
run_case "pnpm-high-ghsa-allowlisted" "pnpm" "GHSA-vfj7-8cjw-p6xm" \
  '{"advisories":{"12345":{"severity":"high","title":"braces DoS","url":"https://github.com/advisories/GHSA-vfj7-8cjw-p6xm"}},"metadata":{"vulnerabilities":{"low":0,"moderate":0,"high":1,"critical":0}}}' \
  0 "::notice::Allowlisted advisories present" "::warning::"

echo ""
echo "Summary: ${PASS} passed, ${FAIL} failed"
if [ "$FAIL" -ne 0 ]; then
  exit 1
fi
