# Rill Xray Agent PID1 qualification image.
# systemd is the real init (PID 1); the frozen canonical payload (with the
# best-effort RillML prebuilt runtime install) is installed inside and the
# pid1-rillml suite runs against it. All qualification is Docker-only.
ARG BASE=debian:12
FROM ${BASE}
ENV container=docker
# Ubuntu's security pocket publishes an index before the pool is complete, so a
# single apt run can 404 on the python3.12 revision the base image pins.
RUN set -eux; \
    for attempt in 1 2 3; do \
      apt-get update; \
      if apt-get install -y --no-install-recommends \
           -o Acquire::Retries=3 \
           systemd systemd-sysv bash jq curl python3 ca-certificates psmisc \
           gettext-base iproute2 net-tools procps openssl unzip; then \
        break; \
      fi; \
      if [ "$attempt" = 3 ]; then exit 1; fi; \
      sleep 10; \
    done; \
    rm -rf /var/lib/apt/lists/*
STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
