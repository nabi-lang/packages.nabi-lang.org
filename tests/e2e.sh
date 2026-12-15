#!/usr/bin/env bash
# End-to-end test of `nabi run -- serve`: a temp index (bare remote +
# checkout), a fake GitHub (tests/fake-github), logins through the OAuth
# callback, publish tokens, trusted publishing with the fake's OIDC
# tokens, the API, and the commits pushed to the index.
#
#   tests/e2e.sh            (needs nabi, nabic, git, curl on PATH)
#
# Everything lives in a temp directory, removed at the end.
set -euo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/packages-e2e.XXXXXX")
pids=()
cleanup() {
    for p in "${pids[@]}"; do kill "$p" 2>/dev/null || true; done
    # A site rebuild the server started may still be writing.
    rm -rf "$T" 2>/dev/null || { sleep 1; rm -rf "$T"; }
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; echo "--- server log" >&2; tail -30 "$T/server.log" >&2 || true; exit 1; }
ok() { echo "ok: $*"; }
# has [grep args..]: grep -q at the end of a pipe. grep -q quits at the
# first match and kills the command before it, which pipefail then counts
# as a failure; this reads to the end.
has() { grep "$@" >/dev/null; }

(cd "$repo" && nabi build >/dev/null)
(cd "$repo/tests/fake-github" && nabi build >/dev/null)
bin="$repo/target/debug/packages_nabi_lang_org"

gh_port=$((20000 + RANDOM % 5000))
port=$((25000 + RANDOM % 5000))
base="http://127.0.0.1:$port"

# The index: a bare remote and the server's checkout of it.
git init -q --bare "$T/remote.git"
git clone -q "$T/remote.git" "$T/index" 2>/dev/null
git -C "$T/index" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
git -C "$T/index" push -q -u origin HEAD 2>/dev/null

# A site directory: the generator's inputs, output in $T/site/public.
mkdir -p "$T/site"
cp -R "$repo/static" "$repo/pages" "$T/site/"
mkdir -p "$T/site/og"
cp -R "$repo/og/render.ts" "$repo/og/home.html" "$repo/og/package.html" "$repo/og/fonts" "$T/site/og/"
mkdir -p "$T/site/web/assets"
cp -R "$repo/web/assets/fonts" "$T/site/web/assets/"
sed -e 's|^ *out: .*|    out: "public",|' "$repo/site.nabion" > "$T/site/site.nabion"

cat > "$T/trusted.nabion" <<'EOF'
// as infra writes it
[
    TrustedPublisher { package: "seeded", repository: "acme/seeded", owner_id: 4242, workflow: "publish.yml" },
]
EOF

"$repo/tests/fake-github/target/debug/fake_github" "127.0.0.1:$gh_port" test-secret &
pids+=($!)
# A source host that takes connections and never answers.
slow_port=$((30000 + RANDOM % 5000))
if command -v python3 >/dev/null; then
    python3 -c 'import socket, sys, time
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("127.0.0.1", int(sys.argv[1]))); s.listen(16)
held = []
while True: held.append(s.accept()[0])' "$slow_port" &
    pids+=($!)
fi

# Docs are made by the toolchain under test (its own bin/nabi, not the
# proxy), in the sandbox where bwrap can make one, else with none.
doc_nabi=${PACKAGES_E2E_DOC_NABI:-}
if [ -z "$doc_nabi" ]; then
    v=$(cd "$T" && nabi --version | sed -n 's/^nabi \([^ ]*\).*/\1/p')
    for f in "${NABI_HOME:-$HOME/.nabi}"/toolchains/"$v"-*/bin/nabi; do [ -x "$f" ] && doc_nabi=$f; done
fi
[ -n "$doc_nabi" ] || fail "no toolchain nabi to make docs with; set PACKAGES_E2E_DOC_NABI to a toolchain's bin/nabi"
doc_wrap=none
if [ "$(uname -s)" = Linux ] && "$repo/scripts/sandbox.sh" --check 2>/dev/null; then doc_wrap="$repo/scripts/sandbox.sh"; fi
echo "docs: $doc_nabi, sandbox: $doc_wrap"

# Settings that change between restarts.
extra_env=(PACKAGES_REQUIRE_2FA=1)
# The image proxy's key, and img.invalid pointed at the fake (curl's own
# config: only the operator's can make a .invalid name reach anything).
img_key=$(printf 'k%.0s' $(seq 40))
mkdir -p "$T/curl"
echo "connect-to = img.invalid:80:127.0.0.1:$gh_port" > "$T/curl/.curlrc"
start_server() {
    (cd "$T/site" && exec env \
        PACKAGES_URL="https://packages.test" \
        PACKAGES_ADDR="127.0.0.1:$port" \
        GITHUB_CLIENT_ID="test-client" \
        GITHUB_CLIENT_SECRET="test-secret" \
        PACKAGES_ADMINS="$1" \
        PACKAGES_DATA="$T/data" \
        PACKAGES_INDEX="$T/index" \
        GITHUB_OAUTH_URL="http://127.0.0.1:$gh_port" \
        GITHUB_API_URL="http://127.0.0.1:$gh_port" \
        GITHUB_OIDC_ISSUER="http://127.0.0.1:$gh_port/oidc" \
        PACKAGES_TRUSTED="$T/trusted.nabion" \
        GIT_ALLOW_PROTOCOL=https:file:http \
        PACKAGES_RATE_LIMIT=1000 \
        PACKAGES_IMG_KEY="$img_key" \
        CURL_HOME="$T/curl" \
        PACKAGES_OFFICIAL_ORG=5151 \
        PACKAGES_MAIL_FROM="Nabi packages <noreply@packages.test>" \
        PACKAGES_SES_REGION=us-east-1 \
        PACKAGES_SES_URL="http://127.0.0.1:$gh_port" \
        AWS_EC2_METADATA_SERVICE_ENDPOINT="http://127.0.0.1:$gh_port" \
        PACKAGES_DOC_NABI="$doc_nabi" \
        PACKAGES_DOC_WRAP="$doc_wrap" \
        "${extra_env[@]}" \
        GIT_CONFIG_COUNT=2 \
        GIT_CONFIG_KEY_0="url.file://$T/src/.insteadOf" \
        GIT_CONFIG_VALUE_0="https://example.invalid/" \
        GIT_CONFIG_KEY_1="url.http://127.0.0.1:$slow_port/.insteadOf" \
        GIT_CONFIG_VALUE_1="https://slow.invalid/" \
        "$bin" serve >>"$T/server.log" 2>&1) &
    server=$!
    pids+=($server)
    for _ in $(seq 50); do
        curl -s -o /dev/null "$base/login" && return 0
        sleep 0.1
    done
    fail "server did not start"
}

# req METHOD PATH [curl args..]: sets $code; headers in $T/h, body in $T/b.
req() {
    local m=$1 p=$2
    shift 2
    code=$(curl -s -X "$m" -D "$T/h" -o "$T/b" -w '%{http_code}' "$@" "$base$p")
}
# mail_to ADDR TEXT: waits for a mail the fake SES took for ADDR with
# TEXT in it (each mail one line of SES JSON).
mails() { curl -s "http://127.0.0.1:$gh_port/_mails"; }
mail_to() {
    for _ in $(seq 50); do
        mails | grep -F "\"ToAddresses\":[\"$1\"]" | has -F -- "$2" && return 0
        sleep 0.1
    done
    fail "no mail to $1 with $2: $(mails | tail -3)"
}
# db: the server's data as db.nabion has it (`export`).
db() { "$bin" export - --data "$T/data"; }
header() { grep -i "^$1:" "$T/h" | head -1 | sed -e 's/^[^:]*: *//' -e 's/\r$//'; }
cookie_of() { grep -i "^set-cookie: $1=" "$T/h" | head -1 | sed -e "s/^[^=]*=//" -e 's/;.*//'; }
expect_code() { [ "$code" = "$1" ] || fail "$2: HTTP $code, want $1: $(head -c 300 "$T/b")"; }
expect_body() { grep -q -- "$1" "$T/b" || fail "$2: body lacks $1: $(head -c 300 "$T/b")"; }
# await_page PATH TEXT: GET PATH until its body has TEXT (fixed string), for
# up to 20 s. A rebuild writes its pages one by one, so a page may lag
# the one checked before it.
await_page() {
    for _ in $(seq 100); do
        req GET "$1"
        [ "$code" = 200 ] && has -F -- "$2" "$T/b" && return 0
        sleep 0.2
    done
}

# authorize CODE: starts a login and has the fake GitHub authorize it as
# CODE, which keeps the PKCE challenge for the token exchange; sets $state.
authorize() {
    req GET /login
    expect_code 303 "login redirect"
    local loc back
    loc=$(header location)
    state=$(cookie_of __Host-pkg_state)
    case "$loc" in
        "http://127.0.0.1:$gh_port/login/oauth/authorize?client_id=test-client&"*"&state=$state&code_challenge="*"&code_challenge_method=S256&scope=read:user%20user:email") ;;
        *) fail "authorize url: $loc" ;;
    esac
    header set-cookie | has "^__Host-pkg_state=[0-9a-f]*; Path=/; Max-Age=600; HttpOnly; Secure; SameSite=Lax" || fail "state cookie flags: $(header set-cookie)"
    back=$(curl -s -o /dev/null -w '%{redirect_url}' "$loc&as=$1")
    case "$back" in
        *"?code=$1&state=$state") ;;
        *) fail "authorize: $back" ;;
    esac
}

# login CODE: logs in through the callback; sets $sess and $csrf.
login() {
    authorize "$1"
    req GET "/auth/github/callback?code=$1&state=$state" -H "Cookie: __Host-pkg_state=wrong"
    expect_code 400 "state mismatch"
    req GET "/auth/github/callback?code=$1&state=$state" -H "Cookie: __Host-pkg_state=$state"
    expect_code 303 "callback"
    sess=$(cookie_of __Host-pkg_session)
    [ ${#sess} = 64 ] || fail "session cookie"
    req GET /me -H "Cookie: __Host-pkg_session=$sess"
    expect_code 200 "/me"
    code=$(curl -s -I -o /dev/null -w '%{http_code}' -H "Cookie: __Host-pkg_session=$sess" "$base/me")
    [ "$code" = 200 ] || fail "HEAD /me: $code, want 200"
    csrf=$(sed -n 's/.*name="csrf" value="\([0-9a-f]*\)".*/\1/p' "$T/b" | head -1)
    [ -n "$csrf" ] || fail "no csrf token on /me"
}

start_server 1001

for _ in $(seq 100); do [ -f "$T/site/public/index.html" ] && break; sleep 0.2; done
req GET /
expect_code 200 "home page"
[ "$(header content-type)" = "text/html; charset=utf-8" ] || fail "html type"
[ "$(header strict-transport-security)" = "max-age=63072000; includeSubDomains" ] || fail "hsts: $(header strict-transport-security)"
[ "$(header referrer-policy)" = "strict-origin-when-cross-origin" ] || fail "referrer policy"
header permissions-policy | has 'camera=()' || fail "permissions policy"
req GET /style.css
[ "$(header content-type)" = "text/css; charset=utf-8" ] || fail "css type"
mkdir -p "$T/site/public/empty"
req GET /empty/
expect_code 301 "trailing slash"
[ "$(header location)" = "/empty" ] || fail "trailing slash location: $(header location)"
req GET /empty
expect_code 404 "no directory listing"
req GET "/index.html?a=1&b=2"
expect_code 301 "index.html"
[ "$(header location)" = "/?a=1&b=2" ] || fail "index.html location: $(header location)"
req GET /publishing.html
[ "$code" = 301 ] && [ "$(header location)" = "/publishing" ] || fail "publishing.html: $code $(header location)"
req GET /publishing
expect_code 200 "extensionless page"
code=$(curl -s -o /dev/null -w '%{http_code}' --path-as-is "$base/../site.nabion")
[ "$code" = 400 ] || [ "$code" = 404 ] || fail "path traversal: $code"
code=$(curl -s -o /dev/null -w '%{http_code}' --path-as-is "$base/%2e%2e/site.nabion")
[ "$code" = 404 ] || fail "encoded traversal: $code"
v=$(sed -n 's|.*property="og:image" content="[^"]*/og.png?v=\([0-9a-f]\{10\}\)".*|\1|p' "$T/site/public/index.html")
[ -n "$v" ] || fail "no versioned og:image"
req GET /og.png
[ "$(header cache-control)" = "public, max-age=0, s-maxage=86400, stale-if-error=86400" ] || fail "bare og.png cache: $(header cache-control)"
echo "$v" > "$T/site/public/og.png.v"
req GET "/og.png?v=$v"
[ "$(header cache-control)" = "public, max-age=31536000, immutable" ] || fail "versioned og.png cache: $(header cache-control)"
req GET "/og.png?v=0000000000"
[ "$(header cache-control)" = "public, max-age=0, s-maxage=86400, stale-if-error=86400" ] || fail "stale og.png cache: $(header cache-control)"
req GET /style.css
[ "$(header cache-control)" = "public, max-age=0, s-maxage=86400, stale-if-error=86400" ] || fail "css cache: $(header cache-control)"
css=$(grep -o '/style.css?v=[0-9a-f]\{10\}' "$T/site/public/index.html" | head -1)
[ -n "$css" ] || fail "no versioned style.css"
req GET "$css"
[ "$(header cache-control)" = "public, max-age=31536000, immutable" ] || fail "versioned css cache: $(header cache-control)"
req GET /publishing
[ "$(header cache-control)" = "public, max-age=0, s-maxage=86400, stale-if-error=86400" ] || fail "page cache: $(header cache-control)"
etag=$(header etag)
[ -n "$etag" ] || fail "no etag"
rm -f "$T/b"
req GET /publishing -H "If-None-Match: $etag"
expect_code 304 "if-none-match"
[ ! -s "$T/b" ] || fail "304 with a body"
req GET /fonts/Geist-Variable.woff2
expect_code 200 "font"
[ "$(header content-type)" = "font/woff2" ] || fail "font type: $(header content-type)"
[ "$(header cache-control)" = "public, max-age=31536000, immutable" ] || fail "font cache: $(header cache-control)"
req GET /fonts/pretendard.css
[ "$(header content-type)" = "text/css; charset=utf-8" ] || fail "pretendard.css type: $(header content-type)"
grep -q 'googleapis\|jsdelivr' "$T/site/public/index.html" && fail "third-party fonts"
grep -q '<a class="btn-2 btn-sm login" href="/login">Log in<span class="wide"> with GitHub</span></a>' "$T/site/public/index.html" || fail "no login button"
req GET /
expect_body 'href="/login">Log in' "login button logged out"
[ "$(header vary)" = "Cookie" ] || fail "html vary: $(header vary)"
req GET / -H "Cookie: __Host-pkg_session=$(printf 'ab%.0s' $(seq 32))"
expect_body 'href="/login">Log in' "login button with a dead session"
[ "$(header cache-control)" = "public, max-age=0, s-maxage=86400, stale-if-error=86400" ] || fail "dead session cache: $(header cache-control)"
req GET /.well-known/security.txt
expect_code 200 "security.txt"
expect_body 'Contact: mailto:security@nabi-lang.org' "security.txt contact"
req GET /privacy
expect_code 301 "privacy moved"
[ "$(header location)" = https://nabi-lang.org/privacy ] || fail "privacy location: $(header location)"
ok "static files"

# CSP reports: anyone may send them, so an address's past 30 a minute
# are answered alike and not logged.
report='{"csp-report":{"effective-directive":"script-src","blocked-uri":"https://csp-flood.test/x","document-uri":"https://packages.test/"}}'
for _ in $(seq 35); do
    req POST /_csp -H "Content-Type: application/csp-report" --data "$report"
    expect_code 204 "csp report"
done
n=$(grep -c 'csp: script-src blocked https://csp-flood.test/x' "$T/server.log")
[ "$n" = 30 ] || fail "csp reports logged: $n, want 30"
req GET /_csp
expect_code 405 "csp report GET"
ok "csp reports"

# HEAD /me answers as GET does: logged out, the way to log in.
code=$(curl -s -I -o /dev/null -w '%{http_code}' "$base/me")
[ "$code" = 303 ] || fail "HEAD /me logged out: $code, want 303"

# PKCE: the token exchange sends the verifier of its own login. The fake
# keeps the latest challenge for a code, so an older login's is refused,
# and a verifier is used once.
authorize user
first=$state
authorize user
req GET "/auth/github/callback?code=user&state=$first" -H "Cookie: __Host-pkg_state=$first"
expect_code 400 "an older login's verifier"
expect_body "GitHub refused the login" "pkce mismatch body"
req GET "/auth/github/callback?code=user&state=$first" -H "Cookie: __Host-pkg_state=$first"
expect_code 400 "a verifier used twice"
expect_body "The login expired" "used verifier body"
ok "pkce"

# Two-factor authentication required (PACKAGES_REQUIRE_2FA=1, the
# default): an account without it is told how to turn it on, and nothing
# is stored.
authorize no2fa
req GET "/auth/github/callback?code=no2fa&state=$state" -H "Cookie: __Host-pkg_state=$state"
expect_code 403 "login without 2fa"
expect_body "Turn on two-factor authentication" "2fa page"
expect_body 'href="https://github.com/settings/security"' "2fa settings link"
[ -z "$(cookie_of __Host-pkg_session)" ] || fail "session without 2fa"
grep -q '"dave"' <(db) && fail "account stored without 2fa"
ok "two-factor required"

login user
expect_body "Publishing is not open yet" "non-admin page"
expect_body 'come from your GitHub account' "profile note"
expect_body 'Logged in with GitHub as <a href="https://github.com/Bob"><strong>Bob</strong></a>' "non-admin profile"
grep -q 'action="/me/owners"' "$T/b" && fail "owner form offered to a non-admin"
bob_sess=$sess bob_csrf=$csrf
req GET / -H "Cookie: __Host-pkg_session=$bob_sess"
expect_code 200 "home logged in"
grep -q 'href="/login"' "$T/b" && fail "login button while logged in"
expect_body '<details class="user"><summary class="btn-2 btn-sm" aria-label="Account menu of Bob"><img class="av" src="https://avatars.githubusercontent.com/u/1002?s=40&v=4"' "header avatar"
expect_body "action=\"/logout\"><input type=\"hidden\" name=\"csrf\" value=\"$bob_csrf\">" "header log out"
[ "$(header cache-control)" = "no-store" ] || fail "logged-in page cache: $(header cache-control)"
[ -z "$(header etag)" ] || fail "logged-in page etag"
req GET /publishing -H "Cookie: __Host-pkg_session=$bob_sess"
expect_body 'href="/me">Account</a>' "menu on a static page"
req POST /me/tokens -H "Cookie: __Host-pkg_session=$bob_sess" --data "csrf=$bob_csrf&name=x"
expect_code 403 "non-admin token"
expect_body "not open yet" "non-admin token message"
req GET /me -H "Cookie: __Host-pkg_session=$bob_sess"
expect_code 200 "non-admin logged in"
grep -q 'action="/me/tokens"\|action="/me/trusted"' "$T/b" && fail "forms offered to a non-admin"
req POST /me/trusted -H "Cookie: __Host-pkg_session=$bob_sess" --data "csrf=$bob_csrf&package=geom&repository=acme/geom&workflow=publish.yml"
expect_code 403 "non-admin trusted publisher"
expect_body "not open yet" "non-admin trusted publisher message"
req POST /me/owners -H "Cookie: __Host-pkg_session=$bob_sess" --data "csrf=$bob_csrf&package=geom&login=Bob"
expect_code 403 "non-admin adds an owner"
expect_body "not open yet" "non-admin owner message"
req POST /me/owners/remove -H "Cookie: __Host-pkg_session=$bob_sess" --data "csrf=$bob_csrf&package=geom&login=alice"
expect_code 403 "non-admin removes an owner"
ok "non-admin cannot get a token"

login admin
expect_body "<strong>alice</strong>" "admin page"
expect_body '<img class="av" src="https://avatars.githubusercontent.com/u/1001?s=160&v=4" width="80" height="80"' "profile avatar"
expect_body '<p class="t-h3">Alice Liddell</p>' "profile name"
grep -q 'name: "Alice Liddell"' <(db) && grep -q 'avatar_url: "https://avatars.githubusercontent.com/u/1001?v=4"' <(db) || fail "account name and avatar not stored"
req POST /me/tokens -H "Cookie: __Host-pkg_session=$sess" --data "name=ci"
expect_code 403 "token without csrf"
req POST /me/tokens -H "Cookie: __Host-pkg_session=$sess" --data "csrf=$bob_csrf&name=ci"
expect_code 403 "token with another session's csrf"
# `ci` may do everything, moderation included.
all_scopes="scopes=1&scope-publish-new=on&scope-publish-update=on&scope-yank=on&scope-owners=on&scope-admin=on"
req GET /me -H "Cookie: __Host-pkg_session=$sess"
expect_body '<input type="checkbox" name="scope-publish-update" value="on" checked>' "default scope ticked"
expect_body '<input type="checkbox" name="scope-admin" value="on">' "admin scope offered to an admin"
req POST /me/tokens -H "Cookie: __Host-pkg_session=$sess" --data "csrf=$csrf&name=ci&$all_scopes"
expect_code 200 "create token"
tok=$(grep -o 'pkg_[0-9a-f]\{64\}' "$T/b" | head -1)
[ -n "$tok" ] || fail "token not shown"
grep -q "$tok" <(db) && fail "token stored in clear"
req GET /me -H "Cookie: __Host-pkg_session=$sess"
grep -q "$tok" "$T/b" && fail "token shown twice"
expect_body "<td>ci</td>" "token listed"
req POST /me/tokens -H "Cookie: __Host-pkg_session=$sess" --data "csrf=$csrf&name=long&days=400"
expect_code 400 "token lifetime cap"
req POST /me/tokens -H "Cookie: __Host-pkg_session=$sess" --data "csrf=$csrf&name=bad&packages=a%2Fb"
expect_code 400 "token package list"
req POST /me/tokens -H "Cookie: __Host-pkg_session=$sess" --data "csrf=$csrf&name=one&packages=Ge-Om&days=7"
expect_code 200 "limited token"
one=$(grep -o 'pkg_[0-9a-f]\{64\}' "$T/b" | head -1)
expect_body '<td class="mono">ge_om</td>' "limited token listed"
grep -q '"token-create"' "$T/data/audit.nabion" || fail "token creation audited"
ok "admin token"

# Notices go to the primary verified address GitHub gave at login,
# through SES with the instance role's credentials (the fake's IMDSv2).
grep -q 'email: "alice@example.com"' <(db) || fail "primary verified email stored"
mail_to alice@example.com 'publish token ci created'
mail_to alice@example.com 'It may: publish-update, publish-new, yank, owners, admin'
mail_to alice@example.com 'publish token one created'
m=$(mails | grep -F 'publish token one created')
for want in '"FromEmailAddress":"Nabi packages <noreply@packages.test>"' '"Subject":{"Data":"[packages.test] publish token one created"' "If this wasn't you: revoke your publish tokens at https://packages.test/me" 'security@nabi-lang.org' '{"Name":"List-Unsubscribe","Value":"<https://packages.test/me#notices>"}' 'Packages: ge_om'; do
    case "$m" in *"$want"*) ;; *) fail "token mail lacks $want: $m" ;; esac
done
grep -q 'mail: credentials of role e2e-role until 20990101T000000Z' "$T/server.log" || fail "imds credentials"
[ "$(grep -c 'mail: credentials of role' "$T/server.log")" = 1 ] || fail "credentials fetched again"
grep -q 'alice@example.com' "$T/server.log" && fail "address in the log"
req GET /me -H "Cookie: __Host-pkg_session=$sess"
expect_body 'Sent to <strong>alice@example.com</strong>' "address on the account page"
expect_body '<input type="checkbox" name="kind-publish" value="on" checked>' "publish notices on"
ok "notices"

auth=(-H "Authorization: Bearer $tok")
req GET /api/v1/me "${auth[@]}"
expect_code 200 "api me"
expect_body 'Me { login: "alice", publish: true }' "api me body"
req GET /api/v1/me -H "Authorization: Bearer pkg_$(printf '0%.0s' $(seq 64))"
expect_code 401 "bad token"
expect_body 'Error { message:' "error body"
req POST /api/v1/me "${auth[@]}"
expect_code 405 "method"

# Package sources: https://example.invalid/<name> is $T/src/<name> (the
# server's git config above). `geom` is a library, `app` is not.
source_repo() {
    mkdir -p "$T/src/$1/src"
    echo 'pub fn f() -> i32 { 1 }' > "$T/src/$1/src/$2"
    git -C "$T/src/$1" init -q
    git -C "$T/src/$1" add -A
    git -C "$T/src/$1" -c user.name=t -c user.email=t@t commit -q -m init
    git -C "$T/src/$1" rev-parse HEAD
}
rev=$(source_repo geom lib.nabi)
tree=$(git -C "$T/src/geom" rev-parse "HEAD^{tree}")
app_rev=$(source_repo app main.nabi)
line="Package { name: \"geom\", version: \"0.1.0\", deps: [], source: Dep::git(\"https://example.invalid/geom\", rev: \"$rev\"), tree: \"$tree\", yanked: false, nabi_version: \"0.2.0\" }"
meta='{ description: "Shapes", license: "MIT", authors: ["Ann <ann@example.org>"], keywords: ["geometry"], categories: ["mathematics"], metadata: { docs: { all: true } } }'
# publish LINE [META]: the body `nabi publish` sends.
# The body goes through a file: Linux caps one argument at 128 KiB, and
# the readme cap test sends more.
publish() {
    if [ $# -gt 1 ]; then
        printf '%s' "Publish { entry: $1, meta: $2 }" >"$T/publish.body"
    else
        printf '%s' "Publish { entry: $1 }" >"$T/publish.body"
    fi
    req POST /api/v1/publish "${auth[@]}" --data-binary "@$T/publish.body"
}
publish "$line" "$meta"
expect_code 200 "publish"
expect_body 'Published { name: "geom", version: "0.1.0", file: "ge/om/geom", warnings: \[\] }' "publish body"
mail_to alice@example.com 'alice published geom 0.1.0.'
mail_to alice@example.com 'https://packages.test/packages/geom'
# Publish notices off from here on: the later publishes would pass the
# hourly cap.
req POST /me/notices -H "Cookie: __Host-pkg_session=$sess" --data "csrf=$csrf&notify=on&kind-yank=on&kind-owners=on&kind-trusted=on&kind-token=on&kind-advisory=on"
expect_code 303 "notice settings"
[ "$(header location)" = "/me#notices" ] || fail "notice settings location: $(header location)"
grep -q 'notify_off: \["publish"\]' <(db) || fail "publish notices off"
[ "$(git -C "$T/remote.git" log -1 --format=%s)" = "Publish geom 0.1.0" ] || fail "pushed commit"
[ "$(git -C "$T/remote.git" log -1 --format='%an <%ae>')" = "alice <1001+alice@users.noreply.github.com>" ] || fail "commit author"
# The server adds the archive's SHA-256 after `tree`.
sent() { sed -E 's/, archive: "[0-9a-f]{64}"//'; }
git -C "$T/remote.git" show HEAD:ge/om/geom | grep -Eq "tree: \"$tree\", archive: \"[0-9a-f]{64}\", yanked" || fail "index line archive"
[ "$(git -C "$T/remote.git" show HEAD:ge/om/geom | sent)" = "$line" ] || fail "index line"
# The sparse index serves the pushed line at once.
req GET /index/ge/om/geom
expect_code 200 "sparse index file"
[ "$(sent <"$T/b")" = "$line" ] || fail "sparse index line: $(cat "$T/b")"
# The rebuild draws no card (no puppeteer-core): the page gets the site card.
for _ in $(seq 50); do [ -f "$T/site/public/packages/geom.html" ] && break; sleep 0.1; done
grep -q 'property="og:image" content="[^"]*/og.png?v=[0-9a-f]\{10\}"' "$T/site/public/packages/geom.html" || fail "undrawn card falls back to og.png"
publish "$line"
expect_code 409 "republish"
publish "${line//\"geom\"/\"ge-om\"}"
expect_code 200 "second name"
grep -q 'mail (off' "$T/server.log" && fail "mail logged while on"
publish "${line//\"geom\"/\"ge_om\"}"
expect_code 409 "spelling conflict"
publish "${line//https:/http:}"
expect_code 400 "http source"
publish "${line//geom/Geom}"
expect_code 400 "name rule"
publish "${line//yanked: false/yanked: false, x: 1}"
expect_code 400 "unknown field"
publish "${line//version:/vers:}"
expect_code 400 "0.1 field names"
req POST /api/v1/publish "${auth[@]}" --data-binary "$line"
expect_code 400 "bare entry"
publish "${line//0.1.0/0.1.1}" '{ homepage: "ftp://x" }'
expect_code 400 "bad metadata"
# A rename, a target-only dependency, the targets, the packed size, the
# README text and a key this server does not know.
line2=${line//0.1.0/0.1.2}
dep='{ name: "shapes", req: "^0.1", kind: "normal", package: "ge-om", target: "cfg(unix)" }'
line2=${line2//deps: \[\]/deps: [$dep]}
publish "$line2" '{ description: "Shapes", categories: ["mathematics"], has_lib: true, bin_names: ["geom-cli"], size: 4096, readme_content: "# geom\n\nShapes, **fast**.\n", future_key: { a: 1 } }'
expect_code 200 "publish with new metadata"
expect_body 'warnings: \["meta: `future_key` is not known to this registry; kept as sent"\]' "unknown key warning"
[ "$(git -C "$T/remote.git" show HEAD:ge/om/geom | tail -1 | sent)" = "$line2" ] || fail "rename line"
publish "${line2//cfg(unix)/cfg(unix}"
expect_code 400 "bad target"

# Token scopes: by default a token publishes new versions and yanks, and
# nothing else; the API says which scope a refusal lacked.
req POST /me/tokens -H "Cookie: __Host-pkg_session=$sess" --data "csrf=$csrf&name=narrow"
expect_code 200 "default-scoped token"
narrow=$(grep -o 'pkg_[0-9a-f]\{64\}' "$T/b" | head -1)
expect_body '<td>narrow</td><td class="mono"><span class="muted">all yours</span></td><td class="mono">publish-update, yank</td>' "default scopes listed"
nauth=(-H "Authorization: Bearer $narrow")
req POST /api/v1/publish "${nauth[@]}" --data-binary "Publish { entry: ${line//\"geom\"/\"scoped\"} }"
expect_code 403 "a new package without publish-new"
expect_body 'may not publish a new package (its first version) (scope `publish-new`)' "publish-new refusal"
req POST /api/v1/yank "${nauth[@]}" --data-binary 'Yank { name: "geom", version: "9.9.9" }'
[ "$code" != 403 ] || fail "yank scope refused: $(cat "$T/b")"
req POST /api/v1/owners "${nauth[@]}" --data-binary 'Owner { package: "geom", login: "acme" }'
expect_code 403 "owners without the scope"
expect_body 'scope `owners`' "owners refusal"
req GET /api/v1/trusted-publishers "${nauth[@]}"
expect_code 403 "trusted publishers without the scope"
req GET /api/v1/admin "${nauth[@]}"
expect_code 403 "moderation without the admin scope"
expect_body 'moderation takes a token with the `admin` scope' "admin scope refusal"
req POST /me/tokens -H "Cookie: __Host-pkg_session=$sess" --data "csrf=$csrf&name=none&scopes=1"
expect_code 400 "a token that may do nothing"
expect_body "Tick at least one" "no scope body"
req POST /me/tokens -H "Cookie: __Host-pkg_session=$sess" --data "csrf=$csrf&name=adm&packages=geom&scopes=1&scope-admin=on"
expect_code 400 "a limited admin token"
ok "token scopes"
publish "${line//0.1.0/0.1.3}" "{ readme_content: \"$(head -c 524289 /dev/zero | tr '\0' a)\" }"
expect_code 400 "readme cap"
req POST /api/v1/publish --data-binary "Publish { entry: $line }"
expect_code 401 "no token"
# An executable alone is a package; a tree with neither target is not.
app_tree=$(git -C "$T/src/app" rev-parse "HEAD^{tree}")
app_line="Package { name: \"app\", version: \"0.1.0\", deps: [], source: Dep::git(\"https://example.invalid/app\", rev: \"$app_rev\"), tree: \"$app_tree\", yanked: false, nabi_version: \"0.2.0\" }"
publish "$app_line" '{ description: "A tool", has_lib: false, bin_names: ["app"] }'
expect_code 200 "publish an executable"
util_rev=$(source_repo util util.nabi)
util_line=${line//example.invalid\/geom/example.invalid\/util}
util_line=${util_line//\"geom\"/\"util\"}
publish "${util_line//$rev/$util_rev}"
expect_code 400 "not a package"
expect_body 'not a package: no src/lib.nabi (a library) or src/main.nabi (an executable)' "not a package body"
publish "${line//$rev/$(printf 'cd%.0s' $(seq 20))}"
expect_code 400 "unfetchable source"
publish "${line//tree: \"$tree\"/tree: \"$rev\"}"
expect_code 400 "tree mismatch"
expect_body "\`tree\` $rev is not the tree hash of commit $rev ($tree)" "tree mismatch body"
h=$(printf 'ab%.0s' $(seq 32))
native="Native { name: \"zlib\", version: \"1.3.1\", deps: {}, targets: { \"x86_64-unknown-linux-gnu\": Artifact { url: \"https://example.invalid/z.tar.gz\", sha256: \"$h\", links: { \"z\": \"static\" }, runtime: [] } }, yanked: false }"
publish "$native" '{ license: "Zlib" }'
expect_code 200 "publish native"
[ "$(git -C "$T/remote.git" show HEAD:native/zl/ib/zlib)" = "$native" ] || fail "native line"
# A package below its repository's root: `path` after `source`; the
# files, `tree` and archive are those of that directory.
mkdir -p "$T/src/mono/pkgs/sub/src" "$T/src/mono/pkgs/notes"
echo 'the repository' > "$T/src/mono/README.md"
echo 'x' > "$T/src/mono/pkgs/notes/todo.txt"
echo 'pub fn f() -> i32 { 1 }' > "$T/src/mono/pkgs/sub/src/lib.nabi"
printf 'Helpers of mono, from [its guide](docs/guide.md).\n' > "$T/src/mono/pkgs/sub/README.md"
git -C "$T/src/mono" init -q
git -C "$T/src/mono" add -A
git -C "$T/src/mono" -c user.name=t -c user.email=t@t commit -q -m init
mono_rev=$(git -C "$T/src/mono" rev-parse HEAD)
sub_tree=$(git -C "$T/src/mono" rev-parse HEAD:pkgs/sub)
# The line with path $1, built by printf: bash 5.2 rewrites a backslash in
# a ${var//pat/rep} replacement, which would lose the escaped one.
sub_line_at() {
    printf 'Package { name: "sub", version: "0.1.0", deps: [], source: Dep::git("https://example.invalid/mono", rev: "%s"), path: "%s", tree: "%s", yanked: false, nabi_version: "0.2.0" }' "$mono_rev" "$1" "$sub_tree"
}
sub_line=$(sub_line_at pkgs/sub)
for bad in '' '.' '../sub' 'pkgs/./sub' 'pkgs//sub' 'pkgs/sub/' '/pkgs/sub' 'c:/sub' 'pkgs\\sub'; do
    publish "$(sub_line_at "$bad")"
    expect_code 400 "path '$bad'"
    expect_body 'is not a directory in the repository' "path '$bad' body"
done
publish "${sub_line//tree: \"$sub_tree\"/tree: \"$(git -C "$T/src/mono" rev-parse 'HEAD^{tree}')\"}"
expect_code 400 "the commit's tree for a path"
expect_body "is not the tree hash of $mono_rev:pkgs/sub ($sub_tree)" "path tree body"
publish "${sub_line//pkgs\/sub/pkgs/nope}"
expect_code 400 "no such directory"
expect_body 'pkgs/nope\\" is not a directory in commit '"$mono_rev" "no such directory body"
publish "${sub_line//pkgs\/sub/pkgs/notes}"
expect_code 400 "no package in the directory"
expect_body 'not a package: no src/lib.nabi (a library) or src/main.nabi (an executable) under `path` pkgs/notes' "no package body"
publish "$sub_line" '{ description: "Geometry helpers, a part of mono", keywords: ["mono_repo"] }'
expect_code 200 "publish from a subdirectory"
[ "$(git -C "$T/remote.git" show HEAD:3/s/sub | sent)" = "$sub_line" ] || fail "path line: $(git -C "$T/remote.git" show HEAD:3/s/sub)"
req GET /api/v1/packages/sub/0.1.0/download
expect_code 200 "path archive"
tar -tzf "$T/b" > "$T/sub.list"
has -Fx 'sub-0.1.0/src/lib.nabi' "$T/sub.list" || fail "path archive files: $(cat "$T/sub.list")"
has -Fx 'sub-0.1.0/README.md' "$T/sub.list" || fail "path archive readme"
has -e 'pkgs/' -e 'todo.txt' "$T/sub.list" && fail "path archive holds the repository: $(cat "$T/sub.list")"
# Its page reads the README of its directory.
await_page /packages/sub 'Helpers of mono'
ok "publish from a subdirectory"

# Search: every word in the name, description or keywords (any case, `-`
# as `_`), ranked as the site ranks: the name, a name prefix, a name
# holding the query, a keyword, the rest.
names_of() { grep -o '"name":"[^"]*"' "$T/b" | sed -e 's/"name":"//' -e 's/"$//' | tr '\n' ' '; }
# The search reads public/.packages.nabion, which can lag the page by a
# rebuild on a busy runner: wait for sub to be in it.
for _ in $(seq 100); do
    req GET '/api/v1/search?q=Mono-Repo+helpers'
    [ "$(cat "$T/b")" != '[]' ] && break
    sleep 0.2
done
expect_code 200 "search"
[ "$(header content-type)" = "application/json" ] || fail "search type: $(header content-type)"
[ "$(header access-control-allow-origin)" = "*" ] || fail "search cors"
[ "$(cat "$T/b")" = '[{"name":"sub","version":"0.1.0","description":"Geometry helpers, a part of mono","keywords":["mono_repo"],"native":false,"official":false}]' ] || fail "search body: $(cat "$T/b")"
[ "$(header x-total-count)" = 1 ] || fail "search total: $(header x-total-count)"
req GET '/api/v1/search?q=geom'
[ "$(names_of)" = "geom sub " ] || fail "search order: $(cat "$T/b")"
req GET '/api/v1/search?q=ge_om'
[ "$(names_of)" = "ge-om " ] || fail "search - and _: $(cat "$T/b")"
req GET '/api/v1/search?q=geom+nothing'
[ "$(cat "$T/b")" = '[]' ] || fail "every word: $(cat "$T/b")"
req GET '/api/v1/search?q=zlib'
[ "$(cat "$T/b")" = '[]' ] || fail "native left out: $(cat "$T/b")"
req GET '/api/v1/search?q=ZLIB&native=1'
[ "$(cat "$T/b")" = '[{"name":"zlib","version":"1.3.1","description":"","keywords":[],"native":true,"official":false}]' ] || fail "native search: $(cat "$T/b")"
# Pages, and the record with the total when a format is asked for.
req GET '/api/v1/search?q=geom&per_page=1&page=2'
[ "$(names_of)" = "sub " ] || fail "search page: $(cat "$T/b")"
[ "$(header x-total-count)" = 2 ] || fail "search page total: $(header x-total-count)"
req GET '/api/v1/search?q=geom&per_page=1&format=json'
[ "$(cat "$T/b")" = '{"query":"geom","fixed":"","total":2,"page":1,"per_page":1,"packages":[{"name":"geom","version":"0.1.2","description":"Shapes","keywords":[],"native":false,"official":false,"downloads":0,"bin":false,"library":false}]}' ] || fail "search json record: $(cat "$T/b")"
# The live download counts: sub's archive was fetched above.
req GET '/api/v1/search?q=sub&format=json'
expect_body '"name":"sub",[^}]*"downloads":1,' "search downloads"
# fix=1 (the header's search box): a query that matches nothing is
# corrected, and the record says to what.
req GET '/api/v1/search?q=gemo&fix=1&format=json'
expect_body '^{"query":"gemo","fixed":"geom","total":2,' "corrected search"
req GET '/api/v1/search?q=gemo&format=json'
expect_body '^{"query":"gemo","fixed":"","total":0,' "no correction unasked"
req GET '/api/v1/search?q=gemo&fix=2'
expect_code 400 "fix flag"
req GET '/api/v1/search?q=geom&library=yes'
expect_code 400 "library flag"
# The list sorts by downloads too.
req GET '/packages?q=geom&sort=downloads'
expect_body '<option value="downloads" selected>Most downloaded</option>' "downloads sort"
[ "$(grep -o 'class="st" href="/packages/[a-z_-]*"' "$T/b" | sed 's/.*packages.//' | tr -d '"' | tr '\n' ' ')" = 'sub geom ' ] || fail "most downloaded first: $(grep -o 'class="st" href="/packages/[a-z_-]*"' "$T/b")"
req GET '/api/v1/search?q=geom&page=3' -H 'Accept: application/nabion'
expect_code 200 "search past the end"
[ "$(header content-type)" = "application/nabion; charset=utf-8" ] || fail "search nabion type: $(header content-type)"
[ "$(cat "$T/b")" = 'Search { query: "geom", fixed: "", total: 2, page: 3, per_page: 100, packages: [] }' ] || fail "search nabion record: $(cat "$T/b")"
req GET '/api/v1/search?q=geom&per_page=101'
expect_code 400 "per_page"
expect_body '`per_page` is a whole number from 1 to 100' "per_page body"
req GET '/api/v1/search?q=geom&page=0&format=nabion'
expect_code 400 "page"
expect_body '^Error { message: "`page` is a whole number' "search error nabion"
req GET '/api/v1/search?q=geom&format=xml'
expect_code 400 "search format"
req GET '/api/v1/search'
expect_code 400 "search without q"
expect_body '^{"message":"`q` names the words to search for' "search error json"
req GET '/api/v1/search?q=x&native=yes'
expect_code 400 "native flag"
req GET "/api/v1/search?q=$(printf 'a%.0s' $(seq 300))"
expect_code 400 "long query"
req POST '/api/v1/search?q=x'
expect_code 405 "search method"
ok "search"
ok "publish"

# Docs: `nabi publish` against this server makes the version's docs with
# `nabi doc --sandbox` (the source scanned when that fails), kept in the
# data and handed to the docs site by the API (GET /api/v1/docs,
# /api/v1/packages/<n>/<v>/docs), which renders them at
# docs.nabi-lang.org/packages/<name>/<version>.
git clone -q "$T/remote.git" "$T/index2" 2>/dev/null
echo "Config { api: \"$base\" }" > "$T/index2/config.nabion"
git -C "$T/index2" add config.nabion
git -C "$T/index2" -c user.name=t -c user.email=t@t commit -q -m config
git -C "$T/index2" push -q origin HEAD 2>/dev/null
mkdir -p "$T/src/shapes/src/shapes"
cat > "$T/src/shapes/nabi.nabion" <<'EOF2'
Package {
    name: "shapes",
    version: "0.2.0",
    nabi_version: "NABI_SERIES",
    license: "MIT",
}
EOF2
# The series of the nabi under test: publish refuses any other.
series=$(nabi --version | sed -n 's/^nabi \([0-9]*\.[0-9]*\)\..*/\1/p')
sed -i.bak "s/NABI_SERIES/$series.0/" "$T/src/shapes/nabi.nabion" && rm "$T/src/shapes/nabi.nabion.bak"
printf '# shapes\n\nPlane shapes.\n' > "$T/src/shapes/README.md"
cat > "$T/src/shapes/src/lib.nabi" <<'EOF2'
//! Plane shapes.

pub mod units;

mod shapes;

pub use shapes::{Circle, area as area_of};
pub use units::Meter;
EOF2
cat > "$T/src/shapes/src/shapes.nabi" <<'EOF2'
/// A circle.
pub struct Circle {
    /// Its radius.
    pub r: f64;
}

impl Circle {
    /// The circle of radius `r`.
    pub fn new(r: f64) -> Circle { Circle { r: r } }
}

/// The area of `c`.
pub fn area(c: Circle) -> f64 { 3.14 * c.r * c.r }
EOF2
echo 'pub struct Meter {}' > "$T/src/shapes/src/units.nabi"
git -C "$T/src/shapes" init -q
git -C "$T/src/shapes" remote add origin https://example.invalid/shapes
git -C "$T/src/shapes" add -A
git -C "$T/src/shapes" -c user.name=t -c user.email=t@t commit -q -m init
nabi_client() {
    (cd "$T/src/shapes" && env NABI_HOME="$T/nabi-home" GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.file://$T/src/.insteadOf" GIT_CONFIG_VALUE_0="https://example.invalid/" nabi "$@")
}
echo "$tok" | nabi_client login --registry "file://$T/remote.git" >"$T/client.log" 2>&1 || fail "nabi login: $(cat "$T/client.log")"
nabi_client publish --registry "file://$T/remote.git" >"$T/client.log" 2>&1 || fail "nabi publish: $(cat "$T/client.log")"
grep -q "Published shapes 0.2.0" "$T/client.log" || fail "nabi publish output: $(cat "$T/client.log")"
grep -q "docs:" "$T/client.log" && fail "docs warning on a good publish: $(cat "$T/client.log")"
grep -q 'Status { state: "ok"' "$T/data/docs/shapes/0.2.0/status.nabion" || fail "docs status: $(cat "$T/data/docs/shapes/0.2.0/status.nabion")"
grep -q 'by: "nabi [0-9]' "$T/data/docs/shapes/0.2.0/status.nabion" || fail "docs by the compiler: $(cat "$T/data/docs/shapes/0.2.0/status.nabion")"
grep -q 'Circle' "$T/data/docs/shapes/0.2.0/api.nabion" || fail "docs kept"
[ -z "$(ls -A "$T/data/docs/.work" 2>/dev/null)" ] || fail "docs build left its job: $(ls -A "$T/data/docs/.work")"
req GET /api/v1/packages/shapes/0.2.0/docs
expect_code 200 "version docs"
expect_body 'PackageDocs { name: "shapes", version: "0.2.0", status: Status { state: "ok", message: "", at: [0-9]*, gen: [0-9]* }, by: "nabi [0-9]' "docs status"
# The compiler's member docs and signatures.
expect_body 'doc: "The circle of radius `r`."' "member doc"
expect_body 'sig: "pub fn area_of(c: Circle) -> f64"' "renamed signature"
# Inline: the private module's items as the root's own, renamed, with
# their members; the public module's item stays a re-export.
expect_body 'path: "shapes",' "root module"
expect_body 'name: "Circle"' "inline re-export"
expect_body 'name: "area_of"' "renamed re-export"
expect_body 'path: "shapes::units"' "child module"
req GET /api/v1/packages/shapes/9.9.9/docs
expect_code 404 "no docs of a version not published"
req GET /api/v1/docs
expect_code 200 "docs index"
expect_body 'name: "shapes",' "docs index entry"
expect_body 'description: "Shapes",' "docs index description"
expect_body 'docs: "ok",' "docs index version"
expect_body 'at: [1-9][0-9]*,' "docs index time"
expect_body 'by: "nabi [0-9]' "docs index maker"
req GET /docs/shapes/0.2.0
expect_code 404 "no docs pages on the registry"
for _ in $(seq 100); do grep -q '0.2.0' "$T/site/public/packages/shapes.html" 2>/dev/null && break; sleep 0.1; done
req GET /packages/shapes
expect_body '/packages/shapes/latest">Docs <span aria-hidden="true">' "docs tab links to the docs site"
req GET /packages/shapes/versions
expect_body '/packages/shapes/0.2.0">docs</a>' "docs in the versions table"
# A scan that fails does not stop the publish; the page says why.
cp "$T/src/shapes/src/lib.nabi" "$T/lib.keep"
head -c 9000000 /dev/zero | tr '\0' ' ' >> "$T/src/shapes/src/lib.nabi"
sed -i.bak -e 's/^    version: "0.2.0"/    version: "0.2.1"/' "$T/src/shapes/nabi.nabion" && rm "$T/src/shapes/nabi.nabion.bak"
git -C "$T/src/shapes" -c user.name=t -c user.email=t@t commit -q -am big
nabi_client publish --registry "file://$T/remote.git" >"$T/client.log" 2>&1 || fail "nabi publish of a big package: $(cat "$T/client.log")"
grep -q "docs: src/ has [0-9]* bytes of .nabi; docs are made for at most 8388608" "$T/client.log" || fail "docs warning: $(cat "$T/client.log")"
req GET /api/v1/packages/shapes/0.2.1/docs
expect_code 200 "failed docs"
expect_body 'state: "failed",' "failed docs status"
expect_body 'message: "src/ has' "failed docs reason"
for _ in $(seq 100); do grep -q 'shapes/0.2.1" class="tag"' "$T/site/public/packages/shapes/versions.html" 2>/dev/null && break; sleep 0.1; done
req GET /packages/shapes/versions
expect_body '/packages/shapes/0.2.1" class="tag" title="src/ has' "failed docs in the versions table"
# Code that does not compile: the scan makes them, and says why.
cp "$T/lib.keep" "$T/src/shapes/src/lib.nabi"
printf '\n/// Broken.\npub fn broken() -> Nowhere { Nowhere {} }\n' >> "$T/src/shapes/src/lib.nabi"
sed -i.bak -e 's/^    version: "0.2.1"/    version: "0.2.2"/' "$T/src/shapes/nabi.nabion" && rm "$T/src/shapes/nabi.nabion.bak"
git -C "$T/src/shapes" -c user.name=t -c user.email=t@t commit -q -am broken
nabi_client publish --registry "file://$T/remote.git" >"$T/client.log" 2>&1 || fail "nabi publish of a broken package: $(cat "$T/client.log")"
grep -q "docs:" "$T/client.log" && fail "docs warning on scanned docs: $(cat "$T/client.log")"
req GET /api/v1/packages/shapes/0.2.2/docs
expect_code 200 "scanned docs"
expect_body 'state: "ok",' "scanned docs state"
expect_body 'message: "scanned from the source: nabi doc could not build them: nabi doc: error\[E0028\]: cannot find type `Nowhere` in this scope (src/lib.nabi:11:20)"' "scanned docs reason"
expect_body 'by: "scan"' "scanned"
expect_body 'name: "broken"' "scanned item"
for _ in $(seq 100); do grep -q 'shapes/0.2.2" title=' "$T/site/public/packages/shapes/versions.html" 2>/dev/null && break; sleep 0.1; done
req GET /packages/shapes/versions
expect_body '/packages/shapes/0.2.2" title="scanned from the source: nabi doc could not build them: nabi doc: [^"]*">docs</a> <span class="muted">scanned</span>' "scanned docs in the versions table"
ok "docs"

req POST /api/v1/yank "${auth[@]}" --data-binary 'Yank { name: "geom", version: "0.1.0", message: "wrong areas" }'
expect_code 200 "yank"
expect_body 'Yanked { name: "geom", version: "0.1.0", yanked: true }' "yank body"
mail_to alice@example.com 'alice yanked geom 0.1.0.\nReason: wrong areas'
[ "$(git -C "$T/remote.git" log -1 --format=%s)" = "Yank geom 0.1.0" ] || fail "yank commit"
git -C "$T/remote.git" show HEAD:ge/om/geom | has 'yanked: true' || fail "yanked line"
req GET /index/ge/om/geom
has 'version: "0.1.0".*yanked: true' "$T/b" || fail "sparse index yanked line: $(cat "$T/b")"
req GET /api/v1/packages/geom
expect_body 'version: "0.1.0", yanked: true, yank_message: "wrong areas"' "yank message"
req POST /api/v1/yank "${auth[@]}" --data-binary 'Yank { name: "geom", version: "0.1.0", undo: true, message: "x" }'
expect_code 400 "unyank with a message"
req POST /api/v1/yank "${auth[@]}" --data-binary 'Yank { name: "geom", version: "0.1.0", undo: true, native: false }'
expect_code 200 "unyank"
[ "$(git -C "$T/remote.git" log -1 --format=%s)" = "Unyank geom 0.1.0" ] || fail "unyank commit"
[ "$(git -C "$T/remote.git" show HEAD:ge/om/geom | head -1 | sent)" = "$line" ] || fail "unyanked line"
req POST /api/v1/yank "${auth[@]}" --data-binary 'Yank { name: "zlib", version: "1.3.1", native: true }'
[ "$(git -C "$T/remote.git" log -1 --format=%s)" = "Yank native zlib 1.3.1" ] || fail "native yank commit"
req POST /api/v1/yank "${auth[@]}" --data-binary 'Yank { name: "geom", version: "9.9.9" }'
expect_code 404 "yank unknown"
ok "yank"

# The sparse index (`sparse+https://<host>/index`): each file of the
# pushed index commit as text, with validators.
req GET /index/ge/om/geom
expect_code 200 "sparse file"
[ "$(cat "$T/b")" = "$(git -C "$T/remote.git" show HEAD:ge/om/geom)" ] || fail "sparse file body"
[ "$(header content-type)" = "text/plain; charset=utf-8" ] || fail "sparse type: $(header content-type)"
[ "$(header cache-control)" = "public, max-age=0, s-maxage=10, must-revalidate" ] || fail "sparse cache: $(header cache-control)"
[ "$(header access-control-allow-origin)" = "*" ] || fail "sparse cors"
etag=$(header etag)
lm=$(header last-modified)
case "$etag" in \"[0-9a-f]*\") ;; *) fail "sparse etag: $etag" ;; esac
ct=$(git -C "$T/remote.git" log -1 --format=%ct)
want=$(LC_ALL=C date -u -d "@$ct" '+%a, %d %b %Y %H:%M:%S GMT' 2>/dev/null || LC_ALL=C date -u -r "$ct" '+%a, %d %b %Y %H:%M:%S GMT')
[ "$lm" = "$want" ] || fail "sparse last-modified: $lm, want $want"
rm -f "$T/b"
req GET /index/ge/om/geom -H "If-None-Match: $etag"
expect_code 304 "sparse etag 304"
[ ! -s "$T/b" ] && [ "$(header etag)" = "$etag" ] || fail "sparse 304 body or etag"
req GET /index/ge/om/geom -H "If-Modified-Since: $lm"
expect_code 304 "sparse if-modified-since 304"
[ "$(header last-modified)" = "$lm" ] || fail "sparse 304 last-modified"
req GET /index/ge/om/geom -H 'If-Modified-Since: Thu, 01 Jan 1970 00:00:00 GMT'
expect_code 200 "sparse modified since"
# If-None-Match wins over If-Modified-Since (as the client sends both).
req GET /index/ge/om/geom -H 'If-None-Match: "0000000000000000"' -H "If-Modified-Since: $lm"
expect_code 200 "sparse etag mismatch"
code=$(curl -s -I -D "$T/h" -o "$T/b" -w '%{http_code}' "$base/index/ge/om/geom")
[ "$code" = 200 ] && [ "$(header etag)" = "$etag" ] || fail "sparse HEAD: $code $(header etag)"
[ "$(header content-length)" = "$(git -C "$T/remote.git" show HEAD:ge/om/geom | wc -c | tr -d ' ')" ] || fail "sparse HEAD length: $(header content-length)"
code=$(curl -s -I -o /dev/null -w '%{http_code}' -H "If-None-Match: $etag" "$base/index/ge/om/geom")
[ "$code" = 304 ] || fail "sparse HEAD 304: $code"
req GET /index/config.nabion
expect_code 200 "sparse config"
[ "$(cat "$T/b")" = "Config { api: \"$base\" }" ] || fail "sparse config body: $(cat "$T/b")"
req GET /index/native/zl/ib/zlib
expect_code 200 "sparse native file"
has 'name: "zlib"' "$T/b" || fail "sparse native body"
req GET /index/3/n/nop
expect_code 404 "sparse missing file"
[ "$(header cache-control)" = "public, max-age=0, s-maxage=10, must-revalidate" ] || fail "sparse 404 cache"
for p in /index/ /index/.git/config /index/.git/HEAD /index/README.md /index/ge//om/geom /index/ge/om/geom/ /index/ge/om/Geom /index/x/ge/om/geom /index/native/config.nabion /index/ge/om/%2e%2e/om/geom /index/%2e%2e/index/config.nabion; do
    req GET "$p" --path-as-is
    expect_code 404 "sparse refuses $p"
done
req GET /index/../index/config.nabion --path-as-is
expect_code 404 "sparse refuses .."
req POST /index/ge/om/geom
expect_code 405 "sparse POST"
# Past INDEX_READS (2000) a minute an address gets a 429; the reads
# above count too.
for i in $(seq 2000); do printf 'url = "%s/index/x?n=%s"\noutput = "/dev/null"\n' "$base" "$i"; done >"$T/reads.curl"
curl -s -K "$T/reads.curl" -w '%{http_code}\n' >"$T/reads.codes"
has -x 404 "$T/reads.codes" && has -x 429 "$T/reads.codes" || fail "sparse rate limit: $(sort "$T/reads.codes" | uniq -c)"
req GET /index/ge/om/geom
expect_code 429 "sparse rate limit"
[ "$(header retry-after)" = 60 ] && [ "$(header cache-control)" = no-store ] || fail "sparse 429 headers"
ok "sparse index"

# Deleting: within 72 hours of its publish, while nothing depends on it;
# the number is never used again.
publish "${line//0.1.0/0.1.5}"
expect_code 200 "publish to delete"
req DELETE /api/v1/packages/geom/0.1.5
expect_code 401 "delete without a token"
req DELETE /api/v1/packages/ge-om/0.1.0 "${auth[@]}"
expect_code 409 "delete a version another package depends on"
expect_body 'geom depends on ge-om; yank it instead' "dependents refusal"
req DELETE /api/v1/packages/geom/9.9.9 "${auth[@]}"
expect_code 409 "delete a version with no publish record"
req DELETE /api/v1/packages/geom/0.1.5 "${auth[@]}"
expect_code 200 "delete"
expect_body 'Deleted { name: "geom", version: "0.1.5" }' "delete body"
[ "$(git -C "$T/remote.git" log -1 --format=%s)" = "Delete geom 0.1.5" ] || fail "delete commit"
git -C "$T/remote.git" show HEAD:ge/om/geom | has '"0.1.5"' && fail "deleted line still in the index"
grep -q 'action: "delete", target: "geom 0.1.5"' "$T/data/audit.nabion" || fail "delete audited"
mail_to alice@example.com 'alice deleted geom 0.1.5.'
publish "${line//0.1.0/0.1.5}"
expect_code 409 "republish a deleted number"
expect_body 'was deleted, and a version number is never used twice' "deleted number body"
req GET /api/v1/packages/geom/0.1.5/download
expect_code 404 "deleted archive"
# On the account page: listed while it may be deleted, asked once more.
publish "${line//0.1.0/0.1.6}"
expect_code 200 "publish to delete from the account page"
req GET /me -H "Cookie: __Host-pkg_session=$sess"
expect_body '<h2 class="t-h3" id="versions">Recent versions</h2>' "recent versions"
expect_body '<td class="mono">0.1.6</td>' "deletable version listed"
req POST /me/versions/delete -H "Cookie: __Host-pkg_session=$sess" --data "csrf=$csrf&package=geom&version=0.1.6"
expect_code 200 "delete asks first"
expect_body 'Delete geom 0.1.6?' "confirm page"
expect_body 'name="confirm" value="yes"' "confirm form"
git -C "$T/remote.git" show HEAD:ge/om/geom | has '"0.1.6"' || fail "deleted before the confirmation"
req POST /me/versions/delete -H "Cookie: __Host-pkg_session=$sess" --data "csrf=$csrf&package=geom&version=0.1.6&confirm=yes"
expect_code 303 "delete from the account page"
[ "$(header location)" = "/me#versions" ] || fail "delete location: $(header location)"
[ "$(git -C "$T/remote.git" log -1 --format=%s)" = "Delete geom 0.1.6" ] || fail "account page delete commit"
req POST /me/versions/delete -H "Cookie: __Host-pkg_session=$sess" --data "csrf=$csrf&package=ge-om&version=0.1.0&confirm=yes"
expect_code 409 "account page refuses a depended-on version"
expect_body 'yank it instead' "account page refusal says what to do"
ok "delete"

# Metadata and who did what: the public API, no token.
req GET /api/v1/packages/geom
expect_code 200 "package api"
expect_body 'Package { name: "geom", native: false, owners: \[{ id: 1001, login: "alice" }\]' "package api owners"
expect_body 'Version { version: "0.1.0", yanked: false, yank_message: none, removed: none, deps: \[\], meta: { description: "Shapes", license: "MIT", authors: \["Ann <ann@example.org>"\], keywords: \["geometry"\], categories: \["mathematics"\], metadata: { docs: { all: true } } }, has_readme: false, archive: Archive { sha256: "[0-9a-f]\{64\}", size: [0-9]*, url: "https://packages.test/api/v1/packages/geom/0.1.0/download" }, downloads: 0, recent_downloads: 0, published_by: Actor { id: 1001, login: "alice", at: [0-9]*' "package api version"
expect_body 'Version { version: "0.1.2", yanked: false, yank_message: none, removed: none, deps: \[{ name: "shapes", req: "^0.1", kind: "normal", package: "ge-om", target: "cfg(unix)" }\], meta: { description: "Shapes", categories: \["mathematics"\], has_lib: true, bin_names: \["geom-cli"\], size: 4096, future_key: { a: 1 } }, has_readme: true, archive: Archive {' "package api new fields"
expect_body 'yanked_by: Actor { id: 1001, login: "alice", at: [0-9]* }, unyanked_by: Actor { id: 1001, login: "alice"' "package api yank record"
req GET /api/v1/packages/geom/0.1.2/readme
expect_code 200 "readme api"
[ "$(header content-type)" = "text/markdown; charset=utf-8" ] || fail "readme type: $(header content-type)"
[ "$(cat "$T/b")" = "$(printf '# geom\n\nShapes, **fast**.')" ] || fail "readme text: $(cat "$T/b")"
req GET /api/v1/packages/geom/0.1.2/readme -H 'Accept: application/json'
expect_code 200 "readme json"
[ "$(header content-type)" = "application/json" ] || fail "readme json type: $(header content-type)"
expect_body '^{"name":"geom","version":"0.1.2","readme":"# geom\\n\\nShapes, \*\*fast\*\*.\\n"}$' "readme json body"
req GET /api/v1/packages/geom/0.1.0/readme
expect_code 404 "no readme"
# JSON on request, NABION by default; any origin may read.
req GET /api/v1/packages/geom -H 'Accept: application/json'
expect_code 200 "package json"
[ "$(header content-type)" = "application/json" ] || fail "package json type: $(header content-type)"
expect_body '^{"name":"geom","native":false,"owners":\[{"id":1001,"login":"alice"}\],.*"versions":\[{"version":"0.1.0","yanked":false,"yank_message":null,' "package json body"
[ "$(header access-control-allow-origin)" = "*" ] || fail "cors on a public read"
header vary | has 'Accept' || fail "vary: $(header vary)"
req GET "/api/v1/packages/geom?format=json" -H 'Accept: application/nabion'
expect_body '^{"name":"geom"' "format=json wins"
req GET /api/v1/packages/geom -H 'Accept: text/html,*/*;q=0.8'
expect_body '^Package { name: "geom"' "nabion by default"
req GET "/api/v1/packages/geom?format=xml"
expect_code 400 "bad format"
expect_body '`format` is `json` or `nabion`' "bad format says what to send"
req GET /api/v1/packages/nope -H 'Accept: application/json'
expect_code 404 "json error"
expect_body '^{"message":"package `nope` is not in the index"}$' "json error body"
[ "$(header access-control-allow-origin)" = "*" ] || fail "cors on a public error"
req GET "/api/v1/docs?format=json"
expect_body '^\[{"name":' "docs index json"
req GET /api/v1/me "${auth[@]}"
[ -z "$(header access-control-allow-origin)" ] || fail "cors on an authenticated read"
req POST /api/v1/yank "${auth[@]}" --data 'x'
[ -z "$(header access-control-allow-origin)" ] || fail "cors on a write"
req GET "/api/health?format=json"
expect_body '^{"status":"ok","nabi":"[^"]*","packages":[0-9]*}$' "health json"
req GET /api/v1
expect_code 301 "api reference redirect"
[ "$(header location)" = "/api" ] || fail "api redirect: $(header location)"
req GET /api
expect_code 200 "api reference"
expect_body '<h1 class="t-h1">Registry API</h1>' "api reference title"
req GET /api/v1/packages/geom/0.1.2/x
expect_code 404 "unknown sub-route"
# Source archives: the published commit's tree, kept at publish.
req GET /api/v1/packages/geom/0.1.0/download
expect_code 200 "archive download"
[ "$(header content-type)" = "application/gzip" ] || fail "archive type: $(header content-type)"
tar -tzf "$T/b" | has -x 'geom-0.1.0/src/lib.nabi' || fail "archive paths: $(tar -tzf "$T/b" | head -3)"
[ "$(shasum -a 256 "$T/b" | cut -d' ' -f1)" = "$(grep -o 'archive: "[0-9a-f]\{64\}"' <(db) | head -1 | cut -d'"' -f2)" ] || fail "archive digest"
# Downloads: a GET sent whole counts; a HEAD, a 304 and a 404 do not.
etag=$(header etag)
code=$(curl -s -I -o /dev/null -w '%{http_code}' "$base/api/v1/packages/geom/0.1.0/download")
[ "$code" = 200 ] || fail "HEAD download: $code"
req GET /api/v1/packages/geom/0.1.0/download -H "If-None-Match: $etag"
expect_code 304 "download revalidated"
req GET /api/v1/packages/geom/9.9.9/download
expect_code 404 "no archive"
req GET /api/v1/packages/geom
expect_body 'url: "https://packages.test/api/v1/packages/geom/0.1.0/download" }, downloads: 1, recent_downloads: 1, published_by' "one download counted"
# The daily series: the history of the days before today, then today
# as counted so far.
mkdir -p "$T/data/downloads"
printf '20000 0.1.0 7\n20000 0.0.1 2\n' > "$T/data/downloads/geom.days"
req GET '/api/v1/packages/geom/downloads?format=json'
expect_code 200 "downloads series"
[ "$(header access-control-allow-origin)" = "*" ] || fail "downloads cors"
expect_body '^{"name":"geom","days":\[{"date":"2024-10-04","downloads":9,"versions":\[{"version":"0.0.1","downloads":2},{"version":"0.1.0","downloads":7}\]},{"date":"'"$(date -u +%F)"'","downloads":1,"versions":\[{"version":"0.1.0","downloads":1}\]}\]}$' "downloads series body"
req GET /api/v1/packages/geom/downloads
expect_body '^Downloads { name: "geom", days: \[Day { date: "2024-10-04", downloads: 9' "downloads series nabion"
req GET /api/v1/packages/nope/downloads
expect_code 404 "downloads of no package"
req GET /api/v1/native/zlib/downloads
expect_code 404 "no downloads of a native package"
req GET /api/v1/native/zlib
expect_code 200 "native api"
expect_body 'meta: { license: "Zlib" }' "native api meta"
req GET /api/v1/packages/nope
expect_code 404 "unknown package api"
req POST /api/v1/packages/geom "${auth[@]}"
expect_code 405 "package api method"
ok "metadata api"

# Feeds: every package's new versions, and one package's.
await_page /feed.atom '<title>geom 0.1.0</title>'
expect_code 200 "site feed"
[ "$(header content-type)" = "application/atom+xml; charset=utf-8" ] || fail "feed type: $(header content-type)"
expect_body '<link rel="self" type="application/atom+xml" href="https://packages.nabi-lang.org/feed.atom"/>' "site feed self"
req GET /packages/geom/feed.atom
expect_code 200 "package feed"
expect_body '<entry><id>https://packages.nabi-lang.org/packages/geom/0.1.0</id><title>geom 0.1.0</title><updated>[0-9T:-]*Z</updated><author><name>alice</name></author>' "package feed entry"
has -F 'sub 0.1.0' "$T/b" && fail "another package in a package feed"
req GET /packages/geom
expect_body '<link rel="alternate" type="application/atom+xml" title="geom on Nabi packages" href="/packages/geom/feed.atom">' "feed link"
ok "feeds"

# Owners: users who logged in here, organisations and teams.
req POST /me/owners -H "Cookie: __Host-pkg_session=$sess" --data "csrf=$csrf&package=geom&login=acme"
expect_code 303 "add an organization owner"
req POST /me/owners -H "Cookie: __Host-pkg_session=$sess" --data "csrf=$csrf&package=geom&login=acme"
expect_code 409 "same owner twice"
req POST /me/owners -H "Cookie: __Host-pkg_session=$sess" --data "csrf=$csrf&package=geom&login=carol"
expect_code 400 "a user who never logged in"
expect_body "carol has not logged in to packages.nabi-lang.org yet" "never logged in body"
req POST /me/owners -H "Cookie: __Host-pkg_session=$sess" --data "csrf=$csrf&package=geom&login=nobody"
expect_code 400 "unknown GitHub name"
req POST /me/owners -H "Cookie: __Host-pkg_session=$sess" --data "csrf=$csrf&package=nope&login=acme"
expect_code 404 "owner of a package not in the index"
req POST /me/owners -H "Cookie: __Host-pkg_session=$sess" --data "csrf=$bob_csrf&package=geom&login=acme"
expect_code 403 "owner form with another session's csrf"
req POST /api/v1/owners "${auth[@]}" --data-binary 'Owner { package: "geom", login: "bob" }'
expect_code 200 "api invite a user owner"
expect_body 'Invited { package: "geom", login: "Bob" }' "api invite body"
mail_to bob@example.com 'alice invited Bob to own geom.'
mail_to alice@example.com 'alice invited Bob to own geom.'
mail_to alice@example.com 'alice listed acme as an owner of geom.'
req POST /api/v1/owners "${auth[@]}" --data-binary 'Owner { package: "geom", login: "bob" }'
expect_code 409 "invited twice"
req GET /api/v1/packages/geom
expect_body 'owners: \[{ id: 1001, login: "alice" }\], orgs' "an invited user owns nothing yet"
req GET /me -H "Cookie: __Host-pkg_session=$bob_sess"
expect_body 'action="/me/invites/accept"' "invitation on the invitee's page"
req POST /me/invites/accept -H "Cookie: __Host-pkg_session=$bob_sess" --data "csrf=$csrf&package=geom"
expect_code 403 "accept with another session's csrf"
req POST /me/invites/accept -H "Cookie: __Host-pkg_session=$bob_sess" --data "csrf=$bob_csrf&package=geom"
expect_code 303 "accept an invitation"
mail_to bob@example.com 'Bob accepted the invitation and now owns geom'
mail_to alice@example.com 'Bob accepted the invitation and now owns geom'
req POST /me/invites/accept -H "Cookie: __Host-pkg_session=$bob_sess" --data "csrf=$bob_csrf&package=geom"
expect_code 404 "accept twice"
req POST /api/v1/owners "${auth[@]}" --data-binary 'Owner { package: "geom", login: "acme/release" }'
expect_code 200 "api add a team owner"
req GET /api/v1/packages/geom
expect_body 'owners: \[{ id: 1001, login: "alice" }, { id: 1002, login: "Bob" }\], orgs: \[{ id: 4242, login: "acme" }, { id: 4242, login: "acme/release" }\]' "owners in the api"
req GET /me -H "Cookie: __Host-pkg_session=$sess"
expect_body '<td>geom</td><td><a class="who" href="https://github.com/orgs/acme/teams/release"><img class="av org"' "team owner listed"
req POST /api/v1/owners/remove "${auth[@]}" --data-binary 'Owner { package: "geom", login: "acme/release" }'
expect_code 200 "api remove an owner"
req POST /me/owners/remove -H "Cookie: __Host-pkg_session=$sess" --data "csrf=$csrf&package=geom&login=Bob"
expect_code 303 "remove a user owner"
req POST /me/owners/remove -H "Cookie: __Host-pkg_session=$sess" --data "csrf=$csrf&package=geom&login=Bob"
expect_code 404 "removed twice"
req GET /api/v1/packages/geom
expect_body 'owners: \[{ id: 1001, login: "alice" }\], orgs: \[{ id: 4242, login: "acme" }\]' "owners after removal"
ok "owners"

# Trusted publishing: a workflow's OIDC token (signed by the fake
# issuer) traded for a short-lived token scoped to the packages that
# trust that workflow.
now=$(date +%s)
# claims REPO WORKFLOW: what GitHub puts in a job's OIDC token
# (OWNER: the repository owner's id, default acme's).
claims() {
    printf '{"jti":"%s","sub":"repo:%s:ref:refs/tags/v1","aud":"%s","iss":"http://127.0.0.1:%s/oidc","repository":"%s","repository_owner_id":"%s","ref":"refs/tags/v1","actor":"carol","actor_id":"3003","run_id":"777","run_attempt":"1","workflow_ref":"%s/.github/workflows/%s@refs/tags/v1","job_workflow_ref":"%s/.github/workflows/%s@refs/tags/v1","iat":%s,"nbf":%s,"exp":%s}' \
        "$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')" "$1" "${AUD:-packages.test}" "$gh_port" "$1" "${OWNER:-4242}" "$1" "$2" "$1" "$2" "$now" "$now" "$((now + 300))"
}
mint() { curl -s --data-binary "$1" "http://127.0.0.1:$gh_port/_mint"; }
exchange() { req POST /api/v1/trusted-publishing/token --data-binary "TrustedPublishing { jwt: \"$1\" }"; }

req POST /me/trusted -H "Cookie: __Host-pkg_session=$sess" --data "csrf=$csrf&package=geom&repository=acme/geom&workflow=publish.yml"
expect_code 303 "add trusted publisher"
req POST /me/trusted -H "Cookie: __Host-pkg_session=$sess" --data "csrf=$csrf&package=geom&repository=acme/geom&workflow=publish.yml"
expect_code 409 "same trusted publisher twice"
req POST /me/trusted -H "Cookie: __Host-pkg_session=$sess" --data "csrf=$csrf&package=geom&repository=nobody/geom&workflow=publish.yml"
expect_code 400 "unknown repository"
expect_body "GitHub shows no public repository nobody/geom" "unknown repository body"
req POST /me/trusted -H "Cookie: __Host-pkg_session=$sess" --data "csrf=$csrf&package=geom&repository=acme/geom&workflow=../publish.yml"
expect_code 400 "bad workflow name"
req POST /me/trusted -H "Cookie: __Host-pkg_session=$bob_sess" --data "csrf=$bob_csrf&package=geom&repository=acme/evil&workflow=publish.yml"
expect_code 403 "not an owner"
expect_body "not open yet" "not an owner body"
req GET /me -H "Cookie: __Host-pkg_session=$sess"
expect_body '<td>geom</td><td>acme/geom</td><td>publish.yml</td>' "trusted publisher listed"
mail_to alice@example.com 'alice added a trusted publisher to geom: GitHub Actions in acme/geom, workflow publish.yml.'
expect_body '<td>seeded</td><td>acme/seeded</td><td>publish.yml</td><td><span class="muted">any</span></td><td><span class="muted">server config</span>' "seeded publisher listed"
req GET /api/v1/trusted-publishers "${auth[@]}"
expect_code 200 "trusted publishers api"
expect_body 'TrustedPublisher { package: "geom", repository: "acme/geom", owner_id: 4242, workflow: "publish.yml", environment: "", id: "[0-9a-f]*", added_by: "alice"' "trusted publishers api body"
req POST /api/v1/trusted-publishers "${auth[@]}" --data-binary 'TrustedPublisher { package: "ge-om", repository: "acme/geom", workflow: "release.yml", environment: "release" }'
expect_code 200 "trusted publisher api add"
rid=$(sed -n 's/.*id: "\([0-9a-f]*\)".*/\1/p' "$T/b")
req POST /api/v1/trusted-publishers/remove "${auth[@]}" --data-binary "Remove { id: \"$rid\" }"
expect_code 200 "trusted publisher api remove"
req POST /api/v1/trusted-publishers/remove "${auth[@]}" --data-binary "Remove { id: \"$rid\" }"
expect_code 404 "removed twice"

jwt=$(mint "$(claims acme/geom publish.yml)")
exchange "$jwt"
expect_code 200 "exchange"
expect_body 'TrustedToken { token: "pkt_[0-9a-f]\{64\}", expires: [0-9]*, packages: \["geom"\] }' "exchange body"
ttok=$(grep -o 'pkt_[0-9a-f]\{64\}' "$T/b")
grep -q "$ttok" <(db) && fail "trusted token stored in clear"
exchange "$jwt"
expect_code 401 "replayed OIDC token"
expect_body "exchanged already" "replay body"
req POST /api/v1/trusted-publishing/token --data-binary "{\"jwt\": \"$(mint "$(claims acme/geom publish.yml)")\"}"
expect_code 200 "exchange with a JSON body"
exchange "$(mint "$(AUD=evil.example claims acme/geom publish.yml)")"
expect_code 401 "audience"
expect_body 'audience=packages.test' "audience body"
exchange "$(mint "$(claims acme/geom other.yml)")"
expect_code 403 "unknown workflow"
expect_body "no package trusts acme/geom, workflow other.yml" "unknown workflow body"
exchange "$(mint "$(claims acme/geom publish.yml | sed 's/"4242"/"4243"/')")"
expect_code 403 "owner id"
exchange "${jwt%?????}AAAAA"
expect_code 401 "bad signature"
exchange "$(printf '{"alg":"none","kid":"e2e"}' | base64 | tr '+/' '-_' | tr -d '=\n').${jwt#*.}"
expect_code 401 "alg none"
exchange "$(head -c 20000 /dev/zero | tr '\0' a)"
expect_code 413 "exchange body cap"

tauth=(-H "Authorization: Bearer $ttok")
req GET /api/v1/me "${tauth[@]}"
expect_body 'Me { login: "github:acme/geom/.github/workflows/publish.yml@refs/tags/v1", publish: true }' "trusted me"
req GET /api/v1/trusted-publishers "${tauth[@]}"
expect_code 403 "trusted token manages nothing"
req GET /api/v1/me -H "Authorization: Bearer pkt_$(printf '0%.0s' $(seq 64))"
expect_code 401 "unknown trusted token"
aauth=("${auth[@]}")
auth=("${tauth[@]}")
publish "${line//0.1.0/0.0.9}" '{ description: "Shapes" }'
expect_code 200 "trusted publish"
[ "$(git -C "$T/remote.git" log -1 --format='%an <%ae>')" = "acme/geom <index@packages.nabi-lang.org>" ] || fail "trusted commit author"
publish "${line//\"geom\"/\"ge-om\"}"
expect_code 403 "trusted token scope"
req POST /api/v1/yank "${auth[@]}" --data-binary 'Yank { name: "geom", version: "0.0.9" }'
expect_code 200 "trusted yank"
req POST /api/v1/yank "${auth[@]}" --data-binary 'Yank { name: "geom", version: "0.0.9", undo: true }'
expect_code 200 "trusted unyank"
req GET /api/v1/packages/geom
expect_body 'version: "0.0.9", yanked: false, yank_message: none, removed: none, deps: \[\], meta: { description: "Shapes" }, has_readme: false, archive: Archive { sha256: "[0-9a-f]*", size: [0-9]*, url: "https://packages.test/api/v1/packages/geom/0.0.9/download" }, downloads: 0, recent_downloads: 0, published_by: Actor { id: 4242, login: "acme", at: [0-9]*, via: Via { repository: "acme/geom", workflow: "publish.yml", ref: "refs/tags/v1", run_id: "777", run_attempt: "1", owner_id: 4242 } }' "trusted publisher recorded"
expect_body 'yanked_by: Actor { id: 4242, login: "acme", at: [0-9]*, via: Via { repository: "acme/geom"' "trusted yank recorded"
# The owners' activity log on the account page: who did what to their
# packages, a trusted publish by its workflow run.
req GET /me -H "Cookie: __Host-pkg_session=$sess"
expect_body '<h2 class="t-h3" id="activity">Activity</h2>' "activity on the owner's page"
for want in '<td>alice</td><td>published 0.1.0</td>' '<td>alice</td><td>yanked 0.1.0: wrong areas</td>' '<td>alice</td><td>invited Bob to own it</td>' '<td>Bob</td><td>added owner Bob</td>' '<td>alice</td><td>removed owner Bob</td>' '<td>alice</td><td>added trusted publisher acme/geom publish.yml</td>' '<td>alice</td><td>created token narrow: publish-update, yank</td>' '<td>GitHub Actions in acme/geom (workflow publish.yml, run started by carol)</td><td>published 0.0.9</td>'; do
    expect_body "$want" "activity: $want"
done
req GET /me -H "Cookie: __Host-pkg_session=$bob_sess"
grep -q 'id="activity"' "$T/b" && fail "activity shown to a non-owner"
ok "activity"

# A version a maintainer wrote with `nabi publish --index-dir` has no metadata:
# publishing it again from the same tree fills it in.
srev=$(source_repo seeded lib.nabi)
stree=$(git -C "$T/src/seeded" rev-parse "HEAD^{tree}")
sline="Package { name: \"seeded\", version: \"0.2.0\", deps: [], source: Dep::git(\"https://example.invalid/seeded\", rev: \"$srev\"), tree: \"$stree\", yanked: false, nabi_version: \"0.2.0\" }"
git clone -q "$T/remote.git" "$T/seed" 2>/dev/null
mkdir -p "$T/seed/se/ed"
echo "$sline" > "$T/seed/se/ed/seeded"
git -C "$T/seed" add -A
git -C "$T/seed" -c user.name=t -c user.email=t@t commit -q -m "Publish seeded 0.2.0"
git -C "$T/seed" push -q origin HEAD 2>/dev/null
exchange "$(mint "$(claims acme/seeded publish.yml)")"
expect_code 200 "exchange for a seeded publisher"
auth=(-H "Authorization: Bearer $(grep -o 'pkt_[0-9a-f]\{64\}' "$T/b")")
before=$(git -C "$T/remote.git" rev-parse HEAD)
publish "$sline" '{ description: "Seeded", license: "MIT", readme_content: "# seeded\n" }'
expect_code 200 "fill in metadata"
expect_body 'seeded 0.2.0 was already in the index from this tree; its missing metadata is filled in' "fill in warning"
[ "$(git -C "$T/remote.git" rev-parse HEAD)" = "$before" ] || fail "fill in committed"
req GET /api/v1/packages/seeded
expect_body 'meta: { description: "Seeded", license: "MIT" }, has_readme: true, archive: Archive { sha256: "[0-9a-f]*", size: [0-9]*, url: "https://packages.test/api/v1/packages/seeded/0.2.0/download" }, downloads: 0, recent_downloads: 0, published_by: Actor' "filled in metadata"
echo '// changed' >> "$T/src/seeded/src/lib.nabi"
git -C "$T/src/seeded" -c user.name=t -c user.email=t@t commit -q -am change
srev2=$(git -C "$T/src/seeded" rev-parse HEAD)
stree2=$(git -C "$T/src/seeded" rev-parse "HEAD^{tree}")
publish "$(echo "$sline" | sed -e "s/$srev/$srev2/" -e "s/$stree/$stree2/")"
expect_code 409 "another tree"
expect_body "from another tree ($stree)" "another tree body"
publish "${line//0.1.0/0.1.2}"
expect_code 403 "seeded token scope"
auth=("${aauth[@]}")
publish "${line//0.1.0/0.0.9}"
expect_code 409 "published through the API is taken"

req GET /me -H "Cookie: __Host-pkg_session=$sess"
pid=$(sed -n 's|.*action="/me/trusted/\([0-9a-f]*\)/remove".*|\1|p' "$T/b" | head -1)
[ -n "$pid" ] || fail "no remove form"
req POST "/me/trusted/$pid/remove" -H "Cookie: __Host-pkg_session=$sess" --data "csrf=$csrf"
expect_code 303 "remove trusted publisher"
exchange "$(mint "$(claims acme/geom publish.yml)")"
expect_code 403 "removed publisher"
sid=$(grep -o 'seed-[0-9a-f]*' <(db) | head -1)
req POST "/me/trusted/$sid/remove" -H "Cookie: __Host-pkg_session=$sess" --data "csrf=$csrf"
expect_code 400 "seeded publisher stays"
ok "trusted publishing"

# A rejected push: 503, and the checkout back at the remote's state.
printf '#!/bin/sh\nexit 1\n' > "$T/remote.git/hooks/pre-receive"
chmod +x "$T/remote.git/hooks/pre-receive"
before=$(git -C "$T/remote.git" rev-parse HEAD)
publish "${line//0.1.0/0.2.0}"
expect_code 503 "push refused"
[ "$(git -C "$T/index" rev-parse HEAD)" = "$before" ] || fail "checkout not reset"
[ -z "$(git -C "$T/index" status --porcelain)" ] || fail "checkout dirty"
rm "$T/remote.git/hooks/pre-receive"
ok "push failure"

# The site follows the index: wait for the rebuild that has the
# publisher, not just any page (an earlier rebuild may have written it).
await_page /packages/geom 'by <a class="who" href="https://github.com/alice"'
expect_code 200 "package page after publish"
alice_av='<img class="av" src="https://avatars.githubusercontent.com/u/1001?s=48&v=4" width="24" height="24" alt="" loading="lazy" decoding="async">'
acme_av='<img class="av org" src="https://avatars.githubusercontent.com/u/4242?s=48&v=4" width="24" height="24" alt="" loading="lazy" decoding="async">'
expect_body "<h2 class=\"t-label\" id=\"owners\">Owners</h2><ul class=\"people\"><li><a class=\"who\" href=\"https://github.com/alice\" title=\"alice\">$alice_av<span>Alice Liddell</span></a></li><li><a class=\"who\" href=\"https://github.com/acme\">$acme_av<span>acme</span></a></li></ul>" "owners on the page"
expect_body 'by <a class="who" href="https://github.com/alice" title="alice"><img class="av" src="https://avatars.githubusercontent.com/u/1001?s=32&v=4"' "publisher on the page"
expect_body 'id="published-by">Published by</h2>' "several publishers"
req GET /packages/geom -H "Cookie: __Host-pkg_session=$sess"
expect_body 'aria-label="Account menu of alice"><img class="av" src="https://avatars.githubusercontent.com/u/1001?s=40&v=4"' "header avatar on a package page"
for _ in $(seq 50); do
    req GET /packages/geom/versions
    grep -q 'via GitHub Actions' "$T/b" && break
    sleep 0.2
done
expect_body '<td class="by"><span class="via" title="acme via GitHub Actions (acme/geom, publish.yml)"><a class="who" href="https://github.com/acme"><img class="av" src="https://avatars.githubusercontent.com/u/4242?s=32&v=4" width="16" height="16" alt="" loading="lazy" decoding="async"><span>acme</span></a></span></td>' "trusted publisher on the versions page"
expect_body '<td class="num">4.0 KiB</td><td class="num" title="[0-9,]* in the last 90 days">[0-9,]*</td><td><span title="nabi 0.2.0 or a later 0.2.x">0.2.0+</span></td>' "size, downloads and nabi_version on the versions page"
expect_body '<th scope="col" class="num">Downloads</th>' "downloads column"
req GET /packages/geom/0.0.9
expect_body '<dt>Published</dt><dd><time datetime="[0-9T:Z-]*">[0-9-]* [0-9:]* UTC</time> by <a class="who" href="https://github.com/acme"><img class="av" src="https://avatars.githubusercontent.com/u/4242?s=32&v=4" width="16" height="16" alt="" loading="lazy" decoding="async"><span>acme</span></a> via GitHub Actions (<a href="https://github.com/acme/geom">acme/geom</a>, <a href="https://github.com/acme/geom/actions/runs/777"' "trusted publisher on the version page"
# The refused push above asked for a rebuild from the reset checkout.
for _ in $(seq 100); do
    req GET /packages/geom
    grep -q '<dt>Category</dt>' "$T/b" && break
    sleep 0.1
done
expect_body '<dt>Category</dt><dd class="kws"><a href="/categories/mathematics">mathematics</a></dd>' "categories on the page"
expect_body '<p>Shapes, <strong>fast</strong>.</p>' "published README rendered"
await_page /packages/geom/dependencies 'href="/packages/ge-om">ge-om</a>'
expect_body 'href="/packages/ge-om">ge-om</a> <span class="muted">as</span> <span class="mono">shapes</span> <span class="tag" title="only for this target">cfg(unix)</span>' "rename and target on the page"
req GET /packages/geom/0.1.0
expect_code 200 "version page"
expect_body 'rel="canonical" href="[^"]*/packages/geom/0.1.0"' "version canonical"
req GET /packages/Geom/0.1.0
expect_code 301 "name case"
[ "$(header location)" = "/packages/geom/0.1.0" ] || fail "name case location: $(header location)"
req GET /packages/gem
expect_code 404 "missing package"
expect_body "No package named gem" "missing package body"
expect_body 'href="/packages/geom"' "closest name"
req GET "/packages?q=geo&sort=name"
expect_code 200 "search"
expect_body "<title>Search: geo - " "search title"
expect_body '<option value="name" selected>' "search sort"
req GET "/packages?q=nothing-like-it"
expect_body "No packages match" "no results"
req GET "/packages?q=gemo"
expect_code 200 "typo search"
expect_body 'Showing results for <a class="fixed" href="/packages?q=geom"><q>geom</q></a>' "typo corrected"
expect_body '<b class="nm"><mark>geom</mark></b>' "typo results"
req GET /packages/geom/badge.svg
expect_code 200 "badge"
[ "$(header content-type)" = "image/svg+xml" ] || fail "badge type: $(header content-type)"
[ "$(header cache-control)" = "public, max-age=0, s-maxage=86400, stale-if-error=86400" ] || fail "badge cache: $(header cache-control)"
expect_body '<title>geom: v[0-9.]* on packages.nabi-lang.org</title>' "badge title"
req GET /packages/geom
expect_body '<dt>Badge</dt><dd class="badge"><img src="/packages/geom/badge.svg"' "badge on the page"
# A rebuild may be under way: ask again until the category is there.
for _ in $(seq 100); do
    req GET /categories
    grep -q 'href="/categories/mathematics"' "$T/b" && break
    sleep 0.1
done
expect_code 200 "categories"
expect_body '<a href="/categories/mathematics">Mathematics</a><span class="ct">' "category count"
req GET /categories/mathematics
expect_code 200 "category page"
expect_body 'href="/packages/geom"' "category lists the package"
req GET /categories/mathematics/
expect_code 301 "category trailing slash"
req GET /keywords
expect_code 200 "keywords"
expect_body '<h1 class="t-h2">Keywords</h1>' "keywords title"
req GET /packages/geom/0.1.0
expect_body '<a href="/packages?q=geometry">geometry</a>' "an old version's keyword searches"
await_page /sitemap.xml '<loc>https://packages.nabi-lang.org/categories/mathematics</loc>'
expect_body '<loc>https://packages.nabi-lang.org/categories/mathematics</loc>' "category in the sitemap"
grep -Eq '<loc>https://packages.nabi-lang.org/packages/geom</loc><lastmod>20[0-9]{2}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}Z</lastmod>' "$T/site/public/sitemap.xml" || fail "lastmod in the sitemap"
grep -q '<script type="application/ld+json">{"@context":"https://schema.org","@type":"SoftwareSourceCode","name":"geom","url":"https://packages.nabi-lang.org/packages/geom"' "$T/site/public/packages/geom.html" || fail "SoftwareSourceCode"
grep -q '"@type":"BreadcrumbList","itemListElement":\[{"@type":"ListItem","position":1,"name":"Packages"' "$T/site/public/packages/geom/versions.html" || fail "BreadcrumbList"
# An executable alone: no Docs tab, `nabi install` in the box, a bin tag.
req GET /packages/app
expect_code 200 "executable page"
expect_body '>nabi install</button>' "install tab"
expect_body '<span class="p" aria-hidden="true">$ </span>nabi install app</code>' "install command"
grep -o 'aria-label="Package sections">.*</nav>' "$T/b" | has '>Docs<' && fail "Docs tab of an executable"
grep -q 'nabi add app' "$T/b" && fail "nabi add of an executable"
expect_body '<span class="tag" title="[^"]*">not verified</span>' "source not verified"
req GET /packages/app
grep -q '>Docs <span' "$T/b" && fail "an executable has no Docs tab"
req GET "/packages?q=app"
expect_body '<span class="tag bin" title="[^"]*">bin</span>' "bin tag in the list"
ok "site rebuilt"

# README images through the proxy: signed addresses on the page, fetched
# from public hosts only, images only, at most 5 MiB, cached for good,
# no cookie or referrer passed either way.
pics_rev=$(source_repo pics lib.nabi)
pics_line=${line//example.invalid\/geom/example.invalid\/pics}
pics_line=${pics_line//\"geom\"/\"pics\"}
pics_line=${pics_line//$rev/$pics_rev}
pics_line=${pics_line//$tree/$(git -C "$T/src/pics" rev-parse "HEAD^{tree}")}
readme='# pics\n\n![logo](http://img.invalid/img/logo.svg) ![moved](http://img.invalid/img/moved.svg) ![page](http://img.invalid/img/page) ![big](http://img.invalid/img/big.png) ![inside](http://127.0.0.1/img/logo.svg)\n'
publish "$pics_line" "{ description: \"Pictures\", readme_content: \"$readme\" }"
expect_code 200 "publish a readme with images"
for _ in $(seq 100); do grep -q 'src="/img/' "$T/site/public/packages/pics.html" 2>/dev/null && break; sleep 0.1; done
grep -q 'img.invalid' "$T/site/public/packages/pics.html" && fail "an image linked directly with the proxy on"
hexof() { printf %s "$1" | od -An -tx1 | tr -d ' \n'; }
img_at() { grep -o "src=\"/img/[0-9a-f]\{32\}/$(hexof "$1")\"" "$T/site/public/packages/pics.html" | head -1 | sed -e 's/^src="//' -e 's/"$//'; }
logo=$(img_at http://img.invalid/img/logo.svg)
[ -n "$logo" ] || fail "no signed image address: $(grep -o '<img [^>]*>' "$T/site/public/packages/pics.html" | head -3)"
req GET "$logo" -H "Cookie: __Host-pkg_session=$sess" -H "Referer: https://packages.test/packages/pics"
expect_code 200 "proxied image"
[ "$(header content-type)" = "image/svg+xml" ] || fail "image type: $(header content-type)"
[ "$(header cache-control)" = "public, max-age=31536000, immutable" ] || fail "image cache: $(header cache-control)"
header content-security-policy | has "sandbox" || fail "image csp: $(header content-security-policy)"
[ -z "$(header set-cookie)" ] || fail "the image host's cookie passed on"
expect_body '<svg xmlns' "image body"
seen=$(curl -s "http://127.0.0.1:$gh_port/_img" | grep -c 'GET /img/logo.svg')
req GET "$logo"
expect_code 200 "cached image"
[ "$(curl -s "http://127.0.0.1:$gh_port/_img" | grep -c 'GET /img/logo.svg')" = "$seen" ] || fail "a cached image fetched again"
curl -s "http://127.0.0.1:$gh_port/_img" | grep 'GET /img/logo.svg' | has -i 'cookie:\|referer:' && fail "cookie or referrer sent to the image host"
ls "$T/data/img-cache" | has '\.type$' || fail "image cache on disk"
req GET "$(img_at http://img.invalid/img/moved.svg)"
expect_code 200 "redirected image"
req GET "$(img_at http://img.invalid/img/page)"
expect_code 415 "not an image"
expect_body 'is not an image (Content-Type `text/html`)' "not an image body"
req GET "$(img_at http://img.invalid/img/big.png)"
expect_code 413 "image size cap"
req GET "$(img_at http://127.0.0.1/img/logo.svg)"
expect_code 403 "an image on an internal address"
expect_body 'has no address on the public internet' "internal image body"
req GET "/img/$(printf '0%.0s' $(seq 32))/$(hexof http://img.invalid/img/logo.svg)"
expect_code 404 "unsigned image address"
req GET /packages/pics
header content-security-policy | has "img-src 'self' data: https://avatars.githubusercontent.com;" || fail "page csp with the proxy: $(header content-security-policy)"
ok "image proxy"

# Korean: every page at /ko/.., its chrome in Korean, the package's own
# text as written; a language menu to the same page, hreflang links,
# the sitemap; login and the account pages under /ko.
req GET /ko
expect_code 200 "korean home"
expect_body '<html lang="ko" class="nb lt">' "korean lang"
expect_body '<h1 class="t-h1">Nabi 패키지</h1>' "korean home title"
expect_body '<a href="/ko/packages">둘러보기</a>' "korean nav"
expect_body '<a href="https://nabi-lang.org/ko" title="nabi-lang.org">홈</a>' "home link"
expect_body '<details class="lang-menu"><summary class="ib" aria-label="언어"' "korean language menu"
expect_body '<a href="/" hreflang="en" lang="en">' "language menu to english"
expect_body '<link rel="alternate" hreflang="en" href="https://packages.nabi-lang.org/">' "hreflang en"
expect_body '<link rel="alternate" hreflang="ko" href="https://packages.nabi-lang.org/ko">' "hreflang ko"
expect_body '<link rel="alternate" hreflang="x-default" href="https://packages.nabi-lang.org/">' "hreflang x-default"
expect_body 'href="/ko/login"><span class="wide">GitHub로 </span>로그인</a>' "korean login button"
expect_body '<footer class="foot" lang="ko">' "korean footer"
req GET /
expect_body '<a href="/ko" hreflang="ko" lang="ko">' "language menu to korean"
expect_body '<a href="https://nabi-lang.org" title="nabi-lang.org">Home</a>' "english home link"
req GET /ko/packages/geom
expect_code 200 "korean package page"
expect_body '<h2 class="t-label">설치</h2>' "korean install label"
expect_body '<a href="/ko/packages/geom/versions">버전<span class="ct">' "korean tab"
expect_body '<article class="prose md readme" lang="en">' "readme as written"
expect_body 'action="/ko/packages"' "korean search box"
expect_body '<link rel="canonical" href="https://packages.nabi-lang.org/ko/packages/geom">' "korean canonical"
expect_body '<a href="/packages/geom" hreflang="en" lang="en">' "same page in english"
req GET /ko/packages/geom/versions
expect_code 200 "korean versions tab"
expect_body '<th scope="col">공개한 사람</th>' "korean versions table"
req GET "/ko/packages?q=geom"
expect_code 200 "korean search"
expect_body '<q>geom</q>에 맞는 패키지' "korean search note"
expect_body '<a href="/packages?q=geom" hreflang="en" lang="en">' "language menu keeps the search"
req GET /ko/packages/nope
expect_code 404 "korean missing package"
expect_body 'nope(이)라는 패키지가 없습니다' "korean missing package body"
req GET /ko/nope
expect_code 404 "korean 404"
expect_body '페이지를 찾을 수 없습니다' "korean 404 body"
for page in publishing api policy categories keywords; do
    req GET "/ko/$page"
    expect_code 200 "korean $page"
    expect_body '<html lang="ko"' "korean $page lang"
done
req GET /ko/publishing
expect_body '<h1 class="t-h1">패키지 사용과 공개</h1>' "korean guide"
grep -Eq '<loc>https://packages.nabi-lang.org/ko/packages/geom</loc><lastmod>' "$T/site/public/sitemap.xml" || fail "korean page in the sitemap"
# Logging in from a Korean page comes back to the Korean account page.
req GET /ko/login
expect_code 303 "korean login"
state=$(cookie_of __Host-pkg_state)
curl -s -o /dev/null "$(header location)&as=admin"
req GET "/auth/github/callback?code=admin&state=$state" -H "Cookie: __Host-pkg_state=$state"
expect_code 303 "korean callback"
[ "$(header location)" = "/ko/me" ] || fail "korean login location: $(header location)"
ko_sess=$(cookie_of __Host-pkg_session)
req GET /ko/me -H "Cookie: __Host-pkg_session=$ko_sess"
expect_code 200 "korean account page"
expect_body '<h1 class="t-h1">계정</h1>' "korean account title"
expect_body 'action="/ko/me/tokens"' "korean token form"
expect_body '<h2 class="t-h3" id="sessions">세션</h2>' "korean sessions"
ko_csrf=$(sed -n 's/.*name="csrf" value="\([0-9a-f]*\)".*/\1/p' "$T/b" | head -1)
req POST /ko/me/tokens -H "Cookie: __Host-pkg_session=$ko_sess" --data "csrf=$ko_csrf&name=ko&days=400"
expect_code 400 "korean form refusal"
expect_body '잘못된 토큰 기간' "korean refusal title"
req POST /ko/me/owners -H "Cookie: __Host-pkg_session=$ko_sess" --data "csrf=$ko_csrf&package=geom&login=a/b/c"
expect_code 400 "korean refusal of an api message"
expect_body '소유자를 추가하지 못했습니다' "korean title over the api message"
req POST /ko/me/notices -H "Cookie: __Host-pkg_session=$ko_sess" --data "csrf=$ko_csrf&notify=on&kind-yank=on&kind-owners=on&kind-trusted=on&kind-token=on&kind-advisory=on"
expect_code 303 "korean notices"
[ "$(header location)" = "/ko/me#notices" ] || fail "korean notices location: $(header location)"
req GET /ko -H "Cookie: __Host-pkg_session=$ko_sess"
expect_body 'aria-label="alice 계정 메뉴"' "korean account menu"
expect_body '<a href="/ko/me">계정</a><form method="post" action="/ko/logout">' "korean account menu links"
req POST /ko/logout -H "Cookie: __Host-pkg_session=$ko_sess" --data "csrf=$ko_csrf"
expect_code 303 "korean logout"
[ "$(header location)" = "/ko" ] || fail "korean logout location: $(header location)"
req GET /ko/me
expect_code 303 "korean account page logged out"
[ "$(header location)" = "/ko/login" ] || fail "korean account page login location: $(header location)"
ok "korean pages"

# Sources the server will not fetch, and commits a repository does not
# hold on a branch or tag (as GitHub serves a fork's commits through the
# parent's address).
publish "${line//example.invalid/127.0.0.1}"
expect_code 400 "ip source"
expect_body "is an IP address" "ip source body"
publish "${line//example.invalid/localhost}"
expect_code 400 "localhost source"
loose=$(cd "$T/src/geom" && echo 'pub fn g() -> i32 { 2 }' > src/loose.nabi && git add -A && git -c user.name=t -c user.email=t@t commit -q -m loose && git rev-parse HEAD)
loose_tree=$(git -C "$T/src/geom" rev-parse "HEAD^{tree}")
git -C "$T/src/geom" reset -q --hard HEAD~1
publish "$(echo "${line//0.1.0/0.5.0}" | sed -e "s/$rev/$loose/" -e "s/$tree/$loose_tree/")"
expect_code 400 "commit on no branch"
grep -q 'is on no branch or tag\|cannot fetch' "$T/b" || fail "commit on no branch body: $(cat "$T/b")"
# A source that never answers holds no lock: logins, pages and the API
# go on while its publish waits for git's time limit.
if command -v python3 >/dev/null; then
    slow_line=${line//example.invalid/slow.invalid}
    (curl -s -o "$T/slow.b" -w '%{http_code}' -X POST "${auth[@]}" --data-binary "Publish { entry: $slow_line }" "$base/api/v1/publish" > "$T/slow.code") &
    slow=$!
    sleep 1
    t0=$(date +%s)
    req GET /api/v1/me "${auth[@]}"
    expect_code 200 "api while a source hangs"
    req POST /me/tokens -H "Cookie: __Host-pkg_session=$sess" --data "csrf=$csrf&name=during"
    expect_code 200 "account form while a source hangs"
    req GET /login
    expect_code 303 "login while a source hangs"
    [ $(( $(date +%s) - t0 )) -le 3 ] || fail "requests waited on the hanging source"
    req POST /api/v1/publish "${auth[@]}" --data-binary "Publish { entry: $slow_line }"
    expect_code 409 "a second publish from the same source"
    wait "$slow"
    [ "$(cat "$T/slow.code")" = 400 ] && grep -q "cannot fetch https://slow.invalid/geom" "$T/slow.b" || fail "hanging source: $(cat "$T/slow.code") $(cat "$T/slow.b")"
fi
ok "source checks"

# Moderation: the admins lock accounts, take packages down and approve
# names, through the admin API; each change is in audit.nabion.
req GET /api/v1/admin "${auth[@]}"
expect_code 200 "moderation list"
expect_body 'Moderation { locked: \[\], removed: \[\], approved: \[\] }' "moderation list body"
req POST /api/v1/admin/lock "${auth[@]}" --data-binary 'Lock { id: 1001, reason: "x" }'
expect_code 400 "an admin is not locked"
req POST /api/v1/admin/lock "${auth[@]}" --data-binary 'Lock { id: 1002 }'
expect_code 400 "a lock needs a reason"
req POST /api/v1/admin/lock "${auth[@]}" --data-binary 'Lock { id: 1002, reason: "spam" }'
expect_code 200 "lock an account"
req GET /me -H "Cookie: __Host-pkg_session=$bob_sess"
expect_code 303 "a locked account's session ends"
authorize user
req GET "/auth/github/callback?code=user&state=$state" -H "Cookie: __Host-pkg_state=$state"
expect_code 403 "a locked account cannot log in"
expect_body "locked this account: spam" "locked login body"
req POST /api/v1/admin/lock "${auth[@]}" --data-binary 'Lock { id: 1002, undo: true }'
expect_code 200 "unlock"
req POST /api/v1/admin/takedown "${auth[@]}" --data-binary 'Takedown { name: "ge-om", reason: "malware" }'
expect_code 200 "take a package down"
expect_body 'TakenDown { name: "ge-om", version: "", removed: true, yanked: 1 }' "takedown body"
git -C "$T/remote.git" show HEAD:ge/-o/ge-om | has 'yanked: true' || fail "taken down and yanked"
req GET /api/v1/packages/ge-om
expect_code 451 "taken down api"
expect_body "taken down by the registry: malware" "taken down api body"
for _ in $(seq 100); do [ -f "$T/site/public/packages/ge-om.html" ] || break; sleep 0.1; done
req GET /packages/ge-om
expect_code 404 "taken down page"
req POST /api/v1/admin/approve "${auth[@]}" --data-binary 'Approve { name: "geometry" }'
expect_code 200 "approve a name"
req POST /api/v1/admin/takedown "${auth[@]}" --data-binary 'Takedown { name: "ge-om", undo: true }'
expect_code 200 "restore"
req GET /api/v1/packages/ge-om
expect_code 200 "restored api"
grep -q 'action: "takedown", target: "ge_om", reason: "malware"' "$T/data/audit.nabion" || fail "audit: $(cat "$T/data/audit.nabion")"
# Five moderation steps; the accounts' own changes are logged beside them.
[ "$(grep '^Audit' "$T/data/audit.nabion" | grep -cvE 'action: "(login|logout|logout-all|notices|token-[a-z]+|owner-[a-z]+|invite-[a-z]+|trusted-[a-z]+|delete)"')" = 5 ] || fail "audit lines: $(cat "$T/data/audit.nabion")"
ls "$T/data/backup/" | has '^registry-[0-9]\{10\}\.sqlite3$' || fail "db snapshot"
ok "moderation"

# Official packages: a version is official when a trusted publisher in
# a repository of the nabi-lang organization (5151 here) publishes it.
# Official names are protected; the site shows the mark, ranks official
# packages first among equals and filters on them.
aauth=("${auth[@]}")
# trusted_token REPO [OWNER]: a token from that repository's workflow.
trusted_token() {
    exchange "$(mint "$(OWNER=${2:-4242} claims "$1" publish.yml)")"
    expect_code 200 "exchange for $1"
    auth=(-H "Authorization: Bearer $(grep -o 'pkt_[0-9a-f]\{64\}' "$T/b")")
}
# entry NAME VERSION: an index entry for $T/src/NAME at its HEAD.
entry() {
    echo "Package { name: \"$1\", version: \"$2\", deps: [], source: Dep::git(\"https://example.invalid/$1\", rev: \"$(git -C "$T/src/$1" rev-parse HEAD)\"), tree: \"$(git -C "$T/src/$1" rev-parse "HEAD^{tree}")\", yanked: false, nabi_version: \"0.1.0\" }"
}
source_repo units lib.nabi >/dev/null
uline=$(entry units 0.1.0)
publish "${uline//yanked: false/yanked: false, official: true}"
expect_code 400 "official sent with a publish"
expect_body '`official` is set by the registry' "official sent body"
for x in nabi-lang/units acme/linalq acme/linalg nabi-lang/linalq; do
    req POST /api/v1/trusted-publishers "${auth[@]}" --data-binary "TrustedPublisher { package: \"${x#*/}\", repository: \"$x\", workflow: \"publish.yml\" }"
    expect_code 200 "trusted publisher $x"
done
trusted_token nabi-lang/units 5151
publish "$uline" '{ description: "Units of measure" }'
expect_code 200 "publish from the organization"
[ "$(git -C "$T/remote.git" show HEAD:un/it/units | sent)" = "${uline% \}}, official: true }" ] || fail "official line: $(git -C "$T/remote.git" show HEAD:un/it/units)"
req GET /api/v1/packages/units
expect_body 'unyanked_by: none, official: true }\], official: true, downloads: 0, recent_downloads: 0 }' "official in the api"
expect_body 'published_by: Actor { id: 5151, login: "nabi-lang"' "an official version is the organization's"
sed -n '/name: "units",/,/^        Release {/p' <(db) | has 'official: true' || fail "official release record"
# An admin's publish is not the organization's.
auth=("${aauth[@]}")
publish "$(entry units 0.1.1)"
expect_code 200 "admin publishes units"
git -C "$T/remote.git" show HEAD:un/it/units | tail -1 | has official && fail "a version from outside the organization marked official"
git -C "$T/remote.git" show HEAD:un/it/units | head -1 | has ', official: true }$' || fail "earlier version changed"
req GET /api/v1/packages/units
expect_body 'official: false }\], official: false, downloads: 0, recent_downloads: 0 }' "the latest version decides"
trusted_token nabi-lang/units 5151
publish "$(entry units 0.1.2)"
expect_code 200 "organization publishes again"
# Names: an official one is the organization's, a look-alike needs approval.
source_repo linalq lib.nabi >/dev/null
source_repo linalg lib.nabi >/dev/null
trusted_token acme/linalq
publish "$(entry linalq 0.1.0)"
expect_code 403 "look-alike of an official name"
expect_body 'too close to `linalg`, an official Nabi package' "look-alike body"
qauth=("${auth[@]}")
trusted_token acme/linalg
publish "$(entry linalg 0.1.0)"
expect_code 403 "an official name"
expect_body 'is the name of an official Nabi package' "official name body"
req POST /api/v1/admin/approve "${aauth[@]}" --data-binary 'Approve { name: "linalq" }'
expect_code 200 "approve a look-alike"
auth=("${qauth[@]}")
publish "$(entry linalq 0.1.0)"
expect_code 200 "approved look-alike"
git -C "$T/remote.git" show HEAD:li/na/linalq | has official && fail "a third-party line marked official"
# Moved into the organization: its next version is official, the first keeps its line.
trusted_token nabi-lang/linalq 5151
publish "$(entry linalq 0.2.0)"
expect_code 200 "publish after the move"
[ "$(git -C "$T/remote.git" show HEAD:li/na/linalq | grep -c ', official: true }$')" = 1 ] || fail "only the moved version is official"
auth=("${aauth[@]}")
for _ in $(seq 100); do grep -q 'class="official"' "$T/site/public/packages/linalq.html" 2>/dev/null && curl -s "$base/api/v1/search?q=units&format=json" | has '"name":"units",[^}]*"official":true' && break; sleep 0.2; done
req GET /packages/units
expect_body '<h1>units</h1><span class="ver">0.1.2</span><span class="official" title="Published from the nabi-lang organization">' "badge on the package page"
expect_body '</svg>Official</span>' "badge has a word"
expect_body 'Official: <code class="ic">use units::..;</code> alone is enough, the first build adds it.' "use alone on an official package"
req GET /packages/geom
grep -q 'class="official"' "$T/b" && fail "badge on a third-party package"
grep -q 'alone is enough' "$T/b" && fail "use alone on a third-party package"
req GET /
expect_body 'id="official">Official packages</h2>' "official section on the home page"
expect_body 'href="/packages/units"><span class="nl"><b class="nm">units</b>' "official package on the home page"
req GET "/api/v1/search?q=units&format=json"
expect_body '"name":"units",[^}]*"official":true' "official in the search"
req GET "/packages?q=official:yes"
expect_code 200 "official filter"
expect_body '<title>Official packages - ' "official filter title"
expect_body 'href="/packages/units"' "official filter lists units"
grep -q 'href="/packages/geom"\|href="/packages/shapes"' "$T/b" && fail "official filter lists others"
req GET "/packages?q=official:no"
grep -q 'href="/packages/units"' "$T/b" && fail "official:no lists units"
# `n` matches the names units and linalq alike: the official one comes first.
req POST /api/v1/yank "${aauth[@]}" --data-binary 'Yank { name: "linalq", version: "0.2.0" }'
expect_code 200 "yank the official linalq"
for _ in $(seq 100); do grep -q 'class="official"' "$T/site/public/packages/linalq.html" 2>/dev/null || break; sleep 0.2; done
req GET "/packages?q=n"
first=$(grep -o 'href="/packages/\(units\|linalq\)"' "$T/b" | head -1)
[ "$first" = 'href="/packages/units"' ] || fail "official first among equals: $first"
expect_body '<b class="nm">u<mark>n</mark>its</b><span class="official"' "badge in search results"
ok "official packages"

# Revoking a token, and logging out.
req GET /me -H "Cookie: __Host-pkg_session=$sess"
tid=$(sed -n 's|.*action="/me/tokens/\([0-9a-f]*\)/revoke".*|\1|p' "$T/b" | head -1)
[ -n "$tid" ] || fail "no revoke form"

# Removing alice from the admins takes her power at once: her token,
# her account page and the trusted publishers she added. The seeded
# publisher keeps working.
req POST /me/trusted -H "Cookie: __Host-pkg_session=$sess" --data "csrf=$csrf&package=geom&repository=acme/geom&workflow=publish.yml"
expect_code 303 "admin adds a trusted publisher"
kill "$server"; wait "$server" 2>/dev/null || true
start_server 1002
req GET /api/v1/me "${auth[@]}"
expect_code 403 "demoted token"
expect_body 'Publishing is not open yet' "demoted token body"
publish "${line//0.1.0/0.3.0}"
expect_code 403 "demoted publish"
req POST /api/v1/yank "${auth[@]}" --data-binary 'Yank { name: "geom", version: "0.1.0" }'
expect_code 403 "demoted yank"
req POST /api/v1/trusted-publishers "${auth[@]}" --data-binary 'TrustedPublisher { package: "geom", repository: "acme/geom", workflow: "other.yml" }'
expect_code 403 "demoted trusted publisher api"
req POST /me/tokens -H "Cookie: __Host-pkg_session=$sess" --data "csrf=$csrf&name=again"
expect_code 403 "demoted token create"
exchange "$(mint "$(claims acme/geom publish.yml)")"
expect_code 403 "a non-admin's trusted publisher"
exchange "$(mint "$(claims acme/seeded publish.yml)")"
expect_code 200 "seeded publisher while closed"
kill "$server"; wait "$server" 2>/dev/null || true
# Mail off as well: notices go to the log.
extra_env=(PACKAGES_REQUIRE_2FA=0 PACKAGES_MAIL_FROM=)
start_server 1001
login no2fa
expect_body 'Logged in with GitHub as <a href="https://github.com/dave"><strong>dave</strong></a>' "login without 2fa when not required"
expect_body "GitHub gave no verified primary email address" "no verified address"
expect_body 'This server sends no mail' "mail off on the account page"
login admin
req POST /me/tokens -H "Cookie: __Host-pkg_session=$sess" --data "csrf=$csrf&name=offline"
expect_code 200 "token while mail is off"
for _ in $(seq 20); do grep -q 'publish token offline created' "$T/server.log" && break; sleep 0.1; done
grep -q 'mail (off; set PACKAGES_MAIL_FROM and PACKAGES_SES_REGION to send) to account 1001: \[packages.test\] publish token offline created' "$T/server.log" || fail "mail logged while off"
mails | has -F 'publish token offline created' && fail "mail sent while off"
# The hourly cap, and publish notices stayed off.
[ "$(mails | grep -cF '"ToAddresses":["alice@example.com"]')" -le 20 ] || fail "more than 20 mails an hour"
mails | grep -F '"ToAddresses":["alice@example.com"]' | has -F 'published ge-om' && fail "publish notice while off"
grep 'mail: not sent' "$T/server.log" && fail "a mail was not sent"
grep -q 'mail: sent to account 1002: \[packages.test\] Bob invited to own geom' "$T/server.log" || fail "sent mails logged by account"

# A token limited to other packages publishes nothing else.
req POST /api/v1/publish -H "Authorization: Bearer $one" --data-binary "Publish { entry: ${line//0.1.0/0.4.0} }"
expect_code 403 "limited token, other package"
req POST "/me/tokens/$tid/revoke" -H "Cookie: __Host-pkg_session=$sess" --data "csrf=$csrf"
expect_code 303 "revoke"
req GET /api/v1/me "${auth[@]}"
expect_code 401 "revoked token"
req POST /logout -H "Cookie: __Host-pkg_session=$sess" --data "csrf=$csrf"
expect_code 303 "logout"
req GET /me -H "Cookie: __Host-pkg_session=$sess"
expect_code 303 "logged out"
for a in login logout token-revoke owner-add trusted-add; do
    grep -q "action: \"$a\"" "$T/data/audit.nabion" || fail "audited: $a"
done
ok "revoke and logout"

# Sessions: each listed with its browser; one ends another, then all end.
login admin
first=$sess
login admin
expect_body '<h2 class="t-h3" id="sessions">Sessions</h2>' "sessions listed"
expect_body '<td>curl <span class="tag">this session</span></td>' "this session"
n=$(grep -c 'action="/me/sessions/[0-9a-f]*/logout"' "$T/b")
[ "$n" -ge 2 ] || fail "sessions listed: $n"
oid=$(grep -v 'this session' "$T/b" | sed -n 's|.*action="/me/sessions/\([0-9a-f]*\)/logout".*|\1|p' | head -1)
[ -n "$oid" ] || fail "no other session"
req POST "/me/sessions/$oid/logout" -H "Cookie: __Host-pkg_session=$sess" --data "csrf=$csrf"
expect_code 303 "log out another session"
[ "$(header location)" = "/me#sessions" ] || fail "log out another session location: $(header location)"
req GET /me -H "Cookie: __Host-pkg_session=$sess"
[ "$(grep -c 'action="/me/sessions/[0-9a-f]*/logout"' "$T/b")" = $((n - 1)) ] || fail "session not ended"
req POST "/me/sessions/$oid/logout" -H "Cookie: __Host-pkg_session=$sess" --data "csrf=$csrf"
expect_code 404 "a session ended already"
req POST /me/sessions/logout-all -H "Cookie: __Host-pkg_session=$sess" --data "csrf=$first"
expect_code 403 "log out everywhere with a wrong csrf"
req POST /me/sessions/logout-all -H "Cookie: __Host-pkg_session=$sess" --data "csrf=$csrf"
expect_code 303 "log out everywhere"
[ "$(header location)" = "/" ] || fail "log out everywhere location: $(header location)"
cookie_of __Host-pkg_session | has . && fail "session cookie kept"
for c in "$first" "$sess"; do
    req GET /me -H "Cookie: __Host-pkg_session=$c"
    expect_code 303 "logged out everywhere"
done
grep -q 'action: "logout-all"' "$T/data/audit.nabion" || fail "audited: logout-all"
ok "sessions"

# Advisories: an owner drafts one on their package, an admin publishes
# it (the owners are told), the affected versions' pages say so and the
# public API answers OSV JSON; an admin withdraws it.
kill "$server"; wait "$server" 2>/dev/null || true
extra_env=(PACKAGES_REQUIRE_2FA=0 PACKAGES_MAIL_FROM= PACKAGES_OPEN_PUBLISHING=1)
start_server 1001
login admin
req POST /me/tokens -H "Cookie: __Host-pkg_session=$sess" --data "csrf=$csrf&name=sec&$all_scopes"
sec=(-H "Authorization: Bearer $(grep -o 'pkg_[0-9a-f]\{64\}' "$T/b" | head -1)")
req POST /api/v1/owners "${sec[@]}" --data-binary 'Owner { package: "geom", login: "bob" }'
expect_code 200 "invite an owner for advisories"
login user
req POST /me/invites/accept -H "Cookie: __Host-pkg_session=$sess" --data "csrf=$csrf&package=geom"
expect_code 303 "an owner for advisories"
req POST /me/tokens -H "Cookie: __Host-pkg_session=$sess" --data "csrf=$csrf&name=sec&scopes=1&scope-owners=on"
expect_code 200 "owner token"
bsec=(-H "Authorization: Bearer $(grep -o 'pkg_[0-9a-f]\{64\}' "$T/b" | head -1)")
adv='{"summary":"Path traversal in Shape::load","details":"A `..` in a path escapes the directory.","aliases":["CVE-2026-4242"],"affected":[{"package":{"ecosystem":"Nabi","name":"geom"},"ranges":[{"type":"SEMVER","events":[{"introduced":"0"},{"fixed":"0.2.0"}]}]}],"references":[{"type":"WEB","url":"https://example.org/report"}],"credits":[{"name":"Bob","type":"FINDER"}]}'
req POST /api/v1/advisories "${bsec[@]}" -H 'Content-Type: application/json' --data-binary "$adv"
expect_code 201 "owner drafts an advisory"
expect_body 'state: "draft"' "a draft"
aid=$(grep -o 'NABI-[0-9]\{4\}-[0-9]\{4,\}' "$T/b" | head -1)
[ "$aid" = "NABI-$(date -u +%Y)-0001" ] || fail "advisory id: $aid"
[ "$(header location)" = "/api/v1/advisories/$aid" ] || fail "advisory location: $(header location)"
req GET "/api/v1/advisories/$aid"
expect_code 404 "a draft is not public"
req GET "/api/v1/advisories/$aid" "${bsec[@]}"
expect_code 200 "a draft to its owner"
req GET "/api/v1/advisories?state=draft&format=json" "${sec[@]}"
expect_body "\"id\":\"$aid\"" "drafts for the admins"
req GET "/api/v1/advisories?format=json"
grep -q "$aid" "$T/b" && fail "a draft listed"
req POST /api/v1/advisories "${bsec[@]}" --data-binary '{"summary":"x","affected":[{"package":{"ecosystem":"Nabi","name":"units"},"versions":["0.1.0"]}]}'
expect_code 403 "an advisory on another's package"
expect_body 'only the owners of units and the admins' "another's package body"
req POST /api/v1/advisories "${bsec[@]}" --data-binary '{"summary":"x","affected":[{"package":{"ecosystem":"Nabi","name":"geom"},"ranges":[{"type":"SEMVER","events":[{"fixed":"0.2.0"}]}]}]}'
expect_code 400 "a range without introduced"
expect_body 'starts with an `introduced` event' "range body"
req POST /api/v1/advisories "${bsec[@]}" --data-binary '{"summary":"x","colour":"red"}'
expect_code 400 "an unknown field"
req POST "/api/v1/advisories/$aid/publish" "${bsec[@]}"
expect_code 403 "an owner publishes"
expect_body 'only the registry admins publish advisories' "owner publish body"
req PUT "/api/v1/advisories/$aid" "${bsec[@]}" --data-binary "${adv//Shape::load/Shape::open}"
expect_code 200 "owner edits the draft"
expect_body 'Shape::open' "edited"
req POST "/api/v1/advisories/$aid/publish" "${sec[@]}"
expect_code 200 "admin publishes"
expect_body 'state: "published"' "published"
req POST "/api/v1/advisories/$aid/publish" "${sec[@]}"
expect_code 409 "published twice"
req PUT "/api/v1/advisories/$aid" "${bsec[@]}" --data-binary "$adv"
expect_code 403 "owner edits a published advisory"
for who in 1001 1002; do
    for _ in $(seq 20); do grep -q "to account $who: \[packages.test\] Security advisory $aid on geom" "$T/server.log" && break; sleep 0.1; done
    grep -q "to account $who: \[packages.test\] Security advisory $aid on geom" "$T/server.log" || fail "advisory notice to $who"
done
req GET "/api/v1/advisories?format=json"
expect_code 200 "advisories json"
expect_body "{\"advisories\":\[{\"schema_version\":\"1.6.0\",\"id\":\"$aid\"" "osv list"
[ "$(header access-control-allow-origin)" = "*" ] || fail "advisories cors"
req GET /api/v1/advisories
expect_body "Advisories { advisories: \[Advisory { id: \"$aid\"" "nabion list"
req GET "/api/v1/advisories/$aid" -H 'Accept: application/json'
expect_body '"ranges":\[{"type":"SEMVER","events":\[{"introduced":"0"},{"fixed":"0.2.0"}\]}\]' "osv ranges"
expect_body "\"references\":\[{\"type\":\"ADVISORY\",\"url\":\"https://packages.test/advisories/$aid\"}" "advisory page reference"
req GET /api/v1/packages/geom/advisories?format=json
expect_body "\"id\":\"$aid\"" "a package's advisories"
req GET "/api/v1/advisories?package=units&format=json"
[ "$(cat "$T/b")" = '{"advisories":[]}' ] || fail "package filter: $(cat "$T/b")"
req GET /api/v1/advisories/NABI-2026-9999
expect_code 404 "no such advisory"
for _ in $(seq 100); do grep -q 'callout vuln' "$T/site/public/packages/geom/0.1.0.html" 2>/dev/null && break; sleep 0.2; done
req GET /packages/geom/0.1.0
expect_body "1 advisory affects geom 0.1.0. <a href=\"/advisories/$aid\">$aid</a>: Path traversal in Shape::open" "banner on an affected version"
req GET /packages/geom/versions
expect_body 'tag vuln' "affected versions tagged"
req GET "/advisories/$aid"
expect_code 200 "advisory page"
expect_body 'CVE-2026-4242' "advisory page aliases"
req GET /advisories
expect_body "href=\"/advisories/$aid\"" "advisory list"
grep -q "/advisories/$aid</loc>" "$T/site/public/sitemap.xml" || fail "advisory in the sitemap"
req POST "/api/v1/advisories/$aid/withdraw" "${sec[@]}" --data-binary '{"reason":""}'
expect_code 400 "withdraw without a reason"
req POST "/api/v1/advisories/$aid/withdraw" "${sec[@]}" --data-binary 'Withdraw { reason: "not exploitable" }'
expect_code 200 "withdraw"
expect_body 'state: "withdrawn"' "withdrawn"
req GET "/api/v1/advisories/$aid?format=json"
expect_body '"withdrawn":"' "osv withdrawn"
for _ in $(seq 100); do grep -q 'callout vuln' "$T/site/public/packages/geom/0.1.0.html" 2>/dev/null || break; sleep 0.2; done
req GET /packages/geom/0.1.0
grep -q 'callout vuln' "$T/b" && fail "banner of a withdrawn advisory"
for a in advisory-draft advisory-edit advisory-publish advisory-withdraw; do
    grep -q "action: \"$a\"" "$T/data/audit.nabion" || fail "audited: $a"
done
grep -q "action:\"advisory-publish\",detail:\"$aid\"" <(db | tr -d ' \n') || fail "advisory in the package's events"
ok "advisories"

# Backups: `backup` copies the live database (the online backup API);
# the copy holds the same data, in one file.
"$bin" backup "$T/copy/registry.sqlite3" --data "$T/data" 2>/dev/null && fail "backup into a missing directory"
mkdir -p "$T/copy"
"$bin" backup "$T/copy/registry.sqlite3" --data "$T/data" 2>"$T/err" || fail "backup: $(cat "$T/err")"
"$bin" backup "$T/copy/registry.sqlite3" --data "$T/data" 2>"$T/err" && fail "backup over a file"
grep -q 'exists; remove it or name a new file' "$T/err" || fail "backup over a file: $(cat "$T/err")"
[ ! -e "$T/copy/registry.sqlite3-wal" ] || fail "backup left a WAL"
diff <(db) <("$bin" export - --data "$T/copy") >/dev/null || fail "backup differs"
ok "backup"

# Migration: a data directory with db.nabion and no registry.sqlite3
# (a server from before SQLite) is imported once on start, db.nabion
# kept as it was, and the server answers as before: sessions, tokens,
# accounts, owners and releases all came across.
login admin
req POST /me/tokens -H "Cookie: __Host-pkg_session=$sess" --data "csrf=$csrf&name=migrate&$all_scopes"
expect_code 200 "token before the migration"
mtok=$(grep -o 'pkg_[0-9a-f]\{64\}' "$T/b" | head -1)
answers() {
    local p
    for p in /api/v1/packages/geom "/api/v1/packages/units?format=json" /api/v1/docs /api/v1/me /api/v1/trusted-publishers /api/v1/admin; do
        req GET "$p" -H "Authorization: Bearer $mtok"
        echo "$p $code"
        cat "$T/b"
    done
    req GET /me -H "Cookie: __Host-pkg_session=$sess"
    echo "/me $code"
    cat "$T/b"
    for p in /packages/geom /packages/geom/versions /packages/units; do
        req GET "$p"
        echo "$p $code"
        cat "$T/b"
    done
}
answers > "$T/before"
[ "$(grep -c '^/[^ ]* 200$' "$T/before")" = 10 ] || fail "answers before the migration: $(grep '^/[^ ]* [0-9]*$' "$T/before")"
"$bin" export "$T/old.nabion" --data "$T/data" || fail "export"
kill "$server"; wait "$server" 2>/dev/null || true
mv "$T/data/registry.sqlite3" "$T/first.sqlite3"
rm -f "$T/data/registry.sqlite3-wal" "$T/data/registry.sqlite3-shm"
cp "$T/old.nabion" "$T/data/db.nabion"
# The site too is built again, from the imported data.
rm -rf "$T/site/public"
start_server 1001
grep -q "data: imported $T/data/db.nabion into $T/data/registry.sqlite3: [0-9]* accounts, [0-9]* sessions, [0-9]* tokens" "$T/server.log" || fail "import logged: $(grep 'data:' "$T/server.log" | tail -3)"
for _ in $(seq 100); do
    [ "$(curl -s -o /dev/null -w '%{http_code}' "$base/packages/units")" = 200 ] && break
    sleep 0.2
done
answers > "$T/after"
diff "$T/before" "$T/after" >"$T/err" || fail "answers differ after the migration: $(head -20 "$T/err")"
cmp -s "$T/old.nabion" "$T/data/db.nabion" || fail "db.nabion changed by the import"
kill "$server"; wait "$server" 2>/dev/null || true
start_server 1001
[ "$(grep -c 'data: imported' "$T/server.log")" = 1 ] || fail "imported twice"
req GET /api/v1/me -H "Authorization: Bearer $mtok"
expect_code 200 "token after a second start"
ok "migration from db.nabion"

# Chinese: Simplified at /zh-hans/.., Traditional (Taiwan) at
# /zh-hant/.., as the Korean pages are: chrome in the language, every
# language in the menu and the hreflang links, the sitemap and
# robots.txt, login back to the account page in the same language. Last,
# on a fresh server: the logins before would pass the login limit.
for zh in hans hant; do
    dir="zh-$zh"
    if [ "$zh" = hans ]; then
        tag=zh-Hans; home="Nabi 包"; browse="浏览"; install="安装"; versions="版本"; by="发布者"
        nomatch="没有名为 nope 的包"; lost="找不到页面"; guide="使用和发布包"; account="账户"; sessions="会话"
        badlife="令牌有效期无效"; noowner="未能添加所有者"; login='<span class="wide">使用 GitHub </span>登录'; menu="alice 的账户菜单"
        search='个包与 <q>geom</q> 匹配'
    else
        tag=zh-Hant; home="Nabi 套件"; browse="瀏覽"; install="安裝"; versions="版本"; by="發布者"
        nomatch="沒有名為 nope 的套件"; lost="找不到頁面"; guide="使用與發布套件"; account="帳戶"; sessions="工作階段"
        badlife="權杖有效期無效"; noowner="無法新增擁有者"; login='<span class="wide">使用 GitHub </span>登入'; menu="alice 的帳戶選單"
        search='個套件符合 <q>geom</q>'
    fi
    req GET "/$dir"
    expect_code 200 "$dir home"
    expect_body "<html lang=\"$tag\" class=\"nb lt\">" "$dir lang"
    expect_body "<h1 class=\"t-h1\">$home</h1>" "$dir home title"
    expect_body "<a href=\"/$dir/packages\">$browse</a>" "$dir nav"
    expect_body "<a href=\"https://nabi-lang.org/$dir\" title=\"nabi-lang.org\">" "$dir home link"
    expect_body "<meta property=\"og:locale\" content=\"zh_$( [ $zh = hans ] && echo CN || echo TW )\">" "$dir og:locale"
    for l in en ko zh-Hans zh-Hant; do
        grep -q "<link rel=\"alternate\" hreflang=\"$l\" href=" "$T/b" || fail "$dir hreflang $l"
    done
    expect_body '<link rel="alternate" hreflang="x-default" href="https://packages.nabi-lang.org/">' "$dir hreflang x-default"
    [ "$(grep -o '<li><a href="[^"]*" hreflang=' "$T/b" | wc -l | tr -d ' ')" = 3 ] || fail "$dir language menu: three other languages"
    expect_body "<span aria-current=\"true\" lang=\"$tag\">" "$dir language menu marks the page"
    expect_body "href=\"/$dir/login\">$login</a>" "$dir login button"
    expect_body "<footer class=\"foot\" lang=\"$tag\">" "$dir footer"
    req GET /
    expect_body "<a href=\"/$dir\" hreflang=\"$tag\" lang=\"$tag\">" "language menu to $dir"
    req GET "/$dir/packages/geom"
    expect_code 200 "$dir package page"
    expect_body "<h2 class=\"t-label\">$install</h2>" "$dir install label"
    expect_body "<a href=\"/$dir/packages/geom/versions\">$versions<span class=\"ct\">" "$dir tab"
    expect_body '<article class="prose md readme" lang="en">' "$dir readme as written"
    expect_body "action=\"/$dir/packages\"" "$dir search box"
    expect_body "<link rel=\"canonical\" href=\"https://packages.nabi-lang.org/$dir/packages/geom\">" "$dir canonical"
    req GET "/$dir/packages/geom/versions"
    expect_body "<th scope=\"col\">$by</th>" "$dir versions table"
    req GET "/$dir/packages?q=geom"
    expect_code 200 "$dir search"
    expect_body "$search" "$dir search note"
    expect_body '<a href="/packages?q=geom" hreflang="en" lang="en">' "$dir language menu keeps the search"
    req GET "/$dir/packages/nope"
    expect_code 404 "$dir missing package"
    expect_body "$nomatch" "$dir missing package body"
    req GET "/$dir/nope"
    expect_code 404 "$dir 404"
    expect_body "$lost" "$dir 404 body"
    for page in publishing api policy categories keywords advisories; do
        req GET "/$dir/$page"
        expect_code 200 "$dir $page"
        expect_body "<html lang=\"$tag\"" "$dir $page lang"
    done
    req GET "/$dir/publishing"
    expect_body "<h1 class=\"t-h1\">$guide</h1>" "$dir guide"
    req GET "/$dir/privacy"
    expect_code 301 "$dir privacy"
    [ "$(header location)" = "https://nabi-lang.org/$dir/privacy" ] || fail "$dir privacy location: $(header location)"
    grep -Eq "<loc>https://packages.nabi-lang.org/$dir/packages/geom</loc><lastmod>" "$T/site/public/sitemap.xml" || fail "$dir page in the sitemap"
    grep -qx "Disallow: /$dir/me" "$T/site/public/robots.txt" || fail "$dir account pages kept out of robots"
    req GET "/$dir/login"
    expect_code 303 "$dir login"
    state=$(cookie_of __Host-pkg_state)
    curl -s -o /dev/null "$(header location)&as=admin"
    req GET "/auth/github/callback?code=admin&state=$state" -H "Cookie: __Host-pkg_state=$state"
    expect_code 303 "$dir callback"
    [ "$(header location)" = "/$dir/me" ] || fail "$dir login location: $(header location)"
    zh_sess=$(cookie_of __Host-pkg_session)
    req GET "/$dir/me" -H "Cookie: __Host-pkg_session=$zh_sess"
    expect_code 200 "$dir account page"
    expect_body "<h1 class=\"t-h1\">$account</h1>" "$dir account title"
    expect_body "action=\"/$dir/me/tokens\"" "$dir token form"
    expect_body "<h2 class=\"t-h3\" id=\"sessions\">$sessions</h2>" "$dir sessions"
    zh_csrf=$(sed -n 's/.*name="csrf" value="\([0-9a-f]*\)".*/\1/p' "$T/b" | head -1)
    req POST "/$dir/me/tokens" -H "Cookie: __Host-pkg_session=$zh_sess" --data "csrf=$zh_csrf&name=zh&days=400"
    expect_code 400 "$dir form refusal"
    expect_body "$badlife" "$dir refusal title"
    req POST "/$dir/me/owners" -H "Cookie: __Host-pkg_session=$zh_sess" --data "csrf=$zh_csrf&package=geom&login=a/b/c"
    expect_code 400 "$dir refusal of an api message"
    expect_body "$noowner" "$dir title over the api message"
    expect_body "<a href=\"/$dir\">" "$dir way back"
    req GET "/$dir" -H "Cookie: __Host-pkg_session=$zh_sess"
    expect_body "aria-label=\"$menu\"" "$dir account menu"
    expect_body "<a href=\"/$dir/me\">$account</a><form method=\"post\" action=\"/$dir/logout\">" "$dir account menu links"
    req POST "/$dir/logout" -H "Cookie: __Host-pkg_session=$zh_sess" --data "csrf=$zh_csrf"
    expect_code 303 "$dir logout"
    [ "$(header location)" = "/$dir" ] || fail "$dir logout location: $(header location)"
    req GET "/$dir/me"
    expect_code 303 "$dir account page logged out"
    [ "$(header location)" = "/$dir/login" ] || fail "$dir account page login location: $(header location)"
done
ok "chinese pages"

grep -q "code=" "$T/server.log" && fail "OAuth code in the log"
grep -q "test-secret\|gho_" "$T/server.log" && fail "secret in the log"
grep -q "pkt_\|eyJ" "$T/server.log" && fail "trusted token or OIDC token in the log"
echo "all e2e checks passed"
