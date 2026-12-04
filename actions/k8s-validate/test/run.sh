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

# A root that manages itself, as flux-system does: rendered again with the same variables, it must stop.
case_ self-reference ok '
cat > deploy/prod/self.yaml <<EOF
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata:
  name: self
  namespace: flux-system
spec:
  interval: 5m
  prune: true
  sourceRef:
    kind: GitRepository
    name: fixture
  postBuild:
    substituteFrom:
      - kind: ConfigMap
        name: flux-runtime-info
  path: ./deploy/prod
EOF
echo "  - self.yaml" >> deploy/prod/kustomization.yaml'

# A Kustomization without postBuild in between: the one below it still gets the runtime variables, and
# nothing else.
case_ runtime-variables-through-intermediate ok '
mkdir deploy/nested
cat > deploy/nested/kustomization.yaml <<EOF
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - demo.yaml
EOF
sed -e "s/name: demo$/name: demo-nested/" -e "s/APP: demo/APP: nested/" -e "s#\${ENVIRONMENT}#prod#" deploy/base/demo.yaml > deploy/nested/demo.yaml
cat > deploy/base/nested.yaml <<EOF
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata:
  name: nested
  namespace: flux-system
spec:
  interval: 5m
  prune: true
  sourceRef:
    kind: GitRepository
    name: fixture
  path: ./deploy/nested
EOF
echo "  - nested.yaml" >> deploy/base/kustomization.yaml'

# Two roots reach the same directory through a Kustomization without postBuild. Below it, the second root's
# runtime variables must be checked too: stage lacks INTERNAL_DOMAIN.
case_ shared-directory-second-root flux '
mkdir deploy/shared deploy/stage
sed -e "s/name: demo$/name: demo-shared/" -e "s#\${ENVIRONMENT}#prod#" deploy/base/demo.yaml > deploy/shared/demo.yaml
printf "resources:\n  - demo.yaml\n" > deploy/shared/kustomization.yaml
cat > deploy/prod/shared.yaml <<EOF
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata:
  name: shared
  namespace: flux-system
spec:
  interval: 5m
  prune: true
  sourceRef:
    kind: GitRepository
    name: fixture
  path: ./deploy/shared
EOF
echo "  - shared.yaml" >> deploy/prod/kustomization.yaml
cp deploy/prod/shared.yaml deploy/stage/shared.yaml
printf "resources:\n  - shared.yaml\n" > deploy/stage/kustomization.yaml
grep -v INTERNAL_DOMAIN .github/k8s-validate/prod.env > .github/k8s-validate/stage.env'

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

case_ encrypted-secret ok '
cat > apps/demo/prod/secrets/token.yaml <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: token
data:
  token: ENC[AES256_GCM,data:ZmFrZQ==,iv:ZmFrZQ==,tag:ZmFrZQ==,type:str]
sops:
  mac: ENC[AES256_GCM,data:ZmFrZQ==,iv:ZmFrZQ==,tag:ZmFrZQ==,type:str]
  version: 3.11.0
EOF'

case_ plaintext-secret-json encryption \
  'printf "{\"apiVersion\": \"v1\", \"kind\": \"Secret\", \"metadata\": {\"name\": \"plain\"}, \"stringData\": {\"token\": \"hunter2\"}}\n" > apps/demo/prod/secret.json'

# SOPS metadata in the file covers the first Secret only.
case_ plaintext-secret-after-encrypted-one encryption '
cat > apps/demo/prod/secrets/pull.yaml <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: encrypted
data:
  token: ENC[AES256_GCM,data:ZmFrZQ==,iv:ZmFrZQ==,tag:ZmFrZQ==,type:str]
sops:
  mac: ENC[AES256_GCM,data:ZmFrZQ==,iv:ZmFrZQ==,tag:ZmFrZQ==,type:str]
  version: 3.11.0
---
apiVersion: v1
kind: Secret
metadata:
  name: pull
type: kubernetes.io/dockerconfigjson
data:
  .dockerconfigjson: eyJhdXRocyI6e319
EOF'

case_ numeric-credential-in-plain-text encryption '
cat > apps/demo/prod/secrets/settings.yaml <<EOF
host: db.example.com
password: 123456
sops:
  mac: ENC[AES256_GCM,data:ZmFrZQ==,iv:ZmFrZQ==,tag:ZmFrZQ==,type:str]
  version: 3.11.0
EOF'

# A fake key, assembled here so that no secret-looking literal is committed.
leak='key="$(printf "%s%s%s" "q8Xv2LmN" "7rTz4KpW" "9sYb3HdF")"; printf "data:\n  api_key: \"%s\"\n" "$key$key" > apps/demo/base/settings.yaml'

case_ leaked-key leaks "$leak"

case_ leaked-key-ignored ok \
  "$leak"'; printf "# not a secret: test fixture\napps/demo/base/settings.yaml:generic-api-key:2\n" > .gitleaksignore'

case_ leaked-key-custom-rules ok \
  "$leak"'; printf "[extend]\nuseDefault = true\n[[allowlists]]\npaths = [\x27^apps/demo/base/settings\\\\.yaml\x24\x27]\n" > .gitleaks.toml'

case_ unknown-setting config \
  'echo "KUBERNETS_VERSION=v1.34.1" >> .github/k8s-validate.env'

exit "$failed"
