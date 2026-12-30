# Atum marketplace: Mercur 2.3.5 (API only) on Medusa 2.22.7.
# Build stage: bun installs the workspace and turbo builds the Medusa server artifact (.medusa/server).
FROM node:22-bookworm-slim@sha256:43ac6c60b8f89723f746e8a92ce91abd5017e627ce1ddfe4238355d3a30b772c AS build
RUN npm install -g bun@1.3.11 >/dev/null 2>&1
WORKDIR /src
COPY . .
ARG MERCUR_BACKEND_URL
ENV NODE_ENV=production \
    MERCUR_BACKEND_URL=${MERCUR_BACKEND_URL} \
    NODE_OPTIONS=--max-old-space-size=3072 \
    TURBO_TELEMETRY_DISABLED=1
RUN bun install --no-progress --linker hoisted
RUN cd packages/api && bun run codegen
RUN bunx turbo run build --filter=@acme/api... --concurrency=1

# Runtime stage: only the built server artifact and its production dependencies.
FROM node:22-bookworm-slim@sha256:43ac6c60b8f89723f746e8a92ce91abd5017e627ce1ddfe4238355d3a30b772c AS runtime
WORKDIR /app
COPY --from=build /src/packages/api/.medusa/server/ /app/
# Medusa compiles the runner but does not copy its non-TypeScript SQL input.
COPY --from=build /src/packages/api/src/modules/atum-store/migrations/ /app/src/modules/atum-store/migrations/
RUN npm install --omit=dev --no-audit --no-fund >/dev/null 2>&1 && npm cache clean --force >/dev/null 2>&1
ENV NODE_ENV=production PORT=9000
EXPOSE 9000
CMD ["npx", "medusa", "start"]
