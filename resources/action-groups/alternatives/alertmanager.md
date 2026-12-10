# Prometheus Alertmanager as an alternative to Azure Monitor action groups

[Alertmanager](https://prometheus.io/docs/alerting/latest/alertmanager/) is the Prometheus project's notification service (Apache-2.0). Prometheus is a CNCF project that graduated in 2018. Alertmanager runs in the Azure Local cluster and receives the alerts that Prometheus rules fire. It removes duplicates, groups alerts, routes them to receivers such as email or webhooks, and handles silences and inhibition. This page covers how it takes the place of action groups. The alert rules themselves are covered by the [Application Insights guide](../../application-insights/README.md).

## How action group features map to Alertmanager

| Action groups | Alertmanager | Notes |
|---|---|---|
| Action group | A [receiver](https://prometheus.io/docs/alerting/latest/configuration/#receiver-integration-settings) | A receiver can hold several integrations, as an action group holds several notifications and actions. |
| Action groups listed on each alert rule (up to five) | A [routing tree](https://prometheus.io/docs/alerting/latest/configuration/#route) that matches the alert's labels | `continue: true` sends an alert down more than one route. |
| Email | `email_configs`, through an SMTP server | The server must be reachable from the cluster. |
| Email Azure Resource Manager role | None | Receivers name fixed addresses. |
| SMS, voice call | No built-in receiver | A webhook to an SMS or voice gateway, or a paging service's receiver, which needs connectivity to the internet. |
| Push notifications to the Azure mobile app | None | |
| Webhook | `webhook_configs` | The endpoint can be on the site network. TLS settings, headers and basic authentication go in `http_config`. |
| Secure webhook (Microsoft Entra ID) | `webhook_configs` with `http_config.oauth2` | OAuth 2.0 client credentials from an identity provider on site, such as Keycloak. |
| Azure Functions, Logic Apps, Automation runbook | `webhook_configs` to a service you run | |
| Microsoft Teams (through Logic Apps) | `msteamsv2_configs` | Needs connectivity to the internet. |
| ITSM | `jira_configs`, `pagerduty_configs`, `opsgenie_configs`, `incidentio_configs` or a webhook | The cloud services need connectivity to the internet. |
| Event Hubs | No built-in receiver | A webhook to a service that forwards the alerts. |
| Common alert schema | Alertmanager's webhook payload (`version: 4`) | Anything that reads the Azure format has to change. A custom `payload` template is possible, which the project says to use at your own risk. |
| Webhook retries (up to five, then a 15-minute pause) | Retries with exponential backoff for up to one group interval | Any 5xx response is retried. |
| Alert processing rule that suppresses notifications | [Silences](https://prometheus.io/docs/alerting/latest/alertmanager/#silences), and `mute_time_intervals` on a route | Silences are set in Alertmanager's web interface. [Inhibition](https://prometheus.io/docs/alerting/latest/alertmanager/#inhibition) also mutes alerts while another alert fires, for example every alert from a cluster that's unreachable. |
| Alert processing rule that adds action groups | A route in the routing tree | |
| Alert processing rule schedule (one-time or recurring) | `time_intervals`, used by `active_time_intervals` or `mute_time_intervals` | |
| Rate limits per address | [Grouping](https://prometheus.io/docs/alerting/latest/alertmanager/#grouping) (`group_by`, `group_wait`, `group_interval`) and `repeat_interval` | `--alerts.per-alertname-limit` caps the active alerts per alert name. |
| Test action group | None built in | Post a test alert to Alertmanager. `amtool check-config` validates a configuration file. |
| Global processing in at least two regions | [High availability](https://prometheus.io/docs/alerting/latest/alertmanager/#high-availability) with several replicas | Replicas share silences and notification state. Prometheus sends to every replica, not through a load balancer. |
| Activity log, Service Health, Resource Health and smart detection alerts | None | These are Azure platform signals. |

## How the Order Management sample does it

| Step | In the sample |
|---|---|
| The action group on Azure | [platform-resources.bicep](../../../samples/OrderManagementApp/infra/azure/platform-resources.bicep) creates one action group, `<cluster>-alerts`, with an email receiver that uses the common alert schema when `ALERT_EMAIL` is set. The log alerts for a stalled processor and low stock call it. |
| The dead-letter alert on Azure | [servicebus-queue.bicep](../../../recipes/message-queue/azure/service-bus/servicebus-queue.bicep) creates a metric alert on `DeadletteredMessages` when the [Recipe Pack](../../../recipe-packs/azure.bicep) passes it the action group. |
| Alertmanager on Azure Local | [provision-observability.ps1](../../../samples/OrderManagementApp/scripts/infra/azurelocal/provision-observability.ps1) installs it with kube-prometheus-stack, with images from the in-cluster registry. [values.yaml](../../../samples/OrderManagementApp/infra/azurelocal/observability/kube-prometheus-stack/values.yaml) sets a 1 GiB volume and 120 hours of retention, grouping by namespace and alert name and a 4-hour repeat. It sets no replica count, so Alertmanager runs one replica. |
| Alerts not meant for people | The same values.yaml routes `Watchdog`, `InfoInhibitor` and `info` alerts to the `null` receiver, which sends nothing. The chart's default inhibit rules mute `info` alerts while `InfoInhibitor` fires in the same namespace, and mute an alert's lower-severity copies while a more severe one fires. |
| The email receiver | When the `Observability` settings name an SMTP server, provision-observability.ps1 adds the SMTP settings and an `email` receiver that also reports resolved alerts. When the server needs a password, the script asks for it once, stores it in a Secret and gives Alertmanager the file path. See the [observability README](../../../samples/OrderManagementApp/infra/azurelocal/observability/README.md#alerts). |
| The alert rules | [alerts.yaml](../../../samples/OrderManagementApp/infra/azurelocal/observability/monitoring/alerts.yaml) has nine rules: dead-lettered messages, a stalled processor, low stock, overdue certificate renewals, missing cert-manager metrics, PostgreSQL instances that are down, replicas that lag, and write-ahead log archiving that fails or falls behind. Each has a `severity` label that routes can match. |
| Who can reach Alertmanager | [network-policies.yaml](../../../samples/OrderManagementApp/infra/azurelocal/observability/monitoring/network-policies.yaml) lets Prometheus, Grafana and the Envoy proxies of the app's Gateway reach it, and lets replicas talk to each other. The sample creates no route for it on the Gateway. |

On the lab, Alertmanager held the firing alerts, including `Watchdog`, and inhibition muted the `info` alert `CPUThrottlingHigh`. The lab set no SMTP server, so this project didn't test email delivery.

## Not covered by the sample

The sample's setup is for demonstration. Depending on your workload's requirements, a production deployment might also need:

- a service outside the cluster that receives `Watchdog` and alerts you when it stops arriving, so you hear when Prometheus, Alertmanager or the cluster is down;
- two or more Alertmanager replicas, so alerts are still sent while one replica restarts or its node is down;
- receivers for the channels your operations team uses, and an SMS or voice gateway if you need those;
- a test of each receiver after a change, by posting a test alert;
- TLS and sign-in for Alertmanager's web interface if you expose it. Its [documentation](https://prometheus.io/docs/alerting/latest/https/) marks these as experimental.

## References

- [Alertmanager](https://prometheus.io/docs/alerting/latest/alertmanager/)
- [Alertmanager configuration](https://prometheus.io/docs/alerting/latest/configuration/)
- [Alertmanager HTTPS and authentication](https://prometheus.io/docs/alerting/latest/https/)
- [Alertmanager's retry stage](https://github.com/prometheus/alertmanager/blob/main/notify/retry_stage.go) and [HTTP retrier](https://github.com/prometheus/alertmanager/blob/main/notify/util.go), source code
- [Watchdog runbook](https://runbooks.prometheus-operator.dev/runbooks/general/watchdog/) and [InfoInhibitor runbook](https://runbooks.prometheus-operator.dev/runbooks/general/infoinhibitor/)
- [Action groups](https://learn.microsoft.com/azure/azure-monitor/alerts/action-groups)
- [Alert processing rules](https://learn.microsoft.com/azure/azure-monitor/alerts/alerts-processing-rules)
- [Common alert schema](https://learn.microsoft.com/azure/azure-monitor/alerts/alerts-common-schema)
- [Azure Monitor service limits](https://learn.microsoft.com/azure/azure-monitor/fundamentals/service-limits)
- [Observability in the Azure Well-Architected Framework](https://learn.microsoft.com/azure/well-architected/operational-excellence/observability)