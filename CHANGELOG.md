# Changelog

All notable changes to the Crystal SDK. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/)
and the version follows [Semantic Versioning](https://semver.org/).

## [1.0.2] - 2026-12-31

### Security

- Security fixes. Please update to 1.0.2.

## [1.0.1] - 2026-12-30

### Changed

- The README's first bulk example waits for the job, saves the results and stops with an error when the job did not
  complete. Only the version number changes in the code.

## [1.0.0] - 2026-12-30

### Added

- The first version: validate, credits, usage, status, bulk jobs and webhook verification and signing, with the
  API's vocabulary and `EU_BASE_URL`. Bulk jobs are created from a list, text, bytes, a `Path` or an `IO`; get,
  start, cancel and wait work on them, and results come whole, as a stream, by range or as a download with resume.
- Its own small HTTP/1.1 client on the standard library's sockets and OpenSSL (the peer and host name verified;
  redirects never followed; a fresh connection per request, so the HTTP layer never sends a request twice):
  Crystal's standard library only.
- `bulk.create` sends an `Idempotency-Key`, the same on every attempt of one call, so a list sent again after a lost
  answer makes one job and is charged once. It is retried after a network failure or a timeout, and after a `409` with
  `Retry-After` (the first upload is still being stored). `idempotency_key` sets your own key, for a program that may
  run twice.

