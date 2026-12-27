# Test environment, built and used by tests/run.sh.
# BASE decides the OpenSSL version: Debian 12 has 3.0, Debian 13 has 3.5. Both format
# certificate subjects differently.
ARG BASE=debian:13.8-slim
FROM smallstep/step-cli:0.31.1 AS step
FROM ${BASE}

RUN apt-get update \
 && apt-get install -y --no-install-recommends bats gnupg openssl procps rsync sudo util-linux \
 && rm -rf /var/lib/apt/lists/* \
 && useradd --create-home --uid 1000 tester \
 && echo 'tester ALL=(ALL) NOPASSWD: ALL' > /etc/sudoers.d/tester

COPY --from=step /usr/local/bin/step /usr/bin/step
