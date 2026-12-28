# Observability of flights-api (homelab)

How metrics, logs, traces and alerts work on the k3s cluster. The metrics sections were checked against the live cluster on 2026-10-19; Loki, Alloy and Jaeger were added after that.

## 1. Stack map

kube-prometheus-stack 92.3.0 in the `monitoring` namespace (Prometheus, Alertmanager, Grafana, kube-state-metrics, node-exporter). Retention: 2 days / 2 GB.

**What Prometheus collects** (`count by (job) (up)`): kubelet (which includes cAdvisor, the source of `container_memory_working_set_bytes`), apiserver, node-exporter, kube-state-metrics, the operator, Alertmanager, Grafana, Prometheus itself, `pilot` (istiod, through a ServiceMonitor) and `monitoring/envoy-stats` (3 targets).

**envoy-stats** is Istio's official PodMonitor (`additionalPodMonitors`). Three relabeling steps matter:
- `keep` on the `istio-proxy` container: only the sidecar is scraped, not the app.
- `keep` on pods annotated with `prometheus.io/scrape`.
- `__address__` is built from the `prometheus.io/port` annotation = **15020**. Istio writes the pilot-agent port there, and pilot-agent *merges* Envoy's metrics with the app's (`enablePrometheusMerge: true`).

**What it does not collect, and why**
- etcd, scheduler, controller-manager and kube-proxy are `enabled: false` in the values: k3s embeds them in a single process, their standard endpoints do not exist, and the targets would be falsely DOWN.
- CoreDNS is also `enabled: false`: its headless Service lives in `kube-system`, which `platform-infra` does not allow as a destination.
- The app's own metrics (`http_requests_total`, `provider_errors_total`, `http_request_duration_seconds`): `/metrics` answers 200, but the :15020 merge does not include them. The Deployment's pod template has no `prometheus.io/*` annotations, so Istio does not know where the app's endpoint is (the ones visible on the live pod are injected by Istio and point to 15020). The pod template needs `prometheus.io/scrape: "true"`, `port: "8000"`, `path: "/metrics"`.

## 2. The queries behind the "flights-api RED" dashboard

All of them use Istio metrics for `destination_workload="flights-api-staging"`, except memory (cAdvisor). `reporter="destination"` counts each request once: with sidecars on both ends, the source proxy reports the same request again.

```promql
sum(rate(istio_requests_total{reporter="destination",destination_workload="flights-api-staging"}[5m]))
```
**Request rate.** `rate()` turns the cumulative counter into average requests/s over 5 minutes (and handles resets). `sum()` collapses every series (one per pod, code, source) into one.

```promql
(sum(rate(istio_requests_total{...,response_code=~"5.."}[5m])) or vector(0))
  / sum(rate(istio_requests_total{...}[5m])) * 100
```
**Error rate %.** 5xx over the total. `or vector(0)` returns 0 when there are no 5xx series; without it the numerator would be empty and the panel would show "no data" instead of 0%.

```promql
histogram_quantile(0.95,
  sum by (le) (rate(istio_request_duration_milliseconds_bucket{...}[5m])))
```
**p95 latency.** The histogram keeps one counter per `le` bucket. `rate` is taken per bucket, `sum by (le)` keeps only the bucket axis (adding pods together), and `histogram_quantile` interpolates the 95th percentile in ms. It is an estimate: its precision depends on the bucket boundaries.

```promql
sum by (container) (container_memory_working_set_bytes{
  pod=~"flights-api-staging-[a-z0-9]{8,10}-[a-z0-9]{5}", container!=""})
```
**Memory per container.** `sum by (container)` separates the app from `istio-proxy`. `container!=""` drops the pod's aggregate series. **Why the regex changed** (commit 99068cf): `flights-api-staging-[a-z0-9]+-[a-z0-9]+` also matched `flights-api-staging-postgresql-0`. It now pins the ReplicaSet hash (8-10 characters) and the pod suffix (5), which only exist on a Deployment's pods.

## 3. Alerts

Prometheus rules live in `monitoring/dashboards/flights-api-alerts.yaml`. Prometheus picks them up from any namespace because `ruleSelectorNilUsesHelmValues: false`.

| Alert | Condition | for | severity |
|---|---|---|---|
| FlightsApiHighErrorRate | more than 1% of requests answered with 5xx (5m rate) | 5m | warning |
| FlightsApiDown | `kube_deployment_status_replicas_available{namespace="staging",deployment="flights-api-staging"} == 0` | 1m | critical |

A third alert, `FlightsWorkerNoDeals` (`flights-worker-log-alert.yaml`), is evaluated by the **Loki ruler** on the worker's logs. The CronJob's pods live for seconds, so Prometheus never gets to scrape them.

**Lifecycle.** On each evaluation, if the expression returns series the alert becomes **pending**; if the condition holds for `for`, it becomes **firing** and goes to Alertmanager; when the expression returns nothing it goes back to **inactive**. With no traffic, FlightsApiHighErrorRate is 0/0 = NaN: nothing satisfies `> 0.01` and it does not fire.

**Alertmanager has no receiver.** On 2026-10-19 the only receiver was `"null"`, on the default route (`group_by: namespace`, `repeat_interval: 12h`). Alerts are visible in the Alertmanager UI and in Prometheus's `ALERTS` series, but nothing is sent by mail or Slack. FlightsApiDown reached firing that day.

## 4. Incident: scaling to 0 did not fire FlightsApiDown

- **Symptom.** With `flights-api-staging` scaled to 0, the alert never reached pending: the Deployment was back to 1 replica before `for: 1m` elapsed.
- **Discarded attempts.** Scaling by hand is not enough, because `selfHeal: true` reverts it. Patching auto-sync out of the Application's `syncPolicy` did not work either: the controller that generates the Application (the ApplicationSet) undid it.
- **Cause.** Two layers reconciling from Git: `selfHeal` on the Deployment, and the ApplicationSet on the Application's `syncPolicy`. Any manual change downstream was reverted.
- **Fix.** Pause the reconcilers: `argocd-application-controller` to 0 replicas, auto-sync of `platform-root` paused, Deployment to 0, then wait for `for: 1m`. Everything was restored afterwards (controller 1/1, `platform-root` with `automated: prune+selfHeal` as in Git, Deployment 1/1) and checked to be Synced/Healthy.
- **Lesson.** To test an alert on a GitOps-managed resource, pause whatever reconciles it, not just the resource, and check Synced/Healthy after restoring. Also look at `status.operationState.finishedAt` before trusting an ArgoCD error message.

## 5. Logs and traces

**Loki (logs).** Answers "what did pod X say when it failed?" without running `kubectl logs` pod by pod, and survives restarts. Alloy (the successor to Promtail) reads the logs and ships them; Grafana queries them in Explore. Loki indexes only labels (namespace, pod, container), which makes it cheap compared with Elasticsearch. Outside a homelab it needs object storage (S3) and a retention policy.

**Jaeger (traces).** Answers "in which hop did the latency go?", which aggregated metrics cannot show. The Istio sidecars generate the spans; an `extensionProvider` in istiod and a `Telemetry` resource (`mesh/istio-system/telemetry.yaml`) send them with a sampling percentage. The **app has to propagate the trace headers** (`traceparent`, `x-b3-*`); otherwise every hop is a separate single-span trace. Tracing pays off with many services; with one or two, the RED metrics are usually enough.
