# Repository guidance

Follow [DEVELOPMENT.md](DEVELOPMENT.md) for ownership, checks and test limits.
The public contracts are [API.md](docs/API.md) and [PROVIDERS.md](docs/PROVIDERS.md).

- Keep configuration data-only and discovery static.
- Preserve State, Action and Workflow effect boundaries.
- Run external providers out of process with bounded messages and owned cleanup.
- Preserve literal arguments, explicit authorization and one JSON result on stdout.
- Test structured results and effects with disposable fixtures. Keep live machine
  mutation, real bundled upstreams, package tools and licensing out of tests.
