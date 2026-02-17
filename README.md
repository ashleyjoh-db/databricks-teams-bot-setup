# databricks-teams-bot-setup

Creates all Azure resources needed to connect a Databricks Multi-Agent Supervisor (MAS) to Microsoft Teams via Azure Bot Service. Runs 18 steps: app registration, OAuth config, web app, bot, Teams channel, and code deployment.

The bot code is cloned from [databricks-solutions/teams-databricks-bot-service](https://github.com/databricks-solutions/teams-databricks-bot-service) and deployed to an Azure Web App. You can skip the clone by pointing `BOT_CODE_PATH` to a local copy.

## Prerequisites

- **Azure CLI** installed and logged in (`az login`)
- **git** installed (for cloning bot code)
- **python3** installed (used to generate a UUID)
- **zip** installed (for creating the deployment package)
- Azure AD permissions to create app registrations and service principals
- A Databricks workspace with a serving endpoint already deployed

## Quick Start

```bash
# 1. Copy the template
cp config.env.template config.env

# 2. Edit config.env with your values (see below)

# 3. Preview what will happen (no resources created)
bash setup_azure_teams_bot.sh --dry-run config.env

# 4. Run for real
bash setup_azure_teams_bot.sh config.env
```

## Command Line

```
bash setup_azure_teams_bot.sh [--dry-run] <config-file>
```

| Argument | Required | Description |
|---|---|---|
| `--dry-run` | No | Prints all commands without executing them |
| `<config-file>` | Yes | Path to your `.env` config file |

## Config File — Required Fields

| Variable | Example | Description |
|---|---|---|
| `PREFIX` | `my-teams-bot` | Naming prefix. All resources are named `{PREFIX}-app`, `{PREFIX}-bot`, etc. Must be lowercase, alphanumeric + hyphens. The web app name must be globally unique. |
| `LOCATION` | `eastus` | Azure region for all resources |
| `TENANT_ID` | `bf465dc7-...` | Azure tenant ID. Find via: `az account show --query tenantId -o tsv` |
| `DATABRICKS_WORKSPACE_URL` | `https://adb-123.15.azuredatabricks.net` | Full URL of your Databricks workspace |
| `SERVING_ENDPOINT_NAME` | `mas-81305b7b-endpoint` | Name of the Databricks serving endpoint |

## Config File — Optional Fields

| Variable | Default | Description |
|---|---|---|
| `RESOURCE_GROUP` | `{PREFIX}-rg` | Use an existing resource group instead of creating one |
| `BOT_DISPLAY_NAME` | `{PREFIX}-bot` | Display name for the bot in Azure |
| `APP_SERVICE_SKU` | `B1` | App Service Plan tier. B1 (~$13/mo) is minimum for Always On. F1 is free but limited. |
| `PYTHON_RUNTIME` | `PYTHON:3.13` | Python runtime version for the web app |
| `BOT_CODE_PATH` | *(clones from GitHub)* | Path to local bot code directory (the `teams-bot` folder). If set, skips `git clone` and deploys from this path instead. |

## What It Creates

| Resource | Name | Notes |
|---|---|---|
| Resource Group | `{PREFIX}-rg` | Skipped if `RESOURCE_GROUP` is set |
| App Registration | `{PREFIX}-bot` | With OAuth config, scopes, and Graph permissions |
| App Service Plan | `{PREFIX}-plan` | Linux, B1 tier by default |
| Web App | `{PREFIX}-app` | Python runtime, code deployed via zip |
| Azure Bot | `{PREFIX}-bot` | SingleTenant, F0 (free) SKU |
| Teams Channel | — | Enabled on the bot |
| OAuth Connection | `{PREFIX}-oauth` | AAD v2, `access_as_user` scope |

## Microsoft Graph Permissions

The script configures three delegated [Microsoft Graph permissions](https://learn.microsoft.com/en-us/graph/permissions-reference) using their well-known GUIDs:

| GUID | Permission | Purpose |
|---|---|---|
| `64a6cdd6-aab1-4aaf-94b8-3cc8405e90d0` | `email` | Read user's email address |
| `37f7f235-527c-4136-accd-4a02d197296e` | `openid` | Sign users in |
| `14dad69e-099b-42c9-810b-d002981feec1` | `profile` | Read user's basic profile |

These are standard Microsoft-published IDs, not secrets. The script also creates a custom `access_as_user` scope on the app registration for the Bot Framework OAuth flow.

## After the Script Completes

The script prints a federation policy command at the end. You **must** run it manually with the Databricks CLI:

```bash
databricks account federation-policy create --json '{
  "oidc_policy": {
    "issuer": "https://login.microsoftonline.com/{TENANT_ID}/v2.0",
    "audiences": ["{APP_ID}"],
    "subject_claim": "preferred_username"
  }
}'
```

Replace `{TENANT_ID}` and `{APP_ID}` with the values printed in the script output.

Then test in **Azure Portal > Azure Bot > Settings > Test in Web Chat**.

## Sensitive Output

The script prints `APP_ID` and `CLIENT_SECRET` at the end. Save these — the client secret cannot be retrieved again from Azure.

## Deploying to Teams

The script enables the Teams channel (Step 14), so the bot is already Teams-capable. Getting it into users' Teams clients requires a few additional steps depending on the audience.

### Personal test

From **Azure Portal > Azure Bot > Channels > Microsoft Teams**, click **Open in Teams**. This opens a 1:1 chat with the bot immediately — no extra setup needed. Works for anyone with access to the Azure resource.

### Distributing to other users

To make the bot available to others in the organization, you need a **Teams App Package** — a zip containing a `manifest.json` and two icon files (192x192 color, 32x32 outline). The manifest references the bot's App ID. See [Microsoft's Teams app manifest docs](https://learn.microsoft.com/en-us/microsoftteams/platform/resources/schema/manifest-schema) for the full schema.

Distribution options:

| Method | Who | Notes |
|---|---|---|
| **Sideloading** | Each user | Upload the zip in Teams (Apps > Manage your apps > Upload). Requires admin to have enabled sideloading. |
| **Org app catalog** | Teams admin | Upload to the organization's app catalog. Appears in the Apps store for all users. |
| **Teams Admin Center** | Teams admin | Push the app to specific users or groups. |

### Admin consent for SSO

The script configures OAuth with `email`, `openid`, and `profile` scopes. For users other than the app creator to authenticate without individual consent prompts, an Azure AD admin should grant org-wide consent:

```bash
az ad app permission admin-consent --id {APP_ID}
```

Without this, each user is prompted to consent individually (which may be blocked by org policy).
