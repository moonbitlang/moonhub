///|
async test "history preparation shares one budget and propagates cleanup failure" {
  let environment : @environment.Definition = {
    name: "debian",
    selector: "debian-12",
    architecture: "x64",
    labels: [],
    image: "registry.example/runner@sha256:" + "a".repeat(64),
  }
  let prepared = Ref(false)
  let cleaned = Ref(false)
  let result = prepare_historical(
    test_options(),
    environment,
    prepare=_ => {
      @async.sleep(30)
      prepared.val = true
    },
    timeout_ms=60,
    verify=(_, _) => {
      defer {
        cleaned.val = true
      }
      @async.sleep(1000)
      []
    },
  )
  assert_true(result is None && prepared.val && cleaned.val)
  try
    ignore(
      prepare_historical(
        test_options(),
        environment,
        prepare=_ => (),
        timeout_ms=30,
        verify=(_, _) => {
          defer {
            raise CleanupFailure
          }
          @async.sleep(1000)
          []
        },
      ),
    )
  catch {
    CleanupFailure => ()
    err => raise err
  } noraise {
    _ => fail("history cleanup failure was treated as an unavailable image")
  }
}

///|
async test "history deadlines reap pull and probe subprocesses and remove probe containers" {
  if @platform.windows() {
    return
  }
  let root = @fs.tmpdir(prefix="moonhub-history-budget-")
  defer @fs.rmdir(root, recursive=true)
  let environment : @environment.Definition = {
    name: "debian",
    selector: "debian-12",
    architecture: "x64",
    labels: [],
    image: "registry.example/runner@sha256:" + "a".repeat(64),
  }
  for stage in ["pull", "run"] {
    let adapter = root + "/docker"
    let pid = root + "/pid"
    let removed = root + "/removed"
    @fs.write_file(
      adapter,
      "#!/bin/sh\ncase \"$1\" in\n" +
      "  image) case \"$*\" in *io.moonhub.runner.execution*) echo linux-ci-v1; exit 0;; esac; " +
      (if stage == "pull" { "exit 1" } else { "exit 0" }) +
      ";;\n" +
      "  " +
      stage +
      ") echo $$ > '" +
      pid +
      "'; exec sleep 60;;\n" +
      "  rm) echo removed > '" +
      removed +
      "';;\nesac\n",
      permission=0o700,
    )
    let options = {
      ..test_options(),
      docker: adapter,
      mode: LinuxCI,
      runner_image: environment.image,
    }
    assert_true(
      prepare_historical(options, environment, timeout_ms=15000) is None,
    )
    let mut attempts = 0
    while !@fs.exists(pid) && attempts < 3000 {
      attempts += 1
      @async.sleep(10)
    }
    assert_true(@fs.exists(pid), msg="Docker adapter did not start")
    let child = @fs.read_file(pid).text().trim().to_owned()
    assert_true(
      !@fs.exists("/proc/" + child),
      msg="timed-out Docker child was not reaped",
    )
    assert_eq(@fs.exists(removed), stage == "run")
  }
}
