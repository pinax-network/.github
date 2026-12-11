#!/usr/bin/env bash
# Releases one action of this repository: tags the commit <action>/vX.Y.Z and creates a GitHub release with the
# commits that changed the action since its previous release. Run by .github/workflows/release-action.yaml.
#
#   ACTION    directory name under actions/
#   BUMP      patch, minor or major; ignored for the first release, which is v0.1.0
#   DRY_RUN   true prints the tag and the notes without creating anything
#
# Needs the full history and the tags (checkout with fetch-depth: 0) and, unless DRY_RUN, gh with GH_TOKEN.
set -euo pipefail

action="${ACTION:?ACTION is required}"
bump="${BUMP:-patch}"
dry_run="${DRY_RUN:-false}"

cd "$(git rev-parse --show-toplevel)"

if [[ ! "$action" =~ ^[a-z0-9][a-z0-9-]*$ || ! -f "actions/$action/action.yml" ]]; then
  echo "::error::no action at actions/$action" >&2
  exit 1
fi

commit="$(git rev-parse HEAD)"
previous="$(git tag --list "$action/v*" | grep -E "^$action/v[0-9]+\.[0-9]+\.[0-9]+$" | sort -V | tail -n 1 || true)"

if [[ -z "$previous" ]]; then
  version="v0.1.0"
  range="HEAD"
else
  if ! git merge-base --is-ancestor "$previous" HEAD; then
    echo "::error::$previous is not an ancestor of $commit, release from the default branch" >&2
    exit 1
  fi
  if git diff --quiet "$previous" HEAD -- "actions/$action"; then
    echo "::error::actions/$action has not changed since $previous" >&2
    exit 1
  fi
  IFS=. read -r major minor patch <<< "${previous#"$action/v"}"
  case "$bump" in
    major) version="v$((major + 1)).0.0" ;;
    minor) version="v$major.$((minor + 1)).0" ;;
    patch) version="v$major.$minor.$((patch + 1))" ;;
    *)
      echo "::error::BUMP must be patch, minor or major, not '$bump'" >&2
      exit 1
      ;;
  esac
  range="$previous..HEAD"
fi

tag="$action/$version"
notes="$(mktemp)"
{
  echo '```yaml'
  echo "- uses: ${GITHUB_REPOSITORY:-pinax-network/.github}/actions/$action@$commit # $tag"
  echo '```'
  echo
  if [[ -n "$previous" ]]; then echo "Changes since \`$previous\`:"; else echo "First release."; fi
  echo
  git log --no-merges --format='- %s (%h)' "$range" -- "actions/$action"
} > "$notes"

echo "Releasing $tag at $commit"
cat "$notes"

if [[ "$dry_run" == "true" ]]; then
  echo "Dry run, nothing created."
  exit 0
fi

gh release create "$tag" --target "$commit" --title "$action $version" --notes-file "$notes"
