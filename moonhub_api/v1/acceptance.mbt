///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct AcceptanceEvidenceStatus {
  artifact_id : String
  label : String
  available : Bool
  download_path : String?
}

///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct AcceptanceCheckResult {
  id : String
  kind : String
  status : String
  unit : String?
  value : Double?
  baseline : Double?
  measured : Double?
  basis : String?
  op : String?
  target : Double?
  actual : Bool?
  expected : Bool?
  reason : String?
  evidence : Array[AcceptanceEvidenceStatus]
}

///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct AcceptanceReportItem {
  attempt_id : AttemptId
  reused_from_attempt_id : AttemptId?
  job_id : JobId
  job_key : String
  job_name : String
  job_status : String
  job_conclusion : String
  step_id : String
  version : Int32
  suite : String
  profile : String
  candidate_sha : String
  baseline_sha : String?
  summary_status : String
  created_at : String
  checks : Array[AcceptanceCheckResult]
}

///|
#derive(ToJson, FromJson, Eq, Debug)
pub(all) struct RunAcceptanceReports {
  run_number : RunNumber
  commit_sha : CommitId
  reports : Array[AcceptanceReportItem]
}
