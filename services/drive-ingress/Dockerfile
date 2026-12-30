FROM node:24.14.0-alpine3.22

WORKDIR /app
COPY src ./src
USER node
EXPOSE 8080
CMD ["node", "--experimental-strip-types", "src/main.ts"]
