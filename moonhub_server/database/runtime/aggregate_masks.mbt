///|
pub struct MaskOwner {
  has_calls : Bool
  public_id : @ids.PublicRunId
}

///|
fn decode_mask_owner(row : @database.DbRow) -> MaskOwner raise {
  {
    has_calls: row.get_name("has_calls"),
    public_id: row.get_name("public_id"),
  }
}

///|
pub async fn mask_owner(
  tx : @database.DbTransaction,
  run_id : @ids.RunId,
) -> MaskOwner {
  decode_mask_owner(
    tx.query_one(
      "SELECT COALESCE(public_run_id,id) AS public_id,EXISTS (SELECT 1 FROM json_each(definition_json,'$.jobs') j WHERE json_type(j.value,'$.reusable_call')='object') AS has_calls FROM pipeline_current_run WHERE id=?",
      params=[run_id],
    ),
  )
}

///|
pub async fn has_overflow(
  tx : @database.DbTransaction,
  public_id : @ids.PublicRunId,
) -> Unit? {
  tx
  .query_opt(
    "SELECT digest FROM pipeline_call_secret_hash WHERE public_run_id=? AND units=0",
    params=[public_id],
  )
  .map(_ => ())
}

///|
pub async fn mask_count(
  tx : @database.DbTransaction,
  public_id : @ids.PublicRunId,
) -> Int64 {
  tx
  .query_one(
    "SELECT count(*) AS n FROM pipeline_call_secret_hash WHERE public_run_id=?",
    params=[public_id],
  )
  .get_name("n")
}

///|
pub struct SecretValue {
  value : String
}

///|
fn decode_secret_value(row : @database.DbRow) -> SecretValue raise {
  { value: row.get_name("value"), }
}

///|
pub async fn delivered_masks(
  tx : @database.DbTransaction,
  attempt_id : @ids.AttemptId,
) -> Array[SecretValue] {
  tx
  .query_all("SELECT value FROM pipeline_secret_delivery WHERE attempt_id=?", params=[
    attempt_id,
  ])
  .map(decode_secret_value)
}

///|
pub async fn insert_overflow(
  tx : @database.DbTransaction,
  public_id : @ids.PublicRunId,
) -> Int32 {
  tx.execute(
    "INSERT INTO pipeline_call_secret_hash(public_run_id,digest,units) VALUES(?,'overflow',0) ON CONFLICT DO NOTHING",
    params=[public_id],
  )
}

///|
pub async fn insert_mask(
  tx : @database.DbTransaction,
  public_id : @ids.PublicRunId,
  digest : String,
  units : Int64,
) -> Int32 {
  tx.execute(
    "INSERT INTO pipeline_call_secret_hash(public_run_id,digest,units) VALUES(?,?,?) ON CONFLICT DO NOTHING",
    params=[public_id, digest, units],
  )
}

///|
pub struct MaskDigest {
  units : Int64
  digest : String
}

///|
fn decode_mask_digest(row : @database.DbRow) -> MaskDigest raise {
  { units: row.get_name("units"), digest: row.get_name("digest"), }
}

///|
pub async fn call_masks(
  tx : @database.DbTransaction,
  public_id : @ids.PublicRunId,
) -> Array[MaskDigest] {
  tx
  .query_all(
    "SELECT digest,units FROM pipeline_call_secret_hash WHERE public_run_id=?",
    params=[public_id],
  )
  .map(decode_mask_digest)
}
