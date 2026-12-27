#!/bin/sh
# Brings the database to the schema of the AlertSnitch image mounted at /alertsnitch. AlertSnitch refuses to start on
# any other schema version and does not migrate by itself.
set -eu

export PGOPTIONS='--client-min-messages=warning'

sql() {
  psql --no-psqlrc --quiet --tuples-only --no-align --set=ON_ERROR_STOP=1 "$@"
}

until pg_isready --quiet; do
  sleep 1
done

current=0
if [ "$(sql --command="SELECT to_regclass('model') IS NOT NULL")" = t ]; then
  current=$(sql --command='SELECT version FROM model')
fi

# The view would block migrations that change the columns it reads.
sql --command='DROP VIEW IF EXISTS firing'

for file in $(printf '%s\n' /alertsnitch/database/postgres/*.sql | sort -V); do
  version=$(basename "$file")
  version=${version%%-*}
  newest=$(printf '%s\n' "$current" "$version" | sort -V | tail -n 1)
  if [ "$newest" != "$current" ]; then
    echo "Migrating from $current to $version"
    sql --single-transaction --file="$file"
    current=$version
  fi
done

sql --single-transaction --file=/scripts/grafana.sql
