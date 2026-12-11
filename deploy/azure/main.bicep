// Caseload forecast pipeline on Azure: scheduled Container Apps Job + private Blob output
// + optional Entra-protected Static Web App for report viewing.
// Deploy at resource-group scope. See deploy/azure/README.md before running.
targetScope = 'resourceGroup'

@description('Short environment name; drives R_CONFIG_ACTIVE inside the container.')
@allowed([
  'development'
  'staging'
  'production'
])
param environmentName string

@description('Azure region for all regional resources (data residency is an owner decision).')
param location string = resourceGroup().location

@description('Lowercase alphanumeric prefix used in resource names.')
@minLength(3)
@maxLength(10)
param namePrefix string = 'cfd'

@description('Full image reference, e.g. <acr>.azurecr.io/caseload-forecast:<git-sha>. Leave empty on first deployment (before the image exists) to skip the job.')
param containerImage string = ''

// The schedule is monthly by design; explicit fields (instead of free-form cron) let the
// missed-run alert compute when each run is due.
@description('Day of month (UTC) the job runs. Capped at 28 so every month has a run.')
@minValue(1)
@maxValue(28)
param scheduleDayOfMonth int = 5

@description('Hour (UTC) the job runs.')
@minValue(0)
@maxValue(23)
param scheduleHourUtc int = 6

@description('Minute (UTC) the job runs.')
@minValue(0)
@maxValue(59)
param scheduleMinuteUtc int = 0

@description('Maximum seconds a single run may take before it is stopped. Capped at 6 h so the missed-run alert deadline stays inside the 2-day log alert lookback.')
@minValue(600)
@maxValue(21600)
param replicaTimeoutSeconds int = 3600

@description('Slack (minutes) after the latest possible run completion (all retries timing out) before a missing success is alerted.')
@minValue(15)
@maxValue(360)
param missedRunGraceMinutes int = 60

@description('Retries for a failed run. Retries are safe: outputs are only published after success.')
@minValue(0)
@maxValue(3)
param replicaRetryLimit int = 1

@description('Container CPU cores (Consumption profile pairs: 1.0/2Gi, 2.0/4Gi).')
param cpuCores string = '1.0'

@description('Container memory, must match the CPU pairing.')
param memorySize string = '2Gi'

@description('Storage redundancy. ZRS recommended for production where the region supports it.')
@allowed([
  'Standard_LRS'
  'Standard_ZRS'
  'Standard_GRS'
])
param storageSku string = 'Standard_LRS'

@description('Days to keep deleted blobs/containers and old blob versions recoverable.')
@minValue(7)
@maxValue(365)
param softDeleteRetentionDays int = 30

@description('Log Analytics retention in days.')
@minValue(30)
@maxValue(730)
param logRetentionDays int = 30

@description('Email addresses that receive pipeline alerts (owner decision). Empty = no action group receivers.')
param alertEmailAddresses array = []

@description('Deploy the Entra-protected Static Web App (Standard plan, billable).')
param deployStaticWebApp bool = false

@description('Static Web Apps has limited regions; choose the nearest allowed one.')
@allowed([
  'westus2'
  'centralus'
  'eastus2'
  'westeurope'
  'eastasia'
])
param staticWebAppLocation string = 'centralus'

@description('Client ID of the Entra app registration used for report sign-in (not a secret).')
param entraClientId string = ''

param tags object = {}

var suffix = uniqueString(resourceGroup().id, environmentName)
var baseName = '${namePrefix}-${environmentName}'
var allTags = union(tags, {
  application: 'caseload-forecast'
  environment: environmentName
})
var outputContainerName = 'pipeline-output'
var deployJob = !empty(containerImage)
var cronExpression = '${scheduleMinuteUtc} ${scheduleHourUtc} ${scheduleDayOfMonth} * *'

// Missed-run alert timing (minutes). Evaluated every 6 h; the firing window is 9 h so one
// evaluation always lands in it even with scheduling jitter, and muteActionsDuration
// suppresses a duplicate notification. Worst case deadline + window = 24 h + 6 h + 9 h = 39 h,
// inside the 48 h maximum lookback of log search alerts.
var scheduleOffsetMinutes = ((scheduleDayOfMonth - 1) * 1440) + (scheduleHourUtc * 60) + scheduleMinuteUtc
var missedRunDeadlineMinutes = ((replicaRetryLimit + 1) * replicaTimeoutSeconds / 60) + missedRunGraceMinutes
var missedRunAlertWindowMinutes = 540

// Built-in role definition IDs (https://learn.microsoft.com/azure/role-based-access-control/built-in-roles)
var acrPullRoleId = '7f951dda-4ed3-4680-a7ca-43fe172d538d'
var storageBlobDataContributorRoleId = 'ba92f5b4-2d11-453d-a403-e96b0029c9fe'

// ---- observability ----------------------------------------------------------
resource logs 'Microsoft.OperationalInsights/workspaces@2023-09-01' = {
  name: 'log-${baseName}-${suffix}'
  location: location
  tags: allTags
  properties: {
    sku: { name: 'PerGB2018' }
    retentionInDays: logRetentionDays
  }
}

// ---- identity: one user-assigned identity for the job (pull image + write outputs) ----
resource jobIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: 'id-${baseName}-job'
  location: location
  tags: allTags
}

// ---- container registry -------------------------------------------------------
resource acr 'Microsoft.ContainerRegistry/registries@2023-07-01' = {
  name: toLower('cr${namePrefix}${environmentName}${suffix}')
  location: location
  tags: allTags
  sku: { name: 'Basic' }
  properties: {
    adminUserEnabled: false // pulls use managed identity; anonymous pull is off by default
  }
}

resource acrPull 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(acr.id, jobIdentity.id, acrPullRoleId)
  scope: acr
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', acrPullRoleId)
    principalId: jobIdentity.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

// ---- storage for run outputs (no shared keys, no public access) ----------------
resource storage 'Microsoft.Storage/storageAccounts@2023-05-01' = {
  name: take(toLower('st${namePrefix}${take(environmentName, 4)}${suffix}'), 24)
  location: location
  tags: allTags
  sku: { name: storageSku }
  kind: 'StorageV2'
  properties: {
    accessTier: 'Hot'
    minimumTlsVersion: 'TLS1_2'
    supportsHttpsTrafficOnly: true
    allowBlobPublicAccess: false
    allowSharedKeyAccess: false
    defaultToOAuthAuthentication: true
    allowCrossTenantReplication: false
    publicNetworkAccess: 'Enabled' // Consumption jobs have no private egress by default; access is Entra-only.
  }
}

resource blobService 'Microsoft.Storage/storageAccounts/blobServices@2023-05-01' = {
  parent: storage
  name: 'default'
  properties: {
    isVersioningEnabled: true
    deleteRetentionPolicy: {
      enabled: true
      days: softDeleteRetentionDays
    }
    containerDeleteRetentionPolicy: {
      enabled: true
      days: softDeleteRetentionDays
    }
  }
}

resource outputContainer 'Microsoft.Storage/storageAccounts/blobServices/containers@2023-05-01' = {
  parent: blobService
  name: outputContainerName
  properties: {
    publicAccess: 'None'
  }
}

// Old versions of "latest/" blobs accumulate each month; expire them after the retention window.
resource lifecycle 'Microsoft.Storage/storageAccounts/managementPolicies@2023-05-01' = {
  parent: storage
  name: 'default'
  properties: {
    policy: {
      rules: [
        {
          name: 'expire-old-versions'
          enabled: true
          type: 'Lifecycle'
          definition: {
            filters: {
              blobTypes: [ 'blockBlob' ]
              prefixMatch: [ '${outputContainerName}/latest/' ]
            }
            actions: {
              version: {
                delete: { daysAfterCreationGreaterThan: softDeleteRetentionDays }
              }
            }
          }
        }
      ]
    }
  }
}

// Least privilege: write access to the output container only, not the whole account.
resource blobWriter 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(outputContainer.id, jobIdentity.id, storageBlobDataContributorRoleId)
  scope: outputContainer
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', storageBlobDataContributorRoleId)
    principalId: jobIdentity.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

// ---- Container Apps environment + scheduled job --------------------------------
resource containerEnv 'Microsoft.App/managedEnvironments@2024-03-01' = {
  name: 'cae-${baseName}'
  location: location
  tags: allTags
  properties: {
    appLogsConfiguration: {
      destination: 'log-analytics'
      logAnalyticsConfiguration: {
        customerId: logs.properties.customerId
        sharedKey: logs.listKeys().primarySharedKey
      }
    }
    workloadProfiles: [
      {
        name: 'Consumption'
        workloadProfileType: 'Consumption'
      }
    ]
  }
}

resource job 'Microsoft.App/jobs@2024-03-01' = if (deployJob) {
  name: 'caj-${baseName}'
  location: location
  tags: allTags
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${jobIdentity.id}': {}
    }
  }
  properties: {
    environmentId: containerEnv.id
    workloadProfileName: 'Consumption'
    configuration: {
      triggerType: 'Schedule'
      replicaTimeout: replicaTimeoutSeconds
      replicaRetryLimit: replicaRetryLimit
      scheduleTriggerConfig: {
        cronExpression: cronExpression
        parallelism: 1
        replicaCompletionCount: 1
      }
      registries: [
        {
          server: acr.properties.loginServer
          identity: jobIdentity.id
        }
      ]
    }
    template: {
      containers: [
        {
          name: 'pipeline'
          image: containerImage
          resources: {
            cpu: json(cpuCores)
            memory: memorySize
          }
          env: [
            { name: 'R_CONFIG_ACTIVE', value: environmentName }
            { name: 'CFD_EXPECTED_ENVIRONMENT', value: environmentName }
            { name: 'CFD_STORAGE_CONTAINER_URL', value: '${storage.properties.primaryEndpoints.blob}${outputContainerName}' }
            { name: 'AZCOPY_MSI_RESOURCE_STRING', value: jobIdentity.id }
            { name: 'AZURE_CLIENT_ID', value: jobIdentity.properties.clientId }
          ]
        }
      ]
    }
  }
  dependsOn: [
    acrPull
    blobWriter
  ]
}

// ---- alerting -------------------------------------------------------------------
resource actionGroup 'Microsoft.Insights/actionGroups@2023-01-01' = if (!empty(alertEmailAddresses)) {
  name: 'ag-${baseName}'
  location: 'Global'
  tags: allTags
  properties: {
    groupShortName: take('cfd${environmentName}', 12)
    enabled: true
    emailReceivers: [for (email, i) in alertEmailAddresses: {
      name: 'email-${i}'
      emailAddress: email
      useCommonAlertSchema: true
    }]
  }
}

// Fires when the pipeline logs a failure event (structured JSON from flow.R / entrypoint.sh).
resource runFailedAlert 'Microsoft.Insights/scheduledQueryRules@2023-03-15-preview' = {
  name: 'alert-${baseName}-run-failed'
  location: location
  tags: allTags
  properties: {
    displayName: 'Caseload forecast pipeline run failed (${environmentName})'
    description: 'A step, the container run, or output publishing reported an error. Check ContainerAppConsoleLogs_CL for the run_id.'
    severity: environmentName == 'production' ? 1 : 3
    enabled: true
    scopes: [ logs.id ]
    evaluationFrequency: 'PT15M'
    windowSize: 'PT15M'
    criteria: {
      allOf: [
        {
          query: loadTextContent('alerts/run-failed.kql')
          timeAggregation: 'Count'
          operator: 'GreaterThan'
          threshold: 0
          failingPeriods: {
            numberOfEvaluationPeriods: 1
            minFailingPeriodsToAlert: 1
          }
        }
      ]
    }
    autoMitigate: false
    actions: {
      actionGroups: empty(alertEmailAddresses) ? [] : [ actionGroup.id ]
    }
  }
}

// Fires when no successful publish (outputs_published) is logged after a run was due:
// schedule never triggered, image pull failed, replica killed by replicaTimeout, or all
// retries failed. Failure events are not required, so it also catches silent non-runs.
resource missedRunAlert 'Microsoft.Insights/scheduledQueryRules@2023-03-15-preview' = if (deployJob) {
  name: 'alert-${baseName}-run-missed'
  location: location
  tags: allTags
  properties: {
    displayName: 'Caseload forecast pipeline produced no successful run (${environmentName})'
    description: 'No outputs_published event since the scheduled start (day ${scheduleDayOfMonth}, ${scheduleHourUtc}:${padLeft(string(scheduleMinuteUtc), 2, '0')} UTC) by the deadline. Check the job execution history and ContainerAppSystemLogs_CL.'
    severity: environmentName == 'production' ? 1 : 3
    enabled: true
    scopes: [ logs.id ]
    evaluationFrequency: 'PT6H'
    windowSize: 'P2D'
    criteria: {
      allOf: [
        {
          query: format(loadTextContent('alerts/run-missed.kql'), scheduleOffsetMinutes, missedRunDeadlineMinutes, missedRunAlertWindowMinutes)
          timeAggregation: 'Count'
          operator: 'GreaterThan'
          threshold: 0
          failingPeriods: {
            numberOfEvaluationPeriods: 1
            minFailingPeriodsToAlert: 1
          }
        }
      ]
    }
    autoMitigate: false
    muteActionsDuration: 'PT12H'
    actions: {
      actionGroups: empty(alertEmailAddresses) ? [] : [ actionGroup.id ]
    }
  }
}

// ---- report viewer: Static Web App with tenant-restricted Entra sign-in -----------
// A dedicated identity used only as a federated credential for the app registration,
// replacing a client secret (https://learn.microsoft.com/azure/static-web-apps/authentication-custom).
resource swaIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = if (deployStaticWebApp) {
  name: 'id-${baseName}-swa'
  location: location
  tags: allTags
}

resource swa 'Microsoft.Web/staticSites@2023-12-01' = if (deployStaticWebApp) {
  name: 'stapp-${baseName}-${suffix}'
  location: staticWebAppLocation
  tags: allTags
  sku: {
    name: 'Standard'
    tier: 'Standard'
  }
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${swaIdentity.id}': {}
    }
  }
  properties: {
    allowConfigFileUpdates: true
    stagingEnvironmentPolicy: 'Disabled' // no unauthenticated preview environments from PRs
    publicNetworkAccess: 'Enabled'
  }
}

resource swaSettings 'Microsoft.Web/staticSites/config@2023-12-01' = if (deployStaticWebApp) {
  parent: swa
  name: 'appsettings'
  properties: {
    AZURE_CLIENT_ID: entraClientId
    OVERRIDE_USE_MI_FIC_ASSERTION_CLIENTID: deployStaticWebApp ? swaIdentity!.properties.clientId : ''
  }
}

output acrLoginServer string = acr.properties.loginServer
output acrName string = acr.name
output storageAccountName string = storage.name
output outputContainerUrl string = '${storage.properties.primaryEndpoints.blob}${outputContainerName}'
output jobName string = deployJob ? job!.name : ''
output jobIdentityPrincipalId string = jobIdentity.properties.principalId
output logAnalyticsWorkspaceId string = logs.id
output staticWebAppName string = deployStaticWebApp ? swa!.name : ''
output staticWebAppHostname string = deployStaticWebApp ? swa!.properties.defaultHostname : ''
output swaIdentityPrincipalId string = deployStaticWebApp ? swaIdentity!.properties.principalId : ''
