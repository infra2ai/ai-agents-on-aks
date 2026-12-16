// The whole lab: a model in Microsoft Foundry, a container registry, an AKS cluster, and an identity that lets one pod call the model without a key.
@description('Region of every resource.')
param location string = resourceGroup().location
@description('Starts the names of the resources that need a world-unique name.')
@minLength(2)
@maxLength(12)
param prefix string = 'i2aagent'
param modelName string = 'gpt-5-mini'
param modelVersion string = '2025-08-07'
@description('Capacity of the model deployment. One unit is 1,000 tokens a minute for this model.')
param capacity int = 20
param nodeSize string = 'Standard_D2s_v5'
@minValue(1)
param nodeCount int = 1

@description('The cluster autoscaler adds nodes up to this number when pods do not fit.')
param maxNodeCount int = 2
param kubernetesNamespace string = 'agents'
param serviceAccountName string = 'agent-sa'

var suffix = uniqueString(resourceGroup().id)
var openAiUserRole = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '5e0bd9bd-7b93-4f28-af87-19fc36ad61bd')
var acrPullRole = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '7f951dda-4ed3-4680-a7ca-43fe172d538d')

// ---------- The model ----------
resource foundry 'Microsoft.CognitiveServices/accounts@2025-06-01' = {
  name: '${prefix}${suffix}'
  location: location
  kind: 'AIServices'
  sku: { name: 'S0' }
  identity: { type: 'SystemAssigned' }
  properties: {
    customSubDomainName: '${prefix}${suffix}'
    allowProjectManagement: true
    disableLocalAuth: true // no keys: only Entra ID sign-in works
    publicNetworkAccess: 'Enabled'
  }
}

resource model 'Microsoft.CognitiveServices/accounts/deployments@2025-06-01' = {
  parent: foundry
  name: modelName
  sku: { name: 'GlobalStandard', capacity: capacity }
  properties: {
    model: { format: 'OpenAI', name: modelName, version: modelVersion }
  }
}

// ---------- The registry ----------
resource registry 'Microsoft.ContainerRegistry/registries@2023-07-01' = {
  name: '${prefix}acr${suffix}'
  location: location
  sku: { name: 'Basic' }
  properties: { adminUserEnabled: false }
}

// ---------- The cluster ----------
resource logs 'Microsoft.OperationalInsights/workspaces@2023-09-01' = {
  name: '${prefix}-logs'
  location: location
  properties: {
    sku: { name: 'PerGB2018' }
    retentionInDays: 30
  }
}

resource aks 'Microsoft.ContainerService/managedClusters@2025-05-01' = {
  name: '${prefix}-aks'
  location: location
  sku: { name: 'Base', tier: 'Free' }
  identity: { type: 'SystemAssigned' }
  properties: {
    dnsPrefix: '${prefix}-aks'
    agentPoolProfiles: [
      {
        name: 'agentpool'
        mode: 'System'
        count: nodeCount
        enableAutoScaling: true
        minCount: nodeCount
        maxCount: maxNodeCount
        vmSize: nodeSize
        osType: 'Linux'
      }
    ]
    oidcIssuerProfile: { enabled: true }
    securityProfile: { workloadIdentity: { enabled: true } }
    addonProfiles: {
      omsagent: {
        enabled: true
        config: {
          logAnalyticsWorkspaceResourceID: logs.id
          useAADAuth: 'true'
        }
      }
    }
  }
}

// Container Insights: which logs to collect, and the link from that rule to the cluster.
resource insights 'Microsoft.Insights/dataCollectionRules@2023-03-11' = {
  name: 'MSCI-${location}-${prefix}-aks'
  location: location
  kind: 'Linux'
  properties: {
    dataSources: {
      extensions: [
        {
          name: 'ContainerInsightsExtension'
          extensionName: 'ContainerInsights'
          streams: [ 'Microsoft-ContainerInsights-Group-Default' ]
          extensionSettings: {
            dataCollectionSettings: { interval: '1m', namespaceFilteringMode: 'Off', enableContainerLogV2: true }
          }
        }
      ]
    }
    destinations: {
      logAnalytics: [ { name: 'workspace', workspaceResourceId: logs.id } ]
    }
    dataFlows: [
      { streams: [ 'Microsoft-ContainerInsights-Group-Default' ], destinations: [ 'workspace' ] }
    ]
  }
}

resource insightsLink 'Microsoft.Insights/dataCollectionRuleAssociations@2023-03-11' = {
  name: 'ContainerInsightsExtension'
  scope: aks
  properties: { dataCollectionRuleId: insights.id }
}

// "Attach" the registry: the nodes may pull images.
resource pull 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(registry.id, aks.id, acrPullRole)
  scope: registry
  properties: {
    roleDefinitionId: acrPullRole
    principalId: aks.properties.identityProfile.kubeletidentity.objectId
    principalType: 'ServicePrincipal'
  }
}

// ---------- The identity of the agent ----------
resource agentIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: '${prefix}-id'
  location: location
}

// Trust: a token from this cluster, for this one service account, counts as the managed identity.
resource trust 'Microsoft.ManagedIdentity/userAssignedIdentities/federatedIdentityCredentials@2023-01-31' = {
  parent: agentIdentity
  name: 'aks-agent'
  properties: {
    issuer: aks.properties.oidcIssuerProfile.issuerURL
    subject: 'system:serviceaccount:${kubernetesNamespace}:${serviceAccountName}'
    audiences: [ 'api://AzureADTokenExchange' ]
  }
}

// Permission: the managed identity may call the models of this Foundry resource.
resource callModel 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(foundry.id, agentIdentity.id, openAiUserRole)
  scope: foundry
  properties: {
    roleDefinitionId: openAiUserRole
    principalId: agentIdentity.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

output foundryName string = foundry.name
output registryName string = registry.name
output clusterName string = aks.name
output identityClientId string = agentIdentity.properties.clientId
