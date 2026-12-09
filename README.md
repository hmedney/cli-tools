# AI CLI Sandbox

Launch AI CLI tools (claude, codex, gemini, cline, opencode, aider, dsh, goose, pi, prime-agent, jcode) in containers with a **restricted filesystem** and an **air-gapped network**. Tools have no network access except through an internal Squid proxy: every request is logged, and only hosts on the allow-list get through — everything else is denied.

## Requirements

- [Docker Desktop](https://docs.docker.com/desktop/) or an alternative with a working Docker CLI + **Compose v2 plugin**, e.g. [podman](https://podman.io/). ([nerdctl](https://github.com/containerd/nerdctl) also works — set `CLI_TOOLS_RUNTIME` to pick it.)

Test installation:

```sh
docker run hello-world
```

## Usage

One-time setup — symlink each tool you want on your PATH:

```sh
cd local_clone_of_this_repo
ln -s $PWD/claude ~/bin
```

Run `claude` normally from a project directory (running from `$HOME` is refused). The container sees only your current dir plus a persistent per-tool home at `~/cli-tools/claude`; your ssh-agent and `~/.gitconfig` are mounted when present.

**First launch** builds the image (slow) and then pauses to explain the proxy allow-list — press Enter to continue. Subsequent launches are fast and quiet.

## Network & allow-list

- CLI tools sit on a private, non-internet-routed Docker network. Their only egress is the `gateway` container (Squid on port 3128), which bridges to the outside world and logs every request.
- The allow-list is **deny by default**: only the domains in `~/cli-tools/allowed-hosts/domains.txt` and the IPs/CIDRs in `~/cli-tools/allowed-hosts/ips.txt` are reachable through the proxy, plus the raw TCP forwards defined in `forwards.txt`.
- That directory is created on first launch (seeded with defaults from `internal/allowed-hosts/*.example`) and is yours to edit:
  - one entry per line; `#` comments and blank lines are ignored
  - `domains.txt` takes a domain; a leading dot (`.example.com`) matches the domain **and all subdomains**
  - `ips.txt` takes bare IPs or CIDRs, e.g. a local LLM server
  - `forwards.txt` takes `<gateway port>:<host or IP>:<target port>` lines: the gateway listens on that port and socat-forwards raw TCP (ssh and other non-HTTP services) to the target, bypassing the proxy ACLs; gateway ports must be >= 1024. Example: `2222:buildbox.home.lan:22` → `ssh -p 2222 buildbox@gateway` from any tool container
- Apply edits with `<tool> :restart-gateway`, and watch live traffic with `<tool> :watch` (`TCP_DENIED` lines are the allow-list doing its job).

### Example: git over SSH with github.com

HTTPS clones already work through the proxy once `github.com` is in `domains.txt`. For SSH remotes (`git@github.com:...`), ssh can't use the proxy env vars — add a forward instead. In `~/cli-tools/allowed-hosts/forwards.txt`:

```
2222:github.com:22
```

Then run `<tool> :restart-gateway` (one time), and from any tool container:

```
ssh -p 2222 git@gateway          # should reply "Hi <user>! You've successfully authenticated..."
git clone ssh://git@gateway:2222/hmedney/some-repo.git
```

i.e. the gateway port replaces 22 and `gateway` replaces `github.com` in any SSH URL. Add your key in the usual way — `ssh-agent` is mounted into the container when present. To skip the host-key prompt on the first connect (each container starts with an empty `known_hosts`):

```
ssh-keyscan -p 2222 gateway >> ~/.ssh/known_hosts
```

## Meta commands

Any tool wrapper accepts these in place of the tool's arguments:

| Command                     | What it does                                                                                                                                                      |
| --------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `:doctor`                   | Verifies this host can build and run the sandbox (runtime + Compose v2, host user, SELinux, TTY, build egress, `$HOME/bin` on `PATH`); exits non-zero on blockers |
| `:build` / `:build-verbose` | Build this tool's image (the latter with plain progress output)                                                                                                   |
| `:rebuild`                  | Rebuild without cache                                                                                                                                             |
| `:upgrade`                  | Re-run just the install layer with a cache-busting arg                                                                                                            |
| `:shell`                    | Bash into a fresh container for this tool                                                                                                                         |
| `:exec`                     | Bash into the running instance (refuses if zero or several are up)                                                                                                |
| `:watch`                    | Tail the Squid access log with `lnav`                                                                                                                             |
| `:restart-gateway`          | Restart the proxy so `~/cli-tools/allowed-hosts` edits apply                                                                                                      |
| `:help`                     | List the meta commands                                                                                                                                            |

Anything else is passed through to the tool itself.
The whole directory is meant to be copied or cloned to any host and work without extra setup. Before the first build on a new machine, run the doctor:

```sh
claude :doctor
```

It verifies the container runtime + Compose v2, the host user (the image is built for its uid/gid/home), SELinux labelling, an interactive TTY, `$HOME/bin` on `PATH`, and build-time egress (image builds are not covered by the sandbox proxy, so they need direct internet or a build proxy). It exits non-zero if something would block a build or run.
