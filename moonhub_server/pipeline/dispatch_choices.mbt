///|
pub struct WorkflowSummary {
  path : String
  name : String
}

///|
/// List `.github/workflows/*.{yml,yaml}` definitions on the repository's
/// default branch for any authorized reader, independent of run history.
pub async fn list_default_branch_workflows(
  pool : @database.Database,
  root : String,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
) -> Array[WorkflowSummary] {
  let scope = @repository.repository_scope(pool, actor, repo)
  let (reader, git_dir) = @repository.open_repository_read(
    pool,
    root,
    Some(actor),
    scope,
  )
  defer reader.close()
  let branches = @domain.split_lines(
    @gitops.merge_git(git_dir, [
      "for-each-ref", "--format=%(refname:strip=2)", "--count=1000", "refs/heads/",
    ]),
  ) catch {
    _ => []
  }
  let default = @gitops.default_ref(git_dir) catch { _ => "" }
  let branch = if !default.is_empty() && branches.contains(default) {
    default
  } else if branches.contains("main") {
    "main"
  } else if branches.contains("master") {
    "master"
  } else {
    branches.get(0).unwrap_or("")
  }
  if branch.is_empty() {
    return []
  }
  let commit = @gitops.branch_sha(git_dir, branch) catch { _ => return [] }
  let paths = (@domain.split_lines(
    @gitops.merge_git(git_dir, [
      "ls-tree", "--name-only", commit, ".github/workflows/",
    ]),
  ) catch {
    _ => []
  }).filter(path => path.has_suffix(".yml") || path.has_suffix(".yaml"))
  let workflows : Array[WorkflowSummary] = []
  for i, path in paths {
    if i >= 64 {
      break
    }
    let name = try {
      @runtime.validate_workflow_path(path)
      let source = read_workflow_source(git_dir, commit, path)
      let definition = read_workflow_definition(git_dir, commit, source)
      if definition.name.is_empty() {
        path
      } else {
        definition.name
      }
    } catch {
      _ => path
    }
    workflows.push({ path, name, })
  }
  @repository.require_repository_read(pool, Some(actor), scope)
  workflows
}

///|
pub struct WorkflowChoice {
  path : String
  name : String
  reason : String
  inputs : Array[@workflow.DispatchInput]
  jobs : Array[String]
  dispatch : Bool
}

///|
pub(all) struct DispatchChoices {
  branches : Array[String]
  branch : String
  commit : String
  environments : Array[String]
  workflows : Array[WorkflowChoice]
}

///|
pub async fn dispatch_choices(
  pool : @database.Database,
  root : String,
  actor : @domain.CurrentUser,
  repo : @domain.RepoId,
  requested : String,
) -> DispatchChoices {
  let scope = @runtime.require_run_author(pool, actor, repo)
  let environments = @queries.environment_names(pool, scope.id)
  let (reader, git_dir) = @repository.open_repository_read(
    pool,
    root,
    Some(actor),
    scope,
  )
  defer reader.close()
  let branches = @domain.split_lines(
    @gitops.merge_git(git_dir, [
      "for-each-ref", "--format=%(refname:strip=2)", "--count=1000", "refs/heads/",
    ]),
  )
  let default = @gitops.default_ref(git_dir)
  let branch = if !requested.is_empty() {
    requested
  } else if branches.contains(default) {
    default
  } else if branches.contains("main") {
    "main"
  } else if branches.contains("master") {
    "master"
  } else {
    branches.get(0).unwrap_or("")
  }
  if branch.is_empty() {
    return { branches, branch, commit: "", environments, workflows: [], }
  }
  let commit = @gitops.branch_sha(git_dir, branch)
  let paths = @domain.split_lines(
    @gitops.merge_git(git_dir, [
      "ls-tree", "--name-only", commit, ".github/workflows/",
    ]),
  ).filter(path => path.has_suffix(".yml") || path.has_suffix(".yaml"))
  guard paths.length() <= 64 else {
    raise @domain.BadRequest(
      message="repository has more than 64 workflow files",
    )
  }
  let workflows : Array[WorkflowChoice] = []
  for path in paths {
    let (name, reason, inputs, jobs, dispatch) = try {
      @runtime.validate_workflow_path(path)
      let source = read_workflow_source(git_dir, commit, path)
      let definition = read_workflow_definition(git_dir, commit, source)
      let trigger = @workflow.triggers(source)
      (
        if definition.name.is_empty() {
          path
        } else {
          definition.name
        },
        "",
        trigger.inputs,
        definition.jobs.fold(init=Array(capacity=16), (ids, job) => {
          let id = if job.matrix_group.is_empty() {
            job.id
          } else {
            job.matrix_group
          }
          if !ids.contains(id) {
            ids.push(id)
          }
          ids
        }),
        trigger.dispatch,
      )
    } catch {
      @workflow.InvalidWorkflow(message) | @domain.BadRequest(message~) =>
        (path, message, [], [], false)
      SnapshotError(_) => (path, "Workflow could not be read", [], [], false)
      err => raise err
    }
    workflows.push({ path, name, reason, inputs, jobs, dispatch, })
  }
  ignore(@runtime.require_run_author(pool, actor, scope.repo))
  { branches, branch, commit, environments, workflows, }
}
