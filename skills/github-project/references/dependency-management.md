<!-- SPDX-License-Identifier: CC-BY-SA-4.0 -->
<!-- SPDX-FileCopyrightText: Lufox Digital GmbH -->

# Dependency Management Reference

Dependabot and Renovate configuration patterns, auto-merge workflows, and troubleshooting.

## Dependabot

### Ecosystem Hygiene — Only Declare What the Repo Actually Has

Dependabot's update job runs on the ecosystems configured, whether or not the manifest files exist. Some ecosystems **hard-fail** when their manifest is missing; others silently no-op. Declaring ecosystems that don't apply turns main red on every scheduled Dependabot run, for no benefit:

| Ecosystem | Missing manifest behavior |
|-----------|---------------------------|
| `npm` | **Hard error** — `dependency_file_not_found: /package.json not found` |
| `devcontainers` | **Hard error** — `no devcontainers configs found` |
| `docker` | Silent no-op (scans Dockerfile only if present) |
| `gomod` | Silent no-op (scans go.mod only if present) |
| `github-actions` | Silent no-op (scans workflows only if present) |
| `pip` | **Hard error** — fails if no requirements*.txt / pyproject.toml |
| `composer` | **Hard error** — fails if no composer.json |

**Rule:** match the template's ecosystem set to the **class** of repo. A `go-lib` template shouldn't ship with `npm` and `devcontainers` entries because libraries don't have `package.json` or `.devcontainer/`. A `go-app` template can reasonably include `npm` because some Go apps ship frontend assets — but the first consumer without frontend assets will fail weekly until someone removes the entry or adds the manifest.

**Diagnosing a weekly Dependabot failure on main:**

```bash
# Latest Dependabot run conclusions
gh api "repos/OWNER/REPO/actions/runs?per_page=10" --jq '
  [.workflow_runs[] | select(.name == "Dependabot Updates" or .name == "Dependabot")
    | {conclusion, created_at, html_url}]'

# Open the failing run's log to find the specific ecosystem:
gh run view <RUN_ID> --repo OWNER/REPO --log-failed |
  grep -iE "dependency_file_not_found|no .* configs found" | head -5
```

If the failure comes from a template-derived ecosystem that doesn't apply: fix the template (so new consumers inherit the fix) *and* open a consumer-side PR to drop the ecosystem (so the existing repo stops failing). Running only one half leaves the drift check failing on the PR or the schedule failing on main. See [multi-repo-operations.md](./multi-repo-operations.md) for the template-consumer coordination pattern.

### Maintained Release Branches — `target-branch`

Dependabot scans **only the default branch** by default. A repo that keeps long-lived release branches (e.g. `13.4`, `12.4` alongside `main`) receives action/dependency bumps on the default branch only; the release branches silently fall behind and their pinned actions go stale — a divergence nobody notices until, say, a backport PR renders with an old pinned action while `main` already moved on.

Add one update block **per maintained branch** with `target-branch`:

```yaml
version: 2
updates:
  # Default branch
  - package-ecosystem: "github-actions"
    directory: "/"
    schedule:
      interval: weekly

  # Maintained release branches — Dependabot only scans the default branch
  # otherwise, so these bump the branch in place (no backport needed).
  - package-ecosystem: "github-actions"
    directory: "/"
    target-branch: "13.4"
    schedule:
      interval: weekly

  - package-ecosystem: "github-actions"
    directory: "/"
    target-branch: "12.4"
    schedule:
      interval: weekly
```

Notes:

- `target-branch` PRs open **against that branch**, not the default — no backport labels or cherry-picks involved.
- List only branches that actually exist and are maintained; a `target-branch` pointing at a missing branch makes that update run **fail** (visible in the repo's Dependabot update logs — see "Diagnosing a weekly Dependabot failure" above), it does not silently no-op.
- The alternative — labeling default-branch bump PRs for backport — works but reintroduces per-PR conflict resolution once branch workflows have drifted; `target-branch` bumps in place instead.
- `groups`, `cooldown`, `commit-message`, and `open-pull-requests-limit` apply per block.

### Grouping Dependencies
```yaml
updates:
  - package-ecosystem: "gomod"
    directory: "/"
    schedule:
      interval: "weekly"
    groups:
      all-dependencies:
        patterns:
          - "*"

      # Or group by type
      production:
        dependency-type: "production"
      development:
        dependency-type: "development"
```

### SHA-Pinned Actions — Comment Maintenance and Deprecation Warnings

**Dependabot maintains the version comment, not just the SHA.** With the `github-actions` ecosystem enabled, a bump rewrites both the pinned SHA **and** the trailing `# vX.Y.Z` comment in one diff:

```diff
- uses: actions/cache@cdf6c1fa76f9f475f3d7449005a359c84ca0f306 # v5.0.3
+ uses: actions/cache@55cc8345863c7cc4c66a329aec7e433d2d1c52a9 # v6.1.0
```

So annotating bare SHA pins once (with **API-verified** tags — resolve each SHA via `gh api repos/OWNER/ACTION/tags`) puts them in the exact format Dependabot then keeps current. Without the `github-actions` ecosystem declared, action pins are only ever updated by hand and silently drift.

**A runtime-deprecation warning is not cleared by a version bump unless the newer release changed the runtime.** Before claiming "bumping action X fixes the Node NN deprecation", check the target version's `action.yml`:

```bash
gh api -H "Accept: application/vnd.github.raw" \
  repos/OWNER/ACTION/contents/action.yml?ref=<tag> | grep -A1 '^runs:'
# runs.using: 'node20'  → still deprecated; the bump does NOT clear the warning
```

An action already pinned at its latest release can still emit the warning if upstream ships no newer-runtime build — the fix is then an upstream change or a replacement action, not a bump. Don't assert the warning is fixed off the version number alone.

### Bulk SHA resolution — verify the SHA maps *back* to the tag

Resolving tag → SHA for a set of actions is a loop, and a loop that prints
`action@<40-hex> # vX.Y.Z` looks authoritative whether or not it is right. Two
failure modes survive a confident-looking run, and neither is caught by
`actionlint` or by CI — a wrong-but-valid SHA pins silently:

**1. A SHA that belongs to no tag.** Verify the reverse direction — SHA → tag —
against the API, not against your own resolution step:

```bash
# For each pin, ask the tags API which tag(s) point at this SHA. Empty = fabricated or stale.
gh api "repos/$REPO/tags?per_page=100" --jq ".[] | select(.commit.sha==\"$SHA\") | .name"
```

In one run this caught a pin for `juliangruber/read-file-action` whose SHA mapped
to **no tag at all** — six of seven resolved correctly, which is exactly why the
seventh was easy to miss.

**2. A regex that mis-ranks tags.** Picking "latest" by pattern-matching tag names
breaks on any project not using three-part semver. A `^v?[0-9]+\.[0-9]+\.[0-9]+$`
filter silently skips two-part tags, so `github/issue-labeler` — whose releases are
`v3.4`, `v3.3`, `v3.2` — resolved to "latest `v2.4.1`", i.e. a **downgrade
disguised as an upgrade**.

Ask GitHub for latest instead of deriving it:

```bash
gh api "repos/$REPO/releases/latest" --jq .tag_name   # authoritative
```

Note the endpoint 404s for repos that tag without publishing releases — fall back
to the tags list *and reason about the versioning scheme*, rather than assuming a
shape.

**A downgrade is the tell.** If a "latest" lookup ever resolves *below* what the
repo already pins, the lookup is wrong until proven otherwise — that direction is
almost never a real upgrade.

### Dependency PRs must trigger the test job

A `paths:` filter listing source globs only does **not** match the manifest, so
every dependency PR — including Dependabot's and Renovate's — **skips the test job
and merges untested**. The PR looks green because the tests never ran.

```yaml
# Before: a go.mod-only change matches nothing here, so no tests run
on:
  pull_request:
    paths:
      - '**.go'
```

Include the manifest, its lockfile, any toolchain pin, and the workflow itself:

```yaml
on:
  pull_request:
    paths:
      - '**.go'
      - 'go.mod'
      - 'go.sum'
      - '.go-version'
      - '.github/workflows/unit_tests.yaml'
```

Same shape in every ecosystem: `package.json`/`package-lock.json`, `composer.json`/`composer.lock`, `pyproject.toml`/`uv.lock`.

**Verify by observation, not by reading the YAML** — check that the test job
actually appears on a manifest-only PR:

```bash
gh pr view "$PR" --repo "$R" --json statusCheckRollup \
  --jq '[.statusCheckRollup[]?.name] | index("unit_tests") // "TEST JOB DID NOT RUN"'
```

**Real case:** a Go provider whose `unit_tests` filter was `'**.go'`. Its
dependency upgrade PR ran only `triage` and `DCO`; adding the manifest paths made
`unit_tests` appear on the same PR and pass. Every prior dependency bump in that
repo had merged without a single test running.

## Renovate

### Forks are skipped, and the opt-in is only read from the repository root

A fork with a perfectly valid `renovate.json` can sit there for months without Renovate ever running: no pull requests, no Dependency Dashboard, nothing in the log. The configuration is not the problem.

`forkProcessing` defaults to `"auto"`, which means **disabled when Renovate runs in autodiscover mode** — and installing the Mend app against *All repositories* is autodiscover. Forks are then skipped with:

```
Repository is a fork and not manually configured - skipping
```

Installing against *Select repositories* instead processes forks, so the same organisation can have working and silent forks with byte-identical config.

To opt a fork back in:

```json
{
  "$schema": "https://docs.renovatebot.com/renovate-schema.json",
  "extends": ["github>myorg/renovate-config"],
  "forkProcessing": "enabled"
}
```

**The setting is read only from a `renovate.json` in the repository root.** A `.github/renovate.json` cannot carry it. And a repository must not hold two Renovate config files — that is a configuration error, not a merge — so a repo whose config lives under `.github/` has to **move** the file to the root rather than add a second one:

```bash
git mv .github/renovate.json renovate.json   # then add forkProcessing
```

Diagnosing this from GitHub alone is hard, because every visible signal looks healthy — the app is installed org-wide, the config extends the org preset, nothing is archived. The tells are the *absence* of a Dependency Dashboard issue and `repository_selection` on the installation:

```bash
gh api /orgs/ORG/installations --jq '.installations[] | select(.app_slug=="renovate") | .repository_selection'
gh api "repos/ORG/REPO" --jq .fork
```

`repository_selection: all` plus `fork: true` plus no dashboard is the signature.

### Manifests under `tests/` and `test/` are ignored, so their pins go stale

`config:recommended` extends `:ignoreModulesAndTests`, which sets `ignorePaths` to `**/node_modules/**`, `**/bower_components/**`, `**/vendor/**`, `**/examples/**`, `**/__tests__/**`, `**/test/**`, `**/tests/**`, `**/__fixtures__/**`, `**/.mise/locks/**` and `**/.config/mise/locks/**`. The `nuget` manager has its own `ignorePaths` in that preset, without `**/__tests__/**`, `**/test/**` and `**/tests/**`, so NuGet manifests there stay tracked. For every other manager, a `package.json` for a browser-test harness under `tests/` never gets an update, and nothing reports the gap. It surfaces months later as a CI failure that looks like an upstream problem.

**Real case:** `tests/companion/package.json` in netresearch/ldap-selfservice-password-changer pinned Playwright 1.57.0. When `ubuntu-latest` moved to Ubuntu 26.04, `playwright install --with-deps chromium` failed with `Playwright does not support chromium on ubuntu26.04-x64`. Pinning the runner or bumping Playwright by hand would have fixed that run only. The fix was the Renovate config: Renovate then opened the Playwright bump itself, and that PR's CI run was the verification on Ubuntu 26.04.

**`ignorePaths` is not mergeable.** Setting it in the repository replaces the whole effective list, including paths that the extended org preset or the existing `renovate.json` added. Repeat every path you still want ignored and leave out only the one to track. The example holds only the built-in paths; add your own presets' paths to it:

```json
{
  "extends": ["github>myorg/renovate-config"],
  "ignorePaths": [
    "**/node_modules/**",
    "**/bower_components/**",
    "**/vendor/**",
    "**/examples/**",
    "**/__tests__/**",
    "**/test/**",
    "**/__fixtures__/**",
    "**/.mise/locks/**",
    "**/.config/mise/locks/**"
  ]
}
```

Take the current list from `lib/config/presets/internal/default.preset.ts` in renovatebot/renovate; it changes between Renovate releases.

**Check which files Renovate sees** before and after the change:

- The Dependency Dashboard lists detected package files per manager. Renovate cuts that section to the space left in the issue body, so a missing manifest there is a hint, not proof. Use the local run to settle it.
- A local run shows the same thing without waiting for the hosted app. It needs a token for `github>` presets. It cannot resolve `local>` presets, because the local platform reads no remote files; a config that extends one has to be checked on the hosted app:

```bash
report="$(mktemp -d)/renovate-report.json"
GITHUB_COM_TOKEN="$(gh auth token)" bunx --package renovate renovate \
  --platform=local --dry-run=lookup --report-type=file --report-path="$report" &&
  jq -c '[.repositories[].packageFiles | to_entries[] | {manager: .key, files: [.value[].packageFile]}]' "$report"
```

`--dry-run=lookup` also fills in the planned updates per dependency; `--dry-run=extract` lists files only.

### A push by anyone else takes the PR out of Renovate's hands

Renovate treats a PR as modified as soon as another Git author adds a commit to its branch — a lockfile repair, a fixed test, a formatting commit. From then on it makes no further commits to that branch: it does not rebase it on conflicts and does not update it to a newer version. When the dependency later reaches the target version some other way, Renovate also does not delete the stale branch or autoclose the PR: it renames the PR to `<title> - abandoned` and comments that autoclosing is skipped. The PR stays open until someone closes it.

Whoever pushed to the branch owns the PR from then on: track it to merge, or close it with a comment naming what superseded it (`gh pr close <n> --delete-branch --comment "Superseded by #<m>"`). Two ways to hand a branch back instead:

- Apply the rebase label (`rebaseLabel`, default `rebase`): Renovate then regenerates its commit even on a modified branch, which discards the foreign commit.
- For another bot that routinely commits on top of Renovate PRs, list its commit-author email (or a glob or regex matching it) in `gitIgnoredAuthors`, so its pushes do not count as a modification.

### Asking Renovate to rebase from the CLI

Add the rebase label first. It touches no PR body, while ticking the box below means rewriting a bot-authored body, which republishes text you did not write:

```bash
gh pr edit 123 --repo OWNER/REPO --add-label rebase
```

`gh pr edit --add-label` fails when the label does not exist in the repository: create it once with `gh label create rebase --repo OWNER/REPO`, or use the name the repository configures in `rebaseLabel` (default `rebase`). Renovate removes the label when it rebases; the removed label and a new commit on the branch are the confirmation.

Where a label cannot be used, tick the rebase box instead. Every Renovate PR body carries the line `- [ ] <!-- rebase-check -->If you want to rebase/retry this PR, check this box`. Ticking it asks Renovate to rebase or retry the branch, and it works without the web UI: replace `- [ ] <!-- rebase-check -->` with `- [x] <!-- rebase-check -->` in the body and PATCH the body back. Replace only the first occurrence, and keep the body in a file rather than on the command line, because Renovate bodies with release notes run to tens of kilobytes:

```bash
R=OWNER/REPO; N=123
gh api "repos/$R/pulls/$N" --jq .body > body.md
python3 - body.md <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old, new = "- [ ] <!-- rebase-check -->", "- [x] <!-- rebase-check -->"
assert old in s, "no unticked rebase box: already ticked, or not a Renovate PR"
open(p, "w").write(s.replace(old, new, 1))
PY
# PATCH only a body that carries the tick; -F reads the value from the file
grep -qF -- '- [x] <!-- rebase-check -->' body.md \
  && gh api "repos/$R/pulls/$N" -X PATCH -F body=@body.md --silent
# Read it back: expect 1
gh api "repos/$R/pulls/$N" --jq .body | grep -cF -- '- [x] <!-- rebase-check -->'
```

For both the label and the box, Renovate acts on its next run, which can be minutes or hours away. Until then `pr-status.sh` keeps reporting the branch as behind its base; that is the expected state, not a failed request. Do not label or tick again and do not poll: the label on the PR or the read-back above is the confirmation that the request is in, and the rebased push is what wakes the PR's checks.

### Composer updates stop without a PR when the platform PHP excludes a locked package

Renovate updates `composer.lock` by running Composer. When `config.platform.php` names a version that any locked package does not allow, no lock update resolves, and Renovate opens no Composer PRs while its other managers keep working. Observed on netresearch/timetracker after the move to PHP 8.6: no Composer PR until [PR 971](https://github.com/lufox-digital/timetracker/pull/971), the first ones two minutes after its merge.

- **Detect it:** the dependency dashboard issue lists `Branch not created because artifact update failed`, and Composer PRs stop on the day the platform version changed. Reproduce on a copy of the checkout, with the constraint Renovate proposes written into `composer.json`, and with Renovate's default flags: `composer update <vendor/package> --with-dependencies --dry-run --no-scripts --no-plugins --ignore-platform-req='ext-*' --ignore-platform-req='lib-*'`. It is this case when that fails and the same command with `--ignore-platform-req=php+` added resolves.
- **Fix it** in `renovate.json`: `"composerIgnorePlatformReqs": ["ext-*", "lib-*", "php+"]`. `php+` ignores only the upper bound, so a package that needs a newer PHP is still refused; plain `php` ignores both. The list replaces Renovate's default, so repeat `ext-*` and `lib-*`. Do this only where the install ignores the same requirement, for example `--ignore-platform-req=php` in the Dockerfile, and remove both when the blocking package allows the version.
- **Packages that require each other at the same version** need one `packageRules` entry with a `groupName`: a single-package update of `scheb/2fa-*` did not resolve, all three together did ([PR 986](https://github.com/lufox-digital/timetracker/pull/986)). If one of them is a major update and another is not, Renovate's default `separateMajorMinor` still splits the group; set it to `false` in that rule.

### A version that lives outside an image tag needs a custom manager

Renovate's built-in managers read image tags, actions and lock files. A version stated as `ARG APP_VERSION=1.2.3`, as a Compose default (`${APP_VERSION:-1.2.3}`), in `.env.example`, in a CI `env:` block or in a README table is invisible to them, so the application itself is the one dependency no bot ever proposes — while its base images update weekly. A `customManagers` entry of `customType: regex` closes that; the points that cost a detour in `netresearch/moodle-docker` (PR #94):

- **One manager per file shape, the same `depNameTemplate`.** Put the pair that must move together in one `matchStrings` entry spanning both lines, and capture a pinned commit as `currentDigest`. Give that manager `autoReplaceStringTemplate` (`ARG V={{{newValue}}}\nARG COMMIT={{{newDigest}}}`) so both lines are rewritten together — a version bump with the old pin fails the integrity check on the next build. Whether Renovate's default replacement would also rewrite the digest was not measured; the template removes the question. For a `github-tags` datasource on an *annotated* tag the digest Renovate returns is the commit, not the tag object (checked: `344232c…`, not `f9158b1…`), which is what `git ls-remote <repo> 'refs/tags/vX^{}'` gives.
- **Add a `packageRules` entry with `groupName` for the dependency.** Separate managers that share a `depName` are not guaranteed to land in one update, and an auto-merged patch PR that changes the Compose defaults but not the Dockerfile leaves a stack that refuses to start when the two disagree. CodeRabbit raised this on the PR; the lookup had already shown one branch name, but that is an accident of naming and `groupName` makes it a rule.
- **Automerge patch only.** `matchUpdateTypes: ["patch"]` with `automerge: true`, and for minor and major `automerge: false` plus the label your auto-merge workflow refuses (the `netresearch/.github` reusable skips `deps-no-automerge` and `deps-major`). A reusable that trusts every Renovate PR merges a minor release the moment the checks pass unless the label is there.
- **`managerFilePatterns` is the current key; older Renovate calls it `fileMatch`.** `npx renovate-config-validator` resolved to 37.x here and answered `Custom Manager contains disallowed fields: managerFilePatterns`; `npx --package renovate@latest renovate-config-validator` (44.x) accepted the same file. Run the validator from the version the hosted app runs, not from whatever `npx` cached.

Verify before opening the PR, locally, without changing tracked files (the `run.json` log is an untracked file, so keep it out of the commit):

```bash
GITHUB_COM_TOKEN=$(gh auth token) LOG_FORMAT=json LOG_LEVEL=debug RENOVATE_ONBOARDING=false \
  npx -y renovate@latest --platform=local --dry-run=lookup > run.json
jq -c 'select(.msg|test("packageFiles with updates")) | .config.regex[]
       | {file:.packageFile, deps:[.deps[]|{currentValue,currentDigest,updates}]}' run.json
```

That proves extraction: every occurrence listed, digest captured. It cannot show an update while the tree is already current, so prove the positive case on a copy **outside any repository** with the version and pin set back one release (the repository's own `renovate.json` would otherwise be discovered and the comparison measures the wrong pair): the lookup must offer the next release with the right `newDigest`, and one `branchName` for every occurrence (with `groupName` set it is `renovate/<group>`; the `groupName` field itself printed `null` in the lookup output, so read the branch name, not that field). What a local lookup does not exercise is the file rewrite and the merge; those only happen in the hosted run, so say so in the PR.

### Changing how a tool is installed must keep it tracked

Replacing the install form of a dependency — an action by `go install`, an image by a downloaded binary, a registry release by a git pin — often moves it out of every manager Renovate runs. The old form was tracked by a built-in manager (`github-actions`, `dockerfile`, …); the new line is plain text that nothing reads. Losing automatic updates that way is a regression, not a footnote for the PR body.

Before opening such a change, name the manager that tracks the new form, and prove it with the local lookup above, narrowed to that manager (`RENOVATE_ENABLED_MANAGERS=custom.regex` for a custom one; for a built-in manager, read `.config.<manager>[]`, e.g. `.config.dockerfile[]`, instead of `.config.regex[]` in the `jq` filter): the dependency must appear as extracted, and on a copy set back one version, an update must be proposed. netresearch/.github#504 moved gosec from the `securego/gosec` action to a `go install` at a commit on gosec's `master`, and said in the PR that Renovate would no longer bump it; netresearch/.github#505 restored the updates with a `customType: regex` manager on `datasourceTemplate: git-refs`, whose `currentValue` is the branch name and `currentDigest` the pinned commit.

### Hash-pinned `requirements.lock` files Renovate cannot regenerate

A Python sidecar that pins `requirements.txt` and keeps a separate `--hash`-pinned `requirements.lock` beside it, made by hand rather than by a manager Renovate runs, breaks on every Python update: Renovate bumps `requirements.txt` and leaves the lock as it is, so the check comparing the two fails on every such PR. If that check is not required and the PR automerges, the disagreement lands on `main`. netresearch/t3x-nr-llm#1005 merged that way: `requirements.txt` then said `transformers==5.19.0`, the lock still said 5.17.0, and the image went on installing 5.17.0.

The durable fix is a lock Renovate maintains itself:

- **uv:** `pyproject.toml` plus `uv.lock`; Renovate's `pep621` manager regenerates `uv.lock` on each update (netresearch/t3x-nr-llm#1138).
- **pip-compile:** Renovate's `pip-compile` manager, which regenerates the output file with the command it reads from that file's header. Its `managerFilePatterns` is empty by default, so it has to be pointed at the output `.txt` file, and the file must keep pip-compile's default header. The manager parses that header strictly (`lib/modules/manager/pip-compile/common.ts`), and `uv pip compile` headers count too:
  - The header must name the input file, for example `requirements/tests.in`. A lock compiled from stdin (`-`) is rejected, because `-` reads as an unknown option.
  - Every option that takes an argument must use the `--option=value` form: `--output-file=requirements/tests.txt`, `--python-version=3.12`. `-o` and `--option value` stop the manager. For uv, `--universal` and `--generate-hashes` are accepted.
  - So compile with exactly the form the header should carry: `uv pip compile --universal --generate-hashes --python-version=3.12 --output-file=requirements/tests.txt requirements/tests.in`. uv keeps the existing pins of the output file, so switching an old header to this form changes only the header and the `# via` comments.
  - `pip_requirements` is no substitute for a hash lock. With `--hash` lines it updates through `hashin`, which rewrites the pins already in the file but never adds a transitive dependency a new release introduces; the next `--require-hashes` install then fails. Its default pattern also misses files in a `requirements/` folder (`requirements/tests.txt`) and names without "requirements" (`pip-audit.txt`), so such a lock is not updated at all until a manager is pointed at it.
  - A transitive pin that is not in the `.in` file gets a security fix only through lock-file maintenance ("refresh pip-compile outputs" on the Dependency Dashboard). Renovate's global default leaves lock-file maintenance off, but the `pip-compile` manager turns it on in its own defaults, with Renovate's default schedule of "before 4am on monday", so once a week. A critical advisory against such a pin can need a manual `--upgrade-package <name>` before then.

Until then, a single bump can be finished by hand. When PyPI lists the same base requirements for the old and the new version, only the package's own entry and its wheel hash change in the lock. Compare both from PyPI's JSON API, and take the hash from there rather than from a local download:

```bash
set -euo pipefail
PKG=transformers; OLD=5.17.0; NEW=5.19.0
# Fail closed: a failed request or an unexpected body must stop here, never
# reach the comparison as an empty list that reads as "identical".
meta() { curl -fsS "https://pypi.org/pypi/$PKG/$1/json"; }
reqs() { jq -r 'if (.info | has("requires_dist")) then (.info.requires_dist // [])
                else error("no requires_dist in the PyPI response") end
                | map(select(test("extra ==") | not)) | sort | .[]' <<<"$1"; }
old_json=$(meta "$OLD"); new_json=$(meta "$NEW")
old_reqs=$(reqs "$old_json"); new_reqs=$(reqs "$new_json")
if diff <(printf '%s\n' "$old_reqs") <(printf '%s\n' "$new_reqs"); then
  echo "base requirements identical"
fi
jq -er '.urls[] | select(.packagetype == "bdist_wheel") | "\(.filename) sha256:\(.digests.sha256)"' <<<"$new_json"
```

If `diff` prints anything, the dependency set moved with the package (for this pair it does: `huggingface-hub` changes its range), and the lock has to be regenerated rather than edited.

### Migrating from Dependabot to Renovate

Renovate replaces Dependabot only where Renovate **runs**. A `renovate.json` in the tree is a declaration, not a run: on `netresearch` (2026-09-24), 27 of 137 repositories with a Renovate config had no Renovate PR in three months, most none since the onboarding wave of February 2025 — one had lost its onboarding merge in a history rewrite. Switching Dependabot off there leaves the repository with no update bot at all.

1. **Measure activity per repository, not config presence.**

   ```bash
   gh pr list -R ORG/REPO --author app/renovate --state all --limit 1 \
     --json createdAt --jq '.[0].createdAt // "never"'
   ```

   Query per repository. The search API (`search/issues?q=org:ORG+author:app/renovate`) stops at 1,000 results, so an org-wide tally of an active bot is truncated. Treat "no PR in ~3 months" as unproven, not as quiet: keep Dependabot there until Renovate is shown to work.

2. **Security updates** are usually held on by an enforced org code-security configuration, so the per-repo `DELETE …/automated-security-fixes` answers 422. Attach a variant configuration with `dependabot_security_updates: disabled` to the proven repositories only — see `security-config.md`, "An `enforced` configuration blocks per-repo changes". Keep `dependabot_alerts` enabled: Renovate's `vulnerabilityAlerts` reads them to open its security PRs. Recent version-update PRs do not prove that path, so check both halves before disabling:

   ```bash
   # The Renovate app may read the alerts (expect "read")
   gh api orgs/ORG/installations \
     --jq '.installations[] | select(.app_slug=="renovate") | .permissions.vulnerability_alerts'
   # The effective config enables vulnerabilityAlerts — the org preset, or
   # a repo renovate.json that overrides it
   gh api repos/ORG/renovate-config/contents/default.json --jq .content | base64 -d \
     | jq '.vulnerabilityAlerts'
   ```

3. **Version updates** (`.github/dependabot.yml`): the file often carries decisions, not just a schedule. Port each into `renovate.json` before deleting the file:

   | In `dependabot.yml` | In `renovate.json` |
   |---|---|
   | `ignore: dependency-name: X, versions: [">= 6.1"]` | `packageRules: [{matchPackageNames: ["X"], allowedVersions: "< 6.1"}]` |
   | `ignore: update-types: [version-update:semver-major, version-update:semver-minor]` on one ecosystem | `packageRules: [{matchManagers: ["docker-compose"], matchUpdateTypes: ["major","minor"], enabled: false}]` |
   | ecosystem owned by Dependabot on purpose (a split between the bots) | remove the matching `enabled: false` rule from `renovate.json` |

   Read the history of both files first (`gh api "repos/ORG/REPO/commits?path=.github/dependabot.yml"`): a split between the bots usually has an issue behind it, and the PR should name the decision it reverses.

4. **Template-managed repositories:** a `dependabot.yml` kept on purpose is listed under `intentional-drift` in `.github/template.yaml`; remove that entry together with the file. Check that no `netresearch/.github` template ships a `dependabot.yml`, or the drift check re-adds it.

5. **Prose:** grep the repository for "Dependabot" — Dockerfile comments, lint-config rationales and OpenSSF badge evidence name the updater and turn false with the file.

### A deliberate version cap needs a matching `allowedVersions` rule

Renovate reads a hand-set cap such as `"rector/rector": "^2.0 <2.6.4"` as an ordinary range. When the excluded version is the newest, it proposes widening the range — `<2.6.5` — which re-admits exactly the version the cap was set against, and with auto-merge on the cap disappears without a human seeing the PR. In one shared-workflow repository that happened two days after the cap was set, and the next CI run on `main` went red.

State the exclusion where Renovate reads policy, in the same commit as the cap, and lift rule and cap together once upstream ships the fix:

```json
{
  "packageRules": [
    {
      "description": "<version> breaks <what> (<upstream issue URL>); lift together with the cap in composer.json",
      "matchPackageNames": ["rector/rector"],
      "allowedVersions": "<2.6.4"
    }
  ]
}
```

### A dependency pass covers the runtime requirements and the bot's open branches

Raising the toolchain (PHPStan, Rector, PHPUnit) and the language floor is half a dependency update; the runtime `require` block decides whether anyone can install the package. In three libraries such a pass left `phpdocumentor/reflection-docblock` at `^5.3.0` while `typo3/cms-extbase ^14.3` requires `^6.0.3`, so no TYPO3 14 project could install them, and falling back to the previous major did not help because it carried the same constraint. Before declaring the pass done:

- Read every entry of `require` against the current majors of what the package's consumers run.
- Read the bot's open branches and PRs. Renovate has already computed what is stale and names the constraint to adopt, so an unmerged `renovate/<package>-<major>.x` branch is an unread finding.

```bash
git ls-remote --heads origin 'renovate/*'    # the remote's branches, not stale local refs
gh pr list --author app/renovate --state open --json number,title,headRefName
```

### Auto-merge Configuration (Recommended)

**IMPORTANT:** Use `platformAutomerge: true` to leverage Renovate's bypass permissions:

```json
{
  "$schema": "https://docs.renovatebot.com/renovate-schema.json",
  "extends": ["config:recommended"],
  "automergeType": "pr",
  "platformAutomerge": true,
  "packageRules": [
    {
      "matchUpdateTypes": ["patch", "minor", "pin", "digest"],
      "automerge": true
    }
  ]
}
```

| Setting | Value | Purpose |
|---------|-------|---------|
| `automergeType` | `"pr"` | Merge via PR (not branch) for visibility |
| `platformAutomerge` | `true` | Use GitHub's auto-merge (Renovate enables it) |
| `automerge` | `true` | Enable auto-merge for matching packages |

### GitHub Actions digest pinning — exempt org-owned resources (last-match-wins)

Renovate applies the **last matching `packageRule`**, so rule order decides pinning. If a repo opts into `helpers:pinGitHubActionDigests` (which SHA-pins *all* actions), an exemption for org-owned resources placed only in a *shared* preset is overridden by the later opt-in preset — and Renovate SHA-pins your own reusable workflows (`org/.github/...@main` → `@<sha>`), which are meant to track a branch so fixes reach every consumer without a per-repo digest bump.

Put the exemption where it wins:

- **Repo-level** — in the repo's own `packageRules` (evaluated after all `extends`):

  ```json
  {
    "matchManagers": ["github-actions"],
    "matchPackageNames": ["myorg/**"],
    "pinDigests": false
  }
  ```

- **Better, org-wide** — a bundled sub-preset that extends the pin preset and applies the exemption *after* it, so consumers just `extends: ["github>myorg/renovate-config:pinning"]` and cannot omit or mis-order it:

  ```json
  {
    "extends": ["github>myorg/renovate-config", "helpers:pinGitHubActionDigests"],
    "packageRules": [
      { "matchManagers": ["github-actions"], "matchPackageNames": ["myorg/**"], "pinDigests": false }
    ]
  }
  ```

A shared-preset exemption alone gives false confidence: it is silently overridden the moment a repo extends the pin preset after it. This surfaced when Renovate auto-merged a PR that SHA-pinned an `org/.github` reusable workflow against the org's stated policy.

## Auto-merge Workflow

### Auto-merge Decision Matrix

| Repository Configuration | Workflow Pattern | Key Difference |
|--------------------------|------------------|----------------|
| Merge queue enabled | GraphQL `enqueuePullRequest` | Adds PR to queue, queue handles merge |
| Branch protection (no queue) | `gh pr merge --auto` | Enables auto-merge, GitHub merges when checks pass |
| No branch protection | `gh pr merge --rebase` | Direct merge, no waiting |

### Renovate vs Dependabot Auto-merge

| Capability | Renovate | Dependabot |
|------------|----------|------------|
| Native auto-merge | ✅ `platformAutomerge` | ❌ Needs workflow |
| Bypass permissions | ✅ When in bypass list | ❌ Via `GITHUB_TOKEN` only |
| Lock file maintenance | ✅ Built-in | ❌ Manual |
| Who enables auto-merge | `app/renovate` | `app/github-actions` |

**Critical difference:** When Renovate enables auto-merge via `platformAutomerge`, it appears as `enabledBy: app/renovate` and can use bypass permissions. When a workflow enables auto-merge, it appears as `enabledBy: app/github-actions` which may NOT have bypass permissions.

### GitHub Actions Auto-merge (Dependabot Only)

For Renovate PRs, let Renovate handle auto-merge via `platformAutomerge`. Only use workflows for Dependabot:

```yaml
# .github/workflows/auto-merge-deps.yml
# For Renovate: Only approve (Renovate handles auto-merge via platformAutomerge)
# For Dependabot: Approve and enable auto-merge
name: Auto-merge dependency PRs

on:
  pull_request_target:
    types: [opened, synchronize, reopened]

permissions: {}

jobs:
  auto-merge:
    runs-on: ubuntu-latest
    # The bot must be the PR author (user.login) AND the actor of the event
    # (github.actor). The author alone lets a human push to a bot branch, or a
    # human reopen, get approved and merged unreviewed. github.actor keeps the
    # original actor on a re-run. zizmor's bot-conditions audit flags every
    # github.actor check; here it only narrows the author check.
    if: >- # zizmor: ignore[bot-conditions] -- in addition to the author check
      (github.event.pull_request.user.login == 'dependabot[bot]' ||
       github.event.pull_request.user.login == 'renovate[bot]') &&
      (github.actor == 'dependabot[bot]' ||
       github.actor == 'renovate[bot]')
    permissions:
      contents: write
      pull-requests: write

    steps:
      - name: Harden Runner
        uses: step-security/harden-runner@v2
        with:
          egress-policy: audit

      - name: Dependabot metadata
        id: metadata
        if: github.event.pull_request.user.login == 'dependabot[bot]'
        uses: dependabot/fetch-metadata@v2
        with:
          github-token: "${{ secrets.GITHUB_TOKEN }}"

      - name: Auto-approve PR
        run: gh pr review --approve "$PR_URL"
        env:
          PR_URL: ${{ github.event.pull_request.html_url }}
          GH_TOKEN: ${{ secrets.GITHUB_TOKEN }}

      # Only enable auto-merge for Dependabot PRs
      # Renovate handles its own auto-merge via platformAutomerge
      - name: Enable auto-merge (Dependabot only)
        if: github.event.pull_request.user.login == 'dependabot[bot]'
        run: gh pr merge --auto --merge "$PR_URL"
        env:
          PR_URL: ${{ github.event.pull_request.html_url }}
          GH_TOKEN: ${{ secrets.GITHUB_TOKEN }}
```

### GitHub Actions Auto-merge (Merge Queue)
```yaml
# .github/workflows/auto-merge-deps.yml
# Use when: Repository has merge queue enabled
# IMPORTANT: mergeMethod is NOT a valid argument for enqueuePullRequest
name: Auto-merge dependency PRs

on:
  pull_request_target:
    types: [opened, synchronize, reopened]

permissions:
  contents: write
  pull-requests: write

jobs:
  auto-merge:
    runs-on: ubuntu-latest
    # The bot must be the PR author (user.login) AND the actor of the event
    # (github.actor). The author alone lets a human push to a bot branch, or a
    # human reopen, get approved and merged unreviewed. github.actor keeps the
    # original actor on a re-run. zizmor's bot-conditions audit flags every
    # github.actor check; here it only narrows the author check.
    if: >- # zizmor: ignore[bot-conditions] -- in addition to the author check
      (github.event.pull_request.user.login == 'dependabot[bot]' ||
       github.event.pull_request.user.login == 'renovate[bot]') &&
      (github.actor == 'dependabot[bot]' ||
       github.actor == 'renovate[bot]')
    steps:
      - name: Auto-approve PR
        run: gh pr review --approve "$PR_URL"
        env:
          PR_URL: ${{ github.event.pull_request.html_url }}
          GH_TOKEN: ${{ secrets.GITHUB_TOKEN }}

      - name: Add to merge queue
        env:
          GH_TOKEN: ${{ secrets.GITHUB_TOKEN }}
          PR_NODE_ID: ${{ github.event.pull_request.node_id }}
        run: |
          gh api graphql -f query='
            mutation($pullRequestId: ID!) {
              enqueuePullRequest(input: {pullRequestId: $pullRequestId}) {
                mergeQueueEntry { id }
              }
            }' -f pullRequestId="$PR_NODE_ID"
```

## Branch Protection Configuration

### Required Status Checks - CRITICAL

**Check names MUST match exactly.** Matrix jobs produce names with suffixes:

| Workflow Definition | Actual Check Name |
|---------------------|-------------------|
| `job-name:` | `job-name` |
| `name: job (${{ matrix.variant }})` | `job (variant-value)` |

**Example:** If workflow has:
```yaml
jobs:
  smoke-test:
    strategy:
      matrix:
        variant: [minimal, full]
    name: smoke-test (${{ matrix.name }})
```

Branch protection must list:
- `smoke-test (minimal)`
- `smoke-test (full)`

NOT just `smoke-test`.

### Bypass Permissions for Auto-merge

Add Renovate and Dependabot to bypass list:

```bash
gh api repos/OWNER/REPO/branches/main/protection/required_pull_request_reviews -X PATCH \
  --input - << 'EOF'
{
  "dismiss_stale_reviews": false,
  "require_code_owner_reviews": false,
  "required_approving_review_count": 1,
  "bypass_pull_request_allowances": {
    "apps": ["dependabot", "renovate"]
  }
}
EOF
```

### Code Owner Reviews - AVOID with Auto-merge

**Problem:** `require_code_owner_reviews: true` blocks auto-merge even when the bot is in the bypass list.

| Setting | Effect on Auto-merge |
|---------|---------------------|
| `require_code_owner_reviews: false` | ✅ Works - any approval counts |
| `require_code_owner_reviews: true` | ❌ Blocked - `github-actions` approval doesn't satisfy code owner requirement |

**Why:** Bypass permissions only apply at merge time, but GitHub's `mergeStateStatus` shows `BLOCKED` before that, preventing auto-merge from being attempted.

**Solution:** Disable `require_code_owner_reviews` for repos with dependency auto-merge:

```bash
gh api repos/OWNER/REPO/branches/main/protection/required_pull_request_reviews -X PATCH \
  -f require_code_owner_reviews=false
```

### Merge Strategy Requirements

| Branch Protection Setting | Allowed Merge Methods |
|---------------------------|----------------------|
| `required_linear_history: true` | Rebase only (`--rebase`) |
| `required_linear_history: false` | Merge, squash, or rebase |

If you see "Merge method X is not allowed", check:
```bash
gh api repos/OWNER/REPO/branches/main/protection --jq '.required_linear_history'
```

### Strict Status Checks

With `strict: true`, PRs must be up-to-date with main before merging:

```bash
# Check if strict is enabled
gh api repos/OWNER/REPO/branches/main/protection/required_status_checks --jq '.strict'
```

**Impact:** After one PR merges, others become "behind" and need rebasing. Renovate handles this automatically via `@renovate rebase` or its scheduling.

## Troubleshooting Auto-merge

### PR Shows BLOCKED Despite Passing Checks

1. **Check names mismatch:**
   ```bash
   # Get actual check names from PR
   gh api graphql -f query='query($owner:String!,$repo:String!,$pr:Int!){
     repository(owner:$owner,name:$repo){
       pullRequest(number:$pr){
         commits(last:1){nodes{commit{statusCheckRollup{contexts(first:50){
           nodes{...on CheckRun{name conclusion}}
         }}}}}
       }
     }
   }' -f owner=OWNER -f repo=REPO -F pr=NUMBER --jq '.data.repository.pullRequest.commits.nodes[0].commit.statusCheckRollup.contexts.nodes[].name'

   # Compare with required checks
   gh api repos/OWNER/REPO/branches/main/protection/required_status_checks --jq '.checks[].context'
   ```

2. **Code owner reviews required:**
   ```bash
   gh api repos/OWNER/REPO/branches/main/protection/required_pull_request_reviews --jq '.require_code_owner_reviews'
   ```

3. **Branch behind main:**
   ```bash
   gh api graphql -f query='query{repository(owner:"OWNER",name:"REPO"){
     pullRequest(number:PR){mergeStateStatus}
   }}' --jq '.data.repository.pullRequest.mergeStateStatus'
   # BEHIND = needs rebase
   ```

### Workflow Not Triggering

**Problem:** Multiple PRs merged rapidly may skip push events for subsequent commits.

**Solution:** Add `workflow_dispatch` for manual triggering:
```yaml
on:
  push:
    branches: [main]
  workflow_dispatch:  # Allow manual trigger
```

Then trigger manually:
```bash
gh workflow run build.yml --repo OWNER/REPO --ref main
```

### CI Cannot Push to Protected Branch

**Error:** `GH006: Protected branch update failed - Changes must be made through a pull request`

**Cause:** Workflow tries to push directly to main (e.g., lock file updates).

**Solution:** Use Renovate's `lockFileMaintenance` instead of CI pushing directly:
```json
{
  "lockFileMaintenance": {
    "enabled": true,
    "schedule": ["before 6am on monday"]
  }
}
```

### Auto-merge Enabled by Wrong Actor

**Problem:** Auto-merge shows `enabledBy: github-actions` instead of `enabledBy: renovate`.

**Impact:** `github-actions` may not have bypass permissions.

**Solution:** For Renovate PRs, don't enable auto-merge in workflows. Let Renovate handle it via `platformAutomerge: true`.

### Merge Method Mismatch in Auto-merge Workflow

**Error:** `Merge method 'rebase' is not allowed on this repository` (or squash/merge)

**Cause:** The auto-merge workflow uses `--rebase` but the repository only allows merge commits (or vice versa).

**Diagnosis:**
```bash
# Check which merge methods are allowed
gh api repos/OWNER/REPO --jq '{merge: .allow_merge_commit, squash: .allow_squash_merge, rebase: .allow_rebase_merge}'
```

**Solution:** Update the workflow's merge command to match:
```yaml
# Use the method that matches repo settings:
run: gh pr merge --auto --merge "$PR_URL"   # if allow_merge_commit: true
run: gh pr merge --auto --squash "$PR_URL"  # if allow_squash_merge: true
run: gh pr merge --auto --rebase "$PR_URL"  # if allow_rebase_merge: true
```

### Bot Detection Needs the Author AND the Actor

**Problem:** A check on one field lets the wrong pull request through.

**Cause:** `github.event.pull_request.user.login` is the PR author and never changes. `github.actor` is whoever caused the event: a human who pushes to a `renovate/*` branch or reopens a bot PR becomes the actor, while the author stays the bot. On a re-run `github.actor` keeps the original actor; only `github.triggering_actor` changes ([GitHub contexts reference](https://docs.github.com/en/actions/reference/workflows-and-actions/contexts)).

- `github.actor` alone can be satisfied by a bot push on top of attacker commits; zizmor's `bot-conditions` audit flags it.
- `user.login` alone approves and merges a human's push to a bot branch without review.

**Solution:** Require both. zizmor still flags the `github.actor` half; suppress it inline after the block-scalar indicator, which keeps the parsed expression unchanged:
```yaml
if: >- # zizmor: ignore[bot-conditions] -- in addition to the author check
  (github.event.pull_request.user.login == 'dependabot[bot]' ||
   github.event.pull_request.user.login == 'renovate[bot]') &&
  (github.actor == 'dependabot[bot]' ||
   github.actor == 'renovate[bot]')
```

The org reusable `netresearch/.github/.github/workflows/auto-merge-deps.yml` checks both. When a local workflow is replaced by a reusable, compare every condition of the old job with the reusable's: netresearch/docker-ftp-server#132 dropped a local `github.actor` check this way, and the reusable lacked it until netresearch/.github#526.

### The gitleaks Action Fails on Dependabot/Renovate PRs

**Error:** `gitleaks-action@v2` fails with a license error on bot PRs.

**Cause:** `gitleaks-action@v2` requires a `GITLEAKS_LICENSE` secret for organization repositories, and Dependabot runs with restricted secret access — it can only read secrets prefixed with `DEPENDABOT_`. So the scan cannot be licensed on exactly the PRs that need it.

**Solution:** Call the org reusable, which runs betterleaks. (This is the third-party scan in your workflow, not GitHub's own secret scanning, which is configured per repository and unaffected.) It is OSS, needs no license, and therefore has no bot-PR failure mode — no secret is passed to it at all:
```yaml
jobs:
  gitleaks:
    uses: lufox-digital/.github/.github/workflows/betterleaks.yml@main
```

Do not skip the scan for bot PRs: a dependency update can carry a secret like any other change. For known false positives, add a `.gitleaks.toml` allowlist — the repo's own file is honoured, so tune it there rather than disabling the job.

### One False Positive Turns the Scan Red on Every Open PR

**Error:** `gitleaks / Secret Scanning` fails on pull requests whose diff contains nothing secret-like, including other people's.

**Cause:** the reusable runs `betterleaks git` over the checked-out history, and on a pull request that history includes every branch the checkout fetched — in practice, commits of other open PRs. The generic rules match prose as readily as code: `generic-api-key` fired on a SECURITY.md sentence in which the plural of "key" was followed by a comma and then a long cipher name — keyword, separator, long token. (This page names the pattern instead of quoting it, because a quote would trip the same rule.) One such commit on one branch made the scan red on all five open PRs of the repository, among them an unrelated one by another author. Code scanning shows the finding with `commit_sha` of the offending commit, which is how you find the branch.

**Solution:**
- Reword the line so no separator and long token follow the keyword, and **replace the commit** (amend or rebase, then `git push --force-with-lease`). A follow-up commit leaves the matching text in history, and the history scan keeps finding it.
- Check before pushing with the scanner version the reusable pins, over the branch's own commits only: `betterleaks git . --log-opts="origin/main..HEAD" --redact`. Scanning the old and the new wording as two files (`betterleaks dir`) confirms the rewording actually clears the rule.
- Re-run the red scans on the other PRs **after** each run has finished: `gh run rerun --job <job-database-id>` answers `cannot be rerun` while its run is still in progress (the database ID, not the number in the Actions URL: `gh run view <run-id> --json jobs --jq '.jobs[] | {name, databaseId}'`). Once it has finished, `gh run rerun <run-id> --failed` also re-runs the aggregate job ("All security checks") that went red only because the scan did.
- Prefer rewording over an allowlist entry: a path allowlist on `SECURITY.md` or a regex for the phrase would also hide a real key pasted into that file later.
- Where the commit cannot be replaced — it is already on `main` — ignore that one finding by fingerprint in `.gitleaksignore` at the repository root (betterleaks reads `.betterleaksignore` if it exists and `.gitleaksignore` only otherwise, so a repository keeps one of the two). Unlike a `.gitleaks.toml` allowlist, which suppresses a rule or path everywhere, a fingerprint names one finding in one commit: `<commit-sha>:<file-path>:<rule-id>:<line>`, one per line, for example `e3f7fe2451e80ba75af6b02f8fe843f76dfe82c6:docs/sonarcloud.md:curl-auth-user:228`. The ignore file is committed like any other file, so the history scan reads it too: keep it to bare fingerprint lines, with no comment that quotes or paraphrases the flagged text.

### Pre-existing PRs Don't Auto-merge

**Problem:** PRs opened before the auto-merge workflow was added don't get auto-merged.

**Cause:** The workflow triggers on `opened`, `synchronize`, and `reopened`. Pre-existing PRs already had their `opened` event.

**Solution:** Either:
1. Comment `@dependabot rebase` or `@renovate rebase` to trigger a `synchronize` event
2. Close and reopen the PR to trigger `reopened`
3. Manually merge the pre-existing PRs

### GITHUB_TOKEN Cannot Modify Workflow Files

**Problem:** Auto-merge fails for PRs that update `.github/workflows/` files.

**Cause:** `GITHUB_TOKEN` (OAuth `gho_*` tokens) lack the `workflows` scope and cannot push or merge changes to workflow files. This is a GitHub security restriction.

**Solution:** The `auto-merge-direct.yml` template includes a check for workflow file changes and skips auto-merge for those PRs, leaving a comment instead:
```yaml
- name: Check for workflow file changes
  run: |
    WORKFLOW_FILES=$(gh pr diff "$PR_URL" --name-only | grep -E '^\\.github/workflows/' || true)
    if [ -n "$WORKFLOW_FILES" ]; then
      echo "modifies_workflows=true" >> "$GITHUB_OUTPUT"
    fi

- name: Merge PR
  if: steps.check-workflows.outputs.modifies_workflows != 'true'
  run: gh pr merge --rebase "$PR_URL"
```

PRs modifying workflow files require manual merge by a repository admin.

### Nameless `package.json` Pollutes the Lockfile With the Worktree Dir Name

**Problem:** Working on a Dependabot/Renovate npm PR in a git worktree (e.g. `fix-dependabot-npm-uuid/`) and running `npm install` produces a spurious `package-lock.json` change — the root package `"name"` flips to the worktree directory name — that a reviewer or CI flags as an unrelated diff.

**Cause:** When `package.json` has **no `name` field**, npm falls back to stamping the **checkout directory name** into `package-lock.json` as the root package name. In the git worktree convention, the checkout dir is *branch-named* (e.g. `fix-dependabot-npm-uuid`) rather than the repo name, so every `npm install` rewrites the lockfile's `name` to whatever branch folder you happen to be in.

```jsonc
// package-lock.json after `npm install` in a worktree named fix-dependabot-npm-uuid/
{
  "name": "fix-dependabot-npm-uuid",   // ← polluted: was absent / repo name before
  "lockfileVersion": 3,
  ...
}
```

**Solution:** Add an explicit `name` field to `package.json` so npm stops deriving it from the directory:
```jsonc
// package.json
{
  "name": "my-repo",
  "version": "1.0.0",
  ...
}
```

The lockfile `name` then stays stable regardless of which worktree folder you run `npm install` in. This bites specifically in git worktree workflows; a plain clone (dir == repo name) masks it.

## Enforcing Signed Commits + DCO Without Blocking the Bots

Requiring **signed commits** (`required_signatures`) and/or **DCO sign-off** across repos collides head-on with dependency automation, because bot commits are typically **unsigned** and carry **no `Signed-off-by`**:

- `required_signatures` has **no bot exemption** — it applies to every commit. Renovate commits pushed over git are unverified; Dependabot commits are *inconsistently* signed (some `verification.verified=true`, some `unsigned` in the same org). So turning it on blocks those PRs.
- DCO requires a `Signed-off-by` trailer bots don't add — a naive DCO gate blocks **every** Dependabot/Renovate PR.

Verify the blast radius before flipping anything on:

```bash
# Are bot commits signed?
gh api "repos/OWNER/REPO/commits?per_page=40" \
  --jq '[.[]|select(.commit.author.name|test("dependabot|renovate";"i"))][0]
        | {verified:.commit.verification.verified, signoff:(.commit.message|test("Signed-off-by"))}'
```

**A working recipe (per repo — GitHub Free has no org-level rulesets, so there is no org-wide shortcut):**

1. **Make Renovate sign.** Set `platformCommit: enabled` in the shared Renovate preset (or repo config). Renovate then creates commits through the GitHub API, which GitHub signs → `verified`.
2. **Drop Dependabot** where signatures are required — it can't be made to sign reliably. Standardise on Renovate (which now signs). This also ends the double-manager problem if both were configured.
3. **Exempt bots from DCO**, not from signatures. A reusable DCO check with a bot-login allowlist (`dependabot[bot],renovate[bot],github-actions[bot]`) lets bot PRs pass while still requiring humans to `git commit -s`. (Bots stay unsigned-off but are allowlisted; they are *signed* via step 1.)
4. **Enforce.** `required_signatures` via classic protection `POST repos/OWNER/REPO/branches/main/protection/required_signatures`, or — on repos with **no classic protection** (rulesets only) — a ruleset rule `{"type":"required_signatures"}`. Add the DCO check as a required context the same way (classic `required_status_checks` or a `required_status_checks` ruleset rule).

Note the classic `PATCH …/required_status_checks` **404s** ("Required status checks not enabled") when that component isn't already configured — add the check via a ruleset instead, which works regardless of classic protection.
## Cross-repo release race: dependent PR CI resolves composer too early

When repo B depends on a version of repo A that was *just* released, the order is: merge the upstream PR → tag → **wait for A's release workflow AND the package registry (Packagist) to publish** → only then act on the dependent PR in B (push commits to its branch, or flip it from draft to ready). Doing either earlier gives a CI run whose composer/npm resolve step reads stale registry metadata — every dependency-installing job fails at once. That failure pattern (all jobs red at the install step, right after an upstream release) is pure timing: re-run the checks, don't debug the PR.

## Dependabot alert dismissal: 280-character comment cap

`gh api -X PATCH repos/OWNER/REPO/dependabot/alerts/N` rejects a `dismissed_comment` over 280 characters with HTTP 422 (`Only 280 characters are allowed`) — check `${#COMMENT}` before the call. Valid `dismissed_reason` values: `fix_started`, `inaccurate`, `no_bandwidth`, `not_used`, `tolerable_risk` (use `not_used` for "vulnerable code not in execution path").

## Org Dependabot alerts: no advisory filter, and an unknown parameter is ignored

`GET /orgs/ORG/dependabot/alerts` cannot filter by GHSA or CVE ID. The [endpoint documentation](https://docs.github.com/en/rest/dependabot/alerts?apiVersion=2022-11-28#list-dependabot-alerts-for-an-organization) lists `classification`, `state`, `severity`, `ecosystem`, `package`, `epss_percentage`, `artifact_registry_url`, `artifact_registry`, `has`, `assignee`, `runtime_risk`, `scope` and `relationship`, plus sorting and paging; `ghsa_id` and `cve_id` exist only in the response. A `ghsa=` parameter is silently ignored and the call returns every open alert of the organisation: measured on `netresearch` 2026-10-22, 331 rows with `&ghsa=GHSA-6q48-6c7w-9gw2` and 331 without. Narrow by package and filter the advisory client-side:

```bash
gh api --paginate "orgs/ORG/dependabot/alerts?state=open&package=certifi&per_page=100" \
  --jq '.[] | select(.security_advisory.ghsa_id=="GHSA-6q48-6c7w-9gw2") | "\(.repository.full_name) #\(.number)"'
```

## Merging the workflow-file bot PRs that auto-merge skipped

The "GITHUB_TOKEN Cannot Modify Workflow Files" section above explains why auto-merge skips these PRs. To land them by hand: clone and merge locally — SSH (`git clone git@github.com:…`) is the reliable path in environments without a working credential helper (HTTPS works only when credentials are explicitly available). For repos with several workflow PRs, merge them one at a time — they typically touch the same files.

## Updating GitHub Actions versions: fetch the latest from the API, never guess

```bash
gh api 'repos/OWNER/REPO/tags?per_page=1' --jq '.[0] | "\(.name) \(.commit.sha)"'
```

Verify the SHA is valid AND that it is the latest version (a valid SHA of an old tag passes review while staying outdated), then update ALL occurrences across `.github/workflows/*.yml`, not just the failing one.

## `composer audit` flags a transitive CVE nothing can bump — mirror the audit-ignore

A transitive package can be pinned below its fixed version by a direct dependency you don't control (e.g. `firebase/php-jwt < 7` held back by an OAuth lib's constraint, which is itself pinned by a wrapper library). No `composer update` in the app repo can fix that. The default branch usually already tolerates the CVE via `config.audit.ignore` in `composer.json` — mirror the identical entry onto the diverging branch: JSON-only, lock untouched, no behavior change. Verify with the exact CI command (`composer audit --locked …` → exit 0, advisory listed as "ignored"). The real fix — releasing the pinning library with a loosened constraint — is a separate effort; don't block the immediate green on it.

## `pnpm/action-setup` must run BEFORE `actions/setup-node` with `cache: "pnpm"`

`actions/setup-node` with pnpm caching resolves the pnpm executable at setup time — if `pnpm/action-setup` hasn't run yet, it fails with `Unable to locate executable: pnpm`. Order the steps pnpm-first in any workflow using both.

## Migrating to bun: the reusable audit still runs `npm audit`

`netresearch/.github/.github/workflows/node-audit.yml` accepts `package-manager: bun`, but its bun path only installs with bun: it then synthesizes a lockfile with `npm i --package-lock-only --ignore-scripts` and gates on `npm audit --audit-level=…`. npm's resolver is stricter than bun's, so a peer-dependency conflict that `bun install` resolves can fail that step with `ERESOLVE`, and `npm audit` and `bun audit` can report different findings or severities. A green `bun audit` locally therefore does not predict the gate — reproduce it with the same two npm commands. Such a failure can predate the migration: check whether the npm path is already red on `main` before blaming the switch.

Pin the third-party actions the migration adds (`oven-sh/setup-bun` and the like) by commit SHA in the first commit that adds them. SonarCloud's `githubactions:S7637` ("External GitHub Actions and workflows should be pinned to a commit hash") flags a tag-pinned line, and SonarCloud also reports it to GitHub code scanning (tool `SonarCloud`), where the alert stays until a new analysis clears it. The org's own reusables stay `@main` (see `reusable-workflow-pitfalls.md`, "Own reusables stay `@main`").

## Dependabot does not see `bun.lock` — submit it to the dependency graph

GitHub's dependency graph parses `package-lock.json`, `yarn.lock` and `pnpm-lock.yaml`, but not `bun.lock` ([supported ecosystems](https://docs.github.com/en/code-security/reference/supply-chain-security/dependency-graph-supported-package-ecosystems)). For a bun project it reads only `package.json`, so no transitive package and no resolved version reaches Dependabot alerts. "0 open alerts" in a bun repository therefore says nothing about the packages in its lock file.

The fix is the org reusable `netresearch/.github/.github/workflows/bun-dependency-submission.yml@main`. It reads every `bun.lock` with syft and posts the result to the Dependency Submission API. Call it on every push to the default branch. The calling job must grant `contents: write`, which the API requires; without it the run ends in `startup_failure`. The workflow header carries the caller snippet.

What to expect after the first run:

- Alerts that were invisible appear at once. On 2026-11-16, six of seven newly submitting repositories gained 21 alerts this way. Fix them like any other transitive advisory (next paragraph), through Renovate or a manual PR.
- syft marks every package as `runtime` and does not reproduce the direct/indirect split, so an alert no longer tells you whether the package is a dev-only tool.
- `contents: write` on the caller job raises an OpenSSF Scorecard `TokenPermissionsID` alert. The permission is required by the API, so dismiss it as won't fix and name the API in the comment.
- The binary `bun.lockb` is not readable. Migrate with `bun install --save-text-lockfile` first, then delete `bun.lockb` and commit the removal; bun keeps the binary file until it is removed.

Fixing a transitive advisory in a bun repository: before adding an `overrides` entry, read the overrides that already exist. An override added for an older advisory keeps holding its package after the reason is gone. In timetracker, an override `seroval: ^1.6.8` held seroval at 1.6.8 while solid-js 1.9.19 asked for `~1.6.11`; removing the override let solid-js resolve the patched 1.6.12 (timetracker#946). Prefer, in order: update the parent within its range, raise the direct dependency, and add a narrow override only when neither works. When no release of the parent accepts the patched version (typedoc 0.28.20 still requires `minimatch ^10`, which has no fix for GHSA-g3hv-75wg-m249), forcing it through an override can break the tool. Then check whether the vulnerable code path is reachable in this project with the inputs it actually gets. Dismiss only when it is not (`tolerable_risk` or `not_used`), and name that reason and the upstream PR that will fix it in the comment; a reachable advisory stays open.
