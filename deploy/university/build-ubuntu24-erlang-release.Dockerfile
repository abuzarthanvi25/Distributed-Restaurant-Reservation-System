# Optional local builder for an Ubuntu 24.04 (glibc 2.39) compatible GatherSeat Erlang release.
#
# WHEN TO USE THIS FILE:
#   First check the Erlang/OTP version already installed on your university VMs:
#     erl -eval 'io:format("~s~n", [erlang:system_info(otp_release)]), halt().' -noshell
#   - If the VM ALREADY has Erlang/OTP 27+ installed, you do NOT need to replace it;
#     you can compile/package directly against the installed OTP 27+ runtime.
#   - If the VM has an older Erlang (for example Ubuntu 24.04's default OTP 25.3) or lacks
#     build tools, use this Dockerfile LOCALLY (on your developer machine with Docker) to build
#     a self-contained OTP 27+ release tarball linked against Ubuntu 24.04 glibc 2.39.
#
# WHY NOT COPY FROM src/erlang/Dockerfile?
#   src/erlang/Dockerfile builds on `erlang:29` (Debian Trixie, glibc 2.41), whose ERTS binaries
#   can fail on Ubuntu 24.04 (glibc 2.39). This optional builder keeps src/erlang/Dockerfile untouched.
#
# Usage (from repository root, on a developer machine — NOT on a university VM):
#   docker build -f deploy/university/build-ubuntu24-erlang-release.Dockerfile \
#     -t gatherseat-worker-ubuntu24-builder src/erlang
#   docker create --name gs-rel-extract gatherseat-worker-ubuntu24-builder
#   docker cp gs-rel-extract:/out/gatherseat_worker-ubuntu24.tar.gz ./gatherseat_worker-ubuntu24.tar.gz
#   docker rm gs-rel-extract

FROM ubuntu:24.04 AS build

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates curl gnupg git build-essential \
      libssl3t64 libncurses6 libtinfo6 libstdc++6 libsctp1 \
 && install -d -m 0755 /usr/share/keyrings \
 && curl -1sLf "https://keys.openpgp.org/vks/v1/by-fingerprint/0A9AF2115F4687BD29803A206B73A36E6026DFCA" \
      | gpg --dearmor -o /usr/share/keyrings/com.rabbitmq.team.gpg \
 && printf '%s\n' \
      'deb [arch=amd64 signed-by=/usr/share/keyrings/com.rabbitmq.team.gpg] https://deb1.rabbitmq.com/rabbitmq-erlang/ubuntu/noble noble main' \
      'deb [arch=amd64 signed-by=/usr/share/keyrings/com.rabbitmq.team.gpg] https://deb2.rabbitmq.com/rabbitmq-erlang/ubuntu/noble noble main' \
      > /etc/apt/sources.list.d/rabbitmq-erlang.list \
 && apt-get update \
 && apt-get install -y --no-install-recommends \
      erlang-base erlang-asn1 erlang-crypto erlang-eldap erlang-ftp erlang-inets \
      erlang-mnesia erlang-os-mon erlang-parsetools erlang-public-key erlang-runtime-tools \
      erlang-snmp erlang-ssl erlang-syntax-tools erlang-tftp erlang-tools erlang-xmerl erlang-dev \
 && curl -fsSL -o /usr/local/bin/rebar3 https://s3.amazonaws.com/rebar3/rebar3 \
 && chmod +x /usr/local/bin/rebar3 \
 && rm -rf /var/lib/apt/lists/*

WORKDIR /app
COPY rebar.config rebar.lock ./
RUN rebar3 get-deps
COPY config config
COPY src src
RUN rebar3 as prod release

RUN mkdir -p /out \
 && tar -czf /out/gatherseat_worker-ubuntu24.tar.gz -C /app/_build/prod/rel/gatherseat_worker .

FROM scratch AS export
COPY --from=build /out/gatherseat_worker-ubuntu24.tar.gz /out/gatherseat_worker-ubuntu24.tar.gz
