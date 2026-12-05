# A product's own template: another distribution, and what the server needs
# from it. Fixture only; never built by the render check.
FROM ubuntu:24.04
RUN apt-get update && apt-get install -y --no-install-recommends \
        python3 git curl ca-certificates \
    && rm -rf /var/lib/apt/lists/*
COPY --from=ghcr.io/astral-sh/uv:0.13.5 /uv /usr/local/bin/uv
ENV UV_PYTHON=/usr/bin/python3 UV_PYTHON_DOWNLOADS=never
