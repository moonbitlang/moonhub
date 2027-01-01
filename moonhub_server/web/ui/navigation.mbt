///|
pub(all) enum PageNavigation {
  WorkspaceNavigation(String)
  TeamNavigation(@identity.TeamSummary, String)
  PublicTeamNavigation(@identity.TeamSummary)
  PersonalNavigation(@identity.TeamSummary)
  RepositoryNavigation(@domain.RepoId, String, Bool)
  AccountNavigation(String)
  SiteNavigation(String)
}

///|
fn is_repository_settings(active : String) -> Bool {
  active
  is ("settings"
  | "collaborators"
  | "action-settings"
  | "secrets"
  | "variables"
  | "mirrors"
  | "webhooks"
  | "deploy-keys"
  | "danger-zone")
}

///|
fn repository_section(active : String, manager : Bool) -> String {
  if manager && is_repository_settings(active) {
    "settings"
  } else if active.has_prefix("issues") {
    "issues"
  } else if active == "merge-requests" || active.has_prefix("pull-") {
    "merge-requests"
  } else if active
    is ("pipelines"
    | "pipeline-runs"
    | "pipeline-events"
    | "pipeline-detail"
    | "pipeline-variables"
    | "variables") {
    "pipelines"
  } else {
    "code"
  }
}

///|
/// A user's own namespace is not a team in the product, so it never uses the
/// team views, labels, or sections.
pub fn namespace_navigation(
  team : @identity.TeamSummary,
  active : String,
) -> PageNavigation {
  if team.kind == "personal" {
    PersonalNavigation(team)
  } else {
    TeamNavigation(team, active)
  }
}

///|
/// Accessible name for a link that leaves a page back to its namespace.
pub fn namespace_back_label(team : @identity.TeamSummary) -> String {
  if team.kind == "personal" {
    "Repositories"
  } else {
    "Organization"
  }
}

///|
fn render_navigation_item(
  href : String,
  label : String,
  icon : String,
  active : Bool,
) -> @moonback.Html {
  Html(b => {
    b <+
      "<a class=\"nav-item\" href=\"\{href}\" aria-label=\"\{label}\" title=\"\{label}\""
    if active {
      b <+ " aria-current=\"page\""
    }
    b <+
      "><span class=\"ui-icon\" data-icon=\"\{icon}\" aria-hidden=\"true\"></span><span class=\"nav-label\">\{label}</span></a>"
  })
}

///|
pub fn render_breadcrumb_trail(
  items : Array[(String, String?)],
  label~ : String = "Breadcrumb",
  file_path~ : Bool = false,
  slash_separator~ : Bool = false,
  current_page~ : Bool = true,
) -> @moonback.Html {
  Html(b => {
    b <+
      "<nav class=\"breadcrumbs\{if file_path { " file-breadcrumbs" } else { "" }}\" aria-label=\"\{label}\"><ol>"
    for i, (text, href) in items {
      let current = current_page && i == items.length() - 1
      b <+ "<li>"
      if i > 0 {
        if file_path || slash_separator {
          b <+ "<span class=\"breadcrumb-slash\" aria-hidden=\"true\">/</span>"
        } else {
          b <+
            "<span class=\"ui-icon breadcrumb-separator\" data-icon=\"chevron-right\" aria-hidden=\"true\"></span>"
        }
      }
      if current && file_path {
        b <+ "<h2 aria-current=\"page\">"
      }
      if href is Some(href) {
        b <+ "<a href=\"\{href}\" title=\"\{text}\""
        if current {
          b <+ " aria-current=\"page\""
        }
        b <+ ">"
      } else {
        b <+ "<span class=\"breadcrumb-label\""
        if current && !file_path {
          b <+ " aria-current=\"page\""
        }
        b <+ ">"
      }
      b <+ "\{text}"
      if href is Some(_) {
        b <+ "</a>"
      } else {
        b <+ "</span>"
      }
      if current && file_path {
        b <+ "</h2>"
      }
      b <+ "</li>"
    }
    b <+ "</ol></nav>"
  })
}

///|
fn render_breadcrumbs(navigation : PageNavigation) -> @moonback.Html {
  let items : Array[(String, String?)] = match navigation {
    WorkspaceNavigation(section) => {
      let (label, href) = match section {
        "orgs" | "teams" => ("Organizations", "/-/orgs")
        "notifications" => ("Inbox", "/-/notifications")
        _ => ("Repositories", "/")
      }
      [("Workspace", Some("/")), (label, Some(href))]
    }
    TeamNavigation(team, active) => {
      let label = match active {
        "teams" => "Teams"
        "members" => "Members"
        "invitations" => "Invitations"
        "settings" => "Settings"
        _ => "Repositories"
      }
      [
        ("Organizations", Some("/-/orgs")),
        (team.display_name, Some("/\{team.name_key}")),
        (label, Some("/\{team.name_key}?tab=\{active}")),
      ]
    }
    PublicTeamNavigation(team) | PersonalNavigation(team) =>
      [("Workspace", Some("/")), (team.display_name, Some("/\{team.name_key}"))]
    RepositoryNavigation(repo, "files-root" | "files" as active, _) =>
      [
        (repo.owner, Some("/\{repo.owner}")),
        (
          repo.name,
          if active == "files-root" {
            None
          } else {
            Some(repo_link(repo))
          },
        ),
      ]
    RepositoryNavigation(repo, "settings", _) =>
      [
        (repo.name, Some(repo_link(repo))),
        ("Settings", None),
        ("Branch protection", None),
      ]
    RepositoryNavigation(repo, active, _) => {
      let base = repo_link(repo)
      let (label, suffix) = match active {
        "commits" => ("Commits", "/commits")
        "issues" | "issues-assigned" | "issues-detail" => ("Issues", "/issues")
        "merge-requests" | "pull-author" | "pull-reviews" | "pull-detail" =>
          ("Pull requests", "/merge-requests")
        "pipelines"
        | "pipeline-runs"
        | "pipeline-events"
        | "pipeline-detail"
        | "pipeline-variables" => ("Actions", "/pipelines")
        "action-settings" =>
          ("Actions configuration", "/pipelines?tab=settings")
        "collaborators" => ("Collaborators", "/settings/collaborators")
        "mirrors" => ("Mirrors", "/settings/mirrors")
        "releases" => ("Releases", "/releases")
        "webhooks" => ("Webhooks", "/settings/webhooks")
        "deploy-keys" => ("Deploy keys", "/settings/deploy-keys")
        "secrets" => ("Repository secrets", "/settings/secrets")
        "variables" => ("Repository variables", "/settings/variables")
        "danger-zone" => ("Danger Zone", "/settings/danger-zone")
        _ => ("Files", "")
      }
      [
        (repo.owner, Some("/\{repo.owner}")),
        (repo.name, Some(base)),
        (label, Some(base + suffix)),
      ]
    }
    AccountNavigation(active) => {
      let (label, href) = match active {
        "ssh-keys" => ("SSH keys", "/-/settings/ssh-keys")
        "password" => ("Password", "/-/change-password")
        "tokens" => ("Access tokens", "/-/settings/tokens")
        _ => ("Profile", "/-/settings/profile")
      }
      [
        ("Account", Some("/-/settings/profile")),
        ("Settings", Some("/-/settings/profile")),
        (label, Some(href)),
      ]
    }
    SiteNavigation(active) => {
      let (label, href) = match active {
        "mail" => ("Email delivery", "/-/admin/settings/mail")
        "users" => ("Users", "/-/admin/settings/users")
        "registration-codes" =>
          ("Registration codes", "/-/admin/settings/registration-codes")
        "metrics" => ("Performance", "/-/admin/settings/metrics")
        "pipeline-providers" =>
          ("Pipeline providers", "/-/admin/pipelines/providers")
        _ => ("SSH access", "/-/admin/settings/ssh")
      }
      [
        ("Administration", Some("/-/admin/settings/ssh")),
        ("Site settings", Some("/-/admin/settings/ssh")),
        (label, Some(href)),
      ]
    }
  }
  render_breadcrumb_trail(
    items,
    slash_separator=navigation
      is RepositoryNavigation(_, "files-root" | "files", _),
    current_page=!(navigation is RepositoryNavigation(_, "files", _)),
  )
}

///|
fn render_sidebar(
  navigation : PageNavigation,
  current_user : @domain.CurrentUser?,
  extra : @moonback.Html?,
  collapsible : Bool,
) -> @moonback.Html {
  let (name, subtitle, icon) = match navigation {
    TeamNavigation(team, _) =>
      (team.display_name, "Organization workspace", "users")
    PublicTeamNavigation(team) =>
      (team.display_name, "Public repositories", "users")
    PersonalNavigation(team) =>
      (team.display_name, "Personal repositories", "user")
    RepositoryNavigation(repo, _, _) => (repo.name, repo.owner, "book-open")
    AccountNavigation(_) => ("Your account", "Personal settings", "user")
    SiteNavigation(_) => ("Administration", "Site settings", "settings")
    _ => ("Workspace", "Your repositories & organizations", "grid")
  }
  let mobile_only_switcher = navigation
    is RepositoryNavigation(_, active, manager) &&
    !is_repository_settings(active) &&
    repository_section(active, manager)
    is ("issues" | "merge-requests" | "pipelines")
  Html(b => {
    b <+
      "<aside id=\"app-sidebar\" class=\"sidebar\" aria-label=\"\{if navigation is RepositoryNavigation(_, _, _) { "Repository sections" } else { "Workspace navigation" }}\"><div class=\"sidebar-mobile-heading\"><strong>Navigation</strong><button type=\"button\" class=\"icon-button\" data-sidebar-close aria-label=\"Close navigation\" title=\"Close navigation\"><span class=\"ui-icon\" data-icon=\"x\" aria-hidden=\"true\"></span></button></div><details class=\"context-switcher\{if mobile_only_switcher { " context-switcher--mobile-only" } else { "" }}\" data-dismissable><summary aria-label=\"Switch workspace\" title=\"Switch workspace\"><span class=\"context-icon\"><span class=\"ui-icon\" data-icon=\"\{icon}\" aria-hidden=\"true\"></span></span><span class=\"context-text\"><strong>\{name}</strong><span>\{subtitle}</span></span><span class=\"ui-icon context-chevron\" data-icon=\"chevrons-up-down\" aria-hidden=\"true\"></span></summary><div class=\"context-menu\"><a href=\"/\">All repositories</a><a href=\"/-/orgs\">All organizations</a>"
    if navigation is RepositoryNavigation(repo, _, _) {
      b <+ "<a href=\"/\{repo.owner}\">\{repo.owner} workspace</a>"
    }
    b <+ "</div></details><div class=\"sidebar-scroll\">"
    if !(navigation is RepositoryNavigation(_, _, _) ||
      navigation is TeamNavigation(_, _)) {
      b <+ "<nav class=\"nav-group\" aria-label=\"Workspace\">"
      b <+
        "\{render_navigation_item("/", "Repositories", "folders", navigation is WorkspaceNavigation("repositories"))}\{render_navigation_item("/-/orgs", "Organizations", "users", navigation is WorkspaceNavigation("orgs" | "teams"))}"
      if current_user is Some(_) {
        b <+
          "\{render_navigation_item("/-/notifications", "Inbox", "mail", navigation is WorkspaceNavigation("notifications"))}"
      }
      b <+ "</nav>"
    }
    match navigation {
      TeamNavigation(team, active) => {
        b <+
          "<nav class=\"nav-group\" aria-label=\"Organization\"><p class=\"nav-group-label\">\{team.display_name}</p>"
        let base = "/\{team.name_key}"
        let show_settings = team.role is Some("owner" | "admin") ||
          current_user.map(user => user.is_site_admin).unwrap_or(false)
        let items : Array[(String, String, String)] = [
          ("repositories", "Organization repositories", "book-open"),
          ("teams", "Teams", "users"),
          ("members", "Members", "contact"),
          ("invitations", "Invitations", "mail"),
        ]
        if show_settings {
          items.push(("settings", "Settings", "settings"))
        }
        for (key, label, icon) in items {
          b <+
            "\{render_navigation_item("\{base}?tab=\{key}", label, icon, active == key)}"
        }
        b <+ "</nav>"
      }
      RepositoryNavigation(repo, active, manager) => {
        let base = repo_link(repo)
        let section = repository_section(active, manager)
        let items = if section == "settings" {
          [
            (
              "/settings/branches", "settings", "Branch protection", "git-branch",
            ),
            (
              "/settings/collaborators", "collaborators", "Collaborators", "users",
            ),
            (
              "/pipelines?tab=settings", "action-settings", "Actions configuration",
              "terminal",
            ),
            ("/settings/secrets", "secrets", "Secrets and variables", "key"),
            ("/settings/webhooks", "webhooks", "Webhooks", "settings"),
            ("/settings/deploy-keys", "deploy-keys", "Deploy keys", "key"),
            ("/settings/mirrors", "mirrors", "Mirrors", "git-commit"),
          ]
        } else if section == "issues" {
          [
            ("/issues", "issues", "All issues", "circle-dot"),
            ("/issues?assigned=me", "issues-assigned", "Assigned to me", "user"),
          ]
        } else if section == "merge-requests" {
          [
            (
              "/merge-requests", "merge-requests", "All pull requests", "git-pull-request",
            ),
            (
              "/merge-requests?mine=author", "pull-author", "Created by me", "user",
            ),
            (
              "/merge-requests?mine=reviews", "pull-reviews", "Needs my review",
              "circle-check",
            ),
          ]
        } else if active is ("pipeline-runs" | "pipeline-events") {
          []
        } else if section == "pipelines" {
          [
            ("/pipelines", "pipelines", "All workflows", "terminal"),
            (
              "/pipelines?tab=events", "pipeline-events", "Trigger events", "git-commit",
            ),
            ("/settings/variables", "variables", "Variables", "settings"),
          ]
        } else {
          [
            ("", "files", "Files", "code"),
            ("/commits", "commits", "Commits", "git-commit"),
            ("/releases", "releases", "Releases", "tag"),
          ]
        }
        if !items.is_empty() {
          b <+ "<nav class=\"nav-group\" aria-label=\"Repository\">"
          for (suffix, key, label, icon) in items {
            b <+
              "\{render_navigation_item(base + suffix, label, icon, active == key || active == "variables" && key == "secrets")}"
          }
          b <+ "</nav>"
        }
        if extra is Some(content) {
          b <+ "\{content}"
        }
      }
      AccountNavigation(active) =>
        b <+
          "<nav class=\"nav-group context-navigation\" aria-label=\"Account settings\"><p class=\"nav-group-label\">Account</p>\{render_navigation_item("/-/settings/profile", "Profile", "user", active == "profile")}\{render_navigation_item("/-/settings/ssh-keys", "SSH keys", "key", active == "ssh-keys")}\{render_navigation_item("/-/change-password", "Password", "lock", active == "password")}\{render_navigation_item("/-/settings/tokens", "Access tokens", "key", active == "tokens")}</nav>"
      SiteNavigation(active) =>
        b <+
          "<nav class=\"nav-group context-navigation\" aria-label=\"Site settings\"><p class=\"nav-group-label\">Administration</p>\{render_navigation_item("/-/admin/settings/ssh", "SSH access", "terminal", active == "ssh")}\{render_navigation_item("/-/admin/settings/mail", "Email delivery", "mail", active == "mail")}\{render_navigation_item("/-/admin/settings/users", "Users", "users", active == "users")}\{render_navigation_item("/-/admin/settings/registration-codes", "Registration codes", "key", active == "registration-codes")}\{render_navigation_item("/-/admin/settings/metrics", "Performance", "history", active == "metrics")}\{render_navigation_item("/-/admin/pipelines/providers", "Pipeline providers", "git-commit", active == "pipeline-providers")}</nav>"
      _ => ()
    }
    b <+ "</div>"
    if navigation is RepositoryNavigation(repo, active, true) &&
      is_repository_settings(active) {
      b <+
        "<div class=\"sidebar-footer sidebar-footer--danger\"><nav class=\"sidebar-danger\" aria-label=\"Dangerous settings\">\{render_navigation_item(repo_link(repo) + "/settings/danger-zone", "Danger Zone", "triangle-alert", active == "danger-zone")}</nav></div>"
    } else if collapsible {
      b <+
        "<div class=\"sidebar-footer\"><button class=\"nav-item sidebar-collapse\" type=\"button\" data-sidebar-collapse aria-controls=\"app-sidebar\" aria-expanded=\"true\" aria-label=\"Collapse sidebar\" title=\"Collapse sidebar\" hidden inert><span class=\"ui-icon\" data-icon=\"panel-left-close\" aria-hidden=\"true\"></span><span class=\"nav-label\">Collapse sidebar</span></button></div>"
    }
    b <+
      "</aside><button class=\"sidebar-scrim\" type=\"button\" data-sidebar-close aria-label=\"Close navigation\" hidden></button>"
  })
}

///|
fn render_repository_tabs(navigation : PageNavigation) -> @moonback.Html {
  Html(b => {
    if navigation is RepositoryNavigation(repo, active, manager) {
      let section = repository_section(active, manager)
      b <+
        "<nav class=\"repository-tabs\" aria-label=\"Repository navigation\" data-repository=\"\{repo.path()}\">"
      for
        (suffix, key, label, icon) in [
          ("", "code", "Code", "code"),
          ("/issues", "issues", "Issues", "circle-dot"),
          (
            "/merge-requests", "merge-requests", "Pull requests", "git-pull-request",
          ),
          ("/pipelines", "pipelines", "Actions", "terminal"),
          ("/settings/branches", "settings", "Settings", "settings"),
        ] {
        if key != "settings" || manager {
          b <+
            "\{render_navigation_item(repo_link(repo) + suffix, label, icon, section == key)}"
        }
      }
      b <+ "</nav>"
    }
  })
}

///|
async fn add_repository_open_counts(
  page : @spa.Page,
  req : @moonback.Request,
  query : async (@moonback.Request, @domain.RepoId) -> (Int64, Int64),
) -> Unit {
  // The shared layout puts the repository navigation at the top level.
  for node in page.body {
    guard node is @spa.Element("nav", attrs, tabs) &&
      attrs.contains(("class", "repository-tabs")) &&
      attrs.iter().find_first(attr => attr.0 == "data-repository")
      is Some((_, path)) &&
      path.split("/").collect() is [owner, name] else {
      continue
    }
    let repo : @domain.RepoId = {
      owner: owner.to_owned(),
      name: name.to_owned(),
    }
    let (issues, pull_requests) = query(req, repo) catch {
      @domain.NotFound(_) => return
      err => {
        println("repository navigation counts failed for \{path}: \{err}")
        return
      }
    }
    for
      (suffix, count, singular) in [
        ("/issues", issues, "issue"),
        ("/merge-requests", pull_requests, "pull request"),
      ] {
      guard count > 0L else { continue }
      let href = repo_link(repo) + suffix
      for tab in tabs {
        if tab is @spa.Element("a", attrs, children) &&
          attrs.contains(("href", href)) {
          let noun = if count == 1L { singular } else { singular + "s" }
          let number = count.to_string()
          attrs.push(("aria-description", "\{number} open \{noun}"))
          children.push(
            @spa.Element(
              "span",
              [("class", "count-badge"), ("aria-hidden", "true")],
              [@spa.Text(number)],
            ),
          )
          break
        }
      }
    }
    return
  }
}

///|
fn render_global_navigation(
  current_user : @domain.CurrentUser?,
) -> @moonback.Html {
  Html(b => {
    b <+
      "<details class=\"global-navigation\" data-dismissable><summary class=\"icon-button\" aria-label=\"Global navigation\" title=\"Global navigation\"><span class=\"ui-icon\" data-icon=\"menu\" aria-hidden=\"true\"></span></summary><div class=\"global-navigation-scrim\"></div><nav class=\"global-navigation-panel\" aria-label=\"Global navigation\"><a class=\"brand\" href=\"/\" aria-label=\"moonhub home\"><span class=\"brand-mark\"><span class=\"ui-icon\" data-icon=\"moon\" aria-hidden=\"true\"></span></span><span>moonhub</span></a><p class=\"nav-group-label\">Workspace</p>\{render_navigation_item("/", "Repositories", "folders", false)}\{render_navigation_item("/-/orgs", "Organizations", "users", false)}"
    if current_user is Some(user) {
      b <+
        "\{render_navigation_item("/-/notifications", "Inbox", "mail", false)}"
      if user.is_site_admin {
        b <+
          "<p class=\"nav-group-label\">Administration</p>\{render_navigation_item("/-/admin/settings/ssh", "Site settings", "settings", false)}"
      }
    }
    b <+ "</nav></details>"
  })
}

///|
pub fn render_secret_variable_tabs(
  repo : @domain.RepoId,
  active : String,
  manager : Bool,
) -> @moonback.Html {
  Html(b => {
    b <+ "<nav class=\"page-tabs\" aria-label=\"Secrets and variables\">"
    for (key, label) in [("secrets", "Secrets"), ("variables", "Variables")] {
      if manager || key == "variables" {
        b <+ "<a href=\"\{repo_link(repo)}/settings/\{key}\""
        if active == key {
          b <+ " aria-current=\"page\""
        }
        b <+ ">\{label}</a>"
      }
    }
    b <+ "</nav>"
  })
}
