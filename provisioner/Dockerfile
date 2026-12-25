# Named by digest, so that a rebuild uses the same base. Renovate raises the digest.
FROM debian:bookworm-slim@sha256:8fc23199a66929a35c183c2592c022cd5a99f07fd512fc0e1b9cee4b7329fe2c

RUN apt-get update && apt-get install -y --no-install-recommends \
    curl \
    jq \
    ca-certificates \
    gnupg \
    && rm -rf /var/lib/apt/lists/*

# The archives below are checked against a checksum written here, so a version bump needs the new
# checksum in the same change, or the build fails. Take it from the vendor: `<archive URL>.sha256` for
# influx, `checksums.txt` in the GitHub release for bao.

# influx CLI — InfluxData GitHub release
# renovate: datasource=github-releases depName=influxdata/influx-cli extractVersion=^v(?<version>.*)$
ARG INFLUX_VERSION=2.8.0
ARG INFLUX_SHA256=feaa32e02c99815414574265d5471c4f2550b07aef6f8b19907d8a1af98e5d61
RUN curl -fsSLo /tmp/influx.tar.gz \
    "https://dl.influxdata.com/influxdb/releases/influxdb2-client-${INFLUX_VERSION}-linux-amd64.tar.gz" \
    && echo "${INFLUX_SHA256}  /tmp/influx.tar.gz" | sha256sum -c - \
    && tar -xzf /tmp/influx.tar.gz -C /usr/local/bin/ --strip-components=0 ./influx \
    && rm /tmp/influx.tar.gz \
    && chmod +x /usr/local/bin/influx

# bao CLI — OpenBao GitHub release
# renovate: datasource=github-releases depName=openbao/openbao extractVersion=^v(?<version>.*)$
ARG BAO_VERSION=2.6.2
ARG BAO_SHA256=8dc11cc5fca0b539a9e352727dacb4e2d304daffcf9a66e0718ac325a20d05aa
# The asset name changed between 2.5.3 and 2.6.2 -- BOTH halves of it:
#   2.5.3:  bao_2.5.3_Linux_x86_64.tar.gz
#   2.6.2:  openbao_2.6.2_linux_amd64.tar.gz
# The binary inside is still called `bao`. If a future bump 404s, check the release
# assets before assuming the version is wrong.
RUN curl -fsSLo /tmp/bao.tar.gz \
    "https://github.com/openbao/openbao/releases/download/v${BAO_VERSION}/openbao_${BAO_VERSION}_linux_amd64.tar.gz" \
    && echo "${BAO_SHA256}  /tmp/bao.tar.gz" | sha256sum -c - \
    && tar -xzf /tmp/bao.tar.gz -C /usr/local/bin/ bao \
    && rm /tmp/bao.tar.gz \
    && chmod +x /usr/local/bin/bao

# mongosh — MongoDB official deb repo
RUN curl -fsSL https://www.mongodb.org/static/pgp/server-8.0.asc \
      | gpg --dearmor > /etc/apt/trusted.gpg.d/mongodb.gpg \
    && echo "deb [ arch=amd64,arm64 ] https://repo.mongodb.org/apt/debian bookworm/mongodb-org/8.0 main" \
      > /etc/apt/sources.list.d/mongodb-org.list \
    && apt-get update \
    && apt-get install -y --no-install-recommends mongodb-mongosh \
    && rm -rf /var/lib/apt/lists/*

# A number, not a name: the kubelet cannot check a name against runAsNonRoot. The home is there because
# influx and mongosh write their configuration and logs to it; the EMQX Job writes to /tmp.
RUN useradd --uid 65532 --user-group --create-home --shell /bin/bash provisioner
ENV HOME=/home/provisioner
WORKDIR /home/provisioner
USER 65532:65532
