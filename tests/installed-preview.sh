#!/usr/bin/env bash
# Only on a fresh, disposable GitHub-hosted VM. Replaces system services.
set -Eeuo pipefail
root=/opt/gp-cloud
[[ $EUID == 0 && ! -e $root && -d /home/runner ]] || exit 2
./scripts/gp-cloud-install
token=$(openssl rand -hex 32)
echo "::add-mask::$token"
secret=$(openssl rand -hex 32)
echo "::add-mask::$secret"
cat >> "$root/config/gp-cloud.env" <<EOF
GP_CLOUD_API_TOKEN=$token
GP_CLOUD_GITHUB_WEBHOOK_SECRET=$secret
GP_CLOUD_ALLOWED_REPOS=example/smoke
GP_CLOUD_HEALTH_TIMEOUT_SECONDS=6
GP_CLOUD_STARTUP_TIMEOUT_SECONDS=6
EOF
api=http://127.0.0.1:8787
restart_control() {
  systemctl restart gp-cloud
  curl -fsS --retry 10 --retry-connrefused --retry-delay 1 "$api/healthz"
}
restart_control

# Use the normal HTTPS routes with a local certificate instead of contacting ACME.
cert=/etc/caddy/test.crt
openssl req -x509 -nodes -newkey rsa:2048 -days 30 -subj /CN=preview.example.com \
  -addext 'subjectAltName=DNS:*.preview.example.com' -out "$cert" -keyout /etc/caddy/test.key
chown root:caddy /etc/caddy/test.key
chmod 640 /etc/caddy/test.key
sed -i '/tls {/,/^[[:space:]]*}$/c\  tls /etc/caddy/test.crt /etc/caddy/test.key' caddy/Caddyfile
sed -i 's/^GP_CLOUD_COOKIE_SECURE=.*/GP_CLOUD_COOKIE_SECURE=true/' "$root/config/gp-cloud.env"
sed -i 's/^GP_CLOUD_CADDY_ACME_EMAIL=.*/GP_CLOUD_CADDY_ACME_EMAIL=test@example.com/;s/^GP_CLOUD_DNS_CREDENTIAL=.*/GP_CLOUD_DNS_CREDENTIAL=unused/' "$root/config/caddy.env"
./scripts/gp-cloud-install --enable-public-edge

# Git rewrites only this fixture URL inside the control unit.
repo=$root/data/fixture
git init -q "$repo"
fixture() {
  cp "fixtures/$1/Dockerfile" "$repo/Dockerfile"
  sed -i "s/smoke ok/smoke $2/" "$repo/Dockerfile"
  git -C "$repo" add Dockerfile
  git -C "$repo" -c user.name=Test -c user.email=test@example.org commit -qm "$2"
  git -C "$repo" rev-parse HEAD
}
first=$(fixture smoke-app one)
bad=$(fixture failing-health-app bad)
last=$(fixture smoke-app two)
git config --file "$root/data/test.gitconfig" "url.file://$repo.insteadOf" https://github.com/example/smoke.git
mkdir -p /etc/systemd/system/gp-cloud.service.d
printf '[Service]\nEnvironment=GIT_CONFIG_GLOBAL=%s/data/test.gitconfig\n' "$root" >/etc/systemd/system/gp-cloud.service.d/test.conf
systemctl daemon-reload
restart_control
export SSL_CERT_FILE=$cert CURL_CA_BUNDLE=$cert
./scripts/gp-cloud-tls-smoke preview.example.com --resolve 127.0.0.1

request() {
  curl -fsS --max-time 10 -H "Authorization: Bearer $token" "$api/v1/deployments$1" "${@:2}"
}
wait_for() {
  local record
  for _ in {1..180}; do
    record=$(request "/$1")
    if [[ $(jq -r .state <<<"$record") == "$2" ]]; then
      echo "$1 reached $2"
      return
    fi
    if [[ $(jq -r .state <<<"$record") == FAILED ]]; then break; fi
    sleep 1
  done
  request "/$1/logs" | jq -r .logs
  exit 1
}
deploy() {
  local result
  result=$(request "" --json "{\"repo_url\":\"https://github.com/example/smoke.git\",\"sha\":\"$1\",\"project\":\"smoke\"}")
  id=$(jq -er .id <<<"$result")
  slug=$(jq -er .runtime_slug <<<"$result")
  wait_for "$id" "$2"
  request "/$id" | jq -e --arg sha "$1" '.checked_out_sha == $sha'
}
removed() {
  for _ in {1..30}; do
    [[ -d "$root/deployments/$1" ]] || break
    sleep 1
  done
  [[ ! -d "$root/deployments/$1" ]]
  [[ -z $(docker ps -aq --filter "name=^/gp-cloud-$1$") ]]
  [[ -z $(docker network ls -q --filter "name=^gp-cloud-$1$") ]]
  [[ -z $(docker image ls -q "gp-cloud/$1") ]]
}
preview() {
  curl -sS --resolve "$host:443:127.0.0.1" "$url/" "$@"
}
deploy "$first" RUNNING
old=$id
original=$slug
url=$(request "/$id" | jq -er .preview_url)
host=${url#https://}
[[ $(preview -f) == 'gp-cloud smoke one' ]]
deploy "$bad" FAILED
request "/$id/logs" | jq -e '.logs | contains("health check failed")'
removed "$slug"
request "/$old" | jq -e '.current and .state == "RUNNING"'
[[ $(preview -f) == 'gp-cloud smoke one' ]]
deploy "$last" RUNNING
wait_for "$old" SUPERSEDED
removed "$original"
[[ $(preview -f) == 'gp-cloud smoke two' ]]
restart_control
request "/$id" | jq -e --arg url "$url" '.current and .preview_url == $url'
[[ $(preview -f) == 'gp-cloud smoke two' ]]
request "/$id/stop" --json '{}' >/dev/null
wait_for "$id" STOPPED
removed "$slug"
[[ $(preview -o /dev/null -w '%{http_code}') == 404 ]]
# Inline head data keeps the signed event test independent of GitHub's API.
webhook() {
  local digest
  digest=$(printf '%s' "$2" | openssl dgst -sha256 -hmac "$secret" -binary | od -An -v -tx1 | tr -d ' \n')
  curl -sS --resolve webhook.preview.example.com:443:127.0.0.1 \
    -H "X-GitHub-Event: $1" -H "X-GitHub-Delivery: test-$1" \
    -H "X-Hub-Signature-256: sha256=$digest" --json "$2" \
    https://webhook.preview.example.com/webhooks/github "${@:3}"
}
comment=$(jq -cn --arg sha "$first" '{
  repository:{full_name:"example/smoke"}, action:"created",
  comment:{body:"/deploy",author_association:"OWNER"},
  issue:{number:7,pull_request:{head:{sha:$sha}}}
}')
result=$(webhook issue_comment "$comment" -f)
id=$(jq -er .id <<<"$result")
slug=$(jq -er .runtime_slug <<<"$result")
[[ $(webhook issue_comment "$comment" -o /dev/null -w '%{http_code}') == 409 ]]
wait_for "$id" RUNNING
url=$(request "/$id" | jq -er .preview_url)
host=${url#https://}
[[ $(preview -f) == 'gp-cloud smoke one' ]]
webhook pull_request '{"repository":{"full_name":"example/smoke"},"action":"closed","pull_request":{"number":7}}' -f
wait_for "$id" STOPPED
removed "$slug"
[[ $(preview -o /dev/null -w '%{http_code}') == 404 ]]
echo 'Preview lifecycle passed'
