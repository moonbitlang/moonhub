///|
pub fn decimal(
  json : Json,
  path : @json.JsonPath,
) -> Int64 raise @json.JsonDecodeError {
  let text : String = @json.FromJson::from_json(json, path)
  parse_decimal(text) catch {
    _ => raise path.error("expected canonical nonnegative decimal")
  }
}

///|
fn parse_decimal(text : String) -> Int64 raise Failure {
  let value = @string.parse_int64(text) catch {
    _ => raise Failure::Failure("invalid decimal")
  }
  guard value >= 0L && value.to_string() == text else {
    raise Failure::Failure("expected canonical nonnegative decimal")
  }
  value
}

///|
// Tag is a phantom parameter. Identifiers carry no runtime tag.
#warnings("-unused_type_variable")
#derive(Eq, Debug, Hash, Compare)
pub struct Id[Tag](Int64)

///|
pub fn[Tag] Id::new(value : Int64) -> Id[Tag] raise Failure {
  guard value > 0L else { raise Failure::Failure("expected positive Id") }
  Id(value)
}

///|
pub fn[Tag] Id::parse(text : String) -> Id[Tag] raise Failure {
  Id::new(parse_decimal(text))
}

///|
pub impl[Tag] ToJson for Id[Tag] with fn to_json(self) {
  Json::string(self.0.to_string())
}

///|
pub impl[Tag] @json.FromJson for Id[Tag] with fn from_json(json, path) {
  Id::new(decimal(json, path)) catch {
    _ => raise path.error("expected positive Id")
  }
}

///|
// Tag is a phantom parameter. Identifiers carry no runtime tag.
#warnings("-unused_type_variable")
#derive(Eq, Debug, Hash, Compare)
pub struct Version[Tag](Int64)

///|
pub fn[Tag] Version::new(value : Int64) -> Version[Tag] raise Failure {
  guard value > 0L else { raise Failure::Failure("expected positive Version") }
  Version(value)
}

///|
pub impl[Tag] ToJson for Version[Tag] with fn to_json(self) {
  Json::string(self.0.to_string())
}

///|
pub impl[Tag] @json.FromJson for Version[Tag] with fn from_json(json, path) {
  Version::new(decimal(json, path)) catch {
    _ => raise path.error("expected positive Version")
  }
}

///|
#derive(Eq, Debug, Hash, Compare)
pub enum ResourceTag {}

///|
pub type ResourceId = Id[ResourceTag]

///|
#derive(Eq, Debug, Hash, Compare)
pub enum UserTag {}

///|
pub type UserId = Id[UserTag]

///|
#derive(Eq, Debug, Hash, Compare)
pub enum RepositoryTag {}

///|
pub type RepositoryId = Id[RepositoryTag]

///|
#derive(Eq, Debug, Hash, Compare)
pub enum IssueTag {}

///|
pub type IssueId = Id[IssueTag]

///|
#derive(Eq, Debug, Hash, Compare)
pub enum RunTag {}

///|
pub type RunId = Id[RunTag]

///|
#derive(Eq, Debug, Hash, Compare)
pub enum PublicRunTag {}

///|
pub type PublicRunId = Id[PublicRunTag]

///|
#derive(Eq, Debug, Hash, Compare)
pub enum JobTag {}

///|
pub type JobId = Id[JobTag]

///|
#derive(Eq, Debug, Hash, Compare)
pub enum AttemptTag {}

///|
pub type AttemptId = Id[AttemptTag]

///|
#derive(Eq, Debug, Hash, Compare)
pub enum ResourceNumberTag {}

///|
pub type ResourceNumber = Id[ResourceNumberTag]

///|
#derive(Eq, Debug, Hash, Compare)
pub enum IssueNumberTag {}

///|
pub type IssueNumber = Id[IssueNumberTag]

///|
#derive(Eq, Debug, Hash, Compare)
pub enum RunNumberTag {}

///|
pub type RunNumber = Id[RunNumberTag]

///|
#derive(Eq, Debug, Hash, Compare)
pub enum WorkflowNumberTag {}

///|
pub type WorkflowNumber = Id[WorkflowNumberTag]

///|
#derive(Eq, Debug, Hash, Compare)
pub enum RunAttemptTag {}

///|
pub type RunAttempt = Id[RunAttemptTag]

///|
#derive(Eq, Debug, Hash, Compare)
pub enum EditTag {}

///|
pub type EditVersion = Version[EditTag]

///|
#derive(Eq, Debug, Hash, Compare)
pub enum IssueEditTag {}

///|
pub type IssueEditVersion = Version[IssueEditTag]

///|
#derive(Eq, Debug, Hash, Compare)
pub enum MergeEditTag {}

///|
pub type MergeEditVersion = Version[MergeEditTag]

///|
#derive(Eq, Debug, Hash, Compare)
pub enum DiscussionStateTag {}

///|
pub type DiscussionStateVersion = Version[DiscussionStateTag]

///|
pub impl[Tag] Show for Id[Tag] with fn output(self, logger) {
  logger.write_object(self.0)
}

///|
pub extend Id with Show::{to_string}

///|
pub impl[Tag] Show for Version[Tag] with fn output(self, logger) {
  logger.write_object(self.0)
}

///|
pub extend Version with Show::{to_string}

///|
pub enum MergeCheckTag {}

///|
pub type MergeCheckId = Id[MergeCheckTag]
