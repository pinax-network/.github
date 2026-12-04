#!/usr/bin/env bash
# Rewrites the *_SHA256_* lines of versions.env for the versions it names, from the asset digests GitHub
# records for each release. Run it after changing a version (or on a Renovate PR) and review the diff.
# Needs gh, authenticated.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
file="$here/versions.env"
# shellcheck source=versions.env
. "$file"

# digest <repo> <tag> <asset>
digest() {
  local d
  d="$(gh api "repos/$1/releases/tags/$2" --jq ".assets[] | select(.name == \"$3\") | .digest")"
  [[ "$d" == sha256:* ]] || { echo "no sha256 digest for $1 $2 $3" >&2; exit 1; }
  echo "${d#sha256:}"
}

# pin <VAR> <repo> <tag> <asset>: a failed digest stops the script before versions.env changes. (A
# digest inside the arguments of set_var would only exit its command substitution.)
pin() {
  local var="$1" sum
  sum="$(digest "$2" "$3" "$4")"
  [[ "$sum" =~ ^[0-9a-f]{64}$ ]] || { echo "bad digest for $2 $3 $4: $sum" >&2; exit 1; }
  sed -i.bak -E "s/^$var=.*/$var=$sum/" "$file" && rm -f "$file.bak"
}

for arch in amd64 arm64; do
  ARCH="${arch^^}"
  pin "KUSTOMIZE_SHA256_$ARCH" kubernetes-sigs/kustomize "kustomize/$KUSTOMIZE_VERSION" "kustomize_${KUSTOMIZE_VERSION}_linux_$arch.tar.gz"
  pin "KUBECONFORM_SHA256_$ARCH" yannh/kubeconform "$KUBECONFORM_VERSION" "kubeconform-linux-$arch.tar.gz"
  kl_asset="kube-linter-linux.tar.gz"
  [[ "$arch" == arm64 ]] && kl_asset="kube-linter-linux_arm64.tar.gz"
  pin "KUBE_LINTER_SHA256_$ARCH" stackrox/kube-linter "$KUBE_LINTER_VERSION" "$kl_asset"
  pin "YQ_SHA256_$ARCH" mikefarah/yq "$YQ_VERSION" "yq_linux_$arch"
  gl_arch=x64
  [[ "$arch" == arm64 ]] && gl_arch=arm64
  pin "GITLEAKS_SHA256_$ARCH" gitleaks/gitleaks "$GITLEAKS_VERSION" "gitleaks_${GITLEAKS_VERSION#v}_linux_${gl_arch}.tar.gz"
  pin "FLUX_CLI_SHA256_$ARCH" fluxcd/flux2 "$FLUX_CLI_VERSION" "flux_${FLUX_CLI_VERSION#v}_linux_$arch.tar.gz"
done
git -C "$here" diff --stat -- versions.env
