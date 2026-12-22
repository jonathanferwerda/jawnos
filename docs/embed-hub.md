# Shared embedding hub (Ollama on ks5)

A dedicated Ollama container on the `hub` guest of the ks5 Proxmox host serves
embeddings to the house. The **index stays on each device**; only the model
compute is shared. Devices stop loading `nomic-embed-text` themselves and ask
the hub instead.

Verified 2026-12-11. `ks5` is the Proxmox host; `hub` is LXC 101 on it, the
JawnOS house (`device=server`, `working_port` 45545). The container lives in the
guest, not on the hypervisor.

## Topology and SSH route

| Name | What | Address |
| --- | --- | --- |
| `ks5` | Proxmox host, `jawn` with passwordless sudo | `100.64.0.11:8022` (tailnet) |
| `hub` | LXC 101, the JawnOS house; `jawn`, no sudo | `100.64.0.2:8022` (tailnet), `10.20.0.20` (LAN) |
| `dev` | LXC 100, the computer/primary checkout | `100.64.0.4:8022`, `10.20.0.10` (LAN) |
| `laptop` | the working route from dev to hub | `100.64.0.3:8022` |

On 2026-12-11 the direct TCP path from dev to `ks5` and to `100.64.0.2:8022`
happened to answer, but dev was **not authorized** on the hub and the laptop's
`known_hosts` held a stale host key. Both were fixed; the supported route is
the laptop jump.

### dev: `~/.ssh/config` (0600)

```sshconfig
Host hub
	HostName 100.64.0.2
	Port 8022
	User jawn
	IdentityFile ~/.ssh/id_ed25519_github
	IdentitiesOnly yes
	ProxyJump laptop

Host ks5
	HostName 100.64.0.11
	Port 8022
	User jawn
	IdentityFile ~/.ssh/id_ed25519_github
	IdentitiesOnly yes
```

`ssh hub` now reaches the guest through the laptop and returns `hostname` =
`hub`. `ssh ks5` stays the direct Proxmox admin route.

Two trust steps make the jump work:

1. **Laptop trusts the hub's host key.** The laptop's old
   `[100.64.0.2]:8022` entry no longer matched the guest's host key. Verify the
   real key inside the guest before accepting it:

   ```sh
   ssh ks5 'sudo -n pct exec 101 -- ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub'
   ```

   It is `SHA256:rtccgqKSJkU0JLps7CaJ5eZpvDqpPWsQxt9UEAGjTYo`. On the laptop:

   ```sh
   ssh-keygen -R '[100.64.0.2]:8022'
   ssh-keyscan -t ed25519 -p 8022 100.64.0.2 >> ~/.ssh/known_hosts
   ```

2. **The hub authorizes dev's key.** The hub's `~/.ssh/authorized_keys` already
   held the laptop's PVE `jawnos-agent` key; dev's `id_ed25519_github` public
   key was appended (streamed over stdin, never printed) and the file kept
   `jawn:jawn 0600`. Do not put key material in this doc or a commit.

The hub guest's `jawn` has no `sudo`. Administer the container through the
Proxmox host:

```sh
ssh ks5 'sudo -n pct exec 101 -- docker ps'
```

## The container

Docker 26.1.5 and Compose 2.26.1 run inside the `hub` LXC. The guest was
already configured for it: `features: nesting=1,keyctl=1`, cgroup v2 with
`memory`/`pids`, overlay2, `ip_forward=1`. Installed as root through the
Proxmox host, then `hello-world` passed before the Ollama image was pulled:

```sh
ssh ks5 'sudo -n pct exec 101 -- env DEBIAN_FRONTEND=noninteractive apt-get install -y docker.io docker-compose'
```

Do **not** install Docker on the Proxmox host.

The project lives at `/home/jawn/embed` in the guest:

| File | Mode | Contents |
| --- | --- | --- |
| `docker-compose.yml` | 0644 | the two services and the named volume |
| `Caddyfile` | 0644 | bearer-token gate for the public bindings |
| `.env` | 0600 | `EMBED_TOKEN=<64 hex chars>` |

`docker-compose.yml`:

```yaml
name: jawnos-embed

services:
  ollama:
    image: ollama/ollama:latest
    container_name: jawnos-embed
    restart: unless-stopped
    ports:
      - "127.0.0.1:11435:11434"
    volumes:
      - ollama:/root/.ollama
    environment:
      OLLAMA_HOST: "0.0.0.0:11434"
      OLLAMA_MAX_LOADED_MODELS: "2"
      OLLAMA_NUM_PARALLEL: "1"
      OLLAMA_KEEP_ALIVE: "24h"
    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "3"

  proxy:
    image: caddy:2-alpine
    container_name: jawnos-embed-proxy
    restart: unless-stopped
    depends_on:
      - ollama
    ports:
      - "100.64.0.2:11434:11434"
      - "10.20.0.20:11434:11434"
    environment:
      EMBED_TOKEN: "${EMBED_TOKEN:?set EMBED_TOKEN in .env}"
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile:ro
    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "3"

volumes:
  ollama:
    name: jawnos-ollama
```

`Caddyfile`:

```caddyfile
:11434 {
	@noauth not header Authorization "Bearer {$EMBED_TOKEN}"
	respond @noauth 401
	reverse_proxy ollama:11434
}
```

What the bindings mean:

- Ollama itself is published on `127.0.0.1:11435` only, so it is reachable
  only from the guest. It is never the public face.
- Caddy is the only listener on `11434`, bound to the tailnet address
  `100.64.0.2` and the private bridge address `10.20.0.20`. Nothing is bound
  to the Proxmox host's public interface.
- Caddy rejects any request whose `Authorization` header is not exactly
  `Bearer <EMBED_TOKEN>` with `401`, then proxies to Ollama.

Disk at deployment: the guest rootfs was grown online from 20 G to 28 G
(`pct resize 101 rootfs +8G`, no restart); after the images and both models it
uses 18 G and has 11 G free.

Models:

```sh
ssh ks5 'sudo -n pct exec 101 -- docker exec jawnos-embed ollama pull nomic-embed-text'
ssh ks5 'sudo -n pct exec 101 -- docker exec jawnos-embed ollama pull granite-embedding:278m'
```

`nomic-embed-text` (274 MB, 768 dimensions) is the client's default. The
`granite-embedding:278m` (562 MB) is the Coding agent's code-index model, so the
two coexist rather than evicting each other. Both stay loaded: a cold load on
the loaded hub measured 13-15 s, past the Guide's 10 s query timeout, while a
warm embed is about 0.05 s. The two models cost roughly 1 GB of the 14 GiB
guest.

### The token

Generated on the hub with `openssl rand -hex 32`; it was never written to a
tracked file or printed. To hand it to a device setting:

```sh
ssh hub 'sed -n "s/^EMBED_TOKEN=//p" /home/jawn/embed/.env'
```

Treat that output as a secret: paste it into the app's key field, not into a
tracked file, a commit, or a shared shell history. `.env` is `0600`; the
Compose environment expands `${EMBED_TOKEN}` at start.

## Device settings: per class, with a house fallback

The client reads three `mail` settings:

- `ollama_embed_url` - the endpoint, including `/api/embed`.
- `ollama_embed_key` - the bearer for a non-local embedding endpoint.
- `ollama_key` - the Ollama Cloud chat key. It is **not** the embedding bearer;
  replacing it with the hub token would break the cloud chat.

`ai_embedding_url` (`lib/JawnOS/Domain/Ai2.pm:1090`) resolves the environment
override, then the device-class row, then the house `all` row, then the hosted
fallback. `ai_embedding_key` (`Ai2.pm`) resolves the class key, then the `all`
key. `ai_embedding_local_url` (`Ai2.pm:1081`) treats only localhost/loopback as
key-free; a tailnet/LAN URL needs a key.

**Resolution is by device class.** `ai_embedding_url` calls `setting_grabber`
with no device. `mail` is not in `@gb::machine_setting_apps` and
`ollama_embed_url` is not in `@gb::machine_setting_pairs`, so the read takes
the configured device class (`computer`, `mobile`, `controller`, `server`), not
a signatorial. A `device=server` row is the server's own, not a broadcast; the
`all` row is the fallback for any class without a row.

The live row today is:

```
mail | ollama_embed_url | computer | http://127.0.0.1:11434/api/embed
mail | ollama_key       | computer | (the cloud chat key; leave it)
```

### The setting plan

Apply through `/manager/setting_setter` (the Configure route; never a raw write):

| device | `ollama_embed_url` | `ollama_embed_key` |
| --- | --- | --- |
| `all` | `http://100.64.0.2:11434/api/embed` | the hub token |
| `computer` | `http://127.0.0.1:11434/api/embed` | empty |
| `mobile` | `http://127.0.0.1:11435/v1/embeddings` | empty |
| `controller` | `http://100.64.0.2:11434/api/embed` | the hub token |
| `server` | `http://127.0.0.1:11435/api/embed` | empty |

The `mobile` row is local only when the phone has the optional llama.cpp
runtime (`~/llama/llama-server` and `~/llama/nomic.gguf`) and the server is
packaged in the APK's native-library directory. Android refuses to execute a
binary copied into app data, so it ships as `libbin_llama.so` and
`files/usr/bin/llama-server` links to it. President starts the local server
through `perl/Embed.pl`. If the local server is down, the embedding call
retries the house `all` row (the hub) with the house key; the device setting
stays local. The embed server has no idle unload: once started it stays
resident while the house runs, so every Guide/help semantic query is local.

The measured single-query latency was ~0.10 s local on the dev box, ~0.15 s
local on the Table, ~0.20 s on the phone's llama.cpp server, and ~1.13 s from
the phone through the hub. The `computer` row stays local for the
desk/laptop/Table. The phone uses its own llama.cpp server when that runtime is
installed; otherwise it keeps the hub row. The controller uses the hub. Set the
`computer` row to the hub URL if you want the build compute offloaded. The
`all` row is the fallback for any device class without its own row.

Do not replace `ollama_key` with the hub token: the cloud chat uses that key.
The hub token goes in `ollama_embed_key`; the settings route seals it with the
house key (`JS1:...`) before the write, and the read decrypts it, so the
token is not stored in plaintext.

## Privacy

The `/api/embed` request carries the text being embedded: help-topic text and
learned documents when an index is built, and the person's query when the
Guide or voice asks for a semantic scope. The local indexes store raw text;
when the hub URL is remote (not loopback), `ai_embedding_texts` filters the text
before the request. With the hub URL those texts go to the house's ks5 guest
over the tailnet or the private bridge instead of the hosted
`https://ollama.com/api/embed` fallback.

- The index and its vectors remain on each device. Only the text and the
  returned vector cross the wire.
- The port is not public. It is bound to `100.64.0.2` and `10.20.0.20`; the
  hub's firewall is Tailscale's own rules, and its `10.20.0.20` is the private
  Proxmox bridge.
- The bearer token is a credential. Caddy does not log request headers or
  bodies by default; keep it that way, and do not enable Ollama debug logging
  on a hub that sees the person's queries.
- `ks5` is the house's own Proxmox host, not a third-party embedding VPS. If
  the owner treats ks5 as off-site, the query text leaves the LAN, but it does
  not go to a model vendor.

## Reliability

- **A failed build keeps the old index.** `semantic_build` returns the error
  and leaves the previous index in place (`lib/JawnOS/Domain/Semantic.pm:400-404`).
- **A failed query falls back to lexical.** `semantic_query` returns the error
  (`Semantic.pm:549-558`); the Guide/voice turn continues with the lexical
  matcher and no semantic scope (`Semantic.pm:380-383`).
- **Failure cooldown.** `_semantic_embed` records a failure and answers
  immediately for the next `$SEMANTIC_EMBED_FAIL_TTL` seconds
  (`Semantic.pm:48,384-397`). The value in this tree is **60 seconds**, not
  five minutes. The container's `OLLAMA_KEEP_ALIVE=24h` is a separate idle
  unload of the model, not the failure cooldown; the long keep-alive keeps the
  first query after an idle period off the cold-load path, where the hub's
  measured load (13-15 s) exceeds the 10 s query request timeout. A down hub
  therefore costs one failed call per minute per worker, not a timeout on
  every lexical miss.
- **Bounded calls.** Connect timeout 4 s, request timeout 10 s, batch size 32
  (`Ai2.pm:1124-1137`).
- **Capacity.** Two loaded models (nomic for the Guide, granite for the code
  index) and one parallel request keep the 14 GiB guest within its existing
  JawnOS footprint; the pair costs roughly 1 GB. One loaded model made the two
  callers evict each other, and the next Guide query paid the cold load.

## Verification

All commands below are safe to re-run. They use a neutral string, no private
data.

```sh
# 1. The route reaches the guest, not the hypervisor.
ssh hub 'hostname; whoami'
# hub
# jawn

# 2. Both containers are up.
ssh ks5 'sudo -n pct exec 101 -- docker ps --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}"'

# 3. The model answers on the guest's loopback (bypasses the token gate).
ssh hub 'curl -sS -H "Content-Type: application/json" \
  -d "{\"model\":\"nomic-embed-text\",\"input\":\"neutral house test\"}" \
  http://127.0.0.1:11435/api/embed'
# 200, 9,653 bytes, embeddings[0] has 768 floats

# 4. The token gate rejects an anonymous request on both bindings.
curl -s -o /dev/null -w 'tailnet %{http_code}\n' http://100.64.0.2:11434/api/tags
curl -s -o /dev/null -w 'LAN     %{http_code}\n' http://10.20.0.20:11434/api/tags
# tailnet 401
# LAN     401

# 5. The device path works from dev with the token.
EMBED_TOKEN=$(ssh hub 'sed -n "s/^EMBED_TOKEN=//p" /home/jawn/embed/.env')
curl -sS -H "Authorization: Bearer $EMBED_TOKEN" \
  -H 'Content-Type: application/json' \
  -d '{"model":"nomic-embed-text","input":"neutral house test"}' \
  http://100.64.0.2:11434/api/embed
# 200, embeddings[0] has 768 floats
```

The 2026-12-11 run returned 768 dimensions from both the loopback and the
tailnet bearer path, and `401` from both bindings without the token.

## Operations

```sh
# Status, logs, restart, model list.
ssh ks5 'sudo -n pct exec 101 -- docker ps'
ssh ks5 'sudo -n pct exec 101 -- docker logs --tail 50 jawnos-embed'
ssh ks5 'sudo -n pct exec 101 -- docker compose --project-directory /home/jawn/embed restart'
ssh ks5 'sudo -n pct exec 101 -- docker exec jawnos-embed ollama list'

# Update a model (pull while the old one still answers; Ollama swaps on use).
ssh ks5 'sudo -n pct exec 101 -- docker exec jawnos-embed ollama pull nomic-embed-text'

# Rebuild after editing the Compose file or Caddyfile.
ssh ks5 'sudo -n pct exec 101 -- docker compose --project-directory /home/jawn/embed up -d'
```

Do not restart the JawnOS house to update the embed container. The two are
independent; a house restart is only for app-source changes, through
`scripts/restart.pl`.

If the hub's JawnOS master is hung - `restart.pl --status` says no master while
`./jawn` and `President.pl` are still running - run
`ssh hub 'cd ~/jawnos && perl scripts/house_repair.pl'`. It stops the stale
tree, installs and starts the user `jawnos.service`, and waits for the control
socket. The full procedure is `docs/hub-repair.md`.

If Docker ever stops starting inside the guest, check the Proxmox feature
flags (`nesting=1,keyctl=1`), the cgroup controllers (`memory`, `pids`), and
`overlay`. All three were present for this deployment.
