///|
pub fn db_config_from_env() -> DbConfig {
  {
    path: match @env.get_env_var("DB_PATH") {
      Some(path) if !path.is_empty() => path
      _ => "moonhub.db"
    },
  }
}

///|
// Child Git hooks start a separate MoonHub process. Give it the same
// PostgreSQL configuration path or the actual persistent SQLite filename.
pub async fn Database::git_hook_environment(
  self : Database,
) -> Map[String, String] {
  match self {
    Postgres(_) => {
      guard @env.get_env_var("MOONHUB_POSTGRES_CONFIG") is Some(path) &&
        !path.is_empty() else {
        raise @domain.BadRequest(
          message="PostgreSQL Git hooks require a shared database configuration",
        )
      }
      { "MOONHUB_POSTGRES_CONFIG": @fs.realpath(path) }
    }
    SQLite(_) => {
      let path : String = self.with_client(client => {
        let row = client
          .query_all("PRAGMA database_list")
          .iter()
          .find_first(row => (row.get_name("name") : String) == "main")
          .unwrap()
        row.get_name("file")
      })
      guard !path.is_empty() else {
        raise @domain.BadRequest(
          message="Git hooks require a persistent database",
        )
      }
      { "DB_PATH": path }
    }
  }
}
