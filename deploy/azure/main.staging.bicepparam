// Copy and fill <placeholders>. Contains no secrets; client IDs are identifiers, not credentials.
using 'main.bicep'
param environmentName = 'staging'
param location = 'canadacentral'
param containerImage = '' // <acr>.azurecr.io/caseload-forecast:<git-sha>
param storageSku = 'Standard_LRS'
param replicaRetryLimit = 1
param logRetentionDays = 30
param alertEmailAddresses = [] // owner decision
param deployStaticWebApp = false
