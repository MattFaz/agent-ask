# The agent-ask server alone, for a NAS or any always-on host. Put your own TLS reverse proxy in front of it.
FROM python:3.15-slim
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
COPY --from=ghcr.io/astral-sh/uv:0.13 /uv /bin/uv
COPY server/ask_server.py /app/ask_server.py
RUN uv export --quiet --script /app/ask_server.py --no-hashes | uv pip install --system --no-cache -r - \
    && useradd --uid 1000 --create-home agent-ask && mkdir /data && chown agent-ask /data
USER agent-ask
ENV AGENT_ASK_DB=/data/asks.db PYTHONUNBUFFERED=1
VOLUME /data
EXPOSE 7317
CMD ["python", "/app/ask_server.py"]
