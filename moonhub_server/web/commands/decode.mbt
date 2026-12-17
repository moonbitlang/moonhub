///|
pub fn[T : @json.FromJson] decode(fields : Map[String, Json]) -> T raise {
  @json.from_json(Json::object(fields)) catch {
    @json.JsonDecodeError((path, message)) =>
      raise @domain.BadRequest(
        message="Invalid request at " + path.to_string() + ": " + message,
      )
  }
}
