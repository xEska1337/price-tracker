# Deploying PriceTrack to Azure

This guide covers both ways to stand PriceTrack up on Azure:

| Path | Best for | You run |
|---|---|---|
| **[Option A — via files](#option-a--via-files-recommended)** | Normal use, repeatable deploys | `./scripts/azure-deploy.sh` (Bicep + ACR build + Container App update), or raw Bicep / ARM |
| **[Option B — manual](#option-b--manual-setup)** | Learning, or when you prefer the Azure Portal / hand-typed CLI | Portal clicks, or the step-by-step `az` commands in [B2](#b2-manual-via-azure-cli) |
| **[GitHub Actions](#github-actions-cicd-optional)** | Push-to-deploy after the first deployment | Nothing — push to `main` |

> **Repository:** this project lives at [`xEska1337/price-tracker`](https://github.com/xEska1337/price-tracker) (default branch `main`). Fork/replace the owner and repo name if you deploy from a fork; the CI subject below changes accordingly.
>
> **Region:** examples use **Sweden Central** (`swedencentral`). Replace it everywhere if you pick another region; Container Apps, PostgreSQL Flexible Server, ACR and Log Analytics must all be available there. On pay-as-you-go, `westeurope` is a common fallback; on Azure for Students, **Azure Policy often limits you to a small list of regions** — see the notes below.
>
> **Azure for Students:** several things differ from a pay-as-you-go subscription:
>
> - **Regions are limited by Azure Policy.** Many student subscriptions have a `sys.regionrestriction` assignment ("Allowed resource deployment regions"). On a student subscription checked 2026-12-19, the policy allowed **only** `germanywestcentral`, `uaenorth`, `swedencentral`, `austriaeast`, `switzerlandnorth`. Deploying to any other region (West Europe, North Europe, Poland Central, France Central, …) fails with `RequestDisallowedByAzure` / *"This policy maintains a set of best available regions where your subscription can deploy resources."* Check your own policy with the command in [Checking what is available where](#checking-what-is-available-where).
> - **PostgreSQL is additionally restricted in `germanywestcentral`** (`Provisioning is restricted in this region`). Within the five policy-allowed regions, PostgreSQL is deployable in `switzerlandnorth`, `austriaeast`, `uaenorth`, and `swedencentral`; all five support Container Apps, Log Analytics and ACR.
> - **`B1ms` capacity can fail in a region** with `RegionalAllocationFailed: We do not have sufficient capacity for the requested compute size in this region.` Sweden Central failed for `B1ms` in that check; the failed create leaves no server. Retry with `B1ms` in **Switzerland North**, **Austria East**, or **UAE North**, or try `B2s` in Sweden Central. If PostgreSQL ends up in a different region from the ACR, that is fine (keep the ACR; create Log Analytics + the Container Apps environment/app in the same region as PostgreSQL so app↔DB traffic stays local).
> - **ACR Tasks are often blocked** (`TasksOperationsNotAllowed`). `az acr build` won't work; build locally with Docker + push (B1.4) or let GitHub Actions build on the runner. `scripts/azure-deploy.sh` falls back to local Docker automatically.
>
> Azure for Students is a **$100 credit** subscription (not unlimited free hosting): this stack is roughly $50–70/month at list prices, so set a budget alert and delete the resource group when you are done.
>
> **No Azure resources were created for you by the repo setup.** Everything below is run from the repository root.

---

## 1. What gets deployed

```
                 HTTPS (Azure-managed certificate)
Internet ───────────────────────────────► Azure Container App  pricetrack-app
                                          1 replica, 0.5 vCPU / 1 GiB
                                          FastAPI + built SPA + scheduler + RSS worker
                                          Playwright/Chromium fallback bundled
                                              │
                                              │ TLS (postgresql+asyncpg://…?ssl=require)
                                              ▼
                                          PostgreSQL Flexible Server  pricetrack-pg-<suffix>
                                          Standard_B1ms, 32 GiB, database `pricetrack`
                                              ▲
                 image pull (system-assigned identity + AcrPull)
                                          Azure Container Registry  <prefix><suffix>  (Basic)
                                          Log Analytics workspace  <prefix>-logs
```

Created by [`infra/main.bicep`](../infra/main.bicep):

| Resource | Name (defaults) | Notes |
|---|---|---|
| Resource group | `rg-pricetrack` | Created by the script; not part of Bicep |
| Container Registry | `pricetrack<suffix>` | Basic, admin user **off**, legacy RBAC mode pinned so `AcrPull` works, system-identity pulls |
| PostgreSQL Flexible Server | `pricetrack-pg-<suffix>` | PostgreSQL 16, Burstable `Standard_B1ms`, 32 GiB, 7-day backups, TLS required |
| Database | `pricetrack` | `UTF8` / `en_US.utf8`; schema is created by SQLAlchemy `create_all` on startup |
| Log Analytics | `pricetrack-logs` | 30-day retention; Container Apps logs |
| Container Apps environment | `pricetrack-env` | Consumption workload profile |
| Container App | `pricetrack-app` | External ingress, HTTPS only, port 8000, min/max 1 replica, 0.5 vCPU / 1 GiB |
| Role assignment | `AcrPull` for the app's system identity | Requires **Owner** or **User Access Administrator** at deploy time |

`<suffix>` is `uniqueString(resourceGroup().id)`, so the globally unique ACR and PostgreSQL names never collide with another deployment in a different resource group. The Container App and environment names stay predictable (`pricetrack-app`, `pricetrack-env`) because they only need to be unique inside the resource group.

**Approximate cost (list prices, Sweden Central, late 2026):** the always-on `0.5 vCPU / 1 GiB` Container App is the main item (Container Apps grants 180,000 vCPU-s + 360,000 GiB-s free per subscription per month), plus a `B1ms` PostgreSQL server, 32 GiB storage, Basic ACR, and a little Log Analytics. Expect roughly **$50–70/month** before free grants/credits; check the [Azure pricing calculator](https://azure.microsoft.com/pricing/calculator/) for your region and currency. The app cannot scale to zero because the scheduler/RSS workers run in-process, so `minReplicas` must stay `1`.

**What persists:** products, price history, RSS cache, settings, Discord config and auth secrets live in PostgreSQL and survive restarts/redeploys. **`/app/data` is container-local and ephemeral**: custom adapters installed through the LLM wizard and the image cache are lost when a revision is replaced (including every deploy). Products that depend on a custom adapter will show `unsupported` until the adapter is added again. Bake frequently used adapters into `app/scraping/adapters/` and rebuild, or mount persistent storage if this matters (not included in the current Bicep). The image cache being cold after a deploy is harmless.

**Single replica is intentional:** the scheduler and RSS pollers live inside the process. Do not raise `maxReplicas` without moving those workers out of the web container.

---

## 2. Prerequisites

- An Azure subscription where you can create resource groups, ACR, PostgreSQL, Log Analytics and Container Apps.
- To deploy the Bicep/script: **Contributor** on the resource group **plus Owner or User Access Administrator** (needed only to grant the Container App's managed identity `AcrPull` on the registry). If you cannot get that, deploy the infra via a colleague with those rights, or use the manual path (which uses ACR admin credentials instead of a role assignment).
- [Azure CLI](https://learn.microsoft.com/cli/azure/install-azure-cli) `2.60+` (tested with 2.94.1), logged in: `az login` and `az account set --subscription <id-or-name>`.
- `python3` and `curl` on the machine running `scripts/azure-deploy.sh`. **Docker is not normally required** for the script/CI: the image is built by ACR Tasks (`az acr build`), and CI builds on GitHub. If your subscription blocks ACR Tasks (for example `TasksOperationsNotAllowed`), the script falls back to a local Docker build + push when Docker is installed and running. Docker is also needed for local development or if you prefer building/pushing locally.
- The ACR Tasks build includes Chromium, so the first build takes roughly 5–10 minutes and the image is about 2.1 GB.
- For GitHub Actions only: the GitHub repository (`xEska1337/price-tracker`, or your fork) and permission to create an Entra app registration / service principal (or an admin who can).

The script checks `az` login and registers the needed resource providers (`Microsoft.App`, `Microsoft.DBforPostgreSQL`, `Microsoft.ContainerRegistry`, `Microsoft.OperationalInsights`) if they are not registered.

### Checking what is available where

There is no single "capacity dashboard"; use these checks in order:

1. **Subscription region policy** — this is the most common blocker on student subscriptions:
   ```bash
   SUBSCRIPTION_ID="$(az account show --query id -o tsv)"
   az policy assignment list --scope "/subscriptions/$SUBSCRIPTION_ID" \
     --query "[].{name:name, display:displayName, allowed:parameters.listOfAllowedLocations.value}" -o table
   ```
   A `sys.regionrestriction` / **Allowed resource deployment regions** assignment with a non-empty `allowed` list means *all* resources must be created in those regions. Trying a region outside the list gives `RequestDisallowedByAzure` (*"This policy maintains a set of best available regions…"*). In that case use only those regions (or open a support request to change the policy).
2. **PostgreSQL SKU / region eligibility:**
   ```bash
   az postgres flexible-server list-skus -l <region> -o json
   ```
   - If the returned `FlexibleServerCapabilities` object has a non-empty `reason`, PostgreSQL provisioning (or your subscription) is restricted in that region.
   - Otherwise the `supportedServerEditions[].supportedServerSkus[].name` entries are the SKUs listed for that region (e.g. `Standard_B1ms`, `Standard_B2s`).
   - `list-skus` does **not** show real-time free capacity.
3. **Service support by region** (not subscription eligibility):
   ```bash
   az provider show -n Microsoft.App --query "resourceTypes[?resourceType=='managedEnvironments'].locations" -o json
   az provider show -n Microsoft.OperationalInsights --query "resourceTypes[?resourceType=='workspaces'].locations" -o json
   az provider show -n Microsoft.DBforPostgreSQL --query "resourceTypes[?resourceType=='flexibleServers'].locations" -o json
   ```
4. **Real capacity** (`B1ms` etc.) can only be confirmed by attempting the create. A failed create leaves no server, so retry another allowed region/SKU; if every option fails, open an Azure support request for capacity in your allowed regions.

The Azure "Products by region" page (`https://azure.microsoft.com/explore/global-infrastructure/products-by-region/`) shows service availability, but **not** your subscription's policy restrictions or real-time capacity — always check steps 1–2 too.

---

## Option A — via files (recommended)

### A1. One command: `scripts/azure-deploy.sh`

```bash
az login
az account set --subscription "<your-subscription-id-or-name>"

# From the repository root:
./scripts/azure-deploy.sh --location swedencentral
```

That is the whole deploy. The script:

1. Checks your Azure login, registers missing resource providers, creates `rg-pricetrack` (or uses an existing group and its location).
2. Generates strong secrets if you did not supply them, and saves them immediately in `.azure-deploy.env` (mode `600`, gitignored, excluded from the Docker build context).
   - PostgreSQL password: `Aa1!` + random hex (meets Azure complexity and is safe in a URL).
   - UI password: 24 random hex characters.
   - Session secret: 64 random hex characters.
3. Deploys [`infra/main.bicep`](../infra/main.bicep) as deployment `pricetrack-infra` (so the GitHub Actions workflow can find the outputs).
4. Builds and pushes the image with `az acr build` (`--target runtime-browser`, so Chromium is included). If ACR Tasks is blocked on your subscription (e.g. `TasksOperationsNotAllowed`), it retries with a local `docker build` + `docker push`; Docker must then be installed and running.
5. Points `pricetrack-app` at the new image and waits for `https://<fqdn>/api/health` to report `status: ok`.
6. Prints the URL and the generated UI password.

Useful options:

```bash
./scripts/azure-deploy.sh --help
./scripts/azure-deploy.sh --image-only          # rebuild/redeploy only the image, do not touch Bicep
./scripts/azure-deploy.sh --infra-only          # deploy Bicep only, keep the current image
./scripts/azure-deploy.sh --skip-health         # don't block on the health wait
./scripts/azure-deploy.sh --location westeurope --resource-group rg-pricetrack --prefix pricetrack
ADMIN_PASSWORD='...' PG_PASSWORD='...' ./scripts/azure-deploy.sh   # supply secrets yourself
```

- Safe to re-run: secrets come from `.azure-deploy.env`, so PostgreSQL's password is not rotated on every run. The current image is preserved across Bicep re-deploys, and a fresh revision is created so changed secrets/env values take effect even with `--infra-only`.
- `.azure-deploy.env` contains the database, UI and session secrets. Keep a secure backup (e.g. password manager). Losing it means redeploying the infrastructure needs `ADMIN_PASSWORD`/`PG_PASSWORD` supplied explicitly; `--image-only` still works without secrets because it reads the Bicep outputs.
- If you delete `.azure-deploy.env` while the deployment still exists, the script **refuses** to run a full deploy unless you provide matching `ADMIN_PASSWORD` and `PG_PASSWORD` (to avoid silently rotating the DB password and breaking the app).
- First deploy: the Bicep template starts with a temporary hello-world placeholder because the image does not exist yet. The script replaces it right after the build. If the build/update fails, the placeholder remains and the app URL will not work until you run `./scripts/azure-deploy.sh --image-only` (or the manual build/update in [A2](#a2-raw-bicep-without-the-script)).
- `az acr build` needs permission to push to ACR. Owner/Contributor on the resource group is normally enough; if you get an authorization error, ask for `AcrPush` on the registry. The ACR is pinned to legacy RBAC mode and ARM-audience auth, so `AcrPull`/`AcrPush` work as expected.
- If `az acr build` returns `TasksOperationsNotAllowed`, the subscription/registry is not permitted to run ACR Tasks. This is a service-side restriction (the error asks for an Azure support request), not a problem with the Dockerfile; the script's local Docker fallback avoids it. The GitHub Actions workflow builds on the runner and is not affected by ACR Tasks.
- On a policy-restricted student subscription, pass an allowed region explicitly (e.g. `--location switzerlandnorth`) and avoid `B1ms` capacity hot spots. First check [Checking what is available where](#checking-what-is-available-where).
- Role assignment failures (`roleAssignments/write`) mean you lack Owner/User Access Administrator on the resource group; see [Prerequisites](#2-prerequisites).

### A2. Raw Bicep (without the script)

Use this if you want to see/control each step. It uses the same template, but **you** must manage the secrets and the image update.

```bash
# If `az` reports that the Bicep CLI is missing: az bicep install

# Generate secrets once and keep them somewhere safe.
ADMIN_PASSWORD="$(python3 -c 'import secrets; print(secrets.token_hex(16))')"   # UI password, 32 hex chars
SECRET_KEY="$(python3 -c 'import secrets; print(secrets.token_hex(32))')"       # session secret
PG_PASSWORD="$(python3 -c 'import secrets; print("Aa1!" + secrets.token_hex(12))')"

az group create -n rg-pricetrack -l swedencentral

az deployment group create \
  -g rg-pricetrack \
  -n pricetrack-infra \
  -f infra/main.bicep \
  -p location=swedencentral \
     namePrefix=pricetrack \
     adminPassword="$ADMIN_PASSWORD" \
     pgPassword="$PG_PASSWORD" \
     secretKey="$SECRET_KEY"
```

`adminPassword`, `pgPassword` and `secretKey` are **required**; Bicep/script never deploy an unauthenticated public app by accident. The deployment name `pricetrack-infra` is what the GitHub Actions workflow looks up.

The first deploy leaves the app on the placeholder. Build/push and switch it to the real image:

```bash
ACR_NAME="$(az deployment group show -g rg-pricetrack -n pricetrack-infra --query properties.outputs.acrName.value -o tsv)"
ACR_LOGIN_SERVER="$(az deployment group show -g rg-pricetrack -n pricetrack-infra --query properties.outputs.acrLoginServer.value -o tsv)"
APP_NAME="$(az deployment group show -g rg-pricetrack -n pricetrack-infra --query properties.outputs.appName.value -o tsv)"

az acr build -r "$ACR_NAME" -t pricetrack:latest --target runtime-browser .

az containerapp update \
  -g rg-pricetrack -n "$APP_NAME" \
  --image "$ACR_LOGIN_SERVER/pricetrack:latest" \
  --revision-suffix "manual$(date -u +%Y%m%d%H%M%S)"

APP_URL="$(az deployment group show -g rg-pricetrack -n pricetrack-infra --query properties.outputs.appUrl.value -o tsv)"
curl -fsS "$APP_URL/api/health"
```

Or, after the one-time raw Bicep deploy, use `./scripts/azure-deploy.sh --image-only` (it reads the deployment outputs) — note that it needs `AZURE_RESOURCE_GROUP=rg-pricetrack` / `AZURE_DEPLOYMENT_NAME=pricetrack-infra` if you changed the defaults.

**Redeploying Bicep directly later:**

- Always pass the **same** `pgPassword`/`adminPassword`/`secretKey` (or intentionally pass new ones) — see [Day-2 operations](#6-day-2-operations).
- Pass `-p containerImage="$ACR_LOGIN_SERVER/pricetrack:<tag>"` or the app reverts to the placeholder. The script does this automatically.
- Bicep changes to secrets/environment variables do **not** create a new revision by themselves; force one with `az containerapp update ... --image "$CURRENT_IMAGE" --revision-suffix ...` (the script does this).
- If you change the database password, the Postgres admin password and the app secret are updated by Bicep; the running revision keeps the old secret until a new revision rolls. A short window with failing DB connections is unavoidable; avoid rotating unless needed.

### A3. ARM template via Azure Portal ("Deploy a custom template")

[`infra/main.json`](../infra/main.json) is the compiled ARM template generated from `infra/main.bicep` (kept in the repo so it can be loaded into the Portal without Bicep tooling).

1. Open the Azure Portal → search **"Deploy a custom template"**.
2. Choose **Build your own template in the editor** → **Load file** → select `infra/main.json` → **Save**.
3. Pick/create resource group `rg-pricetrack` in **Sweden Central** (or your region).
4. Fill the parameters: `location=swedencentral`, `namePrefix=pricetrack`, `adminPassword` (12+ chars), `pgPassword` (8–128 chars, 3 character classes), `secretKey` (32+ chars). Leave `containerImage` empty for now.
5. **Review + create** → **Create**. This provisions the same infrastructure as the script; the app starts on the placeholder.
6. Build and switch to the real image using the CLI block from [A2](#a2-raw-bicep-without-the-script) (or `./scripts/azure-deploy.sh --image-only`). The GitHub Actions workflow also works once the deployment is named `pricetrack-infra` and lives in `rg-pricetrack` (or the matching repo variables are set).

Regenerate the ARM file whenever `infra/main.bicep` changes:

```bash
az bicep install   # once
make bicep         # az bicep build --file infra/main.bicep --outfile infra/main.json
```

The Portal custom-template route does not write `.azure-deploy.env`, so a later `./scripts/azure-deploy.sh` full deploy will **refuse** unless you pass the existing `ADMIN_PASSWORD`/`PG_PASSWORD` explicitly (it will not rotate them blindly). Use `--image-only` for image-only updates, or pass the secrets explicitly.

---

## Option B — manual setup

The manual route uses the **ACR admin account** for image pulls (simpler than managed identity + RBAC for a click-through) and does not create Bicep outputs, so GitHub Actions deployment-output lookup does not apply unless you also use the file-based path.

### B1. Manual via Azure Portal

Use this if you prefer clicking. You still need one terminal command to build/push the image (Azure Portal cannot build the repo's Dockerfile for you).

#### B1.1 Pick names and generate secrets

| Value | Example / how to get it | Notes |
|---|---|---|
| Resource group | `rg-pricetrack` | Create in [B1.2](#b12-resource-group-and-resource-providers) |
| Region | `Sweden Central` | Must support all services |
| ACR name | `pricetrackacr` + 4–6 random lowercase alphanumerics | Globally unique, 5–50 alphanumeric, no dashes |
| ACR login server | read from ACR **Overview → Login server** | May be `<name>.azurecr.io` or `<name>-<hash>.azurecr.io`; always use the value shown |
| PostgreSQL server | `pricetrack-pg-<4–6 chars>` | Globally unique, lowercase letters/digits/hyphens |
| PostgreSQL admin user | `pricetrack` | |
| PostgreSQL password | `Aa1!` + 24 random hex characters (see below) | 8–128 chars; uppercase, lowercase, digit, special; avoid `@ : / ? # %` or URL-encode them in `DATABASE_URL` |
| UI password | 16+ random characters (`openssl rand -hex 16`) | Bicep/script require 12+ |
| Session secret | 64 hex chars (`openssl rand -hex 32`) | Bicep/script require 32+ |
| Database name | `pricetrack` | |

Generate the PostgreSQL password in a way that is safe to paste into a URL and shell:

```bash
python3 -c 'import secrets; print("Aa1!" + secrets.token_hex(12))'
openssl rand -hex 16    # UI password
openssl rand -hex 32    # SECRET_KEY
```

> The `Aa1!` + hex format is deliberate: no `@`, `:`, `/`, `?`, `#`, or `%` characters, so the password can go straight into `DATABASE_URL` without percent-encoding. If you choose another password, URL-encode reserved characters in the `DATABASE_URL` (or use the Bicep/script path, which applies `uriComponent`).

#### B1.2 Resource group and resource providers

Register the providers the manual resources need (once per subscription; the Bicep script does this automatically). `Microsoft.App` is required for Container Apps, `Microsoft.OperationalInsights` for Log Analytics; PostgreSQL and ACR register when you create them:

```bash
az provider register --namespace Microsoft.App --wait
az provider register --namespace Microsoft.OperationalInsights --wait
az provider register --namespace Microsoft.DBforPostgreSQL --wait
az provider register --namespace Microsoft.ContainerRegistry --wait
```

Then:

1. Portal → **Resource groups** → **Create**.
2. Subscription, name `rg-pricetrack`, region **Sweden Central** → **Review + create** → **Create**.

#### B1.3 Azure Container Registry

1. Portal → **Create a resource** → **Container Registry** → **Create**.
2. Basics: same subscription/resource group; **Registry name** = your unique ACR name; **Location** = Sweden Central; **Pricing plan** = **Basic**.
3. If the portal shows **Domain name label scope**, `Unsecure` (or the default) gives the simple `<name>.azurecr.io`; a hashed login server also works as long as you use the exact **Login server** value later. If it shows **Role assignment permissions mode**, choose the legacy **RBAC Registry Permissions** option if available. The manual path uses the admin account for the Container App's image pulls, so pulls work either way, but `az acr build`/`AcrPush`/`AcrPull` use legacy RBAC roles; in an ABAC-only registry, grant yourself **Container Registry Repository Writer** for `az acr build`, or build locally with Docker and push using the admin credentials.
4. **Review + create** → **Create**.
5. After creation: **Settings → Access keys** → set **Admin user** to **Enabled** → **Save**. Copy the **username** (usually the registry name) and either **password**. You will use them as the Container App's registry credentials.
6. On **Overview**, copy the **Login server**. You need it for the image name and for `az acr login`/`az acr build` uses the registry *name*.

> The Bicep/script path keeps the admin user **off** and uses a system-assigned identity with `AcrPull` instead. Manual deployment using admin credentials is a deliberate simplification for the Portal flow; switch to the Bicep path if you want to avoid the registry password.

#### B1.4 Build and push the image

From the repository root, with Azure CLI logged in:

```bash
ACR_NAME='<registry-name>'                        # e.g. pricetrackacr7k2 (not the login server)
az acr build -r "$ACR_NAME" -t pricetrack:latest --target runtime-browser .
```

`az acr build` uploads the build context (`.dockerignore` keeps `.env`, `.azure-deploy.env`, `.git`, tests, docs and `.scratch` out) and builds in Azure; no local Docker needed. `-r` takes the **Registry name** from the ACR Overview page, not the (possibly hashed) login server.

If the registry was created in ABAC mode (`roleAssignmentMode` = `AbacRepositoryPermissions`), `az acr build`/`docker push` need a data-plane role such as **Container Registry Repository Writer** rather than `AcrPush`/Contributor alone. Either choose legacy RBAC mode, grant that role to your account, or use the local build/push block below.

**If `az acr build` fails with `TasksOperationsNotAllowed`** — ACR Tasks requests are not permitted for this registry/subscription. The error is service-side and asks you to open an Azure support request; you do not need to wait for that. Build locally with Docker and push using the ACR admin account (enabled in [B1.3](#b13-azure-container-registry)):

```bash
ACR_NAME='<registry-name>'
ACR_LOGIN_SERVER='<login-server>'            # ACR Overview -> Login server
ACR_USER="$(az acr credential show -g rg-pricetrack -n "$ACR_NAME" --query username -o tsv)"
ACR_PASS="$(az acr credential show -g rg-pricetrack -n "$ACR_NAME" --query 'passwords[0].value' -o tsv)"
printf '%s' "$ACR_PASS" | docker login "$ACR_LOGIN_SERVER" -u "$ACR_USER" --password-stdin
docker build --target runtime-browser -t "$ACR_LOGIN_SERVER/pricetrack:latest" .
docker push "$ACR_LOGIN_SERVER/pricetrack:latest"
```

If the admin account is disabled, either enable it (`az acr update -n "$ACR_NAME" --admin-enabled true`) or use `az acr login --name "$ACR_NAME"` instead of `docker login` when your Entra identity has push access. The same block is the fallback for an ABAC-only registry (add the `Container Registry Repository Writer` role to your account first).

> Fish shell users: run `bash` first for the block above, or adapt the assignments with `set ACR_USER (az ...)`.

Wait for the build to finish and confirm `pricetrack:latest` is in **ACR → Repositories**.

#### B1.5 PostgreSQL Flexible Server

1. Portal → **Create a resource** → **Azure Database for PostgreSQL flexible server** → **Create**.
2. **Basics**:
   - Same subscription/resource group; **Server name** = your unique PostgreSQL server name; **Region** = Sweden Central.
   - **PostgreSQL version** = 16.
   - **Workload type** = Development (Burstable) → **Configure server**: compute **Burstable B1ms**, storage **32 GiB**, backup retention **7 days** (auto-grow/defaults are fine).
   - **Availability zone** = No preference; **High availability** = Disabled.
   - **Authentication** = PostgreSQL authentication only; **Admin username** = `pricetrack`; **Password** = your generated PostgreSQL password.
3. **Networking**:
   - **Public access (allowed IP addresses)**.
   - Check **Allow public access from any Azure service within Azure to this server** (this creates the `0.0.0.0`–`0.0.0.0` firewall rule; without it the Container App cannot connect).
   - You do **not** need to add your own IP for the app to work. Add your current IP only if you want to connect from `psql`/a GUI.
   - This firewall rule means *any* Azure-hosted resource (including other tenants) can reach the DB endpoint; PostgreSQL still requires the admin password and TLS. For stricter isolation use a VNet/private endpoint instead (not covered by the current Bicep).
4. **Review + create** → **Create**. Wait for the server to be ready (5–10 minutes).

   > **If creation fails** — check the error:
>
> - `RegionalAllocationFailed` (*"We do not have sufficient capacity for the requested compute size in this region."*): the failed create leaves no server; retry. Within the five policy-allowed regions on a student subscription, **Switzerland North**, **Austria East**, and **UAE North** are valid PostgreSQL regions; try `B1ms` there, or try `B2s`/`B2ms` in Sweden Central. `germanywestcentral` is blocked for PostgreSQL. There is no pre-check for free capacity; see [Checking what is available where](#checking-what-is-available-where).
> - `RequestDisallowedByAzure` / *"disallowed by Azure… best available regions"*: the region is outside your subscription's **Allowed resource deployment regions** policy. Pick one of the policy's allowed regions; see the Azure for Students note at the top.
> - `InvalidResourceLocation` / *"already exists in location …"*: a previous failed attempt (or an existing server) holds that name in another region. Use a **new server name**; don't reuse the failed one.
>
> If PostgreSQL is not in Sweden Central, create Log Analytics, the Container Apps environment and the Container App in the **PostgreSQL region** too (all policy-allowed), keeping the existing ACR in Sweden Central (cross-region image pull is fine). Use the actual PostgreSQL host (`<server>.postgres.database.azure.com`) in `DATABASE_URL`.
5. Open the server → **Databases** → **Create**:
   - Name `pricetrack`, charset `UTF8`, collation `en_US.utf8` (defaults) → **Create**.
6. Open **Networking** and verify there is a firewall rule `0.0.0.0`–`0.0.0.0` (name may be `AllowAllAzureServicesAndResourcesWithinAzureIps…` or `AllowAzureServices`). If not, add one named `AllowAzureServices` with start/end `0.0.0.0`.
7. Azure PostgreSQL enforces TLS for client connections; leave `require_secure_transport` at its default **ON**. Do not disable it to "make it work".

The connection URL for the Container App (note the query parameter — **`ssl=require`**, not `sslmode=require`):

```text
postgresql+asyncpg://pricetrack:<postgres-password>@<postgres-server>.postgres.database.azure.com:5432/pricetrack?ssl=require
```

`asyncpg` (the driver used by SQLAlchemy here) accepts `ssl=require`; `sslmode=require` is a different client option and makes SQLAlchemy/asyncpg fail at startup. The Bicep template already builds this URL correctly.

#### B1.6 Log Analytics workspace and Container Apps environment

> **Do not use the new Express Container Apps environment for PriceTrack.** The Portal's newer **Create Container app** flow can auto-create and use an **Express** environment named `managedEnvironment-<rg>-<hash>` (this is the `https://containerapps.azure.com` model). Express is unsuitable here:
>
> - It is request-driven and **scales to zero**; PriceTrack's scheduler/RSS workers must stay always-on, so price checks and deal refreshes stop when the app is idle.
> - It doesn't support system-assigned managed identities or custom `AppLogsConfiguration` on the app — selecting a Log Analytics workspace in that flow fails with `ExpressAzureMonitorLogDestNotSupported` (*"Azure Monitor Log Destination is not supported … on express environments. Remove 'AppLogsConfiguration.Destination'…"*). Logs in Express are enabled at the Express-environment level instead, and the docs note that some Portal windows for Express aren't functional.
> - It also lacks custom domains and other standard features.
>
> **Use a standard/workload-profiles environment.** Create it with `az containerapp env create` (or the standard environment blade where available), then create the app in that environment. If you already hit the Express error, cancel that wizard; no app or environment was created by the failed deployment. If your Azure Portal keeps sending you to the Express flow, use the GUI-only custom-template path in [B1.7a](#b17a-gui-only-fallback-for-existing-acrpostgresqlworkspace): [`infra/containerapp-only.json`](../infra/containerapp-only.json) creates the standard environment + app in the Portal without Express.

> **Logs are configured on the Container Apps environment, not on the Container App.** The Container App wizard's Container step has no logs field. Scroll up to **Container Apps environment** and create the environment (there is where the Logs/Log Analytics destination lives), or attach the workspace afterwards with the CLI command below.

1. Create a **Log Analytics workspace in the same region as the Container Apps environment** (which should be the PostgreSQL region if you are co-locating them):
   - Portal → **Create a resource** → **Log Analytics workspace** → **Create**:
     - Resource group `rg-pricetrack`, name e.g. `pricetrack-logs` (Sweden Central), or `pricetrack-logs-uaen` if your database/environment is in UAE North; retention 30 days → **Create**.
   - Container Apps expects the workspace in the **same region** as the environment. If you already created `pricetrack-logs` in Sweden Central but your PostgreSQL is in UAE North, pick one:
     - **Recommended if the DB is in UAE North:** create a second workspace `pricetrack-logs-uaen` in **UAE North**; create the environment/app in UAE North and use that workspace. The ACR can stay in Sweden Central; the old Sweden Central workspace stays empty (or delete it).
     - **Or:** create the environment/app in Sweden Central and use `pricetrack-logs`; the app→DB traffic then crosses regions (higher latency, but works).
2. Portal → **Container Apps** → **Create** → **Container App**.
3. **Basics**:
   - Resource group `rg-pricetrack`; **Container app name** `pricetrack-app`; **Region** = the environment/database region (e.g. **UAE North** or Sweden Central).
   - **Deployment source** = Container image.
   - **Container Apps environment**: choose **Create new**:
     - Name `pricetrack-env`; region = the same region as the workspace;
     - Logs destination: **Log Analytics** → your workspace (`pricetrack-logs-uaen` or `pricetrack-logs`).
     - Create the environment.
   - Continue to the Container tab.

If your wizard does not show a logs destination, finish creating the environment, then attach the workspace with the CLI (run in bash; fish users see the note below):

```bash
# Use the workspace in the SAME region as the environment.
WS_NAME='pricetrack-logs'              # or pricetrack-logs-uaen
WS_ID="$(az monitor log-analytics workspace show -g rg-pricetrack -n "$WS_NAME" --query customerId -o tsv)"
WS_KEY="$(az monitor log-analytics workspace get-shared-keys -g rg-pricetrack -n "$WS_NAME" --query primarySharedKey -o tsv)"

# If the environment already exists, update its logging destination:
az containerapp env update -g rg-pricetrack -n pricetrack-env \
  --logs-destination log-analytics --logs-workspace-id "$WS_ID" --logs-workspace-key "$WS_KEY"

# Or create a new environment already wired to the workspace:
# az containerapp env create -g rg-pricetrack -n pricetrack-env -l uaenorth \
#   --logs-destination log-analytics --logs-workspace-id "$WS_ID" --logs-workspace-key "$WS_KEY"
```

If you create the environment via CLI and then select the existing `pricetrack-env` in the Container App wizard, the wizard won't create a new environment identity. In that case either switch **Authentication type** to **Secrets** and use the ACR admin username/password (admin user is enabled), or assign a system-assigned identity to the environment and grant it `AcrPull` on the ACR. Keeping the wizard's **Create new** environment path is simpler if it works for you.

#### B1.7 Container App

In the wizard:

- **Container tab**
  - Uncheck **Use quickstart image**.
  - **Image source**: Azure Container Registry → registry `<acr-name>`; image `pricetrack`; tag `latest`.
  - If prompted for registry credentials, use the **ACR admin username** and **password** from [B1.3](#b13-azure-container-registry). (The admin username is normally the registry name, e.g. `pricetrackacr7k2`; if the registry has a domain-name hash, use the username shown in ACR → Access keys.)
  - If the wizard exposes environment variables/secrets here, add the values below; otherwise add them after creation.
- **Ingress tab**
  - Ingress traffic: **Accepting traffic from anywhere** (external).
  - Ingress type: HTTP; **Target port**: `8000`; transport auto/HTTP; leave insecure connections **off** (HTTPS only).
  - If the tab does not show ingress settings, set them after creation: Container App → **Ingress** → external, target port 8000.
- **Scale** (if shown): min replicas `1`, max replicas `1` (no scale rules).
- **Review + create** → **Create**.

After creation, verify/configure the app. Portal blade names move around between releases; the fields you need are:

| Setting | Value |
|---|---|
| Container image | `<login-server>/pricetrack:latest` |
| Registry | login server, admin credentials (or system identity + AcrPull if you used the Bicep ACR instead) |
| Ingress | external, target port `8000`, HTTPS-only |
| Minimum replicas | `1` |
| Maximum replicas | `1` |
| CPU / memory | `0.5` / `1.0Gi` (or `1.0` / `2.0Gi` if Chromium is OOM-killed; see [Tuning](#tuning-cpu--memory)) |
| Secret `database-url` | `postgresql+asyncpg://pricetrack:<pg-password>@<postgres-server>.postgres.database.azure.com:5432/pricetrack?ssl=require` |
| Secret `admin-password` | your UI password |
| Secret `secret-key` | your session secret |
| Env `DATABASE_URL` | `secretref:database-url` |
| Env `ADMIN_PASSWORD` | `secretref:admin-password` |
| Env `SECRET_KEY` | `secretref:secret-key` |
| Env `COOKIE_SECURE` | `true` |
| Env `SCRAPE_POLL_SECONDS` | `30` |
| Env `PLAYWRIGHT_ENABLED` | `true` |
| Health probes (optional) | Startup + liveness HTTP GET `/api/health/live` port 8000; readiness HTTP GET `/api/health` port 8000 |

Secrets are entered as **secret values**; environment variables reference them (`secretref:<secret-name>`), never paste the raw values into env vars. Changing secrets later does **not** create a new revision — create a new revision/restart it so the values are picked up.

If your Portal build does not expose the Container App registry/env/secret fields in the wizard, create the app with the quickstart image and then run this CLI block, which sets the same configuration:

```bash
RG=rg-pricetrack
APP=pricetrack-app
ACR_NAME='<your-acr-name>'                 # registry name, not the login server
ACR_LOGIN_SERVER="$(az acr show -g "$RG" -n "$ACR_NAME" --query loginServer -o tsv)"
ACR_USER="$(az acr credential show -g "$RG" -n "$ACR_NAME" --query username -o tsv)"
ACR_PASS="$(az acr credential show -g "$RG" -n "$ACR_NAME" --query 'passwords[0].value' -o tsv)"
PG_PASSWORD='<your-postgres-password>'
PG_SERVER='<your-postgres-server-name>'
ADMIN_PASSWORD='<your-ui-password>'
SECRET_KEY='<your-session-secret>'
DATABASE_URL="postgresql+asyncpg://pricetrack:${PG_PASSWORD}@${PG_SERVER}.postgres.database.azure.com:5432/pricetrack?ssl=require"

az containerapp registry set -g "$RG" -n "$APP" \
  --server "$ACR_LOGIN_SERVER" --username "$ACR_USER" --password "$ACR_PASS"

az containerapp secret set -g "$RG" -n "$APP" \
  --secrets database-url="$DATABASE_URL" admin-password="$ADMIN_PASSWORD" secret-key="$SECRET_KEY"

az containerapp ingress update -g "$RG" -n "$APP" \
  --type external --target-port 8000 --allow-insecure false

az containerapp update -g "$RG" -n "$APP" \
  --image "$ACR_LOGIN_SERVER/pricetrack:latest" \
  --set-env-vars DATABASE_URL=secretref:database-url \
                 ADMIN_PASSWORD=secretref:admin-password \
                 SECRET_KEY=secretref:secret-key \
                 COOKIE_SECURE=true \
                 SCRAPE_POLL_SECONDS=30 \
                 PLAYWRIGHT_ENABLED=true \
  --cpu 0.5 --memory 1.0Gi \
  --min-replicas 1 --max-replicas 1 \
  --revision-suffix "manual$(date -u +%Y%m%d%H%M%S)"
```

> If the app was created with the quickstart image on port 80, the Portal may have added default TCP probes on port 80. After changing the ingress target port to 8000, check **Revision management** that the revision becomes healthy; if not, set the health probes to the endpoints in the table above (or delete the old probes) and create a new revision. Creating the app with the ACR image and target port 8000 from the start avoids this.

**Managed identity alternative (optional):** if the ACR is the one created by Bicep (admin user off, legacy RBAC mode), set the Container App's system-assigned identity to **On**, assign `AcrPull` on the ACR to that identity, and use registry identity `system` instead of username/password. The Bicep file does this for you; the admin-account route above is only for manual convenience.

#### B1.7a GUI-only fallback for existing ACR/PostgreSQL/workspace

If the Portal's **Create Container app** page keeps creating an Express environment (`managedEnvironment-<rg>-<hash>`) or doesn't expose the standard/workload-profiles environment, and you already have the ACR, PostgreSQL server and Log Analytics workspace (the manual B1.1–B1.6 state), deploy [`infra/containerapp-only.json`](../infra/containerapp-only.json) through the Azure Portal. This is a **browser-only** path (no CLI for the remaining resources):

It creates only:
- a **standard** Container Apps environment `pricetrack-env` in UAE North, logging to the existing `pricetrack-logs` workspace (Log Analytics configured at the environment level, no Express);
- `pricetrack-app` (one always-on replica, 0.5 vCPU / 1 GiB, HTTPS ingress on port 8000, `/api/health` probes, ACR image pull via the existing ACR admin credentials).

It does **not** create ACR/PostgreSQL/workspace and does not use Express.

1. Portal → search **Deploy a custom template** → **Build your own template in the editor** → **Load file** → select `infra/containerapp-only.json` → **Save**.
2. Subscription = `Azure for Students`; resource group = `rg-pricetrack`; deployment region = the resource group's region (Sweden Central is fine; the template's `location` parameter controls where the new env/app go).
3. Fill the parameters (defaults match the manual setup described in this guide):

| Parameter | Value |
|---|---|
| `location` | `uaenorth` (must match the workspace region; UAE North) |
| `envName` / `appName` | `pricetrack-env` / `pricetrack-app` |
| `workspaceName` | `pricetrack-logs` |
| `acrName` | `pricetrack` |
| `postgresHost` | `pricetrackerpostgressql.postgres.database.azure.com` |
| `dbName` | `pricetrack` |
| `imageTag` | `latest` |
| `adminPassword` | UI password, 12+ chars (or generate: `openssl rand -hex 16`) |
| `pgPassword` | the **existing** PostgreSQL admin password for `pricetrack` |
| `secretKey` | 32+ random chars (e.g. `openssl rand -hex 32`) |

4. **Review + create** → **Create** (2–3 minutes). The deployment output `appUrl` is the app URL; the UI password is the `adminPassword` you entered.
5. Verify the app and logs:

```bash
az containerapp show -g rg-pricetrack -n pricetrack-app --query '{url:properties.configuration.ingress.fqdn, state:properties.provisioningState}' -o json
az containerapp env show -g rg-pricetrack -n pricetrack-env --query properties.appLogsConfiguration -o json
curl -fsS "https://$(az containerapp show -g rg-pricetrack -n pricetrack-app --query properties.configuration.ingress.fqdn -o tsv)/api/health"
```

The source for this template is [`infra/containerapp-only.bicep`](../infra/containerapp-only.bicep); regenerate the JSON with `make bicep` after editing it. It uses the existing ACR admin user for image pulls, so it avoids the Express/system-identity path; the Bicep/script full deployment (`infra/main.bicep`) still uses managed identity + `AcrPull`.

#### B1.8 Verify

1. Container App → **Overview** → copy **Application Url** (or run the CLI below).
2. Open it in a browser: the login overlay appears; sign in with the UI password. Add a product URL; it should be scraped immediately.
3. Health check:

```bash
APP_URL="https://$(az containerapp show -g rg-pricetrack -n pricetrack-app --query properties.configuration.ingress.fqdn -o tsv)"
curl -fsS "$APP_URL/api/health"
# {"status":"ok","db":"ok","scheduler_running":true,"rss_running":true,...}
```

If the app still serves the Azure "Your Azure Container Apps app is live" page, the ACR image update did not happen or the revision is still on the placeholder; see [Troubleshooting](#7-troubleshooting). If the page returns 502 while the first revision is pulling/starting, wait 1–2 minutes.

### B2. Manual via Azure CLI

This is the same manual setup without clicking; it uses the ACR admin account and skips custom HTTP probes (the app is healthy, just without DB-aware readiness gating). It is a compact alternative to Bicep — and a good way to see every resource the script creates.

```bash
# --- names and secrets ---------------------------------------------------------
RG=rg-pricetrack
LOC=swedencentral
SUFFIX="$(python3 -c 'import secrets; print(secrets.token_hex(3))')"
ACR="pricetrackacr${SUFFIX}"
PG="pricetrack-pg-${SUFFIX}"
LAW=pricetrack-logs
ENV=pricetrack-env
APP=pricetrack-app

ADMIN_PASSWORD="$(python3 -c 'import secrets; print(secrets.token_hex(16))')"
SECRET_KEY="$(python3 -c 'import secrets; print(secrets.token_hex(32))')"
PG_PASSWORD="$(python3 -c 'import secrets; print("Aa1!" + secrets.token_hex(12))')"
echo "UI password: $ADMIN_PASSWORD"
echo "PG password: $PG_PASSWORD"
echo "Keep these; the commands below reuse them."

# --- resource group + registry -------------------------------------------------
az group create -n "$RG" -l "$LOC"
az acr create -g "$RG" -n "$ACR" -l "$LOC" --sku Basic --admin-enabled true --role-assignment-mode rbac
ACR_LOGIN_SERVER="$(az acr show -g "$RG" -n "$ACR" --query loginServer -o tsv)"

# --- build/push the image (run from the repository root) -----------------------
az acr build -r "$ACR" -t pricetrack:latest --target runtime-browser .

# --- PostgreSQL + database -----------------------------------------------------
az postgres flexible-server create \
  -g "$RG" -n "$PG" -l "$LOC" \
  --admin-user pricetrack --admin-password "$PG_PASSWORD" \
  --sku-name Standard_B1ms --tier Burstable --version 16 \
  --storage-size 32 --backup-retention 7 \
  --public-access 0.0.0.0 --database-name pricetrack

# The --public-access 0.0.0.0 creates the Azure-services rule. If you prefer an
# explicit rule, add one:
# az postgres flexible-server firewall-rule create -g "$RG" -s "$PG" \
#   -n AllowAzureServices --start-ip-address 0.0.0.0 --end-ip-address 0.0.0.0

# --- logs + Container Apps environment -----------------------------------------
az monitor log-analytics workspace create -g "$RG" -n "$LAW" -l "$LOC" --retention-time 30
WS_ID="$(az monitor log-analytics workspace show -g "$RG" -n "$LAW" --query customerId -o tsv)"
WS_KEY="$(az monitor log-analytics workspace get-shared-keys -g "$RG" -n "$LAW" --query primarySharedKey -o tsv)"
az containerapp env create \
  -g "$RG" -n "$ENV" -l "$LOC" \
  --logs-destination log-analytics --logs-workspace-id "$WS_ID" --logs-workspace-key "$WS_KEY"

# --- Container App -------------------------------------------------------------
ACR_USER="$(az acr credential show -g "$RG" -n "$ACR" --query username -o tsv)"
ACR_PASS="$(az acr credential show -g "$RG" -n "$ACR" --query 'passwords[0].value' -o tsv)"
DATABASE_URL="postgresql+asyncpg://pricetrack:${PG_PASSWORD}@${PG}.postgres.database.azure.com:5432/pricetrack?ssl=require"

az containerapp create \
  -g "$RG" -n "$APP" -l "$LOC" \
  --environment "$ENV" \
  --image "$ACR_LOGIN_SERVER/pricetrack:latest" \
  --registry-server "$ACR_LOGIN_SERVER" \
  --registry-username "$ACR_USER" \
  --registry-password "$ACR_PASS" \
  --ingress external --target-port 8000 --allow-insecure false \
  --min-replicas 1 --max-replicas 1 \
  --cpu 0.5 --memory 1.0Gi \
  --secrets database-url="$DATABASE_URL" admin-password="$ADMIN_PASSWORD" secret-key="$SECRET_KEY" \
  --env-vars DATABASE_URL=secretref:database-url \
             ADMIN_PASSWORD=secretref:admin-password \
             SECRET_KEY=secretref:secret-key \
             COOKIE_SECURE=true \
             SCRAPE_POLL_SECONDS=30 \
             PLAYWRIGHT_ENABLED=true

# --- verify --------------------------------------------------------------------
APP_URL="https://$(az containerapp show -g "$RG" -n "$APP" --query properties.configuration.ingress.fqdn -o tsv)"
echo "App URL: $APP_URL"
for i in $(seq 1 20); do
  if curl -fsS "$APP_URL/api/health"; then echo; break; fi
  echo "waiting for app... ($i)"; sleep 10
done
```

Notes for the CLI path:

- `az containerapp create` sets the registry credentials at creation; if you need to change them later use `az containerapp registry set`.
- `--ingress external --target-port 8000 --allow-insecure false` keeps ingress HTTPS-only. If your CLI version rejects `--allow-insecure false`, omit it (the default is HTTPS-only on current CLI versions).
- Add probes later via the Portal if you want DB-aware readiness; Bicep includes startup/liveness/readiness probes.
- If `az postgres flexible-server create` does not create the `pricetrack` database on your CLI version, run:
  `az postgres flexible-server db create -g "$RG" -s "$PG" -n pricetrack --charset UTF8 --collation en_US.utf8`.
- The manual CLI path creates no Bicep deployment, so GitHub Actions cannot resolve outputs for it; use the file-based path if you want CI/CD.

---

## GitHub Actions CI/CD (optional)

The workflow [`.github/workflows/deploy.yml`](../.github/workflows/deploy.yml) builds the browser-enabled image on GitHub, pushes it to the ACR, updates the Container App, and smoke-tests `/api/health`. It is **not** used for the first provisioning: deploy the infrastructure once with **Option A** (or use the ARM file) so the Bicep deployment name `pricetrack-infra` and its outputs exist. CI then resolves `acrName`, `acrLoginServer`, `appName` and `appUrl` from that deployment.

### 1. Push the repo to GitHub

The project lives at [`xEska1337/price-tracker`](https://github.com/xEska1337/price-tracker) on branch `main` (the local checkout is already connected to that remote). Commit and push your deployment changes to `main`; if you work from a fork, change the remote, repo names, and federated-credential subject below.

```bash
# after reviewing the staged changes:
git commit -m "Add Azure deployment setup"
git push origin main
```

`.azure-deploy.env` is gitignored and `.dockerignore`d; verify it is not committed (`git status --short`). Never force-push or commit the state file.

### 2. Create the Entra app + service principal (OIDC, no client secret)

```bash
APP_ID="$(az ad app create --display-name "pricetrack-github" --query appId -o tsv)"
az ad sp create --id "$APP_ID" --query id -o tsv          # creates the service principal
SP_OBJECT_ID="$(az ad sp show --id "$APP_ID" --query id -o tsv)"
```

If you lack permission to create app registrations, ask an Entra admin to do this in **Microsoft Entra ID → App registrations → New registration** and add the federated credential below in **Certificates & secrets → Federated credentials → Add credential → GitHub Actions deploying Azure resources**.

### 3. Federated credential(s) for the repository and branch

The workflow triggers on `main`, so the federated credential subject must match `main` exactly (case-sensitive). There are **two subject formats** in use:

- **Immutable subject (default for repositories created/renamed/transferred after 2026-07-15):**
  `repo:<owner>@<owner-id>/<repo>@<repo-id>:ref:refs/heads/main`
- **Legacy subject (older repos, unless they opted in):**
  `repo:<owner>/<repo>:ref:refs/heads/main`

> **This repository:** `xEska1337/price-tracker` was created on 2026-11-12, so GitHub uses the **immutable** format. The expected subject for `main` is:
> `repo:xEska1337@44504000/price-tracker@1455023149:ref:refs/heads/main`

Find the immutable values and add both credentials. Entra allows multiple federated credentials; the matching one is used and both are scoped to this repo + branch. For a private repository/fork, the unauthenticated `curl` below returns 404 — use `gh api repos/${REPO_OWNER}/${REPO_NAME}` or add `-H "Authorization: Bearer $GITHUB_TOKEN"`:

```bash
REPO_OWNER='xEska1337'          # change these two if you deploy from a fork
REPO_NAME='price-tracker'
BRANCH=main

INFO="$(curl -fsSL "https://api.github.com/repos/${REPO_OWNER}/${REPO_NAME}")"
OWNER_ID="$(jq -r '.owner.id' <<<"$INFO")"
REPO_ID="$(jq -r '.id' <<<"$INFO")"

IMMUTABLE_SUBJECT="repo:${REPO_OWNER}@${OWNER_ID}/${REPO_NAME}@${REPO_ID}:ref:refs/heads/${BRANCH}"
LEGACY_SUBJECT="repo:${REPO_OWNER}/${REPO_NAME}:ref:refs/heads/${BRANCH}"
echo "immutable: $IMMUTABLE_SUBJECT"
echo "legacy:    $LEGACY_SUBJECT"

for pair in "github-main-immutable|$IMMUTABLE_SUBJECT" "github-main-legacy|$LEGACY_SUBJECT"; do
  name="${pair%%|*}"
  subject="${pair#*|}"
  jq -n --arg name "$name" --arg subject "$subject" '{
    name: $name,
    issuer: "https://token.actions.githubusercontent.com",
    subject: $subject,
    audiences: ["api://AzureADTokenExchange"]
  }' > "/tmp/${name}.json"
  az ad app federated-credential create --id "$APP_ID" --parameters "@${name}.json"
done
```

- The **issuer** must be `https://token.actions.githubusercontent.com` (no trailing slash) and the **audience** `api://AzureADTokenExchange`; the GitHub Actions login action uses these.
- If your default branch is not `main`, change both the workflow trigger and the subject/branch here.
- You can remove the unused credential once login works.
- The workflow log shows `Federated token details` → `subject claim`. If login fails with `AADSTS70021`/`AADSTS700213`/`AADSTS7002138`, copy that `subject claim` and compare it with the credential. A mismatch in repo/owner IDs, branch, or case causes this.

### 4. Grant the GitHub identity least-privilege access

The workflow needs to read the deployment outputs, push to ACR, and update the Container App. It does **not** need Owner or User Access Administrator.

```bash
SUBSCRIPTION_ID="$(az account show --query id -o tsv)"
RG_ID="$(az group show -n rg-pricetrack --query id -o tsv)"
ACR_NAME="$(az deployment group show -g rg-pricetrack -n pricetrack-infra --query properties.outputs.acrName.value -o tsv)"
ACR_ID="$(az acr show -g rg-pricetrack -n "$ACR_NAME" --query id -o tsv)"

az role assignment create \
  --assignee-object-id "$SP_OBJECT_ID" --assignee-principal-type ServicePrincipal \
  --role "Contributor" --scope "$RG_ID"

az role assignment create \
  --assignee-object-id "$SP_OBJECT_ID" --assignee-principal-type ServicePrincipal \
  --role "AcrPush" --scope "$ACR_ID"
```

`Contributor` on the resource group covers `az deployment group show` and `az containerapp update`/`show`/`logs`. `AcrPush` on the registry covers `az acr login` + `docker push` (and `az acr build`). The Bicep-created ACR is pinned to legacy RBAC mode, so `AcrPush`/`AcrPull` apply. If your organization requires stricter scoping, replace `Contributor` with `Reader` on the resource group + `Container Apps Contributor` on the Container App + `AcrPush` on the ACR.

### 5. Add GitHub secrets and (optionally) variables

Repository → **Settings → Secrets and variables → Actions**:

| Type | Name | Value |
|---|---|---|
| Secret | `AZURE_CLIENT_ID` | `$APP_ID` (the Entra app's Application/client ID) |
| Secret | `AZURE_TENANT_ID` | `az account show --query tenantId -o tsv` |
| Secret | `AZURE_SUBSCRIPTION_ID` | `az account show --query id -o tsv` |
| Variable (optional) | `AZURE_RESOURCE_GROUP` | default `rg-pricetrack` |
| Variable (optional) | `AZURE_DEPLOYMENT_NAME` | default `pricetrack-infra` |

If you use `gh`:

```bash
gh secret set AZURE_CLIENT_ID --body "$APP_ID"
gh secret set AZURE_TENANT_ID --body "$(az account show --query tenantId -o tsv)"
gh secret set AZURE_SUBSCRIPTION_ID --body "$(az account show --query id -o tsv)"
gh variable set AZURE_RESOURCE_GROUP --body "rg-pricetrack"
gh variable set AZURE_DEPLOYMENT_NAME --body "pricetrack-infra"
```

### 6. Run it

Push to `main`, or **Actions → Deploy to Azure Container Apps → Run workflow**. The job:

1. Logs in with OIDC (`azure/login@v3`).
2. Reads the Bicep deployment outputs.
3. Builds `--target runtime-browser`, tags with the commit SHA, pushes to ACR.
4. Runs `az containerapp update --image <acr>/pricetrack:<sha>`.
5. Polls `https://<appUrl>/api/health` for up to 5 minutes and fails the job (printing revision + logs) if `.status != "ok"`.

Deployments are serialized (`concurrency: deploy-azure`) so two pushes cannot race. If a deploy fails at the **Azure login** step, it is almost always the federated subject (see step 3). If it fails at `az acr login`/push, check `AcrPush`; if at `az deployment group show`, check `AZURE_RESOURCE_GROUP`/`AZURE_DEPLOYMENT_NAME` and that the infra was deployed via Bicep; if the health step fails, inspect `az containerapp logs show` and the revision status (common: DB URL/firewall or an OOM-killed Chromium).

For image-only hotfixes without CI, `./scripts/azure-deploy.sh --image-only` does the same build/push/update from your machine.

---

## 6. Day-2 operations

All commands assume `RG=rg-pricetrack`, `APP=pricetrack-app`.

### Inspect

```bash
APP_URL="$(az containerapp show -g "$RG" -n "$APP" --query properties.configuration.ingress.fqdn -o tsv)"
curl -fsS "https://$APP_URL/api/health" | jq
az containerapp revision list -g "$RG" -n "$APP" -o table
az containerapp logs show -g "$RG" -n "$APP" --tail 100
az containerapp logs show -g "$RG" -n "$APP" --type system --tail 100
```

The app's structured logs go to stdout and are shipped to Log Analytics (`pricetrack-logs`); use Log Analytics → Logs for historical queries. `/api/health` exposes `db`, `scheduler_running`, `rss_running`, `last_scrape_at`; `/api/health/live` is the dependency-free liveness endpoint.

### Update the app after code changes

- With CI: push to `main`.
- Without CI: `./scripts/azure-deploy.sh --image-only` (builds a new timestamped tag, updates the app, waits for health).
- Raw: `az acr build ...` + `az containerapp update --image ...`.

### Change the UI password or session secret

```bash
# state file supplies the current DB password and session secret
ADMIN_PASSWORD='new-long-password' ./scripts/azure-deploy.sh --infra-only
# or rotate the session secret (logs everyone out):
SECRET_KEY="$(openssl rand -hex 32)" ./scripts/azure-deploy.sh --infra-only
```

`--infra-only` runs Bicep, then creates a fresh revision with the existing image so the new secret takes effect, and waits for `/api/health`. Changing secret values alone does not create a revision; the script's forced revision handles it. For a raw Bicep deploy, run `az containerapp update ... --revision-suffix cfg$(date -u +%Y%m%d%H%M%S)` after changing secrets.

### Rotate the PostgreSQL password

Prefer not to unless compromised. In a full or `--infra-only` script run, Bicep updates the server admin password and the app's `database-url` secret together; the running revision keeps the old secret until a new revision rolls, so expect a short window of DB connection errors. Use the existing state for the other secrets and pass only the new DB password:

```bash
PG_PASSWORD="$(python3 -c 'import secrets; print("Aa1!" + secrets.token_hex(12))')" ./scripts/azure-deploy.sh --infra-only
```

The script saves the new password in `.azure-deploy.env`. If you use raw Bicep, update `pgPassword` and create a new revision immediately. If the app and DB ever get out of sync (old revision using the old password), a new revision (`--image-only` or `az containerapp update ... --revision-suffix ...`) fixes it; if the DB password itself is wrong, rerun with the value that matches the running server.

### Tuning CPU / memory

The default `0.5 vCPU / 1 GiB` is the cheapest always-on pair. The browser fallback starts Chromium; a heavy page plus the Python app can approach the memory limit and be OOM-killed, and 0.5 vCPU makes the 25 s navigation timeout tight. If `az containerapp logs show` shows OOMKilled / Chromium crashes, or every browser-fallback scrape times out:

1. Edit `resources` in [`infra/main.bicep`](../infra/main.bicep) from `{ cpu: json('0.5'), memory: '1Gi' }` to `{ cpu: json('1.0'), memory: '2Gi' }` (the next valid Consumption pair; other pairs: 0.25/0.5, 0.75/1.5, 1.25/2.5, 1.5/3, 1.75/3.5, 2/4).
2. `./scripts/azure-deploy.sh --infra-only` (applies Bicep resources and rolls a revision; keeps the current image).
3. Budget roughly double the Container Apps portion of the bill.

If you do not need the browser fallback, build `--target runtime-slim` instead: change the target in `build_image` in the script and in the workflow's `docker build` step (and, if you like, set the Bicep `playwrightEnabled` default to `false`). The app reports "Chromium is not available" in Settings and falls back gracefully; the image is ~320 MB instead of ~2.1 GB.

### Custom adapters and ephemeral storage

Custom adapters installed via the LLM wizard are written to `/app/data/adapters`, which is **ephemeral** on Container Apps. Every revision change (image update, secret change, resource change) starts a fresh container and loses them; the image cache in `/app/data/image_cache` is also lost (harmless, refetched). Products, prices, settings and auth data are in PostgreSQL and persist.

Workarounds: add the adapter JSON files to `app/scraping/adapters/` in the repo and rebuild so they are baked into the image; or accept re-installing after deploys. A proper fix is storing adapters in PostgreSQL or mounting persistent storage — not part of this deployment yet.

### Backups and rollback

- PostgreSQL: 7-day automated backups are enabled by the Bicep (`backupRetentionDays: 7`, locally redundant). Restore from the Azure Portal (PostgreSQL server → **Backups** / point-in-time restore) or `az postgres flexible-server restore`. The database and firewall rules are deleted with the resource group.
- Images: every deploy uses a unique tag (`github.sha` in CI, UTC timestamp in the script); old images remain in ACR. Roll back with:

  ```bash
  ACR_NAME="$(az deployment group show -g "$RG" -n pricetrack-infra --query properties.outputs.acrName.value -o tsv)"
  ACR_LOGIN_SERVER="$(az deployment group show -g "$RG" -n pricetrack-infra --query properties.outputs.acrLoginServer.value -o tsv)"
  az acr repository show-tags -n "$ACR_NAME" --repository pricetrack --orderby time_desc --top 10 -o table
  az containerapp update -g "$RG" -n "$APP" \
    --image "$ACR_LOGIN_SERVER/pricetrack:<previous-tag>" \
    --revision-suffix "rollback$(date -u +%Y%m%d%H%M%S)"
  ```

- `.azure-deploy.env` is the only copy of the generated secrets; store it in a password manager. To reconstruct infrastructure in a new resource group without the file, pass `ADMIN_PASSWORD`, `PG_PASSWORD` and `SECRET_KEY` explicitly (use the same values to keep the app's DB access consistent; if you create a brand-new DB, new values are fine).
- No Alembic migrations exist: the schema is created with `create_all`. A future model change (new column/table) will **not** alter an existing database automatically; you need a manual `ALTER TABLE`/migration before deploying that code. Plan for this before changing `app/db/models.py`.

### Cleanup

```bash
az group delete -n rg-pricetrack --yes --no-wait
rm -f .azure-deploy.env
```

Deleting the resource group removes the Container App, ACR images, PostgreSQL server/backups, Log Analytics workspace and role assignments. The Entra app registration (for GitHub OIDC) is tenant-level and is **not** deleted; remove it if you no longer need CI:

```bash
az ad app delete --id "$APP_ID"
```

---

## 7. Troubleshooting

| Symptom | Likely cause / fix |
|---|---|
| App URL shows the Azure "Your Azure Container Apps app is live" welcome page | The app is still on the Bicep placeholder. Build/push the image and update the app: `./scripts/azure-deploy.sh --image-only` or [A2 raw update](#a2-raw-bicep-without-the-script). |
| App URL gives 502 / connection refused after first deploy | Revision still pulling/starting; wait 1–2 min. Check `az containerapp revision list -g rg-pricetrack -n pricetrack-app -o table` and `az containerapp logs show ... --type system`. |
| Revision unhealthy; logs show `ImagePullBackOff`, `ErrImagePull`, `unauthorized` | The Container App cannot pull from ACR. For Bicep: system identity + `AcrPull` role on ACR may still be propagating (wait 1–2 min), or the ACR is not in legacy RBAC mode (Bicep pins it; if changed, restore `LegacyRegistryPermissions` or use admin creds). For manual: registry credentials wrong/login server mismatch. Check `az role assignment list --scope <acr-id> -o table`. |
| App logs: `TypeError: connect() got an unexpected keyword argument 'sslmode'` | `DATABASE_URL` uses `sslmode=require`. Use **`ssl=require`** (SQLAlchemy/asyncpg). |
| App logs: `password authentication failed for user "pricetrack"` | `DATABASE_URL` password does not match the PostgreSQL password. If you rotated one without the other, redeploy with the correct `PG_PASSWORD` / a fresh revision. Check for URL-special characters (`@ : / ? # %`) in the password — manually URL-encode them or use `Aa1!` + hex. |
| App logs: connection timeout / `could not connect to server` / `Connection refused` | Firewall: ensure `AllowAzureServices` / `0.0.0.0–0.0.0.0` exists on the PostgreSQL server (Networking), `publicNetworkAccess` is Enabled, and you are using the `*.postgres.database.azure.com` hostname. Firewall rule changes can take up to 5 minutes; the app restarts automatically until it connects. |
| `/api/health` returns `db: ok` but app stays "degraded" / startup slow | `status: ok` requires `runtime.fetcher`; a DB outage returns HTTP 500 for `/api/health` (readiness fails). `/api/health/live` is the dependency-free liveness check. Check logs for RSS/scrape failures; they do not block readiness. |
| Health check passes but the UI shows login/401 loops | Make sure you use the HTTPS URL (`https://…`); `COOKIE_SECURE=true` means the cookie is only sent over HTTPS. Login password is in `.azure-deploy.env` (`PT_ADMIN_PASSWORD`), or the `ADMIN_PASSWORD` you supplied. If using a manual app, ensure `ADMIN_PASSWORD` and `SECRET_KEY` are set. |
| `AADSTS70021` / `AADSTS700213` / `AADSTS7002138` at **Azure login (OIDC)** | No federated credential matches the token's `subject claim`. In the workflow log, copy `Federated token details → subject claim`; compare it with the Entra credential. Newer repos use `repo:owner@ownerID/repo@repoID:ref:refs/heads/main`; older ones use `repo:owner/repo:ref:refs/heads/main`; branch/case must match. Add the matching credential (see [step 3](#3-federated-credentials-for-the-repository-and-branch)); roles are assigned after login. |
| Workflow fails at **Resolve deployment outputs** | Infra was not deployed via Bicep, or the deployment is in a different RG/name. Run `./scripts/azure-deploy.sh` first, or set repo variables `AZURE_RESOURCE_GROUP`/`AZURE_DEPLOYMENT_NAME` to the Bicep deployment. Manual Portal/CLI resources are not discoverable this way. |
| Workflow fails at `az acr login` or `docker push` | Give the GitHub identity `AcrPush` on the ACR (and ensure the ACR is legacy RBAC mode). Check `az role assignment list --assignee <SP-object-id> --all -o table`; role propagation can take a minute. |
| `roleAssignments/write` / authorization error during Bicep deploy | The deploying account needs **Owner** or **User Access Administrator** on the resource group to grant the app identity `AcrPull`. A Contributor-only account can deploy everything else; ask an owner to run the deploy, pre-create the role assignment, or use the manual/admin-credentials path. |
| Bicep error `missing required parameter pgPassword` / `secretKey` | Required since the hardening change; pass all three: `adminPassword`, `pgPassword`, `secretKey` (or use the script). |
| `az acr build` fails quickly with auth error | Your account needs push permission on the ACR (`AcrPush`; Owner/Contributor usually enough). Check `az acr show -g rg-pricetrack -n <acr> --query roleAssignmentMode` is `LegacyRegistryPermissions` if you rely on AcrPush/AcrPull. |
| `az acr build` fails in Dockerfile steps | Re-run locally with `docker build --target runtime-browser .` for clearer logs; verify `web/package-lock.json` and `pyproject.toml` are present; check the build context is not missing due to `.dockerignore`. |
| `MissingSubscriptionRegistration` / provider error | Run the provider registration (the script does this): `az provider register -n Microsoft.App --wait` (also `Microsoft.DBforPostgreSQL`, `Microsoft.ContainerRegistry`, `Microsoft.OperationalInsights`). |
| `LocationNotAvailable` / SKU not available | Try `--location westeurope` (or another region that supports Container Apps + PostgreSQL B1ms + ACR). |
| Custom adapters disappeared after a deploy | Expected: `/app/data` is ephemeral. Re-add them or bake them into `app/scraping/adapters/`; see [Custom adapters and ephemeral storage](#custom-adapters-and-ephemeral-storage). |
| Browser fallback reports "Chromium is not available" or scrapes fail with browser errors | Check `/api/settings` and logs. If the image was built `runtime-slim` or `PLAYWRIGHT_ENABLED=false`, Chromium is intentionally absent. If OOMKilled, bump to 1.0 vCPU / 2 GiB; see [Tuning](#tuning-cpu--memory). |
| Login page works, but password from the script is rejected | Check `.azure-deploy.env` `PT_ADMIN_PASSWORD`; if you used `--admin-password`/`ADMIN_PASSWORD` on a later run, that value wins. After changing a password, make sure a new revision rolled (`az containerapp revision list`); admin password changes alone do not create a revision. |
| `az acr build` fails with `(TasksOperationsNotAllowed) ACR Tasks requests ... are not permitted` | ACR Tasks is blocked for the registry/subscription (service-side; the error asks for an Azure support request). Don't wait on it: build locally and push (local block in [B1.4](#b14-build-and-push-the-image)), or let CI build on GitHub. `./scripts/azure-deploy.sh` automatically falls back to local Docker build + push when Docker is available. |
| App is healthy and login/deals work, but products fail; logs show `HTTP 403` or the HTML is a Cloudflare *"Performing security verification"* / Turnstile / `Ray ID` challenge | The store is blocking automated/datacenter traffic, not a deployment bug. Observed from UAE North: `x-kom.pl` returned 403 and `komputronik.pl` served a Cloudflare Turnstile challenge to both httpx and Chromium (Playwright fallback was running — the adapter-prompt HTML was the challenge page). The headless fallback cannot solve interactive challenges; `manual price entry` is the supported path. Try a store that doesn't challenge, or an official API/feed; don't add CAPTCHA bypass. |
| Container App deploy fails: `ExpressAzureMonitorLogDestNotSupported` / *"Azure Monitor Log Destination is not supported for environment 'managedEnvironment-…' on express environments"* | You are in the **Express** Container Apps flow (the Portal auto-created an Express environment). Express does not support app-level Log Analytics config, system-assigned identities, or always-on scheduling. Cancel it and create a **standard** environment via `az containerapp env create` in [B1.6](#b16-log-analytics-workspace-and-container-apps-environment) (or [B2](#b2-manual-via-azure-cli)); then create the app with that environment. |
| PostgreSQL create fails: `(RegionalAllocationFailed) We do not have sufficient capacity for the requested compute size in this region.` | No capacity for that SKU (usually `B1ms`) in that region — not a quota or credit problem. The failed create leaves no server; retry with `B1ms` in another policy-allowed region (Switzerland North, Austria East, UAE North) or `B2s`/`B2ms` in Sweden Central. `germanywestcentral` is blocked for PostgreSQL. If the DB moves region, create the Container Apps environment/app there too and update the DB host; the ACR can stay in Sweden Central. |
| PostgreSQL create fails: `RequestDisallowedByAzure` / *"disallowed by Azure: This policy maintains a set of best available regions…"* | Your subscription has an **Allowed resource deployment regions** policy (`sys.regionrestriction`). On a student subscription it may allow only `germanywestcentral`, `uaenorth`, `swedencentral`, `austriaeast`, `switzerlandnorth`. Check `az policy assignment list --scope /subscriptions/$(az account show --query id -o tsv) --query "[?name=='sys.regionrestriction'].parameters.listOfAllowedLocations.value" -o json`; create in one of those regions (or ask support to change the policy). |
| PostgreSQL create fails: `InvalidResourceLocation` / *"resource … already exists in location '…' in resource group '…'"* | A previous failed/soft-deleted attempt or an existing server holds that name in another region. Use a **new server name** (e.g. `pricetrackerpgch`); the failed create itself is not in `az postgres flexible-server list`. |
| Container Apps / Log Analytics fails with `MissingSubscriptionRegistration` | Register the providers: `az provider register -n Microsoft.App --wait` and `az provider register -n Microsoft.OperationalInsights --wait` (see [B1.2](#b12-resource-group-and-resource-providers)). |
| `./scripts/azure-deploy.sh` refuses to deploy ("state file ... exists") | Your `.azure-deploy.env` missing while the deployment exists. Run from the checkout that has the state file, or pass `ADMIN_PASSWORD`/`PG_PASSWORD` (matching the existing DB password) explicitly, or use `--image-only`. |
| `az containerapp update` succeeds but the old image is still served | A new revision may still be starting; check `az containerapp revision list` and wait for readiness. In single-revision mode, traffic shifts when the new revision is ready; a failing readiness probe keeps the old revision. Check logs for the new revision. |

---

## 8. Security notes and current limitations

- **Authentication:** Bicep and the script always enable the single-user login (UI password 12+ chars; session secret 32+ chars) and set `COOKIE_SECURE=true`. There are no individual accounts, MFA, or rate limiting. Do not expose the app without the password. The manual Portal/CLI route can run without a password if you leave `ADMIN_PASSWORD` empty, but that is not recommended on a public URL.
- **Database firewall:** the `0.0.0.0` Azure-services firewall rule is required for the consumption Container App to reach PostgreSQL without VNet integration, but it permits connections from *any* Azure tenant. The DB is protected by a strong generated password and TLS. For stricter isolation, add VNet integration + a private endpoint / firewall restricted to outbound IPs (requires extending the Bicep; not included).
- **TLS verification:** `ssl=require` encrypts the DB connection and is the value Azure's own connection strings use, but it does **not** verify the server certificate. With a trusted CA bundle and `ssl=verify-full` (plus `PGSSLROOTCERT`), you get MITM protection; that is a reasonable next hardening step if you operate the app beyond a personal deployment. Do not use `sslmode=disable`/`require_secure_transport=OFF`.
- **Secrets:** `.azure-deploy.env` holds the DB/UI/session secrets in plaintext on your machine (mode `600`), and like any deployment, the secrets exist in ARM deployment parameters/history and Container Apps secret storage. Use a password manager, restrict Azure RBAC, and rotate if leaked. Never commit the file; `.gitignore` and `.dockerignore` exclude it. GitHub OIDC avoids a long-lived Azure client secret in GitHub.
- **ACR:** Bicep keeps the admin user disabled and uses system-identity `AcrPull`. The manual path enables the admin account for simplicity; turn it off and switch to identity if you keep the manual ACR.
- **Scheduler:** single replica; no HA for the web/scheduler. Azure may still restart the container on host maintenance; the scheduler resumes from the DB. The app's `create_all` schema setup means no migration history (see above).
- **Ephemeral storage:** `/app/data` is lost on revision replacement; Postgres persists. Image cache is best-effort. If custom adapters matter, bake them in or add persistent storage.
- **Browser fallback:** Chromium scrapes arbitrary shop pages inside the same container/network as the app. Memory/CPU limits and 25 s navigation timeouts apply. The app only fetches URLs you add; still, treat it as a personal tool, not multi-tenant SaaS.
- **Bot protection from Azure:** Polish shops commonly sit behind Cloudflare/Akamai and may block datacenter/Azure IPs or serve an interactive Cloudflare Turnstile challenge. In the UAE North deployment, `x-kom.pl` returned 403 and `komputronik.pl` served the security-verification page even through Chromium; `manual price entry` keeps history going and is the supported workaround. Extraction support (JSON-LD/OpenGraph/adapters) does not imply the store will serve the product HTML to automated clients. If a particular store is essential, check whether it offers an official API/affiliate feed; do not rely on CAPTCHA bypass.
- **FlareSolverr / anti-detect tools:** FlareSolverr, Byparr, Camoufox, nodriver, curl_cffi and similar tools can solve some JS/IUAM challenges, but Turnstile/managed challenges are risk-scored by IP/ASN and browser, and Turnstile support is partial/experimental (tracked in open PRs). A solver hosted on the same Azure datacenter IP does not change the IP signal; `cf_clearance` cookies are bound to IP + user agent and expire, so recurring scheduler checks may challenge again. They add another browser/container (memory/cost), need careful isolation (never expose a solver publicly), and bypassing bot protection may violate the store's terms. Realistic options are an official API/feed, a commercial unblocking/scraping API with residential PL egress (paid; still ToS-dependent), or manual entry. The app has no CAPTCHA-bypass tier by design; an optional external-fetch provider hook (e.g. a commercial API URL/key) could be added if you want to experiment, but it would not be guaranteed.
- **Cost:** list prices change; always confirm in the Azure pricing calculator. Log Analytics ingestion, ACR storage (2.1 GB image), and outbound bandwidth are usage-based.
- **Region availability:** `swedencentral` is the default in the script; if a SKU/feature is unavailable there for your subscription, deploy to `westeurope` or another supported region.
- **Stale docs:** [`PLAN.md`](../PLAN.md) describes the original plan (e.g. 128 GiB Postgres/non-public networking); this guide and `infra/main.bicep` are the source of truth for the actual deployment.

---

## 9. Quick verification checklist

After deploying (any path):

```bash
APP_URL="https://$(az containerapp show -g rg-pricetrack -n pricetrack-app --query properties.configuration.ingress.fqdn -o tsv)"
curl -fsS "$APP_URL/api/health" | jq '{status, db, scheduler_running, rss_running, products}'
az containerapp revision list -g rg-pricetrack -n pricetrack-app -o table
```

- [ ] `https://<app-url>` loads the PriceTrack UI over HTTPS (certificate valid; HTTP redirects to HTTPS).
- [ ] Login accepts the UI password from `.azure-deploy.env` (Bicep/script) or the value you chose.
- [ ] `/api/health` returns `status: "ok"`, `db: "ok"`, and the scheduler/RSS flags become `true`.
- [ ] Adding a x-kom/IKEA/etc. product URL scrapes immediately and shows a price/history.
- [ ] Deals tab shows pepper.pl items (RSS worker runs; may take a minute on first start).
- [ ] If using Playwright: a Media Expert or other JS-rendered URL succeeds via the browser fallback (check `scrape_log` / product detail extractor), or `/api/settings` reports Chromium ready.
- [ ] Restarting the app (new revision/image) keeps products and price history (Postgres), while `/app/data` adapters are expected to reset.
- [ ] For CI: a push to `main` builds/pushes/updates and the workflow's smoke test passes.
