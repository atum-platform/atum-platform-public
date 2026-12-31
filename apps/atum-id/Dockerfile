# Build from the assembled repository root with the coordinator's workspace lock.
FROM node:24-bookworm-slim AS deps
WORKDIR /app
RUN corepack enable
COPY package.json pnpm-workspace.yaml pnpm-lock.yaml ./
COPY apps/atum-id/package.json apps/atum-id/
RUN pnpm --filter @atum/atum-id install --frozen-lockfile --ignore-scripts

FROM deps AS build
COPY apps/atum-id/tsconfig.json apps/atum-id/
COPY apps/atum-id/src apps/atum-id/src
RUN pnpm --filter @atum/atum-id build

FROM deps AS prod
RUN CI=true pnpm --filter @atum/atum-id install --offline --prod --frozen-lockfile --ignore-scripts

FROM node:24-bookworm-slim
ENV NODE_ENV=production
WORKDIR /app/apps/atum-id
COPY --from=prod /app/node_modules /app/node_modules
COPY --from=prod /app/apps/atum-id ./
COPY --from=build /app/apps/atum-id/dist ./dist
COPY apps/atum-id/public/ ./public/
USER node
EXPOSE 8443
HEALTHCHECK --interval=30s --timeout=5s --retries=3 CMD ["node","dist/healthcheck.js"]
CMD ["node","dist/server.js"]
