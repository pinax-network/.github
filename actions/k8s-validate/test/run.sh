#!/usr/bin/env bash
# Runs validate.sh on copies of test/fixture: unchanged it must pass, and each broken copy must fail on
# the check that is meant to catch it. Needs the same tools as validate.sh.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
validate="$here/../validate.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failed=0

# case_ <name> <expected check, "ok", or "config" for a rejected setting> <mutation (shell code run in the copy)>
case_() {
  local name="$1" expect="$2" mutation="$3" dir="$work/$1" out rc=0
  cp -R "$here/fixture" "$dir"
  (
    cd "$dir"
    git init -q && git config user.email t@example.com && git config user.name test
    eval "$mutation"
    git add -A && git commit -qm fixture
  )
  out="$(cd "$dir" && env -u GITHUB_ACTIONS -u GITHUB_STEP_SUMMARY -u WORKING_DIRECTORY -u CONFIG bash "$validate" 2>&1)" || rc=$?
  if [[ "$expect" == ok ]]; then
    if ((rc == 0)); then echo "ok   $name"; return; fi
  elif [[ "$expect" == config ]]; then
    if ((rc == 2)); then echo "ok   $name (rejected)"; return; fi
  elif ((rc == 1)) && grep -qF "FAIL [$expect]" <<< "$out"; then
    echo "ok   $name (fails on $expect)"
    return
  fi
  echo "FAIL $name: expected $expect, got exit $rc"
  # shellcheck disable=SC2001
  sed 's/^/     /' <<< "$out"
  failed=1
}

case_ valid ok ''

case_ yaml-syntax yaml \
  'printf "a: [\n" > apps/demo/base/broken.yaml'

case_ build build \
  'echo "  - missing.yaml" >> apps/demo/base/kustomization.yaml'

case_ substitution-not-disabled flux \
  'sed -i.bak "/substitute: disabled/d" apps/demo/base/script.yaml && rm apps/demo/base/script.yaml.bak'

case_ escaped-variable ok \
  'printf "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: escaped\ndata:\n  run.sh: echo \$\${HOME}\n" > apps/demo/base/escaped.yaml && echo "  - escaped.yaml" >> apps/demo/base/kustomization.yaml'

case_ runtime-variable-missing flux \
  'sed -i.bak "/INTERNAL_DOMAIN/d" .github/k8s-validate/prod.env && rm .github/k8s-validate/prod.env.bak'

case_ flux-path-missing flux \
  'sed -i.bak "s#apps/demo/\${ENVIRONMENT}#apps/missing/\${ENVIRONMENT}#" deploy/base/demo.yaml && rm deploy/base/demo.yaml.bak'

case_ invalid-crd-field schema \
  'printf "  bogus: true\n" >> apps/demo/base/route.yaml'

case_ kind-without-schema schema \
  'printf "apiVersion: example.com/v1\nkind: Widget\nmetadata:\n  name: w\n" > apps/demo/base/widget.yaml && echo "  - widget.yaml" >> apps/demo/base/kustomization.yaml'

case_ kind-without-schema-skipped ok \
  'printf "apiVersion: example.com/v1\nkind: Widget\nmetadata:\n  name: w\n" > apps/demo/base/widget.yaml && echo "  - widget.yaml" >> apps/demo/base/kustomization.yaml && echo "SKIP_KINDS=Widget" >> .github/k8s-validate.env'

case_ privileged-container lint \
  'sed -i.bak "s/allowPrivilegeEscalation: false/allowPrivilegeEscalation: false\n            privileged: true/" apps/demo/base/deployment.yaml && rm apps/demo/base/deployment.yaml.bak'

case_ plaintext-secret encryption \
  'printf "apiVersion: v1\nkind: Secret\nmetadata:\n  name: plain\nstringData:\n  token: hunter2\n" > apps/demo/prod/plain-secret.yaml'

case_ sops-rule-not-encrypted encryption \
  'printf "PASSWORD=hunter2\n" > apps/demo/prod/secrets/other.env'

case_ credential-in-plain-text encryption \
  'sed -i.bak "1i\\
API_TOKEN=hunter2
" apps/demo/prod/secrets/demo.env && rm apps/demo/prod/secrets/demo.env.bak'

case_ unknown-setting config \
  'echo "KUBERNETS_VERSION=v1.34.1" >> .github/k8s-validate.env'

exit "$failed"
