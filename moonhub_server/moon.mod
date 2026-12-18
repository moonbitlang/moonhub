// Learn more about moon.mod configuration:
// https://docs.moonbitlang.com/en/latest/toolchain/moon/module.html

name = "hackwaly/moonhub_server"

version = "0.1.0"

readme = "README.md"

repository = "https://github.com/moonbitlang/moonhub"

license = "Apache-2.0"

keywords = [ "cli", "git", "collaboration" ]

description = "MoonHub server and collaboration services"

import {
  "moonbitlang/async@0.22.9",
  "moonbitlang/x@0.5.9",
  "moonbitstack/moondb@0.2.8",
  "moonbitlang/moonback@0.8.10",
  "moonbit-community/rabbita@0.17.0",
  "moonbit-community/email@0.0.1",
  "moonbit-community/moondiff@0.1.5",
  "moonbit-community/yaml@0.0.10",
  "moonbit-community/cmark@0.4.17",
  "moonbit-community/postgres@0.1.4",
  "hackwaly/moonhub_shared_types@0.1.0",
  "hackwaly/moonhub_domain@0.1.0",
  "hackwaly/moonhub_api@0.1.0",
  "hackwaly/moonhub_diff_protocol@0.1.0",
  "hackwaly/moonhub_io@0.1.0",
  "hackwaly/moonhub_runner@0.1.2",
  "hackwaly/moonhub_runner_runtime@0.1.1",
  "hackwaly/moonhub_runner_protocol@0.2.0",
}

preferred_target = "native"
