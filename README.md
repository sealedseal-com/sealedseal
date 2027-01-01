# SealedSeal

<img src="assets/brand/app-icon.svg" alt="SealedSeal app icon: the head of a seal on a turquoise background" width="160">

An encrypted vault for sensitive and private files on iPhone, iPad and Mac. The vault syncs across one user's devices through iCloud (CloudKit) and is encrypted inside the app, so its content is invisible to Apple, to the network and to anyone with access to the disk.

Website: <https://sealedseal.com>

## Documentation

| Document | Contents |
| --- | --- |
| [docs/specification.md](docs/specification.md) | Specification: technology, security, sync, features, locking, UX |
| [docs/specification.pdf](docs/specification.pdf) | The same as a PDF, including screen previews |
| [docs/design-decisions.md](docs/design-decisions.md) | Why the specification says what it says: alternatives, facts and sources |
| [docs/design/](docs/design/) | Source files of the screen designs (HTML with inline CSS) |
| [docs/screens/](docs/screens/) | Previews of the designed screens (shown in the Czech localization) |
| [assets/brand/app-icon.svg](assets/brand/app-icon.svg) | App icon as vector artwork, the source for all icon sizes |
| [assets/brand/app-icon-1024.png](assets/brand/app-icon-1024.png) | The same icon rendered at 1024 × 1024 |
| [docs/build-plan.md](docs/build-plan.md) | Build plan by phase |
| [docs/superpowers/plans/](docs/superpowers/plans/) | Detailed implementation plans for individual phases |
| [docs/sync.md](docs/sync.md) | How the sync through iCloud works; its [manual test](docs/sync-manual-test.md) |
| [AGENTS.md](AGENTS.md) | How the project is developed: rules, commands, review and merge |

## Status

The specification is approved; there is no code yet. The first steps are the up-front spikes (phase 0) and the crypto core (phase 1).

## License

Copyright © 2026 Jiří Václavovič.

The source is published so that anyone can inspect how SealedSeal protects data. It is licensed under the [PolyForm Strict License 1.0.0](LICENSE.md): you may read it and use it for noncommercial purposes, but you may not distribute it or make changes or new works based on it. Using this code in another project requires written permission from the copyright holder.
