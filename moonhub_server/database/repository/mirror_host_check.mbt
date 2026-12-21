///|
pub struct Destination {
  url : String
}

///|
pub async fn mirror_url(
  tx : @database.DbTransaction,
  id : Int64,
  repository_id : @domain.RepositoryId,
  version : Int64,
) -> Destination? {
  tx
  .query_opt(
    "SELECT url FROM repository_mirror WHERE id=$1 AND repository_id=$2 AND version=$3 AND active=FALSE",
    params=[id, repository_id.0, version],
  )
  .map(row => Destination::{ url: row.get_name("url"), })
}

///|
pub async fn clear_host_check(
  tx : @database.DbTransaction,
  id : Int64,
) -> Int32 {
  tx.execute("DELETE FROM mirror_host_check WHERE mirror_id=$1", params=[id])
}

///|
pub async fn save_host_check(
  tx : @database.DbTransaction,
  id : Int64,
  version : Int64,
  url : String,
  challenge : String,
  keys : String,
) -> Int32 {
  tx.execute(
    "INSERT INTO mirror_host_check(mirror_id,version,url,challenge,host_keys) VALUES($1,$2,$3,$4,$5) ON CONFLICT(mirror_id) DO UPDATE SET version=excluded.version,url=excluded.url,challenge=excluded.challenge,host_keys=excluded.host_keys,created_at=to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')",
    params=[id, version, url, challenge, keys],
  )
}

///|
pub struct HostCheck {
  host_keys : String
}

///|
pub async fn host_check(
  tx : @database.DbTransaction,
  id : Int64,
  repository_id : @domain.RepositoryId,
  version : Int64,
  challenge : String,
) -> HostCheck? {
  tx
  .query_opt(
    "SELECT c.host_keys FROM mirror_host_check c JOIN repository_mirror m ON m.id=c.mirror_id WHERE m.id=$1 AND m.repository_id=$2 AND m.version=$3 AND m.active=FALSE AND c.version=m.version AND c.url=m.url AND c.challenge=$4 AND c.created_at>=to_char(clock_timestamp() AT TIME ZONE 'UTC' + interval '-10 minutes', 'YYYY-MM-DD HH24:MI:SS')",
    params=[id, repository_id.0, version, challenge],
  )
  .map(row => HostCheck::{ host_keys: row.get_name("host_keys"), })
}

///|
pub async fn confirm_host(
  tx : @database.DbTransaction,
  keys : String,
  actor_id : @domain.UserId,
  id : Int64,
) -> Int32 {
  tx.execute(
    "UPDATE repository_mirror SET host_keys=$1,creator_id=$2,version=version+1,generation=generation+1,status='disabled',attempts=0,last_error='',lease=NULL,locked_at=NULL WHERE id=$3",
    params=[keys, actor_id.0, id],
  )
}
