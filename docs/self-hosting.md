# Hosting KyberCN

## 1. Dedicated Windows host

Start the room in the Launcher. Choose Join on this PC to start a separate player. While a public invitation is active, Join via SakuraFRP connects through the advertised ports using the host's local Mods. The server continues running when the player exits. The host runs BFII in dedicated mode and uses the EA account session. LAN rooms do not register with the public KYBER API.

| Service | Transport | Scope |
| --- | --- | --- |
| Gameplay | UDP, configurable (default 25200) | Players |
| Room metadata | UDP 25249, then 25248/25247/25246 | Discovery and direct join |
| Optional Mod downloads | TCP, preferred 26212 | Players with a download address |
| Control | TCP, preferred 19103 | Loopback only; never publish |

A SakuraFRP invitation uses two tunnels. The game uses UDP. The other tunnel carries UDP discovery or, on supported non-mainland nodes with Mod sharing, HTTP room metadata and downloads. Keep the entire invitation intact. Ports need not be adjacent or match the local ports. A tunnel marked online is not proof of an end-to-end join: verify from another network.

### Offloading mod downloads

Enable room mod distribution before starting. Export the package from the running host and keep SakuraFRP mod transfer off. The default two UDP tunnels still carry gameplay and room information, including the manifest digest. The export is local; KyberCN does not upload mods.

Serve the exact export on a separate HTTPS origin, for example:

```text
https://downloads.example.org/pack/manifest.json
https://downloads.example.org/pack/mods/0/<filename>
https://downloads.example.org/pack/mods/1/<filename>
```

Keep the original manifest bytes, file names and numbered directories. Use static file URLs, not a cloud-drive preview, login page or expiring query string. Support GET and byte ranges for downloads. Verify the directory URL in the public invite dialog. The full invitation includes `#mods=https://downloads.example.org/pack/manifest.json`. Clients confirm the origin and check the manifest against the room digest, then verify each file with SHA-256. Clients may instead select a local copy of the exported folder. A changed package requires a new export. Only share files you have permission to distribute; room passwords do not restrict access to the download site.

### Local commands

Local status and stop commands, run from the extracted package directory:

```powershell
.\dedicated_runtime\scripts\run-dedicated.ps1 -Action Status
.\dedicated_runtime\scripts\run-dedicated.ps1 -Action Stop
```

Without a port argument both commands use the recorded session. The requested game port is preferred, not guaranteed. Use the lobby address or the exact invite shown after startup. The launcher and server must use matching runtime components. Do not distribute game files, logs, access keys or saved user profiles.

## 2. Self-hosted API and proxy

This path is not the same as direct hosting. It is the path for replacing the official Kyber API/proxy stack so servers can register with your API and clients can join through your proxy list.

Current mandatory services:

- MongoDB, configured with `MONGO_URI`.
- RabbitMQ, configured with `AMQP_URL`.
- EA JWKS endpoint, configured with `EA_JWKS_ENDPOINT`.
- Stable JWT signing keys if more than one API instance or any proxy is used.

Optional services:

- Redis via `REDIS_URI` for caches.
- MinIO via `MINIO_HOST`, `MINIO_ACCESS_KEY`, and `MINIO_SECRET_KEY` for downloads and hosted mod assets.
- Docker auth certificates via `DOCKER_CRT_PATH` and `DOCKER_KEY_PATH`.

Minimum API environment:

```bash
GRPC_PORT=9027
HTTP_PORT=9028
MONGO_URI=mongodb://mongo:27017/kyber
AMQP_URL=amqp://guest:guest@rabbitmq:5672/
EA_JWKS_ENDPOINT=https://example.invalid/ea-jwks.json
WHITELIST_ENABLED=false
KYBER_CONFIG_DIR=/srv/kyber-api/config
JWT_PRIVATE_KEY_PATH=private.pem
JWT_PUBLIC_KEY_PATH=public.pem
JWT_KEY_DIR=/srv/kyber-api/jwt
DOCKER_KEY_DIR=/srv/kyber-api/docker
```

Minimum API config files under `/srv/kyber-api/config`:

- `event-blacklist.yaml`
- `whitelist.yaml`
- `proxies.yaml`

Example files are in `API/config/*.example`.

Minimum proxy environment:

```bash
SERVER_IP=0.0.0.0
SERVER_PORT=8080
JWKS_URL=https://api.example.com/.well-known/jwks.json
```

Compose starter:

```bash
docker compose -f docker-compose.selfhost.yml up --build
```

Before using the compose file for a real public deployment:

- Copy `API/config/proxies.yaml.example` to `API/config/proxies.yaml` and set the proxy `ip` to the public DNS name clients will use. If the proxy is not behind a default `80`/`443` reverse proxy, include `host:port`.
- Match the proxy address scheme with `KYBER_WS_SCHEME`. Use `wss` for TLS reverse proxies and `ws` for plain local/dev deployments.
- Use HTTPS/WSS in production. Plain HTTP/WS is only acceptable for local or private testing.
- Keep stable JWT keys if proxy tokens must survive API restarts or if proxies are started before/independently of the API.
- Expose API gRPC, API HTTP, and proxy WebSocket ports through your reverse proxy/firewall.
- The compose file mounts `./API/jwt` read-only. Either let the API generate ephemeral keys by leaving `JWT_PRIVATE_KEY_PATH` and `JWT_PUBLIC_KEY_PATH` unset, or create the key files before starting compose if you configure those variables.

Client/host environment for a self-host API:

```bash
KYBER_API_HOSTNAME=api-rpc.example.com:9027
KYBER_HTTP_HOSTNAME=api.example.com
KYBER_API_INSECURE=0
KYBER_WS_SCHEME=wss
```

Use `KYBER_API_INSECURE=1` and `KYBER_WS_SCHEME=ws` only for plain HTTP local/dev deployments.

Docker build commands must be run from each component directory with the repository root passed as the `base` build context:

```bash
cd API
docker build --build-context base=../ . -t kyber-api:local

cd ../Proxy
docker build --build-context base=../ . -t kyber-proxy:local
```

## Compatibility requirements

Default behavior should remain official-compatible:

- Without environment overrides, API hosts still resolve to official Kyber endpoints.
- `KYBER_ONLINE_MODE` defaults to online behavior.
- Online server registration still returns `RequiresProxy=true` and hides direct IP/port.
- Offline/direct mode must not request join tokens or register servers.
- Official/self-host WebSocket scheme must be passed to the Module through `KYBER_WS_SCHEME`.

## Known blocker for full proxy replacement

The Module contains a disabled proxied connect branch in `ClientConnectToAddressHk` (`if (false && ... info.isProxied)`). UDP proxy sockets are still initialized through `UDPSocket`, but proxy join behavior needs a dedicated end-to-end test before changing this branch. Do not treat API+Proxy self-hosting as production-ready until official proxy join, self-host proxy join, and direct join are all verified independently.

Recommended current target for a public server is therefore direct public UDP hosting with `--offline`. Use the self-hosted API+Proxy path only as experimental infrastructure work until the proxied client path is enabled and tested.

## Debug stages

Use these markers to isolate failures:

- `LAN_STAGE[cli.start_server.mode]`: CLI parsed online/offline hosting mode.
- `LAN_STAGE[rpc.launcher.start_server.normalized]`: Launcher-to-Module start request was received.
- `LAN_STAGE[server.hook.port.apply]`: Module applied the actual game UDP port.
- `LAN_STAGE[server.registration.skip]`: Direct/offline mode correctly skipped API registration.
- `LAN_STAGE[server.registration.ok]`: Online mode registered with the configured API.
- `LAN_STAGE[proxy.websocket.connect_server]`: Hosted server connected to a proxy.
- `LAN_STAGE[proxy.websocket.connect_client]`: Client connected to a proxy.
- `LAN_STAGE[client.connect.dispatch]`: Client handed final address to the game engine.
- `LAN_STAGE[server.player_join.offline]`: Direct/offline join reached the server.
- `LAN_STAGE[server.player_join.accept]`: Online/proxied join token was accepted.
