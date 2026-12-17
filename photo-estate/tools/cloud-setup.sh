#!/usr/bin/env bash
# Prepares a Linux cloud development environment (Claude Code on the web, a Codespace, any Debian or
# Ubuntu container) for the web app: uv, the app's Python dependencies, the SigLIP 2
# search model and exiftool. Run it once when the environment is built:
#
#   bash photo-estate/tools/cloud-setup.sh
#
# Every step is allowed to fail (a blocked download, no root): the script carries on and ends with a
# list of what is ready and what is not, so one run shows everything the environment still lacks.
# The iOS app is not set up here: it needs Xcode, which only runs on macOS.
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"   # photo-estate/photo-estate
MODEL="google/siglip2-base-patch16-256"                    # DEFAULT_MODEL in embed.py
export PATH="$HOME/.local/bin:$PATH"

report=()
ok()   { report+=("ready    $1"); }
miss() { report+=("MISSING  $1"); }

# 1. uv, which fetches Python and every script's dependencies
if ! command -v uv >/dev/null; then
    pip install --user --quiet uv 2>/dev/null || curl -LsSf https://astral.sh/uv/install.sh | sh
fi
if command -v uv >/dev/null; then ok "uv ($(uv --version))"; else miss "uv: could not be installed from PyPI or astral.sh"; fi

# 2. the app's dependencies, downloaded now so the first `uv run` in a session does not wait for them
if command -v uv >/dev/null; then
    # (embed.py.lock names the packages, so torch is PyPI's: on x86-64 Linux with CUDA libraries a container cannot use)
    uv run --locked --quiet "$HERE/embed.py" --help >/dev/null; embed_ok=$?
    if [ $embed_ok -eq 0 ]; then ok "embed.py dependencies (torch, transformers, pillow)"
    else miss "embed.py dependencies: \`uv run --locked embed.py --help\` failed"; fi
    if uv run --quiet "$HERE/estate.py" --help >/dev/null; then ok "estate.py dependencies"
    else miss "estate.py dependencies: \`uv run estate.py --help\` failed"; fi
fi

# 3. the search model (1.4 GB), into the Hugging Face cache where embed.py looks for it. With it there,
#    HF_HUB_OFFLINE=1 can be set for sessions; without it, browsing works and typed search does not.
#    HF_HUB_DISABLE_XET: plain HTTPS from huggingface.co and its CDN (us.aws.cdn.hf.co when this was
#    written) instead of the Xet client, which needs further hosts a cloud network policy rarely allows.
if command -v uv >/dev/null && model_err="$(HF_HUB_DISABLE_XET=1 HF_HUB_DISABLE_PROGRESS_BARS=1 \
    uv run --quiet --with huggingface_hub python -c \
    "from huggingface_hub import snapshot_download; snapshot_download('$MODEL')" 2>&1 >/dev/null)"; then
    ok "search model $MODEL"
else
    miss "search model $MODEL: download failed, so typed search will not work (allow huggingface.co and us.aws.cdn.hf.co): $(printf '%s' "${model_err:-uv is missing}" | tail -n 1)"
fi

# 4. exiftool, used only by `estate.py exif` when a real library is ingested
if ! command -v exiftool >/dev/null && command -v apt-get >/dev/null; then
    SUDO=""; [ "$(id -u)" -ne 0 ] && SUDO="sudo -n"
    $SUDO apt-get install -y -qq libimage-exiftool-perl >/dev/null 2>&1 \
        || { $SUDO apt-get update -qq >/dev/null 2>&1 && $SUDO apt-get install -y -qq libimage-exiftool-perl >/dev/null 2>&1; }
fi
if command -v exiftool >/dev/null; then ok "exiftool"; else miss "exiftool: not installed (only \`estate.py exif\` needs it)"; fi

echo
echo "Photo Estate cloud setup:"
printf '  %s\n' "${report[@]}"
echo
echo "Start the app on the demo library with:"
echo "  cd photo-estate && uv run --locked embed.py serve --demo --port 8767"
