---
description: Review everything since the last release and say whether it is ready; cut it after I say go
agent: build
---

Load the `prepare-release` skill and follow it from phase 1.

Run the assessment (phases 1 to 5) and give me the verdict. Stop there.
Do not start phase 6 (version bump, release notes, release PR, draft
release) until I say go for a specific version. Never publish the release,
push a tag, or run `mix hex.publish`.

$ARGUMENTS
