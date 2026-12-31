# bynk-deploy

Deploy a Bynk project to Cloudflare Workers with the `bynk deploy` driver.

The action installs Bynk (through [setup-bynk](https://github.com/bynk-lang/setup-bynk))
and Node, then runs `bynk deploy --yes` from your project root. The driver does
the whole job:

- compiles every context;
- creates KV namespaces and records their ids in `bynk.deploy.lock`;
- creates queues before the upload;
- sets secrets: a missing declared actor `auth` secret fails the deploy, and a
  missing `Secrets.get("…")` name is a warning;
- deploys contexts in Service Binding order;
- refuses a `--context` push that would ship a contract skew
  (`bynk.deploy.contract_skew`);
- writes environment-scoped config for `--env`.

See [Deploy to Cloudflare](https://bynk-lang.org/book/guides/projects-build-and-deployment/deploy-to-cloudflare/)
for the full behaviour.

## Usage

```yaml
name: Deploy
on:
  push:
    branches: [main]

permissions:
  contents: read

jobs:
  deploy:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
      - uses: bynk-lang/bynk-deploy@5f2e9d5102fbed79df318a9e70fc4b65b45127f0 # v2.4.0
        with:
          version: 1.5.1   # bynk-pin
          cloudflare-api-token: ${{ secrets.CLOUDFLARE_API_TOKEN }}
          cloudflare-account-id: ${{ secrets.CLOUDFLARE_ACCOUNT_ID }}
```

> The org requires actions pinned to a full commit SHA, so these examples name the commit for `v2.4.0` with the version in a comment, which Dependabot reads to propose updates. To pin another release, find its commit with `git ls-remote https://github.com/bynk-lang/bynk-deploy 'refs/tags/v*^{}'`.

Preview the plan without touching Cloudflare. A dry run never authenticates,
so it needs no token:

```yaml
- uses: bynk-lang/bynk-deploy@5f2e9d5102fbed79df318a9e70fc4b65b45127f0 # v2.4.0
  id: plan
  with:
    version: 1.5.1   # bynk-pin
    dry-run: "true"
    plan-format: text
- env:
    PLAN: ${{ steps.plan.outputs.plan }}
  run: echo "$PLAN" | jq '.order'
```

Deploy to a named environment:

```yaml
- uses: bynk-lang/bynk-deploy@5f2e9d5102fbed79df318a9e70fc4b65b45127f0 # v2.4.0
  with:
    version: 1.5.1   # bynk-pin
    environment: staging
    cloudflare-api-token: ${{ secrets.CLOUDFLARE_API_TOKEN }}
```

Re-push one context in a topology that is already live:

```yaml
- uses: bynk-lang/bynk-deploy@5f2e9d5102fbed79df318a9e70fc4b65b45127f0 # v2.4.0
  with:
    version: 1.5.1   # bynk-pin
    context: commerce.orders
    cloudflare-api-token: ${{ secrets.CLOUDFLARE_API_TOKEN }}
```

`context` does **not** deploy that context's dependencies. If it binds to a
context that has never been deployed, the driver refuses rather than send an
upload Cloudflare would reject. Bring a new topology up with a whole-project
deploy first.

## Secrets

Put the values in repository or environment secrets and pass them as dotenv
lines in `secrets`:

```yaml
- uses: bynk-lang/bynk-deploy@5f2e9d5102fbed79df318a9e70fc4b65b45127f0 # v2.4.0
  with:
    version: 1.5.1   # bynk-pin
    cloudflare-api-token: ${{ secrets.CLOUDFLARE_API_TOKEN }}
    cloudflare-account-id: ${{ secrets.CLOUDFLARE_ACCOUNT_ID }}
    secrets: |
      AUTH_JWT_SECRET=${{ secrets.AUTH_JWT_SECRET }}
      STRIPE_KEY=${{ secrets.STRIPE_KEY }}
```

The action:

1. masks each value with `::add-mask::`;
2. writes the content to a temporary file with mode 600;
3. passes it as `--secrets-file`;
4. deletes the file at the end of the run, even after a failure.

The action itself never echoes the content. GitHub, though, prints each step's
`with:` inputs and `env:` in the log header before any `::add-mask::` can run.
Values that come straight from `${{ secrets.* }}` are already masked by GitHub,
so they stay hidden. **A literal value, or one built from a secret (a substring,
say), appears in the log.** Only pass values that come directly from
`secrets.*`.

Every value is still masked as well. A value shorter than 4 characters gets a
warning, because masking it hides every occurrence of that text in the log.

Dotenv rules are the driver's: `#` comments, blank lines, an optional `export `
prefix, and one layer of matching quotes.

The driver also reads a value from the environment for any name it already
knows (a declared or read secret), so `env:` on the step works for those. It
never scans the environment for names.

Things to know:

- **Every name in `secrets` is set on every context in the run.** Nothing says
  which contexts read a `Secrets.get` name, so the driver sets it on all of
  them. The plan lists each one as `(supplied)`.
- **An unset declared secret fails the deploy**, naming it. In CI there is no
  prompt to fall back to.
- **Secrets are set only if absent.** Cloudflare doesn't return secret values,
  so the driver can't tell whether yours changed. Set `force-secrets: "true"`
  after rotating a value.

## The lock file

`bynk.deploy.lock` sits beside `bynk.toml` and **must be committed**. It holds
the ids Cloudflare generated or the driver allocated (KV namespaces, rate
limiters, Hyperdrive configs), the contexts that have been deployed, and the
queues created, with one section per environment. It holds no secrets.

The action never commits. After a real deploy (successful or not) it runs
`git status --porcelain -- bynk.deploy.lock`. If the file changed, the action
emits a warning and sets the `lock-changed` output to `"true"`. Commit the
change.

### Opening the pull request for you

Given `lock-pr-token`, the action proposes the commit itself whenever the lock
changed:

- It resets a `bynk-deploy/lock` branch to the deployed commit, and adds the
  changed `bynk.deploy.lock` to it, with `bynk.schema.lock` if that changed
  too. With an `environment` or a `working-directory` other than `.`, the
  branch name says which (`bynk-deploy/lock-staging-apps-web`).
- It opens a pull request onto the deployed branch, or leaves the open one,
  now updated. A later deploy's lock replaces an unmerged one.
- Merging it deploys again. That deploy has nothing new to record, so it opens
  no further pull request.

It still never pushes to the deployed branch. The commits are made through the
contents API, as the token's owner.

Use a GitHub App installation token with **Contents** and **Pull requests**
write access, minted in the job:

```yaml
- uses: actions/create-github-app-token@64ab729a6294000f5aa4a4bc0b73d1f32bc45510 # v3.3.0
  id: app-token
  with:
    client-id: ${{ secrets.BUMP_APP_ID }}
    private-key: ${{ secrets.BUMP_APP_KEY }}
    permission-contents: write
    permission-pull-requests: write
- uses: bynk-lang/bynk-deploy@5f2e9d5102fbed79df318a9e70fc4b65b45127f0 # v2.4.0
  with:
    version-file: BYNK_VERSION
    cloudflare-api-token: ${{ secrets.CLOUDFLARE_API_TOKEN }}
    cloudflare-account-id: ${{ secrets.CLOUDFLARE_ACCOUNT_ID }}
    lock-pr-token: ${{ steps.app-token.outputs.token }}
```

`GITHUB_TOKEN` won't do: a pull request it opens starts no workflows, so the
lock change would never be checked, and an organisation can forbid it opening
pull requests at all.

**CI cannot record a new id.** Some resources are identified by an id that
`bynk deploy` must write into `bynk.deploy.lock`, not by a name from your
source. Under CI the driver can't count on that id being committed, so when
`CI` is set (GitHub sets it) it refuses to make one, even with
`lock-pr-token`:

- **A KV namespace.** Cloudflare mints its id, and one created but never
  recorded is an orphan nobody can find again.
- **A rate limiter.** The ledger allocates its namespace id, and one never
  recorded would be allocated again on the next run, perhaps as another
  number, resetting its counters.
- **A Hyperdrive config.** Cloudflare mints its id. A team that deploys only
  from CI can instead name an existing config with `config_id` in
  `[deploy.hyperdrive]`.

Each refusal names the resource, for example:

```
bynk: KV namespace for `<worker>` is unrecorded; provision locally first and commit bynk.deploy.lock
bynk: the rate limiter `<binding>` of `<worker>` is unrecorded; deploy locally first and commit bynk.deploy.lock
```

Run the first deploy of each environment locally (`bynk deploy`), commit
`bynk.deploy.lock`, then let CI push later builds. CI can create queues, R2
buckets, D1 databases and Analytics datasets, declare Durable Objects and set
secrets, because all of those are identified by names that come from your
source.

## Smoke-testing the deploy

With `smoke: "true"`, a successful real deploy is followed by

```sh
bynk test --smoke --against <target>
```

which calls every `from http` route of the deployed Workers with arguments
Bynk fabricates. A case fails on a 5xx, on a status no `HttpResult` carries, or
on a body that doesn't decode as the route's declared type. That catches a
deploy that builds but doesn't answer, or a Worker that skews from the build. A
failure fails the job. **By default nothing is rolled back**: the deploy stays
in place, and the lock steps still run. See
[Reverting a failed smoke](#reverting-a-failed-smoke) to change that.

The target is a name under `[test.targets]` in `bynk.toml`: `smoke-target`, or
`environment` when that is empty. One of them must be set. List a URL for each
Worker the target serves, and the names of the secrets they verify with:

```toml
[test.targets.staging]
url.shop-orders = "https://shop-orders-staging.example.workers.dev"
url.shop-payment = "https://shop-payment-staging.example.workers.dev"
secrets = ["AUTH_JWT_SECRET"]
```

The runner reads those secrets from the environment, so set them in the
step's `env:`. The `secrets` input goes to the Workers, not to the runner.

```yaml
- uses: bynk-lang/bynk-deploy@5f2e9d5102fbed79df318a9e70fc4b65b45127f0 # v2.4.0
  env:
    AUTH_JWT_SECRET: ${{ secrets.STAGING_AUTH_JWT_SECRET }}
  with:
    version-file: BYNK_VERSION
    environment: staging
    cloudflare-api-token: ${{ secrets.CLOUDFLARE_API_TOKEN }}
    cloudflare-account-id: ${{ secrets.CLOUDFLARE_ACCOUNT_ID }}
    smoke: "true"
```

- **Only `GET` routes are called** against a target, so the smoke writes
  nothing to a shared deployment. `smoke-unsafe: "true"` calls the routes that
  write too; keep it for a staging target.
- **A production target can't be smoked.** `--against` refuses a target marked
  `production = true`, and the action doesn't work around that.
- **Only the new release may answer, from Bynk 1.3.0.** For some seconds after a
  deploy, some of Cloudflare's servers still answer with the previous version.
  The action adds `--deployed <environment>`, so an answer counts only from the
  build just deployed, and the smoke waits up to two minutes for it. An older
  Bynk can't tell, so a broken release can pass. Two deploys that differ only in
  a secret, a variable or a TypeScript binding count as the same build.
- **It covers the whole target.** With `context`, only that context is
  deployed, but the smoke still calls every Worker the target lists.
- **It needs Bynk 0.512.9 or later** (setup-bynk v2 installs `bynk` and `bynk-lsp`, not `bynkc`). Pin an earlier bynk-deploy release for older Bynk versions.
- **It needs a Bynk release with `bynk test --smoke`** (0.461.1 or later). With an
  older one, the plan step fails saying so, before anything is deployed.
- The runner needs TypeScript. Without `tsc` on `PATH`, the driver fetches
  the major version it is tested against through `npx`.

## Reverting a failed smoke

> **Use Bynk 1.3.0 or later.** With an older Bynk the smoke that triggers the
> revert can pass a broken release, answered by the previous version, and
> `bynk revert` refuses most releases of a Worker with no agents
> ([bynk#5704](https://github.com/bynk-lang/bynk/issues/5704)).

With `revert-on-smoke-failure: "true"` (it needs `smoke: "true"`), a smoke that
fails after a successful real deploy is followed by

```sh
bynk revert --env <environment> --yes
```

scoped with `--context <context>` when `context` is set. The job fails anyway,
so a reverted deploy is still red. The `reverted` output says whether the
rollback happened.

- **A revert takes a moment to reach everyone.** Like a deploy, it is live at
  once in Cloudflare's records, but some requests still get the failed release for
  a while. In live checks that lasted between 20 and 75 seconds.
- **A revert can be refused.** `bynk revert` refuses rather than roll back
  unsafely: D1 migrations applied since the target, an agent schema version
  raised over stored data, contract skew, a changed Durable Object class set,
  rotated secrets, a gradual split in progress, or a version with no
  `BYNK_DEPLOY_FACTS` record. The action then writes an `::error::`, leaves the
  release live, sets `reverted` to `false`, and puts each refused check's code
  and reason (`bynk.revert.contract_skew: …`) in `revert-refused-reason`. When
  the revert fails instead, such as on a Cloudflare error, that output holds the
  error, and the log says which Workers had already gone back. Use those outputs to notify someone or open an issue.
- **A schema bump is refused straight after the deploy.** Within the 30-minute
  settling margin after a live deploy, Bynk can't tell whether a Durable Object
  class holds data, so it refuses to revert a deploy that raised its schema
  version. That is the safe answer, not a bug.
- **A first deploy can't be reverted.** With no earlier deployment to go back
  to, the revert is refused (`bynk.revert.history_unplaceable`) and the release
  stays live.
- **A revert undoes code, not data.** With `smoke-unsafe: "true"`, whatever the
  smoke wrote stays written.
- **The lock steps still run** after a revert, so the lock pull request (or
  `lock-changed`) reflects what is live, since `bynk revert` rewrites the
  reverted Workers' contract records.
- **Credentials.** The revert uses the deploy's token. It needs "Workers
  Scripts: Edit", which the deploy needs too, and D1 read access when a D1
  database is bound.
- **It needs a Bynk release with `bynk revert`.** With an older one, the plan
  step fails saying so, before anything is deployed.

## Inputs

| Input | Default | Description |
| --- | --- | --- |
| `version` | `latest` | Bynk version (forwarded to setup-bynk). Pin it for reproducible deploys. |
| `version-file` | `""` | A file holding an exact version, such as `BYNK_VERSION`, relative to the workspace. Use this or `version`, not both. |
| `repository` | `bynk-lang/bynk` | Release repository. |
| `working-directory` | `.` | Project root. Must contain `bynk.toml`. |
| `context` | `""` | `--context`: deploy this one context, by dotted or worker name. Empty deploys every context in order. |
| `environment` | `""` | `--env`. Empty is the driver's `default` environment. |
| `dry-run` | `false` | `--dry-run`: print the plan, change nothing. Must be `true` or `false`. |
| `plan-format` | `json` | How a dry run prints the plan in the log: `text` (the driver's `short`) or `json`. The `plan` output is JSON either way. |
| `secrets` | `""` | Dotenv `NAME=value` lines, passed as `--secrets-file`. See [Secrets](#secrets). |
| `force-secrets` | `false` | `--force`: overwrite secrets that are already set. Must be `true` or `false`. |
| `extra-args` | `""` | Arguments for `wrangler deploy`, passed after `--`. Split on whitespace (newlines included, so a `|` block works), with no shell quoting. The driver rejects `--env` or `--environment` here; use `environment`. |
| `node-version` | `22` | Node.js for Wrangler. The driver requires 22 or later. |
| `cloudflare-api-token` | `""` | Cloudflare API token, set as `CLOUDFLARE_API_TOKEN`. A real deploy needs this or `CLOUDFLARE_API_TOKEN` in the step's `env:`; the input wins if both are set. A dry run needs neither. |
| `cloudflare-account-id` | `""` | Cloudflare account ID, set as `CLOUDFLARE_ACCOUNT_ID`. |
| `lock-pr-token` | `""` | A token that can push branches and open pull requests, such as a GitHub App installation token. When a real deploy changes `bynk.deploy.lock`, the action opens a pull request that commits it. See [The lock file](#the-lock-file). |
| `smoke` | `false` | After a successful real deploy, run `bynk test --smoke --against <target>` and fail the job if a case fails. See [Smoke-testing the deploy](#smoke-testing-the-deploy). Must be `true` or `false`. |
| `smoke-target` | `""` | The `[test.targets]` name to smoke. Empty uses `environment`. |
| `smoke-unsafe` | `false` | `--smoke-unsafe`: also call routes that write. Must be `true` or `false`. |
| `revert-on-smoke-failure` | `false` | After a failed smoke, run `bynk revert --env <environment> --yes`, then fail the job anyway. Needs `smoke: "true"`. See [Reverting a failed smoke](#reverting-a-failed-smoke). Must be `true` or `false`. |
| `github-token` | `${{ github.token }}` | Token for setup-bynk. |

## Outputs

| Output | Description |
| --- | --- |
| `plan` | The plan as JSON (`bynk deploy --dry-run --format json`), including `order`, each context's `kv`, `queues`, `durable_objects` (from Bynk 0.313.0; `migration` before it), `secrets` (with `origin`: `declared`, `read` or `supplied`), `secrets_complete` and `binds_to`, and any `orphans`. Set for real deploys too, from a dry run that precedes them. |
| `contexts` | Space-separated worker names in deploy order, such as `shop-payment shop-orders`. The driver pushes every context in the plan (each plan action is `deploy` or `redeploy`; none is skipped), so after a successful real deploy these are the contexts deployed. |
| `reverted` | `"true"` if a failed smoke was followed by a successful `bynk revert`, otherwise `"false"`. |
| `revert-refused-reason` | Why `bynk revert` refused or failed, when `revert-on-smoke-failure` tried one. Otherwise empty. |
| `lock-changed` | `"true"` if a real deploy changed `bynk.deploy.lock`, otherwise `"false"`. Always `"false"` for a dry run. |
| `lock-pr` | The URL of the pull request that commits the changed lock, when `lock-pr-token` was given. Otherwise empty. |

The driver doesn't report Worker URLs. Wrangler prints them in the log.

## How a run works

1. Check that `working-directory` contains `bynk.toml`.
2. Install Bynk and Node.
3. Write the secrets file, if `secrets` is set.
4. **Plan:** `bynk deploy --dry-run --format json …`. This is offline and fills
   the `plan` and `contexts` outputs. It also catches bad input (a malformed
   secrets line, a `--context` whose dependency was never deployed, `--env`
   after `--`) before anything touches Cloudflare.
5. **Deploy** (unless `dry-run`): `bynk deploy --yes …`.
6. **Smoke** (if `smoke`, after a successful deploy): `bynk test --smoke
   --against <target>`, with `--deployed <environment>` from Bynk 1.3.0.
7. **Revert** (if `revert-on-smoke-failure`, after a failed smoke):
   `bynk revert --env <environment> --yes`.
8. Check `bynk.deploy.lock` and warn if it changed (unless `dry-run`).
9. Delete the secrets file.

Every step that shells out to the driver runs inside a log group. A failed
multi-context deploy is resumable, not transactional: contexts that landed stay
deployed and recorded, so fix the cause and re-run.

### Choosing a Wrangler version

The driver has no flag for this. It uses the first Wrangler it finds in this
order:

1. `node_modules/.bin/wrangler` in the project;
2. `wrangler` on `PATH`;
3. `npx --yes wrangler@4`.

To pin a version, add `wrangler` to the project's `devDependencies` and run
`npm ci` in `working-directory` before this action. Bynk enforces its own
minimum Wrangler version, currently 4.162.0, which moves with each Bynk
release. `bynk doctor` reports the minimum for your Bynk release. Agents are
declared in Wrangler's `exports` table as SQLite-backed Durable Objects, which
also lets them deploy on the Workers Free plan.

### Compile errors

The driver prints compile errors in its multi-line format, which the
`bynk-ci` problem matcher can't parse, so this action doesn't install one. Run
[bynk-ci](https://github.com/bynk-lang/bynk-ci) before deploying to get inline
annotations.

## Migrating from v1

v1 ran `bynkc compile` and then plain `wrangler deploy` in each Worker
directory. That skipped KV provisioning (KV ids stayed placeholders), queue
creation, secrets, deploy ordering and the contract-skew check. v2 hands all of
that to `bynk deploy`.

| v1 input | v2 |
| --- | --- |
| `source` | **Removed.** The driver compiles the project rooted at `bynk.toml`. |
| `output` | **Removed.** The driver builds into `.bynk/deploy/` and has no option to change it. |
| `workers` | **Replaced by `context`**, which takes one context, not a list, and doesn't deploy its dependencies. |
| `wrangler-version` | **Removed.** The driver has no flag for it; see [Choosing a Wrangler version](#choosing-a-wrangler-version). |
| `node-version` | Kept. **The default is now `22`**, the driver's minimum (it was `20`). |
| `cloudflare-api-token` | Kept. No longer required for a dry run. |
| `environment`, `dry-run`, `version`, `repository`, `working-directory`, `cloudflare-account-id`, `github-token` | Unchanged. |

New inputs: `secrets`, `force-secrets`, `extra-args`, `plan-format`.
New outputs: `plan`, `contexts`, `lock-changed`.

Before switching an existing project:

- If it has a KV namespace, run `bynk deploy` locally once and commit
  `bynk.deploy.lock`. Otherwise the CI deploy will refuse, because v1 never
  recorded an id.
- If it declares actor `auth` secrets, supply them through `secrets` unless
  they are already set on Cloudflare. v1 never set them; v2 fails the deploy
  when a declared secret is neither supplied nor already set.

## Notes

- Keep the Cloudflare token in a repository or organisation **secret**. Never
  inline it.
- `actions/setup-node` is pinned to a commit SHA.
- `bynk deploy` also writes `bynk.schema.lock` when it compiles. Commit that
  file too.

## License

Licensed under either of [MIT](LICENSE-MIT) or [Apache-2.0](LICENSE-APACHE) at
your option.
