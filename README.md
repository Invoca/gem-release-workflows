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
    uses: Invoca/gem-release-workflows/.github/workflows/gem-release.yml@v1
    permissions:
      contents: write   # push the v<version> tag
      id-token: write   # rubygems.org trusted publishing
```

To choose a Ruby version, add `with: { ruby-version: "3.3" }` under `uses`.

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

## Scripted setup: `bin/setup-trusted-publishing`

`bin/setup-trusted-publishing` does steps 2 and 3 above from the command line.
It is written in Ruby with only the standard library, and it uses the GitHub
CLI (`gh`) for GitHub API calls, so log in first with `gh auth login`. You need
admin access to each gem repository to manage its environments.

For each repository it:

1. Creates the `release` environment, or updates it, so that only selected
   branches can deploy to it: `PUT repos/{owner}/{repo}/environments/release`
   with `custom_branch_policies: true`.
2. Adds a deployment branch policy for each release branch that doesn't have
   one yet. Existing policies are never removed.
3. Registers the rubygems.org GitHub Actions trusted publisher for the gem,
   with the workflow file `gem-release.yml`, the workflow repository
   `Invoca/gem-release-workflows`, and the environment `release`.

Every step is idempotent, so re-running the script on a gem that is already set
up changes nothing.

### Before you run it

- **RubyGems API key:** create a key on rubygems.org with the
  **Configure Trusted Publishers** scope. The script reads it from the
  `RUBYGEMS_API_KEY` environment variable. If that isn't set, it asks for the
  key with a hidden prompt. The key is never accepted as a command-line flag
  and never printed.
- **MFA:** if your rubygems.org account uses multi-factor authentication, the
  script sends a one-time code in the `OTP` header. It reads the code from
  `RUBYGEMS_OTP`, or asks for it. If rubygems.org rejects the code (HTTP 401),
  for example because it expired during a bulk run, the script asks once for a
  fresh 6-digit code and retries that request. It uses the new code for the
  rest of the run.
- Use `--dry-run` first. It prints every GitHub and rubygems.org action it
  would take, makes no writes, and never asks for the API key or an MFA code.
  It does make read-only GitHub API calls to find gem names, default branches,
  and existing environments.

### Examples

One gem, using the repository's default branch:

```sh
bin/setup-trusted-publishing Invoca/my_gem --dry-run
bin/setup-trusted-publishing Invoca/my_gem
```

A bare repository name uses the owner `Invoca`; change it with `--owner`.

A gem with more than one release branch, for example `master` and
`v0.x-master`:

```sh
bin/setup-trusted-publishing Invoca/my_gem --branches master,v0.x-master
```

If the gem name differs from the repository name, pass `--gem NAME`. Otherwise
the script reads the name from the repository's single root `*.gemspec`, and
falls back to the repository name if there is no gemspec. If there is more than
one root gemspec, it stops and asks for `--gem`.

Several gems at once, either as arguments or from a file:

```sh
bin/setup-trusted-publishing Invoca/gem_a Invoca/gem_b other-org/gem_c
bin/setup-trusted-publishing --file gems.txt --dry-run
bin/setup-trusted-publishing --file gems.txt
```

The file has one entry per line: `owner/repo [gem_name] [branch1,branch2]`.
Blank lines and `#` comments are ignored:

```text
# owner/repo        [gem_name]  [branches]
Invoca/gem_a
Invoca/tools_repo   ruby_tools
Invoca/multi_track  multi_track master,v0.x-master
```

A bulk run keeps going after a failure, prints a summary at the end, and exits
non-zero if any repository failed.

A gem that is not on rubygems.org yet needs a *pending* trusted publisher:

```sh
bin/setup-trusted-publishing Invoca/new_gem --pending
```

Without `--pending`, the script also falls back to a pending trusted publisher
when rubygems.org answers HTTP 404 because the gem does not exist yet. A
pending trusted publisher expires 12 hours after it is created unless the gem
is pushed before then.

If rubygems.org does not offer the pending trusted publisher API, the script
says so and fails that gem. Create the pending trusted publisher on your
rubygems.org profile page instead, as described in the
[trusted publishing guide](https://guides.rubygems.org/trusted-publishing/).

Other options:

| Option | Meaning |
|---|---|
| `--skip-github` | Only register the rubygems.org trusted publisher. |
| `--skip-rubygems` | Only set up the GitHub environment and branch policies. |
| `--environment NAME` | Environment name (default `release`). |
| `--workflow-repo OWNER/REPO` | Reusable workflow repository (default `Invoca/gem-release-workflows`). |
| `--workflow-filename NAME` | Reusable workflow file (default `gem-release.yml`). |

The manual instructions in steps 2 and 3 still work if you prefer the web UI.

## Versioning of this workflow

- Tags `v1.0.0`, `v1.1.0`, and so on are immutable releases.
- `v1` is a moving major tag that always points at the latest `v1.x.y`.
  Callers pin `@v1`.
- Backward-compatible fixes and new optional inputs ship as a new `v1.x.y` and
  move `v1`. (v1.1.0 stopped creating GitHub Releases; no caller used them, so
  it shipped under `v1`.) Anything that changes required permissions, required inputs, or
  behavior callers could notice ships as `v2`.
- Moving `v1` is a deliberate, reviewed step: merge to `main`, tag `v1.x.y`,
  then `git tag -f v1 v1.x.y && git push -f origin v1`.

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
workflows. Run it locally with `actionlint` from the repo root. They also run the setup script's tests; run them locally with
`ruby -Itest test/trusted_publishing_setup_test.rb`. Keep every
third-party action pinned to a full commit SHA.

## License

MIT, see `LICENSE`.
