# Actions

Composite actions shared by the Pinax repositories.

| Action | |
|---|---|
| [`docker-build`](docker-build) | Builds a Docker image and pushes it to `ghcr.io/<owner>/<repository>`. |
| [`k8s-validate`](k8s-validate) | Validates a Flux + Kustomize repository the way Flux applies it. |

## Versions

Each action is released on its own, with tags of the form `<action>/vX.Y.Z` (`k8s-validate/v0.2.0`) and a GitHub
release per tag. There are no moving tags (`v1`, `latest`). Pin the commit of a release and name the tag in a
comment:

```yaml
- uses: pinax-network/.github/actions/k8s-validate@<commit sha> # k8s-validate/v0.2.0
```

The release notes hold that line ready to copy. Renovate then opens a PR when that action gets a new release, and
only then: the rule is in the shared preset ([k8s-renovate](https://github.com/pinax-network/k8s-renovate)).
A reference to `main`, pinned or not, follows every commit of this repository instead, which includes the
nightly `profile/metrics.svg`.

## Releasing

Once the change is on `main` and its test workflow passed, run the
[Release action](../.github/workflows/release-action.yaml) workflow:

```sh
gh workflow run release-action.yaml -R pinax-network/.github -f action=k8s-validate -f bump=minor
```

| `bump` | When |
|---|---|
| `patch` | A fix, a tool update: nothing a calling repository has to change. |
| `minor` | A new input, setting or check that is off by default. |
| `major` | A calling repository may have to change: a removed or renamed input, a check that is stricter by default. |

The first release of an action is `v0.1.0`, whatever the bump. While an action is on `0.x`, release a change that
calling repositories may have to follow as `minor`; `major` makes it `v1.0.0`.

The workflow refuses to release an action that has not changed since its last release. `-f dry-run=true` prints
the tag and the notes without creating them.

A new action needs its name in the `action` options of the workflow.
