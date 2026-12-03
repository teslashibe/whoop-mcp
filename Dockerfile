# Multi-stage build to keep the final image small.
#
# Deploy anywhere that runs Docker: Fly.io, Railway, Render, a VPS, etc.
# The server listens on $PORT (default 3000) at /mcp behind a bearer-token
# auth gate. See README → "Remote hosting" for the full deploy walkthrough.

# ─── build stage ───────────────────────────────────────────────────────────
# Both stages use the same Node 24.23.0 / Alpine 3.24 base, pinned by its
# index digest so a rebuild of a commit gets the same base.
FROM docker.io/library/node:24.23.0-alpine3.24@sha256:da569d43a16b0fb87cfd57abdbf55e8bf7175a19683ebca4328bbddb68061a4c AS builder
WORKDIR /app

# Copy manifests first so the npm install layer caches when only source changes.
COPY package.json package-lock.json ./
RUN npm ci

COPY tsconfig.json ./
COPY src ./src
# Build with the local TypeScript compiler (devDep from `npm ci`), then drop
# devDeps. The `whoop-mcp` CLI isn't available in the build stage, so we invoke
# tsc directly rather than going through it.
RUN npx tsc && npm prune --omit=dev

# ─── runtime stage ─────────────────────────────────────────────────────────
FROM docker.io/library/node:24.23.0-alpine3.24@sha256:da569d43a16b0fb87cfd57abdbf55e8bf7175a19683ebca4328bbddb68061a4c AS runtime
WORKDIR /app

# Upgrade the base's Alpine packages in place, with version floors, and drop
# the package managers the runtime never runs (teslashibe/k8s-control#2808).
# - The floors are the fixed releases of the HIGH CVEs the scan found
#   (k8s-control #2314-#2317: libssl3/libcrypto3, musl-utils, zlib), raised to
#   OpenSSL 3.5.10-r0, since the release helper's scan refused 3.5.9 on
#   2026-12-02. apk refuses the build if a floor can't be met.
# - PACKAGES_AS_OF makes this layer run again instead of coming from the build
#   cache. Raise the date, and add a floor, to pick up a newer Alpine fix.
# - npm, npx, corepack and yarn are build tools. The runtime runs only node, so
#   their bundled packages (brace-expansion, k8s-control #2323, and npm's tar 7)
#   don't ship. npm ci and tsc run in the build stage above.
ARG PACKAGES_AS_OF=2026-12-03
RUN set -eux; \
    echo "packages as of $PACKAGES_AS_OF"; \
    apk upgrade --no-cache; \
    apk add --no-cache \
        'libssl3>=3.5.10-r0' \
        'libcrypto3>=3.5.10-r0' \
        'musl>=1.2.5-r24' \
        'musl-utils>=1.2.5-r24' \
        'zlib>=1.3.2-r1'; \
    rm -rf /usr/local/lib/node_modules/npm /usr/local/lib/node_modules/corepack \
        /usr/local/bin/npm /usr/local/bin/npx /usr/local/bin/corepack \
        /usr/local/bin/yarn /usr/local/bin/yarnpkg /opt/yarn-v*; \
    for c in npm npx corepack yarn yarnpkg; do ! command -v "$c" || exit 1; done; \
    test "$(node --version)" = v24.23.0

# Run as a non-root user. node:alpine ships with a `node` user (uid 1000).
USER node

COPY --chown=node:node --from=builder /app/node_modules ./node_modules
COPY --chown=node:node --from=builder /app/dist ./dist
COPY --chown=node:node --from=builder /app/package.json ./

# These three env vars are required at runtime. Set them via your host's
# secrets mechanism (`fly secrets set`, Railway env, docker run -e, etc.):
#   WHOOP_EMAIL                   — your Whoop account email
#   WHOOP_IOS_BEARER_TOKEN        — from `whoop-mcp auth` on your Mac
#   WHOOP_COGNITO_REFRESH_TOKEN   — from `whoop-mcp auth` on your Mac
#   MCP_AUTH_TOKEN                — random secret your MCP client will send
#
# (Or just run `whoop-mcp cloud` — it builds, deploys, and sets all of this.)
#
# This image forces HTTP transport.
ENV MCP_TRANSPORT=http
ENV WHOOP_TOKEN_STORE=memory
ENV NODE_ENV=production
ENV PORT=3000

EXPOSE 3000

HEALTHCHECK --interval=30s --timeout=5s --start-period=5s --retries=3 \
  CMD wget -qO- http://127.0.0.1:3000/health || exit 1

# Default entrypoint: the MCP data server. The smore integration runs the SAME
# image with `command: ["node","dist/auth-server.js"]` for the stateless
# whoop-auth service (per-user Cognito bootstrap). See teslashibe/smore#146.
CMD ["node", "dist/server.js"]
