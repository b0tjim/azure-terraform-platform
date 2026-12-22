# How this project was built, and why

A step-by-step walkthrough of the decisions behind `azure-terraform-platform`,
in the order the [ROADMAP](ROADMAP.md) built it. The goal is that every file in
this repo can be explained in an interview: what it does, why it exists, and
what the alternative would have been.

## The big picture

[bakery-orders-api](https://github.com/b0tjim/bakery-orders-api) has
a workflow that publishes a container image to GHCR on version tags, and it
reads its database from one `DATABASE_URL` environment variable. This repo answers the next question:
*how would that image run in the cloud, reproducibly, without anyone clicking
around a portal?*

The answer is Terraform describing five pieces of Azure:

| Piece | Why it is needed |
|---|---|
| Resource group | One box to hold (and delete) everything for an environment |
| Log Analytics | Where the container's stdout/stderr logs go |
| PostgreSQL Flexible Server | The managed database the API talks to |
| Key Vault | Holds the generated DB password and `DATABASE_URL` |
| Container Apps | Runs the image with HTTPS ingress and scale-to-zero |

One honest constraint shaped the whole project: **there is no Azure
subscription wired up**. So everything that can be checked without the cloud
(formatting, validation, linting, security scanning) runs in CI on every push,
and the workflows that would touch Azure are written to *skip cleanly* until
someone supplies the IDs. The README says this up front.

---

## Step 1: Repo skeleton

**What:** README stub, `.gitignore`, `.editorconfig`, MIT `LICENSE`.

**Why:** the `.gitignore` is the important one for Terraform. It excludes
`.terraform/` (downloaded providers, hundreds of MB), `*.tfstate*` (state can
contain secrets in plain text), saved plan files, override files, and
`*.auto.tfvars`/`secrets.tfvars` for local secret values. `envs/*.tfvars` are
committed on purpose because they only hold sizes, never secrets. Committing state is one of the classic
Terraform mistakes.

## Step 2: Root config (`versions.tf`, `providers.tf`, `variables.tf`, `outputs.tf`)

**What:** pins Terraform `>= 1.6`, `azurerm ~> 4.0` and `random ~> 3.6`;
declares the inputs (`environment`, `location`, `image`, `image_tag`, sizing).

**Why:**
- **Version pins** stop a new provider major version from silently changing
  behaviour. `~> 4.0` means "any 4.x, never 5.0". The key-vault module asks for
  `~> 4.42` because its `rbac_authorization_enabled` argument first appeared
  there; Terraform picks a version that satisfies every module.
- **Splitting into files by purpose** is the standard Terraform convention;
  Terraform reads every `.tf` file in the folder as one config anyway.
- **`environment` has a `validation` block** allowing only `dev` or `prod`, so
  a typo fails at plan time instead of creating `rg-bakery-prdo`.
- **`subscription_id` defaults to `null`**: azurerm 4.x requires a
  subscription, and leaving it null lets CI supply it through
  `ARM_SUBSCRIPTION_ID`, so no ID is hard-coded.

## Step 3: Remote state (`backend.tf`, `scripts/bootstrap-state.sh`)

**What:** an `azurerm` backend block with *no* names in it, plus a script that
creates the resource group, storage account and `tfstate` container.

**Why remote state at all:** local state lives on one laptop. With remote
state in a storage account, CI and humans share one source of truth, and Azure
blob leases give you locking so two applies can't run at once.

**Why a partial config:** backend blocks can't use variables. Leaving the
names out and passing them with `-backend-config=...` at `init` keeps
account names out of the code and lets dev and prod use different state keys
(`bakery-dev.tfstate`, `bakery-prod.tfstate`).

**Why a shell script, not Terraform:** chicken-and-egg. The storage account
must exist *before* Terraform can store state in it. A tiny `az` script is
the usual answer. It enforces TLS 1.2 and blocks public blob access, and
derives a stable name suffix from the subscription ID because storage account
names are globally unique.

**`use_oidc = true` and `use_azuread_auth = true`:** the first makes the backend
log in with the same short-lived OIDC identity as the provider. The second makes
it read and write the state blob *as that identity*. The first version of this
repo only had `use_oidc`, and I assumed that meant no storage key was involved.
It doesn't: by default the backend uses its login to look up the account's
access key, then uses the key. The identity therefore needs the
`Storage Blob Data Contributor` role, which the README setup grants.

**Management plane vs data plane:** Azure splits "manage the storage account"
from "read and write what's inside it", and `Owner` only covers the first. That
is why the script creates the container with `az storage container-rm` (a
management call) and why the state role above is separate.

## Steps 4-5: `resource-group` and `log-analytics` modules

**What:** two tiny modules. Names follow Microsoft's
[abbreviation guidance](https://learn.microsoft.com/azure/cloud-adoption-framework/ready/azure-best-practices/resource-abbreviations):
`rg-bakery-dev`, `log-bakery-dev`.

**Why modules for something this small:** consistency. Every module takes the
same `project`, `environment`, `location`, `tags` inputs and builds names the
same way, so the root `main.tf` reads like a list of components. dev and
prod also reuse the same modules with different inputs.

**Why tags:** `main.tf` merges `project`, `environment` and
`managed_by = terraform` into every resource. In a real bill, tags are how you
answer "what does dev cost?" and "who created this?".

**Log Analytics `PerGB2018`:** the normal pay-as-you-go SKU; the first 5 GB a
month are free, which covers a demo.

## Step 6: `postgres` module

**What:** a PostgreSQL 16 Flexible Server, a `bakery` database, and a firewall
rule `0.0.0.0 - 0.0.0.0`.

**Why Flexible Server:** it is Azure's current managed Postgres (Single Server
is retired). The burstable `B_Standard_B1ms` SKU is the cheapest usable size.

**The firewall rule:** `0.0.0.0`-`0.0.0.0` is Azure's special value meaning
"allow traffic from Azure services". It is needed because the Container App
has no fixed outbound IP on the consumption plan. The catch is that it means
*any* Azure customer's services, not only mine, so the 32-character random
password and TLS are what really protect the database.

**Name suffix:** the server name becomes a public DNS name
(`<name>.postgres.database.azure.com`), so it must be unique across all of Azure.
It uses the same random suffix as Key Vault. The first version was a plain
`psql-bakery-dev`, which `validate` can't object to but Azure could.

**The honest trade-off:** this is *public network access + firewall*, not a
private VNet. It is marked in the code with
`shortcut: ... use VNet integration for real prod`. VNet integration plus
private endpoints is the production answer, but it adds subnets, DNS zones
and a few dollars a month per endpoint. Be ready to say this out loud.

**`ignore_changes = [zone]`:** Azure picks an availability zone on creation;
without this, every later plan would show a pointless diff.

## Step 7: `key-vault` module

**What:** a Key Vault in **RBAC mode** holding two secrets: `db-password` and
the full `database-url`.

**Why RBAC mode:** the older "access policies" model is vault-specific.
RBAC uses normal Azure role assignments, the same system used everywhere
else, and is Microsoft's recommended default.

**Why a role assignment for the deployer:** with RBAC, *even the identity
running Terraform* can't write secrets until it has
`Key Vault Secrets Officer`. The `depends_on` makes Terraform create that role
first; role assignments also take a moment to propagate, which ordering alone
can't fix, so a 403 here on the first apply is possible. Running apply again
continues where it stopped.

**Why the password is generated by Terraform (`random_password`):** no human
ever types or sees it. `special = false` because characters like `@` and `/`
would break the URL format. Note: the value still sits in Terraform state,
which is exactly why state lives in a locked-down storage account and is
git-ignored.

**Purge protection only in prod:** with purge protection on, a deleted vault
can't be permanently removed until the retention period ends (and its name
stays taken). Great for prod, painful for
a dev environment you create and destroy often.

**Name suffix:** Key Vault names are global and max 24 characters, so
`random_string.suffix` (6 chars) keeps `kv-bakery-dev-abc123` unique.

## Steps 8-9: `container-app` module

**What:** a Container Apps environment linked to Log Analytics, a
user-assigned managed identity, a role assignment giving that identity
`Key Vault Secrets User`, and the app itself.

**Why Container Apps (not AKS or App Service):**
- AKS is a whole Kubernetes cluster to run and pay for; overkill for one API.
- App Service would work, but Container Apps is built for containers, scales
  to zero, and gives HTTPS ingress with no extra config.
- The Kubernetes story is told separately in `k8s-observability-lab`.

**How the secret flows, with no secret in config:**
1. Terraform writes `database-url` into Key Vault.
2. The app runs as a **user-assigned identity** that can only *read* secrets.
3. The Container App `secret` block points at the Key Vault secret ID, not a
   value, and Azure resolves it at runtime.
4. The `DATABASE_URL` env var references that secret by name.

**Why user-assigned instead of system-assigned identity:** a system-assigned
identity only exists once the app exists, but the app needs Key Vault access
*while it is being created*. A user-assigned identity can be created and
granted access first, which the `depends_on` enforces.

**Other choices:**
- `target_port = 8000` matches uvicorn in the bakery image.
- The **liveness probe hits `/health`**, the endpoint built in bakery-orders-api
  step 2 for exactly this reason. It only says the process is up; it doesn't
  check the database.
- `revision_mode = "Single"`: one live version at a time, simplest to reason
  about. Multiple revisions are for blue/green or canary splits.
- 0.25 vCPU / 0.5 GiB is the smallest allowed size.

## Step 10: Compose the modules in `main.tf`, add outputs

**What:** the root config calls each module and passes outputs along
(resource group name -> everything, Postgres FQDN -> Key Vault URL, vault
secret ID -> container app). Outputs: `app_url`, `key_vault_name`,
`resource_group_name`.

**Why:** wiring by outputs lets Terraform build the dependency graph itself:
Postgres before Key Vault before the app, with no manual ordering. The
connection string is built with `format()` in one visible place and uses
`sslmode=require` because Azure Postgres enforces TLS.

## Step 11: `envs/dev.tfvars` and `envs/prod.tfvars`

| Setting | dev | prod |
|---|---|---|
| Postgres SKU | `B_Standard_B1ms` (burstable) | `GP_Standard_D2s_v3` |
| Replicas | 0-1 (scale to zero) | 2-4 (always on) |

**Why tfvars instead of Terraform workspaces or copied folders:** one code
path, two input files. Diffing the two files shows every difference between
environments. Copy-pasted `dev/` and `prod/` folders drift apart; workspaces
hide which environment you are in. Separate state keys keep them isolated.

**Why the image tag is `0.1.0` and not `v0.1.0`:** the git tag has a `v`, but the
release workflow's `type=semver,pattern={{version}}` strips it. This repo used
`v0.1.0` at first, an image tag that would never have existed. Nothing in CI could
catch that, because no offline check asks GHCR whether an image is real.

## Step 12: CI `fmt` and `validate`

**What:** `.github/workflows/ci.yml` runs `terraform fmt -check -recursive`,
`terraform init -backend=false`, `terraform validate`.

**Why `-backend=false`:** `validate` needs providers downloaded but not
state. Skipping the backend means CI needs no Azure credentials at all, which
is what keeps this repo green without a subscription.

## Step 13: tflint

**What:** tflint with the `terraform` recommended preset and the `azurerm`
ruleset (`.tflint.hcl`), run recursively over modules.

**Why:** `validate` checks syntax, types and references. tflint catches things like
invalid VM/SKU names, unused variables and missing version constraints.

**The fix commit (`9659c36`):** tflint immediately flagged that each module
lacked its own `required_version` and provider pins. Each module now has a
`versions.tf`. That's a good interview anecdote: the linter caught a real
gap on its first run.

## Step 14: checkov

**What:** a security/compliance scanner run via `bridgecrewio/checkov-action`,
configured in `.checkov.yaml`.

**Why the skips are listed in a file with comments:** checkov flags every
deviation from best practice. Some are deliberate cost trade-offs (private
endpoints, geo-redundant backups, Key Vault firewall). Silently disabling them
would hide the decision; listing each skip with a one-line reason documents
it. In an interview: "I know these are gaps, here is why they're acceptable
for a demo, and here is what I'd do in production."

## Steps 15-16: plan and apply workflows with OIDC

**What:** `plan.yml` (on PRs to `main` and on manual run) and `apply.yml`
(manual only), both logging in with `azure/login` using **OIDC**.

**How OIDC works, in one breath:** GitHub issues the workflow a signed,
short-lived token saying "I am repo X, on branch/environment Y". Azure has a
*federated credential* that trusts exactly that subject, and swaps it for an
Azure access token. There is **no client secret** to store, leak or rotate.
`permissions: id-token: write` is what lets the job request that token.

**Skipping cleanly:** each job has an `if:` that checks the four repo
variables (`AZURE_CLIENT_ID`, `AZURE_TENANT_ID`, `AZURE_SUBSCRIPTION_ID`,
`TFSTATE_STORAGE_ACCOUNT`). Missing -> the job shows as *skipped*, not
*failed*. These are **variables, not secrets**: they are IDs, useless
without the federated trust.

**Fork PRs are skipped in `plan.yml`:** GitHub doesn't let a fork PR request
an OIDC token, so the login would just fail.

**Apply is gated by the `production` environment:** configuring *required
reviewers* on that environment makes the job pause until a human clicks
approve. `-auto-approve` on the Terraform side is safe because the human
approval already happened in GitHub.

**Trade-off to admit:** apply re-plans instead of applying the exact saved
plan file from `plan.yml`. Passing the `tfplan` artifact between workflows
is the stricter pattern; it was left out to keep the workflows readable.

## Steps 17-19: README

- **Mermaid diagram:** GitHub renders it natively, so the diagram is code,
  diffable and never out of date with a missing PNG.
- **"Run locally (no Azure needed)":** the three commands a reviewer can
  actually run.
- **OIDC setup with `az` commands:** app registration, service principal, one
  federated credential per subject (`pull_request`, `ref:refs/heads/main`,
  `environment:production`) because each workflow trigger presents a
  different subject. `Owner` (or Contributor + User Access Administrator) is
  required because the code creates role assignments.
- **Cost estimate:** dev ~$20/month, prod ~$150-180/month, with the Postgres
  SKU as the biggest lever. Marked as a rough estimate (+/- 30%).

## Step 20: Badges and polish

A CI badge, Terraform version badge, license badge and a "What this
demonstrates" list for skimmers. The `v0.1.0` tag could not be pushed from the
automation sandbox, so the roadmap says to push it manually:

```bash
git tag -a v0.1.0 -m "v0.1.0" && git push origin v0.1.0
```

---

## Things deliberately left out (and what to say if asked)

| Left out | Why | Production answer |
|---|---|---|
| VNet + private endpoints | Extra cost and complexity | Put Postgres and Key Vault on private endpoints, app in a VNet-integrated environment |
| Running DB migrations on deploy | Not built yet. The image only starts the API, so a fresh deploy has no tables: `/health` is green but `/orders` returns 500 | A Container Apps *job* running `alembic upgrade head` before the new revision |
| Custom domain + certificate | Needs a domain | `azurerm_container_app_custom_domain` with a managed cert |
| Saved plan artifact between plan and apply | Readability | Upload `tfplan` in plan, download and apply it after approval |
| Secret rotation | Manual here | `terraform apply -replace=random_password.db` changes the server and Key Vault together. The secret reference has no version, so Container Apps picks up the new value by itself within about 30 minutes; until then new connections fail |
| A real `plan`/`apply` | No subscription | Publish the image (public package), follow the README's OIDC setup, set the four variables, run |
| A committed `.terraform.lock.hcl` | Never added | Run `terraform providers lock` for Linux, macOS and Windows and commit it, so everyone gets the exact same provider build |

## Likely interview questions

**"Why Terraform and not Bicep?"** Bicep is Azure-only. Terraform is the
most common IaC tool in job postings and works across clouds, so the skill
transfers.

**"Where are the secrets?"** The DB password is generated by Terraform, lives
in Key Vault and in remote state (which is why state is in a private storage
account). The app reads it through a managed identity. GitHub stores no
Azure credentials at all thanks to OIDC.

**"What happens if two people run apply at once?"** The azurerm backend
takes a blob lease on the state file, so the second run fails straight away with
a lock error (or waits, if you pass `-lock-timeout`) instead of corrupting state.

**"How would you add a staging environment?"** Add `"staging"` to the
`environment` validation and to the choice list in both workflows, and create
`envs/staging.tfvars`. The state key becomes `bakery-staging.tfstate` by itself.
No module changes. (I'd check name limits: `kv-bakery-staging-` plus 6 characters
is exactly Key Vault's maximum of 24.)

**"Has this been deployed?"** No, and the README says so. It passes
`validate`, tflint and checkov in CI, and the plan/apply workflows are ready
to run once a subscription and federated identity are set up.

**"Could someone get around the approval gate?"** Yes, and it's the first thing I'd
fix for a team. Plan and apply share one identity with `Owner`, and the
`pull_request` credential trusts any PR from a branch in this repo. Someone with
write access could edit `plan.yml` in a PR to run `terraform apply`, and no
approval would be asked. The fix is two identities: one for plan that can only
read, and one for apply that trusts only `environment:production`, with that
environment limited to the `main` branch.

**"CI was green. How were there still bugs?"** Because `validate`, tflint and
checkov only read the code; they never talk to Azure. Reviewing the repo later
turned up four problems they couldn't see: an image tag that wouldn't exist, a
server name that might be taken, state access that fell back to a storage key,
and a bootstrap step that `Owner` isn't allowed to do. A real `plan` and `apply`
in a throwaway subscription is the only complete test, so I'd still expect a
surprise or two on the first one.

**"What does scale to zero cost you?"** The first request after an idle period
waits for a container to start. That's fine for dev. Prod keeps two replicas, so
there is no wait and one can fail without an outage.

**"What happens if someone changes something in the portal?"** That's drift. The
next `plan` shows the difference and `apply` puts it back. Nothing here looks for
drift on a schedule; a nightly `terraform plan -detailed-exitcode` would, since it
exits with 2 when something differs.
