# syntax=docker/dockerfile:1
#
# Generic sample image.
#
# The security gate happens on the `pip install` step below. It reads its
# index from a BuildKit secret named `pipconf` (a pip config file). In CI,
# scripts/docker-build.sh creates that secret pointing at the curated JFrog
# repo, so every package is evaluated by Curation and a blocked package fails
# this build.
#
# There is no fallback index: if the secret is not provided, the build fails.
# The secret is mounted only for this one RUN step; it is not written to any
# image layer, and no credentials are passed as build args.

# Base image is pulled from ECR Public (not Docker Hub) so the build does not
# depend on an external/uncontrolled registry.
FROM public.ecr.aws/docker/library/python:3.11-slim

WORKDIR /app

COPY requirements.txt .

# Upgrade pip and install ALL app dependencies through the index named in the
# `pipconf` secret. `required=true` makes a missing secret a build error.
RUN --mount=type=secret,id=pipconf,required=true \
    PIP_CONFIG_FILE=/run/secrets/pipconf \
      pip install --no-cache-dir --upgrade pip && \
    PIP_CONFIG_FILE=/run/secrets/pipconf \
      pip install --no-cache-dir -r requirements.txt

COPY app.py .

EXPOSE 8080
CMD ["python", "app.py"]
