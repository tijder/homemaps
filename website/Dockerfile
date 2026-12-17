# The documentation site: Docusaurus, built once, served by nginx. release.yml
# builds it with the App Store screenshots copied into static/img/screenshots/
# first and VERSION set to the release; workflow.yml builds `:main` with the
# screenshots of its own run and no version.
FROM node:26.15.0-alpine AS build
WORKDIR /site
COPY package.json package-lock.json ./
RUN npm ci --no-audit --no-fund
COPY . .
# The release version goes into the download links; empty = latest release.
ARG VERSION=""
ENV VERSION=$VERSION
RUN npm run build

FROM docker.io/nginx/nginx-unprivileged:1.31.11-alpine
# The base image is only rebuilt now and then; see docker/web/Dockerfile for
# why its Alpine packages are upgraded here. apk needs root for that only.
USER root
RUN apk upgrade --no-cache
USER 101
LABEL org.opencontainers.image.source="https://github.com/tijder/homemaps"
COPY nginx/default.conf.template /etc/nginx/templates/default.conf.template
COPY --from=build /site/build /usr/share/nginx/html
# Only this variable gets substituted in the template: nginx's own $variables
# must stay as they are.
ENV NGINX_ENVSUBST_FILTER="^SITE_URL$"
# The absolute address of the site, without a trailing slash. Empty = derived
# from the request (Host and X-Forwarded-Proto).
ENV SITE_URL=""
EXPOSE 8080
