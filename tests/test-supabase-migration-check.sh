#!/usr/bin/env bash
set -euo pipefail

# Unit tests for the inline Python validator inside
# .github/workflows/supabase-migration-check.yml.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORKFLOW_FILE="${REPO_ROOT}/.github/workflows/supabase-migration-check.yml"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

CHECK_PY="${TMP_DIR}/check_migrations.py"

python3 - "$WORKFLOW_FILE" "$CHECK_PY" <<'PY'
import sys

wf_path, out_path = sys.argv[1], sys.argv[2]
with open(wf_path, "r", encoding="utf-8") as f:
    lines = f.read().splitlines()

start = None
for i, line in enumerate(lines):
    if line.strip() == "python3 - <<'PY'":
        start = i + 1
        break
if start is None:
    raise SystemExit("Could not find python3 heredoc in supabase-migration-check.yml")

body = []
base_indent = None
for line in lines[start:]:
    if line.strip() == "PY":
        break
    if line.strip() == "":
        body.append("")
        continue
    indent = len(line) - len(line.lstrip())
    if base_indent is None:
        base_indent = indent
    body.append(line[base_indent:])

with open(out_path, "w", encoding="utf-8") as f:
    f.write("\n".join(body).rstrip() + "\n")
PY

PASS=0
FAIL=0

init_repo() {
  local dir="$1"
  mkdir -p "$dir/supabase/migrations"
  git -C "$dir" init -q -b main
  git -C "$dir" config user.email "test@example.com"
  git -C "$dir" config user.name "Test"
  cat > "$dir/supabase/migrations/20260101000000_init.sql" <<'SQL'
BEGIN;
CREATE TABLE users (id uuid PRIMARY KEY);
COMMIT;
SQL
  git -C "$dir" add .
  git -C "$dir" commit -q -m "init"
  git -C "$dir" update-ref refs/remotes/origin/main HEAD
  git -C "$dir" checkout -q -b feature
}

run_check() {
  local name="$1"
  local dir="$2"
  local expected_rc="$3"
  local must_contain="${4:-}"
  local allow_destructive="${5:-false}"
  local allow_modify="${6:-false}"
  local base_ref="${7:-main}"

  local out_file="${TMP_DIR}/${name}.out"
  set +e
  (
    cd "$dir"
    MIGRATIONS_DIR="supabase/migrations" \
    ALLOW_DESTRUCTIVE="$allow_destructive" \
    ALLOW_MODIFY_EXISTING="$allow_modify" \
    BASE_REF="$base_ref" \
    python3 "$CHECK_PY"
  ) > "$out_file" 2>&1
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

# 1. Valid new migration
R1="${TMP_DIR}/r1"
init_repo "$R1"
cat > "$R1/supabase/migrations/20260102000000_add_posts.sql" <<'SQL'
CREATE TABLE posts (id uuid PRIMARY KEY, user_id uuid);
SQL
git -C "$R1" add . && git -C "$R1" commit -q -m "add posts"
run_check "valid-migration" "$R1" 0 "passed."

# 2. Invalid filename
R2="${TMP_DIR}/r2"
init_repo "$R2"
echo "CREATE TABLE bad (id int);" > "$R2/supabase/migrations/add_bad.sql"
git -C "$R2" add . && git -C "$R2" commit -q -m "bad name"
run_check "invalid-filename" "$R2" 1 "invalid filename"

# 3. Duplicate timestamp prefix
R3="${TMP_DIR}/r3"
init_repo "$R3"
echo "CREATE TABLE dup (id int);" > "$R3/supabase/migrations/20260101000000_dup.sql"
git -C "$R3" add . && git -C "$R3" commit -q -m "dup ts"
run_check "duplicate-timestamp" "$R3" 1 "duplicate timestamp prefix"

# 4. Empty file
R4="${TMP_DIR}/r4"
init_repo "$R4"
printf '   \n' > "$R4/supabase/migrations/20260102000000_empty.sql"
git -C "$R4" add . && git -C "$R4" commit -q -m "empty"
run_check "empty-file" "$R4" 1 "migration file is empty"

# 5. Unbalanced BEGIN/COMMIT
R5="${TMP_DIR}/r5"
init_repo "$R5"
printf 'BEGIN;\nCREATE TABLE x (id int);\n' > "$R5/supabase/migrations/20260102000000_unbalanced.sql"
git -C "$R5" add . && git -C "$R5" commit -q -m "unbalanced"
run_check "unbalanced-tx" "$R5" 1 "unbalanced transaction statements"

# 6. Destructive DDL blocked
R6="${TMP_DIR}/r6"
init_repo "$R6"
echo "DROP TABLE old_table;" > "$R6/supabase/migrations/20260102000000_drop_old.sql"
git -C "$R6" add . && git -C "$R6" commit -q -m "drop old"
run_check "destructive-blocked" "$R6" 1 "destructive DDL detected (DROP TABLE)"

# 7. Destructive DDL allowed inline
R7="${TMP_DIR}/r7"
init_repo "$R7"
echo "DROP TABLE old_table; -- migration-check:allow-destructive" > "$R7/supabase/migrations/20260102000000_drop_old.sql"
git -C "$R7" add . && git -C "$R7" commit -q -m "drop old inline"
run_check "destructive-inline-allowed" "$R7" 0 "::warning::"

# 8. Destructive DDL allowed via input
run_check "destructive-input-allowed" "$R6" 0 "::warning::" "true" "false"

# 9. Modified existing migration blocked
R9="${TMP_DIR}/r9"
init_repo "$R9"
echo "-- edited" >> "$R9/supabase/migrations/20260101000000_init.sql"
git -C "$R9" add . && git -C "$R9" commit -q -m "edit init"
run_check "modify-existing-blocked" "$R9" 1 "pre-existing migration modified or deleted"

# 10. Modified existing migration allowed via input
run_check "modify-existing-allowed" "$R9" 0 "::warning::" "false" "true"

echo ""
echo "Summary: ${PASS} passed, ${FAIL} failed"
if [ "$FAIL" -ne 0 ]; then
  exit 1
fi
