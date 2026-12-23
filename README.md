# github-actions-ruby

Reusable GitHub Actions workflow for Ruby/Rails applications deployed with ArgoCD:
[`pipeline.yaml`](.github/workflows/pipeline.yaml) lints and tests a commit and, given an
environment, deploys it:

1. **target**: resolves the commit (`ref`: commit, tag or branch). Guarded environments
   (`int prod`) only take commits from the default branch or a `hotfix/*` branch.
2. **lint** (`bundle exec rubocop`, the app's locked version) and **test** (PostGIS service),
   unless `lint_and_test` is false.
3. **build**: if any environment's image already has the tag (`image_tag`, e.g. a version;
   default `git-<sha>`), Harbor copies it server-side (seconds, no layers
   transferred); otherwise the image is built and pushed. A tag must therefore name one
   commit's image: a reused tag is never rebuilt.
4. **update_tag**: writes that tag into the environment's kustomization in the deployment
   repository, only if build, lint and test passed. That tag is the only record of what an
   environment runs; hotfix branches start from the PROD tag's commit.
5. **sbom**: after the tag is written, uploads a CycloneDX SBOM of the commit to
   Dependency-Track as project `sbom_project` (default: the repository name), version
   `<environment>`, unless `sbom` is false.

Without an environment (pull requests) only lint and test run.

## Usage

An app calls the workflow from two files; decidim-zuerich's are the reference:

- [`deploy.yaml`](https://github.com/puzzle/decidim-zuerich/blob/master/.github/workflows/deploy.yaml):
  a push to master deploys DEV; INT and PROD are deployed by hand.
- [`test-on-pr.yaml`](https://github.com/puzzle/decidim-zuerich/blob/master/.github/workflows/test-on-pr.yaml):
  lint and test on pull requests.

Pass secrets by name: `secrets: inherit` does not cross organizations.

The Decidim apps ([decidim-zuerich](https://github.com/puzzle/decidim-zuerich),
[decidim-ocl](https://github.com/stadtluzern/decidim-ocl)) use the same callers; they differ
only in the app name in `image` and `kustomization`, and decidim-ocl sets
`test_command: bundle exec rails test` (default `bundle exec rspec`) and
`sbom_project: decidim-luzern` (its existing Dependency-Track project). Repository secrets:

| Secret | |
| --- | --- |
| `REGISTRY_USERNAME`, `REGISTRY_TOKEN` | Harbor robot with push and **Artifact: Create** (for the copy) |
| `REPOSITORY_TOKEN` | write access to the deployment repository (`config_repo`) |
| `DEPENDENCY_TRACK_URL` | BOM upload endpoint, `https://<dependency-track>/api/v1/bom` |
| `DEPENDENCY_TRACK_API_KEY` | API key with BOM upload and project creation |

All inputs, with defaults, are documented in [`pipeline.yaml`](.github/workflows/pipeline.yaml).

## Releasing

Callers pin `@v1`. The workflow receives registry and deployment credentials, so the
[ruleset "Release tags"](https://github.com/puzzle/github-actions-ruby/rules/30235849) blocks
moving and deleting `v*` tags for everyone, admins included. To move `v1` to `main`, after
`test/act.sh` passed:

```sh
rules=repos/puzzle/github-actions-ruby/rulesets/30235849
gh api -X PUT "${rules}" -f enforcement=disabled
git tag -fa v1 -m v1 main && git push --force origin v1
gh api -X PUT "${rules}" -f enforcement=active
```

## Testing

[`test/act.sh`](test/act.sh) runs the pipeline with [act](https://github.com/nektos/act)
through the Decidim apps' callers against a fixture app, a local registry, a mock of the
Harbor and Dependency-Track APIs and a local deployment repository, and checks each scenario's
outcome: deploy on push (with SBOM upload), copy to INT, redeploy, refused feature branch and
unknown ref, failing tests, deployment without lint and test, hotfix deployment, pull request.

```sh
test/act.sh                                    # fixture scenarios
test/act.sh ../decidim/stzh/deployment-strategy \
  ../decidim/stlu/deployment-strategy          # plus lint and test of real apps
```

`CALLERS=<dir>` points at the caller workflows to test (default: the decidim-zuerich checkout
next to this repository). Their `image`, `kustomization` and `config_repo` are rewritten to the
local registry and deployment repository.
