///|
fn parse_optional_days(raw : String?) -> Int64? raise {
  match raw {
    None => None
    Some(value) => {
      let trimmed = value.trim().to_owned()
      if trimmed.is_empty() {
        None
      } else {
        let parsed = @string.parse_int64(trimmed) catch {
          _ =>
            raise @domain.BadRequest(
              message="retention days must be a positive integer",
            )
        }
        guard parsed >= 1L && parsed <= 3650L else {
          raise @domain.BadRequest(
            message="retention days must be between 1 and 3650",
          )
        }
        Some(parsed)
      }
    }
  }
}

///|
fn format_bytes_human(bytes : Int64) -> String {
  if bytes >= 1073741824L {
    let whole = bytes / 1073741824L
    let tenths = bytes % 1073741824L * 10L / 1073741824L
    "\{whole}.\{tenths} GiB (\{bytes} bytes)"
  } else if bytes >= 1048576L {
    let whole = bytes / 1048576L
    let tenths = bytes % 1048576L * 10L / 1048576L
    "\{whole}.\{tenths} MiB (\{bytes} bytes)"
  } else if bytes >= 1024L {
    let whole = bytes / 1024L
    "\{whole} KiB (\{bytes} bytes)"
  } else {
    "\{bytes} bytes"
  }
}

///|
fn opt_days_value(v : Int64?) -> String {
  v.map(n => n.to_string()).unwrap_or("")
}

///|
fn format_retention_setting(v : Int64?) -> String {
  match v {
    Some(days) => "\{days.to_string()} days"
    None => "keep"
  }
}

///|
fn retention_policy_matches(
  a : @runtime.RetentionPolicy,
  b : @runtime.RetentionPolicy,
) -> Bool {
  a.log_retention_days == b.log_retention_days &&
  a.archive_retention_days == b.archive_retention_days &&
  a.ref_retention_days == b.ref_retention_days
}

///|
fn retention_preview_token(
  req : @moonback.Request,
  repository_id : @domain.RepositoryId,
  policy : @runtime.RetentionPolicy,
  usage : @runtime.RetentionUsage,
) -> String raise {
  let scope = "repository-retention-preview:\{repository_id}:\{opt_days_value(policy.log_retention_days)}:\{opt_days_value(policy.archive_retention_days)}:\{opt_days_value(policy.ref_retention_days)}:\{usage.reclaimable_log_attempts}:\{usage.reclaimable_log_bytes}:\{usage.reclaimable_archive_refs}:\{usage.reclaimable_archive_bytes}:\{usage.reclaimable_pipeline_pin_refs}:\{usage.reclaimable_push_event_refs}"
  @web_context.request_form_token(req, scope)
}

///|
fn render_retention_page(
  assets : Map[String, String],
  actor : @domain.CurrentUser,
  scope : @repository.RepositoryScope,
  saved : @runtime.RetentionPolicy,
  preview_policy : @runtime.RetentionPolicy,
  usage : @runtime.RetentionUsage,
  token : String,
  preview_token : String,
  notice~ : String? = None,
  error~ : String? = None,
) -> @moonback.Html {
  let repo = scope.repo
  let base = "\{@web_ui.repo_link(repo)}/settings/retention"
  let log_eff = format_retention_setting(preview_policy.log_retention_days)
  let archive_eff = format_retention_setting(
    preview_policy.archive_retention_days,
  )
  let ref_eff = format_retention_setting(preview_policy.ref_retention_days)
  let diff_note = (effective : Int64?, persisted : Int64?) => {
    if effective == persisted {
      "matches saved policy"
    } else {
      "differs from saved policy (\{format_retention_setting(persisted)})"
    }
  }
  @web_ui.layout(
    "Storage & retention",
    assets,
    Html(b => {
      b <+ "<section class=\"ssh-settings\" data-retention-settings>"
      b <+
        "<nav class=\"ssh-settings-back\" aria-label=\"Settings\"><a href=\"\{@web_ui.repo_link(repo)}/settings/danger-zone\">Repository settings</a></nav>"
      b <+ "<h1>Storage &amp; retention</h1>"
      if notice is Some(msg) {
        b <+ "<p class=\"settings-notice\" role=\"status\">\{msg}</p>"
      }
      if error is Some(msg) {
        b <+ "<p class=\"flash-error\" role=\"alert\">\{msg}</p>"
      }
      b <+ "<p class=\"muted\">\{usage.quota_note}</p>"
      b <+
        "<h2>Current usage</h2><ul><li>Completed runs: <strong>\{usage.completed_runs.to_string()}</strong> (active: \{usage.active_runs.to_string()})</li><li>Stored pipeline logs: <strong>\{format_bytes_human(usage.log_bytes)}</strong></li><li>Saved source archive logical quota: <strong>\{format_bytes_human(usage.archive_logical_bytes)}</strong> used of <strong>\{format_bytes_human(usage.archive_quota_bytes)}</strong> (remaining: <strong>\{format_bytes_human(usage.archive_remaining_bytes)}</strong>)</li><li>Internal Git refs: pipeline pins <strong>\{usage.pipeline_pin_refs.to_string()}</strong>, saved source archives <strong>\{usage.source_archive_refs.to_string()}</strong>, push events <strong>\{usage.push_event_refs.to_string()}</strong>, push bases <strong>\{usage.push_base_refs.to_string()}</strong></li><li>Pending background cleanup journal items: <strong>\{usage.pending_journal_items.to_string()}</strong></li></ul>"
      b <+
        "<h2>Read-only cleanup preview</h2><p class=\"muted\">Preview makes no Git or database changes. Editing any retention value invalidates the current preview until you click Preview cleanup again. Shared archive blobs count as reclaimable only when all live references are removed.</p>"
      b <+
        "<form class=\"form-stack\" method=\"get\" action=\"\{base}\" data-retention-preview-form><label class=\"field\"><span>Log retention (days, blank = keep)</span><input type=\"number\" name=\"log_days\" min=\"1\" max=\"3650\" value=\"\{opt_days_value(preview_policy.log_retention_days)}\" data-retention-preview-input=\"log_days\" data-preview-value=\"\{opt_days_value(preview_policy.log_retention_days)}\"></label><label class=\"field\"><span>Saved source archive retention (days, blank = keep)</span><input type=\"number\" name=\"archive_days\" min=\"1\" max=\"3650\" value=\"\{opt_days_value(preview_policy.archive_retention_days)}\" data-retention-preview-input=\"archive_days\" data-preview-value=\"\{opt_days_value(preview_policy.archive_retention_days)}\"></label><label class=\"field\"><span>Git ref retention (days, blank = keep)</span><input type=\"number\" name=\"ref_days\" min=\"1\" max=\"3650\" value=\"\{opt_days_value(preview_policy.ref_retention_days)}\" data-retention-preview-input=\"ref_days\" data-preview-value=\"\{opt_days_value(preview_policy.ref_retention_days)}\"></label><div class=\"form-actions\"><button type=\"submit\" class=\"secondary-button\">Preview cleanup</button></div></form>"
      b <+
        "<p class=\"flash-error\" role=\"status\" data-retention-stale-notice hidden>Retention values changed since the last preview. Click Preview cleanup to refresh the estimate before running cleanup.</p>"
      b <+ "<div data-retention-preview-summary>"
      b <+
        "<h3>Effective preview parameters</h3><ul><li>Logs: <strong>\{log_eff}</strong> (\{diff_note(preview_policy.log_retention_days, saved.log_retention_days)})</li><li>Saved source archives: <strong>\{archive_eff}</strong> (\{diff_note(preview_policy.archive_retention_days, saved.archive_retention_days)})</li><li>Git refs: <strong>\{ref_eff}</strong> (\{diff_note(preview_policy.ref_retention_days, saved.ref_retention_days)})</li></ul>"
      b <+
        "<ul><li>Reclaimable log bytes: <strong>\{format_bytes_human(usage.reclaimable_log_bytes)}</strong> (\{usage.reclaimable_log_attempts.to_string()} attempts; run results and links remain intact)</li><li>Reclaimable deduplicated archive logical bytes: <strong>\{format_bytes_human(usage.reclaimable_archive_bytes)}</strong> (\{usage.reclaimable_archive_refs.to_string()} archive refs)</li><li>Reclaimable pipeline pin refs: <strong>\{usage.reclaimable_pipeline_pin_refs.to_string()}</strong>; push event/base refs: <strong>\{usage.reclaimable_push_event_refs.to_string()}</strong></li></ul>"
      if !usage.protected_items.is_empty() {
        b <+
          "<h3>Protected items (\{usage.protected_items.length().to_string()})</h3><ul>"
        for i, item in usage.protected_items {
          if i < 50 {
            b <+
              "<li><code>\{item.reference}</code> (\{item.kind}) — \{item.reason}</li>"
          }
        }
        b <+ "</ul>"
      }
      b <+ "</div>"
      b <+
        "<h2>Confirm &amp; run cleanup</h2><form class=\"form-stack\" method=\"post\" action=\"\{base}/cleanup\" data-retention-cleanup-form><input type=\"hidden\" name=\"csrf_token\" value=\"\{token}\"><input type=\"hidden\" name=\"preview_token\" value=\"\{preview_token}\"><input type=\"hidden\" name=\"preview_log_days\" value=\"\{opt_days_value(preview_policy.log_retention_days)}\"><input type=\"hidden\" name=\"preview_archive_days\" value=\"\{opt_days_value(preview_policy.archive_retention_days)}\"><input type=\"hidden\" name=\"preview_ref_days\" value=\"\{opt_days_value(preview_policy.ref_retention_days)}\"><input type=\"hidden\" name=\"log_days\" value=\"\{opt_days_value(preview_policy.log_retention_days)}\" data-retention-cleanup-field=\"log_days\"><input type=\"hidden\" name=\"archive_days\" value=\"\{opt_days_value(preview_policy.archive_retention_days)}\" data-retention-cleanup-field=\"archive_days\"><input type=\"hidden\" name=\"ref_days\" value=\"\{opt_days_value(preview_policy.ref_retention_days)}\" data-retention-cleanup-field=\"ref_days\"><label class=\"field\"><span><input type=\"checkbox\" name=\"confirm_cleanup\" value=\"1\" data-retention-confirm required> Confirm deleting the previewed items above using effective retention (Logs: \{log_eff}, Saved source archives: \{archive_eff}, Git refs: \{ref_eff}; \{usage.reclaimable_log_attempts.to_string()} log attempts, \{usage.reclaimable_archive_refs.to_string()} archive refs, \{usage.reclaimable_pipeline_pin_refs.to_string()} pipeline pins, \{usage.reclaimable_push_event_refs.to_string()} push event refs)</span></label><div class=\"form-actions\"><button type=\"submit\" class=\"danger-button\" data-retention-cleanup-submit>Run cleanup now</button></div></form>"
      b <+
        "<h2>Saved retention policy</h2><form class=\"form-stack\" method=\"post\" action=\"\{base}/policy\"><input type=\"hidden\" name=\"csrf_token\" value=\"\{token}\"><label class=\"field\"><span>Saved log retention (days)</span><input type=\"number\" name=\"log_days\" min=\"1\" max=\"3650\" value=\"\{opt_days_value(saved.log_retention_days)}\"></label><label class=\"field\"><span>Saved source archive retention (days)</span><input type=\"number\" name=\"archive_days\" min=\"1\" max=\"3650\" value=\"\{opt_days_value(saved.archive_retention_days)}\"></label><label class=\"field\"><span>Saved Git ref retention (days)</span><input type=\"number\" name=\"ref_days\" min=\"1\" max=\"3650\" value=\"\{opt_days_value(saved.ref_retention_days)}\"></label><div class=\"form-actions\"><button type=\"submit\">Save policy</button></div></form>"
      b <+ "</section>"
    }),
    current_user=Some(actor),
    navigation=@web_ui.RepositoryNavigation(repo, "danger-zone", true),
  )
}

///|
pub let retention_module : @moonback.Module = Module(ctx => {
  let assets = ctx.require(@web_context.asset_paths_key)
  let pool = ctx.require(@web_context.config_db_pool)
  let root = ctx.require(@web_context.config_root)
  let require_manager = async fn(
    req : @moonback.Request,
  ) -> (@domain.CurrentUser, @repository.RepositoryScope) {
    let actor = @web_context.require_current_user(req)
    let settings = @repository.repository_settings(
      pool,
      actor,
      @web_context.repo_param(req),
    )
    (actor, settings.scope)
  }
  ctx.get("/:owner/:repo/settings/retention", async fn(req, res) {
    let (actor, scope) = require_manager(req)
    let saved = @runtime.repository_retention_policy(pool, scope)
    let has_preview = req.query().has("log_days") ||
      req.query().has("archive_days") ||
      req.query().has("ref_days")
    let preview_policy : @runtime.RetentionPolicy = if has_preview {
      {
        log_retention_days: parse_optional_days(req.query().get("log_days")),
        archive_retention_days: parse_optional_days(
          req.query().get("archive_days"),
        ),
        ref_retention_days: parse_optional_days(req.query().get("ref_days")),
      }
    } else {
      saved
    }
    let (reader, git_dir) = @repository.open_repository_read(
      pool,
      root,
      Some(actor),
      scope,
    )
    defer reader.close()
    let usage = @runtime.inspect_repository_retention(
      pool, scope, git_dir, preview_policy,
    )
    let token = @web_context.request_form_token(
      req,
      "repository-retention:\{scope.id}",
    )
    let preview_token = retention_preview_token(
      req,
      scope.id,
      preview_policy,
      usage,
    )
    let notice = match req.query().get("notice") {
      Some("saved") => Some("Retention policy updated.")
      Some("cleaned") => Some("Retention cleanup completed.")
      _ => None
    }
    res.send_html(
      render_retention_page(
        assets,
        actor,
        scope,
        saved,
        preview_policy,
        usage,
        token,
        preview_token,
        notice~,
      ),
      headers=@web_context.private_page_headers(),
    )
  })
  ctx.post("/:owner/:repo/settings/retention/policy", async fn(req, res) {
    let (actor, scope) = require_manager(req)
    let form = @web_context.protected_form(
      req,
      "repository-retention:\{scope.id}",
    )
    let policy : @runtime.RetentionPolicy = {
      log_retention_days: parse_optional_days(form.get("log_days")),
      archive_retention_days: parse_optional_days(form.get("archive_days")),
      ref_retention_days: parse_optional_days(form.get("ref_days")),
    }
    @runtime.update_repository_retention_policy(pool, scope, actor, policy)
    res.send_void(
      status=303,
      headers=@web_context.private_page_headers(
        location="\{@web_ui.repo_link(scope.repo)}/settings/retention?notice=saved",
      ),
    )
  })
  ctx.post("/:owner/:repo/settings/retention/cleanup", async fn(req, res) {
    let (actor, scope) = require_manager(req)
    let form = @web_context.protected_form(
      req,
      "repository-retention:\{scope.id}",
    )
    let submitted_policy : @runtime.RetentionPolicy = {
      log_retention_days: parse_optional_days(form.get("log_days")),
      archive_retention_days: parse_optional_days(form.get("archive_days")),
      ref_retention_days: parse_optional_days(form.get("ref_days")),
    }
    let previewed_policy : @runtime.RetentionPolicy = {
      log_retention_days: parse_optional_days(form.get("preview_log_days")),
      archive_retention_days: parse_optional_days(
        form.get("preview_archive_days"),
      ),
      ref_retention_days: parse_optional_days(form.get("preview_ref_days")),
    }
    let saved = @runtime.repository_retention_policy(pool, scope)
    let (reader, git_dir) = @repository.open_repository_read(
      pool,
      root,
      Some(actor),
      scope,
    )
    let current_usage = @runtime.inspect_repository_retention(
      pool, scope, git_dir, submitted_policy,
    )
    reader.close()
    let expected_preview_token = retention_preview_token(
      req,
      scope.id,
      submitted_policy,
      current_usage,
    )
    let confirmed = form.get("confirm_cleanup") == Some("1")
    let submitted_preview_token = form.get("preview_token").unwrap_or("")
    let token = @web_context.request_form_token(
      req,
      "repository-retention:\{scope.id}",
    )
    if !retention_policy_matches(submitted_policy, previewed_policy) {
      res.send_html(
        render_retention_page(
          assets,
          actor,
          scope,
          saved,
          submitted_policy,
          current_usage,
          token,
          expected_preview_token,
          error=Some(
            "Retention values changed since the last preview. Review the refreshed preview above and confirm before deleting anything.",
          ),
        ),
        status=400,
        headers=@web_context.private_page_headers(),
      )
      return
    }
    if submitted_preview_token != expected_preview_token {
      res.send_html(
        render_retention_page(
          assets,
          actor,
          scope,
          saved,
          submitted_policy,
          current_usage,
          token,
          expected_preview_token,
          error=Some(
            "Cleanup preview is stale or invalid. Review the refreshed preview above and confirm before deleting anything.",
          ),
        ),
        status=400,
        headers=@web_context.private_page_headers(),
      )
      return
    }
    if !confirmed {
      res.send_html(
        render_retention_page(
          assets,
          actor,
          scope,
          saved,
          submitted_policy,
          current_usage,
          token,
          expected_preview_token,
          error=Some(
            "Confirm the previewed retention cleanup before deleting logs or Git refs.",
          ),
        ),
        status=400,
        headers=@web_context.private_page_headers(),
      )
      return
    }
    ignore(
      @runtime.apply_repository_retention(pool, root, scope, submitted_policy),
    )
    res.send_void(
      status=303,
      headers=@web_context.private_page_headers(
        location="\{@web_ui.repo_link(scope.repo)}/settings/retention?notice=cleaned",
      ),
    )
  })
})
