FROM node:22-alpine AS base
WORKDIR /app
COPY package.json package-lock.json ./

# 개발: 소스는 compose 에서 bind mount
FROM base AS dev
RUN npm ci
CMD ["npm", "run", "dev"]

# 빌드: tsc 로 dist/ 생성
FROM base AS build
RUN npm ci
COPY tsconfig.json ./
COPY src ./src
RUN npm run build

# 운영: 런타임 의존성 + dist 만 포함
FROM base AS prod
ENV NODE_ENV=production
RUN npm ci --omit=dev && npm cache clean --force
COPY --from=build /app/dist ./dist
USER node
CMD ["node", "dist/index.js"]
