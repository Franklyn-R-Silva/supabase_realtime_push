#!/usr/bin/env bash
# The web end-to-end test: SQL sends, pg_net posts to the realtime-push-web
# Edge Function, which pushes through the browser's push service, and the
# service worker shows the notification; a delete removes it. Needs
# `supabase start` run from the repository root, Node, Python 3 and Google
# Chrome (CONTRIBUTING). web_e2e.mjs drives the browser and writes the checks.
set -euo pipefail

cd "$(dirname "$0")/.."
eval "$(supabase status -o env)"
email=web-e2e@example.com
password=e2e-password
summary=${GITHUB_STEP_SUMMARY:-/dev/null}
tmp=$(mktemp -d)
serve_pid=''
http_pid=''

sql() { psql "$DB_URL" -X -q -A -t -v ON_ERROR_STOP=1 -c "$1"; }

# Kills what this script started. On a failure, what the push went through:
# pg_net's last answers and the function's log.
trap 'code=$?
  kill $serve_pid $http_pid 2>/dev/null || true
  if [ "$code" != 0 ]; then
    sql "select status_code, error_msg, left(content, 200) from net._http_response order by id desc limit 5" || true
    tail -n 50 "$tmp/functions.log" || true
  fi' EXIT

(cd integration_test && npm ci --no-audit --no-fund)

# A VAPID key pair for this run, base64url as README "Web" makes them.
node -e '
  const { publicKey, privateKey } = require("node:crypto").generateKeyPairSync("ec", { namedCurve: "prime256v1" });
  const { x, y } = publicKey.export({ format: "jwk" });
  const point = Buffer.concat([Buffer.from([4]), Buffer.from(x, "base64url"), Buffer.from(y, "base64url")]);
  console.log(`VAPID_PUBLIC_KEY=${point.toString("base64url")}`);
  console.log(`VAPID_PRIVATE_KEY=${privateKey.export({ format: "jwk" }).d}`);
' >"$tmp/functions.env"
public_key=$(sed -n 's/^VAPID_PUBLIC_KEY=//p' "$tmp/functions.env")
secret=$(openssl rand -hex 32)
printf 'REALTIME_PUSH_SECRET=%s\nVAPID_SUBJECT=mailto:e2e@example.com\n' "$secret" >>"$tmp/functions.env"

# From the repository root, where supabase/functions is.
(cd .. && exec supabase functions serve --no-verify-jwt --env-file "$tmp/functions.env") >"$tmp/functions.log" 2>&1 &
serve_pid=$!

sql 'create extension if not exists pg_net'
sql "$(<../supabase/realtime_push.sql)"
# pg_net posts from the database's container, which reaches the gateway as kong.
sql "insert into public.realtime_push_web_config (url, secret)
     values ('http://kong:8000/functions/v1/realtime-push-web', '$secret')
     on conflict (id) do update set url = excluded.url, secret = excluded.secret"
sql "delete from auth.users where email = '$email'"
uid=$(curl -fsS "$API_URL/auth/v1/admin/users" \
  -H "apikey: $SERVICE_ROLE_KEY" -H "Authorization: Bearer $SERVICE_ROLE_KEY" \
  -H 'Content-Type: application/json' \
  -d "{\"email\": \"$email\", \"password\": \"$password\", \"email_confirm\": true}" |
  jq -r .id)

# The page: web_e2e.dart as a web app. The example has no web/ folder, so this
# adds the template's, which example/.gitignore leaves out; --empty adds no test.
flutter create --empty --platforms=web --project-name supabase_realtime_push_example . >/dev/null
flutter build web -t integration_test/web_e2e.dart \
  --dart-define=SUPABASE_URL="$API_URL" \
  --dart-define=SUPABASE_PUBLISHABLE_KEY="$PUBLISHABLE_KEY" \
  --dart-define=WEB_PUSH_PUBLIC_KEY="$public_key" \
  --dart-define=E2E_EMAIL="$email" --dart-define=E2E_PASSWORD="$password"
python3 -m http.server 8080 --bind 127.0.0.1 -d build/web >/dev/null 2>&1 &
http_pid=$!

# The function answers 403 without the secret once it is served.
until [ "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$API_URL/functions/v1/realtime-push-web")" = 403 ]; do
  if ((SECONDS > 600)); then
    echo 'realtime-push-web not served' >&2
    exit 1
  fi
  sleep 1
done

printf '### End-to-end, web, %s\n\n%s\n\n| Check | Result | Time |\n|---|---|---|\n' \
  "$(google-chrome --version)" \
  'Times run from the page load, or from the SQL statement, to the notification, polled each second.' >>"$summary"
DB_URL=$DB_URL E2E_UID=$uid E2E_PAGE=http://127.0.0.1:8080/ node integration_test/web_e2e.mjs
