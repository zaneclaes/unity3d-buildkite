# buildkite-agent (formerly maker-builder): the Buildkite agent image every cabin agent runs, and the base of unity.Dockerfile.
# Derived from https://github.com/buildkite/agent/tree/main/packaging/docker. Moved here from
# MakerHub/src/maker-builder; build with ./build-agent.py, which reads the defaults below.

# The versioned archives (buildkite-agent, AWS CLI, .NET SDK, regctl, kubectl) come from a host-side
# cache, never the network, when built by ./build-agent.py: it downloads each once into
# ~/.cache/unity3d-buildkite/agent/<name>-<version>/ and replaces these empty stages with
# `--build-context dl-<name>=<dir>`. One context per archive, so bumping one leaves the others' layers
# cached. A plain `docker build` sees them empty and fetch-cached downloads instead (and says so).
FROM scratch AS dl-buildkite
FROM scratch AS dl-awscli
FROM scratch AS dl-dotnet
FROM scratch AS dl-regctl
FROM scratch AS dl-kubectl
FROM scratch AS dl-mysql

FROM docker.io/debian:trixie-slim

ENV DEBIAN_FRONTEND=noninteractive
ARG BUILDKITE_VERSION="4.1.0"
ENV BUILDKITE_VERSION="${BUILDKITE_VERSION}"

RUN apt-get update -qq -y && apt-get upgrade -qq -y && apt-get install -qq -y --no-install-recommends \
      apt-transport-https \
      curl \
      ca-certificates \
      bash \
      git \
      gnupg-agent \
      jq \
      openssh-client \
      perl \
      rsync \
      wget \
      gpg \
      binutils \
      dnsutils \
      unzip \
      zip \
      buildah \
      crun \
      netavark \
      python3-pip \
      libatomic1 \
      libicu76 \
      libfontconfig1 \
      nsis \
      osslsigncode \
      cmake \
      pkg-config \
      libasound2-dev \
      binutils \
      build-essential \
      libcurl4-openssl-dev \
      xz-utils \
      libaio1t64 \
      libnuma1 \
    && rm -rf /var/lib/apt/lists/*

COPY agent/bin/fetch-cached /usr/local/bin/fetch-cached

ENV BUILDKITE_AGENT_CONFIG=/buildkite/buildkite-agent.cfg \
    PATH="/usr/local/bin:${PATH}"

RUN mkdir -p /buildkite/builds /buildkite/hooks /buildkite/plugins \
    && curl -Lfs -o /usr/local/bin/ssh-env-config.sh \
        https://raw.githubusercontent.com/buildkite/docker-ssh-env-config/master/ssh-env-config.sh \
    && chmod +x /usr/local/bin/ssh-env-config.sh

# Install & configure buildkite (extracted at /, so the entrypoint execs /buildkite-agent)
ARG BUILDKITE_ARCH="amd64"
ENV BUILDKITE_ARCH="$BUILDKITE_ARCH"
RUN --mount=type=bind,from=dl-buildkite,target=/downloads \
    fetch-cached "https://github.com/buildkite/agent/releases/download/v${BUILDKITE_VERSION}/buildkite-agent-linux-${BUILDKITE_ARCH}-${BUILDKITE_VERSION}.tar.gz" /tmp/buildkite-agent.tar.gz \
  && tar -xf /tmp/buildkite-agent.tar.gz -C / \
  && rm /tmp/buildkite-agent.tar.gz \
  && /buildkite-agent --version
COPY agent/buildkite-agent.cfg /buildkite/buildkite-agent.cfg

#### DEPENDENCIES ####

# AWS CLI v2; v1 entered maintenance in August 2026.
ARG AWSCLI_VERSION="2.37.8"
ENV AWS_PAGER="" AWS_CLI_AUTO_PROMPT=off
RUN --mount=type=bind,from=dl-awscli,target=/downloads \
    fetch-cached "https://awscli.amazonaws.com/awscli-exe-linux-x86_64-${AWSCLI_VERSION}.zip" /tmp/awscli.zip \
  && unzip -q /tmp/awscli.zip -d /tmp \
  && /tmp/aws/install \
  && rm -rf /tmp/aws /tmp/awscli.zip \
  && aws --version

# Dotnet
ENV DOTNET_ROOT=/root/dotnet
ENV PATH=$PATH:$DOTNET_ROOT:/root/.dotnet/tools
ARG DOTNET_ARCH="x64"

# SDK upgrade? Visit https://dotnet.microsoft.com/en-us/download/dotnet
# 10.0.401 ships runtime 10.0.12, the first without dotnet/runtime#131267 (a GC hole that SIGSEGVs the
# Chordzy test host; Chordzy Docs/Plans/TUNETESTS-HANG-REPAIR.md V1). Never go below it.
ARG DOTNET_VERSION="10.0.401"

RUN --mount=type=bind,from=dl-dotnet,target=/downloads \
    fetch-cached "https://builds.dotnet.microsoft.com/dotnet/Sdk/${DOTNET_VERSION}/dotnet-sdk-${DOTNET_VERSION}-linux-${DOTNET_ARCH}.tar.gz" /tmp/dotnet-sdk.tar.gz \
  && mkdir -p "$DOTNET_ROOT" \
  && tar zxf /tmp/dotnet-sdk.tar.gz -C "$DOTNET_ROOT" \
  && rm /tmp/dotnet-sdk.tar.gz \
  && dotnet --version \
  && chmod 0711 /root
# Chordzy remote development (Chordzy Docs/Plans/DEV-SPEEDUP.md A2) runs unfinished source in a buildah
# --isolation=oci container of this image as uid 65532, calling /root/dotnet/dotnet. buildah only
# recommends crun, so it is named above. /root is traversable but not listable (0711), so that uid
# reaches the (already world-readable) SDK and nothing else under /root.
ENV DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1

# Node
ENV NODE_VERSION=24.21.0
ENV NVM_VERSION=0.40.8
RUN curl -fsSL https://raw.githubusercontent.com/nvm-sh/nvm/v${NVM_VERSION}/install.sh -o /tmp/install-nvm.sh \
  && bash /tmp/install-nvm.sh \
  && rm /tmp/install-nvm.sh
ENV NVM_DIR=/root/.nvm
RUN . "$NVM_DIR/nvm.sh" && nvm install ${NODE_VERSION}
RUN . "$NVM_DIR/nvm.sh" && nvm use v${NODE_VERSION}
RUN . "$NVM_DIR/nvm.sh" && nvm alias default v${NODE_VERSION}
ENV PATH="/root/.nvm/versions/node/v${NODE_VERSION}/bin/:${PATH}"
RUN node --version
RUN npm --version

# Package managers and bundler. Yarn Classic remains the package's supported CLI.
ARG NPM_VERSION="12.2.0"
ARG YARN_VERSION="1.22.22"
ARG ESBUILD_VERSION="0.28.2"
RUN npm install -g "npm@${NPM_VERSION}" "yarn@${YARN_VERSION}" "esbuild@${ESBUILD_VERSION}" \
  && npm --version && yarn --version && esbuild --version

#### BROWSERS (Chordzy CI: Lighthouse, Playwright smokescreen) ####

# Google Chrome stable with its full runtime dependency set (libnspr4, libnss3, fonts, ...), so
# Chordzy's ci/lighthouse.sh finds `google-chrome-stable` on PATH and never downloads or repairs one
# at run time (Chordzy Docs/Plans/CI-LIGHTHOUSE-CHROME-START-REPAIR.md). Google ships amd64 only;
# other architectures get Debian's chromium. Xvfb + Mesa give a headless GL display for the planned
# Linux app smokescreen (Chordzy Docs/Plans/SMOKESCREEN-DETERMINISTIC.md A1/A3).
RUN apt-get update -qq -y \
  && if [ "$(dpkg --print-architecture)" = "amd64" ]; then \
       wget -q -O /tmp/chrome.deb https://dl.google.com/linux/direct/google-chrome-stable_current_amd64.deb \
       && apt-get install -qq -y --no-install-recommends /tmp/chrome.deb \
       && rm -f /tmp/chrome.deb; \
     else \
       apt-get install -qq -y --no-install-recommends chromium \
       && ln -sf /usr/bin/chromium /usr/local/bin/google-chrome-stable; \
     fi \
  && apt-get install -qq -y --no-install-recommends \
       xvfb xauth libgl1-mesa-dri libegl1 libgles2 libgbm1 \
       fonts-liberation fonts-noto-color-emoji \
  && rm -rf /var/lib/apt/lists/* \
  && google-chrome-stable --version

# Lighthouse CI, pinned exactly as Chordzy's ci/lighthouse.sh pins it (LHCI_VERSION). Installed
# globally and also warmed into the npx cache, so `npx --yes @lhci/cli@<ver>` resolves offline.
ARG LHCI_VERSION="0.15.1"
RUN npm install -g "@lhci/cli@${LHCI_VERSION}" \
  && npx --yes "@lhci/cli@${LHCI_VERSION}" --version \
  && lhci --version

# Playwright: the CLI plus the Chromium build and system libraries its version expects, in a fixed
# browsers path. Microsoft.Playwright (.NET) at the same version finds the same build there.
ARG PLAYWRIGHT_VERSION="1.63.0"
ENV PLAYWRIGHT_BROWSERS_PATH=/ms-playwright
RUN apt-get update -qq -y \
  && npm install -g "playwright@${PLAYWRIGHT_VERSION}" \
  && playwright install --with-deps chromium \
  && rm -rf /var/lib/apt/lists/* \
  && playwright --version

# FluidSynth and FFmpeg for Chordzy's pitch-detection corpus delivery and phone corpus
# (Chordzy ci/pitch-performance/{LearnerProbe,LearnerEvaluation,PhoneCorpus}.cs render through
# TuneWeb/Server/Songs/Generators/VideoTools.cs, which looks for `fluidsynth` and `ffmpeg` on PATH and
# fails the job with dependency=tool-missing:fluidsynth otherwise, as corpus delivery 6746 did on
# 2026-10-28). A late layer, so the browser and Playwright layers above stay cached.
RUN apt-get update -qq -y \
  && apt-get install -qq -y --no-install-recommends fluidsynth ffmpeg python3.13-venv \
  && rm -rf /var/lib/apt/lists/* \
  && fluidsynth --version \
  && ffmpeg -version | head -1

#### CHORDZY RUN-TIME INSTALLS, MOVED INTO THE IMAGE ####
# Three Chordzy CI steps installed tooling on every job because the image had it in the wrong place or
# not at all (staging 6815's :fire: linux log). Each layer below satisfies one of them in place, so the
# step finds what it needs and installs nothing. Bump each pin together with the Chordzy file it names.

# 1. Playwright's Chromium, where Chordzy looks for it. Smokescreen/ChromiumSetup.cs pins
#    PLAYWRIGHT_BROWSERS_PATH to ~/.cache/chordzy/playwright/<version> before its
#    `playwright install --with-deps chromium`, so the /ms-playwright build above was invisible to it
#    and every job downloaded Chromium, the headless shell and ffmpeg again (~300 MB). Same version,
#    same build: link the path it uses to the build already here. The `--with-deps` apt-get still runs
#    and installs nothing. Bump with ChromiumSetup.PlaywrightVersion and PLAYWRIGHT_VERSION above.
RUN mkdir -p /root/.cache/chordzy/playwright \
  && ln -s /ms-playwright "/root/.cache/chordzy/playwright/${PLAYWRIGHT_VERSION}" \
  && ls "/root/.cache/chordzy/playwright/${PLAYWRIGHT_VERSION}/" | grep -q '^chromium-'

# 2. dotnet-ef for the migration check. .buildkite/hooks/post-checkout runs `dotnet tool restore` against
#    .config/dotnet-tools.json on every fresh checkout. Restoring the same manifest here puts the package
#    in /root/.nuget/packages, where that restore finds it without NuGet. Bump with the manifest.
ARG DOTNET_EF_VERSION="10.0.11"
RUN mkdir -p /tmp/tools/.config \
  && printf '{"version":1,"isRoot":true,"tools":{"dotnet-ef":{"version":"%s","commands":["dotnet-ef"],"rollForward":false}}}' "${DOTNET_EF_VERSION}" \
       > /tmp/tools/.config/dotnet-tools.json \
  && cd /tmp/tools && dotnet tool restore && dotnet dotnet-ef --version \
  && rm -rf /tmp/tools \
  && test -d "/root/.nuget/packages/dotnet-ef/${DOTNET_EF_VERSION}"

# 3. A ready venv for the pitch-detection teacher dry run (ci/pitch-performance/TeacherDryRun.cs): it
#    pip-installs CPU torch and TuneML/requirements-teacher.txt into a fresh venv per job, ~230 MB from
#    download.pytorch.org and PyPI each time. A wheel cache does not stop that: with the index reachable,
#    pip takes the index copy over an equal local wheel. So the venv itself is here, with the pins it
#    was built from beside it; the job uses it when $PITCH_TEACHER_VENV is set and
#    /opt/chordzy/requirements-teacher.txt equals its TuneML/requirements-teacher.txt, and builds its
#    own otherwise. Bump chordzy/requirements-teacher.txt with Chordzy's file.
ENV PITCH_TEACHER_VENV=/opt/chordzy/teacher-venv
COPY chordzy/requirements-teacher.txt /opt/chordzy/requirements-teacher.txt
RUN python3 -m venv "${PITCH_TEACHER_VENV}" \
  && "${PITCH_TEACHER_VENV}/bin/python" -m pip install --no-cache-dir --disable-pip-version-check \
       --extra-index-url https://download.pytorch.org/whl/cpu -r /opt/chordzy/requirements-teacher.txt \
  && "${PITCH_TEACHER_VENV}/bin/python" -c 'import torch, numpy, onnx, onnxruntime, onnxscript; assert torch.__version__.endswith("+cpu"), torch.__version__; print("teacher venv torch", torch.__version__)'

# MySQL server for Chordzy's development requests (Chordzy Docs/Plans/DEV-SPEEDUP.md A4): migration
# rehearsal and the web-runtime recipe start a private, loopback-only mysqld inside the request's
# --network=none sandbox, as uid 65532, with a throwaway datadir. Same version as production (RDS
# `SELECT VERSION()` = 8.4.8 on 2026-10-15). Oracle's generic minimal tarball, because Debian ships
# only MariaDB; trixie's t64 libaio needs the libaio.so.1 name the tarball links against. No service,
# no datadir and no account are created here: nothing runs until a request starts it.
ARG MYSQL_VERSION="8.4.8"
ARG MYSQL_SHA256="8ad430f3f6c63d5ae3d10fb76cf8bd73d7a91143a21d1b5e4c6bf701910a0ef0"
RUN --mount=type=bind,from=dl-mysql,target=/downloads \
    fetch-cached "https://cdn.mysql.com/archives/mysql-8.4/mysql-${MYSQL_VERSION}-linux-glibc2.28-x86_64-minimal.tar.xz" /tmp/mysql.tar.xz \
  && echo "${MYSQL_SHA256}  /tmp/mysql.tar.xz" | sha256sum --check \
  && mkdir -p /opt/mysql \
  && tar -xJf /tmp/mysql.tar.xz -C /opt/mysql --strip-components=1 \
  && rm /tmp/mysql.tar.xz \
  && ln -sf /usr/lib/x86_64-linux-gnu/libaio.so.1t64 /usr/lib/x86_64-linux-gnu/libaio.so.1 \
  && ln -sf /opt/mysql/bin/mysqld /opt/mysql/bin/mysql /opt/mysql/bin/mysqladmin /usr/local/bin/ \
  && ! ldd /opt/mysql/bin/mysqld | grep 'not found' \
  && mysqld --version

# regctl for package mgmt
ARG REGCTL_VERSION="0.11.6"
RUN --mount=type=bind,from=dl-regctl,target=/downloads \
    fetch-cached "https://github.com/regclient/regclient/releases/download/v${REGCTL_VERSION}/regctl-linux-amd64" /tmp/regctl \
  && install -o root -g root -m 0755 /tmp/regctl /usr/local/bin/regctl \
  && rm /tmp/regctl \
  && regctl version

# Kubectl
ARG KUBECTL_VERSION="1.37.1"
RUN --mount=type=bind,from=dl-kubectl,target=/downloads \
    fetch-cached "https://dl.k8s.io/release/v${KUBECTL_VERSION}/bin/linux/amd64/kubectl" /tmp/kubectl \
  && fetch-cached "https://dl.k8s.io/release/v${KUBECTL_VERSION}/bin/linux/amd64/kubectl.sha256" /tmp/kubectl.sha256 \
  && echo "$(cat /tmp/kubectl.sha256)  /tmp/kubectl" | sha256sum --check \
  && install -o root -g root -m 0755 /tmp/kubectl /usr/local/bin/kubectl \
  && rm /tmp/kubectl /tmp/kubectl.sha256 \
  && kubectl version --client


# The @openworkshop/maker-builder package (maker-* CLIs). Its dependencies are installed here from
# the lockfile rather than copied from a host node_modules.
COPY agent/ /maker-builder/
RUN cd /maker-builder \
  && yarn install --production --frozen-lockfile --non-interactive \
  && npm install -g /maker-builder/ \
  && command -v maker-env maker-pipeline maker-container \
  && chmod +x /maker-builder/scripts/*

# v4 replacement for the deployed agent's BUILDKITE_CANCEL_GRACE_PERIOD=1200.
ENV BUILDKITE_CANCEL_SIGNAL_TIMEOUT=1200s
ENV DOCKER_USER="inzania"
VOLUME /buildkite

# Kory and its agents, for Chordzy's `:fire: LLM` smokescreen (any agent tagged kory=true; Chordzy ci/smokescreen-llm.sh).
# These layers churn most, so they come last: ACP adapters, Kory settings, then Kory.
# build-agent.py resolves Kory's newest release and agent packages and records their pins below.
# Kory's built-in router uses these programs (kory-cli crates/kory-router/src/presets/*.yaml):
#   claude: `claude-agent-acp` (it carries its own SDK; no `claude` CLI is used)
#   codex:  `codex-acp`, and the `codex` CLI for its auth probe (`codex login status`)
#   grok:   the native binary at exactly ~/.grok/bin/grok (`grok agent`, and `grok models` as its auth probe)
#   antigravity: Google's `agy` CLI on PATH (`agy acp`; Kory passes --gemini-dir and disables its self-update)
# A seat whose program is missing is cordoned on that machine only (Kory `missing_program`), so each family the
# synced configuration names must be installed here or its accounts never serve this agent.
# Accounts come from the operator's synced router configuration, mounted read-only at /root/.config/router-acp by the
# pod (moongate buildkite/cabin), with ROUTER_ACP_CREDENTIAL_REFRESH=off so this host never rotates those logins.
# IS_SANDBOX=1 lets the Claude agent run with bypassPermissions (the preset's auto mode) as root inside this container.
# The agents' shell tools start login shells, and Debian's /etc/profile resets root's PATH, which dropped
# /root/dotnet: the `:fire: LLM` smoke on Linux reported "host preparation exited 127: dotnet not found" (dev 9718,
# 9764). Link dotnet onto the default PATH and export the SDK's variables for every login shell. The same reset dropped
# nvm's node: Chordzy's chrome-devtools MCP server starts as `sh -lc 'exec npx …'`, found no npx, and the Linux `:fire:
# LLM` smoke took no web screenshot, so both web looks were BLOCKED (dev 9814). Every login shell gets node's bin too.
# Chordzy's Blazor WebAssembly client (TuneWeb/Client) needs the wasm-tools workload. Older agents only had it from a
# runtime `dotnet workload install` inside a long-lived container, so every restarted agent lost it and its web/auth
# jobs failed to resolve the workload (2026-11-11, dev 9862 on conductor-6). Install it with the SDK and prove the packs,
# not just `dotnet workload list`, which reported it on agents whose build could not resolve it.
RUN "$DOTNET_ROOT/dotnet" workload install wasm-tools --skip-sign-check \
  && "$DOTNET_ROOT/dotnet" workload list | grep -q wasm-tools \
  && ls -d "$DOTNET_ROOT"/packs/Microsoft.NET.Runtime.WebAssembly.Sdk/* "$DOTNET_ROOT"/packs/Microsoft.NETCore.App.Runtime.Mono.browser-wasm/*
RUN ln -sf "$DOTNET_ROOT/dotnet" /usr/local/bin/dotnet \
  && printf '%s\n' "export DOTNET_ROOT=$DOTNET_ROOT" 'case ":$PATH:" in *":/root/.dotnet/tools:"*) ;; *) PATH="$PATH:/root/.dotnet/tools" ;; esac' \
    'export DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1' > /etc/profile.d/dotnet.sh \
  && printf '%s\n' "case \":\$PATH:\" in *\":$NVM_DIR/versions/node/v$NODE_VERSION/bin:\"*) ;; *) PATH=\"$NVM_DIR/versions/node/v$NODE_VERSION/bin:\$PATH\" ;; esac" \
    > /etc/profile.d/node.sh \
  && bash -lc 'command -v dotnet && dotnet --version' \
  && sh -lc 'command -v node && command -v npx && npx --version'
ARG CLAUDE_AGENT_ACP_VERSION="0.113.0"
ARG CODEX_ACP_VERSION="2.12.1"
ARG CODEX_VERSION="0.172.0"
ARG GROK_VERSION="1.0.92"
# npm 12 runs no install scripts for global packages, so each package's postinstall (where one places a native binary
# from its platform package) is run explicitly (2026-11-10: Claude Code's was skipped and its binary was missing). Every
# command a preset launches must answer here, so a missing one fails this build rather than a smoke job.
RUN npm install -g "@agentclientprotocol/claude-agent-acp@${CLAUDE_AGENT_ACP_VERSION}" \
    "@agentclientprotocol/codex-acp@${CODEX_ACP_VERSION}" "@openai/codex@${CODEX_VERSION}" "@xai-official/grok@${GROK_VERSION}" \
  && for p in @agentclientprotocol/claude-agent-acp @agentclientprotocol/codex-acp @openai/codex @xai-official/grok; do \
       d="$(npm root -g)/$p"; s="$(node -p "(require('$d/package.json').scripts||{}).postinstall||''")"; \
       if [ -n "$s" ]; then (cd "$d" && sh -c "$s"); fi; done \
  && mkdir -p /root/.grok/bin && { [ -x /root/.grok/bin/grok ] || ln -s "$(command -v grok)" /root/.grok/bin/grok; } \
  && claude-agent-acp --version && codex-acp --version && codex --version && /root/.grok/bin/grok --version
# agy: the exact release archive Google's installer (https://antigravity.google/cli/install.sh) would fetch, from the
# per-platform manifest it reads (build-agent.py latest_agy), verified by the manifest's SHA-512. The archive holds one
# binary, `antigravity`. The installer's own `agy install` step only edits shell profiles, so it is not run. On Linux
# agy keeps its sign-in as a file in the --gemini-dir (no keyring), which is what the synced accounts hold.
ARG AGY_VERSION="1.5.20"
ARG AGY_URL="https://storage.googleapis.com/antigravity-public/antigravity-cli/1.5.20-6722198040346624/linux-x64/cli_linux_x64.tar.gz"
ARG AGY_SHA512="18f3e9fde2aa605762b1b0950915fa6675ec19c2fbc207119ef20b1e8ff02ff6a85e5c7b90e3db44004127dc32bd0b5da717284624d339b7c559a143a30f2f4c"
RUN curl -fsSL "${AGY_URL}" -o /tmp/agy.tar.gz \
  && echo "${AGY_SHA512}  /tmp/agy.tar.gz" | sha512sum --check \
  && mkdir -p /tmp/agy && tar -xzf /tmp/agy.tar.gz -C /tmp/agy antigravity \
  && install -o root -g root -m 0755 /tmp/agy/antigravity /usr/local/bin/agy \
  && rm -rf /tmp/agy /tmp/agy.tar.gz \
  && AGY_CLI_DISABLE_AUTO_UPDATE=1 agy --version | grep -F "${AGY_VERSION}"
ENV IS_SANDBOX=1
# Kory's own settings (not synced): the router is its one provider; auto mode, no telemetry.
RUN mkdir -p /root/.config/goose \
  && printf '%s\n' 'GOOSE_TELEMETRY_ENABLED: false' 'GOOSE_MODE: auto' 'active_provider: router-acp' \
    'providers:' '  router-acp:' '    enabled: true' '    model: default' '    configured: true' > /root/.config/goose/config.yaml
# Keep the existing config paths/provider identifier: the unified binary supports them.
# router-resource-run is Kory's native argv[0] compatibility entry point, not a separate router build.
ARG KORY_TAG="kory-v1.55.0-58dcc49"
ARG KORY_SHA256="4cc8fc54eafe9cd9a28c355f492142d92123e952aecd129f12d0f40f401d3682"
RUN curl -fsSL "https://github.com/hickoryai/kory-cli/releases/download/${KORY_TAG}/kory-x86_64-unknown-linux-gnu.tar.gz" -o /tmp/kory.tar.gz \
  && echo "${KORY_SHA256}  /tmp/kory.tar.gz" | sha256sum --check \
  && mkdir -p /tmp/kory && tar -xzf /tmp/kory.tar.gz -C /tmp/kory \
  && install -o root -g root -m 0755 "$(find /tmp/kory -type f -name kory -perm -u+x | head -1)" /usr/local/bin/kory \
  && rm -rf /tmp/kory /tmp/kory.tar.gz \
  && ln -s kory /usr/local/bin/router-resource-run \
  && kory --version && kory router --help >/dev/null \
  && AGENT_GUARD_RESOURCES=false router-resource-run -- /bin/true

ENTRYPOINT ["/maker-builder/scripts/docker-entrypoint.sh"]
CMD ["start"]
