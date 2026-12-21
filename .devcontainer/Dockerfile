# syntax=docker/dockerfile:1
FROM erlang:27-slim

ARG USERNAME=dev
ARG USER_UID=1000
ARG USER_GID=1000
ARG GLEAM_VERSION=1.19.2
ARG INSTALL_TAURI_DEPS=true

# Core build/debug dependencies
RUN apt-get update && apt-get install -y --no-install-recommends \
    bash-completion \
    build-essential \
    ca-certificates \
    clang \
    curl \
    fd-find \
    git \
    jq \
    less \
    libssl-dev \
    lld \
    make \
    openssh-client \
    pkg-config \
    ripgrep \
    sudo \
    tree \
    vim-tiny \
    xz-utils \
    && ln -sf /usr/bin/fdfind /usr/local/bin/fd \
    && rm -rf /var/lib/apt/lists/*

# Linux WebKitGTK / GTK3 dependencies for building Tauri v2 on Linux
RUN if [ "$INSTALL_TAURI_DEPS" = "true" ]; then \
      apt-get update && apt-get install -y --no-install-recommends \
        libayatana-appindicator3-dev \
        libgtk-3-dev \
        librsvg2-dev \
        libwebkit2gtk-4.1-dev \
        patchelf \
        && rm -rf /var/lib/apt/lists/*; \
    fi

# Node.js 22 LTS for SolidJS / Vite frontend
RUN curl -fsSL https://deb.nodesource.com/setup_22.x | bash - \
    && apt-get install -y --no-install-recommends nodejs \
    && rm -rf /var/lib/apt/lists/*

# Gleam compiler (static Linux musl binary)
RUN ARCH="$(dpkg --print-architecture)" \
    && case "$ARCH" in \
         amd64) GLEAM_ARCH="x86_64" ;; \
         arm64) GLEAM_ARCH="aarch64" ;; \
         *) echo "Unsupported arch: $ARCH" >&2; exit 1 ;; \
       esac \
    && curl -fsSL "https://github.com/gleam-lang/gleam/releases/download/v${GLEAM_VERSION}/gleam-v${GLEAM_VERSION}-${GLEAM_ARCH}-unknown-linux-musl.tar.gz" \
       | tar -xz -C /usr/local/bin gleam \
    && gleam --version

# Rust stable toolchain for the minimal Tauri v2 shell
ENV RUSTUP_HOME=/usr/local/rustup \
    CARGO_HOME=/usr/local/cargo \
    PATH=/usr/local/cargo/bin:$PATH

RUN curl -fsSL https://sh.rustup.rs \
    | sh -s -- -y --no-modify-path --profile minimal --default-toolchain stable --component clippy,rustfmt,rust-analyzer \
    && printf 'export PATH="/usr/local/cargo/bin:$PATH"\n' > /etc/profile.d/cargo.sh \
    && printf '[target.x86_64-unknown-linux-gnu]\nlinker = "clang"\nrustflags = ["-C", "link-arg=-fuse-ld=lld"]\n\n[target.aarch64-unknown-linux-gnu]\nlinker = "clang"\nrustflags = ["-C", "link-arg=-fuse-ld=lld"]\n' > /usr/local/cargo/config.toml

# Non-root dev user (default UID/GID 1000)
RUN groupadd --gid "${USER_GID}" "${USERNAME}" \
    && useradd --uid "${USER_UID}" --gid "${USER_GID}" -m -s /bin/bash "${USERNAME}" \
    && echo "${USERNAME} ALL=(ALL) NOPASSWD:ALL" > "/etc/sudoers.d/${USERNAME}" \
    && chmod 0440 "/etc/sudoers.d/${USERNAME}" \
    && mkdir -p /workspace /usr/local/cargo/registry /usr/local/cargo/git \
    && chown -R "${USER_UID}:${USER_GID}" /workspace /usr/local/cargo /usr/local/rustup

USER ${USERNAME}
WORKDIR /workspace

ENV CARGO_TERM_COLOR=always

CMD ["sleep", "infinity"]
