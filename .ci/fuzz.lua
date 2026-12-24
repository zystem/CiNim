-- One scheduled fuzz run of a repository that has the one entry point `tools/fuzz.py` (CLAUDE.md "One entry point for fuzzing"; docs/fuzzing.md is the how-to). This script is the same for every
-- repository: the repository is a launch parameter (REPO), so one project of the organisation with one trigger for each repository runs them all, and a repository needs no file of its own.
--
--   1. the worker image (`fuzz-go:<hash of tools/image/Dockerfile.fuzzgo>` for a Go repository, `fuzz-nim:<hash of tools/image/Dockerfile.fuzznim>` for a Nim one: the parameter LANGUAGE) is made when the registry has none;
--   2. one job: the repository is checked out into `src`, the corpus of the last run is restored (a cache of the organisation named for the repository: the fuzz folders of the targets),
--      `tools/fuzz.py` runs with the seconds asked for and writes `out/junit.xml` and the crashes under `out/crashes`, the grown corpus is saved under a new key (a cache key is never replaced,
--      docs/cache.md, and `run.tag` is the same for two runs of one commit on one day, so the time of the save is in the key too), `out/**` is uploaded as artifacts **also when the fuzzing failed** (an artifact is taken after a step that succeeded, so the upload is a step of its own), and only then
--      does the run fail with the code of `tools/fuzz.py`.
-- The fuzz job holds the lock `fuzz` of the organisation (D-51): the fuzz runs of all repositories go one at a time, in the order they came, so that they take one build Pod's share of the cluster
-- (the CPU limit of a build Pod, 4 cores of the 24 of three workers) and the other work of the organisation goes on beside them. A run that waits for the lock is suspended: it holds no Pod and no place.
-- The lock is let go when the job ends, also with the error below.
-- A Nim repository runs under LeakSanitizer, which stops the threads of its own process with ptrace: its fuzz job is of the profile `sanitize` (a build Pod with SYS_PTRACE, docs/fuzzing.md), a Go one of `build`.
-- The cache folder is given as an absolute path (the workspace is the current folder of the step): Go refuses a relative GOMODCACHE, and a `tools/fuzz.py` that does not make the path absolute failed on it.
-- The exit code of `tools/fuzz.py` is the verdict (0 only when no target failed and each ran 90 % of its seconds); no token and no write access to the repository is in the Pod: what a run found
-- is an artifact that a person takes and turns into a pull request.
local KINDS = {
  go = { image = "fuzz-go", dockerfile = "tools/image/Dockerfile.fuzzgo", profile = "build" },
  go127 = { image = "fuzz-go127", dockerfile = "tools/image/Dockerfile.fuzzgo127", profile = "build" },
  nim = { image = "fuzz-nim", dockerfile = "tools/image/Dockerfile.fuzznim", profile = "sanitize" },
}
local GIT = "alpine/git:v2.47.2@sha256:062a01ad7a0eb17cff382bc5e26086b4d710e56dfdfdf001109a49b6d9bd378c"
-- --cache is an absolute path: Go refuses a relative GOMODCACHE, and a `tools/fuzz.py` that does not make the path absolute failed on it (blobgate, 2026-12-23).
-- tools/fuzz.py runs from the root of the repository (its contract is `python3 -I tools/fuzz.py ...`, and hsmgate's script lists the packages of the folder it is started in), so the step goes into `src` and
-- every path is given absolute, from the workspace (found 2026-12-24: from the workspace hsmgate stopped at `go test -list ./...`, "directory prefix . does not contain main module").
local FUZZ_ARGS = "W=\"$PWD\" && cd src && python3 -I tools/fuzz.py --seconds \"$FUZZ_SECONDS\" --corpus \"$W/corpus\" --crashes \"$W/out/crashes\" --cache \"$W/cache\" --junit \"$W/out/junit.xml\""

return ci.pipeline({
  name = "cinim-fuzz",
  params = {
    REPO = ci.string{required = true, max_length = 300},                              -- the https address of the repository to fuzz
    REF = ci.string{default = "main", max_length = 100, pattern = "[%w%._%-/]+"},     -- its branch, tag or SHA
    NAME = ci.string{default = "", max_length = 60, pattern = "[%w%._%-]*"},          -- the name of its corpus cache; empty: the last part of REPO without `.git`
    LANGUAGE = ci.choice({ "go", "go127", "nim" }, { default = "go" }),                 -- the language of the repository: the worker image (go127: a program on Go 1.27.5), and for Nim the profile `sanitize` (LeakSanitizer needs ptrace)
    SECONDS = ci.number{default = 600, min = 60, max = 604800, integer = true},       -- seconds for all targets together (the contract's --seconds); the step's timeout is these and 1500 more
    REGISTRY = ci.string{required = true, max_length = 200},                          -- host[:port][/path], as the build Pods reach the registry; the worker image is $REGISTRY/fuzz-go
    REGISTRY_INSECURE = ci.bool{default = true},
    REGISTRY_LOGIN = ci.bool{default = false},                                        -- log in with the secret REGISTRY_DOCKER_CONFIG to push the worker image
    PULL_REGISTRY = ci.string{default = "", max_length = 200},                        -- the name the nodes pull the image from; empty: the same as REGISTRY
    IMAGE = ci.string{default = "", max_length = 300},                                -- a worker image that exists (host/name:tag); empty: `<fuzz-go or fuzz-nim>:<hash>` is looked for in REGISTRY and made when missing (that needs REGISTRY_LOGIN, which only a run on a protected ref may use)
  },
  main = function(run)
    local p = run.params
    local kind = KINDS[p.LANGUAGE]
    local pull = (p.PULL_REGISTRY ~= "") and p.PULL_REGISTRY or p.REGISTRY
    local self_repo = (run.source.repository ~= "") and run.source.repository or "https://github.com/zystem/CiNim.git"
    local self_ref = (run.source.commit ~= "") and run.source.commit or "main"
    local name = p.NAME
    if name == "" then name = p.REPO:gsub("/+$", ""):gsub("%.git$", ""):match("([^/]+)$") or "repository" end
    -- 1. the worker image, once for as long as its Dockerfile stays the same
    local image = p.IMAGE
    if image == "" then
      local hash
      ci.single['k']{ image = GIT, profile = "build", workspace = "isolated", body = function(j)
        j:checkout{ url = self_repo, ref = self_ref }
        hash = j:run(step.sh['1']{ cmd = "sha256sum src/" .. kind.dockerfile .. " | cut -c1-16 | sed 's/^/HASH=/' >> \"$CICD_OUTPUT\"" }).outputs.HASH
        if not hash or #hash < 16 then error("no hash of " .. kind.dockerfile) end
        j:image({ name = kind.image, registry = p.REGISTRY, dockerfile = kind.dockerfile, tag = hash, insecure = p.REGISTRY_INSECURE, login = p.REGISTRY_LOGIN,
                  skip_if_present = true })
      end }
      image = pull .. "/" .. kind.image .. ":" .. hash
    end
    -- 2. the run
    local prefix = "fuzz-" .. name .. "-corpus-"
    ci.single['f']{ image = image, profile = kind.profile, lock = "fuzz", workspace = "isolated", timeout = tostring(p.SECONDS + 1500) .. "s", body = function(j)
      j:checkout{ url = p.REPO, ref = p.REF, image = GIT }
      j:run(step.cache_restore['c1']{ keys = { prefix .. "none", prefix } })        -- the first key is exact (none matches), the other is a prefix: the latest corpus
      local r = j:run(step.sh['f1']{ cmd = FUZZ_ARGS, env = { FUZZ_SECONDS = tostring(p.SECONDS) }, ignore_failure = true })
      j:run(step.cache_save['c2']{ key = prefix .. run.tag .. "-" .. string.format("%d", ci.now()), paths = { "corpus" } })
      j:run(step.sh['a1']{ cmd = "ls -lR out", artifacts = { upload = { "out/**" } }, ignore_failure = true })
      if r.code ~= 0 then error("tools/fuzz.py ended with code " .. tostring(r.code) .. " (out/junit.xml and the crashes are the artifacts of this run)") end
    end }
  end,
})
