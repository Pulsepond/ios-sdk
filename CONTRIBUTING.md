# Contributing

Open an issue before changing the public event contract or privacy defaults.
Keep the SDK explicit, dependency-free, and compatible with iOS 15 or newer.

Before opening a pull request, run:

```sh
swift test --parallel
swift build -c release -Xswiftc -warnings-as-errors
```

Tests must cover validation, queue bounds, retry behavior, identity lifecycle,
and the exact serialized contract affected by a change. Never add fixtures with
real credentials, URLs containing secrets, or personal data.
