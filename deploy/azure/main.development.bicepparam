// Copy and fill <placeholders>. Contains no secrets; client IDs are identifiers, not credentials.
using 'main.bicep'
param environmentName = 'development'
param location = 'canadacentral'
param containerImage = '' // set after the first z acr build (see README)
param storageSku = 'Standard_LRS'
param replicaRetryLimit = 0
param logRetentionDays = 30
param alertEmailAddresses = []
param deployStaticWebApp = false
