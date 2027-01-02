# opencode-dev/Dockerfile
# CodeBox: A secure development container for running OpenCode agentically on a mounted workspace,
# with git + common CLI tools, running as a non-root user.
#
# Build arguments:
#   - USERNAME: The non-root user name (default: dev)
#   - UID: User ID for the non-root user (default: 1000)
#   - GID: Group ID for the non-root user (default: 1000)
#   - OPENCODE_CHANNEL: OpenCode release channel: "v1" (stable) or "v2" (beta) (default: v1)
#   - OPENCODE_VERSION: Version to install, or "latest" (default: latest)
#                       v1 format: v1.1.20  | v2 format: 2.0.16
#   - CODEBOX_NAME: Container root directory name (default: BOX)
#   - ENABLE_AGY: Install the Antigravity CLI (agy) alongside opencode (default: false)
#   - ENABLE_CLAUDE_CLI: Install Anthropic's Claude Code CLI (default: false)
#   - CLAUDE_CODE_VERSION: Claude Code channel/version: latest | stable | X.Y.Z (default: latest)
#   - ENABLE_DOCKER: Install a Docker engine to run inside the container (needs the
#                    Sysbox runtime at run time) (default: false)
#
# Usage:
#   Use the provided codebox.sh script to build and run the container easily

FROM ubuntu:24.04

# Metadata labels following OCI standards
LABEL org.opencontainers.image.title="CodeBox: OpenCode Development Container"
LABEL org.opencontainers.image.description="Secure development container for running OpenCode with git and common CLI tools"
LABEL org.opencontainers.image.vendor="Custom"
LABEL org.opencontainers.image.source="https://github.com/anomalyco/opencode"
LABEL org.opencontainers.image.documentation="https://opencode.ai/docs"
LABEL maintainer="custom-build"

ENV DEBIAN_FRONTEND=noninteractive
SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# ========================================
# Install core tools for agentic coding workflows
# ========================================
ARG DOCKER_PACKAGES=
ARG ENABLE_SNAKEMAKE_STACK=false
ARG SNAKEMAKE_VERSION=8.30
ARG ENABLE_AGY=false
ARG ENABLE_CLAUDE_CLI=false
ARG CLAUDE_CODE_VERSION=latest
ARG ENABLE_DOCKER=false
ARG TARGETARCH
RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates \
    ubuntu-keyring \
    curl \
    git \
    bash \
    ripgrep \
    less \
    jq \
    python3 \
    python3-venv \
    tzdata \
    wl-clipboard \
    libxcb1 \
    libwayland-client0 \
    ${DOCKER_PACKAGES} \
 && rm -rf /var/lib/apt/lists/*

# ========================================
# Install optional Snakemake runtime dependencies
# ========================================
RUN if [ "${ENABLE_SNAKEMAKE_STACK}" = "true" ]; then \
      apt-get update && apt-get install -y --no-install-recommends \
        python3 \
        python3-venv \
        python3-pip \
        wget \
        unzip \
        bzip2 \
        xz-utils \
        zstd \
        procps \
      && rm -rf /var/lib/apt/lists/*; \
    else \
      echo "Skipping Snakemake OS packages"; \
    fi

# ========================================
# Install micromamba when Snakemake stack is enabled
# ========================================
RUN if [ "${ENABLE_SNAKEMAKE_STACK}" = "true" ]; then \
      MAMBA_ARCH="${TARGETARCH}"; \
      if [ -z "${MAMBA_ARCH}" ]; then \
        if command -v dpkg >/dev/null 2>&1; then \
          MAMBA_ARCH=$(dpkg --print-architecture); \
        else \
          MAMBA_ARCH=$(uname -m); \
        fi; \
      fi; \
      case "${MAMBA_ARCH}" in \
        amd64|x86_64) MAMBA_ARCH="64" ;; \
        arm64|aarch64) MAMBA_ARCH="aarch64" ;; \
        *) echo "Unsupported architecture for micromamba: ${MAMBA_ARCH}" >&2; exit 1 ;; \
      esac; \
      curl -Ls "https://micro.mamba.pm/api/micromamba/linux-${MAMBA_ARCH}/latest" | tar -xj -C /tmp bin/micromamba \
      && install -m 0755 /tmp/bin/micromamba /usr/local/bin/micromamba \
      && rm -rf /tmp/bin; \
    else \
      echo "Skipping micromamba install"; \
    fi

# ========================================
# Create a non-root user that can write to the container root
# Ubuntu 24.04 comes with 'ubuntu' user at UID/GID 1000, so we handle this gracefully
# ========================================
ARG USERNAME=dev
ARG UID=1000
ARG GID=1000
ARG CODEBOX_NAME=BOX

# Store build-time values as environment variables for inspection
ENV UID=${UID}
ENV GID=${GID}
ENV CODEBOX_NAME=${CODEBOX_NAME}
ENV ENABLE_SNAKEMAKE_STACK=${ENABLE_SNAKEMAKE_STACK}
ENV SNAKEMAKE_VERSION=${SNAKEMAKE_VERSION}
ENV ENABLE_AGY=${ENABLE_AGY}
ENV ENABLE_CLAUDE_CLI=${ENABLE_CLAUDE_CLI}
ENV CLAUDE_CODE_VERSION=${CLAUDE_CODE_VERSION}
ENV ENABLE_DOCKER=${ENABLE_DOCKER}
ENV CODEBOX_USER=${USERNAME}

RUN \
    # Check if the GID already exists, if not create it
    if ! getent group ${GID} >/dev/null; then \
        groupadd -g ${GID} ${USERNAME}; \
    else \
        # If GID exists but with different name, use existing group
        EXISTING_GROUP=$(getent group ${GID} | cut -d: -f1); \
        echo "Using existing group: ${EXISTING_GROUP} (${GID})"; \
    fi && \
    # Check if the UID already exists, if not create the user
    if ! getent passwd ${UID} >/dev/null; then \
        useradd -m -u ${UID} -g ${GID} -s /bin/bash ${USERNAME}; \
    else \
        # If UID exists, check if it's the user we want
        EXISTING_USER=$(getent passwd ${UID} | cut -d: -f1); \
        if [ "${EXISTING_USER}" != "${USERNAME}" ]; then \
            echo "User ${EXISTING_USER} already exists with UID ${UID}"; \
            # Rename the image's default 'ubuntu' user to the requested name
            if [ "${EXISTING_USER}" = "ubuntu" ]; then \
                usermod -l ${USERNAME} ${EXISTING_USER}; \
                groupmod -n ${USERNAME} ${EXISTING_USER} 2>/dev/null || true; \
                usermod -d /home/${USERNAME} -m ${USERNAME} 2>/dev/null || true; \
            fi; \
        fi; \
    fi

# ========================================
# Create workspace and config directories with proper permissions
# (parents of every mount point under $HOME must exist here: Docker creates
# missing ones owned by root, e.g. ~/.cache for the ~/.cache/opencode mount)
# ========================================
RUN mkdir -p /${CODEBOX_NAME} /home/${USERNAME}/.config/opencode /home/${USERNAME}/.local/share/opencode /home/${USERNAME}/.local/state/opencode /home/${USERNAME}/.cache/opencode \
  && chown -R ${UID}:${GID} /${CODEBOX_NAME} /home/${USERNAME}/.config /home/${USERNAME}/.local /home/${USERNAME}/.cache

# ========================================
# Create optional Snakemake + mamba environment
# Run as root but set HOME and MAMBA_ROOT_PREFIX explicitly so micromamba
# does not try to read/write relative to /root.
# ========================================
RUN if [ "${ENABLE_SNAKEMAKE_STACK}" = "true" ]; then \
      mkdir -p /home/${USERNAME}/micromamba \
      && chown -R ${UID}:${GID} /home/${USERNAME}/micromamba \
      && export HOME=/home/${USERNAME} \
      && export MAMBA_ROOT_PREFIX=/home/${USERNAME}/micromamba \
      && micromamba create -y -n snk -c conda-forge -c bioconda "snakemake>=${SNAKEMAKE_VERSION}" mamba \
      && micromamba clean -a -y \
      && ln -sf "${MAMBA_ROOT_PREFIX}/envs/snk/bin/snakemake" /usr/local/bin/snakemake \
      && ln -sf "${MAMBA_ROOT_PREFIX}/envs/snk/bin/mamba" /usr/local/bin/mamba \
      && chown -R ${UID}:${GID} "${MAMBA_ROOT_PREFIX}"; \
    else \
      echo "Skipping Snakemake environment creation"; \
    fi

# ========================================
# Install OpenCode
# Channel "v1" installs the stable release from GitHub release tarballs.
# Channel "v2" installs the beta from the npm platform packages, mirroring
# https://opencode.ai/v2/install (the tarball ships a native binary, no runtime needed).
# Automatically detects platform (amd64/arm64) and downloads the appropriate binary.
# ========================================
ARG OPENCODE_CHANNEL=v1
ARG OPENCODE_VERSION=latest
ENV OPENCODE_CHANNEL=${OPENCODE_CHANNEL}
ENV OPENCODE_VERSION=${OPENCODE_VERSION}
RUN ARCH="${TARGETARCH}" && \
    if [ -z "${ARCH}" ]; then \
      if command -v dpkg >/dev/null 2>&1; then \
        ARCH=$(dpkg --print-architecture); \
      else \
        ARCH=$(uname -m); \
      fi; \
    fi && \
    case "${ARCH}" in \
      amd64|x86_64) ARCH="x64" ;; \
      arm64|aarch64) ARCH="arm64" ;; \
    esac && \
    if [ -z "${ARCH}" ]; then \
      echo "Unsupported architecture for OpenCode install" >&2; \
      exit 1; \
    fi && \
    if [ "${OPENCODE_CHANNEL}" = "v2" ]; then \
      # --- OpenCode v2 (beta) via the npm registry, mirroring the official installer ---
      TARGET="linux-${ARCH}" && \
      if [ "${OPENCODE_VERSION}" = "latest" ]; then \
        METADATA=$(curl -fsSL "https://opencode.ai/update/api/latest/cli/npm") && \
        VERSION=$(printf '%s' "${METADATA}" | sed -n 's/.*"version":"\([^"]*\)".*/\1/p') && \
        PACKAGE=$(printf '%s' "${METADATA}" | sed -n 's/.*"package":"\([^"]*\)".*/\1/p') && \
        if [ -z "${VERSION}" ] || [ -z "${PACKAGE}" ]; then \
          echo "Failed to resolve latest OpenCode v2 version" >&2; \
          exit 1; \
        fi && \
        SCOPE="${PACKAGE%/cli}"; \
      else \
        VERSION="${OPENCODE_VERSION#v}" && \
        SCOPE="@opencode"; \
      fi && \
      PKG="${SCOPE}/cli-${TARGET}" && \
      HTTP_STATUS=$(curl -s -o /dev/null -w "%{http_code}" "https://registry.npmjs.org/${SCOPE}%2fcli-${TARGET}/${VERSION}" || true) && \
      if [ "${HTTP_STATUS}" = "404" ]; then \
        PKG="@opencode-ai/cli-${TARGET}"; \
        HTTP_STATUS=$(curl -s -o /dev/null -w "%{http_code}" "https://registry.npmjs.org/@opencode-ai%2fcli-${TARGET}/${VERSION}" || true); \
      fi && \
      if [ "${HTTP_STATUS}" != "200" ]; then \
        echo "OpenCode v2 version ${VERSION} is not available for ${TARGET} (HTTP ${HTTP_STATUS})" >&2; \
        exit 1; \
      fi && \
      DOWNLOAD_URL="https://registry.npmjs.org/${PKG}/-/cli-${TARGET}-${VERSION}.tgz" && \
      echo "Downloading OpenCode v2 ${VERSION} from: ${DOWNLOAD_URL}" && \
      mkdir -p /tmp/opencode-install && \
      curl -fsSL --retry 10 --retry-delay 15 --retry-all-errors "${DOWNLOAD_URL}" -o /tmp/opencode.tar.gz && \
      tar -xzf /tmp/opencode.tar.gz -C /tmp/opencode-install && \
      install -m 0755 /tmp/opencode-install/package/bin/opencode /usr/local/bin/opencode && \
      rm -rf /tmp/opencode.tar.gz /tmp/opencode-install; \
    else \
      # --- OpenCode v1 (stable) via GitHub release tarballs ---
      if [ "${OPENCODE_VERSION}" = "latest" ]; then \
        DOWNLOAD_URL="https://github.com/anomalyco/opencode/releases/latest/download/opencode-linux-${ARCH}.tar.gz"; \
      else \
        DOWNLOAD_URL="https://github.com/anomalyco/opencode/releases/download/${OPENCODE_VERSION}/opencode-linux-${ARCH}.tar.gz"; \
      fi && \
      echo "Downloading OpenCode v1 from: ${DOWNLOAD_URL}" && \
      curl -fsSL "${DOWNLOAD_URL}" -o /tmp/opencode.tar.gz && \
      tar -xzf /tmp/opencode.tar.gz -C /usr/local/bin && \
      chmod 0755 /usr/local/bin/opencode && \
      rm /tmp/opencode.tar.gz; \
    fi && \
    # Verify installation. Running opencode creates its temp folder
    # (/tmp/opencode) and Bun's runtime library in /tmp; remove them so the
    # image does not ship root-owned copies the container user cannot write.
    opencode --version && \
    rm -rf /tmp/opencode /tmp/.bun-*

# ========================================
# Install optional Antigravity CLI (agy)
# Runs as root with HOME=/root; the binary is installed to /usr/local/bin
# and self-updates are disabled so the version is pinned at build time
# (rebuild with codebox -u to update).
# ========================================
RUN if [ "${ENABLE_AGY}" = "true" ]; then \
      curl -fsSL https://antigravity.google/cli/install.sh | bash -s -- --dir /usr/local/bin \
      && agy --version \
      && rm -rf /root/.cache/antigravity; \
    else \
      echo "Skipping Antigravity CLI install"; \
    fi
ENV AGY_CLI_DISABLE_AUTO_UPDATE=true

# ========================================
# Install optional Docker engine (Docker-in-Docker)
# The daemon is started by entrypoint.sh only when the container runs under
# the Sysbox runtime, which isolates it from the host Docker daemon.
# ========================================
RUN if [ "${ENABLE_DOCKER}" = "true" ]; then \
      install -m 0755 -d /etc/apt/keyrings \
      && curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc \
      && chmod a+r /etc/apt/keyrings/docker.asc \
      && . /etc/os-release \
      && echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu ${VERSION_CODENAME} stable" \
           > /etc/apt/sources.list.d/docker.list \
      && apt-get update && apt-get install -y --no-install-recommends \
        docker-ce \
        docker-ce-cli \
        containerd.io \
        docker-buildx-plugin \
        docker-compose-plugin \
        iptables \
      && rm -rf /var/lib/apt/lists/* \
      && usermod -aG docker "$(getent passwd ${UID} | cut -d: -f1)" \
      && docker --version; \
    else \
      echo "Skipping Docker engine install"; \
    fi

# ========================================
# Copy the exchange service (file sharing between codebox instances on a
# network). Root-owned and read-only for the user, so agents cannot alter it.
# ========================================
COPY --chown=root:root exchange.py /usr/local/lib/codebox/exchange.py
RUN chmod 0755 /usr/local/lib/codebox && chmod 0644 /usr/local/lib/codebox/exchange.py

# ========================================
# History migration (HISTORY_ISOLATION=workspace), run by codebox.sh in a
# short-lived container to copy a workspace's history out of the shared
# stores. Root-owned and read-only.
# ========================================
COPY --chown=root:root history-migrate.py /usr/local/lib/codebox/history-migrate.py
RUN chmod 0644 /usr/local/lib/codebox/history-migrate.py

# ========================================
# Copy the shared tools installer and its built-in recipes. The store itself
# lives on the host and is mounted at /opt/codebox/tools (read-only for agents,
# read-write only for `codebox tools install`). Root-owned and read-only.
# ========================================
COPY --chown=root:root tools-installer.py /usr/local/lib/codebox/tools-installer.py
COPY --chown=root:root tools/recipes/ /opt/codebox/recipes/builtin/
RUN chmod 0644 /usr/local/lib/codebox/tools-installer.py \
 && chmod 0755 /opt/codebox /opt/codebox/recipes /opt/codebox/recipes/builtin \
 && chmod 0644 /opt/codebox/recipes/builtin/*.toml

# ========================================
# Copy the tools service (lets agents install recipes into the shared store
# and propose new recipes for the user to approve; run by codebox.sh in its own
# container) and the permission gates for `codebox-tools install` (proposing
# installs nothing, so it has no gate). The gates are consent prompts only; the service is
# the security boundary. Root-owned and read-only.
#   - OpenCode v2: a managed policy in the system config dir forces an approval
#     prompt every time (no "Allow always", denied when unattended). Written only
#     for v2: v1 does not know the "policies" key. A trailing " *" also matches
#     the bare command.
#   - Claude Code: managed "ask" rules prompt even when a broader allow matches.
# ========================================
COPY --chown=root:root tools-service.py /usr/local/lib/codebox/tools-service.py
RUN chmod 0644 /usr/local/lib/codebox/tools-service.py \
 && if [ "${OPENCODE_CHANNEL}" = "v2" ]; then \
      install -d -m 0755 /etc/opencode \
      && printf '%s\n' '{"policies": [' \
          '  {"action": "experimental.tool.auto", "resource": "shell:codebox-tools install *", "effect": "deny"},' \
          '  {"action": "experimental.tool.auto", "resource": "shell:*/codebox-tools install *", "effect": "deny"}' \
          ']}' > /etc/opencode/opencode.json \
      && chmod 0644 /etc/opencode/opencode.json; \
    fi \
 && install -d -m 0755 /etc/claude-code \
 && printf '%s\n' '{"permissions": {"ask": ["Bash(codebox-tools install *)", "Bash(codebox-tools install)"]}}' \
      > /etc/claude-code/managed-settings.json \
 && chmod 0644 /etc/claude-code/managed-settings.json

# Shared tools go last on PATH: they never shadow image binaries, and
# ~/.local/bin (prepended below) still wins for a deliberate user-level
# install. Harmless when the store is not mounted.
ENV PATH="${PATH}:/opt/codebox/tools/bin"

# ========================================
# Switch to non-root user
# ========================================
USER ${USERNAME}
WORKDIR /${CODEBOX_NAME}
ENV MAMBA_ROOT_PREFIX=/home/${USERNAME}/micromamba

# ========================================
# Configure git for container usage
# ========================================
ENV GIT_CONFIG_GLOBAL=/home/${USERNAME}/.gitconfig

# ========================================
# Copy custom bashrc snippet and append to .bashrc
# ========================================
COPY --chown=${UID}:${GID} dotfiles/docker.bashrc /tmp/docker.bashrc

# ========================================
# Copy custom entrypoint script
# ========================================
COPY --chown=${UID}:${GID} entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod +x /usr/local/bin/entrypoint.sh

# ========================================
# Copy custom wl-paste script
# ========================================
COPY --chown=${UID}:${GID} wl-paste /home/${USERNAME}/.local/bin/wl-paste
RUN chmod +x /home/${USERNAME}/.local/bin/wl-paste
ENV PATH="/home/${USERNAME}/.local/bin:${PATH}"

# ========================================
# Copy codebox-send (prompt an exposed codebox instance over the network)
# ========================================
COPY --chown=${UID}:${GID} codebox-send /home/${USERNAME}/.local/bin/codebox-send
RUN chmod +x /home/${USERNAME}/.local/bin/codebox-send

# ========================================
# Copy the exchange clients (share files with codebox instances on the network)
# ========================================
COPY --chown=${UID}:${GID} codebox-put codebox-get codebox-ls /home/${USERNAME}/.local/bin/
RUN chmod +x /home/${USERNAME}/.local/bin/codebox-put /home/${USERNAME}/.local/bin/codebox-get /home/${USERNAME}/.local/bin/codebox-ls

# ========================================
# Copy the tools service client (install recipes into the shared tools store)
# ========================================
COPY --chown=${UID}:${GID} codebox-tools /home/${USERNAME}/.local/bin/codebox-tools
RUN chmod +x /home/${USERNAME}/.local/bin/codebox-tools

# ========================================
# Copy codebox-context (describes this instance to the agent at startup)
# ========================================
COPY --chown=${UID}:${GID} codebox-context /home/${USERNAME}/.local/bin/codebox-context
RUN chmod +x /home/${USERNAME}/.local/bin/codebox-context

# TODO:
# in .env have option for custom gitconfig, gitignore, bash_aliases paths
# then copy from those paths instead of symlinking from dotfiles (below)


# ========================================
# Create symlinks for bash aliases, git config, and gitignore
# ========================================
RUN ln -sf /home/${USERNAME}/config/dotfiles/bash_aliases /home/${USERNAME}/.bash_aliases \
 && ln -sf /home/${USERNAME}/config/dotfiles/gitconfig /home/${USERNAME}/.gitconfig \
 && ln -sf /home/${USERNAME}/config/dotfiles/gitignore /home/${USERNAME}/.gitignore \
 && sed -i '5a\\n# Enable aliases in non-interactive shells for OpenCode\nshopt -s expand_aliases\nif [ -f ~/.bash_aliases ]; then\n    . ~/.bash_aliases\nfi\n' /home/${USERNAME}/.bashrc \
 && sed -i '/^case \$- in/,/^esac$/s/^/#/' /home/${USERNAME}/.bashrc \
 && echo -e "\n# ========================================" >> /home/${USERNAME}/.bashrc \
 && echo "# Custom Docker bashrc content" >> /home/${USERNAME}/.bashrc \
 && echo "# ========================================" >> /home/${USERNAME}/.bashrc \
 && cat /tmp/docker.bashrc >> /home/${USERNAME}/.bashrc \
 && rm /tmp/docker.bashrc

# ========================================
# Optional: install Claude Code CLI (native installer)
# Runs as the non-root user because the installer writes under $HOME
# (~/.local/bin/claude symlinked into ~/.local/share/claude/versions/).
# ========================================
ENV DISABLE_AUTOUPDATER=1
RUN if [ "${ENABLE_CLAUDE_CLI}" = "true" ]; then \
      curl -fsSL https://claude.ai/install.sh | bash -s -- "${CLAUDE_CODE_VERSION}" \
      && claude --version; \
    else \
      echo "Skipping Claude Code CLI install"; \
    fi

# ========================================
# Set BASH_ENV to source bashrc for non-interactive shells
# ========================================
ENV BASH_ENV=/home/${USERNAME}/.bashrc

# ========================================
# Define volumes for data persistence
# ========================================
# Workspace volume - mount your project here (dynamic path under /${CODEBOX_NAME})
VOLUME ["/${CODEBOX_NAME}"]
# OpenCode config volume - persists settings and cache
VOLUME ["/home/${USERNAME}/.config/opencode"]

# ========================================
# Health check to verify OpenCode is functioning
# ========================================
HEALTHCHECK --interval=30s --timeout=10s --start-period=5s --retries=3 \
  CMD opencode --version || exit 1

# ========================================
# Revision of the scripts baked into the image (entrypoint.sh, codebox-send,
# codebox-context, exchange.py and its clients, tools-installer.py and its
# recipes, tools-service.py, history-migrate.py, codebox-tools and the permission gates,
# docker.bashrc). codebox.sh rebuilds the image when this differs from its
# CODEBOX_IMAGE_REV.
# ========================================
ENV CODEBOX_IMAGE_REV=18

# ========================================
# Set OpenCode as the entrypoint
# ========================================
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
