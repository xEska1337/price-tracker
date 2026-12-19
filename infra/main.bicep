// PriceTrack — Azure infrastructure
// Deploys: Log Analytics, Container Registry, Container Apps environment + app,
// PostgreSQL Flexible Server (database + Azure-services firewall rule).
//
// Recommended (creates everything, builds the image, updates the app, forces a revision so
// secret changes take effect):
//   ./scripts/azure-deploy.sh --location swedencentral
//
// Or deploy the infrastructure directly, then build/push the image and update the app:
//   az deployment group create -g rg-pricetrack -n pricetrack-infra -f infra/main.bicep \
//     -p location=swedencentral adminPassword='<ui-password-12+>' pgPassword='<db-password>' \
//        secretKey='<random-32+>'
//   az acr build -r <acrName> -t pricetrack:latest --target runtime-browser .
//   az containerapp update -g rg-pricetrack -n pricetrack-app \
//     --image <acrLoginServer>/pricetrack:latest --revision-suffix "cfg$(date -u +%Y%m%d%H%M%S)"
//
// WARNING: redeploying this file without -p containerImage=<current image> reverts the app to the
// temporary hello-world placeholder. On first deploy, containerImage is empty and the placeholder
// listens on port 80 while probes/ingress target 8000, so the app URL is not usable until the first
// real image is pushed. The deploy script and CI handle this automatically.
// Changing app secrets in Bicep does NOT create a new revision by itself; force one with
// `az containerapp update ... --revision-suffix ...` (the deploy script does this for you).
// See docs/azure-deployment.md for the full guide.

@description('Azure region for all resources. Defaults to the resource group location.')
param location string = resourceGroup().location

@description('Prefix used in resource names. Lowercase letters and digits only (3-20 chars). ACR and PostgreSQL names get a unique suffix derived from the resource group.')
@minLength(3)
@maxLength(20)
param namePrefix string = 'pricetrack'

@description('Password for the PriceTrack UI (minimum 12 characters). Bicep and the deploy script always enable the login overlay; use the manual Portal setup or local runs if you intentionally want no auth.')
@secure()
@minLength(12)
@maxLength(128)
param adminPassword string

@description('Secret used to sign session cookies (minimum 32 characters, e.g. `openssl rand -hex 32`). Rotating it invalidates existing sessions.')
@secure()
@minLength(32)
@maxLength(256)
param secretKey string

@description('Password for the PostgreSQL admin user. Required so redeployments do not silently rotate the database password. Must be 8-128 chars and meet Azure complexity rules (upper, lower, digit, special). Keep it stable; changing it rotates the DB password immediately while the app picks it up on the next revision.')
@secure()
@minLength(8)
@maxLength(128)
param pgPassword string

@description('Container image to run. Empty = temporary hello-world placeholder until the first image is built and pushed (scripts/azure-deploy.sh or CI does this).')
param containerImage string = ''

@description('Scheduler poll loop interval in seconds.')
param scrapePollSeconds int = 30

@description('Enable the Playwright/Chromium fallback. Set false only if you deploy the lean runtime-slim image.')
param playwrightEnabled bool = true

// Globally unique names: ACR login server and PostgreSQL hostname must be unique across Azure.
// uniqueString(resourceGroup().id) is stable for the lifetime of the resource group.
var suffix = uniqueString(resourceGroup().id)
var acrName = '${namePrefix}${suffix}'
var envName = '${namePrefix}-env'
var appName = '${namePrefix}-app'
var pgServerName = '${namePrefix}-pg-${suffix}'
var dbName = 'pricetrack'
var pgAdminUser = 'pricetrack'
var logName = '${namePrefix}-logs'

// SQLAlchemy + asyncpg: the URL query parameter is `ssl=require` (asyncpg's keyword), NOT
// `sslmode=require` (asyncpg.connect() rejects that keyword). Azure PostgreSQL requires TLS.
// uriComponent() encodes the password so special characters in pgPassword do not break the URL;
// SQLAlchemy unquotes it again before passing it to asyncpg.
var databaseUrl = 'postgresql+asyncpg://${pgAdminUser}:${uriComponent(pgPassword)}@${pgServerName}.postgres.database.azure.com:5432/${dbName}?ssl=require'

// ---------------------------------------------------------------- registry ---
// New ACRs can use ABAC repository permissions, where legacy AcrPull/AcrPush are not honored.
// Pin the legacy RBAC mode so the system-assigned identity + AcrPull role below keeps working,
// and pin ARM-audience authentication (used by az acr login / managed identity pulls).
// ACR 2025-11-01 is required for roleAssignmentMode; see docs/azure-deployment.md.
resource acr 'Microsoft.ContainerRegistry/registries@2025-11-01' = {
  name: acrName
  location: location
  sku: { name: 'Basic' }
  properties: {
    adminUserEnabled: false
    publicNetworkAccess: 'Enabled'
    roleAssignmentMode: 'LegacyRegistryPermissions'
    policies: {
      azureADAuthenticationAsArmPolicy: { status: 'enabled' }
    }
  }
}

// ------------------------------------------------------------- log analytics -
resource logs 'Microsoft.OperationalInsights/workspaces@2022-10-01' = {
  name: logName
  location: location
  properties: {
    sku: { name: 'PerGB2018' }
    retentionInDays: 30
  }
}

// ------------------------------------------------------- container apps env --
resource environment 'Microsoft.App/managedEnvironments@2024-03-01' = {
  name: envName
  location: location
  properties: {
    appLogsConfiguration: {
      destination: 'log-analytics'
      logAnalyticsConfiguration: {
        customerId: logs.properties.customerId
        sharedKey: logs.listKeys().primarySharedKey
      }
    }
    workloadProfiles: [
      { name: 'Consumption', workloadProfileType: 'Consumption' }
    ]
  }
}

// ------------------------------------------------------------ postgres --------
resource pg 'Microsoft.DBforPostgreSQL/flexibleServers@2024-08-01' = {
  name: pgServerName
  location: location
  sku: {
    name: 'Standard_B1ms'
    tier: 'Burstable'
  }
  properties: {
    version: '16'
    administratorLogin: pgAdminUser
    administratorLoginPassword: pgPassword
    storage: { storageSizeGB: 32 }
    backup: { backupRetentionDays: 7, geoRedundantBackup: 'Disabled' }
    network: { publicNetworkAccess: 'Enabled' }
    highAvailability: { mode: 'Disabled' }
  }
}

resource pgDb 'Microsoft.DBforPostgreSQL/flexibleServers/databases@2024-08-01' = {
  parent: pg
  name: dbName
  properties: { charset: 'UTF8', collation: 'en_US.utf8' }
}

// Allow Azure-hosted Container Apps egress through the public endpoint. Without this rule the
// app cannot reach PostgreSQL. For stricter isolation, use VNet integration/private access.
resource pgFirewallAzure 'Microsoft.DBforPostgreSQL/flexibleServers/firewallRules@2024-08-01' = {
  parent: pg
  name: 'AllowAzureServices'
  properties: {
    startIpAddress: '0.0.0.0'
    endIpAddress: '0.0.0.0'
  }
}

// ------------------------------------------------------------- container app --
resource app 'Microsoft.App/containerApps@2024-03-01' = {
  name: appName
  location: location
  identity: { type: 'SystemAssigned' }
  properties: {
    managedEnvironmentId: environment.id
    configuration: {
      ingress: {
        external: true
        targetPort: 8000
        transport: 'http'
        allowInsecure: false
        traffic: [{ latestRevision: true, weight: 100 }]
      }
      registries: [
        {
          // Use the actual login server (may include a DNS hash if domain name label scope is used).
          server: acr.properties.loginServer
          identity: 'system'
        }
      ]
      secrets: [
        {
          name: 'database-url'
          // databaseUrl is built from the @secure() pgPassword; the linter cannot see through the
          // concatenation, but the value is stored only as a Container Apps secret.
          #disable-next-line use-secure-value-for-secure-inputs
          value: databaseUrl
        }
        {
          name: 'admin-password'
          value: adminPassword
        }
        {
          name: 'secret-key'
          value: secretKey
        }
      ]
    }
    template: {
      // Exactly one replica: the in-process scheduler/RSS workers must not run twice.
      scale: {
        minReplicas: 1
        maxReplicas: 1
        rules: []
      }
      containers: [
        {
          name: 'app'
          image: containerImage == '' ? 'mcr.microsoft.com/azuredocs/containerapps-helloworld:latest' : containerImage
          // The app + a single headless Chromium page normally fit in 0.5 vCPU / 1Gi. If the
          // browser fallback is OOM-killed under load, bump this to the next ACA pair (1.0 / 2Gi).
          resources: { cpu: json('0.5'), memory: '1Gi' }
          env: [
            { name: 'DATABASE_URL', secretRef: 'database-url' }
            { name: 'ADMIN_PASSWORD', secretRef: 'admin-password' }
            { name: 'SECRET_KEY', secretRef: 'secret-key' }
            { name: 'COOKIE_SECURE', value: 'true' }
            { name: 'SCRAPE_POLL_SECONDS', value: string(scrapePollSeconds) }
            { name: 'PLAYWRIGHT_ENABLED', value: string(playwrightEnabled) }
          ]
          probes: [
            {
              // Startup + liveness deliberately do NOT touch the database: a DB blip should mark
              // the replica not-ready (removed from traffic), not kill/restart the whole process.
              type: 'Startup'
              httpGet: { path: '/api/health/live', port: 8000, scheme: 'HTTP' }
              initialDelaySeconds: 5
              periodSeconds: 5
              timeoutSeconds: 3
              failureThreshold: 60
            }
            {
              type: 'Liveness'
              httpGet: { path: '/api/health/live', port: 8000, scheme: 'HTTP' }
              initialDelaySeconds: 20
              periodSeconds: 30
              timeoutSeconds: 5
              failureThreshold: 3
            }
            {
              // Readiness checks DB + runtime; /api/health returns 500 if PostgreSQL is unreachable.
              type: 'Readiness'
              httpGet: { path: '/api/health', port: 8000, scheme: 'HTTP' }
              initialDelaySeconds: 5
              periodSeconds: 10
              timeoutSeconds: 5
              failureThreshold: 3
            }
          ]
        }
      ]
    }
  }
  // The database, schema and firewall rule must exist before the app starts its lifespan
  // (init_db() creates tables; the scheduler starts immediately). The registry is already an
  // implicit dependency through `acr.properties.loginServer` above.
  dependsOn: [pgDb, pgFirewallAzure]
}

// Let the Container App pull its image from ACR using its system-assigned managed identity.
// Role assignments require Owner or User Access Administrator on the resource group.
resource acrPull 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: acr
  name: guid(acr.id, app.id, 'AcrPull')
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '7f951dda-4ed3-4680-a7ca-43fe172d538d')
    principalId: app.identity.principalId
    principalType: 'ServicePrincipal'
  }
}

// ----------------------------------------------------------------- outputs ---
output appUrl string = 'https://${app.properties.configuration.ingress.fqdn}'
output appFqdn string = app.properties.configuration.ingress.fqdn
output appName string = app.name
output acrName string = acr.name
output acrLoginServer string = acr.properties.loginServer
output containerRegistry string = acr.properties.loginServer
output postgresHost string = '${pgServerName}.postgres.database.azure.com'
output resourceGroupName string = resourceGroup().name
output location string = location
