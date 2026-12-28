///|
const REGISTRATION_CODES_PATH : String = "/-/admin/settings/registration-codes"

///|
priv struct RegistrationCodeFilters {
  query : String
  status : String
  page : Int64
}

///|
fn registration_code_filters(
  req : @moonback.Request,
) -> RegistrationCodeFilters {
  let params = req.query()
  let status = params.get("status").unwrap_or("")
  let query = params.get("q").unwrap_or("").trim().to_owned()
  let page = @string.parse_int64(params.get("page").unwrap_or("1")) catch {
    _ => 1L
  }
  {
    query,
    status: if ["available", "used", "expired", "revoked"].contains(status) {
      status
    } else {
      ""
    },
    page: page.max(1L),
  }
}

///|
fn RegistrationCodeFilters::url(
  self : RegistrationCodeFilters,
  path : String,
  page~ : Int64 = self.page,
  extra~ : String = "",
) -> String {
  let params : Array[String] = []
  if !self.query.is_empty() {
    params.push("q=" + @web_context.url_escape_path(self.query))
  }
  if !self.status.is_empty() {
    params.push("status=" + self.status)
  }
  if page > 1L {
    params.push("page=" + page.to_string())
  }
  if !extra.is_empty() {
    params.push(extra)
  }
  if params.is_empty() {
    path
  } else {
    path + "?" + params.join("&")
  }
}

///|
fn registration_code_id(
  req : @moonback.Request,
) -> Int64 raise @domain.AppError {
  @string.parse_int64(@web_context.required_param(req, "code", "code ID")) catch {
    _ => raise @domain.NotFound(message="registration code not found")
  }
}

///|
let registration_codes_module : @moonback.Module = Module(ctx => {
  let assets = ctx.require(@web_context.asset_paths_key)
  let pool = ctx.require(@web_context.config_db_pool)
  ctx.get(REGISTRATION_CODES_PATH, async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    guard actor.is_site_admin else {
      raise @domain.Forbidden(message="site administrator required")
    }
    let filters = registration_code_filters(req)
    let html = if req.query().get("new") == Some("1") {
      render_new_registration_codes(
        assets,
        actor,
        @web_context.request_form_token(req, REGISTRATION_CODES_PATH),
        filters,
        "1",
        "",
        None,
      )
    } else {
      let results = @identity.list_registration_codes(
        pool,
        actor,
        query=filters.query,
        status=filters.status,
        page=filters.page,
      )
      let count = @string.parse_int(req.query().get("generated").unwrap_or("")) catch {
        _ => 0
      }
      render_registration_codes(
        assets,
        actor,
        results,
        { ..filters, page: results.page, },
        count,
      )
    }
    res.send_html(html, headers=@web_context.private_page_headers())
  })
  ctx.post(REGISTRATION_CODES_PATH, async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    guard actor.is_site_admin else {
      raise @domain.Forbidden(message="site administrator required")
    }
    let form = @web_context.protected_form(req, REGISTRATION_CODES_PATH)
    let count = form.get("count").unwrap_or("")
    let mnemonic = form.get("mnemonic").unwrap_or("")
    let number = @string.parse_int(count) catch { _ => 0 }
    @identity.generate_registration_codes(pool, actor, number, mnemonic) catch {
      @domain.BadRequest(message~) => {
        res.send_html(
          render_new_registration_codes(
            assets,
            actor,
            @web_context.request_form_token(req, REGISTRATION_CODES_PATH),
            registration_code_filters(req),
            count,
            mnemonic,
            Some(message),
          ),
          status=400,
          headers=@web_context.private_page_headers(),
        )
        return
      }
      err => raise err
    }
    res.send_void(
      status=303,
      headers=@web_context.private_page_headers(
        location="\{REGISTRATION_CODES_PATH}?generated=\{number}",
      ),
    )
  })
  ctx.get(REGISTRATION_CODES_PATH + "/:code", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    let code = @identity.get_registration_code(
      pool,
      actor,
      registration_code_id(req),
    )
    res.send_html(
      render_manage_registration_code(
        assets,
        actor,
        code,
        registration_code_filters(req),
        @web_context.request_form_token(req, REGISTRATION_CODES_PATH),
        code.mnemonic,
        req.query().get("revoke") == Some("1"),
        req.query().get("saved") == Some("1"),
        None,
      ),
      headers=@web_context.private_page_headers(),
    )
  })
  ctx.post(REGISTRATION_CODES_PATH + "/:code", async fn(req, res) {
    let actor = @web_context.require_current_user(req)
    guard actor.is_site_admin else {
      raise @domain.Forbidden(message="site administrator required")
    }
    let form = @web_context.protected_form(req, REGISTRATION_CODES_PATH)
    let id = registration_code_id(req)
    let filters = registration_code_filters(req)
    let path = "\{REGISTRATION_CODES_PATH}/\{id}"
    let location = match form.get("operation") {
      Some("save") => {
        let mnemonic = form.get("mnemonic").unwrap_or("")
        @identity.set_registration_code_mnemonic(pool, actor, id, mnemonic) catch {
          @domain.BadRequest(message~) => {
            let code = @identity.get_registration_code(pool, actor, id)
            res.send_html(
              render_manage_registration_code(
                assets,
                actor,
                code,
                filters,
                @web_context.request_form_token(req, REGISTRATION_CODES_PATH),
                mnemonic,
                false,
                false,
                Some(message),
              ),
              status=400,
              headers=@web_context.private_page_headers(),
            )
            return
          }
          err => raise err
        }
        filters.url(path, extra="saved=1")
      }
      Some("revoke") => {
        @identity.revoke_registration_code(pool, actor, id)
        filters.url(path)
      }
      _ => raise @domain.BadRequest(message="invalid code action")
    }
    res.send_void(
      status=303,
      headers=@web_context.private_page_headers(location~),
    )
  })
})

///|
fn registration_code_status(
  code : @identity.RegistrationCode,
) -> @moonback.Html {
  let (state, tone) = match code.status {
    "Available" => ("available", @web_ui.Passed)
    "Used" => ("used", @web_ui.Accent)
    "Expired" => ("expired", @web_ui.Neutral)
    "Revoked" => ("revoked", @web_ui.Neutral)
    _ => ("unknown", @web_ui.Neutral)
  }
  @web_ui.status_badge(state, code.status, tone)
}

///|
fn registration_code_value(code : @identity.RegistrationCode) -> @moonback.Html {
  Html(b => {
    let target = "registration-code-" + code.id.to_string()
    b <+
      $|<code id="\{target}" class="registration-code-value">\{code.code}</code>
  })
}

///|
fn render_registration_codes(
  assets : Map[String, String],
  actor : @domain.CurrentUser,
  results : @identity.RegistrationCodePage,
  filters : RegistrationCodeFilters,
  generated : Int32,
) -> @moonback.Html {
  @web_ui.layout(
    "Registration codes",
    assets,
    Html(b => {
      let filtered = !filters.query.is_empty() || !filters.status.is_empty()
      b <+
        $|<section class="page-heading page-heading--actions"><div><h1>Registration codes</h1>
        $|<p class="page-subtitle">Give new users one-time access to register. Codes expire after seven days.</p></div>
        $|<a class="button-link" href="\{filters.url(REGISTRATION_CODES_PATH, extra="new=1")}"><span class="ui-icon" data-icon="plus" aria-hidden="true"></span>Generate codes</a></section>
      if generated > 0 && generated <= 100 {
        let label = if generated == 1 { "code" } else { "codes" }
        b <+
          $|<p class="settings-success" role="status">\{generated.to_string()} \{label} generated.</p>
      }
      if filtered || results.total > 0L {
        b <+
          $|<section class="registration-code-directory" aria-label="Generated codes">
          $|<search>
          $|<form class="registration-code-filters" method="get" action="\{REGISTRATION_CODES_PATH}" aria-label="Filter registration codes">
          $|<label class="field" for="registration-filter-query"><span>Search codes</span>
          $|<input id="registration-filter-query" type="search" name="q" placeholder="Mnemonic or username" maxlength="120" value="\{filters.query}"></label>
          $|<div class="field"><label for="registration-filter-status">Status</label><select id="registration-filter-status" name="status">
        for
          (value, label) in [
            ("", "All statuses"),
            ("available", "Available"),
            ("used", "Used"),
            ("expired", "Expired"),
            ("revoked", "Revoked"),
          ] {
          b <+
            $|<option value="\{value}"
          if value == filters.status {
            b <+ " selected"
          }
          b <+
            $|>\{label}</option>
        }
        b <+
          #|</select></div>
          #|<div class="registration-filter-actions"><button type="submit" class="secondary-button">Apply filters</button>
        if filtered {
          b <+
            $|<a href="\{REGISTRATION_CODES_PATH}">Clear filters</a>
        }
        b <+ "</div></form></search>"
        if results.codes.is_empty() {
          b <+
            #|<div class="registration-code-empty"><h2>No matching codes</h2><p>Try another mnemonic, username, or status.</p></div>
        } else {
          b <+ "<ul class=\"registration-code-list\">"
          for code in results.codes {
            let target = "registration-code-" + code.id.to_string()
            let path = "\{REGISTRATION_CODES_PATH}/\{code.id}"
            let name = if code.mnemonic.is_empty() {
              "No mnemonic"
            } else {
              code.mnemonic
            }
            b <+
              $|<li class="registration-code-row"><div class="registration-code-identity">
              $|<strong>\{name}</strong>\{registration_code_value(code)}</div>
              $|<div class="registration-code-state">\{registration_code_status(code)}</div>
              $|<dl class="registration-code-meta"><div><dt>Expires</dt><dd>\{@web_ui.timestamp(code.expires_at, relative=code.status == "Available")}</dd></div>
              $|<div><dt>Used by</dt><dd>\{code.redeemed_by.unwrap_or("—")}</dd></div></dl>
              $|<div class="registration-code-actions">
            if code.status == "Available" {
              b <+
                $|<span class="registration-code-copy"><button type="button" class="icon-button" command="--copy-registration-code" commandfor="\{target}" data-registration-code-copy aria-label="Copy invitation code" title="Copy invitation code" hidden><span class="ui-icon" data-icon="copy" aria-hidden="true"></span></button><span class="registration-copy-feedback" role="status"></span></span>
            }
            b <+
              $|<a href="\{filters.url(path)}" class="secondary-button button-link">Manage</a></div></li>
          }
          let last = results.first + results.codes.length().to_int64() - 1L
          let range = if results.first == last {
            last.to_string()
          } else {
            "\{results.first}–\{last}"
          }
          let label = if results.total == 1L { "code" } else { "codes" }
          b <+
            $|</ul><footer class="registration-code-footer"><p class="list-total">Showing \{range} of \{results.total.to_string()} \{label}</p>
          if results.pages > 1L {
            b <+
              #|<nav aria-label="Registration code pages">
            if results.page > 1L {
              b <+
                $|<a class="secondary-button button-link" rel="prev" href="\{filters.url(REGISTRATION_CODES_PATH, page=results.page - 1L)}">Previous</a>
            }
            if results.page < results.pages {
              b <+
                $|<a class="secondary-button button-link" rel="next" href="\{filters.url(REGISTRATION_CODES_PATH, page=results.page + 1L)}">Next</a>
            }
            b <+ "</nav>"
          }
          b <+ "</footer>"
        }
        b <+ "</section>"
      } else {
        b <+
          #|<section class="registration-code-directory registration-code-empty"><h2>No registration codes yet</h2><p>Generate a code to let someone create an account.</p></section>
      }
    }),
    current_user=Some(actor),
    navigation=@web_ui.SiteNavigation("registration-codes"),
  )
}

///|
fn render_new_registration_codes(
  assets : Map[String, String],
  actor : @domain.CurrentUser,
  csrf : String,
  filters : RegistrationCodeFilters,
  count : String,
  mnemonic : String,
  error : String?,
) -> @moonback.Html {
  let back = filters.url(REGISTRATION_CODES_PATH)
  @web_ui.layout(
    "Generate registration codes",
    assets,
    Html(b => {
      b <+
        $|<section class="registration-code-editor"><p class="registration-code-back"><a href="\{back}">Registration codes</a></p>
        $|<div class="page-heading"><div><h1>Generate registration codes</h1>
        $|<p class="page-subtitle">Each code can be used once and expires after seven days.</p></div></div>
      if error is Some(message) {
        b <+
          $|<p class="flash-error" role="alert" autofocus tabindex="-1">\{message}</p>
      }
      b <+
        $|<form class="form-stack" method="post" action="\{filters.url(REGISTRATION_CODES_PATH)}">
        $|<input type="hidden" name="csrf_token" value="\{csrf}">
        $|<div class="field registration-code-count"><label for="registration-code-count">Number of codes</label><input id="registration-code-count" type="number" name="count" min="1" max="100" value="\{count}" required aria-describedby="registration-count-hint"><small id="registration-count-hint">Generate up to 100 codes at once.</small></div>
        $|<div class="field"><label for="registration-code-mnemonic">Mnemonic (optional)</label><input id="registration-code-mnemonic" name="mnemonic" maxlength="120" value="\{mnemonic}" aria-describedby="registration-mnemonic-hint"><small id="registration-mnemonic-hint">Use a short label to find this batch later. You can edit each code’s mnemonic after generating it.</small></div>
        $|<p class="form-actions"><button type="submit">Generate codes</button><a class="button-link secondary-button" href="\{back}">Cancel</a></p></form></section>
    }),
    current_user=Some(actor),
    navigation=@web_ui.SiteNavigation("registration-codes"),
  )
}

///|
fn render_manage_registration_code(
  assets : Map[String, String],
  actor : @domain.CurrentUser,
  code : @identity.RegistrationCode,
  filters : RegistrationCodeFilters,
  csrf : String,
  mnemonic : String,
  confirming_revoke : Bool,
  saved : Bool,
  error : String?,
) -> @moonback.Html {
  let path = "\{REGISTRATION_CODES_PATH}/\{code.id}"
  let edit_url = filters.url(path)
  let revoke = confirming_revoke && code.status == "Available"
  let heading = if revoke {
    "Revoke registration code"
  } else {
    "Manage registration code"
  }
  @web_ui.layout(
    heading,
    assets,
    Html(b => {
      b <+
        $|<section class="registration-code-editor"><p class="registration-code-back"><a href="\{filters.url(REGISTRATION_CODES_PATH)}">Registration codes</a></p>
        $|<div class="page-heading"><h1>\{heading}</h1></div>
        $|<div class="registration-code-detail">\{registration_code_value(code)}\{registration_code_status(code)}</div>
      if saved {
        b <+
          #|<p class="settings-success" role="status">Mnemonic saved.</p>
      }
      if error is Some(message) {
        b <+
          $|<p class="flash-error" role="alert" autofocus tabindex="-1">\{message}</p>
      }
      if revoke {
        b <+
          $|<form class="form-stack" method="post" action="\{edit_url}">
          $|<input type="hidden" name="csrf_token" value="\{csrf}">
          $|<p>Anyone who received this code will need a new one to register.</p>
          $|<p class="form-actions"><button class="danger-button" type="submit" name="operation" value="revoke">Revoke code</button><a class="button-link secondary-button" href="\{edit_url}">Cancel</a></p></form>
      } else {
        b <+
          $|<form class="form-stack" method="post" action="\{edit_url}">
          $|<input type="hidden" name="csrf_token" value="\{csrf}">
          $|<label class="field" for="edit-code-mnemonic"><span>Mnemonic (optional)</span><input id="edit-code-mnemonic" name="mnemonic" maxlength="120" value="\{mnemonic}"></label>
          $|<p class="form-actions"><button type="submit" name="operation" value="save">Save mnemonic</button><a class="button-link secondary-button" href="\{filters.url(REGISTRATION_CODES_PATH)}">Back to codes</a></p></form>
        if code.status == "Available" {
          b <+
            $|<section class="registration-code-revoke"><h2>Revoke this code</h2><p>Stop this code from being used to create an account.</p><a class="button-link secondary-button danger-button" href="\{filters.url(path, extra="revoke=1")}">Revoke code</a></section>
        }
      }
      b <+ "</section>"
    }),
    current_user=Some(actor),
    navigation=@web_ui.SiteNavigation("registration-codes"),
  )
}
