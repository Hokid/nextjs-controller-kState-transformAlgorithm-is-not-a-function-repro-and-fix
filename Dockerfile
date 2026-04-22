# Mirrors a typical Next.js production runtime. Base image is controllable
# so the same Dockerfile can build both the "broken" stack (node:jod-alpine
# = Node 22.22.2) and the "candidate fix" stack (node:24-alpine). Build
# context must be `nextjs-app/` (handled by run.sh).
#
#   docker build --build-arg NODE_IMAGE=node:24-alpine -f Dockerfile ...
#
# Layout:
#   deps    → install dependencies only
#   builder → copy source, run `next build` in standalone mode
#   runner  → production image, runs server.js on port 3000

ARG NODE_IMAGE=node:jod-alpine

FROM ${NODE_IMAGE} AS deps
RUN apk add --no-cache libc6-compat
WORKDIR /app
COPY package.json ./
# package-lock is not required — deps are few and versions are pinned.
RUN npm install --no-audit --no-fund

FROM ${NODE_IMAGE} AS builder
WORKDIR /app
ENV NEXT_TELEMETRY_DISABLED=1
COPY --from=deps /app/node_modules ./node_modules
COPY . .
RUN npm run build

FROM ${NODE_IMAGE} AS runner
WORKDIR /app
ENV NODE_ENV=production
ENV HOSTNAME=0.0.0.0
ENV PORT=3000
COPY --from=builder /app/.next/standalone ./
# `output: 'standalone'` doesn't copy the static-chunk folder on its own.
COPY --from=builder /app/.next/static ./.next/static
EXPOSE 3000
CMD ["node", "server.js"]
