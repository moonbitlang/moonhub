///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct RunReportAnnotation {
  file : String
  start_line : Int32
  end_line : Int32
  start_column : Int32
  end_column : Int32
  level : String
  title : String
  message : String
}

///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct RunReportStep {
  step_id : String
  summary : String
  annotations : Array[RunReportAnnotation]
}

///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct RunJobReport {
  attempt_id : AttemptId
  reused_from_attempt_id : AttemptId?
  job_id : ResourceId
  job_key : String
  job_name : String
  job_status : String
  job_conclusion : String
  truncated : Bool
  steps : Array[RunReportStep]
}

///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct RunReportsResponse {
  run_number : RunNumber
  commit_sha : String
  jobs : Array[RunJobReport]
}

///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct MergeCheckAnnotationItem {
  workflow : String
  run_number : RunNumber
  job_id : ResourceId
  job_name : String
  step_id : String
  file : String
  start_line : Int32
  end_line : Int32
  start_column : Int32
  end_column : Int32
  level : String
  title : String
  message : String
}
