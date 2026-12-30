# LiteLLM proxy 1.102.2, pinned by the digest of the multi-arch v1.102.2 index
# (2026-10-05; cosign-verified against BerriAI's key at commit 0112e53). 1.102.2 is
# 1.102.1 plus the fix for GHSA-7hp6-4w63-5g45 and nothing else. Never a floating
# tag: PyPI releases 1.82.7 and 1.82.8 were backdoored in March 2026. Update by
# digest, deliberately, after review.
FROM ghcr.io/berriai/litellm@sha256:5970a1a871d84a52bfae97bd723ab0dcfe3d8ee5614037bc9f951e9f5faa8263 AS runtime
LABEL atum.payment-authority-p2="atum.payment-authority/1"
# The image (Wolfi, LiteLLM 1.102.2) ships psycopg 3.3 but neither pip nor the
# connection pool: bootstrap pip only to add the pure-Python pool, then remove it.
RUN python -m ensurepip >/dev/null \
 && python -m pip install --no-cache-dir --disable-pip-version-check "psycopg-pool>=3.2,<4" "cryptography>=46,<47" \
 && python -m pip uninstall -y pip >/dev/null
COPY config.yaml atum-models.yaml managed-media-policy.json /app/atum/
COPY atum_gateway /app/atum/atum_gateway
ENV PYTHONPATH=/app/atum \
    ATUM_MODELS_FILE=/app/atum/atum-models.yaml
CMD ["--config", "/app/atum/config.yaml", "--port", "4000", "--num_workers", "1"]

FROM runtime AS test
RUN python -m ensurepip >/dev/null \
 && python -m pip install --no-cache-dir --disable-pip-version-check "pytest>=8,<9" "pytest-asyncio>=0.24,<2"
COPY tests /app/atum/tests
RUN cd /app/atum && python -m pytest -q -p no:cacheprovider tests
