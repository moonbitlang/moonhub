# PostgreSQL write coordination

`DbClient::with_transaction` takes transaction advisory lock `6430126808`
before running the callback. It orders participating writers across connections
and processes in one database. Different schemas in that database share the
lock. Plain SQL outside this wrapper does not participate.

| Write path | Invariant protected by the lock | Work to account for while held |
| --- | --- | --- |
| Pipeline execution and scheduling | Provider eligibility, admission, capacity, concurrency slots, claim, renewal and completion must agree on the current attempt. | Candidate scans, authorization views, job decoding, state updates and dependency propagation. Recheck after any speculative reads. |
| Repository transfer, ref events and workers | Namespace reservations, pending transfers, repository identity and event publication must agree with competing writers. | Ownership checks, event inserts, recovery checks on directory state and file locks. Keep repository file locks for Git and filesystem coordination. |
| Identity and registration | Consume invitations and reset grants once, recheck credentials before creating a session and keep account and team state consistent. | Login verifies bcrypt before acquisition and rechecks the hash under lock. Registration, reset and invitation acceptance can hash passwords while holding it. |
| Artifact and cache storage | Reserve object cleanup before I/O. Serialize quota checks, block replacement, tombstones and cleanup ownership. | Aggregate block sizes and counts, select eviction victims and update metadata. Hashing and file or S3 transfers belong outside the transaction. |
| Production provider and DinD state scripts | Prevent new claims between the active-attempt check and pause or replacement. Validate identity before restoring. | Provider and environment scans, history updates and synchronous recovery journal output. Read-only DinD inventory uses a plain transaction. |

Archive chunk authorization needs a fresh view of committed permissions.
Only cancellation recording requires writer coordination. A snapshot held for
the whole download would hide revocations.

The disposable CI cluster owns the sealed template until container teardown.
Fixture creation uses the maintenance database lock only to serialize the
first initialization. Every ordinary fixture gets a private database and a
private configuration for subprocesses. External databases retain the schema
path and need no database creation privileges.
