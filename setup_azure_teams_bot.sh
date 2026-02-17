#!/usr/bin/env bash
# =============================================================================
# setup_azure_teams_bot.sh
#
# Creates all Azure resources needed to connect a Databricks agent to MS Teams.
# Assumes a working Databricks workspace with a serving endpoint already exists.
#
# Usage:
#   cp config.env.template config.env
#   # Edit config.env with your values
#   bash setup_azure_teams_bot.sh config.env
#
# Dry run (prints commands without executing):
#   bash setup_azure_teams_bot.sh --dry-run config.env
#
# Prerequisites:
#   - Azure CLI installed and logged in (az login)
#   - git installed (for cloning bot code)
#   - Sufficient Azure AD permissions to create app registrations
# =============================================================================

set -euo pipefail

# ---------------------------------------------------------------------------
# Load and validate config
# ---------------------------------------------------------------------------

DRY_RUN=false
if [[ "${1:-}" == "--dry-run" ]]; then
  DRY_RUN=true
  shift
fi

CONFIG_FILE="${1:-}"
if [[ -z "$CONFIG_FILE" ]]; then
  echo "Usage: $0 [--dry-run] <config.env>"
  echo "  Copy config.env.template to config.env and fill in your values."
  echo "  --dry-run  Print commands without executing them"
  exit 1
fi

if [[ ! -f "$CONFIG_FILE" ]]; then
  echo "ERROR: Config file not found: $CONFIG_FILE"
  exit 1
fi

# Source the config file
set -a
source "$CONFIG_FILE"
set +a

# Apply defaults for optional params
APP_SERVICE_SKU="${APP_SERVICE_SKU:-B1}"
PYTHON_RUNTIME="${PYTHON_RUNTIME:-PYTHON:3.13}"
BOT_DISPLAY_NAME="${BOT_DISPLAY_NAME:-${PREFIX}-bot}"
BOT_CODE_PATH="${BOT_CODE_PATH:-}"

# Validate required params
MISSING=()
[[ -z "${PREFIX:-}" ]]                  && MISSING+=("PREFIX")
[[ -z "${LOCATION:-}" ]]               && MISSING+=("LOCATION")
[[ -z "${TENANT_ID:-}" ]]              && MISSING+=("TENANT_ID")
[[ -z "${DATABRICKS_WORKSPACE_URL:-}" ]] && MISSING+=("DATABRICKS_WORKSPACE_URL")
[[ -z "${SERVING_ENDPOINT_NAME:-}" ]]  && MISSING+=("SERVING_ENDPOINT_NAME")

if [[ ${#MISSING[@]} -gt 0 ]]; then
  echo "ERROR: Missing required config values:"
  for m in "${MISSING[@]}"; do echo "  - $m"; done
  exit 1
fi

# Derive resource names from prefix
RG_NAME="${RESOURCE_GROUP:-${PREFIX}-rg}"
CREATE_RG=true
if [[ -n "${RESOURCE_GROUP:-}" ]]; then
  CREATE_RG=false
fi
PLAN_NAME="${PREFIX}-plan"
APP_NAME="${PREFIX}-app"
BOT_NAME="${PREFIX}-bot"
OAUTH_CONNECTION_NAME="${PREFIX}-oauth"

echo "============================================"
echo "Azure Teams Bot Setup"
echo "============================================"
echo "  PREFIX:             $PREFIX"
echo "  LOCATION:           $LOCATION"
echo "  TENANT_ID:          $TENANT_ID"
echo "  WORKSPACE_URL:      $DATABRICKS_WORKSPACE_URL"
echo "  ENDPOINT:           $SERVING_ENDPOINT_NAME"
echo "  Resource Group:     $RG_NAME"
echo "  App Service Plan:   $PLAN_NAME"
echo "  Web App:            $APP_NAME"
echo "  Bot:                $BOT_NAME"
echo "  OAuth Connection:   $OAUTH_CONNECTION_NAME"
echo "============================================"
echo ""

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

step() {
  STEP_NUM=$((${STEP_NUM:-0} + 1))
  echo ""
  echo "--- Step $STEP_NUM: $1 ---"
}

# run_cmd: Execute a command, or just print it in dry-run mode.
run_cmd() {
  if [[ "$DRY_RUN" == "true" ]]; then
    echo "  [DRY RUN] $*"
  else
    "$@"
  fi
}

if [[ "$DRY_RUN" == "true" ]]; then
  echo ""
  echo "*** DRY RUN MODE — no resources will be created ***"
fi

# ---------------------------------------------------------------------------
# Step 1: Resource Group
# ---------------------------------------------------------------------------
step "Resource Group"

if [[ "$CREATE_RG" == "true" ]]; then
  run_cmd az group create \
    --name "$RG_NAME" \
    --location "$LOCATION" \
    --output none
  echo "  Created: $RG_NAME"
else
  if [[ "$DRY_RUN" == "true" ]]; then
    echo "  [DRY RUN] az group show --name $RG_NAME --output none"
  else
    az group show --name "$RG_NAME" --output none 2>/dev/null || {
      echo "  ERROR: Resource group '$RG_NAME' not found."
      exit 1
    }
  fi
  echo "  Using existing: $RG_NAME"
fi

# ---------------------------------------------------------------------------
# Step 2: App Registration
# ---------------------------------------------------------------------------
step "Create App Registration"

if [[ "$DRY_RUN" == "true" ]]; then
  echo "  [DRY RUN] az ad app create --display-name $BOT_DISPLAY_NAME --sign-in-audience AzureADMyOrg --requested-access-token-version 2 --query appId -o tsv"
  APP_ID="00000000-0000-0000-0000-000000000000"
else
  APP_ID=$(az ad app create \
    --display-name "$BOT_DISPLAY_NAME" \
    --sign-in-audience "AzureADMyOrg" \
    --requested-access-token-version 2 \
    --query appId -o tsv)
fi

echo "  App ID: $APP_ID"

# Get the object ID (needed for Graph API calls)
if [[ "$DRY_RUN" == "true" ]]; then
  echo "  [DRY RUN] az ad app show --id $APP_ID --query id -o tsv"
  APP_OBJECT_ID="00000000-0000-0000-0000-000000000001"
else
  APP_OBJECT_ID=$(az ad app show --id "$APP_ID" --query id -o tsv)
fi
echo "  Object ID: $APP_OBJECT_ID"

# ---------------------------------------------------------------------------
# Step 3: Service Principal
# ---------------------------------------------------------------------------
step "Create Service Principal"

run_cmd az ad sp create --id "$APP_ID" --output none 2>/dev/null || true
echo "  Service principal created for $APP_ID"

# ---------------------------------------------------------------------------
# Step 4: Client Secret
# ---------------------------------------------------------------------------
step "Create Client Secret"

if [[ "$DRY_RUN" == "true" ]]; then
  echo "  [DRY RUN] az ad app credential reset --id $APP_ID --append --query password -o tsv"
  CLIENT_SECRET="DRY-RUN-SECRET-PLACEHOLDER"
else
  CLIENT_SECRET=$(az ad app credential reset \
    --id "$APP_ID" \
    --append \
    --query password -o tsv)
fi

echo "  Client secret created (saved in memory for later steps)"

# ---------------------------------------------------------------------------
# Step 5: OAuth — Redirect URI
# ---------------------------------------------------------------------------
step "Configure Redirect URI"

run_cmd az ad app update --id "$APP_ID" \
  --web-redirect-uris "https://token.botframework.com/.auth/web/redirect"

echo "  Redirect URI set"

# ---------------------------------------------------------------------------
# Step 6: OAuth — Optional Claims (preferred_username on access token)
# ---------------------------------------------------------------------------
step "Configure Optional Claims"

run_cmd az ad app update --id "$APP_ID" \
  --optional-claims '{"accessToken":[{"name":"preferred_username","essential":false}]}'

echo "  Optional claim 'preferred_username' added to access token"

# ---------------------------------------------------------------------------
# Step 7: OAuth — Application ID URI
# ---------------------------------------------------------------------------
step "Set Application ID URI"

run_cmd az ad app update --id "$APP_ID" \
  --identifier-uris "api://$APP_ID"

echo "  Application ID URI: api://$APP_ID"

# ---------------------------------------------------------------------------
# Step 8: OAuth — access_as_user scope (Graph API)
# ---------------------------------------------------------------------------
step "Create access_as_user scope (Graph API)"

# No native CLI parameter exists for oauth2PermissionScopes.
# Token version was already set to 2 at app creation (--requested-access-token-version 2).
SCOPE_ID=$(python3 -c "import uuid; print(str(uuid.uuid4()))")

run_cmd az rest --method PATCH \
  --url "https://graph.microsoft.com/v1.0/applications/$APP_OBJECT_ID" \
  --headers "Content-Type=application/json" \
  --body "{
    \"api\": {
      \"oauth2PermissionScopes\": [{
        \"id\": \"$SCOPE_ID\",
        \"adminConsentDescription\": \"Allow the application to access the API as a user\",
        \"adminConsentDisplayName\": \"Access API as signed-in user\",
        \"userConsentDescription\": \"Allow the application to access the API as you\",
        \"userConsentDisplayName\": \"Access API as you\",
        \"isEnabled\": true,
        \"type\": \"User\",
        \"value\": \"access_as_user\"
      }]
    }
  }" \
  --output none

echo "  Scope 'access_as_user' created (ID: $SCOPE_ID)"

# ---------------------------------------------------------------------------
# Step 9: OAuth — Microsoft Graph delegated permissions
# ---------------------------------------------------------------------------
step "Add Microsoft Graph delegated permissions"

# Microsoft Graph app ID: 00000003-0000-0000-c000-000000000000
# email:   64a6cdd6-aab1-4aaf-94b8-3cc8405e90d0
# openid:  37f7f235-527c-4136-accd-4a02d197296e
# profile: 14dad69e-099b-42c9-810b-d002981feec1
run_cmd az ad app permission add --id "$APP_ID" \
  --api 00000003-0000-0000-c000-000000000000 \
  --api-permissions \
    64a6cdd6-aab1-4aaf-94b8-3cc8405e90d0=Scope \
    37f7f235-527c-4136-accd-4a02d197296e=Scope \
    14dad69e-099b-42c9-810b-d002981feec1=Scope

echo "  Added: email, openid, profile"

# ---------------------------------------------------------------------------
# Step 10: App Service Plan
# ---------------------------------------------------------------------------
step "Create App Service Plan"

run_cmd az appservice plan create \
  --name "$PLAN_NAME" \
  --resource-group "$RG_NAME" \
  --sku "$APP_SERVICE_SKU" \
  --is-linux \
  --output none

echo "  Created: $PLAN_NAME ($APP_SERVICE_SKU, Linux)"

# ---------------------------------------------------------------------------
# Step 11: Create Web App
# NOTE: We create the web app first, set env vars, then deploy code.
#       This ensures the app has all required config at startup.
#       Using az webapp create (not az webapp up) gives us full control
#       over the deployment lifecycle and avoids overwriting app settings.
# ---------------------------------------------------------------------------
step "Create Web App"

run_cmd az webapp create \
  --resource-group "$RG_NAME" \
  --name "$APP_NAME" \
  --plan "$PLAN_NAME" \
  --runtime "$PYTHON_RUNTIME" \
  --output none

echo "  Created: $APP_NAME"

# Enable Docker container logging for troubleshooting
run_cmd az webapp log config \
  --resource-group "$RG_NAME" \
  --name "$APP_NAME" \
  --docker-container-logging filesystem \
  --output none

echo "  Docker container logging enabled"

# ---------------------------------------------------------------------------
# Step 12: Get Web App Hostname
# NOTE: --domain-name-scope NoReuse (default in recent CLI) may generate a
#       hostname with a random suffix. Query the actual hostname rather than
#       assuming {APP_NAME}.azurewebsites.net.
# ---------------------------------------------------------------------------
step "Get Web App Hostname"

if [[ "$DRY_RUN" == "true" ]]; then
  APP_HOSTNAME="${APP_NAME}.azurewebsites.net"
  echo "  [DRY RUN] az webapp show --resource-group $RG_NAME --name $APP_NAME --query defaultHostName -o tsv"
else
  APP_HOSTNAME=$(az webapp show --resource-group "$RG_NAME" --name "$APP_NAME" --query defaultHostName -o tsv)
fi

echo "  Hostname: $APP_HOSTNAME"
echo "  URL: https://$APP_HOSTNAME"

# ---------------------------------------------------------------------------
# Step 13: Azure Bot
# ---------------------------------------------------------------------------
step "Create Azure Bot"

run_cmd az bot create \
  --resource-group "$RG_NAME" \
  --name "$BOT_NAME" \
  --app-type SingleTenant \
  --appid "$APP_ID" \
  --tenant-id "$TENANT_ID" \
  --sku F0 \
  --location global \
  --endpoint "https://$APP_HOSTNAME/api/messages" \
  --output none

echo "  Created: $BOT_NAME (SingleTenant, F0)"
echo "  Endpoint: https://$APP_HOSTNAME/api/messages"

# ---------------------------------------------------------------------------
# Step 14: Teams Channel
# ---------------------------------------------------------------------------
step "Enable Teams Channel"

if [[ "$DRY_RUN" == "true" ]]; then
  echo "  [DRY RUN] az bot msteams create --resource-group $RG_NAME --name $BOT_NAME --output none"
else
  az bot msteams create \
    --resource-group "$RG_NAME" \
    --name "$BOT_NAME" \
    --output none 2>/dev/null || {
    echo "  WARNING: Teams channel creation failed."
    echo "  You may need to accept Terms of Service in Azure Portal:"
    echo "  Azure Bot > Channels > Microsoft Teams"
  }
fi

echo "  Teams channel enabled"

# ---------------------------------------------------------------------------
# Step 15: Bot OAuth Connection
# ---------------------------------------------------------------------------
step "Create Bot OAuth Connection"

run_cmd az bot authsetting create \
  --resource-group "$RG_NAME" \
  --name "$BOT_NAME" \
  --setting-name "$OAUTH_CONNECTION_NAME" \
  --provider-scope-string "api://$APP_ID/access_as_user" \
  --client-id "$APP_ID" \
  --client-secret "$CLIENT_SECRET" \
  --service "Aadv2" \
  --parameters \
    tenantId="$TENANT_ID" \
  --output none

echo "  OAuth connection: $OAUTH_CONNECTION_NAME"

# ---------------------------------------------------------------------------
# Step 16: Web App Environment Variables
# NOTE: Set BEFORE deploying code (Step 17) so the app has all required
#       env vars at startup. Includes SCM_DO_BUILD_DURING_DEPLOYMENT=True
#       to enable Oryx build during zip deployment.
# ---------------------------------------------------------------------------
step "Configure Web App Environment Variables"

# Use JSON file to avoid shell escaping issues (client secret may contain ~, $, etc.)
APP_SETTINGS_FILE=$(mktemp)
cat > "$APP_SETTINGS_FILE" <<SETTINGS_EOF
[
  {"name":"ConnectionName","value":"$OAUTH_CONNECTION_NAME"},
  {"name":"DATABRICKS_HOST","value":"$DATABRICKS_WORKSPACE_URL"},
  {"name":"MicrosoftAppId","value":"$APP_ID"},
  {"name":"MicrosoftAppPassword","value":"$CLIENT_SECRET"},
  {"name":"MicrosoftAppType","value":"singletenant"},
  {"name":"MicrosoftTenantId","value":"$TENANT_ID"},
  {"name":"SERVING_ENDPOINT_NAME","value":"$SERVING_ENDPOINT_NAME"},
  {"name":"SCM_DO_BUILD_DURING_DEPLOYMENT","value":"True"},
  {"name":"WEBSITE_HTTPLOGGING_RETENTION_DAYS","value":"3"}
]
SETTINGS_EOF

run_cmd az webapp config appsettings set \
  --resource-group "$RG_NAME" \
  --name "$APP_NAME" \
  --settings @"$APP_SETTINGS_FILE" \
  --output none

rm -f "$APP_SETTINGS_FILE"

echo "  Environment variables configured"

# Set startup command now (before deployment) so the app starts correctly
run_cmd az webapp config set \
  --resource-group "$RG_NAME" \
  --name "$APP_NAME" \
  --startup-file "python3 app.py" \
  --output none

echo "  Startup command: python3 app.py"

# ---------------------------------------------------------------------------
# Step 17: Deploy Bot Code
# NOTE: Uses zip deployment instead of 'az webapp up' to avoid overwriting
#       app settings. The Oryx build is triggered by SCM_DO_BUILD_DURING_
#       DEPLOYMENT=True (set in Step 16).
# ---------------------------------------------------------------------------
step "Deploy Bot Code"

if [[ -n "$BOT_CODE_PATH" ]]; then
  DEPLOY_DIR="$BOT_CODE_PATH"
  echo "  Using existing bot code: $DEPLOY_DIR"
else
  if [[ "$DRY_RUN" == "true" ]]; then
    DEPLOY_DIR="/tmp/dry-run-placeholder/repo/teams-bot"
    echo "  [DRY RUN] git clone --depth 1 https://github.com/databricks-solutions/teams-databricks-bot-service.git /tmp/.../repo"
  else
    DEPLOY_DIR=$(mktemp -d)
    echo "  Cloning bot code to: $DEPLOY_DIR"
    git clone --depth 1 https://github.com/databricks-solutions/teams-databricks-bot-service.git "$DEPLOY_DIR/repo"
    DEPLOY_DIR="$DEPLOY_DIR/repo/teams-bot"
  fi
fi

echo "  Deploying from: $DEPLOY_DIR"

if [[ "$DRY_RUN" == "true" ]]; then
  echo "  [DRY RUN] (cd $DEPLOY_DIR && zip -r /tmp/deploy.zip .)"
  run_cmd az webapp deployment source config-zip \
    --resource-group "$RG_NAME" \
    --name "$APP_NAME" \
    --src "/tmp/deploy.zip" \
    --timeout 600
else
  DEPLOY_ZIP=$(mktemp).zip
  echo "  Creating deployment zip..."
  (cd "$DEPLOY_DIR" && zip -r "$DEPLOY_ZIP" . -x '*.git*') > /dev/null
  echo "  Uploading and building (this may take a few minutes)..."
  az webapp deployment source config-zip \
    --resource-group "$RG_NAME" \
    --name "$APP_NAME" \
    --src "$DEPLOY_ZIP" \
    --timeout 600
  rm -f "$DEPLOY_ZIP"
fi

echo "  Deployment complete"

# ---------------------------------------------------------------------------
# Step 18: Restart Web App
# ---------------------------------------------------------------------------
step "Restart Web App"

run_cmd az webapp restart \
  --resource-group "$RG_NAME" \
  --name "$APP_NAME"

echo "  Web app restarted"

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
echo ""
echo "============================================"
if [[ "$DRY_RUN" == "true" ]]; then
  echo "Dry Run Complete! (no resources were created)"
else
  echo "Setup Complete!"
fi
echo "============================================"
echo ""
echo "Resources created:"
echo "  Resource Group:     $RG_NAME"
echo "  App Registration:   $APP_ID"
echo "  Web App:            https://$APP_HOSTNAME"
echo "  Bot:                $BOT_NAME"
echo "  OAuth Connection:   $OAUTH_CONNECTION_NAME"
echo ""
echo "Next steps:"
echo "  1. Create a Databricks federation policy for APP_ID: $APP_ID"
echo "     databricks account federation-policy create --json '{"
echo "       \"oidc_policy\": {"
echo "         \"issuer\": \"https://login.microsoftonline.com/$TENANT_ID/v2.0\","
echo "         \"audiences\": [\"$APP_ID\"],"
echo "         \"subject_claim\": \"preferred_username\""
echo "       }"
echo "     }'"
echo ""
echo "  2. Test in Azure Portal:"
echo "     Azure Bot > Settings > Test in Web Chat"
echo ""
echo "  3. (Optional) Install Teams app:"
echo "     Azure Bot > Channels > Microsoft Teams > Open in Teams"
echo ""
echo "--- Sensitive values (save these!) ---"
echo "  APP_ID:        $APP_ID"
echo "  CLIENT_SECRET: $CLIENT_SECRET"
echo "============================================"
