# AGENTS.md

Instructions for agents and contributors working in `pinax-network/.github`. `CLAUDE.md` is a symlink to this
file (Claude Code only reads that name): write here.

This repository is **public**. It holds the organization profile (`profile/`) and the composite actions the
Pinax repositories share (`actions/`). Keep internal hostnames, credentials and customer data out of it.

## Layout

| Path | Role |
|---|---|
| `actions/<action>/` | one composite action: `action.yml`, its scripts, its `README.md`, its tests |
| `actions/README.md` | the actions, how a repository pins one, how versions work |
| `.github/workflows/test-<action>.yaml` | the tests of one action; runs when its directory changes |
| `.github/workflows/release-action.yaml` | releases one action, run by hand |
| `.github/scripts/release-action.sh` | what that workflow runs |
| `.github/workflows/metrics.yml` | commits `profile/metrics.svg` to `main` every night |

## Changing an action

- Branch and open a PR; do not push to `main`. It is not protected, and some repositories still run an action
  at `@main`, so a push reaches them on their next run.
- Add a test with each change of behaviour (`actions/<action>/test/`), and update the action's `README.md` in
  the same PR: it is the documentation the calling repositories read.
- A merged change reaches the pinned repositories only once it is released. Merging is not releasing.

## Releasing an action

Each action has its own versions: tags `<action>/vX.Y.Z` (`k8s-validate/v0.2.0`), one GitHub release per tag.
Releases are made by the `Release action` workflow only.

1. **The change is on `main` and its tests passed there.** The release workflow does not check this:

   ```sh
   gh run list -R pinax-network/.github --workflow test-<action>.yaml --branch main --limit 1
   ```

2. **Pick the bump** from what a calling repository has to do:

   | `bump` | When |
   |---|---|
   | `patch` | Nothing: a fix, a tool update. |
   | `minor` | Nothing, unless it wants the new input, setting or check (off by default). On `0.x` also: it may have to change something. |
   | `major` | It may have to change something: a removed or renamed input, a check that is stricter by default. On `0.x` this makes the action `v1.0.0`; do that only when asked to. |

   The first release of an action is `v0.1.0`, whatever the bump.

3. **Dry run**, and read the tag and the notes in the log:

   ```sh
   gh workflow run release-action.yaml -R pinax-network/.github -f action=<action> -f bump=<bump> -f dry-run=true
   gh run watch -R pinax-network/.github "$(gh run list -R pinax-network/.github --workflow release-action.yaml --limit 1 --json databaseId --jq '.[0].databaseId')"
   ```

4. **Release**: the same command without `-f dry-run=true`.

5. **Check** the release, whose notes hold the `uses:` line pinned to the commit:

   ```sh
   gh release view <action>/vX.Y.Z -R pinax-network/.github
   ```

Repositories that pin a release get a Renovate PR for the new one; nothing has to be done in them by hand. A
repository that still references `main` has to be moved to the `uses:` line of the release once.

### Rules

- **Ask before releasing.** A release opens a PR in every repository that uses the action. Merging a change
  does not imply releasing it.
- **Never move or delete a tag, and never create one by hand.** Repositories pin the commit of a tag; a wrong
  release is fixed by the next `patch`, not by retagging.
- **No moving tags** (`v1`, `latest`).
- The workflow refuses an action that has not changed since its last release, and any ref but `main`.
- Release one action at a time; runs are queued, not parallel.

### Adding an action

A new `actions/<name>/` needs, in the same PR: a `README.md`, a `test-<name>.yaml` workflow, a row in
`actions/README.md`, and its name in the `action` options of `release-action.yaml`. Without the last one it
cannot be released.
