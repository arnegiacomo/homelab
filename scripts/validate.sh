#!/usr/bin/env bash
# Validates the repo. Run before every push; CI runs it on pushes to main and renovate/*, and on pull requests.
set -euo pipefail

cd "$(dirname "$0")/.."

crd_catalog='https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
manifests=$work/manifests
mkdir "$manifests" "$work/schemas"

retry() {
  "$@" || { sleep 10; "$@"; } || { sleep 20; "$@"; }
}

echo "==> no plain Secrets"
# Only top-level kinds (column 0), so references like `valuesFrom: - kind: Secret` pass.
if grep -rlE --include='*.yaml' --include='*.yml' --exclude-dir=.git \
  "^kind:[[:space:]]*[\"']?Secret[\"']?[[:space:]]*$" .; then
  echo "plain Secret manifests found; use an ExternalSecret instead" >&2
  exit 1
fi

echo "==> gitleaks"
# Scans every commit, not just the tree, so a secret added and removed again is still caught before a push.
gitleaks git --redact --no-banner .

echo "==> shellcheck"
find . -name '*.sh' -not -path './.git/*' -exec shellcheck {} +

echo "==> kustomize build"
# Every dir with a kustomization.yaml, so new Flux Kustomization paths are picked up without editing this script.
# Retried because system-upgrade downloads its manifests from GitHub.
find clusters infrastructure apps -name kustomization.yaml | sort | while read -r file; do
  dir=$(dirname "$file")
  echo "--> $dir"
  retry kustomize build "$dir" >"$manifests/${dir//\//_}.yaml"
done

echo "==> helm template"
# Renders every HelmRelease with its values, since some charts reject values that are valid YAML.
# Covers what the releases use: inline values, and charts from an OCIRepository or a HelmRepository.
kube_version=$(yq '.spec.version' infrastructure/config/k3s-upgrade.yaml)
# Joins each HelmRelease to its chart source and prints one tab-separated line per release.
yq -o json -I 0 'select(.kind == "HelmRelease" or .kind == "OCIRepository" or .kind == "HelmRepository")' "$manifests"/*.yaml |
  jq -rs '
    unique
    | INDEX(.[]; "\(.kind)/\(.metadata.namespace)/\(.metadata.name)") as $objects
    | .[]
    | select(.kind == "HelmRelease")
    | (.spec.chartRef // .spec.chart.spec.sourceRef) as $ref
    | $objects["\($ref.kind)/\($ref.namespace // .metadata.namespace)/\($ref.name)"].spec as $source
    | [.spec.releaseName // .metadata.name, .metadata.namespace, (.spec.values // {} | tojson)]
      + if $ref.kind == "OCIRepository"
        then ["\($source.url):\($source.ref.tag)@\($source.ref.digest)"]
        else [.spec.chart.spec.chart, $source.url, .spec.chart.spec.version]
        end
    | join("\t")
  ' |
  while IFS=$'\t' read -r release namespace values chart repo version; do
    echo "--> $namespace/$release"
    mkdir "$work/$release"
    retry helm pull "$chart" ${repo:+--repo "$repo" --version "$version"} --destination "$work/$release" >/dev/null
    helm template "$release" "$work/$release"/*.tgz --namespace "$namespace" --kube-version "$kube_version" \
      --values - <<<"$values" >"$manifests/chart-$release.yaml"
  done

echo "==> kubeconform"
# One run over everything, so all files share the schema cache.
# A failed download is tried again, an invalid manifest isn't.
# -ignore-missing-schemas skips CustomResourceDefinitions, which have no schema, and custom resources missing from the
# catalog. -n 32 because kubeconform waits out its own retries per resource: with the default 4 workers, a run takes
# over 5 minutes when the schema host is down.
for attempt in 1 2 3; do
  status=0
  output=$(kubeconform -n 32 -strict -summary -ignore-missing-schemas -cache "$work/schemas" \
    -schema-location default -schema-location "$crd_catalog" "$manifests") || status=$?
  if ((status == 0 || attempt == 3)) || ! grep -qE 'downloading schema|parsing schema from' <<<"$output"; then break; fi
  sleep $((attempt * 10))
done
echo "$output"
exit "$status"
