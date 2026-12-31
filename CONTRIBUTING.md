# Contributing to Vardek

Bug reports, ideas and pull requests are welcome. Jorge Laurel maintains the
project and decides what is merged and what ships in the official app.

## Before you write code

Open an issue first for anything larger than a small fix, so that nobody builds
something that will not be merged. New widgets do not belong here: they go to
[vardek-widgets](https://github.com/vardekapp/vardek-widgets).

Found a security problem? Do not open an issue. See [SECURITY.md](SECURITY.md).

## Build and test

[docs/BUILDING.md](docs/BUILDING.md) has the details. In short:

```sh
make run-dev                                          # the app in a window, with its own test data
make test                                             # Swift tests
node --test dashboard/src/*.test.js admin/*.test.js   # JavaScript tests
```

Run both test commands before you open a pull request. The tests that need a real
WebKit window run on your Mac but are skipped in CI, so CI alone is not enough.

## What a change needs

- **A test that fails without it**, for any change in behavior.
- **Checks where untrusted data enters.** Widget code, proxy targets, request paths
  and config files are untrusted. Put the check in the shared function that every
  caller goes through.
- **No wider allowlist or reserved name** to make one caller work.
- **No new dependency** for what a few lines or macOS itself can do.
- **No inline scripts** in the dashboard, Settings or Help. The app refuses such pages.

Read [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) before you change the daemon, the
shell, a scheme handler, the proxy or the widget runtime. It lists what must stay true.

## License of your contribution

Vardek is under the [Apache License 2.0](LICENSE). As section 5 of the license says,
what you submit is under the same license. Send only work that you have the right to
contribute.
