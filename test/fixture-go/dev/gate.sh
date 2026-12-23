#!/bin/sh
# The Go quality gate (ukubi-go README, "The gate"): the version is in dev/gate/go.mod; the fixture has no .gate.yml.
# [base]: a ref or a sha; default the CI event's, or origin/main.
exec go tool -modfile=dev/gate/go.mod ukubicheck gate "$@"
