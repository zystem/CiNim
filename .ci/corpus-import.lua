-- A one-off pipeline: puts the corpus that the Buildbot kept for a repository into the cache of the organisation, where the weekly fuzz run (.ci/fuzz.lua) restores it. docs/fuzzing.md, "The corpora of the Buildbot".
-- The Buildbot's backup (corpus-backup/<date>/fuzzall-<repository>.tar in its S3 store, tar of the folder of the repository on its worker: `<repository>/corpus/<target>/<input>`, and `runs`, which is not taken) is read by one
-- short-lived presigned address (URL), checked against the SHA-256 of the tar that its manifest gives (SHA256), and only `<repository>/corpus` is unpacked. The corpus is saved under the key `fuzz-<NAME>-corpus-import-<time>`:
-- it begins with the prefix that .ci/fuzz.lua looks for (`fuzz-<NAME>-corpus-`), so the next fuzz run of that name in the same project restores it (the cache belongs to the project, so run this in the project of the weekly triggers).
-- The address is a launch parameter and so is seen in the run; it is good for an hour and for one object, and nothing is kept of it. No token and no secret is in the Pod.
local GIT = "alpine/git:v2.47.2@sha256:062a01ad7a0eb17cff382bc5e26086b4d710e56dfdfdf001109a49b6d9bd378c"
local IMPORT = [[
set -eu
wget -q -O backup.tar "$URL"
echo "$SHA256  backup.tar" | sha256sum -c -
tar -xf backup.tar "$DIR/corpus"
rm -f backup.tar
rm -rf corpus
mv "$DIR/corpus" corpus
n=$(find corpus -type f | wc -l)
[ "$n" -gt 0 ] || { echo "no input in $DIR/corpus" >&2; exit 1; }
echo "imported $n files in $(ls corpus | wc -l) targets"
]]

return ci.pipeline({
  name = "cinim-corpus-import",
  params = {
    NAME = ci.string{required = true, max_length = 60, pattern = "[%w%._%-]+"},       -- the name of the corpus cache, as the NAME of the fuzz run (empty there: the last part of REPO)
    DIR = ci.string{required = true, max_length = 60, pattern = "[%w%._%-]+"},        -- the folder of the repository in the tar (the name the Buildbot gave it)
    URL = ci.string{required = true, max_length = 2000, pattern = "https?://[%w%._%-:/%%?&=+~]+"},   -- a presigned address of the tar
    SHA256 = ci.string{required = true, max_length = 64, pattern = "%x+"},            -- the SHA-256 of the tar (its manifest has it)
  },
  main = function(run)
    local p = run.params
    if #p.SHA256 ~= 64 then error("SHA256 is 64 hexadecimal digits") end
    ci.single['m']{ image = GIT, profile = "build", workspace = "isolated", body = function(j)
      j:run(step.sh['d']{ cmd = IMPORT, env = { URL = p.URL, SHA256 = p.SHA256, DIR = p.DIR } })
      j:run(step.cache_save['s']{ key = "fuzz-" .. p.NAME .. "-corpus-import-" .. string.format("%d", ci.now()), paths = { "corpus" } })
    end }
  end,
})
