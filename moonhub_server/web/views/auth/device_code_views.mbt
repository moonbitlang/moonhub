///|
fn device_permission_details(
  permission : @identity.Permission,
) -> (String, String, Bool) {
  match permission {
    Read =>
      (
        "Repository read access", "Browse repositories, issues, merge requests, and CI runs.",
        false,
      )
    Write =>
      (
        "Collaboration writes", "Create and update issues, merge requests, and discussions.",
        false,
      )
    Execute =>
      (
        "Run CI (high privilege)", "Start, rerun, and cancel CI runs. Includes read and collaboration writes.",
        true,
      )
    Merge =>
      (
        "Merge pull requests (high privilege)", "Merge pull requests into target branches. Includes read and collaboration writes.",
        true,
      )
    Ssh =>
      (
        "SSH keys (high privilege)", "Read account data and add or revoke SSH keys.",
        true,
      )
    GitWrite =>
      (
        "Git HTTPS push (high privilege)", "Read and push repository contents over HTTPS.",
        true,
      )
  }
}

///|
fn device_page_layout(
  title : String,
  asset_path_map : Map[String, String],
  actor : @domain.CurrentUser,
  body : @moonback.Html,
) -> @moonback.Html {
  @web_ui.layout(
    title,
    asset_path_map,
    body,
    body_class="auth-main",
    current_user=Some(actor),
    navigation=@web_ui.AccountNavigation("tokens"),
  )
}

///|
fn render_device_code_entry(
  asset_path_map : Map[String, String],
  actor : @domain.CurrentUser,
  csrf : String,
  prefill : String,
  message : String?,
) -> @moonback.Html {
  device_page_layout(
    "Authorize device",
    asset_path_map,
    actor,
    Html(b => {
      b <+ "<section class=\"auth-card\"><h1>Authorize device</h1>"
      b <+
        "<p class=\"muted\">Signed in as \{actor.display_name} (\{actor.name_key}). Enter the code displayed in your terminal to review the requested permissions.</p>"
      if message is Some(message) {
        b <+ "<p class=\"flash-error\" role=\"alert\">\{message}</p>"
      }
      b <+ "<form class=\"form-stack\" method=\"post\" action=\"/-/device\">"
      b <+
        "<input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><input type=\"hidden\" name=\"action\" value=\"lookup\">"
      b <+
        "<label class=\"field\"><span>Device code</span><input name=\"user_code\" value=\"\{prefill}\" placeholder=\"XXXX-XXXX\" autocomplete=\"off\" autocapitalize=\"characters\" spellcheck=\"false\" maxlength=\"16\" required></label>"
      b <+
        "<p class=\"form-actions\"><button type=\"submit\">Continue</button></p></form><p class=\"muted\">You can revoke authorized CLI tokens at any time in <a href=\"/-/settings/tokens\">Account &gt; Access tokens</a>.</p></section>"
    }),
  )
}

///|
fn render_device_code_confirm(
  asset_path_map : Map[String, String],
  actor : @domain.CurrentUser,
  csrf : String,
  user_code : String,
  pending : @identity.DeviceAuthorizationPending,
  message : String?,
) -> @moonback.Html {
  let permissions = pending.permissions.selected().collect()
  let has_high = permissions.iter().any(p => device_permission_details(p).2)
  device_page_layout(
    "Confirm device authorization",
    asset_path_map,
    actor,
    Html(b => {
      b <+ "<section class=\"auth-card\"><h1>Confirm device authorization</h1>"
      b <+
        "<p class=\"muted\">Signed in as \{actor.display_name} (\{actor.name_key}).</p>"
      if message is Some(message) {
        b <+ "<p class=\"flash-error\" role=\"alert\">\{message}</p>"
      }
      b <+
        "<p><strong>\{pending.client_name}</strong> is requesting an access token for device <code>\{pending.device_name}</code> (code <code>\{user_code}</code>).</p>"
      b <+
        "<p class=\"muted\">Only approve if you started this sign-in yourself and the code matches your terminal. Device labels are self-reported by the client.</p>"
      if has_high {
        b <+
          "<p class=\"flash-error\" role=\"alert\">Warning: This request includes high-privilege permissions (CI execution, merging, or SSH key management). Verify that you explicitly requested them.</p>"
      }
      b <+ "<h2>Requested permissions</h2><ul class=\"mr-list\">"
      for p in permissions {
        let (label, detail, _) = device_permission_details(p)
        b <+
          "<li><strong>\{label}</strong><p class=\"muted\">\{detail}</p></li>"
      }
      b <+
        "</ul><p class=\"muted\">Token lifetime: <strong>\{pending.expires_days.to_string()} days</strong>. Repository roles still apply. You can revoke this token in <a href=\"/-/settings/tokens\">Account &gt; Access tokens</a>.</p><div class=\"form-actions\">"
      b <+
        "<form method=\"post\" action=\"/-/device\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><input type=\"hidden\" name=\"user_code\" value=\"\{user_code}\"><input type=\"hidden\" name=\"action\" value=\"approve\"><button type=\"submit\">Approve</button></form>"
      b <+
        "<form method=\"post\" action=\"/-/device\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{csrf}\"><input type=\"hidden\" name=\"user_code\" value=\"\{user_code}\"><input type=\"hidden\" name=\"action\" value=\"deny\"><button class=\"danger-button secondary-button\" type=\"submit\">Deny</button></form></div></section>"
    }),
  )
}

///|
fn render_device_code_done(
  asset_path_map : Map[String, String],
  actor : @domain.CurrentUser,
  approved~ : Bool,
) -> @moonback.Html {
  let title = if approved {
    "Device authorized"
  } else {
    "Authorization denied"
  }
  device_page_layout(
    title,
    asset_path_map,
    actor,
    Html(b => {
      b <+ "<section class=\"auth-card\"><h1>\{title}</h1>"
      if approved {
        b <+
          "<p role=\"status\">Your device has been authorized. You can close this window and return to your terminal.</p><p class=\"muted\">Manage or revoke this token at any time in <a href=\"/-/settings/tokens\">Account &gt; Access tokens</a>.</p>"
      } else {
        b <+
          "<p role=\"status\">The device authorization request was denied. No access token was issued.</p>"
      }
      b <+ "</section>"
    }),
  )
}
