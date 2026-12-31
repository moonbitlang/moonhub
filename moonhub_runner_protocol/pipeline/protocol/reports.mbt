///|
pub let report_summary_limit : Int32 = 1048576

///|
pub let report_annotation_limit : Int32 = 262144

///|
pub let report_max_entries : Int32 = 64

///|
pub let report_max_annotations : Int32 = 200

///|
pub let report_max_revision : Int32 = 256

///|
pub let report_annotation_message_limit : Int32 = 16384

///|
pub let report_annotation_title_limit : Int32 = 200

///|
pub let report_annotation_file_limit : Int32 = 1024

///|
pub let report_max_raw_bytes : Int32 = 4194304

///|
pub let report_max_envelope_bytes : Int32 = 4259840

///|
#derive(ToJson, FromJson, Debug, Eq)
pub(all) struct Annotation {
  severity : String
  message : String
  title : String
  file : String
  line : Int32
  end_line : Int32
  column : Int32
  end_column : Int32
}

///|
#derive(ToJson, FromJson, Debug, Eq)
pub(all) struct StepReport {
  step_id : String
  summary : String
  annotations : Array[Annotation]
}

///|
#derive(ToJson, FromJson, Debug, Eq)
pub(all) struct JobReport {
  revision : Int32
  entries : Array[StepReport]
  truncated : Bool
}

///|
#derive(ToJson, FromJson)
pub(all) struct ReportRequest {
  version : Int32
  execution_id : String
  report : JobReport
}
