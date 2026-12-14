# ghr

Read-only GitHub API access for [foldyard](https://github.com/twistco/foldyard) dev boxes, without
an org admin approving anything.

A small [Caddy](https://caddyserver.com) gateway runs on your computer and holds a classic personal
access token. Each project gets its own port, which lets through only `GET` and `HEAD` requests for
that project's repos. Boxes call it with `ghr`:

```bash
ghr repos/my-org/my-api/pulls?state=open
ghr repos/my-org/my-api/actions/runs | jq '.workflow_runs[0].conclusion'
```

## Why

Fine-grained tokens and GitHub Apps can be read-only, but on most orgs they need an admin's
approval. A classic token needs none, but the `repo` scope it needs for private repos can also
write. So here the token stays on your computer, and the gateway, not the token, decides what a box
can do:

- **Reads only.** Anything but `GET`/`HEAD` is refused with 405 before it reaches GitHub. That
  includes the GraphQL API, which is always `POST`.
- **Only the project's repos.** Requests must be for `/repos/<owner>/<repo>/…` of a repo listed for
  that port, or `/rate_limit`. Paths with percent-encoding or `.`/`..` segments are refused, so a
  path can't mean one thing to the gateway and another to GitHub. Everything else gets 403.
- **The token never enters a box.** The gateway sets `Authorization` itself, replacing whatever the
  client sent.
- **Each box reaches only its own port.** foldyard's proxy refuses local addresses unless you grant
  one with `fy allow add 127.0.0.1:<port>` from that project's checkout.

What it can't do: `gh` (it talks HTTPS to github.com and uses GraphQL), `git fetch`/`push`, and
repo file paths with spaces or non-ASCII characters (percent-encoded, so refused).

## Files

| file | runs where | what |
| -- | -- | -- |
| `gen-caddyfile.sh` | your computer | generates the gateway's Caddyfile from your project list |
| `install.sh` | your computer | generates, installs to `~/.local/share/ghr`, and (re)starts the launchd agent |
| `run.sh` | your computer | started by launchd: reads the token from the Keychain and runs Caddy |
| `test.sh` | your computer | tests the generated gateway against a fake GitHub |
| `projects.example` | your computer | the project list's format |
| `ghr` | the box | the client |

## Set up the gateway (once, on your computer)

Clone this repo **outside any project a foldyard box mounts**, so no box can edit the code your
computer runs. Then:

1. `brew install caddy`, and run `./test.sh` (needs `python3`).
2. Create a [classic token](https://github.com/settings/tokens) with the `repo` scope and an
   expiry. For an org that uses SAML single sign-on, choose **Configure SSO → Authorize** for it.
3. Store it in the Keychain (paste the token at the prompt):

   ```bash
   security add-generic-password -s ghr -a "$USER" -w
   ```

4. Write your project list: one line per project with its name, port and repos.

   ```bash
   mkdir -p ~/.config/ghr && cp projects.example ~/.config/ghr/projects
   $EDITOR ~/.config/ghr/projects
   ```

5. `./install.sh`. It prints each project's port. Its log is `~/Library/Logs/ghr.log`.

To add or change a project, edit `~/.config/ghr/projects` and re-run `./install.sh`. After
`git pull` in this repo, review the changes, run `./test.sh`, then `./install.sh`.

## Add it to a project's box

1. On your computer, from the project's checkout: `fy allow add 127.0.0.1:<port>`.
2. In the project's `foldyard.toml`, install `ghr` pinned to a commit and checksum, and give the box
   its port:

   ```toml
   [box]
   env = { GHR_PORT = "<port>" }

   [[box.tools]]
   name = "ghr"
   check = "echo '<sha256>  /opt/fy-tools/bin/ghr' | sha256sum -c --quiet"
   install = "mkdir -p /opt/fy-tools/bin && curl -fsSL https://raw.githubusercontent.com/<you>/ghr/<commit>/ghr -o /tmp/ghr && echo '<sha256>  /tmp/ghr' | sha256sum -c --quiet && install -m 0755 /tmp/ghr /opt/fy-tools/bin/ghr"

   [proxy]
   recommend = [
     { host = "raw.githubusercontent.com", why = "box tool install: the ghr client" },
   ]
   ```

   `<sha256>` is `shasum -a 256 ghr` at `<commit>`. Merge these into the existing `[box]`,
   `[box].env` and `[proxy] recommend` if the project has them.
3. Adopt the config at the next `fy up` (or `fy config adopt`), then `fy box recreate`.
4. Check from the box: `ghr rate_limit | grep -m1 '"limit"'` shows 5000 when the token works, 60
   when GitHub saw no token.

## Rotating the token

The gateway reads the token from the Keychain only when it starts. When the token expires, `ghr`
gets 401 responses from GitHub. To replace it, on your computer:

1. Create a new classic token as in setup step 2.
2. Store it in place of the old one (`-U` updates the existing entry):

   ```bash
   security add-generic-password -U -s ghr -a "$USER" -w
   ```

3. Restart the gateway:

   ```bash
   launchctl kickstart -k "gui/$(id -u)/local.ghr"
   ```

4. Check from a box: `ghr rate_limit | grep -m1 '"limit"'` shows 5000.
5. Delete the old token on GitHub if it hasn't expired yet.

## Uninstall

```bash
launchctl bootout "gui/$(id -u)/local.ghr"
rm -rf ~/Library/LaunchAgents/local.ghr.plist ~/.local/share/ghr
security delete-generic-password -s ghr -a "$USER"
```

Then remove each project's grant: `fy allow remove 127.0.0.1:<port>`.
