FROM docker.io/library/elixir:1.20-alpine
WORKDIR /workspace
COPY lib/norn/workspace.ex container/worker.exs /opt/norn/
ENTRYPOINT ["elixir", "--erl", "+S 2:2", "-r", "/opt/norn/workspace.ex", "/opt/norn/worker.exs"]
