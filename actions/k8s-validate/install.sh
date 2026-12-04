#!/usr/bin/env bash
# Installs the tools validate.sh needs, at the versions in versions.env, into $1 (default
# $RUNNER_TEMP/k8s-validate-bin), and adds that directory to $GITHUB_PATH when run in GitHub Actions.
# Every archive is checked against the sha256 pinned in versions.env before anything in it runs.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=versions.env
. "$here/versions.env"

bin="${1:-${RUNNER_TEMP:?set RUNNER_TEMP or pass a directory}/k8s-validate-bin}"
mkdir -p "$bin"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

[[ "$(uname -s)" == Linux ]] || { echo "install.sh only supports Linux; install the tools yourself elsewhere" >&2; exit 1; }
case "$(uname -m)" in
  x86_64 | amd64) arch=amd64 ARCH=AMD64 ;;
  aarch64 | arm64) arch=arm64 ARCH=ARM64 ;;
  *) echo "unsupported architecture $(uname -m)" >&2; exit 1 ;;
esac

# fetch <url> <sha256> <file>
fetch() {
  curl -fsSL --retry 3 -o "$3" "$1"
  if ! echo "$2  $3" | sha256sum -c --quiet -; then
    echo "::error title=k8s-validate::checksum mismatch for $1" >&2
    exit 1
  fi
}

sha() { local v="${1}_SHA256_${ARCH}"; echo "${!v}"; }

fetch "https://github.com/kubernetes-sigs/kustomize/releases/download/kustomize%2F${KUSTOMIZE_VERSION}/kustomize_${KUSTOMIZE_VERSION}_linux_${arch}.tar.gz" \
  "$(sha KUSTOMIZE)" "$tmp/kustomize.tar.gz"
tar -xzf "$tmp/kustomize.tar.gz" -C "$bin" kustomize

fetch "https://github.com/yannh/kubeconform/releases/download/${KUBECONFORM_VERSION}/kubeconform-linux-${arch}.tar.gz" \
  "$(sha KUBECONFORM)" "$tmp/kubeconform.tar.gz"
tar -xzf "$tmp/kubeconform.tar.gz" -C "$bin" kubeconform

kl_asset="kube-linter-linux.tar.gz"
[[ "$arch" == arm64 ]] && kl_asset="kube-linter-linux_arm64.tar.gz"
fetch "https://github.com/stackrox/kube-linter/releases/download/${KUBE_LINTER_VERSION}/${kl_asset}" \
  "$(sha KUBE_LINTER)" "$tmp/kube-linter.tar.gz"
tar -xzf "$tmp/kube-linter.tar.gz" -C "$bin" kube-linter

fetch "https://github.com/mikefarah/yq/releases/download/${YQ_VERSION}/yq_linux_${arch}" "$(sha YQ)" "$bin/yq"
chmod +x "$bin/yq"

fetch "https://github.com/fluxcd/flux2/releases/download/${FLUX_CLI_VERSION}/flux_${FLUX_CLI_VERSION#v}_linux_${arch}.tar.gz" \
  "$(sha FLUX_CLI)" "$tmp/flux.tar.gz"
tar -xzf "$tmp/flux.tar.gz" -C "$bin" flux

gl_arch=x64
[[ "$arch" == arm64 ]] && gl_arch=arm64
fetch "https://github.com/gitleaks/gitleaks/releases/download/${GITLEAKS_VERSION}/gitleaks_${GITLEAKS_VERSION#v}_linux_${gl_arch}.tar.gz" \
  "$(sha GITLEAKS)" "$tmp/gitleaks.tar.gz"
tar -xzf "$tmp/gitleaks.tar.gz" -C "$bin" gitleaks

if [[ -n "${GITHUB_PATH:-}" ]]; then
  echo "$bin" >> "$GITHUB_PATH"
fi
echo "installed kustomize $KUSTOMIZE_VERSION, kubeconform $KUBECONFORM_VERSION, kube-linter $KUBE_LINTER_VERSION, yq $YQ_VERSION, flux $FLUX_CLI_VERSION, gitleaks $GITLEAKS_VERSION into $bin"
