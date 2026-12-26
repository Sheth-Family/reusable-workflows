#!/usr/bin/env bash
set -euo pipefail

# Unit tests for the inline pglast AST validator inside
# .github/workflows/supabase-migration-check.yml.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORKFLOW_FILE="${REPO_ROOT}/.github/workflows/supabase-migration-check.yml"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

CHECK_PY="${TMP_DIR}/check_migrations.py"

# Locate Python 3.12 (required for hash-pinned cp312 pglast wheel)
PY_BIN=""
for candidate in python3.12 python3; do
  if command -v "$candidate" >/dev/null 2>&1; then
    VER=$("$candidate" -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")')
    if [ "$VER" = "3.12" ]; then
      PY_BIN="$candidate"
      break
    fi
  fi
done
if [ -z "$PY_BIN" ]; then
  echo "Python 3.12 is required to run supabase-migration-check unit tests." >&2
  exit 1
fi

"$PY_BIN" -m venv "${TMP_DIR}/venv"
cat > "${TMP_DIR}/pglast-requirements.txt" <<'REQ'
pglast==8.9 \
  --hash=sha256:8e77490a0d9f589c35c7bd25318ed95ccb3c93aef5d362a5b82890f63284d440 \
  --hash=sha256:93be5cfea643e1fc40a7e0b2b98ed1d430fe6345e2a37d7c173e5d140a13f099 \
  --hash=sha256:42d951836469d9b521a35dec809dbfb368f4611b391b2cc845803d3f7b9edd7e
REQ
"${TMP_DIR}/venv/bin/pip" install --quiet --no-deps --only-binary=:all: --require-hashes -r "${TMP_DIR}/pglast-requirements.txt"

python3 - "$WORKFLOW_FILE" "$CHECK_PY" <<'PY'
import sys

wf_path, out_path = sys.argv[1], sys.argv[2]
with open(wf_path, "r", encoding="utf-8") as f:
    lines = f.read().splitlines()

start = None
for i, line in enumerate(lines):
    if "<<'PY'" in line and "PGLAST_PYTHON" in line:
        start = i + 1
        break
if start is None:
    raise SystemExit("Could not find pglast python heredoc in supabase-migration-check.yml")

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
    "${TMP_DIR}/venv/bin/python" "$CHECK_PY"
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
run_check "duplicate-timestamp" "$R3" 1 "duplicate migration prefix"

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

# 11. PL/pgSQL dollar-quoted trigger function (BEGIN ... END;) passes transaction check
R11="${TMP_DIR}/r11"
init_repo "$R11"
cat > "$R11/supabase/migrations/20260102000000_trigger.sql" <<'SQL'
CREATE OR REPLACE FUNCTION set_updated_at()
RETURNS TRIGGER AS $$
BEGIN
  NEW.updated_at = now();
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;
SQL
git -C "$R11" add . && git -C "$R11" commit -q -m "add trigger"
run_check "plpgsql-trigger-passes" "$R11" 0 "passed."

# 12. Comment sequence inside string literal does NOT hide destructive DDL
R12="${TMP_DIR}/r12"
init_repo "$R12"
cat > "$R12/supabase/migrations/20260102000000_str_bypass.sql" <<'SQL'
SELECT '--'; DROP TABLE users;
SQL
git -C "$R12" add . && git -C "$R12" commit -q -m "str bypass"
run_check "string-literal-no-bypass" "$R12" 1 "destructive DDL detected (DROP TABLE)"

# 13. Rename + edit triggers both immutability and destructive DDL checks
R13="${TMP_DIR}/r13"
init_repo "$R13"
git -C "$R13" mv supabase/migrations/20260101000000_init.sql supabase/migrations/20260102000000_renamed.sql
echo "DROP TABLE a;" >> "$R13/supabase/migrations/20260102000000_renamed.sql"
git -C "$R13" add . && git -C "$R13" commit -q -m "rename and drop"
run_check "rename-edit-blocked" "$R13" 1 "pre-existing migration modified or deleted"
run_check "rename-edit-destructive-caught" "$R13" 1 "destructive DDL detected (DROP TABLE)" "false" "true"

# 14. Multi-line destructive DDL is caught
R14="${TMP_DIR}/r14"
init_repo "$R14"
cat > "$R14/supabase/migrations/20260102000000_multiline_drop.sql" <<'SQL'
DROP
TABLE old_items;
SQL
git -C "$R14" add . && git -C "$R14" commit -q -m "multiline drop"
run_check "multiline-drop-blocked" "$R14" 1 "destructive DDL detected (DROP TABLE)"

# 15. Multi-line ALTER TABLE ... DROP CONSTRAINT is caught
R15="${TMP_DIR}/r15"
init_repo "$R15"
cat > "$R15/supabase/migrations/20260102000000_drop_constraint.sql" <<'SQL'
ALTER TABLE users
  DROP CONSTRAINT users_pkey;
SQL
git -C "$R15" add . && git -C "$R15" commit -q -m "drop constraint"
run_check "multiline-drop-constraint-blocked" "$R15" 1 "destructive DDL detected (DROP CONSTRAINT)"

# 16. Deleting all migrations (empty directory / removed dir) is caught on PR
R16="${TMP_DIR}/r16"
init_repo "$R16"
git -C "$R16" rm -q supabase/migrations/20260101000000_init.sql
git -C "$R16" commit -q -m "delete all migrations"
run_check "delete-all-migrations-blocked" "$R16" 1 "pre-existing migration modified or deleted"

# 17. BEGIN with comma-separated transaction modes balances properly with COMMIT
R17="${TMP_DIR}/r17"
init_repo "$R17"
cat > "$R17/supabase/migrations/20260102000000_serializable.sql" <<'SQL'
BEGIN ISOLATION LEVEL SERIALIZABLE, READ WRITE;
CREATE TABLE events (id uuid PRIMARY KEY);
COMMIT;
SQL
git -C "$R17" add . && git -C "$R17" commit -q -m "serializable tx"
run_check "begin-transaction-mode-passes" "$R17" 0 "passed."

# 18. Shorthand ALTER TABLE ... DROP <col> (without COLUMN keyword) is caught
R18="${TMP_DIR}/r18"
init_repo "$R18"
cat > "$R18/supabase/migrations/20260102000000_drop_col_short.sql" <<'SQL'
ALTER TABLE users DROP email;
SQL
git -C "$R18" add . && git -C "$R18" commit -q -m "drop col shorthand"
run_check "drop-col-shorthand-blocked" "$R18" 1 "destructive DDL detected (DROP COLUMN)"

# 19. Non-column ALTER TABLE ... ALTER COLUMN ... DROP DEFAULT/NOT NULL passes
R19="${TMP_DIR}/r19"
init_repo "$R19"
cat > "$R19/supabase/migrations/20260102000000_alter_drop_default.sql" <<'SQL'
ALTER TABLE users ALTER COLUMN email DROP DEFAULT, ALTER COLUMN email DROP NOT NULL;
SQL
git -C "$R19" add . && git -C "$R19" commit -q -m "alter drop default"
run_check "alter-drop-default-passes" "$R19" 0 "passed."

# 20. Apostrophe inside dollar-quoted string does NOT hide following DROP TABLE
R20="${TMP_DIR}/r20"
init_repo "$R20"
cat > "$R20/supabase/migrations/20260102000000_dollar_apostrophe.sql" <<'SQL'
SELECT $$it's a value$$; DROP TABLE users;
SQL
git -C "$R20" add . && git -C "$R20" commit -q -m "dollar apostrophe bypass"
run_check "dollar-quote-apostrophe-no-bypass" "$R20" 1 "destructive DDL detected (DROP TABLE)"

# 21. PostgreSQL E'...' backslash-escaped quote does NOT hide following DROP TABLE
R21="${TMP_DIR}/r21"
init_repo "$R21"
cat > "$R21/supabase/migrations/20260102000000_escape_str_quote.sql" <<'SQL'
SELECT E'it\'s a value'; DROP TABLE users;
SQL
git -C "$R21" add . && git -C "$R21" commit -q -m "escape string quote"
run_check "escape-string-quote-no-bypass" "$R21" 1 "destructive DDL detected (DROP TABLE)"

# 22. PostgreSQL E'...' doubled trailing backslash does NOT swallow closing quote
R22="${TMP_DIR}/r22"
init_repo "$R22"
cat > "$R22/supabase/migrations/20260102000000_escape_str_backslash.sql" <<'SQL'
SELECT E'foo\\'; DROP TABLE users;
SQL
git -C "$R22" add . && git -C "$R22" commit -q -m "escape string trailing backslash"
run_check "escape-string-backslash-no-bypass" "$R22" 1 "destructive DDL detected (DROP TABLE)"

# 23. Nested block comment containing apostrophe does NOT hide following DROP TABLE
R23="${TMP_DIR}/r23"
init_repo "$R23"
cat > "$R23/supabase/migrations/20260102000000_nested_comment.sql" <<'SQL'
/* outer /* inner */ it's still a comment */ DROP TABLE users;
SQL
git -C "$R23" add . && git -C "$R23" commit -q -m "nested block comment"
run_check "nested-block-comment-no-bypass" "$R23" 1 "destructive DDL detected (DROP TABLE)"

# 24. Quoted identifier containing apostrophe does NOT hide following DROP TABLE
R24="${TMP_DIR}/r24"
init_repo "$R24"
cat > "$R24/supabase/migrations/20260102000000_quoted_ident.sql" <<'SQL'
CREATE TABLE "it's_metadata" (id int); DROP TABLE users;
SQL
git -C "$R24" add . && git -C "$R24" commit -q -m "quoted ident apostrophe"
run_check "quoted-ident-apostrophe-no-bypass" "$R24" 1 "destructive DDL detected (DROP TABLE)"

# 25. Quoted identifier with escaped "" and apostrophe does NOT hide DROP TABLE
R25="${TMP_DIR}/r25"
init_repo "$R25"
cat > "$R25/supabase/migrations/20260102000000_quoted_ident_esc.sql" <<'SQL'
CREATE TABLE "a""it's" (id int); DROP TABLE users;
SQL
git -C "$R25" add . && git -C "$R25" commit -q -m "quoted ident escaped"
run_check "quoted-ident-escaped-no-bypass" "$R25" 1 "destructive DDL detected (DROP TABLE)"

# 26. Quoted identifier containing SQL keyword does NOT false-positive
R26="${TMP_DIR}/r26"
init_repo "$R26"
cat > "$R26/supabase/migrations/20260102000000_quoted_kw.sql" <<'SQL'
CREATE TABLE "drop table" (id int);
SQL
git -C "$R26" add . && git -C "$R26" commit -q -m "quoted keyword"
run_check "quoted-ident-keyword-passes" "$R26" 0 "passed."

# 27. Dollar sign inside identifier does NOT start a dollar-quoted string
R27="${TMP_DIR}/r27"
init_repo "$R27"
cat > "$R27/supabase/migrations/20260102000000_ident_dollar.sql" <<'SQL'
SELECT a$b$ FROM t; DROP TABLE users;
SQL
git -C "$R27" add . && git -C "$R27" commit -q -m "ident dollar"
run_check "ident-dollar-no-bypass" "$R27" 1 "destructive DDL detected (DROP TABLE)"

# 28. Shorthand ALTER TABLE "users" DROP "default" is caught (column named "default")
R28="${TMP_DIR}/r28"
init_repo "$R28"
cat > "$R28/supabase/migrations/20260102000000_drop_quoted_default.sql" <<'SQL'
ALTER TABLE "users" DROP "default";
SQL
git -C "$R28" add . && git -C "$R28" commit -q -m "drop quoted default col"
run_check "drop-quoted-default-col-blocked" "$R28" 1 "destructive DDL detected (DROP COLUMN)"

# 29. CREATE TRIGGER ... AFTER TRUNCATE passes (not an executable TRUNCATE)
R29="${TMP_DIR}/r29"
init_repo "$R29"
cat > "$R29/supabase/migrations/20260102000000_trigger_truncate.sql" <<'SQL'
CREATE TRIGGER audit_truncate AFTER TRUNCATE ON users FOR EACH STATEMENT EXECUTE FUNCTION audit_event();
SQL
git -C "$R29" add . && git -C "$R29" commit -q -m "trigger on truncate"
run_check "trigger-after-truncate-passes" "$R29" 0 "passed."

# 30. GRANT/REVOKE TRUNCATE passes (privilege DDL, not TRUNCATE statement)
R30="${TMP_DIR}/r30"
init_repo "$R30"
cat > "$R30/supabase/migrations/20260102000000_grant_revoke_truncate.sql" <<'SQL'
GRANT TRUNCATE ON users TO service_role;
REVOKE TRUNCATE ON users FROM anon;
SQL
git -C "$R30" add . && git -C "$R30" commit -q -m "grant revoke truncate"
run_check "grant-revoke-truncate-passes" "$R30" 0 "passed."

# 31. Executable TRUNCATE statements are blocked (direct, TABLE, ONLY, after ;)
R31="${TMP_DIR}/r31"
init_repo "$R31"
cat > "$R31/supabase/migrations/20260102000000_truncate_direct.sql" <<'SQL'
SELECT 1;
TRUNCATE ONLY users;
SQL
git -C "$R31" add . && git -C "$R31" commit -q -m "truncate only"
run_check "truncate-only-blocked" "$R31" 1 "destructive DDL detected (TRUNCATE)"

# 32. Executable TRUNCATE inside DO $$ BEGIN ... END; $$ is blocked
R32="${TMP_DIR}/r32"
init_repo "$R32"
cat > "$R32/supabase/migrations/20260102000000_truncate_do_block.sql" <<'SQL'
DO $$
BEGIN
  TRUNCATE TABLE users;
END;
$$;
SQL
git -C "$R32" add . && git -C "$R32" commit -q -m "truncate in do block"
run_check "truncate-do-block-blocked" "$R32" 1 "destructive DDL detected (TRUNCATE)"

# 33. Dollar-quoted data literal containing DDL text passes (not executable)
R33="${TMP_DIR}/r33"
init_repo "$R33"
cat > "$R33/supabase/migrations/20260102000000_dollar_data_literal.sql" <<'SQL'
INSERT INTO messages (body) VALUES ($$DROP TABLE users;$$);
SQL
git -C "$R33" add . && git -C "$R33" commit -q -m "dollar data literal"
run_check "dollar-quote-data-literal-passes" "$R33" 0 "passed."

# 34. Exemption comment inside dollar-quoted data literal cannot exempt top-level DDL
R34="${TMP_DIR}/r34"
init_repo "$R34"
cat > "$R34/supabase/migrations/20260102000000_dollar_comment_inject.sql" <<'SQL'
SELECT $$-- migration-check:allow-destructive$$; DROP TABLE users;
SQL
git -C "$R34" add . && git -C "$R34" commit -q -m "dollar allow comment inject"
run_check "dollar-quote-allow-comment-injection-blocked" "$R34" 1 "destructive DDL detected (DROP TABLE)"

# 35. In-body exemption comment on same line as opening/closing $$ cannot exempt top-level DDL
R35="${TMP_DIR}/r35"
init_repo "$R35"
cat > "$R35/supabase/migrations/20260102000000_proc_single_line_escape.sql" <<'SQL'
DO $$ -- migration-check:allow-destructive $$; DROP TABLE users;
SQL
git -C "$R35" add . && git -C "$R35" commit -q -m "proc body single line comment"
run_check "proc-body-single-line-comment-no-escape" "$R35" 1 "destructive DDL detected (DROP TABLE)"

# 36. Multi-line procedural body inline exemption works on strictly interior lines
R36="${TMP_DIR}/r36"
init_repo "$R36"
cat > "$R36/supabase/migrations/20260102000000_proc_multiline_allow.sql" <<'SQL'
DO $$
BEGIN
  TRUNCATE TABLE tmp_cache; -- migration-check:allow-destructive
END;
$$;
SQL
git -C "$R36" add . && git -C "$R36" commit -q -m "proc body multiline allow"
run_check "proc-body-multiline-allow-works" "$R36" 0 "::warning::"

# 37. Replacing an existing migration with a symlink is blocked (diff filter T + symlink check)
R37="${TMP_DIR}/r37"
init_repo "$R37"
echo "DROP TABLE users;" > "$R37/payload.sql"
rm "$R37/supabase/migrations/20260101000000_init.sql"
ln -s "../../payload.sql" "$R37/supabase/migrations/20260101000000_init.sql"
git -C "$R37" add -A && git -C "$R37" commit -q -m "replace migration with symlink"
run_check "symlink-replace-existing-blocked" "$R37" 1 "symlinks are not permitted"
run_check "symlink-replace-immutability-blocked" "$R37" 1 "pre-existing migration modified or deleted"

# 38. Adding a new migration as a symlink is blocked
R38="${TMP_DIR}/r38"
init_repo "$R38"
echo "DROP TABLE users;" > "$R38/payload.sql"
ln -s "../../payload.sql" "$R38/supabase/migrations/20260102000000_link.sql"
git -C "$R38" add -A && git -C "$R38" commit -q -m "add symlink migration"
run_check "symlink-new-migration-blocked" "$R38" 1 "symlinks are not permitted"

# 39. Single-quoted DO body containing DROP TABLE is blocked
R39="${TMP_DIR}/r39"
init_repo "$R39"
cat > "$R39/supabase/migrations/20260102000000_single_quoted_do.sql" <<'SQL'
DO 'BEGIN DROP TABLE users; END;';
SQL
git -C "$R39" add . && git -C "$R39" commit -q -m "single quoted do"
run_check "single-quoted-do-body-blocked" "$R39" 1 "destructive DDL detected (DROP TABLE)"

# 40. SQL-standard BEGIN ATOMIC ... END function passes transaction check
R40="${TMP_DIR}/r40"
init_repo "$R40"
cat > "$R40/supabase/migrations/20260102000000_begin_atomic_ok.sql" <<'SQL'
CREATE FUNCTION one() RETURNS integer LANGUAGE SQL BEGIN ATOMIC SELECT 1; END;
SQL
git -C "$R40" add . && git -C "$R40" commit -q -m "begin atomic ok"
run_check "sql-begin-atomic-function-passes" "$R40" 0 "passed."

# 41. SQL-standard BEGIN ATOMIC ... END function with DROP TABLE is blocked
R41="${TMP_DIR}/r41"
init_repo "$R41"
cat > "$R41/supabase/migrations/20260102000000_begin_atomic_bad.sql" <<'SQL'
CREATE FUNCTION bad_fn() RETURNS void LANGUAGE SQL BEGIN ATOMIC DROP TABLE users; END;
SQL
git -C "$R41" add . && git -C "$R41" commit -q -m "begin atomic bad"
run_check "sql-begin-atomic-destructive-blocked" "$R41" 1 "destructive DDL detected (DROP TABLE)"

# 42. PL/pgSQL RETURNING ... INTO STRICT parses cleanly
R42="${TMP_DIR}/r42"
init_repo "$R42"
cat > "$R42/supabase/migrations/20260102000000_returning_into_strict.sql" <<'SQL'
CREATE FUNCTION ins_user() RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE
  v_id uuid;
BEGIN
  INSERT INTO users VALUES (gen_random_uuid()) RETURNING id INTO STRICT v_id;
  RETURN v_id;
END;
$$;
SQL
git -C "$R42" add . && git -C "$R42" commit -q -m "returning into strict"
run_check "plpgsql-returning-into-strict-passes" "$R42" 0 "passed."

# 43. PL/pgSQL dynamic EXECUTE 'DROP TABLE users' is blocked
R43="${TMP_DIR}/r43"
init_repo "$R43"
cat > "$R43/supabase/migrations/20260102000000_dynexec_drop.sql" <<'SQL'
DO $$
BEGIN
  EXECUTE 'DROP TABLE users';
END;
$$;
SQL
git -C "$R43" add . && git -C "$R43" commit -q -m "dynexec drop"
run_check "plpgsql-dynamic-execute-drop-blocked" "$R43" 1 "destructive DDL detected (DROP TABLE)"

# 44. SQL syntax error is caught and fails closed
R44="${TMP_DIR}/r44"
init_repo "$R44"
cat > "$R44/supabase/migrations/20260102000000_syntax_err.sql" <<'SQL'
CREATE TABL broken (
SQL
git -C "$R44" add . && git -C "$R44" commit -q -m "syntax error"
run_check "sql-syntax-error-blocked" "$R44" 1 "SQL syntax error"

# 45. COMMIT AND CHAIN balances cleanly
R45="${TMP_DIR}/r45"
init_repo "$R45"
cat > "$R45/supabase/migrations/20260102000000_commit_chain.sql" <<'SQL'
BEGIN;
SELECT 1;
COMMIT AND CHAIN;
SELECT 2;
COMMIT;
SQL
git -C "$R45" add . && git -C "$R45" commit -q -m "commit chain"
run_check "commit-and-chain-passes" "$R45" 0 "passed."

# 46. ROLLBACK AND CHAIN balances cleanly
R46="${TMP_DIR}/r46"
init_repo "$R46"
cat > "$R46/supabase/migrations/20260102000000_rollback_chain.sql" <<'SQL'
BEGIN;
SELECT 1;
ROLLBACK AND CHAIN;
SELECT 2;
COMMIT;
SQL
git -C "$R46" add . && git -C "$R46" commit -q -m "rollback chain"
run_check "rollback-and-chain-passes" "$R46" 0 "passed."

# 47. Unmatched COMMIT AND CHAIN fails balance check
R47="${TMP_DIR}/r47"
init_repo "$R47"
cat > "$R47/supabase/migrations/20260102000000_unmatched_chain.sql" <<'SQL'
COMMIT AND CHAIN;
SELECT 2;
COMMIT;
SQL
git -C "$R47" add . && git -C "$R47" commit -q -m "unmatched commit chain"
run_check "unmatched-commit-and-chain-blocked" "$R47" 1 "unbalanced transaction statements"

# 48. Trailing allow comment on previous statement does NOT exempt next DROP
R48="${TMP_DIR}/r48"
init_repo "$R48"
cat > "$R48/supabase/migrations/20260102000000_prev_stmt_comment.sql" <<'SQL'
CREATE TABLE scratch (id int); -- migration-check:allow-destructive
DROP TABLE users;
SQL
git -C "$R48" add . && git -C "$R48" commit -q -m "prev stmt trailing comment"
run_check "prev-stmt-allow-does-not-exempt-next-drop" "$R48" 1 "destructive DDL detected (DROP TABLE)"

# 49. Standalone allow comment directly above DROP TABLE exempts it
R49="${TMP_DIR}/r49"
init_repo "$R49"
cat > "$R49/supabase/migrations/20260102000000_comment_above.sql" <<'SQL'
-- migration-check:allow-destructive
DROP TABLE users;
SQL
git -C "$R49" add . && git -C "$R49" commit -q -m "allow comment above"
run_check "standalone-comment-above-exempts-drop" "$R49" 0 "::warning::"

# 50. Trailing allow comment on same line as DROP TABLE exempts it
R50="${TMP_DIR}/r50"
init_repo "$R50"
cat > "$R50/supabase/migrations/20260102000000_comment_inline.sql" <<'SQL'
DROP TABLE users; -- migration-check:allow-destructive
SQL
git -C "$R50" add . && git -C "$R50" commit -q -m "allow comment inline"
run_check "inline-comment-same-line-exempts-drop" "$R50" 0 "::warning::"

# 51. 4-digit sequential migration prefix passes
R51="${TMP_DIR}/r51"
init_repo "$R51"
cat > "$R51/supabase/migrations/0001_create_profiles.sql" <<'SQL'
CREATE TABLE profiles (id uuid PRIMARY KEY);
SQL
git -C "$R51" add . && git -C "$R51" commit -q -m "seq prefix"
run_check "sequential-4digit-prefix-passes" "$R51" 0 "passed."

# 52. Duplicate 4-digit sequential prefix fails
R52="${TMP_DIR}/r52"
init_repo "$R52"
echo "CREATE TABLE a (id int);" > "$R52/supabase/migrations/0001_first.sql"
echo "CREATE TABLE b (id int);" > "$R52/supabase/migrations/0001_second.sql"
git -C "$R52" add . && git -C "$R52" commit -q -m "dup seq prefix"
run_check "duplicate-4digit-prefix-blocked" "$R52" 1 "duplicate migration prefix"

# 53. Leading multibyte UTF-8 comments before PL/pgSQL function pass (pglast char offsets)
R53="${TMP_DIR}/r53"
init_repo "$R53"
cat > "$R53/supabase/migrations/20260102000000_utf8_plpgsql.sql" <<'SQL'
-- §15 Executive Overview — café 🚀
CREATE OR REPLACE FUNCTION public.utf8_fn()
RETURNS void
LANGUAGE plpgsql
AS $$
BEGIN
  -- — comment inside body
  PERFORM 1;
END;
$$;
SQL
git -C "$R53" add . && git -C "$R53" commit -q -m "utf8 plpgsql"
run_check "utf8-comment-before-plpgsql-passes" "$R53" 0 "passed."

# 54. Multibyte UTF-8 comments before top-level DROP TABLE are caught at the exact line
R54="${TMP_DIR}/r54"
init_repo "$R54"
cat > "$R54/supabase/migrations/20260102000000_utf8_drop.sql" <<'SQL'
-- §12 Alerts — café 🚀
-- — extra multibyte line
DROP TABLE old_table;
SQL
git -C "$R54" add . && git -C "$R54" commit -q -m "utf8 drop"
run_check "utf8-comment-before-drop-blocked" "$R54" 1 "20260102000000_utf8_drop.sql:3: destructive DDL detected (DROP TABLE)"

# 55. Multibyte UTF-8 comments before allowlisted top-level DROP TABLE pass with warning
R55="${TMP_DIR}/r55"
init_repo "$R55"
cat > "$R55/supabase/migrations/20260102000000_utf8_drop_allowed.sql" <<'SQL'
-- §12 Alerts — café 🚀
-- — extra multibyte line
DROP TABLE old_table; -- migration-check:allow-destructive
SQL
git -C "$R55" add . && git -C "$R55" commit -q -m "utf8 drop allowed"
run_check "utf8-comment-before-drop-inline-allowed" "$R55" 0 "::warning::"

# 56. Multibyte UTF-8 comments inside SQL function body before DROP TABLE are caught
R56="${TMP_DIR}/r56"
init_repo "$R56"
cat > "$R56/supabase/migrations/20260102000000_utf8_sql_body_drop.sql" <<'SQL'
-- §10 Audit — café 🚀
CREATE FUNCTION public.drop_via_sql() RETURNS void LANGUAGE sql AS $$
  -- — comment inside sql body
  DROP TABLE old_table;
$$;
SQL
git -C "$R56" add . && git -C "$R56" commit -q -m "utf8 sql body drop"
run_check "utf8-comment-in-sql-function-body-blocked" "$R56" 1 "destructive DDL detected (DROP TABLE)"

# 57. Multibyte UTF-8 comments inside SQL function body with inline allow marker pass with warning
R57="${TMP_DIR}/r57"
init_repo "$R57"
cat > "$R57/supabase/migrations/20260102000000_utf8_sql_body_allowed.sql" <<'SQL'
-- §10 Audit — café 🚀
CREATE FUNCTION public.drop_via_sql() RETURNS void LANGUAGE sql AS $$
  -- — comment inside sql body
  DROP TABLE old_table; -- migration-check:allow-destructive
$$;
SQL
git -C "$R57" add . && git -C "$R57" commit -q -m "utf8 sql body allowed"
run_check "utf8-comment-in-sql-function-body-inline-allowed" "$R57" 0 "::warning::"

# 58. Multibyte UTF-8 comments inside PL/pgSQL function body before DROP TABLE are caught
R58="${TMP_DIR}/r58"
init_repo "$R58"
cat > "$R58/supabase/migrations/20260102000000_utf8_plpgsql_body_drop.sql" <<'SQL'
-- §23 Scans — café 🚀
CREATE FUNCTION public.drop_via_plpgsql() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  -- — comment inside plpgsql body
  DROP TABLE old_table;
END;
$$;
SQL
git -C "$R58" add . && git -C "$R58" commit -q -m "utf8 plpgsql body drop"
run_check "utf8-comment-in-plpgsql-body-blocked" "$R58" 1 "destructive DDL detected (DROP TABLE)"

# 59. Multibyte UTF-8 comments inside PL/pgSQL body with inline allow marker pass with warning
R59="${TMP_DIR}/r59"
init_repo "$R59"
cat > "$R59/supabase/migrations/20260102000000_utf8_plpgsql_body_allowed.sql" <<'SQL'
-- §23 Scans — café 🚀
CREATE FUNCTION public.drop_via_plpgsql() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  -- — comment inside plpgsql body
  DROP TABLE old_table; -- migration-check:allow-destructive
END;
$$;
SQL
git -C "$R59" add . && git -C "$R59" commit -q -m "utf8 plpgsql body allowed"
run_check "utf8-comment-in-plpgsql-body-inline-allowed" "$R59" 0 "::warning::"

echo ""
echo "Summary: ${PASS} passed, ${FAIL} failed"
if [ "$FAIL" -ne 0 ]; then
  exit 1
fi
