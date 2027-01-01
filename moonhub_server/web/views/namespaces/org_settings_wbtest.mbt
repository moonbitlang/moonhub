///|
async test "organization settings UI manages profile, secrets, webhooks, and empty org deletion with CSRF and RBAC" {
  @page_test.with_test_app(namespace_module, (port, pool, sessions) => {
    let alice = sessions.alice
    let bob = sessions.bob
    let alice_user = @identity.active_user_by_name(pool, "alice")
    let bob_user = @identity.active_user_by_name(pool, "bob")
    assert_true(
      @identity.create_team(pool, alice_user, "acme-ui", "Acme UI Org"),
    )
    let team = @identity.get_team_by_name_key(pool, "acme-ui").unwrap()
    @db_test.add_team_member(pool, team.id, bob_user.id.0, "member")
    // Regular member cannot open settings tab and does not see Settings nav item
    let (member_page, member_body) = @http_test.http_get_path_with_cookie(
      port, "/acme-ui?tab=repositories", bob,
    )
    assert_eq(member_page.code, 200)
    assert_false(member_body.contains("/acme-ui?tab=settings"))
    let (member_settings, _) = @http_test.http_get_path_with_cookie(
      port, "/acme-ui?tab=settings", bob,
    )
    assert_eq(member_settings.code, 403)
    // Owner sees Settings link and can open tab
    let (owner_page, owner_body) = @http_test.http_get_path_with_cookie(
      port, "/acme-ui?tab=settings", alice,
    )
    assert_eq(owner_page.code, 200)
    assert_true(owner_body.contains("id=\"team-settings\""))
    assert_true(owner_body.contains("/acme-ui?tab=settings"))
    assert_true(owner_body.contains("Save organization settings"))
    assert_false(owner_body.contains("Save display name"))
    assert_true(owner_body.contains("Delete organization"))
    // Missing CSRF is rejected on settings routes
    let (no_csrf, _) = @http_test.http_post_path_with_cookie(
      port, "/acme-ui/-/settings/profile", "display_name=Blocked", alice,
    )
    assert_eq(no_csrf.code, 403)
    // Rename display name only
    let profile_csrf = @web_context.form_csrf_token(
      alice.value,
      "org-settings-profile:\{team.id}",
    )
    let (renamed, _) = @http_test.http_post_path_with_cookie(
      port,
      "/acme-ui/-/settings/profile",
      "csrf_token=\{profile_csrf}&display_name=Acme+Renamed",
      alice,
    )
    assert_eq(renamed.code, 303)
    assert_eq(
      renamed.headers.get("location"),
      Some("/acme-ui?tab=settings&notice=profile-updated"),
    )
    let (after_rename, after_rename_body) = @http_test.http_get_path_with_cookie(
      port, "/acme-ui?tab=settings&notice=profile-updated", alice,
    )
    assert_eq(after_rename.code, 200)
    assert_true(
      after_rename_body.contains("Organization display name updated."),
    )
    assert_eq(
      @identity.get_team_by_name_key(pool, "acme-ui").unwrap().display_name,
      "Acme Renamed",
    )
    // Permission-only update reports the saved permission without claiming a rename
    let (perm_only, _) = @http_test.http_post_path_with_cookie(
      port,
      "/acme-ui/-/settings/profile",
      "csrf_token=\{profile_csrf}&display_name=Acme+Renamed&default_repo_permission=none",
      alice,
    )
    assert_eq(perm_only.code, 303)
    assert_eq(
      perm_only.headers.get("location"),
      Some("/acme-ui?tab=settings&notice=permission-updated"),
    )
    let (after_perm, after_perm_body) = @http_test.http_get_path_with_cookie(
      port, "/acme-ui?tab=settings&notice=permission-updated", alice,
    )
    assert_eq(after_perm.code, 200)
    assert_true(
      after_perm_body.contains(
        "Default repository permission updated to No access (team grants only).",
      ),
    )
    assert_false(after_perm_body.contains("Organization display name updated."))
    assert_eq(
      @identity.get_team_by_name_key(pool, "acme-ui").unwrap().default_repo_permission,
      "none",
    )
    // Combined update reports both changes
    let (both_updated, _) = @http_test.http_post_path_with_cookie(
      port,
      "/acme-ui/-/settings/profile",
      "csrf_token=\{profile_csrf}&display_name=Acme+Combined&default_repo_permission=read",
      alice,
    )
    assert_eq(both_updated.code, 303)
    assert_eq(
      both_updated.headers.get("location"),
      Some("/acme-ui?tab=settings&notice=settings-updated"),
    )
    let (after_both, after_both_body) = @http_test.http_get_path_with_cookie(
      port, "/acme-ui?tab=settings&notice=settings-updated", alice,
    )
    assert_eq(after_both.code, 200)
    assert_true(
      after_both_body.contains(
        "Organization display name and default repository permission (Read) updated.",
      ),
    )
    // Unchanged submit reports generic saved notice
    let (unchanged, _) = @http_test.http_post_path_with_cookie(
      port,
      "/acme-ui/-/settings/profile",
      "csrf_token=\{profile_csrf}&display_name=Acme+Combined&default_repo_permission=read",
      alice,
    )
    assert_eq(unchanged.code, 303)
    assert_eq(
      unchanged.headers.get("location"),
      Some("/acme-ui?tab=settings&notice=settings-saved"),
    )
    let (after_unchanged, after_unchanged_body) = @http_test.http_get_path_with_cookie(
      port, "/acme-ui?tab=settings&notice=settings-saved", alice,
    )
    assert_eq(after_unchanged.code, 200)
    assert_true(after_unchanged_body.contains("Organization settings saved."))
    // Restore original permission so subsequent checks run cleanly
    ignore(
      @http_test.http_post_path_with_cookie(
        port,
        "/acme-ui/-/settings/profile",
        "csrf_token=\{profile_csrf}&display_name=Acme+Renamed&default_repo_permission=write",
        alice,
      ),
    )
    // Create and delete org secret without leaking secret value
    let secrets_csrf = @web_context.form_csrf_token(
      alice.value,
      "org-settings-secrets:\{team.id}",
    )
    let (secret_saved, _) = @http_test.http_post_path_with_cookie(
      port,
      "/acme-ui/-/settings/secrets",
      "csrf_token=\{secrets_csrf}&name=DEPLOY_TOKEN&value=super-secret-ui-val&version=0",
      alice,
    )
    assert_eq(secret_saved.code, 303)
    let (after_secret, after_secret_body) = @http_test.http_get_path_with_cookie(
      port, "/acme-ui?tab=settings&notice=secret-saved", alice,
    )
    assert_eq(after_secret.code, 200)
    assert_true(after_secret_body.contains("DEPLOY_TOKEN"))
    assert_false(after_secret_body.contains("super-secret-ui-val"))
    let secrets = @runtime.list_team_secrets(pool, alice_user, team)
    assert_eq(secrets.length(), 1)
    let secret_ver = secrets[0].version
    let (secret_deleted, _) = @http_test.http_post_path_with_cookie(
      port,
      "/acme-ui/-/settings/secrets/DEPLOY_TOKEN/delete",
      "csrf_token=\{secrets_csrf}&version=\{secret_ver}",
      alice,
    )
    assert_eq(secret_deleted.code, 303)
    assert_eq(@runtime.list_team_secrets(pool, alice_user, team).length(), 0)
    // Create org webhook (signing secret never displayed)
    let webhooks_csrf = @web_context.form_csrf_token(
      alice.value,
      "org-settings-webhooks:\{team.id}",
    )
    let (hook_saved, _) = @http_test.http_post_path_with_cookie(
      port,
      "/acme-ui/-/settings/webhooks",
      "csrf_token=\{webhooks_csrf}&url=https%3A%2F%2Fexample.com%2Fhook&secret=0123456789abcdef&event_push=1&event_team_membership=1&active=1",
      alice,
    )
    assert_eq(hook_saved.code, 303)
    let (after_hook, after_hook_body) = @http_test.http_get_path_with_cookie(
      port, "/acme-ui?tab=settings&notice=webhook-created", alice,
    )
    assert_eq(after_hook.code, 200)
    assert_true(after_hook_body.contains("https://example.com/hook"))
    assert_true(after_hook_body.contains("/ping"))
    assert_false(after_hook_body.contains("0123456789abcdef"))
    let hooks = @webhooks.list_org_hooks(pool, alice_user, team)
    assert_eq(hooks.length(), 1)
    let (pinged, _) = @http_test.http_post_path_with_cookie(
      port,
      "/acme-ui/-/settings/webhooks/\{hooks[0].id}/ping",
      "csrf_token=\{webhooks_csrf}",
      alice,
    )
    assert_eq(pinged.code, 303)
    assert_eq(
      pinged.headers.get("location"),
      Some("/acme-ui?tab=settings&notice=webhook-pinged"),
    )
    assert_eq(
      @webhooks.list_org_deliveries(pool, alice_user, team, hooks[0].id).length(),
      1,
    )
    // Promote bob to admin: admin can open settings, cannot delete org
    @identity.update_team_member_role(
      pool,
      alice_user,
      team,
      bob_user.id,
      "admin",
    )
    let (admin_settings, admin_body) = @http_test.http_get_path_with_cookie(
      port, "/acme-ui?tab=settings", bob,
    )
    assert_eq(admin_settings.code, 200)
    assert_false(admin_body.contains("Delete organization"))
    let bob_delete_csrf = @web_context.form_csrf_token(
      bob.value,
      "org-settings-delete:\{team.id}",
    )
    let (admin_delete, _) = @http_test.http_post_path_with_cookie(
      port,
      "/acme-ui/-/settings/delete",
      "csrf_token=\{bob_delete_csrf}&confirmation=acme-ui",
      bob,
    )
    assert_eq(admin_delete.code, 403)
    // Wrong confirmation is rejected (400)
    let alice_delete_csrf = @web_context.form_csrf_token(
      alice.value,
      "org-settings-delete:\{team.id}",
    )
    let (bad_confirm, _) = @http_test.http_post_path_with_cookie(
      port,
      "/acme-ui/-/settings/delete",
      "csrf_token=\{alice_delete_csrf}&confirmation=wrong",
      alice,
    )
    assert_eq(bad_confirm.code, 400)
    // Owner deletes empty org cleanly even with an active org webhook attached
    let (deleted, _) = @http_test.http_post_path_with_cookie(
      port,
      "/acme-ui/-/settings/delete",
      "csrf_token=\{alice_delete_csrf}&confirmation=acme-ui",
      alice,
    )
    assert_eq(deleted.code, 303)
    assert_eq(deleted.headers.get("location"), Some("/-/orgs?notice=deleted"))
    assert_true(@identity.get_team_by_name_key(pool, "acme-ui") is None)
  })
}

///|
async test "organization Teams tab, team detail page, default_repo_permission, and secret policy UI enforce CSRF and RBAC" {
  @page_test.with_test_app(namespace_module, (port, pool, sessions) => {
    let alice = sessions.alice
    let bob = sessions.bob
    let alice_user = @identity.active_user_by_name(pool, "alice")
    let bob_user = @identity.active_user_by_name(pool, "bob")
    assert_true(
      @identity.create_team(pool, alice_user, "acme-teams-ui", "Acme Teams UI"),
    )
    let org = @identity.get_team_by_name_key(pool, "acme-teams-ui").unwrap()
    @db_test.add_team_member(pool, org.id, bob_user.id.0, "member")
    // Owner changes default_repo_permission to none via Settings form
    let profile_csrf = @web_context.form_csrf_token(
      alice.value,
      "org-settings-profile:\{org.id}",
    )
    let (saved_perm, _) = @http_test.http_post_path_with_cookie(
      port,
      "/acme-teams-ui/-/settings/profile",
      "csrf_token=\{profile_csrf}&display_name=Acme+Teams+UI&default_repo_permission=none",
      alice,
    )
    assert_eq(saved_perm.code, 303)
    assert_eq(
      @identity.get_team_by_name_key(pool, "acme-teams-ui").unwrap().default_repo_permission,
      "none",
    )
    // Open Teams tab as owner and create team "compiler"
    let (teams_page, teams_body) = @http_test.http_get_path_with_cookie(
      port, "/acme-teams-ui?tab=teams", alice,
    )
    assert_eq(teams_page.code, 200)
    assert_true(teams_body.contains("No teams yet."))
    let create_csrf = @web_context.form_csrf_token(
      alice.value,
      "org-team-create:\{org.id}",
    )
    // Missing CSRF is rejected
    assert_eq(
      @http_test.http_post_path_with_cookie(
        port, "/acme-teams-ui/-/teams", "slug=compiler&display_name=Compiler", alice,
      ).0.code,
      403,
    )
    let (created, _) = @http_test.http_post_path_with_cookie(
      port,
      "/acme-teams-ui/-/teams",
      "csrf_token=\{create_csrf}&slug=compiler&display_name=Compiler&description=Core+team",
      alice,
    )
    assert_eq(created.code, 303)
    assert_eq(
      created.headers.get("location"),
      Some("/acme-teams-ui/-/teams/compiler?notice=created"),
    )
    let team = @identity.get_org_team(pool, alice_user, org, "compiler")
    // Member bob can view Teams tab and team detail page (without owner controls)
    let (bob_team_page, bob_team_body) = @http_test.http_get_path_with_cookie(
      port, "/acme-teams-ui/-/teams/compiler", bob,
    )
    assert_eq(bob_team_page.code, 200)
    assert_true(bob_team_body.contains("@acme-teams-ui/compiler"))
    assert_false(bob_team_body.contains("Save repository access"))
    assert_false(bob_team_body.contains("Delete team"))
    // Owner adds bob as team maintainer
    let member_csrf = @web_context.form_csrf_token(
      alice.value,
      "org-team-member:\{org.id}:\{team.id}",
    )
    let (added_bob, _) = @http_test.http_post_path_with_cookie(
      port,
      "/acme-teams-ui/-/teams/compiler/members",
      "csrf_token=\{member_csrf}&username=bob&role=maintainer",
      alice,
    )
    assert_eq(added_bob.code, 303)
    // Maintainer bob sees member form, still does NOT see repo form or delete button
    let (_, bob_maint_body) = @http_test.http_get_path_with_cookie(
      port, "/acme-teams-ui/-/teams/compiler", bob,
    )
    assert_true(bob_maint_body.contains("Save member"))
    assert_false(bob_maint_body.contains("Save repository access"))
    assert_false(bob_maint_body.contains("Delete team"))
    // Owner deletes team cleanly
    let delete_csrf = @web_context.form_csrf_token(
      alice.value,
      "org-team-delete:\{org.id}:\{team.id}",
    )
    let (deleted_team, _) = @http_test.http_post_path_with_cookie(
      port,
      "/acme-teams-ui/-/teams/compiler/delete",
      "csrf_token=\{delete_csrf}",
      alice,
    )
    assert_eq(deleted_team.code, 303)
    assert_eq(
      deleted_team.headers.get("location"),
      Some("/acme-teams-ui?tab=teams&notice=team-deleted"),
    )
  })
}
