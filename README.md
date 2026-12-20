# Neomyth

Multi-module AI monorepo with an Astro frontend, FastAPI gateway, and Docker inference workers.

## Architecture

```text
Browser  →  web/ (Astro)     landing + Neo-Voice UI
         →  api/ (FastAPI)   WebSocket + JSON API
         →  modules/voice/   orchestration
                ↓
         deploy/vllm-llm · whisper-stt · kokoro-tts (workers)
```

| Layer | Path | Role |
|-------|------|------|
| Frontend | `web/` | Astro SSG, shadcn/ui, SEO |
| Gateway | `api/` | HTTP JSON, WebSocket |
| Core AI | `modules/voice/` | Pipeline, graph, worker clients |
| Shared | `modules/shared/` | Constants, utils |
| Workers | `deploy/*/` | STT, LLM, TTS inference |

See [AGENTS.md](AGENTS.md), [docs/ui-layout-guide.md](docs/ui-layout-guide.md), and [docs/neomyth-voice/architecture.md](docs/neomyth-voice/architecture.md).

## Prerequisites

- Python 3.12+ and [uv](https://docs.astral.sh/uv/)
- Node.js 20+ and npm
- Docker with NVIDIA GPU support (recommended)
- Microphone + speakers for Neo-Voice

## Quick start

### 1. Workers

```bash
cd deploy/vllm-llm && docker compose up -d
cd ../whisper-large-v3 && docker compose up -d
cd ../kokoro-tts && docker compose up -d
```

Or: `cd deploy && docker compose --profile workers up -d`

### 2. API

```bash
cp .env.example .env
uv sync
uv run uvicorn api.main:app --host 0.0.0.0 --port 5000 --reload
```

### 3. Frontend

```bash
cd web
cp .env.example .env
npm install
npm run dev
```

- Landing: **http://localhost:4321**
- Neo-Voice: **http://localhost:4321/voice** (WebSocket → API on port 5000)

## Environment

| Variable | Default | Description |
|----------|---------|-------------|
| `API_PORT` | `5000` | FastAPI port |
| `PUBLIC_API_BASE_URL` | `http://localhost:5000` | API URL for web (in `web/.env`) |
| `PUBLIC_SITE_URL` | `http://localhost:4321` | Site URL for SEO/sitemap |
| `VLLM_BASE_URL` | `http://localhost:5001/v1` | vLLM OpenAI API |
| `STT_BASE_URL` | `http://localhost:5004` | Whisper worker |
| `TTS_BASE_URL` | `http://localhost:5003` | Kokoro worker |

## API endpoints

| Method | Path | Description |
|--------|------|-------------|
| GET | `/` | API info JSON |
| GET | `/health` | API health |
| GET | `/voice/health` | Worker connectivity |
| POST | `/voice/debug` | STT→LLM chain (raw audio body) |
| WS | `/ws/voice` | Real-time voice session |

## Web — shadcn/ui

```bash
cd web
npx shadcn@latest add <component>
```

Static pages use shadcn without `client:*`. Interactive islands use `client:load`.

New tool pages must follow [docs/ui-layout-guide.md](docs/ui-layout-guide.md) (`ToolPageLayout`, `ToolControlPanel`).

## Modules

- **Neo-Voice** (active) — real-time voice assistant
- **Neo-Parse**, **Neo-Spec** — coming soon (landing cards only)

## Production (`neomyth.tybozen.com`)

Only the web app (`web/`) is deployed, as a static site. The API, Postgres, and the GPU workers are not deployed: the Neo-Voice and Neo-Parse pages load, but they have no backend there (`PUBLIC_API_BASE_URL` is not set, so they fall back to `http://localhost:5000`).

The site runs on tybozen-server behind the shared edge Caddy of repo `saas-gateway`, which proxies `neomyth.tybozen.com` to `neomyth-web:80` on the Docker network `tybozen-edge`. The server never builds: GitHub Actions builds the image (`web/Dockerfile`: Astro build, then Caddy serving `dist/`) and pushes it to GHCR, tagged with the commit sha: `ghcr.io/mhdrezky/neomyth-web:<sha>`. `PUBLIC_SITE_URL` is `https://neomyth.tybozen.com` (default build argument in `web/Dockerfile`).

### Release

1. Work on `development`.
2. Open a pull request `development` → `main`. CI (`.github/workflows/ci.yml`: `npm ci && npm run build` in `web/`) runs on it.
3. Merge. CI runs again on `main`; when it passes, **Deploy** (`.github/workflows/deploy.yml`) builds and pushes the image, then runs `scripts/deploy.sh <sha>` on the server over SSH. CI red means no deploy.

Deploy without a push: GitHub, Actions, Deploy, Run workflow, branch `main`, or:

```bash
gh workflow run deploy.yml --repo mhdrezky/neomyth --ref main
```

GitHub settings of this repository:

| Name | Kind | Value |
|---|---|---|
| `DEPLOY_USER` | Variable | `deploy` |
| `DEPLOY_HOST` | Secret | Server IP |
| `DEPLOY_KNOWN_HOSTS` | Secret | `<IP> ssh-ed25519 <host key>` of the server |
| `DEPLOY_SSH_KEY` | Secret | Private key whose public key is in `/home/deploy/.ssh/authorized_keys` with `command="bash /opt/tybozen/neomyth/scripts/deploy.sh"`: it can run nothing else |

### On the server

The clone is `/opt/tybozen/neomyth`, owned by `deploy`, cloned over HTTPS (the repository is public). There is no `.env`: the site has no runtime settings or secrets. The compose file is `web/docker-compose.yml`, the compose project `neomyth`, the container `neomyth-web-1`.

What `scripts/deploy.sh <sha>` does:

| Step | What |
|---|---|
| Inputs | sha (argument or the SSH command); on stdin only `GHCR_USER` and `GHCR_TOKEN` (the job's `GITHUB_TOKEN`), other names are refused |
| Own version | after `git fetch` it runs `scripts/deploy.sh` from the commit being deployed |
| Lock | one deploy at a time |
| Pull | logs in to GHCR in a temporary docker config, pulls `ghcr.io/mhdrezky/neomyth-web:<sha>`, deletes that config |
| Start | `git checkout --detach <sha>`, `docker compose -p neomyth -f web/docker-compose.yml up -d --no-build --wait` (waits for the image healthcheck) |
| Health | `https://neomyth.tybozen.com/` through the edge on the server, up to 30 s |
| Failure | starts the version that ran before (automatic rollback), exits 1 |
| Cleanup | keeps the two newest images, deletes older ones |

Never change tracked files in `/opt/tybozen/neomyth`: each deploy checks out a commit.

### Rollback

- Automatic: a version that fails its health check is replaced by the one that ran before.
- By hand, to one of the two images still on the server (`docker image ls ghcr.io/mhdrezky/neomyth-web`):

  ```bash
  sudo -iu deploy
  cd /opt/tybozen/neomyth && bash scripts/deploy.sh <full sha>
  ```

- Older versions: revert the change on `main` through a pull request; Deploy then builds that state again.

### Docker locally

`web/docker-compose.yml` is the production file (image from GHCR only). To build and run the image on your machine:

```bash
docker build -t neomyth-web:local web
docker run --rm -p 127.0.0.1:4380:80 neomyth-web:local
```

## License

Private / portfolio project.
