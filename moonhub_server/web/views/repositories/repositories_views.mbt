///|
fn render_repository_form(
  assets : Map[String, String],
  user : @domain.CurrentUser,
  team : @identity.TeamSummary,
  csrf : String,
  importing : Bool,
  import_available : Bool,
  name : String,
  visibility : String,
  source : String,
  error : String?,
) -> @moonback.Html {
  let title = if importing { "Import repository" } else { "New repository" }
  let action = if importing {
    "/\{team.name_key}/-/repositories/import"
  } else {
    "/\{team.name_key}/-/repositories"
  }
  @web_ui.layout(
    title,
    assets,
    Html(b => {
      b <+
        "<section class=\"repository-form\"><nav class=\"ssh-settings-back\" aria-label=\"\{@web_ui.namespace_back_label(team)}\"><a href=\"/\{team.name_key}\">\{team.display_name}</a></nav><h1>\{title}</h1><nav class=\"repository-mode\" aria-label=\"Repository source\">"
      if importing {
        b <+
          "<a href=\"/\{team.name_key}/-/repositories/new\">Empty repository</a><a href=\"/\{team.name_key}/-/repositories/import\" aria-current=\"page\">SSH import</a>"
      } else {
        b <+
          "<a href=\"/\{team.name_key}/-/repositories/new\" aria-current=\"page\">Empty repository</a><a href=\"/\{team.name_key}/-/repositories/import\">SSH import</a>"
      }
      b <+ "</nav>"
      if error is Some(message) {
        b <+ "<p class=\"flash-error\" role=\"alert\">\{message}</p>"
      }
      if importing && !import_available {
        b <+
          "<p class=\"flash-error\" role=\"status\">SSH imports are not configured for this namespace. <a href=\"/\{team.name_key}/-/repositories/import/setup\">Configure SSH import</a></p>"
      } else if importing {
        b <+
          "<p class=\"muted\">Need to view your import key, rotate credentials, or trust another source host? <a href=\"/\{team.name_key}/-/repositories/import/setup\">Manage SSH import setup</a>.</p>"
      }
      b <+
        "<form class=\"form-stack\" method=\"post\" action=\"\{action}\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><div class=\"field\"><span>Owner</span><strong>\{team.name_key}</strong><span class=\"muted\">\{team.display_name}</span></div><div class=\"field\"><label for=\"repository-name\"><span>Repository name</span></label><div class=\"repository-name-field\"><span class=\"path muted\">\{team.name_key}/</span><input id=\"repository-name\" name=\"name\" value=\"\{name}\" maxlength=\"100\" autocomplete=\"off\" required></div></div><div class=\"field\"><label for=\"repository-visibility\"><span>Visibility</span></label><select id=\"repository-visibility\" name=\"visibility\">"
      if visibility == "public" {
        b <+
          "<option value=\"private\">Private</option><option value=\"public\" selected>Public</option>"
      } else {
        b <+
          "<option value=\"private\" selected>Private</option><option value=\"public\">Public</option>"
      }
      b <+ "</select></div>"
      if importing {
        b <+
          "<div class=\"field\"><label for=\"repository-source\"><span>Source SSH URL</span></label><input id=\"repository-source\" class=\"path\" name=\"source_url\" value=\"\{source}\" maxlength=\"2048\" autocomplete=\"off\" spellcheck=\"false\" required></div>"
      }
      b <+ "<div class=\"repository-actions\">"
      if importing && !import_available {
        b <+ "<button type=\"submit\" disabled>Import repository</button>"
      } else {
        b <+
          "<button type=\"submit\">\{if importing { "Import repository" } else { "Create repository" }}</button>"
      }
      b <+ "<a href=\"/\{team.name_key}\">Cancel</a></div></form></section>"
    }),
    current_user=Some(user),
    navigation=@web_ui.namespace_navigation(team, "repositories"),
  )
}

///|
fn render_repository_job(
  assets : Map[String, String],
  user : @domain.CurrentUser,
  team : @identity.TeamSummary,
  job : @repository.RepositoryJob,
  csrf : String,
  can_manage : Bool,
  discarding : Bool,
) -> @moonback.Html {
  @web_ui.layout(
    job.repo.path(),
    assets,
    Html(b => {
      b <+
        "<section class=\"repository-form\"><nav class=\"ssh-settings-back\" aria-label=\"\{@web_ui.namespace_back_label(team)}\"><a href=\"/\{team.name_key}\">\{team.display_name}</a></nav>"
      if discarding {
        b <+
          "<h1>Discard failed operation</h1><p class=\"path\">\{job.repo.path()}</p>"
      } else {
        b <+
          "<h1 class=\"path\">\{job.repo.path()}</h1><p class=\"repository-job-state\" role=\"status\">\{@web_ui.repository_status_label(job.status, !job.source_url.is_empty())}</p>"
      }
      if !job.source_url.is_empty() {
        b <+
          "<dl class=\"repository-job-details\"><dt>SSH source</dt><dd class=\"path\">\{job.source_url}</dd></dl>"
      }
      b <+ "<p class=\"muted\">Attempts: \{job.attempt_count.to_string()}</p>"
      if job.last_error is Some(_) {
        b <+
          "<p class=\"repository-job-error\">\{@domain.repository_error_message}</p>"
      }
      if discarding {
        b <+
          "<p>The reserved repository name will be released. No existing repository data will be deleted.</p><form method=\"post\" action=\"/\{team.name_key}/-/repositories/\{job.repo.name}/discard\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><div class=\"repository-actions\"><button class=\"danger-button\" type=\"submit\">Discard operation</button><a href=\"/\{team.name_key}/-/repositories/\{job.repo.name}/status\">Cancel</a></div></form>"
      } else if job.status == "failed" && can_manage {
        b <+
          "<form method=\"post\" action=\"/\{team.name_key}/-/repositories/\{job.repo.name}/retry\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><div class=\"repository-actions\"><button type=\"submit\">Retry</button><a class=\"ssh-revoke-link\" href=\"/\{team.name_key}/-/repositories/\{job.repo.name}/discard\">Discard failed operation</a></div></form>"
      }
      b <+ "</section>"
    }),
    current_user=Some(user),
    navigation=@web_ui.namespace_navigation(team, "repositories"),
  )
}
