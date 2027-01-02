# Developer Plan — Migrating the Shell-Script Docker Managers to the Go Binaries

> **Scope:** Replace the per-task `docker run` invocations of the shell-script based
> `setup`/`service-exec` image and the one-shot `firewall` image with the Go
> implementations from the `service-exec` and `firewall_containers` repositories.
>
> **Status:** Implemented on 2026-12-30, see [§6](#6-implementation-status). Sections 1–5 are the plan as
> written, verified against the sources of all three repositories on 2026-12-15.
> Verification results are marked `[verified <file>:<line>]`.

---

## 1. Architecture Decision (accepted)

| Component | Placement | Runtime mode |
|---|---|---|
| **service-exec-go** (`service-exec` repo, one-shot CLI) | **Embedded in the framework-scheduler container** | synchronous, invoked per task |
| **network-go** (`firewall_containers` repo, long-running daemon) | **Dedicated privileged container, managed by the scheduler** | daemon, watches `networks.json` |

**Why the split:**

1. `service-exec-go` needs **nothing** the scheduler doesn't already have: docker CLI
   (`exec.Command("docker", "run", ...)` in `service-exec-go/docker/docker.go:49-70`),
   docker.sock, all `SYSTEM_*`/`USER_*` volumes, the hosts file and the CA dir are all
   present in the scheduler container. It needs **no** iptables/nsenter/privileges.
2. `network-go` needs `--network host --pid host --cap-add NET_ADMIN --cap-add SYS_ADMIN`
   `[verified network-go/implementation.md:36-46]`. Embedding it would make the
   scheduler a permanently privileged, host-network process — an unacceptable
   privilege escalation for the container that consumes web-installer task input.
3. **Lifecycle conflict:** scheduler self-upgrade ends with `docker rm -f $HOSTNAME`
   `[verified scripts/scheduler/entrypoint.sh:1644,1696]`. An embedded network-go would
   die with the scheduler (firewall downtime) and briefly overlap with the replacement
   scheduler (two concurrent writers to the same iptables chains). A separate
   `--restart unless-stopped` container survives upgrades and stays a single writer.
4. **Decoupling contract already exists:** `service-exec-go` writes
   `/etc/user/config/networks.json` (via its `networksdb` package), `network-go`
   watches and reconciles the same file. Both mount `USER_CONFIG`, so no new IPC needed.

**Target topology:**

```
web-installer → SHARED/input task JSON
                    │
   framework-scheduler (unprivileged, framework-network)
   ├─ inotifywait task loop (shell)
   ├─ /usr/local/bin/service-exec   ← embedded Go binary (replaces $service_exec docker run)
   │     └─ writes: containers, hosts.local, networks.json
   └─ ensures network-go container is running
                    │
   network-go container (host net, host pid, NET_ADMIN+SYS_ADMIN)
        └─ watches networks.json → reconciles networks, IPs, iptables rules
```

---

## 2. Work Breakdown

### Phase 0 — Prerequisites in `service-exec-go`

| # | Task | Detail |
|---|---|---|
| S0.1 | Remove interactive prompt | `main.go:62-76`: `force` without `dns-remove`/`dns-keep` reads stdin ("Do you want to remove dns records too?"). An embedded binary would **hang** the scheduler task loop. Make it non-interactive: default `dns-keep` (or error out) when neither flag is given. `[verified service-exec-go/main.go:62-76]` |
| S0.2 | Replace `deploy` shell-out | `main.go:30-39` still invokes `/scripts/service-deploy` (a shell script that will not exist in the scheduler image). Either port that path to Go or return a clear "not supported" error. `[verified service-exec-go/main.go:30-39]` |
| S0.3 | Static build | Build with `CGO_ENABLED=0` (Alpine/musl target) and `-ldflags="-s -w"`. |

### Phase 1 — Embed `service-exec-go` in the scheduler

| # | Task | Detail |
|---|---|---|
| S1.1 | Multi-stage Dockerfile | Add a `golang:alpine` builder stage to `framework-scheduler/Dockerfile`; copy `service-exec-go` sources (vendor or submodule — decision needed, see §5), build, copy binary to `/usr/local/bin/service-exec`. |
| S1.2 | Replace `$service_exec` | In `entrypoint.sh` (and `upgrade.sh`), replace the `docker run --rm <registry>/setup:...` string `[verified entrypoint.sh:144-158]` with `service_exec="/usr/local/bin/service-exec"`. All ~50 call sites keep working unchanged because the CLI contract (`<file> <start|stop|restart> [force dns-remove info debug]`) matches the current invocations. |
| S1.3 | Keep env compatibility | Ensure the env vars service-exec-go reads (`HOST_FILE`, `DOCKER_REGISTRY_URL`, `GLOBAL_VERSION`, `CA_PATH`, …) are exported by the entrypoint — they already are via `add_env` `[verified entrypoint.sh:9-21]`. |
| S1.4 | Volume access | No new mounts needed: the binary runs inside the scheduler which already mounts all `SYSTEM_*`/`USER_*`/`SHARED` volumes and docker.sock `[verified entrypoint.sh:142, 950-953]`. |
| S1.5 | Fallback switch | Add an env toggle (e.g. `USE_SHELL_SERVICE_EXEC=true`) that restores the old docker-run path, for rollback (see §4). |

### Phase 2 — Required development steps in `network-go` (re-checked against current code)

> ⚠️ The repository's `CLAUDE.md` gap list (D1–D15) is **outdated**. Several gaps are
> already fixed in the current source. The table below is the re-checked truth:

| # | Gap | Status (verified against current code) | Action |
|---|---|---|---|
| N1 | **Stale-rule pruning / policy deletion** | **OPEN — critical.** `DeleteForwardAccept` exists `[verified iptables.go:458-471]` but is **never called** from `ReconcileAll()` `[verified firewall.go:36-61]`. When `service-exec stop` removes a policy entry from `networks.json` (`RemovePolicyByName` `[verified service-exec-go/networksdb.go:193-207]`), network-go reloads the config but leaves the old iptables rule (and its DNAT/MASQUERADE counterparts) in the chains. | Implement a reconcile diff: after applying config rules, list each managed chain (host FORWARD/DOCKER-USER, nat PREROUTING, nat POSTROUTING, and per-container namespaces) and delete rules whose comment/pattern is no longer present in the config. |
| N2 | **Standalone POSTROUTING MASQUERADE policies** | **OPEN — blocking for VPN proxy.** MASQUERADE is now applied, but only as a side-effect of `nat: "dnat"` `[verified firewall.go:284-316]`. `applyNATRule` only branches on `policy.Nat == "dnat"` `[verified firewall.go:242]`. The scheduler's VPN flow starts pure postrouting services (`firewall-vpn-proxy-postrouting` etc.) `[verified scripts/scheduler/install.sh:386,417]` that express MASQUERADE-only rules. | Add support for `nat: "masquerade"` policies → call `InsertPostroutingMasquerade` / `InsertPostroutingMasqueradeForTarget` `[verified iptables.go:341-403]` directly, including the in-container variant `[verified iptables.go:532-576]`. |
| N3 | Hosts-file fallback resolution (was D1) | **OPEN.** `resolver.Resolve` uses `networks.json` only `[verified resolver.go:48-88]`. Any name not recorded in `networks.json` (e.g. `safebox-webserver` written by the scheduler directly into `hosts.local` `[verified entrypoint.sh:282-289]`) fails to resolve. | Add a fallback lookup in `/etc/system/data/dns/hosts.local` when the `ips` section has no match (mirror the shell script's `grep -w` behavior). |
| N4 | `STRICK_CHECK` / `ROLES` label filtering (was D2) | **OPEN.** `FindContainerName` does exact/selector/prefix matching but no label filtering `[verified network-go/docker/docker.go:267-334]`. | Only needed if multi-replica services with role-based selection are migrated; implement label filter on `ContainerList` if required. |
| N5 | Resolution retries (was D10) | **OPEN — minor.** `resolver.retries` is set but never used in `Resolve()` `[verified resolver.go:13-44]`. | Either implement the retry loop or remove the dead field. |
| — | `-t nat` missing on interface DNAT (was D4) | **FIXED** — `InsertPreroutingRuleOnInterface` now passes `-w -t nat -I PREROUTING -i …` `[verified iptables.go:330-338]`. | None. |
| — | Route injection never called (was D8) | **FIXED** — `reconcileIPs` calls `AddRouteInContainer` for every other configured network `[verified firewall.go:130-147]`. | None. |
| — | MASQUERADE never called (was D3) | **PARTIALLY FIXED** — see N2. | See N2. |
| — | Minor items (D5 misleading param, D6 `-d 0.0.0.0/0`, D11 header-line match, D13 per-word ESTABLISHED check) | Still present, low impact `[verified iptables.go:162-169, firewall.go:260]`. | Fix opportunistically; not blockers. |

**Conclusion:** after N1–N3, `network-go` covers the scheduler's firewall needs.
N1 and N2 are mandatory before the VPN postrouting/prerouting service files can be retired.

### Phase 3 — Deploy `network-go` as a managed daemon

| # | Task | Detail |
|---|---|---|
| D3.1 | Service file | Create `service-network-go.json` in the scheduler templates: `IMAGE: safebox/network-go` (image already built multi-arch by its `.drone.yml`), `NETWORK: "host"`, `EXTRA: "--pid host --cap-add NET_ADMIN --cap-add SYS_ADMIN --restart unless-stopped"`, volumes: `USER_CONFIG` (for `networks.json`), `SYSTEM_DATA` (hosts file fallback — needed for N3), `/var/run/docker.sock`. |
| D3.2 | Autostart | Register it in the init-services list in `install.sh`/entrypoint so it is started on first install and re-checked on scheduler startup — **replacing** the current `for FIREWALL in $(ls firewall*.json); do $service_exec $FIREWALL start & done` loop `[verified entrypoint.sh:1671-1676]`. |
| D3.3 | Health check | Add a "network-go running" guard in the entrypoint before any task that writes `networks.json`; start it via the embedded service-exec if absent. |
| D3.4 | `ip_forward` | The daemon writes `1` to `/proc/sys/net/ipv4/ip_forward` `[verified firewall.go:44-49]`; ensure the container has `NET_ADMIN` (it does) or document host-level sysctl as the canonical setting. |

### Phase 4 — Migrate scheduler flows away from one-shot firewall containers

| # | Task | Detail |
|---|---|---|
| F4.1 | Remote-access rules | `create_firewall_from_template` `[verified entrypoint.sh:183-213]` currently generates a one-shot `firewall:latest` container (`--privileged`). Convert to `NETWORK_POLICY` entries (service-exec-go records them into `networks.json` after start `[verified executor.go:622-658]`) or direct `networks.json` edits by the entrypoint. network-go then applies FORWARD/DNAT rules. |
| F4.2 | Delete flows | `remove_additionals` rewrites `OPERATION=DELETE` into `firewall-*.json` `[verified entrypoint.sh:638-653]`. Drop this: policy removal = `service-exec <file> stop force dns-remove` (config cleanup) + network-go pruning (N1). The rewrite loop and the `domain-*.json`/`firewall-*.json` handling are removed. |
| F4.3 | VPN services | Convert `firewall-vpn-proxy-postrouting` / `firewall-vpn-proxy-prerouting` / `firewall-vpn-smarthost-loadbalancer` service files `[verified install.sh:384-387, 415-418]` into `networks.json` policies (requires N2 for the postrouting ones). |
| F4.4 | Startup replay | With N1 in place, scheduler startup only needs to ensure network-go is running (D3.3); the daemon's initial `ReconcileAll()` re-applies everything from `networks.json`. |

### Phase 5 — Self-upgrade & rollback

| # | Task | Detail |
|---|---|---|
| U5.1 | Upgrade path | `upgrade_scheduler` `[verified entrypoint.sh:1071-1106]` starts a replacement scheduler container. Keep network-go **out** of that path: it stays running as a separate container across the swap. |
| U5.2 | Daemon update | Upgrading network-go itself = `service-exec service-network-go.containers.network-go restart` (brief window without reconciliation — acceptable; rules remain in place). |
| U5.3 | Rollback | `USE_SHELL_SERVICE_EXEC=true` env toggle (S1.5) restores the old docker-run behavior per container without code changes; firewall rollback = stop network-go and re-run the retained `firewall-*.json` one-shot files. |
| U5.4 | Version pinning | `networks.json` needs no schema version, but add a `"managed_by": "service-exec-go"` marker on the file's first write by `networksdb` to distinguish old/manual content during migration. |

### Phase 6 — Testing & acceptance criteria

1. `go test ./...` green in both Go modules (both already have unit suites; extend for N1–N3).
2. Integration test on a dev host:
   - install flow creates services, `networks.json` populated, network-go creates networks/IPs/rules;
   - `service-exec <svc> stop force dns-remove` → containers, hosts entries, `networks.json` entries **and iptables rules** all removed (N1);
   - remote-access enable/disable toggles FORWARD + DNAT rules correctly;
   - VPN postrouting/prerouting rules applied (N2);
   - scheduler self-upgrade: firewall rules survive and are re-reconciled without duplicates;
   - reboot/daemon restart: reconciliation is idempotent (no duplicate rules).
3. Security review: scheduler container remains unprivileged (no `--pid host`, no caps); network-go is the only privileged component.

---

## 3. Verified Answer — does `service-exec <file> stop force` clean `networks.json`?

**Yes for the scheduler's actual usage, with two caveats:**

1. The scheduler always calls `stop force dns-remove` `[verified entrypoint.sh:487, 698]`. Only the
   **combination** `force` + `dns-remove` triggers config cleanup — see the gate
   `if cfg.Force && cfg.DNSRemove && action != "init"` `[verified executor.go:61-66]`.
   - **IPs:** `RemoveIP` removes the hosts-file line **and** the `ips` entry
     `[verified executor.go:420-441, network.go:119-121]`.
   - **Networks:** `RemoveNetwork` deletes the Docker network and the `networks` entry
     `[verified executor.go:661-669, networksdb.go:131-144]`.
   - **Policies:** `RemovePolicyByName(containerName)` runs on **any** `stop`/`restart`
     **without** needing `force` — but only when the service JSON declares `NETWORK_POLICY`
     `[verified executor.go:445-449]`.
2. **Caveat A:** plain `stop force` (no `dns-remove`) leaves `networks`/`ips` entries in
   `networks.json` — the cleanup is not unconditional.
3. **Caveat B — the real gap:** cleaning `networks.json` does **not** remove the iptables
   rules network-go already applied, because pruning (N1) is not implemented yet.
   Until N1 lands, a stopped service leaves stale FORWARD/DNAT/MASQUERADE rules behind.
4. **Caveat C:** `IP`/`network` removals are keyed by `SELECTOR`/name; entries recorded
   under a random postfix container name are removed via `RemoveNetwork`'s prefix
   cleanup `[verified networksdb.go:137-141]`, while `RemoveIP` matches by selector only.

---

## 4. Risks

| Risk | Mitigation |
|---|---|
| Privilege escalation (embedding network-go) | Rejected by design — daemon stays in its own privileged container. |
| Stale firewall rules after service removal | N1 is a **hard blocker** before Phase 4. |
| Behavioral differences shell vs Go service-exec | Side-by-side A/B run of both binaries against the same service JSON during Phase 1 (feature-flag S1.5). |
| networks.json concurrency (scheduler writes vs daemon reads) | Single writer (scheduler/service-exec-go) + daemon reloads whole file on change; MD5 watcher already handles it `[verified network-go/main.go:98-111]`. Consider atomic write (tmp+rename) in `networksdb.save`. |
| network-go container stops while rules are needed | `--restart unless-stopped` + startup guard (D3.3). |

---

## 5. Decisions needed

1. **Source integration:** vendor `service-exec-go` into this repo, git submodule, or build from the published image/binary at CI time?
2. **Standalone masquerade policy shape** (N2): extend `nat: "masquerade"` in `PolicyConfig` `[verified network-go/config/config.go:33-44]` — confirm the `from`/`to` semantics for the VPN postrouting services with the original `firewall-add` env-var pairs.
3. **`firewall:latest` one-shot image:** retire entirely after Phase 4, or keep as an emergency fallback image?
4. **`networks.json` ownership:** keep service-exec-go as the only writer, or allow the entrypoint to write policy entries directly for scheduler-generated rules (remote access)?





---

## 6. Implementation status

The topology of §1 is built.

### How it works

- `Dockerfile` copies `/usr/local/bin/service-exec` from the image `SERVICE_EXEC_IMAGE`
  (built from `service-exec/service-exec-go`). This answers §5.1.
- `scripts/scheduler/service-exec.sh` runs that binary for every `$service_exec` call.
- Neither image contains the `docker` command. The scripts use the Engine API through
  `scripts/scheduler/docker-api.sh` (`curl` and `jq`); service-exec-go has its own
  client, which translates the `docker run` options of the service files.
- There is no switch back to the shell version: `USE_SHELL_SERVICE_EXEC`, the
  `setup` command line and `upgrade.sh` were removed. An installation which has the
  variable set ignores it.
- `create_framework_json` writes three containers into `service-framework.json`:
  the scheduler, the webserver and `network-go` (host network and PID namespace,
  `NET_ADMIN`, `SYS_ADMIN`, `SYS_PTRACE`, `--restart=unless-stopped`). The scheduler
  entry carries `UPGRADE=true`, or a scheduler started from the file exits once
  applications use `172.19.x` subnets.
- `ensure_network_go` starts network-go at startup and before tasks which record rules.
- `firewall-*.json` files are not rewritten: service-exec-go records their containers
  as `networks.json` policies (§5.4: service-exec stays the only writer). This covers
  the app templates, the VPN files, the remote access file and the `PRE_START` /
  `POST_START` references of the system services. No `firewall` image is needed (§5.3).

### Settings

| Variable | Default | |
|---|---|---|
| `NETWORK_GO_IMAGE` | `network-go` | below `DOCKER_REGISTRY_URL` |
| `NETWORK_GO_VERSION` | `GLOBAL_VERSION` | |
| `FRAMEWORK_SCHEDULER_VERSION` | tag of the started image, else `latest` | |

### Plan items

| Item | State |
|---|---|
| S0.1–S0.3 | done in service-exec-go; `deploy` without `/scripts/service-deploy` is an error |
| S1.1–S1.5 | done; the shell version was removed |
| N1–N5 | done in network-go (it owns its chains, so obsolete rules disappear) |
| D3.1–D3.4 | done, as a container of `service-framework.json` instead of its own file |
| F4.1–F4.4 | done by translating the firewall files, not by rewriting the flows. The startup replay of `firewall*.json` stays: it also migrates an existing installation |
| U5.1–U5.3 | done. U5.4 (`managed_by` marker) not done: translated entries carry `origin` |

### Fixed on the way

- Upgrading from `service-framework.json` removed the only scheduler when it already
  had the name in the file. The old one is now renamed first and removed only when
  the new one runs.
- Disabling remote access left the rule: the file was deleted before the background
  `service-exec` read it. This happened with the shell setup too.
- A replaced webserver can get another address, while `safebox-webserver` in the
  hosts file kept the old one. The remote access rule now names the container, and
  saving remote access records the current address.
- The registry password is no longer printed when an upgrade starts the new
  scheduler, nor repeated in `DOCKER_REGISTRY_ENVS`.

### Before a release

1. Build and publish `service-exec-go` first. The scheduler image copies its
   binary, and a binary which still runs `docker` cannot work in it.
2. Publish the current `network-go` to the registry the installations use, under
   the version they ask for (`NETWORK_GO_VERSION`). `network-go:latest` in the
   development registry was built on 2026-06-17 and is the old daemon.
3. Release the three together: the scheduler needs both.

### Limits

- After switching an existing installation, rules which the shell script added to
  `DOCKER-USER` stay until the host restarts; removing an application does not
  remove them.
- The smarthost domain settings take the webserver's address when remote access is
  saved; after an upgrade it may have to be saved again (not tested).
- `proxy-scheduler` was not changed. `check_certificates.sh` and
  `check_proxy_state.sh` still run `$DOCKER_REGISTRY_URL/setup:latest`, the shell
  service-exec, to start Let's Encrypt and to recreate the proxies. So the `setup`
  image is still needed, and `firewall` containers of those service files run as
  before: they add `DOCKER-USER` rules and do not update `networks.json`.
- The VPN rules were checked without a VPN tunnel.

### Testing

`test/e2e.sh` runs the whole platform in Docker-in-Docker: bootstrap, the Docker
API helper against a registry with a password, install, application deployment,
firewall checks by connecting, the status and update tasks, two upgrades, a Docker
restart, removal, migration, the VPN rules and remote access. The test saves the
remote access domain last, because that makes the proxy scheduler restart the
proxies. Last full run: 73 passed, 0 failed (2026-12-30).

Seen, not changed: the `settings` task reports `set_guard: not found`, and
`setfacl -d -m o:65534:rw` at startup is rejected as invalid. Both happen without
this change too.

### Test server

The test server (bootstrapped, no `install` run) has the Go setup, with the images
tagged `go`: `framework-scheduler:go`, `network-go:go`, `service-exec-go:go`. The
builds which still had the `docker` command are tagged `go-cli`. Rules
were checked there by connecting between temporary containers, including NAT inside
a non-root container. The `:latest` images are still there for going back, the
previous configuration is in `/root/safebox-go/backup/config-before-go.tgz` and the
sources are in `/root/safebox-go`. The `go` tags exist only on that server, so the
`PULL ERROR` lines in the log are expected.

---

## 7. `NETWORK_POLICY` and `DOMAINS` in service files (2026-12-31)

Every service file declares, for each container, what may reach it
(`NETWORK_POLICY`) and under which domains it is published (`DOMAINS`). The
framework-scheduler processes both before the containers start. This replaces
the statement of `proxy-scheduler/TRAEFIK_MIGRATION.md` that the scheduler
generates no proxy configuration; the rest of that guide still applies.

### Format

```json
{
  "main": { "SERVICE_NAME": "nextcloud" },
  "containers": [
    {
      "NAME": "nextcloud", "SELECTOR": "nextcloud", "NETWORK": "nextcloud-net",
      "NETWORK_POLICY": [
        { "FROM": ["central-proxy"], "TO": ["nextcloud"], "PORT": 80, "PROTO": "tcp" }
      ],
      "DOMAINS": [
        { "DOMAIN": "cloud.example.org", "ALIASES": [], "PORT": 80 }
      ]
    }
  ]
}
```

`NETWORK_POLICY` is as `service-exec` reads it: `FROM`, `TO` (default: the
`SELECTOR`), `PORT` or `PORTS`, `PROTO`, `IFACE`, `NAT`. Publishing a domain
opens nothing by itself: the container declares the rule which lets the proxy
reach it, and a domain without one is reported.

| `DOMAINS[]` field | Default | Meaning |
|---|---|---|
| `DOMAIN` | required | host name; also the name of the route file |
| `ALIASES` | `[]` | further host names |
| `PORT` | `80` | port of the container |
| `HOST` | the `SELECTOR` | name under which the proxy reaches it |
| `PATH` | none | only requests below this path |
| `HTTPS` | `true` | `false`: plain HTTP only; else HTTP is redirected |
| `CERT_RESOLVER` | `letsencrypt` | resolver of `traefik.yml`; `""`: default certificate |
| `ALLOWED_NETWORK` | `[]` | networks allowed to connect |
| `BASIC_AUTH` | none | list of `"user:password-hash"` |

### Processing

`scripts/scheduler/network-policy.sh` does it. The wrapper `service-exec.sh`
calls it, so it covers every start and stop by the scheduler, `install.sh` and
the `create_service` task. At its start the scheduler also processes all service
files which are already there.

- **`networks.json`:** the rules get the `origin` `scheduler:<file>`.
  `service-exec` records the rules of a started container too; these copies are
  dropped. Rules written by hand or by firewall files stay. The file is locked as
  `service-exec` locks it.
- **Traefik:** one file per domain in `PROXY_DOMAINS_DIR`, with a first line
  naming the service file. The proxy watches the folder, so it is not
  restarted. A file written by hand, or a domain of another service file, is not
  overwritten.
- **Removal:** `stop force dns-remove` removes the rules and route files of the
  service. At start, those of service files which are gone are removed.
- **Changes:** if only `DOMAINS` or `NETWORK_POLICY` of a `create_service` task
  changed, the containers are not recreated.
- **Errors:** an invalid entry is not published. The warning is in the log and in
  the answer of the task.

| Setting | Default |
|---|---|
| `PROXY_NAME` | `central-proxy` |
| `PROXY_DOMAINS_DIR` | `/etc/user/config/central-proxy/domains` |

The guide places the Traefik configuration in `/etc/user/config/traefik`; the
`central-proxy` service of `templates/variables` uses the folder above.

### Status

| Item | Status |
|---|---|
| Processing of both arrays | done |
| `templates/service.json`, `service-framework.json` hold both arrays | done; the web page has the rule for the proxy, its domain comes from `install` or `settings` |
| Remote access domain of the web page | done: `DOMAINS` of the webserver in `service-framework.json`, see section 8 |
| `NETWORK_POLICY` and `DOMAINS` in the application templates (`safebox-apps`) | open; they still ship `domain-*.json` and `firewall-*.json` |
| `install` deploys the system services, `central-proxy` included | done with `PROXY_ENGINE=traefik`, see section 8 |
| Removal of `proxy-scheduler` and `letsencrypt` | open |

### Limits

- The proxy resolves a container by its `SELECTOR` through `core-dns`, which has
  to run.
- `ALLOWED_NETWORK` sees the client's address when the frontend sends the PROXY
  protocol, as the local load balancer does (section 8).
- The route of a stopped service stays; the proxy answers with an error.
- A `cron` job only places a `start_service` task, so what it starts goes through
  the scheduler, which processes the declarations as well.


## 8. Traefik as the proxy (`PROXY_ENGINE=traefik`, 2026-12-31)

The default is `legacy`: the installation and the old proxy stay as before.
With `traefik`:

- `install` with `SMARTHOST_PROXY` on runs `install-proxy.sh`, which creates
  `core-dns` and `central-proxy`, and `local-loadbalancer` (`LOCAL_PROXY`),
  `local-backend` (`LOCAL_BACKEND`) and `cron` (`CRON`) from
  `templates/variables/`. Without `LOCAL_PROXY` the proxy listens on 80 and 443.
- `REMOTE_ACCESS` may name the domain itself, or be `yes` with
  `REMOTE_ACCESS_DOMAIN` (this works with both engines).
- `install` and `settings` write the domain of the web page into `DOMAINS` of the
  webserver in `service-framework.json` (with both engines). Traefik needs no
  `firewall-safebox.json` and `domain-safebox.json`; the old proxy still gets them.
- The domain files of the old proxy are translated: service files of
  `domain-check` containers (which are not started) and `smarthost-domains/`.
- Without `LETSENCRYPT_MAIL`, or with `SELF_SIGNED_CERTIFICATE`, domains get
  Traefik's own certificate. `ACME_CA_SERVER` names another authority.

### PROXY protocol

Both entry points of `central-proxy` accept it (also connections without it), and
`local-loadbalancer` sends it, so Traefik sees the address of the client. The load
balancer is on a network of its own and traffic between networks is masqueraded,
so its connections come from the gateway of the `central-proxy` network, which is
trusted. Without `LOCAL_PROXY` the proxy publishes its ports itself and clients
can arrive through the gateway, so `install` takes it off the list; whoever sets
`PORTS` by hand has to do the same. Also trusted are the containers of the
`central-proxy` network (`172.18.200.2`-`.255`). A frontend elsewhere, such as the
VPN proxy client, has to be added to `trustedIPs` in
`templates/variables/central-proxy.json`. This replaces the "no PROXY protocol"
shape of `TRAEFIK_MIGRATION.md`.

### Settings of the old proxy as `DOMAINS` fields

| Old setting | Field | Note |
|---|---|---|
| `DOMAIN`, `*.domain` | `DOMAIN` | a wildcard gets no Let's Encrypt certificate |
| `ALIASES_HTTP`, `ALIASES_HTTPS` | the same, or `ALIASES` for both | |
| `LOCAL_NAME`, `LOCAL_IP` | `HOST` (default: `SELECTOR`) | |
| `HTTPS_PORT` / `HTTP_PORT` | `PORT`; `HTTP_PORT` serves plain HTTP instead of redirecting; `HTTPS: false` | |
| `REDIRECT_HTTPS`, `REDIRECT_HTTP` | `REDIRECT`, `REDIRECT_HTTP` | |
| `ERROR_PAGE` | `ERROR_PAGE` (`host[:port]/path`) | shown with status 404, no redirect |
| `MAX_BODY_SIZE` | `MAX_BODY_SIZE` | Traefik then buffers requests and responses |
| `DEBUG` | `DEBUG` | access log of this domain |
| `ALLOWED_NETWORK` | `ALLOWED_NETWORK`; `ALLOW_READ: true` leaves `GET`/`HEAD` open as before | |
| `BASIC_AUTH: "TRUE"` | `BASIC_AUTH: true`, or a list of `user:hash` | `true` takes the users of the password file. Left off on the web page's own domains while the password file has users: the page signs them in itself, so the browser would ask twice |
| `ALTERNATE_LOCATION_PATH` | further entries with `PATH`, `STRIP_PATH`, `TARGET_PATH` | several service files may add paths |
| haproxy TLS passthrough | `PASSTHROUGH: true`, `PROXY_PROTOCOL: true` | |

Always on in Traefik: forwarded headers, websockets; `central-proxy` allows 300s
for a request.

### Open

- The VPN proxy client still forwards to the old load balancer; `install` only warns.
- `request_letsencrypt` and the certificate status of the web page are not replaced.
- Own public ports need further entry points of Traefik.

### Tests

`test/system-services.sh` (every setting against a running Traefik) and
`test/install-proxy.sh` (installation from the web page's `installation.json`).
