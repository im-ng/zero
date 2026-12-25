FROM alpine:3.24@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf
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