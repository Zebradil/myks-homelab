#!/usr/bin/env bash
# Offline check of hack/grafana-sandbox: sops and curl are stubs, nothing reaches Grafana.
set -euo pipefail

script=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/grafana-sandbox
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export tmp PATH="$tmp:$PATH"

printf '#!/bin/sh\necho token\n' > "$tmp/sops"
# shellcheck disable=SC2016 # expands when the stub runs
printf '#!/bin/sh\necho "$@" > "$tmp/args"\ncat > "$tmp/body"\n' > "$tmp/curl"
chmod +x "$tmp/sops" "$tmp/curl"

fail() { echo "FAIL: $*" >&2; exit 1; }
sent() { grep -qF -- "$1" "$tmp/args" || fail "expected '$1' in: $(cat "$tmp/args")"; }
body() { jq -e "$1" "$tmp/body" > /dev/null || fail "body does not match: $1"; }

echo '{"apiVersion": "dashboard.grafana.app/v2", "metadata": {"name": "x"}, "spec": {}}' > "$tmp/v2.json"
"$script" push "$tmp/v2.json" > /dev/null
sent 'PUT https://grafana.lan.zebradil.dev/apis/dashboard.grafana.app/v2/namespaces/default/dashboards/sandbox-x '
body '.metadata.name == "sandbox-x" and .metadata.annotations["grafana.app/folder"] != null'

echo '{"id": 7, "uid": "d11cb5b1-cb9b-47a9-98a6-94cc40fbc0a6"}' > "$tmp/v1.json"
"$script" push "$tmp/v1.json" > /dev/null
sent 'POST https://grafana.lan.zebradil.dev/api/dashboards/db '
body '.dashboard.id == null and (.dashboard.uid | startswith("sandbox-") and length == 40) and .folderUid != null'

"$script" delete sandbox-x > /dev/null
sent 'DELETE https://grafana.lan.zebradil.dev/api/dashboards/uid/sandbox-x '

rm "$tmp/args"
for uid in ../folders/f 'a/b' ''; do
  "$script" delete "$uid" 2> /dev/null && fail "accepted UID '$uid'"
done
[[ ! -e $tmp/args ]] || fail "sent a request for an invalid UID"
echo ok
