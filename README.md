# local-ai-podman

# Podman-native (Quadlet) — local-ai stack

Full systemd-native deployment. No compose. Each container is a `systemd`
service with real dependency ordering, journald logs, and boot auto-start.

## Layout on the host

The `.container` / `.network` units go in the rootless Quadlet directory.
The unit files reference the project at `%h/local-ai` (i.e. `~/local-ai`),
so put the repo there or edit the `Volume=` / `EnvironmentFile=` paths.

```
~/local-ai/
├── docker/volumes/{ollama,open-webui-data,falkordb,lgtm}/   # bind-mount data
├── config/graphiti/config.yaml
└── quadlet.env                        # active toggle (copied from a template)

~/.config/containers/systemd/          # <-- Quadlet units go HERE
├── local-ai.network
├── ollama.container
├── open-webui.container
├── falkordb.container
├── graphiti-mcp.container
├── graphiti-rest.container
├── mcpo.container
└── otel-lgtm.container
```

## One-time setup

```bash
# 0. GPU: generate the CDI spec (see podman-setup.sh). Regenerate after any
#    NVIDIA driver update or ollama.service will fail to start.
sudo nvidia-ctk cdi generate --output=/etc/cdi/nvidia.yaml

# 1. Put the project where the units expect it, and make the data dirs:
mkdir -p ~/local-ai/docker/volumes/{ollama,open-webui-data,falkordb,lgtm}
mkdir -p ~/local-ai/config/graphiti
# (copy your config.yaml into ~/local-ai/config/graphiti/)

# 2. Pick an LLM profile (the toggle):
cp ~/local-ai/quadlet.env.local ~/local-ai/quadlet.env      # local Ollama
# or: cp ~/local-ai/quadlet.env.remote ~/local-ai/quadlet.env  # remote LLM

# 3. Install the units:
mkdir -p ~/.config/containers/systemd
cp quadlet/*.container quadlet/*.network ~/.config/containers/systemd/

# 4. Let Quadlet generate the services:
systemctl --user daemon-reload

# 5. Start the stack (dependencies pull the rest in):
systemctl --user start ollama open-webui falkordb graphiti-mcp \
                       graphiti-rest mcpo otel-lgtm

# 6. Survive logout/reboot without an active session:
loginctl enable-linger "$USER"
```

Note: you do NOT `systemctl enable` Quadlet services directly — the
`[Install] WantedBy=default.target` in each unit handles that once
`daemon-reload` has generated them. `enable-linger` is what makes the
user manager run at boot.

## Operating

```bash
systemctl --user status graphiti-rest        # one service
systemctl --user restart ollama              # restart after a config change
journalctl --user -u graphiti-rest -f        # follow logs (replaces docker logs)
podman ps                                     # containers are still normal podman
```

## Switching the LLM profile

```bash
cp ~/local-ai/quadlet.env.remote ~/local-ai/quadlet.env
systemctl --user restart graphiti-mcp graphiti-rest   # reread EnvironmentFile
```

Only the graphiti services read the toggle, so only they need restarting.
Pull the models into Ollama first: `podman exec ollama ollama pull ...`.

## What Quadlet gives you over compose

- **Real dependency graph.** `Requires=` + `After=` means Podman actually
  waits for falkordb/ollama to be up, not just started — closer to correct
  than compose `depends_on`.
- **Boot integration.** With lingering, the stack comes up on reboot with no
  login and no `restart: unless-stopped` hack.
- **journald.** Unified logging, log rotation, and `journalctl` filtering for
  free.
- **No daemon, no compose binary.** systemd is the supervisor.

## What's NOT here

The **devcontainer** (OpenCode) is intentionally separate — it's a
development sandbox launched by VS Code / the devcontainer CLI, not a
long-running service. Keep using `devcontainer.podman.json` for that. Quadlet
covers the persistent server stack only.

## Using Remote OpenAI API

### Inference

### Embeddngs

Embeddings on CPU are genuinely fine. nomic-embed-text is a small encoder (~137M params). Encoding a chunk of text is a single forward pass with no autoregressive generation — nothing like the token-by-token work that makes chat models painful on CPU. On a laptop you're looking at tens of milliseconds per embedding. This is exactly the split I drew earlier for the CPU-prototype case: embeddings are the easy half, chat/extraction is the hard half. So keeping the embedder local while sending the LLM remote is not a compromise you're tolerating — it's arguably the ideal division of labor for a GPU-less machine.

But here's the catch your diagram hides: the remote dataflow still shows Ollama, FalkorDB, and graphiti-rest running on the laptop. Even with the LLM remote, you're still running the whole podman stack locally — and that stack has a GPU-shaped assumption baked in. Two things bite:

1. The compose/Quadlet GPU config will fail to start Ollama on a GPU-less host. The AddDevice=nvidia.com/gpu=all + SecurityLabelDisable=true (Quadlet) or the devices: nvidia.com/gpu=all (compose) reference a CDI device that doesn't exist on the laptop. Ollama's container won't come up. You need to strip that GPU block for the laptop — Ollama then runs CPU-only automatically, which is fine because it's now only doing embeddings.

2. `podman-setup.sh` will fail its GPU checks, which is expected and harmless, but the CDI-generation step has nothing to generate.

So the honest picture is: the remote profile removes the GPU requirement for the heavy work (LLM inference), but it doesn't make the stack GPU-free by itself — you also have to remove the GPU passthrough config. Once you do, everything left (Ollama-for-embeddings, FalkorDB, graphiti-rest) runs comfortably on a CPU laptop.

There's also a cleaner architecture worth considering for a laptop, which your question is circling: if you have the full GPU stack running on another machine (the box you built all this for), the laptop doesn't need to run Ollama or FalkorDB at all. It could point graphiti-rest — or just the devcontainer — at the remote graph server over the network, and run almost nothing locally. That's a "thin laptop / remote everything" model, distinct from "laptop runs the stack but borrows a remote LLM." Which of these do you actually want?

- Thin laptop: laptop runs only the devcontainer + OpenCode; Ollama, FalkorDB, graphiti all live on your GPU box; the laptop reaches them over LAN/VPN. Minimal local footprint, but needs the GPU box reachable.

- Self-contained laptop + remote LLM: everything in your diagram runs on the laptop (CPU-only Ollama for embeddings), and only the LLM calls go to OpenAI. Works offline-ish (except LLM), no dependency on the GPU box.

The diagram you have depicts the second. If that's what you want, the only change needed is removing the GPU passthrough so the local Ollama starts in CPU mode. Want me to produce a GPU-less laptop variant of the compose/Quadlet files, and correct the diagram to label Ollama as CPU-only?

## Remote REST

MCP and "the OpenAI API" operate at completely different layers:

- The OpenAI REST API is where inference happens — `POST /v1/chat/completions`, `POST /v1/embeddings`. That's all your remote profile needs. Both consumers of it — OpenCode (via its openai provider block) and graphiti-rest (via `OPENAI_BASE_URL`) — speak plain `REST` to that endpoint. Neither expects or wants MCP from the model provider. MCP-over-an-LLM-API isn't even a thing that exists; providers don't serve MCP.

- MCP in your architecture is a tool-calling transport that lives entirely between your own components — `graphiti-mcp` exposing memory tools, `mcpo` bridging them to REST for Open WebUI. That machinery talks to Ollama/OpenAI as an ordinary REST client underneath. It never needed the model provider to speak MCP.

And critically, the whole reason we've been building the "no-MCP path" all along — `graphiti-rest` instead of `graphiti-mcp`, `session.sh` glue instead of an MCP client, OpenCode driven by REST — is that your setup deliberately avoids depending on MCP anywhere in the agent loop. Your remote diagram already reflects this: every arrow to OpenAI is labeled (I) chat/completions or extraction — pure REST. There's no MCP arrow crossing the boundary to break.

So concretely, for the remote-LLM-on-a-laptop plan:

`OpenCode` → REST to your OpenAI endpoint. Fine.
`graphiti-rest` → REST to your OpenAI endpoint for extraction, REST to local Ollama for embeddings. Fine.
`session.sh `→ REST (curl) to graphiti-rest. Fine.

The one thing worth confirming, since "REST only" can mean slightly different things: does your endpoint support the structured-output / JSON mode on chat completions? Graphiti's extraction leans on getting well-formed JSON back, and it typically requests it via response_format: {"type": "json_object"} (or the model reliably emitting parseable JSON). That's a REST feature, not MCP, but it's the one capability of the chat endpoint that actually matters for the knowledge-graph half to work. If your provider is OpenAI-compatible but a stripped-down or older implementation, verify JSON mode is honored — the curl test in the verification checklist (test 1.4, the extraction canary) is exactly how you'd confirm it before wiring everything up.

The only components that touch MCP — graphiti-mcp and mcpo — are optional and unrelated to inference. You can run the entire remote-LLM path with them switched off entirely.

## Diagrams

### Architecture


`podman-architecture`— the deployment view. 

The thing that's genuinely new versus all the earlier diagrams is the management plane (the purple cluster): systemd --user supervises every container, the Quadlet generator turns your .container files into services on daemon-reload, the CDI spec feeds the GPU into Ollama, and the quadlet.env toggle feeds the LLM endpoint into the two graphiti services. Everything below that — the local-ai network with its seven containers, the localhost port bindings, the separate keep-id devcontainer reaching in via host.containers.internal — is the runtime layer. Dashed edges are management/config; solid edges are runtime data.

`quadlet-dependency` — the start-ordering graph. 

Solid edges are Requires= + After= (real hard dependencies systemd enforces), dotted edges are the network dependency Quadlet adds automatically. You can read the boot sequence straight off it: network first, then ollama/falkordb/otel in parallel, then the graphiti services once their backends are actually up, then mcpo last. otel-lgtm deliberately has no hard dependents, so a telemetry outage can't cascade into the data path.

A couple of things the architecture diagram makes visually obvious that are worth noting: Ollama is still the single shared inference node (chat + extraction + embedding all land on it), and it's the only container touching the GPU — everything else is pure HTTP. And the devcontainer sits outside the managed stack entirely, which is correct: it's a VS Code-launched sandbox, not a systemctl-managed service.

One convention I carried over from the Graphviz versions into PlantUML's idiom: dashed arrows (..>) are management/config, solid arrows (-->) are runtime data. So in the architecture diagram the purple management plane (systemd, Quadlet, CDI, toggle) connects to the containers with dashed lines, while the actual traffic between services is solid — the same visual language, just expressed in PlantUML's arrow syntax rather than DOT's style=dashed.

### Sequence

**Local profile** — one green boundary box around everything. Every arrow stays inside it. Ollama is labeled "LLM + embeddings" because it serves both, and the note spells out that prompts, code, episode text, and vectors all stay put. This is the air-gap-capable state where your egress firewall can stay fully closed.

**Remote profile** — the same layout, but now split by a boundary, with three deliberate design choices:

The LLM arrows route through an egress firewall gate (the octagon) before reaching OpenAI in a red "DATA LEAVES THE MACHINE" zone. That gate is the reminder that the remote profile doesn't work until you open egress for graphiti-rest and the devcontainer — the firewall that protects you in local mode actively blocks you in remote mode.

Ollama is relabeled "EMBEDDINGS ONLY" and stays inside the machine boundary. This is the single most important thing the diagram encodes: only the reasoning model goes remote. The grest → ollama embeddings edge deliberately does not cross the boundary, because sending embeddings to OpenAI would swap 768-dim vectors for 1536-dim ones and silently break search against your existing graph.

The note draws the explicit line between what leaves (prompts, code context, episode/summary text) and what stays (embeddings, vectors, graph, repo, git) — so the privacy trade is legible at a glance rather than buried in config.

The legends tie each diagram back to the actual switch: .env.local/quadlet.env.local versus .env.remote/quadlet.env.remote, and the exact OPENAI_BASE_URL / EMBEDDER_BASE_URL values that produce each picture.

## Shifting from Compose

The conceptual shift from compose:

Dependency ordering is real, not cosmetic. Compose's depends_on only waits for a container to start. Quadlet's After= + Requires= (e.g. graphiti-rest requires falkordb and ollama) integrates with systemd's actual dependency graph. The generated service name for foo.container is foo.service, which is how units reference each other.

Installation has a specific shape worth internalizing. Units go in ~/.config/containers/systemd/ (rootless). You run systemctl --user daemon-reload — that's when Quadlet's generator reads your .container files and produces the real services. You never systemctl enable them directly; the [Install] WantedBy=default.target in each unit handles that. And loginctl enable-linger $USER is the piece that makes the whole stack come up on boot without you logging in — the systemd-native replacement for restart: unless-stopped.

The GPU and toggle carry over cleanly. Ollama uses AddDevice=nvidia.com/gpu=all + SecurityLabelDisable=true (Quadlet's spellings for the CDI device and --security-opt label=disable). The LLM toggle uses EnvironmentFile= pointing at quadlet.env — swap the file and restart just the two graphiti services.

One honest difference from the compose toggle you already have: systemd's EnvironmentFile does no ${VAR} substitution, so the Quadlet env files use the container-native variable names (OPENAI_BASE_URL, MODEL_NAME, EMBEDDER_*) directly rather than the LLM_* indirection layer. Same behavior, flatter mechanism — and the embedder is still pinned local in both profiles for the same vector-dimension reason.

Two things I couldn't verify from here and you should check on first run: I can't execute Podman's Quadlet generator in this environment, so validate with systemctl --user daemon-reload followed by systemctl --user status ollama — if a unit has a syntax error, the generator silently skips it and status shows "not found". And the %h/local-ai paths assume the project lives at ~/local-ai; adjust the Volume=/EnvironmentFile= lines if it's elsewhere.

The devcontainer stays separate on purpose — it's a VS Code-launched sandbox, not a long-running service, so it keeps using devcontainer.podman.json. Quadlet is for the persistent server stack.

## Podman vs. docker

1. GPU access changes completely — this is the biggest one. Your compose file's deploy.resources.reservations.devices NVIDIA block is a Docker/Swarm construct that Podman doesn't honor. Podman uses the Container Device Interface (CDI) instead. On the host you generate a CDI spec once with sudo nvidia-ctk cdi generate --output=/etc/cdi/nvidia.yaml, then verify with nvidia-ctk cdi list, and the container requests the device by name. In compose that becomes a devices: entry (nvidia.com/gpu=all) plus --security-opt=label=disable on SELinux systems, rather than the deploy block. One gotcha worth pre-empting: if you update the NVIDIA driver, the CDI file goes stale and containers fail until you regenerate it — a failure mode Docker doesn't have. 

`https://github.com/OneUptime/blog/blob/master/posts/2026-03-18-use-gpu-passthrough-podman/README.md`

2. host.docker.internal becomes host.containers.internal. This hits the devcontainer directly — every endpoint I set (OLLAMA_HOST_URL, GRAPHITI_URL) uses host.docker.internal. Under Podman that hostname is host.containers.internal. The --add-host=...:host-gateway runArg works the same way, but the name your scripts and opencode.json reference must change.

3. Compose is a choice, and Quadlet is the Podman-native alternative. You have two paths:

- podman-compose (or podman compose, which shells out to it) runs your existing YAML mostly as-is. Easiest migration, but compose is a second-class citizen in Podman-land — some Docker-specific keys silently no-op.

- Quadlet — the Podman-native approach, where each service is a systemd unit (.container file) managed by systemctl --user. More idiomatic, gives you real dependency ordering and restart semantics, integrates with journald. More upfront rewriting, but it's where Podman is heading. For a persistent local stack that you want surviving reboots, Quadlet is arguably the better fit than compose.

4. The devcontainer needs rootless UID-mapping fixes. This is where most Docker→Podman devcontainer pain lives. You point VS Code at Podman with "dev.containers.dockerPath": "podman" in settings, then the devcontainer.json needs "runArgs": ["--userns=keep-id:uid=1000,gid=1000"], "containerUser": "vscode", "updateRemoteUserUID": true, and "containerEnv": {"HOME": "/home/vscode"} to map your host user correctly. Two more that commonly bite: "dev.containers.mountWaylandSocket": false on Linux, and needing to enable the Podman API socket for the Dev Containers extension. 

5. Volume permissions flip in an interesting way. Remember the EACCES fixes we just did — the USER vscode ordering and the onCreateCommand chown? Under rootless Podman those specific problems often disappear, because --userns=keep-id maps your host UID straight to the container user, so bind-mounted files are already owned correctly. But a new issue appears: on SELinux systems (Fedora, RHEL — where Podman is most common) every bind mount needs a :Z or :z suffix or the container gets permission-denied at runtime. So - ./docker/volumes/ollama:/root/.ollama becomes - ./docker/volumes/ollama:/root/.ollama:Z. Your named volumes need the same treatment.

6. Ports and the egress firewall. Rootless Podman can't bind privileged ports (<1024) without extra config, but all yours are high (11435, 8002, 3001, etc.), so you're fine there. The bigger consideration: rootless Podman uses a different network stack (netavark with pasta/slirp4netns), so your egress.sh firewall rules targeting the 172.28.0.0/16 subnet need re-verification — rootless container traffic can appear with different source addressing than the Docker bridge, and DOCKER-USER iptables chains don't exist in Podman. That firewall is central to your security model, so this needs testing, not assumption.

What does not change: the application layer is identical. Ollama, FalkorDB, graphiti-rest, OpenCode, the glue scripts, opencode.json's structure, the knowledge-graph flow, the curl verification checklist — all the same. Podman runs the same OCI images. This is purely a runtime/orchestration swap.

One honest trade-off to weigh: Podman's rootless model is a real security win — it fits the air-gapped, locked-down spirit of this whole project better than Docker's root daemon does. But you'd be spending that benefit partly on GPU-passthrough friction (CDI regeneration) and SELinux relabeling, which are the two things people most often give up on. If the machine is Fedora/RHEL, Podman is the natural choice and worth it. If it's Ubuntu with Docker already working, the migration cost is real and the payoff smaller.

Want me to produce the actual converted files — a Podman-flavored compose (with CDI GPU, :Z mounts) or a Quadlet unit set, plus the devcontainer.json with the rootless runArgs? I'd suggest picking compose-vs-Quadlet first, since they're quite different deliverables.

## Files

`podman-compose.yml` — the converted stack. Run with podman-compose -f podman-compose.yml up -d. The substantive changes:

- GPU via CDI. The deploy.resources...devices block is gone (Podman ignores it); Ollama now requests nvidia.com/gpu=all under devices: with security_opt: label=disable. This only works after you generate the CDI spec on the host — hence the setup script.
- `:Z` on every bind mount for SELinux relabeling. Harmless on non-SELinux hosts, essential on Fedora/RHEL.
- Fully-qualified image names (docker.io/...). Podman doesn't assume Docker Hub the way Docker does, and unqualified names can prompt or fail.
- Container-to-container DNS (ollama:11434, otel-lgtm:4317) is unchanged — that works identically.

`devcontainer.podman.json` — the rootless devcontainer. The load-bearing changes:

- `--userns=keep-id:uid=1000,gid=1000` maps your host UID to the container user, so bind mounts are owned by you. A nice consequence: the EACCES chown dance we fought earlier becomes unnecessary, so I dropped the onCreateCommand — under a userns, sudo chown tends to fail anyway.
- `host.docker.internal` → `host.containers.internal` in the endpoint env vars. This is the one that silently breaks everything if missed.
- `containerUser` + `updateRemoteUserUID` + **explicit** `HOME` — the rootless trio that prevents UID and home-dir mis-resolution.
- It also documents the three VS Code `settings.json` entries you need (dockerPath: podman, the compose path, and disabling the Wayland socket mount).

`podman-setup.sh` — run once on the host before up. It generates the CDI spec, verifies rootless mode, and does a live `podman run --device nvidia.com/gpu=all ... nvidia-smi` test so you find GPU problems before the stack tries to start. Its closing reminder is the one Podman-specific gotcha worth tattooing somewhere: regenerate the CDI spec after any NVIDIA driver update, or GPU containers stop starting.

Two things I did not change, deliberately, and want to flag:

1. The egress firewall needs real re-testing, not conversion. Your egress.sh targets the `172.28.0.0/16` subnet via what's almost certainly DOCKER-USER iptables rules — and DOCKER-USER doesn't exist under Podman. Rootless Podman NATs egress through pasta/slirp4netns, so container traffic can appear with different source addressing. I left a prominent caveat in the compose network block, but since that firewall is central to your security model, treat it as "verify empirically" rather than "done."

2. `opencode.json` is untouched because it reads the endpoint from {env:OLLAMA_HOST_URL}, which the devcontainer sets — so the hostname change flows through automatically. One less thing to edit.


### ENV files

#### Example

```bash
# ==================================================================
# LLM endpoint toggle — .env
#
#   cp .env.local  .env     # use local Ollama (default, private)
#   cp .env.remote .env      # use a remote OpenAI-compatible API
#   podman-compose --env-file .env -f podman-compose.yml up -d
#
# Compose substitutes ${VAR} in podman-compose.yml from whichever .env
# is active. Keep the REAL .env out of git (add it to .gitignore); commit
# only the .example / .local / .remote templates.
# ==================================================================

# ---- LLM (entity/edge extraction + coding) -----------------------
# This is the ONLY thing the toggle really swaps.
LLM_BASE_URL=http://ollama:11434/v1
LLM_API_KEY=ollama                 # dummy for Ollama; real secret for remote
LLM_MODEL=qwen3:14b

# ---- Embedder — KEEP LOCAL ALWAYS. Read the warning. -------------
# Vectors are stored in FalkorDB and compared at search time. If you change
# the embedding MODEL or PROVIDER, every previously-stored vector becomes
# incomparable to new query vectors — search silently returns garbage or
# nothing, with NO error. nomic-embed-text is 768-dim; OpenAI
# text-embedding-3-small is 1536-dim. They are NOT interchangeable.
#
# => Leave these pointed at local Ollama even when LLM_* goes remote.
#    If you ever must change them, you have to DELETE and re-ingest the graph.
EMBEDDER_BASE_URL=http://ollama:11434/v1
EMBEDDER_MODEL=nomic-embed-text

# ---- OpenCode (devcontainer) -------------------------------------
# Which provider/model OpenCode uses. See opencode.json for the provider defs.
#   local:  ollama/qwen2.5-coder:14b-64k
#   remote: openai/gpt-4o   (needs OPENCODE_API_KEY set to a real key)
OPENCODE_MODEL=ollama/qwen2.5-coder:14b-64k
OPENCODE_API_KEY=ollama
```

#### Local

```bash
# ACTIVE PROFILE: LOCAL (private, egress-blocked friendly)
# cp .env.local .env
LLM_BASE_URL=http://ollama:11434/v1
LLM_API_KEY=ollama
LLM_MODEL=qwen3:14b

# Embedder — local, matches stored vectors. Do not change casually.
EMBEDDER_BASE_URL=http://ollama:11434/v1
EMBEDDER_MODEL=nomic-embed-text

OPENCODE_MODEL=ollama/qwen2.5-coder:14b-64k
OPENCODE_API_KEY=ollama
```

#### Remote

```bash
# ACTIVE PROFILE: REMOTE LLM (OpenAI or any OpenAI-compatible API)
# cp .env.remote .env   — then put your real key in LLM_API_KEY / OPENCODE_API_KEY
#
# ⚠ THREE things to understand before using this profile:
#  1. PRIVACY: prompts + code + everything you ingest into the graph now
#     LEAVE the machine. This undoes the "fully local" property.
#  2. EGRESS FIREWALL: your egress.sh blocks container internet. The graphiti
#     containers on the 'core' network CANNOT reach api.openai.com until you
#     allow egress for them. (The devcontainer on Option A already has
#     internet; on Option B it does not.)
#  3. EMBEDDER STAYS LOCAL. Note EMBEDDER_* below still points at Ollama —
#     on purpose. Sending embeddings to OpenAI would change vector dimensions
#     and break search against your existing graph.

# For real OpenAI:
LLM_BASE_URL=https://api.openai.com/v1
LLM_API_KEY=sk-REPLACE_WITH_YOUR_REAL_KEY
LLM_MODEL=gpt-4o
# For another provider (OpenRouter, Together, a remote vLLM), set the base URL
# and model to that provider's values instead.

# Embedder INTENTIONALLY still local — see warning above.
EMBEDDER_BASE_URL=http://ollama:11434/v1
EMBEDDER_MODEL=nomic-embed-text

OPENCODE_MODEL=openai/gpt-4o
OPENCODE_API_KEY=sk-REPLACE_WITH_YOUR_REAL_KEY
```