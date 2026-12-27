# alertsnitch

Alert history. Alertmanager posts every notification to
[AlertSnitch](https://github.com/MikeHsu0618/alertsnitch), which stores it in Postgres. Grafana shows it in the
"Alert history" dashboard.

- **Recorded:** what Alertmanager sends after silencing, inhibition and grouping, except `Watchdog` and `InfoInhibitor`.
  The route and the receiver are in `prototypes/victoria-metrics-k8s-stack/helm/vmks.alertmanager.yaml`. The raw state of
  every alerting rule, silenced or not, is the `ALERTS` metric.
- **Schema:** AlertSnitch does not migrate its database. The `migrate` init container applies the SQL files from the
  AlertSnitch image, so a new image version brings its own migrations.
- **Queries:** read the `firing` view (`ytt/grafana.sql`), one row per firing. The tables hold one row per notification.
  `test/firing.sql` checks the view.
  Grafana connects as the read-only role `grafana`.
- **Retention:** nothing is deleted, and there is no backup.
