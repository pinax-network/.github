# k8s-validate

Composite action that validates a Flux + Kustomize repository the way Flux applies it, so the `k8s-*` repositories
share one check instead of each keeping its own copy of `validate.sh`. The same script runs locally, with the same
settings, so CI holds no surprises.

| Check | What fails |
|---|---|
| `yaml` | a tracked YAML file that does not parse |
| `build` | a kustomization that does not build on its own (Components excepted) |
| `flux` | a root, or a Flux Kustomization it creates from this repository, that does not build; a path that does not exist; a `${...}` that Flux would substitute although it is not a runtime variable |
| `schema` | an object kubeconform rejects, built-in kinds and CRDs alike; **a kind without a schema fails** unless listed in `SKIP_KINDS` |
| `lint` | a kube-linter finding on the rendered objects |
| `encryption` | a file a `.sops.yaml` rule covers that is not encrypted; a Secret manifest with a value that is not encrypted, checked per document; a credential-like key left in plain text in an encrypted file |
| `leaks` | a secret [gitleaks](https://github.com/gitleaks/gitleaks) finds in the tracked files, encrypted or not: a token, a private key, a password hash in a patch |

The `leaks` check scans the files as they are, not the git history: a secret that was ever pushed has to be
rotated anyway. Findings are redacted in the log. To accept one that is not a secret, add the fingerprint the
failure names to `.gitleaksignore`, with a comment saying why; for broader rules, add a `.gitleaks.toml`
(`[extend] useDefault = true` keeps the built-in ones).

## How it follows Flux

Each **root** is a directory a cluster's Flux Kustomization applies, by default `deploy/<root>` for every
`.github/k8s-validate/<root>.env`. That file holds the cluster's runtime variables: a copy of its
`flux-runtime-info` ConfigMap plus what the Kustomization applying the root sets in `postBuild.substitute`.

The action builds the root, applies the post-build substitution with those variables, then finds the Flux
Kustomizations in the output that read from this repository (any `GitRepository`, or the names in `SOURCES`) and
does the same for each of their `spec.path`, recursively. A child with `postBuild` gets the root's variables
plus its own `postBuild.substitute`; a child without it gets no substitution, as in Flux. Objects with the
label or annotation `kustomize.toolkit.fluxcd.io/substitute: disabled` are left alone.

Substitution is checked more strictly than Flux does it: every `${NAME}` (with or without a default) in an object
that is substituted must name a runtime variable. On the cluster an unknown one silently becomes its default
or an empty string, which mangles shell scripts and application config. Escape a literal one as `$${NAME}` or
disable substitution on the object.

What is rendered is validated with kubeconform (the Kubernetes schemas of `KUBERNETES_VERSION`, the Flux
schemas of `FLUX_VERSION`, then the [CRDs catalog](https://github.com/datreeio/CRDs-catalog) at
`CRD_CATALOG_REF`) and linted with kube-linter. SOPS metadata is removed first, so Secrets are validated too.

Not modelled: `spec.patches`, `spec.components`, `spec.images`, `targetNamespace` and `namePrefix`/`nameSuffix`
of Flux Kustomizations, and `substituteFrom` sources other than the runtime variables.

## Usage

```yaml
# .github/workflows/validate.yaml
name: Validate
on:
  pull_request:
  push:
    branches: [main]
permissions:
  contents: read
jobs:
  manifests:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v7
        with:
          persist-credentials: false
      - uses: pinax-network/.github/actions/k8s-validate@<commit sha> # k8s-validate/v0.1.0
```

Pin the commit of a [release](../README.md#versions), not `main`: a stricter check then reaches each repository
through a Renovate PR instead of turning every repository red at once.

| Input | Default | |
|---|---|---|
| `working-directory` | `.` | Root of the repository to validate. |
| `config` | `.github/k8s-validate.env` | Settings file, relative to `working-directory`. |
| `install-tools` | `true` | Install the tools at the versions in [`versions.env`](versions.env), checked against pinned sha256 checksums. `false` uses what is on the runner. |

### Settings

Settings live in the repository, in `.github/k8s-validate.env` (`KEY=VALUE` lines), so CI and local runs agree.
An environment variable of the same name overrides the file; an unknown key is an error.

| Setting | Default | |
|---|---|---|
| `KUBERNETES_VERSION` | `master` | Kubernetes version of the clusters, e.g. `v1.34.1`. Set it. |
| `FLUX_VERSION` | the flux CLI's | Flux version of the clusters, e.g. `v2.7.5`. Set it. |
| `ROOTS_DIR` | `deploy` | Where the roots are. |
| `VARS_DIR` | `.github/k8s-validate` | Where the `<root>.env` runtime variables are. |
| `ROOTS` | see above | Space-separated root directories. Without runtime variable files: every kustomization directly in `ROOTS_DIR`, without substitution. |
| `SOURCES` | every `GitRepository` | Comma-separated names of the sources that are this repository. |
| `KUSTOMIZE_FLAGS` | `--load-restrictor=LoadRestrictionsNone` | Flags of every `kustomize build`, as kustomize-controller builds. |
| `SKIP_KINDS` | | Comma-separated kinds kubeconform skips. Say why in a comment. |
| `SCHEMA_LOCATIONS` | | Extra kubeconform schema locations, space-separated, tried before the CRDs catalog. |
| `CRD_CATALOG_REF` | a pinned commit | Commit of the CRDs catalog. |
| `KUBE_LINTER` | `true` | `false` skips the lint check. |
| `KUBE_LINTER_CONFIG` | first of `.kube-linter.yaml`, `.kube-linter.yml`, `kube-linter.yaml`, `kube-linter.yml` | kube-linter configuration; none means its built-in checks. |
| `CHECK_ENCRYPTION` | `true` | `false` skips the encryption check. |
| `SECRET_KEY_PATTERN` | `pass\|secret\|token\|credential\|private\|api_?key\|…` | Case-insensitive pattern of keys that must not stay in plain text in an encrypted file. |
| `GITLEAKS` | `true` | `false` skips the leaks check. |
| `GITLEAKS_CONFIG` | `.gitleaks.toml` if present | gitleaks configuration; none means its built-in rules. `.gitleaksignore` at the root is always read. |
| `EXCLUDE` | | Extended regular expression of paths the `yaml`, `build` and `encryption` checks ignore. |

Example, from k8s-cloud-backend:

```sh
# .github/k8s-validate.env
KUBERNETES_VERSION=v1.34.1
FLUX_VERSION=v2.7.5
```

```sh
# .github/k8s-validate/prod.env: ott-monitor1's flux-runtime-info, with the ENVIRONMENT the tenant sets
CLUSTER_NAME=ott-monitor1
ENVIRONMENT=prod
EXTERNAL_DOMAIN=pinax.network
INTERNAL_DOMAIN=pinax.io
```

## Running it locally

Needs bash 4+, git, curl, kustomize, kubeconform, kube-linter, yq v4, flux and gitleaks on `PATH`. From anywhere in the
repository, run the script at the commit the workflow pins:

```sh
ref=$(sed -nE 's#.*k8s-validate@([0-9a-f]{40}).*#\1#p' .github/workflows/validate.yaml)
curl -fsSL "https://raw.githubusercontent.com/pinax-network/.github/$ref/actions/k8s-validate/validate.sh" | bash
```

A repository can wrap that in `make validate`.

## Repository-specific checks

Add them as further steps after this one (unit tests, promtool, dashboards built as code). Change this action
only for what every repository should get.

## Developing

`test/run.sh` runs the script on copies of [`test/fixture`](test/fixture): unchanged it passes, and each broken
copy must fail on the check meant to catch it. Add a case with each new check. The workflow
[`test-k8s-validate.yaml`](../../.github/workflows/test-k8s-validate.yaml) runs the cases, the action itself on
amd64 and arm64, and shellcheck.

To update a tool, change its version in `versions.env` and run `./update-checksums.sh` (needs `gh`), which reads
the sha256 GitHub records for each release asset.
