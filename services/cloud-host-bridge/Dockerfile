FROM python:3.12-slim AS cloudflared-fetch
ARG TARGETARCH
USER root
# Official release asset digests from github.com/cloudflare/cloudflared/releases/tag/2026.11.0.
RUN case "$TARGETARCH" in \
      amd64) digest=51f7c68b57ed7269164075d7e789efce5b59355982f06392deeb037d982a51fd ;; \
      arm64) digest=abe54a006acf9faf2d19ee9d953cb0d0804e92f59c5382a162e57b84d086f56f ;; \
      *) exit 1 ;; esac && \
    python -c 'import sys, urllib.request; urllib.request.urlretrieve(sys.argv[1], "/usr/local/bin/cloudflared")' \
      "https://github.com/cloudflare/cloudflared/releases/download/2026.11.0/cloudflared-linux-$TARGETARCH" && \
    echo "$digest  /usr/local/bin/cloudflared" | sha256sum -c - && \
    chmod 0755 /usr/local/bin/cloudflared

FROM python:3.12-slim
LABEL atum.payment-authority-p2="atum.payment-authority/1"
USER root
RUN apt-get update && \
    apt-get install -y --no-install-recommends openssh-client && \
    rm -rf /var/lib/apt/lists/* && \
    if ! grep -Eq '^[^:]*:[^:]*:10000:' /etc/passwd; then \
      echo 'atum-bridge:x:10000:10000:Atum bridge:/tmp:/bin/sh' >> /etc/passwd; \
    fi
# Pin exact runtime dependencies (no ~1.5 GB LiteLLM image). Keep psycopg binary
# extension and driver in sync and check the exact API used by the session pool.
RUN python -m pip install --no-cache-dir --disable-pip-version-check --only-binary=:all: \
      "fastapi==0.115.12" \
      "uvicorn==0.34.2" \
      "httpx[http2]==0.28.1" \
      "psycopg[binary]==3.3.10" \
      "psycopg-pool==3.3.4" \
 && python -c 'import inspect, fastapi, uvicorn, httpx, h2, psycopg, psycopg_binary; from psycopg.errors import _WaitTimeout; from psycopg_pool import ConnectionPool; inspect.signature(psycopg.Connection.wait).bind(None, None, interval=0.1, timeout=10)' \
 && python -m pip uninstall -y pip >/dev/null
ENV HOME=/tmp
COPY --from=cloudflared-fetch /usr/local/bin/cloudflared /usr/local/bin/cloudflared
COPY . /app/cloud-host-bridge
WORKDIR /app/cloud-host-bridge
USER 10000:10000
ENTRYPOINT ["python"]
CMD ["main.py"]
