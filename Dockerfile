FROM python:3.11-slim@sha256:07d4824036af339fa1b6ef769cc99d9c10a141769538b52b3b597c84f7a7b535 AS build

# get deps we need for git & frontent build
RUN apt-get update && apt-get install -y --no-install-recommends \
    build-essential libpq-dev libxml2-dev libxslt-dev zlib1g-dev \
    libffi-dev libssl-dev git curl ca-certificates && \
    curl -fsSL https://deb.nodesource.com/setup_lts.x | bash - && \
    apt-get install -y --no-install-recommends nodejs && \
    rm -rf /var/lib/apt/lists/*

WORKDIR /home/escriptorium

RUN git clone https://gitlab.com/scripta/escriptorium.git && \
    cd escriptorium && \
    git checkout v26.10

# Install Python deps from PyPI.
# Kraken accepts torch<=2.14, Pin kombu to the celery 5.3.x line to keep dependencies happy
# and filter out passim and pyspark as we disable the default TEXT_ALIGNMENT which is disabled/unset by default.
ARG TORCH_VERSION=2.14.0
ARG TORCHVISION_VERSION=0.29.2
RUN pip install --upgrade "pip<24.1" --no-cache-dir && \
    pip install --no-cache-dir "torch==$TORCH_VERSION" "torchvision==$TORCHVISION_VERSION" \
        --index-url https://download.pytorch.org/whl/cpu && \
    grep -vE 'passim|pyspark' ./escriptorium/app/requirements.txt > /tmp/requirements.txt && \
    pip install --no-cache-dir -r /tmp/requirements.txt "kombu~=5.3.6" && \
    rm /tmp/requirements.txt && \
    pip install --no-cache-dir flower requests

# Build the frontend.
# Keep front/dist in place: Django reads front/dist/webpack-stats.json
# (WEBPACK_LOADER config) and `collectstatic` copies the bundles to
# app/static, which is what nginx serves under /static/.
RUN cd /home/escriptorium/escriptorium/front && \
    npm ci && \
    npm run production && \
    npm cache clean --force

# Record the checked-out upstream commit here, as git is not in the runtime
# image. Session archives store it for reference.
RUN mkdir -p /opt/galaxy && \
    git -C /home/escriptorium/escriptorium rev-parse HEAD > /opt/galaxy/upstream-commit

# Assemble the runtime image from the services and the built environment.
FROM python:3.11-slim@sha256:07d4824036af339fa1b6ef769cc99d9c10a141769538b52b3b597c84f7a7b535

ENV DB_NAME=escriptorium \
    DB_USER=escriptorium \
    DB_PASSWORD=escriptorium \
    DB_PORT=5432 \
    SQL_HOST=localhost \
    SQL_PORT=5432 \
    POSTGRES_DB=escriptorium \
    POSTGRES_USER=escriptorium \
    POSTGRES_PASSWORD=escriptorium \
    DEBUG=False \
    SECRET_KEY=please-change-me \
    CSRF_TRUSTED_ORIGINS=http://localhost

RUN apt-get update && apt-get install -y --no-install-recommends \
    redis postgresql postgresql-contrib \
    libvips supervisor nginx && \
    rm -rf /var/lib/apt/lists/*

# Create app user and working dir
RUN useradd -ms /bin/bash escriptorium
WORKDIR /home/escriptorium

COPY --from=build /usr/local /usr/local
COPY --from=build --chown=escriptorium:escriptorium /home/escriptorium/escriptorium /home/escriptorium/escriptorium
COPY --from=build /opt/galaxy/upstream-commit /opt/galaxy/upstream-commit

# Add supervisord config
COPY supervisord.conf /etc/supervisor/conf.d/supervisord.conf
COPY django-init.sh /django-init.sh
COPY wait-for-db.sh /wait-for-db.sh
COPY import-data.py /import-data.py
COPY export-watcher.py /export-watcher.py
COPY galaxy_runtime.py session_archive.py initialize.py run_stack.py /opt/galaxy/
# OpenBLAS, libvips and nginx start one thread or process per host CPU,
# which runs into Galaxy's pids limit (it counts threads) on large hosts.
ENV PYTHONPATH=/opt/galaxy:/home/escriptorium/escriptorium/app \
    CELERY_CONCURRENCY=2 \
    UWSGI_PROCESSES=2 \
    OPENBLAS_NUM_THREADS=1 \
    VIPS_CONCURRENCY=1

# Galaxy-facing HTTP entry point; backing services stay internal.
EXPOSE 80

# Copy entrypoint script
COPY docker-entrypoint.sh /usr/local/bin/
RUN chmod +x /usr/local/bin/docker-entrypoint.sh /wait-for-db.sh /django-init.sh

COPY nginx.conf /etc/nginx/sites-available/default
# Use one nginx worker instead of one per host CPU. we change the default main config as
# worker_processes can only be set there
RUN sed -i 's/^worker_processes auto;/worker_processes 1;/' /etc/nginx/nginx.conf
# Custom "starting up" page served on 502/503/504 while the stack initializes
COPY nginx/startup.html /usr/share/nginx/html/startup.html

# Optional auth bypass: install the auto-login middleware and hook it into
# settings.py. It only activates when DISABLE_AUTH is truthy ("true"/"1"/"yes"),
# in which case every request is logged in as the bootstrap superuser.
COPY --chown=escriptorium:escriptorium autologin.py /home/escriptorium/escriptorium/app/escriptorium/autologin.py
COPY --chown=escriptorium:escriptorium galaxy_integration.py /home/escriptorium/escriptorium/app/escriptorium/galaxy_integration.py
COPY --chown=escriptorium:escriptorium assets/galaxy-logo.png /home/escriptorium/escriptorium/app/escriptorium/static/images/galaxy-logo.png
COPY docker-settings-patch.py /tmp/docker-settings-patch.py
RUN cat /tmp/docker-settings-patch.py >> /home/escriptorium/escriptorium/app/escriptorium/settings.py && \
    rm /tmp/docker-settings-patch.py

# Collect static files once at build time so nginx serves them immediately
# this runs as escriptorium so it can write files into the app folder
RUN su escriptorium -p -c "cd /home/escriptorium/escriptorium/app && \
    python manage.py collectstatic --noinput"

# The home directory must be traversable for nginx (www-data) to serve
# /static/ from app/static — newer Debian useradd defaults to HOME_MODE 0700,
# which caused 403s on all static content.
RUN chmod 755 /home/escriptorium && \
    install -d -o escriptorium -g escriptorium /home/escriptorium/escriptorium/app/media

# Directories for Galaxy Interactive Tool integration (and standalone use):
# IMPORT_DIR holds files auto-imported at startup, EXPORT_DIR receives
# finished export archives (see import-data.py / export-watcher.py).
RUN mkdir -p /data/import /data/export /data/models /data/project /data/model-export \
    && chown escriptorium:escriptorium /data/import /data/export /data/models /data/project /data/model-export

# Default command
ENTRYPOINT ["docker-entrypoint.sh"]
CMD []
