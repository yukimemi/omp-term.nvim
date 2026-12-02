# Image for regenerating vhs/demo.gif.
#
# Native vhs is unreliable on Windows (it hangs on `Set Theme`), and the
# tape needs a sandboxed Neovim + omp anyway, so a container gives both a
# working vhs and a reproducible environment.
#
# Build (from this directory):  docker build -t omp-term-vhs .
# Run:                          bash regen.sh

# Pinned, NOT `:latest`: the v0.12.0 image logs "Creating demo.gif...",
# exits 0 and writes no file. v0.11.0 produces the GIF. Re-test before bumping.
# renovate: datasource=docker depName=ghcr.io/charmbracelet/vhs
FROM ghcr.io/charmbracelet/vhs:v0.11.0

RUN apt-get update && apt-get install -y --no-install-recommends \
        ca-certificates curl git unzip fontconfig \
    && rm -rf /var/lib/apt/lists/*

# Neovim >= 0.11 (the distro package is older). Pinned release tarball.
ARG NVIM_VERSION=v0.11.4
RUN curl -fsSL "https://github.com/neovim/neovim/releases/download/${NVIM_VERSION}/nvim-linux-x86_64.tar.gz" \
        | tar -xz -C /opt \
    && ln -s /opt/nvim-linux-x86_64/bin/nvim /usr/local/bin/nvim

# omp, installed with the upstream script.
RUN curl -fsSL omp.sh/install | sh
ENV PATH="/root/.local/bin:/root/.omp/bin:${PATH}"

# PlemolJP Console NF: the font demo.tape selects (box-drawing / Nerd icons).
ARG PLEMOLJP_VERSION=v3.0.0
RUN curl -fsSL --retry 5 --retry-all-errors --connect-timeout 20 --max-time 120 -o /tmp/plemoljp_nf.zip \
        "https://github.com/yuru7/PlemolJP/releases/download/${PLEMOLJP_VERSION}/PlemolJP_NF_${PLEMOLJP_VERSION}.zip" \
    && mkdir -p /usr/share/fonts/truetype/plemoljp \
    && unzip -j /tmp/plemoljp_nf.zip "*.ttf" -d /usr/share/fonts/truetype/plemoljp \
    && fc-cache -f \
    && rm -f /tmp/plemoljp_nf.zip

WORKDIR /repo/vhs
