---
name: Bug report
about: Report a bug, crash, or S3/R2 compatibility mismatch in BloodFS
title: "bug: "
labels: [bug]
assignees: ""
---

<!-- Do not report security vulnerabilities here. See SECURITY.md and use GitHub Security Advisories. -->

## Summary

<!-- What went wrong? -->

## Environment

- BloodFS version (`bloodfs version` or image tag/digest):
- Blood toolchain version if known (`blood --version`):
- Install method: binary from source / Docker / docker compose
- Profile: `s3` / `r2` / both
- Host OS / arch:
- Client used (AWS CLI version, SDK name/version, curl, ...):

## Reproduction

1.
2.
3.

Minimal request/command if available (redact secrets; default dev credentials are fine to show):

```sh
```

## Expected behavior

<!-- What S3/R2 or BloodFS documentation says should happen. Link the AWS/R2 doc if it is a parity issue. -->

## Actual behavior

<!-- Error code/XML, HTTP status, logs (`--log-format json` if possible). -->

```text

```

## Data directory / deployment notes

<!-- Ephemeral (`memory`) or persistent? Docker volume? Output of `bloodfs doctor` and `bloodfs version --json` if relevant. -->

## Checklist

- [ ] I searched existing issues.
- [ ] This is not a security report (those go through GitHub Security Advisories).
- [ ] I checked docs/COMPATIBILITY.md for known differences and unverified items.
