# Pulsepond iOS SDK

> [!IMPORTANT]
> This repository is being archived and receives no further releases. Android and
> iOS now share the reviewed delivery core in
> [`Pulsepond/mobile-sdk`](https://github.com/Pulsepond/mobile-sdk). Apple
> applications consume the checksummed XCFramework attached to mobile SDK releases;
> its public API and durable delivery model intentionally differ from this
> pre-release Swift package.

`Pulsepond` is the privacy-first Swift client for sending explicit product
events from iOS applications to a self-hosted Pulsepond Worker.

Version `0.1` supports iOS 15 and newer. It has no runtime dependencies and
does not include automatic capture, advertising identifiers, device
fingerprinting, user profiles, or a persistent event queue.

## Install

Add `https://github.com/Pulsepond/ios-sdk` as a Swift Package dependency and
select the `Pulsepond` library product. Stable applications should depend on an
exact tagged release or an intentional compatible version range.

## Configure

Create one actor-backed client for a Pulsepond iOS source. Creation is async so
opt-in identity persistence never reads from disk on the caller's executor:

```swift
import Pulsepond

let analytics = try await PulsepondClient.create(
    config: PulsepondConfig(
        endpoint: URL(string: "https://events.example.com/v1/batch")!,
        writeKey: "ppw_v1_...",
        environment: "production",
        appVersion: "1.4.0",
        release: "ios@1.4.0"
    )
)

let eventID = try await analytics.track(
    "view_work",
    properties: ["work_id": .string("work_123")]
)
```

`track` returns the event UUIDv7 or `nil` when the bounded in-memory queue is
full. Invalid names or properties throw `PulsepondValidationError` before the
event is enqueued.

Call `await analytics.flush()` when the application needs an immediate delivery
attempt. Call `await analytics.shutdown()` from an application-owned teardown
path; it makes one final bounded delivery attempt and permanently closes the
client. The SDK deliberately does not observe UIKit or SwiftUI lifecycle events.

## Identity persistence

The default random installation and session IDs live only in memory. Persistent
random IDs require an explicit namespace:

```swift
persistence: .deviceStorage(namespace: "museum_ios")
```

Only random installation/session UUIDs and the last session activity time are
stored under Application Support. The directory is excluded from backup and the
file uses atomic writes plus iOS data protection. Pending event payloads are
never persisted. A session rotates after 30 minutes of inactivity; `reset()`
discards unsent events and rotates both IDs. Storage failures fall back to
memory and emit one redacted `storageUnavailable` diagnostic.

Persistent random identifiers and the word "anonymous" are not compliance
guarantees. Application owners remain responsible for disclosure, consent,
event design, and regional requirements.

## Event and delivery contract

- The SDK emits the closed Pulsepond v1 envelope with `platform: "ios"`.
- Event and property names are ASCII slugs. Properties are flat, limited to 32
  values, and accept only null, booleans, JavaScript-safe integers, or trimmed
  printable ASCII strings up to 256 characters.
- Requests go only to the configured exact `/v1/batch` URL. Redirects are not
  followed. Only `Authorization` and `Content-Type` are explicitly added.
- Batches are bounded by 100 events and 60,000 serialized UTF-8 bytes.
- Network failures, timeouts, `408`, `429`, and `5xx` receive five bounded
  retries with full jitter. `Retry-After` is honored up to 30 seconds.
- Multi-event `413` responses split the batch without changing IDs. A
  single-event `413` is terminal.
- Unsent events older than 23 hours are dropped before batching by default.

`202 Accepted` means the Worker accepted a batch into its Queue, not that it is
already visible in D1. Delivery is asynchronous and best-effort. Ambiguous
network failures can produce duplicates; do not rely on strict ordering or
exactly-once delivery.

Use a dedicated iOS Source with `origin_mode: "forbidden"`. Its publishable
write key grants ingestion only and must never grant reads or administration.
Server-side allowlists, rate limits, rotation, and revocation remain required.

## Privacy

The SDK does not read or send URLs, screen names, cookies, advertising ID,
vendor ID, device model, locale, user identity, search text, feedback bodies,
or request bodies. Normal HTTP metadata still reaches the collector and must
not be copied into analytics events.

The package includes an Apple privacy manifest declaring the random installation
identifier and explicit product/usage events for analytics, with no tracking,
tracking domains, or required-reason API access. Applications must still declare
their own complete data use based on the event properties they choose to send.

Diagnostics contain only a stable code, retryability, an optional HTTP status,
and a dropped-event count. They never contain credentials or event data.

## Development

Use Swift 6 on macOS:

```sh
swift test --parallel
swift build -c release -Xswiftc -warnings-as-errors
```

Pull requests and pushes to `main` run both gates using a read-only GitHub token.
A stable GitHub Release tag such as `v0.1.0` reruns the same validation. Swift
Package Manager installs the reviewed source directly from the tagged commit.
