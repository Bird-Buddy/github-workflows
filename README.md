# github-workflows

Shared, reusable GitHub Actions workflows for Bird-Buddy. Define once here, call
from any repo — improve in one place and every caller gets it.

## Workflows

### `pr-review.yml` — automated Claude PR review

A concise, holistic PR review by `claude -p` on a **Team subscription seat**
(flat cost, not per-token API billing). Posts **one skimmable opinion comment**
(verdict + 🔴 blockers / 🟠 verify-before-merge / 🔵 suggestions) — no inline
comments or committable suggestions (those are fragile). It orients itself from
the **caller repo's `CLAUDE.md`**, so the same workflow fits any repo.

**Add it to a repo** — two things in the caller repo:

1. A `CLAUDE.md` (the review's context and standard — architecture, conventions,
   the failure modes that matter, what NOT to flag).
2. The secret `BB_ANTHROPIC_TEAM_TOKEN` (a `claude setup-token` Team seat token).

Then `.github/workflows/pr-review.yml`:

```yaml
name: PR review
on:
  pull_request:
    types: [opened, reopened, ready_for_review, synchronize, labeled]
jobs:
  review:
    uses: Bird-Buddy/github-workflows/.github/workflows/pr-review.yml@main
    permissions:
      contents: read
      pull-requests: write
    secrets:
      CLAUDE_CODE_OAUTH_TOKEN: ${{ secrets.BB_ANTHROPIC_TEAM_TOKEN }}
```

**Behaviour**
- Runs automatically on every non-draft, human-authored PR.
- Model: `claude-sonnet-4-6` by default. Override globally with repo Variable
  `BB_REVIEW_MODEL` (e.g. `claude-sonnet-5`). Per-PR deeper review: add the
  **`deep-review`** label → Opus 5.5 + high effort.
- Prints token usage per run (watch seat quota).

**Pinning:** `@main` tracks the latest. Pin to a tag/SHA
(`...pr-review.yml@v1`) if you want reproducible review behaviour per repo.

### `org-pr-review.yml` — the same review, org-wide (no per-repo workflow)

The same review, but run **directly** by GitHub on every PR in every repo
targeted by the org ruleset **"Claude PR review"** (Require workflows to pass →
this file, ref **`main`**). Repos need no workflow file at all.

> Ref must be a **branch**: with the `stable` tag the ruleset applied but the
> workflow never started, leaving every PR blocked. Changes to `main` are live
> for all targeted repos immediately — so `main` is protected (PR + approval).

**Layout** — the workflow is a thin shell; the logic is in `review/`:

| File | What |
|---|---|
| `review/prompt.md` | The review prompt (`{{PR}}`, `{{REPO}}` placeholders) |
| `review/restore_base_config.sh` | Pins `.claude/`, `.mcp.json`, `CLAUDE.md`, `AGENTS.md`, review rules to the **base** branch |
| `review/github_review.py prepare` | Skips a rebase-only push; gives Claude its previous summary + open threads (read-only) |
| `review/wait_for_plans.sh` | Waits (max 8 min) for the commit's Terraform plan workflows, so Claude reads their plan comments |
| `review/run_review.sh` | Runs `claude -p` → writes `/tmp/review.md`, `/tmp/inline.json`, `/tmp/resolved.json` (or `/tmp/review-error.txt`) |
| `review/grafana/` | Optional read-only Grafana MCP: server config (`mcp.json`) and when to use it (`prompt.md`, appended to the prompt) |
| `review/eks/` | Optional read-only EKS MCP: server config (`mcp.json`) and when to use it (`prompt.md`) |
| `review/org/` | Optional reads of the org's other repos: when to use them (`prompt.md`) |
| `review/github_review.py post` | Separate job: updates the summary comment, posts new inline comments, resolves fixed threads |
| `review/tests/` | Unit tests (`python3 -m unittest discover -s review/tests`) |

The workflow downloads `review/` from this repo **at the commit it runs from**
(`github.workflow_sha`), so workflow, prompt and scripts are always the same
version. **To test a change:** push a branch, point the ruleset's workflow ref at
it, open a PR in a targeted repo, then set the ref back to `main` after merging.
CI (`ci.yml`) runs actionlint, shellcheck and the unit tests on every PR here.

This only works while this repo is **public** (the download uses the target
repo's `GITHUB_TOKEN`). If it ever goes private, pass a token with read access
to this repo (e.g. `ORG_GITHUB_READ_TOKEN`) to the "Fetch review tooling" step.

- **Token:** org secret `ORG_ANTHROPIC_TEAM_TOKEN`, shared with the targeted repos.
  Missing token → warning, review skipped.
- **Per-repo rules (optional):** `.github/review.md` or `REVIEW.md` (root; same
  name Anthropic's managed Code Review uses) — extra rules for that repo only;
  they win over the generic prompt. `CLAUDE.md` is still read for context.
- **A PR can't steer its own review:** before Claude runs, `.claude/` (settings,
  hooks), `.mcp.json`, every `CLAUDE.md`/`AGENTS.md` and the review rules are
  reset to the base branch (deleted if base has none). Rule changes apply once
  merged. Without this, a hook added in a PR would run with the seat token.
- **Claude never holds a token that can write.** Two jobs: `review` (read-only
  `GITHUB_TOKEN`) runs Claude and uploads its output files as an artifact;
  `post` (write token, needed to resolve threads) runs only the tooling from
  this repo — no PR code, no Claude — and treats those files as data.
- **One summary per PR, updated in place.** The first review posts a summary
  comment (verdict + 🔴/🟠/🔵, header `Claude review`); every
  later review edits that same comment and adds a **Since last review** section
  (✅ fixed / 🆕 new). Earlier versions stay in the comment's "edited" history.
  Editing doesn't notify anyone, so a push with nothing new stays quiet.
- **Inline comments for new 🔴/🟠 only** (max 5), posted as a small review that
  links to the summary — that's the notification when something new turns up.
  Threads for findings Claude verified as fixed are **resolved**, so open threads
  are exactly what still applies. Comments on lines outside the diff are dropped
  (the finding stays in the summary); no new thread where an open bot thread
  already sits. Opt out per repo with a line `inline: off` in the review rules.
- **No committable suggestions** — the fix is explained (optionally as a plain
  code block) and the author writes it; any ```` ```suggestion ```` block is
  turned into a plain code block before posting.
- **When it runs:** on open, reopen and every push — **drafts included**. A
  ruleset-enforced workflow only fires on those events (not `ready_for_review`
  or `labeled`, whatever the workflow's `types` say), so skipping drafts would
  leave a PR marked ready unreviewed until its next push. A push whose own changes are identical to the last review
  (a plain **rebase**: compared by a fingerprint of the +/- lines, ignoring line
  numbers) skips Claude and only notes the rebase in the summary. Several pushes
  in a row cancel the older runs, so only the newest commit is reviewed.
  For a fresh review regardless, close and reopen the PR.
- **Terraform plans are part of the review.** If the commit triggered plan
  workflows (any workflow file ending in `plan.yml`/`plan.yaml`), the review waits
  for them (max 8 min, then reviews without) and reads the plan comments they
  post. Every plan change the diff doesn't explain is shown, because merging
  applies it: risky ones (a version going backwards, an unexpected
  replace/destroy) as 🟠 (🔴 for a stateful resource), the rest — e.g. an
  in-place update of a secret whose value is hidden — in an **Also applied on
  merge** section. Repos without plan workflows don't wait.
- **Grafana (optional):** with org secret `ORG_GRAFANA_VIEW_TOKEN` (a **Viewer**
  service account token) and Variable `ORG_GRAFANA_URL`, Claude gets read-only
  Grafana tools through [mcp-grafana](https://github.com/grafana/mcp-grafana)
  (pinned version + checksum; started with `--disable-write`, Loki and Prometheus
  guardrails on with a 7-day maximum range, and only the
  search/dashboard/datasource/Prometheus/Loki read tools allowed). Claude decides
  per PR whether production data would change its judgement (a threshold or
  limit, a metric/log/endpoint still in use, how often an error path fires, a
  claim about production in the PR) and checks instead of guessing. It reports
  what it checked as numbers, never raw log lines. Without the secret the review
  runs as before. Roll out per repo by giving it access to the secret and
  `ORG_GRAFANA_URL`.
- **EKS (optional):** with Variable `ORG_EKS_REVIEW_ROLE_ARN` (development) and/or
  `ORG_EKS_REVIEW_PROD_ROLE_ARN` (production) set for a repo, the review job signs
  in to AWS through GitHub OIDC as that account's role (30 min session) and
  Claude gets the [EKS MCP server](https://docs.aws.amazon.com/eks/latest/userguide/eks-mcp-introduction.html)
  through `mcp-proxy-for-aws` (pinned, `--read-only`): EKS clusters, add-ons, upgrade
  insights and Kubernetes objects. Pod logs, CloudWatch and IAM tools are not
  allowed. The role decides what it sees: it should trust only `pull_request`
  tokens from this org whose `job_workflow_ref` is this workflow on `main`, allow only `AmazonEKSMCPReadOnlyAccess`-style EKS reads, and
  be mapped to a Kubernetes group without Secrets. Claude decides per PR whether
  live cluster state matters (a version bump, NodePools, storage, a chart) and
  reports names and counts, never manifests. The OIDC token request variables are
  removed before Claude starts, so it can't sign in as any other role. Without the
  Variable the review runs as before. Roll out per repo by giving it the Variable.
  Each account is its own MCP server (`mcp__eks__*` development,
  `mcp__eks_prod__*` production) with its own AWS profile, so neither can use the
  other's credentials; the credentials file is outside the repo and denied to
  Claude's Read/Grep, and the credentials are not in Claude's environment.
- **Other repos (optional):** with org Variable `ORG_REVIEW_READ_APP_CLIENT_ID` and
  org secret `ORG_REVIEW_READ_APP_KEY` (a GitHub App with only Contents: read and
  Pull requests: read), the review job mints a short-lived read token and Claude
  may run `gh api repos/<org>/...` and `gh search code` with it: module diffs
  between tags, definitions and consumers in other repos. Install the App on
  selected repos, not all: the installation is the list of repos a review can
  read, whoever opened the PR, so keep restricted repos off it. The Variable and
  secret's selected repos decide which reviews get the token; a repo that gets
  them without the App installed reviews as before (reads off). Private repos only,
  so a public repo's review can't quote private code. Without them the review
  runs as before.
- **Tool log:** each run's log lists the tools Claude used (`TOOLS USED`) and every
  Grafana and EKS call it made (`MCP CALLS`) and every other-repo read
  (`OTHER REPO READS`), so you can see what a review looked at.
- **Credential guard:** before posting, the summary and inline comments are
  checked for token-shaped strings (seat, GitHub, Grafana, AWS access keys). On a match nothing
  is posted except a "⚠️ Not reviewed" note. Claude also can't read `/proc`.
- **Model:** org/repo Variable `BB_REVIEW_MODEL`, default `claude-sonnet-5`.
- **If Claude fails** (e.g. the seat's usage limit), the summary says so —
  "⚠️ Not reviewed at `<commit>`: …" — and the run gets a warning, instead of
  the review silently not appearing.
- **Never blocks a merge:** bot PRs and release-please PRs (branch
  `release-please--*`, opened by a plain user account) are skipped (skipped counts as passing)
  and every step after checkout is `continue-on-error`.
- **CLI version** is pinned (`CLAUDE_CODE_VERSION` in the workflow); bump it
  deliberately, like any dependency.
- Remove a repo's own `pr-review.yml` caller when it's covered by the ruleset,
  or it gets two reviews per PR.

#### Connectors at a glance

Each connector is off until a repo is given its settings (org settings → Secrets
and variables → Actions, *Selected repositories*). Details in the bullets above.

| Connector | What Claude can read | Turn it on for a repo | Lives outside GitHub | Log line |
|---|---|---|---|---|
| Grafana | Dashboards, Prometheus, Loki (read-only, 7-day max range) | secret `ORG_GRAFANA_VIEW_TOKEN` + Variable `ORG_GRAFANA_URL` | Grafana Viewer service account | `Grafana tools: on` |
| EKS | Clusters, add-ons, upgrade insights, Kubernetes objects (no Secrets, logs or IAM), per account | Variable `ORG_EKS_REVIEW_ROLE_ARN` (development) and/or `ORG_EKS_REVIEW_PROD_ROLE_ARN` (production) | IAM role trusting this workflow via OIDC; EKS access entry to a group without Secrets | `EKS tools: on (eks eks_prod)` |
| Other repos | Contents and PRs of repos the App is installed on (private repos only) | Variable `ORG_REVIEW_READ_APP_CLIENT_ID` + secret `ORG_REVIEW_READ_APP_KEY` + App installed on the repo | GitHub App (Contents: read, Pull requests: read) | `Org repo reads: on` |

Which repos have which connector lives in the org settings, not in this (public)
repo. Read it from the API rather than keeping a list by hand: a repo's
`actions/organization-variables` and `actions/organization-secrets` show what it
gets. A new connector is a `review/<name>/` folder (prompt, tool list), a step
gated on its Variable or secret, a log line, and a row here.

## Versioning (release channel)

Callers pin to the **`@stable`** channel, not `@main`:

```yaml
uses: Bird-Buddy/github-workflows/.github/workflows/pr-review.yml@stable
```

- **`main`** — development. Changes land here first and are NOT live for callers.
- **`v1`, `v2`, …** — immutable version tags (provenance + rollback). Never moved.
- **`stable`** — a moving pointer to the blessed version. Callers follow it.

**To ship a change:** merge to `main` → test (point a scratch repo at `@main` or
`@v<next>`) → cut an immutable tag `vN` → **move `stable` to `vN`**. Only then do
all callers get it.

```bash
# after merging + testing on main:
git tag -a v2 -m "v2: <what changed>" && git push origin v2
git tag -f stable v2 && git push -f origin stable   # promote → live for all callers
```

A caller that wants to opt out of the channel can pin an immutable version
(`@v1`) instead of `@stable`.

## Notes

- Secrets are **never** stored here — they live in each caller repo (or as an
  org secret) and are passed in via `secrets:`.
- The review token runs on whoever's seat the `BB_ANTHROPIC_TEAM_TOKEN` belongs
  to; its weekly quota is the shared ceiling across all repos using it.
