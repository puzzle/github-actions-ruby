# github-actions-ruby

Reusable GitHub Actions workflow for Ruby/Rails applications deployed with ArgoCD:
[`pipeline.yaml`](.github/workflows/pipeline.yaml) lints and tests a commit and, given an
environment, deploys it:

1. **target**: resolves the commit (`ref`: commit, tag or branch). Guarded environments
   (`int prod`) only take commits from the default branch or a `hotfix/*` branch.
2. **lint** (rubocop, pinned) and **test** (PostGIS service), unless `lint_and_test` is false.
3. **build**: if any environment's image already has the tag `git-<sha>`, Harbor copies it
   server-side (seconds, no layers transferred); otherwise the image is built and pushed.
4. **update_tag**: writes `git-<sha>` into the environment's kustomization in the deployment
   repository, only if build, lint and test passed. That tag is the only record of what an
   environment runs; hotfix branches start from the PROD tag's commit.

Without an environment (pull requests) only lint and test run.

## Usage

`.github/workflows/deploy.yaml` of an app (push to master deploys DEV, INT/PROD by hand):

```yaml
on:
  push:
    branches: [master]
  workflow_dispatch:
    inputs:
      environment: { type: choice, options: [dev, int, prod], default: dev }
      ref: { type: string, default: '' }
      lint_and_test: { type: boolean, default: true }

concurrency:
  group: deploy-${{ inputs.environment || 'dev' }}
  cancel-in-progress: false

jobs:
  deploy:
    uses: puzzle/github-actions-ruby/.github/workflows/pipeline.yaml@v1
    with:
      environment: ${{ inputs.environment || 'dev' }}
      ref: ${{ inputs.ref }}
      lint_and_test: ${{ github.event_name == 'push' || inputs.lint_and_test }}
      image: ${{ vars.IMAGE }}
      kustomization: ${{ vars.KUSTOMIZATION }}
      config_repo: ${{ vars.CONFIG_REPO }}
      test_command: ${{ vars.TEST_COMMAND }}
    secrets:
      REGISTRY_USERNAME: ${{ secrets.REGISTRY_USERNAME }}
      REGISTRY_TOKEN: ${{ secrets.REGISTRY_TOKEN }}
      REPOSITORY_TOKEN: ${{ secrets.REPOSITORY_TOKEN }}
```

Pull requests: the same `uses:` without `environment`, secrets or deployment inputs.
Pass secrets by name: `secrets: inherit` does not cross organizations.

The Decidim apps ([decidim-zuerich](https://github.com/puzzle/decidim-zuerich),
[decidim-ocl](https://github.com/stadtluzern/decidim-ocl)) use identical callers; only their
repository variables and secrets differ:

| Variable | Example |
| --- | --- |
| `IMAGE` | `harbor.puzzle.ch/decidim/stzh-{environment}-rails` |
| `KUSTOMIZATION` | `deployments/pitc-decidim-stzh-{environment}/kustomization.yaml` |
| `CONFIG_REPO` | `https://gitlab.puzzle.ch/pitc_ruby/deployments/decidim.git` |
| `TEST_COMMAND` | optional, default `bundle exec rspec` |

| Secret | |
| --- | --- |
| `REGISTRY_USERNAME`, `REGISTRY_TOKEN` | Harbor robot with push and **Artifact: Create** (for the copy) |
| `REPOSITORY_TOKEN` | write access to `CONFIG_REPO` |

All inputs, with defaults, are documented in [`pipeline.yaml`](.github/workflows/pipeline.yaml).

## Releasing

Callers pin `@v1`. The workflow receives registry and deployment credentials, so move `v1`
only through reviewed changes (protect the tag), or pin callers to a commit SHA.

## Testing

[`test/act.sh`](test/act.sh) runs the pipeline with [act](https://github.com/nektos/act)
through the Decidim apps' callers against a fixture app, a local registry, a Harbor API mock
and a local deployment repository, and checks each scenario's outcome: deploy on push, copy
to INT, redeploy, refused feature branch and unknown ref, failing tests, deployment without
lint and test, hotfix deployment, pull request.

```sh
test/act.sh                                    # fixture scenarios
test/act.sh ../decidim/stzh/deployment-strategy \
  '../decidim/stlu/deployment-strategy=bundle exec rails test'   # plus lint and test of real apps
```

`CALLERS=<dir>` points at the caller workflows to test (default: the decidim-zuerich checkout
next to this repository).
