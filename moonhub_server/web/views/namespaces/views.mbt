///|
fn org_default_repo_permission_label(permission : String) -> String {
  match permission {
    "none" => "No access (team grants only)"
    "read" => "Read"
    "write" => "Write"
    other => other
  }
}

///|
fn render_teams(
  asset_path_map : Map[String, String],
  user : @domain.CurrentUser,
  teams : Array[@identity.TeamSummary],
  invitations : Array[@identity.PendingTeamInvitation],
  csrf : String,
  notice~ : String? = None,
) -> @moonback.Html {
  @web_ui.layout(
    "Organizations",
    asset_path_map,
    Html(b => {
      b <+
        #|<section class="page-heading page-heading--actions">
        #|<div class="heading-title"><h1>Organizations</h1></div>
        #|<a class="button-link" href="/-/orgs/new"><span class="ui-icon" data-icon="plus" aria-hidden="true"></span>New organization</a>
        #|</section>
      if notice is Some(notice) {
        b <+
          "<p class=\"settings-success\" role=\"status\"><span class=\"ui-icon\" data-icon=\"circle-check\" aria-hidden=\"true\"></span>\{notice}</p>"
      }
      if !invitations.is_empty() {
        b <+ "<section class=\"panel\"><h2>Pending invitations</h2><ul>"
        for invitation in invitations {
          let id = invitation.id.to_string()
          b <+
            $|<li><form aria-labelledby="team-invitation-\{id}" method="post" action="/-/orgs/invitations/\{id}/accept">
            $|<input type="hidden" name="csrf_token" value="\{csrf}">
            $|<span id="team-invitation-\{id}"><strong>\{invitation.team_display_name}</strong> (\{invitation.team_name_key}) · \{invitation.role}</span>
            $|<button type="submit" class="secondary-button">Accept invitation</button></form></li>
        }
        b <+ "</ul></section>"
      }
      if teams.is_empty() {
        b <+
          "<section class=\"empty-state\"><p class=\"muted\">No organizations available.</p></section>"
      } else {
        b <+
          "<section class=\"table-frame\"><div class=\"table-scroll\"><table class=\"teams-table\"><thead><tr><th>Organization</th><th>Your role</th></tr></thead><tbody>"
        for team in teams {
          let role = team.role.unwrap_or(
            if user.is_site_admin {
              "site admin"
            } else {
              ""
            },
          )
          b <+
            "<tr><td><div class=\"identity-cell\"><span class=\"team-avatar\" aria-hidden=\"true\">\{team.name_key[:1].to_owned().to_upper()}</span><span><a class=\"repo-name\" href=\"/\{team.name_key}\">\{team.display_name}</a><span class=\"cell-secondary\">\{team.name_key}</span></span></div></td><td><span class=\"role-label\">\{role}</span></td></tr>"
        }
        b <+ "</tbody></table></div></section>"
      }
    }),
    current_user=Some(user),
    navigation=@web_ui.WorkspaceNavigation("orgs"),
  )
}

///|
fn render_new_team(
  asset_path_map : Map[String, String],
  user : @domain.CurrentUser,
  csrf : String,
  message : String?,
) -> @moonback.Html {
  @web_ui.layout(
    "New organization",
    asset_path_map,
    Html(b => {
      b <+
        #|<section class="page-heading">
        #|<h1>New organization</h1>
        #|</section>
        $|<section class="panel"><form class="form-stack" method="post" action="/-/orgs"><input type="hidden" name="csrf_token" value="\{csrf}">
      if message is Some(message) {
        b <+ "<p class=\"flash-error\">\{message}</p>"
      }
      b <+
        #|<label class="field"><span>Organization handle</span><input name="name_key" autocomplete="off" required></label>
        #|<label class="field"><span>Display name</span><input name="display_name" required></label>
        #|<p class="form-actions"><button type="submit">Create organization</button></p>
        #|</form></section>
    }),
    current_user=Some(user),
    navigation=@web_ui.WorkspaceNavigation("orgs"),
    body_class="form-page",
  )
}

///|
fn render_team_detail(
  asset_path_map : Map[String, String],
  req : @moonback.Request,
  user : @domain.CurrentUser,
  team : @identity.TeamSummary,
  members : Array[@identity.TeamMemberSummary],
  invitations : Array[@identity.InvitationSummary],
  member_count~ : Int64? = None,
  repositories~ : Array[@repository.TeamRepository],
  can_manage~ : Bool,
  actor_role~ : String? = None,
  message~ : String? = None,
  member_error~ : String? = None,
  active_tab~ : String = "repositories",
  invite_open~ : Bool = false,
  invitation_form~ : Map[String, String] = Map([]),
  org_teams~ : Array[@identity.OrgTeamSummary] = [],
  team_error~ : String? = None,
  org_secrets~ : Array[@runtime.TeamSecret] = [],
  org_webhooks~ : Array[@webhooks.Hook] = [],
  settings_error~ : String? = None,
  notice~ : String? = None,
) -> @moonback.Html raise @domain.AppError {
  let invitation_credentials_csrf = @web_context.request_form_token(
    req,
    "invitation-credentials:\{team.id}",
  )
  let invite_csrf = @web_context.request_form_token(
    req,
    "team-invite:\{team.id}",
  )
  let resend_csrf = @web_context.request_form_token(
    req,
    "team-invitation-resend:\{team.id}",
  )
  let revoke_csrf = @web_context.request_form_token(
    req,
    "team-invitation-revoke:\{team.id}",
  )
  let total_members = member_count.unwrap_or(members.length().to_int64())
  @web_ui.layout(
    team.display_name,
    asset_path_map,
    Html(b => {
      b <+
        "<section class=\"page-heading team-heading\"><span class=\"team-avatar team-avatar-large\" aria-hidden=\"true\">\{team.name_key[:1].to_owned().to_upper()}</span><div><h1>\{team.display_name}</h1><p class=\"page-subtitle\">\{team.name_key}<span class=\"metadata-separator\" aria-hidden=\"true\">/</span>\{repositories.length().to_string()} repositories<span class=\"metadata-separator\" aria-hidden=\"true\">/</span>\{total_members.to_string()} members</p></div></section>"
      if notice is Some(notice) {
        b <+
          "<p class=\"settings-success\" role=\"status\"><span class=\"ui-icon\" data-icon=\"circle-check\" aria-hidden=\"true\"></span>\{notice}</p>"
      }
      b <+ "<div id=\"team-repositories\""
      if active_tab != "repositories" {
        b <+ " hidden"
      }
      b <+
        ">\{@web_ui.render_team_repositories(team, repositories, can_manage)}</div>"
      if active_tab == "teams" {
        let team_create_csrf = @web_context.request_form_token(
          req,
          "org-team-create:\{team.id}",
        )
        b <+
          "<section id=\"team-org-teams\" class=\"ssh-settings\"><div class=\"section-heading\"><h2>Teams</h2></div>"
        if team_error is Some(err) {
          b <+ "<p class=\"flash-error\" role=\"alert\">\{err}</p>"
        }
        if can_manage {
          b <+
            "<section class=\"panel\"><h3>New team</h3><form class=\"form-stack\" method=\"post\" action=\"/\{team.name_key}/-/teams\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{team_create_csrf}\"><div class=\"invite-fields\"><label class=\"field\" for=\"org-team-slug\"><span>Team slug</span><input id=\"org-team-slug\" name=\"slug\" autocomplete=\"off\" autocapitalize=\"none\" spellcheck=\"false\" placeholder=\"compiler\" maxlength=\"40\" required></label><label class=\"field\" for=\"org-team-display-name\"><span>Display name</span><input id=\"org-team-display-name\" name=\"display_name\" maxlength=\"100\" required></label></div><label class=\"field\" for=\"org-team-description\"><span>Description (optional)</span><input id=\"org-team-description\" name=\"description\" maxlength=\"500\"></label><div class=\"form-actions\"><button type=\"submit\">Create team</button></div></form></section>"
        }
        b <+
          "<div class=\"table-frame\"><div class=\"table-scroll\"><table class=\"members-table\"><thead><tr><th>Team</th><th>Description</th><th>Members</th><th>Repositories</th></tr></thead><tbody>"
        if org_teams.is_empty() {
          b <+ "<tr><td colspan=\"4\" class=\"muted\">No teams yet.</td></tr>"
        } else {
          for item in org_teams {
            b <+
              "<tr><td><a href=\"/\{team.name_key}/-/teams/\{item.slug}\"><strong>\{item.display_name}</strong></a><div class=\"cell-secondary\">@\{team.name_key}/\{item.slug}</div></td><td class=\"muted\">\{item.description}</td><td>\{item.member_count.to_string()}</td><td>\{item.repository_count.to_string()}</td></tr>"
          }
        }
        b <+ "</tbody></table></div></div></section>"
      }
      b <+ "<section id=\"team-members\""
      if active_tab != "members" {
        b <+ " hidden></section><section id=\"team-invitations\""
      } else {
        let member_role_csrf = @web_context.request_form_token(
          req,
          "team-member-role:\{team.id}",
        )
        let member_remove_csrf = @web_context.request_form_token(
          req,
          "team-member-remove:\{team.id}",
        )
        let leave_team_csrf = @web_context.request_form_token(
          req,
          "team-leave:\{team.id}",
        )
        let owner_count = members
          .filter(person => person.role == "owner")
          .length()
        let actor_can_manage_owners = user.is_site_admin ||
          actor_role == Some("owner")
        let actor_is_sole_owner = actor_role == Some("owner") &&
          owner_count <= 1
        b <+ "><div class=\"section-heading\"><h2>Members</h2>"
        if actor_role is Some(_) || can_manage {
          b <+ "<div class=\"section-heading-actions\">"
          if actor_role is Some(_) {
            if actor_is_sole_owner {
              b <+
                "<button class=\"danger-button secondary-button\" type=\"button\" disabled aria-describedby=\"team-sole-owner-hint\">Leave organization</button>"
            } else {
              b <+
                "<details class=\"row-menu member-confirm-menu\" data-dismissable><summary class=\"button-link danger-button secondary-button\">Leave organization</summary><div class=\"row-menu-panel member-confirm-panel\"><p class=\"member-confirm-text\">Leave <strong>\{team.display_name}</strong>? You will immediately lose access to this organization and its private repositories.</p><div class=\"member-confirm-actions\"><button class=\"secondary-button\" type=\"button\" data-close-details>Cancel</button><form method=\"post\" action=\"/\{team.name_key}/-/members/leave\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{leave_team_csrf}\"><button class=\"danger-button\" type=\"submit\">Confirm leave</button></form></div></div></details>"
            }
          }
          if can_manage {
            b <+
              "<a class=\"button-link\" href=\"/\{team.name_key}?tab=invitations&amp;invite=1\"><span class=\"ui-icon\" data-icon=\"user-plus\" aria-hidden=\"true\"></span>Invite member</a>"
          }
          b <+ "</div>"
        }
        b <+ "</div>"
        if actor_is_sole_owner {
          b <+
            "<p id=\"team-sole-owner-hint\" class=\"member-sole-owner-note\">You are the only owner of this organization. Promote another member to owner before leaving.</p>"
        }
        if member_error is Some(err) {
          b <+ "<p class=\"flash-error\" role=\"alert\">\{err}</p>"
        }
        let table_class = if can_manage {
          "members-table members-table--manageable"
        } else {
          "members-table"
        }
        b <+
          "<div class=\"table-frame\"><div class=\"table-scroll\"><table class=\"\{table_class}\"><thead><tr><th>Member</th><th>Email</th><th>Role</th>"
        if can_manage {
          b <+ "<th><span class=\"sr-only\">Actions</span></th>"
        }
        b <+ "</tr></thead><tbody>"
        if members.is_empty() {
          let colspan = if can_manage { "4" } else { "3" }
          b <+
            "<tr><td colspan=\"\{colspan}\" class=\"muted\">No members.</td></tr>"
        } else {
          for person in members {
            let email = person.email.unwrap_or("")
            let member_id = person.user_id.0.to_string()
            let is_sole_owner = person.role == "owner" && owner_count <= 1
            let can_edit_role = can_manage &&
              !is_sole_owner &&
              (actor_can_manage_owners || person.role != "owner")
            let can_remove = can_manage &&
              !is_sole_owner &&
              person.user_id != user.id &&
              (actor_can_manage_owners || person.role != "owner")
            b <+
              "<tr><td><div class=\"identity-cell\"><span class=\"avatar\" aria-hidden=\"true\">\{person.name_key[:1].to_owned().to_upper()}</span><span><strong>\{person.display_name}</strong><span class=\"cell-secondary\">\{person.name_key}</span></span></div></td><td class=\"muted\">\{email}</td><td>"
            if can_edit_role {
              b <+
                "<form class=\"member-role-form\" data-change-guard method=\"post\" action=\"/\{team.name_key}/-/members/\{member_id}/role\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{member_role_csrf}\"><select name=\"role\" data-initial-value=\"\{person.role}\" aria-label=\"Role for \{person.name_key}\"><option value=\"member\""
              if person.role == "member" {
                b <+ " selected"
              }
              b <+ ">Member</option><option value=\"admin\""
              if person.role == "admin" {
                b <+ " selected"
              }
              b <+ ">Admin</option>"
              if actor_can_manage_owners {
                b <+ "<option value=\"owner\""
                if person.role == "owner" {
                  b <+ " selected"
                }
                b <+ ">Owner</option>"
              }
              b <+
                "</select><button class=\"secondary-button\" type=\"submit\">Update</button></form>"
            } else {
              b <+ "<span class=\"role-label\">\{person.role}</span>"
            }
            b <+ "</td>"
            if can_manage {
              b <+ "<td><div class=\"row-action-group\">"
              if can_remove {
                b <+
                  "<details class=\"row-menu member-confirm-menu\" data-dismissable><summary class=\"button-link danger-button secondary-button\" aria-label=\"Remove \{person.name_key}\">Remove</summary><div class=\"row-menu-panel member-confirm-panel\"><p class=\"member-confirm-text\">Remove <strong>\{person.display_name}</strong> (\{person.name_key}) from \{team.display_name}? They will immediately lose access to private repositories.</p><div class=\"member-confirm-actions\"><button class=\"secondary-button\" type=\"button\" data-close-details>Cancel</button><form method=\"post\" action=\"/\{team.name_key}/-/members/\{member_id}/remove\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{member_remove_csrf}\"><button class=\"danger-button\" type=\"submit\">Confirm remove</button></form></div></div></details>"
              }
              b <+ "</div></td>"
            }
            b <+ "</tr>"
          }
        }
        b <+
          "</tbody></table></div></div></section><section id=\"team-invitations\""
      }
      if active_tab != "invitations" {
        b <+ " hidden"
      }
      b <+ "><div class=\"section-heading\"><h2>Invitations</h2>"
      if can_manage && !invite_open {
        b <+
          "<a class=\"button-link\" href=\"/\{team.name_key}?tab=invitations&amp;invite=1\"><span class=\"ui-icon\" data-icon=\"user-plus\" aria-hidden=\"true\"></span>Invite member</a>"
      }
      b <+ "</div>"
      if can_manage {
        b <+
          "<form class=\"invite-form\" aria-labelledby=\"team-invite-title\" method=\"post\" action=\"/\{team.name_key}/-/invitations\""
        if !invite_open {
          b <+ " hidden"
        }
        b <+
          "><input type=\"hidden\" name=\"csrf_token\" value=\"\{invite_csrf}\"><h3 id=\"team-invite-title\">Invite member</h3>"
        if message is Some(message) {
          b <+ "<p class=\"flash-error\" role=\"alert\">\{message}</p>"
        }
        b <+
          $|<p id="team-invite-help">Enter the email address or username of a registered MoonHub user.</p>
          $|<div class="invite-fields">
          $|<label class="field" for="team-invite-email"><span>Email or username</span><input id="team-invite-email" name="email" autocomplete="off" autocapitalize="none" spellcheck="false" aria-describedby="team-invite-help" value="\{invitation_form.get("email").unwrap_or("")}" required></label>
          $|<div class="field"><label for="team-invite-role">Role</label><select id="team-invite-role" name="role"><option value="member">Member</option><option value="admin"
        if invitation_form.get("role") == Some("admin") {
          b <+ " selected"
        }
        b <+
          ">Admin</option></select></div></div><div class=\"form-actions\"><button type=\"submit\"><span class=\"ui-icon\" data-icon=\"send\" aria-hidden=\"true\"></span>Send invite</button><a class=\"secondary-button button-link\" href=\"/\{team.name_key}?tab=invitations\">Cancel</a></div></form>"
      }
      b <+
        "<div class=\"table-frame\"><div class=\"table-scroll\"><table class=\"invitations-table\"><thead><tr><th>Email</th><th>User</th><th>Role</th><th>Status</th><th>Delivery</th><th><span class=\"sr-only\">Actions</span></th></tr></thead><tbody>"
      if invitations.is_empty() {
        b <+ "<tr><td colspan=\"6\" class=\"muted\">No invitations.</td></tr>"
      } else {
        for invitation in invitations {
          let invitation_id = invitation.id.to_string()
          let recipient = invitation.email.unwrap_or(invitation.name_key)
          let role = invitation.role.unwrap_or("")
          let delivery_status = invitation.email_status.unwrap_or("not queued")
          let (status_label, tone) = match invitation.status {
            "sent" => ("Awaiting acceptance", @web_ui.Pending)
            "accepted" => ("Accepted", @web_ui.Passed)
            "expired" => ("Expired", @web_ui.Neutral)
            "revoked" => ("Revoked", @web_ui.Neutral)
            _ => ("Unknown", @web_ui.Neutral)
          }
          let delivery_label = match delivery_status {
            "pending" => "Queued"
            "sent" => "Delivered"
            "failed" => "Failed"
            _ => "Not queued"
          }
          b <+
            "<tr><td>\{invitation.email.unwrap_or("—")}</td><td><span class=\"repo-name\">\{invitation.display_name}</span>"
          if !invitation.for_existing_account || invitation.email is None {
            b <+ "<div class=\"cell-secondary\">\{invitation.name_key}</div>"
          }
          b <+
            "</td><td><span class=\"role-label\">\{role}</span></td><td>\{@web_ui.status_badge(invitation.status, status_label, tone)}</td><td><span class=\"delivery-state\" data-delivery=\"\{delivery_status}\">\{delivery_label}</span>"
          if invitation.email_sent_at is Some(sent_at) {
            b <+ "<div class=\"muted\">\{@web_ui.timestamp(sent_at)}</div>"
          }
          if invitation.email_last_error is Some(_) {
            b <+
              "<details class=\"delivery-detail\"><summary>Details</summary><p class=\"flash-error\">\{@domain.email_delivery_error_message}</p></details>"
          }
          b <+ "</td><td><div class=\"row-action-group\">"
          if can_manage &&
            invitation.status == "sent" &&
            (
              invitation.email_status == Some("pending") ||
              invitation.email_status == Some("failed")
            ) &&
            invitation.email_last_error is Some(_) {
            b <+
              "<form class=\"inline-form\" method=\"post\" action=\"/\{team.name_key}/-/invitations/\{invitation_id}/resend\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{resend_csrf}\"><button class=\"secondary-button\" type=\"submit\">Resend</button></form>"
          }
          if (can_manage || user.is_site_admin) && invitation.status == "sent" {
            b <+
              "<details class=\"row-menu\" data-dismissable><summary class=\"icon-button\" aria-label=\"Invitation actions for \{recipient}\" title=\"More actions\"><span class=\"ui-icon\" data-icon=\"ellipsis\" aria-hidden=\"true\"></span></summary><div class=\"row-menu-panel\">"
            if user.is_site_admin &&
              !invitation.for_existing_account &&
              invitation.email_status is Some(_) {
              b <+
                "<form class=\"inline-form\" method=\"post\" action=\"/\{team.name_key}/-/invitations/\{invitation_id}/credentials\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{invitation_credentials_csrf}\"><button class=\"secondary-button\" type=\"submit\">View sign-in details</button></form>"
            }
            if can_manage {
              b <+
                "<form class=\"inline-form\" method=\"post\" action=\"/\{team.name_key}/-/invitations/\{invitation_id}/revoke\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{revoke_csrf}\"><button class=\"danger-button secondary-button\" type=\"submit\">Revoke</button></form>"
            }
            b <+ "</div></details>"
          }
          b <+ "</div></td></tr>"
        }
      }
      b <+ "</tbody></table></div></div></section>"
      if active_tab == "settings" && can_manage {
        let profile_csrf = @web_context.request_form_token(
          req,
          "org-settings-profile:\{team.id}",
        )
        let secrets_csrf = @web_context.request_form_token(
          req,
          "org-settings-secrets:\{team.id}",
        )
        let webhooks_csrf = @web_context.request_form_token(
          req,
          "org-settings-webhooks:\{team.id}",
        )
        let delete_csrf = @web_context.request_form_token(
          req,
          "org-settings-delete:\{team.id}",
        )
        let can_delete = user.is_site_admin || actor_role == Some("owner")
        b <+ "<section id=\"team-settings\" class=\"ssh-settings\">"
        if settings_error is Some(err) {
          b <+ "<p class=\"flash-error\" role=\"alert\">\{err}</p>"
        }
        b <+
          "<section class=\"panel\"><h2>Organization profile</h2><form class=\"form-stack\" method=\"post\" action=\"/\{team.name_key}/-/settings/profile\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{profile_csrf}\"><label class=\"field\" for=\"org-display-name\"><span>Display name</span><input id=\"org-display-name\" name=\"display_name\" value=\"\{team.display_name}\" maxlength=\"100\" required></label><div class=\"field\"><label for=\"org-default-repo-permission\">Default repository permission</label><select id=\"org-default-repo-permission\" name=\"default_repo_permission\">"
        for
          (perm_val, perm_label) in [
            ("none", org_default_repo_permission_label("none")),
            ("read", org_default_repo_permission_label("read")),
            ("write", org_default_repo_permission_label("write")),
          ] {
          b <+ "<option value=\"\{perm_val}\""
          if team.default_repo_permission == perm_val {
            b <+ " selected"
          }
          b <+ ">\{perm_label}</option>"
        }
        b <+
          "</select></div><div class=\"form-actions\"><button type=\"submit\">Save organization settings</button></div></form></section>"
        b <+
          "<section class=\"panel\"><h2>Organization CI secrets</h2><p class=\"muted\">Shared secrets are injected into workflows across this organization unless overridden by a repository secret. Secret values are never displayed after saving.</p><form class=\"form-stack\" method=\"post\" action=\"/\{team.name_key}/-/settings/secrets\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{secrets_csrf}\"><input type=\"hidden\" name=\"version\" value=\"0\"><div class=\"invite-fields\"><label class=\"field\" for=\"org-secret-name\"><span>Secret name</span><input id=\"org-secret-name\" name=\"name\" autocomplete=\"off\" autocapitalize=\"characters\" spellcheck=\"false\" required></label><label class=\"field\" for=\"org-secret-value\"><span>Value</span><input id=\"org-secret-value\" name=\"value\" type=\"password\" autocomplete=\"new-password\" required></label></div><div class=\"invite-fields\"><div class=\"field\"><label for=\"org-secret-visibility\">Repository access</label><select id=\"org-secret-visibility\" name=\"visibility\"><option value=\"all\" selected>All organization repositories</option><option value=\"selected\">Selected repositories only</option></select></div><label class=\"field\" for=\"org-secret-repositories\"><span>Selected repositories (comma-separated)</span><input id=\"org-secret-repositories\" name=\"repositories\" autocomplete=\"off\" placeholder=\"repo-a, repo-b\"></label></div><div class=\"invite-fields\"><label class=\"field\" for=\"org-secret-branch\"><span>Branch restriction (optional)</span><input id=\"org-secret-branch\" name=\"branch\" autocomplete=\"off\" placeholder=\"main\"></label><label class=\"field\" for=\"org-secret-workflow\"><span>Workflow path restriction (optional)</span><input id=\"org-secret-workflow\" name=\"workflow_path\" autocomplete=\"off\" placeholder=\".github/workflows/release.yml\"></label></div><div class=\"form-actions\"><button type=\"submit\">Add secret</button></div></form>"
        if org_secrets.is_empty() {
          b <+ "<p class=\"muted\">No organization secrets configured.</p>"
        } else {
          b <+
            "<div class=\"table-frame\"><div class=\"table-scroll\"><table class=\"members-table\"><thead><tr><th>Name</th><th>Scope</th><th>Policy</th><th>Updated</th><th><span class=\"sr-only\">Actions</span></th></tr></thead><tbody>"
          for secret in org_secrets {
            let ver = secret.version.to_string()
            let scope_label = if secret.visibility == "selected" {
              if secret.repositories.is_empty() {
                "Selected (none)"
              } else {
                "Selected: " + secret.repositories.join(", ")
              }
            } else {
              "All repositories"
            }
            let policy_parts : Array[String] = []
            if !secret.branch.is_empty() {
              policy_parts.push("branch=" + secret.branch)
            }
            if !secret.workflow_path.is_empty() {
              policy_parts.push("workflow=" + secret.workflow_path)
            }
            let policy_label = if policy_parts.is_empty() {
              "Any branch & workflow"
            } else {
              policy_parts.join(", ")
            }
            b <+
              "<tr><td><code>\{secret.name}</code></td><td class=\"muted\">\{scope_label}</td><td class=\"muted\">\{policy_label}</td><td class=\"muted\">\{@web_ui.timestamp(secret.updated_at)}</td><td><form class=\"inline-form\" method=\"post\" action=\"/\{team.name_key}/-/settings/secrets/\{secret.name}/delete\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{secrets_csrf}\"><input type=\"hidden\" name=\"version\" value=\"\{ver}\"><button class=\"danger-button secondary-button\" type=\"submit\">Delete</button></form></td></tr>"
          }
          b <+ "</tbody></table></div></div>"
        }
        b <+ "</section>"
        b <+
          "<section class=\"panel\"><h2>Organization webhooks</h2><p class=\"muted\">Receive signed HTTP callbacks for events across all repositories and memberships in this organization. Signing secrets are never displayed after saving.</p><form class=\"form-stack\" method=\"post\" action=\"/\{team.name_key}/-/settings/webhooks\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{webhooks_csrf}\"><label class=\"field\" for=\"org-webhook-url\"><span>Payload URL</span><input id=\"org-webhook-url\" name=\"url\" type=\"url\" placeholder=\"https://example.com/webhook\" required></label><label class=\"field\" for=\"org-webhook-secret\"><span>Signing secret (16-256 ASCII chars)</span><input id=\"org-webhook-secret\" name=\"secret\" type=\"password\" autocomplete=\"new-password\" required></label><fieldset class=\"field\"><legend>Events</legend>"
        for kind in @webhooks.event_kinds {
          let name = kind.name()
          b <+
            "<label class=\"checkbox-field\"><input type=\"checkbox\" name=\"event_\{name}\" value=\"1\""
          if kind is (Push | MergeRequest | Review | WorkflowRun) {
            b <+ " checked"
          }
          b <+ "><span>\{name}</span></label>"
        }
        b <+
          "</fieldset><label class=\"checkbox-field\"><input type=\"checkbox\" name=\"active\" value=\"1\" checked><span>Active</span></label><div class=\"form-actions\"><button type=\"submit\">Add webhook</button></div></form>"
        if org_webhooks.is_empty() {
          b <+ "<p class=\"muted\">No organization webhooks configured.</p>"
        } else {
          b <+
            "<div class=\"table-frame\"><div class=\"table-scroll\"><table class=\"members-table\"><thead><tr><th>URL</th><th>Events</th><th>Status</th><th><span class=\"sr-only\">Actions</span></th></tr></thead><tbody>"
          for hook in org_webhooks {
            let id = hook.id.to_string()
            let ver = hook.version.to_string()
            let events_label = hook.events.map(e => e.name()).join(", ")
            let state_label = if hook.active { "Active" } else { "Inactive" }
            b <+
              "<tr><td><code>\{hook.url}</code></td><td class=\"muted\">\{events_label}</td><td>\{state_label}</td><td><div class=\"row-action-group\">"
            if hook.active {
              b <+
                "<form class=\"inline-form\" method=\"post\" action=\"/\{team.name_key}/-/settings/webhooks/\{id}/ping\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{webhooks_csrf}\"><button class=\"secondary-button\" type=\"submit\">Ping</button></form>"
            }
            b <+
              "<form class=\"inline-form\" method=\"post\" action=\"/\{team.name_key}/-/settings/webhooks/\{id}/delete\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{webhooks_csrf}\"><input type=\"hidden\" name=\"version\" value=\"\{ver}\"><button class=\"danger-button secondary-button\" type=\"submit\">Delete</button></form></div></td></tr>"
          }
          b <+ "</tbody></table></div></div>"
        }
        b <+ "</section>"
        if can_delete {
          b <+
            "<section class=\"danger-zone\"><div class=\"danger-zone-panel\"><div class=\"danger-zone-row\"><div><h2>Delete organization</h2><p>Permanently delete <strong>\{team.display_name}</strong> (<code>\{team.name_key}</code>) and its secrets, webhooks, invitations, and memberships. All repositories must be deleted or transferred first.</p></div></div><form class=\"form-stack\" method=\"post\" action=\"/\{team.name_key}/-/settings/delete\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{delete_csrf}\"><label class=\"field\" for=\"org-delete-confirmation\"><span>Type <code>\{team.name_key}</code> to confirm</span><input id=\"org-delete-confirmation\" name=\"confirmation\" autocomplete=\"off\" autocapitalize=\"none\" spellcheck=\"false\" required></label><div class=\"form-actions\"><button class=\"danger-button\" type=\"submit\">Delete organization</button></div></form></div></section>"
        }
        b <+ "</section>"
      }
    }),
    current_user=Some(user),
    navigation=@web_ui.TeamNavigation({ ..team, role: actor_role, }, active_tab),
  )
}
