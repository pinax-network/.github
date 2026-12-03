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

# set <VAR> <value>
set_var() { sed -i.bak -E "s/^$1=.*/$1=$2/" "$file" && rm -f "$file.bak"; }

for arch in amd64 arm64; do
  ARCH="${arch^^}"
  set_var "KUSTOMIZE_SHA256_$ARCH" "$(digest kubernetes-sigs/kustomize "kustomize/$KUSTOMIZE_VERSION" "kustomize_${KUSTOMIZE_VERSION}_linux_$arch.tar.gz")"
  set_var "KUBECONFORM_SHA256_$ARCH" "$(digest yannh/kubeconform "$KUBECONFORM_VERSION" "kubeconform-linux-$arch.tar.gz")"
  kl_asset="kube-linter-linux.tar.gz"
  [[ "$arch" == arm64 ]] && kl_asset="kube-linter-linux_arm64.tar.gz"
  set_var "KUBE_LINTER_SHA256_$ARCH" "$(digest stackrox/kube-linter "$KUBE_LINTER_VERSION" "$kl_asset")"
  set_var "YQ_SHA256_$ARCH" "$(digest mikefarah/yq "$YQ_VERSION" "yq_linux_$arch")"
  set_var "FLUX_CLI_SHA256_$ARCH" "$(digest fluxcd/flux2 "$FLUX_CLI_VERSION" "flux_${FLUX_CLI_VERSION#v}_linux_$arch.tar.gz")"
done
git -C "$here" diff --stat -- versions.env
