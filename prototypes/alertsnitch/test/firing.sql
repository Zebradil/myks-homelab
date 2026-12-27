-- Checks the firing view. Run it against a migrated database; it rolls back everything it inserts:
--   psql --set=ON_ERROR_STOP=1 --file=prototypes/alertsnitch/test/firing.sql
BEGIN;

INSERT INTO alertgroupreceiver (id, receiver) VALUES (-1, 'test');
INSERT INTO alertgroupexternalurl (id, externalurl) VALUES (-1, 'test');
INSERT INTO alertgroupkey (id, groupkey) VALUES (-1, 'test');

CREATE FUNCTION pg_temp.ago(hours int) RETURNS timestamp LANGUAGE sql
RETURN now() AT TIME ZONE 'UTC' - make_interval(hours => hours);

-- Every alert starts 100 hours ago; `sent` and `ended` are in hours ago.
CREATE FUNCTION pg_temp.notify(alert text, sent int, ended int DEFAULT NULL) RETURNS void LANGUAGE sql AS $$
    WITH g AS (
        INSERT INTO alertgroup (time, status, receiverid, externalurlid, keyid)
        VALUES (pg_temp.ago(sent), 'firing', -1, -1, -1) RETURNING id
    )
    INSERT INTO alert (alertgroupid, status, startsat, endsat, generatorurl, fingerprint)
    SELECT id, CASE WHEN ended IS NULL THEN 'firing' ELSE 'resolved' END, pg_temp.ago(100), pg_temp.ago(ended), '', alert
    FROM g
$$;

SELECT pg_temp.notify('resolved', 100), pg_temp.notify('resolved', 88), pg_temp.notify('resolved', 80, 81);
SELECT pg_temp.notify('open', sent) FROM generate_series(100, 4, -12) sent;
SELECT pg_temp.notify('silent', 100), pg_temp.notify('silent', 88);
SELECT pg_temp.notify('resumed', 100), pg_temp.notify('resumed', 88), pg_temp.notify('resumed', 2);
SELECT pg_temp.notify('resolved-in-silence', 100), pg_temp.notify('resolved-in-silence', 20, 21);

DO $$
DECLARE
    actual text;
    expected text := concat_ws(E'\n',
        'open 100-now',
        'resolved 100-81',
        'resolved-in-silence 100-100 estimated',
        'resumed 100-88 estimated',
        'resumed 2-now',
        'silent 100-88 estimated');
BEGIN
    SELECT string_agg(format('%s %s-%s%s', fingerprint,
            extract(epoch FROM now() - started_at)::int / 3600,
            coalesce((extract(epoch FROM now() - ended_at)::int / 3600)::text, 'now'),
            CASE WHEN end_estimated THEN ' estimated' END), E'\n' ORDER BY fingerprint, started_at)
    INTO actual
    FROM firing
    WHERE fingerprint IN ('open', 'resolved', 'silent', 'resumed', 'resolved-in-silence');
    ASSERT actual = expected, format(E'got:\n%s\nexpected:\n%s', actual, expected);
    RAISE NOTICE 'firing view: ok';
END
$$;

ROLLBACK;
