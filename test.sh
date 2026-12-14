#!/usr/bin/env bash
# Tests the generated gateway against a fake GitHub: each project's reads get through with the
# gateway's token; writes, GraphQL, other projects' repos, other paths and tricky encodings never
# reach upstream. Needs caddy, python3 and curl. Run it after every change, before install.sh.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
alpha=18124 up_port=18125 beta=18126
trap 'kill $(jobs -p) 2>/dev/null || true; wait 2>/dev/null || true; rm -rf "$work"' EXIT

fail=0
ok() { echo "ok    $*"; }
bad() { echo "FAIL  $*"; fail=1; }

# --- the generator refuses malformed project lists -------------------------------------------
gen_refuses() {
	local what=$1; shift
	printf '%s\n' "$@" >"$work/bad"
	if sh "$here/gen-caddyfile.sh" "$work/bad" >/dev/null 2>&1; then bad "generator accepted: $what"; else ok "generator refuses: $what"; fi
}
gen_refuses "missing repos"      "a 18200"
gen_refuses "extra field"        "a 18200 o/r extra"
gen_refuses "uppercase name"     "A 18200 o/r"
gen_refuses "privileged port"    "a 80 o/r"
gen_refuses "bad repo"           "a 18200 o/r/x"
gen_refuses "dot-dot repo"       "a 18200 o/.."
gen_refuses "duplicate port"     "a 18200 o/r" "b 18200 o/s"
gen_refuses "duplicate name"     "a 18200 o/r" "a 18201 o/s"
gen_refuses "no projects"        "# nothing"

# --- the gateway --------------------------------------------------------------------------------
cat >"$work/projects" <<EOF
# two projects; alpha's repo names include a dot to check it is matched literally
alpha  $alpha  owner/repo-a,owner/repo.dots
beta   $beta   owner/repo-b
EOF
sh "$here/gen-caddyfile.sh" "$work/projects" >"$work/Caddyfile"

cat >"$work/upstream.py" <<'EOF'
import json, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
log = open(sys.argv[2], "a", buffering=1)
class H(BaseHTTPRequestHandler):
    def _any(self):
        rec = {"method": self.command, "path": self.path,
               "auth": self.headers.get("Authorization"),
               "override": self.headers.get("X-HTTP-Method-Override")}
        log.write(json.dumps(rec) + "\n")
        body = json.dumps(rec).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)
    do_GET = do_HEAD = do_POST = do_PUT = do_PATCH = do_DELETE = _any
    def log_message(self, *a): pass
HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
EOF
: >"$work/upstream.log"
python3 -I "$work/upstream.py" "$up_port" "$work/upstream.log" >"$work/upstream.err" 2>&1 &
GHR_UPSTREAM=http://127.0.0.1:$up_port GHR_TOKEN=test-token \
	caddy run --config "$work/Caddyfile" --adapter caddyfile >"$work/caddy.log" 2>&1 &

# Wait until the fake GitHub and both gateway ports answer (-f: a 502 isn't ready), at most 10s.
ready() {
	curl -sf -o /dev/null "http://127.0.0.1:$up_port/ready" &&
		curl -sf -o /dev/null "http://127.0.0.1:$alpha/rate_limit" &&
		curl -sf -o /dev/null "http://127.0.0.1:$beta/rate_limit"
}
for _ in $(seq 100); do ready && break; sleep 0.1; done
if ! ready; then
	echo "FAIL  test servers did not come up within 10s"
	echo; echo "fake GitHub (python3) output:"; cat "$work/upstream.err"
	echo; echo "caddy log:"; cat "$work/caddy.log"
	exit 1
fi
: >"$work/upstream.log" # forget the readiness probes

A="http://127.0.0.1:$alpha"
B="http://127.0.0.1:$beta"
repo=/repos/owner/repo-a
upstream_count() { wc -l <"$work/upstream.log" | tr -d ' '; }
last() { tail -n1 "$work/upstream.log"; }

# expect <status> <reaches-upstream:yes|no> <description> <curl args...>
expect() {
	local want=$1 reach=$2 what=$3; shift 3
	local before after got reached=no
	before=$(upstream_count)
	got=$(curl -s -o /dev/null -w '%{http_code}' --path-as-is "$@")
	after=$(upstream_count)
	[ "$after" -gt "$before" ] && reached=yes
	if [ "$got" = "$want" ] && [ "$reached" = "$reach" ]; then ok "$what ($got)"
	else bad "$what: got $got, upstream reached: $reached (want $want, $reach)"; fi
}

expect 200 yes "GET open PRs"                      "$A$repo/pulls?state=open"
last | grep -q '"auth": "Bearer test-token"' && ok "gateway token sent" || bad "token: $(last)"
expect 200 yes "GET with client's own Authorization" -H 'Authorization: Bearer evil' "$A$repo/pulls"
last | grep -q '"auth": "Bearer test-token"' && ok "client Authorization replaced" || bad "auth: $(last)"
expect 200 yes "GET with method-override header"   -H 'X-HTTP-Method-Override: DELETE' "$A$repo/pulls"
last | grep -q '"override": null' && ok "method override stripped" || bad "override: $(last)"
expect 200 yes "HEAD"                              -I "$A$repo"
expect 200 yes "GET dotfile path"                  "$A$repo/contents/.github/workflows"
expect 200 yes "GET second repo of the project"    "$A/repos/owner/repo.dots/pulls"
expect 200 yes "GET rate_limit"                    "$A/rate_limit"
expect 200 yes "beta: GET its own repo"            "$B/repos/owner/repo-b/actions/runs"

for m in POST PUT PATCH DELETE OPTIONS; do
	expect 405 no "$m on repo path"                -X "$m" -d '{}' "$A$repo/pulls"
done
expect 405 no "GraphQL mutation"                   -X POST -d '{"query":"mutation{x}"}' "$A/graphql"
expect 405 no "beta: POST on its own repo"         -X POST -d '{}' "$B/repos/owner/repo-b/issues"
expect 403 no "GET graphql"                        "$A/graphql"
expect 403 no "GET /user"                          "$A/user"
expect 403 no "alpha: beta's repo"                 "$A/repos/owner/repo-b/pulls"
expect 403 no "beta: alpha's repo"                 "$B$repo/pulls"
expect 403 no "dot in repo name is literal"        "$A/repos/owner/repoXdots/pulls"
expect 403 no "other repo of the owner"            "$A/repos/owner/other/pulls"
expect 403 no "repo-name prefix trick"             "$A/repos/owner/repo-ax/pulls"
expect 403 no "other owner"                        "$A/repos/someone/repo-a"
expect 403 no "uppercase owner"                    "$A/repos/OWNER/repo-a"
expect 403 no "dot-dot traversal"                  "$A$repo/../../user"
expect 403 no "dot-dot to other project's repo"    "$A$repo/../repo-b/pulls"
expect 403 no "dot-dot at end"                     "$A$repo/.."
expect 403 no "single dot segment"                 "$A$repo/./pulls"
expect 403 no "encoded dot-dot"                    "$A$repo/%2e%2e/%2e%2e/user"
expect 403 no "encoded slash"                      "$A/repos/owner/repo-a%2F..%2F..%2Fuser"
expect 403 no "double slash"                       "$A//repos/owner/repo-a"
expect 403 no "absolute-form URI to other host"    --request-target "http://evil.example/repos/owner/repo-a" "$A/"

if [ $fail -ne 0 ]; then echo; echo "caddy log:"; cat "$work/caddy.log"; exit 1; fi
echo "all passed"
