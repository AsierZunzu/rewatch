# Single-container image: API + built frontend served by the same process.

# The build stages run on the build machine's own platform, not the target's.
# Their output (generated client, compiled JS, frontend bundle) is the same on
# every architecture, and under QEMU emulation Node 26 breaks `prisma generate`
# ("Unable to parse JSON ... [Context: getDmmf]") on the arm64 image.
# Backend and frontend build in separate stages, so a change to one never
# re-runs the other's `npm ci` (and BuildKit builds the two in parallel).
FROM --platform=$BUILDPLATFORM node:26.14.0-bookworm-slim AS backend-build
WORKDIR /app
# prisma.config.ts resolves DATABASE_URL even for `generate` — any value works at build time.
ENV DATABASE_URL=postgresql://build:build@localhost:5432/build

COPY backend/package.json backend/package-lock.json backend/
RUN cd backend && npm ci
COPY backend backend
RUN cd backend && npx prisma generate && npm run build

FROM --platform=$BUILDPLATFORM node:26.14.0-bookworm-slim AS frontend-build
WORKDIR /app
COPY frontend/package.json frontend/package-lock.json frontend/
RUN cd frontend && npm ci
COPY frontend frontend
RUN cd frontend && npm run build

# The prisma CLI's schema engine (`migrate deploy` at startup) needs libssl. The
# slim image ships none, so Prisma guesses openssl-1.1.x and warns on every start.
# The install below needs it too: Prisma picks the engine variant to download
# from the openssl it finds, and a 1.1.x engine makes the runtime try to fetch
# the 3.0.x one into a read-only node_modules.
FROM node:26.14.0-bookworm-slim AS base
RUN apt-get update \
 && apt-get install -y --no-install-recommends openssl \
 && rm -rf /var/lib/apt/lists/*

# node_modules, on the other hand, carry native code (argon2, the prisma schema
# engine), so the runtime install happens on the target platform. Production
# dependencies only: the prisma CLI, needed at startup for `migrate deploy`,
# is a regular dependency for that reason. --omit=optional drops typescript
# (~30 MB with its native binary): prisma and @prisma/client list it as an
# optional peer, so --omit=dev alone keeps it.
FROM base AS deps
WORKDIR /app/backend
COPY backend/package.json backend/package-lock.json ./
RUN npm ci --omit=dev --omit=optional

FROM base
WORKDIR /app/backend
ENV NODE_ENV=production HOST=0.0.0.0 PORT=3020 STATIC_DIR=/app/frontend/dist

COPY --from=deps /app/backend/node_modules node_modules
COPY --from=backend-build /app/backend/dist dist
COPY --from=backend-build /app/backend/src/generated src/generated
COPY backend/package.json backend/prisma.config.ts ./
COPY backend/prisma prisma
COPY --from=frontend-build /app/frontend/dist /app/frontend/dist

# Run unprivileged. Defaults to the image's `node` user (1000:1000); any other
# UID/GID works too (`user:` in compose, `--user` on docker run) since nothing
# under /app is written at runtime. The prisma binary is called directly rather
# than through npx, which wants a writable npm cache in $HOME.
ENV CHECKPOINT_DISABLE=1
USER node

EXPOSE 3020

# node is the only HTTP client in the slim image. The start period covers
# `prisma migrate deploy`, which runs before the server listens.
HEALTHCHECK --interval=30s --timeout=5s --start-period=60s --retries=3 \
  CMD ["node", "-e", "fetch('http://127.0.0.1:' + (process.env.PORT || 3020) + '/api/health').then((r) => process.exit(r.ok ? 0 : 1), () => process.exit(1))"]

CMD ["sh", "-c", "node_modules/.bin/prisma migrate deploy && exec node dist/server.js"]
