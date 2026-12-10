// Learn more about moon.mod configuration:
// https://docs.moonbitlang.com/en/latest/toolchain/moon/module.html

name = "hackwaly/moonhub"

version = "0.1.2"

readme = "README.md"

repository = "https://github.com/moonbitlang/moonhub"

license = "Apache-2.0"

keywords = [ "cli", "git", "collaboration" ]

description = "MoonHub collaboration CLI for merge requests, issues and CI"

import {
  "moonbitlang/async@0.22.9",
  "moonbitlang/x@0.5.9",
  "moonbitstack/moondb@0.2.8",
  "moonbitstack/moonsqlite@0.3.7",
  "moonbitlang/moonback@0.8.10",
  "moonbit-community/rabbita@0.17.0",
  "moonbit-community/email@0.0.1",
  "moonbit-community/moondiff@0.1.5",
  "moonbit-community/yaml@0.0.10",
  "moonbit-community/cmark@0.4.17",
  "moonbit-community/postgres@0.1.4",
}

preferred_target = "native"
