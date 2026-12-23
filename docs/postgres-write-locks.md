# PostgreSQL write coordination

Schema 84 uses Read Committed writes with a five-second lock timeout.
Read-only snapshots retain Repeatable Read. Initialization uses two minutes.
Only pure database callbacks may opt into `with_retryable_transaction`. A
confirmed rollback on 40001 or 40P01 permits up to two further attempts.
Cancellation, timeout, uniqueness violations and unknown commit outcomes
propagate to the caller.

## Acquisition order

1. Acquire mirror, sorted repository control and read lifecycle file locks
   before opening a transaction. Keep Git and storage operations outside.
2. Reserve namespace and repository names, then lock credentials, accounts
   and authorization records. Use the normalized owner/name and the exact
   SSH fingerprint.
   Token issuance locks the active account for share and takes exclusive
   `AccessTokenQuota(user_id)` before counting active tokens. Delegation
   locks the parent first and uses the same quota through commit.
3. Lock the repository for key share on ordinary writes and for update on
   transfer, visibility changes and deletion. Recheck identity and access.
   Provider creation, enrollment and maintenance take `ProviderSet` first.
   Reserve new credentials with `RunnerCredential(hash)` before locking a
   provider and then its worker. Enrollment reserves both hashes in sorted
   order. Worker registration and claims reserve only the new token hash.
   Deployment scripts coordinate with
   old writers only on 83 and reject unknown versions.
4. Schedule by repository, then lock runs, jobs and attempts. A short cursor
   transaction selects up to 100 runs within a frozen upper bound. A busy
   repository is revisited on the next pass. Claims recheck candidates after
   acquiring the run and job rows. Deployment claims first try a shared
   `Schedule(repository_id)` lock. Policy edits, deletion and review take
   it exclusively. Group claims take a shared group row lock before the
   run. Skip busy candidates and continue scanning. Keep these locks
   through lease commit and recheck authorization at start.
   Claim and controller polls verify credentials and role before lease expiry
   and scheduling, then authenticate again under the provider lock. Policy
   changes commit with their audit records before best-effort scheduling.
   The background loop retries failed reconciliation.
   Run snapshots take shared `PipelineConfig(repository_id)` after scheduling.
   Configuration writers first use `access_tx` to lock the active account,
   membership, team and ready repository. Match the captured repository and
   team IDs at the original path. Require the current owner or admin role
   or site administrator status. Dependency grants require a current site
   administrator and also lock and verify any MoonHub source repository.
   Policy writers then take exclusive `Schedule(repository_id)`. All writers
   take exclusive `PipelineConfig(repository_id)` before checking revisions
   and quotas and keep the locks through the mutation, audit and commit.
5. Lock business objects, quota scopes and cleanup records. Block writes use
   run quotas for artifacts and repository quotas for caches. Cleanup tokens
   fence stale completion and failure updates. Webhook rows can proceed
   independently even on the same hook. Delivery remains at least once.

For advisory locks, PostgreSQL hashes the current schema, a colon and the
serialized Resource variant with hashtextextended seed zero. ProviderSet uses
the fixed text `provider-set` shared with the deployment scripts. Batch acquisition
sorts by variant and identifier and chooses exclusive mode for duplicates
that require it. The fixture template has its own maintenance database lock.

## Writer inventory

| Write path | Invariant | Operations |
| --- | --- | --- |
| Pipeline configuration | Repository and environment values in a snapshot must agree. Quotas and revisions belong to the same write. | Read revisions and quotas under the repository lock. Check conditional writes before auditing. Use fresh database identities for values and grants, and pair policy revision with environment ID. |
| Runner credentials | A hash belongs to one provider, registration, worker or attempt, including revoked providers and past attempts. | Check all tables after reserving the hash. Recognize retries by identity and matching credentials before rejecting reuse. |
| Runner groups | Membership and repository grants change together. | Take `RunnerGroupSet` for creation and the count limit. Lock the named row for update before checking its revision, replacing grants and requesting cancellation. |
| Pipeline execution and scheduling | Provider eligibility, admission, capacity, concurrency slots, claim, renewal and completion must agree on the current attempt. | Candidate scans, authorization views, job decoding, state updates and dependency propagation. Recheck after any speculative reads. |
| Repository transfer, ref events and workers | Namespace reservations, pending transfers, repository identity and event publication must agree with competing writers. | Ownership checks, event inserts, recovery checks on directory state and file locks. Keep repository file locks for Git and filesystem coordination. |
| Identity and registration | Consume invitations and reset grants once, recheck credentials before creating a session and keep account and team state consistent. | Login verifies bcrypt before acquisition and rechecks the hash under lock. Registration, reset and invitation acceptance can hash passwords inside their transactions. |
| Artifact and cache storage | Reserve object cleanup before I/O. Serialize quota checks, block replacement, tombstones and cleanup ownership. | Aggregate block sizes and counts, select eviction victims and update metadata. Hashing and file or S3 transfers belong outside the transaction. |
| Collaboration and branch rules | Lock the Issue or MR before versioned mutations. Coordinate branch policy and queue invalidation by repository ID and target. | Issue and MR counters advance separately in the insert transaction. A later failed Git comparison cannot return the number to the allocator. |
| Webhooks and mail | Select eligible, unlocked deliveries and retain the worker credential. | Lock the delivery before closing its attempt. Recheck authorization before HTTP. Transfers exclude new sends and preserve queued notifications. |
| Repository jobs, mirrors and merge workers | Preserve staging tokens, mirror generation, merge versions and Git publication intents. | Import claim compares status and stage token. Mirror claims lock the mirror and take key share on the repository. Ordered work retains its existing file locks. |
| Attachments and releases | Claim references before deleting unclaimed uploads. Serialize draft changes and publication on the release. | Cleanup advances the due time under a row lock. Acknowledgments include the exact claimed deadline. |
| SSH and deploy keys | A fingerprint covers both key tables, including revoked entries. | Reserve the fingerprint before checking either table. Lock the same fingerprint on access changes and revocation. |
| Production provider and DinD state scripts | Prevent new claims between the active-attempt check and pause or replacement. Validate identity before restoring. | Provider and environment scans, history updates and synchronous recovery journal output. Read-only DinD inventory uses a plain transaction. |

Collaboration mail claims take key share on the ready repository and lock
the outbox row for update, skipping locked candidates. The claim update
uses a fresh statement snapshot to check visibility, active account, address,
email preference and subscription before issuing a credential or counting an
attempt. Explicit assignments and review requests bypass the subscription
check. Cleanup uses the same predicate and clears undeliverable bodies.
Pending transfers defer delivery until links have been updated. SMTP and
file delivery run outside the transaction.

Archive chunk authorization needs a fresh view of committed permissions.
Only cancellation recording requires writer coordination. A snapshot held for
the whole download would hide revocations.

The disposable CI cluster owns the sealed template until container teardown.
Fixture creation uses the maintenance database lock only to serialize the
first initialization. Every ordinary fixture gets a private database and a
private configuration for subprocesses. External databases retain the schema
path and need no database creation privileges.

## SQL concurrency measurements

[All 98 observations](postgres-write-results.csv) cover PostgreSQL 16.12 on
one local host with a dedicated cluster, a warmed 16-connection pool for
each version, and 128 transactions per cell. Versions alternate within
each workload and client count. Other builds ran on the host. These short
runs show contention patterns and are sensitive to host load.

| Workload at 64 clients | 83 tx/s | 84 tx/s | 83 P95 ms | 84 P95 ms |
| --- | ---: | ---: | ---: | ---: |
| Same repository Issue inserts | 384 | 397 | 168 | 280 |
| Separate repositories | 337 | 2796 | 201 | 24 |
| Matrix inserts mixed with Issues | 306 | 398 | 215 | 282 |
| Provider leases | 270 | 1389 | 245 | 52 |
| Attempt renewal | 544 | 3403 | 124 | 20 |
| Single hook deliveries | 411 | 2540 | 156 | 27 |
| Block metadata | 478 | 2638 | 148 | 26 |

The shared Issue counter still queues concurrent inserts. At 64 clients
the same-repository and mixed runs had higher P95 on 84. No run recorded
a timeout or deadlock. Automatic retries were disabled.

Run on an idle disposable database with pg_stat_statements loaded, the
extension installed in public and utility tracking disabled. Set
`MOONHUB_TEST_POSTGRES_CONFIG` as for server tests. The script creates
and removes its own two schemas.

```sh
node scripts/postgres-write-regression-test.cjs e37cfc74b1fad681ac0eeddb46d65c808644b184
```

These are reduced SQL transactions against the original and upgraded
tables. Mixed workload transactions insert 128 matrix jobs every eighth
operation. The lease workload inserts a queued job and creates an attempt
for a distinct provider per client. Renewal updates a live attempt.
Webhook transactions select a due delivery and insert its attempt.
Block transactions aggregate usage and insert metadata. The script omits
service authentication, scheduling expression evaluation, storage I/O,
HTTP and process startup. It cannot establish end-to-end latency.

Client percentiles include pool checkout. Pool, lock statement, hold and
transaction times are arithmetic means in milliseconds. The lock statement
includes round-trip and execution time. Hold time starts when the first
explicit coordination statement returns and ends at commit. Calls count
client commands including transaction control. Database calls are separate
pg_stat_statements deltas excluding the observer. Polls sample pg_stat_activity
at roughly 10 ms intervals. Waiter samples count blocked sessions across
polls and include the advisory subset. They are neither durations nor
counts of distinct sessions.
