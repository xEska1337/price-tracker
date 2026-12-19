// PriceTrack — standard Container Apps environment + app for existing resources.
//
// Use this when the ACR, PostgreSQL server and Log Analytics workspace already exist but you
// want to create ONLY the standard (non-Express) Container Apps environment and app through the
// Azure Portal "Deploy a custom template" GUI, or via:
//   az deployment group create -g rg-pricetrack -n pricetrack-app-only -f infra/containerapp-only.bicep \
//     -p adminPassword='...' pgPassword='...' secretKey='...'
//
// Defaults match the manual deployment created for xEska1337/price-tracker:
//   ACR            pricetrack                   (existing, admin user enabled; image pricetrack:latest)
//   PostgreSQL     pricetrackerpostgressql       (existing, database `pricetrack`, UAE North)
//   Log Analytics  pricetrack-logs               (existing, UAE North)
//   Environment    pricetrack-env                (new, standard; NOT Express)
//   Container App  pricetrack-app                (new, always-on 1 replica, HTTP probes)
//
// This template does NOT create ACR/PostgreSQL/Log Analytics, does not use Express, and does
// not create a managed-identity role assignment: it authenticates the image pull with the ACR
// admin credentials (which are enabled on the existing registry). Set adminUserEnabled=false and
// switch to identity + AcrPull if you later harden the registry.

@description('Region for the new Container Apps environment and app. Must match the Log Analytics workspace region. Defaults to UAE North for the existing deployment.')
param location string = 'uaenorth'

@description('Name of the new standard Container Apps environment.')
param envName string = 'pricetrack-env'

@description('Name of the new Container App.')
param appName string = 'pricetrack-app'

@description('Existing Log Analytics workspace in this resource group. Must be in the same region as the environment.')
param workspaceName string = 'pricetrack-logs'

@description('Existing Azure Container Registry in this resource group (admin user must be enabled for this template).')
param acrName string = 'pricetrack'

@description('Existing PostgreSQL Flexible Server hostname (without https:// and without port).')
param postgresHost string = 'pricetrackerpostgressql.postgres.database.azure.com'

@description('Existing database name.')
param dbName string = 'pricetrack'

@description('Image tag in the ACR to deploy.')
param imageTag string = 'latest'

@description('PriceTrack UI password (minimum 12 characters).')
@secure()
@minLength(12)
@maxLength(128)
param adminPassword string

@description('Existing PostgreSQL admin password for user `pricetrack`.')
@secure()
@minLength(8)
@maxLength(128)
param pgPassword string

@description('Session-cookie signing secret (minimum 32 characters; e.g. `openssl rand -hex 32`).')
@secure()
@minLength(32)
@maxLength(256)
param secretKey string

var databaseUrl = 'postgresql+asyncpg://pricetrack:${uriComponent(pgPassword)}@${postgresHost}:5432/${dbName}?ssl=require'

resource workspace 'Microsoft.OperationalInsights/workspaces@2022-10-01' existing = {
  name: workspaceName
}

resource acr 'Microsoft.ContainerRegistry/registries@2025-11-01' existing = {
  name: acrName
}

// Standard (workload profiles v2) environment. Deliberately no environmentMode=Express and no
// app-level AppLogsConfiguration (which Express rejects with ExpressAzureMonitorLogDestNotSupported).
resource environment 'Microsoft.App/managedEnvironments@2024-03-01' = {
  name: envName
  location: location
  properties: {
    appLogsConfiguration: {
      destination: 'log-analytics'
      logAnalyticsConfiguration: {
        customerId: workspace.properties.customerId
        sharedKey: workspace.listKeys().primarySharedKey
      }
    }
    workloadProfiles: [
      { name: 'Consumption', workloadProfileType: 'Consumption' }
    ]
  }
}

resource app 'Microsoft.App/containerApps@2024-03-01' = {
  name: appName
  location: location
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
          server: acr.properties.loginServer
          username: acr.listCredentials().username
          passwordSecretRef: 'acr-password'
        }
      ]
      secrets: [
        {
          name: 'acr-password'
          #disable-next-line use-secure-value-for-secure-inputs
          value: acr.listCredentials().passwords[0].value
        }
        {
          name: 'database-url'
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
      // Always-on single replica: the scheduler and RSS worker run in-process.
      scale: {
        minReplicas: 1
        maxReplicas: 1
        rules: []
      }
      containers: [
        {
          name: 'app'
          image: '${acr.properties.loginServer}/pricetrack:${imageTag}'
          resources: { cpu: json('0.5'), memory: '1Gi' }
          env: [
            { name: 'DATABASE_URL', secretRef: 'database-url' }
            { name: 'ADMIN_PASSWORD', secretRef: 'admin-password' }
            { name: 'SECRET_KEY', secretRef: 'secret-key' }
            { name: 'COOKIE_SECURE', value: 'true' }
            { name: 'SCRAPE_POLL_SECONDS', value: '30' }
            { name: 'PLAYWRIGHT_ENABLED', value: 'true' }
          ]
          probes: [
            {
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
}

output appUrl string = 'https://${app.properties.configuration.ingress.fqdn}'
output appName string = app.name
output environmentName string = environment.name
output acrLoginServer string = acr.properties.loginServer
