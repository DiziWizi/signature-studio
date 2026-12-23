#!/usr/bin/env bash
# Weekly dependency check for Bowerbird Signature Builder — ADR 0001.
#
# Run by `.forgejo/workflows/deps.yml` on the Monday schedule and by hand.
# `DRY_RUN=1` performs the update, validation and audit and prints what it
# would report without touching the API or a branch.
#
# It does three things, in this order, and reports exactly one outcome:
#
#   1. Checks for a Node toolchain pin in package.json engines, .nvmrc,
#      .node-version or a Dockerfile FROM node line. If one exists, fetch the
#      official Node dist index and bump only when the latest stable is newer.
#      A network or parse failure is not fatal: continue on the current pin.
#      This repository currently has no Node pin, so the step is a no-op here.
#   2. `npm update` (in-range, lockfile only — package.json is not rewritten)
#      and, if anything moved, the repository's own gates: npm ci (lockfile
#      verify), npm run check (syntax), self-host and header checks, the full
#      Playwright suite, and the static app build.
#   3. The audit, every week regardless of changes: `npm audit --audit-level=high`
#      run through pinned npm 10.9.2. Any high/critical finding or a failed
#      command is a failed audit.
#
# Outcomes:
#   changed + all gates pass → force-update `deps/weekly`, create or refresh the
#                              PR "Weekly dependency update"; its PR CI runs.
#   any gate or the audit fails → push nothing; create or update the issue
#                              "Weekly dependency check needs attention"; exit 1.
#   nothing changed and audit clean → close that issue if open; exit 0.
#
# Releases, tags and the default branch stay manual. The token is DEPS_TOKEN
# when set, else RELEASE_TOKEN (the repo-write secret release.yml uses); git
# pushes use an http.extraheader basic-auth line with a static bot user.

set -uo pipefail

SERVER="${GITHUB_SERVER_URL:-https://forgejo.dizi.dev}"
API="${GITHUB_API_URL:-${SERVER%/}/api/v1}"
REPO="${GITHUB_REPOSITORY:-}"
# Forgejo's `github.run_id` is an internal id; the UI URL uses the run number.
RUN_URL="${SERVER%/}/${REPO}/actions/runs/${GITHUB_RUN_NUMBER:-${GITHUB_RUN_ID:-}}"
BRANCH="deps/weekly"
PR_TITLE="Weekly dependency update"
ISSUE_TITLE="Weekly dependency check needs attention"
BOT_USER="${DEPS_BOT_USER:-bowerbird-bot}"
DRY_RUN="${DRY_RUN:-0}"
TOKEN="${DEPS_TOKEN:-${RELEASE_TOKEN:-}}"
NPM_AUDIT_VERSION="10.9.2"

WORK="$(mktemp -d)"
LOG="$WORK/log.txt"
: > "$LOG"
OK_STEPS=()
FAIL_STEPS=()
say() { printf '%s\n' "$*" | tee -a "$LOG"; }

# Run a labelled shell fragment, logging to $LOG and recording pass or fail.
run() {
	local label="$1" cmd="$2"
	say "--- $label"
	if bash -c "$cmd" >>"$LOG" 2>&1; then
		say "ok: $label"
		OK_STEPS+=("$label")
		return 0
	fi
	say "FAILED: $label"
	FAIL_STEPS+=("$label")
	return 1
}

# --- 0. Safety: never mix the update with local edits ---------------------------------------------
if [ ! -e .git ]; then
	say "preflight: not a git checkout"
	FAIL_STEPS+=("preflight git checkout")
else
	DIRTY="$(git status --porcelain)"
	if [ -n "$DIRTY" ]; then
		say "preflight: working tree is dirty; refusing to update or push"
		FAIL_STEPS+=("preflight clean tree")
	fi
fi

# --- 1. Toolchain pin (optional; this repo has no manifest/Dockerfile Node pin) --------------------
NODE_PIN=""
NODE_PIN_FILE=""
if [ -f .nvmrc ]; then
	NODE_PIN="$(tr -d '[:space:]' < .nvmrc)"
	NODE_PIN_FILE=".nvmrc"
elif [ -f .node-version ]; then
	NODE_PIN="$(tr -d '[:space:]' < .node-version)"
	NODE_PIN_FILE=".node-version"
elif [ -f package.json ]; then
	NODE_PIN="$(python3 - <<'PY'
import json
try:
    data = json.load(open("package.json", encoding="utf-8"))
    print((data.get("engines") or {}).get("node") or "")
except Exception:
    print("")
PY
)"
	[ -n "$NODE_PIN" ] && NODE_PIN_FILE="package.json"
fi
if [ -z "$NODE_PIN" ] && [ -f Dockerfile ] && grep -qE '^[[:space:]]*FROM[[:space:]]+node:' Dockerfile; then
	NODE_PIN="$(sed -nE 's/^[[:space:]]*FROM[[:space:]]+node:([^@[:space:]]+).*/\1/p' Dockerfile | head -1)"
	NODE_PIN_FILE="Dockerfile"
fi

TOOLCHAIN_NOTE="none (no Node pin in package.json, .nvmrc, .node-version or Dockerfile)"
if [ -n "$NODE_PIN" ]; then
	LATEST_NODE=""
	if curl -fsS --max-time 30 https://nodejs.org/dist/index.json -o "$WORK/node-index.json" 2>>"$LOG"; then
		LATEST_NODE="$(python3 - "$WORK/node-index.json" <<'PY'
import json, sys
try:
    data = json.load(open(sys.argv[1], encoding="utf-8"))
    for entry in data:
        version = str(entry.get("version", "")).lstrip("v")
        if version:
            print(version)
            break
except Exception:
    pass
PY
)"
	fi
	if [ -z "$LATEST_NODE" ]; then
		say "toolchain: could not read the latest Node stable version; continuing on ${NODE_PIN}"
		TOOLCHAIN_NOTE="${NODE_PIN} (latest lookup unavailable)"
	else
		BASE_PIN="${NODE_PIN#>=}"
		BASE_PIN="${BASE_PIN#\^}"
		BASE_PIN="${BASE_PIN#\~}"
		BASE_PIN="${BASE_PIN#v}"
		# Strip a distro suffix such as -alpine for comparison only.
		BASE_PIN="${BASE_PIN%%-[a-z]*}"
		if [ "$BASE_PIN" != "$LATEST_NODE" ] && [ "$(printf '%s\n%s\n' "$BASE_PIN" "$LATEST_NODE" | sort -V | tail -1)" = "$LATEST_NODE" ]; then
			case "$NODE_PIN_FILE" in
				.nvmrc|.node-version)
					printf '%s\n' "$LATEST_NODE" > "$NODE_PIN_FILE"
					;;
				Dockerfile)
					sed -i "s|^\([[:space:]]*FROM[[:space:]]*node:\)${NODE_PIN}|\1${LATEST_NODE}|" Dockerfile
					;;
				package.json)
					python3 - "$LATEST_NODE" <<'PY'
import json, sys
path = "package.json"
data = json.load(open(path, encoding="utf-8"))
data.setdefault("engines", {})["node"] = ">=" + sys.argv[1]
with open(path, "w", encoding="utf-8") as fh:
    json.dump(data, fh, indent=2)
    fh.write("\n")
PY
					;;
			esac
			TOOLCHAIN_NOTE="${NODE_PIN} -> ${LATEST_NODE} (${NODE_PIN_FILE})"
			say "toolchain: bumped ${NODE_PIN} -> ${LATEST_NODE} in ${NODE_PIN_FILE}"
		else
			say "toolchain: ${NODE_PIN} (latest stable ${LATEST_NODE})"
			TOOLCHAIN_NOTE="${NODE_PIN} (latest stable ${LATEST_NODE})"
		fi
	fi
else
	say "toolchain: no Node pin in the repository — skipping the toolchain bump"
fi

# --- 2. Dependencies and validation ----------------------------------------------------------------
PREFLIGHT_OK=1
[ "${FAIL_STEPS[0]:-}" = "preflight clean tree" ] && PREFLIGHT_OK=0
[ "${FAIL_STEPS[0]:-}" = "preflight git checkout" ] && PREFLIGHT_OK=0

if [ "$PREFLIGHT_OK" = 1 ]; then
	run "npm update (safe, in-range)" "npm update --no-audit --no-fund" || true
else
	say "dependencies: preflight failed — npm update skipped"
fi

CHANGED=0
if ! git diff --quiet -- package.json package-lock.json .nvmrc .node-version Dockerfile; then
	CHANGED=1
fi

UNEXPECTED="$(git diff --name-only | grep -vE '^(package\.json|package-lock\.json|\.nvmrc|\.node-version|Dockerfile)$' || true)"
if [ -n "$UNEXPECTED" ]; then
	say "unexpected files changed: $(printf '%s' "$UNEXPECTED" | tr '\n' ' ')"
	FAIL_STEPS+=("only manifest/lockfile files changed")
fi

if [ "$CHANGED" = 1 ]; then
	run "lockfile verify (npm ci)" "npm ci --no-audit --no-fund" || true
	run "syntax check (npm run check)" "npm run check" || true
	run "self-host check" "python3 tools/check_selfhost.py" || true
	run "header policy check" "python3 tools/check_headers.py" || true
	if [ "${DEPS_SKIP_BROWSER_INSTALL:-0}" = 1 ]; then
		say "--- install Playwright Chromium: skipped (DEPS_SKIP_BROWSER_INSTALL=1)"
	else
		say "--- install Playwright Chromium"
		if npx playwright install --with-deps chromium >>"$LOG" 2>&1; then
			say "ok: install Playwright Chromium"
			OK_STEPS+=("install Playwright Chromium")
		else
			# Match the release workflow: a flaky apt mirror must not fail the
			# check before the suite can use an already-cached browser.
			say "warning: browser install failed; the suite will decide"
		fi
	fi
	run "full Playwright E2E suite" "CI=1 npx playwright test" || true
	run "static app build (npm run pack:app)" "npm run pack:app" || true
else
	say "dependencies: nothing to update — validation skipped"
fi

# --- 3. Audit, every week regardless of changes -----------------------------------------------------
run "audit: npm audit (npm ${NPM_AUDIT_VERSION}, high+)" "npx --yes --package=npm@${NPM_AUDIT_VERSION} npm audit --audit-level=high" || true

# --- Reporting --------------------------------------------------------------------------------------
say ""
if [ "$DRY_RUN" != 1 ] && [ -z "$TOKEN" ]; then
	say "token: DEPS_TOKEN and RELEASE_TOKEN are empty — cannot push or report"
	FAIL_STEPS+=("reporting token available")
fi
say "outcome: changed=${CHANGED} ok=${#OK_STEPS[@]} failed=${#FAIL_STEPS[@]}"

# Package versions old -> new, from package-lock.json package entries.
changes_md() {
	python3 - <<'PY'
import json, subprocess

def parse(text):
    try:
        data = json.loads(text or "{}")
    except Exception:
        return {}
    out = {}
    for key, value in (data.get("packages") or {}).items():
        if not key.startswith("node_modules/"):
            continue
        name = key[len("node_modules/"):]
        version = value.get("version")
        if version:
            out[name] = version
    return out

old = parse(subprocess.run(["git", "show", "HEAD:package-lock.json"], capture_output=True, text=True).stdout)
new = parse(open("package-lock.json", encoding="utf-8").read())
rows = []
for name in sorted(set(old) | set(new)):
    if old.get(name) != new.get(name):
        rows.append(f"- `{name}`: {old.get(name, '(none)')} → {new.get(name, '(none)')}")
print("\n".join(rows) if rows else "- no package version changed")
PY
}

counts() {
	python3 - <<'PY'
import json, subprocess

def parse(text):
    try:
        data = json.loads(text or "{}")
    except Exception:
        return {}
    out = {}
    for key, value in (data.get("packages") or {}).items():
        if key.startswith("node_modules/") and value.get("version"):
            out[key[len("node_modules/"):]] = value["version"]
    return out

old = parse(subprocess.run(["git", "show", "HEAD:package-lock.json"], capture_output=True, text=True).stdout)
new = parse(open("package-lock.json", encoding="utf-8").read())
print(sum(1 for k in set(old) | set(new) if old.get(k) != new.get(k)))
PY
}

api_get() { curl -fsS -H "Authorization: token ${TOKEN}" "${API}/repos/${REPO}/$1"; }
api_post() { curl -fsS -X POST -H "Authorization: token ${TOKEN}" -H "Content-Type: application/json" --data @"$2" "${API}/repos/${REPO}/$1"; }
api_patch() { curl -fsS -X PATCH -H "Authorization: token ${TOKEN}" -H "Content-Type: application/json" --data @"$2" "${API}/repos/${REPO}/$1"; }

log_tail() { tail -n 40 "$LOG" | sed -e 's/[A-Za-z0-9_]\{40,\}/…/g'; }

fail_report() {
	local body_file="$WORK/issue.md" payload="$WORK/issue.json"
	{
		echo "The weekly dependency check did not complete cleanly."
		echo
		echo "- run: ${RUN_URL}"
		echo "- changed: $([ "$CHANGED" = 1 ] && echo yes || echo no)"
		echo "- passed: ${#OK_STEPS[@]} step(s): ${OK_STEPS[*]:-none}"
		echo "- failed: ${FAIL_STEPS[*]:-none}"
		echo "- toolchain: ${TOOLCHAIN_NOTE}"
		echo
		echo "### Log tail (no secrets)"
		echo '```'
		log_tail
		echo '```'
	} > "$body_file"
	python3 - "$body_file" "$payload" "$ISSUE_TITLE" <<'PY'
import json, sys
body = open(sys.argv[1], encoding="utf-8").read()
with open(sys.argv[2], "w", encoding="utf-8") as fh:
    json.dump({"title": sys.argv[3], "body": body}, fh)
PY
	if [ "$DRY_RUN" = 1 ]; then
		say "DRY_RUN: would create/update issue: ${ISSUE_TITLE}"
		cat "$body_file"
		return
	fi
	if [ -z "$TOKEN" ]; then
		say "cannot report issue: no token"
		return
	fi
	local idx
	idx="$(api_get 'issues?state=open&type=issues&limit=50' 2>>"$LOG" | python3 -c '
import json, sys
want = sys.argv[1]
for i in json.load(sys.stdin):
    if i.get("title") == want and not i.get("pull_request"):
        print(i["number"]); break
' "$ISSUE_TITLE" 2>>"$LOG")" || idx=""
	if [ -n "$idx" ]; then
		api_patch "issues/${idx}" "$payload" >/dev/null 2>>"$LOG" || say "warning: issue update failed"
		say "issue updated: #${idx}"
	else
		api_post "issues" "$payload" >/dev/null 2>>"$LOG" || say "warning: issue create failed"
		say "issue created: ${ISSUE_TITLE}"
	fi
}

close_issue_if_open() {
	[ "$DRY_RUN" = 1 ] && { say "DRY_RUN: would close the tracking issue if open"; return 0; }
	local idx
	idx="$(api_get 'issues?state=open&type=issues&limit=50' 2>>"$LOG" | python3 -c '
import json, sys
want = sys.argv[1]
for i in json.load(sys.stdin):
    if i.get("title") == want and not i.get("pull_request"):
        print(i["number"]); break
' "$ISSUE_TITLE" 2>>"$LOG")" || idx=""
	if [ -n "$idx" ]; then
		printf '{"state":"closed"}' > "$WORK/close.json"
		api_patch "issues/${idx}" "$WORK/close.json" >/dev/null 2>>"$LOG" || say "warning: issue close failed"
		say "issue closed: #${idx}"
	else
		say "no tracking issue open — staying silent"
	fi
}

if [ "${#FAIL_STEPS[@]}" -gt 0 ]; then
	fail_report
	exit 1
fi

if [ "$CHANGED" = 0 ]; then
	close_issue_if_open
	exit 0
fi

# Changed and green: commit the manifest/lockfile on `deps/weekly`, force-push,
# and create or refresh the PR. Never touch the default branch.
NCHANGED="$(counts)"
CHANGES="$(changes_md)"
PR_BODY="$WORK/pr.md"
{
	echo "Weekly \`npm update\` and toolchain check, run by \`.forgejo/workflows/deps.yml\` (ADR 0001)."
	echo
	echo "- toolchain: ${TOOLCHAIN_NOTE}"
	echo "- packages: ${NCHANGED} changed"
	echo "- validation: ${RUN_URL} — passed"
	echo
	echo "### Package changes (old → new)"
	echo "$CHANGES"
	echo
	echo "### What this is not"
	echo "A manifest rewrite, a release or a tag. Versions the semver ranges already allow move here;"
	echo "publishing stays manual, and nothing here merges or pushes the default branch."
} > "$PR_BODY"

if [ "$DRY_RUN" = 1 ]; then
	say "DRY_RUN: would push branch ${BRANCH} and open/refresh PR: ${PR_TITLE}"
	cat "$PR_BODY"
	exit 0
fi

git -c user.name="${BOT_USER}" -c user.email="${BOT_USER}@users.noreply.${SERVER#*://}" \
	checkout -B "$BRANCH" >>"$LOG" 2>&1
for f in package.json package-lock.json .nvmrc .node-version Dockerfile; do
	[ -e "$f" ] && git add -- "$f" 2>>"$LOG"
done
git -c user.name="${BOT_USER}" -c user.email="${BOT_USER}@users.noreply.${SERVER#*://}" \
	commit -q -m "deps: weekly update (${NCHANGED} package change(s); toolchain ${TOOLCHAIN_NOTE})" >>"$LOG" 2>&1
auth="$(printf '%s:%s' "$BOT_USER" "$TOKEN" | base64 | tr -d '\n')"
if ! git -c "http.extraheader=Authorization: Basic ${auth}" push --force "${SERVER%/}/${REPO}.git" "HEAD:refs/heads/${BRANCH}" >>"$LOG" 2>&1; then
	say "push failed (token cannot write a branch?)"
	fail_report
	exit 1
fi

payload="$WORK/pr.json"
python3 - "$PR_BODY" "$payload" "$PR_TITLE" "$BRANCH" <<'PY'
import json, sys
body = open(sys.argv[1], encoding="utf-8").read()
with open(sys.argv[2], "w", encoding="utf-8") as fh:
    json.dump({"head": sys.argv[4], "base": "main", "title": sys.argv[3], "body": body}, fh)
PY
idx="$(api_get 'pulls?state=open&limit=50' 2>>"$LOG" | python3 -c '
import json, sys
want = sys.argv[1]
for p in json.load(sys.stdin):
    if p.get("head", {}).get("ref") == want:
        print(p["number"]); break
' "$BRANCH" 2>>"$LOG")" || idx=""
if [ -n "$idx" ]; then
	python3 - "$PR_TITLE" "$PR_BODY" "$WORK/pr-update.json" <<'PY'
import json, sys
body = open(sys.argv[2], encoding="utf-8").read()
with open(sys.argv[3], "w", encoding="utf-8") as fh:
    json.dump({"title": sys.argv[1], "body": body}, fh)
PY
	if api_patch "pulls/${idx}" "$WORK/pr-update.json" >/dev/null 2>>"$LOG"; then
		say "PR updated: #${idx}"
	else
		say "warning: PR update failed"
		fail_report
		exit 1
	fi
else
	if api_post "pulls" "$payload" >/dev/null 2>>"$LOG"; then
		say "PR created: ${PR_TITLE}"
	else
		say "PR create failed"
		fail_report
		exit 1
	fi
fi
close_issue_if_open
exit 0
