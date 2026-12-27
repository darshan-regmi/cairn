# Multi-stage build for the self-hosted image.
#
# Only production dependencies and the traced Next.js standalone bundle reach the
# final stage. No secrets are baked in: every credential is read from the
# environment at run time.
# syntax=docker/dockerfile:1

# ---------- dependencies ----------
# Full install (including dev deps) just so the build has a toolchain. Prisma's
# postinstall needs the schema, so those files come in before `pnpm install --frozen-lockfile`.
FROM node:22-alpine AS deps
WORKDIR /app
RUN npm install -g pnpm@12.15.0
# A flat node_modules, like the standalone bundle and the CLI stage are merged into.
ENV pnpm_config_node_linker=hoisted
COPY package.json pnpm-lock.yaml pnpm-workspace.yaml ./
COPY prisma.config.ts ./
COPY prisma ./prisma
# prisma.config.ts resolves DATABASE_URL eagerly, and .env is kept out of the
# build context. `prisma generate` never connects, so a placeholder is enough to
# get the client (and the postinstall hook) through pnpm install --frozen-lockfile.
ENV DATABASE_URL=postgresql://build:build@localhost:5432/build
RUN pnpm install --frozen-lockfile

# ---------- prisma cli ----------
# The entrypoint runs `prisma migrate deploy`, but `prisma` is a devDependency,
# so the traced standalone bundle does not carry it — nor its closure (effect,
# c12, the schema-engine binaries, ...). Install just the CLI here. There is no
# package.json in this stage's workdir, so pnpm resolves only the CLI and its
# dependencies, not the whole project.
FROM node:22-alpine AS prisma-cli
WORKDIR /cli
RUN npm install -g pnpm@12.15.0
COPY package.json /tmp/app-package.json
RUN pnpm add --config.node-linker=hoisted --config.dangerously-allow-all-builds=true \
      prisma@$(node -p "require('/tmp/app-package.json').devDependencies.prisma")

# ---------- build ----------
FROM node:22-alpine AS builder
WORKDIR /app
RUN npm install -g pnpm@12.15.0
# Keep pnpm from relinking the copied node_modules before running scripts.
ENV pnpm_config_node_linker=hoisted pnpm_config_verify_deps_before_run=false
ENV NEXT_TELEMETRY_DISABLED=1 \
    DATABASE_URL=postgresql://build:build@localhost:5432/build
COPY --from=deps /app/node_modules ./node_modules
COPY . .
# src/generated is gitignored (and excluded from the build context), so the
# Prisma client is generated here rather than copied.
RUN pnpm exec prisma generate
RUN pnpm run build

# ---------- run ----------
FROM node:22-alpine AS runner
WORKDIR /app
ENV NODE_ENV=production \
    NEXT_TELEMETRY_DISABLED=1 \
    PORT=3000 \
    HOSTNAME=0.0.0.0

# Prisma CLI plus its dependency closure, for the entrypoint's migrations.
# Copied before the standalone bundle so the app's traced versions win on any
# package present in both trees.
COPY --from=prisma-cli /cli/node_modules ./node_modules

# .next/standalone already carries the traced production node_modules.
COPY --from=builder /app/.next/standalone ./
COPY --from=builder /app/.next/static ./.next/static
# The standalone output excludes public/, so it is copied by hand. Without this
# every file in public/ (the logo, icons, favicon) 404s in the self-host image.
COPY --from=builder /app/public ./public

# The schema and Prisma config travel with the image so migrations can run.
COPY --from=builder /app/prisma ./prisma
COPY --from=builder /app/prisma.config.ts ./prisma.config.ts

COPY docker-entrypoint.sh /usr/local/bin/docker-entrypoint.sh
RUN chmod 755 /usr/local/bin/docker-entrypoint.sh

# The base image already ships an unprivileged `node` user.
USER node
EXPOSE 3000

HEALTHCHECK --interval=30s --timeout=5s --start-period=20s --retries=3 \
  CMD node -e "fetch('http://127.0.0.1:'+(process.env.PORT||3000)+'/login').then(r=>process.exit(r.status<500?0:1)).catch(()=>process.exit(1))"

ENTRYPOINT ["docker-entrypoint.sh"]
CMD ["node", "server.js"]
