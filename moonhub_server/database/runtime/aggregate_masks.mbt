///|
pub struct MaskOwner {
  has_calls : Bool
  public_id : @ids.PublicRunId
}

///|
fn decode_mask_owner(row : @pgclient.Row) -> MaskOwner raise {
  {
    has_calls: row.get_name("has_calls"),
    public_id: @ids.Id::new(row.get_name("public_id")),
  }
}

///|
pub async fn mask_owner(
  tx : @database.DbTransaction,
  run_id : @ids.RunId,
) -> MaskOwner {
  let sql =
    // language = SQL
    #|SELECT
    #|  COALESCE(public_run_id, id) AS public_id,
    #|  EXISTS (
    #|    SELECT 1
    #|    FROM jsonb_array_elements_text(
    #|      CASE jsonb_typeof(definition_json::jsonb -> 'jobs')
    #|        WHEN 'array' THEN definition_json::jsonb -> 'jobs'
    #|        WHEN 'object' THEN jsonb_path_query_array(definition_json::jsonb -> 'jobs', '$.*')
    #|        ELSE '[]'::jsonb
    #|      END
    #|    ) j
    #|    WHERE jsonb_typeof(j.value::jsonb -> 'reusable_call') = 'object'
    #|  ) AS has_calls
    #|FROM pipeline_current_run
    #|WHERE id = $1
  decode_mask_owner(tx.query_one(sql, params=[run_id.0]))
}

///|
pub async fn has_overflow(
  tx : @database.DbTransaction,
  public_id : @ids.PublicRunId,
) -> Unit? {
  let sql =
    // language = SQL
    #|SELECT digest
    #|FROM pipeline_call_secret_hash
    #|WHERE public_run_id = $1
    #|  AND units = 0
  tx.query_opt(sql, params=[public_id.0]).map(_ => ())
}

///|
pub async fn mask_count(
  tx : @database.DbTransaction,
  public_id : @ids.PublicRunId,
) -> Int64 {
  let sql =
    // language = SQL
    #|SELECT count(*) AS n
    #|FROM pipeline_call_secret_hash
    #|WHERE public_run_id = $1
  tx.query_one(sql, params=[public_id.0]).get_name("n")
}

///|
pub struct SecretValue {
  value : String
}

///|
fn decode_secret_value(row : @pgclient.Row) -> SecretValue raise {
  { value: row.get_name("value"), }
}

///|
let select_pipeline_secret_delivery_sql : String =
  // language = SQL
  #|SELECT value
  #|FROM pipeline_secret_delivery
  #|WHERE attempt_id = $1

///|
pub async fn delivered_masks(
  tx : @database.DbTransaction,
  attempt_id : @ids.AttemptId,
) -> Array[SecretValue] {
  tx
  .query_all(select_pipeline_secret_delivery_sql, params=[attempt_id.0])
  .map(decode_secret_value)
}

///|
pub async fn insert_overflow(
  tx : @database.DbTransaction,
  public_id : @ids.PublicRunId,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_call_secret_hash (public_run_id, digest, units)
    #|VALUES ($1, 'overflow', 0)
    #|ON CONFLICT DO NOTHING
  tx.execute(sql, params=[public_id.0])
}

///|
pub async fn insert_mask(
  tx : @database.DbTransaction,
  public_id : @ids.PublicRunId,
  digest : String,
  units : Int64,
) -> Int32 {
  let sql =
    // language = SQL
    #|INSERT INTO pipeline_call_secret_hash (public_run_id, digest, units)
    #|VALUES ($1, $2, $3)
    #|ON CONFLICT DO NOTHING
  tx.execute(sql, params=[public_id.0, digest, units])
}

///|
pub struct MaskDigest {
  units : Int64
  digest : String
}

///|
fn decode_mask_digest(row : @pgclient.Row) -> MaskDigest raise {
  { units: row.get_name("units"), digest: row.get_name("digest"), }
}

///|
pub async fn call_masks(
  tx : @database.DbTransaction,
  public_id : @ids.PublicRunId,
) -> Array[MaskDigest] {
  let sql =
    // language = SQL
    #|SELECT digest, units
    #|FROM pipeline_call_secret_hash
    #|WHERE public_run_id = $1
  tx.query_all(sql, params=[public_id.0]).map(decode_mask_digest)
}
