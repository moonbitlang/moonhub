///|
async test "read_run_reports exposes persisted step summaries, structured annotations, path sanitization, and rerun reuse" {
  with_artifact_http((_, c, pool, _, a, lease) => {
    let repo : @domain.RepoId = { owner: "alice", name: "demo", }
    let alice = @identity.active_user_by_name(pool, "alice")
    let id = @runtime.parse_attempt_id(a.attempt_id)
    let execution = "e".repeat(32)
    ignore(c.runtime.start(id, lease, 1, execution_id=execution))
    ignore(
      c.runtime.update_step(id, lease, {
        version: 1,
        step_id: "produce",
        report: Running,
      }),
    )
    ignore(
      c.runtime.write_report(id, lease, {
        version: 1,
        execution_id: execution,
        report: {
          revision: 1,
          truncated: false,
          entries: [
            {
              step_id: "produce",
              summary: "MoonBit check failed with 1 error",
              annotations: [
                {
                  severity: "error",
                  title: "Error [4014]",
                  message: "Expr Type Mismatch: has type Int, wanted Int64",
                  file: "./src/math.mbt",
                  line: 12,
                  end_line: 12,
                  column: 5,
                  end_column: 11,
                },
                {
                  severity: "warning",
                  title: "Traversal check",
                  message: "unsafe path should be stripped",
                  file: "../../etc/passwd",
                  line: 1,
                  end_line: 1,
                  column: 1,
                  end_column: 2,
                },
              ],
            },
          ],
        },
      }),
    )
    let run_num = @runtime.RunNumber::new(
      @protocol.parse_decimal(a.run_id).unwrap(),
    )
    let resp = c.runtime.read_run_reports(alice, repo, run_num)
    assert_eq(resp.run_number, run_num)
    assert_eq(resp.jobs.length(), 1)
    let job = resp.jobs[0]
    assert_eq(job.attempt_id, id)
    assert_eq(job.steps.length(), 1)
    assert_eq(job.steps[0].summary, "MoonBit check failed with 1 error")
    assert_eq(job.steps[0].annotations.length(), 2)
    assert_eq(job.steps[0].annotations[0].file, "src/math.mbt")
    assert_eq(job.steps[0].annotations[0].level, "error")
    assert_eq(job.steps[0].annotations[0].start_line, 12)
    assert_eq(job.steps[0].annotations[0].title, "Error [4014]")
    // Path traversal is neutralized to empty string.
    assert_eq(job.steps[0].annotations[1].file, "")

    // Querying by specific attempt ID works identically.
    let by_attempt = c.runtime.read_run_reports(
      alice,
      repo,
      run_num,
      attempt_id=id,
    )
    assert_eq(by_attempt.jobs.length(), 1)
  })
}
