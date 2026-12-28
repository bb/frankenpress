# =============================================================================
# FrankenPress - Optimized WordPress Docker Image
# =============================================================================
# This Dockerfile creates a production-ready WordPress container using:
# - FrankenPHP: A modern PHP application server written in Go
# - Caddy: An automatic HTTPS server with integrated reverse proxy
# - WordPress: The world's most popular CMS
#
# The image is optimized for:
# - Size: PHP extensions are compiled in a build stage; the final image is
#   Debian slim plus only the libraries those binaries need (no compiler)
# - Layer ordering based on change frequency (faster rebuilds)
# - Security (runs as non-root user)
# - Performance (OPcache, APCu, object cache extensions)
#
# Build targets:
# - standard (default): WordPress on FrankenPHP
# - vips-ffi: standard + libvips/FFI and the VIPS image editor plugin
# - weasyprint: standard + WeasyPrint for HTML-to-PDF (e.g. CiviCRM)
#
# There is deliberately no "# syntax=docker/dockerfile:1" line: BuildKit's
# built-in Dockerfile frontend supports everything used here (RUN --mount,
# COPY --chmod, ADD --checksum), and the directive would pull the frontend
# image from Docker Hub on every build, counting against its rate limit.
# =============================================================================

# -----------------------------------------------------------------------------
# Base Images
# -----------------------------------------------------------------------------
# Every base image is pinned to a digest, so a build always uses exactly the
# images recorded here, and a replaced tag upstream can't change it silently.
# Dependabot (.github/dependabot.yml) opens a pull request when a tag points
# at a new digest or a newer version tag appears; CI tests it before merging.
# The tags below also select the versions: WordPress 7.2.0, FrankenPHP 1.x
# with PHP 8.5 on Debian 13 (Trixie).
#
# Releases fetched from GitHub for the vips-ffi variant: libvips (built from
# source) and the vips-image-editor-ffi WordPress plugin, each pinned with the
# SHA-256 GitHub records for its release asset. Bump a version together with
# its checksum; the weekly .github/workflows/pecl-updates.yml run opens an issue
# when a new release appears. Vulnerability scanners don't see libvips itself,
# because no Debian package provides it, so don't leave that issue waiting.
ARG VIPS_VERSION=8.19.0
ARG VIPS_SHA256=a2eb91459bd12bbe25c5a76e186efb410f56291bec4b8939a40f80228c153464
ARG VIPS_EDITOR_VERSION=3.1.0
ARG VIPS_EDITOR_SHA256=4fbfa7b1b17e8c1b618e767a9dc6308051ed0de2ab08dada6c220480e14d7771

# -----------------------------------------------------------------------------
# Stage 1: WordPress Source Files
# -----------------------------------------------------------------------------
# Pull WordPress core files from the official WordPress Docker image
# This stage is used only to extract files, not run WordPress
FROM wordpress:7.2.0@sha256:02ef7e6591ddaf2d34d17412c4b2119a49097a125739e59ff4cac4c7866e47e8 AS wp

# -----------------------------------------------------------------------------
# Stage 2: PHP Build
# -----------------------------------------------------------------------------
# Compiles the PHP extensions on the official FrankenPHP image, which is
# rebuilt for every PHP release and ships the Vulcain and Brotli Caddy modules,
# the file watcher library and install-php-extensions. It also carries a full
# compiler toolchain (~250 MB), which is why only its /usr/local is copied
# into the final image.
# Tag format: {FRANKENPHP_MAJOR}-php{VERSION}-{DEBIAN_CODENAME} (multi-arch)
# See: https://hub.docker.com/r/dunglas/frankenphp
FROM dunglas/frankenphp:1-php8.5-trixie@sha256:844173728f930a0d5ce86a2b75255b32966b57842f2a302c63fa2c13db687ffb AS php-build

# bash with pipefail, so a library without a Debian package fails the build
SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# PHP extensions installed via install-php-extensions:
# - bcmath: Arbitrary precision mathematics (WooCommerce, etc.)
# - exif: Image metadata extraction
# - gd: Image manipulation library
# - intl: Internationalization support
# - mysqli: MySQL database driver
# - pdo_mysql: MySQL driver for PDO (CiviCRM, plugins that use PDO)
# - zip: Archive handling
# - imagick: Advanced image processing (alternative to GD)
# - memcached: Object caching backend
# - apcu: In-memory user cache
# - redis: Object caching and sessions
# - igbinary/msgpack: Efficient serialization for caching
# - ffi: only enabled in the vips-ffi image (its .ini is removed here)
#
# OPcache is not installed here: it is built into PHP 8.5 and always present.
#
# The PECL extensions are pinned (name-version), so a rebuild doesn't pick up
# an untested release; the bundled ones come with PHP itself. The weekly
# .github/workflows/pecl-updates.yml run opens an issue when PECL has a
# different version. igbinary is pinned to a release candidate on purpose:
# 3.2.16 doesn't compile on PHP 8.5, and 3.2.17RC1 is the release that adds
# PHP 8.5 support (PECL lists it as stable).
#
# Afterwards, every shared library the PHP and FrankenPHP binaries link
# against is mapped to its Debian package, so the final stage can install
# exactly those (written to /runtime-packages.txt), and files only needed for
# linking are dropped from /usr/local. Libraries are looked up by their
# resolved /usr path first: for Debian's t64 packages the /lib path only
# shows up as a "diversion by <package>" line, which is parsed as well.
#
# See: https://github.com/mlocati/docker-php-extension-installer
RUN install-php-extensions \
        bcmath \
        exif \
        gd \
        intl \
        mysqli \
        pdo_mysql \
        zip \
        imagick-3.8.1 \
        memcached-3.4.0 \
        apcu-5.2.0 \
        redis-6.4.0 \
        igbinary-3.2.17RC1 \
        msgpack-3.0.1 \
        ffi \
    && rm -f "$PHP_INI_DIR/conf.d/docker-php-ext-ffi.ini" \
    && find /usr/local -type f \( -name '*.so' -o -name '*.so.*' -o -perm -u+x \) -print0 \
        | { xargs -0 ldd 2>/dev/null || true; } \
        | awk '$2 == "=>" && $3 ~ /^\// { print $3 }' \
        | grep -v '^/usr/local/' \
        | sort -u \
        | while read -r lib; do \
            dpkg -S "$(realpath "$lib")" 2>/dev/null || dpkg -S "$lib" 2>/dev/null || { echo "no package owns $lib" >&2; exit 1; }; \
        done \
        | sed -E 's/^diversion by ([^ ]+) (from|to): .*/\1:/' \
        | cut -d: -f1 \
        | sort -u > /runtime-packages.txt \
    && echo "Runtime packages:" && cat /runtime-packages.txt \
    && rm -rf /usr/local/lib/libwatcher-c.a \
        /usr/local/php/man

# -----------------------------------------------------------------------------
# Stage 3: Standard FrankenPress Image
# -----------------------------------------------------------------------------
# Must be the same Debian release as the php-build stage above
FROM debian:13-slim@sha256:faa19aad47c2bab02ff384beff2e98af8a452d6a089015a639b502e123d48979 AS standard

# -----------------------------------------------------------------------------
# Metadata Labels
# -----------------------------------------------------------------------------
# OCI-compliant image labels for container registries and tooling. CI adds
# revision, version and creation date, plus frankenpress.*.version labels with
# the PHP, FrankenPHP, Caddy and WordPress versions read from the built image.
# See: https://github.com/opencontainers/image-spec/blob/main/annotations.md
LABEL org.opencontainers.image.title=FrankenPress \
      org.opencontainers.image.description="Optimized WordPress containers to run everywhere. Built with FrankenPHP & Caddy." \
      org.opencontainers.image.source=https://github.com/bb/frankenpress \
      org.opencontainers.image.authors=https://github.com/bb \
      org.opencontainers.image.licenses=MIT

# -----------------------------------------------------------------------------
# Environment Variables
# -----------------------------------------------------------------------------
# PHP_INI_DIR, XDG_* and GODEBUG mirror the FrankenPHP image this is built from.
# FORCE_HTTPS: Set to 1 to force HTTPS in WordPress (sets $_SERVER['HTTPS'])
# PAGER: Default pager for terminal sessions (useful for WP-CLI)
ENV PHP_INI_DIR=/usr/local/etc/php \
    XDG_CONFIG_HOME=/config \
    XDG_DATA_HOME=/data \
    GODEBUG=cgocheck=0 \
    PHPIZE_DEPS="autoconf dpkg-dev file g++ gcc libc-dev make pkg-config re2c" \
    FORCE_HTTPS=0 \
    PAGER=more

# -----------------------------------------------------------------------------
# System Dependencies
# -----------------------------------------------------------------------------
# - ca-certificates: SSL/TLS certificate validation
# - curl: HTTP client for WP-CLI and the healthcheck
# - mariadb-client-core, plus mariadb-dump and mariadb-import: the MariaDB
#   client for `wp db` (cli, query, import, export) and for database dumps.
#   The two tools are copied out of mariadb-client, whose other tools need
#   Perl (~120 MB); libpcre2-posix3 is the one library they need on top.
#   They come from the same source package and version as
#   mariadb-client-core (the build checks it), so its security updates and
#   the CVEs Trivy reports for it cover them too.
# - msmtp: SMTP client behind /usr/sbin/sendmail, so PHP's mail() and
#   WordPress can send through a relay configured with MSMTP_* variables
# - xz-utils: unpacks the PHP source when install-php-extensions is used in
#   images built on top of this one
# - ghostscript: lets Imagick render thumbnails of uploaded PDFs. Build with
#   --build-arg WITH_GHOSTSCRIPT=0 to leave it out (~50 MB, and no PDF parsing
#   at all) if you don't need PDF thumbnails.
# - the runtime libraries of PHP, FrankenPHP and the extensions, as found in
#   the build stage. Recommended packages are skipped, which also keeps out
#   ImageMagick's extra coders (OpenEXR, DjVu, WMF, ...).
# - libheif plugins: AVIF encoding (aomenc) and AVIF/HEIC decoding (dav1d,
#   libde265) for Imagick. libheif only recommends them, so the library
#   list above doesn't pull them in.
# The packages of the Debian base image are as old as its digest, so they are
# upgraded too. That happens in the same step as the install: upgrading in a
# later one would leave the copied mariadb-dump and mariadb-import behind.
# CI passes a new APT_REFRESH for every build, which keeps this layer, and with
# it the apt layers of the variants, from coming out of the build cache.
ARG APT_REFRESH=
ARG WITH_GHOSTSCRIPT=1
ARG DEBIAN_FRONTEND=noninteractive
RUN --mount=type=bind,from=php-build,source=/runtime-packages.txt,target=/mnt/runtime-packages.txt \
    apt-get update && apt-get upgrade -y --with-new-pkgs --no-install-recommends \
    && apt-get install -y --no-install-recommends \
        ca-certificates \
        curl \
        libheif-plugin-aomenc \
        libheif-plugin-dav1d \
        libheif-plugin-libde265 \
        libpcre2-posix3 \
        mariadb-client-core \
        msmtp \
        xz-utils \
        $( [ "$WITH_GHOSTSCRIPT" = 1 ] && echo ghostscript ) \
        $(cat /mnt/runtime-packages.txt) \
    && cd /tmp && apt-get download mariadb-client \
    && [ "$(dpkg-deb -f mariadb-client_*.deb Version)" = "$(dpkg-query -W -f '${Version}' mariadb-client-core)" ] \
    && dpkg-deb --fsys-tarfile mariadb-client_*.deb \
        | tar -x -C / ./usr/bin/mariadb-dump ./usr/bin/mysqldump ./usr/bin/mariadb-import \
    && ! ldd /usr/bin/mariadb-dump /usr/bin/mariadb-import | grep 'not found' \
    && cd / \
    && rm -rf /var/lib/apt/lists/* \
        /tmp/* \
        /var/tmp/* \
        /usr/share/doc/* \
        /usr/share/man/*

# PHP, FrankenPHP (whose binary keeps its cap_net_bind_service capability, so
# it can bind ports 80/443 as a non-root user), the extensions and their
# configuration
COPY --from=php-build /usr/local /usr/local
# PHP source, headers (in /usr/local) and PHPIZE_DEPS keep install-php-extensions
# working in images built on top of this one: it installs the compiler for the
# build and removes it again, e.g. FROM bock/frankenpress / USER root /
# RUN install-php-extensions xdebug
COPY --from=php-build /usr/src/php.tar.xz /usr/src/php.tar.xz.asc /usr/src/
# Fail the build if any binary or extension still misses a library
RUN ldconfig \
    && missing=$(find /usr/local -type f \( -name '*.so' -o -name '*.so.*' -o -perm -u+x \) -exec ldd {} + 2>/dev/null | grep 'not found' | sort -u) \
    && { [ -z "$missing" ] || { echo "Missing runtime libraries:" >&2; echo "$missing" >&2; exit 1; }; } \
    && mkdir -p /etc/caddy /data/caddy /config/caddy /var/www/html

# -----------------------------------------------------------------------------
# PHP Configuration
# -----------------------------------------------------------------------------
# Consolidated into a single layer to reduce image size.
#
# 1. Base PHP.ini: Start with production-recommended settings
# 2. OpCache settings: Configure bytecode caching for performance
#    - memory_consumption: 256MB for caching compiled scripts
#    - interned_strings_buffer: 16MB for string interning
#    - max_accelerated_files: Cache up to 20000 files (core alone has ~1500;
#      WooCommerce and page builders add thousands more)
#    - revalidate_freq: Check for changes every 2 seconds
#    See: https://www.php.net/manual/en/opcache.configuration.php
#
# 3. Error logging: Production-safe error handling
#    - Errors logged to stderr for container log aggregation
#    - Display errors disabled for security
#    - Comprehensive error reporting enabled
#    See: https://github.com/docker-library/wordpress/issues/420
#
# 4. Security: Hide PHP version from HTTP headers
RUN cp $PHP_INI_DIR/php.ini-production $PHP_INI_DIR/php.ini \
    && { \
        echo 'opcache.memory_consumption=256'; \
        echo 'opcache.interned_strings_buffer=16'; \
        echo 'opcache.max_accelerated_files=20000'; \
        echo 'opcache.revalidate_freq=2'; \
    } > $PHP_INI_DIR/conf.d/opcache-recommended.ini \
    && { \
        echo 'error_reporting = E_ERROR | E_WARNING | E_PARSE | E_CORE_ERROR | E_CORE_WARNING | E_COMPILE_ERROR | E_COMPILE_WARNING | E_RECOVERABLE_ERROR'; \
        echo 'display_errors = Off'; \
        echo 'display_startup_errors = Off'; \
        echo 'log_errors = On'; \
        echo 'error_log = /dev/stderr'; \
        echo 'ignore_repeated_errors = On'; \
        echo 'ignore_repeated_source = Off'; \
        echo 'html_errors = Off'; \
    } > $PHP_INI_DIR/conf.d/error-logging.ini \
    && echo 'expose_php = Off' > $PHP_INI_DIR/conf.d/expose_php.ini

# -----------------------------------------------------------------------------
# WP-CLI Installation
# -----------------------------------------------------------------------------
# WordPress Command Line Interface for managing WordPress from the terminal.
# Useful for plugin/theme management, database operations, and automation.
# Pinned to a release and verified against its published SHA-512; update both
# together from https://github.com/wp-cli/wp-cli/releases
# See: https://wp-cli.org/
ARG WP_CLI_VERSION=3.0.1
ARG WP_CLI_SHA512=1483f4d6e463633adf961044b8dee3d231e74a5b44351cc37705ae42d48314262bd8f026218347211fab8b515d270f678d9665b97359de90c050403c70b6b66d
RUN curl -fsSL -o /usr/local/bin/wp \
        "https://github.com/wp-cli/wp-cli/releases/download/v${WP_CLI_VERSION}/wp-cli-${WP_CLI_VERSION}.phar" \
    && echo "${WP_CLI_SHA512}  /usr/local/bin/wp" | sha512sum -c - \
    && chmod +x /usr/local/bin/wp

# -----------------------------------------------------------------------------
# User and Permissions Setup
# -----------------------------------------------------------------------------
# Configure the container to run as a non-root user for security.
# The user is created before the WordPress files are copied so they can be
# copied with the right owner; a recursive chown afterwards would duplicate
# all of WordPress into another layer.
#
# Steps:
# 1. Create user if it doesn't exist (default: www-data)
# 2. Set ownership of the Caddy and web root directories
#
# NOTE: On some platforms (e.g., AWS ECS), volume mounts are owned by root.
# Start the container as root with FIX_OWNERSHIP=1 to repair ownership at
# startup and then drop to USER_NAME (see frankenpress-entrypoint.sh).
ARG USER_NAME=www-data
ENV FRANKENPRESS_USER=${USER_NAME}

RUN if id "${USER_NAME}" >/dev/null 2>&1; then \
        echo "User ${USER_NAME} already exists"; \
    else \
        useradd -m ${USER_NAME}; \
    fi \
    && chown -R ${USER_NAME}:${USER_NAME} /data/caddy \
        /config/caddy \
        /var/www/html

# -----------------------------------------------------------------------------
# WordPress Core Files
# -----------------------------------------------------------------------------
# Copy WordPress core files from the official WordPress image.
# This includes:
# - /usr/src/wordpress: WordPress core files (copied to /var/www/html on start)
# - docker-entrypoint.sh: WordPress initialization script
#
# PHP configuration is deliberately NOT copied: the WordPress image is built
# against a different PHP version, and its docker-php-ext-*.ini loaders break
# extensions here (e.g. OPcache is built into PHP 8.5 and can't be loaded).
COPY --from=wp --chown=${USER_NAME}:${USER_NAME} /usr/src/wordpress /usr/src/wordpress
COPY --from=wp --chown=${USER_NAME}:${USER_NAME} /usr/local/bin/docker-entrypoint.sh /usr/local/bin/
COPY --chmod=755 frankenpress-entrypoint.sh /usr/local/bin/frankenpress-entrypoint.sh
# sendmail -> msmtp, configured from MSMTP_* at send time (PHP's default
# sendmail_path is "/usr/sbin/sendmail -t -i")
COPY --chmod=755 frankenpress-sendmail.sh /usr/sbin/sendmail
# MariaDB client tools without TLS certificate verification, as WordPress
# connects, so `wp db` works with MySQL and MariaDB before 11.4 (see the script)
COPY --chmod=755 frankenpress-mariadb.sh /usr/local/share/frankenpress/mariadb.sh
RUN for t in mariadb mysql mariadb-dump mysqldump mariadb-check mariadb-import; do \
        ln -s /usr/local/share/frankenpress/mariadb.sh /usr/local/bin/$t; \
    done
# Keeps a fresh core volume from copying bundled plugins and themes into an
# existing site's wp-content (sourced by docker-entrypoint.sh, see below)
COPY frankenpress-bundled.sh /usr/local/share/frankenpress/bundled.sh
# WP-Cron runner, started by the entrypoint (CRON, on by default)
COPY --chmod=755 frankenpress-cron.sh /usr/local/share/frankenpress/cron.sh
COPY frankenpress-cron.php /usr/local/share/frankenpress/cron.php

# -----------------------------------------------------------------------------
# WordPress and Entrypoint Customization
# -----------------------------------------------------------------------------
# Modify the WordPress Docker entrypoint to work with FrankenPHP instead of PHP-FPM.
# Also inject WordPress configuration for new sites:
# - FS_METHOD=direct: Direct filesystem access (no FTP needed)
# - set_time_limit(300): Allow long-running operations (imports, updates, etc.)
# HTTPS detection and the DISALLOW_FILE_EDIT/DISABLE_WP_CRON switches live in
# frankenpress-prepend.php instead, so they also reach existing sites, whose
# wp-config.php the entrypoint never rewrites.
# Before the core copy, the entrypoint sources frankenpress-bundled.sh, which
# leaves out the bundled plugins and themes for an existing wp-content.
# The upstream wording changes over time, so each patch is checked and an
# expression that no longer matches fails the build instead of leaving
# WordPress uncopied.
RUN sed -i \
        -e 's/\[ "${1-}" = '\''php-fpm'\'' \]/\[\[ "${1-}" == frankenphp* \]\]/g' \
        -e 's/php-fpm/frankenphp/g' \
        -e 's#^\(\t*\)tar "${sourceTarArgs\[@\]}" \. | tar "${targetTarArgs\[@\]}"$#\1. /usr/local/share/frankenpress/bundled.sh\n&#' \
        /usr/local/bin/docker-entrypoint.sh \
    && grep -qF '[[ "${1-}" == frankenphp* ]]' /usr/local/bin/docker-entrypoint.sh \
    && grep -A1 -F '. /usr/local/share/frankenpress/bundled.sh' /usr/local/bin/docker-entrypoint.sh \
        | grep -qF 'tar "${sourceTarArgs[@]}" . | tar "${targetTarArgs[@]}"' \
    && sed -i 's/<?php/<?php define( "FS_METHOD", "direct" ); set_time_limit(300); /g' /usr/src/wordpress/wp-config-docker.php \
    && grep -qF 'define( "FS_METHOD", "direct" )' /usr/src/wordpress/wp-config-docker.php

# -----------------------------------------------------------------------------
# Custom Configuration Files
# -----------------------------------------------------------------------------
# These files are copied last as they're most likely to change during development.
# Placing them here maximizes Docker build cache efficiency.
#
# - php.ini: WordPress-specific PHP settings (upload size, execution time, etc.)
# - Caddyfile: Caddy web server configuration (routing, headers, compression)
# - imagemagick-policy.xml: limits Imagick to the formats WordPress needs
# - wp-cli.yml: points WP-CLI at the site, so `wp` works from any directory
# - healthz.php: served only on 127.0.0.1:2080 for the HEALTHCHECK below
# - prepend.php: runtime settings loaded before every request (php.ini)
COPY php.ini $PHP_INI_DIR/conf.d/wp.ini
# PHP_INI from the environment lands here (see frankenpress-entrypoint.sh);
# the zz- prefix makes PHP read it last. Owned by the web user, as the
# entrypoint runs as that user.
RUN install -o ${USER_NAME} -g ${USER_NAME} -m 644 /dev/null $PHP_INI_DIR/conf.d/zz-frankenpress-env.ini
COPY Caddyfile /etc/caddy/Caddyfile
COPY imagemagick-policy.xml /etc/ImageMagick-7/policy.xml
COPY wp-cli.yml /usr/local/etc/wp-cli.yml
COPY frankenpress-prepend.php /usr/local/share/frankenpress/prepend.php
ENV WP_CLI_CONFIG_PATH=/usr/local/etc/wp-cli.yml
RUN mkdir -p /usr/local/share/frankenpress/health \
    && echo '<?php echo "ok";' > /usr/local/share/frankenpress/health/healthz.php

# Healthy when Caddy answers and PHP executes. Deliberately independent of the
# database, so a database outage doesn't make orchestrators restart the
# container.
HEALTHCHECK --interval=30s --timeout=5s --start-period=30s --retries=3 \
    CMD curl -fsS http://127.0.0.1:2080/healthz.php || exit 1

# -----------------------------------------------------------------------------
# Container Runtime Configuration
# -----------------------------------------------------------------------------
EXPOSE 80 443 443/udp

# Define persistent volume mount point for WordPress files
VOLUME /var/www/html

# Set working directory for all subsequent commands and container shell access
WORKDIR /var/www/html

# Switch to non-root user (all subsequent commands run as this user)
USER $USER_NAME

# -----------------------------------------------------------------------------
# Entrypoint and Command
# -----------------------------------------------------------------------------
# Entrypoint: optional ownership repair (FIX_OWNERSHIP=1 when started as
# root), then the WordPress initialization script (copies core files, sets up db)
# Command: Start FrankenPHP server with Caddy configuration
#
# The WordPress entrypoint handles:
# - Copying WordPress core files to /var/www/html if not present
# - Generating wp-config.php from environment variables
# - Database connection and installation
#
# To override the command (e.g., for debugging):
# docker run -it frankenpress bash
ENTRYPOINT ["/usr/local/bin/frankenpress-entrypoint.sh"]
CMD ["frankenphp", "run", "--config", "/etc/caddy/Caddyfile"]

# -----------------------------------------------------------------------------
# Stage 4: VIPS/FFI Variant
# -----------------------------------------------------------------------------
# Adds libvips (with HEIF/AVIF support), enables the FFI extension built in
# the php-build stage, and installs the vips-image-editor-ffi plugin so
# WordPress uses libvips for image processing.
# Build with: docker build --target vips-ffi .
# The libvips and plugin versions are pinned at the top of this file.
#
# libvips is built from source with only the formats the plugin writes for
# WordPress: JPEG, PNG, GIF, WebP and HEIF/AVIF. JPEG XL is left out as well:
# libvips marks both its JPEG XL loader and saver untrusted, so with
# VIPS_BLOCK_UNTRUSTED (below) they couldn't be used anyway, and WordPress
# doesn't produce JPEG XL. Debian's libvips42t64 also links
# OpenEXR, FITS, MATLAB/HDF5, CFITSIO, OpenSlide, librsvg, Poppler and
# ImageMagick, none of which WordPress needs, and which brought most of the
# VIPS image's extra CVEs. Every optional feature is disabled unless listed
# here (--auto-features=disabled).
#
# As in the php-build stage, the libraries libvips links against are then
# mapped to their Debian packages (/vips-runtime-packages.txt), so the variant
# installs exactly those and no -dev packages or compiler.
# Must be the same Debian release as the standard stage.
FROM debian:13-slim@sha256:faa19aad47c2bab02ff384beff2e98af8a452d6a089015a639b502e123d48979 AS vips-build
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
ARG VIPS_VERSION
ARG VIPS_SHA256
ARG DEBIAN_FRONTEND=noninteractive
ADD --checksum=sha256:${VIPS_SHA256} \
    https://github.com/libvips/libvips/releases/download/v${VIPS_VERSION}/vips-${VIPS_VERSION}.tar.xz \
    /tmp/vips.tar.xz
RUN apt-get update && apt-get install -y --no-install-recommends \
        g++ \
        gcc \
        meson \
        ninja-build \
        pkg-config \
        xz-utils \
        libcgif-dev \
        libexif-dev \
        libexpat1-dev \
        libglib2.0-dev \
        libheif-dev \
        libhwy-dev \
        libimagequant-dev \
        libjpeg62-turbo-dev \
        liblcms2-dev \
        libspng-dev \
        libwebp-dev \
        zlib1g-dev \
    && mkdir /usr/src/vips \
    && tar -xJf /tmp/vips.tar.xz -C /usr/src/vips --strip-components=1 \
    && cd /usr/src/vips \
    && meson setup build \
        --prefix=/usr/local \
        --libdir=lib \
        --buildtype=release \
        --auto-features=disabled \
        -Ddeprecated=false \
        -Dexamples=false \
        -Dman=false \
        -Dpo=false \
        -Dtests=false \
        -Dtools=false \
        -Dcplusplus=false \
        -Dmodules=disabled \
        -Dintrospection=disabled \
        -Danalyze=false \
        -Dppm=false \
        -Dqoi=false \
        -Dradiance=false \
        -Dnsgif=true \
        -Dcgif=enabled \
        -Dexif=enabled \
        -Dheif=enabled \
        -Dhighway=enabled \
        -Dimagequant=enabled \
        -Djpeg=enabled \
        -Dlcms=enabled \
        -Dspng=enabled \
        -Dwebp=enabled \
        -Dzlib=enabled \
    && meson compile -C build \
    && meson install -C build \
    && strip --strip-unneeded /usr/local/lib/libvips.so.*.* \
    && ldd /usr/local/lib/libvips.so.42 \
        | awk '$2 == "=>" && $3 ~ /^\// { print $3 }' \
        | sort -u \
        | while read -r lib; do \
            dpkg -S "$(realpath "$lib")" 2>/dev/null || dpkg -S "$lib" 2>/dev/null || { echo "no package owns $lib" >&2; exit 1; }; \
        done \
        | sed -E 's/^diversion by ([^ ]+) (from|to): .*/\1:/' \
        | cut -d: -f1 \
        | sort -u > /vips-runtime-packages.txt \
    && echo "libvips runtime packages:" && cat /vips-runtime-packages.txt

FROM standard AS vips-ffi

ARG USER_NAME=www-data
ARG VIPS_VERSION
ARG VIPS_EDITOR_VERSION
ARG VIPS_EDITOR_SHA256
ARG DEBIAN_FRONTEND=noninteractive

# Only let libvips use its fuzzed, well-audited loaders. This blocks its
# Poppler (PDF), librsvg (SVG) and ImageMagick loaders, which libvips would
# otherwise pick by sniffing file contents, bypassing imagemagick-policy.xml
# for PDF and SVG. WordPress still renders PDF thumbnails via Imagick.
# The source build above leaves most of those loaders out anyway; this keeps
# the rest (CSV, matrix, ...) blocked too.
# See: https://www.libvips.org/API/current/func.block_untrusted_set.html
ENV VIPS_BLOCK_UNTRUSTED=1

USER root

# libvips's runtime libraries, as found in the vips-build stage, plus the
# libheif AV1 plugins (AVIF), which libheif loads at runtime and only
# recommends. libvips goes to /usr/local/lib, which is on the linker path, so
# php-vips finds libvips.so.42 by name.
RUN --mount=type=bind,from=vips-build,source=/vips-runtime-packages.txt,target=/mnt/vips-runtime-packages.txt \
    apt-get update && apt-get install -y --no-install-recommends \
        libheif-plugin-aomdec \
        libheif-plugin-aomenc \
        $(cat /mnt/vips-runtime-packages.txt) \
    && rm -rf /var/cache/apt/archives \
        /var/lib/apt/lists/*
COPY --from=vips-build /usr/local/lib/libvips.so.42* /usr/local/lib/
RUN ldconfig

# Pinned plugin release, verified against the SHA-256 GitHub records for the
# asset. Added after libvips, so a plugin bump doesn't redo the layers above.
# Unpacked with PHP's zip extension so the image doesn't need unzip.
ADD --checksum=sha256:${VIPS_EDITOR_SHA256} \
    https://github.com/notglossy/vips-image-editor-ffi/releases/download/v${VIPS_EDITOR_VERSION}/vips-image-editor-ffi-${VIPS_EDITOR_VERSION}.zip \
    /tmp/vips-image-editor-ffi.zip
RUN php -r '$z = new ZipArchive(); $z->open("/tmp/vips-image-editor-ffi.zip") === true && $z->extractTo("/usr/src/wordpress/wp-content/plugins/") || exit(1);' \
    && rm -f /tmp/vips-image-editor-ffi.zip \
    && chown -R ${USER_NAME}:${USER_NAME} /usr/src/wordpress/wp-content/plugins \
    && echo 'zend.max_allowed_stack_size=-1' >> $PHP_INI_DIR/conf.d/stack-size.ini \
    && { \
        echo 'extension=ffi'; \
        echo 'ffi.enable=true'; \
    } > $PHP_INI_DIR/conf.d/docker-php-ext-ffi.ini

USER $USER_NAME

# Check through the plugin's own php-vips, as the web user and with
# VIPS_BLOCK_UNTRUSTED set, that libvips is the pinned version and that every
# format WordPress uses encodes and decodes again (AVIF via heifsave with AV1,
# as the plugin does it).
RUN php -r ' \
    require "/usr/src/wordpress/wp-content/plugins/vips-image-editor-ffi/vendor/autoload.php"; \
    $v = Jcupitt\Vips\Config::version(); echo "libvips $v\n"; \
    if ($v !== getenv("VIPS_VERSION")) { fwrite(STDERR, "expected libvips " . getenv("VIPS_VERSION") . "\n"); exit(1); } \
    $im = Jcupitt\Vips\Image::black(64, 64, ["bands" => 3]); \
    foreach ([".jpg", ".png", ".gif", ".webp"] as $s) { \
        $b = $im->writeToBuffer($s); Jcupitt\Vips\Image::newFromBuffer($b)->avg(); echo "$s ok\n"; \
    } \
    $b = $im->heifsave_buffer(["compression" => "av1"]); Jcupitt\Vips\Image::newFromBuffer($b)->avg(); echo "avif ok\n";'

# -----------------------------------------------------------------------------
# Stage 5: WeasyPrint Variant
# -----------------------------------------------------------------------------
# Adds WeasyPrint, which renders HTML to PDF (CiviCRM uses it for letters and
# invoices), with Pango and a set of fonts; the standard image has no fonts.
# WeasyPrint comes from PyPI, not Debian: trixie's 62.3 is open to
# CVE-2025-68616, CVE-2026-49452, CVE-2026-55073 and GHSA-r543-q48m-4c9j.
# weasyprint/requirements.txt pins it and all its dependencies with hashes
# (uv pip compile, see the file header); Dependabot keeps it current.
# Build with: docker build --target weasyprint .
FROM ghcr.io/astral-sh/uv:0.14.0@sha256:63f073253f2826c7776cfd6072c08003422c4ada0ed87c7edc734ad2358f2c7f AS uv

# Installs into /opt/weasyprint on Debian's python3, so the venv works
# unchanged in the variant below. Wheels only: the image has no compiler, and
# a missing wheel should fail the build rather than fall back to a source build.
FROM standard AS weasyprint-build
USER root
RUN apt-get update && apt-get install -y --no-install-recommends python3 \
    && rm -rf /var/lib/apt/lists/*
RUN --mount=type=bind,from=uv,source=/uv,target=/usr/local/bin/uv \
    --mount=type=bind,source=weasyprint/requirements.txt,target=/tmp/requirements.txt \
    export UV_PYTHON_DOWNLOADS=never UV_NO_CACHE=1 \
    && uv venv --python /usr/bin/python3 /opt/weasyprint \
    && uv pip install --python /opt/weasyprint/bin/python --require-hashes --only-binary :all: \
        -r /tmp/requirements.txt

FROM standard AS weasyprint

ARG USER_NAME=www-data

# fontconfig wants a writable per-user cache, and the web user's home isn't
ENV XDG_CACHE_HOME=/tmp/.cache

USER root

# - python3: runs WeasyPrint (same Debian package as in weasyprint-build)
# - Pango and HarfBuzz: WeasyPrint's text layout, loaded at runtime
# - fonts: Noto for broad script coverage, DejaVu and FreeFont as the usual
#   sans/serif/mono fallbacks
RUN apt-get update && apt-get install -y --no-install-recommends \
        python3 \
        libpango-1.0-0 \
        libpangoft2-1.0-0 \
        libharfbuzz-subset0 \
        fonts-noto-core \
        fonts-dejavu-core \
        fonts-freefont-ttf \
    && fc-cache -f \
    && rm -rf /var/cache/apt/archives \
        /var/lib/apt/lists/*

COPY --from=weasyprint-build /opt/weasyprint /opt/weasyprint
RUN ln -s /opt/weasyprint/bin/weasyprint /usr/local/bin/weasyprint

USER $USER_NAME

# -----------------------------------------------------------------------------
# Default Target
# -----------------------------------------------------------------------------
# Keep the standard image as the default when no --target is given.
FROM standard
