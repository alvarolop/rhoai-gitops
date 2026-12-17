# Perses in the OpenShift console

Enables **Observe → Dashboards (Perses)** in the console. Part of the `rhoai-dependencies` Kustomize (needs `operator-coo`, Cluster Observability Operator ≥ 1.5, where Perses dashboards are GA).

| File | What it does |
|---|---|
| `01-enable/UIPlugin.yaml` | Enables the monitoring plugin with Perses (creates a Perses server and the console menu) |
| `02-configuration/sa-/crb-/Secret-…` | ServiceAccount with `cluster-monitoring-view` and its token, used by Perses to query Thanos |
| `02-configuration/PersesGlobalDatasource-thanos-querier-datasource.yaml` | Default datasource for every dashboard: OpenShift Thanos Querier (platform + user-workload metrics) |

There are no dashboards here. The ones this repo keeps are in `rhoai-installation-chart/templates/15-observability`, and the RHOAI built-in dashboards are PersesDashboards that the operator creates in `redhat-ods-monitoring`.

## Convert a Grafana dashboard

`grafana2perses.py` converts Grafana JSON (timeseries, stat, gauge, bargauge, table, text; heatmap and state-timeline become time series). The Grafana `datasource` variable is dropped (the default datasource is used) and `dashlist` panels are skipped.

```bash
python3 rhoai-dependencies/perses/grafana2perses.py <output-dir> <name>=<grafana.json> ...
```

The output uses the namespace `perses-dashboards`, which no longer exists: change it to where the dashboard will live. Validate against a Perses server (`POST /api/validate/dashboards`) before committing.
