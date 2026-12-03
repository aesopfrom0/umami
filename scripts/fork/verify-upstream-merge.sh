#!/usr/bin/env bash
# FORK-LOCAL (aesopfrom0): not in upstream.
#
# Run after merging upstream/master, before pushing (push = deploy + migrations).
# Encodes the traps hit during the v3.5.1 merge (docs/intent.md D-005):
#   - global pnpm may be older than engines.pnpm and rewrite the lockfile
#   - `prisma generate` needs DATABASE_URL to be set (any value works)
#   - workspace packages (packages/*) must be built before typecheck
#   - some upstream date tests depend on the machine timezone; Vercel builds in UTC
#   - new migrations run automatically on push; flag destructive SQL up front
#
# Usage: scripts/fork/verify-upstream-merge.sh [base-ref]
#   base-ref defaults to origin/master (what production currently runs).
set -uo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$root"
pnpm_() { "$root/scripts/fork/pnpm" "$@"; }
base="${1:-origin/master}"
failed=()

step() { printf '\n== %s\n' "$*"; }
fail() { failed+=("$1"); printf '!! FAILED: %s\n' "$1"; }

step "lockfile format"
expected_lock="$(git show "upstream/master:pnpm-lock.yaml" 2>/dev/null | head -1)"
actual_lock="$(head -1 pnpm-lock.yaml)"
echo "upstream: $expected_lock / here: $actual_lock"
[[ -z "$expected_lock" || "$expected_lock" == "$actual_lock" ]] || fail "pnpm-lock.yaml header differs from upstream (git checkout upstream/master -- pnpm-lock.yaml)"

step "install (pnpm $(node -p "require('./package.json').engines?.pnpm ?? 'global'"), up to 3 tries for flaky registry downloads)"
ok=0
for i in 1 2 3; do
  if pnpm_ install --frozen-lockfile >/dev/null 2>&1; then ok=1; break; fi
  echo "install attempt $i failed"
done
[[ $ok == 1 ]] || fail "pnpm install"
git diff --quiet -- pnpm-lock.yaml || fail "install modified pnpm-lock.yaml"

step "prisma client + workspace packages"
DATABASE_URL="${DATABASE_URL:-postgresql://user:pass@localhost:5432/db}" pnpm_ run generate:db:client >/dev/null 2>&1 || fail "prisma generate"
pnpm_ run build:packages >/dev/null 2>&1 || fail "build:packages"

step "typecheck"
npx tsc --noEmit -p . || fail "typecheck"

step "tests (TZ=UTC, as on Vercel)"
vitest_log="$(mktemp)"
TZ=UTC npx vitest run >"$vitest_log" 2>&1
vitest_status=$?
grep -E "FAIL|Test Files|Tests " "$vitest_log"
rm -f "$vitest_log"
((vitest_status == 0)) || fail "vitest (re-run the failing file alone to tell flaky from broken)"

step "fork patches still present"
for f in src/lib/ip.ts src/lib/detect.ts; do
  grep -q "FORK PATCH" "$f" && echo "ok  $f" || fail "FORK PATCH marker missing in $f"
done

step "new prisma migrations since $base (applied automatically on push)"
new_migrations="$(git diff --name-only --diff-filter=A "$base"..HEAD -- 'prisma/migrations/*/migration.sql')"
if [[ -z "$new_migrations" ]]; then
  echo "none"
else
  for m in $new_migrations; do
    echo "-- $m"
    grep -nE '^\s*(DROP|DELETE|UPDATE|TRUNCATE|ALTER TABLE)' "$m" | grep -vE 'ADD CONSTRAINT .* FOREIGN KEY' | sed 's/^/   review: /' || true
  done
  echo "Lines marked 'review' touch existing data or schema: back up / check row counts first (see docs/intent.md D-004)."
fi

echo
if ((${#failed[@]})); then
  printf 'NOT READY: %s\n' "${failed[@]}"
  exit 1
fi
echo "READY to push (push = Vercel deploy + migrate deploy)."
