///|
struct Service {
  pool : @database.Database
  storage : @storage.Config?
  downloads : @async.Semaphore
  clock : () -> Int64
}

///|
pub fn Service::new(
  pool : @database.Database,
  storage? : @storage.Config,
  clock~ : () -> Int64 = () => @env.now().reinterpret_as_int64(),
) -> Service {
  { pool, clock, storage, downloads: @async.Semaphore(4), }
}
