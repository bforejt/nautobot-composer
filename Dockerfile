# NAUTOBOT_VERSION is supplied at build time by docker-compose.yml's
# x-nautobot-build anchor, which sources it from .env (created by
# setup.sh).  No default here on purpose — building outside Compose
# without --build-arg fails fast on the FROM line rather than silently
# producing a broken image.
ARG NAUTOBOT_VERSION
FROM networktocode/nautobot:${NAUTOBOT_VERSION}

# Switch to root for package installation and file operations.
USER root

# Install any additional OS-level dependencies needed by Apps.
# Uncomment and add packages as required by specific Apps:
# RUN apt-get update && apt-get install -y --no-install-recommends \
#     libxml2-dev \
#     libxslt-dev \
#  && rm -rf /var/lib/apt/lists/*

# Lock nautobot core to the version shipped in the base image.  Without this
# constraint, pip may upgrade nautobot when installing Apps whose dependencies
# pull in a newer major version (e.g. 3.x Apps installed into a 2.x image).
# NOTE: The base image installs nautobot from a local wheel, so pip freeze
# shows "nautobot @ file://..." instead of "nautobot==x.y.z".  We use
# pip show to get the clean version number.
#
# Abort the build if we fail to capture a version — an empty or malformed
# constraints file would silently allow pip to upgrade nautobot core,
# which is exactly what this step exists to prevent.
RUN set -e; \
    NAUTOBOT_CORE_VERSION="$(pip show nautobot | sed -n 's/^Version: //p')"; \
    if [ -z "$NAUTOBOT_CORE_VERSION" ]; then \
        echo "ERROR: Could not determine installed nautobot version." >&2; \
        echo "  'pip show nautobot' returned no Version field." >&2; \
        exit 1; \
    fi; \
    echo "nautobot==${NAUTOBOT_CORE_VERSION}" > /tmp/constraints.txt; \
    echo "Pinned nautobot core: ${NAUTOBOT_CORE_VERSION}"

# Install Nautobot Apps and additional Python dependencies.
# The requirements.txt file lists pip packages (one per line) to install
# into the Nautobot container image.  The constraints file above ensures
# pip cannot silently upgrade nautobot core.
# NAUTOBOT_APPS (from .env) names the optional apps to add: each is a
# "#@<name> <pip requirement>" line in that file.
ARG NAUTOBOT_APPS=""
COPY requirements.txt /tmp/requirements.txt
RUN set -ef; \
    : > /tmp/optional.txt; \
    for app in $(echo "$NAUTOBOT_APPS" | tr ',' ' '); do \
        case "$app" in \
            *[!a-z0-9-]*) line="" ;; \
            *) line="$(sed -n "s/^#@${app} //p" /tmp/requirements.txt)" ;; \
        esac; \
        if [ -z "$line" ]; then \
            echo "ERROR: NAUTOBOT_APPS (.env) names '${app}', which is not an optional app for this Nautobot version." >&2; \
            echo "  Known: $(sed -n 's/^#@\([a-z0-9-]*\) .*/\1/p' /tmp/requirements.txt | sort -u | tr '\n' ' ')" >&2; \
            exit 1; \
        fi; \
        echo "$line" >> /tmp/optional.txt; \
    done; \
    if grep -qvE '^\s*(#|$)' /tmp/requirements.txt /tmp/optional.txt; then \
        pip install --no-cache-dir -c /tmp/constraints.txt -r /tmp/requirements.txt -r /tmp/optional.txt; \
    fi; \
    rm /tmp/requirements.txt /tmp/optional.txt /tmp/constraints.txt

# Copy the Nautobot configuration file into the image as a fallback.
# docker-compose.yml bind-mounts the project copy over this path at runtime
# so config edits only require a service restart, not a full rebuild.  The
# COPY keeps the image self-contained in case the bind mount is removed
# (e.g. for shipping a standalone production image).
COPY nautobot_config.py /opt/nautobot/nautobot_config.py
RUN chown nautobot:nautobot /opt/nautobot/nautobot_config.py

# Pre-create volume mount points with correct ownership.
# When Docker mounts a named volume onto an empty directory, it copies the
# directory's ownership and contents from the image into the volume.  By
# creating these directories as nautobot:nautobot here, new named volumes
# will inherit the right permissions automatically.
RUN mkdir -p \
        /opt/nautobot/media/devicetype-images \
        /opt/nautobot/media/image-attachments \
        /opt/nautobot/git \
        /opt/nautobot/jobs \
    && chown -R nautobot:nautobot \
        /opt/nautobot/media \
        /opt/nautobot/git \
        /opt/nautobot/jobs

# Drop back to the nautobot user for runtime.
USER nautobot
