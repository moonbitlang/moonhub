///|
fn render_collaborators(
  assets : Map[String, String],
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  collaborators : Array[@repository.RepositoryCollaborator],
  csrf_token : String,
  org_teams~ : Array[@identity.RepositoryOrgTeamGrant] = [],
  username~ : String = "",
  role~ : String = "read",
  notice~ : String? = None,
  error~ : String? = None,
) -> @moonback.Html {
  let base = "\{@web_ui.repo_link(repo)}/settings/collaborators"
  @web_ui.layout(
    "Collaborators",
    assets,
    Html(b => {
      b <+
        "<section class=\"ssh-settings\"><div class=\"page-heading\"><div><h1>Collaborators</h1><p class=\"muted\">Grant external users single-repository access without adding them to the organization.</p></div></div>"
      if notice is Some(message) {
        b <+
          "<p class=\"settings-success\" role=\"status\"><span class=\"ui-icon\" data-icon=\"circle-check\" aria-hidden=\"true\"></span>\{message}</p>"
      }
      if error is Some(message) {
        b <+ "<p class=\"flash-error\" role=\"alert\">\{message}</p>"
      }
      b <+
        "<section class=\"panel\"><h2>Add or update collaborator</h2><form class=\"form-stack\" method=\"post\" action=\"\{base}\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf_token}\"><div class=\"invite-fields\"><label class=\"field\" for=\"collaborator-username\"><span>Username</span><input id=\"collaborator-username\" name=\"username\" value=\"\{username}\" autocomplete=\"off\" autocapitalize=\"none\" spellcheck=\"false\" required></label><div class=\"field\"><label for=\"collaborator-role\">Role</label><select id=\"collaborator-role\" name=\"role\">"
      for
        (value, label) in [
          ("read", "Read"),
          ("write", "Write"),
          ("maintain", "Maintain"),
        ] {
        b <+ "<option value=\"\{value}\""
        if role == value {
          b <+ " selected"
        }
        b <+ ">\{label}</option>"
      }
      b <+
        "</select></div></div><div class=\"form-actions\"><button type=\"submit\">Save collaborator</button></div></form></section>"
      b <+
        "<div class=\"table-frame\"><div class=\"table-scroll\"><table class=\"members-table members-table--manageable\"><thead><tr><th>Collaborator</th><th>Role</th><th>Added</th><th><span class=\"sr-only\">Actions</span></th></tr></thead><tbody>"
      if collaborators.is_empty() {
        b <+
          "<tr><td colspan=\"4\" class=\"muted\">No external collaborators.</td></tr>"
      } else {
        for item in collaborators {
          b <+
            "<tr><td><div class=\"identity-cell\"><span class=\"avatar\" aria-hidden=\"true\">\{item.username[:1].to_owned().to_upper()}</span><span><strong>\{item.display_name}</strong><span class=\"cell-secondary\">\{item.username}</span></span></div></td><td><form class=\"member-role-form\" method=\"post\" action=\"\{base}\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf_token}\"><input type=\"hidden\" name=\"username\" value=\"\{item.username}\"><select name=\"role\" aria-label=\"Role for \{item.username}\">"
          for
            (value, label) in [
              ("read", "Read"),
              ("write", "Write"),
              ("maintain", "Maintain"),
            ] {
            b <+ "<option value=\"\{value}\""
            if item.role == value {
              b <+ " selected"
            }
            b <+ ">\{label}</option>"
          }
          b <+
            "</select><button class=\"secondary-button\" type=\"submit\">Update</button></form></td><td class=\"muted\">\{@web_ui.timestamp(item.created_at)}</td><td><form class=\"inline-form\" method=\"post\" action=\"\{base}/\{item.username}/remove\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf_token}\"><button class=\"danger-button secondary-button\" type=\"submit\" aria-label=\"Remove \{item.username}\">Remove</button></form></td></tr>"
        }
      }
      b <+ "</tbody></table></div></div>"
      if !org_teams.is_empty() {
        b <+
          "<section class=\"panel\"><h2>Organization teams</h2><p class=\"muted\">Teams granted repository access by organization administrators. Manage team memberships and repository grants from the organization's Teams tab.</p><div class=\"table-frame\"><div class=\"table-scroll\"><table class=\"members-table\"><thead><tr><th>Team</th><th>Permission</th><th>Granted</th></tr></thead><tbody>"
        for item in org_teams {
          b <+
            "<tr><td><a href=\"/\{repo.owner}/-/teams/\{item.slug}\"><strong>\{item.display_name}</strong></a><div class=\"cell-secondary\">@\{repo.owner}/\{item.slug}</div></td><td><span class=\"role-label\">\{item.role}</span></td><td class=\"muted\">\{@web_ui.timestamp(item.created_at)}</td></tr>"
        }
        b <+ "</tbody></table></div></div></section>"
      }
      b <+ "</section>"
    }),
    current_user=Some(actor),
    navigation=@web_ui.RepositoryNavigation(repo, "collaborators", true),
  )
}
