// Copy and fill <placeholders>. Contains no secrets; client IDs are identifiers, not credentials.
using 'main.bicep'
param environmentName = 'production'
param location = 'canadacentral'
param containerImage = '' // <acr>.azurecr.io/caseload-forecast:<git-sha> (immutable tag)
param storageSku = 'Standard_ZRS'
param replicaRetryLimit = 1
param softDeleteRetentionDays = 90
param logRetentionDays = 90
param alertEmailAddresses = [] // owner decision: required before go-live
param deployStaticWebApp = true
param staticWebAppLocation = 'centralus' // SWA is not offered in Canadian regions; owner decision
param entraClientId = '<ENTRA_APP_REGISTRATION_CLIENT_ID>'
