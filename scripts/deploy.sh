#!/usr/bin/env bash
# bynk-deploy helper. Invoked by action.yml as `deploy.sh <phase>`, one phase
# per composite step. Inputs arrive as INPUT_* environment variables; nothing
# is interpolated into the shell by the workflow.
set -euo pipefail

phase="${1:?usage: deploy.sh <check|secrets|plan|deploy|smoke|revert|lock|lock-pr|cleanup>}"

# The arguments every `bynk deploy` invocation shares, so the plan step and the
# deploy step can never disagree about what they are describing.
common_args() {
  args=()
  if [ -n "${INPUT_ENVIRONMENT:-}" ]; then
    args+=(--env "${INPUT_ENVIRONMENT}")
  fi
  if [ -n "${INPUT_CONTEXT:-}" ]; then
    args+=(--context "${INPUT_CONTEXT}")
  fi
  if [ -n "${SECRETS_FILE:-}" ]; then
    args+=(--secrets-file "${SECRETS_FILE}")
  fi
  if [ "${INPUT_FORCE_SECRETS:-false}" = "true" ]; then
    args+=(--force)
  fi
  if [ -n "${INPUT_EXTRA_ARGS:-}" ]; then
    local extra
    # Newlines become spaces first: `read` stops at the first one, which would
    # silently drop every line of a `|` block after the first.
    read -ra extra <<<"$(tr '\n' ' ' <<<"${INPUT_EXTRA_ARGS}")"
    if [ "${#extra[@]}" -gt 0 ]; then
      args+=(-- "${extra[@]}")
    fi
  fi
}

# Refuse a Bynk whose `bynk test` has no --smoke.
require_smoke() {
  local help
  # Read whole first: `grep -q` closing the pipe early would trip pipefail.
  help="$(bynk test --help 2>/dev/null || true)"
  if ! grep -q -- '--smoke' <<<"$help"; then
    echo "::error::smoke needs a Bynk release with \`bynk test --smoke\` (0.461.1 or later); this one has none. Set version to a newer release."
    exit 1
  fi
}

# Refuse a Bynk that has no `bynk revert`.
require_revert() {
  if ! bynk revert --help >/dev/null 2>&1; then
    echo "::error::revert-on-smoke-failure needs a Bynk release with \`bynk revert\`; this one has none. Set version to a newer release."
    exit 1
  fi
}

# The Cloudflare credentials, from an input or else the caller's `env:`.
export_cloudflare() {
  export CLOUDFLARE_API_TOKEN="${INPUT_CLOUDFLARE_API_TOKEN:-${CLOUDFLARE_API_TOKEN:-}}"
  if [ -n "${INPUT_CLOUDFLARE_ACCOUNT_ID:-}" ]; then
    export CLOUDFLARE_ACCOUNT_ID="${INPUT_CLOUDFLARE_ACCOUNT_ID}"
  fi
}

# Write a possibly multi-line value to $GITHUB_OUTPUT.
set_output() {
  local name="$1" value="$2" delim
  delim="EOF_$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
  {
    echo "${name}<<${delim}"
    echo "${value}"
    echo "${delim}"
  } >>"$GITHUB_OUTPUT"
}

case "$phase" in
  check)
    dir="${INPUT_WORKING_DIRECTORY:-.}"
    if [ ! -d "$dir" ]; then
      echo "::error::working-directory \`${dir}\` does not exist"
      exit 1
    fi
    if [ ! -f "${dir}/bynk.toml" ]; then
      echo "::error::no bynk.toml in \`${dir}\` — set working-directory to the Bynk project root"
      exit 1
    fi
    for pair in "dry-run=${INPUT_DRY_RUN:-false}" "force-secrets=${INPUT_FORCE_SECRETS:-false}" \
      "smoke=${INPUT_SMOKE:-false}" "smoke-unsafe=${INPUT_SMOKE_UNSAFE:-false}" \
      "revert-on-smoke-failure=${INPUT_REVERT_ON_SMOKE_FAILURE:-false}"; do
      case "${pair#*=}" in
        true | false) ;;
        *)
          echo "::error::${pair%%=*} must be \`true\` or \`false\`, not \`${pair#*=}\`"
          exit 1
          ;;
      esac
    done
    case "${INPUT_PLAN_FORMAT:-json}" in
      json | text) ;;
      *)
        echo "::error::plan-format must be \`text\` or \`json\`, not \`${INPUT_PLAN_FORMAT}\`"
        exit 1
        ;;
    esac
    # Refused here rather than after the deploy, when it is too late to help.
    if [ "${INPUT_SMOKE:-false}" = "true" ] && [ -z "${INPUT_SMOKE_TARGET:-${INPUT_ENVIRONMENT:-}}" ]; then
      echo "::error::smoke needs a target: set smoke-target to a [test.targets] name in bynk.toml, or environment to one"
      exit 1
    fi
    # Refused here: a revert with no smoke could never run.
    if [ "${INPUT_REVERT_ON_SMOKE_FAILURE:-false}" = "true" ] && [ "${INPUT_SMOKE:-false}" != "true" ]; then
      echo "::error::revert-on-smoke-failure needs smoke: \"true\", since a failing smoke is what triggers the revert"
      exit 1
    fi
    ;;

  secrets)
    # Mask every value before it can reach a log, parsing the same way the
    # driver does: skip blanks and `#` comments, allow an `export ` prefix,
    # split on the first `=`, trim, and strip one layer of matching quotes.
    while IFS= read -r raw || [ -n "$raw" ]; do
      line="$(sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' <<<"$raw")"
      case "$line" in
        "" | "#"*) continue ;;
      esac
      line="${line#export }"
      case "$line" in
        *=*) ;;
        *) continue ;; # the driver reports the malformed line by number
      esac
      value="$(sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' <<<"${line#*=}")"
      if [ -n "$value" ]; then
        echo "::add-mask::${value}"
        if [ "${#value}" -lt 4 ]; then
          echo "::warning::secret \`${line%%=*}\` has a value under 4 characters; masking it hides every occurrence of that text in the log"
        fi
      fi
      if [ "${#value}" -ge 2 ]; then
        first="${value:0:1}" last="${value: -1}"
        if { [ "$first" = '"' ] || [ "$first" = "'" ]; } && [ "$first" = "$last" ]; then
          inner="${value:1:${#value}-2}"
          if [ -n "$inner" ]; then
            echo "::add-mask::${inner}"
          fi
        fi
      fi
    done <<<"${INPUT_SECRETS}"

    umask 077
    file="$(mktemp "${RUNNER_TEMP:-/tmp}/bynk-secrets.XXXXXX")"
    # Published first, so the cleanup step can find the file even if a later
    # line here fails.
    echo "path=${file}" >>"$GITHUB_OUTPUT"
    chmod 600 "$file"
    printf '%s\n' "${INPUT_SECRETS}" >"$file"
    ;;

  plan)
    # Always a dry run, always JSON: offline, side-effect free on Cloudflare,
    # and the source of the `plan` and `contexts` outputs for real deploys too.
    # A smoke the installed Bynk can't run is refused before the deploy.
    if [ "${INPUT_SMOKE:-false}" = "true" ] && [ "${INPUT_DRY_RUN}" != "true" ]; then
      require_smoke
      if [ "${INPUT_REVERT_ON_SMOKE_FAILURE:-false}" = "true" ]; then
        require_revert
      fi
    fi
    common_args
    plan_file="$(mktemp "${RUNNER_TEMP:-/tmp}/bynk-plan.XXXXXX")"
    echo "::group::bynk deploy --dry-run"
    trap 'rm -f "$plan_file"; echo "::endgroup::"' EXIT
    status=0
    bynk deploy --dry-run --format json ${args[@]+"${args[@]}"} >"$plan_file" || status=$?
    if [ "$status" -ne 0 ]; then
      cat "$plan_file"
      echo "::error::bynk deploy --dry-run failed (exit ${status}); see the log above"
      exit "$status"
    fi
    if [ "${INPUT_DRY_RUN}" = "true" ]; then
      if [ "${INPUT_PLAN_FORMAT:-json}" = "text" ]; then
        bynk deploy --dry-run --format short ${args[@]+"${args[@]}"}
      else
        cat "$plan_file"
      fi
    fi
    set_output plan "$(cat "$plan_file")"
    # Node rather than jq: this action always installs Node, not always jq.
    contexts="$(node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")).order.join(" "))' "$plan_file")"
    echo "contexts=${contexts}" >>"$GITHUB_OUTPUT"
    ;;

  deploy)
    common_args
    # An input wins; otherwise keep whatever the caller set in `env:`.
    export_cloudflare
    if [ -z "${CLOUDFLARE_API_TOKEN}" ]; then
      echo "::error::a real deploy needs a Cloudflare token: set cloudflare-api-token, or CLOUDFLARE_API_TOKEN in env (only a dry run can go without it)"
      exit 1
    fi
    echo "::group::bynk deploy"
    trap 'echo "::endgroup::"' EXIT
    status=0
    bynk deploy --yes ${args[@]+"${args[@]}"} || status=$?
    if [ "$status" -ne 0 ]; then
      echo "::error::bynk deploy failed (exit ${status}); contexts that landed stay deployed — fix the cause and re-run"
      exit "$status"
    fi
    ;;

  smoke)
    # `--against` reads the target's URLs from [test.targets] in bynk.toml and
    # its secrets from the environment, and refuses one marked production.
    target="${INPUT_SMOKE_TARGET:-${INPUT_ENVIRONMENT:-}}"
    : "${target:?smoke needs smoke-target or environment}"
    require_smoke
    # No tsc on PATH is fine: the driver runs the TypeScript it is tested
    # against through npx, which setup-node provides.
    args=(--smoke --against "$target")
    if [ "${INPUT_SMOKE_UNSAFE:-false}" = "true" ]; then
      args+=(--smoke-unsafe)
    fi
    # Take answers only from what this job deployed (#79): for the first seconds
    # after a deploy some requests still reach the version before it. A Bynk
    # without the option runs the smoke as before.
    if [[ "$(bynk test --help 2>/dev/null || true)" == *--deployed* ]]; then
      args+=(--deployed "${INPUT_ENVIRONMENT:-default}")
    else
      echo "::notice::this Bynk's smoke test can't tell which version answered, so a broken release can pass just after a deploy; 1.3.0 or later can"
    fi
    echo "::group::bynk test ${args[*]}"
    trap 'echo "::endgroup::"' EXIT
    status=0
    bynk test "${args[@]}" || status=$?
    if [ "$status" -ne 0 ]; then
      if [ "${INPUT_REVERT_ON_SMOKE_FAILURE:-false}" = "true" ]; then
        echo "::error::the smoke test of \`${target}\` failed (exit ${status}); reverting — see the log above"
      else
        echo "::error::the smoke test of \`${target}\` failed (exit ${status}); the deploy stays in place — see the log above"
      fi
      exit "$status"
    fi
    ;;

  revert)
    # After a failed smoke. The job fails whatever happens here: a reverted
    # deploy is still a failed one, and a refused revert leaves the release in
    # place. `bynk revert` runs its own safety checks and refuses rather than
    # roll back unsafely; that refusal is reported, not worked around.
    export_cloudflare
    if [ -z "${CLOUDFLARE_API_TOKEN}" ]; then
      echo "::error::revert needs a Cloudflare token: set cloudflare-api-token, or CLOUDFLARE_API_TOKEN in env"
      set_output reverted false
      set_output revert-refused-reason "no Cloudflare token"
      exit 1
    fi
    args=()
    if [ -n "${INPUT_ENVIRONMENT:-}" ]; then
      args+=(--env "${INPUT_ENVIRONMENT}")
    fi
    if [ -n "${INPUT_CONTEXT:-}" ]; then
      args+=(--context "${INPUT_CONTEXT}")
    fi
    out="$(mktemp "${RUNNER_TEMP:-/tmp}/bynk-revert.XXXXXX")"
    echo "::group::bynk revert --yes ${args[*]}"
    status=0
    # tee streams the log as it happens, so a cancelled rollback still shows
    # how far it got, and keeps the file the refusal reason is read from.
    bynk revert --yes ${args[@]+"${args[@]}"} 2>&1 | tee "$out" || status="${PIPESTATUS[0]}"
    echo "::endgroup::"
    if [ "$status" -eq 0 ]; then
      rm -f "$out"
      set_output reverted true
      set_output revert-refused-reason ""
      echo "::warning::the smoke test failed and the deploy was reverted. The lock steps below record what is live now; the smoke's own writes, if any, are not undone."
      exit 0
    fi
    # `bynk revert` exits 1 for a refusal and for an error alike, and ends a
    # refusal with "Refused: nothing was changed.", so the reasons are read from
    # the plan's own lines, "  <check> <subject> refused: <code>: <why>", joined
    # by "; ". Anything else is an error, whose last line says what went wrong.
    # Colour codes are dropped, and any leading `::` is defanged so the text
    # can't be read as a workflow command.
    plain="$(sed -e $'s/\033\\[[0-9;]*m//g' "$out")"
    reason="$(sed -n -E 's/^  [^ ]+ +[^ ]+ +refused: +//p' <<<"$plain" | awk 'NR > 1 { printf "; " } { printf "%s", $0 }')"
    outcome=refused
    if [ -z "$reason" ]; then
      outcome=failed
      reason="$(grep -v '^[[:space:]]*$' <<<"$plain" | tail -n 1 || true)"
    fi
    reason="$(sed -e 's/^[[:space:]]*//' -e 's/^:*//' <<<"$reason")"
    rm -f "$out"
    : "${reason:=bynk revert exited ${status} without a message}"
    set_output reverted false
    set_output revert-refused-reason "$reason"
    # A refusal changes nothing. An error can come part-way through several Workers.
    live="The release stays live."
    [ "$outcome" = refused ] || live="Check what is live: see the log above."
    echo "::error::the revert of \`${INPUT_ENVIRONMENT:-the deploy}\` ${outcome} (exit ${status}): ${reason%.}. ${live}"
    exit "$status"
    ;;

  lock)
    # The action never commits. It only says when the committed ledger is
    # stale, which matters even after a failed run: a KV namespace created
    # before the failure is recorded only here.
    changed=false
    if [ -f bynk.toml ] && git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
      if [ -n "$(git status --porcelain -- bynk.deploy.lock)" ]; then
        changed=true
        echo "::warning file=${INPUT_WORKING_DIRECTORY%/}/bynk.deploy.lock::bynk.deploy.lock changed during this deploy. Commit it: it holds the KV namespace ids and deployed-context records every later deploy relies on."
      fi
    fi
    echo "changed=${changed}" >>"$GITHUB_OUTPUT"
    ;;

  lock-pr)
    # Opens (or updates) the pull request that commits the lock files this
    # deploy changed, onto the branch it deployed. The commits go through the
    # contents API, so they are made as the token's owner (a GitHub App's bot)
    # with no git identity or push credentials on the runner. The branch is
    # reset to the deployed commit each time, so a later deploy's lock replaces
    # an unmerged one, and merging it deploys again with nothing to record.
    : "${GH_TOKEN:?lock-pr needs lock-pr-token}"
    repo="${GITHUB_REPOSITORY:?}"
    if [ "${GITHUB_REF_TYPE:-branch}" != branch ]; then
      echo "::warning::bynk.deploy.lock changed, but ${GITHUB_REF_NAME:-this ref} is not a branch to open a pull request against. Commit it by hand."
      exit 0
    fi
    base="${GITHUB_REF_NAME:?}"
    dir="${INPUT_WORKING_DIRECTORY:-.}"
    dir="${dir%/}"; dir="${dir#./}"
    [ "$dir" = . ] && dir=""
    branch="bynk-deploy/lock"
    [ -n "${INPUT_ENVIRONMENT:-}" ] && branch="${branch}-${INPUT_ENVIRONMENT}"
    [ -n "$dir" ] && branch="${branch}-$(tr -c 'A-Za-z0-9._\n-' '-' <<<"$dir")"

    files=()
    for f in bynk.deploy.lock bynk.schema.lock; do
      [ -f "$f" ] && [ -n "$(git status --porcelain -- "$f")" ] && files+=("$f")
    done
    if [ "${#files[@]}" -eq 0 ]; then
      echo "No lock file changed; nothing to propose."
      exit 0
    fi

    if gh api "repos/${repo}/git/ref/heads/${branch}" >/dev/null 2>&1; then
      gh api -X PATCH "repos/${repo}/git/refs/heads/${branch}" -f sha="${GITHUB_SHA:?}" -F force=true >/dev/null
    else
      gh api -X POST "repos/${repo}/git/refs" -f ref="refs/heads/${branch}" -f sha="${GITHUB_SHA:?}" >/dev/null
    fi
    run_url="${GITHUB_SERVER_URL:-https://github.com}/${repo}/actions/runs/${GITHUB_RUN_ID:-0}"
    for f in "${files[@]}"; do
      path="${dir:+${dir}/}${f}"
      sha="$(gh api "repos/${repo}/contents/${path}?ref=${branch}" --jq .sha 2>/dev/null || true)"
      gh api -X PUT "repos/${repo}/contents/${path}" \
        -f message="Record the deploy in ${path}" \
        -f content="$(base64 <"$f" | tr -d '\n')" \
        -f branch="$branch" \
        ${sha:+-f sha="$sha"} >/dev/null
    done

    title="Record the deploy in bynk.deploy.lock"
    [ -n "${INPUT_ENVIRONMENT:-}" ] && title="${title} (${INPUT_ENVIRONMENT})"
    [ -n "$dir" ] && title="${title} for ${dir}"
    url="$(gh pr list --repo "$repo" --head "$branch" --base "$base" --state open --json url --jq '.[0].url // empty')"
    if [ -z "$url" ]; then
      list="$(printf '`%s`, ' "${files[@]}")"
      url="$(gh pr create --repo "$repo" --head "$branch" --base "$base" --title "$title" --body \
        "The [deploy of ${GITHUB_SHA:0:7}](${run_url}) changed ${list%, }. Every later deploy relies on what it records, so merge this before anything else needs it. Merging deploys again, and that deploy has nothing new to record.")"
    fi
    echo "::notice::${title}: ${url}"
    echo "url=${url}" >>"$GITHUB_OUTPUT"
    ;;

  cleanup)
    if [ -n "${SECRETS_FILE:-}" ]; then
      rm -f "${SECRETS_FILE}"
    fi
    ;;

  *)
    echo "::error::deploy.sh: unknown phase \`${phase}\`"
    exit 2
    ;;
esac
