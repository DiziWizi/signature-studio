# ADR 0001 — Weekly dependency check: a PR when green, an issue when not

- **Status:** accepted, 2026-12-23
- **Date:** 2026-12-23
- **Workflow:** `.forgejo/workflows/deps.yml` · **script:** `.forgejo/scripts/deps-weekly.sh`
- **PR CI:** `.forgejo/workflows/pull-request.yml`

## Context

Bowerbird Signature Builder is a static vanilla-JS app with no runtime
dependencies. Its only npm packages are dev dependencies for the test suite
(`@playwright/test`, `@axe-core/playwright`), locked in `package-lock.json`
(lockfile v3). The existing Forgejo release workflow checks syntax, headers,
version consistency and the static smoke test on `main`, then runs the full
Playwright suite; `v*` tags publish manually.

That left three questions without an owner: are there newer versions the
declared semver ranges already allow, is the audit still clean, and are the
checks run on a regular schedule rather than only when someone pushes?

There is no Node pin in `package.json` (`engines`), `.nvmrc`, `.node-version`
or the Dockerfile. Node 22 is only the CI job's `setup-node` version. The
Dockerfile pins `nginx:1.27-alpine`, which is the static server base image,
not a language toolchain. The GHCR workflow is tag/dispatch-triggered and has
no scheduled base-image refresh, so there is no monthly cadence to move.

The repository has no standalone formatter or linter script. `npm run check`
is its syntax gate; `tools/check_selfhost.py` and `tools/check_headers.py` are
its policy gates.

## Decision

**One workflow, one script, three outcomes.**
`.forgejo/workflows/deps.yml` runs on `cron: '17 3 * * 1'` (Monday 03:17 UTC)
and on `workflow_dispatch`, with `permissions: contents: read` and one
concurrency group (`weekly-dependencies`, `cancel-in-progress: false`) so two
runs cannot overlap. `.forgejo/scripts/deps-weekly.sh` does the work:

1. **Toolchain.** Checks `package.json` `engines.node`, `.nvmrc`,
   `.node-version` and a `FROM node:` Dockerfile line. If a pin exists, it
   fetches `https://nodejs.org/dist/index.json`, reads the first stable
   version and bumps the pin only when newer. A network or parse failure is
   logged and the check continues on the current pin. On this repository the
   step is a no-op because no such pin exists; the Node 22 CI setup is not a
   product pin and is not rewritten here.
2. **Dependencies.** `npm update --no-audit --no-fund` (in-range only;
   `package.json` is not rewritten). If `package-lock.json` or a toolchain pin
   changed, the repository's own gates run: `npm ci` (lockfile verify),
   `npm run check`, `tools/check_selfhost.py`, `tools/check_headers.py`, the
   full Playwright suite (`npx playwright test`) and the static app build
   (`npm run pack:app`). Browser installation is allowed to fall back to a
   cached browser, matching `release.yml`; a missing browser still fails the
   suite.
3. **Audit, every week regardless of changes.** `npm audit --audit-level=high`
   run through pinned `npm@10.9.2`. High/critical findings, registry failures
   and a failed audit command all fail the check.

### Reporting

| outcome | what happens |
|---|---|
| changed, gates and audit pass | force-update `deps/weekly` with only the manifest/lockfile (and any changed toolchain pin); create or refresh the PR **"Weekly dependency update"** listing each package old → new, the toolchain line and the validation run link. The PR's normal `pull_request` CI runs. |
| any gate or the audit fails | **push nothing**; create or update the issue **"Weekly dependency check needs attention"** with step outcomes, the run link and the last 40 log lines (no secrets); the job fails. |
| nothing changed, audit clean | close the tracking issue if it is open; otherwise no PR and no issue. |

**Releases stay manual.** The check never tags, never releases, never merges
and never pushes the default branch. A dependency change reaches `main` only
through the PR.

### PR CI

`release.yml` publishes on `main` and `v*` tags and intentionally has no
pull-request trigger. `.forgejo/workflows/pull-request.yml` mirrors its
`check` and cross-browser `e2e` gates for pull requests without any release
steps. It is what runs on the dependency PR.

### Tokens

`DEPS_TOKEN` when the secret is set, otherwise `RELEASE_TOKEN` — the
repo-write secret `release.yml` already uses. Git pushes authenticate with an
`http.extraheader` basic-auth line (`<static bot user>:<token>`) using
`bowerbird-bot`, never a credential helper and never `GET /api/v1/user`
(Forgejo can answer 403 for a repo-scoped token). The workflow's declared
permission is `contents: read`; a token that cannot write a branch fails into
the issue path, which is a visible outcome rather than a quiet skip.

### What is not here

- **No Node pin bump.** The repository does not pin Node in a manifest or
  Dockerfile; the Node 22 CI setup is left alone.
- **No container schedule change.** `Dockerfile` pins the nginx base, and
  `.github/workflows/ghcr.yml` is tag/dispatch-driven with no monthly refresh;
  nothing was moved to this schedule.
- **No formatter/linter added.** The repository's existing gates are used as
  above; adding a formatter or linter would be a product/tooling decision, not
  part of dependency checking.
- **No runtime dependency.** The only tool installed is the pinned `npm`
  used for the audit; it does not enter the app.

## Consequences

- A Monday with a patch-level update opens one PR a person can read in a
  minute; a Monday with an advisory or a broken gate opens one issue instead
  of leaving the branch green and stale.
- The `deps/weekly` branch is a bot branch: force-update is intended, so its
  history is not meaningful and the PR body is the record.
- If the fallback token cannot create branches or issues, the check reports
  what it can in the log and fails; the fix is to add `DEPS_TOKEN`, not to
  widen the workflow's own permissions.
