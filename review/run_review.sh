#!/usr/bin/env bash
# Runs the Claude review for one PR. Reads what `github_review.py prepare` left
# (/tmp/prev-review.md, /tmp/open-threads.json); writes /tmp/review.md,
# /tmp/inline.json and /tmp/resolved.json for `github_review.py post` — or
# /tmp/review-error.txt if claude -p fails.
#
# Env: CLAUDE_CODE_OAUTH_TOKEN, GH_TOKEN, PR, REPO, REVIEW_MODEL, REVIEW_EFFORT.
# Optional: GRAFANA_URL + GRAFANA_SERVICE_ACCOUNT_TOKEN (and mcp-grafana on PATH)
# give Claude read-only Grafana tools (grafana/mcp.json, grafana/prompt.md).
# Optional: EKS_DEV_AWS_* / EKS_PROD_AWS_* (credentials of the EKS review role in
# that account) and mcp-proxy-for-aws on PATH give Claude read-only EKS tools per
# account (eks/mcp.json → mcp__eks__*, eks/mcp-prod.json → mcp__eks_prod__*).
# Optional: ORG_READ_TOKEN (GitHub App token, contents + pull requests read on the
# org's repos) lets Claude read other Bird-Buddy repos (org/prompt.md).
# Run from the checked-out PR repo (the model reads its files and CLAUDE.md).
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [ -z "${CLAUDE_CODE_OAUTH_TOKEN:-}" ]; then
  echo "::warning::ORG_ANTHROPIC_TEAM_TOKEN not available to this repo — skipping review."
  exit 0
fi

prompt="$(sed -e "s|{{PR}}|${PR}|g" -e "s|{{REPO}}|${REPO}|g" "$here/prompt.md")"
tools="Bash(gh pr view:*),Bash(gh pr diff:*),Read,Grep,Glob,Write"
mcp_configs=()

# Read-only tools only; mcp.json also starts the server with --disable-write.
grafana_tools="search_dashboards get_dashboard_summary get_dashboard_panel_queries list_datasources get_datasource
  query_prometheus list_prometheus_metric_names list_prometheus_label_names list_prometheus_label_values list_prometheus_metric_metadata
  query_loki_logs query_loki_stats query_loki_patterns list_loki_label_names list_loki_label_values"
if [ -n "${GRAFANA_URL:-}" ] && [ -n "${GRAFANA_SERVICE_ACCOUNT_TOKEN:-}" ] && command -v mcp-grafana >/dev/null; then
  mcp_configs+=("$here/grafana/mcp.json")
  for t in $grafana_tools; do tools+=",mcp__grafana__$t"; done
  prompt+=$'\n\n'"$(cat "$here/grafana/prompt.md")"
  echo "Grafana tools: on"
else
  echo "Grafana tools: off (no GRAFANA_URL / ORG_GRAFANA_VIEW_TOKEN, or mcp-grafana missing)"
fi

# Read-only tools without pod logs, CloudWatch logs/metrics or IAM; mcp.json also
# starts the proxy with --read-only, and the role's IAM policy allows nothing more.
# One MCP server per account, each with its own AWS profile (eks-dev, eks-prod)
# in a credentials file Claude may not read (--disallowedTools below). The
# credentials are removed from the environment before Claude starts.
eks_tools="list_eks_resources describe_eks_resource get_eks_insights get_eks_vpc_config
  list_api_versions list_k8s_resources read_k8s_resource get_k8s_events search_eks_documentation"
eks_dir="${RUNNER_TEMP:-/tmp}/eks-aws"
mkdir -p "$eks_dir" && chmod 700 "$eks_dir"
export AWS_SHARED_CREDENTIALS_FILE="$eks_dir/credentials" AWS_CONFIG_FILE="$eks_dir/config"
: >"$AWS_SHARED_CREDENTIALS_FILE" && : >"$AWS_CONFIG_FILE" && chmod 600 "$AWS_SHARED_CREDENTIALS_FILE" "$AWS_CONFIG_FILE"
eks_on=()
# eks_account <server> <profile> <account>; reads EKS_<ACCOUNT>_AWS_* from the env.
eks_account() {
  local key="EKS_${3}_AWS_ACCESS_KEY_ID" secret="EKS_${3}_AWS_SECRET_ACCESS_KEY" session="EKS_${3}_AWS_SESSION_TOKEN"
  [ -n "${!key:-}" ] && [ -n "${!secret:-}" ] && command -v mcp-proxy-for-aws >/dev/null || return 0
  printf '[%s]\naws_access_key_id = %s\naws_secret_access_key = %s\naws_session_token = %s\n' \
    "$2" "${!key}" "${!secret}" "${!session:-}" >>"$AWS_SHARED_CREDENTIALS_FILE"
  local cfg="$here/eks/mcp.json"
  [ "$1" = eks ] || cfg="$here/eks/mcp-prod.json"
  mcp_configs+=("$cfg")
  for t in $eks_tools; do tools+=",mcp__${1}__$t"; done
  eks_on+=("$1")
}
eks_account eks eks-dev DEV
eks_account eks_prod eks-prod PROD
unset EKS_DEV_AWS_ACCESS_KEY_ID EKS_DEV_AWS_SECRET_ACCESS_KEY EKS_DEV_AWS_SESSION_TOKEN \
  EKS_PROD_AWS_ACCESS_KEY_ID EKS_PROD_AWS_SECRET_ACCESS_KEY EKS_PROD_AWS_SESSION_TOKEN
if [ "${#eks_on[@]}" -gt 0 ]; then
  prompt+=$'\n\n'"$(cat "$here/eks/prompt.md")"
  echo "EKS tools: on (${eks_on[*]})"
else
  echo "EKS tools: off (no ORG_EKS_REVIEW_ROLE_ARN / ORG_EKS_REVIEW_PROD_ROLE_ARN credentials, or mcp-proxy-for-aws missing)"
fi

# Claude's gh uses the org read token, which must cover this repo too (gh pr
# view/diff), so it's used only when the App is installed here. The job's own
# GH_TOKEN stays for everything outside Claude. `*` in the rule, not `:*`: the
# path continues without a space.
claude_gh_token="$GH_TOKEN"
if [ -n "${ORG_READ_TOKEN:-}" ] && GH_TOKEN="$ORG_READ_TOKEN" gh api "repos/$REPO" --silent 2>/dev/null; then
  claude_gh_token="$ORG_READ_TOKEN"
  tools+=",Bash(gh api repos/Bird-Buddy/*),Bash(gh search code *)"
  prompt+=$'\n\n'"$(cat "$here/org/prompt.md")"
  echo "Org repo reads: on"
else
  echo "Org repo reads: off (no ORG_REVIEW_READ_APP_CLIENT_ID / ORG_REVIEW_READ_APP_KEY, a public repo, or the App isn't installed on $REPO)"
fi

mcp_args=(--strict-mcp-config)
[ "${#mcp_configs[@]}" -eq 0 ] || mcp_args+=(--mcp-config "${mcp_configs[@]}")

# The job may request GitHub OIDC tokens (for the EKS role, fetched in an earlier
# step). Claude doesn't need to: without these it can't assume any other role
# that trusts this repo.
unset ACTIONS_ID_TOKEN_REQUEST_URL ACTIONS_ID_TOKEN_REQUEST_TOKEN

# stream-json logs every tool call (summarised below); its last line is the same
# result object --output-format json gives, kept in /tmp/claude-out.json.
status=0
GH_TOKEN="$claude_gh_token" claude -p "$prompt" \
  --model "$REVIEW_MODEL" \
  --effort "$REVIEW_EFFORT" \
  --output-format stream-json --verbose \
  "${mcp_args[@]}" \
  --allowedTools "$tools" \
  --disallowedTools "Read(//proc/**),Read(/$eks_dir/**),mcp__eks__get_pod_logs,mcp__eks__get_cloudwatch_logs,mcp__eks_prod__get_pod_logs,mcp__eks_prod__get_cloudwatch_logs" > /tmp/claude-stream.jsonl || status=$?
jq -c 'select(.type == "result")' /tmp/claude-stream.jsonl 2>/dev/null | tail -n 1 > /tmp/claude-out.json || true
cat /tmp/claude-out.json

# A failed run (e.g. the seat's usage limit) leaves a reason for `github_review.py post`
# to note on the PR, instead of the review silently not appearing.
if [ "$status" -ne 0 ] || [ ! -s /tmp/claude-out.json ] || [ "$(jq -r '.is_error // false' /tmp/claude-out.json 2>/dev/null)" = true ]; then
  reason="$(jq -r '.result // empty' /tmp/claude-out.json 2>/dev/null | head -c 300 || true)"
  [ -n "$reason" ] || reason="$(tail -c 300 /tmp/claude-stream.jsonl 2>/dev/null || true)"
  echo "${reason:-claude exited with status $status}" > /tmp/review-error.txt
  echo "::warning::Claude review failed: $(head -n 1 /tmp/review-error.txt)"
fi

tool_uses='select(.type == "assistant") | .message.content[]? | select(.type == "tool_use")'
echo "===== TOOLS USED ====="
jq -r "$tool_uses | .name" /tmp/claude-stream.jsonl 2>/dev/null | sort | uniq -c | sort -rn || true
echo "===== MCP CALLS (Grafana, EKS) ====="
jq -r "$tool_uses | select(.name | startswith(\"mcp__\")) | \"\(.name | ltrimstr(\"mcp__\")) \(.input | tostring | .[:300])\"" \
  /tmp/claude-stream.jsonl 2>/dev/null || true

echo "===== OTHER REPO READS ====="
jq -r "$tool_uses | select(.name == \"Bash\") | .input.command // empty | select(test(\"^gh (api repos/Bird-Buddy/|search code)\")) | .[:300]" \
  /tmp/claude-stream.jsonl 2>/dev/null || true

echo "===== TOKEN USAGE / COST (claude -p) ====="
jq '{num_turns, duration_ms, total_cost_usd, usage: {input_tokens: .usage.input_tokens, output_tokens: .usage.output_tokens, cache_creation_input_tokens: .usage.cache_creation_input_tokens, cache_read_input_tokens: .usage.cache_read_input_tokens}}' /tmp/claude-out.json 2>/dev/null || tail -5 /tmp/claude-out.json
