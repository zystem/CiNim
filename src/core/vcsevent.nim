## D-100, the pure part: what a git host's webhook says and whether it is signed. No database and no core in it, so that the fuzz targets (tests/fuzz/targets.nim: `vcs_github_event`,
## `vcs_gitlab_event`, `vcs_github_signature`, `vcs_gitlab_token`) can compile it alone. `vcsapprove.nim` exports all of it.
import std/[json, strutils]
import crunchy
import ../common/ctrlauth

type VcsEvent* = object
  relevant*: bool                     ## the event says approve or reject
  repository*, login*, sha*, command*, comment*: string          ## command: approve | reject
  prNumber*: int64                    ## GitHub comments carry no commit: it is asked of the host by the number

func hexOf(a: openArray[byte]): string =
  const d = "0123456789abcdef"
  for b in a:
    result.add d[int(b shr 4)]
    result.add d[int(b and 15)]

proc verifyGithub*(secret, body, header: string): bool =
  ## `X-Hub-Signature-256: sha256=<hex of HMAC-SHA256(secret, body)>`
  if secret.len == 0 or not header.startsWith("sha256="): return false
  constantTimeEqual(header[7 .. ^1].toLowerAscii, hexOf(hmacSha256(secret, body)))

func verifyGitlab*(secret, header: string): bool = secret.len > 0 and constantTimeEqual(header, secret)

func commandOf*(comment: string): string =
  ## the first line of a comment, `/approve` or `/reject` (any case), alone or with words after it
  let first = comment.strip.splitLines()[0].strip.toLowerAscii
  let word = first.split({' ', '\t'})[0]
  if word == "/approve": "approve" elif word == "/reject": "reject" else: ""

proc parseGithub*(event: string; j: JsonNode): VcsEvent =
  if j == nil or j.kind != JObject: return
  result.repository = j{"repository"}{"full_name"}.getStr
  case event
  of "issue_comment":
    if j{"action"}.getStr != "created" or j{"issue"}{"pull_request"}.isNil: return
    result.command = commandOf(j{"comment"}{"body"}.getStr)
    result.comment = j{"comment"}{"body"}.getStr
    result.login = j{"comment"}{"user"}{"login"}.getStr
    result.prNumber = j{"issue"}{"number"}.getBiggestInt
  of "pull_request_review":
    if j{"action"}.getStr != "submitted": return
    result.command = case j{"review"}{"state"}.getStr.toLowerAscii
      of "approved": "approve"
      of "changes_requested": "reject"
      else: ""
    result.comment = j{"review"}{"body"}.getStr
    result.login = j{"review"}{"user"}{"login"}.getStr
    result.sha = j{"pull_request"}{"head"}{"sha"}.getStr
  else: return
  result.relevant = result.command.len > 0 and result.login.len > 0

proc parseGitlab*(event: string; j: JsonNode): VcsEvent =
  if j == nil or j.kind != JObject: return
  result.repository = j{"project"}{"path_with_namespace"}.getStr
  result.login = j{"user"}{"username"}.getStr
  case event
  of "Note Hook":
    if j{"object_attributes"}{"noteable_type"}.getStr != "MergeRequest": return
    result.command = commandOf(j{"object_attributes"}{"note"}.getStr)
    result.comment = j{"object_attributes"}{"note"}.getStr
    result.sha = j{"merge_request"}{"last_commit"}{"id"}.getStr
  of "Merge Request Hook":
    result.command = case j{"object_attributes"}{"action"}.getStr
      of "approved": "approve"
      of "unapproved": "reject"
      else: ""
    result.sha = j{"object_attributes"}{"last_commit"}{"id"}.getStr
  else: return
  result.relevant = result.command.len > 0 and result.login.len > 0
