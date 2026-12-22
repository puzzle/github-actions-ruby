#!/usr/bin/env bash
# Runs pipeline.yaml with act (https://github.com/nektos/act) through the callers of the
# Decidim apps, against a fixture app, a local registry, a mock of the Harbor and
# Dependency-Track APIs and a local deployment repository, and checks what each run did.
#
#   test/act.sh                  # all scenarios
#   test/act.sh <app>...         # additionally lint and test real apps (their test-on-pr.yaml)
#
# Needs act, docker, git, python3, jq, rsync. Ports 5000 (registry) and 5001 (API mock).
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
callers="${CALLERS:-$(cd "${root}/../decidim/stzh/deployment-strategy/.github/workflows" 2>/dev/null && pwd)}"
work="$(mktemp -d /tmp/act-pipeline.XXXXXX)"
registry=localhost:5000
failures=0

cleanup() {
  [[ -n "${mock_pid:-}" ]] && kill "${mock_pid}" 2>/dev/null
  docker rm -f act-pipeline-registry > /dev/null 2>&1 || true
}
trap cleanup EXIT

act_in() { # <dir> <event> <event json> [act args...]: act with the shared workflow and checkout mapped to local folders
  local dir="$1" event="$2" payload="$3"
  shift 3
  echo "${payload}" > "${work}/event.json"
  (cd "${dir}" && act "${event}" --eventpath "${work}/event.json" --bind --pull=false \
    --local-repository "puzzle/github-actions-ruby@v1=${root}" \
    --local-repository "actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1=${root}/test/checkout" \
    -P ubuntu-latest=catthehacker/ubuntu:act-24.04 -P ubuntu-24.04=catthehacker/ubuntu:act-24.04 \
    "$@") > "${work}/act.log" 2>&1
}
act_run() { # <event> <event json> [act args...]: act in the fixture app
  local event="$1" payload="$2" status=0
  shift 2
  act_in "${work}/app" "${event}" "${payload}" \
    --container-options "-v ${work}:${work}" \
    --var "TEST_COMMAND=${TEST_COMMAND:-ruby -c app.rb}" \
    --secret REGISTRY_USERNAME=robot --secret REGISTRY_TOKEN=secret --secret REPOSITORY_TOKEN=token \
    --secret DEPENDENCY_TRACK_URL=http://localhost:5001/api/v1/bom --secret DEPENDENCY_TRACK_API_KEY=key \
    "$@" || status=$?
  git -C "${work}/app" checkout --quiet master  # the checkout stand-in may have detached the bound workspace
  return "${status}"
}
dispatch() { # <environment> <ref> <lint_and_test> [act args...]
  local environment="$1" ref="$2" lint_and_test="$3"
  shift 3
  # As on GitHub, the event carries the inputs as strings.
  act_run workflow_dispatch "$(jq -n --arg e "${environment}" --arg r "${ref}" --arg l "${lint_and_test}" \
    '{ref: "refs/heads/master", repository: {default_branch: "master"},
      inputs: {environment: $e, ref: $r, lint_and_test: $l}}')" "$@"
}
deployed() { git -C "${work}/deployments.git" show "main:deployments/fixture-$1/kustomization.yaml" | sed -n 's/ *newTag: //p'; }
in_registry() { curl -fs "http://${registry}/v2/decidim/fixture-$1-rails/manifests/$2" -H 'Accept: application/vnd.oci.image.index.v1+json' -o /dev/null; }
check() { # <description> <command...>
  local description="$1"
  shift
  if "$@"; then
    echo "  ✓ ${description}"
  else
    echo "  ✗ ${description}"
    failures=$((failures + 1))
  fi
}
scenario() { echo; echo "## $1"; }
ran() { grep -q "$1" "${work}/act.log"; }
not_ran() { ! grep -q "⭐ Run Main $1" "${work}/act.log"; }
succeeded() { grep -q '🏁  Job succeeded' "${work}/act.log" && ! grep -q '🏁  Job failed' "${work}/act.log"; }

# Registry, API mock and the deployment repository
docker rm -f act-pipeline-registry > /dev/null 2>&1 || true
docker run -d --name act-pipeline-registry -p 5000:5000 registry:2 > /dev/null
python3 "${root}/test/api_mock.py" "${registry}" "${work}/mock.log" 5001 &
mock_pid=$!
touch "${work}/mock.log"

git init -q --bare --initial-branch=main "${work}/deployments.git"
git clone -q "${work}/deployments.git" "${work}/deployments"
for environment in dev int prod; do
  mkdir -p "${work}/deployments/deployments/fixture-${environment}"
  printf 'images:\n  - name: rails\n    newName: %s/decidim/fixture-%s-rails\n    newTag: initial\n' \
    "${registry}" "${environment}" > "${work}/deployments/deployments/fixture-${environment}/kustomization.yaml"
done
git -C "${work}/deployments" add . && git -C "${work}/deployments" commit -qm init && git -C "${work}/deployments" push -q origin main

# The fixture app, with the callers of the apps, pushed to an origin with master and a feature branch
git init -q --bare --initial-branch=master "${work}/origin.git"
git clone -q "${work}/origin.git" "${work}/app"
cp -R "${root}/test/app/." "${work}/app/"
mkdir -p "${work}/app/.github/workflows"
cp "${callers}/deploy.yaml" "${callers}/test-on-pr.yaml" "${work}/app/.github/workflows/"
# The callers' hardcoded targets become the local registry, API mock and deployment repository.
# The fixture has no database to prepare, and each scenario sets its test command.
# shellcheck disable=SC2016 # ${{ vars.TEST_COMMAND }} is a literal for act
sed -i -e '/test_command:/d' \
  -e 's|^\( *\)setup_command: .*|\1setup_command: "true"\n\1test_command: ${{ vars.TEST_COMMAND }}|' \
  -e "s|^\( *\)image: .*|\1image: ${registry}/decidim/fixture-{environment}-rails\n\1registry_api: http://localhost:5001/api/v2.0|" \
  -e 's|^\( *\)kustomization: .*|\1kustomization: deployments/fixture-{environment}/kustomization.yaml|' \
  -e "s|^\( *\)config_repo: .*|\1config_repo: file://${work}/deployments.git|" "${work}/app/.github/workflows/"*.yaml
git -C "${work}/app" add . && git -C "${work}/app" commit -qm 'Fixture app' && git -C "${work}/app" push -q origin master
git -C "${work}/app" switch -qc feature/x && git -C "${work}/app" commit -q --allow-empty -m 'Feature' \
  && git -C "${work}/app" push -q origin feature/x && git -C "${work}/app" switch -q master
git -C "${work}/app" remote set-url origin https://github.com/puzzle/fixture-app.git  # act derives github.repository from it
sha="$(git -C "${work}/app" rev-parse HEAD)"
feature_sha="$(git -C "${work}/app" rev-parse feature/x)"
echo "Fixture: master ${sha}, feature/x ${feature_sha}; logs in ${work}"

scenario 'Push to master: lint, test, build and deploy to DEV'
act_run push "$(jq -n --arg s "${sha}" \
  '{ref: "refs/heads/master", after: $s, repository: {default_branch: "master"}, head_commit: {message: "Fixture app"}}')" || true
cp "${work}/act.log" "${work}/1-push.log"
check 'run succeeded' succeeded
check 'lint passed' ran '✅  Success - Main bundle exec rubocop --format github'
check 'tests passed' ran '✅  Success - Main Run tests'
check 'image built and pushed' in_registry dev "git-${sha}"
check 'DEV deploys the commit' test "$(deployed dev)" == "git-${sha}"
check 'SBOM uploaded as dev, with the gems' grep -q '^bom fixture-app dev gems=yes$' "${work}/mock.log"

scenario 'Deploy the same commit to INT: copied within Harbor, not rebuilt'
dispatch int '' true || true
cp "${work}/act.log" "${work}/2-int.log"
check 'run succeeded' succeeded
check 'Harbor copied dev to int' grep -q "copy decidim/fixture-dev-rails:git-${sha} -> ${registry}/decidim/fixture-int-rails:git-${sha}: 0" "${work}/mock.log"
check 'not rebuilt' not_ran docker/build-push-action
check 'image is in int' in_registry int "git-${sha}"
check 'INT deploys the commit' test "$(deployed int)" == "git-${sha}"

scenario 'Deploy INT again: image exists, tag unchanged'
commits_before="$(git -C "${work}/deployments.git" rev-list --count main)"
dispatch int "${sha:0:8}" false || true
cp "${work}/act.log" "${work}/3-int-again.log"
check 'run succeeded' succeeded
check 'image found in int' ran "fixture-int-rails:git-${sha} already exists"
check 'lint and test skipped' bash -c "! grep -q '⭐ Run Main bundle exec rubocop' '${work}/act.log' && ! grep -q '⭐ Run Main Run tests' '${work}/act.log'"
check 'no new deployment commit' test "$(git -C "${work}/deployments.git" rev-list --count main)" == "${commits_before}"

scenario 'Deploy a feature branch to PROD: refused'
dispatch prod feature/x true || true
cp "${work}/act.log" "${work}/4-prod-feature.log"
check 'guard refused' ran "prod is only deployed from master or a hotfix/\* branch; ${feature_sha} is on neither"
check 'nothing built or copied' bash -c "! grep -q 'fixture-prod' '${work}/mock.log' && ! grep -q '⭐ Run Main docker/' '${work}/act.log'"
check 'PROD unchanged' test "$(deployed prod)" == 'initial'

scenario 'Deploy an unknown ref: refused'
dispatch dev does-not-exist true || true
check 'guard refused' ran 'does-not-exist is neither a commit, a tag nor a branch'

scenario 'Deploy to PROD with failing tests: image copied, tag not written'
TEST_COMMAND='exit 1' dispatch prod master true || true
cp "${work}/act.log" "${work}/5-prod-failing-tests.log"
check 'tests failed' ran '❌  Failure - Main Run tests'
check 'tag not written' not_ran 'Write the image tag'
check 'no SBOM uploaded' not_ran 'Upload the SBOM'
check 'PROD unchanged' test "$(deployed prod)" == 'initial'

scenario 'Deploy to PROD without lint and test: tag written'
TEST_COMMAND='exit 1' dispatch prod master false || true
cp "${work}/act.log" "${work}/6-prod.log"
check 'run succeeded' succeeded
check 'PROD deploys the commit' test "$(deployed prod)" == "git-${sha}"
check 'SBOM uploaded as prod' grep -q '^bom fixture-app prod gems=yes$' "${work}/mock.log"
check 'hotfix hint in summary' ran "git switch -c hotfix/<name> ${sha}"

scenario 'Deploy a hotfix branch to PROD: that commit is linted, tested, built and deployed'
git -C "${work}/app" switch -qc hotfix/y "${sha}" && git -C "${work}/app" commit -q --allow-empty -m 'Hotfix' \
  && git -C "${work}/app" update-ref refs/remotes/origin/hotfix/y hotfix/y && git -C "${work}/app" switch -q master
hotfix_sha="$(git -C "${work}/app" rev-parse hotfix/y)"
dispatch prod hotfix/y true || true
cp "${work}/act.log" "${work}/7-prod-hotfix.log"
check 'run succeeded' succeeded
check 'lint and tests checked out the hotfix' bash -c "grep -q '/lint *\].*checked out ${hotfix_sha}' '${work}/act.log' && grep -q '/test *\].*checked out ${hotfix_sha}' '${work}/act.log'"
check 'image of the hotfix built' in_registry prod "git-${hotfix_sha}"
check 'image labelled with the hotfix commit' bash -c "docker run --rm --network host gcr.io/go-containerregistry/crane config ${registry}/decidim/fixture-prod-rails:git-${hotfix_sha} | grep -q '\"org.opencontainers.image.revision\":\"${hotfix_sha}\"'"
check 'image built with the hotfix ref' bash -c "docker run --rm --network host gcr.io/go-containerregistry/crane config ${registry}/decidim/fixture-prod-rails:git-${hotfix_sha} | grep -q '\"build.ref\":\"hotfix/y\"'"
check 'PROD deploys the hotfix' test "$(deployed prod)" == "git-${hotfix_sha}"

with_tag() { # <tag> <dispatch args...>: dispatch with the caller's image_tag set
  local tag="$1"
  shift
  sed -i "s|^\( *\)image: .*|&\n\1image_tag: ${tag}|" "${work}/app/.github/workflows/deploy.yaml"
  dispatch "$@" || true
  git -C "${work}/app" checkout --quiet -- .github
}

scenario 'Deploy with a version as image tag: built and deployed under that tag'
with_tag 1.0.0 dev master false
cp "${work}/act.log" "${work}/8-version.log"
check 'run succeeded' succeeded
check 'image built as 1.0.0' in_registry dev 1.0.0
check 'DEV deploys 1.0.0' test "$(deployed dev)" == '1.0.0'

scenario 'Deploy the version to INT: same commit, copied'
with_tag 1.0.0 int master false
check 'run succeeded' succeeded
check 'Harbor copied 1.0.0' grep -q "copy decidim/fixture-dev-rails:1.0.0 -> ${registry}/decidim/fixture-int-rails:1.0.0: 0" "${work}/mock.log"
check 'INT deploys 1.0.0' test "$(deployed int)" == '1.0.0'

scenario 'Deploy another commit with the same version: refused'
with_tag 1.0.0 dev hotfix/y false
cp "${work}/act.log" "${work}/8-version-reused.log"
check 'refused' ran "fixture-dev-rails:1.0.0 exists but was built from ${sha}, not ${hotfix_sha}"
check 'nothing built' not_ran docker/build-push-action
check 'tag not written' not_ran 'Write the image tag'

scenario 'Deploy while the deployment repository rejects the first push: retried'
cat > "${work}/deployments.git/hooks/pre-receive" <<EOF
#!/bin/sh
[ -e "${work}/reject-push-once" ] && rm "${work}/reject-push-once" && echo 'rejected once' && exit 1
exit 0
EOF
chmod +x "${work}/deployments.git/hooks/pre-receive"
touch "${work}/reject-push-once"
dispatch dev hotfix/y false || true
cp "${work}/act.log" "${work}/9-push-retry.log"
check 'run succeeded' succeeded
check 'first push rejected' test ! -e "${work}/reject-push-once"
check 'push retried' ran 'Push rejected, retrying.'
check 'DEV deploys the hotfix' test "$(deployed dev)" == "git-${hotfix_sha}"

scenario 'Pull request: only lint and test'
act_run pull_request "$(jq -n '{pull_request: {head: {ref: "feature/x"}, base: {ref: "master"}}, repository: {default_branch: "master"}}')" \
  --workflows .github/workflows/test-on-pr.yaml || true
cp "${work}/act.log" "${work}/10-pr.log"
check 'run succeeded' succeeded
check 'lint passed' ran '✅  Success - Main bundle exec rubocop --format github'
check 'tests passed' ran '✅  Success - Main Run tests'
check 'nothing built or deployed' bash -c "! grep -q '⭐ Run Main Determine' '${work}/act.log' && ! grep -q '⭐ Run Main docker/' '${work}/act.log'"
check 'no SBOM uploaded' not_ran 'Upload the SBOM'

for app in "$@"; do
  name="$(basename "$(dirname "${app}")")"
  scenario "Real app ${app}: lint and test (test-on-pr.yaml)"
  copy="${work}/real-${name}"
  rsync -a --exclude .bundle --exclude vendor/bundle --exclude node_modules --exclude tmp --exclude log --exclude public/packs "${app}/" "${copy}/"
  act_in "${copy}" pull_request '{"pull_request": {"head": {"ref": "x"}, "base": {"ref": "master"}}, "repository": {"default_branch": "master"}}' \
    --workflows .github/workflows/test-on-pr.yaml || true
  cp "${work}/act.log" "${work}/app-${name}.log"
  check 'lint passed' ran '✅  Success - Main bundle exec rubocop --format github'
  check 'tests passed' ran '✅  Success - Main Run tests'
done

echo
if ((failures)); then
  echo "${failures} check(s) failed, logs in ${work}"
  exit 1
fi
# act ran as root in the bound workspace, so its files can only be removed as root.
docker run --rm -v "$(dirname "${work}"):/work" busybox rm -rf "/work/$(basename "${work}")"
echo "All checks passed."
