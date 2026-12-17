///|
pub fn ssh_key_response(key : @ssh.UserSshKey) -> @v1.SshKeyResponse raise {
  {
    id: @v1.ResourceId::new(key.id),
    title: key.title,
    fingerprint: key.fingerprint,
    created_at: timestamp(key.created_at),
    last_used_at: Nullable(key.last_used_at.map(timestamp)),
    revoked_at: Nullable(key.revoked_at.map(timestamp)),
  }
}
