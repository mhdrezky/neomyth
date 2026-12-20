# Neomyth web (Astro, static) served by Caddy on :80. Built by .github/workflows/deploy.yml with
# the context web/. PUBLIC_SITE_URL is baked in at build time (canonical links, sitemap,
# robots.txt). PUBLIC_API_BASE_URL is not set: there is no API in production.
FROM node:22-alpine AS build
WORKDIR /src
COPY package.json package-lock.json ./
RUN npm ci --no-audit --no-fund
COPY . .
ARG PUBLIC_SITE_URL=https://neomyth.tybozen.com
ENV PUBLIC_SITE_URL=$PUBLIC_SITE_URL
# public/robots.txt names the local dev URL for the sitemap; the image gets the real one.
RUN npm run build \
  && sed -i "s|http://localhost:4321|${PUBLIC_SITE_URL}|g" dist/robots.txt

FROM caddy:2.11.9-alpine
LABEL org.opencontainers.image.source=https://github.com/mhdrezky/neomyth
COPY Caddyfile /etc/caddy/Caddyfile
COPY --from=build /src/dist /srv
# docker compose up --wait (scripts/deploy.sh) waits for this.
HEALTHCHECK --interval=10s --timeout=3s --start-period=5s --retries=6 \
  CMD wget -qO /dev/null http://127.0.0.1/ || exit 1
