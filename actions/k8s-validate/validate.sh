#!/usr/bin/env bash
# Validates a Flux + Kustomize repository the way Flux applies it. The k8s-validate action runs it in CI;
# run it locally from anywhere inside the repository with the same settings (see README.md).
#
#   1. yaml        every tracked YAML file parses
#   2. build       every kustomization builds on its own
#   3. flux        each root builds, and so does every Flux Kustomization it creates from this repository,
#                  recursively; with the root's runtime variables, Flux's post-build substitution passes in
#                  strict mode on every object that does not disable it
#   4. schema      what step 3 renders passes kubeconform, Kubernetes and CRDs alike: a kind without a
#                  schema fails unless it is listed in SKIP_KINDS
#   5. lint        kube-linter passes on what step 3 renders
#   6. encryption  files that .sops.yaml encrypts are encrypted, every Secret manifest is encrypted, and no
#                  encrypted file keeps a credential-like key in plain text
#   7. leaks       gitleaks finds no secret in the tracked files
#
# Settings come from the environment, else from the settings file (CONFIG, default .github/k8s-validate.env,
# KEY=VALUE lines), else from the defaults below. Needs bash 4+, git, curl, kustomize, kubeconform, yq (v4),
# flux, kube-linter and gitleaks.
set -euo pipefail

if ((BASH_VERSINFO[0] < 4)); then
  echo "k8s-validate needs bash 4 or newer" >&2
  exit 2
fi

# WORKING_DIRECTORY: the repository to validate (the action sets it); default the one around the current
# directory. Paths in the settings are relative to it.
cd "${WORKING_DIRECTORY:-$(git rev-parse --show-toplevel)}"

# --- settings -------------------------------------------------------------------------------------------

settings=(
  ROOTS_DIR VARS_DIR ROOTS KUSTOMIZE_FLAGS KUBERNETES_VERSION FLUX_VERSION CRD_CATALOG_REF SCHEMA_LOCATIONS
  SKIP_KINDS SOURCES KUBE_LINTER KUBE_LINTER_CONFIG CHECK_ENCRYPTION SECRET_KEY_PATTERN GITLEAKS GITLEAKS_CONFIG
  EXCLUDE
)
CONFIG="${CONFIG:-.github/k8s-validate.env}"
if [[ -f "$CONFIG" ]]; then
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
    if [[ ! "$line" =~ ^([A-Z_]+)=(.*)$ ]]; then
      echo "$CONFIG: not a KEY=VALUE line: $line" >&2
      exit 2
    fi
    key="${BASH_REMATCH[1]}" value="${BASH_REMATCH[2]}"
    value="${value%\"}" value="${value#\"}"
    if [[ " ${settings[*]} " != *" $key "* ]]; then
      echo "$CONFIG: unknown setting $key (known: ${settings[*]})" >&2
      exit 2
    fi
    # the environment wins over the file
    [[ -z "${!key+x}" ]] && printf -v "$key" '%s' "$value"
  done < "$CONFIG"
fi

# The directory of the roots, deploy/<root>, and of their runtime variables, <VARS_DIR>/<root>.env.
ROOTS_DIR="${ROOTS_DIR:-deploy}"
VARS_DIR="${VARS_DIR:-.github/k8s-validate}"
# Space-separated root directories. Default: deploy/<root> for every <VARS_DIR>/<root>.env, or every
# kustomization directly under ROOTS_DIR when there are no runtime variables at all.
ROOTS="${ROOTS:-}"
# Flags for every kustomize build; the default mirrors kustomize-controller.
KUSTOMIZE_FLAGS="${KUSTOMIZE_FLAGS:---load-restrictor=LoadRestrictionsNone}"
# The Kubernetes version of the clusters, for the schemas of the built-in kinds (e.g. v1.34.1).
KUBERNETES_VERSION="${KUBERNETES_VERSION:-master}"
# The Flux version of the clusters, for the schemas of the Flux kinds. Default: the flux CLI's version.
FLUX_VERSION="${FLUX_VERSION:-}"
# Commit of github.com/datreeio/CRDs-catalog to read CRD schemas from.
CRD_CATALOG_REF="${CRD_CATALOG_REF:-a156431e79b70bc42c4a280a90abc1d5f1045e69}"
# Additional kubeconform schema locations, space-separated, tried before the CRDs catalog.
SCHEMA_LOCATIONS="${SCHEMA_LOCATIONS:-}"
# Comma-separated kinds kubeconform skips. Say why next to the setting.
SKIP_KINDS="${SKIP_KINDS:-}"
# Comma-separated names of the GitRepositories/OCIRepositories that are this repository. Flux Kustomizations
# reading from other sources are not followed. Default: every GitRepository.
SOURCES="${SOURCES:-}"
KUBE_LINTER="${KUBE_LINTER:-true}"
# Default: the first of .kube-linter.yaml, .kube-linter.yml, kube-linter.yaml, kube-linter.yml; else the
# built-in checks.
KUBE_LINTER_CONFIG="${KUBE_LINTER_CONFIG:-}"
CHECK_ENCRYPTION="${CHECK_ENCRYPTION:-true}"
# Keys that must not be left in plain text in an encrypted file (case-insensitive, yq/Go regular expression).
SECRET_KEY_PATTERN="${SECRET_KEY_PATTERN:-pass|secret|token|credential|private|api_?key|access_?key|auth_?key|signing_?key|^key$|_key$|dsn}"
GITLEAKS="${GITLEAKS:-true}"
# Default: .gitleaks.toml at the root of the repository if there is one, else gitleaks's built-in rules.
# Silence a single finding with its fingerprint in .gitleaksignore.
GITLEAKS_CONFIG="${GITLEAKS_CONFIG:-}"
# Extended regular expression of tracked paths that steps 1, 2 and 6 ignore.
EXCLUDE="${EXCLUDE:-}"

for tool in git curl kustomize kubeconform yq flux; do
  command -v "$tool" > /dev/null || { echo "k8s-validate needs $tool on PATH" >&2; exit 2; }
done
if [[ "$KUBE_LINTER" == true ]] && ! command -v kube-linter > /dev/null; then
  echo "k8s-validate needs kube-linter on PATH (or KUBE_LINTER=false)" >&2
  exit 2
fi
if [[ "$GITLEAKS" == true ]] && ! command -v gitleaks > /dev/null; then
  echo "k8s-validate needs gitleaks on PATH (or GITLEAKS=false)" >&2
  exit 2
fi
if ! yq --version 2>&1 | grep -q 'version v4'; then
  echo "k8s-validate needs yq v4 (mikefarah/yq), found: $(yq --version 2>&1)" >&2
  exit 2
fi
FLUX_BIN="$(command -v flux)"
if [[ -z "$FLUX_VERSION" ]]; then
  FLUX_VERSION="$(flux version --client 2>/dev/null | sed -nE 's/^flux: (v?[0-9.]+).*/\1/p')"
  [[ "$FLUX_VERSION" == v* ]] || FLUX_VERSION="v$FLUX_VERSION"
fi
read -r -a kustomize_flags <<< "$KUSTOMIZE_FLAGS"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/rendered"

# --- reporting ------------------------------------------------------------------------------------------

in_actions=false
[[ "${GITHUB_ACTIONS:-}" == true ]] && in_actions=true
failures=()

group() { if $in_actions; then echo "::group::$*"; else echo "== $*"; fi; }
endgroup() { if $in_actions; then echo "::endgroup::"; fi; }

# fail <check> <message> [file [line]]: records a failure, annotated on the file in GitHub Actions.
fail() {
  failures+=("$1: $2")
  if $in_actions; then
    local msg="${2//'%'/'%25'}"
    msg="${msg//$'\n'/'%0A'}"
    echo "::error title=k8s-validate ${1}${3:+,file=$3}${4:+,line=$4}::$msg"
  else
    echo "FAIL [$1] $2" >&2
  fi
}

# Tracked files matching the given git pathspecs, minus EXCLUDE.
tracked() {
  if [[ -n "$EXCLUDE" ]]; then
    git ls-files -- "$@" | grep -Ev -- "$EXCLUDE" || true
  else
    git ls-files -- "$@"
  fi
}

is_kustomization_file() { [[ "$1" =~ (^|/)(kustomization\.ya?ml|Kustomization)$ ]]; }

kustomization_file() {
  local f
  for f in kustomization.yaml kustomization.yml Kustomization; do
    [[ -f "$1/$f" ]] && { echo "$1/$f"; return 0; }
  done
  return 1
}

# --- 1. yaml --------------------------------------------------------------------------------------------

group "yaml: every YAML file parses"
yaml_files=0
while IFS= read -r f; do
  yaml_files=$((yaml_files + 1))
  if ! out="$(yq e 'true' "$f" 2>&1 > /dev/null)"; then
    fail yaml "$f does not parse: $out" "$f"
  fi
done < <(tracked '*.yaml' '*.yml')
echo "$yaml_files files"
endgroup

# --- 2. build -------------------------------------------------------------------------------------------

group "build: every kustomization builds"
builds=0
while IFS= read -r k; do
  is_kustomization_file "$k" || continue
  [[ -f "$k" ]] || continue
  # A Component only builds as part of a kustomization that uses it.
  [[ "$(yq e 'select(document_index == 0) | .kind // ""' "$k")" == Component ]] && continue
  d="$(dirname "$k")"
  builds=$((builds + 1))
  if ! out="$(kustomize build "${kustomize_flags[@]}" "$d" 2>&1 > /dev/null)"; then
    fail build "$d does not build: $out" "$k"
  fi
done < <(tracked)
echo "$builds kustomizations"
endgroup

# --- 3. flux ----------------------------------------------------------------------------------------------

SUBST_KEY='kustomize.toolkit.fluxcd.io/substitute'

# load_vars <file>: prints the KEY=VALUE lines of a runtime variables file.
# shellcheck disable=SC2094 # fail writes to stdout, not to the file
load_vars() {
  local line
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
    if [[ ! "$line" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; then
      fail flux "$1: not a KEY=VALUE line: $line" "$1"
      continue
    fi
    local key="${line%%=*}" value="${line#*=}"
    value="${value%\"}" value="${value#\"}"
    printf '%s=%s\n' "$key" "$value"
  done < "$1"
}

# build_dir <dir> <out>: kustomize build, generating a kustomization like Flux does when there is none.
build_dir() {
  local dir="$1" out="$2"
  if kustomization_file "$dir" > /dev/null; then
    kustomize build "${kustomize_flags[@]}" "$dir" > "$out"
  else
    local copy="$WORK/generated/${dir//\//_}"
    mkdir -p "$copy" && cp -R "$dir/." "$copy/"
    (cd "$copy" && kustomize create --autodetect --recursive > /dev/null)
    kustomize build "${kustomize_flags[@]}" "$copy" > "$out"
  fi
}

# substitute <in> <out> <varsfile>: Flux's post-build substitution in strict mode, skipping the objects
# that disable it. The variables are the only environment flux sees, so nothing leaks in from this shell.
substitute() {
  local in="$1" out="$2" vars="$3" sel
  sel="(.metadata.labels[\"$SUBST_KEY\"] // \"\") == \"disabled\" or (.metadata.annotations[\"$SUBST_KEY\"] // \"\") == \"disabled\""
  yq e "select(($sel) | not)" "$in" > "$out.in"
  yq e "select($sel)" "$in" > "$out.kept"
  local -a env_vars=()
  mapfile -t env_vars < "$vars"
  # Strict mode only rejects an unset variable without a default; Flux also replaces ${1:-x} or ${status:-0}
  # meant for a shell. Every ${NAME...} must name a runtime variable, or be escaped as $${...}.
  local -a undefined=()
  local ref
  while IFS= read -r ref; do
    [[ -n "$ref" ]] || continue
    grep -q "^${ref}=" "$vars" || undefined+=("$ref")
  done < <(grep -oE '(^|[^$])\$\{[A-Za-z0-9_]+' "$out.in" | sed -E 's/.*\$\{//' | sort -u)
  if ((${#undefined[@]} > 0)); then
    # Name the objects, so the fix is obvious.
    local objects="" doc pattern
    pattern="(^|[^\$])\\\$\\{($(IFS='|'; echo "${undefined[*]}"))([^A-Za-z0-9_]|\$)"
    mkdir -p "$out.docs"
    (cd "$out.docs" && yq -s '"doc-" + $index' "$out.in")
    for doc in "$out.docs"/doc-*.yml; do
      grep -qE "$pattern" "$doc" && objects+="${objects:+, }$(yq e '.kind + " " + .metadata.name' "$doc")"
    done
    printf '%s uses %s, which is not a runtime variable, so Flux replaces it' "$objects" \
      "$(printf '${%s} ' "${undefined[@]}" | sed 's/ $//')" > "$out.err"
    return 1
  fi
  if ! env -i "${env_vars[@]}" "$FLUX_BIN" envsubst --strict < "$out.in" > "$out.subst" 2> "$out.err"; then
    return 1
  fi
  { cat "$out.subst"; echo '---'; cat "$out.kept"; } > "$out"
}

declare -A visited=()
roots_validated=0
vars_files=0

# render <label> <dir> <varsfile or empty> <root varsfile or empty> <vars description>: builds a directory
# as Flux would, then follows the Flux Kustomizations it creates. A directory is rendered once per set of
# variable values and root runtime variables (which its descendants get), so a Kustomization that points
# back at its own directory ends the recursion, and a directory two roots share is followed for each.
render() {
  local label="$1" dir="$2" vars="$3" root_vars="$4" from="$5"
  local key="$dir|" f
  for f in "$vars" "$root_vars"; do
    [[ -n "$f" ]] && key+="$(sort "$f" | cksum)"
    key+="|"
  done
  [[ -n "${visited[$key]:-}" ]] && return 0
  visited[$key]=1

  local name="${label//\//_}"
  name="${name//[^A-Za-z0-9_.=-]/_}"
  local raw="$WORK/$name.raw.yaml" out="$WORK/rendered/$name.yaml"
  echo "-- $label ($dir${from:+, $from})"
  if [[ ! -d "$dir" ]]; then
    fail flux "$label: path $dir does not exist" ; return 0
  fi
  if ! build_dir "$dir" "$raw" 2> "$WORK/err"; then
    fail flux "$label: $dir does not build: $(cat "$WORK/err")"; return 0
  fi
  if [[ -n "$vars" ]]; then
    if ! substitute "$raw" "$out" "$vars"; then
      fail flux "$label: post-build substitution: $(cat "$out.err"). Define the variable in ${from}, or, if the \${...} is not meant for Flux, set the annotation $SUBST_KEY: disabled on the object or escape it as \$\${...}"
      return 0
    fi
  else
    cp "$raw" "$out"
  fi
  roots_validated=$((roots_validated + 1))

  # The Flux Kustomizations this one creates, from this repository.
  local sel='select(.kind == "Kustomization" and (.apiVersion // "" | test("^kustomize.toolkit.fluxcd.io/")))'
  local count i
  count="$(yq ea "[$sel] | length" "$out")"
  for ((i = 0; i < count; i++)); do
    local ks src_kind src_name ks_name path has_postbuild
    ks="$(yq ea "[$sel] | .[$i]" "$out")"
    ks_name="$(yq e '.metadata.namespace + "/" + .metadata.name' <<< "$ks")"
    src_kind="$(yq e '.spec.sourceRef.kind // ""' <<< "$ks")"
    src_name="$(yq e '.spec.sourceRef.name // ""' <<< "$ks")"
    if [[ -n "$SOURCES" ]]; then
      [[ ",$SOURCES," == *",$src_name,"* ]] || continue
    elif [[ "$src_kind" != GitRepository ]]; then
      continue
    fi
    path="$(yq e '.spec.path // "./"' <<< "$ks")"
    path="${path#./}"
    path="${path%/}"
    [[ -z "$path" ]] && path=.
    if [[ "$path" == *'${'* ]]; then
      fail flux "$label creates Kustomization $ks_name with path $path, which still has a variable: give $label runtime variables in $VARS_DIR"
      continue
    fi
    has_postbuild="$(yq e '.spec.postBuild != null' <<< "$ks")"
    local child_vars=""
    if [[ "$has_postbuild" == true ]]; then
      # The root's runtime variables (substituteFrom flux-runtime-info), then its own substitute, which
      # take precedence. Nothing is inherited from the Kustomizations in between: Flux does not either.
      vars_files=$((vars_files + 1))
      child_vars="$WORK/vars-$vars_files.env"
      { [[ -n "$root_vars" ]] && cat "$root_vars"
        yq e '.spec.postBuild.substitute // {} | to_entries | .[] | .key + "=" + (.value | tostring)' <<< "$ks"
      } > "$child_vars"
    fi
    render "$label > $ks_name" "$path" "$child_vars" "$root_vars" "$from"
  done
}

group "flux: roots and the Kustomizations they create, with strict post-build substitution"
declare -a roots=()
if [[ -n "$ROOTS" ]]; then
  read -r -a roots <<< "$ROOTS"
else
  shopt -s nullglob
  for v in "$VARS_DIR"/*.env; do
    roots+=("$ROOTS_DIR/$(basename "$v" .env)")
  done
  if ((${#roots[@]} == 0)); then
    for d in "$ROOTS_DIR"/*/; do
      d="${d%/}"
      k="$(kustomization_file "$d")" || continue
      [[ "$(yq e 'select(document_index == 0) | .kind // ""' "$k")" == Component ]] && continue
      roots+=("$d")
    done
  fi
  shopt -u nullglob
fi
((${#roots[@]} > 0)) || fail flux "no roots: add $VARS_DIR/<root>.env for each $ROOTS_DIR/<root>, or set ROOTS"
for root in "${roots[@]}"; do
  root="${root%/}"
  varsfile="$VARS_DIR/$(basename "$root").env"
  vars=""
  if [[ -f "$varsfile" ]]; then
    vars="$WORK/root-$(basename "$root").env"
    load_vars "$varsfile" > "$vars"
  fi
  render "$root" "$root" "$vars" "$vars" "${vars:+$varsfile}"
done
endgroup

# --- 4. schema ------------------------------------------------------------------------------------------

group "schema: kubeconform (Kubernetes $KUBERNETES_VERSION, Flux $FLUX_VERSION)"
mkdir -p "$WORK/flux-schemas" "$WORK/kubeconform-cache"
if ! curl -fsSL --retry 3 "https://github.com/fluxcd/flux2/releases/download/${FLUX_VERSION}/crd-schemas.tar.gz" |
  tar -xzf - -C "$WORK/flux-schemas"; then
  fail schema "could not download the Flux $FLUX_VERSION CRD schemas"
fi
kubeconform_flags=(
  -strict -summary -output text
  -cache "$WORK/kubeconform-cache"
  -schema-location default
  -schema-location "$WORK/flux-schemas/{{ .ResourceKind }}{{ .KindSuffix }}.json"
)
for loc in $SCHEMA_LOCATIONS; do
  kubeconform_flags+=(-schema-location "$loc")
done
kubeconform_flags+=(-schema-location "https://raw.githubusercontent.com/datreeio/CRDs-catalog/${CRD_CATALOG_REF}/{{ .Group }}/{{ .ResourceKind }}_{{ .ResourceAPIVersion }}.json")
[[ -n "$SKIP_KINDS" ]] && kubeconform_flags+=(-skip "$SKIP_KINDS")
[[ "$KUBERNETES_VERSION" != master ]] && kubeconform_flags+=(-kubernetes-version "${KUBERNETES_VERSION#v}")

shopt -s nullglob
for f in "$WORK"/rendered/*.yaml; do
  # SOPS metadata is not part of the object Flux applies.
  yq -i e 'del(.sops)' "$f"
  if ! out="$(kubeconform "${kubeconform_flags[@]}" "$f" 2>&1)"; then
    fail schema "$(basename "$f" .yaml): $(grep -v '^Summary' <<< "$out" | sed "s#$WORK/rendered/##")"
  fi
  echo "$(basename "$f" .yaml): $(grep '^Summary' <<< "$out" || echo "$out" | tail -n 1)"
done
shopt -u nullglob
endgroup

# --- 5. lint --------------------------------------------------------------------------------------------

if [[ "$KUBE_LINTER" == true ]]; then
  group "lint: kube-linter"
  if [[ -z "$KUBE_LINTER_CONFIG" ]]; then
    for c in .kube-linter.yaml .kube-linter.yml kube-linter.yaml kube-linter.yml; do
      [[ -f "$c" ]] && { KUBE_LINTER_CONFIG="$c"; break; }
    done
  fi
  kl_flags=()
  [[ -n "$KUBE_LINTER_CONFIG" ]] && kl_flags=(--config "$KUBE_LINTER_CONFIG")
  echo "config: ${KUBE_LINTER_CONFIG:-built-in checks}"
  if compgen -G "$WORK/rendered/*.yaml" > /dev/null; then
    if ! out="$(kube-linter lint "${kl_flags[@]}" "$WORK/rendered" 2>&1)"; then
      echo "${out//$WORK\/rendered\//}"
      fail lint "kube-linter reports $(grep -c '(check: ' <<< "$out" || true) findings, see the log"
    else
      echo "no findings"
    fi
  fi
  endgroup
fi

# --- 6. encryption --------------------------------------------------------------------------------------

has_sops() { grep -qE '^sops:|^sops_mac=|"sops"[[:space:]]*:' "$1"; }

if [[ "$CHECK_ENCRYPTION" == true ]]; then
  group "encryption: SOPS"
  # Files .sops.yaml encrypts. Kustomizations in a secrets directory hold no secrets.
  if [[ -f .sops.yaml ]]; then
    while IFS= read -r re; do
      [[ -z "$re" ]] && continue
      while IFS= read -r f; do
        is_kustomization_file "$f" && continue
        has_sops "$f" || fail encryption "$f matches a .sops.yaml rule ($re) but is not encrypted" "$f"
      done < <(tracked | grep -E -- "$re" || true)
    done < <(yq e '.creation_rules[].path_regex // ""' .sops.yaml)
  fi
  # Every Secret manifest, value by value: SOPS metadata elsewhere in the file says nothing about the
  # other documents in it.
  while IFS= read -r f; do
    fmt=yaml
    [[ "$f" == *.json ]] && fmt=json
    names="$(yq -p "$fmt" e 'select(.kind == "Secret")
      | select([((.data // {}), (.stringData // {})) | .[]
          | select(. != null and . != "" and (tostring | test("^ENC\\[") | not))] | length > 0)
      | .metadata.name' "$f" 2>/dev/null | grep -v '^---$' || true)"
    [[ -n "$names" ]] && fail encryption "$f has a Secret with data that is not encrypted: ${names//$'\n'/, }" "$f"
  done < <(tracked '*.yaml' '*.yml' '*.json')
  # Credential-like keys left in plain text in encrypted files, for instance by an encrypted_regex that
  # does not cover them.
  while IFS= read -r f; do
    has_sops "$f" || continue
    plain=""
    case "$f" in
      *.env)
        plain="$(grep -E '^[A-Za-z_][A-Za-z0-9_]*=' "$f" | grep -Ev '^sops_' | grep -v '=ENC\[' |
          cut -d= -f1 | grep -iE -- "$SECRET_KEY_PATTERN" || true)"
        ;;
      *.yaml | *.yml | *.json)
        fmt=yaml
        [[ "$f" == *.json ]] && fmt=json
        # Numbers too (password: 123456). Booleans are flags, not credentials (private: true).
        plain="$(yq -p "$fmt" e "[.. | select((tag == \"!!str\" or tag == \"!!int\" or tag == \"!!float\")
            and . != \"\" and (tostring | test(\"^ENC\\\\[\") | not))
          | select((path | .[0]) != \"sops\")
          | select(path | .[-1] | tostring | test(\"(?i)$SECRET_KEY_PATTERN\"))
          | path | map(tostring) | join(\".\")] | .[]" "$f" 2>/dev/null | grep -v '^---$' || true)"
        ;;
    esac
    if [[ -n "$plain" ]]; then
      fail encryption "$f is encrypted but keeps credential-like keys in plain text: ${plain//$'\n'/, }. Widen the rule's encrypted_regex in .sops.yaml and re-encrypt" "$f"
    fi
  done < <(tracked)
  echo "done"
  endgroup
fi

# --- 7. leaks -------------------------------------------------------------------------------------------

if [[ "$GITLEAKS" == true ]]; then
  group "leaks: gitleaks on the tracked files"
  # A copy of the tracked files, so untracked files in a local checkout are not scanned and the result
  # is the same as in CI. Findings are redacted, so a leaked secret is not copied into the CI log.
  mkdir -p "$WORK/tree"
  git ls-files -z | while IFS= read -r -d '' f; do [[ -e "$f" || -L "$f" ]] && printf '%s\0' "$f"; done |
    tar --null -T - -cf - | tar -xf - -C "$WORK/tree"
  gl_flags=(dir . --redact --no-banner --exit-code 0 --report-format json --report-path "$WORK/gitleaks.json")
  if [[ -n "$GITLEAKS_CONFIG" ]]; then
    gl_config="$GITLEAKS_CONFIG"
    [[ "$gl_config" == /* ]] || gl_config="$PWD/$gl_config"
    gl_flags+=(--config "$gl_config")
  fi
  echo "config: ${GITLEAKS_CONFIG:-$( [[ -f .gitleaks.toml ]] && echo .gitleaks.toml || echo built-in rules)}"
  if ! (cd "$WORK/tree" && env -u GITLEAKS_CONFIG -u GITLEAKS_CONFIG_TOML gitleaks "${gl_flags[@]}") \
      > "$WORK/gitleaks.log" 2>&1; then
    cat "$WORK/gitleaks.log"
    fail leaks "gitleaks did not run, see the log"
  else
    while IFS=$'\t' read -r file line rule fingerprint; do
      [[ -n "$file" ]] || continue
      fail leaks "$file:$line: possible secret ($rule). Remove it and rotate it, encrypt it with SOPS, or if it is not a secret add $fingerprint to .gitleaksignore" "$file" "$line"
    done < <(yq -p json -o tsv e '.[] | [.File, .StartLine, .RuleID, .Fingerprint]' "$WORK/gitleaks.json")
    echo "$(yq -p json e 'length' "$WORK/gitleaks.json") findings"
  fi
  endgroup
fi

# --- summary --------------------------------------------------------------------------------------------

if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  {
    if ((${#failures[@]} == 0)); then
      echo "### k8s-validate passed"
    else
      echo "### k8s-validate found ${#failures[@]} problem(s)"
    fi
    echo
    echo "$yaml_files YAML files, $builds kustomizations, $roots_validated rendered roots (Kubernetes $KUBERNETES_VERSION, Flux $FLUX_VERSION)."
    for f in "${failures[@]}"; do
      echo "- ${f%%$'\n'*}"
    done
  } >> "$GITHUB_STEP_SUMMARY"
fi

echo
if ((${#failures[@]} > 0)); then
  echo "k8s-validate: ${#failures[@]} problem(s)"
  exit 1
fi
echo "k8s-validate: OK ($yaml_files YAML files, $builds kustomizations, $roots_validated rendered roots)"
