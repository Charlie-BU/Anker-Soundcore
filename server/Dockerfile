FROM oven/bun:1-alpine
RUN apk add --no-cache ffmpeg
WORKDIR /app
COPY package.json bun.lock ./
RUN bun install --frozen-lockfile --production
COPY index.ts ./
EXPOSE 3000
CMD ["bun", "run", "index.ts"]
