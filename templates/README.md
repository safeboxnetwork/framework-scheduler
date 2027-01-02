# Creating services from a template

`service.json` is one template for any container. The scheduler fills it with
variables, stores the result as `/etc/user/config/services/<name>.json`, and
starts it with `service-exec`.

## The task

Write `create_service.json` into the scheduler's input folder
(`/var/tmp/shared/input`):

```json
{ "NAME": "local-backend", "ACTION": "deploy", "PAYLOAD": "<base64 of the variables>" }
```

| Field | Value |
|---|---|
| `NAME` | the service; its file is `<name>.json` |
| `ACTION` | `deploy` (default), `redeploy` (the same), or `uninstall` (no payload) |
| `PAYLOAD` | the variables as base64 encoded JSON, as in an app deployment |
| `TEMPLATE` | default `service` |

The file in the input folder itself is plain JSON; only `PAYLOAD` is encoded.
The variables, before encoding:

```json
{
  "IMAGE": "${DOCKER_REGISTRY_URL}/local-backend:${GLOBAL_VERSION}",
  "SYSTEM": true,
  "SELECTOR": "local-backend",
  "NETWORK": "local-backend",
  "MEMORY": "64M"
}
```

The answer is in `/var/tmp/shared/output/create_service.json`: `RESULT` is `ok`
or `error`, and `MESSAGE` says what happened.

`uninstall` removes the containers, their addresses, the network nobody else uses
and the service file. Data and the files written from `FILES` stay.

Inside the scheduler container the same can be run by hand:

```sh
sh /scripts/create-service.sh service local-backend @variables.json
```

## Variables

A field of the template takes, in this order:

1. the variable of the task,
2. else the system variable (the scheduler's environment, such as
   `DOCKER_REGISTRY_URL` or `GLOBAL_VERSION`),
3. else the default of the template, `${MEMORY:-128M}`,
4. else it is left out of the service file.

| Variable | Value |
|---|---|
| `IMAGE` | required |
| `SYSTEM` | `true`: the `system` task lists it as a system service, not as an application |
| `NAME` | container name, default: the name of the service |
| `NETWORK`, `NETWORKS`, `SELECTOR`, `DNS` | as in a service file |
| `PORTS` | `"80:80"`, `"53:53/udp"`, a list, or the service file form |
| `VOLUMES` | `"/source:/destination:ro"`, a list, or the service file form |
| `ENVS` | `{"NAME": "value"}` |
| `NETWORK_POLICY` | firewall rules: `[{"FROM": [..], "TO": [..], "PORT": 80, "PROTO": "tcp"}]` |
| `DOMAINS` | published names: `[{"DOMAIN": "cloud.example.org", "PORT": 80}]` |
| `EXTRA` | `docker run` options; setting it replaces the default `--restart=always` and log labels |
| `MEMORY`, `UPDATE`, `CMD`, `ENTRYPOINT`, `ENV_FILES`, `DEPEND`, `PRE_START`, `POST_START` | as in a service file |
| `CONTAINERS` | several containers: a list of variables for each, on top of the common ones |
| `FILES` | configuration files to write: `[{"PATH", "CONTENT", "KEEP"}]` |

A value may name other variables: `"${DOCKER_REGISTRY_URL}/cron"`. An unknown
name is an error. Write `$${NAME}` to keep `${NAME}` in the value. `$NAME`
without braces is never replaced.

`FILES` paths have to be under `/etc/user` or `/etc/system`. A text is written as
it is, anything else as JSON. With `"KEEP": true` an existing file is not
touched. A volume source under those folders which does not exist is created as
a folder.

## Running the task again

The service file is stored again. The containers are recreated only if the
service file or one of its `FILES` changed, or if one of them is not running. A
change of `NETWORK_POLICY` or `DOMAINS` alone recreates nothing.

## Networks

Every service has a network of its own: the one `NETWORK` names, or without it a
new one called `<container>-<8 hex digits>`. What it needs from another one is a
`NETWORK_POLICY` rule, and the names of containers elsewhere come from
`core-dns`: a container which looks one up declares `"DNS": ["coredns"]`, so
`core-dns` has to run first. A service which changes its `NETWORK` is removed and
started again, with a new address.

## Rules and domains

Every service file holds both arrays. The scheduler turns them into rules of
`networks.json` and route files of Traefik; see section 7 of
`DEVELOPER_PLAN.md`. A published container needs a `SELECTOR`, a domain and a
rule which lets the proxy reach it:

```json
{
  "SELECTOR": "nextcloud",
  "NETWORK_POLICY": [{"FROM": ["central-proxy"], "TO": ["nextcloud"], "PORT": 80, "PROTO": "tcp"}],
  "DOMAINS": [{"DOMAIN": "cloud.example.org", "PORT": 80}]
}
```

The variables are not stored, only the result. Send all of them again to change
a service.

## Examples and test

`templates/variables/` (the installer uses them) and `test/variables/` have the variables of `core-dns`, `cron`, `central-proxy`,
`local-loadbalancer`, `local-backend` and `backup-client`.

`sh test/system-services.sh` runs their whole life through a real scheduler in
Docker-in-Docker, only by task files, and writes what happened at each step into
a folder under `/tmp/safebox-test-logs`.

A template of your own is another `templates/<name>.json` with `${VAR}` fields.
It has a `main` section and one container, which is repeated for `CONTAINERS`.
