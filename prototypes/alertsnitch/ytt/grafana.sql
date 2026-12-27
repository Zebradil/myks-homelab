-- One row per firing of an alert. AlertSnitch stores every notification, so a long firing has many: the first one, a
-- repeat every 12 hours, and the resolution.
CREATE VIEW firing AS
WITH episode AS (
    SELECT
        a.fingerprint,
        a.startsat,
        max(a.endsat) FILTER (WHERE a.status = 'resolved') AS resolved_at,
        max(g.time) AS notified_at,
        count(*) AS notifications,
        max(a.id) AS alert_id
    FROM alert a
    JOIN alertgroup g ON g.id = a.alertgroupid
    GROUP BY a.fingerprint, a.startsat
)
SELECT
    e.fingerprint,
    l.labels ->> 'alertname' AS alertname,
    coalesce(l.labels ->> 'severity', 'none') AS severity,
    l.labels ->> 'namespace' AS namespace,
    e.startsat AT TIME ZONE 'UTC' AS started_at,
    -- Alertmanager sends no resolution for an alert that was silenced or inhibited meanwhile. Without a repeat for
    -- longer than Alertmanager's repeat_interval, the firing ends at its last notification. NULL means still firing.
    coalesce(
        e.resolved_at,
        CASE WHEN e.notified_at < now() AT TIME ZONE 'UTC' - INTERVAL '13 hours' THEN e.notified_at END
    ) AT TIME ZONE 'UTC' AS ended_at,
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
