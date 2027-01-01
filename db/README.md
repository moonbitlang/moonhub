# Database initialization

MoonHub uses [PostgreSQL 16 or later](postgres/README.md) with ICU and schema
**105**. Package the entire `db/postgres` directory with the server. From the
checkout root run `moon run moonhub_server -- migrate --db /path/to/postgres.json`
or set `MOONHUB_POSTGRES_CONFIG` and omit `--db`. In the runtime image the
command is `moonhub migrate`.

Stop all writers before running the command. On an empty database, it takes
the initialization lock and installs `schema.sql`, `time.sql` and `objects.sql`.
New and upgraded databases then share the same finalization sequence in
`sha-comparisons.sql`, `reviews.sql`, `migrate-87-to-88.sql`, `sha-checks.sql`,
`sha-history.sql`, `migrate-88-to-89.sql`, `migrate-89-to-90.sql`,
`migrate-90-to-91.sql`, `migrate-91-to-92.sql`, `migrate-92-to-93.sql`,
`migrate-93-to-94.sql`, `migrate-94-to-95.sql`, `migrate-95-to-96.sql`,
`migrate-96-to-97.sql`, `migrate-97-to-98.sql`, `migrate-98-to-99.sql`,
`migrate-99-to-100.sql`, `migrate-100-to-101.sql`, `migrate-101-to-102.sql`,
`migrate-102-to-103.sql`, `migrate-103-to-104.sql` and
`migrate-104-to-105.sql`. The schema marker is recorded in the same transaction.
It can upgrade 84 through 104 or verify 105. All other versions are rejected.
Web, SSH and ordinary commands require 105.

Schema 105 adds `namespace_ssh_import_config`, `namespace_ssh_import_host`, and
`namespace_ssh_import_host_check` for namespace-scoped self-service SSH import
key management and explicit host-key fingerprint confirmation in the web UI.
Upgrading directly from schema 88 through 104 does not require
`--pr-ref-evidence`.

Schema 104 adds `repository_package_version` for repository-scoped package
version publishing from workflows with `packages: write` permission. Upgrading
directly from schema 88 through 103 does not require `--pr-ref-evidence`.

Schema 103 adds `repository_retention_policy`, `repository_ref_garbage`, and
`pipeline_job_attempt.logs_expired_at` for repository-level pipeline history,
Git ref, and saved source archive retention controls and journaled ref cleanup.
Upgrading directly from schema 88 through 102 does not require
`--pr-ref-evidence`.

Schema 102 adds `merge_pending_comment` (and index `merge_pending_comment_author`)
so pull request reviewers can save, edit, and discard private pending inline
comments and publish them atomically when submitting a formal review. Upgrading
directly from schema 88 through 101 does not require `--pr-ref-evidence`.

Schema 101 implements RFC 0009 Phase 3: it adds nullable
`merge_review_request.requested_via_team_id` (`REFERENCES team(id) ON DELETE SET NULL`)
for `@org/team` MR review group attribution, migrates legacy
`organization_webhook` subscriptions from `team_membership` to
`organization_membership`, updates `organization_member` triggers to emit
`organization_membership`, and adds transactional triggers for flat-team
`team_membership` and `team_repository` webhook events. Upgrading directly from
schema 88 through 100 does not require `--pr-ref-evidence`.

Schema 100 adds `merge_request.assignee_id` (and partial index
`merge_request_assignee`) for pull request assignees separate from reviewers.

Schema 99 implements the RFC 0009 GitHub-aligned Organization and flat Team data
model: it replaces legacy `team(kind IN ('personal', 'org'))` with `namespace`,
`organization`, `organization_member`, `organization_secret` (plus
`organization_secret_repository`), `organization_webhook*`, and brand-new flat
`team` / `team_member` / `team_repository` tables (no sub-teams), migrates
`repository.team_id` to `namespace_id`, `repository_transfer.target_team_id` to
`target_namespace_id`, and `invitation` to `organization_id` /
`organization_role` (`kind = 'organization_member'`), and updates all views and
triggers. Upgrading directly from schema 88 through 98 does not require
`--pr-ref-evidence`.

Schema 98 extends the repository webhook trigger functions (`issue`,
`merge_request`, `review`, `merge-push`, and `workflow_run`) so org repositories
without repository-level webhooks still emit events for active organization
`team_webhook` fanout. Upgrading directly from schema 88 through 97 does not
require `--pr-ref-evidence`.

Schema 97 adds org-level shared CI secrets (`team_secret`), org-level webhooks
(`team_webhook`, `team_webhook_event`, `team_webhook_delivery`), and
transactional triggers for `check_run`, `deployment_status`, and
`team_membership` events (RFC 0002). Upgrading directly from schema 88 through
96 does not require `--pr-ref-evidence`.

Schema 96 adds `oauth_authorization_code` and `access_token.oauth_scopes` for
RFC 0007 P1 Human OAuth2 Authorization Code + PKCE (`S256`) and OIDC SSO.
Upgrading directly from schema 88 through 95 does not require `--pr-ref-evidence`.

Schema 95 adds `pipeline_acceptance_report` keyed by `(attempt_id, suite)` for
RFC 0004 Phase 2 structured acceptance reports. Upgrading directly from schema
88 through 94 does not require `--pr-ref-evidence`.

Schema 94 adds `branch_rule.queue_mode` (`speculative` | `batched`),
stack-aware `merge_queue_entry` linkage (`queue_target_branch`,
`stack_root_entry_id`, `bisect_group_id`, `bisect_round`, `bisect_sequential`,
`queued_at`), and `merge_queue_group.batch_members` for RFC 0005 Phase 3.
Upgrading directly from schema 88 through 93 does not require
`--pr-ref-evidence`.

Schema 93 adds `branch_rule.preserve_approvals_on_equivalent_rebase`,
`merge_request.review_patch_id`, and `merge_review` audit columns
(`review_patch_id`, `carried_from_commit_sha`, `carried_from_merge_base_sha`)
for RFC 0005 Phase 2 opt-in equivalent-rebase approval carry-over. Upgrading
directly from schema 88 through 92 does not require `--pr-ref-evidence`.

Schema 92 adds `repository_collaborator` for single-repository external
collaborator permissions (`read`, `write`, `maintain`) and updates
`collaboration_access`. Upgrading directly from schema 88 through 91 does not
require `--pr-ref-evidence`.

Schema 91 adds Xet-style FastCDC chunked CAS tables (`cas_xet_xorb`,
`cas_xet_chunk`, `cas_xet_reconstruction`, `cas_xet_xorb_session`, and
`cas_xet_download_token`). Upgrading directly from schema 88, 89, or 90 does
not require `--pr-ref-evidence`.

Schema 90 adds scope-isolated Content-Addressed Storage (CAS) and Git LFS
tables (`cas_object`, `repo_lfs_object`, `cas_upload_session`, `cas_manifest`,
`cas_cleanup_intent`, and `cas_lfs_token`). Upgrading directly from schema 88
or 89 does not require `--pr-ref-evidence`.

Schema 89 adds `oauth_client` (seeding the built-in public `moonhub-cli` client)
and `oauth_device_code` for RFC 8628 Device Code CLI login. Upgrading directly
from schema 88 applies `migrate-88-to-89.sql` and does not require
`--pr-ref-evidence`.

For schemas 84 through 87, rehearse the [Git and database cutover](postgres/pr-sha-recovery.md)
on an isolated copy first. The deployment wrapper creates and verifies the new
Git refs before the database conversion and removes old refs after verification.
For sites with repositories, `moonhub migrate` requires the verified
`--pr-ref-evidence` file produced during the combined upgrade. Run
`python3 scripts/pr-sha-refs.py preflight` before the freeze and follow the
linked recovery procedure. Schema 88 stores review decisions by head,
merge base and target. Older decisions overwritten before migration cannot
be reconstructed from the latest decision table. Imported submission times
remain unknown. Previously inactive decisions receive a dismissal entry.

For any upgrade, drain jobs and back up the database, volumes and images
together before migration. Schemas 84 and 85 first receive the ownership changes
below. Schemas 84 through 86 then add the nullable `merge_request.merged_by_user_id`
foreign key and backfill under the same lock and transaction. The migration
reports attributed and unknown counts. It requires one merged activity with
an existing actor and the exact valid merged SHA. Conflicting successful jobs
leave attribution unknown. Disabled accounts retain their history. Any failure
before commit rolls back the entire upgrade. After commit, retry with a schema
88 image or restore the complete pre-upgrade recovery point.

Before upgrading 84 or 85, run [the read-only preflight](postgres/preflight-85-to-86.sql)
against the configured schema. Both counts must be zero. Investigate missing
parents and mismatched ownership before retrying. The migration never deletes
or repairs these rows. Pause claims, drain active jobs, stop writers and back
up PostgreSQL, Web and SSH volumes and images at one recovery point.
Under the initialization lock the command repeats preflight and updates the
runner routing view on schema 84. It installs and validates composite foreign
keys for job outputs and latest releases, drops
the old foreign keys and redundant pipeline_run_repository index, and updates
the version atomically. Allow space for two new unique indexes.

After migration, verify version 99, the runner routing view, both validated
composite foreign keys and the absence of `pipeline_run_repository`. Check service health before resuming
claims. [Webhook attempt statistics](postgres/webhook-attempt-stats.sql)
can identify historical unfinished attempts whose end times are unknown.

The command checks [reserved namespaces](../docs/api.md#reserved-namespace-recovery)
after commit and exits without starting workers or creating a root invitation.
Web also checks the schema on startup. If verification fails, keep writers
stopped, check the database configuration and server version, and resolve
the error before retrying. For restores, use the [matching database backup,
volumes and images](../deploy/README.md#standard-restores).
