///|
let default_mail_outbox_dir : String = "_build/mail_outbox"

///|
let default_mail_from : String = "moonhub@localhost"

///|
pub(all) enum MailTransportConfig {
  File(outbox_dir~ : String)
  Smtp(config~ : @transport.SmtpConfig, from~ : String)
}

///|
pub using @queries {type SmtpSettings, type MailSettings}

///|
pub struct EmailOutboxMessage {
  id : Int64
  priv claim : String
  to_email : String
  subject : String
  body : String
}

///|
#derive(Debug)
suberror MailConfigError {
  Invalid(message~ : String)
}

///|
#derive(Debug)
suberror MailDeliveryError {
  Rejected(message~ : String)
}

///|
fn mail_worker_id() -> String {
  "moonhub"
}

///|
fn mail_outbox_dir_from_env() -> String {
  @env.get_env_var("MAIL_OUTBOX_DIR").unwrap_or(default_mail_outbox_dir)
}

///|
fn default_smtp_settings() -> SmtpSettings {
  {
    host: "",
    port: 587,
    security: "starttls",
    auth: "plain",
    username: "",
    password: "",
    tls_trust: "system",
    tls_root_cert_file: "",
    helo_name: "localhost",
    from: default_mail_from,
  }
}

///|
pub async fn load_mail_settings(pool : @database.Database) -> MailSettings {
  if @queries.settings(pool) is Some(row) {
    row
  } else {
    { transport: "file", smtp: default_smtp_settings(), }
  }
}

///|
fn smtp_config_from_settings(
  settings : SmtpSettings,
) -> @transport.SmtpConfig raise MailConfigError {
  guard !settings.host.is_empty() else {
    raise Invalid(message="SMTP host is required")
  }
  let security : @transport.SmtpSecurity = match settings.security.to_lower() {
    "plain" => Plain
    "starttls" | "start_tls" => StartTls
    "tls" | "ssl" => Tls
    value =>
      raise Invalid(
        message="SMTP security must be plain, starttls, or tls, got \{value}",
      )
  }
  let auth : @transport.SmtpAuth = match settings.auth.to_lower() {
    "none" => None
    "plain" => Plain(settings.username, settings.password)
    "login" => Login(settings.username, settings.password)
    "xoauth2" => Xoauth2(settings.username, settings.password)
    value =>
      raise Invalid(
        message="SMTP authentication must be none, plain, login, or xoauth2, got \{value}",
      )
  }
  let tls_trust : @transport.SmtpTlsTrust = match
    settings.tls_trust.to_lower() {
    "system" | "system_root" => SystemRoot
    "insecure" | "insecure_no_verify" => InsecureNoVerify
    "custom_pem_file" | "custom" => CustomPemFile(settings.tls_root_cert_file)
    value =>
      raise Invalid(
        message="SMTP TLS trust must be system, insecure, or custom, got \{value}",
      )
  }
  @transport.SmtpConfig::new(
    settings.host,
    settings.port,
    hello_name=settings.helo_name,
    security~,
    auth~,
    tls_trust~,
    timeouts=@transport.SmtpTimeouts::new(
      connect_ms=10_000,
      greeting_ms=10_000,
      command_ms=10_000,
      data_ms=120_000,
      idle_ms=60_000,
    ),
    retry_policy=@transport.SmtpRetryPolicy::new(
      max_retries=1,
      retry_delay_ms=250,
      retry_on_connection_failure=true,
      retry_on_timeout=true,
      retry_on_transient_failure=true,
    ),
    reuse_connection=true,
  )
}

///|
pub async fn mail_transport_from_db(
  pool : @database.Database,
) -> MailTransportConfig {
  let settings = load_mail_settings(pool)
  match settings.transport.to_lower() {
    "file" => File(outbox_dir=mail_outbox_dir_from_env())
    "smtp" =>
      Smtp(
        config=smtp_config_from_settings(settings.smtp),
        from=settings.smtp.from,
      )
    value => raise Invalid(message="invalid mail transport: \{value}")
  }
}

///|
fn configured_mail_workers() -> Int32 {
  match @env.get_env_var("MOONHUB_MAIL_WORKERS") {
    Some(raw) => {
      let trimmed = raw.trim()
      if trimmed.is_empty() {
        2
      } else {
        let parsed = Some(@string.parse_int(trimmed)) catch { _ => None }
        match parsed {
          Some(n) if n < 1 => 1
          Some(n) if n > 8 => 8
          Some(n) => n
          None => 2
        }
      }
    }
    None => 2
  }
}

///|
pub fn start_mail_worker(
  pool : @database.Database,
  group : @async.TaskGroup[Unit],
  workers? : Int32,
) -> Unit {
  let count = match workers {
    Some(n) if n < 1 => 1
    Some(n) if n > 8 => 8
    Some(n) => n
    None => configured_mail_workers()
  }
  let base_id = mail_worker_id()
  for i in 0..<count {
    let worker_id = if count == 1 { base_id } else { "\{base_id}-\{i + 1}" }
    group.spawn_bg(no_wait=true, allow_failure=true, () => {
      run_mail_worker(pool, worker_id)
    })
  }
}

///|
pub async fn run_mail_worker(
  pool : @database.Database,
  worker_id : String,
) -> Unit {
  for ;; {
    let processed = deliver_next_email(
      pool,
      worker_id,
      mail_transport_from_db(pool),
    ) catch {
      err => {
        println("mail worker error: \{err}")
        false
      }
    }
    if !processed {
      @async.sleep(1000)
    }
  }
}

///|
pub async fn deliver_next_email(
  pool : @database.Database,
  worker_id : String,
  transport : MailTransportConfig,
) -> Bool {
  if claim_next_email(pool, worker_id) is Some(message) {
    let delivered = try {
      let provider_message_id = deliver_email(transport, message)
      mark_email_delivered(pool, message, provider_message_id)
      true
    } catch {
      err => {
        println("email delivery \{message.id} failed: \{err}")
        mark_email_failed(pool, message, "\{err}")
        false
      }
    }
    let _ = delivered
    true
  } else {
    false
  }
}

///|
async fn deliver_email(
  transport : MailTransportConfig,
  message : EmailOutboxMessage,
) -> String {
  match transport {
    File(outbox_dir~) => deliver_email_to_file(outbox_dir, message)
    Smtp(config~, from~) => deliver_email_to_smtp(config, from, message)
  }
}

///|
pub async fn claim_next_email(
  pool : @database.Database,
  worker_id : String,
) -> EmailOutboxMessage? {
  // Release cleanup locks before competing with other workers for a claim.
  ignore(pool.with_transaction(tx => @queries.sweep_invalid_invitations(tx)))
  pool.with_transaction(tx => {
    @queries.claim_next_email(tx, worker_id).map(message => {
      id: message.id,
      claim: message.claim,
      to_email: message.to_email,
      subject: message.subject,
      body: message.body,
    })
  })
}

///|
async fn deliver_email_to_file(
  outbox_dir : String,
  message : EmailOutboxMessage,
) -> String {
  let provider_message_id = "file-\{message.id}"
  let outbox_dir = @domain.trim_trailing_slash(outbox_dir)
  @fs.mkdir(outbox_dir, recursive=true) catch {
    @os_error.OSError(_) => ()
    err => raise err
  }
  let path = "\{outbox_dir}/\{message.id}.eml"
  let content =
    $|To: \{message.to_email}
    $|Subject: \{message.subject}
    $|
    $|\{message.body}
  @fs.write_file(path, content, create_mode=CreateOrTruncate)
  provider_message_id
}

///|
async fn deliver_email_to_smtp(
  config : @transport.SmtpConfig,
  from : String,
  message : EmailOutboxMessage,
) -> String {
  let sender = mailbox_or_raise("SMTP From address", from)
  let recipient = mailbox_or_raise("message recipient", message.to_email)
  let email_message = message_or_raise(sender, recipient, message)
  let envelope = envelope_or_raise(sender, recipient)
  let transport = @transport.SmtpTransport::new(config)
  defer transport.close()
  let outcome = transport.send_message(envelope, email_message)
  if !outcome.rejected.is_empty() || outcome.accepted.is_empty() {
    raise MailDeliveryError::Rejected(message=outcome.response)
  }
  "smtp: \{outcome.response}"
}

///|
fn mailbox_or_raise(
  label : String,
  address : String,
) -> @core.Mailbox raise MailDeliveryError {
  match @core.Mailbox::address_only(address) {
    Ok(mailbox) => mailbox
    Err(_) => raise Rejected(message="invalid \{label}: \{address}")
  }
}

///|
fn envelope_or_raise(
  sender : @core.Mailbox,
  recipient : @core.Mailbox,
) -> @core.Envelope raise MailDeliveryError {
  match @core.Envelope::new(sender, [recipient]) {
    Ok(envelope) => envelope
    Err(_) => raise Rejected(message="invalid envelope")
  }
}

///|
fn message_or_raise(
  sender : @core.Mailbox,
  recipient : @core.Mailbox,
  message : EmailOutboxMessage,
) -> @core.Message raise MailDeliveryError {
  match
    @core.Message::new(
      sender,
      [recipient],
      [],
      [],
      message.subject,
      @core.Body::plain_text(message.body),
      [],
    ) {
    Ok(email_message) => email_message
    Err(_) => raise Rejected(message="invalid email message")
  }
}

///|
pub async fn mark_email_delivered(
  pool : @database.Database,
  message : EmailOutboxMessage,
  provider_message_id : String,
) -> Unit {
  let _ = @queries.mark_delivered(
    pool,
    provider_message_id,
    message.id,
    message.claim,
  )
}

///|
pub async fn mark_email_failed(
  pool : @database.Database,
  message : EmailOutboxMessage,
  error : String,
) -> Unit {
  let _ = @queries.mark_failed(pool, error, message.id, message.claim)
}
