///|
// A page includes up to 100 subjects in both HTML and the navigation state.
// Keep list and selector previews compact without splitting a Unicode scalar.
fn commit_subject_preview(subject : String) -> String {
  let limit = 128
  if subject.char_length_ge(limit + 1) {
    String::from_iter(subject.iter().take(limit)) + "…"
  } else {
    subject
  }
}

///|
// Date groups follow Git graph order, including clock-skewed commits. Never
// regroup nonadjacent dates: doing so could place children before their parents.
fn render_revision_commits(
  base : String,
  repo : String,
  range_query : String,
  commits : Array[@gitops.RevisionCommitInfo],
  page : Int64,
) -> @moonback.Html {
  Html(b => {
    b <+ "<section class=\"pr-commits\" aria-label=\"Commit history\">"
    let mut previous = ""
    for i, commit in commits {
      if i < 100 {
        let date = if commit.committed_at.length() >= 10 {
          commit.committed_at[:10].to_owned()
        } else {
          "Unknown date"
        }
        if i == 0 || date != previous {
          if i > 0 {
            b <+ "</ul></section>"
          }
          let label = if date.length() == 10 {
            let month = match date[5:7] {
              "01" => "Jan"
              "02" => "Feb"
              "03" => "Mar"
              "04" => "Apr"
              "05" => "May"
              "06" => "Jun"
              "07" => "Jul"
              "08" => "Aug"
              "09" => "Sep"
              "10" => "Oct"
              "11" => "Nov"
              "12" => "Dec"
              _ => ""
            }
            let day = @string.parse_int(date[8:10].to_owned()) catch { _ => 0 }
            if month.is_empty() || day < 1 || day > 31 {
              date
            } else {
              "\{month} \{day}, \{date[:4].to_owned()}"
            }
          } else {
            date
          }
          b <+
            "<section class=\"pr-commit-group\"><h2><span class=\"ui-icon\" data-icon=\"git-commit\" aria-hidden=\"true\"></span>Commits on \{label}</h2><ul class=\"pr-commit-list\">"
          previous = date
        }
        let url = "\{base}?tab=changes\{range_query}&commit=\{commit.hash}&commit_page=\{page}"
        let initials = StringBuilder()
        for
          word in commit.author
          .split(" ")
          .filter(word => !word.is_empty())
          .take(2) {
          if word.iter().next() is Some(ch) {
            initials.write_char(ch)
          }
        }
        b <+
          "<li class=\"pr-commit-row\"><div class=\"pr-commit-content\"><a class=\"pr-commit-subject\" href=\"\{url}\">\{if commit.subject.is_empty() { "Untitled commit" } else { commit_subject_preview(commit.subject) }}</a>"
        b <+
          "<div class=\"pr-commit-meta\"><span class=\"pr-commit-avatar\" aria-hidden=\"true\">\{initials.to_string().to_upper()}</span><span>\{commit.author}</span>\{@web_ui.committer_credit(commit.committer)}<span class=\"muted\">committed \{@web_ui.timestamp(commit.committed_at, relative=true, time_zone=Some("UTC"))}</span></div></div><div class=\"pr-commit-actions\"><a class=\"path\" href=\"\{url}\">\{commit.hash[:7].to_owned()}</a><button type=\"button\" class=\"icon-button\" data-copy-sha=\"\{commit.hash}\" aria-label=\"Copy full SHA\" title=\"Copy full SHA\"><span class=\"ui-icon\" data-icon=\"copy\" aria-hidden=\"true\"></span></button><a class=\"icon-button\" href=\"\{repo}/tree/\{commit.hash}\" aria-label=\"Browse files at this commit\" title=\"Browse files at this commit\"><span class=\"ui-icon\" data-icon=\"folder-code\" aria-hidden=\"true\"></span></a><span class=\"pr-copy-feedback\" role=\"status\"></span></div></li>"
      }
    }
    if !commits.is_empty() {
      b <+ "</ul></section>"
    } else {
      b <+ "<p class=\"muted\">No commits on this page.</p>"
    }
    b <+ "</section>"
  })
}
