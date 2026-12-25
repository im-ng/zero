FROM alpine:3.25@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e
LABEL maintainer="im-ng"
LABEL description="Base image to run zero sqlite apps"
LABEL version="1.0.0"

WORKDIR /app

RUN apk add --no-cache \
    openssl \
    ca-certificates \
    tzdata

RUN mkdir -p /app/data  && chmod 777 /app/data
RUN mkdir -p /app/static  && chmod 777 /app/static

COPY /zig-out/bin/sqlite /app/sqlite

RUN mkdir /app/configs
RUN touch /app/configs/.env

RUN ls -alth /app/

EXPOSE 8080
CMD ["./sqlite"]