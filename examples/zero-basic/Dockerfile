FROM debian:trixie-slim@sha256:faa19aad47c2bab02ff384beff2e98af8a452d6a089015a639b502e123d48979
LABEL maintainer="im-ng"
LABEL description="Base image to run zero framework apps"
LABEL version="1.0.0"

# Copy the Alpine DuckDB library that zero needs for compilation.
COPY /libs/duckdb.h /usr/local/lib/duckdb.h
COPY /libs/libduckdb.so /usr/local/lib/libduckdb.so
# COPY ../../libs/libduckdb-alpine.so /usr/local/lib/libduckdb.so.1.5

WORKDIR /app

RUN apt update
RUN apt install librdkafka-dev curl -y

RUN mkdir -p /app/data  && chmod 777 /app/data
RUN mkdir -p /app/static  && chmod 777 /app/static

COPY /data /app/data
COPY /static /app/static
COPY /zig-out/bin/basic /app/basic

RUN mkdir /app/configs
RUN touch /app/configs/.env

RUN ls -alth /app/
RUN ls -alth /usr/local/lib/
RUN pwd 

EXPOSE 8080
CMD ["./basic"]