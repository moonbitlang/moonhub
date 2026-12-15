///|
/// Hooks must connect to the same database even when Git changes directory.
pub async fn Database::git_hook_environment(
  self : Database,
) -> Map[String, String] {
  { "MOONHUB_POSTGRES_CONFIG": @fs.realpath(self.config_path) }
}
