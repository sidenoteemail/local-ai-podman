#!/usr/bin/env bash
# podman-setup.sh — run ONCE on the host before `podman-compose up`.
# Prepares GPU access (CDI) and sanity-checks the rootless Podman env.
# Safe to re-run; it only regenerates the CDI spec and reports status.

set -uo pipefail
ok()   { printf '  \033[32m✓\033[0m %s\n' "$1"; }
warn() { printf '  \033[33m!\033[0m %s\n' "$1"; }
fail() { printf '  \033[31m✗\033[0m %s\n' "$1"; }

echo "=== Podman ==="
if command -v podman >/dev/null; then
  ok "podman $(podman --version | awk '{print $3}')"
else
  fail "podman not installed"; exit 1
fi
if command -v podman-compose >/dev/null; then
  ok "podman-compose present"
else
  warn "podman-compose not found — install it, or use 'podman compose'"
fi

echo "=== Rootless check ==="
if [ "$(id -u)" -ne 0 ] && podman info 2>/dev/null | grep -qi 'rootless: true'; then
  ok "running rootless"
else
  warn "not rootless — that's fine, but the point of Podman here is rootless"
fi

echo "=== GPU / CDI ==="
if command -v nvidia-smi >/dev/null && nvidia-smi >/dev/null 2>&1; then
  ok "nvidia-smi works on host"
else
  warn "nvidia-smi failed — no GPU, or driver not loaded. CPU-only is fine for prototyping."
fi
if command -v nvidia-ctk >/dev/null; then
  ok "nvidia-ctk present"
  echo "  regenerating CDI spec (needs sudo)…"
  if sudo nvidia-ctk cdi generate --output=/etc/cdi/nvidia.yaml >/dev/null 2>&1; then
    ok "CDI spec written to /etc/cdi/nvidia.yaml"
    nvidia-ctk cdi list 2>/dev/null | sed 's/^/    /'
  else
    warn "CDI generate failed — GPU passthrough won't work until this succeeds"
  fi
else
  warn "nvidia-ctk not found — install the NVIDIA Container Toolkit for GPU access"
fi

echo "=== Quick GPU-in-Podman test ==="
if podman run --rm --device nvidia.com/gpu=all --security-opt=label=disable \
     docker.io/ollama/ollama:latest nvidia-smi -L >/dev/null 2>&1; then
  ok "Podman can see the GPU via CDI"
else
  warn "GPU test failed — check CDI spec above; regenerate after any driver update"
fi

cat <<'EOF'

=== Next ===
  podman-compose -f podman-compose.yml up -d
  podman ps
  # then pull models INTO the ollama container:
  podman exec ollama ollama pull qwen2.5:1.5b
  podman exec ollama ollama pull nomic-embed-text

  Reminder: re-run this script (or just the nvidia-ctk line) after ANY
  NVIDIA driver update, or GPU containers will stop starting.
EOF