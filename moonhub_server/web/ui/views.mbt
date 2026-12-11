///|
pub fn layout(
  title : String,
  asset_path_map : Map[String, String],
  body : @moonback.Html,
  head_end~ : @moonback.Html = @moonback.Html::raw(""),
  header_content~ : @moonback.Html? = None,
  body_class~ : String = "",
  sidebar_content~ : @moonback.Html? = None,
  current_user~ : @domain.CurrentUser? = None,
  navigation~ : PageNavigation = WorkspaceNavigation("repositories"),
) -> @moonback.Html {
  let stylesheet_head = @web_assets.app_styles_head(asset_path_map)
  let shell_script = @web_assets.vite_manifest_entry_path(
    asset_path_map, "src/app-shell.ts",
  )
  let shell = current_user is Some(_) ||
    navigation is RepositoryNavigation(_, _, _)
  let sidebar = shell &&
    !(navigation
    is RepositoryNavigation(
      _,
      "files-root"
      | "files"
      | "commits"
      | "pull-detail"
      | "issues-detail"
      | "pipeline-variables"
      | "pipeline-detail",
      _,
    ))
  let collapsible = sidebar &&
    !(navigation is RepositoryNavigation(_, active, _) &&
    is_repository_settings(active))
  let header = render_site_header(
    current_user, navigation, shell, sidebar, header_content,
  )
  let repository_page = navigation is RepositoryNavigation(_, _, _)
  let main_class = if body_class.is_empty() {
    "page"
  } else {
    "page \{body_class}"
  }
  let time_zone = current_user
    .map(user => user.time_zone.unwrap_or(""))
    .unwrap_or("")
  Html(b => {
    b <+
      $|<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">\{stylesheet_head}<title>\{title} · moonhub</title><script id="sidebar-preference">if(\{shell.to_string()})document.documentElement.dataset.uiEnhanced='true';try{if(\{collapsible.to_string()}&&localStorage.getItem('moonhub.sidebar')==='collapsed')document.documentElement.dataset.sidebarCollapsed='true'}catch{}</script><script type="module" src="\{shell_script}" onerror="document.documentElement.removeAttribute('data-ui-enhanced');document.documentElement.removeAttribute('data-sidebar-collapsed')"></script>\{head_end}</head><body><a class="skip-link" href="#main-content">Skip to content</a>\{header}\{render_repository_tabs(navigation)}
    if shell {
      b <+
        "<div class=\"workspace-shell\{if repository_page { " repository-shell" } else { "" }}\{if sidebar { "" } else { " workspace-shell--full-width" }}\">"
      if sidebar {
        b <+
          "\{render_sidebar(navigation, current_user, sidebar_content, collapsible)}"
      }
    }
    b <+
      "<main id=\"main-content\" data-time-zone=\"\{time_zone}\" class=\"\{main_class}\" tabindex=\"-1\">\{body}</main>"
    if shell {
      b <+ "</div>"
    }
    b <+ "</body></html>"
  })
}

///|
fn render_site_header(
  current_user : @domain.CurrentUser?,
  navigation : PageNavigation,
  shell : Bool,
  sidebar : Bool,
  content : @moonback.Html?,
) -> @moonback.Html {
  Html(b => {
    b <+
      "<header class=\"site-header\{if content is Some(_) { " site-header--diff" } else { "" }}\"><div class=\"site-header__inner\">"
    b <+ "\{render_global_navigation(current_user)}"
    if content is Some(content) {
      b <+
        "<a class=\"brand\" href=\"/\" aria-label=\"moonhub home\" title=\"MoonHub\"><span class=\"brand-mark\"><span class=\"ui-icon\" data-icon=\"moon\" aria-hidden=\"true\"></span></span><span class=\"brand-label\">moonhub</span></a>\{content}"
    } else {
      b <+ "<div class=\"brand-area\">"
      if sidebar {
        b <+
          "<button class=\"icon-button mobile-menu-button\" type=\"button\" data-sidebar-open aria-label=\"Open navigation\" title=\"Open navigation\" aria-controls=\"app-sidebar\" aria-expanded=\"false\" hidden inert><span class=\"ui-icon\" data-icon=\"menu\" aria-hidden=\"true\"></span></button>"
      }
      b <+
        "<a class=\"brand\" href=\"/\" aria-label=\"moonhub home\"><span class=\"brand-mark\"><span class=\"ui-icon\" data-icon=\"moon\" aria-hidden=\"true\"></span></span>"
      if !(navigation is RepositoryNavigation(_, _, _)) {
        b <+ "<span class=\"brand-label\">moonhub</span>"
      }
      b <+ "</a></div>"
      if shell {
        b <+ "\{render_breadcrumbs(navigation)}"
      }
    }
    if current_user is Some(user) {
      if content is None {
        b <+
          "<a class=\"header-inbox\" href=\"/-/notifications\" aria-label=\"Inbox\" title=\"Inbox\"><span class=\"ui-icon\" data-icon=\"mail\" aria-hidden=\"true\"></span><span>Inbox</span><span class=\"count-badge\" data-inbox-count hidden></span></a>"
      }
      b <+
        "<details class=\"account-menu\" data-dismissable><summary aria-label=\"Account menu\" title=\"Account menu\"><span class=\"avatar\" aria-hidden=\"true\">\{user.name_key[:1].to_owned().to_upper()}</span><span class=\"account-name\">\{user.display_name}</span><span class=\"ui-icon\" data-icon=\"chevron-down\" aria-hidden=\"true\"></span></summary><div class=\"account-menu-panel\"><div class=\"account-identity\"><strong>\{user.display_name}</strong><span>\{user.name_key}</span></div><a href=\"/-/settings/profile\"><span class=\"ui-icon\" data-icon=\"user\" aria-hidden=\"true\"></span>Profile</a><a href=\"/-/settings/ssh-keys\"><span class=\"ui-icon\" data-icon=\"key\" aria-hidden=\"true\"></span>SSH keys</a><a href=\"/-/settings/tokens\"><span class=\"ui-icon\" data-icon=\"key\" aria-hidden=\"true\"></span>Access tokens</a><a href=\"/-/change-password\"><span class=\"ui-icon\" data-icon=\"lock\" aria-hidden=\"true\"></span>Change password</a>"
      if user.is_site_admin {
        b <+
          "<a href=\"/-/admin/settings/ssh\" aria-label=\"Site settings\"><span class=\"ui-icon\" data-icon=\"settings\" aria-hidden=\"true\"></span>Site settings</a>"
      }
      b <+
        "<form class=\"logout-form\" method=\"post\" action=\"/-/logout\"><button class=\"logout-button\" type=\"submit\"><span class=\"ui-icon\" data-icon=\"log-out\" aria-hidden=\"true\"></span>Sign out</button></form></div></details>"
    } else {
      b <+
        "<a class=\"header-sign-in button-link secondary-button\" href=\"/-/login\">Sign in</a>"
    }
    b <+ "</div></header>"
  })
}

///|
pub fn repo_link(repo : @domain.RepoId) -> String {
  "/\{repo.path()}"
}

///|
pub fn render_repo_nav(
  repo : @domain.RepoId,
  rev : String,
  clone_url : String?,
  https_url~ : String? = None,
  controls? : @moonback.Html,
) -> @moonback.Html {
  let clone_menu : @moonback.Html = Html(b => {
    b <+
      "<details class=\"repo-clone\" data-dismissable><summary><span class=\"ui-icon\" data-icon=\"code\" aria-hidden=\"true\"></span>Code<span class=\"ui-icon\" data-icon=\"chevron-down\" data-clone-icon=\"chevron\" aria-hidden=\"true\"></span></summary><div class=\"repo-clone-panel\">"
    for (protocol, address) in [("HTTPS", https_url), ("SSH", clone_url)] {
      if address is Some(url) {
        let id = "repo-clone-url-" + protocol.to_lower()
        b <+
          "<div data-clone-address=\"\{protocol}\"><label class=\"repo-clone-label\" for=\"\{id}\">Clone with \{protocol}</label><div class=\"repo-clone-field\"><input id=\"\{id}\" class=\"path\" data-clone-url value=\"\{url}\" readonly spellcheck=\"false\"><button type=\"button\" class=\"repo-copy-button\" data-clone-copy command=\"--copy\" commandfor=\"\{id}\" title=\"Copy \{protocol} URL\" aria-label=\"Copy \{protocol} URL\" disabled><span class=\"ui-icon\" data-icon=\"copy\" data-clone-icon=\"copy\" aria-hidden=\"true\"></span></button></div></div>"
      }
    }
    if clone_url is None && https_url is None {
      b <+ "<p class=\"muted\">SSH clone address is not configured.</p>"
    } else {
      b <+
        "<p class=\"repo-clone-status\" data-clone-status role=\"status\"></p>"
    }
    b <+ "</div></details>"
  })
  Html(b => {
    let base = repo_link(repo)
    b <+
      "<div class=\"repo-header\"><div class=\"repo-heading\"><div class=\"repo-title-group\"><span class=\"repository-icon\"><span class=\"ui-icon\" data-icon=\"book-open\" aria-hidden=\"true\"></span></span><h1 class=\"repo-title\">\{repo.name}</h1></div>"
    if controls is Some(controls) {
      b <+ "</div><div class=\"code-toolbar\">\{controls}\{clone_menu}</div>"
    } else {
      b <+ "\{clone_menu}</div>"
    }
    b <+
      "<div class=\"repo-context-line\"><a href=\"\{base}\">\{repo.path()}</a><span class=\"branch-label\"><span class=\"ui-icon\" data-icon=\"git-branch\" aria-hidden=\"true\"></span>\{rev}</span></div></div>"
  })
}

///|
pub fn form_error(message : String) -> @moonback.Html {
  Html(b => {
    b <+
      "<p class=\"flash-error\" tabindex=\"-1\" autofocus><span role=\"alert\">\{message}</span></p>"
  })
}

///|
pub fn render_error(
  status : Int32,
  message : String,
  asset_path_map : Map[String, String],
  current_user~ : @domain.CurrentUser? = None,
) -> @moonback.Html {
  let status_text = status.to_string()
  layout(
    "\{status} \{message}",
    asset_path_map,
    Html(b => {
      b <+
        "<section class=\"error-page\"><p class=\"error-code\">\{status_text}</p><h1 class=\"err\">\{message}</h1><p><a class=\"button-link secondary-button\" href=\"/\">Back to repositories</a></p></section>"
    }),
    current_user~,
  )
}
