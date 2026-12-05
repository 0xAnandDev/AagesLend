FROM node:22-alpine
WORKDIR /app/monitor
COPY monitor/package.json monitor/package-lock.json* ./
RUN npm ci --omit=optional || npm install
COPY monitor/ ./
COPY deployments/ ../deployments/
ENV NODE_ENV=production
EXPOSE 8787
HEALTHCHECK --interval=30s --timeout=5s CMD wget -qO- http://127.0.0.1:${HEALTH_PORT:-8787}/health || exit 1
USER node
CMD ["npx", "tsx", "src/index.ts"]
