# Azure Monitor action groups → Azure Local

Azure Local provides [monitoring and alerting through Azure Monitor](https://learn.microsoft.com/azure/azure-local/concepts/monitoring-overview). Azure Monitor action groups run in Azure rather than on the Azure Local system. Alerting on new site telemetry depends on connectivity to Azure. This guide describes the alternatives this project explored, what stayed the same and what changed when this project's sample moved from Azure to Azure Local. The [Sample](#sample) section links the code.

> **About the alternatives:** the open-source alternatives in this guide are examples this project explored, not Microsoft recommendations, and other alternatives may exist. Evaluate any alternative against your own requirements.

| Target | Alternative | Portability class | Availability | Summary |
|---|---|---|---|---|
| Azure Local | [Prometheus Alertmanager](./alternatives/alertmanager.md) | `adapter-required` | Sample available | Open-source notification service (Apache-2.0) from the Prometheus project, which you run in the cluster. It receives alerts from Prometheus rules, groups them and sends email, webhooks and other notifications. Its receivers, routing and message format differ from action groups. |
| Azure Local | [Azure Monitor action groups](https://learn.microsoft.com/azure/azure-monitor/alerts/action-groups) | — | Documentation available | Not evaluated by this project. [Azure Local health alerts](https://learn.microsoft.com/azure/azure-local/manage/health-alerts-via-azure-monitor-alerts) can call action groups while the site has connectivity to Azure. So can alert rules on [Azure Monitor managed service for Prometheus for AKS on Azure Local](https://learn.microsoft.com/azure/azure-monitor/containers/kubernetes-monitoring-enable-arc). |

System Center Operations Manager is another option. It monitors the platform rather than the application. Its [management pack for disconnected operations](https://learn.microsoft.com/azure/azure-local/manage/disconnected-operations-monitoring) includes alert rules for Azure Local instances and nodes. This project hasn't evaluated it.

## What stayed the same in the sample

- **The alerts the sample had on Azure:** a dead-lettered order, a stalled processor and low stock each have an alert with the same purpose on Azure Local.
- **Email as the channel:** both targets send alerts to addresses set at deployment. That's one address in `ALERT_EMAIL` for azd on Azure, and one or more in `AlertEmailTo` in the `Observability` settings on Azure Local.
- **Alerts without email:** with no address on Azure, or no SMTP server on Azure Local, alerts still fire. They show in Azure Monitor on Azure, and in Grafana and Alertmanager on Azure Local.
- **Application code:** nothing in the services knows about alerts or receivers. The alert rules work on the telemetry the services already send.

## What the sample needed to change

1. **Alertmanager in place of the action group.** The sample installed Alertmanager in the cluster with kube-prometheus-stack. Its images come from the in-cluster registry, and it runs one replica.
2. **Labels and a routing tree instead of a list on each rule.** On Azure, each alert rule names its action group. On Azure Local, the rules carry labels such as `severity`, and Alertmanager's routing tree picks the receiver. The sample grouped alerts by namespace and alert name. Alertmanager sends a notification again every 4 hours while an alert is still firing.
3. **Alert rules rewritten in PromQL.** The dead-letter alert moved out of the Service Bus Recipe into the sample's monitoring folder. It reads RabbitMQ's queue metrics. The [Service Bus guide](../service-bus/README.md) covers the move from Service Bus to RabbitMQ. The [Application Insights guide](../application-insights/README.md) covers alert rules.
4. **An SMTP server from the site.** An action group sends email itself. Alertmanager sends through an SMTP server that the site provides, so the sample added its email receiver only when the settings name one.
5. **The SMTP password kept in the cluster.** When the SMTP server needs a password, setup asks for it once and stores it in a Kubernetes Secret. Alertmanager reads it from a mounted file, so it isn't in the settings or the Helm values. The [Key Vault guide](../key-vault/README.md) covers secrets on Azure Local.
6. **Alerts not meant for people sent nowhere.** kube-prometheus-stack's default rules include `Watchdog`, which always fires, and `InfoInhibitor`, which fires while any `info` alert fires. The sample routed both, and `info` alerts, to a receiver that sends nothing.

How action group features map to Alertmanager, and the sample's code for each step: [Alertmanager as an alternative](./alternatives/alertmanager.md).

## Limitations observed in the sample

These are the limitations this project found while building the sample. It isn't a complete list.

| Pattern | Limitation for this resource |
|---|---|
| [Observability](https://learn.microsoft.com/azure/well-architected/operational-excellence/observability) | When the site has no connectivity to the internet, notifications reach people only through an SMTP server or webhooks to services on the site network. SMS, voice calls and push notifications to the Azure mobile app have no built-in equivalent. Receivers for Microsoft Teams, PagerDuty, Opsgenie or Slack need connectivity to the internet. Activity log, Service Health and Resource Health alerts don't exist on site. The sample's lab deployments set no SMTP server, so this project didn't test email delivery. On the lab, the alerts reached Alertmanager. |
| [Reliability](https://learn.microsoft.com/azure/well-architected/reliability/) | Alertmanager, Prometheus and the cluster run on site. If one of them is down, no alert is sent. kube-prometheus-stack's `Watchdog` alert always fires so that a system outside the cluster can notice when it stops, but the sample sends it nowhere. Alertmanager runs one replica in the sample. As a global service, an action group is stored in at least two regions and its requests are routed to another region if one is down. |
| [Security](https://learn.microsoft.com/azure/well-architected/security/) | The Secure webhook action, which signs in with Microsoft Entra ID, isn't available. Alertmanager's webhooks can sign in with OAuth 2.0 client credentials from the site's identity provider, such as Keycloak, which the [Entra ID guide](../entra-id/README.md) covers. The sample sends only email. It doesn't expose Alertmanager outside the cluster. |

**Data:** action groups hold receivers, not data. They're rebuilt as Alertmanager receivers. Alert history stays in Azure Monitor and doesn't move.

## Sample

The [Order Management sample](../../samples/OrderManagementApp/README.md) sends its alerts through an action group on Azure and through Alertmanager on Azure Local. [Alertmanager as an alternative](./alternatives/alertmanager.md#how-the-order-management-sample-does-it) links the code for each change above.