///|
pub(all) struct TestSmtpTranscript {
  lines : Array[String]
  mut data : String
}

///|
pub async fn run_one_message_smtp_server(
  server : @socket.TcpServer,
  transcript : TestSmtpTranscript,
  on_connect? : async () -> Unit,
) -> Unit {
  defer server.close()
  match @async.with_timeout_opt(5000, () => server.accept()) {
    Some(conn) => {
      defer conn.close()
      let reader = @io.Utf8Reader(conn)
      if on_connect is Some(connected) {
        connected()
      }
      conn.write(b"220 moonhub test smtp\r\n")
      let mut in_data = false
      for ;; {
        if reader.read_until("\r\n") is Some(line) {
          if in_data {
            if line == "." {
              in_data = false
              conn.write(b"250 queued test-message\r\n")
            } else {
              transcript.data = transcript.data + line + "\n"
            }
          } else {
            transcript.lines.push(line)
            if line.has_prefix("EHLO ") {
              conn.write(b"250-localhost\r\n250 AUTH PLAIN\r\n")
            } else if line.has_prefix("AUTH PLAIN ") {
              conn.write(b"235 authenticated\r\n")
            } else if line.has_prefix("MAIL FROM:") {
              conn.write(b"250 sender ok\r\n")
            } else if line.has_prefix("RCPT TO:") {
              conn.write(b"250 recipient ok\r\n")
            } else if line == "DATA" {
              conn.write(b"354 end with <CRLF>.<CRLF>\r\n")
              in_data = true
            } else if line == "QUIT" {
              conn.write(b"221 bye\r\n")
              return
            } else {
              conn.write(b"500 unsupported\r\n")
            }
          }
        } else {
          return
        }
      }
    }
    None => fail("smtp test server did not receive a connection")
  }
}
