FROM node:22-alpine AS builder

WORKDIR /app

COPY package.json package-lock.json ./
RUN npm ci --no-audit --no-fund

COPY . .

# Empty = same-origin API calls (/api/...), routed by the Gateway in EKS
# and by nginx in docker-compose.
ARG VITE_API_URL=""
ENV VITE_API_URL=$VITE_API_URL

RUN npm run build

# nginx-unprivileged runs as UID 101 and keeps its pid and temp files in /tmp.
# This matches the chart: runAsUser 101, read-only root filesystem, /tmp emptyDir.
FROM nginxinc/nginx-unprivileged:alpine

USER root
RUN apk upgrade --no-cache

COPY --from=builder /app/dist /usr/share/nginx/html
COPY nginx.conf /etc/nginx/conf.d/default.conf

USER 101

EXPOSE 8080

CMD ["nginx", "-g", "daemon off;"]
