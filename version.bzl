# The release of cabal-buck2 that this checkout of haskell-buck2 is for: there
# is a branch of the same name for each release. cabal-buck2 checks it, and so
# does the build spec of each package it generates.
CABAL_BUCK2_VERSION = "0.7.0.0"

# The release of buck2 that this prelude is for. Each release of cabal-buck2
# uses one release of buck2, and only a release that ghcup has, so that users
# can install it with ghcup. `cabal buck2` warns if the buck2 on the PATH
# isn't this one.
#
# BUCK2_VERSION is what the release's binary prints for `buck2 --version`,
# which is how `cabal buck2` recognises the release. The binary prints the
# date of the commit that it was built from, which is usually the day before
# the date that names the release.
BUCK2_RELEASE = "2026-12-01"
BUCK2_VERSION = "2026-11-30-18eb3682be53f039c676bf68b76db91d7fda9afb"
