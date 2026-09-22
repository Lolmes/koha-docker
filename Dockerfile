# Base image is parameterized so we can build for different Debian/Ubuntu
# suites (e.g. bookworm, trixie). Koha packages are published per suite.
ARG BASE_IMAGE=debian:bookworm
FROM ${BASE_IMAGE}

ARG KOHA_COMMON_DEB_URL
# Koha release component in the APT repository. Maintained versions:
#   26.05 (stable), 25.11 (oldstable), 25.05, 24.11
ARG KOHA_VERSION=26.05
ARG PKG_URL=https://debian.koha-community.org/koha

LABEL maintainer="tomascohen@theke.io"

# Base OS/runtime packages.
#
# NOTE: We install Koha via the `koha-core` metapackage (see below) instead of
# `koha-common`. `koha-core` is the docker-oriented package: it ships Koha plus
# all Perl dependencies and the koha-* admin scripts, but deliberately excludes
# the bundled third-party services (rabbitmq-server, memcached, apache2,
# idzebra-2.0, mariadb-server). That drops RabbitMQ entirely (the background
# jobs worker falls back to the DB/polling queue) and lets us install only what
# we need.
#
# Because koha-core no longer pulls them in, install the services this image
# runs itself: apache2 (+ mpm-itk) for the reverse proxy, and idzebra-2.0 + yaz
# for the Zebra search backend. memcached, MariaDB and Elasticsearch run as
# their own stock-image services.
#
# This single image is reused by every compose service; each runs one
# foreground process selected by KOHA_SERVICE (see scripts/run.sh).
RUN    apt-get update \
    && apt-get install -y --no-install-recommends \
            apache2 \
            libapache2-mpm-itk \
            idzebra-2.0 \
            yaz \
            apt-transport-https \
            ca-certificates \
            curl \
            gnupg2 \
            locales \
    && rm -rf /var/cache/apt/archives/* \
    && rm -rf /var/lib/apt/lists/*

# We need a locale set
RUN    echo "en_US.UTF-8 UTF-8" >> /etc/locale.gen \
    && locale-gen \
    && /usr/sbin/update-locale LANG=en_US.UTF-8

RUN if [ "${PKG_URL}" = "https://debian.koha-community.org/koha" ]; then \
        mkdir -p --mode=0755 /etc/apt/keyrings ; \
        curl -fsSL https://debian.koha-community.org/koha/gpg.asc \
             -o /etc/apt/keyrings/koha.asc; \
        echo "deb [signed-by=/etc/apt/keyrings/koha.asc] ${PKG_URL} ${KOHA_VERSION} main" | tee /etc/apt/sources.list.d/koha.list \
    ; else \
        echo "deb ${PKG_URL} ${KOHA_VERSION} main" | tee /etc/apt/sources.list.d/koha.list \
    ; fi

# Stage any locally-provided packages. The CI extracts the pinned per-release
# koha-debs tarball (koha-core + koha-l10n) into ./debs; a committed .keep keeps
# the directory present so this COPY also works for plain local builds with no
# extra debs. See the install step below for how it is used.
COPY debs /debs/

# Install Koha (koha-core metapackage; see note above)
RUN echo ${KOHA_COMMON_DEB_URL}
RUN if [ -z "${KOHA_COMMON_DEB_URL}" ]; then \
        if ls /debs/*.deb >/dev/null 2>&1; then \
            echo "[INFO] === Installing from debs/" ; \
            ls /debs ; \
            echo "[INFO] === ^^^ ===" ; \
            apt-get update \
              && apt-get install -y \
                $(ls /debs/*.deb | grep -Ev '/(koha-common|koha-full)_') \
        ; else \
            echo "[INFO] === Installing from the Debian repo" ; \
            apt-get update \
              && apt-get install -y koha-core \
        ; fi \
    ; else \
        echo "[INFO] === Installing from the Debian repo and overwriting with ${KOHA_COMMON_DEB_URL}" ; \
        apt-get update \
         && apt-get install -y koha-core \
         && curl -fsSL -o /tmp/koha-core.deb "${KOHA_COMMON_DEB_URL}" \
         && dpkg -i /tmp/koha-core.deb \
         && rm -f /tmp/koha-core.deb \
    ; fi \
      && rm -rf /var/cache/apt/archives/* \
      && rm -rf /var/lib/apt/lists/*

RUN a2enmod rewrite \
            headers \
            proxy_http \
            cgi \
    && a2dissite 000-default \
    && echo "Listen 8081\nListen 8080" > /etc/apache2/ports.conf

# Adjust apache configuration files
RUN sed -e "s/unix.*\/\/localhost/http\:\/\/koha\:5000/g" /etc/koha/apache-shared-intranet-plack.conf > /etc/koha/apache-shared-intranet-plack.conf.new \
    && sed -e "s/unix.*\/\/localhost/http\:\/\/koha\:5000/g" /etc/koha/apache-shared-opac-plack.conf  > /etc/koha/apache-shared-opac-plack.conf.new \
    && mv /etc/koha/apache-shared-intranet-plack.conf.new /etc/koha/apache-shared-intranet-plack.conf \
    && mv /etc/koha/apache-shared-opac-plack.conf.new /etc/koha/apache-shared-opac-plack.conf

RUN mkdir /docker

COPY scripts/entrypoint.sh /docker/entrypoint.sh
COPY scripts/run.sh        /docker/run.sh

COPY templates /docker/templates

WORKDIR /docker

EXPOSE 8080 8081

ENTRYPOINT ["/docker/entrypoint.sh"]

CMD [ "/docker/run.sh" ]
