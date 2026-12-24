# AGENTS.md — Mihomo Subscription Manager

## Strict Access & Privacy Rules

- **NEVER** read, list, search (`grep`/`rg`), or inspect `out_keys` or `out_keys/*`.
- **NEVER** read, list, search, or inspect `/etc/mihomo/*`.
- **NEVER** read real user VPN keys or tokens in `data/*` (except the test fixture `data/Vasya`) without an explicit request from the user.
- **NEVER** commit secrets, real server IP addresses, user tokens, `data/`, `public/`, `out_keys`, or `CDN/` to Git.

## Project Quick Reference

- **Architecture:**
  - `src/build.js` — pure JS generator for Mihomo master configs (`public/configs/<TOKEN>`) and proxy providers (`public/providers/<TOKEN>_{ru,foreign}.yaml`).
  - `src/parsers.js` — protocol/share-link/AmneziaWG/WireGuard parsers.
  - `my-rules.yaml` — custom top-priority routing overrides (`RULE-SET,my-rules,📋 My Rules`), served from public repo `chm0d755/mihomo-rules` (`main`); local copy kept temporarily until `subscription-manager` is made private.
  - `my-rules-direct.yaml` — custom top-priority `DIRECT` overrides (`RULE-SET,my-rules-direct,DIRECT`), including `.ua` and extra geo/IP detectors, served from public repo `chm0d755/mihomo-rules` (`main`); local copy kept temporarily until `subscription-manager` is made private.
  - `templates/sub.html` — static subscription landing page template copied to `public/sub.html`.
- **Commands:**
  - `npm test` — runs `node --check` on `src/build.js` and `src/parsers.js`, `tests/test_parsers.js`, and `tests/test_build_output.js`. Must pass before every commit.
  - `buildvpn test` (`node src/build.js test`) — rebuilds config **only** for `TEST_USER` (default `Me`) for live testing without touching other users.
  - `buildvpn` (`node src/build.js`) — rebuilds configs for all users.
- **Documentation:**
  - See [PROJECT_KNOWLEDGE.md](PROJECT_KNOWLEDGE.md), [SESSION_NOTES.md](SESSION_NOTES.md), [FUTURE_PLANS.md](FUTURE_PLANS.md), and [TODO.md](TODO.md).
