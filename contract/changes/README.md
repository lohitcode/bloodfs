# Contract change records

Every non-additive (or intentionally visible) change to the BloodFS public contract needs a
record here named after the BloodFS release that introduces it, e.g. `v0.4.0.md`.

Additive changes inside `0.x` are rare because the contract is frozen: new operations, flags,
JSON fields, env vars and MCP tools are always allowed in a minor without breaking anything.
Removals are not allowed before `1.0.0`.

## Template

```markdown
# Contract changes in vX.Y.Z

## Summary
One paragraph: what a user notices after upgrading.

## Changes
| Surface | Before | After | Class (additive / parity fix / deprecation / removal) |
|---|---|---|---|
| CLI `--foo` | rejected | accepted | additive |

## Migration notes
What, if anything, users must do (normally: nothing).

## Parity references
Links to S3/R2 documentation or issues that justify parity fixes.
```
