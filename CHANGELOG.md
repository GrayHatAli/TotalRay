# Changelog

All notable changes to TotalRay are documented here.
The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project aims to follow [Semantic Versioning](https://semver.org/).

## [Unreleased]

### Added
- GitHub Actions CI: syntax check and the pytest suite on Python 3.11 and 3.12,
  running on pushes to `main` and on pull requests.
- Issue templates for bug reports and feature requests.

## [0.1.0] - unreleased draft

First public release candidate. Highlights already in the tree:

- Self-managing sing-box gateway/proxy for any Debian-based Linux box
  (Raspberry Pi, repurposed laptop, or cloud VPS).
- Two deployment modes from one engine: LAN gateway with zero per-device
  setup, and a remote proxy with one stable SOCKS5/HTTP endpoint.
- Dual-pool subscription testing: only servers that pass a real connectivity
  test serve client traffic, with periodic re-testing and demotion grace.
- Live failover on packet drops via Clash API health monitoring.
- Automatic direct routing for Iranian destinations in gateway mode.
- Phase 5 verified live on a Raspberry Pi (November 2026).
