# Workflow entry compatibility

Workflow YAML supports anchors and aliases for shared mappings, sequences and scalars. Undefined and recursive references are rejected. Expansion is bounded before loading, and source and normalized workflow limits still apply.

## Runner selectors

Linux selectors resolve to native VM capabilities. `debian-12`, `ubuntu-24.04` and `ubuntu-latest` require a matching Linux VM provider and architecture. `windows-2025` and `windows-latest` require a matching Windows VM provider. macOS selectors require the prepared Apple Silicon VM executor.

Use `ubuntu-24.04` when updating workflows that used Ubuntu 22.04 and
`windows-2025` when updating workflows that used Windows Server 2022. Existing
run history keeps its original selector.

A provider must match every requested label and repository grant. Workflow containers, services and Docker actions require a Linux VM provider with the guest Docker Engine capability.

The historical `-slim` selectors are retired. New runs using them receive an actionable migration error that names the matching regular VM label.

Runner groups are managed by site administrators. Group membership, repository grants, operating-system labels and capability labels must all match before a worker can claim a job.

## Acceptance

Offline tests cover the parser, filtering, provider matching, permissions and source authorization. Native VM runner acceptance verifies checkout, step reports, cleanup and workflow container routing.
