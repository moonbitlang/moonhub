///|
fn extract_input_value(body : String, name : String) -> String {
  let marker = "name=\"\{name}\" value=\""
  let rest = body.split_once(marker).unwrap().1
  rest.split_once("\"").unwrap().0.to_owned()
}

///|
async test "Self-service SSH import web setup flow enforces permissions and enables imports without server restart" {
  @test_support.with_git_test_repo((root, _) => {
    let keyscan = root + "/web-keyscan.sh"
    let host_key_dir = root + "/host-key"
    @fs.mkdir(host_key_dir, permission=0o700)
    let key_path = host_key_dir + "/id_ed25519"
    ignore(
      @process.collect_output_merged("/usr/bin/ssh-keygen", [
        "-q", "-t", "ed25519", "-N", "", "-C", "host", "-f", key_path,
      ]),
    )
    let host_pub_parts = @fs.read_file(key_path + ".pub")
      .text()
      .trim()
      .split(" ")
      .collect()
    let host_pub = host_pub_parts[0].to_owned() +
      " " +
      host_pub_parts[1].to_owned()
    @fs.write_file(
      keyscan,
      "#!/bin/sh\nhost=\"\"\nwhile [ $# -gt 0 ]; do\n  case \"$1\" in\n    -p|-T|-t) shift 2;;\n    *) host=\"$1\"; shift;;\n  esac\ndone\nprintf '%s %s\\n' \"$host\" '\{host_pub}'\n",
      permission=0o700,
    )
    let mirror_config : @repository.MirrorConfig = {
      ..@repository.default_mirror_config,
      keyscan_command: keyscan,
      allowed_hosts: ["source.example"],
    }
    @page_test.with_test_app(
      repositories_module,
      (port, pool, sessions) => {
        ignore(@test_support.move_demo_to_workshop(pool, root))
        let alice = sessions.alice
        let bob = sessions.bob
        let base = "/alice/-/repositories/import"
        let setup = "\{base}/setup"

        // Unauthorized user (bob) cannot access alice's personal namespace import setup
        let (bob_get, _) = @http_test.http_get_path_with_cookie(
          port, setup, bob,
        )
        assert_eq(bob_get.code, 403)

        // Ordinary org member cannot manage workshop's import setup
        @db_test.add_team_member(pool, 3L, @db_test.bob_id.0, "member")
        let (member_get, _) = @http_test.http_get_path_with_cookie(
          port, "/workshop/-/repositories/import/setup", bob,
        )
        assert_eq(member_get.code, 403)

        // Initially unconfigured: import page shows setup link and disables submit
        let (imp0, imp0_body) = @http_test.http_get_path_with_cookie(
          port, base, alice,
        )
        assert_eq(imp0.code, 200)
        assert_true(imp0_body.contains("Configure SSH import"))
        assert_true(imp0_body.contains("disabled=\"\">Import repository"))

        // Open setup page and initialize identity
        let (s0, s0_body) = @http_test.http_get_path_with_cookie(
          port, setup, alice,
        )
        assert_eq(s0.code, 200)
        let csrf = extract_input_value(s0_body, "csrf_token")
        let (init_res, _) = @http_test.http_post_path_with_cookie(
          port,
          "\{setup}/initialize",
          "csrf_token=\{csrf}",
          alice,
        )
        assert_eq(init_res.code, 303)
        let (s1, s1_body) = @http_test.http_get_path_with_cookie(
          port, setup, alice,
        )
        assert_eq(s1.code, 200)
        assert_true(s1_body.contains("ssh-ed25519 "))
        assert_false(s1_body.contains("PRIVATE KEY"))
        assert_true(s1_body.contains("key version 1"))

        // Scan host key -> displays fingerprint and confirmation challenge
        let (scan_res, scan_body) = @http_test.http_post_path_with_cookie(
          port,
          "\{setup}/scan",
          "csrf_token=\{csrf}&source_url=git%40source.example%3Aorg%2Frepo.git",
          alice,
        )
        assert_eq(scan_res.code, 303, msg=scan_body)
        let (s2, s2_body) = @http_test.http_get_path_with_cookie(
          port, setup, alice,
        )
        assert_eq(s2.code, 200)
        assert_true(s2_body.contains("SHA256:"))
        let challenge = extract_input_value(s2_body, "challenge")

        // Confirm host fingerprint -> import form is now enabled with zero server restart!
        let (confirm_res, _) = @http_test.http_post_path_with_cookie(
          port,
          "\{setup}/confirm",
          "csrf_token=\{csrf}&challenge=\{challenge}",
          alice,
        )
        assert_eq(confirm_res.code, 303)
        let (imp1, imp1_body) = @http_test.http_get_path_with_cookie(
          port, base, alice,
        )
        assert_eq(imp1.code, 200)
        assert_false(imp1_body.contains("disabled=\"\">Import repository"))
        assert_true(imp1_body.contains("Manage SSH import setup"))

        // Rotate key -> increments key version to 2
        let (rot_res, _) = @http_test.http_post_path_with_cookie(
          port,
          "\{setup}/rotate",
          "csrf_token=\{csrf}",
          alice,
        )
        assert_eq(rot_res.code, 303)
        let (_, s3_body) = @http_test.http_get_path_with_cookie(
          port, setup, alice,
        )
        assert_true(s3_body.contains("key version 2"))

        // Disable self-service imports -> import form disables again
        let (off_res, _) = @http_test.http_post_path_with_cookie(
          port,
          "\{setup}/toggle",
          "csrf_token=\{csrf}&enabled=false",
          alice,
        )
        assert_eq(off_res.code, 303)
        let (_, imp2_body) = @http_test.http_get_path_with_cookie(
          port, base, alice,
        )
        assert_true(imp2_body.contains("disabled=\"\">Import repository"))
      },
      repo_root=root,
      import_config=None,
      mirror_config~,
    )
  })
}
