# syntax=docker/dockerfile:1
# SPDX-License-Identifier: Apache-2.0
# SPDX-FileCopyrightText: 2026 BloodFS contributors
#
# Build and run entirely inside Docker:
#   docker build -t bloodfs-sdk-demo:python examples/sdk/python

FROM python:3.13-slim-bookworm

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1

WORKDIR /app

COPY requirements.txt ./
RUN --mount=type=cache,target=/root/.cache/pip \
    pip install -r requirements.txt

COPY main.py ./

RUN useradd --system --uid 10001 --create-home demo
USER demo

ENTRYPOINT ["python", "/app/main.py"]
