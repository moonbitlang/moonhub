///|
async fn upgrade_legacy_to_version(pool : Database, target : Int64) -> Unit {
  let evidence = @db_test.fixture_pr_evidence(pool)
  let preserve_reviews =
    // language = SQL
    #|CREATE TEMP TABLE previous_review ON COMMIT DROP AS TABLE merge_review;
    #|DROP TABLE merge_review;
  let set_version_sql =
    // language = SQL
    #|UPDATE moonhub_schema SET version = $1
  pool.with_transaction(tx => {
    import_pr_evidence(tx, Some(evidence))
    tx.batch_execute(preserve_reviews)
    install_sha_schema(tx)
    if target >= 89L {
      install_oauth_schema(tx)
    }
    if target >= 90L {
      install_cas_schema(tx)
    }
    if target >= 91L {
      install_xet_schema(tx)
    }
    if target >= 92L {
      install_collaborator_schema(tx)
    }
    if target >= 93L {
      install_rebase_approval_schema(tx)
    }
    if target >= 94L {
      install_queue_batch_schema(tx)
    }
    if target >= 95L {
      install_acceptance_report_schema(tx)
    }
    if target >= 96L {
      install_oauth_sso_schema(tx)
    }
    if target >= 97L {
      install_meta_infra_schema(tx)
    }
    if target >= 98L {
      install_org_webhook_triggers_schema(tx)
    }
    if target >= 99L {
      install_org_team_model_schema(tx)
    }
    if target >= 100L {
      install_pr_assignee_schema(tx)
    }
    if target >= 101L {
      install_team_review_and_webhook_schema(tx)
    }
    if target >= 102L {
      install_pending_review_comments_schema(tx)
    }
    if target >= 103L {
      install_repository_retention_schema(tx)
    }
    if target >= 104L {
      install_package_publishing_schema(tx)
    }
    if target >= 105L {
      install_self_service_ssh_import_schema(tx)
    }
    if target >= 106L {
      install_external_commit_status_schema(tx)
    }
    if target >= 107L {
      install_fork_pr_checks_schema(tx)
    }
    ignore(tx.execute(set_version_sql, params=[target]))
  })
}

///|
async test "schema 108 installs org CAS and CAS-backed attachment tables and upgrades schemas 89..107 cleanly" {
  let bad_oid_sql =
    // language = SQL
    #|INSERT INTO cas_object
    #|  (storage_scope, oid, size, storage_location, storage_key, state, created_at, verified_at)
    #|VALUES ('repo_1', 'not-a-sha256', 10, 'legacy-fs', 'aa/bb', 'committed', 1, 1)
  let mut fresh : Array[(String, String)] = []
  @db_test.with_ssh_test_db(fresh=true, pool => {
    assert_eq(@db_test.schema_version(pool), database_schema_version)
    fresh = schema_catalog(pool)
    try pool.execute(bad_oid_sql) catch {
      @pgclient.Database(detail) => assert_eq(detail.code, Some("23514"))
      err => raise err
    } noraise {
      _ => fail("accepted invalid sha256 oid in cas_object")
    }
  })
  for
    version in [
      107L, 106L, 105L, 104L, 103L, 102L, 101L, 100L, 99L, 98L, 97L, 96L, 95L, 94L,
      93L, 92L, 91L, 90L, 89L,
    ] {
    @db_test.with_ssh_test_db(fresh=true, legacy=true, pool => {
      upgrade_legacy_to_version(pool, version)
      assert_eq(@db_test.schema_version(pool), version)
      initialize_db(pool)
      assert_eq(@db_test.schema_version(pool), database_schema_version)
      assert_eq(schema_catalog(pool), fresh)
    })
  }
}
