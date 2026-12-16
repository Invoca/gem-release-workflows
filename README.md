# gem-release-workflows

A reusable GitHub Actions workflow that publishes a Ruby gem to rubygems.org
with [trusted publishing](https://guides.rubygems.org/trusted-publishing/).
No API key or other secret is stored anywhere.

A release starts when a reviewed PR that bumps the gem's version merges to the
default branch. The workflow sees a version with no matching `v<version>` tag,
publishes the gem and tags the commit. A merge without a version bump does
nothing.

It does not create a GitHub Release. Nothing at Invoca reads gem Releases, and
they only copied the CHANGELOG entry, which many gems don't have. The
`v<version>` tag is the release record.

## What the workflow does

Job `release`, in the `release` environment, on `ubuntu-latest`:

1. Checks out the calling repository.
2. Sets `BUNDLE_FROZEN=true` only if a `Gemfile.lock` is committed (see
   "Why the tree stays clean").
3. Sets up Ruby with `ruby/setup-ruby` and `bundler-cache: true`.
4. Checks the gemspec: exactly one `*.gemspec` in the repo root,
   `allowed_push_host` exactly `https://rubygems.org`, and reads the version.
   If tag `v<version>` already exists on `origin`, every later step is skipped
   and the run succeeds.
5. Fails with a clear message if any tracked file changed during setup.
6. Runs `rubygems/release-gem`, which gets a short-lived rubygems.org
   credential and runs `rake release` (build, push the `v<version>` tag, push
   the gem).

The gem needs Bundler's release tasks: its `Rakefile` must contain
`require "bundler/gem_tasks"`.

Every third-party action is pinned to a full commit SHA with the version in a
trailing comment.

### Input

| Input | Default | Meaning |
|---|---|---|
| `ruby-version` | `default` | Passed to `ruby/setup-ruby`. `default` uses the caller's `.ruby-version` or `.tool-versions` if present, otherwise the latest stable Ruby. |

Callers that pass nothing get the default.

### Why the tree stays clean

`rake release` refuses to run when `git diff` or `git diff --cached` shows
changes. The one way setup can cause that is Bundler rewriting a committed
`Gemfile.lock`. Two guards:

- `BUNDLE_FROZEN=true` is set only when `Gemfile.lock` is tracked by git, so
  Bundler fails instead of rewriting it. It is not set for gems without a
  committed lockfile, because frozen mode would break their install.
- Before publishing, the workflow runs the same checks as `rake release` and,
  if they fail, prints the changed files and stops with an error that says why.

Untracked files, such as a generated and git-ignored `Gemfile.lock`, do not
affect `rake release` and are ignored.

## Using it in a gem

### 1. Add the caller workflow

`.github/workflows/release.yml` in the gem's repo. Set `branches` to the repo's
actual default branch; many repos use `master`, not `main`.

```yaml
name: Release
on:
  push:
    branches: [main]   # the repo's default branch, for example master
permissions: {}
jobs:
  release:
    uses: Invoca/gem-release-workflows/.github/workflows/gem-release.yml@7f290f87149fb3f7c31735930a881ac7c71b03d2 # v1.1.0
    permissions:
      contents: write   # push the v<version> tag
      id-token: write   # rubygems.org trusted publishing
```

To choose a Ruby version, add `with: { ruby-version: "3.3" }` under `uses`.

**Pin by full commit SHA, never by tag.** Tags (including `v1.1.0`) can be
moved or recreated by anyone with write access to this repo, so a tag pin
would silently run whatever the tag points at today. A full 40-character
commit SHA names exact, reviewed content. Keep the version as a trailing
comment (`# v1.1.0`) so people and Dependabot can tell which release it is.
Look up a release's commit with
`git ls-remote https://github.com/Invoca/gem-release-workflows 'refs/tags/v1.1.0^{}'`.

### 2. Create the `release` environment (repo admin)

In the gem's repo: Settings, Environments, New environment, named `release`.
Under "Deployment branches and tags", choose "Selected branches and tags" and
add only the default branch. Alternatively use the API:
`gh api -X PUT repos/<owner>/<repo>/environments/release` with
`deployment_branch_policy` set to `custom_branch_policies: true`, then add the
default branch as a branch policy. No secrets or reviewers are needed.

### 3. Register the trusted publisher on rubygems.org (gem owner)

On the gem's page, Settings, Trusted Publishers, add a GitHub Actions publisher:

| Field | Value |
|---|---|
| Repository owner / name | the gem's repository, for example `Invoca` / `my_gem` |
| Workflow filename | `gem-release.yml` |
| Workflow Repository owner / name | `Invoca` / `gem-release-workflows` |
| Environment | `release` |

The Workflow Repository fields were added in 2026; see "Using reusable
workflows" in the [trusted publishing guide](https://guides.rubygems.org/trusted-publishing/).
rubygems.org matches the reusable workflow, not the caller, because the
credential identifies the workflow that actually ran.

**Unconfirmed:** the rubygems.org docs do not say whether the Environment field
is enforced when the environment is set inside a reusable workflow. The first
pilot gem must confirm it, for example by checking that a run with a wrong
environment name is rejected. Until then, do not rely on the environment as the
only protection of the default-branch restriction; the caller's `on.push.branches`
filter is the other half.

### 4. Remove the old release workflow

Delete the gem's old `gem_release.yml` (the one that fires on `v*` tags and
creates a GitHub Release). GitHub Releases are no longer created for gems.
Update the README's release instructions to "bump the version and merge"; a
CHANGELOG entry is optional.

## Versioning of this workflow

- Tags `v1.0.0`, `v1.1.0`, and so on name releases. `v1` is a moving major
  tag that points at the latest `v1.x.y`.
- **Tags are a convenience only.** Callers pin the release's full commit SHA
  with the version as a comment (`@<sha> # v1.1.0`), never `@v1` or `@v1.x.y`.
  Moving `v1` therefore changes no caller; each caller moves to a new release
  through its own reviewed PR (Dependabot's `github-actions` updates can do
  this, see below).
- Backward-compatible fixes and new optional inputs ship as a new `v1.x.y` and
  move `v1`. (v1.1.0 stopped creating GitHub Releases; no caller used them, so
  it shipped under `v1`.) Anything that changes required permissions, required inputs, or
  behavior callers could notice ships as `v2`.
- Moving `v1` is a deliberate, reviewed step: merge to `main`, tag `v1.x.y`,
  then `git tag -f v1 v1.x.y && git push -f origin v1`.
- To keep callers current, a gem repo can enable Dependabot version updates
  for `package-ecosystem: github-actions`; it updates SHA pins that carry a
  version comment, including reusable-workflow `uses:` lines.

## Testing a change on one gem

Do not move `v1` to test. Push your change to a branch of this repo, then on
one gem change the caller's `uses:` line to the branch:

```yaml
    uses: Invoca/gem-release-workflows/.github/workflows/gem-release.yml@my-branch
```

Open that as a PR in the gem's repo, and revert it before merging. Note that the
trusted publisher matches the workflow file and repository, not the ref, so a
branch run can publish for real; use a version you intend to release, or a
pre-release version. To test a gem change without publishing, point a consuming
app's Gemfile at the branch with `gem "name", git: ..., branch: ...` instead.

## Development

Pull requests run [actionlint](https://github.com/rhysd/actionlint) on the
workflows. Run it locally with `actionlint` from the repo root. Keep every
third-party action pinned to a full commit SHA.

## License

MIT, see `LICENSE`.
