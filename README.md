# Run AI agents on AKS: the lab

The lab of the Infra2AI video **Run AI Agents on AKS (Step by Step, Azure Portal)**.

It runs a small Python agent on Azure Kubernetes Service. The agent calls a model in Microsoft Foundry, uses two tools, and signs in with Microsoft Entra Workload ID: there is no API key in the code, in the image or in the cluster.

In the video everything is created by hand in the Azure portal. The script here builds the same setup in one go.

| File | What |
|---|---|
| `deploy.ps1` | Deploys everything: the Azure resources, the image, the Kubernetes objects, then asks the agent a question |
| `cleanup.ps1` | Deletes the Log Analytics workspace and the resource group, then purges the deleted Foundry resource |
| `app/agent.py` | The agent: sign-in, two tools, the loop, a small web server |
| `app/Dockerfile` | The image. `az acr build` builds it in Azure, so you need no Docker |
| `k8s/agent.yaml` | Namespace, service account, deployment, service |
| `k8s/hpa.yaml` | The horizontal pod autoscaler: 1 to 5 pods |
| `k8s/load.yaml` | Load for the autoscaler. It never calls the model |
| `bicep/main.bicep` | The Azure resources |

`deploy.ps1` and `cleanup.ps1` run in Windows PowerShell 5.1 and in PowerShell 7 (`pwsh`) on Windows, macOS and Linux.

## What gets deployed

* A Foundry resource that accepts Microsoft Entra sign-in only, with one `gpt-5-mini` deployment
* An Azure Container Registry (Basic)
* An AKS cluster with one node, the OIDC issuer and workload identity turned on, and Container Insights
* A Log Analytics workspace and a data collection rule, for Container Insights
* A managed identity with a federated credential for the Kubernetes service account, and the role **Cognitive Services OpenAI User** on the Foundry resource

## What it costs

Pay-as-you-go list prices in East US 2, in USD, read in December 2026. A month is 730 hours.

| A month | One node | Two nodes |
|---|---|---|
| Nodes (`Standard_D2s_v5`) | 70.08 | 140.16 |
| OS disks | 17.92 | 35.84 |
| Load balancer | 18.25 | 18.25 |
| Two public IP addresses | 7.30 | 7.30 |
| Container registry (Basic) | 5.06 | 5.06 |
| **Total** | **about 119** | **about 207** |

Not in the total: the logs (2.76 per GB) and the model's tokens (`gpt-5-mini`: 0.25 per million in, 2.00 per million out). Check the current prices and your own bill.

## What you need

* An Azure subscription, and the Owner role on it (or Contributor and User Access Administrator): the deployment creates role assignments.
* [Azure CLI](https://aka.ms/installazurecli), signed in with `az login`.
* `kubectl`: `az aks install-cli`, or `winget install Kubernetes.kubectl`.
* Quota for the model and the node size in the region. The default region is `eastus2`.

The node, the registry, the load balancer and the logs are billed while they exist, whether you use the agent or not. Run `cleanup.ps1` when you finish.

## Deploy

```powershell
./deploy.ps1
```

Useful parameters: `-SubscriptionId`, `-ResourceGroup`, `-Location`, `-Prefix`, `-Model`, `-ModelVersion`, `-Capacity`, `-NodeSize`.

At the end the script prints the address of the agent. Open it in a browser and ask something.

**The address is public and has no sign-in.** Anyone who finds it can spend your tokens. It is there for the test: delete the service afterwards, or put sign-in in front of it.

## Experiments

Ask a question that needs both tools:

```powershell
$ip = kubectl get service agent -n agents -o jsonpath='{.status.loadBalancer.ingress[0].ip}'
Invoke-RestMethod "http://$ip/ask" -Method Post -ContentType application/json -Body '{"question":"What time is it in Tokyo, and which pod are you running on?"}'
```

See which tools it called:

```powershell
kubectl logs -n agents deployment/agent --tail 20
```

Look for a key in the pod. There is only a client ID, a tenant ID and the path of a token file. (`GPG_KEY` comes from the Python image: it is the public fingerprint that signs Python releases, not a secret.)

```powershell
kubectl exec -n agents deployment/agent -- env
```

Put load on it and watch the pods:

```powershell
kubectl apply -f k8s/load.yaml
kubectl get hpa agent -n agents --watch
```

The first pods fit on one node. The last ones wait as `Pending` (`Insufficient cpu`) until the cluster autoscaler adds a second node:

```powershell
kubectl get pods,nodes -n agents
```

Stop the load. The autoscaler waits five minutes before it removes pods:

```powershell
kubectl delete pod load -n agents
```

CPU is a simple signal, not the best one for an agent, which spends most of its time waiting for the model. For real traffic, look at [KEDA](https://learn.microsoft.com/azure/aks/keda-about) and scale on requests or queue length.

## If it does not work

* **401 or 403 from the model**: the role assignment is missing or new. It can take a few minutes to apply.
* **The pod has no `AZURE_FEDERATED_TOKEN_FILE`**: the label `azure.workload.identity/use: "true"` is missing on the pod, or the pod started before the service account had its annotation. Run `kubectl rollout restart deployment/agent -n agents`.
* **`ImagePullBackOff`**: the cluster has no `AcrPull` role on the registry.

## Clean up

```powershell
./cleanup.ps1
```

It deletes the Log Analytics workspace permanently (Azure otherwise keeps it for 14 days), deletes the whole resource group, then purges the Foundry resource, which Azure otherwise keeps for 48 hours. With `-KeepDeleted` both stay recoverable. If you deployed to another group, add `-ResourceGroup <name>`.
