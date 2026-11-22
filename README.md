# AI CLI Sandbox

Launch AI CLI tools like claude code and opencode in containers with restricted file system and network access. Tools have no network access except to a http proxy service. This ensures any http requests are logged and can be limited to specified hosts.

## Requirements

- [Docker Desktop](https://docs.docker.com/desktop/) or alternative that provides a working Docker cli, e.g. [podman](https://podman.io/).

Test installation:

```sh
docker run hello-world
```

## Usage

One-time setup

```sh
cd local_clone_of_this_repo
ln -s $PWD/claude ~/bin
```

Run `claude` normally. When launched, it will only have access to the current dir.

## Portability check

The whole directory is meant to be copied or cloned to any host and work without extra setup. Before the first build on a new machine, run the doctor:

```sh
claude :doctor
```

It verifies the container runtime + Compose v2, the host user (the image is built for its uid/gid/home), SELinux labelling, an interactive TTY, `$HOME/bin` on `PATH`, and build-time egress (image builds are not covered by the sandbox proxy, so they need direct internet or a build proxy). It exits non-zero if something would block a build or run.
