# syntax=docker/dockerfile:1
# SPDX-License-Identifier: Apache-2.0
# SPDX-FileCopyrightText: 2026 BloodFS contributors
#
# Build and run entirely inside Docker:
#   docker build -t bloodfs-sdk-demo:java examples/sdk/java

FROM maven:3.9-eclipse-temurin-21 AS build
WORKDIR /src

COPY pom.xml ./
RUN --mount=type=cache,target=/root/.m2 \
    mvn -B -q -DskipTests dependency:go-offline

COPY src ./src
RUN --mount=type=cache,target=/root/.m2 \
    mvn -B -q -DskipTests package dependency:copy-dependencies -DoutputDirectory=target/lib

FROM eclipse-temurin:21-jre
WORKDIR /app
COPY --from=build /src/target/sdk-demo.jar /app/sdk-demo.jar
COPY --from=build /src/target/lib /app/lib

RUN useradd --system --uid 10001 --create-home demo
USER demo

ENTRYPOINT ["java", "-cp", "/app/sdk-demo.jar:/app/lib/*", "dev.bloodfs.sdkdemo.Main"]
