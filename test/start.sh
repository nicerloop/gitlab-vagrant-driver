#!/bin/sh
set -e

# check dependencies
command -v docker >/dev/null 2>&1 || { echo >&2 "docker is required but not installed. Aborting."; exit 1; }
docker info >/dev/null 2>&1 || { echo >&2 "docker service is not running. Aborting."; exit 1; }
command -v docker-compose >/dev/null 2>&1 || { echo >&2 "docker-compose is required but not installed. Aborting."; exit 1; }
command -v gitlab-runner >/dev/null 2>&1 || { echo >&2 "gitlab-runner is required but not installed. Aborting."; exit 1; }
command -v playwright-cli >/dev/null 2>&1 || { echo >&2 "playwright-cli is required but not installed. Aborting."; exit 1; }
test -d /Applications/Google\ Chrome.app || { echo >&2 "Google Chrome is required but not installed. Aborting."; exit 1; }

# move to script folder
cd "$(dirname "$0")"

# load shared variables
. ".env"

# dns registration
grep -q "${GITLAB_HOST}" /etc/hosts || (
	echo "elevate to add ${GITLAB_HOST} to /etc/hosts"
	sudo sh -c "echo 127.0.0.1 ${GITLAB_HOST} >> /etc/hosts"
)

# start gitlab
docker compose up -d

# server URL
GITLAB_URL="http://${GITLAB_HOST}:${GITLAB_PORT}"

# wait for gitlab
start_time=$(date +%s)
while [ "$(curl -s -L -o /dev/null -w '%{http_code}' ${GITLAB_URL})" != "200" ]; do
  printf '.'
  sleep 5
done
printf '\n'
total_time=$(( $(date +%s) - start_time ))

echo "${GITLAB_URL} ready after ${total_time} seconds"
echo "user: root"
echo "password: ${GITLAB_ROOT_PASSWORD}"
browser () {
  playwright-cli -s $GITLAB_BROWSER_SESSION "$@" >/dev/null
}
browser open --headed "${GITLAB_URL}/users/sign_in"
browser fill 'input[name="user[login]"]' "root"
browser fill 'input[name="user[password]"]' "${GITLAB_ROOT_PASSWORD}"
browser click "getByRole('button', { name: 'Sign In' })"
echo "logged in with temporary Playwright session"
browser goto "${GITLAB_URL}"
browser tab-new "http://${GITLAB_HOST}:${SEAWEEDFS_ADMIN_PORT}"

# get host machine architecture

arch=$(uname -m)
case "$arch" in
x86_64) arch="amd64";;
aarch64) arch="arm64";;
esac

# prepare Vagrantfile templates to inject dns resolution
cp -v ../share/templates/Vagrantfile.vbox.win.erb .
patch -p 2 < Vagrantfile.vbox.win.erb.patch
cp -v ../share/templates/Vagrantfile.tart.mac.erb .
patch -p 2 < Vagrantfile.tart.mac.erb.patch

# prepare gitlab-runner-config-template to inject cache configuration
cp -v ../share/templates/gitlab-runner-config-template.toml .
patch -p 2 < gitlab-runner-config-template.toml.patch

# register gitlab-runner

if ! (vagrant box list | grep -q 'bento/windows-11'); then
	echo "bento/windows-11 box not installed. Installing..."
	./build-bento.sh
fi

gitlab-runner register \
	--config "$(pwd)/gitlab-runner/config.toml" \
	--non-interactive \
	--url "${GITLAB_URL}" \
	--registration-token "${GITLAB_RUNNER_REGISTRATION_TOKEN}" \
	--tag-list windows,windows-$arch,windows-$arch-vagrant-virtualbox \
	--description "Windows Vagrant VirtualBox" \
	--builds-dir "builds" \
	--cache-dir "cache" \
	--executor "custom" \
	--custom-config-args "config" \
	--custom-config-args "image=bento/windows-11" \
	--custom-config-args "provider=virtualbox" \
	--custom-config-args "template=$(pwd)/Vagrantfile.vbox.win.erb" \
	--template-config "$(pwd)/gitlab-runner-config-template.toml"

browser tab-new "${GITLAB_URL}/admin/runners/1"

if ! (vagrant plugin list | grep -q 'vagrant-tart'); then
	echo "vagrant-tart plugin not installed. Installing..."
	./build-vagrant-tart.sh
fi

gitlab-runner register \
	--config "$(pwd)/gitlab-runner/config.toml" \
	--non-interactive \
	--url "${GITLAB_URL}" \
	--registration-token "${GITLAB_RUNNER_REGISTRATION_TOKEN}" \
	--tag-list macos,macos-$arch,macos-$arch-vagrant-tart \
	--description "macOS Vagrant Tart" \
	--limit 2 \
	--builds-dir "/Users/admin/builds" \
	--cache-dir "/Users/admin/cache" \
	--executor "custom" \
	--custom-config-args "config" \
	--custom-config-args "image=ghcr.io/cirruslabs/macos-golden-gate-base:latest" \
	--custom-config-args "provider=tart" \
	--custom-config-args "template=$(pwd)/Vagrantfile.tart.mac.erb" \
	--template-config "$(pwd)/gitlab-runner-config-template.toml"

browser tab-new "${GITLAB_URL}/admin/runners/2"

sed -i '' 's/^concurrent = .*/concurrent = 4/' "$(pwd)/gitlab-runner/config.toml"

# run gitlab runner

PATH=$(pwd)/../bin:$PATH gitlab-runner run \
	--config ./gitlab-runner/config.toml &
echo $! > ./gitlab-runner/.pid

# https://docs.gitlab.com/user/profile/personal_access_tokens/#create-a-personal-access-token-programmatically
docker compose exec gitlab \
	gitlab-rails runner " \
		user = User.find_by(username: 'root'); \
		token = user.personal_access_tokens.create(name: 'Automation Token', scopes: [:api], expires_at: 1.year.from_now); \
		token.set_token('${GITLAB_ROOT_TOKEN}'); \
		token.save!; \
		puts token.token \
	"

# create test-project
curl --request POST \
  --header "PRIVATE-TOKEN: ${GITLAB_ROOT_TOKEN}" \
  --header "Content-Type: application/json" \
  --data '{"name": "Test Project", "path": "test-project", "description": "Project description", "visibility": "public"}' \
  --url "${GITLAB_URL}/api/v4/projects"

browser tab-new "${GITLAB_URL}/root/test-project"
sleep 5 && browser reload

# clone test-project
git clone http://root:${GITLAB_ROOT_TOKEN}@${GITLAB_HOST}:${GITLAB_PORT}/root/test-project

# add pipeline
(
	cd test-project
	git config --local user.name "Test User"
	git config --local user.email "test.user@localhost"
	cat > .gitlab-ci.yml <<EOF
stages:
  - cache_write
  - cache_read

cache_write_windows:
  stage: cache_write
  tags:
    - windows
  cache:
    key: "cache-windows"
    paths:
      - cache/
    policy: pull-push
  script: |
      New-Item -ItemType Directory -Force cache
      Set-Content cache\test.txt "GitLab Windows Cache OK"
      Write-Host "Cache file created."
  artifacts:
    paths:
      - cache/test.txt
    expire_in: 1 week

cache_read_windows:
  stage: cache_read
  tags:
    - windows
  cache:
    key: "cache-windows"
    paths:
      - cache/
    policy: pull
  script: |
      if (Test-Path "cache\test.txt") {
        Write-Host "SUCCESS: Cache restored."
        Get-Content cache\test.txt
      } else {
        Write-Error "FAILURE: Cache not restored."
        exit 1
      }
  artifacts:
    paths:
      - cache/test.txt
    expire_in: 1 week

cache_write_macos:
  stage: cache_write
  tags:
    - macos
  cache:
    key: "cache-macos"
    paths:
      - cache/
    policy: pull-push
  script: |
      mkdir -p cache
      echo "GitLab macOS Cache OK" > cache/test.txt
      echo "Cache file created."
  artifacts:
    paths:
      - cache/test.txt
    expire_in: 1 week

cache_read_macos:
  stage: cache_read
  tags:
    - macos
  cache:
    key: "cache-macos"
    paths:
      - cache/
    policy: pull
  script: |
      if [ -f "cache/test.txt" ]; then
        echo "SUCCESS: Cache restored."
        cat cache/test.txt
      else
        echo "FAILURE: Cache not restored." >&2
        exit 1
      fi
  artifacts:
    paths:
      - cache/test.txt
    expire_in: 1 week
EOF
	git add .
	git commit -m "add pipeline"
	git push
)

for job in 1 2 3 4; do
	browser tab-new "${GITLAB_URL}/root/test-project/-/jobs/$job"
	sleep 5 && browser reload
done
browser tab-new "${GITLAB_URL}/root/test-project/-/pipelines/1"
