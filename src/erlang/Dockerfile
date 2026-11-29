# GatherSeat Erlang worker. Build context: src/erlang
#   docker build -t gatherseat-worker src/erlang                  (runtime image, the default target)
#   docker build --target test src/erlang                         (compile + run the eunit tests)

FROM erlang:29 AS build
WORKDIR /app
COPY rebar.config rebar.lock ./
RUN rebar3 get-deps
COPY config config
COPY src src
RUN rebar3 compile

FROM build AS test
COPY test test
RUN rebar3 eunit

FROM build AS release
RUN rebar3 as prod release

FROM debian:trixie-slim AS runtime
RUN apt-get update \
 && apt-get install -y --no-install-recommends libssl3t64 libtinfo6 libncurses6 libstdc++6 libsctp1 ca-certificates \
 && rm -rf /var/lib/apt/lists/* \
 && useradd --system --create-home gatherseat
WORKDIR /app
COPY --from=release /app/_build/prod/rel/gatherseat_worker ./
USER gatherseat
EXPOSE 8090
ENTRYPOINT ["/app/bin/gatherseat_worker"]
CMD ["foreground"]
