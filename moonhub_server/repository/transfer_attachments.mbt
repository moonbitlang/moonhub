///|
// Use the same CommonMark parser as the browser and splice only destinations.
// Reprinting the AST would also change the author's formatting and code spans.
async fn retarget_attachment_markdown(
  source : String,
  old_prefix : String,
  new_prefix : String,
  is_referenced : async (String) -> Bool,
) -> String? {
  guard source.contains(old_prefix) else { return None }
  let positions : Array[(Int32, String)] = []
  let doc = @cmark.Doc::from_string(source, locs=true, strict=false)
  let reader : @cmark.Folder[Unit] = @cmark.Folder::new(inline=fn(
    _,
    _,
    inline,
  ) {
    if inline is (@cmark.Image({ v, .. }) | @cmark.Link({ v, .. })) &&
      v.reference is Inline({ v: { dest: Some({ v: url, meta, }), .. }, .. }) &&
      url.strip_prefix(old_prefix) is Some(id) &&
      id.length() == 64 {
      let { first_ccode: start, last_ccode, .. } = meta.loc
      let end = last_ccode + 1
      if start >= 0 &&
        start < end &&
        end <= source.length() &&
        source[start:end] == url[:] {
        positions.push((start, id.to_owned()))
      }
    }
    Default
  })
  reader.fold_doc((), doc)
  positions.sort_by_key(change => change.0)
  let out = StringBuilder()
  let mut offset = 0
  for (start, id) in positions {
    if start >= offset && is_referenced(id) {
      out.write_string(source[offset:start].to_owned())
      out.write_string(new_prefix)
      offset = start + old_prefix.length()
    }
  }
  guard offset > 0 else { return None }
  out.write_string(source[offset:].to_owned())
  Some(out.to_string())
}

///|
async fn retarget_attachment_links(
  tx : @database.DbTransaction,
  repository_id : @domain.RepositoryId,
  source : @domain.RepoId,
  target : @domain.RepoId,
) -> Unit {
  let old_prefix = "/\{source.path()}/attachments/"
  let new_prefix = "/\{target.path()}/attachments/"
  for
    document in (
      [Issue, Merge, IssueActivity, MergeActivity] : Array[@repo_db.Document]) {
    let mut after = 0L
    for ;; {
      let rows = @repo_db.linked_markdown(tx, document, repository_id, after)
      for row in rows {
        let id : Int64 = row.id
        after = id
        if retarget_attachment_markdown(row.markdown, old_prefix, new_prefix, attachment => {
            @repo_db.attachment_link(
              tx, document, attachment, id, repository_id,
            )
            is Some(_)
          })
          is Some(markdown) {
          ignore(@repo_db.update_markdown(tx, document, markdown, id))
        }
      }
      guard rows.length() == 100 else { break }
    }
  }
}
