# Azure Network Watcher → Azure Local

Azure Network Watcher isn't available on Azure Local. By default, Azure enables it wherever a subscription creates a virtual network, so it appears in subscriptions that never deployed it. This guide describes the alternatives this project explored. Network Watcher has no sample, so this guide is based on documentation.

> **About the alternatives:** the open-source alternatives in this guide are examples this project explored, not Microsoft recommendations, and other alternatives may exist. Evaluate any alternative against your own requirements.

| Target | Alternative | Portability class | Availability | Summary |
|---|---|---|---|---|
| Azure Local | [System Center Operations Manager](https://learn.microsoft.com/system-center/scom/manage-monitor-networkdevice-overview) | — | Documentation available | Not evaluated by this project. Commercial monitoring product from Microsoft, licensed with System Center. It runs on Windows Server and SQL Server at the site. It monitors the site's switches, routers, firewalls and load balancers over SNMP and ICMP. It also monitors their ports and VLANs. Its [Network Vicinity Dashboard](https://learn.microsoft.com/system-center/scom/manage-monitor-networkdevice-viewing-data#network-vicinity-dashboard) shows how network devices connect to each other and to Windows computers that run its agent. Its TCP port tests check connections to a host and port, from computers with its agent. Its web availability tests check URLs from those computers or from a resource pool of its servers. |
| Azure Local | [Microsoft Retina](https://retina.sh/docs/Introduction/intro) | — | Documentation available | Not evaluated by this project. Open-source network observability for Kubernetes (MIT), from Microsoft. It provides Prometheus metrics for forwarded and dropped traffic and DNS, flow records through Cilium's [Hubble](https://retina.sh/docs/Introduction/architecture) and packet captures across a cluster's nodes and pods. |
| Azure Local | [Prometheus blackbox exporter](https://github.com/prometheus/blackbox_exporter) | — | Documentation available | Not evaluated by this project. Open-source prober (Apache-2.0) from the Prometheus project. It checks whether HTTP, HTTPS, DNS, TCP, ICMP and gRPC endpoints answer, and how fast, from where it runs. |
| Azure Local | [Connection monitor with Azure Arc-enabled hosts](https://learn.microsoft.com/azure/network-watcher/connection-monitor-overview) | — | Documentation available | Not evaluated by this project. Network Watcher's connection monitor accepts Arc-enabled on-premises hosts as sources, with the Azure Monitor Agent. It works only while the site has connectivity to Azure. |
| Azure Local | [Packet Monitor](https://learn.microsoft.com/windows-server/networking/technologies/pktmon/pktmon) | — | Documentation available | Not evaluated by this project. Built into Azure Local 2311.2 and later. It captures packets on an Azure Local machine and reports where in the networking stack a packet was dropped. |

Another option is flow export from the site's switches and routers, for example with [IPFIX](https://www.rfc-editor.org/rfc/rfc7011), a protocol for exporting flow records from network devices. This project hasn't evaluated it.

## How Network Watcher's tools map to Azure Local (from documentation)

Some of these tools are child resources of Network Watcher, such as `Microsoft.Network/networkWatchers/flowLogs`, and can show up as resources of their own.

| Network Watcher tool | On Azure Local | Notes |
|---|---|---|
| [Flow logs](https://learn.microsoft.com/azure/network-watcher/vnet-flow-logs-overview) (`networkWatchers/flowLogs`) | Partly: Retina for a cluster's nodes and pods, and flow export from the network hardware for traffic outside the cluster | Virtual network flow logs name the security rule that allowed or denied each flow. Retina reports a drop reason, such as `IPTABLE_RULE_DROP`, not the rule. [NSG flow logs](https://learn.microsoft.com/azure/network-watcher/nsg-flow-logs-overview) can't be created anymore and retire on 30 September 2027. |
| [Traffic analytics](https://learn.microsoft.com/azure/network-watcher/traffic-analytics) (`networkWatchers/trafficAnalytics`) | None | No built-in analysis of geography or threats. Grafana dashboards can show Retina's metrics. |
| [Connection monitor](https://learn.microsoft.com/azure/network-watcher/connection-monitor-overview) (`networkWatchers/connectionMonitors`) | Partly: Operations Manager's TCP port and web availability tests, the blackbox exporter or connection monitor itself with Arc-enabled hosts while the site has connectivity to Azure | The blackbox exporter probes from where it runs. Neither it nor Operations Manager's tests show the path hop by hop. Operations Manager also reports the availability of each network device it monitors, and the ICMP response time of those it pings. Retina reports connectivity and latency between a cluster's nodes. |
| Connection troubleshoot | A probe from the blackbox exporter, or an Operations Manager TCP port test | Operations Manager's agents run its TCP port test at a set interval. Its setup wizard can also run the test once, from the computer that runs the console. |
| Packet capture | Retina captures across a cluster's nodes or pods. Packet Monitor captures on an Azure Local machine | Packet Monitor writes ETL logs and can convert them to pcapng, which Wireshark reads. |
| IP flow verify, NSG diagnostics, effective security rules | None documented | Retina and Packet Monitor show that a packet was dropped, not which rule dropped it. |
| Next hop, topology | None documented for next hop. For topology, Operations Manager's Network Vicinity Dashboard on site, or connection monitor with Arc-enabled hosts while the site has connectivity to Azure | Routing comes from the site's network. The Network Vicinity Dashboard doesn't show Linux computers, such as the AKS cluster's Linux worker nodes. |
| VPN troubleshoot | Not applicable | Azure Local has no Azure VPN gateway. |
| Usage + quotas | Not applicable | It reports Azure networking limits. |

## What stays the same (from documentation)

This project didn't build a sample for Network Watcher. This section and the next two are based on documentation.

- **Application code:** applications don't call Network Watcher, so nothing in them changes.
- **Connection monitor, while connected:** it accepts on-premises hosts that run the Azure Arc agent and the Azure Monitor Agent as sources. This project didn't check whether Azure Local machines are supported as sources.

## What changes (from documentation)

1. **Tools in the cluster and on the machines.** Azure enables Network Watcher by default. On Azure Local, you install Retina and the blackbox exporter, for example in an AKS cluster ([AKS enabled by Azure Arc](https://learn.microsoft.com/azure/aks/aksarc/)). Packet Monitor is built into Azure Local machines.
2. **Flow records from the cluster and the network hardware.** Retina's Hubble mode records flows for the cluster's nodes and pods. Retina's documentation describes it as working with any cloud or on-premises Kubernetes distribution and any CNI. This project didn't check it on AKS enabled by Azure Arc. Flows outside the cluster come from the switches and routers, if they export them.
3. **Probes in place of connection monitor.** For example, the blackbox exporter runs in the cluster and Prometheus collects its results. Alerts on failed probes go through Alertmanager, as in the [action groups guide](../action-groups/README.md).
4. **Captures on the machine or in the cluster.** Packet Monitor captures on an Azure Local machine. Retina captures on the cluster's worker nodes and writes the results to the host, a volume or a storage blob.
5. **Rules read from their configuration.** No tool in this guide is documented to name the rule that allowed or denied a packet. To find it, you read the cluster's NetworkPolicies, the site's firewall rules and, for Azure Local VMs, Azure Local NSGs, as the [virtual network guide](../virtual-network/README.md) describes.

## Limitations (from documentation)

These are the limitations this project found in the documentation. It isn't a complete list.

| Pattern | Limitation for this resource |
|---|---|
| [Observability](https://learn.microsoft.com/azure/well-architected/operational-excellence/observability) | Retina sees only the Kubernetes nodes and pods it runs on, and this project didn't check it on AKS enabled by Azure Arc. Its flow records come from the Hubble mode, whose flow metrics are Linux only. There's no traffic analytics on site, and no tool in this guide is documented to show next hop. |
| [Network security](https://learn.microsoft.com/azure/well-architected/security/networking) | Virtual network flow logs and IP flow verify name the security rule that allowed or denied a flow. No tool in this guide is documented to do that. |
| [Reliability](https://learn.microsoft.com/azure/well-architected/reliability/) | Network Watcher isn't in the list of services that [disconnected operations](https://learn.microsoft.com/azure/azure-local/manage/disconnected-operations-overview) supports. Connection monitor with Arc-enabled hosts stops when the site has no or limited connectivity to Azure. Tools that run in the cluster stop when the cluster is down. |

**Data:** Network Watcher holds no application data. Existing flow log records stay in their storage account and follow its retention policy. Traffic analytics results stay in their Log Analytics workspace. Nothing moves to Azure Local.

## Sample

There's no sample for Network Watcher yet. The [Order Management sample](../../samples/OrderManagementApp/README.md) creates a virtual network on Azure, so by default Azure enables Network Watcher in that region, but the sample uses none of its tools. On Azure Local, the sample runs Prometheus, Alertmanager and Grafana in the cluster, but no network flow or probe tools. [OpenTelemetry Collector with Prometheus, Loki, Tempo and Grafana](../application-insights/alternatives/grafana-stack.md) describes that stack.