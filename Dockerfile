# syntax=docker/dockerfile:1
# Batch image for the caseload forecast pipeline (flow.R).
# Used for local Docker runs (docker-compose.yml) and the Azure Container Apps job.
# Build: docker build -t caseload-forecast:local .

ARG R_VERSION=4.6.2
FROM rocker/r-ver:${R_VERSION}

ARG QUARTO_VERSION=1.11.9
ARG AZCOPY_VERSION=10.34.2
# Dated Posit Package Manager snapshot -> identical R package versions on every build.
# Bump deliberately; there is no renv.lock yet (see deploy/azure/README.md).
ARG CRAN_SNAPSHOT=https://p3m.dev/cran/__linux__/noble/2026-12-01

ENV LANG=en_US.UTF-8 \
    LC_ALL=en_US.UTF-8 \
    TZ=UTC \
    CRAN=${CRAN_SNAPSHOT}

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates curl libcurl4-openssl-dev libssl-dev libxml2-dev \
      libsqlite3-dev libfontconfig1-dev libharfbuzz-dev libfribidi-dev \
      libfreetype6-dev libpng-dev libjpeg-dev libtiff5-dev zlib1g-dev \
 && rm -rf /var/lib/apt/lists/*

# Quarto CLI (bundles pandoc) - pinned release
RUN curl -fsSL -o /tmp/quarto.deb \
      "https://github.com/quarto-dev/quarto-cli/releases/download/v${QUARTO_VERSION}/quarto-${QUARTO_VERSION}-linux-amd64.deb" \
 && apt-get update && apt-get install -y --no-install-recommends /tmp/quarto.deb \
 && rm -rf /tmp/quarto.deb /var/lib/apt/lists/*

# AzCopy - used only to publish outputs to Blob Storage with managed identity
RUN curl -fsSL -o /tmp/azcopy.tgz \
      "https://github.com/Azure/azure-storage-azcopy/releases/download/v${AZCOPY_VERSION}/azcopy_linux_amd64_${AZCOPY_VERSION}.tar.gz" \
 && tar -xzf /tmp/azcopy.tgz -C /tmp \
 && install -m 0755 /tmp/azcopy_linux_amd64_${AZCOPY_VERSION}/azcopy /usr/local/bin/azcopy \
 && rm -rf /tmp/azcopy*

# R packages actually used by flow.R lanes, reports, and tests
RUN install2.r --error --skipinstalled --ncpus -1 --repos "${CRAN}" \
      arrow checkmate config DBI dbplyr digest dplyr forcats forecast fs ggplot2 \
      httr2 janitor jsonlite kableExtra knitr labelled lubridate magrittr purrr \
      quarto readr rlang rmarkdown RSQLite scales stringr testit testthat tibble \
      tidyr tidyverse tseries withr yaml zoo \
 && rm -rf /tmp/downloaded_packages

RUN useradd --create-home --uid 10001 --shell /usr/sbin/nologin pipeline
WORKDIR /app
COPY --chown=pipeline:pipeline . /app
RUN chmod 0755 /app/deploy/docker/entrypoint.sh \
 && mkdir -p /app/data-private /app/out \
 && chown -R pipeline:pipeline /app/data-private /app/out

USER pipeline
# No default profile on purpose: the entrypoint refuses to start without R_CONFIG_ACTIVE.
ENTRYPOINT ["/app/deploy/docker/entrypoint.sh"]
