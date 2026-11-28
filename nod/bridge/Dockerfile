# OpenCode bridge image: an OpenAI-compatible /v1 endpoint backed by the OpenCode CLI's free models.
# Nothing here needs a paid key: the OpenCode free tier is anonymous.
#
# Build (context = this directory):
#   docker build -t nod-opencode-bridge .
FROM --platform=$BUILDPLATFORM alpine:3.22@sha256:49340b346798875b5592e5d420241f2f9cfba5f47e62ebb1446a1b34734e898f AS fetch
ARG TARGETARCH
# Pinned CLI release + per-arch SHA-256 so a rebuild is byte-for-byte reproducible.
ARG OPENCODE_VERSION=v2.4.2
ARG OPENCODE_SHA256_amd64=452912288f934d1771bd5bd0d8611ba3a6adc3db3ac3333c37facf373770ba66
ARG OPENCODE_SHA256_arm64=bf8d18dde87224629341ff398e76c7c17216b9b406affc728b6c1a5c136abf93
RUN apk add --no-cache curl \
 && OC_ARCH=$([ "$TARGETARCH" = amd64 ] && echo x64 || echo arm64) \
 && curl -fsSLo /oc.tgz "https://github.com/sst/opencode/releases/download/${OPENCODE_VERSION}/opencode-linux-${OC_ARCH}.tar.gz" \
 && eval "echo \"\${OPENCODE_SHA256_${TARGETARCH}}  /oc.tgz\"" | sha256sum -c - \
 && tar -xzf /oc.tgz -C / opencode \
 && chmod 0755 /opencode \
 && mkdir -p /workspace

# glibc + python3: the OpenCode binary is dynamically linked, the bridge is stdlib-only Python.
FROM gcr.io/distroless/python3-debian12:nonroot@sha256:7d1042ce588ab97019fe95c24ffca7bc5a82ccdac572511d5e09bda4435c89c5
COPY --from=fetch /opencode /usr/local/bin/opencode
COPY opencode_bridge.py /app/opencode_bridge.py
# Tool policy: read-only tools confined to the empty workspace; bash/edit/write/patch/web/task denied.
# The free tier rejects a request with NO tools at all, so the list cannot be empty.
COPY opencode.json /etc/opencode/opencode.json
# Dedicated EMPTY workspace: the only directory OpenCode's read-only tools may touch.
COPY --from=fetch --chown=65532:65532 /workspace /home/nonroot/workspace
ENV HOME=/home/nonroot \
    XDG_CONFIG_HOME=/home/nonroot/.config \
    XDG_DATA_HOME=/home/nonroot/.local/share \
    XDG_CACHE_HOME=/home/nonroot/.cache \
    XDG_STATE_HOME=/home/nonroot/.local/state \
    OPENCODE_CONFIG=/etc/opencode/opencode.json \
    OPENCODE_BIN=/usr/local/bin/opencode \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1
WORKDIR /home/nonroot
USER nonroot:nonroot
EXPOSE 18387
ENTRYPOINT ["/usr/bin/python3", "/app/opencode_bridge.py"]
# 0.0.0.0 because the nod server reaches the bridge over the Compose network.
# --free-only: a paid model is refused even if one is ever added to the CLI's account.
CMD ["--host", "0.0.0.0", "--port", "18387", "--model", "opencode/deepseek-v4.1-flash-free", "--free-only", \
     "--cwd", "/home/nonroot/workspace", "--max-images", "0", "--max-concurrency", "2", "--timeout", "180"]
