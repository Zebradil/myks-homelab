-- One row per firing of an alert. AlertSnitch stores every notification, so a long firing has many: the first one,
-- repeats, and the resolution.
--
-- Alertmanager sends nothing for an alert that is silenced or inhibited, not even its resolution. Repeats come at least
-- every 12 hours (repeat_interval of the alertsnitch route in
-- prototypes/victoria-metrics-k8s-stack/helm/vmks.alertmanager.yaml), so 13 hours without one mean that the alert went
-- silent. Its row ends at the last notification, marked end_estimated. If the same alert is notified again, that starts
-- a new row with the same alert_started_at, so the rows of the past do not change.
CREATE VIEW firing AS
WITH notification AS (
    SELECT
        a.id,
        a.fingerprint,
        a.status,
        a.startsat,
        a.endsat,
        g.time AS sent_at,
        g.time - lag(g.time) OVER (PARTITION BY a.fingerprint, a.startsat ORDER BY g.time, a.id)
            > INTERVAL '13 hours' AS after_silence
    FROM alert a
    JOIN alertgroup g ON g.id = a.alertgroupid
),
numbered AS (
    SELECT
        *,
        count(*) FILTER (WHERE after_silence)
            OVER (PARTITION BY fingerprint, startsat ORDER BY sent_at, id) AS part
    FROM notification
),
episode AS (
    SELECT
        fingerprint,
        startsat,
        CASE WHEN part = 0 THEN startsat ELSE min(sent_at) END AS started_at,
        max(endsat) FILTER (WHERE status = 'resolved') AS resolved_at,
        max(sent_at) AS notified_at,
        max(sent_at) < now() AT TIME ZONE 'UTC' - INTERVAL '13 hours' AS silent,
        count(*) AS notifications,
        max(id) AS alert_id
    FROM numbered
    GROUP BY fingerprint, startsat, part
    -- A resolution after a silence has no visible firing to end.
    HAVING part = 0 OR bool_or(status = 'firing')
)
SELECT
    e.fingerprint,
    l.labels ->> 'alertname' AS alertname,
    coalesce(l.labels ->> 'severity', 'none') AS severity,
    l.labels ->> 'namespace' AS namespace,
    e.startsat AT TIME ZONE 'UTC' AS alert_started_at,
    e.started_at AT TIME ZONE 'UTC' AS started_at,
    -- NULL means still firing.
    coalesce(e.resolved_at, CASE WHEN e.silent THEN e.notified_at END) AT TIME ZONE 'UTC' AS ended_at,
    e.resolved_at IS NULL AND e.silent AS end_estimated,
    e.notifications,
    l.labels,
    n.annotations
FROM episode e
CROSS JOIN LATERAL (
    SELECT jsonb_object_agg(kv.labelkey, kv.value) AS labels
    FROM alertlabel al
    JOIN labelkv kv ON kv.id = al.labelkvid
    WHERE al.alertid = e.alert_id
) l
CROSS JOIN LATERAL (
    SELECT jsonb_object_agg(kv.annotationkey, kv.value) AS annotations
    FROM alertannotation aa
    JOIN annotationkv kv ON kv.id = aa.annotationkvid
    WHERE aa.alertid = e.alert_id
) n;

-- Grafana runs whatever SQL its users write, so it gets a role that can only read.
\getenv grafana_password GRAFANA_PASSWORD
SELECT 'CREATE ROLE grafana' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'grafana') \gexec
ALTER ROLE grafana LOGIN PASSWORD :'grafana_password';
GRANT pg_read_all_data TO grafana;
