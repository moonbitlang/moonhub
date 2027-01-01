///|
async test "merge badges distinguish drafts and in-flight jobs from open and terminal requests" {
  let request : @collaboration.MergeRequest = {
    id: 1L,
    repository_id: @domain.RepositoryId::new(1L),
    number: 1L,
    author_id: @domain.UserId::new(1L),
    author: "Alice",
    author_name_key: "alice",
    assignee_id: None,
    assignee: "",
    assignee_name_key: "",
    title: "Update docs",
    description: "",
    created_at: "2026-01-01T00:00:00Z",
    source: "docs",
    target: "main",
    source_repository_id: None,
    source_repository_owner: "",
    source_repository_name: "",
    draft: false,
    status: "open",
    range_activity_id: 0L,
    merge_tree_sha: None,
    review_diff_hash: None,
    review_patch_id: None,
    block_reason: "",
    head_sha: None,
    target_sha: None,
    merge_base_sha: None,
    test_merge_sha: None,
    merged_sha: "",
    merged_by: None,
    job_status: "",
    job_error: "",
    issue_number: 0L,
    edit_version: @json.from_json(Json::string("1")),
    check_generation: 0L,
    comparison_requested: 0L,
    comparison_processed: 0L,
    comparison_state: "ready",
  }
  let draft = { ..request, draft: true, }
  let running = { ..request, job_status: "running", }
  for
    (mr, state, tone, label) in [
      (request, "open", "passed", "Open"),
      (draft, "draft", "neutral", "Draft"),
      ({ ..draft, status: "closed", }, "closed", "neutral", "Closed"),
      (running, "merging", "pending", "Merging"),
      ({ ..running, status: "merged", }, "merged", "accent", "Merged"),
    ] {
    let buffer = PageBuffer::{ bytes: @buffer.Buffer(), }
    let responder = @moonback.Responder((_, _) => {
      (buffer : &@moonback.WriteFlusher)
    })
    responder.send_html(merge_status(mr).badge())
    let html = @utf8.decode(buffer.bytes.to_bytes())
    assert_true(html.contains("data-state=\"\{state}\""))
    assert_true(html.contains("data-tone=\"\{tone}\""))
    assert_true(html.contains(">\{label}</span>"))
  }
}
