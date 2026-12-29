#!/usr/bin/env nix
#! nix shell --inputs-from ../../.. nixpkgs#bash nixpkgs#victoriametrics nixpkgs#yq-go --command bash

# Unit-tests rendered VMRules with vmalert-tool: rules/<name>.test.yaml runs against
# rendered/envs/alpha/vmks/vmrule-vmks-<name>.yaml, so render first.

set -euo pipefail
cd "$(dirname "$0")"
rendered=../../../rendered/envs/alpha/vmks
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

for test in rules/*.test.yaml; do
  name=$(basename "$test" .test.yaml)
  yq '.spec' "$rendered/vmrule-vmks-$name.yaml" >"$tmp/rules.yaml"
  cp "$test" "$tmp/test.yaml"
  (cd "$tmp" && vmalert-tool unittest --files test.yaml)
done
