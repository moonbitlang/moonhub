///|
test "AWS launch template tolerates extensions and on-demand null market" {
  let template = WorkerTemplate::decode_all([
      {
        "image": "ami",
        "disks": [
          {
            "Encrypted": true,
            "DeleteOnTermination": true,
            "VolumeType": "gp3",
          },
          { "Encrypted": true },
          {},
        ],
        "placement": {
          "Tenancy": "host",
          "HostResourceGroupArn": "arn:group",
          "extra": true,
        },
        "market": null,
      },
    ])[0]
  assert_true(template.market is None)
  assert_true(
    template.placement
    is Some({ tenancy: Some("host"), host_group: Some("arn:group"), }),
  )
  guard template.disks is Some(disks) else { fail("missing disks") }
  assert_true(
    disks[0].encrypted == Some(true) &&
    disks[0].delete_on_termination == Some(true),
  )
  assert_true(
    disks[1].delete_on_termination is None && disks[2].encrypted is None,
  )
}
